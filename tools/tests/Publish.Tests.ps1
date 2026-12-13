<#
.SYNOPSIS
    Tests for tools/Publish.psm1 and tools/publish-release.ps1, with no test framework so it runs as it is in
    Windows PowerShell 5.1 and in PowerShell 7:

        powershell -NoProfile -File tools/tests/Publish.Tests.ps1
        pwsh -NoProfile -File tools/tests/Publish.Tests.ps1

    Exits 1 when a case fails. Nothing is published: gh is a function in this file that stands in for GitHub,
    and git works in a temporary folder whose origin is another folder there. Signing uses a stand-in for
    java. The module's cases run on every system; the script publishes what Windows copies look for and
    starts powershell.exe, so its cases run on Windows.
#>
$ErrorActionPreference = 'Stop'
$tools = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $tools 'Publish.psm1') -Force

$script:failures = 0
$script:passed = 0
$windows = $env:OS -eq 'Windows_NT'
$root = Join-Path ([System.IO.Path]::GetTempPath()) ('publish-tests-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $root)

function Test-Case {
    param([string]$Name, [scriptblock]$Body, [string]$SkipBecause)
    if ($SkipBecause) {
        Write-Host "skip  $Name ($SkipBecause)"
        return
    }
    try {
        & $Body
        $script:passed++
        Write-Host "ok    $Name"
    } catch {
        $script:failures++
        Write-Host "FAIL  $Name"
        Write-Host "      $($_.Exception.Message)"
    }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$What = 'value')
    if ($Expected -is [array] -or $Actual -is [array]) {
        $e = @($Expected) -join ' | '
        $a = @($Actual) -join ' | '
        if ($e -cne $a) { throw "$What`: expected [$e], got [$a]" }
    } elseif ($Expected -cne $Actual) {
        throw "$What`: expected '$Expected', got '$Actual'"
    }
}

function Assert-Contains {
    param([string]$Text, [string]$Actual, [string]$What = 'value')
    if (-not $Actual -or -not $Actual.Contains($Text)) { throw "$What`: expected it to contain '$Text', got '$Actual'" }
}

function Assert-Throws {
    param([scriptblock]$Body, [string]$Containing)
    try { [void](& $Body) } catch {
        Assert-Contains $Containing $_.Exception.Message 'error'
        return
    }
    throw "did not throw '$Containing'"
}

# --- releases and files as GitHub and a packaging script leave them -----------------------------------

function New-Asset {
    param([string]$Name, [long]$Size = 5MB, [string]$Digest = 'sha256:00', [string]$State = 'uploaded')
    return [pscustomobject]@{ name = $Name; size = $Size; digest = $Digest; state = $State }
}

function New-Release {
    param([string]$Tag, [string[]]$File = @(), [switch]$Draft, [switch]$PreRelease, [string]$Body = 'notes')
    return [pscustomobject]@{
        tag_name = $Tag; name = "App $Tag"; body = $Body; draft = [bool]$Draft; prerelease = [bool]$PreRelease
        assets = @($File | ForEach-Object { New-Asset $_ })
    }
}

function New-BuiltFile {
    # Small files of these names in a folder, as Get-ChildItem gives them.
    param([string]$Folder, [string[]]$Name)
    $path = Join-Path $root $Folder
    [void](New-Item -ItemType Directory -Path $path -Force)
    foreach ($file in $Name) { Set-Content -LiteralPath (Join-Path $path $file) -Value 'x' }
    return @(Get-ChildItem -LiteralPath $path -File)
}

function New-Zip {
    # A zip with entries of these names, written as they are given; -Size is each one's, uncompressed.
    param([string]$Path, [string[]]$Entry, [int]$Size = 1)
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($name in $Entry) {
            $stream = $zip.CreateEntry($name, [System.IO.Compression.CompressionLevel]::NoCompression).Open()
            $stream.Write((New-Object byte[] $Size), 0, $Size)
            $stream.Dispose()
        }
    } finally {
        $zip.Dispose()
    }
}

# --- what stands in for GitHub and for the signing tool ------------------------------------------------

# Repositories by name. Each has its visibility, its releases as the API gives them, and the git folder its
# tags are in; one with no such folder holds releases alone, and GitHub makes their tags.
function Set-StandInGitHub {
    param([hashtable]$Repositories)
    $global:StandInGitHub = @{
        Repositories = $Repositories
        Own          = 'owner/app'   # what the project is a clone of
        Calls        = New-Object System.Collections.Generic.List[string]
        Creates      = New-Object System.Collections.Generic.List[object]
        Spoil        = $null         # what happens to a release before it is read back, for one case
        RefuseIn     = ''            # a repository that takes no release, for one case
    }
}

function Get-StandInRelease {
    param([string]$Repository)
    return $global:StandInGitHub.Repositories[$Repository].Releases
}

