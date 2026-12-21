//! Which email each Claude account id belongs to. Claude keeps no plain list of them, so this is pieced
//! together from files already on disk, most certain first:
//! - ~/.claude.json, the login of Claude Code in the terminal (`oauthAccount`: account id and email),
//! - the start of recent transcripts: the account a chat ran under (a `credential_org` or `session-owner`
//!   line) and the "# userEmail" line Claude adds to a chat's first prompt,
//! - what the search index learned, and what earlier runs found (<Relay>/account-emails.json), so an account
//!   keeps its email after its chats are gone.
//! Only ids and emails are read, and nothing leaves this computer.
use crate::index;
use crate::paths::Paths;
use crate::util::write_atomic;
use memchr::memmem;
use serde_json::Value;
use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

fn store_file(paths: &Paths) -> PathBuf {
    paths.data_dir.join("account-emails.json")
}

static LOCK: Mutex<()> = Mutex::new(());

/// The first account and the first email in a transcript's first 2 MB.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Head {
    pub account: Option<String>,
    pub email: Option<String>,
}

/// Transcripts read before, by path, with their size then. A head is settled once both were found or the
/// file passed 2 MB, since transcripts only grow at the end.
static HEADS: Mutex<Option<HashMap<PathBuf, (u64, Head)>>> = Mutex::new(None);
const HEAD_BYTES: u64 = 2 << 20;

/// What is known without reading transcripts: earlier findings over the search index's.
pub fn known(paths: &Paths) -> HashMap<String, String> {
    let mut out = index::account_emails(&paths.index_db());
    out.extend(stored(paths));
    out
}

fn stored(paths: &Paths) -> HashMap<String, String> {
    let Ok(data) = fs::read(store_file(paths)) else { return HashMap::new() };
    let map: HashMap<String, String> = serde_json::from_slice(&data).unwrap_or_default();
    map.into_iter().filter(|(_, e)| is_email(e)).collect()
}

/// Transcripts looked at, newest first. A couple of seconds for this many the first time.
const LIMIT: usize = 5000;

/// Look again: the terminal login and the start of recent transcripts. Stores and returns what is known then.
/// Transcripts already settled are not read again.
pub fn learn(paths: &Paths) -> HashMap<String, String> {
    let _guard = LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut out = known(paths);
    out.extend(from_transcripts(paths, LIMIT));
    if let Some((account, email)) = from_cli_login(&paths.cli_config) {
        out.insert(account, email);
    }
    if out != stored(paths) {
        let _ = paths.ensure_data_dirs();
        let sorted: BTreeMap<&String, &String> = out.iter().collect();
        if let Ok(data) = serde_json::to_vec(&sorted) {
            let _ = write_atomic(&store_file(paths), &data, None);
        }
    }
    out
}

/// The account Claude Code in the terminal is logged in to.
pub fn from_cli_login(path: &Path) -> Option<(String, String)> {
    let data = fs::read(path).ok()?;
    let v: Value = serde_json::from_slice(&data).ok()?;
    let oa = v.get("oauthAccount")?;
    let account = oa.get("accountUuid")?.as_str()?;
    let email = oa.get("emailAddress")?.as_str()?;
    (is_uuid(account) && is_email(email)).then(|| (account.to_string(), email.to_string()))
}

