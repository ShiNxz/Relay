//! Plan usage as Claude itself records it, matched to accounts: plan-usage-history.json, and the limits
//! chats hit, from the transcripts.
//!
//! Claude samples the percent used of the five-hour and the weekly limit, per organization, when it starts
//! (and every 30 minutes for a day after its usage view in the tray was opened). A sample names an organization, not an account, so Relay works out the account
//! from who was signed in when it was taken: Claude's log, Relay's own account history, and the times of
//! its login backups (each one marks a moment the login files were swapped).
use crate::log::{self, LoginEvent, LoginKind};
use crate::paths::Paths;
use crate::util::{now_ms, write_atomic};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::Path;
use std::sync::Mutex;

const WEEK: i64 = 7 * 86_400_000;
const FIVE_HOURS: i64 = 5 * 3_600_000;

#[derive(Clone, Debug, PartialEq)]
pub struct UsageSample {
    pub org: String,
    pub date: i64,
    /// None when the sample has no five-hour window (nothing used in the last five hours).
    pub five_hour: Option<i64>,
    pub seven_day: Option<i64>,
}

/// A percent of one limit, as far as it is known now. `at_least` when the account was used after the figure
/// was read, so the real figure may be higher.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct UsageFigure {
    pub percent: i64,
    pub at_least: bool,
    pub limit_reached: bool,
}

impl UsageFigure {
    pub fn new(percent: i64) -> UsageFigure {
        UsageFigure { percent, at_least: false, limit_reached: false }
    }

    fn floor(percent: i64, at_least: bool) -> UsageFigure {
        UsageFigure { percent, at_least, limit_reached: false }
    }

    fn reached() -> UsageFigure {
        UsageFigure { percent: 100, at_least: false, limit_reached: true }
    }

    /// "42%", "42%+" or "100%".
    pub fn text(&self) -> String {
        format!("{}%{}", self.percent, if self.at_least && !self.limit_reached { "+" } else { "" })
    }
}

/// What is known about one account's use of its limits: Claude's latest usage sample, the limits it hit, and
/// when the account was last signed in.
#[derive(Clone, Debug, PartialEq)]
pub struct AccountUsage {
    pub account_id: String,
    /// The organization of the latest sample; None when only limit hits are known.
    pub org: Option<String>,
    pub sampled_at: Option<i64>,
    /// Percent of the five-hour limit used when sampled (0 when no window was open).
    pub five_hour: i64,
    pub seven_day: Option<i64>,
    /// Latest time the five-hour window open at `sampled_at` can end, when the samples show when it began.
    pub five_hour_resets_by: Option<i64>,
    /// A time the weekly limit reset at: exact from a hit weekly limit, otherwise learned from a drop in the
    /// weekly figure. Weekly limits reset at the same time every week, so later resets are this plus whole weeks.
    pub week_anchor: Option<i64>,
    /// Reset time of the latest five-hour and weekly limit the account hit.
    pub five_hour_hit_resets: Option<i64>,
    pub week_hit_resets: Option<i64>,
    /// When the account was last signed in: now while it is, None when the records do not say.
    pub last_used: Option<i64>,
}

/// Signed in this long after a reading still counts as not used since.
const GRACE: i64 = 5 * 60_000;

impl AccountUsage {
    /// When the five-hour window seen in the sample ends at the latest.
    pub fn five_hour_window_end(&self) -> Option<i64> {
        let sampled = self.sampled_at?;
        if self.five_hour <= 0 {
            return None;
        }
        let cap = sampled + FIVE_HOURS;
        Some(self.five_hour_resets_by.map(|r| r.min(cap)).unwrap_or(cap))
    }

    fn used_after(&self, date: i64) -> bool {
        self.last_used.map(|u| u > date + GRACE).unwrap_or(false)
    }

    /// First weekly reset after `date`.
    pub fn week_reset_after(&self, date: i64) -> Option<i64> {
        let a = self.week_anchor?;
        let k = ((date - a) as f64 / WEEK as f64).floor() as i64 + 1;
        Some(a + k * WEEK)
    }

    /// Five-hour use now: 100 until a hit limit resets; the sampled figure while its window is open; 0 when
    /// nothing was used for five hours. None when it is not known (used since the sample, after its window closed).
    pub fn five_hour_now(&self, now: i64) -> Option<UsageFigure> {
        if self.five_hour_hit_resets.map(|r| r > now).unwrap_or(false) {
            return Some(UsageFigure::reached());
        }
        if self.last_used.map(|u| now - u >= FIVE_HOURS).unwrap_or(false) {
            return Some(UsageFigure::new(0));
        }
        let sampled = self.sampled_at?;
        if let Some(end) = self.five_hour_window_end().filter(|e| *e > now) {
            let _ = end;
            return Some(UsageFigure::floor(self.five_hour, self.used_after(sampled)));
        }
        // No window open at the sample, or it closed since: 0 only if the account was not used after that.
        let basis = sampled.max(self.five_hour_window_end().unwrap_or(sampled)).max(self.five_hour_hit_resets.unwrap_or(i64::MIN));
        (!self.used_after(basis)).then(|| UsageFigure::new(0))
    }

