param (
    [Parameter(Mandatory)]
    [ValidateSet('dev', 'prod')]
	[string]$environment,

    [Switch]$skipDownload,

    # Deploy even if the stamp file says the latest build is already deployed.
    [Switch]$force,

    # Where the Deploy Started/Succeeded/Failed events go. Only change this to test against a local stub.
    [string]$telemetryEndpoint = "https://dc.services.visualstudio.com/v2/track"
)

# ValidateSet accepts any case; the mutex name below must be the same for a manual "Dev" run and the scheduled "dev" one.
$environment = $environment.ToLowerInvariant()

$ErrorActionPreference = "Stop"
$PSDefaultParameterValues['*:ErrorAction']='Stop'

# Windows PowerShell 5.1 may not offer TLS 1.2 by default, and GitHub requires it.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# The build to deploy comes from this repo's Build and Test GitHub Actions workflow,
# which publishes each green build of a branch to a rolling GitHub Release:
# master -> master-latest (dev), release -> release-latest (prod). Only successful
# builds replace its harvester.zip asset.
$harvestRootDir = "C:\HarvesterDev";
$releaseTag = "master-latest";
$envVarSuffix = "Dev"
If ($environment -eq "prod") {
	$harvestRootDir = "C:\Harvester";
    $releaseTag = "release-latest";
    $envVarSuffix = "Prod"
}

# The Harvester needs all of these; the per-user values are set on the harvester machine.
$appInsightsKeyVar = "BloomHarvesterAzureAppInsightsKey$($envVarSuffix)"
$envVarKeys = "BloomBooksS3Key$($envVarSuffix)", "BloomBooksS3SecretKey$($envVarSuffix)", $appInsightsKeyVar, "BloomHarvesterParseAppId$($envVarSuffix)", "BloomHarvesterS3Key$($envVarSuffix)", "BloomHarvesterS3SecretKey$($envVarSuffix)", "BloomHarvesterUserName", "BloomHarvesterUserPassword$($envVarSuffix)"

# Records which release asset is deployed, so that a scheduled run can tell there is nothing new to do.
$stampFilePath = "$($harvestRootDir)\deployedRelease.json"
$assetId = ""
$assetUpdatedAt = ""

# Currently just forget about RestartOnCrash (because it doesn't work properly when running with multiple users)
# And we are running the two harvesters under different user accounts so that they can process books simultaneously
# Instead, we'll rely on the fallback that just starts the Harvester up directly
# I haven't actually observed RestartOnCrash  helping in a case where the Harvester terminated, so i think it's ok...
# In a really bad case scneario where the Harvester somehow terminated, it will get restarted when this script is next run
$restartOnCrashPath = "C:\blahblahMadeUpPathThatDoesNotExist"
#$restartOnCrashPath = "C:\Harvester\RestartOnCrash\RestartOnCrash.exe"


$outputDir= "$($harvestRootDir)\ReleaseNext"
$currentVersionDir ="$($harvestRootDir)\Release"
$backupOfPreviousDir= "$($harvestRootDir)\ReleasePrev"

$VerbosePreference = "Continue";

# Reference a custom commandlet that allows a synchronous delete
. "$PSScriptRoot\removeFileSystemItemSynchronous.ps1"

# Per environment, so that the dev and prod deploys never share a download, even when they run the same copy of these scripts.
$downloadDir = "$($harvestRootDir)\Download"

