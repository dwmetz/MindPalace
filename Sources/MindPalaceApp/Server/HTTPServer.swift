import Foundation
import Network
import AppKit
import Security

// Minimal HTTP/1.1 server using POSIX sockets and a GCD worker pool.
// No external dependencies — handles the full Mind Palace API surface.

// ── Request / Response types ───────────────────────────────────────────────────

struct HTTPRequest {
    let method: String
    let path: String            // URL-decoded, no query string
    let rawPath: String         // percent-encoded, no query string — use this to extract NID
    let query: [String: String] // URL-decoded query parameters
    let headers: [String: String]
    let body: Data

    init?(bytes: [UInt8], count: Int) {
        guard let sep = HTTPRequest.headerEnd(bytes, count: count) else { return nil }
        guard let headerStr = String(bytes: bytes[0..<sep], encoding: .utf8) else { return nil }

        var lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        lines.removeFirst()

        let parts = requestLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { return nil }
        method = parts[0]

        let fullTarget = parts[1]
        let qSplit = fullTarget.split(separator: "?", maxSplits: 1)
        let rawPath = String(qSplit[0])
        self.rawPath = rawPath
        path = rawPath.removingPercentEncoding ?? rawPath

        var qParams: [String: String] = [:]
        if qSplit.count > 1 {
            for pair in qSplit[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2 {
                    let k = String(kv[0]).replacingOccurrences(of: "+", with: " ")
                              .removingPercentEncoding ?? String(kv[0])
                    let v = String(kv[1]).replacingOccurrences(of: "+", with: " ")
                              .removingPercentEncoding ?? String(kv[1])
                    qParams[k] = v
                }
            }
        }
        query = qParams

        var hdrs: [String: String] = [:]
        for line in lines where !line.isEmpty {
            if let colon = line.firstIndex(of: ":") {
                hdrs[String(line[..<colon]).lowercased().trimmingCharacters(in: .whitespaces)]
                    = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        headers = hdrs

        let bodyStart = sep + 4  // skip \r\n\r\n
        body = bodyStart < count ? Data(bytes[bodyStart..<count]) : Data()
    }

    private static func headerEnd(_ bytes: [UInt8], count: Int) -> Int? {
        guard count >= 4 else { return nil }
        for i in 0...(count - 4) {
            if bytes[i]==0x0d && bytes[i+1]==0x0a && bytes[i+2]==0x0d && bytes[i+3]==0x0a {
                return i
            }
        }
        return nil
    }
}

struct HTTPResponse {
    let status: Int
    let contentType: String
    let body: Data

    // Factories
    static func json<T: Encodable>(_ v: T) -> HTTPResponse {
        let d = (try? JSONEncoder().encode(v)) ?? Data()
        return HTTPResponse(status: 200, contentType: "application/json", body: d)
    }
    static func html(_ s: String) -> HTTPResponse {
        HTTPResponse(status: 200, contentType: "text/html; charset=utf-8", body: Data(s.utf8))
    }
    static func fileBytes(_ d: Data, mime: String) -> HTTPResponse {
        HTTPResponse(status: 200, contentType: mime, body: d)
    }
    static let ok         = HTTPResponse.json(["ok": true] as [String: Bool])
    static let notFound   = HTTPResponse(status: 404, contentType: "text/plain", body: Data("Not Found".utf8))
    static let badRequest = HTTPResponse(status: 400, contentType: "text/plain", body: Data("Bad Request".utf8))

    func wireBytes() -> Data {
        let phrase = [200:"OK", 204:"No Content", 400:"Bad Request", 404:"Not Found", 500:"Internal Server Error"][status] ?? "Error"
        let header = "HTTP/1.1 \(status) \(phrase)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
        return Data(header.utf8) + body
    }
}

// ── Server ─────────────────────────────────────────────────────────────────────

enum ServerError: Error {
    case setup(String)
}

final class MindPalaceServer: @unchecked Sendable {
    let port: Int
    let tlsIdentity: SecIdentity?
    private let store: DataStore
    private let workers = DispatchQueue(label: "com.mindpalace.server", attributes: .concurrent)

    init(store: DataStore, port: Int, tlsIdentity: SecIdentity? = nil) {
        self.store = store
        self.port = port
        self.tlsIdentity = tlsIdentity
    }

    // Blocking — call from a dedicated Thread (not the Swift cooperative pool).
    func run() throws {
        let parameters: NWParameters
        if let identity = tlsIdentity {
            let tls = NWProtocolTLS.Options()
            let secId = sec_identity_create(identity)!
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, secId)
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
            parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        } else {
            parameters = .tcp
        }

        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw ServerError.setup("Invalid port \(port)")
        }

        let listener: NWListener
        do { listener = try NWListener(using: parameters, on: nwPort) }
        catch { throw ServerError.setup("NWListener init failed on port \(port): \(error)") }

        let scheme = tlsIdentity != nil ? "HTTPS" : "HTTP"
        let semaphore = DispatchSemaphore(value: 0)
        var failError: Error?

        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                print("[MindPalace] \(scheme) server listening on :\(self.port)")
            case .failed(let error):
                failError = ServerError.setup("NWListener failed: \(error.localizedDescription)")
                semaphore.signal()
            case .cancelled:
                semaphore.signal()
            default: break
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.workers)
            self.receiveRequest(connection: connection, buffer: Data())
        }

        listener.start(queue: workers)
        semaphore.wait()

        if let error = failError { throw error }
    }

    // Accumulate received bytes until we have a complete HTTP request, then respond.
    private func receiveRequest(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, isComplete, error in
            guard let self, error == nil else { connection.cancel(); return }

            var buf = buffer
            if let chunk, !chunk.isEmpty { buf.append(chunk) }

            if !buf.isEmpty {
                let bytes = [UInt8](buf)
                if let req = HTTPRequest(bytes: bytes, count: bytes.count) {
                    let declared = Int(req.headers["content-length"] ?? "0") ?? 0
                    if req.body.count >= declared {
                        let wire = self.dispatch(req).wireBytes()
                        connection.send(content: wire, contentContext: .finalMessage, isComplete: true,
                                        completion: .contentProcessed { error in
                            if error != nil { connection.cancel() } else { self.closeAfterDelivery(connection) }
                        })
                        return
                    }
                }
            }

            if isComplete { connection.cancel() }
            else { self.receiveRequest(connection: connection, buffer: buf) }
        }
    }

    // contentProcessed only means the data was queued. Cancelling then can drop the
    // end of a large response, so wait for the client to close (or give up).
    private func closeAfterDelivery(_ connection: NWConnection) {
        workers.asyncAfter(deadline: .now() + 60) { connection.cancel() }
        func drain() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, isComplete, error in
                if isComplete || error != nil { connection.cancel() } else { drain() }
            }
        }
        drain()
    }

    // ── Routing ────────────────────────────────────────────────────────────────

    private func dispatch(_ req: HTTPRequest) -> HTTPResponse {
        switch (req.method, req.path) {

        // Static bundle assets
        case ("GET", "/"):               return bundleFile("index",    "html",  "text/html; charset=utf-8")
        case ("GET", "/sw.js"):          return bundleFile("sw",       "js",    "application/javascript")
        case ("GET", "/manifest.json"):  return bundleFile("manifest", "json",  "application/json")
        case ("GET", "/icon.png"):             return bundleFile("icon",             "png", "image/png")
        case ("GET", "/apple-touch-icon.png"): return bundleFile("apple-touch-icon", "png", "image/png")
        case ("GET", "/home.png"):         return bundleFile("home",          "png",   "image/png")
        case ("GET", "/home_portrait.png"): return bundleFile("home_portrait", "png",   "image/png")

        // Data API
        case ("GET", "/api/data"):
            return HTTPResponse.json(IndexPayload(meta: store.meta, entries: store.entries))
        case ("GET", "/api/config"):
            return HTTPResponse.json(store.config)
        case ("POST", "/api/config"):
            return handlePostConfig(req.body)
        case ("POST", "/api/reindex"):
            triggerScan(.all);  return HTTPResponse.ok
        case ("POST", "/api/reindex/notes"):
            triggerScan(.notes); return HTTPResponse.ok
        case ("POST", "/api/reindex/folders"):
            triggerScan(.folders); return HTTPResponse.ok
        case ("GET", "/api/reindex-status"):
            let s = store.scanState
            return HTTPResponse.json(["state": s.apiString, "message": s.message] as [String: String])

        // Note viewer — NID comes from ?nid= query param (avoids browser path normalization of ://).
        case ("GET", "/api/note"):
            let nid = req.query["nid"] ?? ""
            print("[NoteViewer] nid=\(nid)")
            return buildNoteViewer(nid: nid, isLocal: isLocalRequest(req))

        // Legacy path-based note route (backward compat)
        case ("GET", let p) where p.hasPrefix("/api/note/"):
            let raw = String(req.rawPath.dropFirst("/api/note/".count))
            let nid = raw.removingPercentEncoding ?? raw
            print("[NoteViewer] legacy rawPath=\(req.rawPath) nid=\(nid)")
            return buildNoteViewer(nid: nid, isLocal: isLocalRequest(req))

        // Open note directly in Notes.app via JXA
        case ("POST", "/api/open-note"):
            let nid = req.query["nid"] ?? ""
            if nid.hasPrefix("x-coredata://") { openNoteViaJXA(nid) }
            return HTTPResponse.ok

        case ("GET", "/api/webloc"):
            return handleWebloc(req.query["path"] ?? "")

        case ("POST", "/api/open-file"):
            return handleOpenFile(req.body)

        // File serving
        case ("GET", let p) where p.hasPrefix("/files/"):
            return handleFileServe(String(p.dropFirst("/files/".count)), isLocal: isLocalRequest(req))

        default:
            return HTTPResponse.notFound
        }
    }

    // ── Route handlers ─────────────────────────────────────────────────────────

    private func bundleFile(_ name: String, _ ext: String, _ mime: String) -> HTTPResponse {
        guard let url  = Bundle.main.url(forResource: name, withExtension: ext),
              let data = try? Data(contentsOf: url) else { return HTTPResponse.notFound }
        return HTTPResponse.fileBytes(data, mime: mime)
    }

    private func handlePostConfig(_ body: Data) -> HTTPResponse {
        // The PWA omits `port` when posting config, so decode into a partial struct
        // and preserve the running port rather than failing the whole decode.
        struct Partial: Decodable {
            var paths: [ConfigPath]
            var indexNotes: Bool
            var indexReadingList: Bool
            var scanIntervalHours: Int
            var port: Int?
            enum CodingKeys: String, CodingKey {
                case paths, port
                case indexNotes          = "index_notes"
                case indexReadingList    = "index_reading_list"
                case scanIntervalHours   = "scan_interval_hours"
            }
        }
        guard let partial = try? JSONDecoder().decode(Partial.self, from: body) else {
            return HTTPResponse.badRequest
        }
        let cfg = Config(
            paths: partial.paths,
            indexNotes: partial.indexNotes,
            indexReadingList: partial.indexReadingList,
            scanIntervalHours: partial.scanIntervalHours,
            port: partial.port ?? store.config.port
        )
        store.update(config: cfg)
        cfg.save()
        Task { @MainActor in
            AppStateRef.shared?.config = cfg
            await AppStateRef.shared?.reindex(source: .all)
        }
        return HTTPResponse.ok
    }

    private func handleWebloc(_ relPath: String) -> HTTPResponse {
        guard !relPath.isEmpty,
              let absPath = resolveRelPath(relPath, config: store.config),
              let data = FileManager.default.contents(atPath: absPath),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let urlStr = plist["URL"] as? String else {
            return HTTPResponse.notFound
        }
        return HTTPResponse.json(["url": urlStr])
    }

    private func handleOpenFile(_ body: Data) -> HTTPResponse {
        struct Req: Decodable { let path: String }
        guard let r = try? JSONDecoder().decode(Req.self, from: body) else {
            return HTTPResponse.badRequest
        }
        let absPath = resolveRelPath(r.path, config: store.config)
                   ?? (r.path as NSString).expandingTildeInPath
        Task { @MainActor in
            NSWorkspace.shared.open(URL(fileURLWithPath: absPath))
        }
        return HTTPResponse.ok
    }

    private func handleFileServe(_ relPath: String, isLocal: Bool = false) -> HTTPResponse {
        let decoded = relPath
            .split(separator: "/", omittingEmptySubsequences: false)
            .compactMap { $0.removingPercentEncoding }
            .joined(separator: "/")

        guard let absPath = resolveRelPath(decoded, config: store.config) else {
            return HTTPResponse.notFound
        }

        let ext = (absPath as NSString).pathExtension.lowercased()

        // Video/audio files must never be loaded into memory — open natively instead.
        // (The JS should already route these through /api/open-file; this is the safety net.)
        let nativeMediaExts: Set<String> = ["mp4","mov","avi","mkv","m4v","wmv","flv","webm",
                                            "mp3","m4a","aac","flac","wav","ogg","opus","aiff"]
        if nativeMediaExts.contains(ext) {
            if isLocal {
                Task { @MainActor in NSWorkspace.shared.open(URL(fileURLWithPath: absPath)) }
                return HTTPResponse.html("<html><body><script>history.back()</script></body></html>")
            }
            return HTTPResponse(status: 415, contentType: "text/plain",
                                body: Data("Media files can only be opened on the host computer.".utf8))
        }

        if textExts.contains(ext) {
            guard let text = try? String(contentsOfFile: absPath, encoding: .utf8) else {
                return HTTPResponse.notFound
            }
            return HTTPResponse.html(buildTextViewer(
                filename: URL(fileURLWithPath: absPath).lastPathComponent,
                ext: ext, text: text))
        }

        // Guard against loading very large files (>100 MB) into memory.
        if let size = (try? FileManager.default.attributesOfItem(atPath: absPath))?[.size] as? Int,
           size > 100 * 1024 * 1024 {
            return HTTPResponse(status: 413, contentType: "text/plain",
                                body: Data("File too large to serve in browser.".utf8))
        }

        guard let data = FileManager.default.contents(atPath: absPath) else {
            return HTTPResponse.notFound
        }
        return HTTPResponse.fileBytes(data, mime: fileMime[ext] ?? "application/octet-stream")
    }

    private func triggerScan(_ source: ScanSource) {
        Task { @MainActor in await AppStateRef.shared?.reindex(source: source) }
    }

    private func isLocalRequest(_ req: HTTPRequest) -> Bool {
        let host = req.headers["host"] ?? ""
        return host.hasPrefix("localhost") || host.hasPrefix("127.0.0.1")
    }

    private func fetchNoteBodyHTML(nid: String) -> String? {
        guard nid.hasPrefix("x-coredata://"),
              !nid.contains("\""), !nid.contains("'"), !nid.contains(";"),
              !nid.contains("\n"), !nid.contains("<"), !nid.contains(">") else { return nil }
        let jxa = "Application('com.apple.Notes').notes.whose({id:'\(nid)'})[0].body()"
        let proc = Process()
        proc.launchPath = "/usr/bin/osascript"
        proc.arguments = ["-l", "JavaScript", "-e", jxa]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = Pipe()
        do {
            try proc.run()
            // Kill after 20s in case Notes is unresponsive, which also unblocks the pipe read.
            let killItem = DispatchWorkItem { proc.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: killItem)
            // Drain pipe BEFORE waitUntilExit — large bodies (>64 KB) deadlock
            // if we wait first: osascript blocks writing, we block waiting for exit.
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            killItem.cancel()
            proc.waitUntilExit()
            let result = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return result.isEmpty ? nil : result
        } catch {
            return nil
        }
    }

    private func buildNoteViewer(nid: String, isLocal: Bool = true) -> HTTPResponse {
        let allEntries = store.entries
        let entry = allEntries.first { $0.nid == nid }
        print("[NoteViewer] nid=\(nid) found=\(entry != nil) storeCount=\(allEntries.count)")
        if entry == nil, let sample = allEntries.first(where: { $0.type == "note" }) {
            print("[NoteViewer] sample nid in store: \(sample.nid ?? "nil")")
        }
        let title = entry?.n ?? "Note"

        var safeChars = CharacterSet.alphanumerics
        safeChars.insert(charactersIn: "-_")
        let nidEncoded = nid.addingPercentEncoding(withAllowedCharacters: safeChars) ?? nid

        // Fetch the rich HTML body from Notes via JXA (same approach as the Python server).
        // This preserves bold, headings, bullet points, and all formatting.
        if let bodyHTML = fetchNoteBodyHTML(nid: nid) {
            let html = """
            <!DOCTYPE html><html lang="en"><head>
            <meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1">
            <title>\(esc(title))</title>
            <style>
            *{box-sizing:border-box}
            body{font-family:-apple-system,BlinkMacSystemFont,'Helvetica Neue',sans-serif;max-width:760px;margin:0 auto;padding:0 20px 40px;color:#1c1c1e;line-height:1.6;font-size:16px}
            .bar{position:sticky;top:0;background:#fff;padding:10px 20px;border-bottom:1px solid #e0e0e0;margin:0 -20px;display:flex;align-items:center;gap:12px;z-index:10}
            .bar a{color:#e3a84a;text-decoration:none;font-size:14px;white-space:nowrap}
            .open-btn{background:none;border:1px solid #e3a84a;color:#e3a84a;font-size:12px;padding:4px 12px;border-radius:5px;cursor:pointer;font-family:inherit;white-space:nowrap;margin-left:auto}
            .open-btn:hover{background:rgba(227,168,74,.15)}
            img{max-width:100%;height:auto}
            </style></head><body>
            <div class="bar">
              <a href="javascript:history.back()">← Back</a>
              \(isLocal ? "<button class=\"open-btn\" onclick=\"openInNotes()\">Open in Notes ↗</button>" : "")
            </div>
            \(bodyHTML)
            <script>
            function openInNotes(){fetch('/api/open-note?nid=\(nidEncoded)',{method:'POST'}).catch(function(){});}
            </script>
            </body></html>
            """
            return HTTPResponse.html(html)
        }

        // Fall back to plain-text viewer if JXA body fetch fails.
        let content = NotesScanner.loadFullText(nid: nid) ?? entry?.t ?? ""
        let noContent = "(No content available — open in Notes to read)"
        let html = """
        <!DOCTYPE html><html lang="en"><head>
        <meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>\(esc(title))</title>
        <style>
        *{box-sizing:border-box}
        html,body{height:100%}
        body{background:#1c1c1e;color:#e8e8e8;font-family:-apple-system,BlinkMacSystemFont,'Helvetica Neue',sans-serif;margin:0;font-size:15px;line-height:1.7}
        .bar{display:flex;align-items:center;gap:12px;padding:10px 16px;background:#232325;border-bottom:1px solid #38383a;position:sticky;top:0;z-index:10}
        .bar a{color:#e3a84a;text-decoration:none;font-size:13px;white-space:nowrap}
        .bar .ttl{color:#f0f0f0;font-size:14px;font-weight:600;flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
        .open-btn{background:none;border:1px solid #e3a84a;color:#e3a84a;font-size:12px;padding:4px 12px;border-radius:5px;cursor:pointer;font-family:inherit;white-space:nowrap;flex-shrink:0}
        .open-btn:hover{background:rgba(227,168,74,.18)}
        .wrap{padding:24px 28px;white-space:pre-wrap;word-break:break-word;max-width:720px;color:#dcdcdc}
        .empty{color:#666;font-style:italic}
        </style></head><body>
        <div class="bar">
          <a href="javascript:history.back()">← Back</a>
          <span class="ttl">\(esc(title))</span>
          \(isLocal ? "<button class=\"open-btn\" onclick=\"openInNotes()\">Open in Notes ↗</button>" : "")
        </div>
        <div class="wrap \(content.isEmpty ? "empty" : "")">\(esc(content.isEmpty ? noContent : content))</div>
        <script>
        function openInNotes(){fetch('/api/open-note?nid=\(nidEncoded)',{method:'POST'}).catch(function(){});}
        </script>
        </body></html>
        """
        return HTTPResponse.html(html)
    }

    private func openNoteViaJXA(_ nid: String) {
        let safe = nid.replacingOccurrences(of: "\\", with: "\\\\")
                      .replacingOccurrences(of: "'", with: "\\'")
        let jxa = "var a=Application('com.apple.Notes');var m=a.notes.whose({id:'\(safe)'})()"
                + ";a.activate();if(m.length>0)m[0].show();"
        workers.async {
            let proc = Process()
            proc.launchPath = "/usr/bin/osascript"
            proc.arguments  = ["-l", "JavaScript", "-e", jxa]
            proc.standardOutput = Pipe()
            proc.standardError  = Pipe()
            try? proc.run()
        }
    }
}

