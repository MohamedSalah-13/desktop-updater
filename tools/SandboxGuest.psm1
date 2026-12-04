<#
.SYNOPSIS
    What a program's guest script uses inside Windows Sandbox: the report the other side reads, and the
    steps every installer test repeats - installing with no questions, uninstalling, finding the shortcuts
    and the entry in "Apps", starting the program as a person who is no administrator, waiting, a picture.

.DESCRIPTION
    tools/Sandbox.psm1 copies this file into the sandbox beside the program's guest script, which begins:

        Import-Module (Join-Path $PSScriptRoot 'SandboxGuest.psm1') -Force
        Invoke-SandboxGuest {
            $code = Install-SandboxSetup -Path $setup -Kind Inno
            Add-SandboxCheck 'installed' ($code -eq 0) "exit=$code"
        }

    Invoke-SandboxGuest writes the report's first and last lines, turns an error in the script into a failed
    check, says "done" to the other side and shuts the sandbox down.

    It refuses to run anywhere but in a Windows Sandbox, and so does every function here that installs,
    removes or starts something: a guest script installs and removes programs, and outside a sandbox it
    would do that to the computer it is run on.

    Runs in the sandbox's own Windows PowerShell 5.1. tools/sandbox-guest.example.ps1 is a script to copy.
#>

Set-StrictMode -Version 2.0

# The folders tools/Sandbox.psm1 maps, and one of the guest's own for files it makes on the way.
$script:In = 'C:\sandbox\in'
$script:Out = 'C:\sandbox\out'
$script:Work = 'C:\sandbox\work'

# For this module's tests alone: where the report is written, and leave to write one outside a sandbox.
# Nothing that installs, removes, starts a program or shuts the computer down follows it.
$script:Outside = $false

function Test-SandboxGuest {
    <# Whether this is running inside a Windows Sandbox: its one account is WDAGUtilityAccount. #>
    [CmdletBinding()]
    param()
    return ($env:OS -eq 'Windows_NT' -and $env:USERNAME -eq 'WDAGUtilityAccount')
}

function Assert-InSandbox {
    param([string]$What)
    if (-not (Test-SandboxGuest)) {
        throw "$What runs only inside Windows Sandbox: here it would change this computer."
    }
}

function ConvertTo-OneLine {
    param([string]$Text)
    return (([string]$Text) -replace '\s*[\r\n]+\s*', ' ').Trim()
}

function Write-ReportLine {
    param([string]$Line)
    Add-Content -LiteralPath (Join-Path $script:Out 'report.txt') -Value $Line -Encoding UTF8
}

function Test-Elevated {
    if ($env:OS -ne 'Windows_NT') { return $false }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-SandboxFolder {
    <#
    .SYNOPSIS
        The sandbox's three folders: In (read-only, what the other side handed over), Out (the report, logs
        and pictures, which stay on the other side) and Work (the guest's own, for files it makes on the way).
    #>
    [CmdletBinding()]
    param()
    return [pscustomobject]@{ In = $script:In; Out = $script:Out; Work = $script:Work }
}

function Add-SandboxNote {
    <# A line of the report that is no check: a figure worth reading beside the checks. #>
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Text)
    Write-ReportLine ("note  " + (ConvertTo-OneLine $Text))
}

function Add-SandboxCheck {
    <#
    .SYNOPSIS
        One check of the report: PASS when the condition holds and FAIL when it does not, with its name and
        what was seen.

    .EXAMPLE
        Add-SandboxCheck 'the service is running' ((Get-SandboxServiceState 'My Service') -eq 'Running')
        Add-SandboxCheck 'installed' ($code -eq 0) "exit=$code"
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Name,
        [Parameter(Position = 1)]$Ok,
        [Parameter(Position = 2)][AllowEmptyString()][string]$Detail = ''
    )
    $mark = 'FAIL'
    if ([bool]$Ok) { $mark = 'PASS' }
    Write-ReportLine ("$mark  $(ConvertTo-OneLine $Name)  $(ConvertTo-OneLine $Detail)").TrimEnd()
}

