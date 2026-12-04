<#
.SYNOPSIS
    Tests for tools/Sandbox.psm1 and tools/SandboxGuest.psm1, with no test framework so it runs as it is in
    Windows PowerShell 5.1 and in PowerShell 7 on any system:

        powershell -NoProfile -File tools/tests/Sandbox.Tests.ps1
        pwsh -NoProfile -File tools/tests/Sandbox.Tests.ps1

    Exits 1 when a case fails. No sandbox is started: the cases that follow a run hand the module something
    that stands in for one. Nothing is installed, removed or shut down, and nothing outside a temporary
    folder is written.
#>
$ErrorActionPreference = 'Stop'
$tools = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $tools 'Sandbox.psm1') -Force
Import-Module (Join-Path $tools 'SandboxGuest.psm1') -Force

# Inside a sandbox the guest module would shut it down at its first report.
if (Test-SandboxGuest) { throw 'These tests are not run inside a Windows Sandbox.' }

$script:failures = 0
$script:passed = 0
$windows = $env:OS -eq 'Windows_NT'
$root = Join-Path ([System.IO.Path]::GetTempPath()) ('sandbox-tests-' + [guid]::NewGuid().ToString('N'))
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

function Assert-Like {
    param([string]$Pattern, [string]$Actual, [string]$What = 'value')
    if ($Actual -notlike $Pattern) { throw "$What`: expected something like '$Pattern', got '$Actual'" }
}

function Assert-Throws {
    param([scriptblock]$Body, [string]$Containing)
    try { & $Body } catch {
        if ($Containing -and $_.Exception.Message -notlike "*$Containing*") {
            throw "threw '$($_.Exception.Message)', which does not contain '$Containing'"
        }
        return
    }
    throw "did not throw"
}

function New-TestFolder {
    param([string]$Name)
    $path = Join-Path $root $Name
    [void](New-Item -ItemType Directory -Path $path -Force)
    return $path
}

function New-TestFile {
    param([string]$Path, [string]$Text = 'x')
    [void](New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path))
    Set-Content -LiteralPath $Path -Value $Text -Encoding Ascii
    return $Path
}

