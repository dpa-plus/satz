import AppKit
import Testing
@testable import SatzMac

@MainActor
private final class ReceivingEditor: KeyboardPlace {
    let area = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 120))
    let focusedField: AXUIElement? = AXUIElementCreateApplication(301)
    var focusedWindow: AXUIElement? { nil }
    func exists(_ window: AXUIElement) -> Bool { true }
    func bringForward(_ window: AXUIElement) {}
    func focus(_ field: AXUIElement) {}
    func editability(of field: AXUIElement) -> Paster.Editability { .editable }
    func text(of field: AXUIElement) -> Paster.FieldText? {
        .init(characters: area.string.utf16.count, selection: area.selectedRange(), value: area.string)
    }

    func take(_ message: String, on board: NSPasteboard, after delay: Duration) async -> Paster.Outcome {
        await Paster.serialized {
            let ours = Paster.put(message, on: board)
            return await Paster.paste(ours, on: board, into: focusedField, in: self, keepsOnClipboard: false) {
                Task { @MainActor in
                    try? await Task.sleep(for: delay)
                    _ = area.readSelection(from: board, type: .string)
                }
            }
        }
    }
}

extension ClipboardTests {
    @Suite(.serialized) @MainActor
    struct PasteReceiptTests {
        private func privateBoard() -> NSPasteboard {
            let board = NSPasteboard(name: .init("satz.receipt.\(UUID().uuidString)"))
            board.clearContents()
            board.setString("Before", forType: .string)
            return board
        }

        @Test func privateClipboardsWithTheSameChangeCountRestoreIndependently() {
            let first = privateBoard(), second = privateBoard()
            defer { first.releaseGlobally(); second.releaseGlobally() }
            second.clearContents()
            second.setString("Second copy", forType: .string)
            first.clearContents()
            first.setString("First copy", forType: .string)
            _ = Paster.put("First draft", on: first)
            _ = Paster.put("Second draft", on: second)
            Paster.restorePendingNow(on: second)
            Paster.restorePendingNow(on: first)
            #expect(first.string(forType: .string) == "First copy")
            #expect(second.string(forType: .string) == "Second copy")
        }

        @Test func aSlowNativeEditorAndAFollowingPasteReceiveTheirOwnWords() async throws {
            let board = privateBoard()
            defer { Paster.restorePendingNow(on: board); board.releaseGlobally() }
            let a = ReceivingEditor(), b = ReceivingEditor()
            let first = Task { await a.take("Grüße 👋", on: board, after: .milliseconds(1320)) }
            try await Task.sleep(for: .milliseconds(150))
            let second = await b.take("مرحبا", on: board, after: .milliseconds(40))
            #expect(await first.value == .pasted)
            #expect(second == .pasted)
            #expect(a.area.string == "Grüße 👋")
            #expect(b.area.string == "مرحبا")
            Paster.restorePendingNow(on: board)
            #expect(board.string(forType: .string) == "Before")
        }

        @Test func unobservedPasteStaysAvailableToALateReader() async throws {
            let board = privateBoard()
            defer { Paster.restorePendingNow(on: board); board.releaseGlobally() }
            let editor = ReceivingEditor()
            var sends = 0
            let ours = Paster.put("Delayed", on: board)
            let result = await Paster.paste(ours, on: board, into: editor.focusedField, in: editor,
                                            keepsOnClipboard: false, settle: 0.01) { sends += 1 }
            #expect(result == .unconfirmed)
            #expect(sends == 1)
            try await Task.sleep(for: .milliseconds(1150))
            _ = editor.area.readSelection(from: board, type: .string)
            #expect(editor.area.string == "Delayed")
            try await Task.sleep(for: .milliseconds(1400))
            #expect(board.string(forType: .string) == "Before")
        }

        @Test func clipboardManagerReadDoesNotCountAndUserCopyWins() async {
            let board = privateBoard()
            defer { Paster.restorePendingNow(on: board); board.releaseGlobally() }
            let editor = ReceivingEditor()
            let ours = Paster.put("Dictation", on: board)
            let result = await Paster.paste(ours, on: board, into: editor.focusedField, in: editor, keepsOnClipboard: false) {
                _ = board.string(forType: .string)
                board.clearContents()
                board.setString("New user copy", forType: .string)
            }
            #expect(result == .unconfirmed)
            Paster.restorePendingNow(on: board)
            #expect(board.string(forType: .string) == "New user copy")
        }

        @Test func changedFocusStopsBeforeKeystroke() async {
            let board = privateBoard()
            defer { Paster.restorePendingNow(on: board); board.releaseGlobally() }
            let editor = ReceivingEditor()
            let ours = Paster.put("Safe fallback", on: board)
            var sent = false
            let result = await Paster.paste(ours, on: board, into: editor.focusedField, in: editor,
                                            keepsOnClipboard: false, stillFocused: { false }) { sent = true }
            guard case .clipboardOnly = result else { Issue.record("Expected clipboard fallback"); return }
            #expect(!sent)
            #expect(board.string(forType: .string) == "Safe fallback")
            #expect(Paster.editability(valueSettable: true, insideEditableWeb: true, enabled: false, role: "AXTextField") == .disabled)
        }

        @Test func unrelatedEditIsNotConfirmation() {
            let before = Paster.FieldText(characters: 3, selection: NSRange(location: 1, length: 1), value: "abc")
            let wrong = Paster.FieldText(characters: 3, selection: NSRange(location: 2, length: 0), value: "axc")
            #expect(!Paster.received("y", before: before, after: wrong))
            #expect(Paster.received("x", before: before, after: wrong))
        }

        @Test func historyOffHasACopyActionWithoutAnAutomaticRetry() async throws {
            let session = Session(preferences: Preferences(defaults: nil), history: History(limit: 0), discarded: Discarded())
            var pasted = 0, copies: [String] = []
            session.pasteText = { _, _, _, _, _, _ in pasted += 1; return .unconfirmed }
            session.copyText = { copies.append($0) }
            session.stage(.paused, text: "Ready")
            session.press()
            for _ in 0..<100 where session.phase != .unconfirmed { try await Task.sleep(for: .milliseconds(10)) }
            #expect(session.phase == .unconfirmed)
            session.retry()
            session.copyUnconfirmed()
            #expect(pasted == 1)
            #expect(copies == ["Ready"])
            #expect(session.recoveryText == nil)
            session.discard()
        }
    }
}
