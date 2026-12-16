import Foundation
import Testing
@testable import TraceMem

@Test func validateRejectsEmptyAndOversize() {
    #expect(Cleanup.validate(raw: "hallo welt", output: "  ") == .failure(.implausible))
    #expect(Cleanup.validate(raw: "hi", output: String(repeating: "x", count: 21)) == .failure(.implausible))
    #expect(Cleanup.validate(raw: "hallo welt", output: " Hallo Welt. ") == .success("Hallo Welt."))
}

@Test func timeoutFallsBack() async {
    do {
        _ = try await Cleanup.withTimeout(.milliseconds(50)) { try await Task.sleep(for: .seconds(5)); return "late" }
        Issue.record("expected timeout")
    } catch let f as Cleanup.Failure {
        #expect(f.description == "Timeout")
    } catch { Issue.record("wrong error \(error)") }
    let fast = try? await Cleanup.withTimeout(.seconds(1)) { "ok" }
    #expect(fast == "ok")
}

@Test func providerNoneReturnsRaw() async {
    var s = Settings(); s.provider = .none
    let r = await Cleanup.run("ähm hallo", terms: ["Clintview"], settings: s)
    #expect(r.text == "ähm hallo" && r.failure == nil)
}

@Test func defaultProviderIsApple() {
    #expect(Settings().provider == .apple)
}

/// `--ignore-user-config` drops the model from config.toml → a model set in settings must reach codex as `--model`.
@Test func codexGetsSettingsModelDespiteIgnoredUserConfig() {
    let withModel = Cleanup.codexArguments(instructions: "p", model: "gpt-x")
    #expect(withModel.contains("--ignore-user-config"))
    #expect(withModel.firstIndex(of: "--model").map { withModel[$0 + 1] } == "gpt-x")
    #expect(withModel.last?.hasPrefix("p\n") == true) // prompt last, text on stdin
    #expect(!Cleanup.codexArguments(instructions: "p", model: nil).contains("--model"))
}

/// B8: runs the real `codex` CLI (network, subscription) → opt-in: `TRACE_MEM_CLI_TESTS=1 swift test`.
/// Catches CLI flag drift that makes cleanup silently fall back to raw text.
@Test(.enabled(if: ProcessInfo.processInfo.environment["TRACE_MEM_CLI_TESTS"] == "1"))
func codexProviderRunsAgainstInstalledCLI() async {
    var s = Settings(); s.provider = .codex; s.cleanupTimeoutMs = 60_000
    let r = await Cleanup.run("ähm also das ist halt ein test komma oder", terms: [], settings: s)
    #expect(r.failure == nil, "\(r.failure?.description ?? "")")
    #expect(r.text != "ähm also das ist halt ein test komma oder")
}

/// F14: no user MCP servers, hooks, settings files, slash commands, tools or session files; model from settings.
@Test func claudeStartsWithoutUserConfigAndTools() {
    let args = Cleanup.claudeArguments(instructions: "p", model: nil)
    #expect(args.firstIndex(of: "--model").map { args[$0 + 1] } == "haiku")
    #expect(args.firstIndex(of: "--setting-sources").map { args[$0 + 1] } == "")
    #expect(args.firstIndex(of: "--tools").map { args[$0 + 1] } == "")
    for flag in ["-p", "--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence"] {
        #expect(args.contains(flag))
    }
    #expect(args.last == "p") // prompt last, text on stdin
    let sonnet = Cleanup.claudeArguments(instructions: "p", model: "sonnet")
    #expect(sonnet.firstIndex(of: "--model").map { sonnet[$0 + 1] } == "sonnet")
}

/// Runs the real `claude` CLI (network, subscription) → opt-in: `TRACE_MEM_CLI_TESTS=1 swift test`.
/// Catches flag drift that makes cleanup silently fall back to raw text.
@Test(.enabled(if: ProcessInfo.processInfo.environment["TRACE_MEM_CLI_TESTS"] == "1"))
func claudeProviderRunsAgainstInstalledCLI() async {
    var s = Settings(); s.provider = .claude; s.cleanupTimeoutMs = 60_000
    let r = await Cleanup.run("ähm also das ist halt ein test komma oder", terms: [], settings: s)
    #expect(r.failure == nil, "\(r.failure?.description ?? "")")
    #expect(r.text != "ähm also das ist halt ein test komma oder")
}
