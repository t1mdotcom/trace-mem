import Foundation
import Testing
@testable import TraceMem

/// V25: the log stays bounded; the newest lines are in the live file, the previous ones in `.1`.
@Test func logRotatesAtSizeLimit() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("tm-\(UUID()).log")
    for i in 0..<10 { Diag.append("line \(i) ..........\n", to: url, maxBytes: 64) } // 21 bytes per line
    let live = try String(contentsOf: url, encoding: .utf8)
    let old = try String(contentsOf: url.appendingPathExtension("1"), encoding: .utf8)
    #expect(live.hasSuffix("line 9 ..........\n"))
    #expect(live.utf8.count <= 64 && old.utf8.count <= 64)
    #expect(old.contains("line 8") && !old.contains("line 0"))
}

/// V25: CLI failures are logged without the dictated text the CLI echoed on stderr, even when the echo is
/// prefixed, quoted or escaped (allow list: only lines that look like an error message).
@Test func cliErrorSummaryPassesOnlyErrorLines() {
    let sent = "geheimer Satz aus dem Diktat\nzweite Zeile"
    let stderr = """
    OpenAI Codex
    user: geheimer Satz aus dem Diktat
    > zweite Zeile
    {"text":"geheimer Satz aus dem Diktat\\nzweite Zeile"}
    <stdin>
    ERROR: stream disconnected
    """
    #expect(Cleanup.errorSummary(stderr: stderr, sent: sent) == "ERROR: stream disconnected")
    // only echoes → no reason at all, the caller reports the exit code
    #expect(Cleanup.errorSummary(stderr: "user: geheimer Satz aus dem Diktat\n> zweite Zeile\n", sent: sent) == nil)
    // dictated text that itself starts like an error and is echoed verbatim stays out
    #expect(Cleanup.errorSummary(stderr: "error: das Diktat\n", sent: "error: das Diktat") == nil)
}
