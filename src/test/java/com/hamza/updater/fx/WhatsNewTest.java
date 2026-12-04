package com.hamza.updater.fx;

import com.hamza.updater.AppUpdater;
import com.hamza.updater.ReleaseNotes;
import com.hamza.updater.Version;
import javafx.application.Platform;
import javafx.scene.Node;
import javafx.scene.control.ScrollPane;
import javafx.scene.control.TitledPane;
import javafx.scene.layout.VBox;
import javafx.stage.Stage;
import javafx.stage.Window;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.concurrent.BlockingQueue;
import java.util.concurrent.Callable;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.junit.jupiter.api.Assumptions.assumeTrue;

/** The first run after an update tells what it brought, once; "What's new" lists the program's releases. */
class WhatsNewTest {

    private static boolean toolkit;

    @TempDir
    Path folder;

    private UpdatePrompt prompt;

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

    @AfterEach
    void stopLooking() throws Exception {
        if (prompt != null) {
            prompt.stop();
        }
        if (toolkit) {
            onFx(() -> {
                for (Window window : List.copyOf(Window.getWindows())) {
                    window.hide();
                }
                return null;
            });
        }
    }

    private static ReleaseNotes notes(String... versions) {
        Map<String, String> files = new LinkedHashMap<>();
        for (String version : versions) {
            files.put("v" + version + ".md", "## New in " + version + "\n- Faster");
        }
        return ReleaseNotes.of(files);
    }

    private AppUpdater updater(String current, ReleaseNotes notes) {
        return AppUpdater.builder("App").currentVersion(current).source(Optional::empty).folder(folder)
                .releaseNotes(notes).build();
    }

    /** A copy of this version ran here before, and closed. */
    private void ranBefore(String version) {
        updater(version, ReleaseNotes.none()).rememberRun();
    }

    private static <T> T onFx(Callable<T> work) throws Exception {
        CompletableFuture<T> result = new CompletableFuture<>();
        Platform.runLater(() -> {
            try {
                result.complete(work.call());
            } catch (Exception failure) {
                result.completeExceptionally(failure);
            }
        });
        return result.get(10, TimeUnit.SECONDS);
    }

    private static List<String> windowTitles() throws Exception {
        return onFx(() -> Window.getWindows().stream().filter(Window::isShowing)
                .map(window -> window instanceof Stage stage ? String.valueOf(stage.getTitle()) : "")
                .toList());
    }

    private static boolean newsShown() throws Exception {
        return windowTitles().contains(Texts.ENGLISH.newsTitle());
    }

    @Test
    void anUpdateIsHandedToTheProgramOnceWithWhatItBrought() throws Exception {
        assumeTrue(toolkit, "needs a display for JavaFX");
        ranBefore("2.4.0");
        ReleaseNotes notes = notes("2.4.0", "2.5.0", "2.6.0", "2.7.0");
        BlockingQueue<WhatsNew> told = new LinkedBlockingQueue<>();
        prompt = UpdatePrompt.create(updater("2.6.0", notes), null).language("en").onUpdated(told::add).start();

        WhatsNew news = told.poll(10, TimeUnit.SECONDS);
        assertNotNull(news);
        assertEquals(Version.of("2.4.0"), news.previous());
        assertEquals(Version.of("2.6.0"), news.version());
        assertEquals(List.of(Version.of("2.6.0"), Version.of("2.5.0")),
                news.notes().stream().map(ReleaseNotes.Note::version).toList(),
                "what came after the version that ran, up to this one, newest first");
        assertTrue(windowTitles().isEmpty(), "the program says it; no window when it opens");
        prompt.stop();

        // The next start of the same version: the update is no longer news.
        BlockingQueue<WhatsNew> again = new LinkedBlockingQueue<>();
        prompt = UpdatePrompt.create(updater("2.6.0", notes), null).onUpdated(again::add).start();
        assertNull(again.poll(1, TimeUnit.SECONDS));
    }

    @Test
    void aFirstRunTellsNothingAndIsWhereTheNextUpdateStartsFrom() throws Exception {
        assumeTrue(toolkit, "needs a display for JavaFX");
        BlockingQueue<WhatsNew> told = new LinkedBlockingQueue<>();
        prompt = UpdatePrompt.create(updater("2.6.0", notes("2.5.0", "2.6.0")), null).onUpdated(told::add).start();

        assertNull(told.poll(1, TimeUnit.SECONDS), "nobody ran anything before it");
        assertTrue(windowTitles().isEmpty());
        assertEquals(Optional.of(Version.of("2.6.0")), updater("2.7.0", ReleaseNotes.none()).updatedFrom());
    }