# ConvertFrom-Json leaves ISO dates as strings in Windows PowerShell 5.1 but parses them in PowerShell 7.
function Format-UtcTime($value) {
    If ($value -is [DateTime]) { return $value.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ") }
    return [string]$value
}

# Sends an Application Insights custom event. Azure alert rules match on the event names
# (customEvents | where name == "Deploy Failed"), so don't rename them.
# This must never throw: a telemetry problem must not hide or change the deploy outcome.
function Send-DeployEvent([string]$eventName, [string]$errorMessage) {
    try {
        $instrumentationKey = [Environment]::GetEnvironmentVariable($appInsightsKeyVar)
        If ([string]::IsNullOrWhiteSpace($instrumentationKey)) {
            Write-Warning "Not sending '$eventName' to Application Insights because environment variable $appInsightsKeyVar is not set."
            return
        }
        $properties = [ordered]@{
            environment = $environment
            releaseTag = $releaseTag
            assetUpdatedAt = $assetUpdatedAt
            assetId = $assetId
            machineName = $env:COMPUTERNAME
        }
        If ($errorMessage) {
            $properties.error = $errorMessage
        }
        $envelope = [ordered]@{
            name = "Microsoft.ApplicationInsights.Event"
            time = (Get-Date).ToUniversalTime().ToString("o")
            iKey = $instrumentationKey
            tags = [ordered]@{
                "ai.cloud.role" = "HarvesterDeploy"
                "ai.cloud.roleInstance" = $env:COMPUTERNAME
            }
            data = [ordered]@{
                baseType = "EventData"
                baseData = [ordered]@{
                    ver = 2
                    name = $eventName
                    properties = $properties
                }
            }
        }
        $json = $envelope | ConvertTo-Json -Depth 10 -Compress
        $response = Invoke-RestMethod -Method Post -Uri $telemetryEndpoint -ContentType "application/json; charset=utf-8" -Body ([Text.Encoding]::UTF8.GetBytes($json)) -TimeoutSec 30 -UseBasicParsing -Verbose:$false
        If ($response.itemsAccepted -ne 1) {
            Write-Warning "Application Insights did not accept '$eventName': $($response | ConvertTo-Json -Compress)"
        }
    } catch {
        Write-Warning "Could not send '$eventName' to Application Insights: $($_.Exception.Message)"
    }
}

function Get-DeployedStamp {
    If (-not (Test-Path -Path $stampFilePath -PathType Leaf)) {
        return $null
    }
    try {
        return Get-Content -Path $stampFilePath -Raw | ConvertFrom-Json
    } catch {
        Write-Warning "Ignoring unreadable stamp file $($stampFilePath): $($_.Exception.Message)"
        return $null
    }
}


$harvesterExePath = "$($currentVersionDir)\BloomHarvester.exe"
$bloomExePath = "$($currentVersionDir)\Bloom.exe"

function Assert-EnvVarsSet {
    $missingEnvVars = @($envVarKeys | Where-Object { -Not (Test-Path "env:$($_)") })
    If ($missingEnvVars.Count -gt 0) {
        throw "These environment variables are missing: $($missingEnvVars -join ', '). Set them for this user, then sign out and back in (or restart the console window) so that new processes see them."
    }
}

# Only the processes started from this environment's folders; the other environment's harvester may be running too.
function Get-OwnProcess([string]$name, [string]$exePath) {
    return Get-Process -Name $name -ErrorAction Ignore | Where-Object { $_.Path -eq $exePath }
}

function Test-HarvesterRunning {
    return [bool](Get-OwnProcess "BloomHarvester" $harvesterExePath)
}

function Stop-Harvester {
    Write-Host "Killing any existing Harvester-related processes."
    Get-OwnProcess "RestartOnCrash" $restartOnCrashPath | Stop-Process -Verbose
    Get-OwnProcess "BloomHarvester" $harvesterExePath | Stop-Process -Verbose
    # This is needed to shutdown the Bloom subprocess in case the Harvester is in the middle of calling Bloom to process a book
    Get-OwnProcess "Bloom" $bloomExePath | Stop-Process -Verbose
}

# Starts RestartOnCrash, or just the Harvester directly as a fallback, and throws if the Harvester dies at once.
function Start-Harvester {
    If ((Test-Path -Path $restartOnCrashPath -PathType Leaf)) {
        Write-Host "Running RestartOnCrash from: $($restartOnCrashPath)"
        Start-Process -FilePath $restartOnCrashPath
    } Else {
        Write-Host "RestartOnCrash not found at $($restartOnCrashPath)"
        Write-Host "Starting Harvester"
        $harvesterProcess = Start-Process -FilePath $harvesterExePath -ArgumentList  @("harvest", "--mode=default", "--environment=$($environment)", "--parseDBEnvironment=$($environment)", "--count=1", "--loop", "--loopWaitSeconds=60") -PassThru
        # With --loop the Harvester never exits on its own, so exiting this soon means it failed to start.
        If ($harvesterProcess.WaitForExit(15000)) {
            throw "The Harvester exited right after starting, with exit code $($harvesterProcess.ExitCode)."
        }
    }
}

function Format-Failure($errorRecord) {
    return "$($errorRecord.Exception.Message) (at $($errorRecord.InvocationInfo.ScriptName):$($errorRecord.InvocationInfo.ScriptLineNumber))"
}

function Report-DeployFailure([string]$message) {
    Write-Host "Deploy failed: $message"
    Send-DeployEvent "Deploy Failed" $message
}

# Describes a GitHub API rate-limit response (403 with no requests left or with Retry-After, or 429), or returns nothing for any other error.
function Get-GitHubRateLimit($errorRecord) {
    $response = $errorRecord.Exception.Response
    If (-not $response) {
        return
    }
    # Header lookup by name works on Windows PowerShell 5.1's HttpWebResponse; on PowerShell 7 it throws,
    # and the error is then reported like any other.
    try {
        $status = [int]$response.StatusCode
        $remaining = $response.Headers["X-RateLimit-Remaining"]
        $reset = $response.Headers["X-RateLimit-Reset"]
        If ($status -eq 429 -or ($status -eq 403 -and ($remaining -eq "0" -or $response.Headers["Retry-After"]))) {
            $resetsAt = If ($reset) { [DateTimeOffset]::FromUnixTimeSeconds([long]$reset).UtcDateTime.ToString("HH:mm") + " UTC" } Else { "unknown" }
            return "GitHub API rate limit reached; resets at $($resetsAt)"
        }
    } catch {
        return
    }
}

# Restarts a Harvester that has stopped (after a reboot or a crash). Returns why it could not, or nothing.
function Start-HarvesterIfStopped {
    If (Test-HarvesterRunning) {
        return
    }
    Write-Host "The Harvester is not running; starting it."
    try {
        Assert-EnvVarsSet
        Start-Harvester
    } catch {
        return "The Harvester was not running and could not be restarted: $(Format-Failure $_)"
    }
}

# The scheduled task never overlaps itself, but a manual run could overlap it.
$deployMutex = New-Object System.Threading.Mutex($false, "Global\BloomHarvesterDeploy-$($environment)")
try {
    $ownsMutex = $deployMutex.WaitOne(0)
} catch [System.Threading.AbandonedMutexException] {
    # A previous run died while holding it; we own it now.
    $ownsMutex = $true
}
If (-not $ownsMutex) {
    Write-Host "Another deploy of $($environment) is running; nothing to do."
    exit 0
}

# Release the mutex on every way out, including exit: a manual run in a PowerShell window would otherwise keep holding it.
try {
    # Check whether we already have the latest version. The repo is public, so no token is needed;
    # the unauthenticated limit of 60 requests an hour allows a check every few minutes.
    try {
        $release = Invoke-RestMethod -Uri "https://api.github.com/repos/BloomBooks/bloom-harvester/releases/tags/$($releaseTag)" -Headers @{ Accept = "application/vnd.github+json"; "User-Agent" = "bloom-harvester-deploy" } -TimeoutSec 60 -UseBasicParsing -Verbose:$false
    } catch {
        $message = "Could not read GitHub release $($releaseTag): $($_.Exception.Message)"
        $rateLimit = Get-GitHubRateLimit $_
        # The installed build can still be restarted without GitHub.
        $restartFailure = Start-HarvesterIfStopped
        If ($rateLimit -and -not $restartFailure) {
            # The unauthenticated limit is shared by everything behind this machine's public IP address, so
            # hitting it is routine and temporary: try again next run, and alert only if a restart failed.
            Write-Host "$message ($rateLimit). Trying again next run."
            exit 0
        }
        If ($restartFailure) {
            $message += " $restartFailure"
        }
        Report-DeployFailure $message
        exit 1
    }
    $asset = $release.assets | Where-Object { $_.name -eq "harvester.zip" -and $_.state -eq "uploaded" } | Select-Object -First 1
    If (-not $asset) {
        # CI replaces the asset by deleting the old one and uploading the new one, so it is briefly missing. Try again next run.
        Write-Host "Release $($releaseTag) has no harvester.zip right now; nothing to deploy."
        exit 0
    }
    $assetId = [string]$asset.id
    $assetUpdatedAt = Format-UtcTime $asset.updated_at
    # Download exactly the asset checked above, by its id. The release's download-by-name URL could
    # already serve a newer one, which would then be deployed under this asset's stamp.
    $assetDownloadUrl = [string]$asset.url

    $stamp = Get-DeployedStamp
    If (-not $force -and $stamp -and [string]$stamp.assetId -eq $assetId -and (Format-UtcTime $stamp.assetUpdatedAt) -eq $assetUpdatedAt) {
        Write-Host "Already deployed harvester.zip from $($releaseTag) (updated $($assetUpdatedAt)). Use -force to deploy anyway."
        # Nothing new to deploy, but restart a Harvester that has stopped.
        $restartFailure = Start-HarvesterIfStopped
        If ($restartFailure) {
            Report-DeployFailure $restartFailure
            exit 1
        }
        exit 0
    }

    try {
        Start-Transcript -Path "$($harvestRootDir)\lastDeploy.log" -Force | Out-Null
    } catch {
        Write-Warning "Could not start a transcript: $($_.Exception.Message)"
    }

    Write-Host "Deploying harvester.zip from $($releaseTag) (asset $($assetId), updated $($assetUpdatedAt))."
    Send-DeployEvent "Deploy Started"

    $exitCode = 0
    $previousBuildBackedUp = $false
    try {
        # Check before downloading or stopping anything, so that a machine missing a variable keeps its running Harvester.
        Assert-EnvVarsSet

        # Download and unzip the asset checked above
        $unzipDestination = "$($downloadDir)\Unzipped"
        & "$PSScriptRoot\downloadAndExtractZip.ps1" -url $assetDownloadUrl -filename harvester.zip -outputDestination $unzipDestination -downloadDir $downloadDir -skipDownload:$skipDownload `
            -headers @{ Accept = "application/octet-stream"; "User-Agent" = "bloom-harvester-deploy" }

        # Copy from the unzip destination
        # Precondition: This copy operation expects the destination folder not to exist. (So that it can rename Release -> ReleaseNext, instead of making ReleaseNext\Release
        If (Test-Path $outputDir) {
            # Clean the output directory
            Remove-FileSystemItem "$($outputDir)" -Recurse
        }

        Copy-Item "$($unzipDestination)\Release\" -Destination "$($outputDir)\" -Recurse
        Write-Host "Setup of Next version done."
        Write-Host

        # Close current Harvester and RestartOnCrash
        #
        # First check if the Harvester's Bloom subprocess is running to attempt to be polite and not kill it if Harvester is actively working on something.
        # (This would get a book stuck in the InProgress state, which is moderately annoying, but if a book is stuck in InProgress for too long,
        # the Harvester will eventually decide it's stuck and re-process it.)
        # If we exceed the max number of tries though, we'll just forcibly close Bloom so we can continue updating.
        $maxTries = 5;
        for ($tryNumber = 0; $tryNumber -lt $maxTries; $tryNumber++) {
            # This is just an approximation... if Bloom is running, then that definitely shows Harvester is working on a book.
            # But if Bloom isn't running, we're not 100% sure. Harvester might still be working on a book, e.g. doing downloading or uploading
            # We'll just have to take our best guess though.
            if (-not (Get-OwnProcess "Bloom" $bloomExePath)) {
                # Bloom is not running. Let's go ahead and continue
                break
            } else {
                # Hmm. Bloom is running. harvester seems to be working on something.
                # Maybe let's wait for a bit and see if it goes away.
                Write-Host "Did not update Harvester yet because Bloom subprocess is running. Will retry again 60 seconds.";
                sleep 60;  # seconds
            }
        }

        Stop-Harvester

        Write-Host
        Write-Host "Swapping to next version"
        Remove-FileSystemItem "$($backupOfPreviousDir)" -Recurse
        Write-Host "Moving current to backup location $($backupOfPreviousDir)";
        Copy-Item "$($currentVersionDir)" -Destination "$($backupOfPreviousDir)" -Recurse
        $previousBuildBackedUp = $true
        Remove-FileSystemItem "$($currentVersionDir)" -Recurse

        Write-Host "Copying new build to current location $($currentVersionDir)";
        New-Item -ItemType Directory -Force -Path $currentVersionDir | Out-Null
        Copy-Item "$($outputDir)\*" -Destination $currentVersionDir -Recurse -Force

        Start-Harvester

        If ($skipDownload) {
            # The reused download may be an older asset than the one checked above.
            Write-Warning "Not writing $($stampFilePath) because -skipDownload was used; the next run deploys the checked asset again."
        } Else {
            @{ assetId = $assetId; assetUpdatedAt = $assetUpdatedAt; releaseTag = $releaseTag; deployedAt = (Get-Date).ToUniversalTime().ToString("o") } | ConvertTo-Json | Set-Content -Path $stampFilePath -Encoding UTF8
        }

        Send-DeployEvent "Deploy Succeeded"
        Write-Host "Done"
    } catch {
        $message = Format-Failure $_
        # Put the previous build back, so that the Harvester keeps running and a retry backs up that build again, not the failed one.
        If ($previousBuildBackedUp) {
            try {
                Write-Host "Deploy failed ($($message)). Restoring the previous build from $($backupOfPreviousDir)"
                Stop-Harvester
                If (Test-Path $currentVersionDir) {
                    Remove-FileSystemItem "$($currentVersionDir)" -Recurse
                }
                Copy-Item "$($backupOfPreviousDir)" -Destination "$($currentVersionDir)" -Recurse
                Start-Harvester
                $message += " The previous build was restored and is running again."
            } catch {
                $message += " Restoring the previous build also failed: $(Format-Failure $_)"
            }
        }
        Report-DeployFailure $message
        $exitCode = 1
    }

    try { Stop-Transcript | Out-Null } catch { }
    exit $exitCode
} finally {
    $deployMutex.ReleaseMutex()
    $deployMutex.Dispose()
}
