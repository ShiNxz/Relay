import AppKit
import HelperCore
import SwiftUI

/// One chat, with its copies in every account folder being shown.
struct SessionRow: Identifiable {
    /// The copy shown: the signed-in account's when it has one, otherwise the newest.
    let record: SessionRecord
    /// Every copy in the folders being shown. Changes from the table go to all of them.
    let copies: [SessionRecord]
    /// One line per copy, for the Accounts tooltip.
    let copyLabels: [String]
    let accountCount: Int
    let edit: SessionEdit?
    let hasPending: Bool
    /// The signed-in account has this chat, so Claude can open it.
    let inSignedIn: Bool
    /// The signed-in account lacks it and can take it in.
    let pullable: Bool
    // Worked out once: sorting reads them many times.
    let project: String
    let projectKey: String
    let lastActivity: Date

    init(record: SessionRecord, copies: [SessionRecord], copyLabels: [String], accountCount: Int, edit: SessionEdit?,
         hasPending: Bool, inSignedIn: Bool, pullable: Bool) {
        self.record = record
        self.copies = copies
        self.copyLabels = copyLabels
        self.accountCount = accountCount
        self.edit = edit
        self.hasPending = hasPending
        self.inSignedIn = inSignedIn
        self.pullable = pullable
        projectKey = ProjectGroup.key(forCwd: record.cwd)
        // The same project the By Project view puts it in, so a worktree chat shows its repo.
        project = projectKey == ProjectGroup.noFolder ? ""
            : projectKey.hasSuffix("/scratch-workspaces") ? "Scratch workspaces"
            : projectKey.split(separator: "/").suffix(2).joined(separator: "/")
        lastActivity = copies.map { $0.lastActivityAt ?? $0.fileMTime }.max() ?? record.fileMTime
    }

    var id: String { record.sessionId }
    var title: String { edit?.title ?? record.title }
    var isArchived: Bool { edit?.isArchived ?? record.isArchived }
    var isStarred: Bool { edit?.isStarred ?? record.isStarred }
    var accountsText: String { accountCount == 1 ? (copyLabels.first ?? "") : "\(accountCount) accounts" }
    var archivedSort: Int { isArchived ? 1 : 0 }
    var hereSort: Int { inSignedIn ? 0 : pullable ? 1 : 2 }
    var pinnedSort: Int { isStarred ? 1 : 0 }
}

/// The chats of one project folder, for the By Project view.
struct ProjectGroup: Identifiable {
    let id: String
    let name: String
    /// The folder, with ~ for the home folder.
    let path: String
    let rows: [SessionRow]
    let lastActivity: Date

    /// The project a chat belongs to: its folder, with worktrees (<repo>/.claude/worktrees/<name>) under their
    /// repo and Claude's scratch workspaces together.
    static let noFolder = "(none)"

    static func key(forCwd cwd: String) -> String {
        guard !cwd.isEmpty else { return noFolder }
        for marker in ["/.claude/worktrees/", "/.worktrees/"] {
            if let r = cwd.range(of: marker) { return String(cwd[..<r.lowerBound]) }
        }
        if let r = cwd.range(of: "/scratch-workspaces/") { return String(cwd[..<r.lowerBound]) + "/scratch-workspaces" }
        return cwd.count > 1 && cwd.hasSuffix("/") ? String(cwd.dropLast()) : cwd
    }

