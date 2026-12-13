<#
.SYNOPSIS
    Publishes the version in a project's pom.xml as a GitHub release that installed copies will find.

.DESCRIPTION
    A program that uses desktop-updater is only offered a release when four things hold: the tag is
    v<version>, the release is neither a draft nor (unless the program asks for them) a pre-release, it
    carries the installer under the name the program looks for, and its version is newer than every
    release before it. Doing that by hand goes wrong quietly: nothing fails, the update just never shows.

    The installer may be an .exe, an .msi or the zip of a program that has none (InstallerKind.ZIP), and a
    release may carry more than one of them, each looked for by its own copies.

    This script does the steps in one go and stops before publishing if any of them would not hold:

      1. checks the project: clean working tree, a MAJOR.MINOR.PATCH version, the tag, no release of
         that version yet, and a version newer than the newest published one
      2. runs the project's own packaging script
      3. finds each file it made and copies it under its published name
      4. creates the release and uploads them
      5. reads the release back the way the program does, says what an installed copy is offered, and
         checks every file GitHub holds against the one that was sent

    A program whose source is private publishes to a repository of its own for releases, because installed
    copies read GitHub without signing in: see -ReleasesRepository.

    Projects call it through a small packaging\release.ps1 of their own (see release.example.ps1).

    Needs git and the GitHub CLI (gh), signed in. Runs on Windows, in Windows PowerShell 5.1 and in
    PowerShell 7. What it decides is in tools/Publish.psm1; tools/tests/Publish.Tests.ps1 tests both.

.PARAMETER Title
    The release's name. {version} stands for the version: 'File Transfer {version}'.

.PARAMETER AssetName
    The installer's published name: 'FileTransfer-{version}-setup.exe'. It must match -AssetGlob. For a
    release of more than one file, the name of each:
    'Naqlat-{version}-setup.exe', 'Naqlat-{version}-windows-x64.zip'.

    The packaging script may give a file this name itself. Otherwise the one file of the same type whose
    name carries the version is taken and published under it.

.PARAMETER AssetGlob
    What the program's updater looks for - the same text as its .asset("...") call. With more than one
    name, the pattern of each, in the same order: '*-setup.exe', '*-windows-x64.zip'.

.PARAMETER BuildScript
    The project's packaging script, relative to -ProjectDir. It runs in its own PowerShell process. A
    program shipped as a zip makes the zip in it.

.PARAMETER NotesFile
    What customers read as "What's new". Without it, docs\release-notes\v<version>.md is used when
    it exists, and otherwise GitHub's generated list of commits. With -ReleasesRepository it has to be
    there: the commits GitHub would list are that repository's, not the program's.

.PARAMETER Repository
    The program's repository on GitHub, as owner/name; the one this folder is a clone of unless given.
    Releases go there unless -ReleasesRepository names another.

.PARAMETER ReleasesRepository
    A separate public repository the releases go to, as owner/name, for a program whose source is private -
    the same text as the program's ReleaseSource.github("..."). It holds no code, so GitHub makes the tag
    there with the release; the tag v<version> is still needed on the program's own commit, and pushed to
    origin. The repository must exist, be public, and have a first commit.

.PARAMETER AlsoInSourceRepository
    With -ReleasesRepository: publishes the same release in the program's own repository too, after the one
    that installed copies read.

.PARAMETER Required
    Marks the release required: every older copy must install it and is given no "Skip this version".
    It does so by ending the release's description with <!-- update: required -->, which GitHub's page
    does not show. A notes file that already holds that line makes the release required without this.

.PARAMETER SigningKey
    The publisher's key file (made by tools\signing-key.ps1 -New). With it every file is signed and
    its signature is published beside it as <file>.sig. A program that carries the matching public
    key (.signedBy("...")) is offered only releases signed this way, so for such a program every release
    needs it. The DESKTOP_UPDATER_SIGNING_KEY environment variable is used when this is not given.

.PARAMETER AppName
    The program's name exactly as its code gives it to AppUpdater.builder("..."). It is part of what is
    signed, so it is required with -SigningKey.

