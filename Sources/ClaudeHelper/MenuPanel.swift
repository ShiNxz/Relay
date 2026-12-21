import AppKit
import HelperCore
import SwiftUI

/// The panel the menu bar icon opens: who is signed in, their usage, what their chats are doing, and quick actions.
struct MenuPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    /// Set by the self-check, which draws the panel outside the menu bar where there is no window to open.
    var preview = false

    static let width: CGFloat = 372

    var me: AppModel.AccountEntry? { model.accountEntries.first(where: \.isActive) }
    var others: [AppModel.AccountEntry] { model.accountEntries.filter { !$0.isActive } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            banners
            if let u = me?.usage {
                usageCards(u)
            } else if me != nil {
                PanelNote(text: "No usage known yet. Claude samples it when it starts, and limits show as soon as a chat hits one.")
            }
            if let c = model.chatStats { statTiles(c) }
            if let c = model.chatStats, !c.working.isEmpty { workingList(c) }
            if !others.isEmpty || me == nil { accounts }
            actions
        }
        .padding(14)
        .frame(width: Self.width)
    }

    // MARK: Header

    var header: some View {
        HStack(spacing: 10) {
            if let me {
                Avatar(id: me.id, title: me.title, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(me.title).font(.headline).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 5) {
                        Circle().fill(model.claudeRunning ? Color.green : Color.secondary.opacity(0.5)).frame(width: 7, height: 7)
                        Text([me.nickname, model.claudeRunning ? "Claude is running" : "Claude is closed"].compactMap { $0 }.joined(separator: " \u{00B7} "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            } else {
                Image(nsImage: MenuBarIcon.image).renderingMode(.template).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(AppInfo.name).font(.headline)
                    Text("Claude is signed out").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            IconButton(symbol: "macwindow", help: "Open \(AppInfo.name)") { show(.sessions) }
            moreMenu
        }
    }

    var moreMenu: some View {
        Menu {
            Button("Search Chats") { show(.search) }
            Button("Sync Chats") { show(.sync) }
            Button("Manage Accounts...") { show(.accounts) }
            Divider()
            Text(model.indexStatusText)
            if model.indexProgress.isRunning {
                Button("Stop Indexing") { model.cancelIndexing() }
            } else {
                Button("Update Search Index") { model.startIndexing() }
            }
            Divider()
            Button(model.updater.checking ? "Checking for Updates..." : "Check for Updates...") { checkForUpdates() }
                .disabled(model.updater.checking || !model.updater.canUpdate)
            Toggle("Check for Updates Automatically", isOn: Binding(get: { model.updater.autoCheck }, set: { model.updater.autoCheck = $0 }))
            Divider()
            Button("Quit \(AppInfo.name)") { NSApp.terminate(nil) }
        } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: 15))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
    }

    // MARK: Banners

    @ViewBuilder var banners: some View {
        if model.switching {
            Banner(tint: .accentColor) {
                ProgressView().controlSize(.small)
                Text("Switching: " + (model.switchSteps.last ?? "starting")).font(.callout).lineLimit(2)
            }
        }
        if let r = model.updater.available {
            Banner(tint: .accentColor) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
                Text("Relay \(r.version) is available").font(.callout)
                Spacer(minLength: 4)
                Button(model.updater.installing ? "Installing..." : "Install") { later { model.updater.confirmAndInstall() } }
                    .controlSize(.small)
                    .disabled(model.updater.installing)
            }
        }
    }

    // MARK: Usage

    func usageCards(_ u: AccountUsage) -> some View {
        let now = Date()
        let week = u.sevenDay(now)
        return HStack(spacing: 10) {
            UsageCard(label: "5-hour", figure: u.fiveHour(now), reset: u.fiveHourReset(now))
            if u.sevenDay != nil || week != nil {
                UsageCard(label: "Week", figure: week, reset: u.weekReset(now))
            }
        }
        .help(UsageLine.help)
    }

    // MARK: Chats

    func statTiles(_ c: AppModel.ChatStats) -> some View {
        HStack(spacing: 10) {
            StatTile(value: c.working.count, label: "working now", live: !c.working.isEmpty)
            StatTile(value: c.lastHour, label: "last hour")
            StatTile(value: c.today, label: "today")
        }
        .help("Chats of the signed-in account: answering or running a tool now, and written to in the last hour and since midnight.")
    }

    func workingList(_ c: AppModel.ChatStats) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionLabel(text: "Working now")
            VStack(spacing: 0) {
                ForEach(c.working.prefix(5)) { chat in
                    RowButton(action: { model.openWorkingChat(chat) }) {
                        HStack(spacing: 8) {
                            Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(.green)
                                .symbolEffect(.pulse, options: .repeating)
                            Text(chat.title.isEmpty ? "Untitled chat" : chat.title).lineLimit(1).truncationMode(.tail)
                            Spacer(minLength: 4)
                            Image(systemName: "arrow.up.forward.app").foregroundStyle(.secondary)
                        }
                    }
                    .help("Open in Claude")
                }
                if c.working.count > 5 {
                    Text("and \(c.working.count - 5) more").font(.caption).foregroundStyle(.secondary).padding(.leading, 8).padding(.top, 2)
                }
            }
        }
    }

    // MARK: Accounts

    var accounts: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                SectionLabel(text: "Switch account")
                Spacer()
                if model.autoSwitchEnabled {
                    Text("Auto at \(model.autoSwitchThreshold)%")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                        .foregroundStyle(Color.accentColor)
                }
            }
            if let s = model.autoSwitchStatus, model.autoSwitchEnabled {
                Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8)
            }
            let next = model.autoSwitchEnabled ? model.autoSwitchPick?.id : nil
            VStack(spacing: 0) {
                ForEach(others) { e in AccountRowView(entry: e, isNext: e.id == next, disabled: model.switching) { later { model.activate(e) } } }
            }
            if others.isEmpty {
                PanelNote(text: "Only one account so far. Add another from Manage Accounts.")
            }
        }
    }

    // MARK: Actions

    var actions: some View {
        HStack(spacing: 8) {
            ActionTile(symbol: "bubble.left.and.bubble.right", title: "Chats") { show(.sessions) }
            ActionTile(symbol: "magnifyingglass", title: "Search") { show(.search) }
            ActionTile(symbol: "arrow.triangle.2.circlepath", title: "Sync") { show(.sync) }
            ActionTile(symbol: "person.2", title: "Accounts") { show(.accounts) }
        }
    }

    // MARK: Doing things

    func show(_ s: AppSection) {
        guard !preview else { return }
        model.section = s
        openWindow(id: "main")
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Run after the click is handled, so an alert does not open inside the closing panel's event.
    func later(_ f: @escaping @MainActor () -> Void) {
        guard !preview else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { f() } }
    }

    func checkForUpdates() {
        Task { @MainActor in
            await model.updater.check(background: false)
            if let e = model.updater.error {
                model.notify(e, title: "Could not check for updates", warning: true, system: true)
            } else if model.updater.available == nil {
                model.notify("You have the latest version, \(model.updater.current).", title: "Relay is up to date", system: true)
            }
        }
    }
}

