package com.hamza.updater.fx;

import com.hamza.updater.AppUpdater;
import com.hamza.updater.CheckResult;
import com.hamza.updater.Download;
import com.hamza.updater.Os;
import com.hamza.updater.Release;
import com.hamza.updater.ReleaseNotes;
import com.hamza.updater.Version;
import javafx.application.Platform;
import javafx.beans.value.ChangeListener;
import javafx.event.ActionEvent;
import javafx.geometry.NodeOrientation;
import javafx.scene.control.Alert;
import javafx.scene.control.ButtonBar;
import javafx.scene.control.ButtonType;
import javafx.scene.control.Dialog;
import javafx.scene.control.DialogPane;
import javafx.scene.control.Label;
import javafx.scene.control.ProgressBar;
import javafx.scene.control.ScrollPane;
import javafx.scene.layout.Priority;
import javafx.scene.layout.VBox;
import javafx.stage.Modality;
import javafx.stage.Stage;
import javafx.stage.Window;

import java.io.IOException;
import java.net.URI;
import java.nio.file.Path;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.Objects;
import java.util.Optional;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.Consumer;

/**
 * The window over {@link AppUpdater}: it looks for a release in the background, tells the person when there
 * is one, downloads it with a progress bar, and closes the program for the installer.
 *
 * <pre>{@code
 * UpdatePrompt updates = UpdatePrompt.create(updater, primaryStage)
 *         .language("ar")
 *         .start();                 // a look shortly after the start, then every six hours
 * checkItem.setOnAction(e -> updates.checkNow());   // "Check for updates" in a menu
 * }</pre>
 *
 * <p>A look the program made on its own says nothing unless there is a release, never shows one the person
 * skipped, and asks about a release once a run. A look the person asked for ({@link #checkNow}) always
 * answers. While the program's window is hidden - in the tray - the announcement waits for it to be shown.
 * A program that announces releases its own way - a card in a side bar - says so with {@link #onAvailable}.
 *
 * <p>A program that carries its releases' notes ({@link AppUpdater.Builder#releaseNotes}) also tells what is
 * new once an update is installed: the first run after it opens "What's new" on what the update brought, or
 * hands it to {@link #onUpdated}. {@link #whatsNew} lists every release, for a menu or an About window.
 *
 * <p>Every method is called on the JavaFX thread; the network is never touched on it.
 */
public final class UpdatePrompt {

    private static final Duration FIRST_LOOK = Duration.ofSeconds(8);

    /** After an update over many releases, the newest few are open and the rest wait folded. */
    private static final int OPENED_AFTER_UPDATE = 3;

    private final AppUpdater updater;
    private final Window owner;
    private Texts texts = Texts.of(Locale.getDefault().getLanguage());
    private Duration interval = Duration.ofHours(6);
    private Runnable exit = UpdatePrompt::closeProgram;
    private boolean enforce;
    private boolean ahead;
    private Consumer<Announcement> announcer;
    private Consumer<WhatsNew> newsAnnouncer;

    private ScheduledExecutorService background;
    private boolean showing;
    private boolean checking;
    private Version declined;
    private ChangeListener<Boolean> whenShown;
    private ChangeListener<Boolean> whenShownForNews;
    private Dialog<ButtonType> news;

    private UpdatePrompt(AppUpdater updater, Window owner) {
        this.updater = Objects.requireNonNull(updater);
        this.owner = owner;
    }

    /** @param owner the program's main window; null for a program without one */
    public static UpdatePrompt create(AppUpdater updater, Window owner) {
        return new UpdatePrompt(updater, owner);
    }

    /**
     * The window's language: {@code "ar"} for Arabic, anything else for English. The computer's language
     * unless said; may be called again when the program's language changes.
     */
    public UpdatePrompt language(String code) {
        this.texts = Texts.of(code);
        return this;
    }

    /** How often the program looks while it runs. Six hours unless said; call before {@link #start}. */
    public UpdatePrompt checkEvery(Duration every) {
        if (every.compareTo(Duration.ofMinutes(5)) < 0) {
            throw new IllegalArgumentException("Looking more often than every five minutes helps nobody");
        }
        this.interval = every;
        return this;
    }

