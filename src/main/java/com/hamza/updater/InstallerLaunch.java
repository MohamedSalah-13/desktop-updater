package com.hamza.updater;

import java.io.IOException;
import java.io.InterruptedIOException;
import java.io.OutputStream;
import java.nio.channels.FileChannel;
import java.nio.channels.OverlappingFileLockException;
import java.nio.charset.StandardCharsets;
import java.nio.file.FileSystemException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.Optional;
import java.util.UUID;
import java.util.concurrent.TimeUnit;
import java.util.function.Supplier;
import java.util.stream.Collectors;

/**
 * Runs a downloaded installer over the running program.
 *
 * <p>The installer cannot replace files the program still holds, and the program cannot wait for an
 * installer that is replacing it. So a small PowerShell script is left in charge: it waits for the program
 * to close, runs the installer, and opens the program again. The program's part is to start the script and
 * close.
 *
 * <p><b>Two processes are waited for.</b> A {@code jpackage} launcher runs as two processes of one name -
 * the launcher, and a child of it that runs Java - and the launcher holds the program's {@code .exe} open
 * until the child ends. Both are named to the script.
 *
 * <p>A zip of the program's folder ({@link InstallerKind#ZIP}) is unpacked beside the folder first, while the
 * program runs; the script then swaps the two folders and opens the program, and swaps them back when the new
 * one does not start.
 *
 * <p><b>One update at a time.</b> A program that asks about unsaved work may stay open after its script was
 * started, and the person start the update again: two scripts then wait for one program. Each is given an id,
 * the last one given out is kept beside the script, and a script that finds another one there leaves the
 * update to that. The folders a zip is swapped with are changed under a lock, by the scripts and by the
 * program that unpacks the next one: a script goes on after the new program has opened, until it knows that
 * it works, and the next update must not begin before that.
 *
 * <p>The script is written as UTF-8 with a byte-order mark: Windows PowerShell 5.1 reads a script without
 * one in the system's code page, and a folder with an Arabic name would not survive that.
 */
public final class InstallerLaunch {

    /** How long the script waits for the program to close before it gives the update up. */
    static final int CLOSE_TIMEOUT_SECONDS = 120;

    /**
     * How long a program opened from a new folder has to end with an error before the old folder is put
     * back. One still running then, or one that ended without an error, works.
     */
    static final int START_SECONDS = 30;

    /**
     * How long an update waits for an earlier one that is being finished: one that was installed may be
     * watched for {@value #START_SECONDS} seconds, and its old folder removed then.
     */
    static final int EARLIER_SECONDS = 60;

    @FunctionalInterface
    public interface Starter {
        void start(List<String> command) throws IOException;
    }

    /**
     * How long, in seconds, the script waits for the program to close, watches a new one that was opened, and
     * how long script and program wait for an earlier update that is being finished.
     */
    record Times(int close, int start, int earlier) {
        static final Times USUAL = new Times(CLOSE_TIMEOUT_SECONDS, START_SECONDS, EARLIER_SECONDS);
    }

    private final Starter starter;
    private final Supplier<List<Long>> processes;
    private final Times times;

    public InstallerLaunch() {
        this(command -> new ProcessBuilder(command)
                .redirectOutput(ProcessBuilder.Redirect.DISCARD)
                .redirectError(ProcessBuilder.Redirect.DISCARD)
                .start());
    }

    public InstallerLaunch(Starter starter) {
        this(starter, InstallerLaunch::processesToWaitFor, Times.USUAL);
    }

    InstallerLaunch(Starter starter, Supplier<List<Long>> processes, Times times) {
        this.starter = starter;
        this.processes = processes;
        this.times = times;
    }

    public static boolean isSupported() {
        return Os.current() == Os.WINDOWS;
    }

