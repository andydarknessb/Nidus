# Nightly backup of the production database (spec 0021, Task 4). Windows PowerShell 5.1.
# Writes BACKUP_DIR\nidus-yyyyMMdd-HHmm.dump and keeps the newest 14 dumps of that name. Appends to BACKUP_DIR\backup.log
# one line per attempt. A failed attempt is tried again after -RetryWaitSeconds, up to -Retries more times, unless waiting
# cannot change the cause (no household, a Vault key that is not the one in the env file, a dump missing a table). The
# exit code is 1 only when the last attempt fails. A failure before BACKUP_DIR is known goes to
# %LOCALAPPDATA%\Nidus\backup.log.
#   powershell -ExecutionPolicy Bypass -File deploy/backup.ps1 [-Project nidus-prod] [-EnvFile <path>] [-Retries 0] [-RetryWaitSeconds 600]

param(
    [string]$Project = 'nidus-prod',
    [string]$EnvFile,
    [ValidateRange(0, 10)][int]$Retries = 0,
    [ValidateRange(0, 86400)][int]$RetryWaitSeconds = 600
)

$ErrorActionPreference = 'Stop'
# Set here, as in restore.ps1: that script has a Mandatory parameter, and with one, $PSScriptRoot is empty in a parameter
# default (PowerShell 5.1). This script has no Mandatory parameter; the body form is kept so the two match.
if (-not $EnvFile) { $EnvFile = Join-Path $PSScriptRoot '.env' }
. (Join-Path $PSScriptRoot 'lib.ps1')

$values = $null
$logPath = $null
$backupDir = $null
$db = $null
$script:refusal = $false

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

function Stop-Refused([string]$Message) {
    # A refusal that waiting cannot change: the attempts loop does not try again.
    $script:refusal = $true
    throw $Message
}

function Invoke-BackupAttempt {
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
            Stop-Refused "the database's Vault key is not the VAULT_ROOT_KEY in deploy/.env; backups could not be read with that file"
        }

        $households = (Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db psql -U supabase_admin -X -At -c 'select count(*) from public.households' $db | Out-String).Trim()
        if ($households -eq '0') { Stop-Refused 'the database has no household; older backups kept' }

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
        if ($missing.Count -gt 0) { Stop-Refused ('the dump has no table data for ' + ($missing -join ', ')) }
        $boxSha = (Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db sha256sum $boxPath | Out-String).Split(' ')[0].Trim()

        # docker compose cp moves the file as bytes. The copy gets the .part name, and takes the final name only once it checks.
        $partMade = $true
        Invoke-Compose -Project $Project -EnvFile $EnvFile cp "db:$boxPath" $part
        $hostSha = (Get-FileHash -LiteralPath $part -Algorithm SHA256).Hash.ToLower()
        if ($hostSha -ne $boxSha) { throw 'the copied dump differs from the dump in the database container' }
        $size = (Get-Item -LiteralPath $part).Length
        Move-Item -LiteralPath $part -Destination $final -Force
        $partMade = $false

        # The dump is in place: the run has succeeded. Retention is not part of the attempt. Only dumps with the scheduled
        # name count, and this run's dump is never removed. A dump that cannot be removed (locked by another process) is
        # named in one WARN line and left; it does not fail the run or cause a retry.
        $kept = 'unknown'
        $removed = 0
        try {
            $dumps = @(Get-ChildItem -LiteralPath $backupDir -File | Where-Object { $_.Name -match '^nidus-\d{8}-\d{4}\.dump$' } | Sort-Object Name -Descending)
            $left = $dumps.Count
            foreach ($old in @($dumps | Select-Object -Skip 14 | Where-Object { $_.Name -ne $name })) {
                try {
                    Remove-Item -LiteralPath $old.FullName -Force -ErrorAction Stop
                    $removed++
                    $left--
                } catch {
                    $reason = Hide ($_.Exception.Message.Replace($backupDir, '<the folder>'))
                    Write-BackupLog ('WARN could not remove old dump ' + $old.Name + ': ' + $reason)
                }
            }
            $kept = $left
        } catch {
            $reason = Hide ($_.Exception.Message.Replace($backupDir, '<the folder>'))
            Write-BackupLog ('WARN could not list the dumps for retention: ' + $reason)
        }
        Write-BackupLog "OK $name $size bytes; kept $kept, removed $removed"
        Write-Output "Backed up $name ($size bytes). Kept $kept; removed $removed older."
    } catch {
        if ($partMade) { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue }
        throw
    } finally {
        try { Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db rm -f $boxPath | Out-Null } catch { }
    }
}

try {
    $EnvFile = (Resolve-Path -LiteralPath $EnvFile).Path
    $values = Read-DeployEnv -Path $EnvFile
    $db = $values['POSTGRES_DB']
} catch {
    Write-BackupLog ('FAILED ' + (Hide $_.Exception.Message))
    [Console]::Error.WriteLine('backup failed: ' + (Hide $_.Exception.Message))
    exit 1
}

# BACKUP_DIR: the reason is named with the key, and the folder's own path is left out of it.
$backupDir = $values['BACKUP_DIR']
try {
    if (-not (Test-Path -LiteralPath $backupDir)) { New-Item -ItemType Directory -Path $backupDir | Out-Null }
    $probe = Join-Path $backupDir ('.write-test-' + [guid]::NewGuid().ToString('N'))
    Set-Content -LiteralPath $probe -Value 'x'
    Remove-Item -LiteralPath $probe
} catch {
    $reason = $_.Exception.Message.Replace($backupDir, '<the folder>')
    $message = 'BACKUP_DIR in deploy/.env is not a usable folder: ' + (Hide $reason)
    Write-BackupLog ('FAILED ' + $message)
    [Console]::Error.WriteLine('backup failed: ' + $message)
    exit 1
}
$logPath = Join-Path $backupDir 'backup.log'

$attempts = 1 + $Retries
for ($attempt = 1; $attempt -le $attempts; $attempt++) {
    $script:refusal = $false
    try {
        Invoke-BackupAttempt
        exit 0
    } catch {
        $message = Hide $_.Exception.Message
        Write-BackupLog ('FAILED ' + $message)
        if ($script:refusal -or $attempt -eq $attempts) {
            [Console]::Error.WriteLine('backup failed: ' + $message)
            exit 1
        }
        Write-BackupLog "RETRY in $RetryWaitSeconds s (attempt $($attempt + 1) of $attempts)"
        Start-Sleep -Seconds $RetryWaitSeconds
    }
}
