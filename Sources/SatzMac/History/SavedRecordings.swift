import SatzKit
import SwiftUI

/// What was said but not written yet: the provider refused it, satz quit in
/// the middle, or the user closed the card. In the menu only what waits for
/// the user, above the history all of it, until it is transcribed or deleted.
struct SavedRecordings: View {
    let recordings: Recordings
    let list: [RecordingStore.Saved]
    /// How many rows before "show all".
    let shown: Int
    /// Not while dictating: there is one card.
    let canOpen: Bool
    let open: (RecordingStore.Saved) -> Void
    /// The way to the rest from the menu. Without one they unfold here.
    var all: (() -> Void)? = nil

    @Environment(\.theme) private var theme
    @State private var unfolded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "waveform")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.accent)
                Text(de("Noch nicht transkribiert", en: "Not transcribed yet"))
                    .font(Typography.text(14, .semibold))
                    .foregroundStyle(theme.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if all == nil, list.count > 1 {
                    quiet(de("Alle löschen", en: "Delete all"), action: recordings.deleteAll)
                        .help(de("Alle in den Papierkorb legen", en: "Move all to Trash"))
                }
            }
            .padding(.horizontal, 10)
            if unfolded, list.count > 5 {
                ScrollView { rows(list) }.frame(height: 280)
            } else {
                rows(unfolded ? list : Array(list.prefix(shown)))
            }
            if list.count > shown {
                quiet(unfolded ? de("Weniger zeigen", en: "Show fewer") : de("Alle \(list.count) zeigen", en: "Show all \(list.count)")) {
                    if let all { all() } else { unfolded.toggle() }
                }
                .padding(.horizontal, 10)
            }
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surface()
    }

    private func rows(_ list: [RecordingStore.Saved]) -> some View {
        VStack(spacing: 0) {
            ForEach(list) { recording in
                SavedRow(recording: recording, canOpen: canOpen, open: { open(recording) },
                         reveal: { recordings.reveal(recording) }, delete: { recordings.delete(recording) })
            }
        }
    }

    private func quiet(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).underline().contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .font(Typography.text(12.5, .medium))
            .foregroundStyle(theme.inkSecondary)
    }
}

private struct SavedRow: View {
    let recording: RecordingStore.Saved
    let canOpen: Bool
    let open: () -> Void
    let reveal: () -> Void
    let delete: () -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(recording.title)
                    .font(Typography.text(14.5))
                    .foregroundStyle(theme.ink)
                Text(detail)
                    .font(Typography.text(12.5))
                    .foregroundStyle(theme.inkSecondary)
            }
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(recording.draft.text)
            Button(de("Transkribieren", en: "Transcribe"), action: open)
                .buttonStyle(.accentCompact)
                .fixedSize()
                .disabled(!canOpen)
                .opacity(canOpen ? 1 : 0.45)
                .help(canOpen ? de("Noch einmal senden, an den Anbieter von jetzt", en: "Send it again, to the provider in use now")
                              : de("Erst das laufende Diktat beenden", en: "Finish the dictation under way first"))
            Button(action: delete) {
                Image(systemName: "trash")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(theme.inkSecondary)
            .help(de("In den Papierkorb legen", en: "Move to Trash"))
            .accessibilityLabel(de("In den Papierkorb legen", en: "Move to Trash"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .contextMenu {
            Button(de("Im Finder zeigen", en: "Show in Finder"), action: reveal)
            Button(de("In den Papierkorb legen", en: "Move to Trash"), action: delete)
        }
    }

    /// Why there is no text; satz quit in the middle of it when nothing failed.
    private var detail: String {
        let reason = recording.draft.failure ?? de("Unterbrochen", en: "Interrupted")
        return recording.draft.app.map { "\(reason) · \($0)" } ?? reason
    }
}

extension RecordingStore.Saved {
    /// "31 min · 14:05", with the day when it was not today.
    var title: String {
        let started = draft.started
        let locale = Locale(identifier: Language.current == .english ? "en_US" : "de_DE")
        let when = Calendar.current.isDateInToday(started) ? started.formatted(date: .omitted, time: .shortened)
            : started.formatted(.dateTime.day().month(.abbreviated).hour().minute().locale(locale))
        let length = seconds < 60 ? "\(max(1, Int(seconds.rounded()))) s" : "\(Int((seconds / 60).rounded())) min"
        return "\(length) · \(when)"
    }
}
