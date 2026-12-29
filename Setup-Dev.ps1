######
#
# Setup-Dev.ps1
#
# fdcastel@gmail.com
#
# Installs everything unattended first. The Claude, Antigravity and T3 Connect sign-ins need a person here:
# they come last, are skipped when already done, and are only listed when nobody can answer them.
# T3 Connect can also be approved from another signed-in device: pass that account in -T3Account.
# Safe to run again at any time.
#
# Needs PowerShell 7.5 or later, as administrator. To install it: winget install --id Microsoft.PowerShell -e
#
#   $url = 'https://raw.githubusercontent.com/fdcastel/setup/master/Setup-Dev.ps1'
#   irm $url | iex                                        # everything, sign-ins at the end
#   & ([scriptblock]::Create((irm $url))) -SkipLogin      # fully unattended; prints the sign-ins still to do
#
###

param(
    [switch]$SkipLogin,

    # T3 account (e-mail) to ask for approval when nobody signs in to T3 Connect here. Empty = do not ask.
    [string]$T3Account
)

# Checked here because 'irm | iex' ignores '#Requires'
if ([version]"$($PSVersionTable.PSVersion.Major).$($PSVersionTable.PSVersion.Minor)" -lt [version]'7.5') {
    throw "This script needs PowerShell 7.5 or later (this is $($PSVersionTable.PSVersion)). To install it: winget install --id Microsoft.PowerShell -e"
}
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'This script needs a PowerShell window opened as administrator.'
}

