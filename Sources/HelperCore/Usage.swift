import Foundation

/// Plan usage as Claude itself records it in `plan-usage-history.json`: the percent used of the five-hour and
/// the weekly limit, per organization, sampled when Claude starts (and every 30 minutes for a day after its usage
/// view was opened). The helper only reads this file. A sample names an organization, not an account, so the
/// helper works out the account from the sign-in lines in Claude's log: the account that was signed in when the
/// sample was taken.
public struct UsageSample: Sendable, Hashable {
    public let org: String
    public let date: Date
    /// nil when the sample has no five-hour window (nothing used in the last five hours).
    public let fiveHour: Int?
    public let sevenDay: Int?

    public init(org: String, date: Date, fiveHour: Int?, sevenDay: Int?) {
        self.org = org
        self.date = date
        self.fiveHour = fiveHour
        self.sevenDay = sevenDay
    }
}

/// A percent of one limit, as far as it is known now. `atLeast` when the account was used after the figure was
/// read, so the real figure may be higher.
public struct UsageFigure: Sendable, Hashable {
    public let percent: Int
    public let atLeast: Bool
    public let limitReached: Bool

    public init(_ percent: Int, atLeast: Bool = false, limitReached: Bool = false) {
        self.percent = percent
        self.atLeast = atLeast
        self.limitReached = limitReached
    }

    /// "42%", "42%+" or "100%".
    public var text: String { "\(percent)%" + (atLeast && !limitReached ? "+" : "") }
}

/// What is known about one account's use of its limits: Claude's latest usage sample, the limits it hit, and
/// when the account was last signed in.
public struct AccountUsage: Sendable, Hashable {
    public let accountId: String
    /// The organization of the latest sample; nil when only limit hits are known.
    public let org: String?
    public let sampledAt: Date?
    /// Percent of the five-hour limit used when sampled (0 when no window was open).
    public let fiveHour: Int
    public let sevenDay: Int?
    /// Latest time the five-hour window that was open at `sampledAt` can end, when the samples show when it began.
    public let fiveHourResetsBy: Date?
    /// A time the weekly limit reset at: exact from a hit weekly limit, otherwise learned from a drop in the weekly
    /// figure. Weekly limits reset at the same time every week, so later resets are this plus whole weeks.
    public let weekAnchor: Date?
    /// Reset time of the latest five-hour and weekly limit the account hit.
    public let fiveHourHitResets: Date?
    public let weekHitResets: Date?
    /// When the account was last signed in: now while it is, nil when the records do not say.
    public let lastUsed: Date?

    public init(accountId: String, org: String?, sampledAt: Date?, fiveHour: Int, sevenDay: Int?,
                fiveHourResetsBy: Date?, weekAnchor: Date?, fiveHourHitResets: Date? = nil, weekHitResets: Date? = nil,
                lastUsed: Date? = nil) {
        self.accountId = accountId
        self.org = org
        self.sampledAt = sampledAt
        self.fiveHour = fiveHour
        self.sevenDay = sevenDay
        self.fiveHourResetsBy = fiveHourResetsBy
        self.weekAnchor = weekAnchor
        self.fiveHourHitResets = fiveHourHitResets
        self.weekHitResets = weekHitResets
        self.lastUsed = lastUsed
    }

    static let week: TimeInterval = 7 * 86400
    static let fiveHours: TimeInterval = 5 * 3600
    /// Signed in this long after a reading still counts as not used since.
    static let grace: TimeInterval = 5 * 60

    /// When the five-hour window seen in the sample ends at the latest.
    public var fiveHourWindowEnd: Date? {
        guard let sampledAt, fiveHour > 0 else { return nil }
        let cap = sampledAt.addingTimeInterval(Self.fiveHours)
        return fiveHourResetsBy.map { min($0, cap) } ?? cap
    }

    func usedAfter(_ date: Date) -> Bool { lastUsed.map { $0 > date.addingTimeInterval(Self.grace) } ?? false }

