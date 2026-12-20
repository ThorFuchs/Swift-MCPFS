import AppKit
import SwiftUI
import SampleKit

func report(_ stage: String) {
    FileHandle.standardError.write(Data((stage + "\n").utf8))
}

@main
struct BrowserApp: App {
    @NSApplicationDelegateAdaptor(Lifetime.self) private var lifetime

    var body: some Scene {
        Window("MCPFS Browser Sample", id: "catalog") {
            CatalogView(browser: lifetime.browser)
                .frame(minWidth: 650, minHeight: 400)
        }
        .defaultLaunchBehavior(.presented)
        .restorationBehavior(.disabled)
        .defaultSize(width: 860, height: 550)
    }
}

/// A SwiftPM executable has no app bundle to request regular activation.
/// Use the same termination path for the last window and Command-Q.
@MainActor
final class Lifetime: NSObject, NSApplicationDelegate {
    let browser = Browser()
    private var quitting = false
    private var stopped = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        guard CommandLine.arguments.contains("--verify") else { return }
        // Keep the check alive independently of SwiftUI view task cancellation.
        report("Waiting for the local catalog in the sample window.")
        Task {
            do {
                try await browser.verifyWindow()
                guard NSApp.windows.contains(where: { $0.canBecomeMain && $0.isVisible }) else {
                    throw CocoaError(.fileReadUnknown)
                }
                report("Closing both local sessions.")
                await finish(verified: true)
            } catch {
                report("Window verification failed.")
                await finish(verified: false)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if stopped { return .terminateNow }
        // Let the main loop run while the transports close. Request Quit
        // again only after cleanup, outside the AppKit termination callback.
        Task { await finish(verified: false) }
        return .terminateCancel
    }

    private func finish(verified: Bool) async {
        guard !quitting else { return }
        quitting = true
        await browser.stop()
        stopped = true
        if verified {
            let message = "Verified local search, text, JSON and session shutdown\n"
            FileHandle.standardOutput.write(Data(message.utf8))
        }
        NSApp.terminate(nil)
    }
}
