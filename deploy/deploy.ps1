# Deploys Nidus to this PC (spec 0021). Builds the app for the production address, guards the build, brings the stack
# up, pushes new migrations after a question, then copies the site and the functions and restarts the functions, and
# runs the smoke check. Migrations come before any copy: the site is served live, so a new app must never meet an old
# database. Stops at the first failure. Run it with: pnpm deploy:prod [-AllowDirty] [-SkipMigrations]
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

function Write-Step {
    param([string]$Text)
    Write-Host ''
    Write-Host "== $Text"
}

function Invoke-SupabaseDb {
    # Runs `supabase db` through pnpm exec, which does not echo the command line. The password is still
    # scrubbed from every output line here, as a second guard. Returns the scrubbed lines; throws on a non-zero exit.
    param([string]$DbUrl, [string]$Password, [string[]]$Arguments)
    $ErrorActionPreference = 'Continue'
    $lines = @(& corepack pnpm exec supabase db push --agent no --db-url $DbUrl @Arguments 2>&1 | ForEach-Object { "$_" })
    $code = $LASTEXITCODE
    $scrubbed = @($lines | ForEach-Object { $_ -replace [regex]::Escape($Password), '***' })
    $scrubbed | ForEach-Object { Write-Host $_ }
    if ($code -ne 0) { throw "supabase db push failed with exit code $code. Nothing was copied or restarted." }
    return $scrubbed
}

Write-Step 'Reading deploy/.env and checking the working tree'
$values = Read-DeployEnv -Path $EnvFile
$dirty = @(git -C $repo status --porcelain -- src public supabase)
if ($LASTEXITCODE -ne 0) { throw 'git status failed.' }
if ($dirty.Count -gt 0 -and -not $AllowDirty) {
    $dirty | ForEach-Object { Write-Host $_ }
    throw 'Commit or stash the changes above, or run again with -AllowDirty.'
}

$publicUrl = $values['PUBLIC_URL']
Write-Step "Building the app for $publicUrl"
$env:VITE_SUPABASE_URL = $publicUrl
$env:VITE_SUPABASE_ANON_KEY = $values['ANON_KEY']
& corepack pnpm build
if ($LASTEXITCODE -ne 0) { throw 'pnpm build failed. Nothing was deployed.' }

Write-Step 'Checking the build carries the production address, not the test stack'
$assets = @(Get-ChildItem -LiteralPath (Join-Path $repo 'dist\assets') -Recurse -File)
if ($assets.Count -eq 0) { throw 'The build left no files under dist/assets. Nothing was deployed.' }
if (@($assets | Select-String -SimpleMatch -Pattern '127.0.0.1:54321' -List).Count -gt 0) {
    throw 'The build carries the test stack address (127.0.0.1:54321). Nothing was deployed.'
}
if (@($assets | Select-String -SimpleMatch -Pattern $publicUrl -List).Count -eq 0) {
    throw "The build does not carry $publicUrl. Nothing was deployed."
}

Write-Step 'Starting the stack, so the database is up for the migration check'
Invoke-Compose -Project $Project -EnvFile $EnvFile up --detach --wait

if ($SkipMigrations) {
    Write-Step 'Skipping migrations (-SkipMigrations)'
} else {
    Write-Step 'Checking for migrations the production database does not have'
    $password = $values['POSTGRES_PASSWORD']
    $dbUrl = "postgresql://postgres:$password@127.0.0.1:$($values['DB_PORT'])/postgres?sslmode=disable"
    $plan = Invoke-SupabaseDb -DbUrl $dbUrl -Password $password -Arguments @('--dry-run')
    if ($plan -match 'Would push these migrations') {
        Write-Host ''
        Write-Host 'These migrations are not on the production database yet:'
        $pending = @($plan | Where-Object { $_ -match '\.sql\s*$' })
        $pending | ForEach-Object { Write-Host $_ }
        $answer = Read-Host 'Push these to production? (y/n)'
        if ($answer -notmatch '^[yY]') {
            throw 'Not pushed. Nothing was changed: the migrations are not on the database, and the site and functions are as they were.'
        }
        Write-Step 'Pushing the migrations'
        Invoke-SupabaseDb -DbUrl $dbUrl -Password $password -Arguments @('--yes') | Out-Null
    } elseif ($plan -match 'up to date') {
        Write-Host 'No migrations are pending.'
    } else {
        throw 'The migration plan could not be read. Nothing was pushed or copied.'
    }
}

Write-Step 'Mirroring the built app into deploy/volumes/site, in place'
# In place, not renamed: Caddy's bind mount stays on this folder, so the new files are served with no restart.
# robocopy exits 0 to 7 when the copy worked (1 to 7 report what changed); 8 and above is a failure.
$live = Join-Path $volumes 'site'
& robocopy (Join-Path $repo 'dist') $live /MIR /R:2 /W:1 /NP
if ($LASTEXITCODE -ge 8) { throw "robocopy could not mirror dist into $live (exit code $LASTEXITCODE). Nothing was restarted." }

Write-Step 'Copying the functions into the runner and merging their import maps'
$functionsSource = Join-Path $repo 'supabase\functions'
$functionsTarget = Join-Path $volumes 'functions'
# main/ is vendored and stays. deno.jsonc is kept until the merge reads its imports. Everything else is replaced.
Get-ChildItem -LiteralPath $functionsTarget -Force | Where-Object { $_.Name -notin @('main', 'deno.jsonc') } | Remove-Item -Recurse -Force
Get-ChildItem -LiteralPath $functionsSource -Force | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $functionsTarget -Recurse -Force }
# The runner reads a deno.json in a function's own folder in place of the merged map, so a copied one would shadow
# it: a wrong ical.js version in one stopped calendar-sync from booting. The merged deno.jsonc serves all four.
Get-ChildItem -LiteralPath $functionsTarget -Recurse -File -Filter 'deno.json' | Remove-Item -Force
& node (Join-Path $PSScriptRoot 'import-map.mjs') $functionsSource (Join-Path $functionsTarget 'deno.jsonc')
if ($LASTEXITCODE -ne 0) { throw 'The functions could not be merged into one import map. Nothing was restarted.' }

Write-Step 'Restarting the functions so they load the new copies'
Invoke-Compose -Project $Project -EnvFile $EnvFile restart functions

Write-Step 'Smoke check on the local address'
$base = "http://127.0.0.1:$($values['APP_PORT'])"
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'smoke.ps1') -BaseUrl $base -AnonKey $values['ANON_KEY']
exit $LASTEXITCODE
