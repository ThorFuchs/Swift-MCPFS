import AppKit
import MCPFilesystem
import SwiftUI

struct CatalogView: View {
    @Bindable var browser: Browser

    var body: some View {
        NavigationSplitView {
            List(selection: $browser.selection) {
                ForEach(browser.rows, id: \.entry.path) { row in
                    CatalogRow(row: row)
                        .tag(row.entry.path)
                }
            }
            .navigationTitle("Catalog")
            .navigationSplitViewColumnWidth(min: 220, ideal: 270)
            .searchable(text: $browser.query, prompt: "Search metadata")
            .overlay {
                if browser.ready && browser.rows.isEmpty && browser.message == nil {
                    ContentUnavailableView.search(text: browser.query)
                }
            }
        } detail: {
            if let message = browser.message {
                ContentUnavailableView("Could not load catalog item",
                    systemImage: "exclamationmark.triangle", description: Text(message))
            } else if !browser.ready {
                ProgressView("Opening two local servers…")
            } else if let selected = browser.selected {
                Preview(row: selected, text: browser.preview)
            } else {
                ContentUnavailableView("Choose an item", systemImage: "doc.text",
                    description: Text("Search locally or select a resource, skill or tool definition."))
            }
        }
        .task { await browser.start() }
        // SwiftUI cancels the previous task when its input changes.
        .task(id: browser.ready ? browser.query : nil) {
            if browser.ready { await browser.search() }
        }
        .task(id: browser.selection) { await browser.loadSelection() }
    }
}

private struct CatalogRow: View {
    let row: EntryDescriptor

    private var symbol: String {
        switch row.entry.kind {
        case .resource: "doc.text"
        case .tool: "wrench"
        case .skill: "book"
        case .directory: "folder"
        @unknown default: "doc"
        }
    }

    var body: some View {
        Label {
            VStack(alignment: .leading) {
                Text(row.displayName ?? row.entry.path)
                Text(row.originMount ?? "Unknown source")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: symbol)
        }
        .padding(.vertical, 3)
    }
}

private struct Preview: View {
    let row: EntryDescriptor
    let text: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(row.displayName ?? row.entry.path).font(.title2)
                LabeledContent("Server", value: row.originMount ?? "Unknown")
                LabeledContent("MCPFS path", value: row.entry.path)
                if row.entry.kind == .tool {
                    Label("Read-only tool definition", systemImage: "lock")
                }
                Divider()
                if let text {
                    Text(verbatim: text)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                } else {
                    ProgressView("Reading snapshot…")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
    }
}