/// Account -> email by votes: each transcript whose start names one account and one email is a vote.
fn from_transcripts(paths: &Paths, limit: usize) -> HashMap<String, String> {
    let mut files: Vec<(PathBuf, SystemTime, u64)> = vec![];
    for dir in fs::read_dir(&paths.projects_root).into_iter().flatten().flatten() {
        for f in fs::read_dir(dir.path()).into_iter().flatten().flatten() {
            let path = f.path();
            if path.extension().map(|e| e != "jsonl").unwrap_or(true) {
                continue;
            }
            // Asked of the file, not the folder listing, which on Windows lags while the file is open.
            let Ok(m) = fs::metadata(&path) else { continue };
            files.push((path, m.modified().unwrap_or(SystemTime::UNIX_EPOCH), m.len()));
        }
    }
    files.sort_by(|a, b| b.1.cmp(&a.1));
    let mut cache = HEADS.lock().unwrap_or_else(|e| e.into_inner());
    let heads = cache.get_or_insert_with(HashMap::new);
    let mut votes: HashMap<String, HashMap<String, usize>> = HashMap::new();
    for (path, _, size) in files.into_iter().take(limit) {
        let settled = heads.get(&path).filter(|(s, h)| *s == size || (h.account.is_some() && h.email.is_some()) || *s >= HEAD_BYTES);
        let head = match settled {
            Some((_, h)) => h.clone(),
            None => {
                let h = read_head(&path);
                heads.insert(path.clone(), (size, h.clone()));
                h
            }
        };
        if let (Some(a), Some(e)) = (head.account, head.email) {
            *votes.entry(a).or_default().entry(e).or_default() += 1;
        }
    }
    decide(&votes)
}

/// The email with the most votes per account. An email that wins for two accounts stays with the one it has
/// more votes for.
pub fn decide(votes: &HashMap<String, HashMap<String, usize>>) -> HashMap<String, String> {
    let mut best: HashMap<&String, (&String, usize)> = HashMap::new();
    for (account, emails) in votes {
        if let Some((e, n)) = emails.iter().max_by(|a, b| a.1.cmp(b.1).then(b.0.cmp(a.0))) {
            best.insert(account, (e, *n));
        }
    }
    let mut out = HashMap::new();
    for (account, (email, n)) in &best {
        let rival = best.iter().any(|(a, (e, m))| a != account && e == email && (m > n || (m == n && a < account)));
        if !rival {
            out.insert((*account).clone(), (*email).clone());
        }
    }
    out
}

fn read_head(path: &Path) -> Head {
    let Ok(f) = fs::File::open(path) else { return Head::default() };
    let mut data = vec![];
    let _ = f.take(HEAD_BYTES).read_to_end(&mut data);
    parse_head(&data)
}

const OWNER: &[u8] = br#""type":"session-owner","accountUuid":""#;
const CREDENTIAL: &[u8] = br#""credential_org""#;
const ACCOUNT_KEY: &[u8] = br#""accountUuid":""#;
/// The line Claude adds to a chat's first prompt; the escaped newline keeps quoted text from matching.
const EMAIL: &[u8] = br#"userEmail\nThe user's email address is "#;

pub fn parse_head(data: &[u8]) -> Head {
    let mut account: Option<(usize, String)> = None;
    if let Some(at) = memmem::find(data, OWNER) {
        if let Some(id) = uuid_at(data, at + OWNER.len()) {
            account = Some((at, id));
        }
    }
    let mut from = 0;
    while let Some(off) = memmem::find(&data[from..], CREDENTIAL) {
        let at = from + off;
        from = at + CREDENTIAL.len();
        // The account id sits in the same small object, when the line has one.
        let end = data.len().min(from + 200);
        let Some(k) = memmem::find(&data[from..end], ACCOUNT_KEY) else { continue };
        let Some(id) = uuid_at(data, from + k + ACCOUNT_KEY.len()) else { continue };
        if account.as_ref().map(|(a, _)| at < *a).unwrap_or(true) {
            account = Some((at, id));
        }
        break;
    }
    let email = memmem::find(data, EMAIL).and_then(|at| {
        let start = at + EMAIL.len();
        let mut end = start;
        while end < data.len() && end - start < 254 && is_email_char(data[end]) {
            end += 1;
        }
        while end > start && data[end - 1] == b'.' {
            end -= 1;
        }
        let e = String::from_utf8_lossy(&data[start..end]).to_string();
        is_email(&e).then_some(e)
    });
    Head { account: account.map(|(_, id)| id), email }
}

fn is_email_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'%' | b'+' | b'-' | b'@')
}

