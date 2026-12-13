<#
.SYNOPSIS
    What tools/publish-release.ps1 decides, apart from what it does: which release an installed copy is
    offered, which of a build's files is published under which name, and whether GitHub holds what was sent.

.DESCRIPTION
    Nothing here runs git or gh, publishes anything or changes a file, so all of it can be tried without a
    repository: tools/tests/Publish.Tests.ps1 is its test, and the script's too, with a stand-in for gh.

    The rules for a release are the library's (GitHubReleases.java and Version.java): what is written here
    has to give the answer a program gives, or the script would say "offered" where no copy is.

    Runs in Windows PowerShell 5.1 and in PowerShell 7 on any system. Every function throws on failure.
#>

Set-StrictMode -Version 2.0

# What a release's description holds to make it required; the same line the library looks for.
$script:RequiredMark = '<!--\s*update\s*:\s*required\s*-->'
$script:RequiredLine = '<!-- update: required -->'

function Test-RequiredMark {
    <# Whether a release's description marks it required. #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Text)
    return $Text -match $script:RequiredMark
}

function Add-RequiredMark {
    <# A description with the line that marks its release required at its end; one that has it is left alone. #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if (Test-RequiredMark $Text) { return $Text }
    return ("$Text".TrimEnd() + "`n`n" + $script:RequiredLine + "`n").TrimStart()
}

function ConvertTo-ReleaseVersion {
    <#
    .SYNOPSIS
        'v2.5.0' -> 2.5.0; a tag that is not a version -> $null. A '-beta.1' suffix marks a pre-release.
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Tag)
    if ($Tag -notmatch '^[vV]?(\d{1,9}(?:\.\d{1,9}){0,3})(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$') { return $null }
    $suffix = $Matches.ContainsKey(2)
    $numbers = $Matches[1].Split('.')
    while ($numbers.Count -lt 3) { $numbers += '0' }
    return [pscustomobject]@{ Number = [version]($numbers -join '.'); Suffix = $suffix }
}

function Get-OfferedRelease {
    <#
    .SYNOPSIS
        A repository's releases as a program's updater judges them: which it would offer, and why not the rest.

    .PARAMETER Release
        The releases as GitHub's API gives them (GET /repos/{owner}/{name}/releases).

    .PARAMETER Glob
        The file the program looks for, the text of its .asset("..."). A program whose copies look for
        different files (a setup and a zip) is asked about once for each.

    .OUTPUTS
        Glob; Offered, the release ($null when there is none); PassedOver, each other one's Tag and Reason;
        Minimum, the newest required release a copy has to reach ($null when nothing is required).
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyCollection()][object[]]$Release,
        [Parameter(Mandatory = $true)][string]$Glob,
        [bool]$WithPreReleases
    )
    $offered = $null
    $passedOver = @()
    $marked = @()
    foreach ($entry in @($Release | Where-Object { $_ })) {
        $parsed = ConvertTo-ReleaseVersion $entry.tag_name
        $files = @($entry.assets | Where-Object { $_ -and $_.state -eq 'uploaded' })
        $asset = $files | Where-Object { $_.name -like $Glob } | Select-Object -First 1
        $reason = $null
        if (-not $parsed) { $reason = 'its tag is not a version' }
        elseif ($entry.draft) { $reason = 'it is a draft' }
        elseif (($entry.prerelease -or $parsed.Suffix) -and -not $WithPreReleases) { $reason = 'it is a pre-release' }
        # As the program counts it: the mark of a release without an installer still counts.
        elseif (Test-RequiredMark $entry.body) { $marked += [pscustomobject]@{ Tag = $entry.tag_name; Number = $parsed.Number } }
        if (-not $reason -and -not $asset) { $reason = "it has no file matching $Glob" }
        if ($reason) {
            $passedOver += [pscustomobject]@{ Tag = $entry.tag_name; Reason = $reason }
            continue
        }
        if (-not $offered -or $parsed.Number -gt $offered.Number) {
            $signature = $files | Where-Object { $_.name -eq "$($asset.name).sig" } | Select-Object -First 1
            $signatureName = $null
            if ($signature) { $signatureName = $signature.name }
            $offered = [pscustomobject]@{
                Tag = $entry.tag_name; Number = $parsed.Number; Name = $entry.name
                Asset = $asset.name; Size = [long]$asset.size; Digest = Get-AssetDigest $asset
                Signature = $signatureName
                Files = @($files | ForEach-Object { $_.name })
                PreRelease = [bool]$entry.prerelease; Notes = [string]$entry.body
            }
        }
    }
    # A required release stays required after a later one replaces it; one newer than what is offered asks nothing yet.
    $minimum = $null
    if ($offered) {
        $minimum = $marked | Where-Object { $_.Number -le $offered.Number } | Sort-Object Number -Descending | Select-Object -First 1
    }
    return [pscustomobject]@{ Glob = $Glob; Offered = $offered; PassedOver = $passedOver; Minimum = $minimum }
}

