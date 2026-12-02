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
# Sent on every request, so the gateway and the logs can tell a smoke check from a phone.
$script:UserAgent = 'nidus-smoke'

function Get-Header {
    # Case-insensitive header lookup; works for both response types.
    param($Headers, [string]$Name)
    foreach ($key in $Headers.Keys) { if ($key -ieq $Name) { return [string]$Headers[$key] } }
    return ''
}

function Invoke-Probe {
    # GET (or POST) a path. Returns the status, headers and body, and does not throw on an HTTP error status.
    param([string]$Path, [hashtable]$Headers = @{}, [string]$Method = 'GET')
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Uri ($BaseUrl + $Path) -Method $Method -Headers $Headers -MaximumRedirection 0 -TimeoutSec 30 -UserAgent $script:UserAgent
        # PowerShell 5.1 returns a byte array for a content type it does not read as text (a manifest, for one).
        $text = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { [string]$r.Content }
        return [pscustomobject]@{ Status = [int]$r.StatusCode; Headers = $r.Headers; Body = $text }
    } catch {
        $failure = $_
        $resp = $failure.Exception.Response
        if ($null -eq $resp) { return [pscustomobject]@{ Status = 0; Headers = @{}; Body = '' } }
        $body = ''
        try {
            $reader = New-Object System.IO.StreamReader($resp.GetResponseStream())
            $body = $reader.ReadToEnd()
        } catch { }
        # The stream is already read for an error reply; PowerShell keeps that reply's body in ErrorDetails.
        if ($body -eq '') { $body = [string]$failure.ErrorDetails.Message }
        return [pscustomobject]@{ Status = [int]$resp.StatusCode; Headers = $resp.Headers; Body = $body }
    }
}

function Get-Unfollowed {
    # The first reply to a GET, with its redirect left alone. PowerShell 5.1's Invoke-WebRequest throws without the
    # response when a redirect is refused, so this uses HttpWebRequest, which returns the 3xx reply.
    param([string]$Path)
    $request = [System.Net.HttpWebRequest]::Create($BaseUrl + $Path)
    $request.AllowAutoRedirect = $false
    $request.Timeout = 30000
    $request.UserAgent = $script:UserAgent
    try {
        $response = $request.GetResponse()
    } catch [System.Net.WebException] {
        $response = $_.Exception.Response
        if ($null -eq $response) { return [pscustomobject]@{ Status = 0; Location = '' } }
    }
    $result = [pscustomobject]@{ Status = [int]$response.StatusCode; Location = [string]$response.Headers['Location'] }
    $response.Close()
    return $result
}

