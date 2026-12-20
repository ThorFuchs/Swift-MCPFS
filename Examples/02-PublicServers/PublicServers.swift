import Foundation
import SampleKit

@main struct PublicServers {
    static func main() async {
        let args = CommandLine.arguments
        guard (2...3).contains(args.count), args[1] != "--help" else {
            print("Usage: public-servers https://developers.openai.com/mcp [query]")
            exit(args.count == 2 ? 0 : 2)
        }
        do {
            let hits = try await HTTPS.search(args[1], query: args.count == 3 ? args[2] : "")
            for path in hits { print(path) }
            print("\(hits.count) catalog entries matched. No tools were invoked.")
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
