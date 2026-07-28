import Foundation
import Testing

@testable import ProcessKit

@Suite("ANSIStripper")
struct ANSIStripperTests {

    @Test("strips SGR colour sequences, keeps the text")
    func stripsColour() {
        var stripper = ANSIStripper()
        let input = "\u{1B}[31mred\u{1B}[0m and \u{1B}[1;32mgreen\u{1B}[0m"
        #expect(stripper.feed(input) == "red and green")
    }

    @Test("strips cursor-movement CSI sequences")
    func stripsCursorMoves() {
        var stripper = ANSIStripper()
        #expect(stripper.feed("a\u{1B}[2Kb\u{1B}[Hc") == "abc")
    }

    @Test("strips OSC title sequences terminated by BEL and by ST")
    func stripsOSC() {
        var stripper = ANSIStripper()
        #expect(stripper.feed("\u{1B}]0;my title\u{07}text") == "text")
        var stripper2 = ANSIStripper()
        #expect(stripper2.feed("\u{1B}]0;title\u{1B}\\text") == "text")
    }

    @Test("handles an escape sequence split across two feeds")
    func splitAcrossFeeds() {
        var stripper = ANSIStripper()
        var out = stripper.feed("plain\u{1B}[3")
        out += stripper.feed("1mcoloured")
        #expect(out == "plaincoloured")
    }

    @Test("leaves carriage returns and newlines untouched")
    func leavesControlChars() {
        var stripper = ANSIStripper()
        #expect(stripper.feed("a\rb\nc") == "a\rb\nc")
    }
}

@Suite("RingBuffer")
struct RingBufferTests {

    @Test("keeps exactly the last N lines when overflowed")
    func capacityOverflow() {
        var ring = RingBuffer(capacity: 500)
        for index in 0..<10_000 {
            ring.append("line\(index)\n")
        }
        let lines = ring.lines
        #expect(lines.count == 500)
        #expect(lines.first == "line9500")
        #expect(lines.last == "line9999")
    }

    @Test("a CR-driven progress bar collapses to one line")
    func progressBarCollapses() {
        var ring = RingBuffer()
        ring.append("10%\r50%\r100%\n")
        #expect(ring.lines == ["100%"])
    }

    @Test("normalises CRLF line endings")
    func crlf() {
        var ring = RingBuffer()
        ring.append("one\r\ntwo\r\n")
        #expect(ring.lines == ["one", "two"])
    }

    @Test("holds an incomplete line until its newline arrives across appends")
    func partialLineAcrossAppends() {
        var ring = RingBuffer()
        ring.append("hel")
        #expect(ring.lines == ["hel"])   // shown as in-progress
        ring.append("lo\n")
        #expect(ring.lines == ["hello"])
    }
}

@Suite("OutputBuffer")
struct OutputBufferTests {

    @Test("a multi-byte UTF-8 character split across chunks is not corrupted")
    func splitMultibyte() {
        let buffer = OutputBuffer()
        // "é" is 0xC3 0xA9 in UTF-8; "🚀" is 0xF0 0x9F 0x9A 0x80.
        let full = Array("café 🚀\n".utf8)
        // Split mid-"🚀".
        let cut = full.count - 3
        buffer.ingest(Data(full[0..<cut]))
        buffer.ingest(Data(full[cut...]))
        #expect(buffer.lines == ["café 🚀"])
    }

    @Test("end-to-end: colour + CRLF chunks yield clean lines")
    func endToEnd() {
        let buffer = OutputBuffer()
        buffer.ingest(Data("\u{1B}[32mstarting\u{1B}[0m\r\n".utf8))
        buffer.ingest(Data("done\r\n".utf8))
        #expect(buffer.lines == ["starting", "done"])
    }

    @Test("decodeValidPrefix holds back only an incomplete trailing sequence")
    func decodePrefix() {
        let bytes = Array("ab".utf8) + [0xF0, 0x9F]  // start of a 4-byte emoji
        let (text, remainder) = OutputBuffer.decodeValidPrefix(Data(bytes))
        #expect(text == "ab")
        #expect(remainder == Data([0xF0, 0x9F]))
    }
}
