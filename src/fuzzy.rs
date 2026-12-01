use crate::reminder::parse_reminder_input;
use crate::store::{summarize_snapshot, LayoutSnapshot};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PaletteAction {
    RestoreLayout(String),
    SaveDirect(String),
    SaveInteractive,
    DeleteDirect(String),
    AddReminder(String),
    OpenSettings,
    ToggleMenuIcon,
    OpenConfig,
    Reload,
    QuitApp,
    Noop,
}

#[derive(Debug, Clone)]
pub struct PaletteRow {
    pub title: String,
    pub subtitle: String,
    pub badge: String,
    pub app_path: Option<String>,
    pub action: PaletteAction,
    pub score: i64,
}

pub fn fuzzy_score(query: &str, candidate: &str) -> Option<i64> {
    if query.is_empty() {
        return Some(0);
    }
    let q_low = query.to_lowercase();
    let cand_low = candidate.to_lowercase();
    let q_chars: Vec<char> = q_low.chars().collect();
    let c_chars: Vec<char> = candidate.chars().collect();
    let c_low: Vec<char> = cand_low.chars().collect();

    let mut qi = 0usize;
    let mut score = if cand_low == q_low {
        260i64
    } else if cand_low.starts_with(&q_low) {
        140i64
    } else {
        0i64
    };
    let mut streak = 0i64;

    for (ci, &ch) in c_low.iter().enumerate() {
        if qi < q_chars.len() && ch == q_chars[qi] {
            let mut bonus = 14i64;
            if ci == 0 {
                bonus += 85;
            } else {
                let prev = c_chars[ci - 1];
                if prev == ' ' || prev == '-' || prev == '_' || prev == '·' {
                    bonus += 38;
                }
            }
            if streak > 0 {
                bonus += 32 * streak;
            }
            score += bonus;
            streak += 1;
            qi += 1;
        } else {
            streak = 0;
            score -= 1;
        }
    }

    if qi == q_chars.len() {
        Some(score)
    } else {
        None
    }
}

