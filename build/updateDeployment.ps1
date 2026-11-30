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

$ErrorActionPreference = "Stop"
$PSDefaultParameterValues['*:ErrorAction']='Stop'

# Windows PowerShell 5.1 may not offer TLS 1.2 by default, and GitHub requires it.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# The build to deploy comes from this repo's Build and Test GitHub Actions workflow,
# which publishes each green build of a branch to a rolling GitHub Release:
# master -> master-latest (dev), release -> release-latest (prod). The asset is only
# replaced by successful builds, so these URLs always serve the latest good build
# (the same semantics as the TeamCity latest.lastSuccessful URLs used previously).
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

# Check whether we already have the latest version. The repo is public, so no token is needed;
# the unauthenticated limit of 60 requests an hour allows a check every few minutes.
try {
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/BloomBooks/bloom-harvester/releases/tags/$($releaseTag)" -Headers @{ Accept = "application/vnd.github+json" } -TimeoutSec 60 -UseBasicParsing -Verbose:$false
} catch {
    $message = "Could not read GitHub release $($releaseTag): $($_.Exception.Message)"
    Write-Host $message
    Send-DeployEvent "Deploy Failed" $message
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
    Write-Host "Already deployed harvester.zip from $($releaseTag) (updated $($assetUpdatedAt)); nothing to do. Use -force to deploy anyway."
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
try {
    # Check before downloading or stopping anything, so that a machine missing a variable keeps its running Harvester.
    $missingEnvVars = @($envVarKeys | Where-Object { -Not (Test-Path "env:$($_)") })
    If ($missingEnvVars.Count -gt 0) {
        throw "Did not deploy because these environment variables are missing: $($missingEnvVars -join ', '). Set them for this user, then sign out and back in (or restart the console window) so that new processes see them."
    }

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
    $bloomExePath = "$($currentVersionDir)\Bloom.exe"
    $maxTries = 5;
    for ($tryNumber = 0; $tryNumber -lt $maxTries; $tryNumber++) {
        # This is just an approximation... if Bloom is running, then that definitely shows Harvester is working on a book.
        # But if Bloom isn't running, we're not 100% sure. Harvester might still be working on a book, e.g. doing downloading or uploading
        # We'll just have to take our best guess though.
        if (0 -eq ((Get-Process -Name "Bloom" -ErrorAction Ignore | Where-Object { $_.Path -eq $bloomExePath }).count )) {
            # Running Bloom process count is equal to 0.
            # Let's go ahead and continue
            break
        } else {
            # Hmm. Bloom is running. harvester seems to be working on something.
            # Maybe let's wait for a bit and see if it goes away.
            Write-Host "Did not update Harvester yet because Bloom subprocess is running. Will retry again 60 seconds.";
            sleep 60;  # seconds
        }
    }


    Write-Host "Killing any existing Harvester-related processes."
    $harvesterExePath = "$($currentVersionDir)\BloomHarvester.exe"
    Get-Process -Name "RestartOnCrash" -ErrorAction Ignore | Where-Object { $_.Path -eq $restartOnCrashPath } | Stop-Process -Verbose
    Get-Process -Name "BloomHarvester" -ErrorAction Ignore | Where-Object { $_.Path -eq $harvesterExePath } | Stop-Process -Verbose
    # This is needed to shutdown the Bloom subprocess in case the Harvester is in the middle of calling Bloom to process a book
    Get-Process -Name "Bloom" -ErrorAction Ignore | Where-Object { $_.Path -eq $bloomExePath } | Stop-Process -Verbose

    Write-Host
    Write-Host "Swapping to next version"
    Remove-FileSystemItem "$($backupOfPreviousDir)" -Recurse
    Write-Host "Moving current to backup location $($backupOfPreviousDir)";
    Copy-Item "$($currentVersionDir)" -Destination "$($backupOfPreviousDir)" -Recurse
    Remove-FileSystemItem "$($currentVersionDir)" -Recurse

    Write-Host "Copying new build to current location $($currentVersionDir)";
    New-Item -ItemType Directory -Force -Path $currentVersionDir | Out-Null
    Copy-Item "$($outputDir)\*" -Destination $currentVersionDir -Recurse -Force

    # Startup RestartOnCrash, or just startup the Harvester directly as a fallback
    If ((Test-Path -Path $restartOnCrashPath -PathType Leaf)) {
        Write-Host "Running RestartOnCrash from: $($restartOnCrashPath)"
        Start-Process -FilePath $restartOnCrashPath
    } Else {
        Write-Host "RestartOnCrash not found at $($restartOnCrashPath)"
        Write-Host "Starting Harvester"
        $harvesterProcess = Start-Process -FilePath $harvesterExePath -ArgumentList  @("harvest", "--mode=default", "--environment=$($environment)", "--parseDBEnvironment=$($environment)", "--count=1", "--loop", "--loopWaitSeconds=60") -PassThru
        # With --loop the Harvester never exits on its own, so exiting this soon means it failed to start.
        If ($harvesterProcess.WaitForExit(15000)) {
            throw "The new Harvester exited right after starting, with exit code $($harvesterProcess.ExitCode)."
        }
    }

    @{ assetId = $assetId; assetUpdatedAt = $assetUpdatedAt; releaseTag = $releaseTag; deployedAt = (Get-Date).ToUniversalTime().ToString("o") } | ConvertTo-Json | Set-Content -Path $stampFilePath -Encoding UTF8

    Send-DeployEvent "Deploy Succeeded"
    Write-Host "Done"
} catch {
    $message = "$($_.Exception.Message) (at $($_.InvocationInfo.ScriptName):$($_.InvocationInfo.ScriptLineNumber))"
    Write-Host "Deploy failed: $message"
    Send-DeployEvent "Deploy Failed" $message
    $exitCode = 1
}

try { Stop-Transcript | Out-Null } catch { }
exit $exitCode
