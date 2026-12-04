package com.hamza.updater.fx;

import com.hamza.updater.ReleaseNotes;
import com.hamza.updater.Version;
import javafx.application.Platform;

import java.util.List;

/**
 * An update this run is the first since, handed to {@link UpdatePrompt#onUpdated} so that the program says
 * it its own way - a line in a side bar, a notice in its bell - instead of a window when it opens.
 *
 * <pre>{@code
 * updates.onUpdated(news -> {
 *     card.setText("Updated to version " + news.version());
 *     readButton.setOnAction(e -> news.show());
 *     card.setVisible(true);
 * });
 * }</pre>
 *
 * <p>Every method is called on the JavaFX thread.
 */
public final class WhatsNew {

    private final UpdatePrompt prompt;
    private final Version previous;
    private final Version version;
    private final List<ReleaseNotes.Note> notes;

    WhatsNew(UpdatePrompt prompt, Version previous, Version version, List<ReleaseNotes.Note> notes) {
        this.prompt = prompt;
        this.previous = previous;
        this.version = version;
        this.notes = List.copyOf(notes);
    }

    /** The version the program is now. */
    public Version version() {
        return version;
    }

    /** The version this copy ran before the update. */
    public Version previous() {
        return previous;
    }

    /**
     * What came after {@link #previous} and up to {@link #version}, newest first: an update over several
     * releases brings all of them. Empty for a program that carries no notes for them.
     */
    public List<ReleaseNotes.Note> notes() {
        return notes;
    }

    /**
     * Opens the "What's new" window on these releases. Nothing happens when there are no notes to show.
     *
     * <p>Returns at once: the window opens once the event that asked for it - a button's action - is over.
     */
    public void show() {
        Platform.runLater(() -> prompt.showNews(this));
    }

    @Override
    public String toString() {
        return "WhatsNew[" + previous + " -> " + version + ", " + notes.size() + " notes]";
    }
}
