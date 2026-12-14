package com.hamza.updater;

import com.hamza.updater.InstallerLaunch.Times;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.condition.EnabledOnOs;
import org.junit.jupiter.api.condition.OS;
import org.junit.jupiter.api.io.TempDir;

import java.io.IOException;
import java.nio.channels.FileChannel;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.nio.file.StandardOpenOption;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.concurrent.TimeUnit;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * A program that asks about unsaved work may stay after its update was started, and the person starts the
 * update again: two scripts then wait for one program. Run for real by Windows PowerShell; the installer and
 * the programs are batch files that note that they ran.
 */
@EnabledOnOs(OS.WINDOWS)
class UpdateAskedForTwiceTest {

    @TempDir
    Path dir;

    private Path folder;
    private Path program;
    private Path updates;
    /** The program the scripts wait for. */
    private Process running;
    private final List<Process> scripts = new ArrayList<>();

    @BeforeEach
    void aProgramRuns() throws IOException {
        folder = Files.createDirectories(dir.resolve("My App"));
        program = folder.resolve("App.cmd");
        Files.writeString(program, FolderSwapTest.program("old", 0));
        Files.writeString(Files.createDirectories(folder.resolve("app")).resolve("held.txt"), "old");
        updates = dir.resolve("updates");
        running = aProgram();
    }

    /** It runs until its input ends. */
    private static Process aProgram() throws IOException {
        return new ProcessBuilder("cmd", "/c", "set /p done=").redirectOutput(ProcessBuilder.Redirect.DISCARD).start();
    }

    private void closeTheProgram() throws Exception {
        running.getOutputStream().close();
        assertTrue(running.waitFor(10, TimeUnit.SECONDS));
    }

    @AfterEach
    void nothingIsLeftRunning() throws Exception {
        running.destroyForcibly();
        for (Process script : scripts) {
            script.destroyForcibly().waitFor(10, TimeUnit.SECONDS);
        }
        TestFolders.remove(dir);
    }

    private InstallerLaunch launch(int close, int start, int earlier) {
        return new InstallerLaunch(starter(false), () -> List.of(running.pid()), new Times(close, start, earlier));
    }

    /**
     * Each script run from a copy of its own, for tests about what the first does: a PowerShell that starts
     * slowly would otherwise read the script written for the second.
     */
    private InstallerLaunch launchOnItsOwn(int close, int start, int earlier) {
        return new InstallerLaunch(starter(true), () -> List.of(running.pid()), new Times(close, start, earlier));
    }

    private InstallerLaunch.Starter starter(boolean ownCopy) {
        return command -> {
            List<String> run = new ArrayList<>(command);
            if (ownCopy) {
                int at = run.size() - 2;
                Path copy = Path.of(run.get(at) + "." + scripts.size() + ".ps1");
                Files.copy(Path.of(run.get(at)), copy, StandardCopyOption.REPLACE_EXISTING);
                run.set(at, copy.toString());
            }
            scripts.add(new ProcessBuilder(run).redirectOutput(ProcessBuilder.Redirect.DISCARD)
                    .redirectError(ProcessBuilder.Redirect.DISCARD).start());
        };
    }

    private InstallerLaunch.Handover files() {
        return InstallerLaunch.Handover.of(updates, Optional.of(program));
    }

    /** Waits for every script to end; what they logged. */
    private String log() throws Exception {
        for (Process script : scripts) {
            assertTrue(script.waitFor(60, TimeUnit.SECONDS), "a script goes on");
        }
        return Files.readString(updates.resolve("update.log"));
    }

    private List<String> lines(String file) throws Exception {
        Path path = dir.resolve(file);
        return Files.exists(path) ? Files.readAllLines(path).stream().map(String::strip).toList() : List.of();
    }

    /** What ran, in order and no more than that: there is time for one more to run before it is looked at. */
    private void ran(String file, List<String> expected, String log) throws Exception {
        for (int i = 0; i < 300 && lines(file).size() < expected.size(); i++) {
            Thread.sleep(100);
        }
        Thread.sleep(1500);
        assertEquals(expected, lines(file), log);
    }

    private void await(String file, String line) throws Exception {
        for (int i = 0; i < 200 && !lines(file).contains(line); i++) {
            Thread.sleep(100);
        }
        assertTrue(lines(file).contains(line), line + " in " + file + ": " + lines(file));
    }

