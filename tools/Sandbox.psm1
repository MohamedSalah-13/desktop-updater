<#
.SYNOPSIS
    Tries a program's installer in Windows Sandbox - a clean Windows that is thrown away when it closes -
    and reads back what the script that ran inside it found.

.DESCRIPTION
    What no green build can see - the installation itself, the shortcuts, the program started by a person
    who is no administrator, an upgrade over an older install, the uninstall - is proven only on a clean
    Windows. This module is the half every program repeats: it stages two folders, writes the sandbox's
    configuration, waits until no other sandbox is open (only one runs at a time), starts one, waits for
    the report, closes what is left of the sandbox and counts the checks.

    What belongs to one program - what it installs, where, and what must be true afterwards - is its own
    guest script, which runs inside the sandbox and imports tools/SandboxGuest.psm1 (copied in beside it):

        $updaterHome = $env:DESKTOP_UPDATER_HOME
        if (-not $updaterHome) {
            $repository = & git -C $PSScriptRoot rev-parse --show-toplevel 2>$null
            $updaterHome = Join-Path (Split-Path -Parent $repository) 'desktop-updater'
        }
        Import-Module (Join-Path $updaterHome 'tools/Sandbox.psm1') -Force

        $result = Invoke-SandboxTest -WorkFolder target\sandbox\install `
            -GuestScript packaging\sandbox\guest.ps1 -Item $installer
        if ($result.Failed) { exit 1 }

    tools/sandbox.example.ps1 and tools/sandbox-guest.example.ps1 are a pair to copy.

    Inside the sandbox the two folders are C:\sandbox\in (read-only: the guest script, the guest module and
    what -Item names) and C:\sandbox\out (the report, the installers' logs and the pictures, which stay on
    this computer in <WorkFolder>\out).

    Needs Windows 10 or 11 Pro with the Windows Sandbox feature turned on, and has been run on Windows 10
    alone. The functions that only build text and folders run in Windows PowerShell 5.1 and in PowerShell 7
    on any system, which is how tools/tests/Sandbox.Tests.ps1 tests them.
#>

Set-StrictMode -Version 2.0

# Where the two folders are inside the sandbox. tools/SandboxGuest.psm1 names the same two.
$script:GuestIn = 'C:\sandbox\in'
$script:GuestOut = 'C:\sandbox\out'

# What starts a sandbox, what says one is open, and how long each wait is. The module's tests replace
# them; nothing else should.
$script:Sandbox = @{
    # Returns the launcher's process, which says whether it ended without opening anything.
    Start           = {
        param([string]$Configuration)
        $process = Start-Process -FilePath (Join-Path $env:WINDIR 'System32\WindowsSandbox.exe') -ArgumentList "`"$Configuration`"" -PassThru
        # Without its handle taken now, Windows PowerShell 5.1 has no exit code to give once it has ended.
        [void]$process.Handle
        $process
    }
    Running         = { @(Get-Process -Name 'WindowsSandbox', 'WindowsSandboxClient' -ErrorAction SilentlyContinue) }
    Stop            = { param($Processes) $Processes | Stop-Process -Force -ErrorAction SilentlyContinue }
    Available       = { Test-SandboxAvailable }
    BusySeconds     = 300   # how long an earlier sandbox is given to close
    SettleSeconds   = 30    # a sandbox's virtual machine outlives its window
    StartSeconds    = 180   # how long a sandbox may take to appear
    RetrySeconds    = 20    # how long nothing may be open after the launcher ended, before it is started again
    LeftoverSeconds = 60    # how long the guest is given to shut itself down after its report
    PollSeconds     = 10
}

function Wait-Seconds {
    # Start-Sleep -Seconds takes whole seconds in Windows PowerShell 5.1.
    param([double]$Seconds)
    if ($Seconds -gt 0) { Start-Sleep -Milliseconds ([int]($Seconds * 1000)) }
}

