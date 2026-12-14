package com.hamza.updater;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;

/** Removes the folders a test ran programs in. */
final class TestFolders {

    private TestFolders() {
    }

    /**
     * Empties a test's folder. Windows keeps a folder for a moment after the program that worked in it has
     * ended, and JUnit, which tries only once, then fails a test that passed.
     */
    static void remove(Path dir) throws Exception {
        for (int i = 0; i < 100; i++) {
            List<Path> left;
            try (var listing = Files.list(dir)) {
                left = listing.toList();
            }
            if (left.isEmpty()) {
                return;
            }
            for (Path path : left) {
                try {
                    if (Files.isDirectory(path)) {
                        ZipFolder.delete(path);
                    } else {
                        Files.deleteIfExists(path);
                    }
                } catch (IOException stillHeld) {
                    // In a moment.
                }
            }
            Thread.sleep(100);
        }
    }
}