    /// Projects by their latest chat, newest first; chats in each by last activity.
    static func groups(_ rows: [SessionRow]) -> [ProjectGroup] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let byKey = Dictionary(grouping: rows, by: \.projectKey)
        func last(_ key: String, _ n: Int) -> String {
            key.split(separator: "/").suffix(n).joined(separator: "/")
        }
        // Two projects with the same folder name show their parent folder too.
        var nameCount: [String: Int] = [:]
        for key in byKey.keys { nameCount[last(key, 1), default: 0] += 1 }
        return byKey.map { key, rows in
            let sorted = rows.sorted { $0.lastActivity > $1.lastActivity }
            let name: String
            if key == noFolder {
                name = "No project folder"
            } else if key.hasSuffix("/scratch-workspaces") {
                name = "Scratch workspaces"
            } else {
                name = nameCount[last(key, 1), default: 0] > 1 ? last(key, 2) : last(key, 1)
            }
            let path = key == noFolder ? "" : key.hasPrefix(home) ? "~" + key.dropFirst(home.count) : key
            return ProjectGroup(id: key, name: name, path: path, rows: sorted, lastActivity: sorted.first?.lastActivity ?? .distantPast)
        }
        .sorted { $0.lastActivity != $1.lastActivity ? $0.lastActivity > $1.lastActivity : $0.name < $1.name }
    }
}

enum SessionsLayout: String {
    case list, projects
}

/// What the row list is worked out from; the same inputs give the same rows.
private struct RowInputs: Hashable {
    let snapshot: Int
    let pending: [String: SessionEdit]
    let query: String
    let status: StatusFilter
    let folder: String
    let emails: [String: String]
    let nicknames: [String: String]
    let sort: [KeyPathComparator<SessionRow>]
}

/// Rows and project groups from the last inputs. A class in @State, so reading and filling it during a redraw
/// does not cause another one.
private final class RowMemo {
    var inputs: RowInputs?
    var rows: [SessionRow] = []
    var groups: [ProjectGroup]?
}

enum StatusFilter: String, CaseIterable, Identifiable {
    case all = "All", active = "Active", archived = "Archived", pinned = "Pinned", elsewhere = "Not in this account", pending = "Changed"
    var id: String { rawValue }
}