    /// Weekly use now: 100 until a hit weekly limit resets; the sampled figure until the next weekly reset
    /// (higher if the account was used since); 0 after a reset when the account was not used since.
    pub fn seven_day_now(&self, now: i64) -> Option<UsageFigure> {
        if self.week_hit_resets.map(|r| r > now).unwrap_or(false) {
            return Some(UsageFigure::reached());
        }
        let (Some(sampled), Some(s)) = (self.sampled_at, self.seven_day) else {
            // A hit that reset, and no use since: a fresh week.
            return self.week_hit_resets.filter(|r| !self.used_after(*r)).map(|_| UsageFigure::new(0));
        };
        let reset = self.week_reset_after(sampled).unwrap_or(sampled + WEEK);
        if reset <= now {
            return (!self.used_after(reset)).then(|| UsageFigure::new(0));
        }
        Some(UsageFigure::floor(s, self.used_after(sampled)))
    }

    /// When the five-hour limit resets: a hit limit's exact time, or the latest end of the sampled window.
    pub fn five_hour_reset(&self, now: i64) -> Option<i64> {
        if let Some(r) = self.five_hour_hit_resets.filter(|r| *r > now) {
            return Some(r);
        }
        self.five_hour_window_end().filter(|end| *end > now)
    }

    /// The next weekly reset after now: a hit limit's exact time, or the estimate from the anchor.
    pub fn week_reset(&self, now: i64) -> Option<i64> {
        if let Some(r) = self.week_hit_resets.filter(|r| *r > now) {
            return Some(r);
        }
        self.week_reset_after(now)
    }

    /// True while a hit limit has not reset.
    pub fn limit_reached(&self, now: i64) -> bool {
        self.five_hour_hit_resets.map(|r| r > now).unwrap_or(false) || self.week_hit_resets.map(|r| r > now).unwrap_or(false)
    }
}

fn pct(v: Option<&Value>) -> Option<i64> {
    v.and_then(|x| x.as_f64()).map(|f| f.round().clamp(0.0, 100.0) as i64)
}

/// `{"version":2,"samples":[{"org":"<uuid>","t":<ms>,"u":{"fh":<pct>,"sd":<pct>}}]}`
pub fn parse_samples(data: &[u8]) -> Vec<UsageSample> {
    let Ok(v) = serde_json::from_slice::<Value>(data) else { return vec![] };
    let Some(list) = v.get("samples").and_then(|s| s.as_array()) else { return vec![] };
    let mut out: Vec<UsageSample> = list
        .iter()
        .filter_map(|s| {
            let org = s.get("org")?.as_str()?.to_string();
            let t = s.get("t")?.as_f64()?;
            let u = s.get("u")?.as_object()?;
            let date = if t > 1e11 { t as i64 } else { (t * 1000.0) as i64 };
            Some(UsageSample { org, date, five_hour: pct(u.get("fh")), seven_day: pct(u.get("sd")) })
        })
        .collect();
    out.sort_by_key(|s| s.date);
    out
}

pub fn read_samples(paths: &Paths) -> Vec<UsageSample> {
    fs::read(paths.usage_history()).map(|d| parse_samples(&d)).unwrap_or_default()
}

/// The account signed in at `date`, or None when Claude was signed out or the log does not go back that far.
fn account_at(events: &[LoginEvent], date: i64) -> Option<String> {
    // The log has whole seconds; a sample in the same second as a sign-in belongs to it.
    let e = events.iter().rev().find(|e| e.date <= date + 1000)?;
    match &e.kind {
        LoginKind::SignedIn { account, .. } => Some(account.clone()),
        _ => None,
    }
}

fn last_sign_in(events: &[LoginEvent], account: &str) -> Option<i64> {
    events.iter().rev().find(|e| matches!(&e.kind, LoginKind::SignedIn { account: a, .. } if a == account)).map(|e| e.date)
}

/// When the account was last signed in: `now` while it still is, else when its latest session ended.
fn last_used(events: &[LoginEvent], account: &str, now: i64) -> Option<i64> {
    let i = events.iter().rposition(|e| matches!(&e.kind, LoginKind::SignedIn { account: a, .. } if a == account))?;
    Some(events.get(i + 1).map(|e| e.date).unwrap_or(now))
}

/// Each sample with its account. A sample the timeline cannot place (older than the log, or right after a
/// switch Claude did not log) is matched by its organization when the placed samples show it belongs to one account.
pub fn attribute(samples: &[UsageSample], events: &[LoginEvent]) -> Vec<(UsageSample, String)> {
    let mut direct: Vec<(UsageSample, Option<String>)> = samples.iter().map(|s| (s.clone(), account_at(events, s.date))).collect();
    let mut owners: HashMap<String, HashMap<String, usize>> = HashMap::new();
    for (s, a) in &direct {
        if let Some(a) = a {
            *owners.entry(s.org.clone()).or_default().entry(a.clone()).or_default() += 1;
        }
    }
    let owner = |org: &str| -> Option<String> {
        let counts = owners.get(org)?;
        let (top, n) = counts.iter().max_by_key(|(_, n)| **n)?;
        let total: usize = counts.values().sum();
        (*n as f64 >= 0.75 * total as f64).then(|| top.clone())
    };
    for d in direct.iter_mut().filter(|d| d.1.is_none()) {
        d.1 = owner(&d.0.org);
    }
    direct.into_iter().filter_map(|(s, a)| a.map(|a| (s, a))).collect()
}

