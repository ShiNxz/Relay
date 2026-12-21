//! Where the Claude desktop app keeps its files, and where Relay keeps its own.
//! Environment overrides point everything at a copy of the data for testing:
//! CLAUDE_HELPER_SESSIONS_ROOT, CLAUDE_HELPER_CLAUDE_DIR, CLAUDE_HELPER_PROJECTS_ROOT,
//! CLAUDE_HELPER_DATA_DIR, CLAUDE_HELPER_CLAUDE_LOG, CLAUDE_HELPER_CLI_CONFIG.
use crate::util::{restrict, Result};
use std::fs;
use std::path::{Path, PathBuf};

#[derive(Clone, Debug)]
pub struct Paths {
    /// <Claude>/claude-code-sessions: one folder per account and organization with the sidebar entries.
    pub sessions_root: PathBuf,
    /// The Claude app's own folder (config.json, Cookies, plan-usage-history.json).
    pub claude_dir: PathBuf,
    /// ~/.claude/projects: Claude Code transcripts, only ever read.
    pub projects_root: PathBuf,
    /// Relay's own folder: saved logins, backups, search index.
    pub data_dir: PathBuf,
    /// Claude's main log, read only for sign-in and sign-out lines.
    pub claude_log: PathBuf,
    /// Claude Code's own settings (~/.claude.json), read only for the account and email it is logged in to.
    pub cli_config: PathBuf,
}

fn home() -> PathBuf {
    dirs::home_dir().unwrap_or_else(|| PathBuf::from("."))
}

fn local_app_data() -> Option<PathBuf> {
    std::env::var_os("LOCALAPPDATA").filter(|v| !v.is_empty()).map(PathBuf::from).or_else(dirs::data_local_dir)
}

fn roaming_claude_dir() -> PathBuf {
    dirs::config_dir().unwrap_or_else(home).join("Claude")
}

/// The folder the installed Claude app uses: ~/Library/Application Support/Claude on macOS, ~/.config/Claude
/// on Linux, and on Windows the best of `windows_claude_dirs`. Kept once found, and looked for again when its
/// config.json is gone, because Claude moves its data on some updates.
pub fn default_claude_dir() -> PathBuf {
    if !cfg!(windows) {
        return roaming_claude_dir();
    }
    static DIR: std::sync::Mutex<Option<PathBuf>> = std::sync::Mutex::new(None);
    let mut cached = DIR.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(d) = cached.as_ref().filter(|d| d.join("config.json").is_file()) {
        return d.clone();
    }
    let found = pick_claude_dir(&claude_dir_candidates(), &roaming_claude_dir());
    *cached = Some(found.clone());
    found
}

/// Every folder Relay considers for Claude's data on this system, best first.
pub fn claude_dir_candidates() -> Vec<PathBuf> {
    if cfg!(windows) {
        windows_claude_dirs(&roaming_claude_dir(), local_app_data().as_deref())
    } else {
        vec![roaming_claude_dir()]
    }
}

fn subdirs_named(parent: &Path, keep: impl Fn(&str) -> bool) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = fs::read_dir(parent)
        .map(|rd| rd.filter_map(|e| e.ok()).map(|e| e.path()).filter(|p| p.is_dir()).collect())
        .unwrap_or_default();
    out.retain(|p| p.file_name().map(|n| keep(&n.to_string_lossy())).unwrap_or(false));
    out.sort();
    out
}

/// Where Claude for Windows may keep its data, newest layout first:
/// - %LOCALAPPDATA%\Claude-Data\claude_<publisher>: the packaged app (the current installer, the Store and
///   WinGet) since it moved its data out of the package;
/// - %LOCALAPPDATA%\Packages\Claude_<publisher>\LocalCache\Roaming\Claude: the packaged app before that,
///   where Windows redirected its %APPDATA%;
/// - %APPDATA%\Claude: the older installer (%LOCALAPPDATA%\AnthropicClaude).
///
/// A folder Claude moved away from keeps only a `.user-data-left.<name>` marker.
pub fn windows_claude_dirs(roaming: &Path, local_app_data: Option<&Path>) -> Vec<PathBuf> {
    let mut out = Vec::new();
    if let Some(local) = local_app_data {
        out.extend(subdirs_named(&local.join("Claude-Data"), |n| n.to_ascii_lowercase().starts_with("claude_")));
        out.extend(
            subdirs_named(&local.join("Packages"), |n| n.starts_with("Claude_"))
                .into_iter()
                .map(|p| p.join("LocalCache").join("Roaming").join("Claude")),
        );
    }
    out.push(roaming.to_path_buf());
    out
}

/// True when Claude left a `.user-data-left.*` marker here after moving its data elsewhere.
pub fn is_moved_out(dir: &Path) -> bool {
    fs::read_dir(dir)
        .map(|rd| rd.filter_map(|e| e.ok()).any(|e| e.file_name().to_string_lossy().starts_with(".user-data-left")))
        .unwrap_or(false)
}

