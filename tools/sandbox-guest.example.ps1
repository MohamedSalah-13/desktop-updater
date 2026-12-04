<#
.SYNOPSIS
    Runs inside Windows Sandbox: installs the program, checks it, opens it as a person would, removes it.

.DESCRIPTION
    Copy this file to the project as packaging\sandbox\guest.ps1 and fill in the values below. It is started
    by test-in-sandbox.ps1 through the sandbox, and refuses to run anywhere else: it installs and removes
    a program.

    The checks here are the ones every installer owes. Add this program's own: a service that must be
    running, a data folder an uninstall must leave, a setting an upgrade must keep. What a check found is a
    line of the report, so say what was seen in its third argument.
#>
# A command that fails is a check that fails, not the end of the script.
$ErrorActionPreference = 'Continue'
Import-Module (Join-Path $PSScriptRoot 'SandboxGuest.psm1') -Force

# --- this program ---------------------------------------------------------------------------------
$kind = 'Inno'                                                        # what made the installer: 'Inno' or 'JPackage'
$installer = '*-setup.exe'                                            # the installer's file name
$displayName = 'My Program'                                           # its name in "Apps"
$program = "$env:LOCALAPPDATA\Programs\My Program\My Program.exe"     # what its shortcut opens
$processName = 'My Program'                                           # the program's process, without .exe
# --------------------------------------------------------------------------------------------------

Invoke-SandboxGuest {
    $in = (Get-SandboxFolder).In
    $setup = Get-ChildItem -LiteralPath $in -Filter $installer | Select-Object -First 1
    if (-not $setup) { throw "No installer named $installer was handed over." }

    # An older installer handed over in "old" is installed first, and this build's over it.
    $old = Get-ChildItem -LiteralPath (Join-Path $in 'old') -Filter $installer -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($old) {
        $code = Install-SandboxSetup -Path $old.FullName -Kind $kind -Log 'install-old'
        Add-SandboxCheck 'old: installed' ($code -eq 0) "exit=$code"
        Add-SandboxNote "old: version $((Get-SandboxUninstallEntry $displayName | Select-Object -First 1).Version)"
    }

    $code = Install-SandboxSetup -Path $setup.FullName -Kind $kind -Log 'install'
    Add-SandboxCheck 'installed' ($code -eq 0) "exit=$code"
    Add-SandboxCheck 'the program is in its folder' (Test-Path -LiteralPath $program) $program
    # Once, after an upgrade too: an installer that does not know the older install adds a second one.
    $entries = @(Get-SandboxUninstallEntry $displayName)
    Add-SandboxCheck 'listed once in Apps' ($entries.Count -eq 1) (($entries | ForEach-Object { "$($_.DisplayName) $($_.Version)" }) -join ', ')
    $menu = @(Get-SandboxShortcut $program | Where-Object { $_.Place -eq 'StartMenu' })
    Add-SandboxCheck 'one Start menu shortcut opens it' ($menu.Count -eq 1) (($menu | ForEach-Object { $_.Name }) -join ', ')

    # Opened as a person opens it, who is no administrator.
    Start-SandboxAsStandardUser -Name 'open' -Command "start `"`" `"$program`""
    $opened = Wait-SandboxUntil -Seconds 120 {
        Get-Process -Name $processName -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 }
    }
    Add-SandboxCheck 'the program opens its window' $opened
    Start-Sleep -Seconds 5
    Save-SandboxScreenshot 'program'
    Get-Process -Name $processName -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep -Seconds 3

    $code = Uninstall-SandboxSetup $displayName
    Add-SandboxCheck 'removed' ($code -eq 0) "exit=$code"
    Add-SandboxCheck 'removed: the program is gone' (-not (Test-Path -LiteralPath $program))
    Add-SandboxCheck 'removed: no entry left in Apps' (@(Get-SandboxUninstallEntry $displayName).Count -eq 0)
    $left = @(Get-SandboxShortcut $program)
    Add-SandboxCheck 'removed: no shortcut left' ($left.Count -eq 0) (($left | ForEach-Object { $_.Path }) -join ', ')
}