// MARK: Pieces

/// Circle with the account's initial. Colors go by the account's place among all account ids, so each account
/// keeps its color and no two of the first eight share one.
struct Avatar: View {
    @Environment(AppModel.self) private var model
    let id: String
    let title: String
    var size: CGFloat = 28

    static let hues: [Double] = [0.58, 0.08, 0.36, 0.76, 0.95, 0.5, 0.13, 0.67]

    var hue: Double {
        let ids = model.accountEntries.map(\.id).sorted()
        return Self.hues[(ids.firstIndex(of: id) ?? 0) % Self.hues.count]
    }

    var body: some View {
        let initial = title.first(where: \.isLetter).map { String($0).uppercased() } ?? "?"
        Circle()
            .fill(LinearGradient(colors: [Color(hue: hue, saturation: 0.55, brightness: 0.85), Color(hue: hue, saturation: 0.7, brightness: 0.65)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: size, height: size)
            .overlay(Text(initial).font(.system(size: size * 0.45, weight: .semibold, design: .rounded)).foregroundStyle(.white))
    }
}

struct SectionLabel: View {
    let text: String
    var body: some View {
        Text(text.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary).tracking(0.4).padding(.leading, 2)
    }
}

struct PanelNote: View {
    let text: String
    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// Rounded card background used across the panel.
struct CardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content.background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.06)))
    }
}

