# Moves the household's data from the hosted Supabase project into the self-hosted stack on this PC
# (spec 0021, "Moving the data"; plan Task 3). Run once, before the cutover. The source is read first:
# nothing is written to this PC until the source passes its preflight.
#
#   powershell -ExecutionPolicy Bypass -File deploy/migrate-from-hosted.ps1
#   powershell -ExecutionPolicy Bypass -File deploy/migrate-from-hosted.ps1 -ReportOnly
#
# Without -SourceUrl the script asks for the connection string with the typing hidden. The source URL and
# every password stay out of the console, out of error text and out of files: they reach the container only
# as environment variables. -ReportOnly skips the target checks and the load, and runs the source preflight
# and the report against the target as it is. Exits 0 when every count and value matches (a note about
# synced events does not change the code), 1 otherwise.
param(
    [string]$SourceUrl,
    [string]$Project = 'nidus-prod',
    [string]$EnvFile = (Join-Path $PSScriptRoot '.env'),
    [switch]$ReportOnly
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib.ps1')

$script:Secrets = New-Object System.Collections.Generic.List[string]
$exitCode = 1
$hostScript = $null
$copyTaken = ''
$allEnvNames = @('NIDUS_SRC_HOST', 'NIDUS_SRC_PORT', 'NIDUS_SRC_USER', 'NIDUS_SRC_DB', 'NIDUS_SRC_PASSWORD', 'NIDUS_SRC_URI',
    'NIDUS_SRC_SSLMODE', 'NIDUS_CALENDAR_SYNC_URL', 'NIDUS_CALENDAR_SYNC_SECRET', 'NIDUS_PUSH_NOTIFY_URL', 'NIDUS_PUSH_NOTIFY_SECRET')

function Hide-Secrets {
    # Replaces every secret this run holds with ***. Applied to all text the script prints or throws.
    param([string]$Text)
    foreach ($s in $script:Secrets) {
        if ($s.Length -ge 6) { $Text = $Text.Replace($s, '***') }
    }
    return $Text
}

function Get-Md5Hex {
    # The MD5 of a text as lower-case hex, to compare with the md5() the database computes over the same value.
    param([string]$Text)
    $md5 = [System.Security.Cryptography.MD5]::Create()
    return (-join ($md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text)) | ForEach-Object { $_.ToString('x2') }))
}

function Invoke-MigratePhase {
    # Runs one phase inside the db container and returns its records, scrubbed.
    param([string]$Phase)
    $lines = @(Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T `
        --env NIDUS_SRC_HOST --env NIDUS_SRC_PORT --env NIDUS_SRC_USER --env NIDUS_SRC_DB --env NIDUS_SRC_PASSWORD `
        --env NIDUS_SRC_URI --env NIDUS_SRC_SSLMODE `
        --env NIDUS_CALENDAR_SYNC_URL --env NIDUS_CALENDAR_SYNC_SECRET --env NIDUS_PUSH_NOTIFY_URL --env NIDUS_PUSH_NOTIFY_SECRET `
        db sh /tmp/nidus-migrate.sh $Phase)
    return @($lines | ForEach-Object { Hide-Secrets ([string]$_) })
}

function Get-Records {
    param([string[]]$Lines, [string]$Tag)
    return @($Lines | Where-Object { $_.StartsWith($Tag + '|') })
}

function Assert-PhaseOk {
    # A phase that did not finish prints ERROR|... lines (plain messages and error lines) and RESULT|failed|<phase>.
    param([string[]]$Lines, [string]$Phase)
    if (@($Lines | Where-Object { $_ -eq "RESULT|ok|$Phase" }).Count -eq 1) { return }
    $detail = (@(Get-Records $Lines 'ERROR' | ForEach-Object { $_.Substring(6) }) -join ' ')
    if ($detail.Length -gt 1500) { $detail = $detail.Substring(0, 1500) + ' ...' }
    if ($detail -eq '') { $detail = "The $Phase step did not finish." }
    throw $detail
}

