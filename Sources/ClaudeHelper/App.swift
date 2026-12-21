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
            MenuContent().environment(model)
        } label: {
            MenuBarLabel()
        }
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

/// One line per limit for the signed-in account: "5-hour: 42%+, resets by 15:30".
func usageDetail(_ u: AccountUsage, now: Date = Date()) -> [String] {
    func line(_ name: String, _ f: UsageFigure?, _ reset: Date?) -> String {
        guard let f else { return name + ": not known" }
        if f.limitReached { return name + ": limit reached, resets " + (reset.map(UsageLine.when) ?? "soon") }
        return name + ": " + f.text + (reset.map { ", resets by " + UsageLine.when($0) } ?? "")
    }
    var out = [line("5-hour", u.fiveHour(now), u.fiveHourReset(now))]
    let week = u.sevenDay(now)
    if u.sevenDay != nil || week != nil { out.append(line("Week", week, u.weekReset(now))) }
    return out
}

/// "2 chats working · 5 in the last hour · 12 today"
func chatStatsLine(_ c: AppModel.ChatStats) -> String {
    let working = c.working.isEmpty ? "No chat working" : c.working.count == 1 ? "1 chat working" : "\(c.working.count) chats working"
    return working + " \u{00B7} \(c.lastHour) in the last hour \u{00B7} \(c.today) today"
}

struct MenuContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Open \(AppInfo.name)") { show(.sessions) }
        Button("Search Chats") { show(.search) }
        Button("Sync Chats") { show(.sync) }
        Divider()
        if let me = model.accountEntries.first(where: \.isActive) {
            Text("Signed in: " + me.title)
            if let u = me.usage {
                ForEach(usageDetail(u), id: \.self) { Text($0) }
            }
        }
        if let c = model.chatStats {
            Text(chatStatsLine(c))
            if !c.working.isEmpty {
                Menu("Working Now") {
                    ForEach(c.working.prefix(12)) { chat in
                        Button(chat.title.isEmpty ? "Untitled chat" : String(chat.title.prefix(60))) { model.openWorkingChat(chat) }
                    }
                }
            }
        }
        Divider()
        if model.switching {
            Text("Switching: " + (model.switchSteps.last ?? "starting"))
        } else if !model.accountEntries.isEmpty {
            Text("Switch account")
            ForEach(model.accountEntries) { e in
                let usage = usageSummary(e.usage).map { "   " + $0 } ?? ""
                if e.isActive {
                    Button("\u{2713} " + e.title + usage) {}.disabled(true)
                } else if let p = e.profile, !p.needsLogin {
                    Button("     " + e.title + usage) { model.activate(e) }
                } else {
                    Button("     " + e.title + (e.profile == nil ? " (log in to save)" : " (log in again)")) { model.activate(e) }
                }
            }
            if model.autoSwitchEnabled {
                Text(model.autoSwitchStatus ?? "Auto-switch on at \(model.autoSwitchThreshold)%")
            }
            Button("Manage Accounts...") { show(.accounts) }
        }
        Divider()
        Text(model.indexStatusText)
        if model.indexProgress.isRunning {
            Button("Stop Indexing") { model.cancelIndexing() }
        } else {
            Button("Update Search Index") { model.startIndexing() }
        }
        Divider()
        if let r = model.updater.available {
            Button(model.updater.installing ? "Installing Relay \(r.version)..." : "Install Relay \(r.version)...") { model.updater.confirmAndInstall() }
                .disabled(model.updater.installing)
        } else {
            Button(model.updater.checking ? "Checking for Updates..." : "Check for Updates...") {
                Task { @MainActor in
                    await model.updater.check(background: false)
                    if let e = model.updater.error {
                        model.notify(e, title: "Could not check for updates", warning: true, system: true)
                    } else if model.updater.available == nil {
                        model.notify("You have the latest version, \(model.updater.current).", title: "Relay is up to date", system: true)
                    }
                }
            }
            .disabled(model.updater.checking || !model.updater.canUpdate)
        }
        Toggle("Check for Updates Automatically", isOn: Binding(get: { model.updater.autoCheck }, set: { model.updater.autoCheck = $0 }))
        Divider()
        Button("Quit \(AppInfo.name)") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    func show(_ s: AppSection) {
        model.section = s
        openWindow(id: "main")
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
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
