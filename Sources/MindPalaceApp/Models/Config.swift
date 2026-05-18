import Foundation

struct ConfigPath: Codable, Equatable, Sendable {
    var label: String
    var path: String

    var expanded: String {
        (path as NSString).expandingTildeInPath
    }
}

struct Config: Codable, Sendable {
    var paths: [ConfigPath]
    var indexNotes: Bool
    var indexReadingList: Bool
    var scanIntervalHours: Int
    var port: Int

    enum CodingKeys: String, CodingKey {
        case paths
        case indexNotes          = "index_notes"
        case indexReadingList    = "index_reading_list"
        case scanIntervalHours   = "scan_interval_hours"
        case port
    }

    static var `default`: Config {
        Config(
            paths: [ConfigPath(label: "Projects", path: "~/Desktop/Projects")],
            indexNotes: true,
            indexReadingList: true,
            scanIntervalHours: 1,
            port: 8221
        )
    }

    static func load() -> Config {
        guard let data = try? Data(contentsOf: configURL),
              let cfg = try? JSONDecoder().decode(Config.self, from: data) else {
            return .default
        }
        return cfg
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        guard let data = try? enc.encode(self) else { return }
        try? data.write(to: Config.configURL)
    }

    static var configURL: URL {
        let fm = FileManager.default
        let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MindPalace")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("config.json")
    }
}
