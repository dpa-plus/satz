import AppKit
import Carbon.HIToolbox
import SatzKit

/// Puts the transcript where the user was typing.
///
/// There is no supported way to insert text into another application's text
/// field, so this does what every dictation tool does: put the text on the
/// pasteboard and synthesise Command+V. Without Accessibility the synthesised
/// keys go nowhere; then the text stays on the clipboard, nothing is lost,
/// and the user is told to press Command+V themselves.
///
/// Secure Input is not a reason to stop. It keeps apps from reading keys, not
/// from sending them, and an app can leave it on by mistake: on 07.10. the
/// Claude app held it for hours and every dictation ended on the clipboard.
@MainActor
enum Paster {

    enum Outcome: Equatable {
        /// ⌘V went out, the text was taken from the clipboard, and nothing
        /// says it did not go in. Most apps built on Electron (T3 Code,
        /// ChatGPT, Claude) show no text field to look at, so not being able
        /// to see it there is no reason to doubt it.
        case pasted
        /// ⌘V went out and nobody took the text from the clipboard. Never
        /// resend automatically: a busy app may still get to it.
        case unconfirmed
        /// On the clipboard but not inserted, with a reason to show the user.
        case clipboardOnly(String)
        /// Not inserted, and the transcript is not the clipboard fallback.
        /// The caller keeps it for another try, unless already cancelled.
        case notPasted(String)
    }

    // A menu insertion can arrive while a dictation is waiting on the other
    // app. It must not replace the first text before that app has taken it.
    private static var delivering = false
    private static var waiting: [CheckedContinuation<Void, Never>] = []

    static func serialized(_ operation: @MainActor () async -> Outcome) async -> Outcome {
        if delivering {
            await withCheckedContinuation { waiting.append($0) }
        }
        delivering = true
        defer {
            if waiting.isEmpty { delivering = false }
            else { waiting.removeFirst().resume() }
        }
        return await operation()
    }

    /// - Parameters:
    ///   - origin: the application the user was typing in when they started
    ///     speaking. An upload takes seconds, and people switch windows while
    ///     they wait, so the transcript is sent back where it was meant to go
    ///     rather than wherever happens to be frontmost now.
    ///   - keepsOnClipboard: the transcript stays on the clipboard afterwards,
    ///     instead of what was copied before.
    ///   - window, field: where the keyboard was in `origin` when the user
    ///     started; brought back first if the user went to another window of
    ///     the same app meanwhile.
    static func deliver(_ text: String, into origin: NSRunningApplication?, window: AXUIElement? = nil, field: AXUIElement? = nil,
                        keepsOnClipboard: Bool = false, shouldPaste: () -> Bool = { true }) async -> Outcome {
        await serialized {
            await insert(text, into: origin, window: window, field: field, keepsOnClipboard: keepsOnClipboard, shouldPaste: shouldPaste)
        }
    }

