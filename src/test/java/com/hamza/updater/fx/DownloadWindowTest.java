package com.hamza.updater.fx;

import com.hamza.updater.AppUpdater;
import com.hamza.updater.Download;
import com.hamza.updater.InstallerLaunch;
import com.hamza.updater.Os;
import com.hamza.updater.Release;
import com.hamza.updater.Version;
import javafx.application.Platform;
import javafx.scene.Scene;
import javafx.scene.control.Alert;
import javafx.scene.control.Button;
import javafx.scene.control.ButtonType;
import javafx.scene.control.DialogPane;
import javafx.scene.input.KeyCode;
import javafx.scene.input.KeyEvent;
import javafx.scene.layout.Pane;
import javafx.stage.Stage;
import javafx.stage.Window;
import javafx.stage.WindowEvent;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.InterruptedIOException;
import java.net.SocketException;
import java.net.SocketTimeoutException;
import java.net.URI;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.MessageDigest;
import java.util.Arrays;
import java.util.HexFormat;
import java.util.List;
import java.util.Optional;
import java.util.Queue;
import java.util.concurrent.Callable;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.function.Supplier;

import static org.junit.jupiter.api.Assertions.assertArrayEquals;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.junit.jupiter.api.Assertions.fail;
import static org.junit.jupiter.api.Assumptions.assumeTrue;

/**
 * The window of a download: when the connection goes silent the person is told, can try again, and is told
 * nothing when they had cancelled it themselves. It stays until the installer has started, and goes and comes
 * back with the program's own window.
 */
class DownloadWindowTest {

    private static final Texts TEXTS = Texts.ENGLISH;
    private static final byte[] FILE = content(300_000);
    private static final int RECEIVED = 100_000;

    private static boolean toolkit;

    @TempDir
    Path folder;

    private UpdatePrompt prompt;

    /** The program's main window; null in the tests that need none. */
    private Stage owner;
    private final List<String> exits = new CopyOnWriteArrayList<>();
    private Runnable onExit = () -> { };
    private final AtomicInteger looks = new AtomicInteger();
    private final List<CountDownLatch> latches = new CopyOnWriteArrayList<>();

    /** What each request for the file is answered with, in order. */
    private final Queue<Download.Transfer> answers = new ConcurrentLinkedQueue<>();
    private final List<Long> asked = new CopyOnWriteArrayList<>();
    private final List<List<String>> opened = new CopyOnWriteArrayList<>();

    @BeforeAll
    static void startJavaFx() {
        try {
            Platform.startup(() -> { });
            toolkit = true;
        } catch (IllegalStateException alreadyStarted) {
            toolkit = true;
        } catch (UnsupportedOperationException | Error noDisplay) {
            toolkit = false;
        }
        if (toolkit) {
            Platform.setImplicitExit(false);
        }
    }

    @BeforeEach
    void needsADisplay() {
        assumeTrue(toolkit, "needs a display for JavaFX");
    }

    @AfterEach
    void closeTheWindows() throws Exception {
        if (prompt != null) {
            prompt.stop();
        }
        // A test that failed halfway leaves no worker waiting for the next one to take for its own.
        latches.forEach(CountDownLatch::countDown);
        if (toolkit) {
            // A window that waits for an answer may open another once it is closed.
            for (int i = 0; i < 5 && !headers().isEmpty(); i++) {
                onFx(() -> {
                    List.copyOf(Window.getWindows()).forEach(Window::hide);
                    return null;
                });
            }
        }
        for (Thread thread : Thread.getAllStackTraces().keySet()) {
            if (thread.getName().equals("update-download")) {
                thread.join(TimeUnit.SECONDS.toMillis(10));
            }
        }
    }

    private CountDownLatch latch() {
        CountDownLatch latch = new CountDownLatch(1);
        latches.add(latch);
        return latch;
    }

    // ---------------------------------------------------------------------------------- the tests

    @Test
    void aConnectionThatGoesSilentIsToldInsteadOfWaitedFor() throws Exception {
        answers.add(silentAfter(RECEIVED));
        offer(onLinux(), Optional.empty(), false);

        press(TEXTS.downloadInstaller());

        await(TEXTS.downloadFailed());
        assertEquals(List.of(TEXTS.downloadFailed()), headers(), "the progress window does not stay behind the message");
        assertEquals(List.of(TEXTS.retry(), TEXTS.openPage(), TEXTS.cancel()), buttons());
    }