struct SessionsView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var status: StatusFilter = SelfCheck.sessionsFilter ?? .all
    @State private var folderFilter = "all-live"
    @State private var selection = Set<String>()
    @State private var sortOrder = [KeyPathComparator(\SessionRow.lastActivity, order: .reverse)]
    @State private var renaming: [SessionRow] = []
    @State private var showInspector = false
    @State private var memo = RowMemo()
    @AppStorage("sessions.layout") private var layout: SessionsLayout = .list
    /// Folded projects in the By Project view, one key per line.
    @AppStorage("sessions.collapsedProjects") private var collapsedRaw = ""

    /// The rows for the current filters, worked out again only when the chats or the filters change (not on
    /// every click), because with hundreds of chats that takes a noticeable moment.
    var rows: [SessionRow] {
        let inputs = RowInputs(snapshot: model.snapshotVersion, pending: model.pending, query: query, status: status,
                               folder: folderFilter, emails: model.accountEmails, nicknames: model.nicknames, sort: sortOrder)
        if memo.inputs == inputs { return memo.rows }
        let rows = computeRows()
        memo.inputs = inputs
        memo.rows = rows
        memo.groups = nil
        return rows
    }

    var groups: [ProjectGroup] {
        let rows = self.rows
        if let g = memo.groups { return g }
        let g = ProjectGroup.groups(rows)
        memo.groups = g
        return g
    }

    var collapsed: Set<String> { Set(collapsedRaw.split(separator: "\n").map(String.init)) }

    func setCollapsed(_ keys: Set<String>) { collapsedRaw = keys.sorted().joined(separator: "\n") }

    func toggle(_ g: ProjectGroup) {
        var c = collapsed
        if c.contains(g.id) {
            c.remove(g.id)
        } else {
            c.insert(g.id)
            // Hidden chats must not stay selected, or the toolbar would act on chats you cannot see.
            selection.subtract(g.rows.map(\.id))
        }
        setCollapsed(c)
    }

    func computeRows() -> [SessionRow] {
        guard let snap = model.snapshot else { return [] }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let have = model.signedInChatIds
        let active = snap.activeAccountId
        // Copies of each chat in the folders the Folder menu shows.
        var byChat: [String: [SessionRecord]] = [:]
        var order: [String] = []
        for f in snap.folders {
            switch folderFilter {
            case "all": break
            case "all-live": if f.folder.isBackupCopy { continue }
            default: if f.folder.id != folderFilter { continue }
            }
            for s in f.sessions {
                if byChat[s.sessionId] == nil { order.append(s.sessionId) }
                byChat[s.sessionId, default: []].append(s)
            }
        }
        var out: [SessionRow] = []
        for sid in order {
            let copies = byChat[sid]!
            let primary = copies.first { $0.folder.accountId == active && !$0.folder.isBackupCopy }
                ?? copies.max { ($0.lastActivityAt ?? $0.fileMTime) < ($1.lastActivityAt ?? $1.fileMTime) }!
            let row = SessionRow(record: primary, copies: copies,
                                 copyLabels: copies.map { model.label($0.folder) }.sorted(),
                                 accountCount: Set(copies.map { $0.folder.isBackupCopy ? $0.folder.id : $0.folder.accountId }).count,
                                 edit: model.pending[primary.id], hasPending: copies.contains { model.pending[$0.id] != nil },
                                 inSignedIn: have.contains(sid), pullable: copies.contains { model.canPull($0, have: have) })
            switch status {
            case .all: break
            case .active: if row.isArchived { continue }
            case .archived: if !row.isArchived { continue }
            case .pinned: if !row.isStarred { continue }
            case .elsewhere: if !row.pullable { continue }
            case .pending: if !row.hasPending { continue }
            }
            if !q.isEmpty {
                let hay = (row.title + " " + primary.cwd + " " + sid + " " + (primary.cliSessionId ?? "") + " " + row.copyLabels.joined(separator: " ")).lowercased()
                if !hay.contains(q) { continue }
            }
            out.append(row)
        }
        return out.sorted(using: sortOrder)
    }

    func rows(_ ids: Set<String>) -> [SessionRow] { rows.filter { ids.contains($0.id) } }

    /// Copies that changes go to: the live ones, or the backup copies for a chat that only exists there.
    static func editTargets(_ rows: [SessionRow]) -> [SessionRecord] {
        rows.flatMap { r in
            let live = r.copies.filter { !$0.folder.isBackupCopy }
            return live.isEmpty ? r.copies : live
        }
    }

    var body: some View {
        let rows = self.rows
        let groups = layout == .projects ? self.groups : []
        let folded = collapsed
        // Chats in folded projects are out of sight, so the toolbar does not act on them.
        let shown = layout == .projects ? groups.filter { !folded.contains($0.id) }.flatMap(\.rows) : rows
        let selected = shown.filter { selection.contains($0.id) }
        let targets = Self.editTargets(selected)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("View", selection: $layout) {
                    Text("List").tag(SessionsLayout.list)
                    Text("By Project").tag(SessionsLayout.projects)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Every chat in one table, or grouped by project folder with the most recently active project first")
                Picker("Show", selection: $status) {
                    ForEach(StatusFilter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 540)
                .help("Not in this account: chats the signed-in account does not have, so Claude cannot open them yet.")
                Picker("Folder", selection: $folderFilter) {
                    Text("All accounts").tag("all-live")
                    Text("All, including backup copies").tag("all")
                    Divider()
                    ForEach(model.snapshot?.folders ?? []) { f in
                        Text("\(model.label(f.folder)) (\(f.sessions.count))").tag(f.folder.id)
                    }
                }
                .frame(maxWidth: 330)
                .help("Pick one account folder to see and change only its copies")
                Spacer()
                if layout == .projects, !groups.isEmpty {
                    let allFolded = groups.allSatisfy { folded.contains($0.id) }
                    Button(allFolded ? "Expand All" : "Collapse All") { setAllFolded(!allFolded, groups) }
                        .controlSize(.small)
                        .help(allFolded ? "Show the chats of every project" : "Fold every project down to its name")
                }
                Text(countText(rows.count, projects: layout == .projects ? groups.count : nil))
                    .foregroundStyle(.secondary).font(.callout).fixedSize()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            switch layout {
            case .list: table(rows)
            case .projects: projectList(groups, folded: folded)
            }

            if !model.pending.isEmpty { PendingBar() }
        }
        .searchable(text: $query, placement: .toolbar, prompt: "Filter by title, project, account or id")
        .toolbar {
            ToolbarItemGroup {
                Button { model.previewPull(selected.flatMap(\.copies)) } label: { Label("Add to This Account", systemImage: "square.and.arrow.down") }
                    .help("Copy the selected chats into the signed-in account so Claude can open them")
                    .disabled(!selected.contains { $0.pullable })
                Button { model.queue(targets, archived: false) } label: { Label("Restore", systemImage: "arrow.uturn.backward") }
                    .help("Restore the selected archived chats")
                    .disabled(!selected.contains { $0.isArchived })
                Button { model.queue(targets, archived: true) } label: { Label("Archive", systemImage: "archivebox") }
                    .help("Archive the selected chats in every account that has them")
                    .disabled(selected.isEmpty)
                Button {
                    model.queue(targets, starred: selected.contains { !$0.isStarred })
                } label: { Label("Pin", systemImage: "pin") }
                    .help("Pin or unpin the selected chats")
                    .disabled(selected.isEmpty)
                Button { renaming = selected } label: { Label("Rename", systemImage: "pencil") }
                    .help("Rename the selected chats")
                    .disabled(selected.isEmpty)
                Button { model.refreshInBackground() } label: { Label("Reload", systemImage: "arrow.clockwise") }
                    .help("Read the session files again")
                Button { showInspector.toggle() } label: { Label("Details", systemImage: "sidebar.right") }
                    .help("Show details of the selected chat")
            }
        }
        .inspector(isPresented: $showInspector) {
            SessionInspector(row: selected.count == 1 ? selected.first : nil)
                .inspectorColumnWidth(min: 260, ideal: 300)
        }
        .sheet(isPresented: Binding(get: { !renaming.isEmpty }, set: { if !$0 { renaming = [] } })) {
            RenameSheet(rows: renaming) { renaming = [] }
        }
    }

    func countText(_ chats: Int, projects: Int?) -> String {
        let c = "\(chats) chat" + (chats == 1 ? "" : "s")
        guard let projects else { return c }
        return c + " in \(projects) project" + (projects == 1 ? "" : "s")
    }

    func setAllFolded(_ fold: Bool, _ groups: [ProjectGroup]) {
        var c = collapsed
        if fold {
            c.formUnion(groups.map(\.id))
            selection = []
        } else {
            c.subtract(groups.map(\.id))
        }
        setCollapsed(c)
    }

    func table(_ rows: [SessionRow]) -> some View {
            Table(rows, selection: $selection, sortOrder: $sortOrder) {
                TableColumn("Title", value: \.title) { row in
                    HStack(spacing: 6) {
                        if row.hasPending { Circle().fill(Color.accentColor).frame(width: 6, height: 6).help("Changed, not applied yet") }
                        Text(row.title).italic(row.hasPending).lineLimit(1)
                        let problems = row.copies.flatMap(\.problems)
                        if !problems.isEmpty {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                .help(Array(Set(problems)).sorted().joined(separator: "\n"))
                        }
                    }
                }
                .width(min: 200, ideal: 320)
                TableColumn("Project", value: \.project) { row in
                    Text(row.project).foregroundStyle(.secondary).lineLimit(1).help(row.record.cwd)
                }
                .width(min: 90, ideal: 150)
                TableColumn("Signed-in account", value: \.hereSort) { row in
                    if row.inSignedIn {
                        HStack(spacing: 5) {
                            Circle().fill(Color.green).frame(width: 8, height: 8)
                            Text("Here").foregroundStyle(.secondary)
                        }
                        .help("The signed-in account has this chat, so Claude can open it")
                    } else if row.pullable {
                        Button("Add to This Account") { model.previewPull(row.copies) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("Copy this chat into the signed-in account so Claude can open it")
                    }
                }
                .width(min: 120, ideal: 140)
                TableColumn("Accounts", value: \.accountsText) { row in
                    Text(row.accountsText).foregroundStyle(.secondary).lineLimit(1)
                        .help(row.copyLabels.joined(separator: "\n"))
                }
                .width(min: 90, ideal: 160)
                TableColumn("Archived", value: \.archivedSort) { row in
                    if row.isArchived { Image(systemName: "archivebox").foregroundStyle(.secondary) }
                }
                .width(60)
                TableColumn("Pinned", value: \.pinnedSort) { row in
                    if row.isStarred { Image(systemName: "pin.fill").foregroundStyle(.orange) }
                }
                .width(50)
                TableColumn("Last activity", value: \.lastActivity) { row in
                    Text(row.lastActivity, format: .dateTime.year().month(.abbreviated).day().hour().minute())
                        .foregroundStyle(.secondary)
                }
                .width(min: 140, ideal: 160)
            }
            .contextMenu(forSelectionType: String.self) { ids in
                contextMenu(for: self.rows(ids))
            } primaryAction: { ids in
                openFirst(ids)
            }
    }

    func openFirst(_ ids: Set<String>) {
        if let id = ids.first, let row = rows.first(where: { $0.id == id }) { model.open(row.record) }
    }

    /// Chats grouped by project, the most recently active project first. Each project folds down to its name.
    func projectList(_ groups: [ProjectGroup], folded: Set<String>) -> some View {
        List(selection: $selection) {
            ForEach(groups) { g in
                let isFolded = folded.contains(g.id)
                Section {
                    if !isFolded {
                        ForEach(g.rows) { row in
                            ProjectChatRow(row: row) { model.previewPull(row.copies) }
                        }
                    }
                } header: {
                    ProjectHeader(group: g, folded: isFolded) { toggle(g) }
                        .contextMenu {
                            Button(isFolded ? "Expand" : "Collapse") { toggle(g) }
                            Button("Collapse All Projects") { setAllFolded(true, groups) }
                            Button("Expand All Projects") { setAllFolded(false, groups) }
                            if g.id != ProjectGroup.noFolder {
                                Divider()
                                Button("Show Folder in Finder") { model.reveal(URL(fileURLWithPath: g.id)) }
                            }
                        }
                }
            }
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: String.self) { ids in
            contextMenu(for: self.rows(ids))
        } primaryAction: { ids in
            openFirst(ids)
        }
        .overlay {
            if groups.isEmpty { Text("No chats match.").foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder
    func contextMenu(for rows: [SessionRow]) -> some View {
        let targets = Self.editTargets(rows)
        if let row = rows.first, rows.count == 1 {
            let r = row.record
            Button(row.inSignedIn ? "Open in Claude" : "Add to This Account and Open...") { model.open(r) }
            if let cmd = r.resumeCommand { Button("Copy Resume Command") { model.copy(cmd) } }
            Button("Copy Session ID") { model.copy(r.sessionId) }
            Button("Show File in Finder") { model.reveal(r.fileURL) }
            Divider()
        }
        if rows.contains(where: \.pullable) {
            Button("Add to This Account...") { model.previewPull(rows.flatMap(\.copies)) }
            Divider()
        }
        if !rows.isEmpty {
            Button("Restore from Archive") { model.queue(targets, archived: false) }
            Button("Archive") { model.queue(targets, archived: true) }
            Button("Pin") { model.queue(targets, starred: true) }
            Button("Unpin") { model.queue(targets, starred: false) }
            Button("Rename...") { renaming = rows }
            if rows.contains(where: \.hasPending) {
                Divider()
                Button("Undo Pending Change") { for r in rows.flatMap(\.copies) { model.pending[r.id] = nil } }
            }
        }
    }
}

struct ProjectHeader: View {
    let group: ProjectGroup
    let folded: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 7) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(folded ? 0 : 90))
                    .frame(width: 12)
                Image(systemName: "folder.fill").foregroundStyle(.secondary)
                Text(group.name).font(.headline).foregroundStyle(.primary).lineLimit(1)
                Text(group.path).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                if group.rows.contains(where: \.hasPending) {
                    Circle().fill(Color.accentColor).frame(width: 6, height: 6).help("Has changes not applied yet")
                }
                Spacer(minLength: 8)
                Text("\(group.rows.count) chat" + (group.rows.count == 1 ? "" : "s"))
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit().fixedSize()
                Text(group.lastActivity, format: .relative(presentation: .named))
                    .font(.callout).foregroundStyle(.secondary).fixedSize()
                    .help("Last activity " + group.lastActivity.formatted(date: .abbreviated, time: .shortened))
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(group.path)
    }
}

/// One chat in the By Project view: the same facts as a table row, on one line.
struct ProjectChatRow: View {
    let row: SessionRow
    let pull: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            // A fixed slot, so titles line up whether or not a chat is pinned or changed.
            HStack(spacing: 3) {
                if row.hasPending { Circle().fill(Color.accentColor).frame(width: 6, height: 6).help("Changed, not applied yet") }
                if row.isStarred { Image(systemName: "pin.fill").font(.caption).foregroundStyle(.orange).help("Pinned") }
            }
            .frame(width: 22, alignment: .trailing)
            Text(row.title).italic(row.hasPending).lineLimit(1)
            let problems = row.copies.flatMap(\.problems)
            if !problems.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    .help(Array(Set(problems)).sorted().joined(separator: "\n"))
            }
            if row.isArchived { Image(systemName: "archivebox").foregroundStyle(.secondary).help("Archived") }
            Spacer(minLength: 12)
            Text(row.accountsText).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: 220, alignment: .trailing)
                .help(row.copyLabels.joined(separator: "\n"))
            Group {
                if row.inSignedIn {
                    HStack(spacing: 5) {
                        Circle().fill(Color.green).frame(width: 8, height: 8)
                        Text("Here").foregroundStyle(.secondary)
                    }
                    .help("The signed-in account has this chat, so Claude can open it")
                } else if row.pullable {
                    Button("Add to This Account", action: pull)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Copy this chat into the signed-in account so Claude can open it")
                }
            }
            .frame(width: 140, alignment: .leading)
            Text(row.lastActivity, format: .dateTime.month(.abbreviated).day().hour().minute())
                .foregroundStyle(.secondary).monospacedDigit()
                .frame(width: 120, alignment: .trailing)
        }
        .padding(.leading, 4)
    }
}

