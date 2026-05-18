import Foundation

// Top-level so it's accessible from both AppState and MindPalaceScanner without
// requiring a @MainActor context.
enum ScanSource { case all, notes, folders }

enum MindPalaceScanner {
    static func scan(config: Config, source: ScanSource) async throws -> ([Entry], IndexMeta) {
        var entries: [Entry] = []

        switch source {
        case .all:
            entries += FileScanner.scan(config: config)
            if config.indexReadingList {
                entries += ReadingListScanner.scan()
            }
            if config.indexNotes {
                entries += NotesScanner.scan()
            }

        case .folders:
            entries += FileScanner.scan(config: config)
            if config.indexReadingList {
                entries += ReadingListScanner.scan()
            }
            // Preserve existing note entries.
            entries += DataStore.shared.entries.filter { $0.type == "note" }

        case .notes:
            entries += DataStore.shared.entries.filter { $0.type != "note" }
            if config.indexNotes {
                entries += NotesScanner.scan()
            }
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let meta = IndexMeta(indexed: iso.string(from: Date()), count: entries.count)
        return (entries, meta)
    }
}