/// The folder whose config.json Claude wrote last (Claude rewrites it on every sign-in and token refresh),
/// the earlier candidate on a tie. Folders Claude moved away from never count. With no config.json
/// anywhere, the first such folder that exists, else `fallback`.
pub fn pick_claude_dir(candidates: &[PathBuf], fallback: &Path) -> PathBuf {
    let live: Vec<&PathBuf> = candidates.iter().filter(|d| !is_moved_out(d)).collect();
    let mut best: Option<(i64, &PathBuf)> = None;
    for d in &live {
        let Ok(m) = fs::metadata(d.join("config.json")) else { continue };
        let t = m.modified().ok().map(crate::util::to_ms).unwrap_or(0);
        if best.map(|(bt, _)| t > bt).unwrap_or(true) {
            best = Some((t, d));
        }
    }
    if let Some((_, d)) = best {
        return d.clone();
    }
    live.iter().find(|d| d.is_dir()).map(|d| (*d).clone()).unwrap_or_else(|| fallback.to_path_buf())
}

/// True when `dir` belongs to the packaged (MSIX) Claude: under %LOCALAPPDATA%\Claude-Data, or inside its
/// package folder.
pub fn is_packaged_dir(dir: &Path) -> bool {
    let has = |name: &str| dir.components().any(|c| c.as_os_str().to_string_lossy().eq_ignore_ascii_case(name));
    has("Claude-Data") || (has("LocalCache") && has("Packages"))
}

/// Claude's main log. On Windows it was in <data>\logs; newer versions write %LOCALAPPDATA%\Claude\Logs.
/// The one written last wins.
fn default_log(claude_dir: &Path) -> PathBuf {
    if cfg!(target_os = "macos") {
        return home().join("Library/Logs/Claude/main.log");
    }
    let own = claude_dir.join("logs").join("main.log");
    if !cfg!(windows) {
        return own;
    }
    let mut candidates = vec![own.clone()];
    if let Some(local) = local_app_data() {
        candidates.push(local.join("Claude").join("Logs").join("main.log"));
    }
    let mut best: Option<(i64, PathBuf)> = None;
    for p in candidates {
        let Ok(m) = fs::metadata(&p) else { continue };
        let t = m.modified().ok().map(crate::util::to_ms).unwrap_or(0);
        if best.as_ref().map(|(bt, _)| t > *bt).unwrap_or(true) {
            best = Some((t, p));
        }
    }
    best.map(|(_, p)| p).unwrap_or(own)
}

fn env_path(key: &str) -> Option<PathBuf> {
    std::env::var_os(key).filter(|v| !v.is_empty()).map(PathBuf::from)
}

impl Paths {
    pub fn standard() -> Paths {
        let claude_dir = env_path("CLAUDE_HELPER_CLAUDE_DIR").unwrap_or_else(default_claude_dir);
        let projects = env_path("CLAUDE_HELPER_PROJECTS_ROOT").unwrap_or_else(|| {
            env_path("CLAUDE_CONFIG_DIR").unwrap_or_else(|| home().join(".claude")).join("projects")
        });
        Paths {
            sessions_root: env_path("CLAUDE_HELPER_SESSIONS_ROOT").unwrap_or_else(|| claude_dir.join("claude-code-sessions")),
            claude_log: env_path("CLAUDE_HELPER_CLAUDE_LOG").unwrap_or_else(|| default_log(&claude_dir)),
            data_dir: env_path("CLAUDE_HELPER_DATA_DIR").unwrap_or_else(|| dirs::config_dir().unwrap_or_else(home).join("Relay")),
            projects_root: projects,
            cli_config: env_path("CLAUDE_HELPER_CLI_CONFIG").unwrap_or_else(|| {
                env_path("CLAUDE_CONFIG_DIR").unwrap_or_else(home).join(".claude.json")
            }),
            claude_dir,
        }
    }

    /// A self-contained set of folders under `base`, for tests.
    pub fn under(base: &Path) -> Paths {
        Paths {
            sessions_root: base.join("sessions"),
            claude_dir: base.join("claude"),
            projects_root: base.join("projects"),
            data_dir: base.join("data"),
            claude_log: base.join("logs").join("main.log"),
            cli_config: base.join("cli").join(".claude.json"),
        }
    }

    pub fn claude_config(&self) -> PathBuf {
        self.claude_dir.join("config.json")
    }

    /// Claude's cookie database. Newer Chromium keeps it in Network\Cookies.
    pub fn cookies(&self) -> PathBuf {
        let network = self.claude_dir.join("Network").join("Cookies");
        if network.exists() { network } else { self.claude_dir.join("Cookies") }
    }

    pub fn usage_history(&self) -> PathBuf {
        self.claude_dir.join("plan-usage-history.json")
    }

    pub fn profiles_dir(&self) -> PathBuf {
        self.data_dir.join("profiles")
    }

    pub fn backups_dir(&self) -> PathBuf {
        self.data_dir.join("backups")
    }

    pub fn index_db(&self) -> PathBuf {
        self.data_dir.join("index.sqlite")
    }

    pub fn settings_file(&self) -> PathBuf {
        self.data_dir.join("settings.json")
    }