    /**
     * Starts the script that installs {@code installer} once this program has closed. The caller closes the
     * program right after; if it is still running after {@value #CLOSE_TIMEOUT_SECONDS} seconds the script
     * gives up and nothing is installed.
     *
     * @param relaunch the program to open again after the installation; empty to open nothing. For a
     *                 {@link InstallerKind#ZIP} it is required, and its folder is the one replaced.
     * @param folder   where the script and its log are written
     * @throws IOException for a zip, also when it is not the program's folder or cannot be unpacked beside
     *                     it; the program has not been touched then
     */
    public void start(Path installer, InstallerKind kind, Optional<Path> relaunch, Path folder) throws IOException {
        if (!isSupported()) {
            throw new IOException("Installing an update is done on Windows only");
        }
        if (!Files.isRegularFile(installer)) {
            throw new IOException("The installer is not there: " + installer);
        }
        Files.createDirectories(folder);
        Handover files = Handover.of(folder, relaunch);
        if (!kind.replacesFolder()) {
            String id = UUID.randomUUID().toString();
            write(files.script(), script(processes.get(), installer.toAbsolutePath(), kind,
                    relaunch.map(Path::toAbsolutePath), files, times));
            starter.start(command(files.script(), id));
            // Only now, so that a script that did not start leaves the earlier one to go on. This one looks for
            // its id once the program has closed, which is after this returns.
            ask(files, id);
            return;
        }
        Path program = relaunch.orElseThrow(() -> new IOException(
                "A zip replaces the folder of the program to open again, and this copy names none"))
                .toAbsolutePath().normalize();
        try (FileChannel lock = lock(files)) {
            // Before the zip is unpacked again over the folder an earlier script waits with: that one leaves it.
            Optional<String> earlier = noted(files);
            String id = UUID.randomUUID().toString();
            ask(files, id);
            ZipFolder.Swap swap = ZipFolder.unpack(installer, program);
            try {
                write(files.script(), folderScript(processes.get(), swap, program, files, times));
                starter.start(command(files.script(), id));
            } catch (IOException | RuntimeException failure) {
                // The folder is unpacked whole, and the same folders are swapped: the script that waited with the
                // one before puts this one in place.
                try {
                    if (earlier.isPresent()) {
                        ask(files, earlier.get());
                    } else {
                        Files.deleteIfExists(files.asked());
                    }
                } catch (IOException notGivenBack) {
                    failure.addSuppressed(notGivenBack);
                }
                throw failure;
            }
        }
    }

    /** The id of the script started last, if one was. */
    private static Optional<String> noted(Handover files) {
        try {
            return Files.exists(files.asked()) ? Optional.of(Files.readString(files.asked()).strip()) : Optional.empty();
        } catch (IOException unread) {
            return Optional.empty();
        }
    }

    /**
     * The files of one program's update in the updates folder. Copies of a program in two folders - one that
     * was installed and one that was unzipped, say - share that folder, and each updates its own.
     *
     * @param asked the id of the script started last; only that one goes on
     * @param lock  open for whoever changes the program's folder or the ones beside it, and closed by Windows
     *              when they end
     */
    record Handover(Path script, Path log, Path asked, Path lock) {
        static Handover of(Path folder, Optional<Path> relaunch) {
            Path at = folder.toAbsolutePath();
            String program = relaunch.map(path -> path.toAbsolutePath().normalize().toString().toLowerCase(Locale.ROOT))
                    .orElse("");
            String own = program.isEmpty() ? "" : "-" + Integer.toHexString(program.hashCode());
            return new Handover(at.resolve("apply-update" + own + ".ps1"), at.resolve("update.log"),
                    at.resolve("update" + own + ".asked"), at.resolve("update" + own + ".lock"));
        }
    }

    /** Takes the update from any script that still waits for this program. */
    private static void ask(Handover files, String id) throws IOException {
        patiently(5, "The update could not be noted: another program holds " + files.asked(), () -> {
            Files.writeString(files.asked(), id);
            return id;
        });
    }

