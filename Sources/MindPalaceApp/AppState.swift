import Foundation
import SwiftUI
import ServiceManagement
import UserNotifications
import Security

@MainActor
final class AppState: ObservableObject {
    @Published var scanState: ScanState = .idle
    @Published var entryCount: Int = 0
    @Published var lastIndexed: String = "Never"
    @Published var serverRunning: Bool = false
    @Published var config: Config = DataStore.shared.config
    @Published var fdaGranted: Bool = true
    @Published var launchAtLogin: Bool = (SMAppService.mainApp.status == .enabled)
    @Published var tlsEnabled: Bool = false

    private let store = DataStore.shared
    private var serverThread: Thread?
    private var autoScanTask: Task<Void, Never>?

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // SMAppService requires the app to be launched via Launch Services (open command
            // or login item), not run directly from a shell. Error is expected in dev restarts.
        }
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    func checkFDA() {
        let notesDB = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.notes/NoteStore.sqlite")
        fdaGranted = FileManager.default.isReadableFile(atPath: notesDB.path)
        if !fdaGranted {
            print("[MindPalace] Full Disk Access not granted — index will be empty")
        }
    }

    // Called by AppDelegate after applicationDidFinishLaunching.
    // MindPalaceServer.run() blocks, so it lives on a dedicated OS thread.
    func startServer() async {
        let notifGranted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
        print("[MindPalace] Notifications \(notifGranted ? "granted" : "denied")")

        // TLS setup runs on a background thread; first run will show a keychain auth dialog.
        let identity = await Task.detached(priority: .userInitiated) {
            try? CertificateManager.shared.setup()
        }.value
        tlsEnabled = identity != nil
        if !tlsEnabled { print("[MindPalace] TLS setup failed — falling back to plain HTTP") }

        let server = MindPalaceServer(store: store, port: store.config.port, tlsIdentity: identity)
        let thread = Thread { [weak self] in
            do {
                try server.run()
            } catch {
                print("[MindPalace] Server stopped: \(error)")
                Task { @MainActor [weak self] in
                    self?.serverRunning = false
                    self?.scanState = .error("Server failed: \(error.localizedDescription)")
                }
            }
        }
        thread.name = "com.mindpalace.server"
        thread.qualityOfService = .userInteractive
        thread.start()
        serverThread = thread
        serverRunning = true
        checkFDA()
        await reindex(source: .all)
    }

    // Force certificate regeneration (e.g. after network change). Restarts the server.
    func regenerateCertificates() async {
        let identity = await Task.detached(priority: .userInitiated) {
            try? CertificateManager.shared.regenerate()
        }.value
        tlsEnabled = identity != nil
        // The running server continues on the old cert until restart; prompt user.
        scanState = tlsEnabled
            ? .done
            : .error("Certificate regeneration failed — restart the app to retry")
    }

    func reindex(source: ScanSource = .all) async {
        checkFDA()
        guard !scanState.isRunning else { return }
        scanState = .running
        store.update(scanState: .running)

        let cfg = store.config
        let src = source

        do {
            let (entries, meta) = try await Task.detached(priority: .userInitiated) {
                try await MindPalaceScanner.scan(config: cfg, source: src)
            }.value
            store.update(entries: entries, meta: meta)
            store.update(scanState: .done)
            entryCount = entries.count
            lastIndexed = meta.indexed
            scanState = .done
            sendScanNotification(count: entries.count, source: src)
        } catch {
            let state = ScanState.error(error.localizedDescription)
            store.update(scanState: state)
            scanState = state
        }

        scheduleAutoScan()
    }

    func updateConfig(_ newConfig: Config) {
        config = newConfig
        store.update(config: newConfig)
        newConfig.save()
        Task { await reindex(source: .all) }
    }

    private func scheduleAutoScan() {
        autoScanTask?.cancel()
        let hours = store.config.scanIntervalHours
        guard hours > 0 else { return }
        print("[MindPalace] Auto-scan scheduled in \(hours)h")
        autoScanTask = Task {
            try? await Task.sleep(for: .seconds(hours * 3600))
            guard !Task.isCancelled else { return }
            print("[MindPalace] Auto-scan firing")
            await reindex(source: .all)
        }
    }

    private func sendScanNotification(count: Int, source: ScanSource) {
        let content = UNMutableNotificationContent()
        content.title = "Mind Palace"
        switch source {
        case .all:     content.body = "Indexed \(count) entries"
        case .notes:   content.body = "Notes re-indexed · \(count) total entries"
        case .folders: content.body = "Folders re-indexed · \(count) total entries"
        }
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }
}

// Weak reference used by HTTP server handlers to trigger scans without
// capturing the @MainActor AppState across actor boundaries.
final class AppStateRef: @unchecked Sendable {
    static weak var shared: AppState?
}