function global:gh {
    $given = [string[]]@($args)
    $github = $global:StandInGitHub
    $github.Calls.Add($given -join ' ')
    $global:LASTEXITCODE = 0
    $option = @{}
    $plain = @()
    for ($i = 0; $i -lt $given.Count; $i++) {
        if ($given[$i] -in '--verify-tag', '--generate-notes', '--prerelease') { $option[$given[$i]] = $true }
        elseif ($given[$i].StartsWith('-')) { $option[$given[$i]] = $given[$i + 1]; $i++ }
        else { $plain += $given[$i] }
    }
    $command = $plain[0..1] -join ' '
    if ($command -eq 'repo view') {
        $name = $github.Own
        if ($plain.Count -gt 2) { $name = $plain[2] }
        if (-not $github.Repositories.ContainsKey($name)) { $global:LASTEXITCODE = 1; return }
        if ($option['--json'] -eq 'visibility') { return $github.Repositories[$name].Visibility }
        return $name
    }
    if ($plain[0] -eq 'api' -and $plain[1] -match '^repos/([^/]+/[^/]+)/releases\?per_page=30$') {
        return ConvertTo-Json -InputObject ([object[]]@($github.Repositories[$Matches[1]].Releases)) -Depth 6
    }
    $repository = $github.Repositories[$option['-R']]
    $tag = $plain[2]
    if ($command -eq 'release view') {
        if (@($repository.Releases | Where-Object { $_.tag_name -eq $tag }).Count -gt 0) { return "{`"tagName`":`"$tag`"}" }
        $global:LASTEXITCODE = 1
        return
    }
    if ($command -eq 'release create') {
        if ($github.RefuseIn -eq $option['-R']) { $global:LASTEXITCODE = 1; return }
        if ($option['--verify-tag']) {
            $there = $null
            if ($repository.Origin) { $there = & git -C $repository.Origin tag --list $tag }
            $global:LASTEXITCODE = 0
            if (-not $there) { $global:LASTEXITCODE = 1; return }
        }
        $body = ''
        if ($option['--notes-file']) { $body = [System.IO.File]::ReadAllText($option['--notes-file']) }
        if ($option['--generate-notes']) { $body += 'a generated list of commits' }
        $files = @($plain | Select-Object -Skip 3 | ForEach-Object {
                $digest = (Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash.ToLowerInvariant()
                [pscustomobject]@{
                    name = Split-Path -Leaf $_; size = (Get-Item -LiteralPath $_).Length; digest = "sha256:$digest"; state = 'uploaded'
                }
            })
        $release = [pscustomobject]@{
            tag_name = $tag; name = $option['--title']; body = $body; draft = $false; prerelease = [bool]$option['--prerelease']
            assets = $files
        }
        $github.Creates.Add([pscustomobject]@{ Repository = $option['-R']; Tag = $tag; VerifyTag = [bool]$option['--verify-tag'] })
        if ($github.Spoil) { & $github.Spoil $release }
        $repository.Releases = @($release) + @($repository.Releases)
        return "https://github.com/$($option['-R'])/releases/tag/$tag"
    }
    throw "The stand-in for gh was asked something it does not know: $($given -join ' ')"
}

# ReleaseSignature.java's sign, public and verify. What is signed is what that signs, left readable.
function global:java {
    $given = [string[]]@($args)
    $option = @{}
    for ($i = 2; $i -lt $given.Count; $i += 2) { $option[$given[$i]] = $given[$i + 1] }
    $global:LASTEXITCODE = 0
    if ($given[1] -eq 'public') { return 'PUBLIC-HALF' }
    $signature = "$($option['--app']) $($option['--version']) $((Get-FileHash -LiteralPath $option['--file'] -Algorithm SHA256).Hash)"
    if ($given[1] -eq 'sign') {
        [System.IO.File]::WriteAllText($option['--out'], $signature)
        return
    }
    if ($given[1] -eq 'verify') {
        $valid = $option['--public'] -eq 'PUBLIC-HALF' -and [System.IO.File]::ReadAllText($option['--sig']) -eq $signature
        if (-not $valid) { $global:LASTEXITCODE = 1 }
        return
    }
    throw "The stand-in for java was asked something it does not know: $($given -join ' ')"
}

# --- a project to publish --------------------------------------------------------------------------------

function Invoke-Git {
    # git says what it did on stderr, which 'Stop' would take for a failure in Windows PowerShell.
    $before = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $said = & git @args 2>&1 | ForEach-Object { "$_" } } finally { $ErrorActionPreference = $before }
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') failed: $($said -join ' ')" }
    return $said
}

function New-Project {
    # A committed project of version 1.2.0 whose packaging script leaves the given files in target\installer,
    # with the tag v1.2.0 pushed to an origin of its own. A name that ends in .zip is a zip of the program.
    param(
        [string]$Name, [string[]]$Makes,
        [switch]$NoTag, [switch]$TagNotPushed, [switch]$NoNotes,
        [string[]]$ZipEntry = @('App/App.exe', 'App/runtime/bin/java.exe')
    )
    $folder = Join-Path $root $Name
    $project = Join-Path $folder 'app'
    $origin = Join-Path $folder 'origin.git'
    $prepared = Join-Path $folder 'prepared'
    foreach ($path in (Join-Path $project 'packaging'), (Join-Path $project 'docs\release-notes'), $prepared) {
        [void](New-Item -ItemType Directory -Path $path -Force)
    }
    $size = 1MB
    foreach ($file in $Makes) {
        $size += 4096   # no two files alike, so one published in another's place is noticed
        $path = Join-Path $prepared $file
        if ($file -like '*.zip') { New-Zip -Path $path -Entry $ZipEntry -Size $size } else { [System.IO.File]::WriteAllBytes($path, (New-Object byte[] $size)) }
    }
    Set-Content -LiteralPath (Join-Path $project 'pom.xml') -Encoding Ascii -Value '<project><version>1.2.0</version></project>'
    Set-Content -LiteralPath (Join-Path $project '.gitignore') -Encoding Ascii -Value 'target/'
    if (-not $NoNotes) { Set-Content -LiteralPath (Join-Path $project 'docs\release-notes\v1.2.0.md') -Encoding Ascii -Value 'Faster reports.' }
    Set-Content -LiteralPath (Join-Path $project 'packaging\package.ps1') -Encoding Ascii -Value @'
$ErrorActionPreference = 'Stop'
$project = Split-Path -Parent $PSScriptRoot
$out = Join-Path $project 'target\installer'
[void](New-Item -ItemType Directory -Path $out -Force)
Get-ChildItem -LiteralPath (Join-Path (Split-Path -Parent $project) 'prepared') -File | ForEach-Object {
    $made = Join-Path $out $_.Name
    Copy-Item -LiteralPath $_.FullName -Destination $made
    (Get-Item -LiteralPath $made).LastWriteTime = Get-Date
}
'@
    [void](Invoke-Git init -q --bare $origin)
    [void](Invoke-Git init -q $project)
    [void](Invoke-Git -C $project remote add origin $origin)
    Save-Project $project
    if (-not $NoTag) {
        [void](Invoke-Git -C $project tag -a v1.2.0 -m 'App 1.2.0')
        if (-not $TagNotPushed) { [void](Invoke-Git -C $project push -q origin v1.2.0) }
    }
    Set-StandInGitHub @{
        'owner/app'          = @{ Visibility = 'PRIVATE'; Releases = @(); Origin = $origin }
        'owner/app-releases' = @{ Visibility = 'PUBLIC'; Releases = @(); Origin = $null }
    }
    return $project
}

