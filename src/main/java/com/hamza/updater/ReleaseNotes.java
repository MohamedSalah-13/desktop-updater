package com.hamza.updater;

import java.io.IOException;
import java.io.InputStream;
import java.net.URI;
import java.net.URISyntaxException;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.nio.file.DirectoryStream;
import java.nio.file.FileSystems;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.CodeSource;
import java.util.ArrayList;
import java.util.Collection;
import java.util.Comparator;
import java.util.Enumeration;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Optional;
import java.util.TreeMap;
import java.util.jar.JarEntry;
import java.util.jar.JarFile;
import java.util.regex.Pattern;

/**
 * The notes of a program's own releases, which it carries with it: what "What's new" reads once an update
 * is installed, when the release is no longer something to fetch.
 *
 * <p>They are the files a publisher already writes for the release script, {@code docs/release-notes/v2.5.0.md}:
 * one file a release, named by its version, holding the Markdown customers read. The build copies them into
 * the program's jar under {@value #FOLDER}, and the program hands them over:
 *
 * <pre>{@code
 * AppUpdater updater = AppUpdater.builder("Git Backup")
 *         .source(ReleaseSource.github("owner/repository").asset("*-setup.exe"))
 *         .releaseNotes(ReleaseNotes.bundledWith(Main.class))
 *         .build();
 * }</pre>
 *
 * <p>A file whose name is not a version is passed over, and so is one with nothing in it. Nothing here
 * throws: a program whose notes cannot be read has none.
 */
public final class ReleaseNotes {

    /** The folder of the program's jar the notes are looked for in. */
    public static final String FOLDER = "release-notes";

    private static final Pattern HTML_COMMENT = Pattern.compile("<!--.*?-->", Pattern.DOTALL);
    private static final String EXTENSION = ".md";
    private static final ReleaseNotes NONE = new ReleaseNotes(List.of());

    /**
     * One release's notes.
     *
     * @param text what changed, in Markdown as the publisher wrote it, with HTML comments taken out
     */
    public record Note(Version version, String text) {
    }

    private final List<Note> notes;

    private ReleaseNotes(List<Note> newestFirst) {
        this.notes = newestFirst;
    }

    /** A program that carries no notes. */
    public static ReleaseNotes none() {
        return NONE;
    }

    /**
     * The notes of files a program read itself.
     *
     * @param files a file's name ({@code v2.5.0.md}, or the version alone) and its text
     */
    public static ReleaseNotes of(Map<String, String> files) {
        // By name, so that of two files saying one version - v2.5.md and v2.5.0.md - the same one is always kept.
        Map<Version, Note> byVersion = new LinkedHashMap<>();
        for (Map.Entry<String, String> file : new TreeMap<>(files).entrySet()) {
            Optional<Version> version = versionOf(file.getKey());
            String text = clean(file.getValue());
            if (version.isPresent() && !text.isEmpty()) {
                byVersion.putIfAbsent(version.get(), new Note(version.get(), text));
            }
        }
        return of(byVersion.values());
    }

    private static ReleaseNotes of(Collection<Note> notes) {
        if (notes.isEmpty()) {
            return NONE;
        }
        List<Note> newestFirst = new ArrayList<>(notes);
        newestFirst.sort(Comparator.comparing(Note::version).reversed());
        return new ReleaseNotes(List.copyOf(newestFirst));
    }

    /** The notes in the folder {@value #FOLDER} of the jar, or the classes folder, a class of the program is in. */
    public static ReleaseNotes bundledWith(Class<?> program) {
        return bundledWith(program, FOLDER);
    }

    /**
     * The notes in a folder of the jar, or the classes folder, a class of the program is in. Only that jar
     * is read: a library on the class path that carries notes of its own is not the program's.
     *
     * @param folder the folder's path inside the jar, such as {@code release-notes}
     */
    public static ReleaseNotes bundledWith(Class<?> program, String folder) {
        String inside = folder.replace('\\', '/').replaceAll("^/+|/+$", "");
        Map<String, String> files = new TreeMap<>();
        try {
            readBesideClasses(program, inside, files);
            if (files.isEmpty()) {
                readFromRuntimeImage(program, inside, files);
            }
            if (files.isEmpty()) {
                readThroughClassLoader(program, inside, files);
            }
        } catch (IOException | RuntimeException unreadable) {
            // A program whose notes cannot be read has none; the update itself is not touched by it.
        }
        return of(files);
    }

    /** Every release with notes, newest first. */
    public List<Note> all() {
        return notes;
    }

    public boolean isEmpty() {
        return notes.isEmpty();
    }

    /** The notes of one release, when the program carries them. */
    public Optional<Note> of(Version version) {
        return notes.stream().filter(note -> note.version().equals(version)).findFirst();
    }

    /**
     * The releases up to a version, newest first. Notes are often written ahead of the release they describe,
     * and a copy does not tell of a release it is not yet.
     */
    public List<Note> upTo(Version running) {
        return notes.stream().filter(note -> note.version().compareTo(running) <= 0).toList();
    }

