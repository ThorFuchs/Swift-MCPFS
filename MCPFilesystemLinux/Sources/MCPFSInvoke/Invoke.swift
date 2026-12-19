// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import MCPFilesystemLinux

@main struct Invoke {
    static let help = """
    Usage: mcpfs-invoke TOOL --json 'JSON object'
           mcpfs-invoke TOOL 'JSON object'
           mcpfs-invoke TOOL --stdin
           mcpfs-invoke TOOL --help
    A mounted executable tool accepts the same arguments without TOOL.
    Explicit JSON object required. Output: JSON plus newline or verbatim text.
    Exit: 0 success, 1 reported tool error, 2 local/transport failure.
    No automatic retry; a failed invocation may already have executed remotely.
    """
    static func main() {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args == ["--help"] || (args.count == 2 && args[1] == "--help") {
                print(help); return
            }
            guard let path = args.first else { throw ToolCommandFailure.invalidInput }
            let flags = Array(args.dropFirst())
            let input: Data
            if flags == ["--stdin"] || flags == ["-"] {
                var bytes = Data()
                while let chunk = try FileHandle.standardInput.read(upToCount: 32768), !chunk.isEmpty {
                    guard chunk.count <= ToolCommand.maximumBytes - bytes.count else { throw ToolCommandFailure.inputLimit }
                    bytes.append(chunk)
                }
                input = bytes
            } else if flags.count == 2 && flags[0] == "--json" {
                input = Data(flags[1].utf8)
            } else if flags.count == 1 {
                input = Data(flags[0].utf8)
            } else { throw ToolCommandFailure.invalidInput }
            let result = try ToolCommand.invoke(path: path, arguments: input)
            try FileHandle.standardOutput.write(contentsOf: result.stdout)
            exit(result.exitCode)
        } catch {
            FileHandle.standardError.write(Data("mcpfs-invoke: \(error). No automatic retry; if RUN was submitted the tool may have executed.\n".utf8))
            exit(2)
        }
    }
}
