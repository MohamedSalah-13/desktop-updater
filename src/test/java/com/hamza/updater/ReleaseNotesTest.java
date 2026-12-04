package com.hamza.updater;

import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.URL;
import java.net.URLClassLoader;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.jar.JarEntry;
import java.util.jar.JarOutputStream;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

/** The notes a program carries for its own releases: which files are notes, their order, and where they are read from. */
class ReleaseNotesTest {

    /** A class to stand for a program's: its bytes are copied to wherever a test wants the program to be. */
    static final class Program {
    }

    private static final String PROGRAM_FILE = Program.class.getName().replace('.', '/') + ".class";

    @TempDir
    Path folder;

    private static List<String> versions(List<ReleaseNotes.Note> notes) {
        return notes.stream().map(note -> note.version().toString()).toList();
    }

    private static ReleaseNotes notes(String... versions) {
        Map<String, String> files = new LinkedHashMap<>();
        for (String version : versions) {
            files.put("v" + version + ".md", "What " + version + " brings");
        }
        return ReleaseNotes.of(files);
    }

    @Test
    void filesNamedByAVersionAreReadNewestFirst() {
        ReleaseNotes notes = ReleaseNotes.of(Map.of(
                "v2.5.0.md", "five", "v2.10.0.md", "ten", "v2.9.1.md", "nine", "README.md", "not a release",
                "notes.txt", "nor this"));

        assertEquals(List.of("2.10.0", "2.9.1", "2.5.0"), versions(notes.all()));
        assertEquals("nine", notes.of(Version.of("2.9.1")).orElseThrow().text());
        assertEquals(Optional.empty(), notes.of(Version.of("3.0.0")));
        assertFalse(notes.isEmpty());
    }

    @Test
    void aFileNameSaysItsVersion() {
        assertEquals(Optional.of(Version.of("2.5.0")), ReleaseNotes.versionOf("v2.5.0.md"));
        assertEquals(Optional.of(Version.of("2.5.0")), ReleaseNotes.versionOf("2.5.0.MD"));
        assertEquals(Optional.of(Version.of("2.5.0")), ReleaseNotes.versionOf("docs\\release-notes\\v2.5.0.md"));
        assertEquals(Optional.of(Version.of("2.5.0")), ReleaseNotes.versionOf("v2.5.0"));
        assertEquals(Optional.of(Version.of("2.5.0-beta.1")), ReleaseNotes.versionOf("v2.5.0-beta.1.md"));
        assertEquals(Optional.empty(), ReleaseNotes.versionOf("README.md"));
        assertEquals(Optional.empty(), ReleaseNotes.versionOf(null));
    }

    @Test
    void whatIsNotForThePersonIsTakenOut() {
        ReleaseNotes notes = ReleaseNotes.of(Map.of(
                "v2.5.0.md", "﻿## New\n\n<!-- update: required -->\n- Faster\n\n"));

        String text = notes.all().get(0).text();
        assertTrue(text.startsWith("## New"), "the mark an editor on Windows writes first is not part of the heading");
        assertFalse(text.contains("<!--"), "a comment is for the program");
        assertTrue(text.endsWith("- Faster"));
    }

    @Test
    void aFileWithNothingToReadIsNoRelease() {
        Map<String, String> files = new LinkedHashMap<>();
        files.put("v2.5.0.md", "   \n");
        files.put("v2.6.0.md", "<!-- update: required -->");
        files.put("v2.7.0.md", null);

        assertTrue(ReleaseNotes.of(files).isEmpty());
        assertTrue(ReleaseNotes.none().all().isEmpty());
    }

    @Test
    void twoFilesSayingOneVersionKeepTheSameOneEveryTime() {
        Map<String, String> files = new LinkedHashMap<>();
        files.put("v2.5.md", "the short name");
        files.put("v2.5.0.md", "the full name");

        ReleaseNotes notes = ReleaseNotes.of(files);

        assertEquals(List.of("2.5.0"), versions(notes.all()));
        assertEquals("the full name", notes.all().get(0).text(), "the first by name, however the files were handed over");
    }

    @Test
    void betweenIsWhatAnUpdateBrought() {
        ReleaseNotes notes = notes("2.3.0", "2.4.0", "2.5.0", "2.6.0");

        assertEquals(List.of("2.5.0", "2.4.0"), versions(notes.between(Version.of("2.3.0"), Version.of("2.5.0"))));
        assertEquals(List.of(), versions(notes.between(Version.of("2.5.0"), Version.of("2.5.0"))));
        assertEquals(List.of("2.4.0"), versions(notes.between(Version.of("2.3.5"), Version.of("2.4.9"))),
                "the versions asked about need no notes of their own");
    }