struct PendingBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack {
            Image(systemName: "square.and.pencil")
            let n = Set(model.pending.values.map(\.sessionId)).count
            Text("\(n) chat\(n == 1 ? "" : "s") changed, not written yet.")
            Spacer()
            Button("Discard") { model.discardPending() }
            Button("Review and Apply...") { model.previewPending() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(10)
        .background(.bar)
    }
}

struct SessionInspector: View {
    @Environment(AppModel.self) private var model
    let row: SessionRow?

    var body: some View {
        if let row, case let r = row.record {
            Form {
                Section {
                    Text(r.title).font(.headline).textSelection(.enabled)
                    HStack {
                        Button(row.inSignedIn ? "Open in Claude" : "Add and Open") { model.open(r) }
                        if let cmd = r.resumeCommand { Button("Copy Resume") { model.copy(cmd) } }
                    }
                }
                Section(row.copies.count == 1 ? "Account" : "In \(row.accountCount) accounts") {
                    ForEach(row.copies, id: \.id) { c in
                        HStack {
                            Text(model.label(c.folder))
                            Spacer()
                            if c.isArchived { Image(systemName: "archivebox").foregroundStyle(.secondary).help("Archived in this account") }
                            if c.isStarred { Image(systemName: "pin.fill").foregroundStyle(.orange).help("Pinned in this account") }
                        }
                    }
                }
                Section("Shown copy") {
                    LabeledContent("Account folder", value: model.label(r.folder))
                    LabeledContent("Project", value: r.cwd)
                    LabeledContent("File") { Button(r.fileURL.lastPathComponent) { model.reveal(r.fileURL) }.buttonStyle(.link) }
                    LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: Int64(r.fileSize), countStyle: .file))
                }
                Section("State") {
                    LabeledContent("Archived", value: r.isArchived ? "yes" : "no")
                    LabeledContent("In archived list", value: r.inArchivedIndex ? "yes" : "no")
                    LabeledContent("Pinned", value: r.isStarred ? "yes" : "no")
                    LabeledContent("Title source", value: r.titleSource ?? "-")
                    if let m = r.model { LabeledContent("Model", value: m) }
                }
                Section("IDs") {
                    LabeledContent("Session", value: r.sessionId).textSelection(.enabled)
                    LabeledContent("CLI session", value: r.cliSessionId ?? "missing").textSelection(.enabled)
                    if !r.priorCliSessionIds.isEmpty {
                        LabeledContent("Earlier CLI ids", value: r.priorCliSessionIds.joined(separator: ", ")).textSelection(.enabled)
                    }
                }
                Section("Dates") {
                    if let c = r.createdAt { LabeledContent("Created", value: c.formatted()) }
                    if let a = r.lastActivityAt { LabeledContent("Last activity", value: a.formatted()) }
                    LabeledContent("File modified", value: r.fileMTime.formatted())
                }
                if !r.problems.isEmpty {
                    Section("Schema guard") {
                        ForEach(r.problems, id: \.self) { Text($0).foregroundStyle(.orange) }
                    }
                }
            }
            .formStyle(.grouped)
        } else {
            Text("Select one chat to see its details.").foregroundStyle(.secondary).padding()
        }
    }
}

