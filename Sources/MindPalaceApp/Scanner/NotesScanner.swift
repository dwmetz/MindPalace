import Foundation
import SQLite3

private let notesDB = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Group Containers/group.com.apple.notes/NoteStore.sqlite")

// CoreData epoch is 2001-01-01; Unix epoch is 1970-01-01. Offset = 978307200 seconds.
private let coreDataEpochOffset: Double = 978_307_200

enum NotesScanner {
    static func scan() -> [Entry] {
        guard FileManager.default.fileExists(atPath: notesDB.path) else { return [] }

        // Step 1: folder map + db_uuid via JXA (~1s)
        let (folderMap, dbUUID) = noteFolderMap()

        // Step 2: build tag index from smart folders (one batched JXA call)
        let (tagIndex, smartFolderPKs) = buildTagIndex()

        // Step 3: fast SQLite scan for locally-cached notes
        let (sqliteEntries, seen, coveredFolderPKs) = sqliteNotes(folderMap: folderMap, dbUUID: dbUUID)

        // Step 4: JXA per-folder for cloud-only folders not in SQLite.
        // Exclude smart folder PKs — they were already covered by buildTagIndex.
        var allEntries = sqliteEntries
        var seenMutable = seen
        let uncovered = folderMap.filter {
            !coveredFolderPKs.contains($0.key) && !smartFolderPKs.contains($0.key)
        }
        for (pk, name) in uncovered {
            let batch = jxaFolderNotes(folderPK: pk, folderName: name, seen: &seenMutable)
            allEntries += batch
        }

        // Step 5: attach tags
        guard !tagIndex.isEmpty else { return allEntries }
        return allEntries.map { entry in
            guard let nid = entry.nid,
                  let tags = tagIndex[nid], !tags.isEmpty else { return entry }
            var e = entry
            e.tags = tags
            return e
        }
    }
}

// ── Smart-folder tag index ─────────────────────────────────────────────────────

private func buildTagIndex() -> (index: [String: [String]], smartFolderPKs: Set<Int>) {
    var db: OpaquePointer?
    guard sqlite3_open_v2(notesDB.path, &db,
                           SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
          let db else { return ([:], []) }
    defer { sqlite3_close(db) }

    let sql = """
        SELECT Z_PK, ZSMARTFOLDERQUERYJSON
        FROM ZICCLOUDSYNCINGOBJECT
        WHERE Z_ENT = 15 AND ZSMARTFOLDERQUERYJSON IS NOT NULL
    """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return ([:], []) }
    defer { sqlite3_finalize(stmt) }

    var smartFolders: [(pk: Int, tags: [String])] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
        let pk = Int(sqlite3_column_int64(stmt, 0))
        let queryJson = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
        let tags = tagsFromQueryJSON(queryJson)
        if !tags.isEmpty { smartFolders.append((pk: pk, tags: tags)) }
    }

    let smartFolderPKs = Set(smartFolders.map { $0.pk })
    guard !smartFolders.isEmpty else { return ([:], smartFolderPKs) }

    // Single batched JXA call: enumerate note IDs across all smart folders at once.
    let pksLiteral = smartFolders.map { String($0.pk) }.joined(separator: ",")
    let jxa = """
var app=Application('com.apple.Notes');
var pks=[\(pksLiteral)];
var pkSet={};for(var i=0;i<pks.length;i++)pkSet[pks[i]]=true;
var res={};
var accounts=app.accounts();
for(var a=0;a<accounts.length;a++){
  var folders=accounts[a].folders();
  for(var f=0;f<folders.length;f++){
    var fid='';try{fid=folders[f].id();}catch(e){continue;}
    var m=fid.match(/\\/p(\\d+)$/);if(!m)continue;
    var pk=parseInt(m[1]);if(!pkSet[pk])continue;
    var notes=folders[f].notes();
    var ids=[];
    for(var i=0;i<notes.length;i++){try{ids.push(notes[i].id());}catch(e){}}
    res[String(pk)]=ids;
  }
}
JSON.stringify(res);
"""
    guard let output = runOsascript(jxa: jxa, timeout: 120),
          let data = output.data(using: .utf8),
          let rawMap = try? JSONSerialization.jsonObject(with: data) as? [String: [String]]
    else { return ([:], smartFolderPKs) }

    let pkToTags = Dictionary(uniqueKeysWithValues: smartFolders.map { (String($0.pk), $0.tags) })
    var index: [String: [String]] = [:]
    for (pkStr, noteIds) in rawMap {
        guard let tags = pkToTags[pkStr] else { continue }
        for nid in noteIds {
            var existing = index[nid] ?? []
            for tag in tags where !existing.contains(tag) { existing.append(tag) }
            index[nid] = existing
        }
    }
    return (index.mapValues { $0.sorted() }, smartFolderPKs)
}

