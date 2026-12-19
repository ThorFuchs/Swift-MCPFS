// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Shared experimental CLI grammar. Neither parsing nor help has side effects.
public enum CLIProfile: Sendable {
    /// The portable command set: no mounting.
    case portable
    /// The native Linux command set, including `mount`.
    case native
}

/// A command that has its own help page.
public enum CLITopic: String, Sendable, CaseIterable {
    case check, doctor, mount, unmount, invoke, search, inspect
}

/// A request to invoke a mounted tool file.
public struct InvocationRequest: Sendable {
    /// The absolute path of the tool file.
    public let path: String
    /// Where the JSON arguments come from.
    public let input: InvocationInput
}

/// Which kind of entry a search returns.
public enum SearchKind: String, Sendable, CaseIterable { case resource, tool, skill }

/// A request to search a mounted catalog.
public struct MountedSearchRequest: Sendable {
    /// The mountpoint to search.
    public let mountpoint: String
    /// The text to match against paths, keys, names and descriptions.
    public let query: String
    /// Only entries of this kind, or all kinds when `nil`.
    public let kind: SearchKind?
    /// The most entries to return.
    public let limit: Int
}

/// What a parsed command line asks the CLI to do.
public enum CLIAction: Sendable {
    /// Show help, for one command or for all.
    case help(CLITopic?)
    /// Validate a plan without side effects.
    case check(MountPlan)
    /// Validate a plan and check the host environment.
    case doctor(MountPlan)
    /// Mount a plan in the foreground.
    case mount(MountPlan)
    /// Invoke a mounted tool file.
    case invoke(InvocationRequest)
    /// Search a mounted catalog.
    case search(MountedSearchRequest)
    /// Show the metadata of one mounted file.
    case inspect(String)
    /// Show the help text of one mounted tool.
    case toolHelp(String)
}

/// Why a command line was refused.
public enum CLIError: Error, Equatable, Sendable {
    /// No command was given.
    case missingCommand
    /// The command or its arguments are not recognized.
    case invalidCommand
    /// The command is not available in this profile, or not at all (`unmount`).
    case unavailable
    /// `mount` needs its explicit opt-in flag.
    case mountOptInRequired
    /// The mount plan is invalid.
    case invalidPlan(PlanError)
    /// The path is not acceptable.
    case invalidPath
    /// The tool arguments are invalid.
    case invalidInvocation(InvocationInputError)
    /// The search arguments are invalid.
    case invalidSearch
}