    @Test
    void tryingAgainGoesOnFromWhereTheDownloadStopped() throws Exception {
        answers.add(silentAfter(RECEIVED));
        answers.add(theRest());
        offer(onLinux(), Optional.empty(), false);
        press(TEXTS.downloadInstaller());
        await(TEXTS.downloadFailed());

        press(TEXTS.retry());

        await(TEXTS.openedInstaller());
        assertEquals(List.of(0L, (long) RECEIVED), asked);
        Path installer = folder.resolve("App-setup.exe");
        assertEquals(List.of(List.of("xdg-open", installer.toAbsolutePath().toString())), opened);
        assertArrayEquals(FILE, Files.readAllBytes(installer));
        assertEquals(List.of(TEXTS.openedInstaller()), headers());
    }

    @Test
    void aDownloadThatFailsAgainCanBeTriedAgain() throws Exception {
        answers.add(silentAfter(RECEIVED));
        answers.add((uri, from) -> {
            throw new IOException("Connection refused");
        });
        answers.add(theRest());
        offer(onLinux(), Optional.empty(), false);
        press(TEXTS.downloadInstaller());
        await(TEXTS.downloadFailed());
        press(TEXTS.retry());
        assertTrue(waitFor(() -> asked.size() == 2 && headers().equals(List.of(TEXTS.downloadFailed()))), () -> "asked " + asked);

        press(TEXTS.retry());

        await(TEXTS.openedInstaller());
        assertEquals(List.of(0L, (long) RECEIVED, (long) RECEIVED), asked);
    }

    /** A read that waits on the network does not end when its thread is interrupted, only when its time is up. */
    @Test
    void aCancelledDownloadSaysNothingWhenItsConnectionTimesOutLater() throws Exception {
        cancelledWhileSilent(new SocketTimeoutException("Read timed out"));
    }

    @Test
    void aCancelledDownloadSaysNothingWhenItsConnectionIsResetLater() throws Exception {
        cancelledWhileSilent(new SocketException("Connection reset"));
    }

    private void cancelledWhileSilent(IOException end) throws Exception {
        CountDownLatch timeIsUp = latch();
        answers.add(silentAfter(RECEIVED, timeIsUp, end));
        offer(onLinux(), Optional.empty(), false);
        press(TEXTS.downloadInstaller());
        goneSilent();
        Thread worker = worker();

        press(TEXTS.cancel());
        assertTrue(waitFor(() -> headers().isEmpty()), "cancelling closes the window at once");
        timeIsUp.countDown();
        worker.join(TimeUnit.SECONDS.toMillis(10));

        // The worker's last word to the window, if it had one, is in the queue before this.
        assertEquals(List.of(), headers(), "nobody is told of the failure of a download they cancelled");
        assertEquals(List.of(), opened);
        assertTrue(Files.exists(folder.resolve("App-setup.exe.part")), "what was received is kept");
    }

    /** As HttpClient's InterruptedException, caught and passed on by a program's own downloader, clears it. */
    @Test
    void aCancelledDownloadSaysNothingWhenTheThreadNoLongerSaysItWasInterrupted() throws Exception {
        CountDownLatch waiting = new CountDownLatch(1);
        CountDownLatch afterTheTest = latch();
        answers.add((uri, from) -> {
            try {
                waiting.countDown();
                afterTheTest.await();
                throw new IOException("The test is over, and nobody interrupted this");
            } catch (InterruptedException cancelled) {
                throw new InterruptedIOException("cancelled");
            }
        });
        offer(onLinux(), Optional.empty(), false);
        press(TEXTS.downloadInstaller());
        assertTrue(waiting.await(10, TimeUnit.SECONDS));
        Thread worker = worker();

        press(TEXTS.cancel());
        ended(worker);

        assertEquals(List.of(), headers());
    }

    @Test
    void cancellingInTheMomentTheDownloadFailsIsStillCancelling() throws Exception {
        CountDownLatch timeIsUp = latch();
        answers.add(silentAfter(RECEIVED, timeIsUp));
        offer(onLinux(), Optional.empty(), false);
        press(TEXTS.downloadInstaller());
        goneSilent();
        Thread worker = worker();

        // In one turn of the JavaFX thread, so that the failure waits behind the press of the button.
        onFx(() -> {
            timeIsUp.countDown();
            worker.join(TimeUnit.SECONDS.toMillis(5));
            assertFalse(worker.isAlive(), "the download has failed");
            fire(TEXTS.cancel());
            return null;
        });

        assertEquals(List.of(), headers());
    }