extension View {
    func card() -> some View { modifier(CardBackground()) }
}

struct Banner<Content: View>: View {
    let tint: Color
    @ViewBuilder let content: Content
    var body: some View {
        HStack(spacing: 8) { content }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(tint.opacity(0.12)))
    }
}

/// One limit: big percent, a bar, and when it resets.
struct UsageCard: View {
    let label: String
    let figure: UsageFigure?
    let reset: Date?

    var color: Color {
        guard let f = figure else { return .secondary }
        if f.limitReached || f.percent >= 90 { return .red }
        return f.percent >= 70 ? .orange : .green
    }

    var caption: String {
        if figure?.limitReached == true { return "limit reached, resets " + (reset.map(UsageLine.when) ?? "soon") }
        if figure == nil { return "not known right now" }
        return reset.map { "resets by " + UsageLine.when($0) } ?? "no window open"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary).tracking(0.4)
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                if let f = figure {
                    Text("\(f.percent)").font(.system(size: 26, weight: .semibold, design: .rounded)).monospacedDigit()
                        .foregroundStyle(f.limitReached ? Color.red : Color.primary)
                    Text("%" + (f.atLeast && !f.limitReached ? "+" : "")).font(.system(size: 15, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                } else {
                    Text("?").font(.system(size: 26, weight: .semibold, design: .rounded)).foregroundStyle(.secondary)
                }
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    if let f = figure {
                        Capsule().fill(color).frame(width: max(f.percent > 0 ? 4 : 0, g.size.width * CGFloat(min(f.percent, 100)) / 100))
                    }
                }
            }
            .frame(height: 5)
            Text(caption).font(.caption2).foregroundStyle(figure?.limitReached == true ? Color.red : Color.secondary).lineLimit(1)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

struct StatTile: View {
    let value: Int
    let label: String
    var live = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text("\(value)").font(.system(size: 20, weight: .semibold, design: .rounded)).monospacedDigit()
                if live {
                    Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(.green).symbolEffect(.pulse, options: .repeating)
                }
            }
            Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

/// A full-width row that highlights under the pointer.
struct RowButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: Label
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            label
                .padding(.horizontal, 8).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hover ? Color.primary.opacity(0.08) : .clear))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct AccountRowView: View {
    let entry: AppModel.AccountEntry
    let isNext: Bool
    let disabled: Bool
    let action: () -> Void
    @State private var hover = false

    var canSwitch: Bool { entry.profile.map { !$0.needsLogin } ?? false }

    var body: some View {
        HStack(spacing: 9) {
            Avatar(id: entry.id, title: entry.title, size: 26)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(entry.title).lineLimit(1).truncationMode(.middle)
                    if isNext {
                        Text("next").font(.caption2.weight(.medium)).foregroundStyle(Color.accentColor)
                    }
                }
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            Button(canSwitch ? "Switch" : "Log In", action: action)
                .controlSize(.small)
                .disabled(disabled)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hover ? Color.primary.opacity(0.06) : .clear))
        .onHover { hover = $0 }
    }

    var subtitle: String {
        if !canSwitch { return entry.profile == nil ? "Not saved yet: log in once to save it" : "Saved login expired: log in again" }
        return usageSummary(entry.usage) ?? "No usage known"
    }
}

struct ActionTile: View {
    let symbol: String
    let title: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 15, weight: .medium)).frame(height: 18)
                Text(title).font(.caption)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(hover ? 0.12 : 0.06)))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct IconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 14))
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.primary.opacity(hover ? 0.1 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
    }
}