/// Everything known about who was signed in when, oldest first. At the same moment a swap comes before
/// the sign-in it led to.
pub fn timeline_events(paths: &Paths) -> Vec<LoginEvent> {
    let mut all = log::all_login_events(paths);
    all.extend(AccountHistory::events(paths));
    all.extend(crate::profiles::login_swap_dates(paths).into_iter().map(|d| LoginEvent { date: d, kind: LoginKind::SignedOut { from: None } }));
    all.sort_by(|a, b| a.date.cmp(&b.date).then((!a.is_sign_out()).cmp(&!b.is_sign_out())));
    all
}

/// What is known per account id: its latest sample, the limits it hit, and when it was last signed in.
pub fn account_usage(samples: &[UsageSample], events: &[LoginEvent], hits: &[LimitHit], now: i64) -> HashMap<String, AccountUsage> {
    let mut by_account: HashMap<String, Vec<UsageSample>> = HashMap::new();
    for (s, a) in attribute(samples, events) {
        by_account.entry(a).or_default().push(s);
    }
    let mut hits_by_account: HashMap<String, Vec<&LimitHit>> = HashMap::new();
    for h in hits {
        // A hit in the same second as a sign-in belongs to the account signed in before.
        if let Some(a) = account_at(events, h.at - 1000) {
            hits_by_account.entry(a).or_default().push(h);
        }
    }
    let ids: HashSet<String> = by_account.keys().chain(hits_by_account.keys()).cloned().collect();
    let mut out = HashMap::new();
    for account in ids {
        let mut list = by_account.remove(&account).unwrap_or_default();
        list.sort_by_key(|s| s.date);
        let mine = hits_by_account.remove(&account).unwrap_or_default();
        let latest = |kind: &str| mine.iter().filter(|h| h.kind == kind).max_by_key(|h| h.at).map(|h| h.resets_at);
        let (five, week) = (latest(limit_hits::FIVE_HOUR), latest(limit_hits::SEVEN_DAY));
        let last = list.last().cloned();
        // Only the latest organization's samples describe the same limits.
        let same: Vec<UsageSample> = match &last {
            Some(l) => list.iter().filter(|s| s.org == l.org).cloned().collect(),
            None => vec![],
        };
        out.insert(account.clone(), AccountUsage {
            org: last.as_ref().map(|l| l.org.clone()),
            sampled_at: last.as_ref().map(|l| l.date),
            five_hour: last.as_ref().and_then(|l| l.five_hour).unwrap_or(0),
            seven_day: last.as_ref().and_then(|l| l.seven_day),
            five_hour_resets_by: five_hour_end(&same),
            week_anchor: week.or_else(|| week_anchor(&same)),
            five_hour_hit_resets: five,
            week_hit_resets: week,
            last_used: last_used(events, &account, now),
            account_id: account,
        });
    }
    out
}

pub fn account_usage_for(paths: &Paths) -> HashMap<String, AccountUsage> {
    account_usage(&read_samples(paths), &timeline_events(paths), &limit_hits::scan(paths, now_ms()), now_ms())
}

/// Five hours after the earliest sample surely in the window open at the last sample: samples close
/// together, the figure never dropping, all within five hours.
fn five_hour_end(list: &[UsageSample]) -> Option<i64> {
    let last = list.last()?;
    if last.five_hour.unwrap_or(0) <= 0 {
        return None;
    }
    let mut earliest = last.date;
    let mut i = list.len() - 1;
    while i > 0 {
        let (cur, prev) = (&list[i], &list[i - 1]);
        let Some(pv) = prev.five_hour else { break };
        if pv <= 0 || pv > cur.five_hour.unwrap_or(0) || cur.date - prev.date > 45 * 60_000 || last.date - prev.date >= FIVE_HOURS {
            break;
        }
        earliest = prev.date;
        i -= 1;
    }
    Some(earliest + FIVE_HOURS)
}

/// The latest weekly reset seen: the weekly figure dropping between two samples at most six hours apart.
/// The later sample's time is used, so the real reset is at or before it.
fn week_anchor(list: &[UsageSample]) -> Option<i64> {
    for i in (1..list.len()).rev() {
        let (cur, prev) = (&list[i], &list[i - 1]);
        if let (Some(c), Some(p)) = (cur.seven_day, prev.seven_day) {
            if p - c >= 3 && cur.date - prev.date <= 6 * 3_600_000 {
                return Some(cur.date);
            }
        }
    }
    None
}

/// True when `usage` was sampled after the account's latest sign-in, so it describes this session.
/// A limit hit that has not reset is current too. Auto-switch only acts on current figures.
pub fn is_current(usage: &AccountUsage, events: &[LoginEvent], now: i64) -> bool {
    if usage.limit_reached(now) {
        return true;
    }
    let Some(sampled) = usage.sampled_at else { return false };
    last_sign_in(events, &usage.account_id).map(|s| sampled >= s).unwrap_or(true)
}

/// Limits Claude refused a reply for. Claude Code writes the limit and its exact reset time into the
/// transcript (`quotaLimits`, or `rate_limit_info` in an API error). A hit belongs to the account signed in then.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct LimitHit {
    pub kind: String,
    /// When the reply was refused, ms.
    pub at: i64,
    pub resets_at: i64,
}

pub mod limit_hits {
    use super::*;
    use std::io::{Read, Seek, SeekFrom};

    pub const FIVE_HOUR: &str = "five_hour";
    pub const SEVEN_DAY: &str = "seven_day";
    const HORIZON: i64 = 8 * 86_400_000;
    const MARKER: &[u8] = br#""status":"rejected""#;

