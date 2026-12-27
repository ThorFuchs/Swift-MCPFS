import MCP
import MCPFilesystem
import MCPFilesystemSDK

// A small server in the same process. Yours can be anywhere.
let server = Server(name: "garden", version: "1",
                    capabilities: .init(resources: .init(), tools: .init()))
let notes = "garden://plots/notes.txt"
await server.addResource(Resource(name: "Notes", uri: notes)) { _ in
    .init(contents: [.text("First seedlings in plot seven.", uri: notes)])
}
let water = Tool(name: "water", description: "Water a plot.",
                 inputSchema: ["type": "object"])
await server.addTool(water) { _, _ in .init(content: [.text("Done.")]) }

let (front, back) = InMemoryTransport.makePair()
let client = Client(name: "example", version: "1")
try await server.start(transport: back)
try await client.connect(transport: front)

// Everything is off until you turn it on. Tools are listed, not run.
let mount = try await SDKFilesystemBackend.discover(
    name: "garden", client: client,
    policy: .init(resources: true, tools: true))
let files = try VirtualFilesystem(mounts: [mount], layout: .hierarchical)

for entry in try await files.search("") { print(entry.path) }

let file = try await files.search("notes").first!
let handle = try await files.open(file.path)
let data = try await files.read(handle, offset: 0, count: 4096)
print(String(decoding: data, as: UTF8.self))
try await files.release(handle)

await files.shutdown()
await client.disconnect()
await server.stop()