function Resolve-FullPath {
    # Against PowerShell's own location, which [IO.Path]::GetFullPath does not know, and for a path that
    # does not exist yet.
    param([string]$Path)
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function Write-Utf8 {
    # The same bytes in Windows PowerShell 5.1 and PowerShell 7: UTF-8 with no mark at its start.
    param([string]$Path, [string]$Text)
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Test-LauncherEnded {
    # Whether what Start returned is a process that has ended. Anything else says nothing.
    param($Launcher)
    if ($null -eq $Launcher -or -not $Launcher.PSObject.Properties['HasExited']) { return $false }
    return [bool]$Launcher.HasExited
}

function Test-SandboxAvailable {
    <# Whether Windows Sandbox is turned on on this computer. #>
    [CmdletBinding()]
    param()
    if ($env:OS -ne 'Windows_NT') { return $false }
    return (Test-Path -LiteralPath (Join-Path $env:WINDIR 'System32\WindowsSandbox.exe') -PathType Leaf)
}

function ConvertTo-SandboxCommand {
    <#
    .SYNOPSIS
        The command a sandbox runs once it has started: the guest script from C:\sandbox\in, with the
        arguments given.

    .DESCRIPTION
        A value of $true is a switch (-Name alone) and $false is left out. Anything else is written as text,
        in quotes when it holds a space. The arguments come in the order of their names, so two runs with
        the same arguments make the same command.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Script,
        [hashtable]$Argument = @{}
    )
    if ($Script -notmatch '^[A-Za-z0-9._-]+\.ps1$') {
        throw "The guest script's file name '$Script' must be letters, digits, dots and dashes, ending in .ps1."
    }
    $words = New-Object System.Collections.Generic.List[string]
    foreach ($word in @('powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "$script:GuestIn\$Script")) {
        $words.Add($word)
    }
    foreach ($name in @($Argument.Keys | Sort-Object)) {
        if ($name -notmatch '^[A-Za-z][A-Za-z0-9]*$') { throw "'$name' is not a parameter's name." }
        $value = $Argument[$name]
        if ($value -is [bool] -or $value -is [switch]) {
            if ($value) { $words.Add("-$name") }
            continue
        }
        if ($null -eq $value) { throw "The argument $name has no value." }
        $text = [string]$value
        if ($text -match '["\r\n]') {
            throw "The argument $name holds a quote or a line break, which the sandbox's command line cannot carry."
        }
        if ($text -eq '' -or $text -match '\s') {
            # A backslash just before the closing quote would escape it.
            $text = '"' + ($text -replace '(\\+)$', '$1$1') + '"'
        }
        $words.Add("-$name")
        $words.Add($text)
    }
    return ($words -join ' ')
}

function New-SandboxConfiguration {
    <#
    .SYNOPSIS
        The text of a sandbox's configuration (a .wsb file): the folder it reads from, the folder it writes
        its report to, and the command it runs when it has started.

    .DESCRIPTION
        The first folder is read-only inside the sandbox, so nothing the guest does reaches the files it was
        handed. Paths and the command are written as XML text, so an ampersand in a folder's name is no
        broken file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InFolder,
        [Parameter(Mandatory)][string]$OutFolder,
        [Parameter(Mandatory)][string]$Command,
        [ValidateRange(2048, 65536)][int]$MemoryMB = 4096,
        [switch]$NoNetwork
    )
    $networking = 'Enable'
    if ($NoNetwork) { $networking = 'Disable' }
    $escape = { param([string]$text) [System.Security.SecurityElement]::Escape($text) }
    $lines = @(
        '<Configuration>',
        "  <Networking>$networking</Networking>",
        "  <MemoryInMB>$MemoryMB</MemoryInMB>",
        '  <MappedFolders>',
        '    <MappedFolder>',
        "      <HostFolder>$(& $escape $InFolder)</HostFolder>",
        "      <SandboxFolder>$script:GuestIn</SandboxFolder>",
        '      <ReadOnly>true</ReadOnly>',
        '    </MappedFolder>',
        '    <MappedFolder>',
        "      <HostFolder>$(& $escape $OutFolder)</HostFolder>",
        "      <SandboxFolder>$script:GuestOut</SandboxFolder>",
        '      <ReadOnly>false</ReadOnly>',
        '    </MappedFolder>',
        '  </MappedFolders>',
        '  <LogonCommand>',
        "    <Command>$(& $escape $Command)</Command>",
        '  </LogonCommand>',
        '</Configuration>'
    )
    return ($lines -join "`r`n") + "`r`n"
}

function New-SandboxWorkFolder {
    <#
    .SYNOPSIS
        Makes a run's folder from nothing: "in" with the guest script, the guest module and the items named,
        and an empty "out". Returns where each is.

    .DESCRIPTION
        An item is a file or a folder, copied to the top of "in"; @{ Path = ...; To = 'old' } copies it into
        a folder of that name instead (an older installer for an upgrade, say). A secret - a token, a
        password file - goes to in\secret, and Invoke-SandboxTest deletes it when the run ends, whatever
        happened.

        The folder is this module's to empty: one that holds anything but an earlier run is refused, so a
        mistyped path deletes nothing.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$GuestScript,
        [object[]]$Item = @(),
        [string[]]$Secret = @()
    )
    $work = Resolve-FullPath $Path
    $guest = Resolve-FullPath $GuestScript
    if (-not (Test-Path -LiteralPath $guest -PathType Leaf)) { throw "No guest script at $guest." }
    $in = Join-Path $work 'in'
    $out = Join-Path $work 'out'
    $configuration = Join-Path $work 'sandbox.wsb'

    if (Test-Path -LiteralPath $work -PathType Leaf) { throw "$work is a file; the run needs a folder of its own." }
    if (Test-Path -LiteralPath $work) {
        $held = @(Get-ChildItem -LiteralPath $work -Force)
        if ($held.Count -and -not (Test-Path -LiteralPath $configuration -PathType Leaf)) {
            throw "$work holds other files. Name a folder that is this run's alone: it is emptied before every run."
        }
        foreach ($earlier in @($in, $out, $configuration)) {
            if (Test-Path -LiteralPath $earlier) { Remove-Item -LiteralPath $earlier -Recurse -Force }
        }
    }
    [void](New-Item -ItemType Directory -Force -Path $in)
    [void](New-Item -ItemType Directory -Force -Path $out)
    # Marks the folder as a run's from here on, so one that stops below can be run again.
    Write-Utf8 $configuration "<Configuration/>`r`n"

    $place = {
        param([string]$Source, [string]$Folder)
        $target = Join-Path $Folder (Split-Path -Leaf $Source)
        if (Test-Path -LiteralPath $target) { throw "Two things handed to the sandbox are named $(Split-Path -Leaf $Source)." }
        Copy-Item -LiteralPath $Source -Destination $Folder -Recurse
        return $target
    }

    [void](& $place $guest $in)
    [void](& $place (Join-Path $PSScriptRoot 'SandboxGuest.psm1') $in)
    foreach ($entry in $Item) {
        $source = $entry
        $to = ''
        if ($entry -is [System.Collections.IDictionary]) {
            $source = $entry['Path']
            $to = [string]$entry['To']
        }
        if (-not $source) { throw 'An item handed to the sandbox names no path.' }
        $source = Resolve-FullPath ([string]$source)
        if (-not (Test-Path -LiteralPath $source)) { throw "Not found, so not handed to the sandbox: $source" }
        $folder = $in
        if ($to) {
            if ($to -notmatch '^[A-Za-z0-9._-]+$' -or $to -eq 'secret') { throw "'$to' cannot be a folder's name in the sandbox." }
            $folder = Join-Path $in $to
            [void](New-Item -ItemType Directory -Force -Path $folder)
        }
        [void](& $place $source $folder)
    }

    # Last, and all or none: a run that stops here leaves no copy of a secret behind.
    $secrets = New-Object System.Collections.Generic.List[string]
    if ($Secret.Count) {
        $sources = @($Secret | ForEach-Object { Resolve-FullPath $_ })
        foreach ($source in $sources) {
            if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "No secret file at $source." }
        }
        $folder = Join-Path $in 'secret'
        [void](New-Item -ItemType Directory -Force -Path $folder)
        try {
            foreach ($source in $sources) { $secrets.Add((& $place $source $folder)) }
        } catch {
            Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
            throw
        }
    }

    return [pscustomobject]@{
        Work          = $work
        In            = $in
        Out           = $out
        Configuration = $configuration
        Script        = (Split-Path -Leaf $guest)
        Secrets       = $secrets.ToArray()
    }
}

