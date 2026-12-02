# Restores a backup made by backup.ps1 into a Nidus database (spec 0021, Task 4). Windows PowerShell 5.1.
# Refuses unless no migration is pending and the database has no household. Loads the data in one transaction as the
# superuser with session_replication_role = replica. A table the database cannot take (missing, or missing columns) is
# left out and named, the rest is restored. Then prints each public table's row count and the Calendar Account secrets
# that decrypt.
#   powershell -ExecutionPolicy Bypass -File deploy/restore.ps1 -File <path to a .dump> [-Project nidus-prod] [-EnvFile <path>]

param(
    [Parameter(Mandatory = $true)][string]$File,
    [string]$Project = 'nidus-prod',
    [string]$EnvFile = (Join-Path $PSScriptRoot '.env')
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib.ps1')

$File = (Resolve-Path -LiteralPath $File).Path
$EnvFile = (Resolve-Path -LiteralPath $EnvFile).Path
$repo = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$values = Read-DeployEnv -Path $EnvFile
$db = $values['POSTGRES_DB']
$url = "postgresql://postgres:$($values['POSTGRES_PASSWORD'])@127.0.0.1:$($values['DB_PORT'])/$($db)?sslmode=disable"

function Hide-Secrets([string]$Text) {
    # The Supabase CLI echoes its --db-url, password included, so everything it prints passes through here.
    foreach ($key in $values.Keys) {
        if ($key -match 'PASSWORD|SECRET|KEY|TOKEN' -and $values[$key].Length -ge 8) { $Text = $Text.Replace($values[$key], '<redacted>') }
    }
    return $Text
}

function Invoke-Sql([string]$Sql) {
    Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db psql -U supabase_admin -X -At -c $Sql $db
}

# 1. No migration pending. The CLI echoes its --db-url, so its output is read as text here and never reaches the console raw.
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = 'cmd.exe'
$psi.Arguments = "/d /c corepack pnpm supabase db push --db-url $url --dry-run"
$psi.WorkingDirectory = $repo
$psi.UseShellExecute = $false
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$proc = [System.Diagnostics.Process]::Start($psi)
$cliErrors = $proc.StandardError.ReadToEndAsync()
$cliText = $proc.StandardOutput.ReadToEnd()
$proc.WaitForExit()
$cli = @(($cliText + "`n" + $cliErrors.Result) -split "`r?`n" | Where-Object { $_.Trim() -ne '' } | ForEach-Object { Hide-Secrets $_ })
if ($proc.ExitCode -ne 0) { throw ('Refused: the migration check failed: ' + ($cli -join ' ')) }
if (-not (($cli -join "`n") -match '"upToDate":true')) {
    throw ('Refused: migrations are pending. Push them first (pnpm deploy:prod). ' + (($cli | Where-Object { $_ -match 'Would push|^\s*[•*-]' }) -join ' '))
}

# 2. An empty database: no household yet.
$households = (Invoke-Sql 'select count(*) from public.households' | Out-String).Trim()
if ($households -ne '0') { throw "Refused: this database already has $households household(s). A restore needs an empty database." }

# 3. What the database has, and what the dump would load into each table.
$relations = @{}
foreach ($line in (Invoke-Sql "select n.nspname || '.' || c.relname || ' ' || c.relkind::text from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname in ('public', 'auth', 'vault')")) {
    $relations[$line.Split(' ')[0]] = $line.Split(' ')[1]
}
$targetColumns = @{}
foreach ($line in (Invoke-Sql "select table_schema || '.' || table_name || ' ' || string_agg(column_name, ',' order by ordinal_position) from information_schema.columns where table_schema in ('public', 'auth', 'vault') group by table_schema, table_name")) {
    $targetColumns[$line.Split(' ')[0]] = $line.Split(' ')[1].Split(',')
}

$stamp = Get-Date -Format 'yyyyMMddHHmmss'
$box = "/tmp/restore-$stamp.dump"
$boxList = "/tmp/restore-$stamp.list"
$boxSql = "/tmp/restore-$stamp.sql"
$listLocal = Join-Path ([System.IO.Path]::GetTempPath()) "restore-$stamp.list"
$left = @()
try {
    Invoke-Compose -Project $Project -EnvFile $EnvFile cp $File "db:$box"
    $toc = @(Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db pg_restore -l $box)
    # The COPY headers name each table's columns in the dump.
    $copyLines = @(Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db sh -c "pg_restore -f $boxSql --data-only $box && grep '^COPY ' $boxSql")
    $dumpColumns = @{}
    foreach ($line in $copyLines) {
        if ($line -match '^COPY (\S+) \((.*)\) FROM stdin;') { $dumpColumns[$Matches[1]] = $Matches[2].Split(',').Trim() }
    }

    # 4. Keep every TOC entry the database can take; name the ones it cannot.
    $keep = New-Object System.Collections.Generic.List[string]
    foreach ($line in $toc) {
        if ($line -match '^\d+; \d+ \d+ (TABLE DATA|SEQUENCE SET) (\S+) (\S+) ') {
            $rel = "$($Matches[2]).$($Matches[3])"
            if (-not $relations.ContainsKey($rel)) {
                $left += "${rel}: this database has no such table. The Auth service creates the auth tables when it first runs, and a database with only db up has not run it."
                continue
            }
            if ($Matches[1] -eq 'TABLE DATA') {
                $missing = @($dumpColumns[$rel] | Where-Object { $targetColumns[$rel] -notcontains $_ })
                if ($missing.Count -gt 0) {
                    $left += "${rel}: this database's table has no column $($missing -join ', '). The Auth service creates the full table when it first runs."
                    continue
                }
            }
        }
        $keep.Add($line)
    }
    [System.IO.File]::WriteAllLines($listLocal, [string[]]$keep, (New-Object System.Text.UTF8Encoding($false)))
    Invoke-Compose -Project $Project -EnvFile $EnvFile cp $listLocal "db:$boxList"

    # 5. One transaction, as the superuser, with triggers off for the session.
    $cmd = "PGOPTIONS='-c session_replication_role=replica' pg_restore --data-only --single-transaction --no-owner --no-privileges -U supabase_admin -d $db -L $boxList $box"
    Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db sh -c $cmd
} finally {
    Remove-Item -LiteralPath $listLocal -Force -ErrorAction SilentlyContinue
    try { Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db rm -f $box $boxList $boxSql | Out-Null } catch { }
}

Write-Output 'The transaction committed.'
if ($left.Count -gt 0) {
    Write-Output 'Not restored, and why:'
    foreach ($line in $left) { Write-Output ('  ' + $line) }
}

# 6. What is in the database now.
Write-Output 'Row counts (public):'
foreach ($line in (Invoke-Sql "select table_name || ' ' || (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', table_schema, table_name), false, true, '')))[1]::text from information_schema.tables where table_schema = 'public' and table_type = 'BASE TABLE' order by table_name")) {
    Write-Output ('  ' + $line)
}
# One secret per query: a secret Vault cannot open raises an error for the whole query instead of a null.
$accounts = @(Invoke-Sql 'select vault_secret_id from public.calendar_accounts')
$decrypting = 0
foreach ($secretId in $accounts) {
    try {
        if ((Invoke-Sql "select count(*) from vault.decrypted_secrets where id = '$secretId' and decrypted_secret is not null" | Out-String).Trim() -eq '1') { $decrypting++ }
    } catch { }
}
Write-Output "Calendar Account secrets that decrypt: $decrypting of $($accounts.Count)"
if ($decrypting -lt $accounts.Count) {
    Write-Output 'A Vault secret opens only in a database with the same root key: the VAULT_ROOT_KEY in deploy/.env of the database that made the backup. VAULT_ENC_KEY plays no part. Connect the calendars that do not decrypt again in Settings.'
}
