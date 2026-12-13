// SPDX-License-Identifier: Apache-2.0
import Testing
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

@Test func mountRequiresNativeOptIn() throws {
    let args = ["mount", "--experimental-native", "http://127.0.0.1:1234/mcp", "/tmp/mcp", "--resources"]
    #expect(throws: CLIError.unavailable) { try CommandSurface.parse(args, profile: .portable) }
    #expect(throws: CLIError.mountOptInRequired) { try CommandSurface.parse(["mount", "https://example.test", "/tmp/mcp"], profile: .native) }
    guard case .mount(let plan) = try CommandSurface.parse(args, profile: .native) else { Issue.record("expected mount"); return }
    #expect(plan.mountpoint == "/tmp/mcp" && plan.servers[0].resources)
    #expect(throws: CLIError.invalidPlan(.invalidSyntax)) { try CommandSurface.parse(["mount", "--experimental-native"], profile: .native) }
}

@Test(arguments: ["unmount", "invoke", "search"]) func unavailableCommandsRemainFailClosed(command: String) {
    for profile in [CLIProfile.portable, .native] {
        #expect(throws: CLIError.unavailable) { try CommandSurface.parse([command, "/tmp/mcp"], profile: profile) }
        #expect(CommandSurface.rejection(.unavailable, profile: profile).0 == 69)
    }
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
