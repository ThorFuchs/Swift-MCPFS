import Foundation
import MCP

enum LocalServers {
    static func make() async throws -> [Server] {
        let garden = Server(name: "garden", version: "1", capabilities: .init(resources: .init(), tools: .init()))
        let library = Server(name: "library", version: "1", capabilities: .init(resources: .init(), tools: .init()))

        let notes = "garden://plots/notes.txt"
        await garden.addResource(Resource(name: "Field notes", uri: notes, mimeType: "text/plain")) { _ in
            .init(contents: [.text("First seedlings in plot seven.", uri: notes)])
        }
        let ledger = "library://loans/counts.json"
        await library.addResource(Resource(name: "Book loans", uri: ledger, mimeType: "application/json")) { _ in
            .init(contents: [.text(#"{"books":12,"overdue":1}"#, uri: ledger)])
        }

        let instructions = """
        ---
        name: count-books
        description: Check how many books are on loan.
        ---
        # Count books
        Read Book loans and compare the overdue count with the total.
        """
        let skill = try SkillPackage(path: "count-books", files: ["SKILL.md": Data(instructions.utf8)])
        await library.serveSkills(from: InMemorySkillCatalog([skill]))

        for server in [garden, library] {
            let tool = Tool(name: "echo", description: "Return an object.", inputSchema: ["type": "object"])
            await server.addTool(tool) { input, _ in
                .init(content: [], structuredContent: .object(input))
            }
        }
        return [garden, library]
    }
}
