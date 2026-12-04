package com.hamza.updater.fx;

import com.hamza.updater.ReleaseNotes;
import com.hamza.updater.Version;
import javafx.scene.control.ScrollPane;
import javafx.scene.control.TitledPane;
import javafx.scene.layout.VBox;

import java.util.List;
import java.util.Optional;
import java.util.function.Consumer;

/**
 * What the "What's new" window shows: the program's releases one under the other, newest first, each under
 * its version with its notes drawn by {@link NotesView}. The newest are open; the older ones wait folded
 * until somebody opens them.
 */
final class WhatsNewPane {

    private WhatsNewPane() {
    }

    /**
     * @param running the version this copy is, which is marked in the list; empty for a copy without one
     * @param opened  how many of the newest releases start open
     * @param open    what a pressed link does with its address
     */
    static ScrollPane of(Texts texts, List<ReleaseNotes.Note> notes, Optional<Version> running, int opened,
                         Consumer<String> open) {
        VBox list = new VBox(6);
        for (int index = 0; index < notes.size(); index++) {
            list.getChildren().add(release(texts, notes.get(index), running, index < opened, open));
        }
        ScrollPane scroll = new ScrollPane(list);
        scroll.setFitToWidth(true);
        scroll.setHbarPolicy(ScrollPane.ScrollBarPolicy.NEVER);
        scroll.setPrefViewportWidth(520);
        scroll.setPrefViewportHeight(380);
        return scroll;
    }

    private static TitledPane release(Texts texts, ReleaseNotes.Note note, Optional<Version> running, boolean opened,
                                      Consumer<String> open) {
        boolean current = running.filter(note.version()::equals).isPresent();
        TitledPane release = new TitledPane();
        release.setText((current ? texts.currentVersion() : texts.version()).formatted(note.version()));
        // Folding with no animation: the list is read, not watched.
        release.setAnimated(false);
        release.setExpanded(opened);
        if (opened) {
            release.setContent(NotesView.column(note.text(), open));
        } else {
            // A program may carry years of releases: a release's notes are drawn when somebody opens it.
            release.expandedProperty().addListener((property, was, expanded) -> {
                if (expanded && release.getContent() == null) {
                    release.setContent(NotesView.column(note.text(), open));
                }
            });
        }
        return release;
    }
}