    #[derive(Serialize, Deserialize, Default)]
    struct State {
        offsets: HashMap<String, u64>,
        hits: Vec<LimitHit>,
    }

    static LOCK: Mutex<()> = Mutex::new(());

    fn file(paths: &Paths) -> std::path::PathBuf {
        paths.data_dir.join("limit-hits.json")
    }

    fn transcripts(dir: &Path, since: i64, out: &mut Vec<(std::path::PathBuf, u64)>) {
        for e in fs::read_dir(dir).into_iter().flatten().flatten() {
            let Ok(t) = e.file_type() else { continue };
            let path = e.path();
            if t.is_dir() {
                transcripts(&path, since, out);
            } else if path.extension().map(|x| x == "jsonl").unwrap_or(false) {
                // Asked of the file, not the folder listing: on Windows the listing keeps the old size and time
                // while the file is open for writing.
                let Ok(m) = fs::metadata(&path) else { continue };
                if m.modified().map(crate::util::to_ms).unwrap_or(0) >= since {
                    out.push((path, m.len()));
                }
            }
        }
    }

    /// Limits hit in the last 8 days, from transcripts changed in that time. Only what was added to a
    /// transcript since the last call is read; where each one was read up to is kept in <Relay>/limit-hits.json.
    pub fn scan(paths: &Paths, now: i64) -> Vec<LimitHit> {
        let _guard = LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let mut st: State = fs::read(file(paths)).ok().and_then(|d| serde_json::from_slice(&d).ok()).unwrap_or_default();
        let since = now - HORIZON;
        let mut files = vec![];
        transcripts(&paths.projects_root, since, &mut files);
        let mut changed = false;
        let mut seen = HashSet::new();
        for (path, size) in files {
            let key = path.to_string_lossy().to_string();
            seen.insert(key.clone());
            let mut offset = st.offsets.get(&key).copied().unwrap_or(0);
            if size < offset {
                offset = 0; // replaced or cut short: read it again
            }
            if size <= offset {
                continue;
            }
            let (hits, end) = read(&path, offset);
            for h in hits {
                if !st.hits.iter().any(|o| o.kind == h.kind && o.resets_at == h.resets_at && (o.at - h.at).abs() < 600_000) {
                    st.hits.push(h);
                }
            }
            st.offsets.insert(key, end);
            changed = true;
        }
        let before = st.offsets.len();
        st.offsets.retain(|k, _| seen.contains(k));
        st.hits.retain(|h| h.resets_at > since);
        st.hits.sort_by_key(|h| h.at);
        if changed || st.offsets.len() != before {
            let _ = paths.ensure_data_dirs();
            if let Ok(data) = serde_json::to_vec(&st) {
                let _ = write_atomic(&file(paths), &data, None);
            }
        }
        st.hits
    }

    /// Hits in a transcript after `offset`, and the offset after its last complete line.
    fn read(path: &Path, offset: u64) -> (Vec<LimitHit>, u64) {
        let Ok(mut f) = fs::File::open(path) else { return (vec![], offset) };
        if f.seek(SeekFrom::Start(offset)).is_err() {
            return (vec![], offset);
        }
        let mut hits = vec![];
        let mut carry: Vec<u8> = vec![];
        let mut read: u64 = 0;
        let mut skipping_long_line = false;
        let mut chunk = vec![0u8; 8 << 20];
        loop {
            let n = match f.read(&mut chunk) {
                Ok(0) | Err(_) => break,
                Ok(n) => n,
            };
            read += n as u64;
            let mut buf = std::mem::take(&mut carry);
            buf.extend_from_slice(&chunk[..n]);
            let Some(last_nl) = buf.iter().rposition(|b| *b == b'\n') else {
                // One line longer than the chunks so far. Quota lines are short, so a long one is skipped.
                if buf.len() > 64 << 20 {
                    skipping_long_line = true;
                } else {
                    carry = buf;
                }
                continue;
            };
            let mut lines = &buf[..=last_nl];
            if skipping_long_line {
                let first_nl = lines.iter().position(|b| *b == b'\n').unwrap();
                lines = &lines[first_nl + 1..];
                skipping_long_line = false;
            }
            hits.extend(scan_lines(lines));
            carry = buf[last_nl + 1..].to_vec();
        }
        // A last line without its newline is still being written; it is read again next time.
        (hits, offset + read - carry.len() as u64)
    }

    fn scan_lines(data: &[u8]) -> Vec<LimitHit> {
        let mut out = vec![];
        let mut from = 0;
        while let Some(off) = memchr::memmem::find(&data[from..], MARKER) {
            let at = from + off;
            let start = data[..at].iter().rposition(|b| *b == b'\n').map(|i| i + 1).unwrap_or(0);
            let end = data[at..].iter().position(|b| *b == b'\n').map(|i| at + i).unwrap_or(data.len());
            from = end.max(at + 1);
            if let Some(h) = hit(&data[start..end]) {
                out.push(h);
            }
        }
        out
    }