.PARAMETER OtherAssets
    Name patterns of the installers for other systems that a release should also carry - the same text as
    the program's .assetFor(...) calls, with the processor written out: '*-linux-x64.deb',
    '*-macos-arm64.dmg'. This script publishes what Windows copies look for; the others are reported when
    it reads the releases back, so that a release without them does not go unnoticed.

.PARAMETER PreRelease
    Publishes a pre-release. Say it only for a program whose updater includes pre-releases.

.PARAMETER CreateTag
    Creates the tag v<version> at HEAD and pushes it when it does not exist yet. Without it the tag
    must already be there (for example from the maven-release-tag skill).

.PARAMETER DryRun
    Does everything up to the files' final names and publishes nothing. It needs no tag yet, so it can be
    run before tagging: a build that fails then leaves no tag to take back.

.PARAMETER VerifyOnly
    Publishes nothing and builds nothing: reads the repository's releases the way the program does and
    says which one an installed copy is offered, and why any other was passed over - once for each
    -AssetGlob.

.EXAMPLE
    .\packaging\release.ps1 -DryRun

.EXAMPLE
    ..\desktop-updater\tools\publish-release.ps1 -VerifyOnly -Title x -AssetName x -Repository owner/name
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string]$Title,
    [Parameter(Mandatory = $true)] [string[]]$AssetName,
    [string[]]$AssetGlob = @('*-setup.exe'),
    [string]$ProjectDir = (Get-Location).Path,
    [string]$Pom = 'pom.xml',
    [string]$BuildScript,
    [string[]]$BuildArguments = @(),
    [string]$InstallerDir = 'target\installer',
    [string]$StagingDir,
    [string]$NotesFile,
    [string]$Repository,
    [string]$ReleasesRepository,
    [switch]$AlsoInSourceRepository,
    [string]$SigningKey,
    [string]$AppName,
    [string[]]$OtherAssets = @(),
    [switch]$Required,
    [switch]$PreRelease,
    [switch]$CreateTag,
    [switch]$SkipBuild,
    [switch]$DryRun,
    [switch]$VerifyOnly
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Publish.psm1') -Force

