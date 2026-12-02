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

function Read-DeployLines {
    # Every line of a .env file, read the way the scripts read it. A blank line or a comment is skipped. A KEY=value line
    # is plain when it starts at column 0 with a letter-led name: -match ignores case, and compose on Windows reads a
    # name in any case the same way, so the scripts and the containers agree. Any other line comes back with a problem,
    # and its key when one can be read. Values are never printed.
    param([string]$Path)
    $number = 0
    foreach ($line in [System.IO.File]::ReadAllLines((Resolve-DeployPath $Path))) {
        $number++
        if ($line -match '^\s*$' -or $line -match '^\s*#') { continue }
        if ($line -match '^([A-Z][A-Z0-9_]*)=(.*)$') {
            [pscustomobject]@{ Number = $number; Key = $Matches[1]; Raw = $Matches[2]; Problem = $null }
            continue
        }
        $name = ''
        if ($line -match '^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=') { $name = $Matches[1] }
        [pscustomobject]@{ Number = $number; Key = $name; Raw = $null; Problem = 'not a plain KEY=value line at column 0' }
    }
}

function Get-DeployRawValues {
    # The text after = for each plain KEY= line, exactly as written. A key set twice takes its last line here, as compose
    # does; Read-DeployEnv refuses a repeated key before any caller uses the value.
    param([string]$Path)
    $result = @{}
    foreach ($entry in (Read-DeployLines -Path $Path)) {
        if ($null -eq $entry.Problem) { $result[$entry.Key] = $entry.Raw }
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
    # Why docker compose would read this raw value differently from the scripts, or nothing. Compose trims whitespace at
    # the ends, cuts an unquoted value at a " #", expands $ outside single quotes, reads escapes inside double quotes,
    # and fails on an unclosed quote (checked against real containers). A value that needs any of that is refused.
    param([string]$Raw)
    if ($Raw -match '^\s|\s$') { return 'starts or ends with whitespace' }
    $single = $Raw.Length -ge 2 -and $Raw[0] -eq "'" -and $Raw[-1] -eq "'"
    $double = $Raw.Length -ge 2 -and $Raw[0] -eq '"' -and $Raw[-1] -eq '"'
    $inner = if ($Raw.Length -ge 2) { $Raw.Substring(1, $Raw.Length - 2) } else { '' }
    if (-not $single) {
        if ($Raw.Contains('$')) { return 'has a $ outside single quotes' }
        if ($Raw -match '\s#') { return 'has a # after whitespace outside quotes' }
    }
    if ($double -and $inner -match '[\\"]') { return 'has a backslash or a double quote inside double quotes' }
    if ($single -and $inner.Contains("'")) { return 'has a single quote inside single quotes' }
    if ($single -and $inner -match '\\$') { return 'ends with a backslash inside single quotes' }
    if (-not $single -and -not $double -and $Raw -match '^["'']') { return 'starts with a quote it does not end with' }
    return $null
}

function Read-DeployEnv {
    # Returns deploy/.env as a hashtable. Throws, naming the keys and lines (never a value), when a key listed in
    # .env.example is missing or empty (except the optional keys), when a line is not a plain KEY=value line at column 0,
    # when a key is set twice, or when a value would be read differently by docker compose than by these scripts.
    param([string]$Path = (Join-Path $script:DeployDir '.env'))
    $Path = Resolve-DeployPath $Path
    if (-not (Test-Path -LiteralPath $Path)) { throw "No $Path. Copy deploy/.env.example to deploy/.env and fill it in." }
    $example = Get-DeployFileKeys -Path (Join-Path $script:DeployDir '.env.example')
    $values = Get-DeployFileKeys -Path $Path
    $lines = @(Read-DeployLines -Path $Path)
    $plain = @($lines | Where-Object { $null -eq $_.Problem })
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
    # A line compose reads differently from these scripts, named by line number and key, never by value.
    foreach ($entry in $lines) {
        if ($null -ne $entry.Problem) {
            $where = if ($entry.Key) { "line $($entry.Number) $($entry.Key)" } else { "line $($entry.Number)" }
            $problems += "$where ($($entry.Problem))"
        }
    }
    # A key set twice is refused. The scripts would take the last line, as compose does, but the file does not say which was meant.
    foreach ($group in @($plain | Group-Object Key | Where-Object { $_.Count -gt 1 })) {
        $numbers = @($group.Group | ForEach-Object { $_.Number }) -join ' and '
        $problems += "$($group.Name) (set twice, on lines $numbers)"
    }
    $valueProblemKeys = @{}
    foreach ($entry in $plain) {
        $reason = Get-DeployValueProblem -Raw $entry.Raw
        if ($reason) {
            $problems += "$($entry.Key) ($reason)"
            $valueProblemKeys[$entry.Key] = $true
        }
    }
    # POSTGRES_PASSWORD goes inside database addresses, where @ / : # ? would break them, so it must be letters and digits only.
    $password = $values['POSTGRES_PASSWORD']
    if ($password -and -not $valueProblemKeys.ContainsKey('POSTGRES_PASSWORD') -and $password -notmatch '^[A-Za-z0-9]+$') {
        $problems += 'POSTGRES_PASSWORD (must be letters and digits only)'
    }
    if ($problems.Count -gt 0) {
        throw ('deploy/.env is incomplete/unsafe: ' + (($problems | Sort-Object) -join ', '))
    }
    return $values
}

function Get-ComposeInvocation {
    # The docker arguments for one compose call. -Project and -EnvFile are taken out wherever they appear; every other
    # argument reaches compose unchanged and in order. No param block on purpose: the caller passes its own arguments
    # as one array, so -d, -v, -e and -p are never bound here.
    param([object[]]$Arguments)
    $project = 'nidus-prod'
    $envFile = Join-Path $script:DeployDir '.env'
    $rest = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $Arguments.Count; $i++) {
        $arg = [string]$Arguments[$i]
        if ($arg -ieq '-Project' -or $arg -ieq '-EnvFile') {
            if ($i + 1 -ge $Arguments.Count) { throw "$arg needs a value." }
            if ($arg -ieq '-Project') { $project = [string]$Arguments[$i + 1] } else { $envFile = Resolve-DeployPath ([string]$Arguments[$i + 1]) }
            $i++
            continue
        }
        $rest.Add($arg)
    }
    # The subcommand only, for an error: arguments can carry a password, so they are never printed.
    $subcommand = ''
    foreach ($arg in $rest) { if (-not $arg.StartsWith('-')) { $subcommand = $arg; break } }
    $compose = Join-Path $script:DeployDir 'docker-compose.yml'
    return [pscustomobject]@{
        Args = @('compose', '-p', $project, '--env-file', $envFile, '-f', $compose) + $rest.ToArray()
        Subcommand = $subcommand
    }
}

function Invoke-Compose {
    # Runs docker compose for the production stack. Output goes to the pipeline; a non-zero exit throws.
    # No param block on purpose: an advanced function would take -v, -d, -e and -p as its own switches.
    $invocation = Get-ComposeInvocation -Arguments $args
    & docker @($invocation.Args)
    if ($LASTEXITCODE -ne 0) {
        throw "docker compose $($invocation.Subcommand) failed with exit code $LASTEXITCODE"
    }
}

function Invoke-ComposeCapture {
    # Runs docker compose and returns its exit code and every output line, errors included. It does not throw on a
    # failure, so the caller can report the reason itself.
    $invocation = Get-ComposeInvocation -Arguments $args
    $ErrorActionPreference = 'Continue'
    $lines = @(& docker @($invocation.Args) 2>&1 | ForEach-Object { "$_" })
    return [pscustomobject]@{ Code = $LASTEXITCODE; Lines = $lines }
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