# A release's file has no digest when it was uploaded before GitHub kept them.
function Get-AssetDigest($Asset) {
    if (-not $Asset.PSObject.Properties['digest']) { return '' }
    return [string]$Asset.digest
}

function Resolve-ReleaseAsset {
    <#
    .SYNOPSIS
        The names a version's files are published under, each with the pattern its copies look for.

    .DESCRIPTION
        The two lists go by position: the first pattern is the first name's. Each pattern has to find its own
        file and no other of the release's, signatures included: a program takes the first that matches.

    .PARAMETER Name
        The published names, with {version} for the version: 'MyProgram-{version}-setup.exe'.

    .OUTPUTS
        One object a file: Name and Glob.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string[]]$Name,
        [Parameter(Mandatory = $true)][string[]]$Glob,
        [Parameter(Mandatory = $true)][string]$Version,
        [switch]$Signed
    )
    if ($Name.Count -ne $Glob.Count) {
        throw "-AssetName has $($Name.Count) file(s) and -AssetGlob has $($Glob.Count) pattern(s); they go in pairs, the first pattern for the first file."
    }
    $names = @($Name | ForEach-Object { $_.Replace('{version}', $Version) })
    $twice = @($names | Group-Object | Where-Object { $_.Count -gt 1 })
    if ($twice) { throw "Two files would both be published as '$($twice[0].Name)'." }
    $all = $names
    if ($Signed) { $all = @($names) + @($names | ForEach-Object { "$_.sig" }) }
    for ($i = 0; $i -lt $names.Count; $i++) {
        if ($names[$i] -notlike $Glob[$i]) {
            throw "The installer would be published as '$($names[$i])', which does not match '$($Glob[$i])': the program would not find it."
        }
        $others = @($all | Where-Object { $_ -ne $names[$i] -and $_ -like $Glob[$i] })
        if ($others) {
            throw "'$($Glob[$i])' is to find '$($names[$i])', but it matches '$($others[0])' too: a program that looks for it could take the wrong file."
        }
        [pscustomobject]@{ Name = $names[$i]; Glob = $Glob[$i] }
    }
}

function Test-FileVersion {
    <#
    .SYNOPSIS
        Whether a file's name carries a version: 0.5.1 is in 'App-0.5.1.exe' and not in 'App-0.5.10.exe'.

    .DESCRIPTION
        A folder that keeps earlier builds holds both. A fourth number is the same version when it is 0, as
        some installers write it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Version
    )
    return $Name -match ('(?<!\d)(?<!\d\.)' + [regex]::Escape($Version) + '(?:\.0)?(?!\d)(?!\.\d)')
}

