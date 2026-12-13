<#
.SYNOPSIS
    Tests for tools/sign-release.ps1, with no test framework so it runs as it is in Windows PowerShell 5.1
    and in PowerShell 7 on any system:

        powershell -NoProfile -File tools/tests/SignRelease.Tests.ps1
        pwsh -NoProfile -File tools/tests/SignRelease.Tests.ps1

    Exits 1 when a case fails. GitHub is never asked: the script is run in this process, where a function
    called gh stands in for the GitHub CLI and keeps a release in a temporary folder, and one called
    Read-Host gives the publisher's answers. The signatures are real, made by java (17 or newer, on PATH)
    with keys made here. The publisher's own key is neither looked for nor read: every case names its key.
#>
$ErrorActionPreference = 'Stop'
$tools = Split-Path -Parent $PSScriptRoot
$script = Join-Path $tools 'sign-release.ps1'

$global:SignTest = @{ Failures = 0; Passed = 0 }
$root = Join-Path ([System.IO.Path]::GetTempPath()) ('sign-release-tests-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $root)
# The script works in the temporary folder; its own one here, so that what it leaves there can be seen.
$temporary = Join-Path $root 'temp'
[void](New-Item -ItemType Directory -Path $temporary)
$saved = @{}
foreach ($name in 'DESKTOP_UPDATER_SIGNING_KEY', 'DESKTOP_UPDATER_HOME', 'TMP', 'TEMP', 'TMPDIR') { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        $global:SignTest.Passed++
        Write-Host "ok    $Name"
    } catch {
        $global:SignTest.Failures++
        Write-Host "FAIL  $Name"
        Write-Host "      $($_.Exception.Message)"
    }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$What = 'value')
    $e = @($Expected) -join ' | '
    $a = @($Actual) -join ' | '
    if ($e -cne $a) { throw "$What`: expected [$e], got [$a]" }
}

function Assert-Contains {
    param([string]$Wanted, [string]$Text)
    if (-not $Text.Contains($Wanted)) { throw "expected to read '$Wanted' in:`n$Text" }
}

# ------------------------------------------------------------------------------------ the publisher's tool

$classes = Join-Path $root 'tool'
& java -m jdk.compiler/com.sun.tools.javac.Main -encoding UTF-8 -d $classes (Join-Path (Split-Path -Parent $tools) 'src/main/java/com/hamza/updater/ReleaseSignature.java')
if ($LASTEXITCODE -ne 0) { throw 'The signing tool could not be compiled; the tests need a JDK, 17 or newer, on PATH.' }
$tool = @('-cp', $classes, 'com.hamza.updater.ReleaseSignature')

function New-TestKey([string]$Name) {
    $file = Join-Path $root $Name
    $public = & java @tool keygen --key $file
    if ($LASTEXITCODE -ne 0) { throw 'java could not make a test key.' }
    return [pscustomobject]@{ File = $file; Public = "$public" }
}

function Test-Published([string]$Name, [string]$App, [string]$Version, $Key = $key) {
    $file = Join-Path $global:SignTest.Files $Name
    & java @tool verify --public $Key.Public --app $App --version $Version --file $file | Out-Null
    return $LASTEXITCODE -eq 0
}

# --------------------------------------------------------------------------------------- what stands in

