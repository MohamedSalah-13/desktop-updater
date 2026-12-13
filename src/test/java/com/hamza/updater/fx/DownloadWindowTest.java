package com.hamza.updater.fx;

import com.hamza.updater.AppUpdater;
import com.hamza.updater.Download;
import com.hamza.updater.InstallerLaunch;
import com.hamza.updater.Os;
import com.hamza.updater.Release;
import com.hamza.updater.Version;
import javafx.application.Platform;
import javafx.scene.control.Button;
import javafx.scene.control.ButtonType;
import javafx.scene.control.DialogPane;
import javafx.stage.Window;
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
import java.util.function.Supplier;

import static org.junit.jupiter.api.Assertions.assertArrayEquals;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.junit.jupiter.api.Assertions.fail;
import static org.junit.jupiter.api.Assumptions.assumeTrue;

/**
 * The window of a download, when the connection goes silent: the person is told, can try again, and is told
 * nothing when they had cancelled it themselves.
 */
class DownloadWindowTest {

    private static final Texts TEXTS = Texts.ENGLISH;
    private static final byte[] FILE = content(300_000);
    private static final int RECEIVED = 100_000;

    private static boolean toolkit;

    @TempDir
    Path folder;

    private UpdatePrompt prompt;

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
        if (toolkit) {
            // A window that waits for an answer may open another once it is closed.
            for (int i = 0; i < 5 && !headers().isEmpty(); i++) {
                onFx(() -> {
                    List.copyOf(Window.getWindows()).forEach(Window::hide);
                    return null;
                });
            }
        }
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
        CountDownLatch timeIsUp = new CountDownLatch(1);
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
        answers.add((uri, from) -> {
            try {
                waiting.countDown();
                new CountDownLatch(1).await();
                throw new IOException("Never reached");
            } catch (InterruptedException cancelled) {
                throw new InterruptedIOException("cancelled");
            }
        });
        offer(onLinux(), Optional.empty(), false);
        press(TEXTS.downloadInstaller());
        assertTrue(waiting.await(10, TimeUnit.SECONDS));
        Thread worker = worker();

        press(TEXTS.cancel());
        worker.join(TimeUnit.SECONDS.toMillis(10));

        assertEquals(List.of(), headers());
    }

    @Test
    void cancellingInTheMomentTheDownloadFailsIsStillCancelling() throws Exception {
        CountDownLatch timeIsUp = new CountDownLatch(1);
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
        CountDownLatch end = new CountDownLatch(1);
        answers.add(wholeFile(end));
        String required = TEXTS.requiredHeader().formatted("2.5.0", "App");
        offer(onLinux(), Optional.of(Version.of("2.5.0")), true);
        press(TEXTS.downloadInstaller());
        Path part = folder.resolve("App-setup.exe.part");
        assertTrue(waitFor(() -> Files.exists(part) && Files.size(part) == FILE.length), "all of it was received");

        press(TEXTS.cancel());
        end.countDown();

        await(required);
        assertEquals(List.of(required), headers());
        assertEquals(List.of(), opened, "nothing is opened behind a closed window");
    }

    @Test
    void aRequiredUpdateAskedForAgainIsNotOfferedOverItselfWhenTheCancelledReadEnds() throws Exception {
        CountDownLatch timeIsUp = new CountDownLatch(1);
        answers.add(silentAfter(RECEIVED, timeIsUp));
        String required = TEXTS.requiredHeader().formatted("2.5.0", "App");
        offer(onLinux(), Optional.of(Version.of("2.5.0")), true);
        press(TEXTS.downloadInstaller());
        goneSilent();
        Thread worker = worker();
        press(TEXTS.cancel());
        onFx(() -> {
            prompt.checkNow();
            return null;
        });
        await(required);

        timeIsUp.countDown();
        worker.join(TimeUnit.SECONDS.toMillis(10));

        // Twice: an offer of the worker's would open in a turn of its own after the first.
        headers();
        assertEquals(List.of(required), headers());
    }

    @Test
    void tryingARequiredUpdateAgainShowsTheDownloadAlone() throws Exception {
        CountDownLatch end = new CountDownLatch(1);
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

    @Test
    void aRequiredUpdateIsOfferedAgainAfterItsDownloadWasCancelled() throws Exception {
        CountDownLatch timeIsUp = new CountDownLatch(1);
        answers.add(silentAfter(RECEIVED, timeIsUp));
        String required = TEXTS.requiredHeader().formatted("2.5.0", "App");
        offer(onLinux(), Optional.of(Version.of("2.5.0")), true);
        press(TEXTS.downloadInstaller());
        goneSilent();

        press(TEXTS.cancel());
        timeIsUp.countDown();

        await(required);
        assertEquals(List.of(required), headers());
        assertEquals(List.of(TEXTS.downloadInstaller(), TEXTS.closeProgram()), buttons());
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
        return program().system(Os.WINDOWS, opened::add).alongside(alongside)
                .launch(new InstallerLaunch(command -> {
                    throw new IOException("Not in a test");
                }));
    }

    /** Opens the window that offers the release. */
    private void offer(AppUpdater.Builder program, Optional<Version> minimum, boolean enforce) throws Exception {
        String sha256 = HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(FILE));
        Release release = new Release(Version.of("2.5.0"), "App 2.5.0", "- Faster",
                Optional.of(URI.create("https://github.com/o/a/releases/tag/v2.5.0")),
                new Release.Installer("App-setup.exe", URI.create("https://github.com/o/a/releases/download/x/App-setup.exe"),
                        FILE.length, Optional.of(sha256)), false, minimum);
        prompt = UpdatePrompt.create(program.source(() -> Optional.of(release)).build(), null).language("en")
                .enforceRequired(enforce).onExit(() -> { });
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

    // ---------------------------------------------------------------------------------- the windows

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