    /// First weekly reset after `date`.
    public func weekReset(after date: Date) -> Date? {
        guard let a = weekAnchor else { return nil }
        let k = (date.timeIntervalSince(a) / Self.week).rounded(.down) + 1
        return a.addingTimeInterval(k * Self.week)
    }

    /// Five-hour use now: 100 until a hit limit resets; the sampled figure while its window is open; 0 when nothing
    /// was used for five hours. nil when it is not known (used since the sample, after its window closed).
    public func fiveHour(_ now: Date = Date()) -> UsageFigure? {
        if let r = fiveHourHitResets, r > now { return UsageFigure(100, limitReached: true) }
        if let lastUsed, now.timeIntervalSince(lastUsed) >= Self.fiveHours { return UsageFigure(0) }
        guard let sampledAt else { return nil }
        if let end = fiveHourWindowEnd, end > now { return UsageFigure(fiveHour, atLeast: usedAfter(sampledAt)) }
        // No window open at the sample, or it closed since: 0 only if the account was not used after that.
        let basis = max(sampledAt, fiveHourWindowEnd ?? sampledAt, fiveHourHitResets ?? .distantPast)
        return usedAfter(basis) ? nil : UsageFigure(0)
    }

    /// Weekly use now: 100 until a hit weekly limit resets; the sampled figure until the next weekly reset (higher
    /// if the account was used since); 0 after a reset when the account was not used since. nil when not known.
    public func sevenDay(_ now: Date = Date()) -> UsageFigure? {
        if let r = weekHitResets, r > now { return UsageFigure(100, limitReached: true) }
        guard let sampledAt, let s = sevenDay else {
            // A hit that reset, and no use since: a fresh week.
            if let r = weekHitResets, !usedAfter(r) { return UsageFigure(0) }
            return nil
        }
        let reset = weekReset(after: sampledAt) ?? sampledAt.addingTimeInterval(Self.week)
        if reset <= now { return usedAfter(reset) ? nil : UsageFigure(0) }
        return UsageFigure(s, atLeast: usedAfter(sampledAt))
    }

    /// When the five-hour limit resets: a hit limit's exact time, or the latest end of the sampled window.
    public func fiveHourReset(_ now: Date = Date()) -> Date? {
        if let r = fiveHourHitResets, r > now { return r }
        guard let end = fiveHourWindowEnd, end > now else { return nil }
        return end
    }

    /// The next weekly reset after now: a hit limit's exact time, or the estimate from the anchor.
    public func weekReset(_ now: Date = Date()) -> Date? {
        if let r = weekHitResets, r > now { return r }
        return weekReset(after: now)
    }

    /// True while a hit limit has not reset.
    public func limitReached(_ now: Date = Date()) -> Bool {
        (fiveHourHitResets.map { $0 > now } ?? false) || (weekHitResets.map { $0 > now } ?? false)
    }
}

/// A limit Claude refused a reply for. Claude Code writes the limit and its exact reset time into the
/// transcript (`quotaLimits`, or `rate_limit_info` in an API error). It belongs to the account signed in then.
public struct LimitHit: Codable, Hashable, Sendable {
    public static let fiveHour = "five_hour", sevenDay = "seven_day"
    public let kind: String
    public let at: Date
    public let resetsAt: Date

    public init(kind: String, at: Date, resetsAt: Date) {
        self.kind = kind
        self.at = at
        self.resetsAt = resetsAt
    }
}

public enum LimitHits {
    struct State: Codable {
        var offsets: [String: UInt64] = [:]
        var hits: [LimitHit] = []
    }

    static func url(_ paths: HelperPaths) -> URL { paths.dataDir.appendingPathComponent("limit-hits.json") }
    static let lock = NSLock()
    static let marker = ByteMarker("\"status\":\"rejected\"")
    static let horizon: TimeInterval = 8 * 86400