try {
    $e = Read-DeployEnv -Path $EnvFile
    $EnvFile = (Resolve-Path -LiteralPath $EnvFile).Path
    $script:Secrets.Add([string]$e['POSTGRES_PASSWORD'])
    foreach ($k in @('JWT_SECRET', 'SERVICE_ROLE_KEY', 'DASHBOARD_PASSWORD', 'SECRET_KEY_BASE', 'VAULT_ENC_KEY', 'VAULT_ROOT_KEY',
            'CALENDAR_STATE_SECRET', 'CALENDAR_SYNC_SECRET', 'PUSH_NOTIFY_SECRET', 'GOOGLE_SECRET', 'GOOGLE_CALENDAR_CLIENT_SECRET',
            'ANTHROPIC_API_KEY', 'VAPID_KEYS')) {
        if ($e[$k]) { $script:Secrets.Add([string]$e[$k]) }
    }

    # The source: a connection string, typed or passed in. Parsed here, so the password reaches the container alone.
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
    $sslmode = 'require'
    if ($src.Query -match '(?:^\?|&)sslmode=([a-zA-Z-]+)') { $sslmode = $Matches[1].ToLowerInvariant() }
    if (@('disable', 'allow', 'prefer', 'require', 'verify-ca', 'verify-full') -notcontains $sslmode) {
        throw 'sslmode must be disable, allow, prefer, require, verify-ca or verify-full.'
    }
    $userInfo = $src.UserInfo.Split(':', 2)
    $srcUser = [Uri]::UnescapeDataString($userInfo[0])
    $srcPw = ''
    if ($userInfo.Count -gt 1) { $srcPw = [Uri]::UnescapeDataString($userInfo[1]) }
    $srcPort = $src.Port
    if ($srcPort -lt 1) { $srcPort = 5432 }
    $srcDb = [Uri]::UnescapeDataString($src.AbsolutePath.TrimStart('/'))
    if (-not $srcDb) { $srcDb = 'postgres' }
    # The same address as one connection string, sslmode included, for dblink.
    $srcUri = 'postgresql://' + [Uri]::EscapeDataString($srcUser) + ':' + [Uri]::EscapeDataString($srcPw) + '@' + $src.Host + ':' + $srcPort + '/' + [Uri]::EscapeDataString($srcDb) + '?sslmode=' + $sslmode
    $script:Secrets.Add($srcPw)
    $script:Secrets.Add($srcUri)

    $gateway = $e['GATEWAY_INTERNAL_URL'].TrimEnd('/')
    $env:NIDUS_SRC_HOST = $src.Host
    $env:NIDUS_SRC_PORT = [string]$srcPort
    $env:NIDUS_SRC_USER = $srcUser
    $env:NIDUS_SRC_DB = $srcDb
    $env:NIDUS_SRC_PASSWORD = $srcPw
    $env:NIDUS_SRC_URI = $srcUri
    $env:NIDUS_SRC_SSLMODE = $sslmode
    $env:NIDUS_CALENDAR_SYNC_URL = $gateway + '/functions/v1/calendar-sync'
    $env:NIDUS_CALENDAR_SYNC_SECRET = [string]$e['CALENDAR_SYNC_SECRET']
    $env:NIDUS_PUSH_NOTIFY_URL = $gateway + '/functions/v1/push-notify'
    $env:NIDUS_PUSH_NOTIFY_SECRET = [string]$e['PUSH_NOTIFY_SECRET']

    # What each named Vault secret must hold, as an MD5, computed from the values Read-DeployEnv returned.
    $expectedNamed = @{
        'calendar_sync_url'    = Get-Md5Hex $env:NIDUS_CALENDAR_SYNC_URL
        'calendar_sync_secret' = Get-Md5Hex $env:NIDUS_CALENDAR_SYNC_SECRET
        'push_notify_url'      = Get-Md5Hex $env:NIDUS_PUSH_NOTIFY_URL
        'push_notify_secret'   = Get-Md5Hex $env:NIDUS_PUSH_NOTIFY_SECRET
    }

    $shText = @'
#!/bin/sh
# Runs inside the db container for deploy/migrate-from-hosted.ps1 (spec 0021, plan Task 3).
# Usage: sh /tmp/nidus-migrate.sh preflight|state|columns|load|report
# Secrets come from the environment (NIDUS_*) only. Each line printed is a record, TAG|field|...; the last line is
# RESULT|ok|<phase> or RESULT|failed|<phase>. Failures print ERROR|... lines. The script always exits 0.
umask 077
PHASE="$1"
WORK=/tmp/nidus-migrate
rm -rf "$WORK"
mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT
TGT_PORT="${POSTGRES_PORT:-5432}"

# Only the error lines of psql and pg_dump. Their DETAIL and CONTEXT lines can carry row data (emails, hashes, titles).
safe() {
  grep -E '(^|: )(error|ERROR|FATAL|HINT):'
}

fail() {
  # fail <phase> <plain message> [raw output]: the plain message, the safe lines of the output, then the result.
  phase="$1"
  msg="$2"
  out="${3:-}"
  echo "ERROR|$msg"
  printf '%s\n' "$out" | safe | sed 's/^/ERROR|/'
  echo "RESULT|failed|$phase"
  exit 0
}

explain_source_failure() {
  case "$1" in
    *"SSL was required"* | *"does not support SSL"*)
      echo "The source does not accept TLS, but the URL asks for sslmode=$NIDUS_SRC_SSLMODE. A source with no TLS needs ?sslmode=disable in its URL. Nothing was written." ;;
    *"password authentication failed"*)
      echo "The source refused the password. Nothing was written." ;;
    *)
      echo "The source could not be reached, or its URL is wrong. Nothing was written." ;;
  esac
}