    private static func insert(_ text: String, into origin: NSRunningApplication?, window: AXUIElement?, field: AXUIElement?,
                               keepsOnClipboard: Bool, shouldPaste: () -> Bool) async -> Outcome {
        guard !text.isEmpty else { return .pasted }
        guard shouldPaste() else { return .notPasted(de("Abgebrochen", en: "Cancelled")) }

        let pasteboard = NSPasteboard.general
        let ours = put(text, on: pasteboard)
        guard ours >= 0 else { return .notPasted(de("Zwischenablage belegt", en: "Clipboard busy")) }

        if let blocker = whatIsBlockingPaste() {
            // Leave the transcript on the clipboard: it is the fallback.
            return abandon(ours, .clipboardOnly(blocker), on: pasteboard)
        }
        // Started while satz itself was in front (its settings, say): ⌘V
        // would go to satz, and with no field there the text went nowhere.
        guard let origin else {
            return abandon(ours, .clipboardOnly(de("Auf der Zwischenablage.", en: "On the clipboard.")), on: pasteboard)
        }
        guard !origin.isTerminated else {
            return abandon(ours, .clipboardOnly(de("Auf der Zwischenablage, die App wurde beendet.", en: "On the clipboard, the app was closed.")), on: pasteboard)
        }

        if IsSecureEventInputEnabled() { Log.note("paste: Secure Input is on (held by \(secureInputHolder())), sending ⌘V anyway") }
        // satz's own menu had the keyboard (the Insert button, or the menu
        // left open at the end of a dictation): ⌘V went to the menu.
        closeMenus()
        waitUntil(timeout: 0.2) { NSApp.keyWindow == nil }
        guard shouldPaste() else { return cancel(ours, on: pasteboard) }
        let activated = bringForward(origin)
        guard shouldPaste() else { return cancel(ours, on: pasteboard) }
        guard activated else {
            return abandon(ours, .clipboardOnly(de("Auf der Zwischenablage, die App ließ sich nicht aktivieren.", en: "On the clipboard, the app could not be brought forward.")), on: pasteboard)
        }
        let keyboard = AppKeyboard(origin)
        let restoration = restoreKeyboard(window: window, field: field, in: keyboard)
        guard shouldPaste() else { return cancel(ours, on: pasteboard) }
        switch restoration {
        case .restored: break
        case .windowGone:
            return abandon(ours, .clipboardOnly(de("Auf der Zwischenablage, das Fenster ist nicht mehr da.", en: "On the clipboard, the window is gone.")), on: pasteboard)
        case .fieldRefused:
            return abandon(ours, .clipboardOnly(de("Auf der Zwischenablage, das Textfeld ließ sich nicht mehr auswählen.", en: "On the clipboard, the text field could not be selected again.")), on: pasteboard)
        }
        // A web view may have rebuilt its editor. Verify and monitor the
        // live replacement, not the dead object captured at the start.
        let live = field.flatMap { resolvedField($0, in: keyboard) }
        return await paste(ours, on: pasteboard, into: live, in: keyboard, keepsOnClipboard: keepsOnClipboard,
                           shouldPaste: shouldPaste, stillFocused: {
            !isElsewhere(window: window, field: field, in: keyboard)
                && NSWorkspace.shared.frontmostApplication?.processIdentifier == origin.processIdentifier
        }, keys: sendCommandV)
    }

    /// Whether the app says that the keyboard is somewhere else than where
    /// the dictation started. Saying nothing is not that: Electron apps drop
    /// their accessibility objects while the user talks, and a busy app does
    /// not answer in time. The text went to the clipboard then, the cursor
    /// still in the field.
    static func isElsewhere(window: AXUIElement?, field: AXUIElement?, in keyboard: some KeyboardPlace) -> Bool {
        if let window {
            if let now = keyboard.focusedWindow {
                if !CFEqual(now, window) { return true }
            } else if keyboard.answers { return true }
        }
        guard let field, keyboard.focusedField != nil else { return false }
        return resolvedField(field, in: keyboard) == nil
    }

    // MARK: - Whether the field took it

    /// What a field says, just before ⌘V, about taking text.
    enum Editability: Equatable {
        /// Says it is editable.
        case editable
        /// Switched off: nothing goes in, so it gets no ⌘V at all.
        case disabled
        /// Says its text cannot be changed. A text view made read-only says
        /// this (14.10.: it kept the keyboard, nothing went in, and satz
        /// called it pasted), but so do terminals, which take ⌘V all the
        /// same. So ⌘V still goes out, and the field is looked at afterwards.
        case readOnly
        /// No editability information. Sending ⌘V alone cannot confirm a paste.
        case unknown
    }

    /// What a field shows, compared before and after ⌘V. Any part the
    /// field does not report is nil on both sides.
    struct FieldText: Equatable {
        var characters: Int?
        /// The caret: it moves even when a selection is replaced by text of
        /// the same length.
        var selection: NSRange?
        var value: String?
    }

    /// The text field roles. A field of one of these that says its value
    /// cannot be set is read-only; anything else that says so (a group, a
    /// label) was never a text field to begin with.
    private static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    /// What a field's answers come to; `AppKeyboard` asks, this decides.
    static func editability(valueSettable: Bool?, insideEditableWeb: Bool, enabled: Bool?, role: String?) -> Editability {
        if enabled == false { return .disabled }
        if valueSettable == true || insideEditableWeb { return .editable }
        guard valueSettable == false, let role, textRoles.contains(role) else { return .unknown }
        return .readOnly
    }