    @Test
    void cancellingInTheMomentTheDownloadEndsOpensNothingAndARequiredUpdateIsOfferedAgain() throws Exception {
        CountDownLatch end = latch();
        answers.add(wholeFile(end));
        String required = TEXTS.requiredHeader().formatted("2.5.0", "App");
        offer(onLinux(), Optional.of(Version.of("2.5.0")), true);
        press(TEXTS.downloadInstaller());
        Path part = folder.resolve("App-setup.exe.part");
        assertTrue(waitFor(() -> Files.exists(part) && Files.size(part) == FILE.length), "all of it was received");
        Thread worker = worker();

        press(TEXTS.cancel());
        end.countDown();
        ended(worker);

        await(required);
        assertEquals(List.of(required), headers());
        assertEquals(List.of(), opened, "nothing is opened behind a closed window");
    }

    @Test
    void aRequiredUpdateAskedForInTheMomentItIsCancelledIsOfferedOnce() throws Exception {
        CountDownLatch timeIsUp = latch();
        answers.add(silentAfter(RECEIVED, timeIsUp));
        String required = TEXTS.requiredHeader().formatted("2.5.0", "App");
        offer(onLinux(), Optional.of(Version.of("2.5.0")), true);
        press(TEXTS.downloadInstaller());
        goneSilent();
        Thread worker = worker();

        // In one turn of the JavaFX thread, so that the look is under way when the offer comes back.
        onFx(() -> {
            fire(TEXTS.cancel());
            prompt.checkNow();
            return null;
        });
        assertTrue(waitFor(() -> looks.get() == 2), "the person's look was made");
        await(required);
        timeIsUp.countDown();
        ended(worker);

        settled();
        assertEquals(List.of(required), headers());
    }

    @Test
    void tryingARequiredUpdateAgainShowsTheDownloadAlone() throws Exception {
        CountDownLatch end = latch();
        answers.add(silentAfter(RECEIVED));
        answers.add((uri, from) -> {
            try {
                end.await();
            } catch (InterruptedException cancelled) {
                Thread.currentThread().interrupt();
            }
            return theRest().open(uri, from);
        });
        offer(onLinux(), Optional.of(Version.of("2.5.0")), true);
        press(TEXTS.downloadInstaller());
        await(TEXTS.downloadFailed());

        press(TEXTS.retry());

        assertTrue(waitFor(() -> asked.size() == 2));
        assertEquals(List.of(TEXTS.downloading()), headers());
        end.countDown();
        // Waited for, so that its window does not open in the next test.
        await(TEXTS.openedInstaller());
    }

    /** Not when the read that waits on the network ends, up to a minute later: the program is usable till then. */
    @Test
    void aRequiredUpdateIsOfferedAgainAsSoonAsItsDownloadIsCancelled() throws Exception {
        CountDownLatch timeIsUp = latch();
        answers.add(silentAfter(RECEIVED, timeIsUp));
        String required = TEXTS.requiredHeader().formatted("2.5.0", "App");
        offer(onLinux(), Optional.of(Version.of("2.5.0")), true);
        press(TEXTS.downloadInstaller());
        goneSilent();
        Thread worker = worker();

        press(TEXTS.cancel());

        await(required);
        assertTrue(worker.isAlive(), "the connection is still silent");
        assertEquals(List.of(required), headers());
        assertEquals(List.of(TEXTS.downloadInstaller(), TEXTS.closeProgram()), buttons());
        timeIsUp.countDown();
        ended(worker);
        settled();
        assertEquals(List.of(required), headers(), "the worker that was cancelled has nothing to add");
    }

    @Test
    void aRequiredUpdateDownloadedAgainWhileTheCancelledReadStillWaitsGoesOnAfterIt() throws Exception {
        CountDownLatch timeIsUp = latch();
        answers.add(silentAfter(RECEIVED, timeIsUp));
        answers.add(theRest());
        offer(onLinux(), Optional.of(Version.of("2.5.0")), true);
        press(TEXTS.downloadInstaller());
        goneSilent();
        press(TEXTS.cancel());
        await(TEXTS.requiredHeader().formatted("2.5.0", "App"));

        press(TEXTS.downloadInstaller());
        assertEquals(List.of(TEXTS.downloading()), headers());
        timeIsUp.countDown();

        await(TEXTS.openedInstaller());
        assertEquals(List.of(TEXTS.openedInstaller()), headers());
        assertEquals(List.of(0L, (long) RECEIVED), asked);
    }

    @Test
    void cancellingAfterTheLastByteButBeforeTheWindowHeardOfItOpensNothing() throws Exception {
        CountDownLatch end = latch();
        answers.add(wholeFile(end));
        offer(onLinux(), Optional.empty(), false);
        press(TEXTS.downloadInstaller());
        Path installer = folder.resolve("App-setup.exe");
        Path part = folder.resolve("App-setup.exe.part");
        assertTrue(waitFor(() -> Files.exists(part) && Files.size(part) == FILE.length), "all of it was received");
        Thread worker = worker();

        // In one turn of the JavaFX thread, so that the download ends before the button is pressed.
        onFx(() -> {
            end.countDown();
            assertTrue(waitFor(() -> Files.exists(installer)), "the download has ended");
            Thread.sleep(300);
            fire(TEXTS.cancel());
            return null;
        });
        ended(worker);

        assertEquals(List.of(), headers());
        assertEquals(List.of(), opened, "nothing is opened behind a closed window");
    }