function Test-WebSocketOpens {
    # Opens a WebSocket on the base address (http becomes ws, https becomes wss). True when the connection opens.
    param([string]$Path)
    $uri = [Uri](($BaseUrl + $Path) -replace '^http', 'ws')
    # .NET refuses a User-Agent header on ClientWebSocket, so this one request carries the framework's default.
    $socket = New-Object System.Net.WebSockets.ClientWebSocket
    $cancel = New-Object System.Threading.CancellationTokenSource -ArgumentList 15000
    try {
        $socket.ConnectAsync($uri, $cancel.Token).GetAwaiter().GetResult()
        return $socket.State -eq [System.Net.WebSockets.WebSocketState]::Open
    } finally {
        $socket.Dispose()
        $cancel.Dispose()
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

Test-Check 'GET / carries Cache-Control: no-cache' {
    (Get-Header $root.Headers 'Cache-Control') -match 'no-cache'
}

Test-Check 'GET /calendar/2026-11-19 returns the same body as /' {
    $page = Invoke-Probe -Path '/calendar/2026-11-19'
    $page.Status -eq 200 -and $page.Body -eq $root.Body
}

Test-Check 'GET /AUTH/V1/health (upper case) returns the app index.html, not the gateway' {
    $upper = Invoke-Probe -Path '/AUTH/V1/health'
    $upper.Status -eq 200 -and $upper.Body -eq $root.Body
}

Test-Check 'GET /manifest.webmanifest is application/manifest+json and parses as JSON' {
    $m = Invoke-Probe -Path '/manifest.webmanifest'
    if ($m.Status -ne 200) { return $false }
    if ((Get-Header $m.Headers 'Content-Type') -notlike 'application/manifest+json*') { return $false }
    try { $null = $m.Body | ConvertFrom-Json; return $true } catch { return $false }
}

Test-Check 'GET /join/abc has Referrer-Policy: no-referrer' {
    $j = Invoke-Probe -Path '/join/abc'
    (Get-Header $j.Headers 'Referrer-Policy') -eq 'no-referrer'
}

Test-Check 'GET /sw.js is 200 with a JavaScript content type' {
    $s = Invoke-Probe -Path '/sw.js'
    $s.Status -eq 200 -and (Get-Header $s.Headers 'Content-Type') -match '(text|application)/(x-)?javascript'
}

Test-Check 'GET /assets/<a file that does not exist>.js is 404, not the app shell' {
    (Invoke-Probe -Path '/assets/nidus-smoke-no-such-file.js').Status -eq 404
}

Test-Check 'GET /auth/v1/health with the apikey header is 200' {
    (Invoke-Probe -Path '/auth/v1/health' -Headers $apikey).Status -eq 200
}

Test-Check 'GET /auth/v1/settings: google and anonymous_users true, phone and email false' {
    $s = Invoke-Probe -Path '/auth/v1/settings' -Headers $apikey
    if ($s.Status -ne 200) { return $false }
    $json = $s.Body | ConvertFrom-Json
    $json.external.google -eq $true -and $json.external.anonymous_users -eq $true -and
        $json.external.phone -eq $false -and $json.external.email -eq $false
}

# The anon key may not read households, so PostgREST answers 401 or 403 with a JSON error. A plain-text refusal
# from the gateway, a 404 or a 5xx is a failure.
Test-Check 'GET /rest/v1/households?select=id with the apikey header is an answer from PostgREST' {
    $r = Invoke-Probe -Path '/rest/v1/households?select=id' -Headers $apikey
    $isJson = $true
    try { $null = $r.Body | ConvertFrom-Json } catch { $isJson = $false }
    if (-not $isJson) { return $false }
    if ($r.Status -eq 200) { return $true }
    ($r.Status -eq 401 -or $r.Status -eq 403) -and ($r.Body -match '"code"\s*:')
}

# A browser starting Google sign-in sends no apikey header, so this one must not ask for it.
Test-Check 'GET /auth/v1/authorize?provider=google with no apikey redirects to accounts.google.com' {
    $g = Get-Unfollowed -Path '/auth/v1/authorize?provider=google'
    if ($g.Status -ne 302 -and $g.Status -ne 303) { return $false }
    $target = $null
    if (-not [Uri]::TryCreate($g.Location, [UriKind]::Absolute, [ref]$target)) { return $false }
    $target.Host -eq 'accounts.google.com'
}

Test-Check 'GET /functions/v1/push-notify/key with no apikey is 200' {
    (Invoke-Probe -Path '/functions/v1/push-notify/key').Status -eq 200
}

# A POST with no secret does no work. The function answers 401 with its own {"error":"not allowed"}; a gateway or
# runner refusal has a different body, so the body is part of the check.
Test-Check 'POST /functions/v1/calendar-sync with no headers is the function refusal (401 "not allowed")' {
    $c = Invoke-Probe -Path '/functions/v1/calendar-sync' -Method 'POST'
    $c.Status -eq 401 -and $c.Body -match '"error"\s*:\s*"not allowed"'
}

# The function router takes only a name of lower-case letters, digits and hyphens, and never main, before it starts a worker.
Test-Check 'GET /functions/v1/_shared/x is 404' {
    (Invoke-Probe -Path '/functions/v1/_shared/x').Status -eq 404
}

Test-Check 'GET /functions/v1/MAIN/x is 404 (the router folder is not a function, whatever the case)' {
    (Invoke-Probe -Path '/functions/v1/MAIN/x').Status -eq 404
}

Test-Check 'GET /functions/v1/main/x is 404 (the router folder is not a function)' {
    (Invoke-Probe -Path '/functions/v1/main/x').Status -eq 404
}

# /graphql is not served: the app never calls it, so /graphql/v1/x is the app shell like any other unknown path.
Test-Check 'GET /graphql/v1/x answers the app index.html, not the gateway' {
    $gq = Invoke-Probe -Path '/graphql/v1/x'
    $gq.Status -eq 200 -and $gq.Body -eq $root.Body
}

Test-Check 'WebSocket /realtime/v1/websocket opens' {
    Test-WebSocketOpens -Path "/realtime/v1/websocket?apikey=$AnonKey&vsn=1.0.0"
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