    /**
     * How the program closes once the installer is waiting for it - a program with a tray icon or work to
     * save closes its own way. {@link Platform#exit()} unless said, with the process ended a few seconds
     * later whatever still runs.
     */
    public UpdatePrompt onExit(Runnable exit) {
        this.exit = Objects.requireNonNull(exit);
        return this;
    }

    /**
     * Makes a required update the only way on. A release the publisher marked required is never skippable;
     * with this, "Later" goes too: the choice is to update or to close the program. For a program an old
     * copy of which must not keep working - only the program knows whether that is so, which is why it is
     * not the default. A look that gets no answer (no connection) still lets the program run.
     */
    public UpdatePrompt enforceRequired(boolean enforce) {
        this.enforce = enforce;
        return this;
    }

    /**
     * Downloads a release the program found on its own before asking, so that the person is told "version
     * 2.5 is ready to install" and pressing the button installs at once, with no wait for a download. A
     * release the person skipped is not downloaded, and one that could not be fetched is offered the
     * ordinary way. Off unless said: it spends the person's connection - tens of megabytes - unasked.
     */
    public UpdatePrompt downloadInBackground(boolean ahead) {
        this.ahead = ahead;
        return this;
    }

    /**
     * Hands a release the program found on its own to the program instead of opening the window, so that
     * it can announce it its own way - a card in a side bar, a badge - and open the window when the person
     * asks ({@link Announcement#update}). Called on the JavaFX thread, at every look that finds a release
     * the person did not skip or put off this run. A required release opens the window as well. A look the
     * person asked for ({@link #checkNow}) still answers with the window. Call before {@link #start}.
     */
    public UpdatePrompt onAvailable(Consumer<Announcement> announcer) {
        this.announcer = Objects.requireNonNull(announcer);
        return this;
    }

    /**
     * Hands an update this run is the first since to the program instead of opening "What's new", so that
     * it can say it its own way and open the window when the person asks ({@link WhatsNew#show}). Called
     * once an update, on the JavaFX thread, shortly after {@link #start} - also for a program that carries
     * no notes for the releases the update brought. Call before {@link #start}.
     */
    public UpdatePrompt onUpdated(Consumer<WhatsNew> announcer) {
        this.newsAnnouncer = Objects.requireNonNull(announcer);
        return this;
    }

    /**
     * Starts looking: once shortly after now, then at every interval, until {@link #stop}. A first run
     * after an update also tells what the update brought.
     */
    public UpdatePrompt start() {
        Platform.runLater(this::tellOfUpdate);
        background().scheduleWithFixedDelay(this::lookQuietly, FIRST_LOOK.toMillis(), interval.toMillis(),
                TimeUnit.MILLISECONDS);
        return this;
    }

    /**
     * Opens "What's new" on every release the program carries notes for, the newest open - for a "What's
     * new" item in a menu or a button in an About window. A program that carries none is told so; ask
     * {@code updater.releaseNotes().isEmpty()} to leave the button out instead.
     */
    public void whatsNew() {
        ReleaseNotes carried = updater.releaseNotes();
        // Notes written ahead of their release are not this copy's news yet.
        List<ReleaseNotes.Note> notes = updater.currentVersion().map(carried::upTo).orElseGet(carried::all);
        if (notes.isEmpty()) {
            message(Alert.AlertType.INFORMATION, texts.noNotes(), "");
            return;
        }
        openNews(texts.historyHeader().formatted(updater.appName()), "", notes, 1);
    }

    /** Looks now and answers whatever it finds - for a "Check for updates" button. */
    public void checkNow() {
        if (showing || checking) {
            return;
        }
        checking = true;
        // A thread of its own: the background one may be busy downloading a release ahead of the question.
        Thread look = new Thread(() -> {
            CheckResult result = updater.check();
            Platform.runLater(() -> {
                checking = false;
                answer(result);
            });
        }, "update-check-now");
        look.setDaemon(true);
        look.start();
    }