# Own scope: under 'irm | iex', nothing below stays behind in the window
& {


#
# Functions
#

function Invoke-Native {
    # Runs a program and stops the script when it fails ($ErrorActionPreference ignores exit codes).
    param(
        [Parameter(Mandatory = $true)]
        [string]$Command,

        [string[]]$Arguments = @(),

        [int[]]$SuccessCodes = @(0)
    )

    & $Command @Arguments
    if ($SuccessCodes -notcontains $LASTEXITCODE) {
        throw "'$Command $($Arguments -join ' ')' failed with exit code $LASTEXITCODE."
    }
}

function Start-SetupLog([Parameter(Mandatory = $true)][string]$Path) {
    # One file per run; the last 10 stay. Called again with the same path, it continues the file.
    $folder = Split-Path -Path $Path -Parent
    New-Item -Path $folder -ItemType Directory -Force | Out-Null
    Start-Transcript -Path $Path -Append | Out-Null
    Get-ChildItem -Path $folder -Filter '*.log' | Sort-Object -Property Name -Descending | Select-Object -Skip 10 |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

function Stop-SetupLog {
    try { Stop-Transcript | Out-Null } catch { }      # Not running: nothing to stop
}

function Install-Chocolatey {
    if (Get-Command -Name 'choco.exe' -ErrorAction SilentlyContinue) {
        return
    }
    Invoke-WebInstaller -Url 'https://community.chocolatey.org/install.ps1'
    Update-SessionPath
}

function Install-ChocoPackage([Parameter(Mandatory = $true)][string[]]$Name, [string[]]$ExtraArguments = @()) {
    # 1641 and 3010 = installed, reboot needed
    Invoke-Native -Command 'choco' -Arguments (@('upgrade') + $Name + @('-y', '--no-progress') + $ExtraArguments) -SuccessCodes 0, 1641, 3010
    Update-SessionPath
}

function Invoke-WebInstaller([Parameter(Mandatory = $true)][string]$Url) {
    # Own process: these installers change StrictMode and preferences, and call 'exit',
    # which would leak into (or silently end) this script under Invoke-Expression.
    $command = "`$ErrorActionPreference = 'Stop'; `$ProgressPreference = 'SilentlyContinue'; " +
        "Invoke-RestMethod '$Url' | Invoke-Expression"
    & (Join-Path -Path $PSHOME -ChildPath 'pwsh.exe') -NoProfile -ExecutionPolicy Bypass -Command $command
    if ($LASTEXITCODE -ne 0) {
        throw "Installer $Url failed with exit code $LASTEXITCODE."
    }
}

function Add-UserPath([Parameter(Mandatory = $true)][string[]]$Folder) {
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment', $true)
    try {
        # Get current user PATH (unexpanded)
        $currentPath = $key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)

        # Append requested folders, without trailing slashes (except 'C:\') and case-insensitive duplicates
        $result = [Collections.Generic.List[string]]::new()
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($item in @($currentPath -split [IO.Path]::PathSeparator) + $Folder) {
            $normalized = $item.Trim()
            if ($normalized.Length -gt 3) {
                $normalized = $normalized.TrimEnd([IO.Path]::DirectorySeparatorChar)
            }
            if ($normalized -ne '' -and $seen.Add($normalized)) {
                $result.Add($normalized)
            }
        }

        $newPath = $result -join [IO.Path]::PathSeparator
        if ($newPath -ceq $currentPath) {
            return
        }
        $key.SetValue('Path', $newPath, [Microsoft.Win32.RegistryValueKind]::ExpandString)
    } finally {
        $key.Dispose()
    }

    # A registry write is silent. Any .NET user-variable change tells Explorer to reload the environment.
    [Environment]::SetEnvironmentVariable('SETUP_PATH_REFRESH', $null, 'User')
}

function Update-SessionPath {
    # Rebuild current session PATH from machine and user Registry values
    $machineEntry = Get-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Session Manager\Environment' -Name 'Path' -ErrorAction SilentlyContinue
    $userEntry    = Get-ItemProperty -Path 'HKCU:\Environment' -Name 'Path' -ErrorAction SilentlyContinue

    $parts = @()
    if ($null -ne $machineEntry -and $machineEntry.Path) {
        $parts += ($machineEntry.Path -split [IO.Path]::PathSeparator)
    }
    if ($null -ne $userEntry -and $userEntry.Path) {
        $parts += ($userEntry.Path -split [IO.Path]::PathSeparator)
    }

    $env:Path = ($parts | Where-Object { $_ -ne '' }) -join [IO.Path]::PathSeparator
}

function Merge-JsonObject {
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Base,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$Overlay,

        [switch]$OverwriteExisting
    )

    foreach ($overlayProperty in $Overlay.PSObject.Properties) {
        $propertyName = $overlayProperty.Name
        $overlayValue = $overlayProperty.Value
        $baseProperty = $Base.PSObject.Properties[$propertyName]

        if ($null -eq $baseProperty) {
            $Base | Add-Member -MemberType NoteProperty -Name $propertyName -Value $overlayValue
            continue
        }

        $baseValue = $baseProperty.Value
        if (($baseValue -is [pscustomobject]) -and ($overlayValue -is [pscustomobject])) {
            Merge-JsonObject -Base $baseValue -Overlay $overlayValue -OverwriteExisting:$OverwriteExisting | Out-Null
        } elseif ($OverwriteExisting) {
            $baseProperty.Value = $overlayValue
        }
    }

    return $Base
}

function Save-JsonAsUtf8WithoutBom {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $true)]
        $Data
    )

    $parentDir = Split-Path -Path $FilePath -Parent
    if ($parentDir -and -not (Test-Path -Path $parentDir)) {
        New-Item -Path $parentDir -ItemType Directory -Force | Out-Null
    }

    $Data | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $FilePath -Encoding utf8NoBOM
}

function Read-JsonFile([Parameter(Mandatory = $true)][string]$FilePath) {
    # Dates stay as the text they are in the file. An empty file gives an empty object.
    $data = "$(Get-Content -LiteralPath $FilePath -Raw)" | ConvertFrom-Json -DateKind String
    if ($null -eq $data) {
        return [pscustomobject]@{}
    }
    return $data
}

