import SatzKit
import SwiftUI

/// What was said but not written yet: the provider refused it, or satz quit
/// in the middle. In the menu and above the history, until it is transcribed
/// or deleted.
struct SavedRecordings: View {
    let recordings: Recordings
    /// How many rows; the rest are counted, and older ones follow as these go.
    let shown: Int
    /// Not while dictating: there is one card.
    let canOpen: Bool
    let open: (RecordingStore.Saved) -> Void
    /// The way to the rest, from the menu.
    var all: (() -> Void)? = nil

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "waveform")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.accent)
                Text(de("Noch nicht transkribiert", en: "Not transcribed yet"))
                    .font(Typography.text(14, .semibold))
                    .foregroundStyle(theme.ink)
            }
            .padding(.horizontal, 10)
            .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(recordings.saved.prefix(shown)) { recording in
                    SavedRow(recording: recording, canOpen: canOpen, open: { open(recording) },
                             reveal: { recordings.reveal(recording) }, delete: { recordings.delete(recording) })
                }
            }
            if recordings.saved.count > shown {
                let more = de("und \(recordings.saved.count - shown) weitere", en: "and \(recordings.saved.count - shown) more")
                if let all {
                    Button(more, action: all).buttonStyle(.plain).underline()
                        .font(Typography.text(12.5)).foregroundStyle(theme.inkSecondary).padding(.horizontal, 10)
                } else {
                    Text(more).font(Typography.text(12.5)).foregroundStyle(theme.inkSecondary).padding(.horizontal, 10)
                }
            }
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surface()
    }
}

private struct SavedRow: View {
    let recording: RecordingStore.Saved
    let canOpen: Bool
    let open: () -> Void
    let reveal: () -> Void
    let delete: () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.isSnapshot) private var isSnapshot

    var body: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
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

    /// "31 min · 14:05", with the day when it was not today.
    private var title: String {
        let started = recording.draft.started
        let locale = Locale(identifier: Language.current == .english ? "en_US" : "de_DE")
        let when = Calendar.current.isDateInToday(started) ? started.formatted(date: .omitted, time: .shortened)
            : started.formatted(.dateTime.day().month(.abbreviated).hour().minute().locale(locale))
        return "\(Self.length(recording.seconds)) · \(when)"
    }

    static func length(_ seconds: Double) -> String {
        seconds < 60 ? "\(max(1, Int(seconds.rounded()))) s" : "\(Int((seconds / 60).rounded())) min"
    }

    /// Why there is no text; satz quit in the middle of it when nothing failed.
    private var detail: String {
        let reason = recording.draft.failure ?? de("Unterbrochen", en: "Interrupted")
        return recording.draft.app.map { "\(reason) · \($0)" } ?? reason
    }
}
