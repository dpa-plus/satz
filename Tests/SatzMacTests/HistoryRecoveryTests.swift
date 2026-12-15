import Foundation
import SatzKit
import Testing
@testable import SatzMac

@MainActor
struct HistoryRecoveryTests {
    private let manager = FileManager.default

    private func withFile(_ body: (URL) throws -> Void) throws {
        let folder = manager.temporaryDirectory.appendingPathComponent("satz-history-\(UUID().uuidString)")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? manager.removeItem(at: folder)
        }
        try body(folder.appendingPathComponent("history.json"))
    }

    private func backups(_ file: URL) throws -> [URL] {
        try manager.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("history.json.recovery-") }
    }

    /// The second of four rows has the wrong type for its date. The other
    /// three should still be visible and in order, even after another save.
    private func damage(_ file: URL) throws -> Data {
        let seed = History(file: file)
        for i in 1...4 {
            seed.add("Row \(i)", app: nil, pasted: true, original: "Spoken \(i)", cleanup: "ok")
        }
        var rows = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        rows[1]["date"] = "invalid"
        let data = try JSONSerialization.data(withJSONObject: rows)
        try data.write(to: file)
        return data
    }

    @Test func oneDamagedDatePreservesThreeRowsAndTheOriginalOnTheNextSave() throws {
        try withFile { file in
            let raw = try damage(file)
            let history = History(file: file)
            #expect(history.entries.map(\.text) == ["Row 4", "Row 2", "Row 1"])
            #expect(history.entries.last?.original == "Spoken 1")
            #expect(history.incomplete && history.storageWarningTitle != nil)
            #expect(history.storageWarningDetail != nil && history.canClear)
            #expect(try Data(contentsOf: file) == raw)
            history.add("New", app: nil, pasted: true)
            #expect(history.storageFailure == nil)
            let copies = try backups(file)
            try #require(copies.count == 1)
            #expect(try Data(contentsOf: copies[0]) == raw)
            #expect(try manager.attributesOfItem(atPath: copies[0].path)[.posixPermissions] as? Int == 0o600)
            let restored = History(file: file)
            #expect(restored.entries == history.entries)
            #expect(restored.incomplete)
            restored.add("Again", app: nil, pasted: true)
            #expect(try backups(file).count == 1)
            restored.clear()
            #expect(try backups(file).isEmpty)
            #expect(!manager.fileExists(atPath: file.path))
            #expect(!restored.canClear && restored.storageWarningTitle == nil)
        }
    }

    @Test func truncatedFileIsPreservedBeforeOverwriteAndOffDeletesRecoveryCopiesOnRelaunch() throws {
        try withFile { file in
            let original = Data(#"[{"text":"incomplete""#.utf8)
            try original.write(to: file)
            let history = History(file: file)
            #expect(history.entries.isEmpty && history.canClear)
            #expect(history.incomplete)
            history.add("New dictation", app: nil, pasted: false)
            let backup = try #require(try backups(file).first)
            #expect(try Data(contentsOf: backup) == original)
            #expect(History(file: file).entries.first?.text == "New dictation")
            let unrelated = file.appendingPathExtension("recovery-user")
            try Data("unrelated".utf8).write(to: unrelated)
            let off = History(file: file, limit: 0)
            #expect(off.storageFailure == nil && off.entries.isEmpty)
            #expect(!manager.fileExists(atPath: backup.path))
            #expect(!manager.fileExists(atPath: file.path))
            #expect(manager.fileExists(atPath: unrelated.path))
        }
    }

    @Test func readableAndUnreadableRowsStaySeparateWhenRemovingOrTrimming() throws {
        try withFile { file in
            _ = try damage(file)
            let history = History(file: file)
            let newest = try #require(history.entries.first)
            history.remove(newest)
            history.limit = 1
            let backup = try #require(try backups(file).first)
            let data = try Data(contentsOf: backup)
            let rows = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
            #expect(rows.compactMap { $0["text"] as? String } == ["Row 3", "Row 2"])
            #expect(History(file: file).entries.map(\.text) == ["Row 2"])
            history.limit = 0
            #expect(try backups(file).isEmpty)
        }
    }

    @Test func deniedReadCannotReplaceSavedHistoryAndRecoveryMergesNewerRows() throws {
        try withFile { file in
            History(file: file).add("Already saved", app: nil, pasted: true)
            let raw = try Data(contentsOf: file)
            try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
            guard !manager.isReadableFile(atPath: file.path) else { return }
            let history = History(file: file)
            #expect(history.storageFailure == .reading && history.canClear)
            history.add("Before recovery", app: nil, pasted: false)
            #expect(history.storageFailure == .saving)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            #expect(try Data(contentsOf: file) == raw)
            history.add("After recovery", app: nil, pasted: true)
            #expect(history.storageWarningTitle == nil)
            #expect(History(file: file).entries.map(\.text) == ["After recovery", "Before recovery", "Already saved"])
            #expect(try backups(file).isEmpty)
        }
    }

    @Test func aFailedRecoveryCopyBlocksReplacementUntilSavingWorks() throws {
        try withFile { file in
            let raw = try damage(file)
            let history = History(file: file)
            let folder = file.deletingLastPathComponent()
            try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
            history.add("Pending", app: nil, pasted: true)
            #expect(history.storageFailure == .saving && history.entries.count == 4)
            #expect(try Data(contentsOf: file) == raw)
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            history.add("Next", app: nil, pasted: true)
            #expect(history.incomplete && history.storageFailure == nil)
            let backup = try #require(try backups(file).first)
            #expect(try Data(contentsOf: backup) == raw)
            #expect(History(file: file).entries.map(\.text) == ["Next", "Pending", "Row 4", "Row 2", "Row 1"])
        }
    }

    @Test func oldAndUnconfirmedEntriesRoundTripWithoutSpuriousRecovery() throws {
        try withFile { file in
            let history = History(file: file)
            history.add("Old", app: "TextEdit", pasted: true)
            history.add("Clipboard", app: nil, pasted: false)
            history.add("Unknown", app: "Other", pasted: false, pasteUnconfirmed: true)
            let loaded = History(file: file)
            #expect(loaded.entries.map(\.pasteUnconfirmed) == [true, nil, nil])
            #expect(loaded.storageWarningTitle == nil && !loaded.incomplete)
            #expect(try backups(file).isEmpty)
            let rows = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
            #expect(rows[0]["pasteUnconfirmed"] as? Bool == true)
            #expect(rows[1]["pasteUnconfirmed"] == nil && rows[2]["pasteUnconfirmed"] == nil)
        }
    }

    @Test func aSecondDamagedFileCannotOverwriteTheFirstRecoveryCopy() throws {
        try withFile { file in
            let first = try damage(file)
            History(file: file).add("More", app: nil, pasted: true)
            let second = Data("[{},null,23]".utf8)
            try second.write(to: file)
            let history = History(file: file)
            #expect(history.incomplete && history.entries.isEmpty)
            history.add("New", app: nil, pasted: false)
            let retained = try backups(file).map { try Data(contentsOf: $0) }
            #expect(retained.count == 2 && retained.contains(first) && retained.contains(second))
            history.clear()
            #expect(try backups(file).isEmpty)
            #expect(!history.canClear)
        }
    }

    @Test func anUnexpectedBackupDirectoryNeverGetsRemovedAndDoesNotBlockClearingOtherFiles() throws {
        try withFile { file in
            _ = try damage(file)
            let history = History(file: file)
            history.add("Later", app: nil, pasted: true)
            let blocker = file.appendingPathExtension("recovery-\(UUID().uuidString)")
            try manager.createDirectory(at: blocker, withIntermediateDirectories: false)
            history.clear()
            #expect(history.storageFailure == .deleting)
            #expect(history.canClear && history.entries.isEmpty)
            #expect(!manager.fileExists(atPath: file.path))
            #expect(manager.fileExists(atPath: blocker.path))
            #expect(try backups(file).count == 1)
            try manager.removeItem(at: blocker)
            history.add("After recovery", app: nil, pasted: false)
            #expect(history.storageWarningTitle == nil)
            #expect(History(file: file).entries.map(\.text) == ["After recovery"])
        }
    }

    @Test func invalidFragmentsAroundValidMultilingualRowsDoNotPreventRecovery() throws {
        try withFile { file in
            let history = History(file: file)
            history.add("شكرًا", app: "TextEdit", pasted: false)
            history.add("Grüße\nnoch einmal", app: "Notes", pasted: false, pasteUnconfirmed: true)
            let rows = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
            let mixed: [Any] = [NSNull(), rows[0], ["text": "Missing metadata"], rows[1], 42]
            let data = try JSONSerialization.data(withJSONObject: mixed)
            try data.write(to: file)
            let recovered = History(file: file)
            #expect(recovered.incomplete && recovered.entries == history.entries)
            recovered.add("Next", app: nil, pasted: true)
            let backup = try #require(try backups(file).first)
            #expect(try Data(contentsOf: backup) == data)
            #expect(History(file: file).entries == recovered.entries)
        }
    }
}