    @Test
    void aReleaseWrittenAheadIsNotToldByAnOlderCopy() {
        ReleaseNotes notes = notes("2.4.0", "2.5.0", "2.6.0");

        assertEquals(List.of("2.5.0", "2.4.0"), versions(notes.upTo(Version.of("2.5.0"))));
    }

    @Test
    void theNotesAreReadFromTheProgramsClassesFolder() throws Exception {
        Path classes = Files.createDirectories(folder.resolve("classes"));
        copyProgramInto(classes);
        Path notes = Files.createDirectories(classes.resolve("release-notes"));
        Files.writeString(notes.resolve("v1.0.0.md"), "First release");
        Files.writeString(notes.resolve("v1.1.0.md"), "- عربي يُقرأ كما كُتب", StandardCharsets.UTF_8);
        Files.writeString(notes.resolve("README.md"), "How notes are written");
        Files.writeString(Files.createDirectories(notes.resolve("drafts")).resolve("v9.0.0.md"), "Not yet");

        try (URLClassLoader loader = new URLClassLoader(new URL[]{classes.toUri().toURL()}, null)) {
            ReleaseNotes read = ReleaseNotes.bundledWith(loader.loadClass(Program.class.getName()));

            assertEquals(List.of("1.1.0", "1.0.0"), versions(read.all()));
            assertEquals("- عربي يُقرأ كما كُتب", read.all().get(0).text());
        }
    }

    @Test
    void theNotesAreReadFromTheProgramsJar() throws Exception {
        // No entries for the folders themselves: a jar need not have them, and the notes are found all the same.
        Path jar = jar("program.jar", true, Map.of(
                "release-notes/v2.0.0.md", "Two",
                "release-notes/v2.1.0.md", "Two point one",
                "release-notes/README.md", "How notes are written",
                "release-notes/drafts/v9.0.0.md", "Not yet",
                "other/v3.0.0.md", "Another folder"));

        try (URLClassLoader loader = new URLClassLoader(new URL[]{jar.toUri().toURL()}, null)) {
            Class<?> program = loader.loadClass(Program.class.getName());

            assertEquals(List.of("2.1.0", "2.0.0"), versions(ReleaseNotes.bundledWith(program).all()));
            assertEquals(List.of("3.0.0"), versions(ReleaseNotes.bundledWith(program, "/other/").all()));
        }
    }

    @Test
    void aLibrarysNotesAreNotThePrograms() throws Exception {
        Path program = jar("program.jar", true, Map.of("settings.properties", "a=b"));
        Path library = jar("library.jar", false, Map.of("release-notes/v7.0.0.md", "The library's own release"));

        try (URLClassLoader loader = new URLClassLoader(
                new URL[]{program.toUri().toURL(), library.toUri().toURL()}, null)) {
            assertTrue(ReleaseNotes.bundledWith(loader.loadClass(Program.class.getName())).isEmpty());
        }
    }

    @Test
    void aProgramWithoutNotesHasNone() {
        // A class of the JDK: no jar of its own, and nothing called release-notes anywhere near it.
        assertTrue(ReleaseNotes.bundledWith(String.class).isEmpty());
        assertTrue(ReleaseNotes.bundledWith(Program.class, "no-such-folder").isEmpty());
    }

    private static byte[] programBytes() throws IOException {
        try (InputStream in = Program.class.getClassLoader().getResourceAsStream(PROGRAM_FILE)) {
            return in.readAllBytes();
        }
    }

    private static void copyProgramInto(Path classes) throws IOException {
        Path file = classes.resolve(PROGRAM_FILE);
        Files.createDirectories(file.getParent());
        Files.write(file, programBytes());
    }

    private Path jar(String name, boolean withProgram, Map<String, String> files) throws IOException {
        Path jar = folder.resolve(name);
        try (OutputStream out = Files.newOutputStream(jar); JarOutputStream entries = new JarOutputStream(out)) {
            if (withProgram) {
                entries.putNextEntry(new JarEntry(PROGRAM_FILE));
                entries.write(programBytes());
                entries.closeEntry();
            }
            for (Map.Entry<String, String> file : files.entrySet()) {
                entries.putNextEntry(new JarEntry(file.getKey()));
                entries.write(file.getValue().getBytes(StandardCharsets.UTF_8));
                entries.closeEntry();
            }
        }
        return jar;
    }
}
