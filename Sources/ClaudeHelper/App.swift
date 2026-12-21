import AppKit
import HelperCore
import SwiftUI

struct ClaudeHelperApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        Window(AppInfo.name, id: "main") {
            MainView()
                .environment(model)
                .frame(minWidth: 900, minHeight: 560)
        }
        .defaultSize(width: 1180, height: 720)

        MenuBarExtra {
            MenuPanel().environment(model)
        } label: {
            MenuBarLabel()
        }
        .menuBarExtraStyle(.window)
    }
}

/// The menu bar icon. It lives as long as the app, so it also opens the window when a notification is clicked.
struct MenuBarLabel: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(nsImage: MenuBarIcon.image)
            .onReceive(NotificationCenter.default.publisher(for: .openHelperWindow)) { _ in
                openWindow(id: "main")
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
            }
    }
}

/// "5h 42% · wk 81%" for menus ("+" when used since Claude last recorded it, "?" when not known), or nil without data.
func usageSummary(_ u: AccountUsage?, now: Date = Date()) -> String? {
    guard let u else { return nil }
    let five = u.fiveHour(now), week = u.sevenDay(now)
    if week?.limitReached == true { return "weekly limit until " + (u.weekReset(now).map(UsageLine.when) ?? "reset") }
    if five?.limitReached == true { return "5h limit until " + (u.fiveHourReset(now).map(UsageLine.when) ?? "reset") }
    var parts = ["5h " + (five?.text ?? "?")]
    if u.sevenDay != nil || week != nil { parts.append("wk " + (week?.text ?? "?")) }
    return parts.joined(separator: " \u{00B7} ")
}

struct MainView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(AppSection.allCases, selection: Binding(get: { model.section }, set: { if let s = $0 { model.section = s } })) { s in
                Label(s.rawValue, systemImage: s.icon).tag(s)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190)
            .safeAreaInset(edge: .bottom) { SidebarFooter() }
        } detail: {
            VStack(spacing: 0) {
                switch model.section {
                case .sessions: SessionsView()
                case .search: SearchView()
                case .accounts: AccountsView()
                case .sync: SyncView()
                case .backups: BackupsView()
                }
            }
            .overlay(alignment: .bottom) {
                if let t = model.toast {
                    ToastView(toast: t) { model.toast = nil }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .onTapGesture { model.toast = nil }
                }
            }
            .animation(.easeOut(duration: 0.2), value: model.toast)
        }
        .sheet(item: $model.planSheet) { _ in PlanSheetView() }
        .onAppear {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }
        .onDisappear { NSApp.setActivationPolicy(.accessory) }
        .task {
            if let dir = SelfCheck.outputDir { await SelfCheck.run(model: model, dir: dir) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            // Only the main window, not its sheets and alerts. Read off the main thread, and the window
            // only redraws when a chat changed, so switching back to Relay stays quick.
            guard (note.object as? NSWindow)?.title == AppInfo.name else { return }
            model.refreshInBackground()
        }
    }
}

struct SidebarFooter: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle().fill(model.claudeRunning ? Color.green : Color.secondary).frame(width: 7, height: 7)
                Text(model.claudeRunning ? "Claude is running" : "Claude is not running")
            }
            if model.indexProgress.isRunning {
                ProgressView(value: model.indexProgress.fraction).controlSize(.small)
            }
            Text(model.indexStatusText).lineLimit(2)
            if let r = model.updater.available {
                HStack(spacing: 6) {
                    Text("Relay \(r.version) is available").foregroundStyle(.primary)
                    Button("Install") { model.updater.confirmAndInstall() }
                        .controlSize(.small)
                        .disabled(model.updater.installing)
                }
                .padding(.top, 4)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