# The source. Every session sets the time zone to UTC first; the session's own zone never reaches a checksum.
src() {
  PGHOST="$NIDUS_SRC_HOST" PGPORT="$NIDUS_SRC_PORT" PGUSER="$NIDUS_SRC_USER" PGDATABASE="$NIDUS_SRC_DB" \
    PGPASSWORD="$NIDUS_SRC_PASSWORD" PGSSLMODE="$NIDUS_SRC_SSLMODE" \
    psql -X -q -A -t -v ON_ERROR_STOP=1 -c "set time zone 'UTC'; $1" 2>&1
}

# This PC: the container's superuser (supabase_admin), over the socket.
tgt() {
  psql -X -q -A -t -v ON_ERROR_STOP=1 -h /var/run/postgresql -p "$TGT_PORT" -U supabase_admin -d postgres \
    -c "set time zone 'UTC'; $1" 2>&1
}

phase_preflight() {
  v=$(src "select current_setting('server_version')") || fail preflight "$(explain_source_failure "$v")"
  tls=$(src "select case when ssl then 'on' else 'off' end from pg_stat_ssl where pid = pg_backend_pid()") \
    || fail preflight "The source connection could not report whether it uses TLS. Nothing was written." "$tls"
  echo "PRE|version|$v"
  echo "PRE|tls|$tls"
  tables=$(src "select schemaname || '.' || tablename from pg_tables where schemaname = 'public' order by 1") \
    || fail preflight "The source table list could not be read. Nothing was written." "$tables"
  for t in $tables auth.users auth.identities vault.decrypted_secrets; do
    c=$(src "select count(*) from $t") || fail preflight "The source role cannot read $t. Nothing was written." "$c"
    echo "PRE|count|$t|$c"
  done
  a=$(src "select count(*) from public.calendar_accounts") || fail preflight "The calendar accounts could not be counted. Nothing was written." "$a"
  ok=$(src "select count(*) from public.calendar_accounts a join vault.decrypted_secrets s on s.id = a.vault_secret_id where s.decrypted_secret is not null") \
    || fail preflight "The calendar secrets could not be read. Nothing was written." "$ok"
  echo "PRE|calendar|$a|$ok"
  echo "RESULT|ok|preflight"
}