    private Path setup() throws IOException {
        return Files.writeString(dir.resolve("setup.cmd"),
                "@echo installing>>\"%~dp0installed.txt\"\r\n@ping -n 3 127.0.0.1 >nul\r\n");
    }

    /** @param seconds how long the new program stays open */
    private Path zip(String word, int seconds) throws IOException {
        return zip("My App", word, seconds);
    }

    private Path zip(String folder, String word, int seconds) throws IOException {
        Map<String, String> entries = new LinkedHashMap<>();
        entries.put(folder + "\\App.cmd", "@echo " + word + ">>\"%~dp0..\\opened.txt\"\r\n"
                + (seconds > 0 ? "@ping -n " + (seconds + 1) + " 127.0.0.1 >nul\r\n" : ""));
        entries.put(folder + "\\app\\held.txt", word);
        return ZipFolderTest.zip(dir.resolve(word + ".zip"), entries);
    }

    private void installed(String word, String log) throws IOException {
        assertEquals(word, Files.readString(folder.resolve("app").resolve("held.txt")), log);
        for (String beside : List.of(".update", ".previous", ".failed")) {
            assertFalse(Files.exists(dir.resolve("My App" + beside)), beside + " is left: " + log);
        }
    }

    @Test
    void anInstallerRunsOnceForAProgramThatWasAskedToCloseTwice() throws Exception {
        InstallerLaunch launch = launch(60, 5, 20);
        Path setup = setup();
        launch.start(setup, InstallerKind.WIZARD, Optional.of(program), updates);
        launch.start(setup, InstallerKind.WIZARD, Optional.of(program), updates);

        closeTheProgram();

        String log = log();
        ran("installed.txt", List.of("installing"), log);
        ran("opened.txt", List.of("old"), log);
    }

    @Test
    void aFolderIsReplacedOnceForAProgramThatWasAskedToCloseTwice() throws Exception {
        InstallerLaunch launch = launch(60, 5, 20);
        Path zip = zip("new", 2);
        launch.start(zip, InstallerKind.ZIP, Optional.of(program), updates);
        // The first script has begun to wait, as it has when a person comes back to the update.
        Thread.sleep(3000);
        launch.start(zip, InstallerKind.ZIP, Optional.of(program), updates);

        closeTheProgram();

        String log = log();
        ran("opened.txt", List.of("new"), log);
        installed("new", log);
    }

    /** It would open the program as it was, over the one that is being replaced. */
    @Test
    void aScriptWhoseUpdateWasAskedForAgainDoesNotWaitForTheOther() throws Exception {
        Path zip = zip("new", 0);
        launchOnItsOwn(60, 5, 1).start(zip, InstallerKind.ZIP, Optional.of(program), updates);
        Thread.sleep(3000);
        launch(60, 5, 60).start(zip, InstallerKind.ZIP, Optional.of(program), updates);
        try (FileChannel work = FileChannel.open(files().lock(), StandardOpenOption.CREATE,
                StandardOpenOption.WRITE)) {
            closeTheProgram();

            assertTrue(scripts.get(0).waitFor(20, TimeUnit.SECONDS), "the first leaves it to the second");
            ran("opened.txt", List.of(), "the second has not begun");
        }

        String log = log();
        ran("opened.txt", List.of("new"), log);
        installed("new", log);
    }

    @Test
    void theUpdateAskedForLastIsTheOneInstalled() throws Exception {
        InstallerLaunch launch = launch(60, 5, 20);
        launch.start(zip("new", 0), InstallerKind.ZIP, Optional.of(program), updates);
        launch.start(zip("newer", 0), InstallerKind.ZIP, Optional.of(program), updates);

        closeTheProgram();

        String log = log();
        ran("opened.txt", List.of("newer"), log);
        installed("newer", log);
    }

    @Test
    void aScriptThatGivesUpLeavesWhatALaterOneIsToInstall() throws Exception {
        Path zip = zip("new", 0);
        launchOnItsOwn(6, 5, 20).start(zip, InstallerKind.ZIP, Optional.of(program), updates);
        Thread.sleep(3000);
        launch(60, 5, 20).start(zip, InstallerKind.ZIP, Optional.of(program), updates);
        assertTrue(scripts.get(0).waitFor(30, TimeUnit.SECONDS), "the first gives up");

        assertEquals("new", Files.readString(dir.resolve("My App.update").resolve("app").resolve("held.txt")));
        closeTheProgram();

        String log = log();
        ran("opened.txt", List.of("new"), log);
        installed("new", log);
    }