    /**
     * Looks now, the way the program does on its own: it says nothing unless there is a release to offer.
     * For the moment a program learns it may be out of date - a server that refused its version, say.
     */
    public void checkQuietly() {
        background().execute(this::lookQuietly);
    }

    public void stop() {
        if (background != null) {
            background.shutdownNow();
            background = null;
        }
    }

    private ScheduledExecutorService background() {
        if (background == null) {
            background = Executors.newSingleThreadScheduledExecutor(runnable -> {
                Thread thread = new Thread(runnable, "update-check");
                thread.setDaemon(true);
                return thread;
            });
        }
        return background;
    }

    private void lookQuietly() {
        try {
            if (updater.check() instanceof CheckResult.Available available
                    && (available.required() || !updater.isSkipped(available.release().version()))) {
                boolean ready = ahead && updater.canInstall() && fetchedAhead(available.release());
                if (!Thread.currentThread().isInterrupted()) {
                    Platform.runLater(() -> announce(available, ready));
                }
            }
        } catch (RuntimeException unexpected) {
            // One look that went wrong must not end the looks after it.
        }
    }

    /**
     * Downloads the installer before anybody is asked, so that the question is "install it?" and not
     * "wait for it?". A download that does not finish is no failure: the offer then fetches what is
     * missing with the person watching.
     */
    private boolean fetchedAhead(Release release) {
        try {
            updater.download(release, Download.Progress.NONE);
            return true;
        } catch (IOException | RuntimeException notNow) {
            return false;
        }
    }

    /**
     * A release the program found on its own, on a window that is shown: once a run when it may be put
     * off, at every look when it is required.
     */
    private void announce(CheckResult.Available available, boolean ready) {
        if (showing || (!available.required() && available.release().version().equals(declined))) {
            return;
        }
        if (owner != null && !owner.isShowing()) {
            if (whenShown == null) {
                whenShown = (property, was, shown) -> {
                    if (shown) {
                        owner.showingProperty().removeListener(whenShown);
                        whenShown = null;
                        Platform.runLater(() -> announce(available, ready));
                    }
                };
                owner.showingProperty().addListener(whenShown);
            }
            return;
        }
        if (announcer != null) {
            announcer.accept(new Announcement(this, available, ready));
            if (!available.required()) {
                return;
            }
        }
        offer(available, ready);
    }

    /**
     * The first run after an update: what it brought is told once, on a window that is shown, and never on
     * a first run - nobody ran anything before it.
     */
    private void tellOfUpdate() {
        Optional<Version> before = updater.updatedFrom();
        if (before.isEmpty()) {
            // Nothing to tell, and the next update is measured from this version.
            updater.rememberRun();
            return;
        }
        if (owner != null && !owner.isShowing()) {
            if (whenShownForNews == null) {
                whenShownForNews = (property, was, shown) -> {
                    if (shown) {
                        owner.showingProperty().removeListener(whenShownForNews);
                        whenShownForNews = null;
                        Platform.runLater(this::tellOfUpdate);
                    }
                };
                owner.showingProperty().addListener(whenShownForNews);
            }
            return;
        }
        Version now = updater.currentVersion().orElseThrow();
        WhatsNew found = new WhatsNew(this, before.get(), now, updater.releaseNotes().between(before.get(), now));
        // Told from here on: the same update is not news at the next start.
        updater.rememberRun();
        if (newsAnnouncer != null) {
            newsAnnouncer.accept(found);
        } else {
            showNews(found);
        }
    }

    /** "What's new" on what an update brought; nothing for an update the program carries no notes for. */
    void showNews(WhatsNew found) {
        if (found.notes().isEmpty()) {
            return;
        }
        openNews(texts.updatedHeader().formatted(found.version(), updater.appName()),
                texts.updatedFrom().formatted(found.previous()), found.notes(),
                Math.min(found.notes().size(), OPENED_AFTER_UPDATE));
    }