// ── Path resolution ────────────────────────────────────────────────────────────

private func resolveRelPath(_ rel: String, config: Config) -> String? {
    let parts = rel.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    guard let label = parts.first else { return nil }
    for cfgPath in config.paths where cfgPath.label == label {
        let root = cfgPath.expanded
        let rest = parts.dropFirst().joined(separator: "/")
        let candidate = rest.isEmpty ? root : (root as NSString).appendingPathComponent(rest)
        let resolved     = URL(fileURLWithPath: candidate).standardized.path
        let rootResolved = URL(fileURLWithPath: root).standardized.path
        guard resolved == rootResolved || resolved.hasPrefix(rootResolved + "/") else { continue }
        return resolved
    }
    return nil
}

// ── MIME / extension constants ─────────────────────────────────────────────────

private let textExts: Set<String> = [
    "md","txt","py","sh","bash","ps1","yaml","yml","json",
    "js","ts","css","sql","xml","log","conf","cfg","ini",
    "toml","rb","java","c","cpp","h","go","rs","php","pl",
    "r","tf","sigma","yar","yara","rule","rules","csv",
]

private let fileMime: [String: String] = [
    "pdf":"application/pdf",
    "png":"image/png","jpg":"image/jpeg","jpeg":"image/jpeg",
    "gif":"image/gif","webp":"image/webp","svg":"image/svg+xml",
    "txt":"text/plain; charset=utf-8","md":"text/plain; charset=utf-8",
    "csv":"text/csv; charset=utf-8","json":"application/json",
    "html":"text/html; charset=utf-8","htm":"text/html; charset=utf-8",
    "mp4":"video/mp4","mov":"video/quicktime","mp3":"audio/mpeg",
    "zip":"application/zip",
    "docx":"application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    "xlsx":"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "pptx":"application/vnd.openxmlformats-officedocument.presentationml.presentation",
]

