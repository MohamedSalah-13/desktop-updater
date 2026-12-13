<#
.SYNOPSIS
    Publishes the version in pom.xml as a GitHub release that installed copies will be offered.

.DESCRIPTION
    Copy this file to the project as packaging\release.ps1 and fill in the four values below. The work
    is done by desktop-updater's tools\publish-release.ps1, which is expected in a clone of
    https://github.com/MohamedSalah-13/desktop-updater beside this project (or where the
    DESKTOP_UPDATER_HOME environment variable points).

.EXAMPLE
    .\packaging\release.ps1 -DryRun       # builds, names the installer, publishes nothing; needs no tag yet
    .\packaging\release.ps1               # the tag v<version> must exist and be at HEAD
    .\packaging\release.ps1 -CreateTag    # tags HEAD first
    .\packaging\release.ps1 -Required     # every older copy must install it; no "Skip this version"
    .\packaging\release.ps1 -VerifyOnly   # which release is an installed copy offered right now?
    .\packaging\release.ps1 -SignOthers   # signs the installers a workflow added to the newest release
#>
# A switch this script does not know is an error, and not passed over on the way to a release.
[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$SkipBuild,
    [switch]$CreateTag,
    [switch]$VerifyOnly,
    [switch]$SignOthers,
    [switch]$Required,
    [switch]$PreRelease
)

$project = Split-Path -Parent $PSScriptRoot

# --- this project ---------------------------------------------------------------------------------
$release = @{
    Title       = 'My Program {version}'               # the release's name on GitHub
    AssetName   = 'MyProgram-{version}-setup.exe'      # must match the program's .asset("...") glob
    AssetGlob   = '*-setup.exe'                        # the same text as that .asset("...") call
    BuildScript = 'packaging\package.ps1'              # makes the installer in target\installer
}
# Paths are relative to the folder above this script's folder, the one that holds pom.xml.
#
# A program shipped as a zip of its folder (InstallerKind.ZIP) publishes the zip its packaging script made:
#   $release.AssetName = 'MyProgram-{version}-windows-x64.zip'
#   $release.AssetGlob = '*-windows-x64.zip'
#
# One that ships both, each looked for by its own copies, names both, with the patterns in the same order:
#   $release.AssetName = 'MyProgram-{version}-setup.exe', 'MyProgram-{version}-windows-x64.zip'
#   $release.AssetGlob = '*-setup.exe', '*-windows-x64.zip'
#
# A program whose source is private publishes to a public repository that holds its releases alone - the same
# text as its ReleaseSource.github("..."). The tag stays on this repository's commit and has to be pushed, and
# docs\release-notes\v<version>.md has to be written. The last line puts the release here as well:
#   $release.ReleasesRepository     = 'owner/my-program-releases'
#   $release.AlsoInSourceRepository = $true
#
# A program that is also published for Linux or macOS (.assetFor(Os.LINUX, "*-linux-{arch}.deb") ...) names
# those files here, with the processor written out, so that -VerifyOnly says whether a release has them:
#   $release.OtherAssets = @('*-linux-x64.deb', '*-macos-arm64.dmg', '*-macos-x64.dmg')
#
# A program whose code says .signedBy("...") is offered only signed releases. For such a program add its
# name exactly as AppUpdater.builder("...") has it, and where the key file is (never inside a repository):
#   $release.AppName    = 'My Program'
#   $release.SigningKey = Join-Path $env:USERPROFILE '.desktop-updater\release-signing.key'
# Its Linux and macOS installers are built on GitHub, where the key must never be: once they are in the
# release, -SignOthers signs them from this computer (with -VerifyOnly it only says what is signed).
# --------------------------------------------------------------------------------------------------

# desktop-updater is looked for beside the repository, wherever in it this script sits.
$updaterHome = $env:DESKTOP_UPDATER_HOME
if (-not $updaterHome) {
    $repository = & git -C $project rev-parse --show-toplevel 2>$null
    if (-not $repository) { $repository = $project }
    $updaterHome = Join-Path (Split-Path -Parent $repository) 'desktop-updater'
}
$shared = Join-Path $updaterHome 'tools\publish-release.ps1'
if (-not (Test-Path -LiteralPath $shared)) {
    throw "desktop-updater was not found at $updaterHome. Clone https://github.com/MohamedSalah-13/desktop-updater beside this project, or set DESKTOP_UPDATER_HOME."
}

if ($SignOthers) {
    $signing = @{ AppName = $release.AppName; SigningKey = $release.SigningKey; VerifyOnly = $VerifyOnly }
    # The release installed copies read, which a program with a separate repository for releases has there.
    if ($release.ReleasesRepository) { $signing.Repository = $release.ReleasesRepository }
    elseif ($release.Repository) { $signing.Repository = $release.Repository }
    & (Join-Path $updaterHome 'tools\sign-release.ps1') -ProjectDir $project @signing
    return
}

& $shared -ProjectDir $project @release @PSBoundParameters