    /// Limits hit in the last 8 days, from transcripts changed in that time. Only what was added to a transcript
    /// since the last call is read; where each one was read up to is kept in ClaudeHelper/limit-hits.json.
    public static func scan(paths: HelperPaths, now: Date = Date()) -> [LimitHit] {
        lock.lock()
        defer { lock.unlock() }
        var st = (try? Data(contentsOf: url(paths))).flatMap { try? LoginProfiles.jsonDecoder.decode(State.self, from: $0) } ?? State()
        let since = now.addingTimeInterval(-horizon)
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        var seen = Set<String>()
        var changed = false
        let en = FileManager.default.enumerator(at: paths.projectsRoot, includingPropertiesForKeys: keys)
        while let url = en?.nextObject() as? URL {
            guard url.pathExtension == "jsonl", let v = try? url.resourceValues(forKeys: Set(keys)),
                  let m = v.contentModificationDate, m >= since, let size = v.fileSize.map(UInt64.init) else { continue }
            let path = url.path
            seen.insert(path)
            var offset = st.offsets[path] ?? 0
            if size < offset { offset = 0 }   // replaced or cut short: read it again
            guard size > offset else { continue }
            let (hits, end) = read(url, from: offset)
            for h in hits where !st.hits.contains(where: { $0.kind == h.kind && $0.resetsAt == h.resetsAt && abs($0.at.timeIntervalSince(h.at)) < 600 }) {
                st.hits.append(h)
            }
            st.offsets[path] = end
            changed = true
        }
        let before = st.offsets.count
        st.offsets = st.offsets.filter { seen.contains($0.key) }
        st.hits = st.hits.filter { $0.resetsAt > since }.sorted { $0.at < $1.at }
        if changed || st.offsets.count != before {
            try? paths.ensureDataDirs()
            if let data = try? LoginProfiles.jsonEncoder.encode(st) { try? LoginProfiles.writePrivate(data, to: url(paths)) }
        }
        return st.hits
    }

    /// Hits in a transcript after `offset`, and the offset after its last complete line.
    static func read(_ url: URL, from offset: UInt64) -> ([LimitHit], UInt64) {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return ([], offset) }
        defer { try? fh.close() }
        try? fh.seek(toOffset: offset)
        var hits: [LimitHit] = []
        var carry = Data()
        var read: UInt64 = 0
        var skippingLongLine = false
        while let chunk = try? fh.read(upToCount: 8 << 20), !chunk.isEmpty {
            read += UInt64(chunk.count)
            var buf = carry
            buf.append(chunk)
            guard let lastNL = buf.lastIndex(of: UInt8(ascii: "\n")) else {
                // One line longer than the chunks so far. Quota lines are short, so a long one is skipped.
                if buf.count > 64 << 20 { skippingLongLine = true; carry = Data() } else { carry = buf }
                continue
            }
            let lines = buf[buf.startIndex...lastNL]
            if skippingLongLine, let firstNL = lines.firstIndex(of: UInt8(ascii: "\n")) {
                hits += scanLines(lines[(firstNL + 1)...])
                skippingLongLine = false
            } else {
                hits += scanLines(lines)
            }
            carry = Data(buf[(lastNL + 1)...])
        }
        // A last line without its newline is still being written; it is read again next time.
        return (hits, offset + read - UInt64(carry.count))
    }

    static func scanLines(_ data: Data) -> [LimitHit] {
        var out: [LimitHit] = []
        data.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            guard let base = p.baseAddress else { return }
            var from = 0
            var lastLineStart = -1
            while from < p.count, let at = marker.find(in: base, count: p.count, from: from) {
                var start = at
                while start > 0, p[start - 1] != UInt8(ascii: "\n") { start -= 1 }
                var end = at
                while end < p.count, p[end] != UInt8(ascii: "\n") { end += 1 }
                from = end
                guard start != lastLineStart else { continue }
                lastLineStart = start
                if let h = hit(Data(bytes: base + start, count: end - start)) { out.append(h) }
            }
        }
        return out
    }

    nonisolated(unsafe) static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// The hit a transcript line records, if it is one.
    static func hit(_ line: Data) -> LimitHit? {
        guard let d = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
        let info = (d["quotaLimits"] as? [String: Any]) ?? ((d["apiErrorParams"] as? [String: Any])?["rate_limit_info"] as? [String: Any])
        guard let q = info, q["status"] as? String == "rejected", let kind = q["rateLimitType"] as? String,
              kind == LimitHit.fiveHour || kind == LimitHit.sevenDay,
              let r = (q["resetsAt"] as? NSNumber)?.doubleValue, r > 0,
              let ts = d["timestamp"] as? String else { return nil }
        let at = iso.date(from: ts) ?? ISO8601DateFormatter().date(from: ts)
        guard let at else { return nil }
        return LimitHit(kind: kind, at: at, resetsAt: Date(timeIntervalSince1970: r > 1e11 ? r / 1000 : r))
    }
}

