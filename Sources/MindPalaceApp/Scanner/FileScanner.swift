import Foundation
import PDFKit

private let textExts: Set<String> = [
    "txt","md","py","ps1","sh","bash","bat","cmd",
    "yar","yara","rule","rules","yml","yaml",
    "json","xml","html","htm","js","ts","css",
    "log","csv","tsv","conf","cfg","ini","toml",
    "rb","java","c","cpp","h","go","rs","php","pl",
    "sigma","sql","r","tf","ipynb","rst","tex",
]

private let docExts: Set<String> = ["pdf","docx","doc","pptx","rtf"]

private let skipNames: Set<String> = [
    ".DS_Store","Icon\r","Icon",".localized","Thumbs.db",
    // Build artifacts & package caches — never useful to index, often enormous
    "__pycache__","node_modules",".venv","venv","env",
    "vendor","Pods",
]

private let icons: [String: String] = [
    "py":"🐍","ps1":"⚡","sh":"⚙️","bat":"⚡","cmd":"⚡",
    "yar":"🎯","yara":"🎯","rule":"🎯","rules":"🎯","sigma":"🎯",
    "yml":"📋","yaml":"📋","json":"📋","xml":"📋","toml":"📋",
    "md":"📝","txt":"📄","pdf":"📕","docx":"📘","pptx":"📙","xlsx":"📗",
    "html":"🌐","htm":"🌐","js":"🌐","ts":"🌐","css":"🌐",
    "png":"🖼️","jpg":"🖼️","jpeg":"🖼️","gif":"🖼️","svg":"🖼️",
    "exe":"💾","bin":"💾","elf":"💾","dll":"💾",
    "zip":"📦","gz":"📦","tar":"📦","rar":"📦","7z":"📦",
    "pcap":"📡","pcapng":"📡","cap":"📡",
    "log":"📊","csv":"📊","tsv":"📊",
    "mp4":"🎬","mov":"🎬",
    "c":"⌨️","cpp":"⌨️","h":"⌨️","go":"⌨️","rs":"⌨️","java":"⌨️",
    "webloc":"🔗","url":"🔗","rtf":"📄",
]

private let maxContentBytes = 60_000
private let maxDocBytes = 20_000_000
private let contentChars = 1_800
private let maxDepth = 10
private let folderThreshold = 700
private let textutilTimeout: TimeInterval = 20

// "References" tree tidiness: the vault's CLAUDE.md is an ingest-instructions file,
// never a search target; Clippings/Raw are staging folders worth showing only when
// they actually hold something.
private let referencesLabel = "References"
private let referencesHiddenFiles: Set<String> = ["claude.md"]
private let referencesHideWhenEmpty: Set<String> = ["clippings", "raw"]

enum FileScanner {
    static func scan(config: Config) -> [Entry] {
        var results: [Entry] = []
        for cfgPath in config.paths {
            let root = cfgPath.expanded
            guard FileManager.default.fileExists(atPath: root) else { continue }
            guard !isEvicted(root) else {
                print("[FileScanner] Skipping \(cfgPath.label): folder is not downloaded from iCloud")
                continue
            }
            results += walkSmart(path: root, base: root, label: cfgPath.label, depth: 0)
        }
        return results
    }
}

private func walkSmart(path: String, base: String, label: String, depth: Int) -> [Entry] {
    guard depth <= maxDepth else { return [] }
    var results: [Entry] = []
    let fm = FileManager.default
    guard let items = try? fm.contentsOfDirectory(atPath: path) else { return [] }

    let sorted = items.sorted { a, b in
        let aIsDir = isDirectory(fm, path: "\(path)/\(a)")
        let bIsDir = isDirectory(fm, path: "\(path)/\(b)")
        if aIsDir != bIsDir { return aIsDir }       // dirs first (matches Python behaviour)
        return a.lowercased() < b.lowercased()
    }

    for name in sorted {
        if name.hasPrefix(".") || skipNames.contains(name) { continue }
        if label == referencesLabel && referencesHiddenFiles.contains(name.lowercased()) { continue }
        let fullPath = "\(path)/\(name)"
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: fullPath, isDirectory: &isDir) else { continue }

        if isDir.boolValue {
            // Listing an evicted folder blocks on iCloud, so show it without entering it.
            if isEvicted(fullPath) {
                results.append(makeFolderEntry(path: fullPath, summary: "in iCloud", base: base, label: label))
                continue
            }
            let (total, partial) = countFiles(fullPath)
            if label == referencesLabel && total == 0 && !partial
                && referencesHideWhenEmpty.contains(name.lowercased()) { continue }
            let summary = partial ? "\(total.formatted())+ files"
                        : total > 0 ? "\(total.formatted()) files" : "empty"
            results.append(makeFolderEntry(path: fullPath, summary: summary, base: base, label: label))
            if depth == 0 || total <= folderThreshold {
                results += walkSmart(path: fullPath, base: base, label: label, depth: depth + 1)
            }
        } else {
            if let entry = processFile(path: fullPath, base: base, label: label) {
                results.append(entry)
            }
        }
    }
    return results
}

