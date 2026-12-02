# Nightly backup of the production database (spec 0021, Task 4). Windows PowerShell 5.1.
# Writes BACKUP_DIR\nidus-yyyyMMdd-HHmm.dump, keeps the newest 14 dumps of that name, and appends one line per run to
# BACKUP_DIR\backup.log. A failure exits 1 and deletes no dump, so the scheduled task can try again. A failure before
# BACKUP_DIR is known goes to %LOCALAPPDATA%\Nidus\backup.log.
#   powershell -ExecutionPolicy Bypass -File deploy/backup.ps1 [-Project nidus-prod] [-EnvFile <path to the env file>]

param(
    [string]$Project = 'nidus-prod',
    [string]$EnvFile = (Join-Path $PSScriptRoot '.env')
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib.ps1')

$values = $null
$logPath = $null

function Hide([string]$Text) {
    # Nothing printed or logged carries a secret: every long secret value in the env file is replaced first.
    if ($values) {
        foreach ($key in $values.Keys) {
            if ($key -match 'PASSWORD|SECRET|KEY|TOKEN' -and $values[$key].Length -ge 8) { $Text = $Text.Replace($values[$key], '<redacted>') }
        }
    }
    return ($Text -replace "`r?`n", ' ')
}

function Get-Sha256Hex([byte[]]$Bytes) {
    return ([System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($Bytes))).Replace('-', '').ToLower()
}

function Write-BackupLog([string]$Text) {
    $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $Text
    try {
        if (-not $logPath) { throw 'BACKUP_DIR is unknown' }
        Add-Content -LiteralPath $logPath -Value $line -Encoding utf8
    } catch {
        $dir = Join-Path $env:LOCALAPPDATA 'Nidus'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Add-Content -LiteralPath (Join-Path $dir 'backup.log') -Value $line -Encoding utf8
    }
}

try {
    $EnvFile = (Resolve-Path -LiteralPath $EnvFile).Path
    $values = Read-DeployEnv -Path $EnvFile
    $backupDir = $values['BACKUP_DIR']
    if (-not (Test-Path -LiteralPath $backupDir)) { New-Item -ItemType Directory -Path $backupDir | Out-Null }
    $probe = Join-Path $backupDir ('.write-test-' + [guid]::NewGuid().ToString('N'))
    Set-Content -LiteralPath $probe -Value 'x'
    Remove-Item -LiteralPath $probe
    $logPath = Join-Path $backupDir 'backup.log'
    $db = $values['POSTGRES_DB']
} catch {
    Write-BackupLog ('FAILED ' + (Hide $_.Exception.Message))
    [Console]::Error.WriteLine('backup failed: ' + (Hide $_.Exception.Message))
    exit 1
}

$name = 'nidus-' + (Get-Date -Format 'yyyyMMdd-HHmm') + '.dump'
$final = Join-Path $backupDir $name
$part = $final + '.part'
$boxPath = "/tmp/$name"
$partMade = $false
try {
    if ((Invoke-Compose -Project $Project -EnvFile $EnvFile ps -q db | Out-String).Trim() -eq '') {
        throw 'the database container is not running (is Docker Desktop started?)'
    }

    # A .part left by an interrupted run (power cut, a killed process) is never a backup: remove it before this run.
    Get-ChildItem -LiteralPath $backupDir -Filter 'nidus-*.dump.part' -File | Remove-Item -Force

    # The database must hold the key that is VAULT_ROOT_KEY in the env file; otherwise the dump's vault rows are unreadable with it.
    $boxKey = (Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db sha256sum /etc/postgresql-custom/pgsodium_root.key | Out-String).Split(' ')[0].Trim()
    $hostKey = Get-Sha256Hex ([System.Text.Encoding]::ASCII.GetBytes($values['VAULT_ROOT_KEY']))
    if ($boxKey -ne $hostKey) {
        throw "the database's Vault key is not the VAULT_ROOT_KEY in deploy/.env; backups could not be read with that file"
    }

    $households = (Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db psql -U supabase_admin -X -At -c 'select count(*) from public.households' $db | Out-String).Trim()
    if ($households -eq '0') { throw 'the database has no household; older backups kept' }

    # -t patterns select the tables (-n would narrow them, so public is named with its own pattern). --strict-names
    # makes a pattern that matches nothing an error. The exit code comes back as a line, so the log carries pg_dump's text.
    $dump = @(Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db sh -c "pg_dump --strict-names -Fc --data-only -t 'public.*' -t auth.users -t auth.identities -t vault.secrets -U supabase_admin -f $boxPath $db 2>&1; echo EXIT:`$?")
    $exit = ($dump | Where-Object { $_ -like 'EXIT:*' }) -replace '^EXIT:', ''
    if ($exit -ne '0') { throw ('pg_dump exited ' + $exit + ': ' + (($dump | Where-Object { $_ -notlike 'EXIT:*' }) -join ' ')) }

    # Every public table, and the three auth and vault tables, must have a TABLE DATA entry in the archive.
    $entries = @()
    foreach ($line in @(Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db pg_restore -l $boxPath)) {
        if ($line -match '^\d+; \d+ \d+ TABLE DATA (\S+) (\S+) ') { $entries += "$($Matches[1]).$($Matches[2])" }
    }
    $required = @(Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db psql -U supabase_admin -X -At -c "select schemaname || '.' || tablename from pg_tables where schemaname = 'public' order by 1" $db | ForEach-Object { $_.Trim() })
    $required += @('auth.users', 'auth.identities', 'vault.secrets')
    $missing = @($required | Where-Object { $entries -notcontains $_ })
    if ($missing.Count -gt 0) { throw ('the dump has no table data for ' + ($missing -join ', ')) }
    $boxSha = (Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db sha256sum $boxPath | Out-String).Split(' ')[0].Trim()

    # docker compose cp moves the file as bytes. The copy gets the .part name, and takes the final name only once it checks.
    $partMade = $true
    Invoke-Compose -Project $Project -EnvFile $EnvFile cp "db:$boxPath" $part
    $hostSha = (Get-FileHash -LiteralPath $part -Algorithm SHA256).Hash.ToLower()
    if ($hostSha -ne $boxSha) { throw 'the copied dump differs from the dump in the database container' }
    $size = (Get-Item -LiteralPath $part).Length
    Move-Item -LiteralPath $part -Destination $final -Force
    $partMade = $false

    # Retention runs only after a good dump. Only dumps with the scheduled name count, and this run's dump is never removed.
    $dumps = @(Get-ChildItem -LiteralPath $backupDir -File | Where-Object { $_.Name -match '^nidus-\d{8}-\d{4}\.dump$' } | Sort-Object Name -Descending)
    $old = @($dumps | Select-Object -Skip 14 | Where-Object { $_.Name -ne $name })
    $old | Remove-Item -Force
    $kept = $dumps.Count - $old.Count
    Write-BackupLog "OK $name $size bytes; kept $kept, removed $($old.Count)"
    Write-Output "Backed up $name ($size bytes). Kept $kept; removed $($old.Count) older."
} catch {
    Write-BackupLog ('FAILED ' + (Hide $_.Exception.Message))
    if ($partMade) { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue }
    [Console]::Error.WriteLine('backup failed: ' + (Hide $_.Exception.Message))
    exit 1
} finally {
    try { Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db rm -f $boxPath | Out-Null } catch { }
}