    @Test
    void anUpdateTheProgramCarriesNoNotesForIsStillHandedOver() throws Exception {
        assumeTrue(toolkit, "needs a display for JavaFX");
        ranBefore("2.4.0");
        BlockingQueue<WhatsNew> told = new LinkedBlockingQueue<>();
        prompt = UpdatePrompt.create(updater("2.5.0", ReleaseNotes.none()), null).onUpdated(told::add).start();

        WhatsNew news = told.poll(10, TimeUnit.SECONDS);
        assertNotNull(news);
        assertTrue(news.notes().isEmpty());
        // Nothing to show: asking for the window opens none.
        onFx(() -> {
            news.show();
            return null;
        });
        assertFalse(waitFor(WhatsNewTest::newsShown, 1), "a window with nothing in it helps nobody");
    }

    @Test
    void withoutNotesAnUpdateOpensNothingByItself() throws Exception {
        assumeTrue(toolkit, "needs a display for JavaFX");
        ranBefore("2.4.0");
        prompt = UpdatePrompt.create(updater("2.5.0", ReleaseNotes.none()), null).language("en").start();

        assertFalse(waitFor(WhatsNewTest::newsShown, 1));
        assertEquals(Optional.empty(), updater("2.5.0", ReleaseNotes.none()).updatedFrom(), "and it is told all the same");
    }

    @Test
    void anUpdateOpensWhatsNewByItselfOnce() throws Exception {
        assumeTrue(toolkit, "needs a display for JavaFX");
        ranBefore("2.4.0");
        ReleaseNotes notes = notes("2.4.0", "2.5.0");
        prompt = UpdatePrompt.create(updater("2.5.0", notes), null).language("en").start();

        assertTrue(waitFor(WhatsNewTest::newsShown, 10), "the first run after the update says what is new");
        prompt.stop();
        onFx(() -> {
            List.copyOf(Window.getWindows()).forEach(Window::hide);
            return null;
        });

        prompt = UpdatePrompt.create(updater("2.5.0", notes), null).language("en").start();
        assertFalse(waitFor(WhatsNewTest::newsShown, 1), "the second run has nothing new to say");
    }

    @Test
    void whatsNewListsTheReleasesWhenAsked() throws Exception {
        assumeTrue(toolkit, "needs a display for JavaFX");
        prompt = UpdatePrompt.create(updater("2.5.0", notes("2.4.0", "2.5.0")), null).language("en");

        onFx(() -> {
            prompt.whatsNew();
            // Asked twice: one window, not two.
            prompt.whatsNew();
            return null;
        });

        assertEquals(List.of(Texts.ENGLISH.newsTitle()), windowTitles());
    }

    @Test
    void theReleasesAreListedNewestFirstWithTheRunningOneMarked() throws Exception {
        assumeTrue(toolkit, "needs a display for JavaFX");
        List<ReleaseNotes.Note> notes = notes("2.3.0", "2.4.0", "2.5.0").all();

        // Built and read on the JavaFX thread, in no window.
        List<TitledPane> releases = onFx(() -> releases(
                WhatsNewPane.of(Texts.ENGLISH, notes, Optional.of(Version.of("2.5.0")), 1, address -> { })));

        assertEquals(List.of("Version 2.5.0 (this one)", "Version 2.4.0", "Version 2.3.0"),
                releases.stream().map(TitledPane::getText).toList());
        assertEquals(List.of(true, false, false), releases.stream().map(TitledPane::isExpanded).toList());
        assertNotNull(releases.get(0).getContent());
        assertNull(releases.get(1).getContent(), "a folded release is not drawn until somebody opens it");

        Node opened = onFx(() -> {
            releases.get(1).setExpanded(true);
            return releases.get(1).getContent();
        });
        assertNotNull(opened);
    }

    @Test
    void anArabicWindowNamesTheReleasesInArabic() throws Exception {
        assumeTrue(toolkit, "needs a display for JavaFX");
        List<ReleaseNotes.Note> notes = notes("2.4.0", "2.5.0").all();

        List<TitledPane> releases = onFx(() -> releases(
                WhatsNewPane.of(Texts.ARABIC, notes, Optional.empty(), 2, address -> { })));

        assertEquals(List.of(Texts.ARABIC.version().formatted("2.5.0"), Texts.ARABIC.version().formatted("2.4.0")),
                releases.stream().map(TitledPane::getText).toList(), "a copy without a version marks none");
        assertEquals(List.of(true, true), releases.stream().map(TitledPane::isExpanded).toList());
    }

    private static List<TitledPane> releases(ScrollPane pane) {
        return ((VBox) pane.getContent()).getChildren().stream().map(TitledPane.class::cast).toList();
    }

    private interface Check {
        boolean holds() throws Exception;
    }

    private static boolean waitFor(Check check, int seconds) throws Exception {
        long until = System.nanoTime() + TimeUnit.SECONDS.toNanos(seconds);
        while (System.nanoTime() < until) {
            if (check.holds()) {
                return true;
            }
            Thread.sleep(50);
        }
        return false;
    }
}
