# Deploys Nidus to this PC (spec 0021). In order: checks the target and the source; reads deploy/.env; installs packages;
# builds the app for the production address; starts the stack; checks deploy/Caddyfile with the running caddy (copied in,
# validated, reloaded); checks and pushes migrations; mirrors the site, then the functions; restarts the functions; waits
# for them; checks the served app; runs the smoke check. A bad Caddyfile stops the deploy before any migration, copy or
# restart. Stops at the first failure. Run it with: pnpm deploy:prod [-AllowDirty] [-SkipMigrations]
param(
    [string]$Project = 'nidus-prod',
    [string]$EnvFile = (Join-Path $PSScriptRoot '.env'),
    [switch]$AllowDirty,
    [switch]$SkipMigrations
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib.ps1')

$repo = Split-Path -Parent $PSScriptRoot
# Native commands and the .NET file calls read the process directory, not PowerShell's location: set both.
[Environment]::CurrentDirectory = $repo
Set-Location -LiteralPath $repo
$EnvFile = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($EnvFile)
$volumes = Join-Path $PSScriptRoot 'volumes'
$functionsSource = Join-Path $repo 'supabase\functions'
$functionsTarget = Join-Path $volumes 'functions'

function Write-Step {
    param([string]$Text)
    Write-Host ''
    Write-Host "== $Text"
}

function ConvertTo-WindowsPath {
    # Docker reports a host folder as a Windows path (E:\...). Its other forms are mapped to the drive letter too.
    param([string]$Path)
    $p = $Path.Trim() -replace '/', '\'
    if ($p -match '^\\(?:run\\desktop\\mnt\\host|host_mnt|mnt)\\([A-Za-z])(\\.*)?$') { $p = $Matches[1] + ':' + [string]$Matches[2] }
    if ($p -match '^([A-Za-z]):(.*)$') { $p = $Matches[1].ToUpperInvariant() + ':' + $Matches[2] }
    return $p.TrimEnd('\')
}

function ConvertTo-ComparablePath {
    # Drive letter and path, compared case-insensitively.
    param([string]$Path)
    return (ConvertTo-WindowsPath $Path).ToLowerInvariant()
}

function Invoke-Git {
    # A git call whose failure is an answer, not an error: returns the exit code and the output lines.
    param([string[]]$GitArgs)
    $ErrorActionPreference = 'Continue'
    $lines = @(& git -C $repo @GitArgs 2>$null)
    return [pscustomobject]@{ Code = $LASTEXITCODE; Lines = $lines }
}

function Invoke-SupabaseDb {
    # Runs the Supabase CLI against the production database. The password goes in PGPASSWORD, which the CLI reads in its
    # child process, so it is on no command line. Every output line is still scrubbed of it, as a second guard.
    param([string]$Password, [string]$Port, [string[]]$Arguments)
    $dbUrl = "postgresql://postgres@127.0.0.1:$Port/postgres?sslmode=disable"
    $ErrorActionPreference = 'Continue'
    $env:PGPASSWORD = $Password
    try {
        $lines = @(& corepack pnpm exec supabase db push --agent no --db-url $dbUrl @Arguments 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
    } finally {
        Remove-Item -LiteralPath Env:PGPASSWORD -ErrorAction SilentlyContinue
    }
    $scrubbed = @($lines | ForEach-Object { $_ -replace [regex]::Escape($Password), '***' })
    $scrubbed | ForEach-Object { Write-Host $_ }
    return [pscustomobject]@{ Code = $code; Lines = $scrubbed }
}

function Get-CaddyReason {
    # Caddy's own reason for a failure, from its output. Caddy logs JSON lines: an error line gives its msg, and "msg: error"
    # when it has an error field too. A line that is not JSON is taken as text. A bare JSON value (a number, a string) is
    # not an object, so it is skipped. Caddy's output carries no secret.
    param([string[]]$Lines)
    $reason = ''
    foreach ($line in $Lines) {
        $text = ([string]$line).Trim()
        if (-not $text) { continue }
        $entry = $null
        $isJson = $true
        try { $entry = $text | ConvertFrom-Json } catch { $isJson = $false }
        if (-not $isJson) { $reason = $text; continue }
        if ($entry -is [pscustomobject] -and $entry.level -eq 'error' -and $entry.msg) {
            $reason = [string]$entry.msg
            if ($entry.error) { $reason = "$($entry.msg): $($entry.error)" }
        }
    }
    if (-not $reason) { $reason = 'Caddy printed no reason' }
    return $reason
}

# 1. The target. Production is the main checkout's own project; a linked worktree never deploys it.
$gitDir = [IO.Path]::GetFullPath((Invoke-Git @('rev-parse', '--absolute-git-dir')).Lines[0])
$commonDir = [IO.Path]::GetFullPath([IO.Path]::Combine($repo, (Invoke-Git @('rev-parse', '--git-common-dir')).Lines[0]))
$isMainCheckout = $gitDir -ieq $commonDir
$productionEnv = [IO.Path]::GetFullPath((Join-Path $repo 'deploy\.env'))
if ($isMainCheckout) {
    if ($Project -cne 'nidus-prod') {
        throw "This is the main checkout, which deploys only the project nidus-prod, not '$Project'. Nothing was changed."
    }
    if ([IO.Path]::GetFullPath($EnvFile) -ine $productionEnv) {
        throw "This is the main checkout, which reads $productionEnv, not $EnvFile. Nothing was changed."
    }
} elseif ($Project -ieq 'nidus-prod') {
    throw 'Production is deployed from the main checkout only. Nothing was changed.'
}

Write-Step 'Reading deploy/.env'
$values = Read-DeployEnv -Path $EnvFile
$publicUrl = $values['PUBLIC_URL']
if ($publicUrl -notmatch '^https?://[^/]+$') {
    throw 'The key PUBLIC_URL must be an address with no path and no trailing slash, such as https://nidus.example.com. Nothing was changed.'
}
if ($Project -ieq 'nidus-prod' -and $publicUrl -notmatch '^https://') {
    throw 'The key PUBLIC_URL must be https for the project nidus-prod. Nothing was changed.'
}

Write-Step 'Checking this checkout is the one the stack runs from'
# A bind mount points at the folder the stack was started from. Deploying from another folder would repoint it, so refuse.
$siteFolder = [IO.Path]::GetFullPath((Join-Path $volumes 'site'))
$caddyIds = @(Invoke-Compose -Project $Project -EnvFile $EnvFile ps --all --quiet caddy | Where-Object { $_ })
if ($caddyIds.Count -eq 0) {
    Write-Host "The project $Project has no caddy container yet, so there is no mount to compare."
} else {
    $inspect = docker inspect $caddyIds[0]
    if ($LASTEXITCODE -ne 0) { throw "docker inspect could not read the caddy container of $Project. Nothing was changed." }
    $served = @(($inspect | ConvertFrom-Json)[0].Mounts | Where-Object { $_.Destination -eq '/srv/site' })
    if ($served.Count -eq 0) { throw "The caddy container of $Project has no mount at /srv/site. Nothing was changed." }
    $servedSource = [string]$served[0].Source
    if ((ConvertTo-ComparablePath $servedSource) -ne (ConvertTo-ComparablePath $siteFolder)) {
        $stackFolder = ConvertTo-WindowsPath $servedSource
        if ($stackFolder.EndsWith('\deploy\volumes\site', [StringComparison]::OrdinalIgnoreCase)) {
            $stackFolder = $stackFolder.Substring(0, $stackFolder.Length - '\deploy\volumes\site'.Length)
        }
        throw "Production runs from $stackFolder. Deploy from there. Nothing was changed."
    }
    Write-Host 'The running stack mounts this checkout.'
}

Write-Step 'Checking the source being deployed'
$branch = (Invoke-Git @('rev-parse', '--abbrev-ref', 'HEAD')).Lines[0]
$commit = (Invoke-Git @('rev-parse', '--short', 'HEAD')).Lines[0]
Write-Host "Deploying branch $branch at commit $commit."
if ($branch -ne 'master') {
    Write-Warning "The branch is $branch, not master."
}
$behind = Invoke-Git @('rev-list', '--count', 'HEAD..origin/master')
if ($behind.Code -ne 0) {
    Write-Warning 'origin/master is not known to this checkout, so it cannot be compared. Nothing was fetched.'
} elseif ([int]$behind.Lines[0] -gt 0) {
    Write-Warning "origin/master has $($behind.Lines[0]) commit(s) this branch does not have. Nothing was fetched."
}
$tracked = @((Invoke-Git @('status', '--porcelain', '--untracked-files=no')).Lines)
$untracked = @((Invoke-Git @('status', '--porcelain', '--', 'src', 'public', 'supabase')).Lines | Where-Object { $_ -like '?? *' })
if (($tracked.Count -gt 0 -or $untracked.Count -gt 0) -and -not $AllowDirty) {
    $tracked + $untracked | ForEach-Object { Write-Host $_ }
    throw 'The tree has changes listed above (modified tracked files, or untracked files under src, public or supabase). Commit or stash them, or run again with -AllowDirty. Nothing was changed.'
}
if ($tracked.Count -gt 0 -or $untracked.Count -gt 0) {
    Write-Warning 'Deploying with changes that are not committed (-AllowDirty).'
}

Write-Step 'Installing dependencies from the lockfile'
& corepack pnpm install --frozen-lockfile
if ($LASTEXITCODE -ne 0) { throw 'pnpm install --frozen-lockfile failed. Nothing was changed.' }

Write-Step 'Checking the functions can be merged into one import map'
# A folder named main is the runner's own router, so a function may not take that name.
if (Test-Path -LiteralPath (Join-Path $functionsSource 'main')) {
    throw 'supabase/functions has a folder named main, which the runner reserves for its router. Nothing was changed.'
}
# Built to a temporary file first: a failure here stops before anything the server uses is touched.
$mapTemp = Join-Path ([IO.Path]::GetTempPath()) ('nidus-import-map-' + [guid]::NewGuid().ToString('N') + '.jsonc')
& node (Join-Path $PSScriptRoot 'import-map.mjs') $functionsSource $mapTemp
if ($LASTEXITCODE -ne 0) {
    Remove-Item -LiteralPath $mapTemp -ErrorAction SilentlyContinue
    throw 'The functions could not be merged into one import map. Nothing was changed.'
}

try {
Write-Step "Building the app for $publicUrl"
$env:VITE_SUPABASE_URL = $publicUrl
$env:VITE_SUPABASE_ANON_KEY = $values['ANON_KEY']
& corepack pnpm build
if ($LASTEXITCODE -ne 0) { throw 'pnpm build failed. Nothing was changed.' }

Write-Step 'Checking the build carries the production address, not the test stack'
$indexPath = Join-Path $repo 'dist\index.html'
$assets = @(Get-ChildItem -LiteralPath (Join-Path $repo 'dist\assets') -Recurse -File)
if ($assets.Count -eq 0) { throw 'The build left no files under dist/assets. Nothing was changed.' }
if (@($assets | Select-String -SimpleMatch -Pattern '127.0.0.1:54321' -List).Count -gt 0) {
    throw 'The build carries the test stack address (127.0.0.1:54321). Nothing was changed.'
}
if (@($assets | Select-String -SimpleMatch -Pattern $publicUrl -List).Count -eq 0) {
    throw "The build does not carry $publicUrl. Nothing was changed."
}

Write-Step 'Starting the stack, so the database is up for the migration check'
Invoke-Compose -Project $Project -EnvFile $EnvFile up --detach --wait

Write-Step 'Checking deploy/Caddyfile with the running caddy, before any migration, copy or restart'
# The file is copied into the container, so the check and the reload read the same bytes. A bad file stops the deploy here.
$caddyfile = Join-Path $PSScriptRoot 'Caddyfile'
# The ending of every Caddy failure: Caddy may not be running at all, so the settings it keeps are not promised.
$caddyNoChange = 'Nothing else was changed. If Caddy was running, it is still using its previous settings, so fix or revert deploy/Caddyfile before Caddy or the PC restarts, because a restart reads the file on disk.'
$copy = Invoke-ComposeCapture -Project $Project -EnvFile $EnvFile cp $caddyfile 'caddy:/tmp/Caddyfile'
if ($copy.Code -ne 0) {
    throw "Copying deploy/Caddyfile into the caddy container failed: $(Get-CaddyReason -Lines $copy.Lines). $caddyNoChange"
}
$validate = Invoke-ComposeCapture -Project $Project -EnvFile $EnvFile exec -T caddy caddy validate --config /tmp/Caddyfile --adapter caddyfile
if ($validate.Code -ne 0) {
    throw "Caddy could not validate deploy/Caddyfile: $(Get-CaddyReason -Lines $validate.Lines). $caddyNoChange"
}
$reload = Invoke-ComposeCapture -Project $Project -EnvFile $EnvFile exec -T caddy caddy reload --config /tmp/Caddyfile --adapter caddyfile
if ($reload.Code -ne 0) {
    throw "Caddy could not load deploy/Caddyfile: $(Get-CaddyReason -Lines $reload.Lines). $caddyNoChange"
}
Write-Host 'Caddy validated deploy/Caddyfile and reloaded it.'

if ($SkipMigrations) {
    Write-Step 'Skipping migrations (-SkipMigrations)'
} else {
    Write-Step 'Checking for migrations the production database does not have'
    $password = $values['POSTGRES_PASSWORD']
    $port = $values['DB_PORT']
    $plan = Invoke-SupabaseDb -Password $password -Port $port -Arguments @('--dry-run')
    if ($plan.Code -ne 0) { throw "The migration check failed (exit code $($plan.Code)). Nothing else was changed: nothing was pushed or copied. If deploy/Caddyfile changed, Caddy already has the new file." }
    $planText = $plan.Lines -join "`n"
    if ($planText -match 'Would push these migrations') {
        Write-Host ''
        Write-Host 'These migrations are not on the production database yet:'
        $pending = @($plan.Lines | Where-Object { $_ -match '\.sql\s*$' })
        $pending | ForEach-Object { Write-Host $_ }
        $answer = Read-Host 'Push these to production? (y/n)'
        if ($answer -notmatch '^[yY]') {
            throw 'Not pushed. Nothing else was changed: the migrations are not on the database, and the site and functions are as they were. If deploy/Caddyfile changed, Caddy already has the new file.'
        }
        Write-Step 'Pushing the migrations'
        $push = Invoke-SupabaseDb -Password $password -Port $port -Arguments @('--yes')
        if ($push.Code -ne 0) {
            throw "The migration push failed (exit code $($push.Code)). Earlier migrations in the batch may have been applied. Nothing else was changed: the site and functions were not copied or restarted. If deploy/Caddyfile changed, Caddy already has the new file."
        }
    } elseif ($planText -match 'up to date') {
        Write-Host 'No migrations are pending.'
    } else {
        throw 'The migration plan could not be read. Nothing else was changed: nothing was pushed or copied. If deploy/Caddyfile changed, Caddy already has the new file.'
    }
}

Write-Step 'Mirroring the built app into deploy/volumes/site, in two passes'
# Pass one copies the new hashed files and leaves the old page in place, so the old page still works while they arrive.
# Pass two copies the new index.html and sw.js and then purges the old assets. robocopy exits 0 to 7 on success.
$live = Join-Path $volumes 'site'
& robocopy (Join-Path $repo 'dist') $live /E /XF index.html sw.js /R:2 /W:1 /NP
if ($LASTEXITCODE -ge 8) {
    throw "robocopy could not copy the new files into $live (exit code $LASTEXITCODE). The site folder may be half-copied; running the deploy again repairs it. The migrations are already on the database. The functions were not copied and nothing was restarted. If deploy/Caddyfile changed, Caddy already has the new file."
}
& robocopy (Join-Path $repo 'dist') $live /MIR /R:2 /W:1 /NP
if ($LASTEXITCODE -ge 8) {
    throw "robocopy could not finish mirroring the site into $live (exit code $LASTEXITCODE). The site folder may be half-copied; running the deploy again repairs it. The migrations are already on the database. The functions were not copied and nothing was restarted. If deploy/Caddyfile changed, Caddy already has the new file."
}

Write-Step 'Mirroring the functions into the runner, then installing the import map'
# /XD main keeps the runner's own router; /XF keeps the merged map and stops per-function maps being copied.
& robocopy $functionsSource $functionsTarget /MIR /XD main /XF deno.json deno.jsonc /R:2 /W:1 /NP
if ($LASTEXITCODE -ge 8) {
    throw "robocopy could not mirror supabase/functions (exit code $LASTEXITCODE). The functions folder may be half-copied; running the deploy again repairs it. The site and the migrations are already new. Nothing else was changed: the functions were not restarted. If deploy/Caddyfile changed, Caddy already has the new file."
}
# A per-function deno.json copied by an earlier run would shadow the merged map. /XF keeps it from the purge, so remove it here.
Get-ChildItem -LiteralPath $functionsTarget -Recurse -File -Filter 'deno.json' | Remove-Item -Force
Move-Item -LiteralPath $mapTemp -Destination (Join-Path $functionsTarget 'deno.jsonc') -Force
} finally {
    # The move takes the temp map away; a failure before it leaves the temp map, and this removes it.
    Remove-Item -LiteralPath $mapTemp -Force -ErrorAction SilentlyContinue
}

Write-Step 'Restarting the functions so they load the new copies'
Invoke-Compose -Project $Project -EnvFile $EnvFile restart functions

Write-Step 'Waiting for the functions to answer (up to 60 seconds)'
$base = "http://127.0.0.1:$($values['APP_PORT'])"
$deadline = (Get-Date).AddSeconds(60)
$answered = $false
while (-not $answered -and (Get-Date) -lt $deadline) {
    try {
        $key = Invoke-WebRequest -UseBasicParsing -Uri ($base + '/functions/v1/push-notify/key') -TimeoutSec 5 -UserAgent 'nidus-deploy'
        $answered = $key.StatusCode -eq 200
    } catch {
        Start-Sleep -Seconds 2
    }
}
if (-not $answered) {
    throw 'The functions did not answer 200 within 60 seconds of the restart. The new site, migrations and functions are already in place; check the functions log.'
}

Write-Step 'Checking the served app is the one just built'
$served = Invoke-WebRequest -UseBasicParsing -Uri ($base + '/') -TimeoutSec 30 -UserAgent 'nidus-deploy'
$sha = [Security.Cryptography.SHA256]::Create()
$servedHash = [BitConverter]::ToString($sha.ComputeHash($served.RawContentStream.ToArray())) -replace '-', ''
$builtHash = (Get-FileHash -LiteralPath $indexPath -Algorithm SHA256).Hash
if ($servedHash -ne $builtHash) {
    throw 'The served app is not the one just built. Production is already running the new site, migrations and functions; check the site folder and Caddy.'
}

Write-Step 'Smoke check on the local address'
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'smoke.ps1') -BaseUrl $base -AnonKey $values['ANON_KEY']
if ($LASTEXITCODE -ne 0) {
    Write-Host 'Production is already running the new app and functions. The failed checks are listed above.'
    exit 1
}
Write-Host 'Deploy finished: every smoke check passed.'
exit 0
