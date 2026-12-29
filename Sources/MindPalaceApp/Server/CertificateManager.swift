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

    // Apple's trust evaluation rejects TLS server certs valid for more than 825 days,
    // even under a user-trusted CA. Stay under that and renew at startup.
    private static let serverCertDays = 820
    private static let maxServerCertDays = 825
    private static let renewBeforeDays = 30

    private let certsDir: URL
    private var caKeyURL:    URL { certsDir.appendingPathComponent("ca.key") }
    private var serverCertURL: URL { certsDir.appendingPathComponent("server.crt") }
    private var serverKeyURL:  URL { certsDir.appendingPathComponent("server.key") }
    private var p12URL:        URL { certsDir.appendingPathComponent("server.p12") }

    private let openssl = "/usr/bin/openssl"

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
        } else if serverCertNeedsRenewal() {
            // Keep the existing CA so devices that already trust it need no changes.
            // On failure the old cert is untouched, so carry on with it.
            do { try issueServerCert() }
            catch { print("[MindPalace] Server certificate renewal failed: \(error.localizedDescription)") }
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
        // CA key + self-signed root cert (10-year validity)
        try runProcess(openssl, ["genrsa", "-out", caKeyURL.path, "2048"])
        try runProcess(openssl, [
            "req", "-new", "-x509",
            "-key", caKeyURL.path,
            "-out", caCertURL.path,
            "-days", "3650",
            "-subj", "/CN=MindPalace Local CA/O=MindPalace"
        ])

        try issueServerCert()
    }

    // True when the server cert is close to expiry, or lasts longer than Apple allows.
    private func serverCertNeedsRenewal() -> Bool {
        // `openssl x509 -checkend N` exits 0 when the cert is still valid N seconds from now.
        func validIn(days: Int) -> Bool {
            (try? runProcess(openssl, ["x509", "-in", serverCertURL.path, "-noout",
                                       "-checkend", String(days * 86_400)])) != nil
        }
        return !validIn(days: Self.renewBeforeDays) || validIn(days: Self.maxServerCertDays)
    }

    // Issues a server cert from the existing CA. Files are built in a staging directory
    // and moved into place only once every step has succeeded.
    private func issueServerCert() throws {
        let fm = FileManager.default
        let staging = certsDir.appendingPathComponent("staging-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let csrURL  = staging.appendingPathComponent("server.csr")
        let extURL  = staging.appendingPathComponent("server.ext")
        let newCert = staging.appendingPathComponent("server.crt")
        let newKey  = staging.appendingPathComponent("server.key")
        let newP12  = staging.appendingPathComponent("server.p12")

        // Build Subject Alternative Names: loopback + Bonjour hostname + all current LAN IPs
        var sans = ["IP:127.0.0.1", "DNS:localhost"]
        let bonjour = bonjourHostname()
        if !bonjour.isEmpty { sans.append("DNS:\(bonjour)") }
        sans += currentLANIPs().map { "IP:\($0)" }

        try (sans.joined(separator: ",").wrappedInSANLine() + "\nextendedKeyUsage = serverAuth\n")
            .write(to: extURL, atomically: true, encoding: .utf8)

        // 1. Server key + CSR
        try runProcess(openssl, ["genrsa", "-out", newKey.path, "2048"])
        try runProcess(openssl, [
            "req", "-new",
            "-key", newKey.path,
            "-out", csrURL.path,
            "-subj", "/CN=localhost/O=MindPalace"
        ])

        // 2. Sign server cert with the CA, injecting the SAN extension
        try runProcess(openssl, [
            "x509", "-req",
            "-in", csrURL.path,
            "-CA", caCertURL.path,
            "-CAkey", caKeyURL.path,
            "-CAcreateserial",
            "-out", newCert.path,
            "-days", String(Self.serverCertDays),
            "-extfile", extURL.path
        ])

        // 3. Bundle cert + key into PKCS12 for SecPKCS12Import
        try runProcess(openssl, [
            "pkcs12", "-export",
            "-in", newCert.path,
            "-inkey", newKey.path,
            "-out", newP12.path,
            "-passout", "pass:mindpalace-local"
        ])

        // p12 is what the server loads, so it goes first.
        for (new, dest) in [(newP12, p12URL), (newKey, serverKeyURL), (newCert, serverCertURL)] {
            if fm.fileExists(atPath: dest.path) {
                _ = try fm.replaceItemAt(dest, withItemAt: new)
            } else {
                try fm.moveItem(at: new, to: dest)
            }
        }

        print("[MindPalace] TLS server certificate issued at \(certsDir.path)")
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
        // No timeout: `security` may be waiting on a keychain prompt.
        let result = try runProcessDraining(executable, args)
        guard result.status == 0 else {
            let msg = String(data: result.stderr, encoding: .utf8) ?? ""
            throw CertError.opensslFailed("\(URL(fileURLWithPath: executable).lastPathComponent) exit \(result.status): \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return String(data: result.stdout, encoding: .utf8) ?? ""
    }
}

private extension String {
    func wrappedInSANLine() -> String { "subjectAltName = \(self)" }
}
