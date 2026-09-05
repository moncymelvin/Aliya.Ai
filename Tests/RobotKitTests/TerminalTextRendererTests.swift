import Foundation
import Testing
@testable import RobotKit

/// Turning a pty's rendering protocol back into a transcript.
///
/// The inputs here are real: they were captured from `zsh` running on a pty with the machine's
/// own configuration, which is the only place this problem actually shows up.
@Suite("Terminal text rendering")
struct TerminalTextRendererTests {

    @Test("A real zsh transcript comes back as the text a person would see")
    func realTranscript() {
        let raw = "e\u{8}echo MARKER && pwd\u{1B}[?2004l\r\r\nMARKER\r\n/tmp\r\n"
            + "\u{1B}[1m\u{1B}[7m%\u{1B}[27m\u{1B}[1m\u{1B}[0m      \r \r\r\u{1B}[0m\u{1B}[27m\u{1B}[24m\u{1B}[Jfs@host tmp % \u{1B}[K\u{1B}[?2004h"
        let text = TerminalTextRenderer.plainText(from: raw)
        #expect(text == "echo MARKER && pwd\nMARKER\n/tmp\nfs@host tmp %")
    }

    @Test("CRLF is one grapheme in Swift and still ends exactly one line")
    func carriageReturnLineFeed() {
        // The trap this renderer exists to avoid: iterating `Character`s sees `\r\n` as a single
        // cluster that matches neither, and every line of a transcript collapses into one.
        #expect(TerminalTextRenderer.plainText(from: "one\r\ntwo\r\nthree") == "one\ntwo\nthree")
    }

    @Test("A carriage return overwrites the line rather than starting a new one")
    func carriageReturnOverwrites() {
        // How every progress bar in the world works.
        #expect(TerminalTextRenderer.plainText(from: "50%\r100%\n") == "100%")
        // Overwriting five characters of eleven leaves the other six — which is what a real
        // terminal shows, and why erase-to-end-of-line exists.
        #expect(TerminalTextRenderer.plainText(from: "longer text\rshort\n") == "shortr text")
    }

    @Test("Erase-to-end-of-line removes the tail of the line it overwrote")
    func eraseToEndOfLine() {
        // Without this, a redrawn prompt leaves the debris of the longer one behind.
        #expect(TerminalTextRenderer.plainText(from: "longer text\rshort\u{1B}[K\n") == "short")
        #expect(TerminalTextRenderer.plainText(from: "longer text\rshort\u{1B}[0K\n") == "short")
    }

    @Test("Backspace moves the cursor back, as the shell's own redraw uses it")
    func backspace() {
        #expect(TerminalTextRenderer.plainText(from: "e\u{8}echo hi\n") == "echo hi")
        #expect(TerminalTextRenderer.plainText(from: "abc\u{8}\u{8}XY\n") == "aXY")
    }

    @Test("Colour, cursor movement and bracketed paste leave no trace")
    func escapeSequencesAreRemoved() {
        #expect(TerminalTextRenderer.plainText(from: "\u{1B}[31mred\u{1B}[0m\n") == "red")
        #expect(TerminalTextRenderer.plainText(from: "\u{1B}[?2004ha\u{1B}[?2004l\n") == "a")
        #expect(TerminalTextRenderer.plainText(from: "\u{1B}[2J\u{1B}[Hcleared\n") == "cleared")
    }

    @Test("Cursor movement within the line is applied, not ignored")
    func cursorMovement() {
        // zsh redraws the line as you type, moving the cursor rather than reprinting. Ignoring
        // these makes the echoed command come back with its letters transposed — it reads as
        // corruption, and it was.
        #expect(TerminalTextRenderer.plainText(from: "abcd\u{1B}[2DXY\n") == "abXY")
        #expect(TerminalTextRenderer.plainText(from: "ab\u{1B}[2Ce\n") == "ab  e")
        #expect(TerminalTextRenderer.plainText(from: "abcdef\u{1B}[3GZ\n") == "abZdef")
    }

    @Test("An OSC title sequence is removed, however it terminates")
    func operatingSystemCommands() {
        #expect(TerminalTextRenderer.plainText(from: "\u{1B}]0;a title\u{7}text\n") == "text")
        #expect(TerminalTextRenderer.plainText(from: "\u{1B}]0;a title\u{1B}\\text\n") == "text")
    }

    @Test("Tabs land on eight-column stops, so aligned output stays aligned")
    func tabs() {
        #expect(TerminalTextRenderer.plainText(from: "ab\tc\n") == "ab      c")
        #expect(TerminalTextRenderer.plainText(from: "abcdefgh\tc\n") == "abcdefgh        c")
    }

    @Test("Text with nothing to render passes through unchanged")
    func plainTextIsUntouched() {
        #expect(TerminalTextRenderer.plainText(from: "hello\nworld") == "hello\nworld")
        #expect(TerminalTextRenderer.plainText(from: "") == "")
    }

    @Test("Non-ASCII survives")
    func unicodeSurvives() {
        #expect(TerminalTextRenderer.plainText(from: "naïve → café 🤖\n") == "naïve → café 🤖")
    }
}
