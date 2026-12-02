# Restores a backup made by backup.ps1 into a Nidus database (spec 0021, Task 4). Windows PowerShell 5.1.
# Fails closed. It refuses unless no migration is pending and the database has no household, and it stops before loading
# anything if the dump holds a table or column the database lacks. The load is one transaction, as the superuser, with
# session_replication_role = replica, so no trigger fires. -Drill also turns off every pg_cron job in that transaction.
# Afterwards it prints row counts and decrypt counts, and exits 1 unless every Calendar Account and the four named
# Vault secrets decrypt. The target runs `up -d --wait db auth`: the migrations need auth.users, and the auth tables
# must be complete for the dump to load.
#   powershell -ExecutionPolicy Bypass -File deploy/restore.ps1 -File <path to a .dump> [-Project nidus-prod] [-EnvFile <path>] [-Drill]

param(
    [Parameter(Mandatory = $true)][string]$File,
    [string]$Project = 'nidus-prod',
    [string]$EnvFile,
    [switch]$Drill
)

$ErrorActionPreference = 'Stop'
# Set here, not as a parameter default: once a parameter is Mandatory, $PSScriptRoot is empty in a default (PowerShell 5.1).
if (-not $EnvFile) { $EnvFile = Join-Path $PSScriptRoot '.env' }
. (Join-Path $PSScriptRoot 'lib.ps1')

$File = (Resolve-Path -LiteralPath $File).Path
$EnvFile = (Resolve-Path -LiteralPath $EnvFile).Path
$values = Read-DeployEnv -Path $EnvFile
$db = $values['POSTGRES_DB']
$namedSecrets = @('calendar_sync_url', 'calendar_sync_secret', 'push_notify_url', 'push_notify_secret')

function Invoke-Sql([string]$Sql) {
    Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db psql -U supabase_admin -X -At -c $Sql $db
}

# 1. No migration pending, and no household yet.
$pending = @(Get-PendingMigrations -Project $Project -EnvFile $EnvFile)
if ($pending.Count -gt 0) { throw "Refused: $($pending.Count) migration(s) pending: $($pending -join ', '). Push them first (pnpm deploy:prod)." }
$households = (Invoke-Sql 'select count(*) from public.households' | Out-String).Trim()
if ($households -ne '0') { throw "Refused: this database already has $households household(s). A restore needs an empty database." }