    /** @param opened how many of the newest releases start open */
    private void openNews(String header, String detail, List<ReleaseNotes.Note> notes, int opened) {
        if (news != null) {
            news.close();
        }
        ButtonType close = new ButtonType(texts.close(), ButtonBar.ButtonData.CANCEL_CLOSE);
        Dialog<ButtonType> dialog = new Dialog<>();
        dialog.setTitle(texts.newsTitle());
        dialog.setHeaderText(header);
        VBox content = new VBox(8);
        if (!detail.isBlank()) {
            content.getChildren().add(wrapped(detail));
        }
        ScrollPane releases = WhatsNewPane.of(texts, notes, updater.currentVersion(), opened, UpdatePrompt::open);
        VBox.setVgrow(releases, Priority.ALWAYS);
        content.getChildren().add(releases);
        dialog.getDialogPane().setContent(content);
        dialog.getDialogPane().getButtonTypes().setAll(close);
        // Read beside the work, not instead of it: the program stays usable behind this window.
        dialog.initModality(Modality.NONE);
        dialog.setResizable(true);
        dress(dialog);
        dialog.setOnHidden(hidden -> {
            if (news == dialog) {
                news = null;
            }
        });
        news = dialog;
        dialog.show();
    }

    /** The window for a release found before, unless another one of ours is open or about to be. */
    void offerFound(CheckResult.Available available, boolean ready) {
        if (!showing && !checking) {
            offer(available, ready);
        }
    }

    private void answer(CheckResult result) {
        switch (result) {
            case CheckResult.Available available -> offer(available, false);
            case CheckResult.UpToDate upToDate ->
                    message(Alert.AlertType.INFORMATION, texts.upToDate().formatted(upToDate.current()), "");
            case CheckResult.NotInstalled notInstalled ->
                    message(Alert.AlertType.INFORMATION, texts.notInstalled(), "");
            case CheckResult.Failed failed -> message(Alert.AlertType.WARNING, texts.checkFailed(), failed.reason());
        }
    }

    /** @param ready the installer is already downloaded: the question is whether to install it */
    private void offer(CheckResult.Available available, boolean ready) {
        Release release = available.release();
        boolean installs = updater.canInstall();
        // Linux and macOS: the installer is downloaded, checked and opened; the person finishes it.
        boolean opens = updater.canOpen();
        Optional<URI> page = release.page();
        boolean required = available.required();
        boolean onlyWayOn = required && enforce;
        ButtonType update = new ButtonType(
                opens ? texts.downloadInstaller() : !installs ? texts.openPage() : ready ? texts.installNow() : texts.updateNow(),
                ButtonBar.ButtonData.OK_DONE);
        ButtonType later = new ButtonType(onlyWayOn ? texts.closeProgram() : texts.later(),
                ButtonBar.ButtonData.CANCEL_CLOSE);
        ButtonType skip = new ButtonType(texts.skip(), ButtonBar.ButtonData.LEFT);

        Alert alert = new Alert(required ? Alert.AlertType.WARNING : Alert.AlertType.INFORMATION);
        alert.setTitle(texts.title());
        alert.setHeaderText((required ? texts.requiredHeader() : ready ? texts.readyHeader() : texts.available())
                .formatted(release.version(), updater.appName()));
        VBox content = new VBox(8);
        if (required) {
            content.getChildren().add(wrapped(texts.requiredText()));
        }
        content.getChildren().add(wrapped(texts.current().formatted(available.current())));
        if (!release.notes().isBlank()) {
            content.getChildren().addAll(new Label(texts.whatsNew()), NotesView.of(release.notes(), UpdatePrompt::open));
        }
        if (installs) {
            content.getChildren().add(wrapped(texts.willRestart()));
        }
        alert.getDialogPane().setContent(content);
        // A required release cannot be skipped: the publisher said older copies must not stay.
        List<ButtonType> buttons = new ArrayList<>();
        if (installs || opens || page.isPresent()) {
            buttons.add(update);
        }
        buttons.add(later);
        if (!required) {
            buttons.add(skip);
        }
        alert.getButtonTypes().setAll(buttons);
        dress(alert);

        showing = true;
        Optional<ButtonType> chosen = alert.showAndWait();
        showing = false;
        if (chosen.isPresent() && chosen.get() == update) {
            if (installs || opens) {
                update(available, ready);
            } else {
                page.ifPresent(UpdatePrompt::open);
                if (onlyWayOn) {
                    close();
                }
            }
        } else if (onlyWayOn) {
            close();
        } else if (chosen.isPresent() && chosen.get() == skip) {
            updater.skip(release.version());
        } else {
            declined = release.version();
        }
    }