phase_state() {
  h=$(tgt "select count(*) from public.households") || fail state "This PC's database could not be read." "$h"
  u=$(tgt "select count(*) from auth.users") || fail state "This PC's database could not be read." "$u"
  echo "STATE|households|$h"
  echo "STATE|auth_users|$u"
  echo "RESULT|ok|state"
}

COLUMNS_SQL="select 'auth.' || c.relname, a.attname, a.attgenerated from pg_attribute a join pg_class c on c.oid = a.attrelid join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'auth' and c.relname in ('users', 'identities') and a.attnum > 0 and not a.attisdropped order by 1, 2"

phase_columns() {
  s=$(src "$COLUMNS_SQL") || fail columns "The source auth columns could not be read. Nothing was written." "$s"
  t=$(tgt "$COLUMNS_SQL") || fail columns "This PC's auth columns could not be read. Nothing was written." "$t"
  printf '%s\n' "$s" | grep . | sed 's/^/COL|src|/'
  printf '%s\n' "$t" | grep . | sed 's/^/COL|tgt|/'
  echo "RESULT|ok|columns"
}

phase_load() {
  taken=$(src "select to_char(now() at time zone 'UTC', 'YYYY-MM-DD HH24:MI:SS')") \
    || fail load "The source could not be read. Nothing was kept." "$taken"
  echo "COPY|taken|$taken"

  # 1. The dump, from the source: data only, public plus auth.users and auth.identities. push_subscriptions and
  #    push_deliveries data are left out: a subscription belongs to the old address, and a delivery to its subscription.
  dump=$(PGHOST="$NIDUS_SRC_HOST" PGPORT="$NIDUS_SRC_PORT" PGUSER="$NIDUS_SRC_USER" PGDATABASE="$NIDUS_SRC_DB" \
    PGPASSWORD="$NIDUS_SRC_PASSWORD" PGSSLMODE="$NIDUS_SRC_SSLMODE" \
    pg_dump --data-only --no-owner --no-privileges \
      --exclude-table-data=public.push_subscriptions --exclude-table-data=public.push_deliveries \
      --table='public.*' --table=auth.users --table=auth.identities --file="$WORK/dump.sql" 2>&1) \
    || fail load "The copy could not be read from the source. Nothing was kept." "$dump"

  # 2. One transaction: triggers off for the whole load (replica role, set locally), the rows, then the Vault
  #    values over dblink, then the four named secrets. An error anywhere rolls back all of it.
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
      raise exception 'a calendar account has no Vault secret on the source';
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
  out=$(psql -X -q -v ON_ERROR_STOP=1 -h /var/run/postgresql -p "$TGT_PORT" -U supabase_admin -d postgres -f "$WORK/load.sql" 2>&1)
  if [ $? -ne 0 ]; then
    fail load "The load stopped on this PC. Nothing was kept: the whole load was rolled back." "$out"
  fi
  printf '%s\n' "$out" | grep -E '^(VAULT|LOAD)\|'
  echo "RESULT|ok|load"
}