/// Parses MCPFS command lines and renders help and receipts.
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
        case .unmount: throw CLIError.unavailable
        case .invoke:
            guard profile == .native else { throw CLIError.unavailable }
            guard args.count >= 3 else { throw CLIError.invalidInvocation(.invalidSyntax) }
            let path = try mountedPath(args[1])
            if args.count == 3, args[2] == "--help" { return .toolHelp(path) }
            do {
                return .invoke(.init(path: path, input: try InvocationInput.parse(Array(args.dropFirst(2)))))
            } catch let error as InvocationInputError { throw CLIError.invalidInvocation(error) }
        case .search:
            guard profile == .native else { throw CLIError.unavailable }
            return .search(try search(Array(args.dropFirst())))
        case .inspect:
            guard profile == .native else { throw CLIError.unavailable }
            guard args.count == 2 else { throw CLIError.invalidPath }
            return .inspect(try mountedPath(args[1]))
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

    // Lexical admission only; the native adapter still verifies descriptors,
    // mount identity and metadata. No file is inspected while parsing.
    private static func mountedPath(_ value: String) throws -> String {
        guard value.utf8.count <= 4096, value.hasPrefix("/"),
              !value.utf8.contains(where: { $0 < 32 || $0 == 127 }) else {
            throw CLIError.invalidPath
        }
        let components = value.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw CLIError.invalidPath
        }
        return value
    }

    private static func search(_ args: [String]) throws -> MountedSearchRequest {
        guard args.count >= 2, args.count <= 6, args.count.isMultiple(of: 2),
              args[1].utf8.count <= 4096, !args[1].utf8.contains(0) else {
            throw CLIError.invalidSearch
        }
        let path = try mountedPath(args[0])
        var kind: SearchKind?, limit = 100, seen: Set<String> = []
        for offset in stride(from: 2, to: args.count, by: 2) {
            guard seen.insert(args[offset]).inserted else { throw CLIError.invalidSearch }
            switch args[offset] {
            case "--kind":
                guard let value = SearchKind(rawValue: args[offset + 1]) else { throw CLIError.invalidSearch }
                kind = value
            case "--limit":
                let raw = args[offset + 1]
                guard (1...4).contains(raw.utf8.count), raw.utf8.allSatisfy({ (48...57).contains($0) }),
                      let value = Int(raw), (1...4096).contains(value) else { throw CLIError.invalidSearch }
                limit = value
            default: throw CLIError.invalidSearch
            }
        }
        return .init(mountpoint: path, query: args[1], kind: kind, limit: limit)
    }

    /// Returns the help text for a profile, for one command or for all.
    public static func usage(profile: CLIProfile, topic: CLITopic? = nil) -> String {
        let native = profile == .native
        let name = native ? "swift-mcpfs-native" : "swift-mcpfs"
        let plan = "ENDPOINT ABSOLUTE_MOUNTPOINT [options]"
        let multi = "ABSOLUTE_MOUNTPOINT --server NAME ENDPOINT [options] ..."
        let options = """
        Options (per server): --resources --skills --tools --execute-tools
          --allow-tool NAME (repeatable; requires --tools and --execute-tools)
          --bearer-token-env NAME (HTTPS only; never read by check or doctor)
          --resource-contents | --resource-envelope (requires --resources)
          --bind-template TEMPLATE CONCRETE_URI VARIABLE VALUE (repeatable; one segment variable)
          --watch-resource URI (repeatable) --watch-catalog (requires --resources)
          --cache-ms 1...30000 (raw singleton only; requires watched URI and accepted subscription)
          --dynamic-skills (requires --skills; explicit unverified-digest dynamic mode)
        """
        switch topic {
        case .check:
            return "\(name) check \(plan)\n\(name) check \(multi)\n\(name) check stdio:// ABSOLUTE_MOUNTPOINT [options] -- /absolute/program [args...]\n\(options)\nConfiguration syntax/policy only. Does not read credentials or attempt a connection or mount."
        case .doctor:
            return "\(name) doctor \(plan)\n\(name) doctor \(multi)\n" + (native ? "Linux broker preflight: owner/private parent and leaf, namespace, helper and device. No transport start or mount." : "Linux directory preflight only. No transport, device or actual mount admission.")
        case .mount:
            return native ? "\(name) mount --experimental-native \(plan)\n\(name) mount --experimental-native \(multi)\n\(options)\nExperimental HTTP(S) foreground runtime; no executable tools or STDIO. Use an operator-qualified build; this candidate requires fresh native qualification. Parent and leaf must be owner-private 0700. Stop the owning foreground process with SIGINT/SIGTERM." : "\(name) mount: NOT_ADMITTED in portable executable. Use the separately qualified native runtime."
        case .unmount: return "\(name) unmount: NOT_ADMITTED. Stop the owning foreground runtime; no arbitrary path-based unmount."
        case .invoke:
            return native ? """
            \(name) invoke ABSOLUTE_TOOL_PATH --json 'JSON object'
            \(name) invoke ABSOLUTE_TOOL_PATH --stdin
            \(name) invoke ABSOLUTE_TOOL_PATH --arg NAME JSON_VALUE [--arg NAME JSON_VALUE ...]
            \(name) invoke ABSOLUTE_TOOL_PATH --help
            Explicit invocation through the existing mounted-tool interface; mount policy still authorizes each tool.
            Exactly one input form; no implicit empty object. Input is bounded to 1 MiB and 256 named values.
            Named values retain their JSON number and string bytes. Quote JSON strings in your shell.
            Tool help reads catalog metadata only; it never invokes a tool.
            Exit: 0 success, 1 reported tool error, 2 local/transport failure, 64 input rejection.
            No automatic retry. A failed submitted RUN may already have executed remotely.
            """ : "\(name) invoke: NOT_ADMITTED in portable executable. Use the separately qualified native runtime."
        case .search:
            return native ? """
            \(name) search ABSOLUTE_MOUNTPOINT QUERY [--kind resource|tool|skill] [--limit N]
            Search mounted catalog metadata only; no resource reads or tool invocations.
            Empty QUERY matches all entries. Default limit 100; maximum 4096. Output reports truncation.
            """ : "\(name) search: NOT_ADMITTED in portable executable."
        case .inspect:
            return native ? "\(name) inspect ABSOLUTE_PATH\nRead mounted catalog metadata and tool-help availability. Use invoke ABSOLUTE_TOOL_PATH --help for tool schema. No resource fetch or tool invocation." : "\(name) inspect: NOT_ADMITTED in portable executable."
        case nil:
            return """
            \(name) (experimental P02-B)
              check \(plan)
              doctor \(plan)
              \(native ? "mount --experimental-native \(plan)" : "mount (not admitted in portable executable)")
              \(native ? "invoke ABSOLUTE_TOOL_PATH --json OBJECT | --stdin | --arg NAME JSON_VALUE ..." : "invoke (not admitted in portable executable)")
              \(native ? "search ABSOLUTE_MOUNTPOINT QUERY [--kind KIND] [--limit N]" : "search (not admitted in portable executable)")
              \(native ? "inspect ABSOLUTE_PATH" : "inspect (not admitted in portable executable)")
              unmount (not admitted; stop the owning foreground runtime)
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
        case .unavailable: return (69, profile == .portable ? "NOT_ADMITTED: runtime command unavailable in P01-B1" : "NOT_ADMITTED: command unavailable in P02-B")
        case .mountOptInRequired: return (69, "NOT_ADMITTED: experimental foreground mount requires explicit opt-in")
        case .invalidPlan(let e): return (64, "CONFIGURATION_REJECTED: \(e.rawValue)")
        case .invalidPath: return (64, "INPUT_REJECTED: invalidPath")
        case .invalidInvocation(let e): return (64, "INPUT_REJECTED: \(e.rawValue)")
        case .invalidSearch: return (64, "INPUT_REJECTED: invalidSearch")
        }
    }

    /// Returns the one-line receipt that `check` prints for a valid plan.
    public static func checkReceipt(_ plan: MountPlan) -> String {
        "CONFIGURATION_VALID: \(plan.servers.count) server(s); runtime admission NOT_RUN"
    }
}