    /// The hit a transcript line records, if it is one.
    pub fn hit(line: &[u8]) -> Option<LimitHit> {
        let d: Value = serde_json::from_slice(line).ok()?;
        let q = d.get("quotaLimits").or_else(|| d.get("apiErrorParams").and_then(|p| p.get("rate_limit_info")))?;
        if q.get("status")?.as_str()? != "rejected" {
            return None;
        }
        let kind = q.get("rateLimitType")?.as_str()?;
        if kind != FIVE_HOUR && kind != SEVEN_DAY {
            return None;
        }
        let r = q.get("resetsAt")?.as_f64().filter(|r| *r > 0.0)?;
        let at = chrono::DateTime::parse_from_rfc3339(d.get("timestamp")?.as_str()?).ok()?.timestamp_millis();
        Some(LimitHit { kind: kind.to_string(), at, resets_at: if r > 1e11 { r as i64 } else { (r * 1000.0) as i64 } })
    }
}

/// Relay's own record of which account Claude was signed in to, in <Relay>/account-history.json.
/// Only account ids and times.
pub struct AccountHistory;

#[derive(Serialize, Deserialize, Clone)]
struct HistoryEntry {
    t: i64,
    account: Option<String>,
}

static HISTORY_LOCK: Mutex<()> = Mutex::new(());

impl AccountHistory {
    fn file(paths: &Paths) -> std::path::PathBuf {
        paths.data_dir.join("account-history.json")
    }

    fn load(paths: &Paths) -> Vec<HistoryEntry> {
        fs::read(Self::file(paths)).ok().and_then(|d| serde_json::from_slice(&d).ok()).unwrap_or_default()
    }

    /// Note that `account` (None: signed out) is signed in from `date` on. Nothing is written when it already is.
    pub fn record(account: Option<&str>, date: i64, paths: &Paths) {
        let _guard = HISTORY_LOCK.lock().unwrap();
        let mut list = Self::load(paths);
        if list.last().map(|l| l.account.as_deref() == account).unwrap_or(false) {
            return;
        }
        list.push(HistoryEntry { t: date, account: account.map(String::from) });
        if list.len() > 1000 {
            let extra = list.len() - 1000;
            list.drain(..extra);
        }
        let _ = paths.ensure_data_dirs();
        if let Ok(data) = serde_json::to_vec(&list) {
            let _ = write_atomic(&Self::file(paths), &data, None);
        }
    }

    pub fn note_current(paths: &Paths) {
        let account = if crate::profiles::is_signed_in(paths) { paths.active_account_id() } else { None };
        Self::record(account.as_deref(), now_ms(), paths);
    }

    pub fn events(paths: &Paths) -> Vec<LoginEvent> {
        Self::load(paths)
            .into_iter()
            .map(|e| LoginEvent {
                date: e.t,
                kind: match e.account {
                    Some(a) => LoginKind::SignedIn { account: a, was_signed_out: false },
                    None => LoginKind::SignedOut { from: None },
                },
            })
            .collect()
    }
}

/// Picks the account to move to when the signed-in one runs low.
pub mod auto_switch {
    use super::AccountUsage;

    pub struct Candidate {
        pub account_id: String,
        pub usage: Option<AccountUsage>,
    }

    /// Why the signed-in account should be left, or None when it is under the threshold.
    pub fn reason(u: &AccountUsage, threshold: i64, now: i64) -> Option<String> {
        let (week, five) = (u.seven_day_now(now), u.five_hour_now(now));
        if week.map(|w| w.limit_reached).unwrap_or(false) {
            return Some("it hit its weekly limit".into());
        }
        if five.map(|f| f.limit_reached).unwrap_or(false) {
            return Some("it hit its 5-hour limit".into());
        }
        if let Some(w) = week.filter(|w| w.percent >= threshold) {
            return Some(format!("its weekly limit is at {}", w.text()));
        }
        if let Some(f) = five.filter(|f| f.percent >= threshold) {
            return Some(format!("its 5-hour limit is at {}", f.text()));
        }
        None
    }

    /// The least used account under the threshold: lowest weekly use, then lowest 5-hour use. A figure that
    /// is not known counts as halfway, and accounts without any usage data come last.
    pub fn pick(candidates: &[Candidate], threshold: i64, now: i64) -> Option<&Candidate> {
        let score = |f: Option<super::UsageFigure>| f.map(|f| f.percent).unwrap_or(50);
        candidates
            .iter()
            .filter(|c| {
                c.usage.as_ref().map(|u| {
                    u.seven_day_now(now).map(|f| f.percent).unwrap_or(0) < threshold && u.five_hour_now(now).map(|f| f.percent).unwrap_or(0) < threshold
                }).unwrap_or(true)
            })
            .min_by_key(|c| match &c.usage {
                Some(u) => (0, score(u.seven_day_now(now)), score(u.five_hour_now(now)), c.account_id.clone()),
                None => (1, 0, 0, c.account_id.clone()),
            })
    }
}

/// Chats in the middle of a turn, judged by the end of their transcripts.
pub mod activity {
    use super::*;
    use std::io::{Read, Seek, SeekFrom};

    /// Of the given cli session ids, the ones whose transcript changed in the last `window_ms` and ends
    /// mid-turn: a prompt or tool result not answered yet, or a tool call still running.
    pub fn busy_transcripts(paths: &Paths, ids: &HashSet<String>, window_ms: i64, now: i64) -> HashSet<String> {
        let mut out = HashSet::new();
        if ids.is_empty() {
            return out;
        }
        let Ok(dirs) = fs::read_dir(&paths.projects_root) else { return out };
        for dir in dirs.filter_map(|e| e.ok()) {
            let Ok(files) = fs::read_dir(dir.path()) else { continue };
            for f in files.filter_map(|e| e.ok()) {
                let path = f.path();
                if path.extension().map(|e| e != "jsonl").unwrap_or(true) {
                    continue;
                }
                let id = path.file_stem().unwrap().to_string_lossy().to_string();
                if !ids.contains(&id) {
                    continue;
                }
                let m = crate::util::mtime_ms(&path);
                if now - m < window_ms && ends_mid_turn(&path) {
                    out.insert(id);
                }
            }
        }
        out
    }

