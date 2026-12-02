# Nightly backup of the production database (spec 0021, Task 4). Windows PowerShell 5.1.
# Writes BACKUP_DIR\nidus-yyyyMMdd-HHmm.dump, keeps the newest 14 nidus-*.dump, and appends one line to BACKUP_DIR\backup.log.
#   powershell -ExecutionPolicy Bypass -File deploy/backup.ps1 [-Project nidus-prod] [-EnvFile <path to the env file>]

param(
    [string]$Project = 'nidus-prod',
    [string]$EnvFile = (Join-Path $PSScriptRoot '.env')
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib.ps1')

$backupDir = $null
$log = $null
$hostPath = $null
try {
    $EnvFile = (Resolve-Path -LiteralPath $EnvFile).Path
    $values = Read-DeployEnv -Path $EnvFile
    $db = $values['POSTGRES_DB']
    $backupDir = $values['BACKUP_DIR']
    if (-not (Test-Path -LiteralPath $backupDir)) { New-Item -ItemType Directory -Path $backupDir | Out-Null }
    $log = Join-Path $backupDir 'backup.log'
} catch {
    [Console]::Error.WriteLine('backup: ' + $_.Exception.Message)
    exit 1
}

function Write-BackupLog([string]$Text) {
    Add-Content -LiteralPath $log -Value ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $Text) -Encoding utf8
}

$name = 'nidus-' + (Get-Date -Format 'yyyyMMdd-HHmm') + '.dump'
$hostPath = Join-Path $backupDir $name
$boxPath = "/tmp/$name"
$created = $false
try {
    # The superuser, so pg_dump can read auth and vault. The container's own PGPASSWORD serves the login.
    # -t patterns select the tables; -n would narrow them, so public is named with its own pattern.
    # The exit code comes back as a line, so the log can carry pg_dump's own error text.
    $dump = @(Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db sh -c "pg_dump -Fc --data-only -t 'public.*' -t auth.users -t auth.identities -t vault.secrets -U supabase_admin -f $boxPath $db 2>&1; echo EXIT:`$?")
    $exit = ($dump | Where-Object { $_ -like 'EXIT:*' }) -replace '^EXIT:', ''
    if ($exit -ne '0') { throw ('pg_dump exited ' + $exit + ': ' + (($dump | Where-Object { $_ -notlike 'EXIT:*' -and $_ -notmatch 'warning|detail|hint' }) -join ' ')) }
    $boxSha = (Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db sha256sum $boxPath | Out-String).Split(' ')[0].Trim()
    # The archive must read back before it leaves the container.
    Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db pg_restore --list $boxPath | Out-Null

    # docker compose cp moves the file as bytes; a PowerShell pipeline would re-encode it.
    Invoke-Compose -Project $Project -EnvFile $EnvFile cp "db:$boxPath" $hostPath
    $created = $true
    $size = (Get-Item -LiteralPath $hostPath).Length
    if ($size -lt 1024) { throw "the dump is $size bytes, under 1 KB" }
    $hostSha = (Get-FileHash -LiteralPath $hostPath -Algorithm SHA256).Hash.ToLower()
    if ($hostSha -ne $boxSha) { throw 'the copied dump differs from the dump in the database container' }
    $created = $false  # the dump is good now; a later failure must not delete it

    # Only after a good dump: the older backups stay until a new one is safe.
    $old = @(Get-ChildItem -LiteralPath $backupDir -Filter 'nidus-*.dump' -File | Sort-Object Name -Descending | Select-Object -Skip 14)
    $old | Remove-Item -Force
    $kept = @(Get-ChildItem -LiteralPath $backupDir -Filter 'nidus-*.dump' -File).Count
    Write-BackupLog "OK $name $size bytes; kept $kept, removed $($old.Count)"
    Write-Output "Backed up $name ($size bytes). Kept $kept; removed $($old.Count) older."
} catch {
    $message = ($_.Exception.Message -split "`r?`n")[0]
    Write-BackupLog ('FAILED ' + $message)
    if ($created) { Remove-Item -LiteralPath $hostPath -Force -ErrorAction SilentlyContinue }
    [Console]::Error.WriteLine('backup failed: ' + $message)
    exit 1
} finally {
    try { Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db rm -f $boxPath | Out-Null } catch { }
}