    /// True when this is the folder the running Claude app uses, so Claude has to be closed before writing.
    pub fn is_live_claude_dir(&self) -> bool {
        same_path(&self.claude_dir, &default_claude_dir())
    }

    pub fn is_live_sessions_root(&self) -> bool {
        same_path(&self.sessions_root, &default_claude_dir().join("claude-code-sessions"))
    }

    pub fn ensure_data_dirs(&self) -> Result<()> {
        for d in [self.data_dir.clone(), self.backups_dir(), self.profiles_dir()] {
            fs::create_dir_all(&d)?;
            restrict(&d);
        }
        Ok(())
    }

    /// The account Claude was last signed in to. Reads only this key of config.json.
    pub fn active_account_id(&self) -> Option<String> {
        let data = fs::read(self.claude_config()).ok()?;
        let v: serde_json::Value = serde_json::from_slice(&data).ok()?;
        v.get("lastKnownAccountUuid")?.as_str().map(String::from)
    }
}

pub fn same_path(a: &Path, b: &Path) -> bool {
    match (fs::canonicalize(a), fs::canonicalize(b)) {
        (Ok(x), Ok(y)) => x == y,
        _ => a == b,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use filetime::{set_file_mtime, FileTime};

    fn temp() -> PathBuf {
        let d = std::env::temp_dir().join(format!("relay-paths-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&d).unwrap();
        d
    }

    fn config_at(dir: &Path, secs: i64) {
        fs::create_dir_all(dir).unwrap();
        fs::write(dir.join("config.json"), "{}").unwrap();
        set_file_mtime(dir.join("config.json"), FileTime::from_unix_time(secs, 0)).unwrap();
    }

    /// What Claude leaves behind when it moves its data: the folder with only a marker in it.
    fn moved_out(dir: &Path) {
        if dir.exists() {
            fs::remove_dir_all(dir).unwrap();
        }
        fs::create_dir_all(dir).unwrap();
        fs::write(dir.join(".user-data-left.claude_pzs8sxrjxfjjc"), "").unwrap();
    }

    struct Layout {
        base: PathBuf,
        roaming: PathBuf,
        local: PathBuf,
        package: PathBuf,
        data: PathBuf,
    }

    fn layout() -> Layout {
        let base = temp();
        let local = base.join("Local");
        fs::create_dir_all(local.join("Packages").join("Microsoft.Something_abc")).unwrap();
        fs::create_dir_all(local.join("Packages").join("Claude_pzs8sxrjxfjjc")).unwrap();
        Layout {
            roaming: base.join("Roaming").join("Claude"),
            package: local.join("Packages").join("Claude_pzs8sxrjxfjjc").join("LocalCache").join("Roaming").join("Claude"),
            data: local.join("Claude-Data").join("claude_pzs8sxrjxfjjc"),
            local,
            base,
        }
    }

    #[test]
    fn candidates_newest_layout_first() {
        let l = layout();
        fs::create_dir_all(&l.data).unwrap();
        fs::write(l.local.join("Claude-Data").join("README.txt"), "").unwrap();
        assert_eq!(windows_claude_dirs(&l.roaming, Some(&l.local)), vec![l.data.clone(), l.package.clone(), l.roaming.clone()]);
        assert!(is_packaged_dir(&l.data));
        assert!(is_packaged_dir(&l.package));
        assert!(!is_packaged_dir(&l.roaming));
        fs::remove_dir_all(&l.base).unwrap();
    }

    #[test]
    fn the_newest_config_wins_and_moved_out_folders_never_do() {
        let l = layout();
        let dirs = || windows_claude_dirs(&l.roaming, Some(&l.local));

        // Older installer only.
        config_at(&l.roaming, 1_000);
        assert_eq!(pick_claude_dir(&dirs(), &l.roaming), l.roaming);

        // Packaged app in its package folder, written after the leftover classic folder.
        config_at(&l.package, 2_000);
        assert_eq!(pick_claude_dir(&dirs(), &l.roaming), l.package);

        // Claude moved its data to Claude-Data and left markers behind, even next to a stale config.json.
        config_at(&l.data, 1_500);
        moved_out(&l.package);
        config_at(&l.package, 9_000);
        fs::write(l.package.join(".user-data-left.claude_pzs8sxrjxfjjc"), "").unwrap();
        moved_out(&l.roaming);
        assert_eq!(pick_claude_dir(&dirs(), &l.roaming), l.data);
        fs::remove_dir_all(&l.base).unwrap();
    }

    #[test]
    fn without_any_config_a_folder_that_was_not_moved_out() {
        let l = layout();
        let dirs = || windows_claude_dirs(&l.roaming, Some(&l.local));
        // The bug this guards against: old folders with only a marker were picked, so config.json was missing.
        moved_out(&l.package);
        moved_out(&l.roaming);
        fs::create_dir_all(&l.data).unwrap();
        assert_eq!(pick_claude_dir(&dirs(), &l.roaming), l.data);
        // Nothing usable at all: the fallback.
        fs::remove_dir_all(&l.data).unwrap();
        assert_eq!(pick_claude_dir(&dirs(), &l.roaming), l.roaming);
        fs::remove_dir_all(&l.base).unwrap();
    }
}