    /** A zip is unpacked in that time, which takes seconds, and the program closes at the end of it. */
    @Test
    void theWindowCannotBeClosedWhileTheInstallerIsStarting() throws Exception {
        CountDownLatch started = latch();
        answers.add((uri, from) -> new Download.Opened(200, -1, new ByteArrayInputStream(FILE)));
        offer(onWindows(List::of, command -> {
            opened.add(command);
            started.await();
        }), Optional.empty(), false);
        press(TEXTS.updateNow());
        await(TEXTS.starting());

        tryToClose();

        assertEquals(List.of(TEXTS.starting()), headers(), "the installation goes on, and so does its window");
        assertEquals(List.of(), buttons());
        assertEquals(List.of(), exits);
        started.countDown();
        assertTrue(waitFor(() -> exits.size() == 1), "the program closes for the installer");
        assertEquals(1, opened.size());
    }

    /** Closing may take a program a while, on a thread of its own; or it asks about unsaved work, and stays. */
    @Test
    void theWindowStaysWhileTheProgramClosesAndCanBeClosedIfItDoesNot() throws Exception {
        started(Optional.empty(), false);

        settled();
        assertEquals(List.of(TEXTS.starting()), headers(), "nobody goes on working in a program that is closing");
        assertEquals(List.of(TEXTS.close()), buttons());
        onFx(() -> {
            prompt.checkNow();
            return null;
        });
        settled();
        assertEquals(1, looks.get(), "and nobody starts a second installer");

        press(TEXTS.close());

        assertEquals(List.of(), headers());
        onFx(() -> {
            prompt.checkNow();
            return null;
        });
        await(TEXTS.available().formatted("2.5.0", "App"));
    }

    @Test
    void aRequiredUpdateWhoseInstallerHasStartedIsNotOfferedAgain() throws Exception {
        started(Optional.of(Version.of("2.5.0")), true);
        assertTrue(waitFor(() -> buttons().equals(List.of(TEXTS.close()))));

        tryToClose();

        settled();
        assertEquals(List.of(), headers(), "its installer already waits for the program to close");
    }

    @Test
    void aProgramThatFailsToCloseIsNotLeftBehindTheWindow() throws Exception {
        onExit = () -> {
            throw new IllegalStateException("Expected in this test: the program could not close");
        };
        started(Optional.empty(), false);

        assertTrue(waitFor(() -> buttons().equals(List.of(TEXTS.close()))));
        tryToClose();
        assertEquals(List.of(), headers());
    }

    /** A panel over the work, say, which is out of reach for as long as this window is open. */
    @Test
    void aQuestionInsideTheMainWindowCanBeReachedByClosingTheDownloads() throws Exception {
        Object answer = new Object();
        mainWindow();
        onExit = () -> Platform.enterNestedEventLoop(answer);
        started(Optional.empty(), false);
        try {
            assertTrue(waitFor(() -> buttons().equals(List.of(TEXTS.close()))), "the program waits, and not the window");

            tryToClose();

            assertEquals(List.of(), headers());
        } finally {
            onFx(() -> {
                Platform.exitNestedEventLoop(answer, null);
                return null;
            });
        }
        settled();
        assertEquals(List.of(), headers(), "and it stays closed once the question is answered");
    }

    @Test
    void aProgramThatGoesToItsTrayInsteadOfClosingIsAnsweredWhenItLooksAgain() throws Exception {
        mainWindow();
        started(Optional.empty(), false);
        assertTrue(waitFor(() -> buttons().equals(List.of(TEXTS.close()))));

        toTheTray(true);
        toTheTray(false);

        settled();
        assertEquals(List.of(), headers());
        onFx(() -> {
            prompt.checkNow();
            return null;
        });
        await(TEXTS.available().formatted("2.5.0", "App"));
    }

    /** As a program does that goes on in its tray and asks there whether to close: it shows itself first. */
    @Test
    void aQuestionTheProgramAsksBeforeItClosesCanBeAnsweredAfterTheTray() throws Exception {
        questionOnClosing(() -> {
            owner.show();
            ask("Close?", owner);
        });
    }