    /** Waits for a script that still works on the folders, such as one that watches the program it has just updated. */
    private FileChannel lock(Handover files) throws IOException {
        return patiently(times.earlier(), "An earlier update is still being finished. Try again in a minute.", () -> {
            FileChannel channel = FileChannel.open(files.lock(), StandardOpenOption.CREATE, StandardOpenOption.WRITE);
            boolean taken = false;
            try {
                taken = channel.tryLock() != null;
            } catch (OverlappingFileLockException here) {
                // Held by another thread of this program.
            } finally {
                if (!taken) {
                    channel.close();
                }
            }
            return taken ? channel : null;
        });
    }

    /** Something tried until no other process holds the file; null to try again. */
    private interface Attempt<T> {
        T run() throws IOException;
    }

    private static <T> T patiently(int seconds, String busy, Attempt<T> attempt) throws IOException {
        long until = System.nanoTime() + TimeUnit.SECONDS.toNanos(seconds);
        while (true) {
            try {
                T done = attempt.run();
                if (done != null) {
                    return done;
                }
            } catch (FileSystemException failure) {
                // What Windows says of a file another process holds without sharing it. Other failures have a
                // class of their own.
                if (failure.getClass() != FileSystemException.class) {
                    throw failure;
                }
            }
            if (System.nanoTime() > until) {
                throw new IOException(busy);
            }
            try {
                Thread.sleep(200);
            } catch (InterruptedException stopped) {
                Thread.currentThread().interrupt();
                throw new InterruptedIOException("The installation was cancelled");
            }
        }
    }

    /** With a byte-order mark, or Windows PowerShell reads it in the system's code page. */
    static void write(Path script, String text) throws IOException {
        try (OutputStream out = Files.newOutputStream(script)) {
            out.write(new byte[] {(byte) 0xEF, (byte) 0xBB, (byte) 0xBF});
            out.write(text.getBytes(StandardCharsets.UTF_8));
        }
    }

    /**
     * @param id told to the script from outside and not written in it: the script of a later update takes the
     *           file's place, perhaps before PowerShell has read this one
     */
    static List<String> command(Path script, String id) {
        String root = System.getenv("SystemRoot");
        String powershell = root == null || root.isBlank()
                ? "powershell.exe"
                : Path.of(root, "System32", "WindowsPowerShell", "v1.0", "powershell.exe").toString();
        return List.of(powershell, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
                "-WindowStyle", "Hidden", "-File", script.toAbsolutePath().toString(), id);
    }

    /** This process, and the {@code jpackage} launcher above it when there is one. */
    static List<Long> processesToWaitFor() {
        ProcessHandle self = ProcessHandle.current();
        List<Long> processes = new ArrayList<>();
        processes.add(self.pid());
        String launcher = System.getProperty("jpackage.app-path");
        Optional<ProcessHandle> parent = self.parent();
        if (launcher != null && !launcher.isBlank() && parent.isPresent()) {
            Optional<String> parentCommand = parent.get().info().command();
            if (parentCommand.isPresent() && samePath(parentCommand.get(), launcher)) {
                processes.add(parent.get().pid());
            }
        }
        return processes;
    }

    /**
     * The other programs running out of this program's installed folder, by name - a second launcher of the
     * same installation (a server beside its client), or another window of this one. The installer cannot
     * replace files they hold, so the person closes them before an update is installed. Empty for a copy
     * no {@code jpackage} launcher started.
     */
    static List<String> runningAlongside() {
        String launcher = System.getProperty("jpackage.app-path");
        if (launcher == null || launcher.isBlank()) {
            return List.of();
        }
        Path folder;
        try {
            folder = Path.of(launcher).toAbsolutePath().normalize().getParent();
        } catch (RuntimeException unreadable) {
            return List.of();
        }
        if (folder == null) {
            return List.of();
        }
        List<Long> own = processesToWaitFor();
        return ProcessHandle.allProcesses()
                .filter(process -> !own.contains(process.pid()))
                .map(process -> process.info().command().orElse(""))
                .filter(command -> inside(folder, command))
                .map(InstallerLaunch::programName)
                .distinct()
                .sorted()
                .toList();
    }

