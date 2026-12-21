// The tray panel: who is signed in, their usage, what their chats are doing, and quick actions.
// Actions go through tray_action, which closes the panel and runs the tray menu item of the same id.
"use strict";

const invoke = (cmd, args) => window.__TAURI__.core.invoke(cmd, args || {});
const listen = (event, cb) => window.__TAURI__.event.listen(event, cb);
const $panel = document.getElementById("panel");

let state = null;
let menuOpen = false;
let lastHeight = 0;

function esc(s) {
  return String(s == null ? "" : s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
}

/** "15:14" today, "Sat 23:19" within a week either way, otherwise "7 Nov". */
function when(ms) {
  const d = new Date(ms), now = new Date();
  if (d.toDateString() === now.toDateString()) return d.toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit" });
  if (Math.abs(ms - Date.now()) < 6.5 * 864e5) return d.toLocaleString(undefined, { weekday: "short", hour: "2-digit", minute: "2-digit" });
  return d.toLocaleDateString(undefined, { day: "numeric", month: "short" });
}

const ICON = {
  window: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.3"><rect x="1.5" y="2.5" width="13" height="11" rx="2"/><path d="M1.5 5.5h13"/></svg>',
  more: '<svg viewBox="0 0 16 16" fill="currentColor"><circle cx="3.5" cy="8" r="1.3"/><circle cx="8" cy="8" r="1.3"/><circle cx="12.5" cy="8" r="1.3"/></svg>',
  open: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.3"><rect x="2" y="2" width="12" height="12" rx="2.5"/><path d="M6.5 9.5l3.5-3.5M7 6h3v3"/></svg>',
  chats: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linejoin="round"><path d="M3 4.5h9a1.5 1.5 0 0 1 1.5 1.5v5A1.5 1.5 0 0 1 12 12.5H7l-3 2.5v-2.5H3A1.5 1.5 0 0 1 1.5 11V6A1.5 1.5 0 0 1 3 4.5z"/><path d="M13.5 7.5H17A1.5 1.5 0 0 1 18.5 9v4.5A1.5 1.5 0 0 1 17 15h-1v2.5L13 15H9.5a1.5 1.5 0 0 1-1.5-1.5"/></svg>',
  search: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"><circle cx="8.5" cy="8.5" r="5.5"/><path d="M12.5 12.5l5 5"/></svg>',
  sync: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M16.5 8A6.5 6.5 0 0 0 4.6 5.5L3 7.5"/><path d="M3 3.5v4h4"/><path d="M3.5 12a6.5 6.5 0 0 0 11.9 2.5l1.6-2"/><path d="M17 16.5v-4h-4"/></svg>',
  people: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round"><circle cx="7.5" cy="7" r="3"/><path d="M2 16.5c.6-2.9 2.8-4.5 5.5-4.5s4.9 1.6 5.5 4.5"/><circle cx="14" cy="6.5" r="2.4"/><path d="M14.5 11.2c2 .3 3.3 1.7 3.6 3.8"/></svg>',
  down: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round"><circle cx="8" cy="8" r="6.5"/><path d="M8 4.5v6M5.5 8.5L8 11l2.5-2.5"/></svg>',
};

const HUES = [210, 29, 130, 274, 342, 180, 47, 241];

/** Same color per account, and none shared among the first eight: by the account's place among all ids. */
function avatar(a, size) {
  const ids = state.accounts.map((x) => x.id).sort();
  const h = HUES[Math.max(0, ids.indexOf(a.id)) % HUES.length];
  const initial = ((a.title || "").match(/\p{L}/u) || ["?"])[0].toUpperCase();
  return '<div class="avatar" style="--h:' + h + ";width:" + size + "px;height:" + size + "px;font-size:" + Math.round(size * 0.45) + 'px">' + esc(initial) + "</div>";
}

function color(f) {
  if (!f) return "var(--text-3)";
  if (f.limitReached || f.percent >= 90) return "var(--red)";
  return f.percent >= 70 ? "var(--orange)" : "var(--green-dot)";
}

function usageCard(label, f, reset) {
  const soon = reset && reset > Date.now();
  const cap = f && f.limitReached ? "limit reached, resets " + (soon ? when(reset) : "soon")
    : !f ? "not known right now"
    : soon ? "resets by " + when(reset) : "no window open";
  const p = f ? Math.max(0, Math.min(100, f.percent)) : 0;
  const value = f
    ? '<div class="u-value' + (f.limitReached ? " reached" : "") + '"><span class="u-num">' + p + '</span><span class="u-unit">%' + (f.atLeast && !f.limitReached ? "+" : "") + "</span></div>"
    : '<div class="u-value unknown"><span class="u-num">?</span></div>';
  return '<div class="p-card u-card"><div class="p-label">' + label + "</div>" + value
    + '<div class="u-bar">' + (f ? '<div style="width:' + (p > 0 ? Math.max(p, 2) : 0) + "%;background:" + color(f) + '"></div>' : "") + "</div>"
    + '<div class="u-cap' + (f && f.limitReached ? " reached" : "") + '">' + esc(cap) + "</div></div>";
}

function tile(value, label, live) {
  return '<div class="p-card s-tile"><div class="s-num">' + value + (live ? '<span class="live"></span>' : "") + '</div><div class="s-lab">' + label + "</div></div>";
}

function summary(u) {
  if (!u) return "No usage known";
  const t = (f) => (f ? f.text : "?");
  if (u.week && u.week.limitReached) return "weekly limit until " + (u.weekResetsAt ? when(u.weekResetsAt) : "reset");
  if (u.fiveHour && u.fiveHour.limitReached) return "5h limit until " + (u.fiveHourResetsAt ? when(u.fiveHourResetsAt) : "reset");
  return "5h " + t(u.fiveHour) + (u.hasWeek || u.week ? " \u00b7 wk " + t(u.week) : "");
}

function render() {
  const s = state;
  const me = s.accounts.find((a) => a.isActive);
  const others = s.accounts.filter((a) => !a.isActive);
  let h = "";

  // Header
  h += '<header class="p-head">';
  if (me) {
    const sub = [me.nickname, s.claudeRunning ? "Claude is running" : "Claude is closed"].filter(Boolean).join(" \u00b7 ");
    h += avatar(me, 36) + '<div class="p-who"><div class="p-name" title="' + esc(me.title) + '">' + esc(me.title) + '</div><div class="p-sub"><span class="p-dot' + (s.claudeRunning ? " on" : "") + '"></span>' + esc(sub) + "</div></div>";
  } else {
    h += '<div class="p-who"><div class="p-name">Relay</div><div class="p-sub">Claude is signed out</div></div>';
  }
  h += '<button class="icon-btn" data-act="open" title="Open Relay">' + ICON.window + "</button>";
  h += '<button class="icon-btn" data-menu="1" title="More" aria-haspopup="menu" aria-expanded="' + menuOpen + '">' + ICON.more + "</button></header>";

  if (menuOpen) {
    h += '<div class="p-menu" role="menu">'
      + '<button data-act="search">Search Chats</button><button data-act="sync">Sync Chats</button><button data-act="accounts">Manage Accounts...</button><hr>'
      + "<button disabled>" + esc(s.index.status) + "</button>"
      + (s.index.running ? '<button data-cmd="cancel_index">Stop Indexing</button>' : '<button data-cmd="index_now">Update Search Index</button>') + "<hr>"
      + '<button data-act="update-check"' + (s.update.checking ? " disabled" : "") + ">" + (s.update.checking ? "Checking for Updates..." : "Check for Updates") + "</button>"
      + '<button data-act="quit">Quit Relay</button></div>';
  }

  // Banners
  if (s.switching) {
    h += '<div class="p-banner"><span class="live"></span><span class="grow">Switching: ' + esc(s.steps[s.steps.length - 1] || "starting") + "</span></div>";
  }
  if (s.update.available) {
    h += '<div class="p-banner">' + ICON.down.replace("<svg", '<svg width="16" height="16" style="color:var(--accent)"') + '<span class="grow">Relay ' + esc(s.update.version) + ' is available</span><button class="btn primary" data-act="update">Install</button></div>';
  }

  // Usage
  if (me && me.usage) {
    const u = me.usage;
    h += '<div class="p-row" title="From Claude\'s own records: the usage Claude samples when it starts, and every limit a chat hit, with its exact reset time. + means the account was used after the last sample. ? means not known right now.">'
      + usageCard("5-hour", u.fiveHour, u.fiveHourResetsAt)
      + (u.hasWeek || u.week ? usageCard("Week", u.week, u.weekResetsAt) : "") + "</div>";
  } else if (me) {
    h += '<div class="p-note">No usage known yet. Claude samples it when it starts, and limits show as soon as a chat hits one.</div>';
  }

  // Chats
  const c = s.chatStats;
  if (c) {
    h += '<div class="p-row" title="Chats of the signed-in account: answering or running a tool now, and written to in the last hour and since midnight.">'
      + tile(c.working.length, "working now", c.working.length > 0) + tile(c.lastHour, "last hour") + tile(c.today, "today") + "</div>";
    if (c.working.length) {
      h += '<div class="p-sec"><div class="p-sec-head"><span class="p-label">Working now</span></div>';
      for (const w of c.working.slice(0, 5)) {
        h += '<button class="chat-row" data-act="chat:' + esc(w.sessionId) + '" title="Open in Claude"><span class="live"></span><span class="t">' + esc(w.title || "Untitled chat") + "</span>" + ICON.open + "</button>";
      }
      if (c.working.length > 5) h += '<div class="p-note">and ' + (c.working.length - 5) + " more</div>";
      h += "</div>";
    }
  }

  // Accounts
  if (others.length || !me) {
    const auto = s.autoSwitch;
    h += '<div class="p-sec"><div class="p-sec-head"><span class="p-label">Switch account</span>' + (auto.enabled ? '<span class="chip">Auto at ' + auto.threshold + "%</span>" : "") + "</div>";
    if (auto.enabled && auto.status) h += '<div class="p-note">' + esc(auto.status) + "</div>";
    for (const a of others) {
      const canSwitch = a.profile && !a.profile.needsLogin;
      const sub = canSwitch ? summary(a.usage) : a.profile ? "Saved login expired: log in again" : "Not saved yet: log in once to save it";
      h += '<div class="acct-row">' + avatar(a, 26) + '<div class="who"><div class="n">' + esc(a.title)
        + (auto.enabled && auto.nextAccountId === a.id ? '<span class="next">next</span>' : "") + '</div><div class="u">' + esc(sub) + "</div></div>"
        + '<button class="btn" data-act="acct:' + esc(a.id) + '"' + (s.switching ? " disabled" : "") + ">" + (canSwitch ? "Switch" : "Log In") + "</button></div>";
    }
    if (!others.length) h += '<div class="p-note">Only one account so far. Add another from Manage Accounts.</div>';
    h += "</div>";
  }

  // Quick actions
  h += '<div class="p-row">'
    + '<button class="a-tile" data-act="sessions">' + ICON.chats + "Chats</button>"
    + '<button class="a-tile" data-act="search">' + ICON.search + "Search</button>"
    + '<button class="a-tile" data-act="sync">' + ICON.sync + "Sync</button>"
    + '<button class="a-tile" data-act="accounts">' + ICON.people + "Accounts</button></div>";

  $panel.innerHTML = h;
  fit();
}

/** Size the window to the panel. */
function fit() {
  requestAnimationFrame(() => {
    const height = Math.ceil($panel.getBoundingClientRect().height);
    if (height !== lastHeight) {
      lastHeight = height;
      invoke("tray_fit", { height }).catch(() => {});
    }
  });
}

async function refresh() {
  try {
    state = await invoke("get_state");
    render();
  } catch (e) {
    $panel.innerHTML = '<div class="p-note">Could not read Relay\'s state: ' + esc(e) + "</div>";
  }
}

$panel.addEventListener("click", (ev) => {
  const b = ev.target.closest("button");
  if (!b || b.disabled) {
    if (menuOpen && !ev.target.closest(".p-menu")) { menuOpen = false; render(); }
    return;
  }
  if (b.dataset.menu) { menuOpen = !menuOpen; render(); return; }
  if (b.dataset.cmd) { menuOpen = false; invoke(b.dataset.cmd).then(refresh, refresh); return; }
  if (b.dataset.act) { menuOpen = false; invoke("tray_action", { id: b.dataset.act }).catch(() => {}); }
});

document.addEventListener("keydown", (ev) => {
  if (ev.key !== "Escape") return;
  if (menuOpen) { menuOpen = false; render(); } else { invoke("tray_action", { id: "hide" }).catch(() => {}); }
});

listen("relay://state", () => refresh());
listen("relay://tray-shown", () => { menuOpen = false; refresh(); });
refresh();