    @Test
    void aQuestionOfNoWindowCanBeAnsweredWhenTheMainOneIsShownAfterIt() throws Exception {
        questionOnClosing(() -> {
            Platform.runLater(owner::show);
            ask("Close?", null);
        });
    }

    private void questionOnClosing(Runnable asking) throws Exception {
        CountDownLatch end = latch();
        answers.add(wholeFile(end));
        mainWindow();
        onExit = asking;
        offer(onWindows(List::of, opened::add), Optional.empty(), false);
        press(TEXTS.updateNow());
        assertTrue(waitFor(() -> asked.size() == 1));
        toTheTray(true);

        end.countDown();

        await("Close?");
        assertTrue(waitFor(() -> onFx(owner::isShowing)));
        settled();
        assertEquals(List.of("Close?"), headers(), "nothing lies over the question");
        press("OK");
        settled();
        assertEquals(List.of(), headers(), "and nothing comes after it");
        // The program stayed, and a person who looks for updates in it is answered.
        onFx(() -> {
            prompt.checkNow();
            return null;
        });
        await(TEXTS.available().formatted("2.5.0", "App"));
    }

    /** A PIN, say. The one opened last is the one on top, and the one that can be used. */
    @Test
    void aWindowTheProgramOpensAsItComesBackLiesOverTheDownload() throws Exception {
        CountDownLatch timeIsUp = latch();
        answers.add(silentAfter(RECEIVED, timeIsUp));
        mainWindow();
        offer(onLinux(), Optional.empty(), false);
        press(TEXTS.downloadInstaller());
        goneSilent();
        toTheTray(true);

        Platform.runLater(() -> {
            owner.show();
            ask("PIN?", owner);
        });

        await("PIN?");
        settled();
        assertEquals(List.of(TEXTS.downloading(), "PIN?"), headers());
        press("OK");
        assertEquals(List.of(TEXTS.downloading()), headers());
    }

    @Test
    void aDownloadThatFailsInTheMomentTheMainWindowIsShownDoesNotBringItsWindowBack() throws Exception {
        CountDownLatch timeIsUp = latch();
        answers.add(silentAfter(RECEIVED, timeIsUp));
        mainWindow();
        offer(onLinux(), Optional.empty(), false);
        press(TEXTS.downloadInstaller());
        goneSilent();
        Thread worker = worker();
        toTheTray(true);

        onFx(() -> {
            timeIsUp.countDown();
            worker.join(TimeUnit.SECONDS.toMillis(5));
            owner.show();
            return null;
        });

        await(TEXTS.downloadFailed());
        assertEquals(List.of(TEXTS.downloadFailed()), headers());
    }

    @Test
    void theWindowStaysAwayWhenTheMainOneIsOnlyShownForAMoment() throws Exception {
        CountDownLatch timeIsUp = latch();
        answers.add(silentAfter(RECEIVED, timeIsUp));
        mainWindow();
        offer(onLinux(), Optional.empty(), false);
        press(TEXTS.downloadInstaller());
        goneSilent();
        toTheTray(true);

        onFx(() -> {
            owner.show();
            owner.hide();
            return null;
        });

        settled();
        assertEquals(List.of(), headers());
        toTheTray(false);
        assertEquals(List.of(TEXTS.downloading()), headers());
    }

    /** Nothing is started there: the person finishes the installation. */
    @Test
    void whereTheInstallerIsOnlyOpenedTheWindowSaysNothingOfStartingIt() throws Exception {
        List<String> said = new CopyOnWriteArrayList<>();
        answers.add((uri, from) -> new Download.Opened(200, -1, new ByteArrayInputStream(FILE)));
        offer(program().system(Os.LINUX, command -> {
            try {
                said.addAll(headers());
            } catch (Exception failure) {
                throw new IOException(failure);
            }
        }), Optional.empty(), false);

        press(TEXTS.downloadInstaller());

        await(TEXTS.openedInstaller());
        assertEquals(List.of(TEXTS.downloading()), said);
    }

    @Test
    void lookingForUpdatesDuringADownloadOpensNothingOverIt() throws Exception {
        answers.add(silentAfter(RECEIVED, latch()));
        offer(onLinux(), Optional.empty(), false);
        press(TEXTS.downloadInstaller());
        goneSilent();

        onFx(() -> {
            prompt.checkNow();
            return null;
        });

        settled();
        assertEquals(1, looks.get());
        assertEquals(List.of(TEXTS.downloading()), headers());
    }