    /// Transcripts written to since `since`: cli session id, path and time.
    pub fn recent_transcripts(paths: &Paths, since: i64) -> Vec<(String, std::path::PathBuf, i64)> {
        let mut out = vec![];
        let Ok(dirs) = fs::read_dir(&paths.projects_root) else { return out };
        for dir in dirs.filter_map(|e| e.ok()) {
            let Ok(files) = fs::read_dir(dir.path()) else { continue };
            for f in files.filter_map(|e| e.ok()) {
                let path = f.path();
                if path.extension().map(|e| e != "jsonl").unwrap_or(true) {
                    continue;
                }
                // Asked of the file, not the folder listing, which on Windows lags while the file is open.
                let m = crate::util::mtime_ms(&path);
                if m >= since {
                    out.push((path.file_stem().unwrap().to_string_lossy().to_string(), path, m));
                }
            }
        }
        out
    }

    /// What the given chats (cli session ids) are doing.
    #[derive(Clone, Debug, Default, PartialEq)]
    pub struct ChatStats {
        /// Mid-turn now: Claude is answering or running a tool.
        pub working: HashSet<String>,
        /// Written to in the last hour.
        pub last_hour: HashSet<String>,
        /// Written to since `midnight`.
        pub today: HashSet<String>,
    }

    pub fn stats(recent: &[(String, std::path::PathBuf, i64)], ids: &HashSet<String>, working_window: i64, midnight: i64, now: i64) -> ChatStats {
        let mut out = ChatStats::default();
        for (id, path, m) in recent.iter().filter(|(id, _, _)| ids.contains(id)) {
            if *m >= midnight {
                out.today.insert(id.clone());
            }
            if now - m < 3_600_000 {
                out.last_hour.insert(id.clone());
            }
            if now - m < working_window && ends_mid_turn(path) {
                out.working.insert(id.clone());
            }
        }
        out
    }

    /// Reads the last 512 KB of a transcript and looks at its last prompt or reply.
    pub fn ends_mid_turn(path: &Path) -> bool {
        let Ok(mut f) = fs::File::open(path) else { return false };
        let size = f.metadata().map(|m| m.len()).unwrap_or(0);
        let _ = f.seek(SeekFrom::Start(size.saturating_sub(512 * 1024)));
        let mut buf = vec![];
        if f.read_to_end(&mut buf).is_err() {
            return false;
        }
        for line in buf.split(|b| *b == b'\n').rev() {
            let Ok(d) = serde_json::from_slice::<Value>(line) else { continue };
            let msg = d.get("message");
            match d.get("type").and_then(|t| t.as_str()) {
                Some("assistant") => {
                    // An API error or a hit limit ends the turn.
                    if d.get("error").is_some() || d.get("isApiErrorMessage").and_then(|v| v.as_bool()) == Some(true) {
                        return false;
                    }
                    return match msg.and_then(|m| m.get("stop_reason")).and_then(|s| s.as_str()) {
                        Some("tool_use") | None => true,
                        Some(_) => false,
                    };
                }
                Some("user") => {
                    if d.get("isMeta").and_then(|v| v.as_bool()) == Some(true) {
                        continue;
                    }
                    let content = msg.and_then(|m| m.get("content"));
                    let text = match content {
                        Some(Value::String(s)) => s.clone(),
                        Some(Value::Array(a)) => a.iter().filter_map(|b| b.get("text").and_then(|t| t.as_str())).collect::<Vec<_>>().join(""),
                        _ => String::new(),
                    };
                    return !text.contains("[Request interrupted by user");
                }
                _ => continue,
            }
        }
        false
    }
}

#[cfg(test)]
mod tests {
    use super::auto_switch::{pick, reason, Candidate};
    use super::*;

    fn s(org: &str, minutes: i64, fh: Option<i64>, sd: Option<i64>) -> UsageSample {
        UsageSample { org: org.into(), date: 1_700_000_000_000 + minutes * 60_000, five_hour: fh, seven_day: sd }
    }

    fn signed_in(minutes: i64, a: &str) -> LoginEvent {
        LoginEvent { date: 1_700_000_000_000 + minutes * 60_000, kind: LoginKind::SignedIn { account: a.into(), was_signed_out: true } }
    }

    #[test]
    fn parses_history() {
        let json = br#"{"version":2,"samples":[{"org":"org-x","t":1700000000000,"u":{"fh":10,"sd":40}},{"org":"org-y","t":1700000600000,"u":{"sd":7}},{"org":"org-x","t":1700001200000,"u":{"fh":12.6,"sd":41,"xu":0}},{"bad":1}]}"#;
        let v = parse_samples(json);
        assert_eq!(v.len(), 3);
        assert_eq!(v[1].five_hour, None);
        assert_eq!(v[2].five_hour, Some(13));
        assert_eq!(v[2].date, 1_700_001_200_000);
    }

