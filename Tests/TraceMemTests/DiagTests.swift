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

/// V25: CLI failures are logged without the dictated text the CLI echoed on stderr.
@Test func cliErrorSummarySkipsEchoedInput() {
    let sent = "Du korrigierst diktierten Text.\n\nText:\ngeheimer Satz aus dem Diktat"
    let stderr = "OpenAI Codex\nuser\nDu korrigierst diktierten Text.\nText:\ngeheimer Satz aus dem Diktat\nERROR: stream disconnected\n"
    #expect(Cleanup.errorSummary(stderr: stderr, sent: sent) == "ERROR: stream disconnected")
    #expect(Cleanup.errorSummary(stderr: "user\ngeheimer Satz aus dem Diktat\n", sent: sent) == "user")
}