// ── Syntax-highlighted code/text viewer ───────────────────────────────────────

private let hlLang: [String: String] = [
    "py":"python","sh":"bash","bash":"bash","ps1":"powershell",
    "yaml":"yaml","yml":"yaml","json":"json","js":"javascript",
    "ts":"typescript","css":"css","sql":"sql","xml":"xml",
    "rb":"ruby","java":"java","c":"c","cpp":"cpp","h":"cpp",
    "go":"go","rs":"rust","php":"php","pl":"perl","r":"r",
    "tf":"hcl","ini":"ini","toml":"toml",
    "sigma":"yaml","yar":"plaintext","yara":"plaintext",
    "rule":"plaintext","rules":"plaintext",
]

private func esc(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;")
     .replacingOccurrences(of: "<", with: "&lt;")
     .replacingOccurrences(of: ">", with: "&gt;")
}

private func buildTextViewer(filename: String, ext: String, text: String) -> String {
    let isMd  = ext == "md"
    let lang  = hlLang[ext] ?? "plaintext"

    // For Markdown, peel any leading YAML frontmatter off before handing the
    // text to marked — its closing `---` otherwise turns the whole block into
    // a setext heading. The parsed fields render as a compact metadata card.
    let (fmFields, mdSource): ([FMField]?, String) =
        isMd ? splitFrontmatter(text) : (nil, text)
    let fmHTML = fmFields.map(renderFrontmatter) ?? ""

    let rawJS = (try? String(data: JSONEncoder().encode(isMd ? mdSource : text),
                             encoding: .utf8)) ?? "\"\""
    let (content, initJS, extras): (String, String, String) = isMd
        ? ("\(fmHTML)<div id=\"md\" class=\"md-body\"></div>",
           "document.getElementById('md').innerHTML=marked.parse(\(rawJS));document.querySelectorAll('pre code').forEach(b=>hljs.highlightElement(b));",
           "<script src=\"https://cdnjs.cloudflare.com/ajax/libs/marked/9.1.6/marked.min.js\"></script>")
        : ("<pre><code class=\"language-\(lang)\">\(esc(text))</code></pre>",
           "hljs.highlightAll();", "")

    return """
    <!DOCTYPE html><html lang="en"><head>
    <meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>\(esc(filename))</title>
    <link rel="stylesheet" href="https://cdnjs.cloudflare.com/ajax/libs/highlight.js/11.9.0/styles/atom-one-dark.min.css">
    <script src="https://cdnjs.cloudflare.com/ajax/libs/highlight.js/11.9.0/highlight.min.js"></script>
    \(extras)
    <style>
    *{box-sizing:border-box}body{background:#1c1c1e;color:#e0e0e0;font-family:-apple-system,sans-serif;margin:0;font-size:15px;line-height:1.6}
    .bar{display:flex;align-items:center;gap:12px;padding:10px 16px;background:#2a2a2e;border-bottom:1px solid #3a3a3e;position:sticky;top:0;z-index:10}
    .bar a{color:#e3a84a;text-decoration:none;font-size:13px}.bar span{color:#aaa;font-size:12px;font-family:monospace}
    .wrap{padding:20px}pre{margin:0;border-radius:8px;overflow:auto}code{font-size:13px;line-height:1.5}
    .md-body h1,.md-body h2,.md-body h3{color:#f0f0f0}.md-body a{color:#e3a84a}
    .md-body code{background:#2a2a2e;padding:2px 5px;border-radius:4px;font-size:.88em}
    .md-body pre code{background:none}.md-body table{border-collapse:collapse;width:100%}
    .md-body td,.md-body th{border:1px solid #3a3a3e;padding:6px 12px}
    .md-body blockquote{border-left:3px solid #e3a84a;margin:0;padding:0 14px;color:#aaa}
    .fm{background:#242428;border:1px solid #3a3a3e;border-radius:8px;padding:8px 14px;margin-bottom:22px;font-size:13px}
    .fm-row{display:flex;gap:10px;padding:3px 0}
    .fm-row+.fm-row{border-top:1px solid #303035}
    .fm-k{color:#888;min-width:96px;flex-shrink:0;font-family:monospace}
    .fm-v{color:#cfcfcf;word-break:break-word}.fm-v a{color:#e3a84a;word-break:break-all}
    .fm-tags{display:flex;flex-wrap:wrap;gap:5px}
    .fm-tag{background:#2f2f34;border:1px solid #45454b;border-radius:999px;padding:1px 9px;color:#e3a84a;font-size:12px}
    </style></head><body>
    <div class="bar"><a href="javascript:history.back()">← Back</a><span>\(esc(filename))</span></div>
    <div class="wrap">\(content)</div>
    <script>document.addEventListener('DOMContentLoaded',()=>{ \(initJS) });</script>
    </body></html>
    """
}

