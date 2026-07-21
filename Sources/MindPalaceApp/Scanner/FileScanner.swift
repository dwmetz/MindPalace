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

enum FileScanner {
    static func scan(config: Config) -> [Entry] {
        var results: [Entry] = []
        for cfgPath in config.paths {
            let root = cfgPath.expanded
            guard FileManager.default.fileExists(atPath: root) else { continue }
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
        let fullPath = "\(path)/\(name)"
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: fullPath, isDirectory: &isDir) else { continue }

        if isDir.boolValue {
            let total = countFiles(fullPath, limit: folderThreshold + 1)
            if let entry = makeFolderEntry(path: fullPath, fileCount: total, base: base, label: label) {
                results.append(entry)
            }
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

private func countFiles(_ path: String, limit: Int) -> Int {
    var count = 0
    let fm = FileManager.default
    guard let enumerator = fm.enumerator(atPath: path) else { return 0 }
    for case let rel as String in enumerator {
        // Skip if any path component is hidden or in the skip list
        let skip = rel.split(separator: "/").contains {
            let c = String($0); return c.hasPrefix(".") || skipNames.contains(c)
        }
        if skip { continue }
        if !isDirectory(fm, path: "\(path)/\(rel)") {
            count += 1
            if count > limit { return count }
        }
    }
    return count
}

private func makeFolderEntry(path: String, fileCount: Int, base: String, label: String) -> Entry? {
    let relToBase = relativePath(path, from: base)
    let rel = "\(label)/\(relToBase)"
    let mtime = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)
                    .map { dateString($0) } ?? ""
    let countStr = fileCount > 0 ? "\(fileCount.formatted()) files" : "empty"
    return Entry(
        n: URL(fileURLWithPath: path).lastPathComponent,
        p: rel, c: label, type: "folder",
        d: mtime, s: countStr, sr: 0, e: "folder", ic: "📁", t: ""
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
    if textExts.contains(ext) && size > 0 && size < maxContentBytes {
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
    let proc = Process()
    proc.launchPath = "/usr/bin/textutil"
    proc.arguments = ["-convert", "txt", "-stdout", path]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = Pipe()
    do {
        try proc.run()
        proc.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8) ?? ""
        return normalise(text, limit: contentChars)
    } catch {
        return ""
    }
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