    /** Whether nothing but the update lets the program go on: the release is required and the program insists. */
    private boolean onlyWayOn(CheckResult.Available available) {
        return available.required() && enforce;
    }

    private void close() {
        stop();
        exit.run();
    }

    /** What "Update now" does, and "Try again" after a download that failed. */
    private void update(CheckResult.Available available, boolean ready) {
        List<String> others = updater.canInstall() ? updater.runningAlongside() : List.of();
        if (!others.isEmpty()) {
            // The installer could not replace files these still hold; the offer comes back once told.
            message(Alert.AlertType.WARNING, texts.closeOthers(), String.join("\n", others));
            offer(available, ready);
            return;
        }
        // Downloaded ahead or not, the same step: what is already there is checked and kept.
        download(available);
    }

    private void download(CheckResult.Available available) {
        Release release = available.release();
        ButtonType cancel = new ButtonType(texts.cancel(), ButtonBar.ButtonData.CANCEL_CLOSE);
        ProgressBar bar = new ProgressBar(ProgressBar.INDETERMINATE_PROGRESS);
        bar.setPrefWidth(380);
        Label status = new Label(" ");
        Dialog<ButtonType> dialog = new Dialog<>();
        dialog.setTitle(texts.title());
        dialog.setHeaderText(texts.downloading());
        dialog.getDialogPane().setContent(new VBox(10, bar, status));
        dialog.getDialogPane().getButtonTypes().setAll(cancel);
        dress(dialog);
        AtomicBoolean cancelled = new AtomicBoolean();
        // A main window that is hidden, as by a program that goes to its tray, takes this one with it, and
        // JavaFX does not bring it back. Shown at once and not in a turn of its own: a question the program
        // asks as it comes back then opens above this window, where it can be answered.
        ChangeListener<Boolean> withOwner = (property, was, shown) -> {
            if (shown && dialog.getResult() == null && !dialog.isShowing()) {
                dialog.show();
            }
        };

        Thread worker = new Thread(() -> {
            Path installer;
            try {
                installer = updater.download(release, (done, total) -> Platform.runLater(() -> {
                    bar.setProgress(total > 0 ? (double) done / total : ProgressBar.INDETERMINATE_PROGRESS);
                    status.setText(total > 0 ? texts.megabytes().formatted(megabytes(done), megabytes(total)) : " ");
                }));
            } catch (IOException | RuntimeException failure) {
                Platform.runLater(() -> {
                    // Whether the person cancelled is the window's to say and not the failure's: a connection may
                    // run out of time only after they closed the window, and that is no news to them.
                    if (!cancelled.get()) {
                        failed(dialog, available, texts.downloadFailed(), failure, true);
                    }
                });
                return;
            }
            // Asked where the person cancels, so that they either did by now or no longer can: nothing is
            // installed behind a closed window.
            boolean goesOn = CompletableFuture.supplyAsync(() -> !cancelled.get() && hold(dialog, bar),
                    Platform::runLater).join();
            if (!goesOn) {
                return;
            }
            if (!updater.canInstall()) {
                boolean opened;
                try {
                    updater.open(installer);
                    opened = true;
                } catch (IOException | RuntimeException | Error noHandler) {
                    opened = false;
                }
                boolean worked = opened;
                Platform.runLater(() -> handedOver(dialog, available, installer, worked));
                return;
            }
            try {
                updater.install(installer);
            } catch (IOException | RuntimeException | Error failure) {
                // An Error as well: the window cannot be closed now, and would lie over the program for good.
                Platform.runLater(() -> failed(dialog, available, texts.installFailed(), failure, false));
                return;
            }
            Platform.runLater(() -> {
                letGo(dialog);
                close();
            });
        }, "update-download");
        worker.setDaemon(true);

        Runnable stop = () -> {
            cancelled.set(true);
            worker.interrupt();
        };
        dialog.getDialogPane().lookupButton(cancel).addEventFilter(ActionEvent.ACTION, pressed -> stop.run());
        dialog.setOnCloseRequest(closing -> stop.run());
        // Said when the window is closed for good, and not when it is hidden with its owner.
        dialog.setOnHidden(closed -> {
            showing = false;
            if (owner != null) {
                owner.showingProperty().removeListener(withOwner);
            }
            // Cancelling does not get a person past an update that is the only way on. It is offered now and
            // not when the worker ends: a read that waits on the network does not for up to a minute.
            if (cancelled.get() && onlyWayOn(available)) {
                Platform.runLater(() -> offerFound(available, false));
            }
        });
        if (owner != null) {
            owner.showingProperty().addListener(withOwner);
        }
        showing = true;
        dialog.show();
        worker.start();
    }