    @Test
    void theWindowOfADownloadCanBeClosedWithoutItsButton() throws Exception {
        CountDownLatch timeIsUp = latch();
        answers.add(silentAfter(RECEIVED, timeIsUp));
        offer(onLinux(), Optional.empty(), false);
        press(TEXTS.downloadInstaller());
        goneSilent();
        Thread worker = worker();

        tryToClose();

        assertEquals(List.of(), headers());
        timeIsUp.countDown();
        worker.join(TimeUnit.SECONDS.toMillis(10));
        assertEquals(List.of(), headers(), "closing the window is cancelling");
    }

    /** As a program does that goes to the tray: JavaFX takes the windows it owns with it and brings none back. */
    @Test
    void theWindowOfADownloadComesBackWithTheProgramsOwn() throws Exception {
        CountDownLatch timeIsUp = latch();
        answers.add(silentAfter(RECEIVED, timeIsUp));
        mainWindow();
        offer(onLinux(), Optional.empty(), false);
        press(TEXTS.downloadInstaller());
        goneSilent();

        for (int i = 0; i < 2; i++) {
            toTheTray(true);
            assertEquals(List.of(), headers());
            toTheTray(false);
            await(TEXTS.downloading());
            assertEquals(List.of(TEXTS.downloading()), headers());
        }
        timeIsUp.countDown();

        await(TEXTS.downloadFailed());
        assertEquals(List.of(TEXTS.downloadFailed()), headers());
    }

    @Test
    void aDownloadThatEndsInTheTrayLeavesNoWindowToComeBack() throws Exception {
        CountDownLatch end = latch();
        answers.add(wholeFile(end));
        mainWindow();
        offer(onLinux(), Optional.empty(), false);
        press(TEXTS.downloadInstaller());
        assertTrue(waitFor(() -> asked.size() == 1));
        toTheTray(true);

        end.countDown();
        await(TEXTS.openedInstaller());
        press(TEXTS.ok());
        toTheTray(false);

        settled();
        assertEquals(List.of(), headers());
        onFx(() -> {
            prompt.checkNow();
            return null;
        });
        await(TEXTS.available().formatted("2.5.0", "App"));
    }

    @Test
    void aRequiredUpdateWhoseConnectionWentSilentIsToldAndThenOfferedAgain() throws Exception {
        answers.add(silentAfter(RECEIVED));
        String required = TEXTS.requiredHeader().formatted("2.5.0", "App");
        offer(onLinux(), Optional.of(Version.of("2.5.0")), true);
        press(TEXTS.downloadInstaller());
        await(TEXTS.downloadFailed());
        assertEquals(List.of(TEXTS.downloadFailed()), headers());

        press(TEXTS.cancel());

        await(required);
        assertEquals(List.of(required), headers());
    }

    @Test
    void tryingAgainStillAsksToCloseTheProgramsInTheWay() throws Exception {
        answers.add(silentAfter(RECEIVED));
        List<String> running = new CopyOnWriteArrayList<>();
        offer(onWindows(() -> List.copyOf(running)), Optional.empty(), false);
        press(TEXTS.updateNow());
        await(TEXTS.downloadFailed());

        // Opened while the download was under way.
        running.add("App Server");
        press(TEXTS.retry());

        await(TEXTS.closeOthers());
        assertEquals(List.of(0L), asked, "nothing is downloaded while another program stands in the way");
    }

    @Test
    void anInstallerThatDoesNotStartIsNotADownloadToTryAgain() throws Exception {
        answers.add((uri, from) -> new Download.Opened(200, -1, new ByteArrayInputStream(FILE)));
        offer(onWindows(List::of), Optional.empty(), false);

        press(TEXTS.updateNow());

        await(TEXTS.installFailed());
        assertEquals(List.of(TEXTS.installFailed()), headers());
        assertEquals(List.of(TEXTS.openPage(), TEXTS.cancel()), buttons());
    }

    /** Memory that runs out as a zip is unpacked, say: the window cannot be closed then, so it has to go. */
    @Test
    void anErrorAsTheInstallerStartsIsToldLikeAnyFailure() throws Exception {
        answers.add((uri, from) -> new Download.Opened(200, -1, new ByteArrayInputStream(FILE)));
        offer(onWindows(List::of, command -> {
            throw new OutOfMemoryError("Expected in this test");
        }), Optional.empty(), false);

        press(TEXTS.updateNow());

        await(TEXTS.installFailed());
        assertEquals(List.of(TEXTS.installFailed()), headers());
    }

    @Test
    void anErrorAsTheInstallerIsOpenedIsToldLikeAnyFailure() throws Exception {
        answers.add((uri, from) -> new Download.Opened(200, -1, new ByteArrayInputStream(FILE)));
        offer(program().system(Os.LINUX, command -> {
            throw new NoClassDefFoundError("Expected in this test");
        }), Optional.empty(), false);

        press(TEXTS.downloadInstaller());

        await(TEXTS.openFailed());
        assertEquals(List.of(TEXTS.openFailed()), headers());
    }