    #[test]
    fn attribution_with_unlogged_swap() {
        let events = vec![
            signed_in(-1, "acct-x"),
            LoginEvent { date: 1_700_000_000_000 + 100 * 60_000, kind: LoginKind::SignedOut { from: None } },
            signed_in(300, "acct-y"),
        ];
        let list = vec![s("org-x", 0, Some(5), Some(20)), s("org-x", 30, Some(8), Some(22)), s("org-x", 150, Some(30), Some(50)), s("org-y", 301, None, Some(70))];
        let a: Vec<String> = attribute(&list, &events).into_iter().map(|(_, a)| a).collect();
        assert_eq!(a, vec!["acct-x", "acct-x", "acct-x", "acct-y"]);
    }

    #[test]
    fn windows_and_resets() {
        let t0 = 1_700_000_000_000i64;
        let m = 60_000i64;
        let x = vec![s("org-x", 0, Some(0), Some(90)), s("org-x", 30, Some(10), Some(95)), s("org-x", 60, Some(20), Some(2)), s("org-x", 90, Some(40), Some(5))];
        let later = t0 + 90 * m;
        // Signed out two minutes after the last sample: nothing was used after it.
        let out2 = [signed_in(-1, "acct-x"), LoginEvent { date: later + 2 * m, kind: LoginKind::SignedOut { from: None } }];
        let u = account_usage(&x, &out2, &[], later + 86_400_000).remove("acct-x").unwrap();
        assert_eq!(u.five_hour, 40);
        assert_eq!(u.five_hour_resets_by, Some(t0 + 30 * m + FIVE_HOURS));
        assert_eq!(u.week_anchor, Some(t0 + 60 * m));
        assert_eq!(u.five_hour_now(later + m), Some(UsageFigure::new(40)));
        assert_eq!(u.five_hour_now(later + 6 * 3_600_000), Some(UsageFigure::new(0)));
        assert_eq!(u.seven_day_now(later + 86_400_000), Some(UsageFigure::new(5)));
        assert_eq!(u.seven_day_now(t0 + 60 * m + WEEK + 1), Some(UsageFigure::new(0)));
        assert_eq!(u.week_reset(later), Some(t0 + 60 * m + WEEK));

        // Still signed in after the sample: the sample is a floor, and once its window closed it is not known.
        let using = account_usage(&x, &[signed_in(-1, "acct-x")], &[], later + 270 * m).remove("acct-x").unwrap();
        assert_eq!(using.five_hour_now(later + 60 * m), Some(UsageFigure { percent: 40, at_least: true, limit_reached: false }));
        assert_eq!(using.five_hour_now(later + 270 * m), None);
        assert_eq!(using.seven_day_now(later + 60 * m).unwrap().text(), "5%+");
        let earlier = account_usage(&x, &[signed_in(-1, "acct-x")], &[], later + 180 * m).remove("acct-x").unwrap();
        assert_eq!(earlier.five_hour_now(later + 270 * m), Some(UsageFigure::new(0)));
        assert_eq!(earlier.five_hour_now(later + 481 * m), Some(UsageFigure::new(0)));
    }

