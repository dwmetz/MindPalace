import Foundation

struct Entry: Codable, Sendable {
    var n: String           // title
    var p: String           // display path (Label/subpath/file)
    var c: String           // category label
    var type: String        // file | folder | note | article
    var d: String           // YYYY-MM-DD modification date
    var s: String?          // size string or tag string
    var sr: Int?            // raw size in bytes (for sorting)
    var e: String?          // file extension
    var ic: String          // emoji icon
    var t: String?          // searchable text content
    var u: String?          // URL (articles only)
    var nid: String?        // x-coredata://… CoreData note ID
    var tags: [String]?    // smart-folder tags (e.g. ["Drinks", "Malchela"])
}

struct IndexMeta: Codable, Sendable {
    var indexed: String
    var count: Int
}

struct IndexPayload: Codable, Sendable {
    var meta: IndexMeta
    var entries: [Entry]
}
