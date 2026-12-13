<#
.SYNOPSIS
    Signs the installers of a published release that have no signature yet, on the publisher's own computer.

.DESCRIPTION
    A program built with .signedBy("<public key>") is offered a release only when the installer for its
    system has <installer>.sig beside it. publish-release.ps1 signs the Windows installer it has just built;
    the Linux and macOS installers are built on GitHub's machines and added to the release afterwards,
    unsigned, because the private key must never be on GitHub. This script signs them:

      1. reads the release, and checks the signatures it already has
      2. downloads the installers that have no <installer>.sig, and compares each one with the SHA-256 and
         the size GitHub publishes for it
      3. shows each file's name, size, SHA-256 and who added it, and signs it only when you type "yes"
      4. adds the signatures to the release
      5. reads them back and checks them the way an installed program does

    The key is read on this computer and nowhere else; the .sig files are all that is uploaded.

    A signature tells every installed copy that the file is yours, and these files were built on another
    computer. Compare the SHA-256 with a file you trust before typing "yes": the one GitHub Actions kept
    with the run that built it (gh run download), for a release whose files somebody could have replaced
    since. A signature that is there and does not hold - its file was replaced after it was signed, or it
    was made with another key or for another name - stops the script before anything is signed.

    Needs the GitHub CLI (gh), signed in, and a JDK 17 or newer on PATH. Written for Windows PowerShell 5.1.

.PARAMETER AppName
    The program's name exactly as its code gives it to AppUpdater.builder("..."). It is part of what is
    signed: a signature made for another spelling of it is refused by every installed copy.

.PARAMETER Tag
    The release to sign: v2.5.0. Without it, the newest one that is neither a draft nor a pre-release.

.PARAMETER Repository
    owner/name. Without it, the repository -ProjectDir is a clone of. For a program whose releases are in a
    repository of their own, that one: the -ReleasesRepository of publish-release.ps1.

.PARAMETER SigningKey
    The publisher's key file (made by tools\signing-key.ps1 -New). Without it, the file the
    DESKTOP_UPDATER_SIGNING_KEY environment variable names, or else .desktop-updater\release-signing.key in
    your user folder.

.PARAMETER VerifyOnly
    Signs and uploads nothing: says which of the release's installers are signed, and whether each
    signature holds for the file that is there now.

.EXAMPLE
    ..\desktop-updater\tools\sign-release.ps1 -AppName 'Git Backup'

.EXAMPLE
    ..\desktop-updater\tools\sign-release.ps1 -AppName 'Git Backup' -Tag v0.4.0 -VerifyOnly
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string]$AppName,
    [string]$Tag,
    [string]$Repository,
    [string]$ProjectDir = (Get-Location).Path,
    [string]$SigningKey,
    [switch]$VerifyOnly
)

$ErrorActionPreference = 'Stop'

function Write-Step([string]$Text) { Write-Host ''; Write-Host "== $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text) { Write-Host "   ok    $Text" -ForegroundColor Green }
function Write-Note([string]$Text) { Write-Host "   note  $Text" -ForegroundColor Yellow }

# What a program's updater can be told to look for as its installer, by the end of the name.
$script:InstallerTypes = @('.exe', '.msi', '.zip', '.deb', '.rpm', '.appimage', '.dmg', '.pkg')

# A native program writes warnings to stderr; under 'Stop' Windows PowerShell 5.1 would turn the first
# such line into a failure. So native programs run under 'Continue' and are judged by their exit code.
function Invoke-Native {
    param([string]$Exe, [string[]]$Arguments)
    $before = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $Exe @Arguments
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $before
    }
    return [pscustomobject]@{ Code = $code; Output = $output }
}

function Invoke-Checked {
    param([string]$Exe, [string[]]$Arguments, [string]$What)
    $result = Invoke-Native -Exe $Exe -Arguments $Arguments
    if ($result.Code -ne 0) { throw "$What failed ($Exe exited with $($result.Code))." }
    return $result.Output
}