function Write-Step([string]$Text) { Write-Host ''; Write-Host "== $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text) { Write-Host "   ok    $Text" -ForegroundColor Green }
function Write-Note([string]$Text) { Write-Host "   note  $Text" -ForegroundColor Yellow }

# A native program writes warnings to stderr; under 'Stop' Windows PowerShell 5.1 would turn the first
# such line into a failure. So native programs run under 'Continue' and are judged by their exit code.
function Invoke-Native {
    param([string]$Exe, [string[]]$Arguments, [switch]$Quiet)
    $before = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        if ($Quiet) { $output = & $Exe @Arguments 2>$null } else { $output = & $Exe @Arguments }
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

# Runs the library's ReleaseSignature as the publisher's tool. Java runs a single source file without a
# build, but from inside the source tree it would pick up module-info.java, so a copy is run instead.
function Invoke-SigningTool {
    param([string]$WorkDir, [string[]]$Arguments)
    if (-not (Get-Command java -ErrorAction SilentlyContinue)) { throw 'java was not found on PATH; signing needs a JDK 17 or newer.' }
    $source = Join-Path (Split-Path -Parent $PSScriptRoot) 'src\main\java\com\hamza\updater\ReleaseSignature.java'
    if (-not (Test-Path -LiteralPath $source)) { throw "The signing tool is not at $source." }
    $folder = Join-Path $WorkDir 'signing-tool\com\hamza\updater'
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $copy = Join-Path $folder 'ReleaseSignature.java'
    Copy-Item -LiteralPath $source -Destination $copy -Force
    return Invoke-Native -Exe 'java' -Arguments (@($copy) + $Arguments)
}

# One file of a release as it was sent, to be compared with what GitHub then holds.
function Get-SentFile([string]$Path) {
    return [pscustomobject]@{
        Name = Split-Path -Leaf $Path; Path = $Path; Length = (Get-Item -LiteralPath $Path).Length
        Sha256 = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    }
}

$script:OtherSystems = @($OtherAssets | Where-Object { $_ })

function Get-PublishedRelease([string]$Repo) {
    $json = Invoke-Checked -Exe 'gh' -Arguments @('api', "repos/$Repo/releases?per_page=30") -What "Reading the releases of $Repo"
    # Windows PowerShell 5.1 hands a JSON array on as one object; the assignment is what unrolls it.
    $parsed = ($json -join "`n") | ConvertFrom-Json
    $parsed | ForEach-Object { $_ }
}

# What copies that look for each pattern are offered: one answer a pattern, in the patterns' order.
function Get-Offer([object[]]$Releases) {
    foreach ($glob in $AssetGlob) { Get-OfferedRelease -Release $Releases -Glob $glob -WithPreReleases $PreRelease.IsPresent }
}

function Show-OfferedRelease($Found) {
    foreach ($skipped in $Found.PassedOver) { Write-Note "$($skipped.Tag) is passed over: $($skipped.Reason)" }
    if (-not $Found.Offered) {
        Write-Note 'No release would be offered to an installed copy.'
        return
    }
    $o = $Found.Offered
    Write-Ok ("An installed copy older than {0} is offered {1} ({2}, {3:N1} MB)" -f $o.Number, $o.Tag, $o.Asset, ($o.Size / 1MB))
    if ($Found.Minimum) {
        Write-Note "Required: a copy older than $($Found.Minimum.Number) must update and cannot skip it ($($Found.Minimum.Tag) is marked required)."
    } else {
        Write-Ok 'Nothing is required: every copy may skip or postpone it'
    }
    if ($o.Signature) {
        Write-Ok "Signed: $($o.Signature)"
    } else {
        Write-Note 'Not signed: a program that carries its publisher''s key (.signedBy) is not offered this release.'
    }
    if (-not $o.Digest) { Write-Note 'GitHub gave no SHA-256 for the file; the program then checks its size only.' }
    if ([string]::IsNullOrWhiteSpace($o.Notes)) { Write-Note 'The release has no description; the "What''s new" box will be empty.' }
}

# The installers of other systems are usually added to the release after it is published (a workflow
# builds them), so one that is missing is worth knowing and no failure: until it is there, copies on
# that system are simply not offered this release.
function Show-OtherSystem($Offered) {
    foreach ($glob in $script:OtherSystems) {
        $there = @($Offered.Files | Where-Object { $_ -like $glob })
        if ($there.Count -gt 0) {
            Write-Ok "Also carries $($there -join ', ')"
        } else {
            Write-Note "No file matching $glob yet: copies on that system are not offered $($Offered.Tag) until it is added."
        }
    }
}

function Show-Offer([object[]]$Offers) {
    foreach ($found in $Offers) {
        if ($Offers.Count -gt 1) { Write-Host "   Copies that look for $($found.Glob):" }
        Show-OfferedRelease $found
    }
    $said = @()
    foreach ($found in $Offers) {
        if (-not $found.Offered -or $said -contains $found.Offered.Tag) { continue }
        $said += $found.Offered.Tag
        Show-OtherSystem $found.Offered
    }
}

# ---------------------------------------------------------------------------------------------- start

foreach ($tool in 'git', 'gh') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "$tool was not found on PATH." }
}
$ProjectDir = (Resolve-Path -LiteralPath $ProjectDir).Path
Push-Location -LiteralPath $ProjectDir
try {
    $ReleasesRepository = "$ReleasesRepository".Trim()
    $separate = [bool]$ReleasesRepository
    if ($AlsoInSourceRepository -and -not $separate) { throw '-AlsoInSourceRepository goes with -ReleasesRepository; without it releases go to the program''s own repository already.' }
    if (-not $Repository -and (-not $separate -or ($AlsoInSourceRepository -and -not $VerifyOnly))) {
        $Repository = (Invoke-Checked -Exe 'gh' -Arguments @('repo', 'view', '--json', 'nameWithOwner', '--jq', '.nameWithOwner') `
                -What 'Finding the GitHub repository (is gh signed in, and is this a clone of it?)' | Select-Object -First 1)
    }
    $Repository = "$Repository".Trim()
    # Where installed copies look, and so where the release goes first.
    $target = $Repository
    if ($separate) { $target = $ReleasesRepository }
    if ($AlsoInSourceRepository -and $Repository -eq $target) { throw "$target is this program's own repository; leave -ReleasesRepository out to publish there." }

    if ($VerifyOnly) {
        Write-Step "What an installed copy of $target is offered"
        Show-Offer @(Get-Offer @(Get-PublishedRelease $target))
        return
    }

    # ------------------------------------------------------------------------------------ 1. checks
    Write-Step '1. Checking the project'
    $pomPath = Join-Path $ProjectDir $Pom
    if (-not (Test-Path -LiteralPath $pomPath)) { throw "No $Pom in $ProjectDir." }
    [xml]$pomXml = Get-Content -LiteralPath $pomPath -Raw -Encoding UTF8
    $version = "$($pomXml.project.version)".Trim()
    if ($version -notmatch '^\d+\.\d+\.\d+$') { throw "The version in $Pom is '$version'; a release needs MAJOR.MINOR.PATCH." }
    $tag = "v$version"
    $title = $Title.Replace('{version}', $version)
    if (-not $SigningKey) { $SigningKey = $env:DESKTOP_UPDATER_SIGNING_KEY }
    $assets = @(Resolve-ReleaseAsset -Name $AssetName -Glob $AssetGlob -Version $version -Signed:([bool]$SigningKey))
    $names = @($assets | ForEach-Object { $_.Name })
    Write-Ok "Version $version of $target -> tag $tag, '$title', $($names -join ' and ')"

    $dirty = @((Invoke-Native -Exe 'git' -Arguments @('status', '--porcelain')).Output)
    if ($dirty.Count -gt 0) {
        if (-not $DryRun) { throw "The working tree has uncommitted changes; a release is built from a commit.`n$($dirty -join "`n")" }
        Write-Note "The working tree has $($dirty.Count) uncommitted change(s); a real run stops here."
    } else {
        Write-Ok 'The working tree is clean'
    }

    $head = (Invoke-Checked -Exe 'git' -Arguments @('rev-parse', 'HEAD') -What 'Reading HEAD' | Select-Object -First 1)
    $tagCommit = (Invoke-Native -Exe 'git' -Arguments @('rev-parse', '-q', '--verify', "refs/tags/${tag}^{commit}") -Quiet).Output | Select-Object -First 1
    $tagToCreate = $false
    if ($tagCommit) {
        if ($tagCommit -ne $head) {
            throw "Tag $tag is at $($tagCommit.Substring(0, 7)) but HEAD is $($head.Substring(0, 7)). Check out the tag, or the release would not be the tagged code."
        }
        Write-Ok "Tag $tag is at HEAD"
    } elseif ($CreateTag) {
        $tagToCreate = $true
        Write-Ok "Tag $tag does not exist yet and will be created at HEAD ($($head.Substring(0, 7)))"
    } elseif ($DryRun) {
        Write-Note "Tag $tag does not exist yet; a real run stops here (-CreateTag makes it)."
    } else {
        throw "Tag $tag does not exist. Create it (the maven-release-tag skill does), or pass -CreateTag to tag HEAD."
    }

    if ($separate) {
        $visibility = (Invoke-Native -Exe 'gh' -Arguments @('repo', 'view', $target, '--json', 'visibility', '--jq', '.visibility') -Quiet).Output | Select-Object -First 1
        if ("$visibility".Trim() -ne 'PUBLIC') { throw "$target does not exist or is not public; installed copies read its releases without signing in." }
        Write-Ok "Releases go to $target, which is public"
        # Beside the code gh checks this itself (--verify-tag). Here GitHub makes the release's tag in the
        # other repository, and nothing would say that the commit it was built from is on this machine only.
        if ($tagCommit) {
            $tagHere = (Invoke-Checked -Exe 'git' -Arguments @('rev-parse', "refs/tags/$tag") -What "Reading tag $tag" | Select-Object -First 1)
            $onOrigin = (Invoke-Checked -Exe 'git' -Arguments @('ls-remote', '--tags', 'origin', "refs/tags/$tag") -What 'Reading the tags of origin' | Select-Object -First 1)
            if ("$onOrigin".Split("`t")[0] -ne $tagHere) {
                if (-not $DryRun) { throw "Tag $tag is not on origin as it is here. Push it first: git push origin $tag" }
                Write-Note "Tag $tag is not on origin as it is here; a real run stops here."
            } else {
                Write-Ok "Tag $tag is on origin"
            }
        }
    }

    $repositories = @($target)
    if ($AlsoInSourceRepository) { $repositories += $Repository }
    foreach ($repo in $repositories) {
        if ((Invoke-Native -Exe 'gh' -Arguments @('release', 'view', $tag, '-R', $repo, '--json', 'tagName') -Quiet).Code -eq 0) {
            throw "$repo already has a release $tag. Bump the version; a published release is not replaced."
        }
        Write-Ok "No release $tag in $repo yet"
    }

    foreach ($before in @(Get-Offer @(Get-PublishedRelease $target))) {
        $for = ''
        if ($assets.Count -gt 1) { $for = " for $($before.Glob)" }
        if ($before.Offered -and $before.Offered.Number -ge [version]$version) {
            throw "The newest published release$for is $($before.Offered.Tag); $version is not newer, so no installed copy would be offered it."
        }
        if ($before.Offered) { Write-Ok "Newer than the newest published release$for ($($before.Offered.Tag))" } else { Write-Ok "The first release$for an installed copy can be offered" }
    }

    if (-not $NotesFile) {
        $default = Join-Path $ProjectDir "docs\release-notes\$tag.md"
        if (Test-Path -LiteralPath $default) { $NotesFile = $default }
    } elseif (-not [System.IO.Path]::IsPathRooted($NotesFile)) {
        $NotesFile = Join-Path $ProjectDir $NotesFile
    }
    $notesText = ''
    if ($NotesFile) {
        if (-not (Test-Path -LiteralPath $NotesFile)) { throw "The notes file $NotesFile is not there." }
        $notesText = "$(Get-Content -LiteralPath $NotesFile -Raw -Encoding UTF8)"
        Write-Ok "What's new: $NotesFile"
    } elseif ($separate) {
        throw "No notes file (docs\release-notes\$tag.md). Customers read it as ""What's new"", and GitHub could only list the commits of $target, which has none of the program's."
    } else {
        Write-Note "No notes file (docs\release-notes\$tag.md): customers will read GitHub's list of commits as ""What's new""."
    }
    if ($SigningKey) {
        if (-not (Test-Path -LiteralPath $SigningKey)) {
            throw "The signing key $SigningKey is not there. Publishing without it would give programs that expect a signature a release they refuse."
        }
        if (-not $AppName) { throw '-AppName is needed with a signing key: the program''s name as AppUpdater.builder("...") has it.' }
        $SigningKey = (Resolve-Path -LiteralPath $SigningKey).Path
        Write-Ok "Will be signed for '$AppName' with $SigningKey"
    } else {
        Write-Note 'No signing key: the release will not be signed (fine unless the program uses .signedBy).'
    }
    $isRequired = $Required.IsPresent -or (Test-RequiredMark $notesText)
    if ($isRequired) {
        Write-Note "This release is REQUIRED: every copy older than $version must install it and gets no ""Skip this version""."
    } else {
        Write-Ok 'Not a required release: copies may skip or postpone it (-Required changes that)'
    }

    # ------------------------------------------------------------------------------------- 2. build
    $started = Get-Date
    if ($SkipBuild) {
        Write-Step '2. Building the installer (skipped)'
    } else {
        if (-not $BuildScript) { throw 'Give -BuildScript (the project''s packaging script), or -SkipBuild to use an installer already built.' }
        $buildPath = Join-Path $ProjectDir $BuildScript
        if (-not (Test-Path -LiteralPath $buildPath)) { throw "The packaging script $buildPath is not there." }
        Write-Step "2. Building the installer ($BuildScript)"
        # jpackage leaves the installer and the program it packs read-only, and "mvn clean" cannot delete
        # a read-only file on Windows: a build after an earlier one would stop before it begins.
        if (-not $StagingDir) { $StagingDir = Join-Path $ProjectDir 'target\release' }
        foreach ($folder in @((Join-Path $ProjectDir $InstallerDir), $StagingDir)) {
            if (Test-Path -LiteralPath $folder) {
                Get-ChildItem -LiteralPath $folder -Recurse -File -Force |
                    Where-Object { $_.IsReadOnly } | ForEach-Object { $_.IsReadOnly = $false }
            }
        }
        $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $buildPath) + $BuildArguments
        $build = Invoke-Native -Exe 'powershell.exe' -Arguments $arguments
        $build.Output | ForEach-Object { Write-Host "   $_" }
        if ($build.Code -ne 0) { throw "The packaging script failed (exit code $($build.Code))." }
    }

    # --------------------------------------------------------------------------------- 3. installer
    Write-Step '3. Finding the installer'
    $installerPath = Join-Path $ProjectDir $InstallerDir
    if (-not (Test-Path -LiteralPath $installerPath)) { throw "No folder $installerPath; did the packaging script run?" }
    $picked = @(Select-ReleaseFile -File @(Get-ChildItem -LiteralPath $installerPath -File) -Name $names -Version $version)
    foreach ($item in $picked) {
        $installer = $item.File
        if (-not $SkipBuild -and $installer.LastWriteTime -lt $started.AddSeconds(-5)) {
            throw "$($installer.Name) is older than this run ($($installer.LastWriteTime)); the packaging script did not rebuild it."
        }
        if ($installer.Length -lt 1MB) { throw "$($installer.Name) is only $($installer.Length) bytes; that is not an installer." }
        if ($installer.Extension -eq '.zip' -and -not (Test-ProgramZip -Path $installer.FullName)) {
            throw "$($installer.Name) holds no .exe at its top or in one folder there. A copy that updates from a zip (InstallerKind.ZIP) looks for its launcher in those two places and would refuse it."
        }
    }

    if (-not $StagingDir) { $StagingDir = Join-Path $ProjectDir 'target\release' }
    New-Item -ItemType Directory -Path $StagingDir -Force | Out-Null
    $files = @()   # everything the release carries, signatures too
    $publicKey = $null
    foreach ($item in $picked) {
        $staged = Join-Path $StagingDir $item.Name
        Copy-Item -LiteralPath $item.File.FullName -Destination $staged -Force
        # The copy inherits the installer's read-only flag; cleared so that the folder can be emptied by hand.
        Set-ItemProperty -LiteralPath $staged -Name IsReadOnly -Value $false
        $file = Get-SentFile $staged
        $files += $file
        Write-Ok ("{0} -> {1} ({2:N1} MB)" -f $item.File.Name, $staged, ($file.Length / 1MB))
        Write-Ok "SHA-256 $($file.Sha256)"
        if (-not $SigningKey) { continue }

        $signatureFile = "$staged.sig"
        Remove-Item -LiteralPath $signatureFile -Force -ErrorAction SilentlyContinue
        $signed = Invoke-SigningTool -WorkDir $StagingDir -Arguments @('sign', '--key', $SigningKey, '--app', $AppName,
            '--version', $version, '--file', $staged, '--out', $signatureFile)
        if ($signed.Code -ne 0 -or -not (Test-Path -LiteralPath $signatureFile)) { throw "Signing $($item.Name) failed." }
        # Checked at once with the key's public half: what goes up is what a program will accept.
        if (-not $publicKey) { $publicKey = (Invoke-SigningTool -WorkDir $StagingDir -Arguments @('public', '--key', $SigningKey)).Output | Select-Object -Last 1 }
        $checked = Invoke-SigningTool -WorkDir $StagingDir -Arguments @('verify', '--public', "$publicKey", '--app', $AppName,
            '--version', $version, '--file', $staged, '--sig', $signatureFile)
        if ($checked.Code -ne 0) { throw "The signature just made for $($item.Name) does not verify; nothing was published." }
        $files += Get-SentFile $signatureFile
        Write-Ok "Signed: $(Split-Path -Leaf $signatureFile) (verifies with public key $publicKey)"
    }

    if ($DryRun) {
        Write-Step 'Dry run: nothing was published'
        if ($tagToCreate) { Write-Host "   would create and push tag $tag" }
        Write-Host "   would create release '$title' on $target with $($names -join ' and ')"
        if ($isRequired) { Write-Host "   would mark it required for every copy older than $version" }
        if ($SigningKey) { Write-Host "   would publish the signature $(@($names | ForEach-Object { "$_.sig" }) -join ' and ') beside it" }
        if ($AlsoInSourceRepository) { Write-Host "   would create the same release on $Repository" }
        return
    }

    # ----------------------------------------------------------------------------------- 4. publish
    Write-Step "4. Publishing $tag"
    if ($tagToCreate) {
        Invoke-Checked -Exe 'git' -Arguments @('tag', '-a', $tag, '-m', $title) -What "Creating tag $tag" | Out-Null
        Invoke-Checked -Exe 'git' -Arguments @('push', 'origin', $tag) -What "Pushing tag $tag" | Out-Null
        Write-Ok "Tag $tag created and pushed"
    }
    $release = @('release', 'create', $tag) + @($files | ForEach-Object { $_.Path }) + @('--title', $title)
    if ($isRequired -and -not (Test-RequiredMark $notesText)) {
        # The mark goes at the end of the description. Written without a byte-order mark, which would
        # otherwise open the release's text.
        $marked = Join-Path $StagingDir "$tag-notes.md"
        [System.IO.File]::WriteAllText($marked, (Add-RequiredMark $notesText), (New-Object System.Text.UTF8Encoding($false)))
        $release += @('--notes-file', $marked)
        if (-not $NotesFile) { $release += '--generate-notes' }
    } elseif ($NotesFile) {
        $release += @('--notes-file', $NotesFile)
    } else {
        $release += '--generate-notes'
    }
    if ($PreRelease) { $release += '--prerelease' }
    # --verify-tag only beside the code: in a repository that holds releases alone, GitHub makes the tag.
    $create = $release + @('-R', $target)
    $what = "Creating the release in $target (does it have a first commit?)"
    if (-not $separate) { $create += '--verify-tag'; $what = "Creating the release (is tag $tag pushed?)" }
    $url = Invoke-Checked -Exe 'gh' -Arguments $create -What $what
    Write-Ok "Published: $($url | Select-Object -Last 1)"

    # ------------------------------------------------------------------------------------ 5. verify
    Write-Step '5. Reading the release back as the program does'
    $releases = @(Get-PublishedRelease $target)
    $after = @(Get-Offer $releases)
    Show-Offer $after
    $problems = @()
    for ($i = 0; $i -lt $assets.Count; $i++) {
        $found = $after[$i]
        $who = 'an installed copy'
        if ($assets.Count -gt 1) { $who = "a copy that looks for $($found.Glob)" }
        if (-not $found.Offered -or $found.Offered.Tag -ne $tag) {
            $problems += "$who is not offered $tag"
            continue
        }
        if ($found.Offered.Asset -ne $assets[$i].Name) { $problems += "$who is offered the file $($found.Offered.Asset), not $($assets[$i].Name)" }
        if ($isRequired -and (-not $found.Minimum -or $found.Minimum.Tag -ne $tag)) { $problems += "it was to be required, and $who does not read it so" }
        if ($SigningKey -and -not $found.Offered.Signature) { $problems += "the signature of $($assets[$i].Name) is not among its files" }
    }
    $problems += @(Get-PublishedFileProblem -Release ($releases | Where-Object { $_.tag_name -eq $tag } | Select-Object -First 1) -File $files)
    if ($problems.Count -gt 0) { throw "The release is published but not right: $($problems -join '; ')." }
    Write-Ok "GitHub holds all $($files.Count) file(s) as they were sent"
    Write-Ok "Release $tag is what installed copies will be offered"

    # ------------------------------------------------------------------- 6. beside the code as well
    if ($AlsoInSourceRepository) {
        # Last, because nobody's update waits for it: installed copies read the other repository.
        Write-Step "6. Publishing $tag in $Repository as well"
        $copy = Invoke-Native -Exe 'gh' -Arguments ($release + @('-R', $Repository, '--verify-tag'))
        if ($copy.Code -ne 0) {
            throw "$tag is published in $target and installed copies are offered it, but not in $Repository (gh exited with $($copy.Code)). Create that one by hand with the files in ${StagingDir}: gh release create $tag -R $Repository --verify-tag"
        }
        $held = @(Get-PublishedRelease $Repository) | Where-Object { $_.tag_name -eq $tag } | Select-Object -First 1
        $problems = @(Get-PublishedFileProblem -Release $held -File $files)
        if ($problems.Count -gt 0) { throw "$tag is published in $target and installed copies are offered it, but its copy in $Repository is not right: $($problems -join '; ')." }
        Write-Ok "Published: $($copy.Output | Select-Object -Last 1)"
    }
} finally {
    Pop-Location
}