public enum PlanUsage {
    public static func historyURL(_ paths: HelperPaths) -> URL { paths.claudeDir.appendingPathComponent("plan-usage-history.json") }

    /// Samples in Claude's usage history, oldest first. Empty when the file is missing or in an unknown format.
    public static func readSamples(paths: HelperPaths) -> [UsageSample] {
        guard let data = try? Data(contentsOf: historyURL(paths)) else { return [] }
        return parseSamples(data)
    }

    static func int(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return max(0, min(100, Int(n.doubleValue.rounded())))
    }

    /// `{"version":2,"samples":[{"org":"<uuid>","t":<ms>,"u":{"fh":<pct>,"sd":<pct>}}]}`
    public static func parseSamples(_ data: Data) -> [UsageSample] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["samples"] as? [[String: Any]] else { return [] }
        var out: [UsageSample] = []
        for s in list {
            guard let org = s["org"] as? String, let t = (s["t"] as? NSNumber)?.doubleValue,
                  let u = s["u"] as? [String: Any] else { continue }
            // Milliseconds since 1970; accept seconds too.
            let date = Date(timeIntervalSince1970: t > 1e11 ? t / 1000 : t)
            out.append(UsageSample(org: org, date: date, fiveHour: int(u["fh"]), sevenDay: int(u["sd"])))
        }
        return out.sorted { $0.date < $1.date }
    }

    /// Who was signed in at each moment, from Claude's sign-in and sign-out lines.
    struct Timeline {
        let events: [LoginEvent]

        /// The account signed in at `date`, or nil when Claude was signed out or the log does not go back that far.
        func account(at date: Date) -> String? {
            // The log has whole seconds; a sample taken in the same second as a sign-in belongs to it.
            let limit = date.addingTimeInterval(1)
            guard let e = events.last(where: { $0.date <= limit }) else { return nil }
            if case .signedIn(let a, _) = e.kind { return a }
            return nil
        }

        /// The account's latest sign-in, Claude reopening on a switched login included.
        func lastSignIn(of account: String) -> Date? {
            events.last { if case .signedIn(let a, _) = $0.kind { return a == account } else { return false } }?.date
        }

        /// When the account was last signed in: `now` while it still is, else when its latest session ended.
        func lastUsed(of account: String, now: Date) -> Date? {
            guard let i = events.lastIndex(where: { if case .signedIn(let a, _) = $0.kind { return a == account } else { return false } })
            else { return nil }
            return events.index(after: i) < events.endIndex ? events[events.index(after: i)].date : now
        }
    }

    /// Each sample with the account it belongs to. A sample the timeline cannot place (older than the log, or
    /// right after a switch Claude did not log) is matched by its organization, when the placed samples show
    /// that organization belongs to one account.
    public static func attribute(_ samples: [UsageSample], events: [LoginEvent]) -> [(sample: UsageSample, account: String)] {
        let timeline = Timeline(events: events)
        var direct: [(UsageSample, String?)] = samples.map { ($0, timeline.account(at: $0.date)) }
        var owners: [String: [String: Int]] = [:]
        for (s, a) in direct { if let a { owners[s.org, default: [:]][a, default: 0] += 1 } }
        func owner(_ org: String) -> String? {
            guard let counts = owners[org], let top = counts.max(by: { $0.value < $1.value }) else { return nil }
            let total = counts.values.reduce(0, +)
            return Double(top.value) >= 0.75 * Double(total) ? top.key : nil
        }
        for i in direct.indices where direct[i].1 == nil {
            direct[i].1 = owner(direct[i].0.org)
        }
        return direct.compactMap { s, a in a.map { (s, $0) } }
    }

    /// Everything known about who was signed in when: Claude's log, the helper's own record of the signed-in
    /// account, and the helper's login backups (each one marks a moment the login files were swapped).
    public static func timelineEvents(paths: HelperPaths) -> [LoginEvent] {
        let boundaries = LoginProfiles.loginSwapDates(paths: paths).map { LoginEvent(date: $0, kind: .signedOut(from: nil)) }
        // Sorted so that at the same moment a swap comes before the sign-in it led to.
        return (ClaudeLog.allLoginEvents(paths: paths) + AccountHistory.events(paths: paths) + boundaries).sorted { a, b in
            a.date != b.date ? a.date < b.date : (a.isSignOut && !b.isSignOut)
        }
    }

    /// What is known per account id: its latest sample, the limits it hit, and when it was last signed in.
    public static func accountUsage(samples: [UsageSample], events: [LoginEvent], hits: [LimitHit] = [],
                                    now: Date = Date()) -> [String: AccountUsage] {
        let timeline = Timeline(events: events)
        let attributed = attribute(samples, events: events)
        let byAccount = Dictionary(grouping: attributed, by: \.account).mapValues { $0.map(\.sample).sorted { $0.date < $1.date } }
        var hitsByAccount: [String: [LimitHit]] = [:]
        for h in hits {
            // A hit in the same second as a sign-in belongs to the account signed in before.
            if let a = timeline.account(at: h.at.addingTimeInterval(-1)) { hitsByAccount[a, default: []].append(h) }
        }
        var out: [String: AccountUsage] = [:]
        for account in Set(byAccount.keys).union(hitsByAccount.keys) {
            let list = byAccount[account] ?? []
            let mine = hitsByAccount[account] ?? []
            let five = mine.filter { $0.kind == LimitHit.fiveHour }.max { $0.at < $1.at }
            let week = mine.filter { $0.kind == LimitHit.sevenDay }.max { $0.at < $1.at }
            let last = list.last
            // Only the latest organization's samples describe the same limits.
            let same = last.map { l in list.filter { $0.org == l.org } } ?? []
            out[account] = AccountUsage(accountId: account, org: last?.org, sampledAt: last?.date,
                                        fiveHour: last?.fiveHour ?? 0, sevenDay: last?.sevenDay,
                                        fiveHourResetsBy: fiveHourEnd(same), weekAnchor: week?.resetsAt ?? weekAnchor(same),
                                        fiveHourHitResets: five?.resetsAt, weekHitResets: week?.resetsAt,
                                        lastUsed: timeline.lastUsed(of: account, now: now))
        }
        return out
    }

    public static func accountUsage(paths: HelperPaths) -> [String: AccountUsage] {
        accountUsage(samples: readSamples(paths: paths), events: timelineEvents(paths: paths), hits: LimitHits.scan(paths: paths))
    }

    /// Latest end of the five-hour window open at the last sample: five hours after the earliest sample that is
    /// surely in the same window (samples close together, the figure never dropping, under five hours apart).
    static func fiveHourEnd(_ list: [UsageSample]) -> Date? {
        guard let last = list.last, let lastValue = last.fiveHour, lastValue > 0 else { return nil }
        var earliest = last
        var i = list.count - 1
        while i > 0 {
            let cur = list[i], prev = list[i - 1]
            guard let pv = prev.fiveHour, pv > 0, pv <= (cur.fiveHour ?? 0),
                  cur.date.timeIntervalSince(prev.date) <= 45 * 60,
                  last.date.timeIntervalSince(prev.date) < AccountUsage.fiveHours else { break }
            earliest = prev
            i -= 1
        }
        return earliest.date.addingTimeInterval(AccountUsage.fiveHours)
    }

    /// The latest weekly reset seen in the samples: the weekly figure dropping between two samples at most six
    /// hours apart. The later sample's time is used, so the real reset is at or before it.
    static func weekAnchor(_ list: [UsageSample]) -> Date? {
        guard list.count >= 2 else { return nil }
        for i in stride(from: list.count - 1, to: 0, by: -1) {
            let cur = list[i], prev = list[i - 1]
            guard let c = cur.sevenDay, let p = prev.sevenDay else { continue }
            if p - c >= 3, cur.date.timeIntervalSince(prev.date) <= 6 * 3600 { return cur.date }
        }
        return nil
    }

    /// True when `usage` was sampled after the account's latest sign-in, so it describes this session and not
    /// an earlier one. Auto-switch only acts on such samples.
    public static func isCurrent(_ usage: AccountUsage, events: [LoginEvent], now: Date = Date()) -> Bool {
        if usage.limitReached(now) { return true }
        guard let sampledAt = usage.sampledAt else { return false }
        guard let signIn = Timeline(events: events).lastSignIn(of: usage.accountId) else { return true }
        return sampledAt >= signIn
    }
}