private func tagsFromQueryJSON(_ json: String) -> [String] {
    let pattern = #""tag"\s*:\s*"([^"]+)""#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    let range = NSRange(json.startIndex..., in: json)
    var seen = Set<String>()
    return regex.matches(in: json, range: range).compactMap { match -> String? in
        guard let r = Range(match.range(at: 1), in: json) else { return nil }
        let raw = String(json[r])
        let display = raw.prefix(1).uppercased() + raw.dropFirst().lowercased()
        return seen.insert(display).inserted ? display : nil
    }
}

// ── JXA folder map ─────────────────────────────────────────────────────────────

private let foldersJXA = """
var app = Application('com.apple.Notes');
var result = [];
var accounts = app.accounts();
for (var a = 0; a < accounts.length; a++) {
  var folders = accounts[a].folders();
  for (var f = 0; f < folders.length; f++) {
    try { result.push({id: folders[f].id(), name: folders[f].name()}); } catch(e) {}
  }
}
JSON.stringify(result);
"""

private let pkRE  = try! NSRegularExpression(pattern: #"/p(\d+)$"#)
private let uuidRE = try! NSRegularExpression(pattern: #"x-coredata://([0-9A-F\-]{36})/ICFolder/"#,
                                               options: .caseInsensitive)

private func noteFolderMap() -> ([Int: String], String) {
    guard let output = runOsascript(jxa: foldersJXA, timeout: 30),
          let data = output.data(using: .utf8),
          let folders = try? JSONDecoder().decode([[String: String]].self, from: data) else {
        return ([:], "")
    }

    var folderMap: [Int: String] = [:]
    var dbUUID = ""
    for folder in folders {
        let fid = folder["id"] ?? ""
        let name = folder["name"] ?? ""
        if let m = pkRE.firstMatch(in: fid, range: NSRange(fid.startIndex..., in: fid)),
           let range = Range(m.range(at: 1), in: fid),
           let pk = Int(fid[range]) {
            folderMap[pk] = name
        }
        if dbUUID.isEmpty,
           let m = uuidRE.firstMatch(in: fid, range: NSRange(fid.startIndex..., in: fid)),
           let range = Range(m.range(at: 1), in: fid) {
            dbUUID = String(fid[range])
        }
    }
    return (folderMap, dbUUID)
}

// ── SQLite fast-path ───────────────────────────────────────────────────────────

private struct NoteRow {
    let pk: Int
    let identifier: String
    let folderPK: Int?
    let timestamp: Double?
    let snippet: String
    let zdata: Data?
    let title2: String   // ZTITLE2 — Apple's stored plain-text title (most reliable)
}

private func sqliteNotes(folderMap: [Int: String], dbUUID: String)
    -> (entries: [Entry], seen: Set<String>, coveredFolderPKs: Set<Int>)
{
    var db: OpaquePointer?
    guard sqlite3_open_v2(notesDB.path, &db,
                           SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
          let db else { return ([], [], []) }
    defer { sqlite3_close(db) }

    let sql = """
        SELECT n.Z_PK, n.ZIDENTIFIER, n.ZFOLDER, nd.ZDATA,
               max(tx.ZTIMESTAMP) as last_mod, n.ZSNIPPET, n.ZTITLE2
        FROM ZICCLOUDSYNCINGOBJECT n
        LEFT JOIN ZICNOTEDATA nd ON nd.ZNOTE = n.Z_PK
        LEFT JOIN ACHANGE ch ON ch.ZENTITYPK = n.Z_PK AND ch.ZENTITY = 12
        LEFT JOIN ATRANSACTION tx ON ch.ZTRANSACTIONID = tx.Z_PK
        WHERE n.Z_ENT = 12
          AND (n.ZMARKEDFORDELETION IS NULL OR n.ZMARKEDFORDELETION = 0)
          AND n.ZFOLDER IS NOT NULL
        GROUP BY n.Z_PK
    """

    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
        return ([], [], [])
    }
    defer { sqlite3_finalize(stmt) }

    var rows: [NoteRow] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
        let pk   = Int(sqlite3_column_int64(stmt, 0))
        let uid  = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
        let fkRaw = sqlite3_column_type(stmt, 2) != SQLITE_NULL ? Int(sqlite3_column_int64(stmt, 2)) : nil as Int?
        let ts    = sqlite3_column_type(stmt, 4) != SQLITE_NULL ? sqlite3_column_double(stmt, 4) : nil as Double?
        let snip  = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
        let t2    = sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? ""

        var blobData: Data?
        if sqlite3_column_type(stmt, 3) == SQLITE_BLOB,
           let ptr = sqlite3_column_blob(stmt, 3) {
            let len = Int(sqlite3_column_bytes(stmt, 3))
            blobData = Data(bytes: ptr, count: len)
        }
        rows.append(NoteRow(pk: pk, identifier: uid, folderPK: fkRaw,
                            timestamp: ts, snippet: snip, zdata: blobData, title2: t2))
    }

    let coveredFolderPKs = Set(rows.compactMap { $0.folderPK })
    print("[Notes] dbUUID=\(dbUUID.isEmpty ? "(empty)" : dbUUID.prefix(8)+"...") rows=\(rows.count)")
    var entries: [Entry] = []
    var seen = Set<String>()

    for row in rows {
        let nid: String
        if !dbUUID.isEmpty {
            nid = "x-coredata://\(dbUUID)/ICNote/p\(row.pk)"
        } else {
            nid = row.identifier.isEmpty ? "\(row.pk)" : row.identifier
        }
        guard !seen.contains(nid) else { continue }
        seen.insert(nid)

        // Cache key: pk + modification timestamp. Stable across scans for unchanged notes.
        let cacheKey = row.timestamp.map { "\(row.pk)_\(Int64($0))" }
        let cacheHit = cacheKey.flatMap { readNoteCache($0) }

        var title: String
        var textContent: String

        if let cached = cacheHit {
            title = cached.title
            textContent = cached.text
        } else {
            // Decompress blob once — reuse for title fallback and full-text content.
            let rawData: Data? = row.zdata.flatMap { blob -> Data? in
                guard blob.count > 2, blob[0] == 0x1f, blob[1] == 0x8b else { return nil }
                return decompressGzip(blob)
            }

            let t2 = row.title2.trimmingCharacters(in: .whitespaces)
            if !t2.isEmpty {
                title = t2
            } else if let raw = rawData {
                title = extractFromRaw(raw, snippet: row.snippet).title
            } else {
                title = row.snippet.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .first { !$0.isEmpty }
                    .map { String($0.prefix(120)) } ?? ""
            }

            if let raw = rawData {
                let allText = extractAllText([UInt8](raw))
                textContent = allText.isEmpty ? (row.snippet.isEmpty ? title : row.snippet) : allText
            } else {
                textContent = row.snippet.isEmpty ? title : row.snippet
            }

            if let key = cacheKey, !title.isEmpty {
                writeNoteCache(NoteCacheEntry(title: title, text: textContent), key: key)
            }
        }

        // ZTITLE2 is Apple's authoritative plain-text title — always prefer it over
        // whatever cache or protobuf extraction produced, since the byte-scanning
        // heuristic can strip the first character in some protobuf layouts.
        let t2 = row.title2.trimmingCharacters(in: .whitespaces)
        if !t2.isEmpty { title = t2 }

        guard !title.isEmpty else { continue }

        let folderName = row.folderPK.flatMap { folderMap[$0] } ?? "Notes"
        let dateStr: String
        if let ts = row.timestamp {
            dateStr = dateString(Date(timeIntervalSince1970: ts + coreDataEpochOffset))
        } else {
            dateStr = dateString(Date())
        }

        entries.append(Entry(
            n: title, p: "Notes/\(folderName)/\(title)", c: "Notes", type: "note",
            d: dateStr, s: "—", sr: 0, e: "note", ic: "📒",
            t: textContent, nid: nid
        ))
    }
    return (entries, seen, coveredFolderPKs)
}