# Every release of the pretended repository has the files of the folder $SignTest.Files.
function ConvertTo-ReleaseJson($Release) {
    $assets = foreach ($file in (Get-ChildItem -LiteralPath $global:SignTest.Files -File | Sort-Object Name)) {
        $digest = 'sha256:' + (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($global:SignTest.Digest.ContainsKey($file.Name)) { $digest = $global:SignTest.Digest[$file.Name] }
        @{ name = $file.Name; size = $file.Length; state = 'uploaded'; digest = $digest
            updated_at = '2026-11-22T04:31:41Z'; uploader = @{ login = 'github-actions[bot]' } }
    }
    return @{ tag_name = $Release.Tag; draft = [bool]$Release.Draft; prerelease = [bool]$Release.PreRelease; assets = @($assets) }
}

function global:gh {
    $call = @($args | ForEach-Object { "$_" })
    $global:SignTest.Calls += ($call[0..1] -join ' ')
    $global:LASTEXITCODE = 0
    # The repository of the folder the script was given, for a call that names none.
    if ($call[0] -eq 'repo') { return 'o/app' }
    $global:SignTest.Repositories += $(if ($call[0] -eq 'api') { $call[1] -replace '^repos/([^/]+/[^/]+)/.*$', '$1' } else { $call[[array]::IndexOf($call, '-R') + 1] })
    if ($call[0] -eq 'api') {
        $releases = $global:SignTest.Releases
        if ($call[1] -match '/releases/tags/(.+)$') {
            $wanted = $Matches[1]
            $found = @($releases | Where-Object { $_.Tag -eq $wanted -and -not $_.Draft })
            if ($found.Count -eq 0) { $global:LASTEXITCODE = 1; return '{"message":"Not Found"}' }
            return (ConvertTo-ReleaseJson $found[0] | ConvertTo-Json -Depth 5)
        }
        $all = @($releases | ForEach-Object { ConvertTo-ReleaseJson $_ })
        return (ConvertTo-Json -InputObject $all -Depth 6)
    }
    if ($call[0] -eq 'release' -and $call[1] -eq 'download') {
        $name = $call[[array]::IndexOf($call, '-p') + 1]
        $to = $call[[array]::IndexOf($call, '-D') + 1]
        Copy-Item -LiteralPath (Join-Path $global:SignTest.Files $name) -Destination $to -Force
        if ($global:SignTest.Swap -eq $name) { Add-Content -LiteralPath (Join-Path $to $name) -Value 'changed on the way' }
        return
    }
    if ($call[0] -eq 'release' -and $call[1] -eq 'upload') {
        $end = [array]::IndexOf($call, '-R')
        foreach ($file in $call[3..($end - 1)]) {
            $global:SignTest.Uploaded += (Split-Path -Leaf $file)
            Copy-Item -LiteralPath $file -Destination $global:SignTest.Files
        }
        if ($global:SignTest.ReplaceOnUpload) { Add-Content -LiteralPath (Join-Path $global:SignTest.Files $global:SignTest.ReplaceOnUpload) -Value 'replaced' }
        return
    }
    $global:LASTEXITCODE = 1
}

function global:Read-Host {
    param([string]$Prompt)
    $global:SignTest.Asked += $Prompt
    if ($global:SignTest.Answer -is [scriptblock]) { return (& $global:SignTest.Answer $Prompt) }
    return $global:SignTest.Answer
}

# A release as publish-release.ps1 and package-unix.yml leave it: the Windows installer signed, the others not.
function Reset-Release {
    param([string[]]$Unsigned = @('App-2.5.0-linux-x64.deb', 'App-2.5.0-macos-arm64.dmg'))
    $global:SignTest.Files = Join-Path $root ([guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Path $global:SignTest.Files)
    $global:SignTest.Releases = @(@{ Tag = 'v2.5.0' })
    $global:SignTest.Calls = @()
    $global:SignTest.Repositories = @()
    $global:SignTest.Asked = @()
    $global:SignTest.Uploaded = @()
    $global:SignTest.Digest = @{}
    $global:SignTest.Swap = $null
    $global:SignTest.ReplaceOnUpload = $null
    $global:SignTest.Answer = 'yes'
    $windows = Join-Path $global:SignTest.Files 'App-2.5.0-setup.exe'
    Set-Content -LiteralPath $windows -Value 'windows' -Encoding Ascii
    & java @tool sign --key $key.File --app 'My App' --version 2.5.0 --file $windows | Out-Null
    foreach ($name in $Unsigned) { Set-Content -LiteralPath (Join-Path $global:SignTest.Files $name) -Value $name -Encoding Ascii }
}

# Runs the script and returns what it wrote and the error that stopped it, if one did.
function Invoke-Script([hashtable]$With = @{}) {
    $arguments = @{ AppName = 'My App'; Repository = 'o/app'; SigningKey = $key.File; ProjectDir = $root }
    foreach ($name in $With.Keys) { $arguments[$name] = $With[$name] }
    $lines = New-Object System.Collections.Generic.List[string]
    $stopped = ''
    try { & $script @arguments 6>&1 | ForEach-Object { $lines.Add("$_") } } catch { $stopped = $_.Exception.Message }
    return [pscustomobject]@{ Text = ($lines -join "`n"); Error = $stopped }
}

try {
    $env:DESKTOP_UPDATER_SIGNING_KEY = ''
    foreach ($name in 'TMP', 'TEMP', 'TMPDIR') { [Environment]::SetEnvironmentVariable($name, $temporary) }
    $key = New-TestKey 'current.key'
    $other = New-TestKey 'other.key'

    Test-Case 'the installers without a signature are signed, and the signatures hold' {
        Reset-Release
        $run = Invoke-Script
        Assert-Equal '' $run.Error 'error'
        Assert-Equal @('App-2.5.0-linux-x64.deb.sig', 'App-2.5.0-macos-arm64.dmg.sig') $global:SignTest.Uploaded 'uploaded'
        Assert-Equal $true (Test-Published 'App-2.5.0-linux-x64.deb' 'My App' '2.5.0') '.deb'
        Assert-Equal $true (Test-Published 'App-2.5.0-macos-arm64.dmg' 'My App' '2.5.0') '.dmg'
        Assert-Contains 'App-2.5.0-macos-arm64.dmg is signed' $run.Text
    }

    Test-Case 'each file is asked about once, after its SHA-256 and who added it are shown' {
        Reset-Release
        $run = Invoke-Script
        Assert-Equal 2 $global:SignTest.Asked.Count 'questions'
        $hash = (Get-FileHash -LiteralPath (Join-Path $global:SignTest.Files 'App-2.5.0-linux-x64.deb') -Algorithm SHA256).Hash.ToLowerInvariant()
        Assert-Contains $hash $run.Text
        Assert-Contains '2026-11-22 04:31 UTC by github-actions[bot]' $run.Text
    }

    Test-Case 'only a file that was answered yes is signed' {
        Reset-Release
        $global:SignTest.Answer = { param($Prompt) if ($Prompt -like '*.deb.sig*') { 'yes' } else { 'y' } }
        $run = Invoke-Script
        Assert-Equal '' $run.Error 'error'
        Assert-Equal @('App-2.5.0-linux-x64.deb.sig') $global:SignTest.Uploaded 'uploaded'
        Assert-Contains 'Still not signed: App-2.5.0-macos-arm64.dmg' $run.Text
    }

    Test-Case 'no answer, or nobody to ask, signs nothing' {
        Reset-Release
        $global:SignTest.Answer = ''
        $run = Invoke-Script
        Assert-Equal '' $run.Error 'error'
        Assert-Equal 0 $global:SignTest.Uploaded.Count 'uploaded after an empty answer'
        $global:SignTest.Answer = { throw 'not interactive' }
        Assert-Contains 'not interactive' (Invoke-Script).Error
        Assert-Equal 0 $global:SignTest.Uploaded.Count 'uploaded with nobody to ask'
    }

    Test-Case 'a second run finds nothing to sign and downloads no installer' {
        Reset-Release
        [void](Invoke-Script)
        $global:SignTest.Uploaded = @()
        $global:SignTest.Asked = @()
        $run = Invoke-Script
        Assert-Contains 'Nothing to sign' $run.Text
        Assert-Equal 0 $global:SignTest.Asked.Count 'questions'
        Assert-Equal 0 $global:SignTest.Uploaded.Count 'uploaded'
    }

    Test-Case 'a file replaced after it was signed stops everything' {
        Reset-Release -Unsigned @('App-2.5.0-linux-x64.deb')
        [void](Invoke-Script)
        $global:SignTest.Uploaded = @()
        $global:SignTest.Asked = @()
        Set-Content -LiteralPath (Join-Path $global:SignTest.Files 'App-2.5.0-linux-x64.deb') -Value 'another file' -Encoding Ascii
        Set-Content -LiteralPath (Join-Path $global:SignTest.Files 'App-2.5.0-macos-x64.dmg') -Value 'new' -Encoding Ascii
        Assert-Contains 'App-2.5.0-linux-x64.deb.sig does not hold' (Invoke-Script).Error
        Assert-Equal 0 $global:SignTest.Asked.Count 'questions'
        Assert-Equal 0 $global:SignTest.Uploaded.Count 'uploaded'
    }

    Test-Case 'another spelling of the name, or another key, is caught by the signature already there' {
        Reset-Release
        Assert-Contains 'Nothing was signed' (Invoke-Script @{ AppName = 'my app' }).Error
        Assert-Contains 'Nothing was signed' (Invoke-Script @{ SigningKey = $other.File }).Error
        Assert-Equal 0 $global:SignTest.Uploaded.Count 'uploaded'
    }

    Test-Case 'a name java would not be handed as it is, is refused' {
        Reset-Release
        $arabic = -join ([char]0x0645, [char]0x062F, [char]0x064A, [char]0x0631)
        Assert-Contains 'plain English letters' (Invoke-Script @{ AppName = $arabic }).Error
        Assert-Equal 0 $global:SignTest.Calls.Count 'questions to GitHub'
    }

    Test-Case 'a download that is not the published file is not signed' {
        Reset-Release
        $global:SignTest.Swap = 'App-2.5.0-macos-arm64.dmg'
        Assert-Contains 'App-2.5.0-macos-arm64.dmg is not the file GitHub describes' (Invoke-Script).Error
        Assert-Equal 0 $global:SignTest.Asked.Count 'questions'
        Assert-Equal 0 $global:SignTest.Uploaded.Count 'uploaded'
    }

    Test-Case 'a file replaced while it was being signed is found when the release is read back' {
        Reset-Release -Unsigned @('App-2.5.0-linux-x64.deb')
        $global:SignTest.ReplaceOnUpload = 'App-2.5.0-linux-x64.deb'
        Assert-Contains 'does not hold for the file that is there now' (Invoke-Script).Error
    }

    Test-Case '-VerifyOnly says what is signed and changes nothing' {
        Reset-Release
        $run = Invoke-Script @{ VerifyOnly = $true }
        Assert-Equal '' $run.Error 'error'
        Assert-Contains 'Signed: App-2.5.0-setup.exe' $run.Text
        Assert-Contains 'Not signed: App-2.5.0-linux-x64.deb' $run.Text
        Assert-Contains 'App-2.5.0-setup.exe.sig does not hold' (Invoke-Script @{ VerifyOnly = $true; AppName = 'Another' }).Text
        Assert-Equal 0 $global:SignTest.Asked.Count 'questions'
        Assert-Equal 0 $global:SignTest.Uploaded.Count 'uploaded'
    }

    Test-Case 'a file GitHub gives no SHA-256 for is named and not signed, and other files are left alone' {
        Reset-Release -Unsigned @('App-2.5.0-linux-x64.deb', 'App-2.5.0-macos-x64.dmg', 'notes.txt')
        $global:SignTest.Digest['App-2.5.0-macos-x64.dmg'] = $null
        $run = Invoke-Script
        Assert-Equal '' $run.Error 'error'
        Assert-Contains 'no SHA-256 for App-2.5.0-macos-x64.dmg' $run.Text
        Assert-Contains 'notes.txt is left alone' $run.Text
        Assert-Equal @('App-2.5.0-linux-x64.deb.sig') $global:SignTest.Uploaded 'uploaded'
    }

    Test-Case 'without a tag the newest published release is signed, whatever its place in the list' {
        Reset-Release
        $global:SignTest.Releases = @(@{ Tag = 'v3.0.0'; Draft = $true }, @{ Tag = 'v2.9.0'; PreRelease = $true },
            @{ Tag = 'v2.8.0-beta.1' }, @{ Tag = 'nightly' }, @{ Tag = 'v2.4.0' }, @{ Tag = 'v2.5.0' }, @{ Tag = 'v2.4.9' })
        Assert-Contains 'o/app v2.5.0' (Invoke-Script @{ VerifyOnly = $true }).Text
    }

    Test-Case 'the version is signed as the program writes it' {
        # The same texts Version.toString() gives; a program asks for the signature of that text.
        foreach ($pair in @(@('v2.5', '2.5.0'), @('2.5.0.0', '2.5.0'), @('v2.5.0.1', '2.5.0.1'), @('V02.05.00', '2.5.0'),
                @('v2.5.0-beta.1', '2.5.0-beta.1'), @('v2.5.0+build.7', '2.5.0'))) {
            Reset-Release -Unsigned @('App-linux-x64.deb')
            Remove-Item -LiteralPath (Join-Path $global:SignTest.Files 'App-2.5.0-setup.exe.sig')
            $global:SignTest.Releases = @(@{ Tag = $pair[0] })
            $run = Invoke-Script @{ Tag = $pair[0] }
            Assert-Equal '' $run.Error "error for $($pair[0])"
            Assert-Equal $true (Test-Published 'App-linux-x64.deb' 'My App' $pair[1]) "signature of $($pair[0])"
        }
    }

    Test-Case 'a tag that is no version, a release that is not there and a missing or wrong key stop it' {
        Reset-Release
        Assert-Contains 'is not a version' (Invoke-Script @{ Tag = 'nightly' }).Error
        Assert-Contains 'is it published' (Invoke-Script @{ Tag = 'v9.9.9' }).Error
        Assert-Contains 'is not there' (Invoke-Script @{ SigningKey = (Join-Path $root 'missing.key') }).Error
        $notAKey = Join-Path $root 'notes.txt'
        Set-Content -LiteralPath $notAKey -Value 'hello' -Encoding Ascii
        Assert-Contains 'is not a key file' (Invoke-Script @{ SigningKey = $notAKey }).Error
        Assert-Equal 0 $global:SignTest.Uploaded.Count 'uploaded'
    }

    Test-Case 'the release.ps1 of a project signs the release installed copies read, wherever that is' {
        $packaging = Join-Path $root 'project/packaging'
        [void](New-Item -ItemType Directory -Path $packaging)
        $env:DESKTOP_UPDATER_HOME = Split-Path -Parent $tools
        $example = Get-Content -LiteralPath (Join-Path $tools 'release.example.ps1') -Raw
        $below = '# Paths are relative to'
        Assert-Contains $below $example
        $own = "`$release.AppName = 'My App'; `$release.SigningKey = '$($key.File)'"
        foreach ($pair in @(@('', 'o/app'), @("`$release.Repository = 'o/other'", 'o/other'),
                @("`$release.ReleasesRepository = 'o/app-releases'", 'o/app-releases'),
                @("`$release.ReleasesRepository = 'o/app-releases'; `$release.Repository = 'o/app'; `$release.AlsoInSourceRepository = `$true", 'o/app-releases'))) {
            Set-Content -LiteralPath (Join-Path $packaging 'release.ps1') -Value $example.Replace($below, "$own; $($pair[0])`n$below") -Encoding Ascii
            Reset-Release
            & (Join-Path $packaging 'release.ps1') -SignOthers -VerifyOnly 6>&1 | Out-Null
            Assert-Equal 0 $global:SignTest.Uploaded.Count "uploaded by -VerifyOnly with '$($pair[0])'"
            & (Join-Path $packaging 'release.ps1') -SignOthers 6>&1 | Out-Null
            Assert-Equal 2 $global:SignTest.Uploaded.Count "uploaded with '$($pair[0])'"
            Assert-Equal $pair[1] @($global:SignTest.Repositories | Select-Object -Unique) "repository with '$($pair[0])'"
        }
    }

    Test-Case 'only signatures go to GitHub, and nothing is left behind' {
        Reset-Release
        [void](Invoke-Script)
        foreach ($name in $global:SignTest.Uploaded) { Assert-Equal '.sig' ([System.IO.Path]::GetExtension($name)) $name }
        # After every case before this one, the ones that stopped halfway among them.
        Assert-Equal '' @(Get-ChildItem -LiteralPath $temporary -Filter 'desktop-updater-sign-*' | ForEach-Object { $_.Name }) 'left in the temporary folder'
    }
} finally {
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    Remove-Item -Path function:global:gh, function:global:Read-Host
    Remove-Item -LiteralPath $root -Recurse -Force
}

Write-Host ''
Write-Host "$($global:SignTest.Passed) passed, $($global:SignTest.Failures) failed (PowerShell $($PSVersionTable.PSVersion))"
if ($global:SignTest.Failures) { exit 1 }