/// The helper's own record of which account Claude was signed in to, in ClaudeHelper/account-history.json.
/// Claude does not always log a sign-in when it opens on a switched login, so the helper notes the account
/// itself: when it switches, and whenever it sees the signed-in account change. Only account ids and times.
public enum AccountHistory {
    struct Entry: Codable {
        var t: Date
        var account: String?
    }

    static func url(_ paths: HelperPaths) -> URL { paths.dataDir.appendingPathComponent("account-history.json") }
    static let lock = NSLock()

    static func load(_ paths: HelperPaths) -> [Entry] {
        guard let data = try? Data(contentsOf: url(paths)) else { return [] }
        return (try? LoginProfiles.jsonDecoder.decode([Entry].self, from: data)) ?? []
    }

    /// Note that `account` (nil: signed out) is signed in from `date` on. Nothing is written when it is already
    /// the last entry. Keeps the last 1000 entries.
    public static func record(_ account: String?, at date: Date = Date(), paths: HelperPaths) {
        lock.lock()
        defer { lock.unlock() }
        var list = load(paths)
        if let last = list.last, last.account == account { return }
        list.append(Entry(t: date, account: account))
        if list.count > 1000 { list.removeFirst(list.count - 1000) }
        try? paths.ensureDataDirs()
        if let data = try? LoginProfiles.jsonEncoder.encode(list) { try? LoginProfiles.writePrivate(data, to: url(paths)) }
    }