    /**
     * What came after one version and up to another, newest first: what somebody who ran {@code after} and
     * now runs {@code upTo} has not read.
     */
    public List<Note> between(Version after, Version upTo) {
        return notes.stream()
                .filter(note -> note.version().compareTo(after) > 0 && note.version().compareTo(upTo) <= 0)
                .toList();
    }

    @Override
    public String toString() {
        return "ReleaseNotes" + notes.stream().map(Note::version).toList();
    }

    /** {@code v2.5.0.md}, {@code 2.5.0.md} and {@code v2.5.0} all say 2.5.0; {@code README.md} says nothing. */
    static Optional<Version> versionOf(String fileName) {
        if (fileName == null) {
            return Optional.empty();
        }
        String name = fileName.replace('\\', '/');
        name = name.substring(name.lastIndexOf('/') + 1);
        if (name.toLowerCase(Locale.ROOT).endsWith(EXTENSION)) {
            name = name.substring(0, name.length() - EXTENSION.length());
        }
        return Version.parse(name);
    }

    /**
     * A file's text as a person should read it: without the mark an editor on Windows puts before the first
     * letter, and without HTML comments - {@code <!-- update: required -->} is for the program, not for them.
     */
    private static String clean(String text) {
        if (text == null) {
            return "";
        }
        String body = text.startsWith("﻿") ? text.substring(1) : text;
        return HTML_COMMENT.matcher(body).replaceAll("").strip();
    }

    private static boolean isNote(String fileName) {
        return fileName.toLowerCase(Locale.ROOT).endsWith(EXTENSION) && versionOf(fileName).isPresent();
    }

    /** The place the class was loaded from: a folder of classes in an IDE, the program's jar once packaged. */
    private static void readBesideClasses(Class<?> program, String folder, Map<String, String> into)
            throws IOException {
        CodeSource source = program.getProtectionDomain().getCodeSource();
        if (source == null || source.getLocation() == null) {
            return;
        }
        Path place;
        try {
            place = Path.of(source.getLocation().toURI());
        } catch (URISyntaxException | RuntimeException notAFile) {
            return;
        }
        if (Files.isDirectory(place)) {
            readFolder(place.resolve(folder), into);
        } else if (Files.isRegularFile(place)) {
            readJar(place, folder, into);
        }
    }

    /** A program linked into its own Java runtime has no jar: its files are in the runtime's image. */
    private static void readFromRuntimeImage(Class<?> program, String folder, Map<String, String> into)
            throws IOException {
        Module module = program.getModule();
        if (!module.isNamed()) {
            return;
        }
        readFolder(FileSystems.getFileSystem(URI.create("jrt:/")).getPath("modules", module.getName(), folder), into);
    }

    /**
     * Last, a folder of the class path: a build that keeps resources apart from the classes, run from an IDE.
     * Never a jar - on a packaged program's class path the other jars are libraries, and their notes are
     * not the program's.
     */
    private static void readThroughClassLoader(Class<?> program, String folder, Map<String, String> into)
            throws IOException {
        ClassLoader loader = program.getClassLoader();
        Enumeration<URL> places = loader != null ? loader.getResources(folder) : ClassLoader.getSystemResources(folder);
        while (places.hasMoreElements() && into.isEmpty()) {
            URL place = places.nextElement();
            if ("file".equals(place.getProtocol())) {
                try {
                    readFolder(Path.of(place.toURI()), into);
                } catch (URISyntaxException | RuntimeException notAFolder) {
                    // Not a folder that can be listed.
                }
            }
        }
    }

    private static void readFolder(Path folder, Map<String, String> into) throws IOException {
        if (!Files.isDirectory(folder)) {
            return;
        }
        try (DirectoryStream<Path> files = Files.newDirectoryStream(folder)) {
            for (Path file : files) {
                String name = file.getFileName().toString();
                if (isNote(name) && Files.isRegularFile(file)) {
                    try {
                        into.put(name, Files.readString(file, StandardCharsets.UTF_8));
                    } catch (IOException unreadable) {
                        // One file that cannot be read does not take the others with it.
                    }
                }
            }
        }
    }

    private static void readJar(Path jarFile, String folder, Map<String, String> into) throws IOException {
        String prefix = folder + "/";
        try (JarFile jar = new JarFile(jarFile.toFile())) {
            Enumeration<JarEntry> entries = jar.entries();
            while (entries.hasMoreElements()) {
                JarEntry entry = entries.nextElement();
                String name = entry.getName();
                // Only the folder itself: a note in a folder under it belongs to something else.
                if (entry.isDirectory() || !name.startsWith(prefix) || name.indexOf('/', prefix.length()) >= 0
                        || !isNote(name)) {
                    continue;
                }
                try (InputStream in = jar.getInputStream(entry)) {
                    into.put(name.substring(prefix.length()), new String(in.readAllBytes(), StandardCharsets.UTF_8));
                } catch (IOException unreadable) {
                    // One file that cannot be read does not take the others with it.
                }
            }
        }
    }
}