function Read-SandboxReport {
    <#
    .SYNOPSIS
        Reads a run's report files and counts their checks: a line that begins with PASS or with FAIL is one,
        and any other line is a note.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$Path)
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($file in $Path) {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { continue }
        foreach ($line in @(Get-Content -LiteralPath $file -Encoding UTF8)) { $lines.Add([string]$line) }
    }
    $passed = @($lines | Where-Object { $_ -cmatch '^PASS(\s|$)' })
    $failures = @($lines | Where-Object { $_ -cmatch '^FAIL(\s|$)' })
    return [pscustomobject]@{
        Lines    = $lines.ToArray()
        Passed   = $passed.Count
        Failed   = $failures.Count
        Failures = $failures
    }
}

function Add-SandboxHostCheck {
    <#
    .SYNOPSIS
        A check made on this computer while the sandbox runs, added to the run's report.

    .DESCRIPTION
        For -WhileWaiting: what only this side can see - that the program in the sandbox answers from
        outside it, say. $Run is what the script block is handed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)]$Run,
        [Parameter(Mandatory, Position = 1)][string]$Name,
        [Parameter(Position = 2)]$Ok,
        [Parameter(Position = 3)][AllowEmptyString()][string]$Detail = ''
    )
    $mark = 'FAIL'
    if ([bool]$Ok) { $mark = 'PASS' }
    $line = ("$mark  host: $Name  $Detail" -replace '[\r\n]+', ' ').TrimEnd()
    Add-Content -LiteralPath (Join-Path $Run.Out 'host.txt') -Value $line -Encoding UTF8
}

