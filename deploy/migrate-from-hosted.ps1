# Moves the household's data from the hosted Supabase project into the self-hosted stack on this PC
# (spec 0021, "Moving the data"; plan Task 3). Run once, before the cutover. Only the target is written.
#
#   powershell -ExecutionPolicy Bypass -File deploy/migrate-from-hosted.ps1
#   powershell -ExecutionPolicy Bypass -File deploy/migrate-from-hosted.ps1 -Project nidus-t3 -EnvFile deploy/.env.t3 -SourceUrl <url>
#
# Without -SourceUrl the script asks for the connection string with the typing hidden. The source URL and
# every password stay out of the console, out of error text and out of files: they reach the container only
# as environment variables. Exits 0 when every count and checksum matches, 1 otherwise.
param(
    [string]$SourceUrl,
    [string]$Project = 'nidus-prod',
    [string]$EnvFile = (Join-Path $PSScriptRoot '.env')
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib.ps1')

$RepoRoot = Split-Path -Parent $PSScriptRoot
$script:Secrets = New-Object System.Collections.Generic.List[string]
$exitCode = 1
$hostScript = $null

function Hide-Secrets {
    # Replaces every secret this run holds with ***. Applied to all text the script prints or throws.
    param([string]$Text)
    foreach ($s in $script:Secrets) {
        if ($s.Length -ge 6) { $Text = $Text.Replace($s, '***') }
    }
    return $Text
}

function Invoke-MigratePhase {
    # Runs one phase inside the db container and returns its records, scrubbed.
    param([string]$Phase)
    $lines = @(Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T `
        --env NIDUS_SRC_HOST --env NIDUS_SRC_PORT --env NIDUS_SRC_USER --env NIDUS_SRC_DB --env NIDUS_SRC_PASSWORD --env NIDUS_SRC_URI `
        --env NIDUS_CALENDAR_SYNC_URL --env NIDUS_CALENDAR_SYNC_SECRET --env NIDUS_PUSH_NOTIFY_URL --env NIDUS_PUSH_NOTIFY_SECRET `
        db sh /tmp/nidus-migrate.sh $Phase)
    return @($lines | ForEach-Object { Hide-Secrets ([string]$_) })
}

function Get-Records {
    param([string[]]$Lines, [string]$Tag)
    return @($Lines | Where-Object { $_.StartsWith($Tag + '|') })
}

function Assert-PhaseOk {
    # A phase that did not finish prints ERROR|... lines and RESULT|failed|<phase>; it returns RESULT|ok|<phase> otherwise.
    param([string[]]$Lines, [string]$Phase)
    if (@($Lines | Where-Object { $_ -eq "RESULT|ok|$Phase" }).Count -eq 1) { return }
    $detail = (Get-Records $Lines 'ERROR' | ForEach-Object { $_.Substring(6) }) -join ' '
    if ($detail.Length -gt 1500) { $detail = $detail.Substring(0, 1500) + ' ...' }
    throw ("The $Phase step did not finish. " + $detail)
}

function Get-PendingMigrations {
    # Runs the Supabase CLI's dry run against the target and returns the pending migration names.
    param([string]$Url)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw = @(& corepack pnpm supabase db push --db-url $Url --dry-run 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    $raw = @($raw | ForEach-Object { Hide-Secrets $_ })
    if ($code -ne 0) { throw ('The migration check failed. ' + (($raw | Select-Object -Last 8) -join ' ')) }
    $json = @($raw | Where-Object { $_ -match '^\s*\{.*"upToDate"' })
    if ($json.Count -ne 1) { throw 'The migration check printed no status line, so the migrations cannot be confirmed.' }
    $status = $json[0] | ConvertFrom-Json
    $names = @($status.migrations)
    if ($names.Count -eq 1 -and $null -eq $names[0]) { $names = @() }
    if ($status.upToDate -eq $true -and $names.Count -eq 0) { return @() }
    return $names
}

try {
    $e = Read-DeployEnv -Path $EnvFile
    $EnvFile = (Resolve-Path -LiteralPath $EnvFile).Path
    $script:Secrets.Add([string]$e['POSTGRES_PASSWORD'])
    foreach ($k in @('JWT_SECRET', 'SERVICE_ROLE_KEY', 'DASHBOARD_PASSWORD', 'SECRET_KEY_BASE', 'VAULT_ENC_KEY', 'CALENDAR_STATE_SECRET',
            'CALENDAR_SYNC_SECRET', 'PUSH_NOTIFY_SECRET', 'GOOGLE_SECRET', 'GOOGLE_CALENDAR_CLIENT_SECRET', 'ANTHROPIC_API_KEY', 'VAPID_KEYS')) {
        if ($e[$k]) { $script:Secrets.Add([string]$e[$k]) }
    }

    # The source: a connection string, typed or passed in. Parsed here so the password reaches the container alone.
    if (-not $SourceUrl) {
        $secure = Read-Host 'Hosted database connection string (typing is hidden, nothing is saved)' -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        try { $SourceUrl = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    }
    $SourceUrl = $SourceUrl.Trim()
    $script:Secrets.Add($SourceUrl)
    try { $src = [Uri]$SourceUrl } catch { throw 'The source is not a connection string.' }
    if ($src.Scheme -ne 'postgresql' -and $src.Scheme -ne 'postgres') { throw 'The source must be a postgresql:// connection string.' }
    $userInfo = $src.UserInfo.Split(':', 2)
    $srcUser = [Uri]::UnescapeDataString($userInfo[0])
    $srcPw = ''
    if ($userInfo.Count -gt 1) { $srcPw = [Uri]::UnescapeDataString($userInfo[1]) }
    $srcPort = $src.Port
    if ($srcPort -lt 1) { $srcPort = 5432 }
    $srcDb = [Uri]::UnescapeDataString($src.AbsolutePath.TrimStart('/'))
    if (-not $srcDb) { $srcDb = 'postgres' }
    $srcUri = 'postgresql://' + [Uri]::EscapeDataString($srcUser) + ':' + [Uri]::EscapeDataString($srcPw) + '@' + $src.Host + ':' + $srcPort + '/' + [Uri]::EscapeDataString($srcDb)
    $script:Secrets.Add($srcPw)
    $script:Secrets.Add($srcUri)

    # The target, as the Supabase CLI wants it (spec 0021 Ruling 16).
    $targetUrl = 'postgresql://postgres:' + [Uri]::EscapeDataString($e['POSTGRES_PASSWORD']) + '@127.0.0.1:' + $e['DB_PORT'] + '/postgres?sslmode=disable'
    $script:Secrets.Add($targetUrl)

    $env:NIDUS_SRC_HOST = $src.Host
    $env:NIDUS_SRC_PORT = [string]$srcPort
    $env:NIDUS_SRC_USER = $srcUser
    $env:NIDUS_SRC_DB = $srcDb
    $env:NIDUS_SRC_PASSWORD = $srcPw
    $env:NIDUS_SRC_URI = $srcUri
    $env:NIDUS_CALENDAR_SYNC_URL = $e['GATEWAY_INTERNAL_URL'].TrimEnd('/') + '/functions/v1/calendar-sync'
    $env:NIDUS_CALENDAR_SYNC_SECRET = $e['CALENDAR_SYNC_SECRET']
    $env:NIDUS_PUSH_NOTIFY_URL = $e['GATEWAY_INTERNAL_URL'].TrimEnd('/') + '/functions/v1/push-notify'
    $env:NIDUS_PUSH_NOTIFY_SECRET = $e['PUSH_NOTIFY_SECRET']

    Push-Location $RepoRoot
    $shText = @'
#!/bin/sh
# Runs inside the db container for deploy/migrate-from-hosted.ps1 (spec 0021, plan Task 3).
# Usage: sh /tmp/nidus-migrate.sh state|columns|load|report
# The source connection and the Vault values come from the environment only. Each line printed is a record,
# TAG|field|..., and the last line is RESULT|ok|<phase> or RESULT|failed|<phase>. The script always exits 0,
# so the host can scrub what it prints.
PHASE="$1"
WORK=/tmp/nidus-migrate
rm -rf "$WORK"
mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT
export PGTZ=UTC PGDATESTYLE='ISO, YMD'
TGT_PORT="${POSTGRES_PORT:-5432}"

# This PC: the container's superuser (supabase_admin), over the socket.
tgt() {
  psql -X -A -t -F '|' -v ON_ERROR_STOP=1 -h /var/run/postgresql -p "$TGT_PORT" -U supabase_admin -d postgres -c "$1" 2>&1
}

# The source: the hosted database, or the CLI stack in a rehearsal.
src() {
  PGHOST="$NIDUS_SRC_HOST" PGPORT="$NIDUS_SRC_PORT" PGUSER="$NIDUS_SRC_USER" PGDATABASE="$NIDUS_SRC_DB" PGPASSWORD="$NIDUS_SRC_PASSWORD" \
    psql -X -A -t -F '|' -v ON_ERROR_STOP=1 -c "$1" 2>&1
}

die() {
  # die <phase> <text...>: message lines, then the result. Never returns.
  phase="$1"
  shift
  printf '%s\n' "$@" | sed 's/^/ERROR|/'
  echo "RESULT|failed|$phase"
  exit 0
}

phase_state() {
  h=$(tgt "select count(*) from public.households") || die state "$h"
  u=$(tgt "select count(*) from auth.users") || die state "$u"
  echo "STATE|households|$h"
  echo "STATE|auth_users|$u"
  echo "RESULT|ok|state"
}

COLUMNS_SQL="select 'auth.' || c.relname, a.attname, a.attgenerated from pg_attribute a join pg_class c on c.oid = a.attrelid join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'auth' and c.relname in ('users', 'identities') and a.attnum > 0 and not a.attisdropped order by 1, 2"

phase_columns() {
  s=$(src "$COLUMNS_SQL") || die columns "$s"
  t=$(tgt "$COLUMNS_SQL") || die columns "$t"
  printf '%s\n' "$s" | grep . | sed 's/^/COL|src|/'
  printf '%s\n' "$t" | grep . | sed 's/^/COL|tgt|/'
  echo "RESULT|ok|columns"
}

phase_load() {
  # 1. The dump, from the source: data only, public plus auth.users and auth.identities. push_subscriptions
  #    data is left out (a subscription belongs to the old address). Generated columns are not dumped.
  dump=$(PGHOST="$NIDUS_SRC_HOST" PGPORT="$NIDUS_SRC_PORT" PGUSER="$NIDUS_SRC_USER" PGDATABASE="$NIDUS_SRC_DB" PGPASSWORD="$NIDUS_SRC_PASSWORD" \
    pg_dump --data-only --no-owner --no-privileges --exclude-table-data=public.push_subscriptions \
      --table='public.*' --table=auth.users --table=auth.identities --file="$WORK/dump.sql" 2>&1) || die load "$dump"

  # 2. One transaction: triggers off for the whole load (replica role, set locally), the rows, then the Vault
  #    values over dblink, then the four named secrets. Any error rolls back all of it.
  cat > "$WORK/head.sql" <<'SQL'
\set ON_ERROR_STOP on
begin;
set local session_replication_role = replica;
SQL
  cat > "$WORK/tail.sql" <<'SQL'
\set src_uri `printf '%s' "$NIDUS_SRC_URI"`
\set cs_url `printf '%s' "$NIDUS_CALENDAR_SYNC_URL"`
\set cs_secret `printf '%s' "$NIDUS_CALENDAR_SYNC_SECRET"`
\set pn_url `printf '%s' "$NIDUS_PUSH_NOTIFY_URL"`
\set pn_secret `printf '%s' "$NIDUS_PUSH_NOTIFY_SECRET"`

-- dblink lives in a schema of its own, for this transaction only.
create schema nidus_migrate;
create extension dblink schema nidus_migrate;

-- Each calendar account's secret (a Google refresh token or an iPhone calendar link) is read on the source and
-- sealed again here, under this PC's key. The account's name and description come across with it.
create function nidus_migrate.copy_vault_secrets(source_uri text)
returns integer
language plpgsql
set search_path = ''
as $fn$
declare
  acc record;
  old_secret record;
  new_id uuid;
  copied integer := 0;
begin
  for acc in select id, vault_secret_id from public.calendar_accounts loop
    select * into old_secret
    from nidus_migrate.dblink(
      source_uri,
      format('select name, description, decrypted_secret from vault.decrypted_secrets where id = %L', acc.vault_secret_id)
    ) as t(name text, description text, decrypted_secret text);
    if not found or old_secret.decrypted_secret is null then
      raise exception 'calendar account % has no Vault secret on the source', acc.id;
    end if;
    new_id := vault.create_secret(old_secret.decrypted_secret, old_secret.name, old_secret.description);
    update public.calendar_accounts set vault_secret_id = new_id where id = acc.id;
    copied := copied + 1;
  end loop;
  return copied;
end
$fn$;

-- The four named secrets the cron jobs read: created, or updated when they already exist.
create function nidus_migrate.set_named_secret(secret_name text, secret_value text, secret_description text)
returns void
language plpgsql
set search_path = ''
as $fn$
declare
  existing uuid;
begin
  select id into existing from vault.secrets where name = secret_name;
  if found then
    perform vault.update_secret(existing, secret_value, secret_name, secret_description);
  else
    perform vault.create_secret(secret_value, secret_name, secret_description);
  end if;
end
$fn$;

select nidus_migrate.copy_vault_secrets(:'src_uri') as n \gset vault_
\echo VAULT|copied|:vault_n
select nidus_migrate.set_named_secret('calendar_sync_url', :'cs_url', 'Where the calendar sync cron job posts, inside Docker on this PC.');
select nidus_migrate.set_named_secret('calendar_sync_secret', :'cs_secret', 'The shared secret the calendar sync cron job sends.');
select nidus_migrate.set_named_secret('push_notify_url', :'pn_url', 'Where the push notify cron job posts, inside Docker on this PC.');
select nidus_migrate.set_named_secret('push_notify_secret', :'pn_secret', 'The shared secret the push notify cron job sends.');

drop function nidus_migrate.copy_vault_secrets(text);
drop function nidus_migrate.set_named_secret(text, text, text);
drop extension dblink;
drop schema nidus_migrate;
commit;
\echo LOAD|committed
SQL
  cat "$WORK/head.sql" "$WORK/dump.sql" "$WORK/tail.sql" > "$WORK/load.sql"
  out=$(psql -X -v ON_ERROR_STOP=1 -h /var/run/postgresql -p "$TGT_PORT" -U supabase_admin -d postgres -f "$WORK/load.sql" 2>&1)
  if [ $? -ne 0 ]; then
    errs=$(printf '%s\n' "$out" | grep -E 'ERROR|FATAL|CONTEXT|DETAIL|HINT')
    die load "${errs:-$out}"
  fi
  printf '%s\n' "$out" | grep -E '^(VAULT|LOAD)\|'
  echo "RESULT|ok|load"
}

phase_report() {
  tables=$(src "select schemaname || '.' || tablename from pg_tables where schemaname = 'public' or (schemaname = 'auth' and tablename in ('users', 'identities')) order by 1") || die report "$tables"
  for t in $tables; do
    s=$(src "select count(*) from $t") || die report "$s"
    g=$(tgt "select count(*) from $t") || die report "$g"
    ss=''
    gs=''
    case "$t" in
      public.native_events|public.synced_events)
        q="select md5(coalesce(string_agg(x::text, '' order by id), '')) from $t x"
        ss=$(src "$q") || die report "$ss"
        gs=$(tgt "$q") || die report "$gs" ;;
    esac
    echo "TABLE|$t|$s|$g|$ss|$gs"
  done
  va=$(tgt "select count(*) from public.calendar_accounts") || die report "$va"
  vr=$(tgt "select count(*) from public.calendar_accounts a where exists (select 1 from vault.decrypted_secrets s where s.id = a.vault_secret_id)") || die report "$vr"
  echo "VAULT|$va|$vr"
  for n in calendar_sync_url calendar_sync_secret push_notify_url push_notify_secret; do
    c=$(tgt "select count(*) from vault.secrets where name = '$n'") || die report "$c"
    echo "NAMED|$n|$c"
  done
  echo "RESULT|ok|report"
}

case "$PHASE" in
  state) phase_state ;;
  columns) phase_columns ;;
  load) phase_load ;;
  report) phase_report ;;
  *) die usage "unknown phase" ;;
esac
'@
    $shText = $shText.Replace("`r`n", "`n")
    $hostScript = Join-Path ([IO.Path]::GetTempPath()) ('nidus-migrate-' + [guid]::NewGuid().ToString('N') + '.sh')
    [IO.File]::WriteAllText($hostScript, $shText, (New-Object System.Text.UTF8Encoding($false)))
    Invoke-Compose -Project $Project -EnvFile $EnvFile cp $hostScript 'db:/tmp/nidus-migrate.sh'

    # Step 1: preconditions. The target must be empty, and no migration may be pending.
    Write-Output 'Step 1: checking the target is empty and every migration is applied.'
    $state = Invoke-MigratePhase 'state'
    Assert-PhaseOk $state 'state'
    $households = [long](@(Get-Records $state 'STATE' | Where-Object { $_ -like 'STATE|households|*' })[0].Split('|')[2])
    $authUsers = [long](@(Get-Records $state 'STATE' | Where-Object { $_ -like 'STATE|auth_users|*' })[0].Split('|')[2])
    if ($households -ne 0 -or $authUsers -ne 0) {
        throw "Refused: this PC's database already has $households households and $authUsers sign-in accounts. This script only loads into an empty database."
    }
    $pending = @(Get-PendingMigrations -Url $targetUrl)
    if ($pending.Count -gt 0) {
        throw ("Refused: " + $pending.Count + ' migration(s) are not applied to this PC''s database yet. Apply them first, then run this again.')
    }

    # Step 2a: column drift. The copy names the source's columns, so the target must have each of them.
    Write-Output 'Step 2: comparing the auth.users and auth.identities columns.'
    $columns = Invoke-MigratePhase 'columns'
    Assert-PhaseOk $columns 'columns'
    $srcCols = @{}
    $tgtCols = @{}
    foreach ($r in (Get-Records $columns 'COL')) {
        $p = $r.Split('|')
        $gen = ''
        if ($p.Count -gt 4) { $gen = $p[4] }
        if ($p[1] -eq 'src') { $srcCols[$p[2] + '.' + $p[3]] = $gen } else { $tgtCols[$p[2] + '.' + $p[3]] = $gen }
    }
    if ($srcCols.Count -eq 0 -or $tgtCols.Count -eq 0) { throw 'The auth column lists could not be read from both databases.' }
    $missing = @($srcCols.Keys | Where-Object { -not $tgtCols.ContainsKey($_) } | Sort-Object)
    if ($missing.Count -gt 0) {
        throw ('Refused: the source has columns this PC does not: ' + ($missing -join ', ') + '. Nothing was copied; add them to the schema or ask for a ruling.')
    }
    $genMismatch = @($srcCols.Keys | Where-Object { ($srcCols[$_] -eq 's') -ne ($tgtCols[$_] -eq 's') } | Sort-Object)
    if ($genMismatch.Count -gt 0) {
        throw ('Refused: these columns are generated on one side only, so the load would fail or leave them empty: ' + ($genMismatch -join ', ') + '. Nothing was copied.')
    }
    $extra = @($tgtCols.Keys | Where-Object { -not $srcCols.ContainsKey($_) } | Sort-Object)
    if ($extra.Count -gt 0) { Write-Output ('Note: this PC has columns the source lacks, left at their defaults: ' + ($extra -join ', ')) }

    # Step 2b and 3: the rows, the Vault secrets and the named secrets, in one transaction.
    Write-Output 'Step 3: copying the rows, the calendar secrets and the cron secrets in one transaction.'
    $load = Invoke-MigratePhase 'load'
    Assert-PhaseOk $load 'load'
    foreach ($r in (Get-Records $load 'VAULT')) { Write-Output ('Calendar secrets copied: ' + $r.Split('|')[2]) }

    # Step 4: the report.
    Write-Output 'Step 4: the report.'
    $report = Invoke-MigratePhase 'report'
    Assert-PhaseOk $report 'report'
    $problems = New-Object System.Collections.Generic.List[string]
    $rows = @()
    foreach ($r in (Get-Records $report 'TABLE')) {
        $p = $r.Split('|')
        $name = $p[1]
        $sc = [long]$p[2]
        $tc = [long]$p[3]
        $sum = '-'
        $result = 'match'
        if ($name -eq 'public.push_subscriptions') {
            $result = 'left out on purpose'
        } else {
            if ($sc -ne $tc) { $result = 'MISMATCH'; $problems.Add("$name rows: source $sc, this PC $tc") }
            if ($p[4] -ne '' -or $p[5] -ne '') {
                if ($p[4] -eq $p[5]) { $sum = $p[5].Substring(0, 12) + ' same' } else { $sum = $p[5].Substring(0, 12) + ' DIFFERS'; $result = 'MISMATCH'; $problems.Add("$name checksum differs") }
            }
        }
        $rows += [pscustomobject]@{ Table = $name; Source = $sc; ThisPc = $tc; Checksum = $sum; Result = $result }
    }
    $rows | Format-Table -AutoSize | Out-String -Width 200 | Write-Output
    $vaultRec = @(Get-Records $report 'VAULT')[0].Split('|')
    if ([long]$vaultRec[1] -ne [long]$vaultRec[2]) { $problems.Add("calendar accounts with a resolving Vault secret: $($vaultRec[2]) of $($vaultRec[1])") }
    Write-Output ("Calendar accounts with a Vault secret on this PC: " + $vaultRec[2] + " of " + $vaultRec[1])
    foreach ($r in (Get-Records $report 'NAMED')) {
        $p = $r.Split('|')
        if ([long]$p[2] -ne 1) { $problems.Add("named Vault secret $($p[1]) is missing") }
        Write-Output ("Named secret " + $p[1] + ": " + $(if ([long]$p[2] -eq 1) { 'present' } else { 'MISSING' }))
    }

    if ($problems.Count -gt 0) {
        Write-Output 'The report does not match:'
        $problems | ForEach-Object { Write-Output ('  ' + $_) }
        $exitCode = 1
    } else {
        Write-Output 'Every count and checksum matches. The data is on this PC.'
        $exitCode = 0
    }
} catch {
    Write-Output ('Stopped: ' + (Hide-Secrets $_.Exception.Message))
    $exitCode = 1
} finally {
    Pop-Location -ErrorAction SilentlyContinue
    foreach ($n in @('NIDUS_SRC_HOST', 'NIDUS_SRC_PORT', 'NIDUS_SRC_USER', 'NIDUS_SRC_DB', 'NIDUS_SRC_PASSWORD', 'NIDUS_SRC_URI',
            'NIDUS_CALENDAR_SYNC_URL', 'NIDUS_CALENDAR_SYNC_SECRET', 'NIDUS_PUSH_NOTIFY_URL', 'NIDUS_PUSH_NOTIFY_SECRET')) {
        Remove-Item -Path "Env:$n" -ErrorAction SilentlyContinue
    }
    if ($hostScript) { Remove-Item -LiteralPath $hostScript -ErrorAction SilentlyContinue }
    try { Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db rm -f /tmp/nidus-migrate.sh | Out-Null } catch { }
}
exit $exitCode