    /// Match the actual edit, not just a blinking caret, an unrelated
    /// keystroke or an editor that stopped answering. AX ranges use UTF-16.
    static func received(_ text: String, before: FieldText, after: FieldText) -> Bool {
        guard before != after else { return false }
        let length = (text as NSString).length
        if let old = before.value, let new = after.value {
            if let selection = before.selection {
                let source = old as NSString
                guard selection.location >= 0, selection.location <= source.length, selection.length >= 0,
                      selection.length <= source.length - selection.location else { return false }
                let expected = source.replacingCharacters(in: selection, with: text)
                return expected == new && (old != new || after.selection == NSRange(location: selection.location + length, length: 0))
            }
            return new.components(separatedBy: text).count > old.components(separatedBy: text).count
        }
        // Large fields may only expose the count and insertion point.
        guard let selection = before.selection, let start = before.characters, let end = after.characters,
              selection.location >= 0, selection.location <= start, selection.length >= 0,
              selection.length <= start - selection.location, start <= Int.max - length else { return false }
        return end == start - selection.length + length
            && after.selection == NSRange(location: selection.location + length, length: 0)
    }

    /// ⌘V into the field the keyboard is back in, then the clipboard handed
    /// back or kept.
    ///
    /// Waits up to `settle` seconds for the text to be taken from the
    /// clipboard, and then `grace` for the field to show it. Longer only for
    /// a field that says it is read-only: there an unchanged text means it was
    /// refused. Everywhere else an unchanged or unreadable field means
    /// nothing. 28.12.: 0.5.0 waited the whole 2.5 s after every dictation
    /// into T3 Code and ChatGPT, kept the next one from starting, and then
    /// said "Check paste" about text that had been there all along.
    static func paste(_ ours: Int, on pasteboard: NSPasteboard, into field: AXUIElement?, in keyboard: some KeyboardPlace,
                      keepsOnClipboard: Bool, settle: TimeInterval = 2.5, grace: TimeInterval = 0.25, shouldPaste: () -> Bool = { true },
                      stillFocused: () -> Bool = { true }, keys: () -> Void) async -> Outcome {
        let editability = field.map { keyboard.editability(of: $0) } ?? .unknown
        guard shouldPaste() else { return cancel(ours, on: pasteboard) }
        if editability == .disabled {
            return abandon(ours, .clipboardOnly(de("Das Textfeld ist deaktiviert.", en: "The text field is disabled.")), on: pasteboard)
        }
        let before = field.flatMap { keyboard.text(of: $0) }
        guard stillFocused() else {
            return abandon(ours, .clipboardOnly(de("Textfeld gewechselt.", en: "The focused field changed.")), on: pasteboard)
        }
        guard shouldPaste() else { return cancel(ours, on: pasteboard) }
        guard let loan = loans[pasteboard.name], loan.ours == ours, pasteboard.changeCount == ours else {
            return abandon(ours, .notPasted(de("Zwischenablage geändert", en: "Clipboard changed")), on: pasteboard)
        }
        let receipt = loan.receipt
        keys()
        // The destination may be busy for seconds. Yield to AppKit while
        // waiting so the pasteboard can service the request. The first reader
        // may be a clipboard manager (Spotlight is one): `grace` lets the app
        // itself get to it too.
        let sent = ContinuousClock.now
        let deadline = sent + .seconds(settle)
        var verified = false
        var last: FieldText?
        var delay = 15
        repeat {
            // Accessibility calls are synchronous. If the editor is waiting
            // for our promised data, service that first instead of blocking
            // each app on the other. Clipboard readers can include managers.
            if receipt.read, let field, let before {
                last = keyboard.text(of: field)
                if let last, received(receipt.text, before: before, after: last) {
                    verified = true
                    break
                }
            }
            let now = ContinuousClock.now
            if Task.isCancelled || pasteboard.changeCount != ours || now >= deadline { break }
            let mayBeRefused = editability == .readOnly && before != nil && last == before
            if receipt.read, !mayBeRefused, now >= sent + .seconds(grace) { break }
            try? await Task.sleep(for: .milliseconds(delay))
            delay = min(delay * 2, 120)
        } while true

        if !verified, editability == .readOnly, let before, last == before, pasteboard.changeCount == ours {
            return abandon(ours, .clipboardOnly(de("Text nicht angenommen.", en: "The field did not take the text.")), on: pasteboard)
        }
        // Before `materialize`, which reads the clipboard itself.
        let taken = receipt.read
        if keepsOnClipboard {
            materialize(ours, on: pasteboard)
        } else {
            // Not seen in the field: a busy app may read it after a clipboard
            // manager did, so the old clipboard comes back a little later.
            handBackSoon(ours, on: pasteboard, after: taken && !verified ? .seconds(2.5) : .seconds(1), waitForRead: !taken)
        }
        Log.note("paste: \(verified ? "seen in the field" : taken ? "taken from the clipboard, not seen in the field" : "nobody took it from the clipboard")")
        return taken ? .pasted : .unconfirmed
    }

