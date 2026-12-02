import AppKit
import Foundation
import GuestLink
import SwiftUI
import VMCore

/// Windows' display scale follows the size of the guest's screen against the Mac window: a Retina-sized
/// screen (more pixels than the window has points) makes Windows' interface tiny at 100%, so the guest is
/// asked for the scale that gives it the size it would have in a window of that many points.
extension VMSession {
    /// Pixels per point of the screen the frontmost window is on. For callers without a session's window.
    static var windowBackingScale: CGFloat {
        (NSApp.windows.first { $0.isKeyWindow }?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1)
    }

    /// Pixels per point of the screen this VM's own window is on. Another window (the Control Center on an
    /// external display, say) may be in front, so the frontmost window is only the fallback.
    var displayBackingScale: CGFloat { displayWindow?.backingScaleFactor ?? Self.windowBackingScale }

    /// The VM's window appeared or moved to a screen with another pixel density: the guest's size in pixels
    /// and Windows' scale are worked out again for the window's size as it is.
    func displayWindowChanged(_ window: NSWindow?) {
        let before = displayWindow?.backingScaleFactor
        displayWindow = window
        guard let window, let size = viewPointSize, before != window.backingScaleFactor || before == nil else { return }
        windowResized(to: size)
    }

    /// The scale Tandem asked for no longer holds: the guest tools went away or came back (the Windows tools
    /// put the guest's own scale back when a session starts), or the VM stopped. The next adjustment sends it again.
    func forgetGuestScale() {
        retinaScaleTask?.cancel()
        retinaScaleTask = nil
        retinaScaleRequested = nil
    }

    /// Guest tools capability bit 15: the agent can set the guest's display scale.
    private var canSetGuestScale: Bool { (agent?.capabilities ?? 0) & (1 << 15) != 0 }

    /// Asks Windows for the scale that matches its screen to the window, once the guest has reported its size.
    /// Called when the guest reports its display and when the window's size settles. Seamless Mode sets its own
    /// scale while it lasts.
    func adjustGuestScale(after seconds: Double = 0.8) {
        guard config.guestOS == .windows11arm, state == .running, seamless == nil, canSetGuestScale else { return }
        retinaScaleTask?.cancel()
        retinaScaleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, self.seamless == nil, self.state == .running, let report = self.displayReport else { return }
            let target = GuestDisplayScale.target(guestWidth: Int(report.width), viewWidthPoints: self.viewPointSize.map { Double($0.width) },
                                                enabled: self.config.display.matchWindowsScale)
            self.applyRetinaScale(target)
        }
    }

    private func applyRetinaScale(_ target: Int?) {
        switch (target, retinaScaleRequested) {
        case (nil, nil):
            return
        case (nil, .some), (100, .some):
            // Back to the scale the guest had before Tandem changed it.
            link.setDisplayScale(0)
            retinaScaleRequested = nil
        case (100, nil):
            return
        case let (percent?, previous):
            guard previous != percent else { return }
            link.setDisplayScale(percent)
            retinaScaleRequested = percent
        }
    }
}

/// Tells the session which Mac window shows the VM, and when that window moves to a screen with another
/// pixel density (`viewDidChangeBackingProperties`). Sits invisibly behind the guest's screen.
struct DisplayWindowReader: NSViewRepresentable {
    let session: VMSession

    final class Reader: NSView {
        weak var session: VMSession?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            session?.displayWindowChanged(window)
        }
        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            session?.displayWindowChanged(window)
        }
    }

    func makeNSView(context: Context) -> Reader {
        let view = Reader()
        view.session = session
        return view
    }

    func updateNSView(_ view: Reader, context: Context) { view.session = session }
}
