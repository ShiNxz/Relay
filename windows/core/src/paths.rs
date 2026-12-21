//! Where the Claude desktop app keeps its files, and where Relay keeps its own.
//! Environment overrides point everything at a copy of the data for testing:
//! CLAUDE_HELPER_SESSIONS_ROOT, CLAUDE_HELPER_CLAUDE_DIR, CLAUDE_HELPER_PROJECTS_ROOT,
//! CLAUDE_HELPER_DATA_DIR, CLAUDE_HELPER_CLAUDE_LOG.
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
}

fn home() -> PathBuf {
    dirs::home_dir().unwrap_or_else(|| PathBuf::from("."))
}

/// The folder the installed Claude app uses, found once and then kept, so every check agrees on it.
/// ~/Library/Application Support/Claude on macOS, ~/.config/Claude on Linux. On Windows see
/// `windows_claude_dirs`.
pub fn default_claude_dir() -> PathBuf {
    static DIR: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();
    DIR.get_or_init(|| {
        let roaming = dirs::config_dir().unwrap_or_else(home).join("Claude");
        if !cfg!(windows) {
            return roaming;
        }
        let local = std::env::var_os("LOCALAPPDATA").map(PathBuf::from).or_else(dirs::data_local_dir);
        pick_claude_dir(&windows_claude_dirs(&roaming, local.as_deref()), &roaming)
    })
    .clone()
}

/// Where Claude for Windows may keep its data, packaged (MSIX) installs first. The MSIX app (the current
/// installer, the Store and WinGet) writes what would go to %APPDATA%\Claude to its own package folder,
/// %LOCALAPPDATA%\Packages\Claude_<publisher>\LocalCache\Roaming\Claude. The older installer
/// (%LOCALAPPDATA%\AnthropicClaude) uses %APPDATA%\Claude itself.
pub fn windows_claude_dirs(roaming: &Path, local_app_data: Option<&Path>) -> Vec<PathBuf> {
    let mut out = Vec::new();
    if let Some(packages) = local_app_data.map(|l| l.join("Packages")) {
        let mut pkgs: Vec<PathBuf> = fs::read_dir(&packages)
            .map(|rd| rd.filter_map(|e| e.ok()).map(|e| e.path()).collect())
            .unwrap_or_default();
        pkgs.retain(|p| p.file_name().map(|n| n.to_string_lossy().starts_with("Claude_")).unwrap_or(false));
        pkgs.sort();
        for p in pkgs {
            out.push(p.join("LocalCache").join("Roaming").join("Claude"));
        }
    }
    out.push(roaming.to_path_buf());
    out
}

/// The folder whose config.json Claude wrote last; Claude rewrites it on every sign-in and token refresh,
/// so a leftover folder from an earlier install loses. With no config.json anywhere, the first folder that
/// exists, else `fallback`.
pub fn pick_claude_dir(candidates: &[PathBuf], fallback: &Path) -> PathBuf {
    let newest = candidates
        .iter()
        .filter_map(|d| {
            let m = fs::metadata(d.join("config.json")).ok()?;
            Some((m.modified().ok().map(crate::util::to_ms).unwrap_or(0), d))
        })
        .max_by_key(|(t, _)| *t);
    if let Some((_, d)) = newest {
        return d.clone();
    }
    candidates.iter().find(|d| d.is_dir()).cloned().unwrap_or_else(|| fallback.to_path_buf())
}

/// True when `dir` is inside a packaged (MSIX) app's data folder.
pub fn is_packaged_dir(dir: &Path) -> bool {
    dir.components().any(|c| c.as_os_str().to_string_lossy().eq_ignore_ascii_case("LocalCache"))
        && dir.to_string_lossy().to_ascii_lowercase().contains("packages")
}

fn default_log(claude_dir: &Path) -> PathBuf {
    if cfg!(target_os = "macos") {
        home().join("Library/Logs/Claude/main.log")
    } else {
        claude_dir.join("logs").join("main.log")
    }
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

    #[test]
    fn packaged_install_is_found_and_preferred_when_newer() {
        let base = temp();
        let roaming = base.join("Roaming").join("Claude");
        let local = base.join("Local");
        fs::create_dir_all(local.join("Packages").join("Microsoft.Something_abc")).unwrap();
        let pkg = local.join("Packages").join("Claude_pzs8sxrjxfjjc").join("LocalCache").join("Roaming").join("Claude");

        // Only the classic folder: it wins.
        config_at(&roaming, 1_000);
        let dirs = windows_claude_dirs(&roaming, Some(&local));
        assert_eq!(dirs.last(), Some(&roaming));
        assert_eq!(pick_claude_dir(&dirs, &roaming), roaming);

        // A packaged install whose config.json is newer wins over a leftover classic folder.
        config_at(&pkg, 2_000);
        let dirs = windows_claude_dirs(&roaming, Some(&local));
        assert_eq!(dirs, vec![pkg.clone(), roaming.clone()], "only the Claude package, then the classic folder");
        assert_eq!(pick_claude_dir(&dirs, &roaming), pkg);
        assert!(is_packaged_dir(&pkg));
        assert!(!is_packaged_dir(&roaming));

        // The classic folder used more recently wins back.
        config_at(&roaming, 3_000);
        assert_eq!(pick_claude_dir(&dirs, &roaming), roaming);
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn without_any_config_the_first_existing_folder_or_the_fallback() {
        let base = temp();
        let roaming = base.join("Roaming").join("Claude");
        let local = base.join("Local");
        assert_eq!(pick_claude_dir(&windows_claude_dirs(&roaming, Some(&local)), &roaming), roaming);
        let pkg = local.join("Packages").join("Claude_x").join("LocalCache").join("Roaming").join("Claude");
        fs::create_dir_all(&pkg).unwrap();
        assert_eq!(pick_claude_dir(&windows_claude_dirs(&roaming, Some(&local)), &roaming), pkg);
        fs::remove_dir_all(&base).unwrap();
    }
}