    // ------------------------------------------------------------------------------- the connection

    private static byte[] content(int size) {
        byte[] bytes = new byte[size];
        for (int i = 0; i < size; i++) {
            bytes[i] = (byte) (i * 31 + i / 7);
        }
        return bytes;
    }

    /** The start of the file, and then nothing until the connection's time is up. */
    private static Download.Transfer silentAfter(int received) {
        return silentAfter(received, new CountDownLatch(0));
    }

    private static Download.Transfer silentAfter(int received, CountDownLatch timeIsUp) {
        return silentAfter(received, timeIsUp, new SocketTimeoutException("Read timed out"));
    }

    /** All of the file, and the end of it only when told. */
    private static Download.Transfer wholeFile(CountDownLatch end) {
        return silentAfter(FILE.length, end, null);
    }

    /** @param failure how the connection ends after its silence; null for the end of the file */
    private static Download.Transfer silentAfter(int received, CountDownLatch timeIsUp, IOException failure) {
        return (uri, from) -> new Download.Opened(200, -1, new InputStream() {
            private final InputStream start = new ByteArrayInputStream(FILE, 0, received);

            @Override
            public int read() throws IOException {
                byte[] one = new byte[1];
                return read(one, 0, 1) < 0 ? -1 : one[0] & 0xFF;
            }

            @Override
            public int read(byte[] into, int offset, int length) throws IOException {
                int read = start.read(into, offset, length);
                if (read >= 0) {
                    return read;
                }
                boolean interrupted = false;
                while (true) {
                    try {
                        timeIsUp.await();
                        break;
                    } catch (InterruptedException notForASocket) {
                        interrupted = true;
                    }
                }
                if (interrupted) {
                    Thread.currentThread().interrupt();
                }
                if (failure != null) {
                    throw failure;
                }
                return -1;
            }
        });
    }

    private static Download.Transfer theRest() {
        return (uri, from) -> new Download.Opened(206, from,
                new ByteArrayInputStream(Arrays.copyOfRange(FILE, (int) from, FILE.length)));
    }

    // ---------------------------------------------------------------------------------- the program

    private AppUpdater.Builder program() {
        return AppUpdater.builder("App").currentVersion("2.4.0").folder(folder).relaunch(null)
                .download(new Download((uri, from) -> {
                    asked.add(from);
                    Download.Transfer answer = answers.poll();
                    if (answer == null) {
                        throw new IOException("Nobody expected this request");
                    }
                    return answer.open(uri, from);
                }));
    }

    /** Where the installer is opened and not run, so that a download can end well in a test. */
    private AppUpdater.Builder onLinux() {
        return program().system(Os.LINUX, opened::add);
    }

    /** Where the installer is run; here it never is. */
    private AppUpdater.Builder onWindows(Supplier<List<String>> alongside) {
        return onWindows(alongside, command -> {
            throw new IOException("Not in a test");
        });
    }

    private interface Starting {
        void start(List<String> command) throws IOException, InterruptedException;
    }

    private AppUpdater.Builder onWindows(Supplier<List<String>> alongside, Starting installer) {
        return program().system(Os.WINDOWS, opened::add).alongside(alongside)
                .launch(new InstallerLaunch(command -> {
                    try {
                        installer.start(command);
                    } catch (InterruptedException stopped) {
                        throw new InterruptedIOException("Stopped");
                    }
                }));
    }

    /** A download that ended well where the installer is run, up to the program being asked to close. */
    private void started(Optional<Version> minimum, boolean enforce) throws Exception {
        answers.add((uri, from) -> new Download.Opened(200, -1, new ByteArrayInputStream(FILE)));
        offer(onWindows(List::of, opened::add), minimum, enforce);
        press(TEXTS.updateNow());
        assertTrue(waitFor(() -> exits.size() == 1), "the program closes for the installer");
        assertEquals(1, opened.size());
    }

    /** A question of the program's own, which waits for its answer. */
    private static void ask(String question, Window over) {
        Alert alert = new Alert(Alert.AlertType.CONFIRMATION);
        alert.setHeaderText(question);
        alert.getButtonTypes().setAll(new ButtonType("OK"));
        if (over != null) {
            alert.initOwner(over);
        }
        alert.showAndWait();
    }

    private void mainWindow() throws Exception {
        owner = onFx(() -> {
            Stage stage = new Stage();
            stage.setScene(new Scene(new Pane(), 600, 400));
            stage.show();
            return stage;
        });
    }

    private void toTheTray(boolean hidden) throws Exception {
        onFx(() -> {
            if (hidden) {
                owner.hide();
            } else {
                owner.show();
            }
            return null;
        });
    }