function Invoke-SandboxGuest {
    <#
    .SYNOPSIS
        Runs a guest script's checks and ends the run: the report's first line, the script block, "done"
        for the other side, and the sandbox shut down.

    .DESCRIPTION
        An error that ends the script block is written as a failed check with its line, so a mistake in the
        script is read in the report instead of waited for until the time limit. A command that fails
        without ending the script is the script's own business: set $ErrorActionPreference to what it needs.

        -KeepOpen leaves the sandbox running, to look around in it while a guest script is being written.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][scriptblock]$Body,
        [switch]$KeepOpen
    )
    $inside = Test-SandboxGuest
    if (-not $inside -and -not $script:Outside) {
        throw 'A guest script runs only inside Windows Sandbox: here it would install and remove programs on this computer. Start it with Invoke-SandboxTest (tools/Sandbox.psm1).'
    }
    [void](New-Item -ItemType Directory -Force -Path $script:Out)
    if ($inside) { [void](New-Item -ItemType Directory -Force -Path $script:Work) }
    $done = Join-Path $script:Out 'done.txt'
    Remove-Item -LiteralPath (Join-Path $script:Out 'report.txt'), $done -Force -ErrorAction SilentlyContinue
    Add-SandboxNote "started $(Get-Date -Format o)  elevated=$(Test-Elevated)  windows=$([Environment]::OSVersion.Version)  powershell=$($PSVersionTable.PSVersion)"
    try {
        & $Body
    } catch {
        $at = ''
        if ($_.InvocationInfo -and $_.InvocationInfo.ScriptLineNumber) {
            $at = " at line $($_.InvocationInfo.ScriptLineNumber): $(ConvertTo-OneLine $_.InvocationInfo.Line)"
        }
        Write-ReportLine "FAIL  the guest script itself: $(ConvertTo-OneLine $_.Exception.Message)$at"
    } finally {
        Add-SandboxNote "done $(Get-Date -Format o)"
        Set-Content -LiteralPath $done -Value 'done' -Encoding Ascii
        if ($inside -and -not $KeepOpen) { Stop-Computer -Force }
    }
}

