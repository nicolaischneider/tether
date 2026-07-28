import AppKit

/// Handles the clean-quit path. SwiftUI's `MenuBarExtra` quit still routes through the
/// app delegate, so this is where the bounded "stop everything" happens before exit. If
/// anything survives (or the app is force-quit instead), each process's death pipe is the
/// backstop that fells its tree.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task { @MainActor in
            await TerminationBridge.shared.handler?()
            NSApplication.shared.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