// ── JXA cloud-only folder fetch ────────────────────────────────────────────────

private func jxaFolderNotes(folderPK: Int, folderName: String, seen: inout Set<String>) -> [Entry] {
    let jxa = """
var app = Application('com.apple.Notes');
var targetPk = \(folderPK);
var res = [];
var accounts = app.accounts();
for (var a = 0; a < accounts.length; a++) {
  var folders = accounts[a].folders();
  for (var f = 0; f < folders.length; f++) {
    var fid = '';
    try { fid = folders[f].id(); } catch(e) { continue; }
    if (!fid.endsWith('/p' + targetPk)) continue;
    var notes = folders[f].notes();
    for (var i = 0; i < notes.length; i++) {
      var nm='', id='', md='';
      try { nm = notes[i].name(); } catch(e) {}
      try { id = notes[i].id(); } catch(e) {}
      try { md = notes[i].modificationDate().toISOString().slice(0,10); } catch(e) {}
      res.push({id:id, nm:nm, md:md});
    }
    break;
  }
}
JSON.stringify(res);
"""
    guard let output = runOsascript(jxa: jxa, timeout: 120),
          let data = output.data(using: .utf8),
          let raw = try? JSONDecoder().decode([[String: String]].self, from: data) else {
        return []
    }

    var entries: [Entry] = []
    for note in raw {
        let nid   = note["id"] ?? note["nm"] ?? ""
        guard !nid.isEmpty, !seen.contains(nid) else { continue }
        seen.insert(nid)
        let title = (note["nm"] ?? "").trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { continue }
        let mod = note["md"] ?? dateString(Date())
        entries.append(Entry(
            n: title, p: "Notes/\(folderName)/\(title)", c: "Notes", type: "note",
            d: mod, s: "—", sr: 0, e: "note", ic: "📒",
            t: title, nid: nid
        ))
    }
    return entries
}