function Save-Project {
    param([string]$Project)
    [void](Invoke-Git -C $Project add .)
    [void](Invoke-Git -C $Project commit -q -m 'App 1.2.0')
}

function Get-SharedArgument {
    # What a project's packaging\release.ps1 hands the shared script, with -And in place or on top for one case.
    param([string]$Project, [hashtable]$And = @{})
    $arguments = @{
        ProjectDir = $Project; Title = 'App {version}'; AssetName = 'App-{version}-setup.exe'; AssetGlob = '*-setup.exe'
        BuildScript = 'packaging\package.ps1'
    }
    foreach ($key in $And.Keys) { $arguments[$key] = $And[$key] }
    return $arguments
}

function Invoke-Publish {
    # Runs the release script with the stand-ins, and returns what it said and the error that stopped it, if any.
    param([hashtable]$With, [string]$Script = (Join-Path $tools 'publish-release.ps1'))
    foreach ($tool in 'gh', 'java') {
        if ((Get-Command $tool).CommandType -ne 'Function') { throw "$tool is not the stand-in; nothing is run." }
    }
    $global:StandInGitHub.Calls.Clear()
    $global:StandInGitHub.Creates.Clear()
    $said = New-Object System.Collections.Generic.List[string]
    $problem = ''
    try { & $Script @With 6>&1 | ForEach-Object { $said.Add("$_") } } catch { $problem = $_.Exception.Message }
    return [pscustomobject]@{ Said = $said -join "`n"; Error = $problem }
}

function Assert-Published {
    # The run ended well, and the repository has the one release with exactly these files.
    param($Run, [string]$Repository, [string[]]$File)
    if ($Run.Error) { throw "it stopped: $($Run.Error)" }
    $releases = @(Get-StandInRelease $Repository)
    Assert-Equal 1 $releases.Count "releases in $Repository"
    Assert-Equal $File @($releases[0].assets | ForEach-Object { $_.name }) "files in $Repository"
    Assert-Contains 'Release v1.2.0 is what installed copies will be offered' $Run.Said 'output'
}

function Assert-Stopped {
    # The run stopped for this reason before anything was published.
    param($Run, [string]$Because)
    Assert-Contains $Because $Run.Error 'error'
    Assert-Equal 0 $global:StandInGitHub.Creates.Count 'releases created'
}

function Assert-OnlySaid {
    # The run ended well and published nothing, as -DryRun and -VerifyOnly do.
    param($Run)
    Assert-Equal '' $Run.Error 'error'
    Assert-Equal 0 $global:StandInGitHub.Creates.Count 'releases created'
}

# A program that ships a setup and a zip.
$both = @{
    AssetName = 'App-{version}-setup.exe', 'App-{version}-windows-x64.zip'
    AssetGlob = '*-setup.exe', '*-windows-x64.zip'
}
$bothFiles = 'App-1.2.0-setup.exe', 'App-1.2.0-windows-x64.zip'

$saved = @{}
foreach ($name in 'DESKTOP_UPDATER_HOME', 'DESKTOP_UPDATER_SIGNING_KEY', 'GIT_CONFIG_GLOBAL', 'GIT_CONFIG_NOSYSTEM') {
    $saved[$name] = [Environment]::GetEnvironmentVariable($name)
}

