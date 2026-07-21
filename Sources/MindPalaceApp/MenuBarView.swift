import SwiftUI
import AppKit

struct MenuBarView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            statusHeader
            if !appState.fdaGranted {
                Divider()
                fdaWarningButton
            }
            Divider()
            actionButtons
            Divider()
            reindexButtons
            Divider()
            quitButton
        }
        .frame(width: 220)
    }

    private var statusHeader: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text("Mind Palace")
                    .font(.system(size: 13, weight: .semibold))
                Text(statusText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var fdaWarningButton: some View {
        menuButton("Grant Full Disk Access…", icon: "lock.shield") {
            NSWorkspace.shared.open(
                URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
            )
        }
        .foregroundStyle(.orange)
    }

    private var actionButtons: some View {
        Group {
            menuButton("Open in Browser", icon: "safari") {
                let scheme = appState.tlsEnabled ? "https" : "http"
                NSWorkspace.shared.open(URL(string: "\(scheme)://localhost:\(appState.config.port)")!)
            }
            menuButton(appState.launchAtLogin ? "Launch at Login  ✓" : "Launch at Login", icon: "power.circle") {
                appState.setLaunchAtLogin(!appState.launchAtLogin)
            }
            if appState.tlsEnabled {
                menuButton("Show CA Certificate in Finder", icon: "checkmark.seal") {
                    NSWorkspace.shared.activateFileViewerSelecting([CertificateManager.shared.caCertURL])
                }
                menuButton("Regenerate Certificates…", icon: "arrow.clockwise.circle") {
                    Task { await appState.regenerateCertificates() }
                }
            }
        }
    }

    private var reindexButtons: some View {
        Group {
            menuButton("Re-scan Everything", icon: "arrow.clockwise") {
                Task { await appState.reindex(source: .all) }
            }
            .disabled(appState.scanState.isRunning)

            menuButton("Re-scan Notes", icon: "note.text") {
                Task { await appState.reindex(source: .notes) }
            }
            .disabled(appState.scanState.isRunning)

            menuButton("Re-scan Folders", icon: "folder") {
                Task { await appState.reindex(source: .folders) }
            }
            .disabled(appState.scanState.isRunning)
        }
    }

    private var quitButton: some View {
        menuButton("Quit Mind Palace", icon: "power") {
            NSApplication.shared.terminate(nil)
        }
    }

    private func menuButton(_ label: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: icon)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .hoverEffect()
    }

    private var statusColor: Color {
        if !appState.fdaGranted { return .orange }
        switch appState.scanState {
        case .idle:    return appState.serverRunning ? .green : .gray
        case .running: return .orange
        case .done:    return .green
        case .error:   return .red
        }
    }

    private var statusText: String {
        if !appState.fdaGranted { return "Full Disk Access required" }
        guard appState.serverRunning else { return "Server failed — port \(appState.config.port) in use?" }
        switch appState.scanState {
        case .idle:    return "Ready · \(appState.entryCount) entries"
        case .running: return "Scanning…"
        case .done:
            let scheme = appState.tlsEnabled ? "https" : "http"
            return "\(appState.entryCount) entries · \(scheme)://:\(appState.config.port)"
        case .error(let msg): return msg
        }
    }
}

// Simple hover highlight for menu items
private extension View {
    func hoverEffect() -> some View {
        self.modifier(HoverHighlight())
    }
}

private struct HoverHighlight: ViewModifier {
    @State private var isHovered = false
    func body(content: Content) -> some View {
        content
            .background(isHovered ? Color.accentColor.opacity(0.15) : Color.clear)
            .cornerRadius(4)
            .onHover { isHovered = $0 }
    }
}