    /// Record the account Claude is signed in to now.
    public static func noteCurrent(paths: HelperPaths) {
        record(LoginProfiles.isSignedIn(paths: paths) ? paths.activeAccountId() : nil, paths: paths)
    }

    public static func events(paths: HelperPaths) -> [LoginEvent] {
        load(paths).map { e in
            LoginEvent(date: e.t, kind: e.account.map { .signedIn(account: $0, wasSignedOut: false) } ?? .signedOut(from: nil))
        }
    }
}

/// Picks the account to move to when the signed-in one runs low.
public enum AutoSwitch {
    public struct Candidate: Sendable {
        public let accountId: String
        public let usage: AccountUsage?
        public init(accountId: String, usage: AccountUsage?) {
            self.accountId = accountId
            self.usage = usage
        }
    }

    /// Why the signed-in account should be left, or nil when it is under the threshold.
    public static func reason(_ usage: AccountUsage, threshold: Int, now: Date = Date()) -> String? {
        let week = usage.sevenDay(now), five = usage.fiveHour(now)
        if week?.limitReached == true { return "it hit its weekly limit" }
        if five?.limitReached == true { return "it hit its 5-hour limit" }
        if let w = week, w.percent >= threshold { return "its weekly limit is at \(w.text)" }
        if let f = five, f.percent >= threshold { return "its 5-hour limit is at \(f.text)" }
        return nil
    }