    /**
     * The download has ended and its installer is about to start: from here on the window cannot be closed.
     * JavaFX lets the X and Escape close one that has a button for cancelling, also when that is disabled.
     *
     * @return true, for the worker that asked
     */
    private boolean hold(Dialog<ButtonType> progress, ProgressBar bar) {
        progress.getDialogPane().getButtonTypes().clear();
        if (updater.canInstall()) {
            progress.setHeaderText(texts.starting());
            bar.setProgress(ProgressBar.INDETERMINATE_PROGRESS);
        }
        return true;
    }

    /**
     * The installer waits, and the program is about to be asked to close. That may take it a while, and the
     * window stays until it has. But the program may also ask about unsaved work, and stay: the person can
     * close the window again from before it asks, since the question may be in the main window, which this one
     * blocks. Hidden with the main window, it is not brought back: it would come over that question.
     */
    private void letGo(Dialog<ButtonType> progress) {
        if (!progress.isShowing()) {
            dismiss(progress);
            return;
        }
        progress.setOnCloseRequest(null);
        progress.getDialogPane().getButtonTypes().setAll(new ButtonType(texts.close(), ButtonBar.ButtonData.CANCEL_CLOSE));
        progress.showingProperty().addListener((property, was, shown) -> {
            if (!shown && progress.getResult() == null) {
                dismiss(progress);
            }
        });
    }

    /** Closes the window of a download that is over; nobody cancelled it. */
    private static void dismiss(Dialog<ButtonType> progress) {
        progress.setOnCloseRequest(null);
        // Closes it as well. Without an answer JavaFX does not close a window that has no button for it.
        progress.setResult(ButtonType.CLOSE);
    }

    /**
     * Linux and macOS: the installer is downloaded and the system was asked to open it. The person is told
     * where it is either way - a system with nothing to open it with still has the file.
     */
    private void handedOver(Dialog<ButtonType> progress, CheckResult.Available available, Path installer,
                            boolean opened) {
        dismiss(progress);
        // A path reads left to right, in an Arabic window too.
        message(Alert.AlertType.INFORMATION, opened ? texts.openedInstaller() : texts.openFailed(),
                "‪" + installer + "‬");
        // Asked and answered: the same release is not offered again while this copy keeps running.
        declined = available.release().version();
        if (onlyWayOn(available)) {
            close();
        }
    }

