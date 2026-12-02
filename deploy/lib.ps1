# Shared helpers for the PC-as-production scripts (spec 0021). Windows PowerShell 5.1.
# Dot-source it: . (Join-Path $PSScriptRoot 'lib.ps1')

$ErrorActionPreference = 'Stop'
$script:DeployDir = $PSScriptRoot

# Keys that may be present but empty in deploy/.env.
$script:OptionalDeployKeys = @('TUNNEL_TOKEN', 'ANTHROPIC_API_KEY')

function Get-DeployFileKeys {
    # Names of the uncommented KEY= lines in a .env file, with their values. Values are never printed.
    param([string]$Path)
    $result = @{}
    foreach ($line in [System.IO.File]::ReadAllLines($Path)) {
        if ($line -match '^([A-Z][A-Z0-9_]*)=(.*)$') { $result[$Matches[1]] = $Matches[2] }
    }
    return $result
}

function Read-DeployEnv {
    # Returns deploy/.env as a hashtable. Throws, naming the keys (never their values), when a key
    # listed in .env.example is missing, or is empty and not one of the optional keys.
    param([string]$Path = (Join-Path $script:DeployDir '.env'))
    if (-not (Test-Path -LiteralPath $Path)) { throw "No $Path. Copy deploy/.env.example to deploy/.env and fill it in." }
    $example = Get-DeployFileKeys -Path (Join-Path $script:DeployDir '.env.example')
    $values = Get-DeployFileKeys -Path $Path
    $problems = @()
    foreach ($key in $example.Keys) {
        if (-not $values.ContainsKey($key)) { $problems += "$key (missing)"; continue }
        if ([string]::IsNullOrEmpty($values[$key]) -and ($script:OptionalDeployKeys -notcontains $key)) {
            $problems += "$key (empty)"
        }
    }
    if ($problems.Count -gt 0) {
        throw ('deploy/.env is incomplete: ' + (($problems | Sort-Object) -join ', '))
    }
    return $values
}

function Invoke-Compose {
    # Runs docker compose for the production stack. Every unnamed argument goes to compose unchanged.
    [CmdletBinding(PositionalBinding = $false)]
    param(
        [string]$Project = 'nidus-prod',
        [string]$EnvFile = (Join-Path $script:DeployDir '.env'),
        [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
    )
    $compose = Join-Path $script:DeployDir 'docker-compose.yml'
    & docker compose -p $Project --env-file $EnvFile -f $compose @Rest
    if ($LASTEXITCODE -ne 0) {
        throw "docker compose $($Rest -join ' ') failed with exit code $LASTEXITCODE"
    }
}
