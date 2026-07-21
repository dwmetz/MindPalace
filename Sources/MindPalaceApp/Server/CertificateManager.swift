import Foundation
import Security
import Darwin

enum CertError: Error, LocalizedError {
    case opensslFailed(String)
    case loadFailed(String)
    case keychainFailed(String)

    var errorDescription: String? {
        switch self {
        case .opensslFailed(let m): return "Certificate generation failed: \(m)"
        case .loadFailed(let m):    return "Certificate load failed: \(m)"
        case .keychainFailed(let m): return "Keychain operation failed: \(m)"
        }
    }
}

final class CertificateManager {
    static let shared = CertificateManager()

    // Exposed so the menu bar can reveal it in Finder for sharing with other devices.
    var caCertURL: URL { certsDir.appendingPathComponent("MindPalaceCA.crt") }

    private let certsDir: URL
    private var caKeyURL:    URL { certsDir.appendingPathComponent("ca.key") }
    private var serverCertURL: URL { certsDir.appendingPathComponent("server.crt") }
    private var serverKeyURL:  URL { certsDir.appendingPathComponent("server.key") }
    private var p12URL:        URL { certsDir.appendingPathComponent("server.p12") }

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MindPalace/certs")
        certsDir = appSupport
    }

    // Call once at startup (on a background thread — may show a keychain auth dialog on first run).
    func setup() throws -> SecIdentity {
        try FileManager.default.createDirectory(at: certsDir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: p12URL.path) {
            try generateCerts()
            try installCATrust()
        }
        return try loadIdentity()
    }

    // Force regeneration (e.g. after IP change or cert expiry). Called from menu bar.
    func regenerate() throws -> SecIdentity {
        for url in [caCertURL, caKeyURL, serverCertURL, serverKeyURL, p12URL] {
            try? FileManager.default.removeItem(at: url)
        }
        // Also remove the serial file openssl creates
        try? FileManager.default.removeItem(at: certsDir.appendingPathComponent("ca.srl"))
        return try setup()
    }

    // MARK: - Private

    private func generateCerts() throws {
        let openssl = "/usr/bin/openssl"
        let csrURL  = certsDir.appendingPathComponent("server.csr")
        let extURL  = certsDir.appendingPathComponent("server.ext")

        // Build Subject Alternative Names: loopback + Bonjour hostname + all current LAN IPs
        var sans = ["IP:127.0.0.1", "DNS:localhost"]
        let bonjour = bonjourHostname()
        if !bonjour.isEmpty { sans.append("DNS:\(bonjour)") }
        sans += currentLANIPs().map { "IP:\($0)" }

        try sans.joined(separator: ",")
            .wrappedInSANLine()
            .write(to: extURL, atomically: true, encoding: .utf8)

        // 1. CA key + self-signed root cert (10-year validity)
        try runProcess(openssl, ["genrsa", "-out", caKeyURL.path, "2048"])
        try runProcess(openssl, [
            "req", "-new", "-x509",
            "-key", caKeyURL.path,
            "-out", caCertURL.path,
            "-days", "3650",
            "-subj", "/CN=MindPalace Local CA/O=MindPalace"
        ])

        // 2. Server key + CSR
        try runProcess(openssl, ["genrsa", "-out", serverKeyURL.path, "2048"])
        try runProcess(openssl, [
            "req", "-new",
            "-key", serverKeyURL.path,
            "-out", csrURL.path,
            "-subj", "/CN=localhost/O=MindPalace"
        ])

        // 3. Sign server cert with the CA, injecting the SAN extension
        try runProcess(openssl, [
            "x509", "-req",
            "-in", csrURL.path,
            "-CA", caCertURL.path,
            "-CAkey", caKeyURL.path,
            "-CAcreateserial",
            "-out", serverCertURL.path,
            "-days", "3650",
            "-extfile", extURL.path
        ])

        // 4. Bundle cert + key into PKCS12 for SecPKCS12Import
        try runProcess(openssl, [
            "pkcs12", "-export",
            "-in", serverCertURL.path,
            "-inkey", serverKeyURL.path,
            "-out", p12URL.path,
            "-passout", "pass:mindpalace-local"
        ])

        // Clean up temp files
        for tmp in [csrURL, extURL] { try? FileManager.default.removeItem(at: tmp) }

        print("[MindPalace] TLS certificates generated at \(certsDir.path)")
        print("[MindPalace] SANs: \(sans.joined(separator: ", "))")
    }

    // Adds the CA cert to the user's login keychain as a trusted root.
    // Triggers a system password/Touch ID dialog — intentional.
    private func installCATrust() throws {
        let home     = FileManager.default.homeDirectoryForCurrentUser.path
        let keychain = "\(home)/Library/Keychains/login.keychain-db"
        try runProcess("/usr/bin/security", [
            "add-trusted-cert",
            "-r", "trustRoot",
            "-k", keychain,
            caCertURL.path
        ])
        print("[MindPalace] CA certificate trusted in login keychain")
    }

    private func loadIdentity() throws -> SecIdentity {
        let p12Data = try Data(contentsOf: p12URL)
        let options = [kSecImportExportPassphrase as String: "mindpalace-local"] as CFDictionary
        var rawItems: CFArray?
        let status = SecPKCS12Import(p12Data as CFData, options, &rawItems)
        guard status == errSecSuccess,
              let items = rawItems as? [[String: Any]],
              let first = items.first,
              let rawId = first[kSecImportItemIdentity as String]
        else {
            throw CertError.loadFailed("SecPKCS12Import failed (status \(status))")
        }
        // CF type bridging from Any always succeeds once the key exists
        return rawId as! SecIdentity
    }

    // MARK: - Network helpers

    private func currentLANIPs() -> [String] {
        var result: [String] = []
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0 else { return result }
        defer { freeifaddrs(addrs) }
        var ptr = addrs
        while let cur = ptr {
            if let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len),
                               &buf, socklen_t(NI_MAXHOST),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: buf)
                    if ip != "127.0.0.1" { result.append(ip) }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return result
    }

    private func bonjourHostname() -> String {
        var buf = [CChar](repeating: 0, count: 256)
        guard gethostname(&buf, 256) == 0 else { return "" }
        var host = String(cString: buf)
        if !host.hasSuffix(".local") { host += ".local" }
        return host
    }

    @discardableResult
    private func runProcess(_ executable: String, _ args: [String]) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        let out = Pipe(), err = Pipe()
        proc.standardOutput = out
        proc.standardError  = err
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw CertError.opensslFailed("\(URL(fileURLWithPath: executable).lastPathComponent) exit \(proc.terminationStatus): \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }
}

private extension String {
    func wrappedInSANLine() -> String { "subjectAltName = \(self)" }
}
