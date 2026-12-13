// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Shared experimental CLI grammar. Neither parsing nor help has side effects.
public enum CLIProfile: Sendable { case portable, native }
public enum CLITopic: String, Sendable, CaseIterable {
    case check, doctor, mount, unmount, invoke, search
}
public enum CLIAction: Sendable {
    case help(CLITopic?), check(MountPlan), doctor(MountPlan), mount(MountPlan)
}
public enum CLIError: Error, Equatable, Sendable {
    case missingCommand, invalidCommand, unavailable, mountOptInRequired, invalidPlan(PlanError)
}
public enum CommandSurface {
    /// Help is recognized only as an exact command form; literal STDIO argv
    /// after a plan separator never becomes CLI help or another host command.
    public static func parse(_ args: [String], profile: CLIProfile) throws -> CLIAction {
        if args == ["--help"] || args == ["help"] { return .help(nil) }
        guard let command = args.first else { throw CLIError.missingCommand }
        if command == "help", args.count == 2, let topic = CLITopic(rawValue: args[1]) { return .help(topic) }
        guard let topic = CLITopic(rawValue: command) else { throw CLIError.invalidCommand }
        if args.count == 2, args[1] == "--help" { return .help(topic) }
        let planArgs: [String]
        switch topic {
        case .unmount, .invoke, .search: throw CLIError.unavailable
        case .mount:
            guard profile == .native else { throw CLIError.unavailable }
            guard args.count >= 2, args[1] == "--experimental-native" else { throw CLIError.mountOptInRequired }
            planArgs = Array(args.dropFirst(2))
        case .check, .doctor: planArgs = Array(args.dropFirst())
        }
        let plan: MountPlan
        do { plan = try MountPlan.parse(planArgs) }
        catch let error as PlanError { throw CLIError.invalidPlan(error) }
        switch topic {
        case .check: return .check(plan)
        case .doctor: return .doctor(plan)
        case .mount: return .mount(plan)
        default: throw CLIError.unavailable
        }
    }

    public static func usage(profile: CLIProfile, topic: CLITopic? = nil) -> String {
        let native = profile == .native
        let name = native ? "swift-mcpfs-native" : "swift-mcpfs"
        let plan = "ENDPOINT ABSOLUTE_MOUNTPOINT [options]"
        let multi = "ABSOLUTE_MOUNTPOINT --server NAME ENDPOINT [options] ..."
        let options = """
        Options (per server): --resources --skills --tools --execute-tools
          --allow-tool NAME (repeatable; requires --tools and --execute-tools)
          --bearer-token-env NAME (HTTPS only; never read by check or doctor)
        """
        switch topic {
        case .check:
            return "\(name) check \(plan)\n\(name) check \(multi)\n\(name) check stdio:// ABSOLUTE_MOUNTPOINT [options] -- /absolute/program [args...]\n\(options)\nConfiguration syntax/policy only. Does not read credentials or attempt a connection or mount."
        case .doctor:
            return "\(name) doctor \(plan)\n\(name) doctor \(multi)\n" + (native ? "Linux broker preflight: owner/private parent and leaf, namespace, helper and device. No transport start or mount." : "Linux directory preflight only. No transport, device or actual mount admission.")
        case .mount:
            return native ? "\(name) mount --experimental-native \(plan)\n\(name) mount --experimental-native \(multi)\n\(options)\nExperimental HTTP(S) foreground runtime; no executable tools or STDIO. Qualification: ARM64 anonymous single-server loopback resource read, not general production support. Parent and leaf must be owner-private 0700. Stop the owning foreground process with SIGINT/SIGTERM." : "\(name) mount: NOT_ADMITTED in portable executable. Use the separately qualified native runtime."
        case .unmount: return "\(name) unmount: NOT_ADMITTED. Stop the owning foreground runtime; no arbitrary path-based unmount."
        case .invoke: return "\(name) invoke: NOT_ADMITTED. No executable tool helper has been admitted."
        case .search: return "\(name) search: NOT_ADMITTED. Native search command is not yet implemented."
        case nil:
            return """
            \(name) (experimental P02-A)
              check \(plan)
              doctor \(plan)
              \(native ? "mount --experimental-native \(plan)" : "mount (not admitted in portable executable)")
              unmount | invoke | search (not admitted)
              help [command]
            Use help <command> for named-server syntax and command scope.
            Configuration checks are not runtime admission. No production release admission.
            """
        }
    }

    /// Fixed categories only; never render user-supplied argument values.
    public static func rejection(_ error: CLIError, profile: CLIProfile) -> (Int32, String) {
        switch error {
        case .missingCommand: return (64, usage(profile: profile))
        case .invalidCommand: return (64, "INVALID_COMMAND")
        case .unavailable: return (69, profile == .portable ? "NOT_ADMITTED: runtime command unavailable in P01-B1" : "NOT_ADMITTED: command unavailable in P02-A")
        case .mountOptInRequired: return (69, "NOT_ADMITTED: experimental foreground mount requires explicit opt-in")
        case .invalidPlan(let e): return (64, "CONFIGURATION_REJECTED: \(e.rawValue)")
        }
    }

    public static func checkReceipt(_ plan: MountPlan) -> String {
        "CONFIGURATION_VALID: \(plan.servers.count) server(s); runtime admission NOT_RUN"
    }
}