$stamp = Get-Date -Format 'yyyyMMddHHmmss'
$box = "/tmp/restore-$stamp.dump"
$plain = "/tmp/restore-$stamp.sql"
$head = "/tmp/restore-$stamp.head.sql"
$tail = "/tmp/restore-$stamp.tail.sql"
$load = "/tmp/restore-$stamp.load.sql"
$headLocal = Join-Path ([System.IO.Path]::GetTempPath()) "restore-$stamp.head.sql"
$tailLocal = Join-Path ([System.IO.Path]::GetTempPath()) "restore-$stamp.tail.sql"
$cleanupFailed = $false
try {
    # 2. What the dump holds, against what the database has. Nothing is loaded until every table and column fits.
    Invoke-Compose -Project $Project -EnvFile $EnvFile cp $File "db:$box"
    $toc = @(Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db pg_restore -l $box)
    Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db sh -c "pg_restore -f $plain --data-only $box"
    $copyLines = @(Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db sh -c "grep '^COPY ' $plain")

    $relations = @{}
    foreach ($line in (Invoke-Sql "select n.nspname || '.' || c.relname || ' ' || c.relkind::text from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname in ('public', 'auth', 'vault')")) {
        $relations[$line.Split(' ')[0]] = $line.Split(' ')[1]
    }
    $targetColumns = @{}
    foreach ($line in (Invoke-Sql "select table_schema || '.' || table_name || ' ' || string_agg(column_name, ',' order by ordinal_position) from information_schema.columns where table_schema in ('public', 'auth', 'vault') group by table_schema, table_name")) {
        $targetColumns[$line.Split(' ')[0]] = $line.Split(' ')[1].Split(',')
    }
    # The COPY headers name each table's columns in the dump.
    $dumpColumns = @{}
    foreach ($line in $copyLines) {
        if ($line -match '^COPY (\S+) \((.*)\) FROM stdin;') { $dumpColumns[$Matches[1]] = $Matches[2].Split(',').Trim() }
    }
    $lacking = @()
    foreach ($line in $toc) {
        if ($line -match '^\d+; \d+ \d+ (TABLE DATA|SEQUENCE SET) (\S+) (\S+) ') {
            $rel = "$($Matches[2]).$($Matches[3])"
            if (-not $relations.ContainsKey($rel)) { $lacking += "table $rel"; continue }
            if ($Matches[1] -eq 'TABLE DATA') {
                $missing = @($dumpColumns[$rel] | Where-Object { $targetColumns[$rel] -notcontains $_ })
                if ($missing.Count -gt 0) { $lacking += "$rel columns $($missing -join ', ')" }
            }
        }
    }
    if ($lacking.Count -gt 0) {
        throw ('Refused before loading anything: the dump holds tables or columns this database lacks: ' + ($lacking -join '; ') + '. Start the services with `up -d --wait db auth`, so the Auth tables exist, and run again.')
    }

    # 3. One transaction, opened by psql itself. The first statement refuses a database with a household. Triggers are
    #    off for the session. With -Drill, the pg_cron jobs go inactive in the same transaction as the load.
    [System.IO.File]::WriteAllText($headLocal, @'
\set ON_ERROR_STOP on
BEGIN;
DO $$ BEGIN IF (SELECT count(*) FROM public.households) <> 0 THEN RAISE EXCEPTION 'restore refused: public.households is not empty'; END IF; END $$;
SET LOCAL session_replication_role = replica;

'@, (New-Object System.Text.UTF8Encoding($false)))
    $tailText = if ($Drill) { "UPDATE cron.job SET active = false;`nCOMMIT;`n" } else { "COMMIT;`n" }
    [System.IO.File]::WriteAllText($tailLocal, $tailText, (New-Object System.Text.UTF8Encoding($false)))
    Invoke-Compose -Project $Project -EnvFile $EnvFile cp $headLocal "db:$head"
    Invoke-Compose -Project $Project -EnvFile $EnvFile cp $tailLocal "db:$tail"
    # Query results (the set_config row from pg_restore's SET lines) go to /dev/null; errors still reach stderr.
    $loadCmd = "cat $head $plain $tail > $load && psql -U supabase_admin -X -q -v ON_ERROR_STOP=1 -f $load $db > /dev/null"
    Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db sh -c $loadCmd
} finally {
    # docker compose cp makes root-owned files, which the postgres user cannot remove, so the cleanup runs as root.
    Remove-Item -LiteralPath $headLocal, $tailLocal -Force -ErrorAction SilentlyContinue
    try {
        Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T -u root db sh -c "rm -f $box $plain $head $tail $load"
        $left = (Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T -u root db sh -c "ls /tmp/restore-$stamp.* 2>/dev/null | wc -l" | Out-String).Trim()
        if ($left -ne '0') { $cleanupFailed = $true; [Console]::Error.WriteLine("warning: $left restore temp file(s) remain in the database container") }
    } catch {
        $cleanupFailed = $true
        [Console]::Error.WriteLine('warning: could not clean up the restore temp files in the database container')
    }
}

Write-Output 'The transaction committed.'

# 4. What is in the database now.
Write-Output 'Row counts (public):'
foreach ($line in (Invoke-Sql "select table_name || ' ' || (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', table_schema, table_name), false, true, '')))[1]::text from information_schema.tables where table_schema = 'public' and table_type = 'BASE TABLE' order by table_name")) {
    Write-Output ('  ' + $line)
}
# One secret per query: a secret Vault cannot open raises an error for the whole query instead of a null.
$accountSecrets = @(Invoke-Sql 'select vault_secret_id from public.calendar_accounts')
$decrypting = 0
foreach ($secretId in $accountSecrets) {
    try {
        if ((Invoke-Sql "select count(*) from vault.decrypted_secrets where id = '$secretId' and decrypted_secret is not null" | Out-String).Trim() -eq '1') { $decrypting++ }
    } catch { }
}
Write-Output "Calendar Account secrets that decrypt: $decrypting of $($accountSecrets.Count)"
$namedDecrypting = 0
foreach ($secretName in $namedSecrets) {
    try {
        if ((Invoke-Sql "select count(*) from vault.decrypted_secrets where name = '$secretName' and decrypted_secret is not null" | Out-String).Trim() -eq '1') { $namedDecrypting++ }
    } catch { }
}
Write-Output "Named Vault secrets that decrypt: $namedDecrypting of $($namedSecrets.Count)"
if ($Drill) {
    $activeJobs = (Invoke-Sql 'select count(*) from cron.job where active').Trim()
    Write-Output "pg_cron jobs active: $activeJobs"
    if ($activeJobs -ne '0') { $cleanupFailed = $true }
}
if ($decrypting -lt $accountSecrets.Count -or $namedDecrypting -lt $namedSecrets.Count) {
    Write-Output 'The Vault key is fixed when the database first starts, so correct VAULT_ROOT_KEY in the env file, wipe this project''s volumes (`down -v`, only ever on a restore target, never on a stack holding the household''s data) and start again.'
    [Console]::Error.WriteLine('restore: some Vault secrets do not decrypt')
    exit 1
}
if ($cleanupFailed) { [Console]::Error.WriteLine('restore: finished with a warning (see above)'); exit 1 }
