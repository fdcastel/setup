#requires -RunAsAdministrator

[CmdletBinding()]
Param()

$ErrorActionPreference = 'Stop'

function Get-PowerShellReleases {
    $uri = 'https://api.github.com/repos/PowerShell/PowerShell/releases?per_page=100'
    $headers = @{ 'User-Agent' = 'PowerShell' }
    Write-Verbose "Querying PowerShell releases from GitHub: $uri"
    # Wrap in @() so PowerShell 5.1 enumerates the JSON array returned by Invoke-RestMethod
    @(Invoke-RestMethod -Uri $uri -Headers $headers -UseBasicParsing)
}

function Get-MsiAssetForRelease {
    param(
        [Parameter(Mandatory = $true)]
        $Release,

        [Parameter(Mandatory = $true)]
        [ValidateSet('x64','x86','arm64')]
        [string]$Architecture
    )

    $pattern = "win-$Architecture\.msi$"
    $Release.assets | Where-Object { $_.name -match $pattern } | Select-Object -First 1
}

function Get-WindowsArchitecture {
    # PROCESSOR_ARCHITEW6432 is set when running a 32-bit process on a 64-bit OS
    $nativeArchitecture = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    switch ($nativeArchitecture) {
        'ARM64' { 'arm64' }
        'AMD64' { 'x64' }
        default { 'x86' }
    }
}

function Download-Asset {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Url,

        [Parameter(Mandatory = $true)]
        [string]$Destination
    )

    Write-Host "Downloading PowerShell installer to: $Destination"

    # Suppress slow progress bar updates for PowerShell 5 and earlier
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        $ProgressPreference = 'SilentlyContinue'
    }

    Invoke-WebRequest -Uri $Url -Headers @{ 'User-Agent' = 'PowerShell' } -OutFile $Destination -UseBasicParsing
}

function Install-MsiSilently {
    param(
        [Parameter(Mandatory = $true)]
        [string]$MsiPath
    )

    if (-not (Test-Path $MsiPath)) {
        throw "MSI installer not found: $MsiPath"
    }

    Write-Host "Installing PowerShell from MSI: $MsiPath"
    $arguments = "/i", "$MsiPath", "/qn", "/norestart"
    $process = Start-Process -FilePath 'msiexec.exe' -ArgumentList $arguments -Wait -Passthru -NoNewWindow

    if ($process.ExitCode -ne 0) {
        throw "PowerShell installer exited with code $($process.ExitCode)."
    }
}

$releases = Get-PowerShellReleases
if (-not $releases) {
    throw 'Unable to retrieve PowerShell release information.'
}

$architecture = Get-WindowsArchitecture

# PowerShell 7.7+ no longer ships MSI installers (only ZIP and MSIX). Pick the newest
# stable release that still provides an MSI for this architecture (e.g. the 7.6 LTS line).
$release = $null
$asset = $null
$candidates = $releases |
    Where-Object { -not $_.prerelease -and -not $_.draft -and $_.tag_name -match '^v\d+\.\d+\.\d+$' } |
    Sort-Object -Property @{ Expression = { [version]($_.tag_name.TrimStart('v')) } } -Descending
foreach ($candidate in $candidates) {
    $candidateAsset = Get-MsiAssetForRelease -Release $candidate -Architecture $architecture
    if ($candidateAsset) {
        $release = $candidate
        $asset = $candidateAsset
        break
    }
}

if (-not $asset) {
    throw "Unable to find a PowerShell MSI asset for architecture '$architecture' in any recent stable release."
}

Write-Host "Selected PowerShell $($release.tag_name) ($($asset.name))."

$destinationPath = Join-Path -Path $env:TEMP -ChildPath $asset.name
Download-Asset -Url $asset.browser_download_url -Destination $destinationPath
Install-MsiSilently -MsiPath $destinationPath

Write-Host "PowerShell $($release.tag_name) installation completed successfully."