function Merge-JsonIntoFile {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$Settings,

        [switch]$OverwriteExisting
    )

    if (-not (Test-Path -Path $FilePath)) {
        Save-JsonAsUtf8WithoutBom -FilePath $FilePath -Data $Settings
        return
    }

    $current = Read-JsonFile -FilePath $FilePath
    $before = $current | ConvertTo-Json -Depth 100 -Compress
    $merged = Merge-JsonObject -Base $current -Overlay $Settings -OverwriteExisting:$OverwriteExisting
    if (($merged | ConvertTo-Json -Depth 100 -Compress) -ceq $before) {
        return      # Nothing to add: keep the file as it is, comments included
    }

    Copy-Item -Path $FilePath -Destination "$FilePath.bak" -Force
    Save-JsonAsUtf8WithoutBom -FilePath $FilePath -Data $merged
}

function Get-RemoteJson([Parameter(Mandatory = $true)][string]$Url) {
    return (Invoke-WebRequest -Uri $Url).Content | ConvertFrom-Json
}

function Add-T3Project([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Title) {
    $output = @(& t3 project add $Path --title $Title 2>&1 | ForEach-Object { "$_" })
    $exitCode = $LASTEXITCODE
    if ($exitCode -eq 0) {
        Write-Host "T3 project '$Title' added."
    } elseif (($output -join "`n") -match 'ProjectAlreadyExistsError') {
        Write-Host "T3 project for '$Path' already exists."
    } else {
        throw "t3 project add failed with exit code ${exitCode}: $(($output | Select-Object -Last 8) -join "`n")"
    }
}

function Test-ClaudeLogin {
    & claude auth status | Out-Null
    return $LASTEXITCODE -eq 0
}

function Request-T3Connect([Parameter(Mandatory = $true)][string]$Account) {
    # Returns the code to approve on another signed-in device, or nothing when this machine is already linked.
    # Repeating it is safe: T3 keeps a pending request, and replaces one that expired or was rejected.
    $json = (& t3 connect --for $Account --json) -join "`n"
    if ($LASTEXITCODE -ne 0) {
        throw "t3 connect --for failed with exit code ${LASTEXITCODE}: $json"
    }
    $request = $json | ConvertFrom-Json
    if ($request.status -ne 'already_linked') {
        return $request.code
    }
}

function Get-T3ConnectState {
    # 'linked', 'authorized' (signed in, but the running service does not know yet) or 'off'.
    # No usable answer = 'off'.
    $json = (& t3 connect status --json) -join "`n"
    $state = $null
    try { $state = $json | ConvertFrom-Json } catch { }
    if (-not $state -or $state.revoked -or -not $state.authenticated -or -not $state.desired) {
        return 'off'
    }
    if ($state.linked) {
        return 'linked'
    }
    return 'authorized'
}

function Connect-T3 {
    # Signs in here, in the browser. 'up' also installs the relay client without asking ('connect link' asks),
    # and restarts the service, which only then applies the sign-in.
    if ((Get-T3ConnectState) -eq 'off') {
        Invoke-Native t3 'up', '--connect', '--yes'
    }
    if ((Get-T3ConnectState) -eq 'off') {
        Invoke-Native t3 'connect', 'link'      # T3 Connect was on, but its sign-in was lost: 'up' changes nothing
    }
    if ((Get-T3ConnectState) -ne 'linked') {
        Invoke-Native t3 'service', 'restart'
    }

    Write-Host 'Waiting for T3 Connect...'
    foreach ($attempt in 1..30) {
        if ((Get-T3ConnectState) -eq 'linked') {
            # A request left by an earlier run (approval from another device) is no longer needed
            & t3 connect request cancel *> $null
            Write-Host 'T3 Connect: linked.'
            return
        }
        Start-Sleep -Seconds 2
    }
    throw "authorized, but not linked after a minute. See 't3 connect status'."
}

function Get-Sha256Hex([Parameter(Mandatory = $true)][string]$Text) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}

function Get-T3AntigravityProfileDir([string]$InstanceId, [string]$T3Home) {
    # T3 Code isolates each Antigravity instance under SHA256(instanceId)
    return Join-Path -Path $T3Home -ChildPath "userdata\providers\antigravity\$(Get-Sha256Hex -Text $InstanceId)"
}

function Test-T3AntigravityLogin {
    param(
        [string]$InstanceId = 'antigravity',
        [string]$T3Home     = (Join-Path -Path $env:USERPROFILE -ChildPath '.t3')
    )

    $profileDir = Get-T3AntigravityProfileDir -InstanceId $InstanceId -T3Home $T3Home
    return Test-Path -Path (Join-Path -Path $profileDir -ChildPath 'antigravity-acp\antigravity-oauth-token')
}

function Invoke-T3AntigravityLogin {
    param(
        [string]$InstanceId = 'antigravity',
        [string]$T3Home     = (Join-Path -Path $env:USERPROFILE -ChildPath '.t3'),
        [switch]$Force
    )

    # Prefer Google's default Windows standalone path (%LOCALAPPDATA%\agy\bin\agy.exe)
    $defaultAgyPath = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'agy\bin\agy.exe'
    if (Test-Path -Path $defaultAgyPath) {
        $agyExe = $defaultAgyPath
    } else {
        $agyCmd = Get-Command -Name 'agy.exe' -ErrorAction SilentlyContinue
        if ($null -eq $agyCmd) {
            throw "Could not find agy.exe at '$defaultAgyPath' or on PATH."
        }
        $agyExe = $agyCmd.Source
    }

    $profileDir   = Get-T3AntigravityProfileDir -InstanceId $InstanceId -T3Home $T3Home
    $acpDir       = Join-Path -Path $profileDir -ChildPath 'antigravity-acp'
    $tokenPath    = Join-Path -Path $acpDir -ChildPath 'antigravity-oauth-token'

    if ((-not $Force) -and (Test-T3AntigravityLogin -InstanceId $InstanceId -T3Home $T3Home)) {
        Write-Host "Antigravity T3 profile '$InstanceId' already has an OAuth token at $tokenPath. Skipping login."
        return
    }

    New-Item -Path $acpDir -ItemType Directory -Force | Out-Null

    # Write minimal auth-method settings file expected by T3 Code
    $profileSettings = [pscustomobject]@{
        auth = [pscustomobject]@{
            type = 'oauth-personal'
        }
    }
    Save-JsonAsUtf8WithoutBom -FilePath (Join-Path -Path $acpDir -ChildPath 'settings.json') -Data $profileSettings

    # Run `agy acp --login` with the exact isolated file-storage environment T3 Code uses.
    # It prints a Google OAuth URL and prompts for the callback code in the terminal.
    $savedEnv = @{}
    $overrides = @{
        GEMINI_HOME                      = $profileDir
        AGY_CLI_FORCE_FILE_TOKEN_STORAGE = '1'
        AGY_ACP_FORCE_FILE_STORAGE       = '1'
        AGY_CLI_DISABLE_AUTO_UPDATE      = 'true'
        SSH_CONNECTION                   = '127.0.0.1 0 127.0.0.1 0'
    }

    try {
        foreach ($name in $overrides.Keys) {
            $savedEnv[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
            [Environment]::SetEnvironmentVariable($name, $overrides[$name], 'Process')
        }

        & $agyExe acp --gemini-dir $profileDir --app-data-dir antigravity-acp --login
        if ($LASTEXITCODE -ne 0) {
            throw "agy acp --login failed with exit code $LASTEXITCODE."
        }
    } finally {
        foreach ($name in $overrides.Keys) {
            [Environment]::SetEnvironmentVariable($name, $savedEnv[$name], 'Process')
        }
    }

    if (-not (Test-Path -Path $tokenPath)) {
        throw "Antigravity OAuth token was not created at $tokenPath."
    }
}



#
# Main
#

$ErrorActionPreference = 'Stop'             # Stop on any error
$ProgressPreference = 'SilentlyContinue'    # Disable progress bar.

# Log of this run. It is paused during the sign-ins, which show links and codes.
$logPath = Join-Path -Path $env:LOCALAPPDATA -ChildPath "setup\logs\$(Get-Date -Format 'yyyy-MM-dd_HHmmss').log"
trap {
    # The error goes to the log too, then to the screen as usual
    Write-Host "Setup stopped: $_" -ForegroundColor Red
    Write-Host "Log: $logPath"
    Stop-SetupLog
    break
}
Start-SetupLog -Path $logPath

# Over SSH, USERDOMAIN is 'WORKGROUP' and T3 cannot register its scheduled task. Use the account's real domain.
$env:USERDOMAIN = ([Security.Principal.WindowsIdentity]::GetCurrent().Name -split '\\')[0]

# An older Setup-First.ps1 left a cmd AutoRun that makes every captured cmd return 1 in an elevated session
$cmdKey = 'HKCU:\Software\Microsoft\Command Processor'
if ((Get-ItemProperty -Path $cmdKey -ErrorAction SilentlyContinue).AutoRun -eq 'OPENFILES > NUL 2>&1 & IF NOT ERRORLEVEL 1 COLOR E') {
    Set-ItemProperty -Path $cmdKey -Name 'AutoRun' -Value '(OPENFILES > NUL 2>&1 && COLOR E) & VER > NUL'
    Write-Host 'Old cmd AutoRun replaced.'
}

Install-Chocolatey

# Install and configure Git
Install-ChocoPackage -Name 'git.install' -ExtraArguments '--params', "'/NoShellIntegration /NoGuiHereIntegration /NoShellHereIntegration'"
Invoke-Native git 'config', '--global', 'user.email', 'fdcastel@gmail.com'
Invoke-Native git 'config', '--global', 'user.name', 'F.D.Castel'

# Install CLI and dev tools
Install-ChocoPackage -Name 'gh', 'glab', 'uv', 'nvm', 'vscode'

# Install and activate latest Node LTS (T3's Antigravity sign-in helper requires node on PATH)
Invoke-Native nvm 'install', 'lts'
Invoke-Native nvm 'use', 'lts'
Update-SessionPath
Invoke-Native node '--version'



# VS Code: put my default settings back in the current user's settings (any other setting there stays)
Merge-JsonIntoFile -OverwriteExisting -FilePath (Join-Path -Path $env:APPDATA -ChildPath 'Code\User\settings.json') `
    -Settings (Get-RemoteJson 'https://raw.githubusercontent.com/fdcastel/setup/master/vscode/default-settings.json')

# Projects directory
New-Item -Path 'C:\Projetos' -ItemType Directory -Force | Out-Null

# User local bin (claude.exe and t3.cmd live here)
$localBin = Join-Path -Path $env:USERPROFILE -ChildPath '.local\bin'
New-Item -Path $localBin -ItemType Directory -Force | Out-Null
Add-UserPath -Folder $localBin
Update-SessionPath



# Install Claude Code (native installer -> %USERPROFILE%\.local\bin\claude.exe; T3 auto-update supported)
Invoke-WebInstaller -Url 'https://claude.ai/install.ps1'
Merge-JsonIntoFile -OverwriteExisting -FilePath (Join-Path -Path $env:USERPROFILE -ChildPath '.claude\settings.json') `
    -Settings (Get-RemoteJson 'https://raw.githubusercontent.com/fdcastel/setup/master/claude/default-settings.json')

# Install Antigravity CLI to its default Windows path (%LOCALAPPDATA%\agy\bin\agy.exe).
# Do NOT pass --dir: T3 Code only recognizes that path for in-app/auto updates on Windows,
# and --dir triggers a malformed User PATH entry.
Invoke-WebInstaller -Url 'https://antigravity.google/cli/install.ps1'

# Install T3 Code
Invoke-WebInstaller -Url 'https://t3.codes/install.ps1'
Update-SessionPath

# Pre-configure T3 Code providers, usage access, and provider auto-updates
Merge-JsonIntoFile -OverwriteExisting -FilePath (Join-Path -Path $env:USERPROFILE -ChildPath '.t3\userdata\settings.json') -Settings ([pscustomobject]@{
    autoUpdateProviders = $true
    providerInstances   = [pscustomobject]@{
        codex       = [pscustomobject]@{ driver = 'codex'; enabled = $false }
        claudeAgent = [pscustomobject]@{ driver = 'claudeAgent'; enabled = $true; usageAccess = 'allowed' }
        antigravity = [pscustomobject]@{ driver = 'antigravity'; enabled = $true; usageAccess = 'allowed' }
    }
})

# T3 Code project, and background service with no LAN access (a scheduled task; it runs while this user is
# signed in to Windows)
Add-T3Project -Path 'C:\Projetos' -Title "Projetos-$env:COMPUTERNAME"
Invoke-Native t3 'up', '--no-lan'
Invoke-Native t3 'service', 'install'     # 'up --no-lan' does not install it on a new machine




#
# Sign-ins (need a person; one that fails does not stop the others)
#

$canAsk = -not ($SkipLogin -or [Console]::IsInputRedirected)
Stop-SetupLog

$logins = @(
    @{
        # Shared directly with T3 Code's default `claudeAgent` instance; no conflict
        Name = 'Claude'
        Done = { Test-ClaudeLogin }
        Run  = { Invoke-Native claude 'auth', 'login' }
    }
    @{
        # T3 Code's isolated profile (single account, instanceId = 'antigravity').
        # Note: Settings -> Providers may briefly show "Sign-in not checked" because T3's startup health check
        # only runs ACP initialize. Starting your first Antigravity thread or clicking Refresh models loads the token.
        Name = 'Antigravity'
        Done = { Test-T3AntigravityLogin }
        Run  = { Invoke-T3AntigravityLogin }
    }
    @{
        # Last: it restarts the T3 service, which stops running agent turns
        Name = 'T3 Connect'
        Done = { (Get-T3ConnectState) -eq 'linked' }
        Run  = { Connect-T3 }
    }
)

$pending = @()
foreach ($login in $logins) {
    if (& $login.Done) {
        Write-Host "$($login.Name): already signed in."
        continue
    }
    if ($canAsk) {
        try {
            & $login.Run
            continue
        } catch {
            Write-Warning "$($login.Name) sign-in failed: $_"
        }
    }
    $pending += $login.Name
}

Start-SetupLog -Path $logPath

# Nobody signed in to T3 Connect here: ask the given account to add this machine. Approve it later, on any signed-in device
# (valid for 7 days).
$t3Code = $null
if ($T3Account -and $pending -contains 'T3 Connect') {
    try {
        $t3Code = Request-T3Connect -Account $T3Account
        if ($t3Code) {
            $pending = @($pending | Where-Object { $_ -ne 'T3 Connect' })
        }
    } catch {
        Write-Warning "T3 Connect request failed: $_"
    }
}

Write-Host ''
if ($pending.Count -eq 0 -and -not $t3Code) {
    Write-Host 'Setup complete.' -ForegroundColor Green
} else {
    Write-Host 'Everything is installed, but something is still waiting for you:' -ForegroundColor Yellow
}
if ($t3Code) {
    Write-Host "T3 Connect: on a signed-in device, open T3 Connect and add this machine if the code is $t3Code." -ForegroundColor Yellow
}
if ($pending.Count -gt 0) {
    Write-Host "Sign-ins still to do: $($pending -join ', '). Run this script again in a terminal to do them." -ForegroundColor Yellow
}
Write-Host "Log: $logPath"
Stop-SetupLog

}