function Get-SandboxSetupCommand {
    <#
    .SYNOPSIS
        The program and the arguments that run an installer with no questions and a log.

    .DESCRIPTION
        Inno: an installer made by Inno Setup (/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /LOG).
        JPackage: one made by jpackage, an .exe or an .msi; both are Windows Installer's (/quiet /norestart
        /L*v), and the .exe hands its arguments on to it. -Argument adds the installer's own
        (/MACHINE=main, INSTALLDIR="...").
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateSet('Inno', 'JPackage')][string]$Kind,
        [Parameter(Mandatory)][string]$Log,
        [string[]]$Argument = @()
    )
    $msi = $Path -match '(?i)\.msi$'
    if ($msi -and $Kind -eq 'Inno') { throw "$Path is an .msi, which Inno Setup does not make." }
    $file = $Path
    $words = New-Object System.Collections.Generic.List[string]
    if ($Kind -eq 'Inno') {
        foreach ($word in @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$Log`"")) { $words.Add($word) }
    } else {
        if ($msi) {
            $file = 'msiexec.exe'
            $words.Add('/i')
            $words.Add("`"$Path`"")
        }
        foreach ($word in @('/quiet', '/norestart', '/L*v', "`"$Log`"")) { $words.Add($word) }
    }
    foreach ($word in $Argument) { $words.Add($word) }
    return [pscustomobject]@{ FilePath = $file; ArgumentList = ($words -join ' ') }
}

function Wait-SandboxProcess {
    # Waits for the process alone. Start-Process -Wait also waits for everything it started, which never
    # ends when an installer opens the program it installed.
    param([string]$FilePath, [string]$ArgumentList, [int]$TimeoutMinutes, [string]$What)
    $process = Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -PassThru
    # Without its handle taken now, Windows PowerShell 5.1 has no exit code to give once it has ended.
    [void]$process.Handle
    if (-not $process.WaitForExit($TimeoutMinutes * 60000)) {
        throw "$What had not ended after $TimeoutMinutes minutes."
    }
    return $process.ExitCode
}

function Install-SandboxSetup {
    <#
    .SYNOPSIS
        Runs an installer with no questions and returns its exit code. Its log is <Log>.log in the Out folder.

    .EXAMPLE
        $code = Install-SandboxSetup -Path $setup.FullName -Kind Inno -Log 'install-1'
        Add-SandboxCheck 'installed' ($code -eq 0) "exit=$code"
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateSet('Inno', 'JPackage')][string]$Kind,
        [string]$Log = 'install',
        [string[]]$Argument = @(),
        [int]$TimeoutMinutes = 20
    )
    Assert-InSandbox 'Install-SandboxSetup'
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "No installer at $Path." }
    $command = Get-SandboxSetupCommand -Path $Path -Kind $Kind -Log (Join-Path $script:Out "$Log.log") -Argument $Argument
    return Wait-SandboxProcess $command.FilePath $command.ArgumentList $TimeoutMinutes "The installer $(Split-Path -Leaf $Path)"
}

function Get-SandboxUninstallEntry {
    <#
    .SYNOPSIS
        The installed programs whose name in "Apps" matches, for every user and for this one: DisplayName,
        Version, Key, Hive, UninstallString and InstallLocation.

    .EXAMPLE
        Add-SandboxCheck 'listed once in Apps' (@(Get-SandboxUninstallEntry 'My Program').Count -eq 1)
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0)][string]$DisplayName)
    $roots = [ordered]@{
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'             = 'HKLM'
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall' = 'HKLM32'
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'             = 'HKCU'
    }
    foreach ($root in $roots.Keys) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $name = [string]$key.GetValue('DisplayName')
            if (-not $name -or $name -notlike $DisplayName) { continue }
            [pscustomobject]@{
                DisplayName     = $name
                Version         = [string]$key.GetValue('DisplayVersion')
                Key             = $key.PSChildName
                Hive            = $roots[$root]
                UninstallString = [string]$key.GetValue('UninstallString')
                InstallLocation = [string]$key.GetValue('InstallLocation')
            }
        }
    }
}

function Uninstall-SandboxSetup {
    <#
    .SYNOPSIS
        Removes the one installed program of that name with no questions, the way its installer says to, and
        returns the exit code. Its log is <Log>.log in the Out folder.

    .DESCRIPTION
        Knows a program installed by Windows Installer (jpackage's .exe and .msi) and one installed by Inno
        Setup, whose uninstaller copies itself to the temporary folder and returns at once: the copy is
        waited for.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][string]$DisplayName,
        [string]$Log = 'uninstall',
        [int]$TimeoutMinutes = 10
    )
    Assert-InSandbox 'Uninstall-SandboxSetup'
    $found = @(Get-SandboxUninstallEntry $DisplayName)
    if ($found.Count -ne 1) { throw "Expected one installed program named '$DisplayName', found $($found.Count)." }
    $entry = $found[0]
    $logFile = Join-Path $script:Out "$Log.log"
    if ($entry.UninstallString -match '(?i)msiexec') {
        return Wait-SandboxProcess 'msiexec.exe' "/x $($entry.Key) /quiet /norestart /L*v `"$logFile`"" $TimeoutMinutes "Removing $($entry.DisplayName)"
    }
    if ($entry.Key -notlike '*_is1') {
        throw "$($entry.DisplayName) was installed by neither Windows Installer nor Inno Setup. Remove it in the guest script: $($entry.UninstallString)"
    }
    $uninstaller = $entry.UninstallString.Trim().Trim('"')
    $code = Wait-SandboxProcess $uninstaller "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /LOG=`"$logFile`"" $TimeoutMinutes "Removing $($entry.DisplayName)"
    $copyGone = Wait-SandboxUntil -Seconds ($TimeoutMinutes * 60) {
        -not @(Get-Process | Where-Object { $_.Name -like '_iu*' -or $_.Name -like 'unins*' }).Count
    }
    if (-not $copyGone) { throw "Removing $($entry.DisplayName) had not ended after $TimeoutMinutes minutes." }
    Start-Sleep -Seconds 2
    return $code
}

function Get-SandboxShortcut {
    <#
    .SYNOPSIS
        The shortcuts that open a program, whatever they are called: Name, Path, Target and Place, which is
        StartMenu, Startup or Desktop. For every user and for this one.

    .DESCRIPTION
        A shortcut's name is the installer's language's, so a check looks for what it opens. -Target is the
        program's path, and may hold wildcards.

    .EXAMPLE
        $shortcuts = @(Get-SandboxShortcut "$env:LOCALAPPDATA\Programs\My Program\My Program.exe")
        Add-SandboxCheck 'one Start menu shortcut' (@($shortcuts | Where-Object Place -eq 'StartMenu').Count -eq 1)
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0)][string]$Target)
    $shell = New-Object -ComObject WScript.Shell
    $startup = @('CommonStartup', 'Startup' | ForEach-Object { [Environment]::GetFolderPath($_) } | Where-Object { $_ })
    $seen = @{}
    foreach ($place in @('CommonPrograms', 'Programs', 'CommonDesktopDirectory', 'DesktopDirectory')) {
        $folder = [Environment]::GetFolderPath($place)
        if (-not $folder -or -not (Test-Path -LiteralPath $folder)) { continue }
        $kind = 'StartMenu'
        if ($place -like '*Desktop*') { $kind = 'Desktop' }
        foreach ($link in @(Get-ChildItem -LiteralPath $folder -Filter '*.lnk' -Recurse -ErrorAction SilentlyContinue)) {
            if ($seen.ContainsKey($link.FullName)) { continue }
            $seen[$link.FullName] = $true
            $opens = [string]$shell.CreateShortcut($link.FullName).TargetPath
            if ($opens -notlike $Target) { continue }
            $where = $kind
            foreach ($start in $startup) {
                if ($link.FullName.StartsWith($start + '\', [StringComparison]::OrdinalIgnoreCase)) { $where = 'Startup' }
            }
            [pscustomobject]@{ Name = $link.BaseName; Path = $link.FullName; Target = $opens; Place = $where }
        }
    }
}

function Save-SandboxScreenshot {
    <#
    .SYNOPSIS
        Saves a picture of the sandbox's screen as <Name>.png in the Out folder.

    .DESCRIPTION
        A picture is evidence and never a check: with the sandbox's window minimized, or the other side's
        screen locked, there is no screen to copy. That is written as a note and the script goes on.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0)][string]$Name)
    try {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
        $bitmap = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
        $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
        try {
            $graphics.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
            $bitmap.Save((Join-Path $script:Out "$Name.png"), [System.Drawing.Imaging.ImageFormat]::Png)
        } finally {
            $graphics.Dispose()
            $bitmap.Dispose()
        }
    } catch {
        Add-SandboxNote "no picture of $Name`: $($_.Exception.Message)"
    }
}

