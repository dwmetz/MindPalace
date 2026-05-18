import Foundation

enum ScanState: Equatable, Sendable {
    case idle, running, done, error(String)

    var apiString: String {
        switch self {
        case .idle:    return "idle"
        case .running: return "running"
        case .done:    return "done"
        case .error:   return "error"
        }
    }

    var message: String {
        switch self {
        case .idle:           return "Ready"
        case .running:        return "Scanning…"
        case .done:           return "Scan complete"
        case .error(let msg): return "Error: \(msg)"
        }
    }

    var isRunning: Bool {
        self == .running
    }
}

// Thread-safe shared data store accessed by both the HTTP server and AppState.
final class DataStore: @unchecked Sendable {
    static let shared = DataStore()

    private let queue = DispatchQueue(label: "com.mindpalace.datastore", attributes: .concurrent)

    private var _entries: [Entry] = []
    private var _meta: IndexMeta = IndexMeta(indexed: "", count: 0)
    private var _config: Config = .load()
    private var _scanState: ScanState = .idle

    var entries: [Entry] { queue.sync { _entries } }
    var meta: IndexMeta  { queue.sync { _meta } }
    var config: Config   { queue.sync { _config } }
    var scanState: ScanState { queue.sync { _scanState } }

    func update(entries: [Entry], meta: IndexMeta) {
        queue.async(flags: .barrier) {
            self._entries = entries
            self._meta = meta
        }
    }

    func update(config: Config) {
        queue.async(flags: .barrier) { self._config = config }
    }

    func update(scanState: ScanState) {
        queue.async(flags: .barrier) { self._scanState = scanState }
    }
}