// ── Gzip+protobuf title/content extraction ─────────────────────────────────────

private func noteTextFromBlob(_ data: Data?, snippet: String) -> (title: String, content: String) {
    guard let data, data.count > 2, data[0] == 0x1f, data[1] == 0x8b else {
        // No local blob (cloud-only note) — derive title from first line of snippet.
        guard !snippet.isEmpty else { return ("", "") }
        let firstLine = snippet
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? snippet
        return (String(firstLine.prefix(120)), snippet)
    }
    // Apple Notes blobs are gzip-compressed. Use zcat for reliable decompression.
    guard let raw = decompressGzip(data) else {
        return (snippet.isEmpty ? "" : snippet, snippet)
    }
    return extractFromRaw(raw, snippet: snippet)
}

private func decompressGzip(_ data: Data) -> Data? {
    // macOS `zcat` only reads the first gzip member; Apple Notes blobs are multi-member.
    // `gunzip -c` reads all members correctly. Write without .gz so gunzip doesn't rename.
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    do {
        try data.write(to: tmp)
        let proc = Process()
        proc.launchPath = "/usr/bin/gunzip"
        proc.arguments = ["-c", tmp.path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        try proc.run()
        // Drain the pipe BEFORE waitUntilExit — if output exceeds the pipe buffer
        // (~64KB) gunzip blocks writing, we block waiting, producing a deadlock.
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        try? FileManager.default.removeItem(at: tmp)
        return out.isEmpty ? nil : out
    } catch {
        try? FileManager.default.removeItem(at: tmp)
        return nil
    }
}

private let titleCleanRE = try! NSRegularExpression(pattern: #"^[^\p{L}\p{N}\p{S}#@!({\["']++"#)

private func extractFromRaw(_ raw: Data, snippet: String) -> (title: String, content: String) {
    let bytes = [UInt8](raw)

    // When we have a snippet, scan backward from its location to find the title.
    if snippet.count >= 6 {
        let snipBytes = Array(snippet.prefix(40).utf8)
        if let idx = findSubsequence(bytes, needle: snipBytes), idx > 4 {
            let windowStart = max(0, idx - 300)
            let window = Array(bytes[windowStart..<idx])
            let runs = printableRuns(window)
            for run in runs.reversed() {
                let absPos = windowStart + run.offset
                var runBytes = run.bytes
                if absPos > 0 {
                    let prev = bytes[absPos - 1]
                    if (0x80...0xFF).contains(prev) ||
                        [UInt8](arrayLiteral: 0x12, 0x1A, 0x22, 0x2A, 0x32, 0x3A).contains(prev) {
                        // Only drop ASCII bytes — protobuf single-byte length prefixes are 0–127.
                        // Bytes ≥ 0x80 are UTF-8 lead bytes (e.g. emoji); dropping them corrupts the sequence.
                        if !runBytes.isEmpty && runBytes[0] < 0x80 {
                            runBytes = Array(runBytes.dropFirst())
                        }
                    }
                }
                let s = clean(String(bytes: runBytes, encoding: .utf8) ?? "")
                if s.count >= 2 { return (s, snippet) }
            }
        }
    }

    // Fallback: extract first printable run as title.
    var parts: [String] = []
    for run in printableRuns(bytes) {
        var runBytes = run.bytes
        let pos = run.offset
        if pos > 0 {
            let prev = bytes[pos - 1]
            if (0x80...0xFF).contains(prev) || (prev & 0x07) == 0x02 {
                if !runBytes.isEmpty && runBytes[0] < 0x80 {
                    runBytes = Array(runBytes.dropFirst())
                }
            }
        }
        let s = clean(String(bytes: runBytes, encoding: .utf8) ?? "")
        guard s.count >= 3,
              !s.hasPrefix("x-coredata"),
              !s.hasPrefix("com.apple"),
              s.range(of: #"^[0-9A-F]{8}-[0-9A-F\-]{27}$"#, options: [.regularExpression, .caseInsensitive]) == nil else {
            continue
        }
        parts.append(s)
    }
    guard let title = parts.first else { return ("", "") }
    return (title, parts.dropFirst().prefix(5).joined(separator: " "))
}

private struct PrintableRun { let offset: Int; let bytes: [UInt8] }

private func printableRuns(_ bytes: [UInt8]) -> [PrintableRun] {
    var runs: [PrintableRun] = []
    var i = 0
    while i < bytes.count {
        let b = bytes[i]
        // Start of a printable run: space-tilde (0x20–0x7e) or high-byte UTF-8 lead (0xC0–0xFD)
        if (0x20...0x7e).contains(b) || (0xC0...0xFD).contains(b) {
            let start = i
            var run: [UInt8] = [b]
            i += 1
            while i < bytes.count {
                let nb = bytes[i]
                if (0x20...0x7e).contains(nb) || (0x80...0xBF).contains(nb) {
                    run.append(nb)
                    i += 1
                } else { break }
            }
            if run.count >= 3 { runs.append(PrintableRun(offset: start, bytes: run)) }
        } else {
            i += 1
        }
    }
    return runs
}

private func findSubsequence(_ haystack: [UInt8], needle: [UInt8]) -> Int? {
    guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
    for i in 0...(haystack.count - needle.count) {
        if haystack[i..<(i + needle.count)].elementsEqual(needle) { return i }
    }
    return nil
}

private func clean(_ s: String) -> String {
    let trimmed = s.trimmingCharacters(in: .whitespaces)
    let range = NSRange(trimmed.startIndex..., in: trimmed)
    let result = titleCleanRE.stringByReplacingMatches(in: trimmed, range: range, withTemplate: "")
    return result
}

// ── Shared helpers ─────────────────────────────────────────────────────────────

private func runOsascript(jxa: String, timeout: TimeInterval) -> String? {
    let proc = Process()
    proc.launchPath = "/usr/bin/osascript"
    proc.arguments = ["-l", "JavaScript", "-e", jxa]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = Pipe()
    do {
        try proc.run()
        // Wait with timeout
        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        if proc.isRunning { proc.terminate() }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    } catch {
        return nil
    }
}

private func dateString(_ date: Date) -> String {
    let fmt = DateFormatter()
    fmt.dateFormat = "yyyy-MM-dd"
    return fmt.string(from: date)
}

// ── Notes text cache ──────────────────────────────────────────────────────────

private let notesCacheDir: URL = {
    let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        .first ?? FileManager.default.temporaryDirectory
    return base.appendingPathComponent("MindPalace/notes", isDirectory: true)
}()

private struct NoteCacheEntry: Codable {
    let title: String
    let text: String
}

private func readNoteCache(_ key: String) -> NoteCacheEntry? {
    let file = notesCacheDir.appendingPathComponent("\(key).json")
    guard let data = try? Data(contentsOf: file) else { return nil }
    return try? JSONDecoder().decode(NoteCacheEntry.self, from: data)
}

private func writeNoteCache(_ entry: NoteCacheEntry, key: String) {
    try? FileManager.default.createDirectory(at: notesCacheDir, withIntermediateDirectories: true)
    let file = notesCacheDir.appendingPathComponent("\(key).json")
    if let data = try? JSONEncoder().encode(entry) {
        try? data.write(to: file, options: .atomic)
    }
}

// ── On-demand full-text loader (used by the note viewer) ──────────────────────

extension NotesScanner {
    // Load the complete text of a note directly from the SQLite blob.
    // Called at view time so we don't bloat the in-memory index.
    static func loadFullText(nid: String) -> String? {
        // Extract Z_PK from "x-coredata://UUID/ICNote/pN"
        guard nid.hasPrefix("x-coredata://"),
              let lastPart = nid.split(separator: "/").last.map(String.init),
              lastPart.hasPrefix("p"),
              let pk = Int(lastPart.dropFirst()) else { return nil }

        guard FileManager.default.fileExists(atPath: notesDB.path) else { return nil }

        var db: OpaquePointer?
        guard sqlite3_open_v2(notesDB.path, &db,
                               SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db else { return nil }
        defer { sqlite3_close(db) }

        let sql = "SELECT ZDATA FROM ZICNOTEDATA WHERE ZNOTE = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, Int64(pk))
        guard sqlite3_step(stmt) == SQLITE_ROW,
              sqlite3_column_type(stmt, 0) == SQLITE_BLOB,
              let ptr = sqlite3_column_blob(stmt, 0) else { return nil }

        let len = Int(sqlite3_column_bytes(stmt, 0))
        let blobData = Data(bytes: ptr, count: len)
        guard blobData.count > 2, blobData[0] == 0x1f, blobData[1] == 0x8b else { return nil }
        guard let raw = decompressGzip(blobData) else { return nil }

        let text = extractAllText([UInt8](raw))
        return text.isEmpty ? nil : text
    }
}

// Extracts ALL readable text runs from a decompressed Notes protobuf byte array.
// Uses the explicit tag-byte allowlist (not bit-mask) to avoid the 0x0A false-positive
// described in CLAUDE.md — 0x0A is a newline, not a protobuf tag in this context.
private func extractAllText(_ bytes: [UInt8]) -> String {
    let tagBytes: Set<UInt8> = [0x12, 0x1A, 0x22, 0x2A, 0x32, 0x3A]
    var parts: [String] = []

    for run in printableRuns(bytes) {
        var runBytes = run.bytes
        let pos = run.offset
        if pos > 0 {
            let prev = bytes[pos - 1]
            if (0x80...0xFF).contains(prev) || tagBytes.contains(prev) {
                if !runBytes.isEmpty && runBytes[0] < 0x80 {
                    runBytes = Array(runBytes.dropFirst())
                }
            }
        }
        guard let s = String(bytes: runBytes, encoding: .utf8) else { continue }
        let c = clean(s)
        guard c.count >= 4,
              !c.hasPrefix("x-coredata"),
              !c.hasPrefix("com.apple"),
              !c.hasPrefix("file://"),
              c.range(of: #"^[0-9A-F]{8}-[0-9A-F-]{27}$"#,
                      options: [.regularExpression, .caseInsensitive]) == nil
        else { continue }
        parts.append(c)
    }
    return parts.joined(separator: "\n")
}