pub fn build_palette_rows(layouts: &[LayoutSnapshot], raw_query: &str, menu_visible: bool) -> Vec<PaletteRow> {
    let q = raw_query.trim();
    let ql = q.to_lowercase();

    // 0. Quick Reminder (`r` / `r <text>` / `remind <text>`)
    if ql == "r" || ql == "remind" || ql.starts_with("r ") || ql.starts_with("remind ") {
        let body = if ql == "r" || ql == "remind" {
            ""
        } else if let Some(rest) = strip_cmd_prefix(q, &["remind ", "r "]) {
            rest.trim()
        } else {
            ""
        };

        if body.is_empty() {
            return vec![PaletteRow {
                title: "Add to Apple Reminders…".into(),
                subtitle: "Type e.g. 'r 明天下午3点开会' · 'r 30分钟后拿快递' · 'r #工作 交周报' · 'r call Bob tomorrow 9am'".into(),
                badge: "EventKit".into(),
                app_path: None,
                action: PaletteAction::Noop,
                score: 1000,
            }];
        }

        let parsed = parse_reminder_input(body);
        let due_part = match &parsed.human_due {
            Some(d) => format!("Due: {} (Alarm ON)", d),
            None => "No due time".into(),
        };
        let list_part = match &parsed.list_name {
            Some(l) => format!("List: #{}", l),
            None => "Default List".into(),
        };
        return vec![PaletteRow {
            title: format!("+ Reminder: {}", parsed.title),
            subtitle: format!("{}  ·  {}  ·  Press \u{21a9} to save directly via EventKit", due_part, list_part),
            badge: "\u{21a9} Add".into(),
            app_path: None,
            action: PaletteAction::AddReminder(body.to_string()),
            score: 1000,
        }];
    }

    // 1. Direct `save <name>` or `s <name>` or `new <name>`
    if let Some(rest) = strip_cmd_prefix(q, &["save ", "new ", "s "]) {
        let name = rest.trim();
        if !name.is_empty() {
            return vec![PaletteRow {
                title: format!("Save / Overwrite Session \"{}\"", name),
                subtitle: "Press \u{21a9} to capture all Spaces & Z-order now (auto-backs up previous version)".into(),
                badge: "\u{21a9} Save".into(),
                app_path: None,
                action: PaletteAction::SaveDirect(name.to_string()),
                score: 1000,
            }];
        }
    }

    // 2. Direct `del <query>` or `rm <query>` or `d <query>`
    if ql == "del" || ql == "rm" || ql.starts_with("del ") || ql.starts_with("rm ") || ql.starts_with("d ") {
        let sub_q = if ql == "del" || ql == "rm" {
            ""
        } else if let Some(r) = strip_cmd_prefix(q, &["del ", "rm ", "d "]) {
            r.trim()
        } else {
            ""
        };
        let mut rows = Vec::new();
        for item in layouts {
            if let Some(sc) = fuzzy_score(sub_q, &item.name) {
                let badge = item
                    .slot
                    .map(|s| format!("Free Slot {}", s))
                    .unwrap_or_else(|| "\u{21a9} Delete".into());
                rows.push(PaletteRow {
                    title: format!("Delete Session \"{}\"", item.name),
                    subtitle: format!("{}  ·  Press \u{21a9} to remove snapshot", summarize_snapshot(item, true)),
                    badge,
                    app_path: primary_app_path(item),
                    action: PaletteAction::DeleteDirect(item.name.clone()),
                    score: sc,
                });
            }
        }
        if rows.is_empty() {
            rows.push(PaletteRow {
                title: format!("No session matching \"{}\"", sub_q),
                subtitle: "Type another name or Esc to cancel".into(),
                badge: "—".into(),
                app_path: None,
                action: PaletteAction::Noop,
                score: 0,
            });
        }
        return rows;
    }

    let mut rows = Vec::new();
    let mut exact_match = false;

    for item in layouts {
        if item.name.to_lowercase() == ql {
            exact_match = true;
        }
        let summary = summarize_snapshot(item, true);
        let slot_str = item.slot.map(|s| s.to_string()).unwrap_or_default();

        let best_score = if q.is_empty() {
            Some(200 - item.slot.unwrap_or(99) as i64)
        } else if slot_str == ql {
            Some(500)
        } else {
            let name_sc = fuzzy_score(q, &item.name);
            let sum_sc = fuzzy_score(q, &summary).map(|s| s - 30);
            match (name_sc, sum_sc) {
                (Some(a), Some(b)) => Some(a.max(b)),
                (Some(a), None) => Some(a),
                (None, Some(b)) => Some(b),
                (None, None) => None,
            }
        };

        if let Some(sc) = best_score {
            let badge = item
                .slot
                .map(|s| format!("\u{2303}\u{2325}\u{2318}{}", s))
                .unwrap_or_else(|| "\u{21a9}".into());
            rows.push(PaletteRow {
                title: item.name.clone(),
                subtitle: format!(
                    "{} windows · {}   |   \u{21a9} Attach · \u{2318}\u{21a9} Overwrite · \u{2325}\u{21a9} Delete",
                    item.windows.len(),
                    summary
                ),
                badge,
                app_path: primary_app_path(item),
                action: PaletteAction::RestoreLayout(item.name.clone()),
                score: sc,
            });
        }
    }

    rows.sort_by(|a, b| b.score.cmp(&a.score));

    // Offer 1-Enter instant creation when typing a new session name
    let reserved = ["save", "new", "reload", "config", "settings", "icon", "menu", "quit", "exit", "r", "remind"];
    if !q.is_empty() && !exact_match && !reserved.contains(&ql.as_str()) {
        rows.push(PaletteRow {
            title: format!("+ Save Current Desktop as \"{}\"", q),
            subtitle: "Press \u{21a9} to capture all Spaces & Z-order and auto-assign next slot".into(),
            badge: "\u{21a9} New".into(),
            app_path: None,
            action: PaletteAction::SaveDirect(q.to_string()),
            score: -10,
        });
    }

    if q.is_empty() || "save".contains(&ql) || "new".contains(&ql) {
        rows.push(PaletteRow {
            title: "+ Save / Preview Current Session…".into(),
            subtitle: "Tip: type \"save <name>\" or \"r <reminder>\" directly above".into(),
            badge: "\u{2303}\u{2325}\u{2318}S".into(),
            app_path: None,
            action: PaletteAction::SaveInteractive,
            score: -20,
        });
    }

    if q.is_empty() || "settings".contains(&ql) || "preferences".contains(&ql) || "shortcuts".contains(&ql) {
        rows.push(PaletteRow {
            title: "Settings & Shortcuts…".into(),
            subtitle: "Configure Launch at Login, Menu Bar Icon, Hotkeys, and Quick Launch".into(),
            badge: "\u{2318},".into(),
            app_path: None,
            action: PaletteAction::OpenSettings,
            score: -22,
        });
    }

    if q.is_empty() || "icon".contains(&ql) || "menu".contains(&ql) {
        rows.push(PaletteRow {
            title: if menu_visible {
                "Hide Menu Bar Icon (Stealth Mode)".into()
            } else {
                "Show Menu Bar Icon".into()
            },
            subtitle: "Toggle top-right macOS status bar icon visibility".into(),
            badge: "Toggle".into(),
            app_path: None,
            action: PaletteAction::ToggleMenuIcon,
            score: -25,
        });
    }

    if q.is_empty() || "config".contains(&ql) || "toml".contains(&ql) {
        rows.push(PaletteRow {
            title: "Edit Configuration (config.toml)".into(),
            subtitle: "Open ~/.config/spacemux/config.toml in your default editor".into(),
            badge: "TOML".into(),
            app_path: None,
            action: PaletteAction::OpenConfig,
            score: -30,
        });
    }

    if q.is_empty() || "reload".contains(&ql) {
        rows.push(PaletteRow {
            title: "Reload Configuration & Hotkeys".into(),
            subtitle: "Re-read config.toml and layouts.json immediately".into(),
            badge: "\u{2303}\u{2325}\u{2318}R".into(),
            app_path: None,
            action: PaletteAction::Reload,
            score: -35,
        });
    }

    if !q.is_empty() && ("quit".contains(&ql) || "exit".contains(&ql)) {
        rows.push(PaletteRow {
            title: "Quit Spacemux".into(),
            subtitle: "Stop background hotkey & desktop session engine".into(),
            badge: "\u{2318}Q".into(),
            app_path: None,
            action: PaletteAction::QuitApp,
            score: -40,
        });
    }

    rows
}