try {
    # ------------------------------------------------------------------------------------ the module

    Test-Case 'a tag is read as the library reads it' {
        Assert-Equal '2.5.0' "$((ConvertTo-ReleaseVersion 'v2.5.0').Number)" 'v2.5.0'
        Assert-Equal '2.5.0' "$((ConvertTo-ReleaseVersion '2.5').Number)" 'two numbers'
        Assert-Equal '2.0.0' "$((ConvertTo-ReleaseVersion 'V2').Number)" 'one number'
        Assert-Equal '1.2.3.4' "$((ConvertTo-ReleaseVersion 'v1.2.3.4').Number)" 'four numbers'
        Assert-Equal $false (ConvertTo-ReleaseVersion 'v2.5.0').Suffix 'a full release'
        Assert-Equal $true (ConvertTo-ReleaseVersion 'v2.5.0-beta.1').Suffix 'a pre-release'
        Assert-Equal $false (ConvertTo-ReleaseVersion 'v2.5.0+build.7').Suffix 'build metadata is no pre-release'
        foreach ($tag in 'latest', 'v1.2.3.4.5', 'release-2.5.0', 'v2.5.0 final', '', $null, 'v20251213120000') {
            Assert-Equal $true ($null -eq (ConvertTo-ReleaseVersion $tag)) "'$tag' is no version"
        }
    }

    Test-Case 'the newest by number is offered, and each other release says why not' {
        $found = Get-OfferedRelease -Glob '*-setup.exe' -Release @(
            (New-Release 'v2.9.0' 'App-2.9.0-setup.exe'),
            (New-Release 'v2.10.0' 'App-2.10.0-setup.exe', 'notes.txt'),
            (New-Release 'v3.0.0' 'App-3.0.0-setup.exe' -Draft),
            (New-Release 'v2.11.0' 'App-2.11.0-setup.exe' -PreRelease),
            (New-Release 'v2.12.0-beta.1' 'App-2.12.0-setup.exe'),
            (New-Release 'v2.13.0' 'App-2.13.0-windows-x64.zip'),
            (New-Release 'nightly' 'App-nightly-setup.exe'))
        Assert-Equal 'v2.10.0' $found.Offered.Tag 'offered'
        Assert-Equal 'App-2.10.0-setup.exe' $found.Offered.Asset 'its file'
        Assert-Equal @('App-2.10.0-setup.exe', 'notes.txt') $found.Offered.Files 'all its files'
        Assert-Equal @('v3.0.0: it is a draft', 'v2.11.0: it is a pre-release', 'v2.12.0-beta.1: it is a pre-release',
            'v2.13.0: it has no file matching *-setup.exe', 'nightly: its tag is not a version') `
            @($found.PassedOver | ForEach-Object { "$($_.Tag): $($_.Reason)" }) 'passed over'
    }

    Test-Case 'a program that follows pre-releases is offered them' {
        $releases = @((New-Release 'v2.12.0-beta.1' 'App-2.12.0-setup.exe'), (New-Release 'v2.10.0' 'App-2.10.0-setup.exe'))
        Assert-Equal 'v2.12.0-beta.1' (Get-OfferedRelease -Release $releases -Glob '*-setup.exe' -WithPreReleases $true).Offered.Tag 'offered'
        Assert-Equal 'v2.10.0' (Get-OfferedRelease -Release $releases -Glob '*-setup.exe').Offered.Tag 'offered to the others'
    }

    Test-Case 'a repository with no release, or none whose file is there, offers nothing' {
        Assert-Equal $true ($null -eq (Get-OfferedRelease -Glob '*-setup.exe' -Release @()).Offered) 'no release'
        Assert-Equal $true ($null -eq (Get-OfferedRelease -Glob '*-setup.exe' -Release $null).Offered) 'nothing read'
        $only = New-Release 'v1.0.0' 'App-1.0.0-setup.exe'
        $only.assets[0].state = 'starter'
        Assert-Equal $true ($null -eq (Get-OfferedRelease -Glob '*-setup.exe' -Release $only).Offered) 'an upload that did not finish'
    }

    Test-Case 'copies from a setup and copies from a zip are each offered their own file' {
        $releases = @((New-Release 'v1.1.0' 'App-1.1.0-windows-x64.zip'),
            (New-Release 'v1.0.0' 'App-1.0.0-setup.exe', 'App-1.0.0-windows-x64.zip'))
        $setup = Get-OfferedRelease -Release $releases -Glob '*-setup.exe'
        $zip = Get-OfferedRelease -Release $releases -Glob '*-windows-x64.zip'
        Assert-Equal 'v1.0.0 App-1.0.0-setup.exe' "$($setup.Offered.Tag) $($setup.Offered.Asset)" 'setup'
        Assert-Equal 'v1.1.0 App-1.1.0-windows-x64.zip' "$($zip.Offered.Tag) $($zip.Offered.Asset)" 'zip'
    }

    Test-Case 'a required release stays required after a later one, and one newer than the offer asks nothing' {
        $mark = "Text`n<!--update:required-->"
        $releases = @((New-Release 'v2.9.0' 'App-2.9.0-setup.exe'), (New-Release 'v2.7.0' 'App-2.7.0-setup.exe' -Body $mark),
            (New-Release 'v2.6.0' 'App-2.6.0-setup.exe' -Body $mark), (New-Release 'v3.0.0' -Body $mark))
        $found = Get-OfferedRelease -Glob '*-setup.exe' -Release $releases
        Assert-Equal 'v2.9.0' $found.Offered.Tag 'offered'
        Assert-Equal 'v2.7.0' $found.Minimum.Tag 'minimum'
        Assert-Equal $true ($null -eq (Get-OfferedRelease -Glob '*-setup.exe' -Release $releases[0]).Minimum) 'nothing required'
    }

    Test-Case 'a release is signed when the signature beside the copy''s own file is there' {
        $release = New-Release 'v1.0.0' 'App-1.0.0-setup.exe', 'App-1.0.0-windows-x64.zip', 'App-1.0.0-windows-x64.zip.sig'
        Assert-Equal 'App-1.0.0-windows-x64.zip.sig' (Get-OfferedRelease -Release $release -Glob '*.zip').Offered.Signature 'zip'
        Assert-Equal $true ($null -eq (Get-OfferedRelease -Release $release -Glob '*-setup.exe').Offered.Signature) 'setup'
    }

    Test-Case 'the line that marks a release required goes at the end, once' {
        Assert-Equal "Faster reports.`n`n<!-- update: required -->`n" (Add-RequiredMark "Faster reports.`r`n") 'added'
        Assert-Equal "<!-- update: required -->`n" (Add-RequiredMark '') 'to no text'
        Assert-Equal 'x <!--  update : required --> y' (Add-RequiredMark 'x <!--  update : required --> y') 'already there'
        Assert-Equal $false (Test-RequiredMark 'this update is required') 'words are no mark'
    }

    Test-Case 'each published name goes with its own pattern' {
        $assets = @(Resolve-ReleaseAsset -Name $both.AssetName -Glob $both.AssetGlob -Version '1.2.0' -Signed)
        Assert-Equal $bothFiles @($assets | ForEach-Object { $_.Name }) 'names'
        Assert-Equal $both.AssetGlob @($assets | ForEach-Object { $_.Glob }) 'patterns'
    }

    Test-Case 'a name its pattern would not find, or a pattern that finds two files, is refused' {
        Assert-Throws { Resolve-ReleaseAsset -Name 'App-{version}.exe' -Glob '*-setup.exe' -Version '1.2.0' } `
            "published as 'App-1.2.0.exe', which does not match '*-setup.exe'"
        Assert-Throws { Resolve-ReleaseAsset -Name 'a.exe', 'a.zip' -Glob '*.exe' -Version '1.2.0' } 'has 2 file(s) and -AssetGlob has 1 pattern(s)'
        Assert-Throws { Resolve-ReleaseAsset -Name 'a.zip', 'a.exe' -Glob 'a*', '*.exe' -Version '1.2.0' } "'a*' is to find 'a.zip', but it matches 'a.exe' too"
        Assert-Throws { Resolve-ReleaseAsset -Name 'a.exe', 'A.exe' -Glob '*.exe', '*.exe' -Version '1.2.0' } 'Two files would both be published'
    }

    Test-Case 'a loose pattern is refused only when the release has signatures for it to find' {
        Assert-Equal 1 @(Resolve-ReleaseAsset -Name 'App-{version}-setup.exe' -Glob 'App-*' -Version '1.2.0').Count 'unsigned'
        Assert-Throws { Resolve-ReleaseAsset -Name 'App-{version}-setup.exe' -Glob 'App-*' -Version '1.2.0' -Signed } "it matches 'App-1.2.0-setup.exe.sig' too"
    }

    Test-Case 'a version is found in a file name whole, not as part of another' {
        foreach ($name in 'App-0.5.1.exe', 'App-0.5.1-setup.exe', 'App_v0.5.1_x64.msi', 'App-0.5.1.0.exe', '0.5.1.zip') {
            Assert-Equal $true (Test-FileVersion -Name $name -Version '0.5.1') $name
        }
        foreach ($name in 'App-0.5.10.exe', 'App-0.5.12-windows-x64.zip', 'App-10.5.1.exe', 'App-1.0.5.1.exe', 'App-0.5.1.2.exe', 'App-0x5x1.exe', 'App.exe') {
            Assert-Equal $false (Test-FileVersion -Name $name -Version '0.5.1') $name
        }
    }

    Test-Case 'the one file of the version is published, whatever its own name' {
        $files = New-BuiltFile 'pick-one' 'My Program-0.5.1.exe', 'My Program-0.5.10.exe', 'My Program-0.5.1.txt', 'helper.exe'
        $picked = @(Select-ReleaseFile -File $files -Name 'MyProgram-0.5.1-setup.exe' -Version '0.5.1')
        Assert-Equal 1 $picked.Count 'files picked'
        Assert-Equal 'My Program-0.5.1.exe -> MyProgram-0.5.1-setup.exe' "$($picked[0].File.Name) -> $($picked[0].Name)" 'picked'
    }

    Test-Case 'a setup and a zip are told apart, and come back in the order asked for' {
        $files = New-BuiltFile 'pick-both' 'App-1.2.0-windows-x64.zip', 'App 1.2.0.exe'
        Assert-Equal @('App 1.2.0.exe', 'App-1.2.0-windows-x64.zip') `
            @(Select-ReleaseFile -File $files -Name $bothFiles -Version '1.2.0' | ForEach-Object { $_.File.Name }) 'picked'
    }

    Test-Case 'a file that has its published name is that one, and no file is published twice' {
        $two = New-BuiltFile 'pick-exact' 'App-1.2.0-setup.exe', 'App-1.2.0-portable.exe'
        Assert-Equal 'App-1.2.0-setup.exe' @(Select-ReleaseFile -File $two -Name 'App-1.2.0-setup.exe' -Version '1.2.0')[0].File.Name 'by its name'
        $one = New-BuiltFile 'pick-twice' 'App-1.2.0-setup.exe'
        Assert-Throws { Select-ReleaseFile -File $one -Name 'App-1.2.0-portable.exe', 'App-1.2.0-setup.exe' -Version '1.2.0' } `
            "to publish as 'App-1.2.0-portable.exe', found 0"
    }

    Test-Case 'no file, or more than one to choose from, stops and says what is there' {
        $two = New-BuiltFile 'pick-two' 'App-1.2.0.exe', 'App-1.2.0.debug.exe'
        Assert-Throws { Select-ReleaseFile -File $two -Name 'App-1.2.0-setup.exe' -Version '1.2.0' } 'found 2. A packaging script that makes several'
        Assert-Throws { Select-ReleaseFile -File $two -Name 'App-1.2.0.zip' -Version '1.2.0' } 'Expected one .zip file of version 1.2.0'
        Assert-Throws { Select-ReleaseFile -File $two[0] -Name 'App-1.2.0.zip' -Version '1.2.0' } "Files there: $($two[0].Name)"
        Assert-Throws { Select-ReleaseFile -File @() -Name 'App-1.2.0.zip' -Version '1.2.0' } 'Files there: none'
    }

    Test-Case 'a zip holds a program when a launcher is at its top or in one folder there' {
        $folder = Join-Path $root 'zips'
        [void](New-Item -ItemType Directory -Path $folder)
        $expected = [ordered]@{ 'App.exe' = $true; 'App/App.exe' = $true; 'App\App.exe' = $true; 'build/App/App.exe' = $false; 'App/readme.txt' = $false }
        foreach ($launcher in $expected.Keys) {
            $zip = Join-Path $folder "$([guid]::NewGuid()).zip"
            New-Zip -Path $zip -Entry 'App/runtime/release', $launcher
            Assert-Equal $expected[$launcher] (Test-ProgramZip -Path $zip) "a zip with $launcher"
        }
        $not = Join-Path $folder 'not.zip'
        Set-Content -LiteralPath $not -Value 'not a zip'
        Assert-Throws { Test-ProgramZip -Path $not } 'not.zip is not a zip that can be read'
    }

    Test-Case 'what GitHub holds is compared with every file that was sent' {
        $sent = @([pscustomobject]@{ Name = 'a.exe'; Length = 10L; Sha256 = 'aa' }, [pscustomobject]@{ Name = 'a.zip'; Length = 20L; Sha256 = 'bb' })
        $held = New-Release 'v1.0.0'
        $held.assets = @((New-Asset 'a.zip' 20 'sha256:bb'), (New-Asset 'a.exe' 10 'sha256:aa'), (New-Asset 'a.dmg' 5))
        Assert-Equal 0 @(Get-PublishedFileProblem -Release $held -File $sent).Count 'as sent'
        $held.assets = @((New-Asset 'a.exe' 10 ''), (New-Asset 'a.zip' 19 'sha256:cc'))
        Assert-Equal @('GitHub holds 19 bytes of a.zip, which has 20 here', "GitHub's SHA-256 of a.zip is not the file's") `
            @(Get-PublishedFileProblem -Release $held -File $sent) 'another zip'
        $held.assets = @((New-Asset 'a.exe' 10 'sha256:aa'), (New-Asset 'a.zip' 20 'sha256:bb' 'starter'))
        Assert-Equal @('a.zip is not among its files') @(Get-PublishedFileProblem -Release $held -File $sent) 'an upload that did not finish'
        Assert-Equal @("the release is not among the repository's releases") @(Get-PublishedFileProblem -Release $null -File $sent) 'no release'
    }

    # ------------------------------------------------------------------------------------ the script

    $windowsOnly = ''
    if (-not $windows) { $windowsOnly = 'the script runs on Windows' }
    if ($windows) {
        # This computer's own git settings (hooks, signing, line endings) and signing key stay out of it.
        $gitConfig = Join-Path $root 'gitconfig'
        [System.IO.File]::WriteAllText($gitConfig, "[user]`n`tname = Tests`n`temail = tests@example.invalid`n[core]`n`tautocrlf = false`n")
        $env:GIT_CONFIG_GLOBAL = $gitConfig
        $env:GIT_CONFIG_NOSYSTEM = '1'
        $env:DESKTOP_UPDATER_SIGNING_KEY = ''
        $env:DESKTOP_UPDATER_HOME = Split-Path -Parent $tools
    }

    Test-Case 'the example as it is copied publishes one setup beside the code' -SkipBecause $windowsOnly {
        $project = New-Project 'example' 'My Program-1.2.0.exe' -NoTag
        $script = Join-Path $project 'packaging\release.ps1'
        Copy-Item -LiteralPath (Join-Path $tools 'release.example.ps1') -Destination $script
        Save-Project $project

        $run = Invoke-Publish @{ DryRun = $true } $script
        Assert-OnlySaid $run
        Assert-Contains 'Tag v1.2.0 does not exist yet; a real run stops here' $run.Said 'dry run before the tag'
        Assert-Contains "would create release 'My Program 1.2.0' on owner/app with MyProgram-1.2.0-setup.exe" $run.Said 'dry run'
        Assert-Stopped (Invoke-Publish @{} $script) 'Tag v1.2.0 does not exist.'

        # A copy older than a switch, or a switch misspelled: no release goes out in its place.
        Assert-Stopped (Invoke-Publish @{ CreateTag = $true; NotKnownHere = $true } $script) 'NotKnownHere'
        Assert-Published (Invoke-Publish @{ CreateTag = $true } $script) 'owner/app' 'MyProgram-1.2.0-setup.exe'
        Assert-Equal $true $global:StandInGitHub.Creates[0].VerifyTag 'beside the code the tag is checked'
        $release = @(Get-StandInRelease 'owner/app')[0]
        Assert-Equal 'My Program 1.2.0' $release.name 'title'
        Assert-Contains 'Faster reports.' $release.body 'notes'
        Assert-Equal 0 @(Get-StandInRelease 'owner/app-releases').Count 'releases anywhere else'

        Assert-Stopped (Invoke-Publish @{} $script) 'owner/app already has a release v1.2.0'
    }

    Test-Case 'without notes or a pushed tag beside the code, gh lists the commits and checks the tag' -SkipBecause $windowsOnly {
        $project = New-Project 'plain' 'App-1.2.0.exe' -NoNotes
        Assert-Published (Invoke-Publish (Get-SharedArgument $project)) 'owner/app' 'App-1.2.0-setup.exe'
        Assert-Equal 'a generated list of commits' @(Get-StandInRelease 'owner/app')[0].body 'notes'
        $project = New-Project 'plain-not-pushed' 'App-1.2.0.exe' -TagNotPushed
        Assert-Stopped (Invoke-Publish (Get-SharedArgument $project)) '(is tag v1.2.0 pushed?) failed (gh exited with 1)'
    }

    Test-Case 'a program shipped as a zip publishes the zip' -SkipBecause $windowsOnly {
        $project = New-Project 'zip' 'App-1.2.0-windows-x64.zip'
        $run = Invoke-Publish (Get-SharedArgument $project @{ AssetName = 'App-{version}-windows-x64.zip'; AssetGlob = 'App-*-windows-x64.zip' })
        Assert-Published $run 'owner/app' 'App-1.2.0-windows-x64.zip'
        Assert-Contains 'An installed copy older than 1.2.0 is offered v1.2.0 (App-1.2.0-windows-x64.zip' $run.Said 'output'
    }

    Test-Case 'a zip no copy could install from is not published' -SkipBecause $windowsOnly {
        $project = New-Project 'zip-deep' 'App-1.2.0-windows-x64.zip' -ZipEntry 'target/App/App.exe'
        Assert-Stopped (Invoke-Publish (Get-SharedArgument $project @{ AssetName = 'App-{version}-windows-x64.zip'; AssetGlob = '*.zip' })) `
            'App-1.2.0-windows-x64.zip holds no .exe at its top or in one folder there'
    }

    Test-Case 'a setup and a zip go in one release of a separate repository, with no tag asked for there' -SkipBecause $windowsOnly {
        $project = New-Project 'both' 'App-1.2.0-windows-x64.zip', 'App-1.2.0-setup.exe'
        $run = Invoke-Publish (Get-SharedArgument $project ($both + @{ ReleasesRepository = 'owner/app-releases' }))
        Assert-Published $run 'owner/app-releases' $bothFiles
        Assert-Equal $false $global:StandInGitHub.Creates[0].VerifyTag 'the tag is looked for there'
        Assert-Equal 0 @(Get-StandInRelease 'owner/app').Count 'releases beside the code'
        Assert-Contains 'Copies that look for *-setup.exe:' $run.Said 'output'
        Assert-Contains 'Copies that look for *-windows-x64.zip:' $run.Said 'output'
        Assert-Contains 'GitHub holds all 2 file(s) as they were sent' $run.Said 'output'
        Assert-Equal 0 @($global:StandInGitHub.Calls | Where-Object { $_ -like '*nameWithOwner*' }).Count 'questions about the source repository'
    }

    Test-Case 'a separate repository needs the tag on origin, to be public, and notes' -SkipBecause $windowsOnly {
        $there = @{ ReleasesRepository = 'owner/app-releases' }
        $project = New-Project 'not-pushed' 'App-1.2.0.exe' -TagNotPushed
        Assert-Stopped (Invoke-Publish (Get-SharedArgument $project $there)) 'Push it first: git push origin v1.2.0'
        $dry = Invoke-Publish (Get-SharedArgument $project ($there + @{ DryRun = $true }))
        Assert-OnlySaid $dry
        Assert-Contains 'Tag v1.2.0 is not on origin as it is here; a real run stops here.' $dry.Said 'dry run'
        Assert-Contains "would create release 'App 1.2.0' on owner/app-releases" $dry.Said 'dry run'
        Assert-Stopped (Invoke-Publish (Get-SharedArgument $project @{ ReleasesRepository = 'owner/none' })) 'owner/none does not exist or is not public'
        $global:StandInGitHub.Repositories['owner/app-releases'].Visibility = 'PRIVATE'
        Assert-Stopped (Invoke-Publish (Get-SharedArgument $project $there)) 'owner/app-releases does not exist or is not public'
        $project = New-Project 'no-notes' 'App-1.2.0.exe' -NoNotes
        Assert-Stopped (Invoke-Publish (Get-SharedArgument $project $there)) 'No notes file (docs\release-notes\v1.2.0.md)'
    }

    Test-Case '-CreateTag tags the program''s own commit and pushes it to origin, not to the releases' -SkipBecause $windowsOnly {
        $project = New-Project 'create-tag' 'App-1.2.0.exe' -NoTag
        Assert-Published (Invoke-Publish (Get-SharedArgument $project @{ ReleasesRepository = 'owner/app-releases'; CreateTag = $true })) `
            'owner/app-releases' 'App-1.2.0-setup.exe'
        $origin = Join-Path (Split-Path -Parent $project) 'origin.git'
        Assert-Equal (Invoke-Git -C $project rev-parse HEAD) (Invoke-Git -C $origin rev-parse 'v1.2.0^{commit}') 'the tag on origin'
    }

    Test-Case 'the same release goes beside the code too when asked, after the one copies read' -SkipBecause $windowsOnly {
        $also = $both + @{ ReleasesRepository = 'owner/app-releases'; AlsoInSourceRepository = $true }
        $project = New-Project 'also' $bothFiles
        $run = Invoke-Publish (Get-SharedArgument $project $also)
        Assert-Published $run 'owner/app-releases' $bothFiles
        Assert-Published $run 'owner/app' $bothFiles
        Assert-Equal @('owner/app-releases False', 'owner/app True') @($global:StandInGitHub.Creates | ForEach-Object { "$($_.Repository) $($_.VerifyTag)" }) 'order, and where the tag is checked'

        $project = New-Project 'also-refused' $bothFiles
        $global:StandInGitHub.RefuseIn = 'owner/app'
        $run = Invoke-Publish (Get-SharedArgument $project $also)
        Assert-Contains 'v1.2.0 is published in owner/app-releases and installed copies are offered it, but not in owner/app' $run.Error 'the second one refused'
        Assert-Equal 1 @(Get-StandInRelease 'owner/app-releases').Count 'the one copies read stays'

        $project = New-Project 'also-there' $bothFiles
        $global:StandInGitHub.Repositories['owner/app'].Releases = @(New-Release 'v1.2.0')
        Assert-Stopped (Invoke-Publish (Get-SharedArgument $project $also)) 'owner/app already has a release v1.2.0'
        Assert-Stopped (Invoke-Publish (Get-SharedArgument $project @{ AlsoInSourceRepository = $true })) '-AlsoInSourceRepository goes with -ReleasesRepository'
        Assert-Stopped (Invoke-Publish (Get-SharedArgument $project @{ ReleasesRepository = 'owner/app'; AlsoInSourceRepository = $true })) 'owner/app is this program''s own repository'
    }

    Test-Case 'with a key every file is signed, and every signature is published' -SkipBecause $windowsOnly {
        $project = New-Project 'signed' $bothFiles
        $key = Join-Path (Split-Path -Parent $project) 'release.key'
        Set-Content -LiteralPath $key -Value 'stand-in'
        $signing = $both + @{ SigningKey = $key; AppName = 'App' }
        $run = Invoke-Publish (Get-SharedArgument $project $signing)
        Assert-Published $run 'owner/app' 'App-1.2.0-setup.exe', 'App-1.2.0-setup.exe.sig', 'App-1.2.0-windows-x64.zip', 'App-1.2.0-windows-x64.zip.sig'
        foreach ($file in $bothFiles) {
            $staged = Join-Path $project "target\release\$file"
            Assert-Equal "App 1.2.0 $((Get-FileHash -LiteralPath $staged -Algorithm SHA256).Hash)" ([System.IO.File]::ReadAllText("$staged.sig")) "what signs $file"
            Assert-Contains "Signed: $file.sig" $run.Said 'output'
        }

        $project = New-Project 'signed-lost' $bothFiles
        $global:StandInGitHub.Spoil = { param($Release) $Release.assets = @($Release.assets | Where-Object { $_.name -ne 'App-1.2.0-windows-x64.zip.sig' }) }
        $run = Invoke-Publish (Get-SharedArgument $project $signing)
        Assert-Contains 'App-1.2.0-windows-x64.zip.sig is not among its files' $run.Error 'a signature that did not arrive'
        Assert-Stopped (Invoke-Publish (Get-SharedArgument (New-Project 'key-gone' $bothFiles) ($both + @{ SigningKey = "$key.gone"; AppName = 'App' }))) 'is not there. Publishing without it'
    }

    Test-Case 'the reading back covers the second file as well as the first' -SkipBecause $windowsOnly {
        $project = New-Project 'lost' $bothFiles
        $global:StandInGitHub.Spoil = { param($Release) $Release.assets = @($Release.assets[0]) }
        $run = Invoke-Publish (Get-SharedArgument $project $both)
        Assert-Contains 'a copy that looks for *-windows-x64.zip is not offered v1.2.0' $run.Error 'a zip that did not arrive'
        $project = New-Project 'damaged' $bothFiles
        $global:StandInGitHub.Spoil = { param($Release) $Release.assets[1].digest = 'sha256:00'; $Release.assets[1].size = 7 }
        $run = Invoke-Publish (Get-SharedArgument $project $both)
        Assert-Contains 'GitHub holds 7 bytes of App-1.2.0-windows-x64.zip' $run.Error 'its size'
        Assert-Contains "GitHub's SHA-256 of App-1.2.0-windows-x64.zip is not the file's" $run.Error 'its SHA-256'
    }

    Test-Case 'a version that is not newer for one kind of copy is not published' -SkipBecause $windowsOnly {
        $project = New-Project 'not-newer' $bothFiles
        $global:StandInGitHub.Repositories['owner/app'].Releases = @((New-Release 'v1.3.0' 'App-1.3.0-windows-x64.zip'), (New-Release 'v1.1.0' 'App-1.1.0-setup.exe'))
        Assert-Stopped (Invoke-Publish (Get-SharedArgument $project $both)) 'The newest published release for *-windows-x64.zip is v1.3.0; 1.2.0 is not newer'
    }

    Test-Case 'a required release is marked, and read back as required by every copy' -SkipBecause $windowsOnly {
        $project = New-Project 'required' $bothFiles
        $run = Invoke-Publish (Get-SharedArgument $project ($both + @{ ReleasesRepository = 'owner/app-releases'; Required = $true }))
        Assert-Published $run 'owner/app-releases' $bothFiles
        Assert-Equal "Faster reports.`n`n<!-- update: required -->`n" @(Get-StandInRelease 'owner/app-releases')[0].body 'notes'
    }

    Test-Case 'of the builds a folder keeps, only this version''s from this run is published' -SkipBecause $windowsOnly {
        $project = New-Project 'kept' 'App-1.2.0-windows-x64.zip', 'App-1.2.01-windows-x64.zip', 'App-11.2.0-windows-x64.zip'
        $run = Invoke-Publish (Get-SharedArgument $project @{ AssetName = 'App_{version}_windows.zip'; AssetGlob = '*.zip' })
        Assert-Published $run 'owner/app' 'App_1.2.0_windows.zip'
        Assert-Contains 'App-1.2.0-windows-x64.zip -> ' $run.Said 'output'

        $project = New-Project 'stale' 'unrelated.txt'
        $out = Join-Path $project 'target\installer'
        [void](New-Item -ItemType Directory -Path $out -Force)
        $old = Join-Path $out 'App-1.2.0.exe'
        [System.IO.File]::WriteAllBytes($old, (New-Object byte[] 2MB))
        (Get-Item -LiteralPath $old).LastWriteTime = (Get-Date).AddDays(-1)
        Assert-Stopped (Invoke-Publish (Get-SharedArgument $project)) 'App-1.2.0.exe is older than this run'
        Assert-Published (Invoke-Publish (Get-SharedArgument $project @{ SkipBuild = $true })) 'owner/app' 'App-1.2.0-setup.exe'
    }

    Test-Case '-VerifyOnly answers for each kind of copy, from the repository they read' -SkipBecause $windowsOnly {
        $project = New-Project 'verify' $bothFiles
        $global:StandInGitHub.Repositories['owner/app-releases'].Releases = @((New-Release 'v1.1.0' 'App-1.1.0-windows-x64.zip'),
            (New-Release 'v1.0.0' 'App-1.0.0-setup.exe', 'App-1.0.0-windows-x64.zip'))
        $run = Invoke-Publish (Get-SharedArgument $project ($both + @{
                    ReleasesRepository = 'owner/app-releases'; VerifyOnly = $true; OtherAssets = '*-linux-x64.deb' }))
        Assert-OnlySaid $run
        Assert-Contains 'v1.1.0 is passed over: it has no file matching *-setup.exe' $run.Said 'output'
        Assert-Contains 'is offered v1.0.0 (App-1.0.0-setup.exe' $run.Said 'output'
        Assert-Contains 'is offered v1.1.0 (App-1.1.0-windows-x64.zip' $run.Said 'output'
        Assert-Contains 'copies on that system are not offered v1.1.0' $run.Said 'output'
        Assert-Equal @('api repos/owner/app-releases/releases?per_page=30') $global:StandInGitHub.Calls.ToArray() 'what GitHub was asked'
    }
} finally {
    foreach ($name in $saved.Keys) {
        # Removed, not emptied: an empty GIT_CONFIG_GLOBAL is a setting of its own to git.
        if ($null -eq $saved[$name]) { Remove-Item -Path "env:$name" -ErrorAction SilentlyContinue } else { Set-Item -Path "env:$name" -Value $saved[$name] }
    }
    Remove-Item -Path 'function:gh', 'function:java' -ErrorAction SilentlyContinue
    Remove-Variable -Name StandInGitHub -Scope Global -ErrorAction SilentlyContinue
    Get-ChildItem -LiteralPath $root -Recurse -File -Force | Where-Object { $_.IsReadOnly } | ForEach-Object { $_.IsReadOnly = $false }
    Remove-Item -LiteralPath $root -Recurse -Force
}

Write-Host ''
Write-Host "$script:passed passed, $script:failures failed (PowerShell $($PSVersionTable.PSVersion))"
if ($script:failures) { exit 1 }