# Runs the library's ReleaseSignature as the publisher's tool. It is asked several times for each file, so it
# is compiled once, by the same java that runs it, into a folder that never holds a downloaded file.
function Invoke-SigningTool([string[]]$Arguments) {
    $classes = Join-Path $script:WorkDir 'tool'
    if (-not (Test-Path -LiteralPath $classes)) {
        $source = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/main/java/com/hamza/updater/ReleaseSignature.java'
        if (-not (Test-Path -LiteralPath $source)) { throw "The signing tool is not at $source." }
        Invoke-Checked -Exe 'java' -Arguments @('-m', 'jdk.compiler/com.sun.tools.javac.Main', '-encoding', 'UTF-8', '-d', $classes, $source) `
            -What 'Compiling the signing tool (the java on PATH has to be a JDK, 17 or newer)' | Out-Null
    }
    return Invoke-Native -Exe 'java' -Arguments (@('-cp', $classes, 'com.hamza.updater.ReleaseSignature') + $Arguments)
}

# A tag's version as the library writes it, which is the text that is signed: 'v2.5' -> '2.5.0',
# 'v2.5.0-beta.1' -> '2.5.0-beta.1'. A tag that is not a version -> $null.
function ConvertTo-SignedVersion([string]$Tag) {
    if ($Tag -notmatch '^[vV]?(\d{1,9}(?:\.\d{1,9}){0,3})(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$') { return $null }
    $suffix = $Matches[2]
    $numbers = @($Matches[1].Split('.') | ForEach-Object { [int]$_ })
    while ($numbers.Count -lt 4) { $numbers += 0 }
    $text = $numbers[0..2] -join '.'
    if ($numbers[3] -ne 0) { $text += ".$($numbers[3])" }
    if ($suffix) { $text += "-$suffix" }
    return [pscustomobject]@{ Text = $text; Number = [version]($numbers -join '.'); Suffix = [bool]$suffix }
}

function Read-Release([string]$WantedTag) {
    if ($WantedTag) {
        $json = Invoke-Checked -Exe 'gh' -Arguments @('api', "repos/$Repository/releases/tags/$WantedTag") `
            -What "Reading release $WantedTag of $Repository (is it published?)"
        return ($json -join "`n") | ConvertFrom-Json
    }
    $json = Invoke-Checked -Exe 'gh' -Arguments @('api', "repos/$Repository/releases?per_page=30") -What 'Reading the releases'
    # Windows PowerShell 5.1 hands a JSON array on as one object; the assignment is what unrolls it.
    $parsedJson = ($json -join "`n") | ConvertFrom-Json
    $newest = $null
    $newestNumber = $null
    foreach ($release in @($parsedJson | ForEach-Object { $_ })) {
        $version = ConvertTo-SignedVersion $release.tag_name
        if (-not $version -or $version.Suffix -or $release.draft -or $release.prerelease) { continue }
        if (-not $newest -or $version.Number -gt $newestNumber) {
            $newest = $release
            $newestNumber = $version.Number
        }
    }
    if (-not $newest) { throw "$Repository has no published release. A draft or a pre-release is signed with -Tag." }
    return $newest
}

# The release's installers as GitHub publishes them: what a program is told of each, and its signature.
function Get-Installer($Release) {
    $files = @($Release.assets | Where-Object { $_.state -eq 'uploaded' })
    foreach ($file in $files) {
        $extension = [System.IO.Path]::GetExtension($file.name)
        if ($extension -eq '.sig') { continue }
        if ($script:InstallerTypes -notcontains $extension) {
            Write-Note "$($file.name) is left alone: it is not an installer by its name."
            continue
        }
        # The name becomes a file's name here and a pattern for gh, so it has to be a plain one.
        if ($file.name -match '[\\/:*?"<>|#\[\]]') { throw "The release has a file with a name that cannot be used: $($file.name)" }
        $sha256 = $null
        if ("$($file.digest)" -match '^sha256:([0-9a-fA-F]{64})$') { $sha256 = $Matches[1].ToLowerInvariant() }
        $signature = @($files | Where-Object { $_.name -eq "$($file.name).sig" }) | Select-Object -First 1
        [pscustomobject]@{
            Name = $file.name; Size = [long]$file.size; Sha256 = $sha256
            Signature = $(if ($signature) { $signature.name } else { $null })
            AddedBy = [string]$file.uploader.login; AddedAt = $file.updated_at
        }
    }
}

