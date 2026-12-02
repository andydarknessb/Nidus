# Smoke check of the production stack (spec 0021). Prints PASS or FAIL with each check's name.
# Exits 1 on any FAIL. Windows PowerShell 5.1.
#   powershell -ExecutionPolicy Bypass -File deploy/smoke.ps1 -BaseUrl http://127.0.0.1:8088 -AnonKey <key>
param(
    [Parameter(Mandatory = $true)][string]$BaseUrl,
    [Parameter(Mandatory = $true)][string]$AnonKey
)

$ErrorActionPreference = 'Stop'
$BaseUrl = $BaseUrl.TrimEnd('/')
$script:Failures = 0

function Get-Header {
    # Case-insensitive header lookup; works for both response types.
    param($Headers, [string]$Name)
    foreach ($key in $Headers.Keys) { if ($key -ieq $Name) { return [string]$Headers[$key] } }
    return ''
}

function Invoke-Probe {
    # GET a path. Returns the status, headers and body, and does not throw on an HTTP error status.
    param([string]$Path, [hashtable]$Headers = @{})
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Uri ($BaseUrl + $Path) -Headers $Headers -MaximumRedirection 0 -TimeoutSec 30
        return [pscustomobject]@{ Status = [int]$r.StatusCode; Headers = $r.Headers; Body = [string]$r.Content }
    } catch {
        $resp = $_.Exception.Response
        if ($null -eq $resp) { return [pscustomobject]@{ Status = 0; Headers = @{}; Body = '' } }
        $body = ''
        try {
            $reader = New-Object System.IO.StreamReader($resp.GetResponseStream())
            $body = $reader.ReadToEnd()
        } catch { }
        return [pscustomobject]@{ Status = [int]$resp.StatusCode; Headers = $resp.Headers; Body = $body }
    }
}

function Get-WebSocketStatusLine {
    # Sends a WebSocket upgrade over a raw socket and returns the first line of the reply.
    param([string]$Path)
    $uri = [Uri]$BaseUrl
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $client.ReceiveTimeout = 15000
        $client.SendTimeout = 15000
        $client.Connect($uri.Host, $uri.Port)
        $stream = $client.GetStream()
        $key = [Convert]::ToBase64String((1..16 | ForEach-Object { [byte](Get-Random -Maximum 256) }))
        $request = "GET $Path HTTP/1.1`r`nHost: $($uri.Host):$($uri.Port)`r`nUpgrade: websocket`r`nConnection: Upgrade`r`nSec-WebSocket-Key: $key`r`nSec-WebSocket-Version: 13`r`n`r`n"
        $bytes = [Text.Encoding]::ASCII.GetBytes($request)
        $stream.Write($bytes, 0, $bytes.Length)
        $reader = New-Object System.IO.StreamReader($stream)
        return $reader.ReadLine()
    } finally {
        $client.Close()
    }
}

function Test-Check {
    # Runs one check and prints PASS or FAIL. A thrown error is a FAIL, with its message.
    param([string]$Name, [scriptblock]$Test)
    try {
        if (& $Test) {
            Write-Output "PASS $Name"
        } else {
            Write-Output "FAIL $Name"
            $script:Failures++
        }
    } catch {
        Write-Output "FAIL $Name ($($_.Exception.Message))"
        $script:Failures++
    }
}

$apikey = @{ apikey = $AnonKey }
$root = Invoke-Probe -Path '/'

Test-Check 'GET / is 200 text/html' {
    $root.Status -eq 200 -and (Get-Header $root.Headers 'Content-Type') -like 'text/html*'
}

Test-Check 'GET /calendar/2026-11-19 returns the same body as /' {
    $page = Invoke-Probe -Path '/calendar/2026-11-19'
    $page.Status -eq 200 -and $page.Body -eq $root.Body
}

Test-Check 'GET /manifest.webmanifest is application/manifest+json' {
    $m = Invoke-Probe -Path '/manifest.webmanifest'
    $m.Status -eq 200 -and (Get-Header $m.Headers 'Content-Type') -like 'application/manifest+json*'
}

Test-Check 'GET /join/abc has Referrer-Policy: no-referrer' {
    $j = Invoke-Probe -Path '/join/abc'
    (Get-Header $j.Headers 'Referrer-Policy') -eq 'no-referrer'
}

Test-Check 'GET /sw.js is 200 with a JavaScript content type' {
    $s = Invoke-Probe -Path '/sw.js'
    $s.Status -eq 200 -and (Get-Header $s.Headers 'Content-Type') -match '(text|application)/(x-)?javascript'
}

Test-Check 'GET /auth/v1/health is 200' {
    (Invoke-Probe -Path '/auth/v1/health').Status -eq 200
}

Test-Check 'GET /auth/v1/settings reports google and anonymous_users true' {
    $s = Invoke-Probe -Path '/auth/v1/settings' -Headers $apikey
    if ($s.Status -ne 200) { return $false }
    $json = $s.Body | ConvertFrom-Json
    $json.external.google -eq $true -and $json.external.anonymous_users -eq $true
}

Test-Check 'GET /rest/v1/households?select=id is 200' {
    (Invoke-Probe -Path '/rest/v1/households?select=id' -Headers $apikey).Status -eq 200
}

Test-Check 'GET /functions/v1/push-notify/key with no apikey is 200' {
    (Invoke-Probe -Path '/functions/v1/push-notify/key').Status -eq 200
}

Test-Check 'GET /functions/v1/calendar-sync with no headers is the function refusal (401 or 403)' {
    $c = (Invoke-Probe -Path '/functions/v1/calendar-sync').Status
    $c -eq 401 -or $c -eq 403
}

Test-Check 'WebSocket /realtime/v1/websocket answers 101' {
    $line = Get-WebSocketStatusLine -Path "/realtime/v1/websocket?apikey=$AnonKey&vsn=1.0.0"
    $line -match '^HTTP/1\.1 101 '
}

Test-Check 'GET /project/default is the app index.html, not Studio' {
    $p = Invoke-Probe -Path '/project/default'
    $p.Status -eq 200 -and $p.Body -eq $root.Body
}

if ($script:Failures -gt 0) {
    Write-Output "$($script:Failures) check(s) failed."
    exit 1
}
Write-Output 'All checks passed.'
exit 0