    /// Promising the string lets us observe the first actual clipboard read.
    /// No polling of clipboard contents, and no global event monitor.
    private final class Receipt: NSObject, NSPasteboardItemDataProvider {
        let text: String
        private let lock = NSLock()
        private var requested = false
        var read: Bool { lock.withLock { requested } }
        init(_ text: String) { self.text = text }
        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            if item.setString(text, forType: type) { lock.withLock { requested = true } }
        }
    }

    // MARK: - The clipboard on loan

    /// What the user had on the clipboard before the transcript took its
    /// place, and whether it is satz's to give back.
    private struct Loan {
        let receipt: Receipt
        let previous: [NSPasteboardItem]
        /// The pasteboard's change count right after the transcript went on
        /// it. While the count is still this, nobody has copied anything since.
        let ours: Int
        var restore: Task<Void, Never>?
    }
    // Change counts are unique only within a single pasteboard.
    private static var loans: [NSPasteboard.Name: Loan] = [:]

    /// Puts `text` on the clipboard and remembers what was there. Returns the
    /// change count that says the transcript is still what is on it.
    static func put(_ text: String, on pasteboard: NSPasteboard) -> Int {
        // A paste right after another (Insert while a dictation finishes)
        // keeps the clipboard the user had before both: saved now, it was the
        // first transcript, and that came back instead. Only while that
        // transcript is still what is on the clipboard: something copied in
        // between is the user's, and is what comes back this time.
        let previous: [NSPasteboardItem]
        let initial = pasteboard.changeCount
        if let loan = loans[pasteboard.name], pasteboard.changeCount == loan.ours {
            previous = loan.previous
        } else {
            previous = copy(of: pasteboard)
        }
        let receipt = Receipt(text)
        let item = NSPasteboardItem()
        guard item.setDataProvider(receipt, forTypes: [.string]), pasteboard.changeCount == initial else { return -1 }
        loans[pasteboard.name]?.restore?.cancel()
        loans[pasteboard.name] = nil
        let cleared = pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            putBack(previous, on: pasteboard, ifStill: cleared)
            return -1
        }
        let ours = pasteboard.changeCount
        loans[pasteboard.name] = Loan(receipt: receipt, previous: previous, ours: ours)
        return ours
    }

    /// Fulfil a promised item before releasing its provider. Clipboard
    /// fallbacks and explicitly kept dictations must survive quitting.
    private static func materialize(_ ours: Int, on pasteboard: NSPasteboard) {
        guard loans[pasteboard.name]?.ours == ours else { return }
        if pasteboard.changeCount == ours { _ = pasteboard.string(forType: .string) }
        loans[pasteboard.name] = nil
    }

    /// The paste did not go out: the transcript stays on the clipboard as the
    /// fallback, and nothing is given back over it.
    private static func abandon(_ ours: Int, _ outcome: Outcome, on pasteboard: NSPasteboard) -> Outcome {
        materialize(ours, on: pasteboard)
        if case .clipboardOnly = outcome, pasteboard.changeCount != ours {
            return .notPasted(de("Zwischenablage geändert", en: "Clipboard changed"))
        }
        return outcome
    }

    /// No key was sent: cancel only this delivery's loan, never a newer
    /// copy or another delivery that arrived while focus was being restored.
    private static func cancel(_ ours: Int, on pasteboard: NSPasteboard) -> Outcome {
        if loans[pasteboard.name]?.ours == ours { restorePendingNow(on: pasteboard) }
        return .notPasted(de("Abgebrochen", en: "Cancelled"))
    }

    /// Even after a timeout, do not put unrelated clipboard data in
    /// front of a late reader. Restore after a read, a user copy or quit.
    static func handBackSoon(_ ours: Int, on pasteboard: NSPasteboard, after delay: Duration = .seconds(1), waitForRead: Bool = false) {
        // The loan may be another paste's by now.
        guard loans[pasteboard.name]?.ours == ours else { return }
        loans[pasteboard.name]?.restore = Task { @MainActor in
            // A completely ignored shortcut must not leave the clipboard
            // borrowed forever. The card still has Copy on a timeout.
            let deadline = ContinuousClock.now + .seconds(12)
            while waitForRead, let active = loans[pasteboard.name], active.ours == ours,
                  !active.receipt.read, pasteboard.changeCount == ours, ContinuousClock.now < deadline {
                guard !Task.isCancelled else { return }
                try? await Task.sleep(for: .milliseconds(150))
            }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, loans[pasteboard.name]?.ours == ours else { return }
            restorePendingNow(on: pasteboard)
        }
    }

    /// Also used on quit, when a delayed handback cannot run.
    static func restorePendingNow(on pasteboard: NSPasteboard = .general) {
        guard let pending = loans[pasteboard.name] else { return }
        pending.restore?.cancel()
        loans[pasteboard.name] = nil
        putBack(pending.previous, on: pasteboard, ifStill: pending.ours)
    }

    /// Set by the app: closes satz's menu bar panel.
    static var closeMenus: @MainActor () -> Void = {}

    /// nil when a synthesised Command+V will actually arrive somewhere.
    static func whatIsBlockingPaste() -> String? {
        if !AXIsProcessTrusted() {
            return de("Auf der Zwischenablage. satz braucht Bedienungshilfen-Zugriff zum Einfügen.", en: "On the clipboard. satz needs Accessibility access to paste.")
        }
        return nil
    }

    /// The app that switched Secure Input on, for the log.
    static func secureInputHolder() -> String {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              let pid = session["kCGSSessionSecureInputPID"] as? Int32 else { return "?" }
        return NSRunningApplication(processIdentifier: pid)?.localizedName ?? "process \(pid)"
    }

    /// Opens System Settings at the Accessibility pane, and prompts the first time.
    static func requestAccessibility() {
        // The literal rather than kAXTrustedCheckOptionPrompt: that constant is
        // an unannotated global var, which Swift 6 rejects as shared mutable
        // state. Its value is this string and has been since the API shipped.
        let options = ["AXTrustedCheckOptionPrompt": true]
        AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    // MARK: - Private

    /// The app comes to the front before ⌘V, and ⌘V waits until it is
    /// there: after a fixed 120 ms it sometimes went to whatever app was in
    /// front instead. False if it never comes.
    private static func bringForward(_ origin: NSRunningApplication) -> Bool {
        let isFront = { NSWorkspace.shared.frontmostApplication?.processIdentifier == origin.processIdentifier }
        if isFront() { return true }
        origin.activate()
        waitUntil(timeout: 1, isFront)
        guard isFront() else { return false }
        // Front is not yet the key window taking keys: a beat more.
        waitUntil(timeout: 0.05) { false }
        return true
    }

    /// What bringing the keyboard back came to.
    enum Restoration: Equatable {
        /// The known window and field were restored.
        case restored
        /// The window was closed or will not come forward.
        case windowGone
        /// The field would not take the keyboard back, or the app still puts
        /// it somewhere else. ⌘V would type into the wrong field.
        case fieldRefused
    }

    /// Whether the keyboard is back in the window and field the dictation
    /// started in. Losing a known destination is different from never
    /// having had the information (some apps expose no field).
    static func bringBack(window: AXUIElement?, field: AXUIElement?, in keyboard: some KeyboardPlace) -> Bool {
        restoreKeyboard(window: window, field: field, in: keyboard) == .restored
    }

    /// Brings the window and field the dictation started in back, if the user
    /// went to another window or field of the same app meanwhile.
    static func restoreKeyboard(window: AXUIElement?, field: AXUIElement?, in keyboard: some KeyboardPlace) -> Restoration {
        let current = keyboard.focusedWindow
        if window != nil && current == nil && keyboard.answers { return .windowGone }
        if let window, let now = current, !CFEqual(now, window) {
            // Still there? A closed window answers no more.
            guard keyboard.exists(window) else { return .windowGone }
            keyboard.bringForward(window)
            waitUntil(timeout: 0.5) { keyboard.focusedWindow.map { CFEqual($0, window) } ?? false }
            guard keyboard.focusedWindow.map({ CFEqual($0, window) }) ?? false else { return .windowGone }
        }
        // The right window says nothing about the field in it: the user may
        // have clicked into another one while the text was on its way.
        guard let field, !(keyboard.focusedField.map { isIn($0, field, keyboard) } ?? false) else { return .restored }
        // A page that redrew its form has no such field any more, and the
        // request fails while another field has the keyboard. Asking is not
        // enough: ⌘V followed into the wrong field.
        let accepted = keyboard.requestFocus(field)
        waitUntil(timeout: 0.2) { keyboard.focusedField.map { isIn($0, field, keyboard) } ?? false }
        guard let focused = keyboard.focusedField else {
            // Nothing says the keyboard is anywhere else. The app took the
            // request, or it no longer knows the field because it dropped all
            // its accessibility objects (Electron does, when nobody has asked
            // for them for a while), or it is too busy to answer.
            if accepted || !keyboard.exists(field) || !keyboard.answers { return .restored }
            Log.note("paste: field refused, the app names no focused field and refused the request")
            return .fieldRefused
        }
        if isIn(focused, field, keyboard) { return .restored }
        // Electron apps rebuild their accessibility objects while the user
        // talks (Chromium switches the tree off when nobody asks and builds
        // it again): the captured field is gone, and one in the same place
        // has the keyboard. 20.10.: three dictations into Claude ended on the
        // clipboard so, the keyboard still in the composer.
        let then = rememberedPrint(of: field)
        let there = keyboard.fingerprint(of: focused)
        let gone = !keyboard.exists(field)
        if gone, let then, let there, then.matches(there) {
            Log.note("paste: the text field was rebuilt, the one in its place has the keyboard")
            return .restored
        }
        // Why, without any text: the next report says which case it was.
        Log.note("paste: field refused, captured \(gone ? "gone" : "still there") \(then?.summary ?? "unknown"), keyboard in \(there?.summary ?? "unknown"), request \(accepted ? "accepted" : "refused")")
        return .fieldRefused
    }

    private static func resolvedField(_ field: AXUIElement, in keyboard: some KeyboardPlace) -> AXUIElement? {
        guard let now = keyboard.focusedField else { return nil }
        if isIn(now, field, keyboard) { return field }
        guard !keyboard.exists(field), let original = rememberedPrint(of: field),
              let current = keyboard.fingerprint(of: now), original.matches(current) else { return nil }
        return now
    }

    /// Whether the keyboard is in `field` or in a part of it: some web views
    /// name the paragraph inside an editor as focused, not the editor.
    private static func isIn(_ focused: AXUIElement, _ field: AXUIElement, _ keyboard: some KeyboardPlace) -> Bool {
        var element: AXUIElement? = focused
        for _ in 0 ..< 8 {
            guard let current = element else { return false }
            if CFEqual(current, field) { return true }
            element = keyboard.parent(of: current)
        }
        return false
    }

    // MARK: - What a field looked like

    /// Where a text field was and what kind it was, read when the dictation
    /// started. Accessibility objects can be rebuilt meanwhile; the place
    /// and kind of a field cannot change without it being another one.
    struct FieldPrint: Equatable {
        var role: String?
        var subrole: String?
        /// The page's id for the element (AXDOMIdentifier) where it has one.
        var identifier: String?
        /// In screen points, top-left origin, as Accessibility reports it.
        var frame: CGRect?

        /// Same kind, and the same id, or with no id the same place. A
        /// composer grows from its bottom edge while it holds text, so either
        /// edge may stay put.
        func matches(_ other: FieldPrint) -> Bool {
            guard let role, role == other.role, subrole == other.subrole else { return false }
            if identifier?.isEmpty == false || other.identifier?.isEmpty == false { return identifier == other.identifier }
            guard let a = frame, let b = other.frame else { return false }
            let near = { (x: CGFloat, y: CGFloat) in abs(x - y) <= 4 }
            return near(a.minX, b.minX) && near(a.width, b.width) && (near(a.minY, b.minY) || near(a.maxY, b.maxY))
        }

        /// For the log: kind, id and place, never any text.
        var summary: String {
            let place = frame.map { String(format: "%.0f,%.0f %.0fx%.0f", $0.minX, $0.minY, $0.width, $0.height) } ?? "no frame"
            return "\(role ?? "?")\(subrole.map { "/" + $0 } ?? "")\(identifier.map { " #" + $0 } ?? "") \(place)"
        }
    }

    /// The prints of the last few captured fields, by element.
    private static var prints: [(element: AXUIElement, print: FieldPrint)] = []

    static func remember(_ print: FieldPrint, of element: AXUIElement) {
        forget(element)
        prints.append((element, print))
        if prints.count > 8 { prints.removeFirst(prints.count - 8) }
    }

    static func forget(_ element: AXUIElement) {
        prints.removeAll { CFEqual($0.element, element) }
    }

    static func rememberedPrint(of element: AXUIElement) -> FieldPrint? {
        prints.last { CFEqual($0.element, element) }?.print
    }

    /// Reads an element's print through Accessibility; nil where it says nothing.
    nonisolated static func print(of element: AXUIElement) -> FieldPrint? {
        AXUIElementSetMessagingTimeout(element, 0.25)
        func value(_ attribute: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
        }
        func point(_ attribute: String) -> CGPoint? {
            guard let raw = value(attribute), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
            var point = CGPoint.zero
            return AXValueGetValue(raw as! AXValue, .cgPoint, &point) ? point : nil
        }
        func size(_ attribute: String) -> CGSize? {
            guard let raw = value(attribute), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
            var size = CGSize.zero
            return AXValueGetValue(raw as! AXValue, .cgSize, &size) ? size : nil
        }
        let role = value(kAXRoleAttribute) as? String
        guard role != nil else { return nil }
        let frame = point(kAXPositionAttribute).flatMap { origin in size(kAXSizeAttribute).map { CGRect(origin: origin, size: $0) } }
        return FieldPrint(role: role, subrole: value(kAXSubroleAttribute) as? String,
                          identifier: value("AXDOMIdentifier") as? String, frame: frame)
    }

    /// Lets the main run loop go on (activation and window changes arrive on
    /// it) until the condition holds or the time is up.
    private static func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.current.run(mode: .default, before: min(deadline, Date().addingTimeInterval(0.02)))
        }
    }

    /// Everything on the clipboard, in every form it was offered in. Only the
    /// plain text was kept before, so a copied picture or file was gone after
    /// one dictation.
    static func copy(of pasteboard: NSPasteboard) -> [NSPasteboardItem] {
        (pasteboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
    }

    /// Hands the clipboard back once the transcript has been pasted. Dictating
    /// should not destroy whatever the user had copied, but only while the
    /// transcript is still what is there: something copied in the meantime
    /// stays. A clipboard that was empty becomes empty again, so a dictation
    /// does not stay behind on it.
    static func putBack(_ previous: [NSPasteboardItem], on pasteboard: NSPasteboard, ifStill ours: Int) {
        guard pasteboard.changeCount == ours else { return }
        pasteboard.clearContents()
        if !previous.isEmpty { pasteboard.writeObjects(previous) }
    }

    /// The key that types "v" with ⌘ in the current keyboard layout. Paste is
    /// ⌘ and the letter, not the place: on Dvorak the US V key is K, and ⌘K
    /// went out instead.
    private static func keyForCommandV() -> CGKeyCode {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return CGKeyCode(kVK_ANSI_V) }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { bytes -> CGKeyCode in
            guard let layout = bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return CGKeyCode(kVK_ANSI_V) }
            for code in 0 ..< 128 {
                var dead: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), UInt32((cmdKey >> 8) & 0xFF),
                                            UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &length, &chars)
                if status == noErr, length == 1, chars[0] == UniChar(UInt8(ascii: "v")) { return CGKeyCode(code) }
            }
            return CGKeyCode(kVK_ANSI_V)
        }
    }

    private static func sendCommandV() {
        // .combinedSessionState so the event carries the real modifier state of
        // the session rather than a private one, which some applications check.
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return }
        let v = keyForCommandV()

        let down = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand

        down?.post(tap: .cgAnnotatedSessionEventTap)
        up?.post(tap: .cgAnnotatedSessionEventTap)
    }
}