phase_report() {
  tables=$(src "select schemaname || '.' || tablename from pg_tables where schemaname = 'public' or (schemaname = 'auth' and tablename in ('users', 'identities')) order by 1") \
    || fail report "The source table list could not be read." "$tables"
  for t in $tables; do
    s=$(src "select count(*) from $t") || fail report "The source could not be counted: $t." "$s"
    g=$(tgt "select count(*) from $t") || fail report "This PC could not be counted: $t." "$g"
    ss=''
    gs=''
    case "$t" in
      public.native_events|public.synced_events)
        q="select md5(coalesce(string_agg(to_jsonb(x)::text, '' order by x.id), '')) from $t x"
        ss=$(src "$q") || fail report "The source checksum failed: $t." "$ss"
        gs=$(tgt "$q") || fail report "This PC checksum failed: $t." "$gs" ;;
    esac
    echo "TABLE|$t|$s|$g|$ss|$gs"
  done

  # Calendar secrets: one hash over every secret the calendar accounts point at, source against this PC. Only the
  # match is printed; the hashes stay here.
  vq="select md5(coalesce(string_agg(s.name || ':' || s.decrypted_secret, ',' order by s.name), '')) from public.calendar_accounts a join vault.decrypted_secrets s on s.id = a.vault_secret_id"
  vs=$(src "$vq") || fail report "The source Vault could not be read." "$vs"
  vt=$(tgt "$vq") || fail report "This PC's Vault could not be read." "$vt"
  if [ "$vs" = "$vt" ]; then vm=match; else vm=mismatch; fi
  echo "VAULT|values|$vm"
  sa=$(src "select count(*) from public.calendar_accounts") || fail report "The calendar accounts could not be counted." "$sa"
  ta=$(tgt "select count(*) from public.calendar_accounts") || fail report "This PC's calendar accounts could not be counted." "$ta"
  tn=$(tgt "select count(*) from public.calendar_accounts a join vault.decrypted_secrets s on s.id = a.vault_secret_id where s.decrypted_secret is not null") \
    || fail report "This PC's calendar secrets could not be read." "$tn"
  echo "VAULT|counts|$sa|$ta|$tn"

  # The four named secrets: one row each, with the count that exists and the MD5 of its value (compared by the host).
  for n in calendar_sync_url calendar_sync_secret push_notify_url push_notify_secret; do
    r=$(tgt "select count(*) || '|' || coalesce(max(md5(decrypted_secret)), '') from vault.decrypted_secrets where name = '$n' and decrypted_secret is not null") \
      || fail report "This PC's named secrets could not be read." "$r"
    echo "NAMED|$n|$r"
  done
  echo "RESULT|ok|report"
}

case "$PHASE" in
  preflight) phase_preflight ;;
  state) phase_state ;;
  columns) phase_columns ;;
  load) phase_load ;;
  report) phase_report ;;
  *) fail usage "Unknown phase." ;;