function Invoke-SandboxTest {
    <#
    .SYNOPSIS
        Runs a guest script in a new Windows Sandbox and returns what it reported: Passed, Failed, the
        failed lines, every line, and the folder its logs are in.

    .DESCRIPTION
        1. Makes <WorkFolder>\in and \out (New-SandboxWorkFolder) and the configuration beside them.
        2. Waits until no other sandbox is open: only one runs at a time, and one that is still shutting
           down refuses the next without a word.
        3. Starts the sandbox, whose window opens on this computer, and waits for the guest's done.txt.
           A sandbox that closed, or never opened, without a report ends the wait at once.
        4. Closes what is left of the sandbox: a guest shuts itself down, but not always.
        5. Reads report.txt, and host.txt if -WhileWaiting wrote one. A report with no check in it counts
           as a failure: a run that checked nothing proved nothing.

        A run that passes its time limit leaves the sandbox open to look at. Secrets are deleted from the
        folder whatever happened.

    .PARAMETER Argument
        Parameters for the guest script: @{ Version = '1.2.0'; Upgrade = $true }.

    .PARAMETER WhileWaiting
        Called every few seconds while the sandbox runs, with an object holding In, Out and State (a table
        of its own to remember things in). For a step only this computer can take; record what it finds with
        Add-SandboxHostCheck. An error in it is a failed check, not the end of the run.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkFolder,
        [Parameter(Mandatory)][string]$GuestScript,
        [object[]]$Item = @(),
        [string[]]$Secret = @(),
        [hashtable]$Argument = @{},
        [double]$TimeoutMinutes = 30,
        [int]$MemoryMB = 4096,
        [switch]$NoNetwork,
        [scriptblock]$WhileWaiting,
        [switch]$Quiet
    )
    if (-not (& $script:Sandbox.Available)) {
        throw 'Windows Sandbox is not turned on here. It is a feature of Windows 10 and 11 Pro: "Turn Windows features on or off", then "Windows Sandbox".'
    }
    # Before anything is copied: a secret must not be staged for a run that cannot start.
    [void](ConvertTo-SandboxCommand -Script (Split-Path -Leaf $GuestScript) -Argument $Argument)
    $running = $script:Sandbox.Running
    $step = [math]::Min(5, $script:Sandbox.PollSeconds)

    # Before the folder is emptied: an open sandbox may be the one an earlier run left open on this very
    # folder, still reading its installers and writing its logs.
    $limit = (Get-Date).AddSeconds($script:Sandbox.BusySeconds)
    while (@(& $running).Count) {
        if ((Get-Date) -gt $limit) { throw 'A Windows Sandbox is still open. Close it and run again.' }
        Wait-Seconds $step
    }
    # Its window goes before its virtual machine does, and a launch in between is refused too.
    Wait-Seconds $script:Sandbox.SettleSeconds

    $run = New-SandboxWorkFolder -Path $WorkFolder -GuestScript $GuestScript -Item $Item -Secret $Secret
    $done = Join-Path $run.Out 'done.txt'
    $report = Join-Path $run.Out 'report.txt'
    $hostReport = Join-Path $run.Out 'host.txt'

    try {
        $command = ConvertTo-SandboxCommand -Script $run.Script -Argument $Argument
        Write-Utf8 $run.Configuration (New-SandboxConfiguration -InFolder $run.In -OutFolder $run.Out -Command $command `
                -MemoryMB $MemoryMB -NoNetwork:$NoNetwork)

        if (-not $Quiet) {
            Write-Host "Starting Windows Sandbox for $($run.Script) (its window closes itself when the guest is done)" -ForegroundColor Cyan
        }
        $launcher = & $script:Sandbox.Start $run.Configuration
        $attempts = 1

        $launched = Get-Date
        $deadline = $launched.AddMinutes($TimeoutMinutes)
        $waiting = [pscustomobject]@{ In = $run.In; Out = $run.Out; State = @{} }
        $seen = $false
        $endedAt = $null
        while (-not (Test-Path -LiteralPath $done)) {
            if ((Get-Date) -gt $deadline) {
                throw "No report after $TimeoutMinutes minutes. The sandbox is left open to look at; what it wrote is in $($run.Out)."
            }
            if (@(& $running).Count) {
                $seen = $true
            } elseif (-not $seen -and (Test-LauncherEnded $launcher)) {
                # WindowsSandbox.exe once ended at once and opened nothing, the first time it was asked after a
                # while, and started at the next try. Nothing had started, so it is asked once more - after a
                # pause, in case a Windows hands the sandbox to another process before ending its launcher.
                if (-not $endedAt) { $endedAt = Get-Date }
                if ((Get-Date) -lt $endedAt.AddSeconds($script:Sandbox.RetrySeconds)) {
                    Wait-Seconds $script:Sandbox.PollSeconds
                    continue
                }
                $endedAt = $null
                $said = "WindowsSandbox.exe ended with code $($launcher.ExitCode), and no sandbox opened"
                if (Test-Path -LiteralPath $done) { break }
                if ($attempts -ge 2) { throw "$said, twice. What it wrote is in $($run.Out)." }
                Add-Content -LiteralPath $hostReport -Value "note  host: $said; started again" -Encoding UTF8
                if (-not $Quiet) { Write-Host "$said; starting it again" -ForegroundColor Yellow }
                Wait-Seconds $script:Sandbox.SettleSeconds
                $launcher = & $script:Sandbox.Start $run.Configuration
                $attempts++
                $launched = Get-Date
            } elseif ($seen -or (Get-Date) -gt $launched.AddSeconds($script:Sandbox.StartSeconds)) {
                # The guest says "done" just before it shuts down.
                if (Test-Path -LiteralPath $done) { break }
                throw "The sandbox closed or never started, and wrote no report. What it wrote is in $($run.Out)."
            }
            if ($WhileWaiting) {
                try {
                    & $WhileWaiting $waiting | Out-Null
                } catch {
                    Add-SandboxHostCheck $waiting 'the step on this computer itself' $false $_.Exception.Message
                }
            }
            Wait-Seconds $script:Sandbox.PollSeconds
        }

        $limit = (Get-Date).AddSeconds($script:Sandbox.LeftoverSeconds)
        while (@(& $running).Count -and (Get-Date) -lt $limit) { Wait-Seconds $step }
        $left = @(& $running)
        if ($left.Count) { [void](& $script:Sandbox.Stop $left) }
    } finally {
        foreach ($file in $run.Secrets) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
    }

    if (-not (Test-Path -LiteralPath $report -PathType Leaf)) {
        throw "The guest said it was done and wrote no report. What it wrote is in $($run.Out)."
    }
    $read = Read-SandboxReport -Path $report, $hostReport
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($line in $read.Lines) { $lines.Add($line) }
    $failures = New-Object System.Collections.Generic.List[string]
    foreach ($line in $read.Failures) { $failures.Add($line) }
    # Asked of the guest's report alone: a check made on this computer is no check of the installer.
    $guest = Read-SandboxReport -Path $report
    if ($guest.Passed + $guest.Failed -eq 0) {
        $nothing = 'FAIL  the guest made no check, so the run proved nothing'
        $lines.Add($nothing)
        $failures.Add($nothing)
    }

    if (-not $Quiet) {
        foreach ($line in $lines) {
            $colour = 'Gray'
            if ($line -cmatch '^FAIL(\s|$)') { $colour = 'Red' } elseif ($line -cmatch '^PASS(\s|$)') { $colour = 'Green' }
            Write-Host $line -ForegroundColor $colour
        }
        Write-Host ''
        Write-Host "Logs in $($run.Out)" -ForegroundColor DarkGray
        if ($failures.Count) {
            Write-Host "$($failures.Count) check(s) failed" -ForegroundColor Red
        } else {
            Write-Host "Every check passed ($($read.Passed))" -ForegroundColor Green
        }
    }
    return [pscustomobject]@{
        Passed   = $read.Passed
        Failed   = $failures.Count
        Failures = $failures.ToArray()
        Lines    = $lines.ToArray()
        Out      = $run.Out
    }
}

Export-ModuleMember -Function Test-SandboxAvailable, ConvertTo-SandboxCommand, New-SandboxConfiguration,
    New-SandboxWorkFolder, Read-SandboxReport, Add-SandboxHostCheck, Invoke-SandboxTest
