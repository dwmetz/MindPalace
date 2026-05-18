import Foundation

private let bookmarksPlist = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Safari/Bookmarks.plist")

enum ReadingListScanner {
    static func scan() -> [Entry] {
        // Try direct read first (works when FDA is granted to this executable).
        // Fall back to osascript copy if direct read fails.
        let data: Data
        if let d = try? Data(contentsOf: bookmarksPlist) {
            print("[ReadingList] direct read OK (\(d.count) bytes)")
            data = d
        } else if let d = readPlistViaOsascript() {
            print("[ReadingList] osascript read OK (\(d.count) bytes)")
            data = d
        } else {
            print("[ReadingList] all read methods failed — grant Full Disk Access to this executable at: \(bookmarksPlist.path)")
            return []
        }
        guard let plist = try? PropertyListSerialization.propertyList(from: data,
                                options: [], format: nil) as? [String: Any],
              let children = plist["Children"] as? [[String: Any]],
              let rl = children.first(where: { ($0["Title"] as? String) == "com.apple.ReadingList" }),
              let items = rl["Children"] as? [[String: Any]] else {
            print("[ReadingList] plist parse failed or no Reading List container")
            return []
        }
        print("[ReadingList] found \(items.count) items")

        var entries: [Entry] = []
        var seenURLs = Set<String>()

        for item in items {
            guard let url = item["URLString"] as? String, !url.isEmpty else { continue }
            guard !seenURLs.contains(url) else { continue }
            seenURLs.insert(url)

            let title = ((item["URIDictionary"] as? [String: Any])?["title"] as? String ?? url)
                .trimmingCharacters(in: .whitespaces)

            let preview = ((item["previewText"] as? String)
                ?? ((item["ReadingList"] as? [String: Any])?["PreviewText"] as? String) ?? "")
                .trimmingCharacters(in: .whitespaces)

            let site: String
            if let sn = (item["ReadingListNonSync"] as? [String: Any])?["siteName"] as? String,
               !sn.isEmpty {
                site = sn
            } else if let host = URL(string: url)?.host {
                site = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            } else {
                site = "web"
            }

            let dateStr: String
            if let dateAdded = (item["dateAdded"] as? Date)
                ?? ((item["ReadingList"] as? [String: Any])?["DateAdded"] as? Date) {
                let fmt = DateFormatter()
                fmt.dateFormat = "yyyy-MM-dd"
                dateStr = fmt.string(from: dateAdded)
            } else {
                let fmt = DateFormatter()
                fmt.dateFormat = "yyyy-MM-dd"
                dateStr = fmt.string(from: Date())
            }

            entries.append(Entry(
                n: title,
                p: "Reading List/\(site)/\(title)",
                c: "Reading List",
                type: "article",
                d: dateStr,
                s: site,
                sr: 0,
                e: "url",
                ic: "🔖",
                t: preview.isEmpty ? nil : preview,
                u: url
            ))
        }
        return entries
    }
}

// ── Helpers ────────────────────────────────────────────────────────────────────

// Fallback: use osascript doShellScript to copy the plist to /tmp.
// This works when the osascript process itself has been granted TCC access
// (i.e., when Script Editor or Terminal is in the Automation/FDA list).
private func readPlistViaOsascript() -> Data? {
    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("mp_bookmarks_\(UUID().uuidString).plist")
    let src = bookmarksPlist.path.replacingOccurrences(of: "'", with: "'\\''")
    let dst = tmp.path.replacingOccurrences(of: "'", with: "'\\''")
    let jxa = """
var app=Application.currentApplication();
app.includeStandardAdditions=true;
app.doShellScript('cp \\'\(src)\\' \\'\(dst)\\'');
"""
    let proc = Process()
    proc.launchPath = "/usr/bin/osascript"
    proc.arguments  = ["-l", "JavaScript", "-e", jxa]
    proc.standardOutput = Pipe()
    let errPipe = Pipe()
    proc.standardError  = errPipe
    do {
        try proc.run()
        proc.waitUntilExit()
    } catch { return nil }
    if proc.terminationStatus != 0 {
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let errMsg = String(data: errData, encoding: .utf8) ?? ""
        print("[ReadingList] osascript error: \(errMsg.trimmingCharacters(in: .whitespacesAndNewlines))")
    }
    defer { try? FileManager.default.removeItem(at: tmp) }
    return FileManager.default.contents(atPath: tmp.path)
}