esac
'@
    $shText = $shText.Replace("`r`n", "`n")
    $hostScript = Join-Path ([IO.Path]::GetTempPath()) ('nidus-migrate-' + [guid]::NewGuid().ToString('N') + '.sh')
    [IO.File]::WriteAllText($hostScript, $shText, (New-Object System.Text.UTF8Encoding($false)))
    Invoke-Compose -Project $Project -EnvFile $EnvFile cp $hostScript 'db:/tmp/nidus-migrate.sh'

    # Step 1: the source preflight. Reads only; this PC is not touched.
    Write-Output 'Step 1: checking the source. Nothing is written to this PC.'
    $pre = Invoke-MigratePhase 'preflight'
    Assert-PhaseOk $pre 'preflight'
    $version = @(Get-Records $pre 'PRE' | Where-Object { $_ -like 'PRE|version|*' })[0].Split('|')[2]
    $tlsState = @(Get-Records $pre 'PRE' | Where-Object { $_ -like 'PRE|tls|*' })[0].Split('|')[2]
    Write-Output ("Source: PostgreSQL $version, TLS $tlsState, sslmode $sslmode.")
    $countRows = @(Get-Records $pre 'PRE' | Where-Object { $_ -like 'PRE|count|*' } | ForEach-Object {
        $p = $_.Split('|')
        [pscustomobject]@{ Table = $p[2]; Rows = [long]$p[3] }
    })
    $countRows | Format-Table -AutoSize | Out-String -Width 200 | Write-Output
    $cal = @(Get-Records $pre 'PRE' | Where-Object { $_ -like 'PRE|calendar|*' })[0].Split('|')
    $households = [long](@($countRows | Where-Object { $_.Table -eq 'public.households' })[0].Rows)
    if ($households -lt 1) { throw 'Refused: the source has no household. Nothing was written to this PC.' }
    if ([long]$cal[2] -ne [long]$cal[3]) {
        throw ('Refused: ' + ([long]$cal[2] - [long]$cal[3]) + ' of ' + $cal[2] + ' calendar secrets do not decrypt on the source. Nothing was written to this PC.')
    }
    Write-Output ("Preflight passed: $($countRows.Count) tables readable, $households household(s), $($cal[2]) calendar secret(s) decrypt. Nothing has been written.")

    if (-not $ReportOnly) {
        # Step 2: this PC must be empty, and no migration may be pending.
        Write-Output 'Step 2: checking this PC is empty and every migration is applied.'
        $state = Invoke-MigratePhase 'state'
        Assert-PhaseOk $state 'state'
        $hhHere = [long](@(Get-Records $state 'STATE' | Where-Object { $_ -like 'STATE|households|*' })[0].Split('|')[2])
        $authHere = [long](@(Get-Records $state 'STATE' | Where-Object { $_ -like 'STATE|auth_users|*' })[0].Split('|')[2])
        if ($hhHere -ne 0 -or $authHere -ne 0) {
            throw "Refused: this PC's database already has $hhHere households and $authHere sign-in accounts. This script only loads into an empty database. Nothing was changed."
        }
        $pending = @(Get-PendingMigrations -Project $Project -EnvFile $EnvFile)
        if ($pending.Count -gt 0) {
            throw ('Refused: ' + $pending.Count + ' migration(s) are not applied to this PC''s database yet (' + ($pending -join ', ') + '). Apply them first, then run this again.')
        }

        # Step 3: column drift. The copy names the source's columns, so this PC must have each of them.
        Write-Output 'Step 3: comparing the auth.users and auth.identities columns.'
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
            throw ('Refused: the source has columns this PC does not: ' + ($missing -join ', ') + '. Nothing was copied.')
        }
        $genMismatch = @($srcCols.Keys | Where-Object { ($srcCols[$_] -eq 's') -ne ($tgtCols[$_] -eq 's') } | Sort-Object)
        if ($genMismatch.Count -gt 0) {
            throw ('Refused: these columns are generated on one side only: ' + ($genMismatch -join ', ') + '. Nothing was copied.')
        }
        $extra = @($tgtCols.Keys | Where-Object { -not $srcCols.ContainsKey($_) } | Sort-Object)
        if ($extra.Count -gt 0) { Write-Output ('Note: this PC has columns the source lacks, left at their defaults: ' + ($extra -join ', ')) }

        # Step 4: the rows, the calendar secrets and the cron secrets, in one transaction.
        Write-Output 'Step 4: copying the rows, the calendar secrets and the cron secrets in one transaction.'
        $load = Invoke-MigratePhase 'load'
        Assert-PhaseOk $load 'load'
        $copyTaken = @(Get-Records $load 'COPY' | Where-Object { $_ -like 'COPY|taken|*' })[0].Split('|')[2]
        Write-Output ("Copy taken at $copyTaken UTC (the source's clock).")
        foreach ($r in (Get-Records $load 'VAULT')) { Write-Output ('Calendar secrets copied: ' + $r.Split('|')[2]) }
    }

    # Step 5: the report.
    Write-Output 'Step 5: the report.'
    if ($ReportOnly) { Write-Output "Copy time: not recorded by -ReportOnly; the load step of the run that copied printed it." }
    $report = Invoke-MigratePhase 'report'
    Assert-PhaseOk $report 'report'
    $problems = New-Object System.Collections.Generic.List[string]
    $notes = New-Object System.Collections.Generic.List[string]
    $rowsRec = @(Get-Records $report 'TABLE')
    $names = @($rowsRec | ForEach-Object { $_.Split('|')[1] })
    foreach ($req in @('public.households', 'auth.users', 'auth.identities', 'public.native_events', 'public.synced_events')) {
        if ($names -notcontains $req) { $problems.Add("the report has no row for $req") }
    }
    $rows = @()
    foreach ($r in $rowsRec) {
        $p = $r.Split('|')
        $name = $p[1]
        $sc = [long]$p[2]
        $tc = [long]$p[3]
        $sum = '-'
        $result = 'match'
        if ($name -eq 'public.households' -and $sc -lt 1) { $problems.Add('the source has no household') }
        if ($name -eq 'public.push_subscriptions' -or $name -eq 'public.push_deliveries') {
            $result = 'left out on purpose'
        } else {
            $countDiff = ($sc -ne $tc)
            $sumDiff = $false
            if ($p[4] -ne '' -or $p[5] -ne '') {
                if ($p[4] -eq $p[5]) { $sum = $p[5].Substring(0, 12) + ' same' } else { $sum = 'DIFFERS'; $sumDiff = $true }
            }
            if ($name -eq 'public.synced_events') {
                if ($countDiff -or $sumDiff) {
                    $result = 'NOTE'
                    $notes.Add('calendar sync wrote on the old side after the copy; it syncs again here.')
                }
            } elseif ($countDiff -or $sumDiff) {
                $result = 'MISMATCH'
                $problems.Add("$name differs: source $sc rows, this PC $tc rows" + $(if ($sumDiff) { ', checksum differs' } else { '' }))
            }
        }
        $rows += [pscustomobject]@{ Table = $name; Source = $sc; ThisPc = $tc; Checksum = $sum; Result = $result }
    }
    $rows | Format-Table -AutoSize | Out-String -Width 200 | Write-Output

    $vals = @(Get-Records $report 'VAULT' | Where-Object { $_ -like 'VAULT|values|*' })[0].Split('|')[2]
    $vc = @(Get-Records $report 'VAULT' | Where-Object { $_ -like 'VAULT|counts|*' })[0].Split('|')
    if ($vals -ne 'match') { $problems.Add('the calendar secret values differ between the source and this PC') }
    if ([long]$vc[2] -ne [long]$vc[3] -or [long]$vc[3] -ne [long]$vc[4]) {
        $problems.Add("calendar accounts: source $($vc[2]), this PC $($vc[3]), with a secret that decrypts $($vc[4])")
    }
    Write-Output ("Calendar secrets: $vals; accounts on this PC $($vc[3]) of $($vc[2]) on the source, $($vc[4]) with a secret that decrypts.")
    foreach ($r in (Get-Records $report 'NAMED')) {
        $p = $r.Split('|')
        $ok = ($p[2] -eq '1' -and $p[3] -eq $expectedNamed[$p[1]])
        if (-not $ok) { $problems.Add("named Vault secret $($p[1]) is missing or does not hold the value in deploy/.env") }
        Write-Output ('Named secret ' + $p[1] + ': ' + $(if ($ok) { 'present, matches deploy/.env' } else { 'NOT OK' }))
    }
    foreach ($n in $notes) { Write-Output ('NOTE: ' + $n) }

    if ($problems.Count -gt 0) {
        Write-Output 'The report does not match:'
        $problems | ForEach-Object { Write-Output ('  ' + $_) }
        $exitCode = 1
    } elseif ($notes.Count -gt 0) {
        Write-Output 'Every count and value matches, apart from the note above. The data is on this PC.'
        $exitCode = 0
    } else {
        Write-Output 'Every count and value matches. The data is on this PC.'
        $exitCode = 0
    }
} catch {
    Write-Output ('Stopped: ' + (Hide-Secrets $_.Exception.Message))
    $exitCode = 1
} finally {
    foreach ($n in $allEnvNames) { Remove-Item -Path "Env:$n" -ErrorAction SilentlyContinue }
    if ($hostScript) { Remove-Item -LiteralPath $hostScript -ErrorAction SilentlyContinue }
    try {
        Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T -u root db rm -rf /tmp/nidus-migrate /tmp/nidus-migrate.sh | Out-Null
        $left = @(Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T -u root db sh -c 'if [ -e /tmp/nidus-migrate ] || [ -e /tmp/nidus-migrate.sh ]; then echo PRESENT; else echo GONE; fi')
        if (($left -join '') -match 'GONE') {
            Write-Output 'The temporary directory in the database container is gone.'
        } else {
            Write-Output 'The temporary directory in the database container is still there. Remove /tmp/nidus-migrate by hand.'
            $exitCode = 1
        }
    } catch {
        Write-Output 'The temporary directory in the database container could not be checked or removed.'
        $exitCode = 1
    }
}
exit $exitCode