    /** It gives up and is about to remove what it was to install, while the program unpacks that once more. */
    @Test
    void aScriptThatGivesUpLooksAgainOnceItHasTheFolders() throws Exception {
        launch(2, 5, 40).start(zip("new", 0), InstallerKind.ZIP, Optional.of(program), updates);
        try (FileChannel unpacking = FileChannel.open(files().lock(), StandardOpenOption.CREATE,
                StandardOpenOption.WRITE)) {
            Thread.sleep(6000);
            Files.writeString(files().asked(), "a later one");
        }

        String log = log();
        assertTrue(Files.exists(dir.resolve("My App.update").resolve("App.cmd")), log);
        assertFalse(log.contains("still running"), log);
    }

    /** The old folder is kept while the new program is watched; the next update needs its name. */
    @Test
    void anUpdateOfAProgramJustUpdatedWaitsForTheFirstToBeFinished() throws Exception {
        InstallerLaunch launch = launch(60, 3, 20);
        launch.start(zip("new", 5), InstallerKind.ZIP, Optional.of(program), updates);
        closeTheProgram();
        await("opened.txt", "new");
        running = aProgram();

        launch.start(zip("newer", 0), InstallerKind.ZIP, Optional.of(program), updates);

        assertFalse(Files.exists(dir.resolve("My App.previous")), "the first update is finished");
        assertTrue(scripts.get(0).waitFor(10, TimeUnit.SECONDS));
        closeTheProgram();
        String log = log();
        ran("opened.txt", List.of("new", "newer"), log);
        installed("newer", log);
    }

    @Test
    void anEarlierUpdateThatDoesNotEndIsAnErrorWhileTheProgramIsOpen() throws Exception {
        Files.createDirectories(updates);
        Path zip = zip("new", 0);
        try (FileChannel earlier = FileChannel.open(files().lock(), StandardOpenOption.CREATE,
                StandardOpenOption.WRITE)) {
            earlier.lock();
            assertThrows(IOException.class, () -> launch(60, 5, 1)
                    .start(zip, InstallerKind.ZIP, Optional.of(program), updates));
        }

        assertEquals(List.of(), scripts);
        assertFalse(Files.exists(dir.resolve("My App.update")));
        assertFalse(Files.exists(files().script()));
    }

    @Test
    void aProgramThatClosedForAnUpdateThatCannotGoOnOpensAsItWas() throws Exception {
        launch(60, 5, 2).start(zip("new", 0), InstallerKind.ZIP, Optional.of(program), updates);
        String log;
        try (FileChannel earlier = FileChannel.open(files().lock(), StandardOpenOption.CREATE,
                StandardOpenOption.WRITE)) {
            closeTheProgram();
            log = log();
        }

        ran("opened.txt", List.of("old"), log);
        assertEquals("old", Files.readString(folder.resolve("app").resolve("held.txt")), log);
    }

    /** Somebody emptied the folder meanwhile: the update the person waits for is installed all the same. */
    @Test
    void anUpdateGoesOnWhenNobodyCanTellWhichWasAskedForLast() throws Exception {
        launch(60, 5, 20).start(setup(), InstallerKind.WIZARD, Optional.of(program), updates);
        Files.deleteIfExists(files().asked());

        closeTheProgram();

        String log = log();
        ran("installed.txt", List.of("installing"), log);
        ran("opened.txt", List.of("old"), log);
    }

    /** Nothing else would install it: the second update did not start, and the person closes the program. */
    @Test
    void anUpdateThatDidNotStartLeavesTheEarlierOneToGoOn() throws Exception {
        Path setup = setup();
        launch(60, 5, 20).start(setup, InstallerKind.WIZARD, Optional.of(program), updates);
        InstallerLaunch failing = new InstallerLaunch(command -> {
            throw new IOException("PowerShell did not start");
        }, () -> List.of(running.pid()), new Times(60, 5, 20));
        assertThrows(IOException.class, () -> failing.start(setup, InstallerKind.WIZARD, Optional.of(program), updates));

        closeTheProgram();

        String log = log();
        ran("installed.txt", List.of("installing"), log);
        ran("opened.txt", List.of("old"), log);
    }