    /** Opens the window that offers the release. */
    private void offer(AppUpdater.Builder program, Optional<Version> minimum, boolean enforce) throws Exception {
        String sha256 = HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(FILE));
        Release release = new Release(Version.of("2.5.0"), "App 2.5.0", "- Faster",
                Optional.of(URI.create("https://github.com/o/a/releases/tag/v2.5.0")),
                new Release.Installer("App-setup.exe", URI.create("https://github.com/o/a/releases/download/x/App-setup.exe"),
                        FILE.length, Optional.of(sha256)), false, minimum);
        prompt = UpdatePrompt.create(program.source(() -> {
            looks.incrementAndGet();
            return Optional.of(release);
        }).build(), owner).language("en").enforceRequired(enforce).onExit(() -> {
            exits.add("asked to close");
            onExit.run();
        });
        onFx(() -> {
            prompt.checkNow();
            return null;
        });
        await((minimum.isPresent() ? TEXTS.requiredHeader() : TEXTS.available()).formatted("2.5.0", "App"));
    }

    /** Waits until the download has all that was sent, so that it now waits on a connection that sends nothing. */
    private void goneSilent() throws Exception {
        Path part = folder.resolve("App-setup.exe.part");
        assertTrue(waitFor(() -> Files.exists(part) && Files.size(part) == RECEIVED), "the download started");
        assertEquals(List.of(TEXTS.downloading()), headers());
    }

    private static Thread worker() {
        return Thread.getAllStackTraces().keySet().stream()
                .filter(thread -> thread.getName().equals("update-download")).findFirst().orElseThrow();
    }

    private static void ended(Thread worker) throws Exception {
        worker.join(TimeUnit.SECONDS.toMillis(10));
        assertFalse(worker.isAlive(), "the worker has ended");
    }

    // ---------------------------------------------------------------------------------- the windows

    /** Lets what is queued on the JavaFX thread open its windows, and what those queue in turn. */
    private static void settled() throws Exception {
        for (int i = 0; i < 5; i++) {
            onFx(() -> null);
            Thread.sleep(30);
        }
    }

    private static <T> T onFx(Callable<T> work) throws Exception {
        CompletableFuture<T> result = new CompletableFuture<>();
        Platform.runLater(() -> {
            try {
                result.complete(work.call());
            } catch (Throwable failure) {
                result.completeExceptionally(failure);
            }
        });
        return result.get(10, TimeUnit.SECONDS);
    }

    private static List<DialogPane> dialogs() {
        return Window.getWindows().stream().filter(Window::isShowing)
                .map(window -> window.getScene().getRoot())
                .filter(DialogPane.class::isInstance).map(DialogPane.class::cast).toList();
    }

    /** What the windows on the screen say at their top. */
    private static List<String> headers() throws Exception {
        return onFx(() -> dialogs().stream().map(DialogPane::getHeaderText).toList());
    }

    /** The buttons of the one window on the screen. */
    private static List<String> buttons() throws Exception {
        return onFx(() -> dialogs().get(0).getButtonTypes().stream().map(ButtonType::getText).toList());
    }

    private static void press(String button) throws Exception {
        onFx(() -> {
            fire(button);
            return null;
        });
    }

    private static void fire(String button) {
        for (DialogPane dialog : dialogs()) {
            for (ButtonType type : dialog.getButtonTypes()) {
                if (type.getText().equals(button)) {
                    ((Button) dialog.lookupButton(type)).fire();
                    return;
                }
            }
        }
        fail("No button \"" + button + "\" on the screen");
    }

    /** Closes the one window on the screen the ways that need no button of it: its X, and then Escape. */
    private static void tryToClose() throws Exception {
        onFx(() -> {
            Window window = dialogs().get(0).getScene().getWindow();
            window.fireEvent(new WindowEvent(window, WindowEvent.WINDOW_CLOSE_REQUEST));
            window.fireEvent(new KeyEvent(KeyEvent.KEY_PRESSED, "", "", KeyCode.ESCAPE, false, false, false, false));
            return null;
        });
    }

    private static void await(String header) throws Exception {
        if (!waitFor(() -> headers().contains(header))) {
            fail("Expected a window \"" + header + "\", and the screen has " + headers());
        }
    }

    private interface Check {
        boolean holds() throws Exception;
    }

    private static boolean waitFor(Check check) throws Exception {
        long until = System.nanoTime() + TimeUnit.SECONDS.toNanos(10);
        while (System.nanoTime() < until) {
            if (check.holds()) {
                return true;
            }
            Thread.sleep(50);
        }
        return false;
    }
}
