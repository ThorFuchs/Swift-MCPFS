// SPDX-License-Identifier: Apache-2.0
import Testing
import Foundation
@testable import MCPFilesystemHost

@Test(arguments: [CLIProfile.portable, .native]) func checkUsesSharedPlan(profile: CLIProfile) throws {
    let action = try CommandSurface.parse(["check", "https://example.test/mcp", "/tmp/mcp", "--resources"], profile: profile)
    guard case .check(let plan) = action else { Issue.record("expected check"); return }
    #expect(plan.servers.count == 1 && plan.servers[0].resources)
    #expect(CommandSurface.checkReceipt(plan) == "CONFIGURATION_VALID: 1 server(s); runtime admission NOT_RUN")
    let multi = try CommandSurface.parse(["doctor", "/tmp/mcp", "--server", "a", "https://example.test/mcp", "--server", "b", "stdio://", "--command", "/bin/demo", "--help"], profile: profile)
    guard case .doctor(let d) = multi, case .stdio(let argv) = d.servers[1].endpoint else { Issue.record("expected literal argv"); return }
    #expect(argv == ["/bin/demo", "--help"])
}

@Test(arguments: CLITopic.allCases) func exactCommandHelp(topic: CLITopic) throws {
    for profile in [CLIProfile.portable, .native] {
        for args in [["help", topic.rawValue], [topic.rawValue, "--help"]] {
            guard case .help(let actual) = try CommandSurface.parse(args, profile: profile) else { Issue.record("expected help"); continue }
            #expect(actual == topic)
            #expect(CommandSurface.usage(profile: profile, topic: actual).contains(topic.rawValue))
        }
    }
}

@Test func mountIsNativeOnly() throws {
    let args = ["mount", "http://127.0.0.1:1234/mcp", "/tmp/mcp", "--resources"]
    #expect(throws: CLIError.unavailable) { try CommandSurface.parse(args, profile: .portable) }
    guard case .mount(let plan) = try CommandSurface.parse(args, profile: .native) else { Issue.record("expected mount"); return }
    #expect(plan.mountpoint == "/tmp/mcp" && plan.servers[0].resources)
    #expect(throws: CLIError.invalidPlan(.invalidSyntax)) { try CommandSurface.parse(["mount"], profile: .native) }
    // The release-candidate opt-in flag is gone; it is now an unknown argument.
    #expect(throws: CLIError.self) {
        try CommandSurface.parse(["mount", "--experimental-native", "https://example.test", "/tmp/mcp"], profile: .native)
    }
    #expect(CommandSurface.usage(profile: .native).contains(CommandSurface.version))
    #expect(!CommandSurface.usage(profile: .native, topic: .mount).contains("experimental"))
}

@Test(arguments: ["mount", "unmount", "invoke", "search", "inspect"]) func portableRuntimeCommandsRemainFailClosed(command: String) {
    #expect(throws: CLIError.unavailable) { try CommandSurface.parse([command, "/tmp/mcp"], profile: .portable) }
    #expect(CommandSurface.rejection(.unavailable, profile: .portable).0 == 69)
}

@Test func nativeArbitraryUnmountRemainsUnavailable() {
    #expect(throws: CLIError.unavailable) { try CommandSurface.parse(["unmount", "/tmp/mcp"], profile: .native) }
}

@Test func invalidCommandAndPlanRemainRedacted() {
    for profile in [CLIProfile.portable, .native] {
        #expect(throws: CLIError.invalidCommand) { try CommandSurface.parse(["secret-canary"], profile: profile) }
        #expect(throws: CLIError.invalidPlan(.invalidEndpoint)) { try CommandSurface.parse(["check", "https://user:secret-canary@example.test", "/tmp/mcp"], profile: profile) }
        #expect(!CommandSurface.rejection(.invalidPlan(.invalidEndpoint), profile: profile).1.contains("secret-canary"))
        #expect(throws: CLIError.missingCommand) { try CommandSurface.parse([], profile: profile) }
        #expect(throws: CLIError.invalidCommand) { try CommandSurface.parse(["help", "secret-canary"], profile: profile) }
    }
}

@Test func nativeInvocationAndToolHelpAreDistinctActions() throws {
    guard case .invoke(let request) = try CommandSurface.parse(["invoke", "/tmp/mcp/tools/counter", "--json", "{\"n\":9007199254740993}"], profile: .native) else {
        Issue.record("expected explicit invocation"); return
    }
    #expect(request.path == "/tmp/mcp/tools/counter")
    #expect(try request.input.arguments { _ in Issue.record("inline input must not read stdin"); return nil } == Data("{\"n\":9007199254740993}".utf8))
    guard case .toolHelp(let path) = try CommandSurface.parse(["invoke", "/tmp/mcp/tools/counter", "--help"], profile: .native) else {
        Issue.record("expected metadata-only tool help"); return
    }
    #expect(path == request.path)
    guard case .inspect(let inspected) = try CommandSurface.parse(["inspect", path], profile: .native) else {
        Issue.record("expected metadata inspection"); return
    }
    #expect(inspected == path)
    #expect(throws: CLIError.invalidInvocation(.invalidSyntax)) { try CommandSurface.parse(["invoke", path], profile: .native) }
    #expect(throws: CLIError.invalidInvocation(.invalidSyntax)) { try CommandSurface.parse(["invoke", path, "--help", "--stdin"], profile: .native) }
}

@Test func nativeSearchRequiresFiniteExplicitQueryAndOptions() throws {
    guard case .search(let request) = try CommandSurface.parse(["search", "/tmp/mcp", "weather", "--kind", "tool", "--limit", "20"], profile: .native) else {
        Issue.record("expected search"); return
    }
    #expect(request.mountpoint == "/tmp/mcp" && request.query == "weather")
    #expect(request.kind == .tool && request.limit == 20)
    guard case .search(let all) = try CommandSurface.parse(["search", "/tmp/mcp", ""], profile: .native) else {
        Issue.record("expected all-entry search"); return
    }
    #expect(all.kind == nil && all.limit == 100 && all.query.isEmpty)
    for args in [
        ["search", "/tmp/mcp"],
        ["search", "/tmp/mcp", "q", "--kind", "tools"],
        ["search", "/tmp/mcp", "q", "--limit", "0"],
        ["search", "/tmp/mcp", "q", "--limit", "4097"],
        ["search", "/tmp/mcp", "q", "--limit", "+1"],
        ["search", "/tmp/mcp", "q", "--limit", "1", "--limit", "2"],
        ["search", "/tmp/mcp", "q", "--kind", "tool", "--kind", "skill"],
        ["search", "/tmp/mcp", String(repeating: "x", count: 4097)],
    ] {
        #expect(throws: CLIError.invalidSearch) { try CommandSurface.parse(args, profile: .native) }
    }
}

@Test(arguments: ["relative", "/", "/tmp//file", "/tmp/./file", "/tmp/../file", "/tmp/file/", "/tmp/secret-canary\u{0}"])
func mountedCommandsRejectAmbiguousPaths(path: String) {
    for args in [["inspect", path], ["invoke", path, "--json", "{}"], ["search", path, ""]] {
        #expect(throws: CLIError.invalidPath) { try CommandSurface.parse(args, profile: .native) }
    }
}

@Test func mountedCommandRejectionsNeverEchoInput() {
    for error in [CLIError.invalidPath, .invalidSearch, .invalidInvocation(.invalidJSON), .invalidInvocation(.duplicateName)] {
        let (status, message) = CommandSurface.rejection(error, profile: .native)
        #expect(status == 64)
        #expect(!message.contains("secret-canary"))
    }
}