    /** What was unpacked the second time is whole, and put in place by the script that was started first. */
    @Test
    void aZipUnpackedForAScriptThatDidNotStartIsPutInPlaceByTheEarlierOne() throws Exception {
        launch(60, 5, 20).start(zip("new", 0), InstallerKind.ZIP, Optional.of(program), updates);
        InstallerLaunch failing = new InstallerLaunch(command -> {
            throw new IOException("PowerShell did not start");
        }, () -> List.of(running.pid()), new Times(60, 5, 20));
        assertThrows(IOException.class, () -> failing.start(zip("newer", 0), InstallerKind.ZIP, Optional.of(program),
                updates));

        closeTheProgram();

        String log = log();
        ran("opened.txt", List.of("newer"), log);
        installed("newer", log);
    }

    /** They share the updates folder, which is named after the program; each copy's update is its own. */
    @Test
    void copiesOfTheProgramInTwoFoldersAreEachUpdated() throws Exception {
        Path other = Files.createDirectories(dir.resolve("Other App")).resolve("App.cmd");
        Files.writeString(other, FolderSwapTest.program("old", 0));
        Files.writeString(Files.createDirectories(other.resolveSibling("app")).resolve("held.txt"), "old");
        Process otherRunning = aProgram();
        try {
            launch(60, 5, 20).start(zip("new", 0), InstallerKind.ZIP, Optional.of(program), updates);
            new InstallerLaunch(starter(false), () -> List.of(otherRunning.pid()), new Times(60, 5, 20))
                    .start(zip("Other App", "other", 0), InstallerKind.ZIP, Optional.of(other), updates);

            closeTheProgram();
            // One after the other: two batch files adding to one file at the same moment may lose a line.
            await("opened.txt", "new");
            otherRunning.getOutputStream().close();

            String log = log();
            installed("new", log);
            assertEquals("other", Files.readString(other.resolveSibling("app").resolve("held.txt")), log);
            assertFalse(Files.exists(dir.resolve("Other App.update")), log);
            ran("opened.txt", List.of("new", "other"), log);
        } finally {
            otherRunning.destroyForcibly();
        }
    }

    /** An antivirus or a backup may hold it just then. Taken for missing, both scripts would go on. */
    @Test
    void aNoteAnotherProgramHoldsIsReadOnceItIsLetGo() throws Exception {
        InstallerLaunch launch = launch(60, 5, 20);
        Path setup = setup();
        launch.start(setup, InstallerKind.WIZARD, Optional.of(program), updates);
        launch.start(setup, InstallerKind.WIZARD, Optional.of(program), updates);
        try (FileChannel held = FileChannel.open(files().asked(), StandardOpenOption.WRITE)) {
            held.lock();
            closeTheProgram();
            Thread.sleep(2000);
        }

        String log = log();
        ran("installed.txt", List.of("installing"), log);
        ran("opened.txt", List.of("old"), log);
    }

    /** The program did not close: what would open is a second copy of it. */
    @Test
    void aScriptThatCannotHaveTheFoldersOpensNoSecondCopy() throws Exception {
        launch(2, 5, 1).start(zip("new", 0), InstallerKind.ZIP, Optional.of(program), updates);
        String log;
        try (FileChannel earlier = FileChannel.open(files().lock(), StandardOpenOption.CREATE,
                StandardOpenOption.WRITE)) {
            log = log();
        }

        assertTrue(log.contains("still being finished"), log);
        ran("opened.txt", List.of(), log);
    }

    /** As AppLocker or Device Guard set it. A folder cannot be renamed there, so nothing waits for the lock. */
    @Test
    void aZipIsLeftAsItWasWherePowerShellIsConstrained() throws Exception {
        InstallerLaunch constrained = new InstallerLaunch(command -> scripts.add(new ProcessBuilder(command.get(0),
                "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command",
                "$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'; & "
                        + InstallerLaunch.literal(command.get(command.size() - 2)) + " "
                        + InstallerLaunch.literal(command.get(command.size() - 1)))
                .redirectOutput(ProcessBuilder.Redirect.DISCARD).redirectError(ProcessBuilder.Redirect.DISCARD).start()),
                () -> List.of(running.pid()), new Times(60, 5, 20));
        constrained.start(zip("new", 0), InstallerKind.ZIP, Optional.of(program), updates);

        closeTheProgram();

        String log = log();
        assertTrue(log.contains("Constrained Language Mode"), log);
        ran("opened.txt", List.of("old"), log);
        assertEquals("old", Files.readString(folder.resolve("app").resolve("held.txt")), log);
    }
}
