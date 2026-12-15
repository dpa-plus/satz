import AppKit
import SwiftUI
import Testing
@testable import SatzMac

@MainActor
struct SetupPasteTests {
    private func editor(in view: NSView) -> NSTextView? {
        if let text = view as? NSTextView { return text }
        for child in view.subviews {
            if let found = editor(in: child) { return found }
        }
        return nil
    }

    @Test func historyCannotSimulatePasteOrOverwriteManualTyping() async throws {
        _ = NSApplication.shared
        let preferences = Preferences(defaults: nil)
        let history = History()
        let setup = SetupView(preferences: preferences, setup: Setup(hasKey: true, microphone: .allowed, canPaste: true),
                              shortcut: Shortcut(preferences: preferences, onPress: {}, onRelease: {}),
                              history: history, models: ModelStore(folder: nil), start: .probe, onDone: {})
        let host = NSHostingView(rootView: setup)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 440),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        let field = try #require(editor(in: host))
        history.add("Clipboard only", app: nil, pasted: false)
        try await Task.sleep(for: .milliseconds(250))
        #expect(field.string.isEmpty)
        field.insertText("My own words", replacementRange: field.selectedRange())
        history.add("External editor", app: nil, pasted: true)
        try await Task.sleep(for: .milliseconds(1300))
        #expect(try #require(editor(in: host)).string == "My own words")
    }
}
