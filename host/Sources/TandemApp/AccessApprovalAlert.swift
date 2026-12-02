import AppKit
import Foundation
import TandemControl

/// The question Tandem puts to the person at the Mac when the `tandem` command asks to widen what AI
/// tools may do with a VM (`AccessApproval`). It names the VM and the change, "Don't Allow" is the default
/// button, and it answers no by itself after `AccessApproval.timeout`.
@MainActor
enum AccessApprovalAlert {
    /// One question at a time: a second request while one is on screen is refused, not queued behind it.
    private static var showing = false

    private final class Flag: @unchecked Sendable { var set = false }

    static func ask(vmName: String, change: String) async -> AccessApproval.Answer {
        // Nothing to show a question on (a self-test run, or the app is going away): the answer is no.
        guard NSApp != nil, NSApp.isRunning, !showing,
              ProcessInfo.processInfo.environment.keys.allSatisfy({ !$0.hasPrefix("TANDEM_SNAPSHOT") }) else { return .unavailable }
        showing = true
        defer { showing = false }
        // Run from the main queue, not from inside this task, so the task is suspended while the question
        // is open instead of holding the main actor in a nested event loop.
        return await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { continuation.resume(returning: show(vmName: vmName, change: change)) }
            }
        }
    }

    private static func show(vmName: String, change: String) -> AccessApproval.Answer {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Allow a change to who may use “\(vmName)”?"
        alert.informativeText = "The tandem command-line tool asks to \(change)\n\nAllow this only if you ran the command yourself. A program running as you, an AI tool included, can run it too. This question closes by itself in \(Int(AccessApproval.timeout)) seconds, and the change is then not made."
        // The first button is the default (Return): the safe answer.
        alert.addButton(withTitle: "Don’t Allow")
        alert.addButton(withTitle: "Allow")
        let timedOut = Flag()
        let timer = Timer(timeInterval: AccessApproval.timeout, repeats: false) { _ in
            timedOut.set = true
            MainActor.assumeIsolated { NSApp.abortModal() }
        }
        RunLoop.main.add(timer, forMode: .common)
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        timer.invalidate()
        alert.window.orderOut(nil)
        if timedOut.set { return .timedOut }
        return response == .alertSecondButtonReturn ? .approved : .denied
    }
}