/// Where the keyboard is in one app, and how to move it. What `Paster` asks
/// of Accessibility, so the order of its steps can be tested without another
/// app's windows.
@MainActor
protocol KeyboardPlace {
    var focusedWindow: AXUIElement? { get }
    var focusedField: AXUIElement? { get }
    /// False while the app is too busy to say anything about itself.
    var answers: Bool { get }
    /// False once the window has been closed.
    func exists(_ window: AXUIElement) -> Bool
    func bringForward(_ window: AXUIElement)
    func focus(_ field: AXUIElement)
    /// `focus`, saying whether the app took the request.
    func requestFocus(_ field: AXUIElement) -> Bool
    /// Whether the field takes text, as far as the app says.
    func editability(of field: AXUIElement) -> Paster.Editability
    /// What the field shows now; nil where the app does not say.
    func text(of field: AXUIElement) -> Paster.FieldText?
    /// The element's kind and place, to recognise it after a rebuild.
    func fingerprint(of element: AXUIElement) -> Paster.FieldPrint?
    /// The element around it; nil at the top or where the app does not say.
    func parent(of element: AXUIElement) -> AXUIElement?
}

extension KeyboardPlace {
    var answers: Bool { true }

    /// A place that cannot tell is taken at its word; `Paster` looks at the
    /// focused field afterwards either way.
    func requestFocus(_ field: AXUIElement) -> Bool {
        focus(field)
        return true
    }