function Get-Listing {
    # A folder's files and folders, relative, with forward slashes, in one order on every system: capital
    # letters before small ones.
    param([string]$Folder)
    $names = [string[]]@(Get-ChildItem -LiteralPath $Folder -Recurse -Force |
            ForEach-Object { $_.FullName.Substring($Folder.Length + 1).Replace('\', '/') })
    [Array]::Sort($names, [StringComparer]::Ordinal)
    return $names
}

# --- what stands in for Windows Sandbox ---------------------------------------------------------------
$hostModule = Get-Module Sandbox
$real = & $hostModule { $script:Sandbox.Clone() }
$script:started = 0
$script:asked = 0
$script:stopped = @()
$script:guestWrites = $null

function Set-StandIn {
    # A sandbox that is there at once, with short waits; -With replaces parts of it for one case.
    param([hashtable]$With = @{})
    $script:started = 0
    $script:asked = 0
    $script:stopped = @()
    $script:guestWrites = $null
    $standIn = @{
        Available       = { $true }
        Start           = {
            param([string]$Configuration)
            $script:started++
            if ($script:guestWrites) { & $script:guestWrites (Join-Path (Split-Path -Parent $Configuration) 'out') }
        }
        Running         = { @() }
        Stop            = { param($Processes) $script:stopped = @($Processes) }
        BusySeconds     = 0.05
        SettleSeconds   = 0
        StartSeconds    = 0.2
        RetrySeconds    = 0.02
        LeftoverSeconds = 0.05
        PollSeconds     = 0.01
    }
    foreach ($key in $With.Keys) { $standIn[$key] = $With[$key] }
    & $hostModule { param($table) foreach ($key in $table.Keys) { $script:Sandbox[$key] = $table[$key] } } $standIn
}

function Write-GuestReport {
    # What a guest leaves in "out" when it has ended.
    param([string]$Out, [string[]]$Lines, [switch]$NotDone)
    Set-Content -LiteralPath (Join-Path $Out 'report.txt') -Value $Lines -Encoding UTF8
    if (-not $NotDone) { Set-Content -LiteralPath (Join-Path $Out 'done.txt') -Value 'done' -Encoding Ascii }
}

$guestScript = New-TestFile (Join-Path $root 'project/packaging/sandbox/guest.ps1') '# the guest'
$installer = New-TestFile (Join-Path $root 'project/target/installer/My Program-1.2.0-setup.exe') 'new'
$oldInstaller = New-TestFile (Join-Path $root 'old/My Program-1.0.0-setup.exe') 'old'
# Arabic letters, written as numbers so this file stays ASCII for Windows PowerShell 5.1.
$arabic = -join ([char[]](0x062A, 0x0645))

try {
    # --- the command and the configuration ------------------------------------------------------------
    Test-Case 'the command names the guest script and its arguments, in the order of their names' {
        $command = ConvertTo-SandboxCommand -Script 'guest.ps1' -Argument @{
            Version = '1.2.0'; Upgrade = $true; Skip = $false; Title = 'My Program'; Folder = 'C:\Program Files\X\'; Count = 3
        }
        Assert-Equal ('powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\sandbox\in\guest.ps1 ' +
            '-Count 3 -Folder "C:\Program Files\X\\" -Title "My Program" -Upgrade -Version 1.2.0') $command
        Assert-Equal 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\sandbox\in\guest.ps1' (ConvertTo-SandboxCommand -Script 'guest.ps1') 'no arguments'
    }

    Test-Case 'a script name or an argument a command line cannot carry is refused' {
        Assert-Throws { ConvertTo-SandboxCommand -Script 'my guest.ps1' } 'must be letters, digits, dots and dashes'
        Assert-Throws { ConvertTo-SandboxCommand -Script 'guest.cmd' } 'ending in .ps1'
        Assert-Throws { ConvertTo-SandboxCommand -Script 'guest.ps1' -Argument @{ 'two words' = 1 } } "is not a parameter's name"
        Assert-Throws { ConvertTo-SandboxCommand -Script 'guest.ps1' -Argument @{ Title = 'say "hi"' } } 'holds a quote or a line break'
        Assert-Throws { ConvertTo-SandboxCommand -Script 'guest.ps1' -Argument @{ Title = $null } } 'has no value'
    }

    Test-Case 'the configuration maps the two folders, the first read-only, and runs the command' {
        $text = New-SandboxConfiguration -InFolder 'D:\R&D\run\in' -OutFolder 'D:\R&D\run\out' -Command 'powershell.exe -File C:\sandbox\in\guest.ps1 -Title "A <B>"'
        [xml]$xml = $text
        $folders = @($xml.Configuration.MappedFolders.MappedFolder)
        Assert-Equal 2 $folders.Count 'mapped folders'
        Assert-Equal 'D:\R&D\run\in' $folders[0].HostFolder 'in: this side'
        Assert-Equal 'C:\sandbox\in' $folders[0].SandboxFolder 'in: the sandbox side'
        Assert-Equal 'true' $folders[0].ReadOnly 'in is read-only'
        Assert-Equal 'D:\R&D\run\out' $folders[1].HostFolder 'out: this side'
        Assert-Equal 'C:\sandbox\out' $folders[1].SandboxFolder 'out: the sandbox side'
        Assert-Equal 'false' $folders[1].ReadOnly 'out is written to'
        Assert-Equal 'powershell.exe -File C:\sandbox\in\guest.ps1 -Title "A <B>"' $xml.Configuration.LogonCommand.Command 'command'
        Assert-Equal 'Enable' $xml.Configuration.Networking 'networking'
        Assert-Equal '4096' $xml.Configuration.MemoryInMB 'memory'
    }

    Test-Case 'a sandbox may be given no network and more memory, and not less than Windows gives one' {
        [xml]$xml = New-SandboxConfiguration -InFolder 'D:\in' -OutFolder 'D:\out' -Command 'x' -NoNetwork -MemoryMB 6144
        Assert-Equal 'Disable' $xml.Configuration.Networking 'networking'
        Assert-Equal '6144' $xml.Configuration.MemoryInMB 'memory'
        Assert-Throws { New-SandboxConfiguration -InFolder 'D:\in' -OutFolder 'D:\out' -Command 'x' -MemoryMB 512 } 'MemoryMB'
    }

    Test-Case 'both halves name the same two folders in the sandbox' {
        [xml]$xml = New-SandboxConfiguration -InFolder 'D:\in' -OutFolder 'D:\out' -Command 'x'
        $folders = @($xml.Configuration.MappedFolders.MappedFolder)
        $guest = Get-SandboxFolder
        Assert-Equal $guest.In $folders[0].SandboxFolder 'in'
        Assert-Equal $guest.Out $folders[1].SandboxFolder 'out'
    }

    # --- the run's folder -----------------------------------------------------------------------------
    Test-Case 'a run''s folder holds the guest script, the guest module and each item where it was sent' {
        $extra = New-TestFolder 'extra-files'
        [void](New-TestFile (Join-Path $extra 'data/sample.txt'))
        $secret = New-TestFile (Join-Path $root 'keys/token.txt') 'secret'
        $run = New-SandboxWorkFolder -Path (Join-Path $root 'runs/staged') -GuestScript $guestScript `
            -Item $installer, $extra, @{ Path = $oldInstaller; To = 'old' } -Secret $secret
        Assert-Equal @('My Program-1.2.0-setup.exe', 'SandboxGuest.psm1', 'extra-files', 'extra-files/data', 'extra-files/data/sample.txt',
            'guest.ps1', 'old', 'old/My Program-1.0.0-setup.exe', 'secret', 'secret/token.txt') (Get-Listing $run.In) 'in'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath $run.Out -Force).Count 'out is empty'
        Assert-Equal 'guest.ps1' $run.Script 'script'
        Assert-Equal (Join-Path $run.In (Join-Path 'secret' 'token.txt')) @($run.Secrets)[0] 'secret copy'
        Assert-Equal (Join-Path $run.Work 'sandbox.wsb') $run.Configuration 'configuration'
        Assert-Equal 'secret' (Get-Content -LiteralPath $secret -Raw).Trim() 'the secret itself is left where it was'
    }

    Test-Case 'a path is taken from where PowerShell stands, and has this system''s separators' {
        Push-Location (Join-Path $root 'project')
        try {
            $run = New-SandboxWorkFolder -Path 'target/sandbox/relative' -GuestScript 'packaging/sandbox/guest.ps1'
            Assert-Equal (Join-Path $root (Join-Path 'project' (Join-Path 'target' (Join-Path 'sandbox' 'relative')))) $run.Work 'work'
            Assert-Equal $true (Test-Path -LiteralPath (Join-Path $run.In 'guest.ps1')) 'the guest script was found'
        } finally {
            Pop-Location
        }
    }

    Test-Case 'an earlier run is emptied, and a folder that is not a run''s is refused whole' {
        $work = Join-Path $root 'runs/again'
        $run = New-SandboxWorkFolder -Path $work -GuestScript $guestScript -Item $installer
        [void](New-TestFile (Join-Path $run.Out 'report.txt') 'PASS  earlier')
        $leftover = New-TestFile (Join-Path $run.In 'leftover.exe')
        (Get-Item -LiteralPath $leftover).IsReadOnly = $true
        $run = New-SandboxWorkFolder -Path $work -GuestScript $guestScript
        Assert-Equal @('SandboxGuest.psm1', 'guest.ps1') (Get-Listing $run.In) 'in, again'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath $run.Out -Force).Count 'out, again'

        $other = New-TestFolder 'not-a-run'
        $mine = New-TestFile (Join-Path $other 'out/keep.txt') 'mine'
        Assert-Throws { New-SandboxWorkFolder -Path $other -GuestScript $guestScript } 'holds other files'
        Assert-Equal 'mine' (Get-Content -LiteralPath $mine -Raw).Trim() 'what was there is untouched'
    }

    Test-Case 'what cannot be handed over is refused, and no copy of a secret is left behind' {
        $work = Join-Path $root 'runs/refused'
        Assert-Throws { New-SandboxWorkFolder -Path $work -GuestScript (Join-Path $root 'no-guest.ps1') } 'No guest script'
        Assert-Throws { New-SandboxWorkFolder -Path $work -GuestScript $guestScript -Item (Join-Path $root 'missing.exe') } 'Not found, so not handed to the sandbox'
        # A run that stopped while its folder was being made is run again in the same folder.
        $twin = New-TestFile (Join-Path $root 'twin/guest.ps1')
        Assert-Throws { New-SandboxWorkFolder -Path $work -GuestScript $guestScript -Item $twin } 'are named guest.ps1'
        Assert-Throws { New-SandboxWorkFolder -Path $work -GuestScript $guestScript -Item @{ Path = $installer; To = 'a/b' } } "cannot be a folder's name"
        Assert-Throws { New-SandboxWorkFolder -Path $work -GuestScript $guestScript -Item @{ Path = $installer; To = 'secret' } } "cannot be a folder's name"

        $first = New-TestFile (Join-Path $root 'keys/a/token.txt') 'one'
        $second = New-TestFile (Join-Path $root 'keys/b/token.txt') 'two'
        Assert-Throws { New-SandboxWorkFolder -Path $work -GuestScript $guestScript -Secret $first, (Join-Path $root 'keys/none.txt') } 'No secret file'
        Assert-Equal $false (Test-Path -LiteralPath (Join-Path $work 'in/secret')) 'nothing copied when one is missing'
        Assert-Throws { New-SandboxWorkFolder -Path $work -GuestScript $guestScript -Secret $first, $second } 'are named token.txt'
        Assert-Equal $false (Test-Path -LiteralPath (Join-Path $work 'in/secret')) 'the first copy went with the refusal'
    }

    # --- the report -----------------------------------------------------------------------------------
    Test-Case 'a report counts its checks and leaves its notes alone' {
        $file = Join-Path (New-TestFolder 'report') 'report.txt'
        Set-Content -LiteralPath $file -Encoding UTF8 -Value @(
            'note  started', "PASS  installed  exit=0 $arabic", 'FAIL  one shortcut  found 2', 'PASSED is no check', 'note  FAIL inside a note', 'PASS')
        $read = Read-SandboxReport -Path $file, (Join-Path $root 'report/none.txt')
        Assert-Equal 2 $read.Passed 'passed'
        Assert-Equal 1 $read.Failed 'failed'
        Assert-Equal 'FAIL  one shortcut  found 2' @($read.Failures)[0] 'the failed line'
        Assert-Equal 6 @($read.Lines).Count 'lines'
        Assert-Equal "PASS  installed  exit=0 $arabic" @($read.Lines)[1] 'Arabic comes back as written'
    }

    # --- a run, with something standing in for the sandbox ---------------------------------------------
    Test-Case 'a run returns what the guest reported, hands it the arguments and deletes the secret' {
        Set-StandIn
        $script:guestWrites = { param($out) Write-GuestReport $out 'note  started', 'PASS  installed  exit=0', 'PASS  opens', 'FAIL  removed  exit=3' }
        $secret = New-TestFile (Join-Path $root 'keys/run/token.txt') 'secret'
        $work = Join-Path $root 'runs/reported'
        $result = Invoke-SandboxTest -WorkFolder $work -GuestScript $guestScript -Item $installer -Secret $secret `
            -Argument @{ Version = '1.2.0' } -MemoryMB 6144 -Quiet
        Assert-Equal 1 $script:started 'sandboxes started'
        Assert-Equal 2 $result.Passed 'passed'
        Assert-Equal 1 $result.Failed 'failed'
        Assert-Equal 'FAIL  removed  exit=3' @($result.Failures)[0] 'the failed line'
        Assert-Equal 4 @($result.Lines).Count 'lines'
        Assert-Equal (Join-Path $work 'out') $result.Out 'out'
        [xml]$xml = Get-Content -LiteralPath (Join-Path $work 'sandbox.wsb') -Raw -Encoding UTF8
        Assert-Equal 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\sandbox\in\guest.ps1 -Version 1.2.0' $xml.Configuration.LogonCommand.Command 'command'
        Assert-Equal (Join-Path $work 'in') @($xml.Configuration.MappedFolders.MappedFolder)[0].HostFolder 'the folder handed over'
        Assert-Equal '6144' $xml.Configuration.MemoryInMB 'memory'
        Assert-Equal $false (Test-Path -LiteralPath (Join-Path $work 'in/secret/token.txt')) 'the secret copy is gone'
        Assert-Equal $true (Test-Path -LiteralPath $secret) 'the secret itself stays'
        Assert-Equal 0 @($script:stopped).Count 'nothing was left to close'
    }

    Test-Case 'a guest that checked nothing fails the run' {
        Set-StandIn
        $script:guestWrites = { param($out) Write-GuestReport $out 'note  started', 'note  done' }
        $result = Invoke-SandboxTest -WorkFolder (Join-Path $root 'runs/nothing') -GuestScript $guestScript -Quiet
        Assert-Equal 0 $result.Passed 'passed'
        Assert-Equal 1 $result.Failed 'failed'
        Assert-Like 'FAIL  the guest made no check*' @($result.Failures)[0] 'the failure'
    }

    Test-Case 'a check made on this computer does not stand for a guest that checked nothing' {
        Set-StandIn -With @{ Running = { if ($script:started) { return @('sandbox') }; return @() } }
        $script:guestWrites = { param($out) Write-GuestReport $out 'note  started' -NotDone }
        $step = {
            param($run)
            Add-SandboxHostCheck $run 'the program answers from outside' $true
            Set-Content -LiteralPath (Join-Path $run.Out 'done.txt') -Value 'done'
        }
        $result = Invoke-SandboxTest -WorkFolder (Join-Path $root 'runs/host-only') -GuestScript $guestScript -WhileWaiting $step -Quiet
        Assert-Equal 1 $result.Passed 'passed'
        Assert-Equal 1 $result.Failed 'failed'
        Assert-Like 'FAIL  the guest made no check*' @($result.Failures)[0] 'the failure'
    }

    Test-Case 'a sandbox still open is waited for before its folder is emptied' {
        # An earlier run left the sandbox open on this folder; while it is, nothing there is touched.
        $work = Join-Path $root 'runs/still-open'
        $earlier = New-SandboxWorkFolder -Path $work -GuestScript $guestScript -Item $installer
        $log = New-TestFile (Join-Path $earlier.Out 'install.log') 'the earlier run''s log'
        Set-StandIn -With @{ Running = { @('the earlier sandbox') } }
        Assert-Throws { Invoke-SandboxTest -WorkFolder $work -GuestScript $guestScript -Quiet } 'A Windows Sandbox is still open'
        Assert-Equal $true (Test-Path -LiteralPath $log) 'the earlier run''s log'
        Assert-Equal $true (Test-Path -LiteralPath (Join-Path $earlier.In 'My Program-1.2.0-setup.exe')) 'the earlier run''s installer'
    }

    Test-Case 'a guest that says done with no report is an error' {
        Set-StandIn
        $script:guestWrites = { param($out) Set-Content -LiteralPath (Join-Path $out 'done.txt') -Value 'done' }
        Assert-Throws { Invoke-SandboxTest -WorkFolder (Join-Path $root 'runs/no-report') -GuestScript $guestScript -Quiet } 'wrote no report'
    }

    Test-Case 'a sandbox that closes without a report ends the wait at once' {
        # Open at the first look after it started, gone at the second.
        Set-StandIn -With @{ StartSeconds = 600; Running = {
                if (-not $script:started) { return @() }
                $script:asked++
                if ($script:asked -eq 1) { return @('sandbox') }
                return @()
            } }
        Assert-Throws { Invoke-SandboxTest -WorkFolder (Join-Path $root 'runs/closed') -GuestScript $guestScript -TimeoutMinutes 10 -Quiet } 'closed or never started'
    }

    Test-Case 'a sandbox that never opens ends the wait after its time to appear' {
        Set-StandIn -With @{ StartSeconds = 0.05 }
        Assert-Throws { Invoke-SandboxTest -WorkFolder (Join-Path $root 'runs/never') -GuestScript $guestScript -TimeoutMinutes 10 -Quiet } 'closed or never started'
        Assert-Equal 1 $script:started 'it was started once'
    }

    Test-Case 'a launcher that ends at once and opens nothing is started once more' {
        # The first launcher ends at once; the second opens the sandbox, whose guest reports.
        Set-StandIn -With @{ StartSeconds = 600; Start = {
                param([string]$Configuration)
                $script:started++
                if ($script:started -eq 2) { Write-GuestReport (Join-Path (Split-Path -Parent $Configuration) 'out') 'PASS  installed' }
                return [pscustomobject]@{ HasExited = ($script:started -eq 1); ExitCode = 1 }
            } }
        $result = Invoke-SandboxTest -WorkFolder (Join-Path $root 'runs/again-launched') -GuestScript $guestScript -TimeoutMinutes 10 -Quiet
        Assert-Equal 2 $script:started 'sandboxes started'
        Assert-Equal 1 $result.Passed 'passed'
        Assert-Equal 0 $result.Failed 'failed'
        Assert-Equal @('PASS  installed', 'note  host: WindowsSandbox.exe ended with code 1, and no sandbox opened; started again') $result.Lines 'lines'
    }

    Test-Case 'a launcher that ends twice opening nothing ends the run, saying its code' {
        Set-StandIn -With @{ StartSeconds = 600; Start = {
                param([string]$Configuration)
                $script:started++
                return [pscustomobject]@{ HasExited = $true; ExitCode = 5 }
            } }
        Assert-Throws { Invoke-SandboxTest -WorkFolder (Join-Path $root 'runs/never-launched') -GuestScript $guestScript -TimeoutMinutes 10 -Quiet } 'ended with code 5, and no sandbox opened, twice'
        Assert-Equal 2 $script:started 'sandboxes started'
    }

    Test-Case 'a launcher that ends once the sandbox is open is no reason to start another' {
        Set-StandIn -With @{ Running = { if ($script:started) { return @('client') }; return @() }; Start = {
                param([string]$Configuration)
                $script:started++
                Write-GuestReport (Join-Path (Split-Path -Parent $Configuration) 'out') 'PASS  installed' -NotDone
                return [pscustomobject]@{ HasExited = $true; ExitCode = 0 }
            } }
        $script:guestWrites = $null
        $step = { param($run) $run.State['n'] = 1 + [int]$run.State['n']; if ($run.State['n'] -ge 3) { Set-Content -LiteralPath (Join-Path $run.Out 'done.txt') -Value 'done' } }
        $result = Invoke-SandboxTest -WorkFolder (Join-Path $root 'runs/handed-on') -GuestScript $guestScript -WhileWaiting $step -Quiet
        Assert-Equal 1 $script:started 'sandboxes started'
        Assert-Equal 1 $result.Passed 'passed'
    }

    Test-Case 'a run past its time limit stops, leaves the sandbox open and deletes the secret' {
        Set-StandIn -With @{ Running = { if ($script:started) { return @('sandbox') }; return @() } }
        $secret = New-TestFile (Join-Path $root 'keys/late/token.txt') 'secret'
        $work = Join-Path $root 'runs/late'
        Assert-Throws { Invoke-SandboxTest -WorkFolder $work -GuestScript $guestScript -Secret $secret -TimeoutMinutes 0.001 -Quiet } 'No report after 0.001 minutes'
        Assert-Equal 0 @($script:stopped).Count 'the sandbox is left open to look at'
        Assert-Equal $false (Test-Path -LiteralPath (Join-Path $work 'in/secret/token.txt')) 'the secret copy is gone'
    }

    Test-Case 'another sandbox still open is waited for, then the run is refused without starting one' {
        Set-StandIn -With @{ Running = { @('another') } }
        Assert-Throws { Invoke-SandboxTest -WorkFolder (Join-Path $root 'runs/busy') -GuestScript $guestScript -Quiet } 'A Windows Sandbox is still open'
        Assert-Equal 0 $script:started 'sandboxes started'
    }

    Test-Case 'what is left of the sandbox after its report is closed' {
        Set-StandIn -With @{ Running = { if ($script:started) { return @('sandbox', 'client') }; return @() } }
        $script:guestWrites = { param($out) Write-GuestReport $out 'PASS  installed' }
        $result = Invoke-SandboxTest -WorkFolder (Join-Path $root 'runs/leftover') -GuestScript $guestScript -Quiet
        Assert-Equal 1 $result.Passed 'passed'
        Assert-Equal @('sandbox', 'client') $script:stopped 'what was closed'
    }

    Test-Case 'a step on this computer runs while the sandbox does, and its error is a failed check' {
        Set-StandIn -With @{ Running = { if ($script:started) { return @('sandbox') }; return @() } }
        $script:guestWrites = { param($out) Write-GuestReport $out 'PASS  installed' -NotDone }
        $step = {
            param($run)
            $run.State['calls'] = 1 + [int]$run.State['calls']
            if ($run.State['calls'] -eq 1) {
                Add-SandboxHostCheck $run 'the program answers from outside' $true 'status=200'
                return
            }
            Set-Content -LiteralPath (Join-Path $run.Out 'done.txt') -Value 'done'
            throw 'no route to the sandbox'
        }
        $result = Invoke-SandboxTest -WorkFolder (Join-Path $root 'runs/host-step') -GuestScript $guestScript -WhileWaiting $step -Quiet
        Assert-Equal 2 $result.Passed 'passed'
        Assert-Equal 1 $result.Failed 'failed'
        Assert-Equal @('PASS  installed', 'PASS  host: the program answers from outside  status=200',
            'FAIL  host: the step on this computer itself  no route to the sandbox') $result.Lines 'lines'
    }

    Test-Case 'without Windows Sandbox a run is refused before anything is staged' {
        Set-StandIn -With @{ Available = { $false } }
        $work = Join-Path $root 'runs/unavailable'
        Assert-Throws { Invoke-SandboxTest -WorkFolder $work -GuestScript $guestScript -Quiet } 'Windows Sandbox is not turned on here'
        Assert-Equal $false (Test-Path -LiteralPath $work) 'nothing staged'
        Assert-Equal 0 $script:started 'sandboxes started'
    }

    Test-Case 'a secret is not staged for a run whose arguments are refused' {
        Set-StandIn
        $secret = New-TestFile (Join-Path $root 'keys/bad/token.txt') 'secret'
        $work = Join-Path $root 'runs/bad-arguments'
        Assert-Throws { Invoke-SandboxTest -WorkFolder $work -GuestScript $guestScript -Secret $secret -Argument @{ Title = 'a "b"' } -Quiet } 'holds a quote'
        Assert-Equal $false (Test-Path -LiteralPath $work) 'nothing staged'
    }

    # --- the guest's half -----------------------------------------------------------------------------
    Test-Case 'outside a sandbox a guest script is refused, and so is all that installs, removes or starts' {
        Assert-Throws { Invoke-SandboxGuest { throw 'the script ran' } } 'runs only inside Windows Sandbox'
        Assert-Throws { Install-SandboxSetup -Path $installer -Kind Inno } 'runs only inside Windows Sandbox'
        Assert-Throws { Uninstall-SandboxSetup 'My Program' } 'runs only inside Windows Sandbox'
        Assert-Throws { Start-SandboxAsStandardUser -Name 'open' -Command 'echo' } 'runs only inside Windows Sandbox'
    }

    $guestModule = Get-Module SandboxGuest
    $guestOut = New-TestFolder 'guest-out'
    & $guestModule { param($out) $script:Outside = $true; $script:Out = $out } $guestOut

    Test-Case 'a guest''s report has its checks, its notes and "done", as the other half reads them' {
        Invoke-SandboxGuest {
            Add-SandboxCheck 'installed' (0 -eq 0) 'exit=0'
            Add-SandboxCheck 'one shortcut' @() 'found none'
            Add-SandboxCheck "two`r`nlines" 'yes' "a`nb"
            Add-SandboxNote "version 1.2.0 $arabic"
            Add-SandboxCheck 'no detail' $true
        }
        $lines = @(Get-Content -LiteralPath (Join-Path $guestOut 'report.txt') -Encoding UTF8)
        Assert-Like 'note  started * elevated=* windows=* powershell=*' $lines[0] 'first line'
        Assert-Equal @('PASS  installed  exit=0', 'FAIL  one shortcut  found none', 'PASS  two lines  a b', "note  version 1.2.0 $arabic",
            'PASS  no detail') $lines[1..5] 'checks and notes'
        Assert-Like 'note  done *' $lines[6] 'last line'
        Assert-Equal 7 $lines.Count 'lines'
        Assert-Equal $true (Test-Path -LiteralPath (Join-Path $guestOut 'done.txt')) 'done'
        $read = Read-SandboxReport -Path (Join-Path $guestOut 'report.txt')
        Assert-Equal 3 $read.Passed 'passed, as the other half counts'
        Assert-Equal 1 $read.Failed 'failed, as the other half counts'
    }

    Test-Case 'an error in a guest script is a failed check with its line, and the run still ends' {
        Invoke-SandboxGuest {
            Add-SandboxCheck 'before' $true
            throw 'no installer was handed over'
        }
        $lines = @(Get-Content -LiteralPath (Join-Path $guestOut 'report.txt') -Encoding UTF8)
        Assert-Equal 'PASS  before' $lines[1] 'what came before stays'
        Assert-Like "FAIL  the guest script itself: no installer was handed over at line *: throw 'no installer was handed over'" $lines[2] 'the error'
        Assert-Like 'note  done *' $lines[3] 'last line'
        Assert-Equal $true (Test-Path -LiteralPath (Join-Path $guestOut 'done.txt')) 'done'
        Assert-Equal 4 $lines.Count 'the earlier report was replaced, not added to'
    }

    Test-Case 'an installer is run with no questions and a log, each kind its own way' {
        $inno = Get-SandboxSetupCommand -Path 'C:\sandbox\in\My Program-1.2.0-setup.exe' -Kind Inno -Log 'C:\sandbox\out\install.log' -Argument '/MACHINE=main'
        Assert-Equal 'C:\sandbox\in\My Program-1.2.0-setup.exe' $inno.FilePath 'Inno: program'
        Assert-Equal '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /LOG="C:\sandbox\out\install.log" /MACHINE=main' $inno.ArgumentList 'Inno: arguments'
        $exe = Get-SandboxSetupCommand -Path 'C:\sandbox\in\My Program-1.2.0.exe' -Kind JPackage -Log 'C:\sandbox\out\install.log'
        Assert-Equal 'C:\sandbox\in\My Program-1.2.0.exe' $exe.FilePath 'jpackage exe: program'
        Assert-Equal '/quiet /norestart /L*v "C:\sandbox\out\install.log"' $exe.ArgumentList 'jpackage exe: arguments'
        $msi = Get-SandboxSetupCommand -Path 'C:\sandbox\in\My Program-1.2.0.MSI' -Kind JPackage -Log 'C:\sandbox\out\install.log'
        Assert-Equal 'msiexec.exe' $msi.FilePath 'msi: program'
        Assert-Equal '/i "C:\sandbox\in\My Program-1.2.0.MSI" /quiet /norestart /L*v "C:\sandbox\out\install.log"' $msi.ArgumentList 'msi: arguments'
        Assert-Throws { Get-SandboxSetupCommand -Path 'C:\a.msi' -Kind Inno -Log 'C:\l.log' } 'Inno Setup does not make'
    }

    Test-Case 'a condition is waited for until it holds, or until its time is over' {
        $script:looks = 0
        Assert-Equal $true (Wait-SandboxUntil -Seconds 30 -EverySeconds 0.01 { $script:looks++; $script:looks -ge 3 }) 'came to hold'
        Assert-Equal 3 $script:looks 'looked three times'
        Assert-Equal $false (Wait-SandboxUntil -Seconds 0 -EverySeconds 0.01 { $false }) 'never held'
        Assert-Equal $false (Wait-SandboxUntil -Seconds 0 -EverySeconds 0.01 { }) 'an answer of nothing is no'
    }

    Test-Case 'a port answers while something listens on it, and not after' {
        $listener = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback), 0
        $listener.Start()
        try {
            $port = ([Net.IPEndPoint]$listener.LocalEndpoint).Port
            Assert-Equal $true (Test-SandboxPort '127.0.0.1' $port) 'listening'
        } finally {
            $listener.Stop()
        }
        Assert-Equal $false (Test-SandboxPort '127.0.0.1' $port) 'stopped'
    }

    $windowsOnly = ''
    if (-not $windows) { $windowsOnly = 'reads Windows itself' }
    Test-Case 'installed programs, shortcuts and services are looked for without changing anything' -SkipBecause $windowsOnly {
        Assert-Equal 0 @(Get-SandboxUninstallEntry 'No program is named like this 7f3a').Count 'no such program'
        foreach ($entry in @(Get-SandboxUninstallEntry '*' | Select-Object -First 3)) {
            if (-not $entry.DisplayName -or -not $entry.Key -or -not $entry.Hive) { throw "an entry with no name, key or hive: $entry" }
        }
        Assert-Equal 0 @(Get-SandboxShortcut 'Q:\no such folder 7f3a\*.exe').Count 'no such shortcut'
        Assert-Equal 'absent' (Get-SandboxServiceState 'no-such-service-7f3a') 'no such service'
    }
} finally {
    & $hostModule { param($table) foreach ($key in $table.Keys) { $script:Sandbox[$key] = $table[$key] } } $real
    & (Get-Module SandboxGuest) { $script:Outside = $false; $script:Out = 'C:\sandbox\out' }
    Get-ChildItem -LiteralPath $root -Recurse -File -Force | Where-Object { $_.IsReadOnly } | ForEach-Object { $_.IsReadOnly = $false }
    Remove-Item -LiteralPath $root -Recurse -Force
}

Write-Host ''
Write-Host "$script:passed passed, $script:failures failed (PowerShell $($PSVersionTable.PSVersion))"
if ($script:failures) { exit 1 }