    /** Whether an executable lives in a folder or below it; Windows paths, so upper and lower case alike. */
    static boolean inside(Path folder, String command) {
        if (command == null || command.isBlank()) {
            return false;
        }
        try {
            String base = folder.toAbsolutePath().normalize().toString().toLowerCase(Locale.ROOT);
            String path = Path.of(command).toAbsolutePath().normalize().toString().toLowerCase(Locale.ROOT);
            return path.startsWith(base + java.io.File.separator);
        } catch (RuntimeException unreadable) {
            return false;
        }
    }

    /** {@code C:\...\File Transfer Server.exe} as a person knows it: {@code File Transfer Server}. */
    static String programName(String command) {
        String name = command.substring(Math.max(command.lastIndexOf('/'), command.lastIndexOf('\\')) + 1);
        return name.toLowerCase(Locale.ROOT).endsWith(".exe") ? name.substring(0, name.length() - 4) : name;
    }

    private static boolean samePath(String one, String other) {
        try {
            return Path.of(one).toAbsolutePath().normalize().toString()
                    .equalsIgnoreCase(Path.of(other).toAbsolutePath().normalize().toString());
        } catch (RuntimeException unreadable) {
            return false;
        }
    }

    static String script(List<Long> waitFor, Path installer, InstallerKind kind, Optional<Path> relaunch,
                         Handover files, Times times) {
        boolean msi = installer.getFileName().toString().toLowerCase(Locale.ROOT).endsWith(".msi");
        List<String> arguments = new ArrayList<>();
        if (msi) {
            arguments.add("/i");
            arguments.add(installer.toString());
        }
        arguments.addAll(kind.arguments());
        String commandLine = arguments.stream().map(InstallerLaunch::argument).collect(Collectors.joining(" "));
        List<String> lines = waiting("Installs a downloaded update once the program has closed.", waitFor,
                relaunch.map(Path::toString).orElse(""), files, times);
        lines.add("Exit-UnlessLast");
        lines.addAll(unlessRunning());
        lines.addAll(List.of(
                "$installer = " + literal(msi ? "msiexec.exe" : installer.toString()),
                "$arguments = " + literal(commandLine),
                "Write-Log \"Starting $installer $arguments\"",
                "try {",
                "    if ($arguments) {",
                "        $process = Start-Process -FilePath $installer -ArgumentList $arguments -Wait -PassThru",
                "    } else {",
                "        $process = Start-Process -FilePath $installer -Wait -PassThru",
                "    }",
                "    Write-Log \"The installer ended with exit code $($process.ExitCode).\"",
                "} catch {",
                "    Write-Log \"The installer did not start: $($_.Exception.Message)\"",
                "}",
                "if ($program -and (Test-Path -LiteralPath $program)) {",
                "    Start-Process -FilePath $program -WorkingDirectory (Split-Path -Parent $program)",
                "}",
                ""));
        return String.join("\r\n", lines);
    }

