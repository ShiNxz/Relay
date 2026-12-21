import Foundation

/// Which email each Claude account id belongs to. Claude keeps no plain list of them, so this is pieced together
/// from files already on disk, most certain first:
/// - ~/.claude.json, the login of Claude Code in the terminal (`oauthAccount`: account id and email),
/// - the start of recent transcripts: the account a chat ran under (a `credential_org` or `session-owner` line)
///   and the "# userEmail" line Claude adds to a chat's first prompt,
/// - what the search index learned, and what earlier runs found (ClaudeHelper/account-emails.json), so an
///   account keeps its email after its chats are gone.
/// Only ids and emails are read, and nothing leaves this Mac.
public enum AccountEmails {
    static func storeURL(_ paths: HelperPaths) -> URL { paths.dataDir.appendingPathComponent("account-emails.json") }
    static let lock = NSLock()

    /// What is known without reading transcripts: earlier findings over the search index's.
    public static func known(paths: HelperPaths) -> [String: String] {
        TranscriptIndex.accountEmails(paths: paths).merging(stored(paths)) { _, new in new }
    }

    static func stored(_ paths: HelperPaths) -> [String: String] {
        guard let data = try? Data(contentsOf: storeURL(paths)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return obj.filter { isEmail($0.value) }
    }

    /// Look again: the terminal login and the start of up to `limit` recent transcripts. Stores and returns what
    /// is known then. Takes a couple of seconds the first time; transcripts already settled are not read again.
    public static func learn(paths: HelperPaths, limit: Int = 5000) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        var out = known(paths: paths)
        for (account, email) in fromTranscripts(paths: paths, limit: limit) { out[account] = email }
        if let (account, email) = fromCLILogin(paths.cliConfig) { out[account] = email }
        if out != stored(paths) {
            try? paths.ensureDataDirs()
            if let data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) {
                try? LoginProfiles.writePrivate(data, to: storeURL(paths))
            }
        }
        return out
    }

    /// The account Claude Code in the terminal is logged in to.
    static func fromCLILogin(_ url: URL) -> (String, String)? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oa = obj["oauthAccount"] as? [String: Any],
              let account = oa["accountUuid"] as? String, isUUID(account),
              let email = oa["emailAddress"] as? String, isEmail(email) else { return nil }
        return (account, email)
    }

    // MARK: Transcripts

    /// The first account and the first email in a transcript's first 2 MB, once known for good.
    struct Head {
        let account: String?
        let email: String?
    }

    /// Transcripts read before, by path. A head is settled once both were found or the file passed 2 MB, since
    /// transcripts only grow at the end.
    nonisolated(unsafe) static var heads: [String: (size: Int, head: Head)] = [:]
    static let headBytes = 2 << 20

    /// Account -> email by votes: each transcript whose start names one account and one email is a vote. An
    /// email that wins for two accounts stays with the one it has more votes for.
    static func fromTranscripts(paths: HelperPaths, limit: Int) -> [String: String] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        var files: [(url: URL, mtime: Date, size: Int)] = []
        for dir in (try? fm.contentsOfDirectory(at: paths.projectsRoot, includingPropertiesForKeys: nil)) ?? [] {
            for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? [] where f.pathExtension == "jsonl" {
                guard let v = try? f.resourceValues(forKeys: Set(keys)) else { continue }
                files.append((f, v.contentModificationDate ?? .distantPast, v.fileSize ?? 0))
            }
        }
        files.sort { $0.mtime > $1.mtime }
        var votes: [String: [String: Int]] = [:]
        for f in files.prefix(limit) {
            let head: Head
            if let cached = heads[f.url.path], cached.size == f.size || (cached.head.account != nil && cached.head.email != nil) || cached.size >= headBytes {
                head = cached.head
            } else {
                head = readHead(f.url)
                heads[f.url.path] = (f.size, head)
            }
            if let a = head.account, let e = head.email { votes[a, default: [:]][e, default: 0] += 1 }
        }
        return decide(votes)
    }

    static func decide(_ votes: [String: [String: Int]]) -> [String: String] {
        var best: [String: (email: String, n: Int)] = [:]
        for (account, emails) in votes {
            if let top = emails.max(by: { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }) { best[account] = (top.key, top.value) }
        }
        var out: [String: String] = [:]
        for (account, b) in best {
            let rival = best.contains { $0.key != account && $0.value.email == b.email && ($0.value.n > b.n || ($0.value.n == b.n && $0.key < account)) }
            if !rival { out[account] = b.email }
        }
        return out
    }

    static let ownerMarker = ByteMarker("\"type\":\"session-owner\",\"accountUuid\":\"")
    static let credentialMarker = ByteMarker("\"credential_org\"")
    static let accountKey = ByteMarker("\"accountUuid\":\"")
    /// The line Claude adds to a chat's first prompt; the escaped newline keeps quoted text from matching.
    static let emailMarker = ByteMarker("userEmail\\nThe user's email address is ")
    static let emailChars = Set(Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._%+-@".utf8))

    static func readHead(_ url: URL) -> Head {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return Head(account: nil, email: nil) }
        defer { try? fh.close() }
        let data = (try? fh.read(upToCount: headBytes)) ?? Data()
        return parseHead(data)
    }

    static func parseHead(_ data: Data) -> Head {
        let bytes = [UInt8](data)
        var account: (at: Int, id: String)?
        if let at = find(bytes, ownerMarker, from: 0), let id = uuid(bytes, at + ownerMarker.count) { account = (at, id) }
        var from = 0
        while let at = find(bytes, credentialMarker, from: from) {
            from = at + credentialMarker.count
            // The account id sits in the same small object, when the line has one.
            let end = min(bytes.count, from + 200)
            guard let k = bytes.withUnsafeBytes({ p in accountKey.find(in: p.baseAddress!, count: end, from: from) }),
                  let id = uuid(bytes, k + accountKey.count) else { continue }
            if account == nil || at < account!.at { account = (at, id) }
            break
        }
        var email: String?
        if let at = find(bytes, emailMarker, from: 0) {
            var i = at + emailMarker.count
            var out: [UInt8] = []
            while i < bytes.count, emailChars.contains(bytes[i]), out.count < 254 { out.append(bytes[i]); i += 1 }
            while out.last == UInt8(ascii: ".") { out.removeLast() }
            let e = String(decoding: out, as: UTF8.self)
            if isEmail(e) { email = e }
        }
        return Head(account: account?.id, email: email)
    }

    static func find(_ hay: [UInt8], _ marker: ByteMarker, from: Int) -> Int? {
        marker.find(in: hay, from: from)
    }

    static func uuid(_ bytes: [UInt8], _ at: Int) -> String? {
        guard at + 36 <= bytes.count else { return nil }
        let s = String(decoding: bytes[at..<(at + 36)], as: UTF8.self)
        return isUUID(s) ? s : nil
    }

    static func isUUID(_ s: String) -> Bool {
        s.count == 36 && s.allSatisfy { $0.isHexDigit || $0 == "-" }
    }

    static func isEmail(_ s: String) -> Bool {
        guard let at = s.firstIndex(of: "@"), at != s.startIndex else { return false }
        let domain = s[s.index(after: at)...]
        return domain.contains(".") && !domain.hasSuffix(".") && !domain.contains("@")
    }
}
