# Registers (or replaces) a Windows scheduled task that runs updateDeployment.ps1 every few minutes,
# so the harvester deploys each new green build of its branch by itself.
#
# Run this on the harvester machine, signed in as the user the harvester runs as, from the folder
# that holds the deploy scripts. The task runs as that user and only while that user is signed in:
# the harvester runs Bloom.exe, whose WebView2 needs that user's desktop session, and the
# harvester's environment variables are set per user.
param (
    [Parameter(Mandatory)]
    [ValidateSet('dev', 'prod')]
    [string]$environment,

    [ValidateRange(1, 1440)]
    [int]$intervalMinutes = 10
)

$ErrorActionPreference = "Stop"

$taskName = "Bloom Harvester auto-deploy ($environment)"
$updateScript = Join-Path $PSScriptRoot "updateDeployment.ps1"
If (-not (Test-Path -Path $updateScript -PathType Leaf)) {
    throw "Cannot find $updateScript"
}
$userId = "$($env:USERDOMAIN)\$($env:USERNAME)"

$action = New-ScheduledTaskAction -Execute "powershell.exe" -WorkingDirectory $PSScriptRoot `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$updateScript`" -environment $environment"

# Leaving out -RepetitionDuration repeats indefinitely.
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $intervalMinutes)

# Interactive = "Run only when user is logged on"; no password is stored.
$principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited

# Processes a task starts inherit its priority, and the default (7) is below normal,
# so use 4 (normal) for the harvester that updateDeployment.ps1 starts.
# IgnoreNew: a deploy that is still waiting for Bloom to finish a book is not run twice.
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -Priority 4 -ExecutionTimeLimit (New-TimeSpan -Hours 1) `
    -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
    -Description "Runs $updateScript -environment $environment every $intervalMinutes minutes. It deploys only when a new harvester.zip has been published, and reports to Application Insights." `
    -Force | Out-Null

Write-Host "Registered scheduled task '$taskName' to run every $intervalMinutes minutes as $userId while that user is signed in."
Write-Host "To remove it: Unregister-ScheduledTask -TaskName '$taskName'"
