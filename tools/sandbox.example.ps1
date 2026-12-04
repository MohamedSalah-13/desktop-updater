<#
.SYNOPSIS
    Tries this program's installer in Windows Sandbox: a clean Windows, thrown away when it closes.

.DESCRIPTION
    Copy this file to the project as packaging\sandbox\test-in-sandbox.ps1, and sandbox-guest.example.ps1
    beside it as guest.ps1. Fill in the two values below, and the ones at the top of guest.ps1. The work is
    done by desktop-updater's tools\Sandbox.psm1, which is expected in a clone of
    https://github.com/MohamedSalah-13/desktop-updater beside this project (or where the
    DESKTOP_UPDATER_HOME environment variable points).

    The sandbox's window opens on this computer and closes itself when the guest is done. What it wrote -
    the report, the installer's logs, a picture of the program - stays in target\sandbox\install\out.

    Needs Windows Sandbox turned on (Windows 10 or 11 Pro), and the installer built first.

.EXAMPLE
    .\packaging\sandbox\test-in-sandbox.ps1                  # the newest installer the packaging script left
    .\packaging\sandbox\test-in-sandbox.ps1 -OldInstaller D:\old\MyProgram-1.0.0-setup.exe   # and an upgrade over an older one
#>
param(
    [string]$Installer,
    [string]$OldInstaller,
    [double]$TimeoutMinutes = 20
)

$project = & git -C $PSScriptRoot rev-parse --show-toplevel 2>$null
if (-not $project) { $project = Split-Path -Parent (Split-Path -Parent $PSScriptRoot) }
$ErrorActionPreference = 'Stop'

# --- this project ---------------------------------------------------------------------------------
$installerFolder = 'target\installer'    # where the packaging script leaves the installer
$installerGlob = '*-setup.exe'           # which file there it is; guest.ps1 looks for the same name
# --------------------------------------------------------------------------------------------------

$updaterHome = $env:DESKTOP_UPDATER_HOME
if (-not $updaterHome) { $updaterHome = Join-Path (Split-Path -Parent $project) 'desktop-updater' }
$shared = Join-Path $updaterHome 'tools\Sandbox.psm1'
if (-not (Test-Path -LiteralPath $shared)) {
    throw "desktop-updater was not found at $updaterHome. Clone https://github.com/MohamedSalah-13/desktop-updater beside this project, or set DESKTOP_UPDATER_HOME."
}
Import-Module $shared -Force

if (-not $Installer) {
    $newest = Get-ChildItem -LiteralPath (Join-Path $project $installerFolder) -Filter $installerGlob -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $newest) { throw "No $installerGlob in $installerFolder. Build the installer first, or name one with -Installer." }
    $Installer = $newest.FullName
}
$items = @($Installer)
# In a folder of its own: the guest takes the installer at the top for this build's.
if ($OldInstaller) { $items += @{ Path = $OldInstaller; To = 'old' } }

$result = Invoke-SandboxTest -WorkFolder (Join-Path $project 'target\sandbox\install') `
    -GuestScript (Join-Path $PSScriptRoot 'guest.ps1') -Item $items -TimeoutMinutes $TimeoutMinutes
# Said aloud for a caller that reads $LASTEXITCODE: with no exit it keeps what the last program set.
if ($result.Failed) { exit 1 }
exit 0