fn uuid_at(data: &[u8], at: usize) -> Option<String> {
    let s = std::str::from_utf8(data.get(at..at + 36)?).ok()?;
    is_uuid(s).then(|| s.to_string())
}

fn is_uuid(s: &str) -> bool {
    s.len() == 36 && s.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-')
}

fn is_email(s: &str) -> bool {
    let Some(at) = s.find('@') else { return false };
    let domain = &s[at + 1..];
    at > 0 && domain.contains('.') && !domain.ends_with('.') && !domain.contains('@')
}

#[cfg(test)]
mod tests {
    use super::*;

    const A: &str = "11111111-1111-1111-1111-111111111111";
    const B: &str = "22222222-2222-2222-2222-222222222222";
    const C: &str = "33333333-3333-3333-3333-333333333333";

    fn transcript(paths: &Paths, name: &str, account: Option<&str>, email: Option<&str>) {
        let mut lines = vec![r#"{"type":"queue-operation"}"#.to_string()];
        if let Some(e) = email {
            lines.push(format!(r##"{{"type":"user","message":{{"content":"# userEmail\nThe user's email address is {e}. Use it only to identify the user."}}}}"##));
        }
        if let Some(a) = account {
            lines.push(format!(r#"{{"type":"attachment","attachment":{{"type":"credential_org","organizationUuid":"99999999-9999-9999-9999-999999999999","accountUuid":"{a}"}}}}"#));
        }
        lines.push(r#"{"type":"user","message":{"content":"The user's email address is quoted@example.com in text"}}"#.to_string());
        let p = paths.projects_root.join("-p").join(format!("{name}.jsonl"));
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(p, lines.join("\n") + "\n").unwrap();
    }

    #[test]
    fn learns_from_transcripts_and_cli_login() {
        let dir = std::env::temp_dir().join(format!("relay-emails-{}", uuid::Uuid::new_v4()));
        let paths = Paths::under(&dir);
        transcript(&paths, "t1", Some(A), Some("first@example.com"));
        transcript(&paths, "t2", Some(A), Some("first@example.com"));
        transcript(&paths, "t3", Some(A), Some("second@example.com"));
        transcript(&paths, "t4", Some(B), Some("second@example.com"));
        transcript(&paths, "t5", None, Some("nobody@example.com"));
        fs::create_dir_all(paths.cli_config.parent().unwrap()).unwrap();
        fs::write(&paths.cli_config, format!(r#"{{"oauthAccount":{{"accountUuid":"{C}","emailAddress":"cli@example.com"}},"other":1}}"#)).unwrap();
        let learned = learn(&paths);
        let want: HashMap<String, String> =
            [(A, "first@example.com"), (B, "second@example.com"), (C, "cli@example.com")].iter().map(|(a, e)| (a.to_string(), e.to_string())).collect();
        assert_eq!(learned, want);
        fs::remove_dir_all(&paths.projects_root).unwrap();
        fs::remove_file(&paths.cli_config).unwrap();
        assert_eq!(known(&paths), want, "kept after the transcripts are gone");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn one_email_one_account() {
        let votes: HashMap<String, HashMap<String, usize>> = [
            (A.to_string(), [("x@e.com".to_string(), 3)].into_iter().collect()),
            (B.to_string(), [("x@e.com".to_string(), 1)].into_iter().collect()),
        ]
        .into_iter()
        .collect();
        assert_eq!(decide(&votes), [(A.to_string(), "x@e.com".to_string())].into_iter().collect());
    }

    #[test]
    fn head_markers() {
        let old = format!(r#"{{"type":"session-owner","accountUuid":"{A}"}}"#);
        assert_eq!(parse_head(old.as_bytes()).account.as_deref(), Some(A));
        let no_id = br#"{"attachment":{"type":"credential_org","organizationUuid":"x"}}"#;
        assert_eq!(parse_head(no_id).account, None);
        let trailing = br##"# userEmail\nThe user's email address is me@example.com. More"##;
        assert_eq!(parse_head(trailing).email.as_deref(), Some("me@example.com"));
    }
}