    /**
     * Puts the unpacked folder in the program's place: the program's folder is renamed aside, the new one
     * renamed to its name, and the program opened. Renamed, not copied, so the folder is never half one
     * version and half the other, and when the second rename fails the first is undone. A program that ends
     * with an error within {@value #START_SECONDS} seconds gets its old folder back.
     */
    static String folderScript(List<Long> waitFor, ZipFolder.Swap swap, Path program, Handover files, Times times) {
        List<String> lines = waiting("Puts a downloaded copy of the program's folder in place once the program has closed.",
                waitFor, program.toString(), files, times);
        lines.addAll(List.of(
                "function Start-Program {",
                "    try {",
                "        # In its own folder, as when the person opens it.",
                "        $process = Start-Process -FilePath $program -WorkingDirectory (Split-Path -Parent $program) -PassThru -ErrorAction Stop",
                "        # Read now, or Windows PowerShell cannot tell the exit code later.",
                "        $null = $process.Handle",
                "        return $process",
                "    } catch {",
                "        Write-Log \"The program did not start: $($_.Exception.Message)\"",
                "        return $null",
                "    }",
                "}",
                "Exit-UnlessLast",
                "if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {",
                "    Write-Log 'PowerShell runs in Constrained Language Mode here, where a folder cannot be put in place; the update was not installed.'",
                "    if (-not (Test-Running)) { $null = Start-Program }",
                "    exit 1",
                "}",
                "# An earlier script may still be working on these folders, or the program be unpacking a later update.",
                "# Held until this script ends.",
                "$lock = $null",
                "$until = (Get-Date).AddSeconds(" + times.earlier() + ")",
                "while (-not $lock) {",
                "    try {",
                "        $lock = [System.IO.File]::Open(" + literal(files.lock().toString()) + ", 'OpenOrCreate', 'ReadWrite', 'None')",
                "    } catch {",
                "        if ((Get-Date) -gt $until) {",
                "            Write-Log \"An earlier update is still being finished; this one was not installed: $($_.Exception.Message)\"",
                "            if (-not (Test-Running)) { $null = Start-Program }",
                "            exit 1",
                "        }",
                "        Start-Sleep -Milliseconds 500",
                "    }",
                "}",
                "# Once more: a program that did not close may have been unpacking the next update until now.",
                "Exit-UnlessLast"));
        lines.addAll(unlessRunning("Remove-Item -LiteralPath " + literal(swap.staged().toString())
                + " -Recurse -Force -ErrorAction SilentlyContinue"));
        lines.addAll(List.of(
                "$target = " + literal(swap.target().toString()),
                "$staged = " + literal(swap.staged().toString()),
                "$previous = " + literal(swap.previous().toString()),
                "$failed = $target + '.failed'",
                "# A rename and nothing else: Move-Item copies and deletes when a rename fails, which would leave the",
                "# program's folder half here and half there. Right after the program ends, Windows or an antivirus may",
                "# hold one of its files for a moment, so a refused rename is tried again.",
                "function Move-Folder([string]$from, [string]$to) {",
                "    $reason = ''",
                "    for ($try = 0; $try -lt 20; $try++) {",
                "        try {",
                "            [System.IO.Directory]::Move($from, $to)",
                "            return $true",
                "        } catch {",
                "            $reason = $_.Exception.Message",
                "            Start-Sleep -Milliseconds 500",
                "        }",
                "    }",
                "    Write-Log \"Could not move $from to ${to}: $reason\"",
                "    return $false",
                "}",
                "function Remove-Folder([string]$folder) {",
                "    if (Test-Path -LiteralPath $folder) {",
                "        try { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction Stop }",
                "        catch { Write-Log \"Could not remove ${folder}: $($_.Exception.Message)\" }",
                "    }",
                "}",
                "function Test-Started($process) {",
                "    if (-not $process) { return $false }",
                "    if (-not $process.WaitForExit(" + times.start() * 1000 + ")) { return $true }",
                "    Write-Log \"The program ended with exit code $($process.ExitCode).\"",
                "    return $process.ExitCode -eq 0",
                "}",
                "Write-Log \"Replacing $target with $staged\"",
                "Remove-Folder $previous",
                "$swapped = $false",
                "if (-not (Test-Path -LiteralPath $previous) -and (Move-Folder $target $previous)) {",
                "    if (Move-Folder $staged $target) {",
                "        $swapped = $true",
                "    } elseif (-not (Move-Folder $previous $target)) {",
                "        Write-Log \"The program's folder is left at $previous; rename it back to $target.\"",
                "        exit 1",
                "    }",
                "}",
                "if (-not $swapped) {",
                "    Remove-Folder $staged",
                "    Write-Log 'The update was not installed; the program opens as it was.'",
                "    $null = Start-Program",
                "    exit 1",
                "}",
                "Write-Log \"Replaced $target.\"",
                "if (Test-Started (Start-Program)) {",
                "    Remove-Folder $previous",
                "    Write-Log 'The update is installed.'",
                "    exit 0",
                "}",
                "Write-Log 'The new version did not start; the previous one is put back.'",
                "Remove-Folder $failed",
                "if ((Move-Folder $target $failed) -and (Move-Folder $previous $target)) {",
                "    Remove-Folder $failed",
                "    $null = Start-Program",
                "} else {",
                "    Write-Log \"Put it back by hand: the previous version is at $previous, the new one at $target.\"",
                "}",
                "exit 1",
                ""));
        return String.join("\r\n", lines);
    }