    /// A place that says nothing is pasted into as before these checks.
    func editability(of field: AXUIElement) -> Paster.Editability { .unknown }
    func text(of field: AXUIElement) -> Paster.FieldText? { nil }
    func fingerprint(of element: AXUIElement) -> Paster.FieldPrint? { nil }
    func parent(of element: AXUIElement) -> AXUIElement? { nil }
}

/// The keyboard of a running app, through Accessibility.
@MainActor
struct AppKeyboard: KeyboardPlace {
    private let app: AXUIElement

    init(_ origin: NSRunningApplication) {
        app = AXUIElementCreateApplication(origin.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.25)
    }

    var focusedWindow: AXUIElement? { element(kAXFocusedWindowAttribute) }
    var focusedField: AXUIElement? { element(kAXFocusedUIElementAttribute) }

    var answers: Bool {
        var role: CFTypeRef?
        return AXUIElementCopyAttributeValue(app, kAXRoleAttribute as CFString, &role) != .cannotComplete
    }

    func exists(_ window: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(window, 0.25)
        var role: CFTypeRef?
        return AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &role) == .success
    }

    func bringForward(_ window: AXUIElement) {
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(app, kAXFocusedWindowAttribute as CFString, window)
    }

    func focus(_ field: AXUIElement) {
        _ = requestFocus(field)
    }

    func requestFocus(_ field: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(field, 0.25)
        return AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    func editability(of field: AXUIElement) -> Paster.Editability {
        AXUIElementSetMessagingTimeout(field, 0.25)
        var settable: DarwinBoolean = false
        let asked = AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &settable)
        // Browsers mark what lies inside an editable page; the keyboard can
        // sit on a part of a rich editor whose own value is not settable.
        let ancestor = value(of: "AXEditableAncestor", in: field)
        return Paster.editability(valueSettable: asked == .success ? settable.boolValue : nil,
                                  insideEditableWeb: ancestor.map { CFGetTypeID($0) == AXUIElementGetTypeID() } ?? false,
                                  enabled: value(of: kAXEnabledAttribute, in: field) as? Bool,
                                  role: value(of: kAXRoleAttribute, in: field) as? String)
    }

    func text(of field: AXUIElement) -> Paster.FieldText? {
        AXUIElementSetMessagingTimeout(field, 0.25)
        let characters = value(of: kAXNumberOfCharactersAttribute, in: field) as? Int
        var selection: NSRange?
        if let range = value(of: kAXSelectedTextRangeAttribute, in: field), CFGetTypeID(range) == AXValueGetTypeID() {
            var cf = CFRange()
            if AXValueGetValue(range as! AXValue, .cfRange, &cf) { selection = NSRange(location: cf.location, length: cf.length) }
        }
        // The whole text only while it is short: a terminal's is its entire
        // scrollback, and it is read again every few milliseconds.
        let text = (characters ?? 0) <= 20_000 ? value(of: kAXValueAttribute, in: field) as? String : nil
        guard characters != nil || selection != nil || text != nil else { return nil }
        return Paster.FieldText(characters: characters, selection: selection, value: text)
    }

    func fingerprint(of element: AXUIElement) -> Paster.FieldPrint? {
        Paster.print(of: element)
    }

    func parent(of element: AXUIElement) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(element, 0.25)
        guard let parent = value(of: kAXParentAttribute, in: element), CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
        return (parent as! AXUIElement)
    }

    private func value(of attribute: String, in field: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(field, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    private func element(_ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
}
