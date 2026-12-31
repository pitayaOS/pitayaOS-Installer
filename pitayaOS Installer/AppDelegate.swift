import AppKit
import SwiftUI

/// Asks before a running build is given up. Every way to quit comes through here: the menu, the Dock, a log-out, and closing the only window.
final class AppDelegate: NSObject, NSApplicationDelegate {
    static private(set) var shared: AppDelegate?

    var model: InstallerModel?
    private let closing = CloseHandler()

    override init() {
        super.init()
        Self.shared = self
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.step == .building else { return .terminateNow }
        guard let window = closing.window else { return .terminateCancel }
        window.deminiaturize(nil)
        window.makeKeyAndOrderFront(nil)
        sender.activate()
        // Two sheets can’t stand on one window, and nobody should wonder why nothing happens
        guard window.attachedSheet == nil else { NSSound.beep(); return .terminateCancel }
        let alert = NSAlert()
        alert.messageText = "Do you want to stop the build and quit?"
        alert.informativeText = model.quitWarning
        alert.addButton(withTitle: "Keep Building")
        let stop = alert.addButton(withTitle: "Stop and Quit")
        stop.hasDestructiveAction = true
        alert.buttons[0].keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { answer in
            guard answer == .alertSecondButtonReturn else { return }
            Task {
                model.cancelBuild()
                await Command.allEnded()
                sender.terminate(nil)
            }
        }
        // Asked again when the build has stopped
        return .terminateCancel
    }

    func watch(_ window: NSWindow) { closing.watch(window) }
}

/// Closing the window means to quit. SwiftUI has the window's delegate; this one stands before it and passes on everything else.
private final class CloseHandler: NSObject, NSWindowDelegate {
    private(set) weak var window: NSWindow?
    // Both are only used on the main thread; Objective-C asks for them outside of an actor
    nonisolated(unsafe) private weak var next: (any NSWindowDelegate)?

    func watch(_ window: NSWindow) {
        guard window.delegate !== self else { return }
        next = window.delegate
        self.window = window
        window.delegate = self
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApplication.shared.terminate(nil)
        return false
    }

    nonisolated override func responds(to selector: Selector!) -> Bool { super.responds(to: selector) || next?.responds(to: selector) == true }
    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? { next?.responds(to: selector) == true ? next : super.forwardingTarget(for: selector) }
}

/// Tells the delegate in which window the view is.
struct WindowReader: NSViewRepresentable {
    final class Reader: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { AppDelegate.shared?.watch(window) }
        }
    }

    func makeNSView(context: Context) -> Reader { Reader() }
    func updateNSView(_ view: Reader, context: Context) {}
}