    /**
     * The script's first lines: its log, and the wait for the program to close.
     *
     * @param program the program to open again, or {@code ""}
     */
    private static List<String> waiting(String purpose, List<Long> waitFor, String program, Handover files,
                                        Times times) {
        String pids = waitFor.stream().map(String::valueOf).collect(Collectors.joining(", "));
        return new ArrayList<>(List.of(
                "# Written by desktop-updater. " + purpose,
                "$id = $args[0]",
                "$log = " + literal(files.log().toString()),
                "$asked = " + literal(files.asked().toString()),
                "$program = " + literal(program),
                "function Write-Log([string]$message) {",
                "    try {",
                "        Add-Content -LiteralPath $log -Encoding UTF8 -Value ('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $message)",
                "    } catch { }",
                "}",
                "# Started by the program, the script works in the program's working folder: its own folder when it",
                "# was opened from there or from a shortcut. Windows renames or removes no folder a running process",
                "# works in, so the script moves to the folder of its log before anything else.",
                "try {",
                "    $here = Split-Path -Parent $log",
                "    Set-Location -LiteralPath $here",
                "    [System.IO.Directory]::SetCurrentDirectory($here)",
                "} catch { }",
                "$waitFor = @(" + pids + ")",
                "foreach ($process in $waitFor) {",
                "    try { Wait-Process -Id $process -Timeout " + times.close() + " -ErrorAction Stop } catch { }",
                "}",
                "function Test-Running {",
                "    return [bool](Get-Process -Id $waitFor -ErrorAction SilentlyContinue)",
                "}",
                "function Exit-UnlessLast {",
                "    # Read again while another program holds it: going on unread could install twice.",
                "    $last = $null",
                "    for ($try = 0; $try -lt 20 -and (Test-Path -LiteralPath $asked); $try++) {",
                "        try { $last = Get-Content -LiteralPath $asked -TotalCount 1 -ErrorAction Stop; break }",
                "        catch { Start-Sleep -Milliseconds 250 }",
                "    }",
                "    if ($try -eq 20) {",
                "        Write-Log \"$asked could not be read, so this script cannot tell whether the update was asked for again; it was not installed.\"",
                "        if ($program -and -not (Test-Running)) {",
                "            try { Start-Process -FilePath $program -WorkingDirectory (Split-Path -Parent $program) -ErrorAction Stop }",
                "            catch { Write-Log \"The program did not start: $($_.Exception.Message)\" }",
                "        }",
                "        exit 1",
                "    }",
                "    if ($last -and $last -ne $id) {",
                "        Write-Log 'The update was asked for again since; this script leaves it to the one started then.'",
                "        exit 0",
                "    }",
                "}"));
    }

    /** Gives the update up when the program did not close. */
    private static List<String> unlessRunning(String... cleaningUp) {
        List<String> lines = new ArrayList<>(List.of(
                "if (Test-Running) {",
                "    Write-Log \"The program (process $($waitFor -join ', ')) is still running; the update was not installed.\""));
        for (String line : cleaningUp) {
            lines.add("    " + line);
        }
        lines.addAll(List.of(
                "    exit 1",
                "}"));
        return lines;
    }

    /** A Windows command-line argument: quoted when it holds a blank. */
    private static String argument(String value) {
        return value.isEmpty() || value.chars().anyMatch(Character::isWhitespace) ? '"' + value + '"' : value;
    }

    /** A PowerShell single-quoted string; PowerShell reads the curly quotes as quotes too. */
    static String literal(String value) {
        StringBuilder literal = new StringBuilder("'");
        for (char c : value.toCharArray()) {
            if (c == '\'' || c == '‘' || c == '’' || c == '‚' || c == '‛') {
                literal.append(c);
            }
            literal.append(c);
        }
        return literal.append('\'').toString();
    }
}