function Select-ReleaseFile {
    <#
    .SYNOPSIS
        Which of a build's files is published under each name.

    .DESCRIPTION
        A file that already has its published name is that one. Otherwise it is the only file of the same type
        whose name carries the version - jpackage's 'My Program-1.2.0.exe' becomes 'MyProgram-1.2.0-setup.exe'.
        None, or more than one to choose from, stops: the release would carry the wrong file.

    .PARAMETER File
        The files the packaging script left, as Get-ChildItem gives them.

    .OUTPUTS
        One object a name, in the names' order: Name and File.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyCollection()][object[]]$File,
        [Parameter(Mandatory = $true)][string[]]$Name,
        [Parameter(Mandatory = $true)][string]$Version
    )
    $built = @($File | Where-Object { $_ })
    $picked = @{}
    foreach ($wanted in $Name) {
        $same = @($built | Where-Object { $_.Name -eq $wanted })
        if ($same) { $picked[$wanted] = $same[0] }
    }
    foreach ($wanted in $Name) {
        if (-not $picked.ContainsKey($wanted)) {
            $type = [System.IO.Path]::GetExtension($wanted)
            $taken = @($picked.Values | ForEach-Object { $_.Name })
            $candidates = @($built | Where-Object {
                    $_.Extension -eq $type -and $taken -notcontains $_.Name -and (Test-FileVersion -Name $_.Name -Version $Version) })
            if ($candidates.Count -ne 1) {
                $there = @($built | ForEach-Object { $_.Name }) -join ', '
                if (-not $there) { $there = 'none' }
                $advice = ''
                if ($candidates.Count -gt 1) { $advice = ' A packaging script that makes several names each as it is published.' }
                throw "Expected one $type file of version $Version to publish as '$wanted', found $($candidates.Count).$advice Files there: $there"
            }
            $picked[$wanted] = $candidates[0]
        }
        [pscustomobject]@{ Name = $wanted; File = $picked[$wanted] }
    }
}

function Test-ProgramZip {
    <#
    .SYNOPSIS
        Whether a zip holds a program the way InstallerKind.ZIP takes it: the launcher at the zip's top or in
        one folder there.

    .DESCRIPTION
        Any .exe there will do, because only the program knows its launcher's name. One without any is a zip
        of something else, or of the program a folder too deep, and every copy would refuse it. Throws when
        the file is not a zip at all.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    try { $zip = [System.IO.Compression.ZipFile]::OpenRead($Path) } catch {
        throw "$(Split-Path -Leaf $Path) is not a zip that can be read: $($_.Exception.Message)"
    }
    try {
        foreach ($entry in $zip.Entries) {
            # Windows PowerShell's Compress-Archive writes \ where the format says /; the library reads both.
            if ($entry.FullName.Replace('\', '/') -match '^([^/]+/)?[^/]+\.exe$') { return $true }
        }
        return $false
    } finally {
        $zip.Dispose()
    }
}

function Get-PublishedFileProblem {
    <#
    .SYNOPSIS
        What is wrong with the files a release holds, against the ones that were sent: one line each, or nothing.

    .PARAMETER Release
        The release as GitHub's API gives it; $null when it was not found.

    .PARAMETER File
        What was sent: objects with Name, Length and Sha256.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Release,
        [Parameter(Mandatory = $true)][object[]]$File
    )
    if (-not $Release) { return 'the release is not among the repository''s releases' }
    foreach ($sent in $File) {
        $held = @($Release.assets | Where-Object { $_ -and $_.name -eq $sent.Name -and $_.state -eq 'uploaded' }) | Select-Object -First 1
        if (-not $held) {
            "$($sent.Name) is not among its files"
            continue
        }
        if ([long]$held.size -ne $sent.Length) { "GitHub holds $($held.size) bytes of $($sent.Name), which has $($sent.Length) here" }
        $digest = Get-AssetDigest $held
        if ($digest -and $digest -ne "sha256:$($sent.Sha256)") { "GitHub's SHA-256 of $($sent.Name) is not the file's" }
    }
}

Export-ModuleMember -Function Test-RequiredMark, Add-RequiredMark, ConvertTo-ReleaseVersion, Get-OfferedRelease,
    Resolve-ReleaseAsset, Test-FileVersion, Select-ReleaseFile, Test-ProgramZip, Get-PublishedFileProblem