    #[test]
    fn limit_hits_from_transcripts() {
        let t0 = 1_700_000_000_000i64;
        let m = 60_000i64;
        let x = vec![s("org-x", 0, Some(0), Some(90)), s("org-x", 90, Some(40), Some(5))];
        let events = vec![signed_in(-1, "acct-x"), LoginEvent { date: t0 + 100 * m, kind: LoginKind::SignedOut { from: None } }, signed_in(300, "acct-y")];
        let hits = vec![
            LimitHit { kind: "five_hour".into(), at: t0 + 95 * m, resets_at: t0 + 210 * m },
            LimitHit { kind: "seven_day".into(), at: t0 + 310 * m, resets_at: t0 + 3 * 86_400_000 },
        ];
        let map = account_usage(&x, &events, &hits, t0 + 150 * m);
        let (hx, hy) = (&map["acct-x"], &map["acct-y"]);
        assert!(hx.five_hour_now(t0 + 180 * m).unwrap().limit_reached);
        assert_eq!(hx.five_hour_reset(t0 + 180 * m), Some(t0 + 210 * m));
        assert_eq!(auto_switch::reason(hx, 95, t0 + 180 * m).as_deref(), Some("it hit its 5-hour limit"));
        assert!(hy.seven_day_now(t0 + 86_400_000).unwrap().limit_reached && hy.sampled_at.is_none());
        assert_eq!(hy.week_reset(t0 + 4 * 86_400_000), Some(t0 + 10 * 86_400_000));
        assert!(is_current(hy, &events, t0 + 86_400_000));

        let dir = std::env::temp_dir().join(format!("relay-hits-{}", uuid::Uuid::new_v4()));
        let paths = Paths::under(&dir);
        let file = paths.projects_root.join("-p").join("a.jsonl");
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        let now = now_ms();
        let stamp = |ms: i64| chrono::DateTime::<chrono::Utc>::from_timestamp_millis(ms).unwrap().to_rfc3339_opts(chrono::SecondsFormat::Millis, true);
        let reset = (now + 3_600_000) / 1000;
        let quota = format!(r#"{{"type":"assistant","timestamp":"{}","quotaLimits":{{"status":"rejected","resetsAt":{reset},"rateLimitType":"five_hour"}},"error":"rate_limit"}}"#, stamp(now - 600_000));
        let quoted = r#"{"type":"user","message":{"content":"say \"status\":\"rejected\" here"}}"#;
        fs::write(&file, format!("{{\"type\":\"user\"}}\n{quota}\n{quota}\n{quoted}\n")).unwrap();
        let first = limit_hits::scan(&paths, now);
        assert_eq!(first.len(), 1);
        assert_eq!((first[0].kind.as_str(), first[0].resets_at), ("five_hour", reset * 1000));
        let weekly = format!(r#"{{"type":"assistant","timestamp":"{}","apiErrorParams":{{"rate_limit_info":{{"status":"rejected","resetsAt":{},"rateLimitType":"seven_day"}}}}}}"#, stamp(now), reset + 86_400);
        let mut f = fs::OpenOptions::new().append(true).open(&file).unwrap();
        use std::io::Write;
        write!(f, "{weekly}\n{{\"type\":\"assistant\",\"timestamp\":\"x\",\"quotaLimits\":{{\"status\":\"rej").unwrap();
        let second = limit_hits::scan(&paths, now);
        assert_eq!(second.len(), 2);
        assert_eq!(second[1].kind, "seven_day");
        write!(f, "ected\",\"resetsAt\":{},\"rateLimitType\":\"five_hour\"}}}}\n", reset + 7200).unwrap();
        assert_eq!(limit_hits::scan(&paths, now).len(), 2, "a line finished later is read whole once");
        let _ = fs::remove_dir_all(&dir);
    }

    fn cand(id: &str, fh: i64, sd: i64) -> Candidate {
        Candidate {
            account_id: id.into(),
            usage: Some(AccountUsage {
                account_id: id.into(), org: Some("o".into()), sampled_at: Some(now_ms()), five_hour: fh, seven_day: Some(sd),
                five_hour_resets_by: None, week_anchor: None, five_hour_hit_resets: None, week_hit_resets: None, last_used: None,
            }),
        }
    }

    #[test]
    fn auto_switch_rules() {
        let now = now_ms();
        assert!(reason(cand("a", 10, 96).usage.as_ref().unwrap(), 95, now).unwrap().contains("weekly"));
        assert!(reason(cand("a", 96, 10).usage.as_ref().unwrap(), 95, now).unwrap().contains("5-hour"));
        assert!(reason(cand("a", 94, 94).usage.as_ref().unwrap(), 95, now).is_none());
        let list = vec![cand("b", 0, 60), cand("c", 99, 10), cand("d", 20, 30), Candidate { account_id: "e".into(), usage: None }];
        assert_eq!(pick(&list, 95, now).unwrap().account_id, "d");
        let list = vec![cand("c", 99, 10), Candidate { account_id: "e".into(), usage: None }];
        assert_eq!(pick(&list, 95, now).unwrap().account_id, "e");
        assert!(pick(&[cand("c", 99, 10)], 95, now).is_none());
    }

    #[test]
    fn mid_turn() {
        let dir = std::env::temp_dir().join(format!("relay-turns-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(dir.join("proj")).unwrap();
        let turn = |name: &str, lines: &[&str]| {
            let p = dir.join("proj").join(format!("{name}.jsonl"));
            fs::write(&p, lines.join("\n") + "\n").unwrap();
            activity::ends_mid_turn(&p)
        };
        let prompt = r#"{"type":"user","message":{"role":"user","content":"do it"}}"#;
        let tool_use = r#"{"type":"assistant","message":{"stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash"}]}}"#;
        let tool_result = r#"{"type":"user","message":{"content":[{"type":"tool_result","content":"ok"}]}}"#;
        let done = r#"{"type":"assistant","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"done"}]}}"#;
        let limit = r#"{"type":"assistant","error":"rate_limit","isApiErrorMessage":true,"message":{"stop_reason":"stop_sequence","content":[]}}"#;
        let interrupted = r#"{"type":"user","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}"#;
        let summary = r#"{"type":"system","subtype":"stop_hook_summary"}"#;
        assert!(turn("a", &[prompt]) && turn("b", &[prompt, tool_use]) && turn("c", &[prompt, tool_use, tool_result]));
        assert!(!turn("d", &[prompt, tool_use, tool_result, done, summary]) && !turn("e", &[prompt, limit]) && !turn("f", &[prompt, tool_use, interrupted]));
        let paths = Paths { projects_root: dir.clone(), ..Paths::under(&dir) };
        let ids: HashSet<String> = ["b", "d", "zzz"].iter().map(|s| s.to_string()).collect();
        let busy = activity::busy_transcripts(&paths, &ids, 1_800_000, now_ms());
        assert_eq!(busy, ["b".to_string()].into_iter().collect());
        let now = now_ms();
        crate::util::set_mtime(&dir.join("proj").join("d.jsonl"), now - 2 * 3_600_000).unwrap();
        let recent = activity::recent_transcripts(&paths, now - 3 * 3_600_000);
        let ids: HashSet<String> = ["b", "c", "d", "zzz"].iter().map(|s| s.to_string()).collect();
        let st = activity::stats(&recent, &ids, 1_800_000, now - 3 * 3_600_000, now);
        let set = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<HashSet<String>>();
        assert_eq!((st.working, st.last_hour, st.today), (set(&["b", "c"]), set(&["b", "c"]), set(&["b", "c", "d"])));
        let _ = fs::remove_dir_all(&dir);
    }
}