// ── YAML frontmatter ─────────────────────────────────────────────────────────

/// One frontmatter field: a key and its value(s). `values` has more than one
/// entry only for list-valued keys (`tags`, `author`, …).
private struct FMField {
    let key: String
    let values: [String]
}

/// Splits a leading `---` … `---` YAML block off a Markdown document. Returns
/// the parsed fields (nil when there is no frontmatter) and the body that
/// follows. Handles only the small YAML subset these notes use: `key: value`,
/// inline `key: [a, b, c]`, and indented block lists of `- item`.
private func splitFrontmatter(_ text: String) -> (fields: [FMField]?, body: String) {
    let lines = text.components(separatedBy: "\n")
    guard let first = lines.first,
          first.trimmingCharacters(in: .whitespaces) == "---" else {
        return (nil, text)
    }
    var closeIdx: Int?
    if lines.count > 1 {
        for i in 1..<lines.count where lines[i].trimmingCharacters(in: .whitespaces) == "---" {
            closeIdx = i
            break
        }
    }
    guard let close = closeIdx else { return (nil, text) }

    func clean(_ s: String) -> String {
        var v = s.trimmingCharacters(in: .whitespaces)
        if v.count >= 2,
           (v.hasPrefix("\"") && v.hasSuffix("\"")) || (v.hasPrefix("'") && v.hasSuffix("'")) {
            v = String(v.dropFirst().dropLast())
        }
        if v.hasPrefix("[[") && v.hasSuffix("]]") {
            v = String(v.dropFirst(2).dropLast(2))
            if let bar = v.firstIndex(of: "|") { v = String(v[v.index(after: bar)...]) }
        }
        return v.trimmingCharacters(in: .whitespaces)
    }

    var fields: [FMField] = []
    var pendingKey: String?
    var pendingList: [String] = []

    func flush() {
        if let k = pendingKey { fields.append(FMField(key: k, values: pendingList)) }
        pendingKey = nil
        pendingList = []
    }

    for i in 1..<close {
        let raw = lines[i]
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { continue }

        if trimmed == "-" || trimmed.hasPrefix("- ") {
            let item = clean(String(trimmed.dropFirst(1)))
            if !item.isEmpty { pendingList.append(item) }
            continue
        }

        guard let colon = raw.firstIndex(of: ":") else { continue }
        flush()
        let key  = String(raw[..<colon]).trimmingCharacters(in: .whitespaces)
        let rest = String(raw[raw.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        if key.isEmpty { continue }

        if rest.isEmpty {
            pendingKey = key                       // value continues on block-list lines
        } else if rest.hasPrefix("[") && rest.hasSuffix("]") {
            let items = String(rest.dropFirst().dropLast())
                .split(separator: ",")
                .map { clean(String($0)) }
                .filter { !$0.isEmpty }
            fields.append(FMField(key: key, values: items))
        } else {
            fields.append(FMField(key: key, values: [clean(rest)]))
        }
    }
    flush()

    var body = close + 1 < lines.count ? lines[(close + 1)...].joined(separator: "\n") : ""
    while body.hasPrefix("\n") { body.removeFirst() }

    return (fields.isEmpty ? nil : fields, body)
}

/// Renders parsed frontmatter fields as a compact metadata card. List-valued
/// keys (and `tags`) become pills; bare URLs become links. Empty values are
/// dropped, and the card is omitted entirely if nothing is left to show.
private func renderFrontmatter(_ fields: [FMField]) -> String {
    var rows = ""
    for f in fields {
        let vals = f.values.filter { !$0.isEmpty }
        if vals.isEmpty { continue }

        let valHTML: String
        if f.key == "tags" || vals.count > 1 {
            valHTML = "<span class=\"fm-tags\">"
                + vals.map { "<span class=\"fm-tag\">\(esc($0))</span>" }.joined()
                + "</span>"
        } else if vals[0].hasPrefix("http://") || vals[0].hasPrefix("https://") {
            let u = esc(vals[0])
            valHTML = "<span class=\"fm-v\"><a href=\"\(u)\" target=\"_blank\" rel=\"noopener\">\(u)</a></span>"
        } else {
            valHTML = "<span class=\"fm-v\">\(esc(vals[0]))</span>"
        }
        rows += "<div class=\"fm-row\"><span class=\"fm-k\">\(esc(f.key))</span>\(valHTML)</div>"
    }
    return rows.isEmpty ? "" : "<div class=\"fm\">\(rows)</div>"
}