fn strip_cmd_prefix<'a>(input: &'a str, prefixes: &[&str]) -> Option<&'a str> {
    let low = input.to_lowercase();
    for p in prefixes {
        if low.starts_with(p) {
            return Some(&input[p.len()..]);
        }
    }
    None
}

fn primary_app_path(snap: &LayoutSnapshot) -> Option<String> {
    snap.windows
        .iter()
        .find_map(|w| w.path.clone().filter(|p| !p.is_empty()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fuzzy_ranks_prefix_higher_than_scattered() {
        let s1 = fuzzy_score("foc", "Focus Coding").unwrap();
        let s2 = fuzzy_score("foc", "File On Cloud").unwrap();
        assert!(s1 > s2);
        assert!(fuzzy_score("xyz", "Focus Coding").is_none());
    }

    #[test]
    fn save_prefix_creates_direct_save_action() {
        let rows = build_palette_rows(&[], "save Research", false);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].action, PaletteAction::SaveDirect("Research".into()));
    }

    #[test]
    fn reminder_prefix_creates_live_reminder_action() {
        let rows = build_palette_rows(&[], "r 明天下午3点开会", true);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].action, PaletteAction::AddReminder("明天下午3点开会".into()));
        assert!(rows[0].title.contains("开会"));
    }
}