function Save-ReleaseFile([string]$Name, [string]$Folder) {
    New-Item -ItemType Directory -Path $Folder -Force | Out-Null
    Invoke-Checked -Exe 'gh' -Arguments @('release', 'download', $Tag, '-R', $Repository, '-p', $Name, '-D', $Folder, '--clobber') `
        -What "Downloading $Name" | Out-Null
    $path = Join-Path $Folder $Name
    if (-not (Test-Path -LiteralPath $path)) { throw "Downloading $Name left no file." }
    return $path
}

# Whether a signature holds for a file with this SHA-256 and size. It is asked of what GitHub publishes and
# not of a file on this computer, because that is what an installed program asks it of.
function Test-Signature([string]$SignatureFile, $Installer) {
    $checked = Invoke-SigningTool @('verify', '--public', $script:PublicKey, '--app', $AppName, '--version', $script:Version,
        '--sha256', $Installer.Sha256, '--size', "$($Installer.Size)", '--sig', $SignatureFile)
    return $checked.Code -eq 0
}

# ---------------------------------------------------------------------------------------------- start

foreach ($tool in 'gh', 'java') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "$tool was not found on PATH." }
}
$AppName = $AppName.Trim()
# On Windows a Java program is handed any other letter as '?', and would sign for that name without a word.
if ($AppName -notmatch '^[\x20-\x7E]+$') { throw "-AppName has to be in plain English letters: '$AppName' does not reach the signing tool as it is." }

if (-not $SigningKey) { $SigningKey = $env:DESKTOP_UPDATER_SIGNING_KEY }
if (-not $SigningKey) { $SigningKey = Join-Path $HOME '.desktop-updater/release-signing.key' }

$ProjectDir = (Resolve-Path -LiteralPath $ProjectDir).Path
$script:WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ('desktop-updater-sign-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $script:WorkDir | Out-Null
Push-Location -LiteralPath $ProjectDir
try {
    if (-not (Test-Path -LiteralPath $SigningKey -PathType Leaf)) { throw "The signing key $SigningKey is not there." }
    $SigningKey = (Resolve-Path -LiteralPath $SigningKey).Path
    $public = Invoke-SigningTool @('public', '--key', $SigningKey)
    if ($public.Code -ne 0) { throw "The public key of $SigningKey could not be read: it is not a key file made by signing-key.ps1." }
    $script:PublicKey = "$($public.Output | Select-Object -Last 1)".Trim()

    if (-not $Repository) {
        $Repository = (Invoke-Checked -Exe 'gh' -Arguments @('repo', 'view', '--json', 'nameWithOwner', '--jq', '.nameWithOwner') `
                -What 'Finding the GitHub repository (is gh signed in, and is this a clone of it?)' | Select-Object -First 1)
    }
    $Repository = "$Repository".Trim()
    if ($Tag -and -not (ConvertTo-SignedVersion $Tag)) { throw "The tag '$Tag' is not a version, so no program is offered that release." }

    # ----------------------------------------------------------------------------------- 1. the release
    Write-Step '1. Reading the release'
    $release = Read-Release $Tag
    $Tag = $release.tag_name
    $script:Version = (ConvertTo-SignedVersion $Tag).Text
    Write-Ok "$Repository $Tag"
    Write-Ok "Signatures are for '$AppName' $script:Version with public key $script:PublicKey"

    $installers = @(Get-Installer $release)
    if ($installers.Count -eq 0) { throw "Release $Tag of $Repository has no installer." }
    $unsigned = @()
    $broken = @()
    foreach ($installer in $installers) {
        if (-not $installer.Sha256) {
            Write-Note "GitHub gives no SHA-256 for $($installer.Name): no program that asks for a signature accepts it, signed or not. Add the file to the release again."
        } elseif (-not $installer.Signature) {
            Write-Note "Not signed: $($installer.Name)"
            $unsigned += $installer
        } elseif (Test-Signature (Save-ReleaseFile $installer.Signature (Join-Path $script:WorkDir 'before')) $installer) {
            Write-Ok "Signed: $($installer.Name)"
        } else {
            Write-Note "$($installer.Signature) does NOT hold for $($installer.Name) as it is now."
            $broken += $installer.Signature
        }
    }
    if ($broken.Count -gt 0) {
        # Not something to sign around: it is what a replaced file looks like, and what a wrong -AppName or
        # key looks like too, which would make every signature made here one that no program accepts.
        $why = "$($broken -join ', ') does not hold. Either the file was replaced after it was signed, or it was signed with another key or " +
            "for another name than '$AppName'. Once you know which, and the file is yours: gh release delete-asset $Tag <file>.sig -R $Repository, and run this again."
        if (-not $VerifyOnly) { throw "Nothing was signed: $why" }
        Write-Note $why
    }
    if ($VerifyOnly) { return }
    if ($unsigned.Count -eq 0) {
        Write-Step 'Nothing to sign'
        return
    }

    # ------------------------------------------------------------------------------------ 2. download
    Write-Step "2. Downloading $($unsigned.Count) installer(s)"
    $downloads = Join-Path $script:WorkDir 'files'
    foreach ($installer in $unsigned) {
        $file = Get-Item -LiteralPath (Save-ReleaseFile $installer.Name $downloads)
        $sha256 = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($sha256 -ne $installer.Sha256 -or $file.Length -ne $installer.Size) {
            throw "$($installer.Name) is not the file GitHub describes (SHA-256 $sha256, published $($installer.Sha256)). Nothing was signed."
        }
        Write-Ok $installer.Name
    }

    # ------------------------------------------------------------------------------- 3. ask, and sign
    Write-Step '3. Signing'
    Write-Host '   These files were downloaded, not built here. A signature tells every installed copy that they are yours:'
    Write-Host '   compare each SHA-256 with a file you trust, and sign nothing you did not expect to find here.'
    Write-Host "   Until this script ends they are in $downloads"
    $signatures = Join-Path $script:WorkDir 'signatures'
    New-Item -ItemType Directory -Path $signatures | Out-Null
    $signed = @()
    foreach ($installer in $unsigned) {
        Write-Host ''
        Write-Host "   $($installer.Name)"
        Write-Host ('      size     {0:N0} bytes' -f $installer.Size)
        Write-Host "      SHA-256  $($installer.Sha256)"
        $added = ([datetime]$installer.AddedAt).ToUniversalTime().ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture)
        Write-Host "      added    $added UTC by $($installer.AddedBy)"
        $answer = Read-Host "   Type yes to sign it and add $($installer.Name).sig to the release"
        if ("$answer".Trim() -ne 'yes') {
            Write-Note "$($installer.Name) is left unsigned."
            continue
        }
        $signatureFile = Join-Path $signatures "$($installer.Name).sig"
        $made = Invoke-SigningTool @('sign', '--key', $SigningKey, '--app', $AppName, '--version', $script:Version,
            '--file', (Join-Path $downloads $installer.Name), '--out', $signatureFile)
        if ($made.Code -ne 0 -or -not (Test-Path -LiteralPath $signatureFile)) { throw "Signing $($installer.Name) failed; nothing was uploaded." }
        # Against the SHA-256 that was shown, so that what was agreed to is what was signed.
        if (-not (Test-Signature $signatureFile $installer)) { throw "The signature just made for $($installer.Name) does not verify; nothing was uploaded." }
        Write-Ok "Signed: $($installer.Name)"
        $signed += [pscustomobject]@{ Name = $installer.Name; File = $signatureFile }
    }
    if ($signed.Count -eq 0) {
        Write-Step 'Nothing was signed, and nothing was uploaded'
        return
    }

    # -------------------------------------------------------------------------------------- 4. upload
    Write-Step "4. Adding $($signed.Count) signature(s) to $Tag"
    Invoke-Checked -Exe 'gh' -Arguments (@('release', 'upload', $Tag) + @($signed | ForEach-Object { $_.File }) + @('-R', $Repository)) `
        -What 'Uploading the signatures' | Out-Null
    foreach ($one in $signed) { Write-Ok "$($one.Name).sig" }

    # -------------------------------------------------------------------------------------- 5. verify
    Write-Step '5. Reading the signatures back as the program does'
    $after = @(Get-Installer (Read-Release $Tag) 6>$null)
    $problems = @()
    foreach ($one in $signed) {
        $installer = $after | Where-Object { $_.Name -eq $one.Name } | Select-Object -First 1
        if (-not $installer) { $problems += "$($one.Name) is no longer in the release"; continue }
        if (-not $installer.Signature) { $problems += "$($one.Name).sig is not among its files"; continue }
        if (-not $installer.Sha256 -or -not (Test-Signature (Save-ReleaseFile $installer.Signature (Join-Path $script:WorkDir 'after')) $installer)) {
            $problems += "$($one.Name).sig does not hold for the file that is there now"
            continue
        }
        Write-Ok "$($one.Name) is signed"
    }
    if ($problems.Count -gt 0) { throw "The signatures are uploaded but not right: $($problems -join '; ')." }
    foreach ($installer in $after) {
        if (-not $installer.Signature) { Write-Note "Still not signed: $($installer.Name). Programs that ask for a signature are not offered it." }
    }
} finally {
    Pop-Location
    Remove-Item -LiteralPath $script:WorkDir -Recurse -Force -ErrorAction SilentlyContinue
}
