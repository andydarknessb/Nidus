# Registers the Windows task that runs deploy/backup.ps1 every day at 03:30 (spec 0021, Task 4). Windows PowerShell 5.1.
# Replaces a task of the same name. The task runs as the current user while that user is signed in, which the PC
# does by itself after a restart (docs/production.md, section 10).
#   powershell -ExecutionPolicy Bypass -File deploy/install-tasks.ps1 [-TaskName 'Nidus backup'] [-Project nidus-prod] [-EnvFile <path>]

param(
    [string]$TaskName = 'Nidus backup',
    [string]$Project,
    [string]$EnvFile
)

$ErrorActionPreference = 'Stop'
$backup = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot 'backup.ps1')).Path
$repo = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name

$arguments = "-ExecutionPolicy Bypass -File `"$backup`""
if ($Project) { $arguments += " -Project $Project" }
if ($EnvFile) { $arguments += " -EnvFile `"$((Resolve-Path -LiteralPath $EnvFile).Path)`"" }

$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments -WorkingDirectory $repo
$trigger = New-ScheduledTaskTrigger -Daily -At '03:30'
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
# A run that starts before Docker Desktop is ready exits 1 and is tried again 10 minutes later, up to 3 times.
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 10) -ExecutionTimeLimit (New-TimeSpan -Hours 1)
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description 'Nidus: nightly database backup (deploy/backup.ps1).' -Force | Out-Null
Write-Output "Registered '$TaskName': daily at 03:30 as $user, running powershell.exe $arguments"