    /** @param again whether to offer trying again: a download goes on from where it stopped */
    private void failed(Dialog<ButtonType> progress, CheckResult.Available available, String what,
                        Throwable failure, boolean again) {
        Release release = available.release();
        dismiss(progress);
        ButtonType retry = new ButtonType(texts.retry(), ButtonBar.ButtonData.OK_DONE);
        ButtonType open = new ButtonType(texts.openPage(), again ? ButtonBar.ButtonData.LEFT : ButtonBar.ButtonData.OK_DONE);
        ButtonType close = new ButtonType(texts.cancel(), ButtonBar.ButtonData.CANCEL_CLOSE);
        List<ButtonType> buttons = new ArrayList<>();
        if (again) {
            buttons.add(retry);
        }
        if (release.page().isPresent()) {
            buttons.add(open);
        }
        buttons.add(close);
        Alert alert = new Alert(Alert.AlertType.ERROR);
        alert.setTitle(texts.title());
        alert.setHeaderText(what);
        alert.getDialogPane().setContent(wrapped(String.valueOf(failure.getMessage())));
        alert.getButtonTypes().setAll(buttons);
        dress(alert);
        showing = true;
        Optional<ButtonType> chosen = alert.showAndWait();
        showing = false;
        if (chosen.isPresent() && chosen.get() == retry) {
            update(available, false);
            return;
        }
        if (chosen.isPresent() && chosen.get() == open) {
            release.page().ifPresent(UpdatePrompt::open);
        }
        if (onlyWayOn(available)) {
            offer(available, false);
        }
    }

    private void message(Alert.AlertType type, String text, String detail) {
        Alert alert = new Alert(type);
        alert.setTitle(texts.title());
        alert.setHeaderText(text);
        alert.getDialogPane().setContent(detail.isBlank() ? null : wrapped(detail));
        // In the window's language, not the computer's.
        alert.getButtonTypes().setAll(new ButtonType(texts.ok(), ButtonBar.ButtonData.OK_DONE));
        dress(alert);
        showing = true;
        alert.showAndWait();
        showing = false;
    }

    /** The owner's window, style sheets, icons and reading direction on a dialog of ours. */
    private void dress(Dialog<?> dialog) {
        DialogPane pane = dialog.getDialogPane();
        pane.setNodeOrientation(texts.rightToLeft() ? NodeOrientation.RIGHT_TO_LEFT : NodeOrientation.LEFT_TO_RIGHT);
        if (owner == null) {
            return;
        }
        if (owner.isShowing()) {
            dialog.initOwner(owner);
        }
        if (owner.getScene() != null) {
            pane.getStylesheets().addAll(owner.getScene().getStylesheets());
        }
        if (owner instanceof Stage stage && pane.getScene() != null && pane.getScene().getWindow() instanceof Stage own) {
            own.getIcons().addAll(stage.getIcons());
        }
    }

    private static Label wrapped(String text) {
        Label label = new Label(text);
        label.setWrapText(true);
        label.setMaxWidth(440);
        return label;
    }

    private static String megabytes(long bytes) {
        return String.format(Locale.ROOT, "%.1f", bytes / (1024.0 * 1024.0));
    }

    /** A link in the release's notes. */
    private static void open(String address) {
        try {
            open(URI.create(address));
        } catch (IllegalArgumentException notAnAddress) {
            // A link that leads nowhere is left alone.
        }
    }

    /** Opens a web page in the person's browser. HTTPS only: the address came from the release. */
    static void open(URI page) {
        if (!"https".equalsIgnoreCase(page.getScheme())) {
            return;
        }
        Os os = Os.current();
        List<String> command = os == Os.WINDOWS
                ? List.of("rundll32", "url.dll,FileProtocolHandler", page.toString())
                : List.of(os == Os.MAC ? "open" : "xdg-open", page.toString());
        try {
            new ProcessBuilder(command)
                    .redirectOutput(ProcessBuilder.Redirect.DISCARD)
                    .redirectError(ProcessBuilder.Redirect.DISCARD)
                    .start();
        } catch (IOException noBrowser) {
            // Nothing to open it with; the person still has the version number.
        }
    }

    private static void closeProgram() {
        Thread guard = new Thread(() -> {
            try {
                Thread.sleep(5_000);
            } catch (InterruptedException stopped) {
                return;
            }
            System.exit(0);
        }, "update-exit");
        guard.setDaemon(true);
        guard.start();
        Platform.exit();
    }
}