function Start-SandboxAsStandardUser {
    <#
    .SYNOPSIS
        Runs command lines the way a person runs the program: from their own desktop, not elevated.

    .DESCRIPTION
        The guest is an administrator, and an administrator's process may write under Program Files - so a
        program started from the guest says nothing about what the person at the desk can do. The lines are
        written to a .cmd file and handed to runas with a standard user's rights.

        Returns at once. With -WaitSeconds it waits for the lines to end and returns whether they did; a
        program opened with "start" does not hold them up.

    .EXAMPLE
        Start-SandboxAsStandardUser -Name 'open' -Command "start `"`" `"$program`""
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string[]]$Command,
        [int]$WaitSeconds = 0
    )
    Assert-InSandbox 'Start-SandboxAsStandardUser'
    if ($Name -notmatch '^[A-Za-z0-9_-]+$') { throw "'$Name' must be letters, digits and dashes: it names a file." }
    [void](New-Item -ItemType Directory -Force -Path $script:Work)
    $file = Join-Path $script:Work "$Name.cmd"
    $ended = Join-Path $script:Work "$Name.ended"
    Remove-Item -LiteralPath $ended -Force -ErrorAction SilentlyContinue
    # In UTF-8, said to cmd on the second line: a program's folder may be named in Arabic.
    $lines = @('@echo off', 'chcp 65001 >nul') + $Command + @("echo ended> `"$ended`"")
    [System.IO.File]::WriteAllText($file, ($lines -join "`r`n") + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    & runas.exe /trustlevel:0x20000 $file | Out-Null
    if ($WaitSeconds -gt 0) {
        return (Wait-SandboxUntil -Seconds $WaitSeconds { Test-Path -LiteralPath $ended })
    }
}

function Wait-SandboxUntil {
    <#
    .SYNOPSIS
        Waits until a condition holds, looking again every second, and returns whether it came to hold.

    .EXAMPLE
        $opened = Wait-SandboxUntil -Seconds 90 { Get-Process 'My Program' -ErrorAction SilentlyContinue | Where-Object MainWindowHandle -ne 0 }
        Add-SandboxCheck 'the program opens its window' $opened
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][scriptblock]$Condition,
        [int]$Seconds = 60,
        [double]$EverySeconds = 1
    )
    $limit = (Get-Date).AddSeconds($Seconds)
    while ($true) {
        if ([bool](& $Condition)) { return $true }
        if ((Get-Date) -ge $limit) { return $false }
        Start-Sleep -Milliseconds ([int]($EverySeconds * 1000))
    }
}

function Test-SandboxPort {
    <# Whether anything accepts a connection at an address and port within two seconds. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Address,
        [Parameter(Mandatory, Position = 1)][int]$Port
    )
    $client = New-Object Net.Sockets.TcpClient
    try {
        return ($client.ConnectAsync($Address, $Port).Wait(2000) -and $client.Connected)
    } catch {
        return $false
    } finally {
        $client.Dispose()
    }
}

function Get-SandboxListener {
    <#
    .SYNOPSIS
        The addresses something listens on at a port: 127.0.0.1 for this computer alone, 0.0.0.0 or :: for
        the network. Nothing when the port is free.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0)][int]$Port)
    return @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue |
            ForEach-Object { $_.LocalAddress } | Sort-Object -Unique)
}

function Get-SandboxServiceState {
    <# A Windows service's state (Running, Stopped...), or 'absent' when there is none of that name. #>
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0)][string]$Name)
    $found = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if ($found) { return [string]$found.Status }
    return 'absent'
}

function Get-SandboxBlockRule {
    <#
    .SYNOPSIS
        Every enabled inbound firewall rule that blocks, as text: its name, program, port and profile.

    .DESCRIPTION
        Windows writes such a rule for a program by itself when the program starts listening and nobody
        answers its question, and a rule that blocks beats every rule that allows - the installer's own too.
        So an installer that opens a port is checked for having left none.
    #>
    [CmdletBinding()]
    param()
    foreach ($rule in @(Get-NetFirewallRule -Direction Inbound -Action Block -Enabled True -ErrorAction SilentlyContinue)) {
        $program = ($rule | Get-NetFirewallApplicationFilter).Program
        $port = ($rule | Get-NetFirewallPortFilter).LocalPort
        "[$($rule.DisplayName) | $program | port $port | $($rule.Profile)]"
    }
}

Export-ModuleMember -Function Test-SandboxGuest, Get-SandboxFolder, Add-SandboxNote, Add-SandboxCheck, Invoke-SandboxGuest,
    Get-SandboxSetupCommand, Install-SandboxSetup, Get-SandboxUninstallEntry, Uninstall-SandboxSetup, Get-SandboxShortcut,
    Save-SandboxScreenshot, Start-SandboxAsStandardUser, Wait-SandboxUntil, Test-SandboxPort, Get-SandboxListener,
    Get-SandboxServiceState, Get-SandboxBlockRule