    /// The least used account under the threshold: lowest weekly use first, then lowest 5-hour use. A figure that
    /// is not known counts as halfway, and accounts without any usage data come last.
    public static func pick(_ candidates: [Candidate], threshold: Int, now: Date = Date()) -> Candidate? {
        func score(_ f: UsageFigure?) -> Int { f?.percent ?? 50 }
        let eligible = candidates.filter { c in
            guard let u = c.usage else { return true }
            return (u.sevenDay(now)?.percent ?? 0) < threshold && (u.fiveHour(now)?.percent ?? 0) < threshold
        }
        return eligible.min { a, b in
            switch (a.usage, b.usage) {
            case (nil, nil): return a.accountId < b.accountId
            case (nil, _): return false
            case (_, nil): return true
            case (let ua?, let ub?):
                let wa = score(ua.sevenDay(now)), wb = score(ub.sevenDay(now))
                if wa != wb { return wa < wb }
                let fa = score(ua.fiveHour(now)), fb = score(ub.fiveHour(now))
                if fa != fb { return fa < fb }
                return a.accountId < b.accountId
            }
        }
    }
}

/// Chats that are in the middle of a turn, judged by the end of their transcripts.
public enum ChatActivity {
    /// Of the given cli session ids, the ones whose transcript changed in the last `window` seconds and ends
    /// mid-turn: a prompt or tool result Claude has not answered yet, or a tool call still running. A turn left
    /// mid-way for longer than `window` (a crash, a permission prompt nobody answered) does not count.
    public static func busyTranscripts(paths: HelperPaths, among ids: Set<String>, window: TimeInterval = 1800,
                                       now: Date = Date()) -> Set<String> {
        stats(paths: paths, among: ids, workingWindow: window, now: now).working
    }

    /// What the given chats (cli session ids) are doing, from their transcripts.
    public struct Stats: Sendable, Equatable {
        /// Mid-turn now: Claude is answering or running a tool.
        public var working: Set<String> = []
        /// Written to in the last hour.
        public var lastHour: Set<String> = []
        /// Written to since midnight.
        public var today: Set<String> = []
        public init() {}
    }

    public static func stats(paths: HelperPaths, among ids: Set<String>, workingWindow: TimeInterval = 1800,
                             now: Date = Date()) -> Stats {
        var out = Stats()
        guard !ids.isEmpty else { return out }
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        let midnight = Calendar.current.startOfDay(for: now)
        let dirs = (try? fm.contentsOfDirectory(at: paths.projectsRoot, includingPropertiesForKeys: nil)) ?? []
        for dir in dirs {
            // A folder's date changes when a file is added, not when one grows, so every folder is listed.
            let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys))) ?? []
            for f in files where f.pathExtension == "jsonl" {
                let id = f.deletingPathExtension().lastPathComponent
                guard ids.contains(id), let m = try? f.resourceValues(forKeys: keys).contentModificationDate, m >= midnight || now.timeIntervalSince(m) < 3600
                else { continue }
                if m >= midnight { out.today.insert(id) }
                if now.timeIntervalSince(m) < 3600 { out.lastHour.insert(id) }
                if now.timeIntervalSince(m) < workingWindow, endsMidTurn(f) { out.working.insert(id) }
            }
        }
        return out
    }

    /// Reads the last 512 KB of a transcript and looks at its last prompt or reply.
    public static func endsMidTurn(_ url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        try? fh.seek(toOffset: size > 512 * 1024 ? size - 512 * 1024 : 0)
        guard let data = try? fh.readToEnd() else { return false }
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let d = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let type = d["type"] as? String else { continue }
            let msg = d["message"] as? [String: Any]
            let blocks = msg?["content"] as? [[String: Any]] ?? []
            switch type {
            case "assistant":
                // An API error or a hit limit ends the turn.
                if d["error"] != nil || (d["isApiErrorMessage"] as? Bool) == true { return false }
                switch msg?["stop_reason"] as? String {
                case "tool_use": return true
                case nil: return true   // still streaming
                default: return false   // end_turn, stop_sequence, max_tokens, refusal
                }
            case "user":
                if (d["isMeta"] as? Bool) == true { continue }
                let text = (msg?["content"] as? String) ?? blocks.compactMap { $0["text"] as? String }.joined()
                return !text.contains("[Request interrupted by user")
            default:
                continue
            }
        }
        return false
    }
}
