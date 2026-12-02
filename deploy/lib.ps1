# Shared helpers for the PC-as-production scripts (spec 0021). Windows PowerShell 5.1.
# Dot-source it: . (Join-Path $PSScriptRoot 'lib.ps1')

$ErrorActionPreference = 'Stop'
$script:DeployDir = $PSScriptRoot

# Keys that may be present but empty in deploy/.env.
$script:OptionalDeployKeys = @('TUNNEL_TOKEN', 'ANTHROPIC_API_KEY')

function Resolve-DeployPath {
    # A relative path is taken from PowerShell's location, not the .NET process directory (which File APIs use).
    param([string]$Path)
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function Get-DeployRawValues {
    # Each uncommented KEY= line of a .env file, with the text after the = exactly as written. Values are never printed.
    param([string]$Path)
    $result = @{}
    foreach ($line in [System.IO.File]::ReadAllLines((Resolve-DeployPath $Path))) {
        if ($line -match '^([A-Z][A-Z0-9_]*)=(.*)$') { $result[$Matches[1]] = $Matches[2] }
    }
    return $result
}

function Get-DeployFileKeys {
    # The keys of Get-DeployRawValues, with one pair of matching surrounding quotes stripped: what the scripts read.
    param([string]$Path)
    $result = @{}
    foreach ($entry in (Get-DeployRawValues -Path $Path).GetEnumerator()) {
        $value = [string]$entry.Value
        if ($value.Length -ge 2 -and (($value[0] -eq '"' -and $value[-1] -eq '"') -or ($value[0] -eq "'" -and $value[-1] -eq "'"))) {
            $value = $value.Substring(1, $value.Length - 2)
        }
        $result[$entry.Key] = $value
    }
    return $result
}

function Get-DeployValueProblem {
    # Why docker compose would read this raw value differently from the scripts, or nothing. Compose trims spaces and
    # tabs at the ends, cuts an unquoted value at a " #", expands $ outside single quotes, and reads escapes inside
    # double quotes (checked against real containers). A value that needs any of that is refused, not imitated.
    param([string]$Raw)
    if ($Raw -match '^[ \t]|[ \t]$') { return 'starts or ends with a space or tab' }
    $single = $Raw.Length -ge 2 -and $Raw[0] -eq "'" -and $Raw[-1] -eq "'"
    $double = $Raw.Length -ge 2 -and $Raw[0] -eq '"' -and $Raw[-1] -eq '"'
    $inner = if ($Raw.Length -ge 2) { $Raw.Substring(1, $Raw.Length - 2) } else { '' }
    if (-not $single) {
        if ($Raw.Contains('$')) { return 'has a $ outside single quotes' }
        if ($Raw -match '[ \t]#') { return 'has a # after a space or tab outside quotes' }
    }
    if ($double -and $inner -match '[\\"]') { return 'has a backslash or a double quote inside double quotes' }
    if ($single -and $inner.Contains("'")) { return 'has a single quote inside single quotes' }
    if (-not $single -and -not $double -and $Raw -match '^["'']') { return 'starts with a quote it does not end with' }
    return $null
}

function Read-DeployEnv {
    # Returns deploy/.env as a hashtable. Throws, naming the keys (never their values), when a key
    # listed in .env.example is missing, or is empty and not one of the optional keys, or when a value would be read
    # differently by docker compose than by these scripts.
    param([string]$Path = (Join-Path $script:DeployDir '.env'))
    $Path = Resolve-DeployPath $Path
    if (-not (Test-Path -LiteralPath $Path)) { throw "No $Path. Copy deploy/.env.example to deploy/.env and fill it in." }
    $example = Get-DeployFileKeys -Path (Join-Path $script:DeployDir '.env.example')
    $values = Get-DeployFileKeys -Path $Path
    $raw = Get-DeployRawValues -Path $Path
    $problems = @()
    foreach ($key in $example.Keys) {
        if (-not $values.ContainsKey($key)) { $problems += "$key (missing)"; continue }
        if ([string]::IsNullOrEmpty($values[$key]) -and ($script:OptionalDeployKeys -notcontains $key)) {
            $problems += "$key (empty)"
        }
    }
    # The example.com values from .env.example are placeholders: a half-filled file must not deploy.
    foreach ($key in $values.Keys) {
        if ($values[$key] -match 'example\.com') { $problems += "$key (still the example.com placeholder)" }
    }
    # Compose reads some values differently from these scripts. Each such value is refused, and only this file is checked.
    foreach ($key in $raw.Keys) {
        $reason = Get-DeployValueProblem -Raw $raw[$key]
        if ($reason) { $problems += "$key ($reason)" }
    }
    if ($problems.Count -gt 0) {
        throw ('deploy/.env is incomplete/unsafe: ' + (($problems | Sort-Object) -join ', '))
    }
    return $values
}

function Invoke-Compose {
    # Runs docker compose for the production stack. No param block on purpose: an advanced function would take
    # -v, -d, -e and -p as its own switches. Only -Project and -EnvFile are taken out, wherever they appear;
    # every other argument reaches compose unchanged and in order.
    $project = 'nidus-prod'
    $envFile = Join-Path $script:DeployDir '.env'
    $rest = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $args.Count; $i++) {
        $arg = [string]$args[$i]
        if ($arg -ieq '-Project' -or $arg -ieq '-EnvFile') {
            if ($i + 1 -ge $args.Count) { throw "$arg needs a value." }
            if ($arg -ieq '-Project') { $project = [string]$args[$i + 1] } else { $envFile = Resolve-DeployPath ([string]$args[$i + 1]) }
            $i++
            continue
        }
        $rest.Add($arg)
    }
    # The subcommand only, for the error: arguments can carry a password, so they are never printed.
    $subcommand = ''
    foreach ($arg in $rest) { if (-not $arg.StartsWith('-')) { $subcommand = $arg; break } }
    $compose = Join-Path $script:DeployDir 'docker-compose.yml'
    $composeArgs = @('compose', '-p', $project, '--env-file', $envFile, '-f', $compose) + $rest.ToArray()
    & docker @composeArgs
    if ($LASTEXITCODE -ne 0) {
        throw "docker compose $subcommand failed with exit code $LASTEXITCODE"
    }
}

function Get-PendingMigrations {
    # Version prefixes (the part of each file name before its first underscore) of supabase/migrations/*.sql that the
    # target has not applied. Reads the database through docker compose, so no password is on a command line. A
    # database with no migration history table has every file pending. Returns nothing when none is pending.
    param(
        [string]$Project = 'nidus-prod',
        [string]$EnvFile = (Join-Path $script:DeployDir '.env')
    )
    $migrations = Join-Path (Split-Path -Parent $script:DeployDir) 'supabase\migrations'
    $all = @(Get-ChildItem -LiteralPath $migrations -Filter '*.sql' -File | ForEach-Object { $_.Name.Split('_')[0] })
    $applied = @()
    $historyExists = (Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db psql -U supabase_admin -X -At -c "select to_regclass('supabase_migrations.schema_migrations') is not null" postgres | Out-String).Trim()
    if ($historyExists -eq 't') {
        $applied = @(Invoke-Compose -Project $Project -EnvFile $EnvFile exec -T db psql -U supabase_admin -X -At -c 'select version from supabase_migrations.schema_migrations' postgres | ForEach-Object { $_.Trim() })
    }
    $all | Where-Object { $applied -notcontains $_ } | Sort-Object
}