/// Counts every indexable file below `path`. `partial` is true when evicted iCloud
/// folders were left unopened, making the count a minimum.
private func countFiles(_ path: String) -> (count: Int, partial: Bool) {
    let fm = FileManager.default
    var count = 0
    var partial = false
    var pending = [path]
    while let dir = pending.popLast() {
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
        for name in names where !name.hasPrefix(".") && !skipNames.contains(name) {
            let full = "\(dir)/\(name)"
            var info = stat()
            guard lstat(full, &info) == 0 else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                if info.st_flags & datalessFlag != 0 { partial = true } else { pending.append(full) }
            case S_IFLNK:
                if !isDirectory(fm, path: full) { count += 1 }   // never follow links: may loop
            default:
                count += 1
            }
        }
    }
    return (count, partial)
}

private func makeFolderEntry(path: String, summary: String, base: String, label: String) -> Entry {
    let relToBase = relativePath(path, from: base)
    let rel = "\(label)/\(relToBase)"
    let mtime = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)
                    .map { dateString($0) } ?? ""
    return Entry(
        n: URL(fileURLWithPath: path).lastPathComponent,
        p: rel, c: label, type: "folder",
        d: mtime, s: summary, sr: 0, e: "folder", ic: "📁", t: ""
    )
}

private func processFile(path: String, base: String, label: String) -> Entry? {
    let fm = FileManager.default
    guard let attrs = try? fm.attributesOfItem(atPath: path),
          let size = attrs[.size] as? Int,
          let mtime = attrs[.modificationDate] as? Date else { return nil }

    let fname = URL(fileURLWithPath: path).lastPathComponent
    let relToBase = relativePath(path, from: base)
    let rel = "\(label)/\(relToBase)"
    let ext = URL(fileURLWithPath: fname).pathExtension.lowercased()

    var content = ""
    if isEvicted(path) {
        // Reading would block on an iCloud download; index name, size and date only.
    } else if textExts.contains(ext) && size > 0 && size < maxContentBytes {
        content = (try? String(contentsOfFile: path, encoding: .utf8))
                    .map { normalise($0, limit: contentChars) } ?? ""
    } else if docExts.contains(ext) && size > 0 && size < maxDocBytes {
        content = extractDocText(path: path, ext: ext)
    }

    return Entry(
        n: fname, p: rel, c: label, type: "file",
        d: dateString(mtime), s: formatSize(size), sr: size,
        e: ext.isEmpty ? "file" : ext,
        ic: icons[ext] ?? "📄",
        t: content.isEmpty ? nil : content
    )
}

private func extractDocText(path: String, ext: String) -> String {
    switch ext {
    case "pdf":
        return extractPDF(path: path)
    case "docx":
        return extractDocx(path: path)
    case "pptx":
        return extractPptx(path: path)
    case "doc", "rtf":
        return runTextutil(path: path)
    default:
        return ""
    }
}

private func extractPDF(path: String) -> String {
    guard let doc = PDFDocument(url: URL(fileURLWithPath: path)) else { return "" }
    let pageCount = min(doc.pageCount, 15)
    var parts: [String] = []
    for i in 0..<pageCount {
        if let page = doc.page(at: i), let text = page.string {
            parts.append(text)
        }
    }
    return normalise(parts.joined(separator: " "), limit: contentChars)
}

private func extractDocx(path: String) -> String {
    // textutil on macOS handles .docx natively
    return runTextutil(path: path)
}

private func extractPptx(path: String) -> String {
    return runTextutil(path: path)
}

private func runTextutil(path: String) -> String {
    guard let result = try? runProcessDraining(
        "/usr/bin/textutil", ["-convert", "txt", "-stdout", path], timeout: textutilTimeout
    ) else { return "" }
    if result.timedOut {
        print("[FileScanner] textutil timed out, indexing without text: \(path)")
        return ""
    }
    return normalise(String(data: result.stdout, encoding: .utf8) ?? "", limit: contentChars)
}

// ── Utilities ──────────────────────────────────────────────────────────────────

private func relativePath(_ path: String, from base: String) -> String {
    let p = URL(fileURLWithPath: path).standardized.path
    let b = URL(fileURLWithPath: base).standardized.path
    if p.hasPrefix(b + "/") {
        return String(p.dropFirst(b.count + 1))
    }
    return URL(fileURLWithPath: path).lastPathComponent
}

// SF_DATALESS: contents live only in iCloud. Reading the flag doesn't trigger a download.
private let datalessFlag: UInt32 = 0x4000_0000

private func isEvicted(_ path: String) -> Bool {
    var info = stat()
    return stat(path, &info) == 0 && info.st_flags & datalessFlag != 0
}

private func isDirectory(_ fm: FileManager, path: String) -> Bool {
    var isDir: ObjCBool = false
    return fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
}

private func normalise(_ s: String, limit: Int) -> String {
    let joined = s.components(separatedBy: .whitespacesAndNewlines)
                  .filter { !$0.isEmpty }
                  .joined(separator: " ")
    if joined.count <= limit { return joined }
    return String(joined.prefix(limit))
}

private func dateString(_ date: Date) -> String {
    let fmt = DateFormatter()
    fmt.dateFormat = "yyyy-MM-dd"
    return fmt.string(from: date)
}

private func formatSize(_ bytes: Int) -> String {
    let kb = Double(bytes) / 1024
    if kb < 1 { return "\(bytes) B" }
    if kb < 1024 { return String(format: "%.1f KB", kb) }
    let mb = kb / 1024
    if mb < 1024 { return String(format: "%.1f MB", mb) }
    return String(format: "%.1f GB", mb / 1024)
}