struct RenameSheet: View {
    @Environment(AppModel.self) private var model
    let rows: [SessionRow]
    let done: () -> Void
    var records: [SessionRecord] { rows.map(\.record) }
    @State private var single = ""
    @State private var find = ""
    @State private var replace = ""
    @State private var prefix = ""

    func currentTitle(_ r: SessionRecord) -> String { model.pending[r.id]?.title ?? r.title }

    func newTitle(_ r: SessionRecord) -> String {
        if records.count == 1 { return single }
        var t = currentTitle(r)
        if !find.isEmpty { t = t.replacingOccurrences(of: find, with: replace) }
        if !prefix.isEmpty, !t.hasPrefix(prefix) { t = prefix + t }
        return t
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(records.count == 1 ? "Rename chat" : "Rename \(records.count) chats").font(.headline)
            if records.count == 1 {
                TextField("Title", text: $single).textFieldStyle(.roundedBorder).frame(minWidth: 420)
            } else {
                Grid(alignment: .leading) {
                    GridRow { Text("Find"); TextField("text to replace", text: $find).textFieldStyle(.roundedBorder) }
                    GridRow { Text("Replace with"); TextField("", text: $replace).textFieldStyle(.roundedBorder) }
                    GridRow { Text("Add prefix"); TextField("optional", text: $prefix).textFieldStyle(.roundedBorder) }
                }
                List(records) { r in
                    VStack(alignment: .leading) {
                        Text(newTitle(r))
                        if newTitle(r) != currentTitle(r) { Text("was: " + currentTitle(r)).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                .frame(minWidth: 480, minHeight: 220)
            }
            Text("Titles are written when you apply pending changes. Renamed chats get titleSource \"user\" so Claude keeps the name.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", action: done).keyboardShortcut(.cancelAction)
                Button("Rename") {
                    // Every account's copy of a chat gets the title worked out from the shown copy.
                    var titles: [String: String] = [:]
                    for r in records {
                        let t = newTitle(r).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty { titles[r.sessionId] = t }
                    }
                    model.queue(SessionsView.editTargets(rows), title: { titles[$0.sessionId] })
                    done()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .onAppear { if let r = records.first { single = currentTitle(r) } }
    }
}
