use crate::reminder::parse_reminder_input;
use crate::store::{summarize_snapshot_i18n, LayoutSnapshot};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PaletteMode {
    Normal = 0,
    Reminder = 1,
    Delete = 2,
}

impl PaletteMode {
    pub fn from_c(v: i32) -> Self {
        match v {
            1 => Self::Reminder,
            2 => Self::Delete,
            _ => Self::Normal,
        }
    }
}

#[repr(i32)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PaletteIcon {
    Session = 0,
    Add = 1,
    Reminder = 2,
    Delete = 3,
    Settings = 4,
    Language = 5,
    Command = 6,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PaletteAction {
    RestoreLayout(String),
    SwitchPrevious,
    SaveDirect(String),
    SaveInteractive,
    DeleteDirect(String),
    AddReminder(String),
    OpenSettings,
    ToggleLanguage,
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
    pub icon: PaletteIcon,
    pub slot_num: u8,
    pub can_delete: bool,
    pub is_destructive: bool,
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

#[allow(dead_code)]
pub fn build_palette_rows(layouts: &[LayoutSnapshot], raw_query: &str, menu_visible: bool) -> Vec<PaletteRow> {
    build_palette_rows_for_mode(
        layouts,
        PaletteMode::Normal,
        raw_query,
        menu_visible,
        "\u{2303}\u{2325}\u{2318}",
        false,
    )
}

#[allow(dead_code)]
pub fn build_palette_rows_i18n(
    layouts: &[LayoutSnapshot],
    raw_query: &str,
    menu_visible: bool,
    slot_mods_pretty: &str,
    is_zh: bool,
) -> Vec<PaletteRow> {
    build_palette_rows_for_mode(
        layouts,
        PaletteMode::Normal,
        raw_query,
        menu_visible,
        slot_mods_pretty,
        is_zh,
    )
}

fn build_reminder_preview_row(body: &str, is_zh: bool) -> PaletteRow {
    let parsed = parse_reminder_input(body);
    let due_part = match &parsed.human_due {
        Some(d) => format!("\u{23f0} {}", d),
        None => {
            if is_zh {
                "\u{23f0} 不限时间".into()
            } else {
                "\u{23f0} No due time".into()
            }
        }
    };
    let list_part = match &parsed.list_name {
        Some(l) => format!("#{}", l),
        None => {
            if is_zh {
                "默认列表".into()
            } else {
                "Default List".into()
            }
        }
    };
    PaletteRow {
        title: parsed.title,
        subtitle: format!("{}  ·  {}", due_part, list_part),
        badge: "\u{21a9}".into(),
        icon: PaletteIcon::Reminder,
        slot_num: 0,
        can_delete: false,
        is_destructive: false,
        action: PaletteAction::AddReminder(body.to_string()),
        score: 1000,
    }
}

fn build_delete_rows(layouts: &[LayoutSnapshot], sub_q: &str, is_zh: bool) -> Vec<PaletteRow> {
    let mut rows = Vec::new();
    for item in layouts {
        if let Some(sc) = fuzzy_score(sub_q, &item.name) {
            let summary = summarize_snapshot_i18n(item, true, is_zh);
            rows.push(PaletteRow {
                title: item.name.clone(),
                subtitle: if is_zh {
                    format!("{} 个窗口 · {}", item.windows.len(), summary)
                } else {
                    format!("{} windows · {}", item.windows.len(), summary)
                },
                badge: "\u{21a9}".into(),
                icon: PaletteIcon::Delete,
                slot_num: item.slot.unwrap_or(0),
                can_delete: true,
                is_destructive: true,
                action: PaletteAction::DeleteDirect(item.name.clone()),
                score: sc,
            });
        }
    }
    if rows.is_empty() {
        rows.push(PaletteRow {
            title: if layouts.is_empty() {
                if is_zh {
                    "暂无已保存的桌面会话".into()
                } else {
                    "No saved sessions to delete".into()
                }
            } else if is_zh {
                format!("未找到匹配的会话「{}」", sub_q)
            } else {
                format!("No session matching \"{}\"", sub_q)
            },
            subtitle: if is_zh {
                "输入其他名称或按 Esc 关闭".into()
            } else {
                "Type another name or press Esc to close".into()
            },
            badge: "".into(),
            icon: PaletteIcon::Delete,
            slot_num: 0,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::Noop,
            score: 0,
        });
    }
    rows
}

pub fn build_palette_rows_for_mode(
    layouts: &[LayoutSnapshot],
    mode: PaletteMode,
    raw_query: &str,
    menu_visible: bool,
    slot_mods_pretty: &str,
    is_zh: bool,
) -> Vec<PaletteRow> {
    let q = raw_query.trim();
    let ql = q.to_lowercase();

    // Dedicated Reminder Mode (⌥⌘R): compact single-bar when empty, 1 live preview row when typing
    if mode == PaletteMode::Reminder {
        let body = strip_cmd_prefix(q, &["remind ", "r ", "提醒 "])
            .unwrap_or(q)
            .trim();
        if body.is_empty() {
            return Vec::new();
        }
        return vec![build_reminder_preview_row(body, is_zh)];
    }

    // Dedicated Delete Mode (⌃⌥⌘D)
    if mode == PaletteMode::Delete {
        let sub_q = strip_cmd_prefix(q, &["del ", "rm ", "d ", "删除 "])
            .unwrap_or(q)
            .trim();
        return build_delete_rows(layouts, sub_q, is_zh);
    }

    // Normal Mode (⌃⌥⌘W): power-user inline prefixes still work seamlessly
    if ql == "r"
        || ql == "remind"
        || ql == "提醒"
        || ql.starts_with("r ")
        || ql.starts_with("remind ")
        || ql.starts_with("提醒 ")
    {
        let body = if ql == "r" || ql == "remind" || ql == "提醒" {
            ""
        } else if let Some(rest) = strip_cmd_prefix(q, &["remind ", "r ", "提醒 "]) {
            rest.trim()
        } else {
            ""
        };
        if body.is_empty() {
            return vec![PaletteRow {
                title: if is_zh {
                    "添加到提醒事项…".into()
                } else {
                    "Add to Apple Reminders…".into()
                },
                subtitle: if is_zh {
                    "例：r 明天下午3点开会 #工作 · r 30分钟后拿快递".into()
                } else {
                    "e.g. r tomorrow 3pm sync #Work · r in 30m check oven".into()
                },
                badge: "".into(),
                icon: PaletteIcon::Reminder,
                slot_num: 0,
                can_delete: false,
                is_destructive: false,
                action: PaletteAction::Noop,
                score: 1000,
            }];
        }
        return vec![build_reminder_preview_row(body, is_zh)];
    }

    if ql == "last" || ql == "prev" || ql == "undo" || ql == "返回" || ql == "上一个" {
        return vec![PaletteRow {
            title: if is_zh {
                "切回上一个桌面状态（撤销上次切换）".into()
            } else {
                "Switch Back to Previous Desktop (Undo Last Attach)".into()
            },
            subtitle: if is_zh {
                "类似 tmux switch-client -l · 恢复上次切换前自动保存的桌面快照".into()
            } else {
                "Like tmux switch-client -l · restore the auto-captured pre-attach desktop".into()
            },
            badge: "\u{21a9}".into(),
            icon: PaletteIcon::Command,
            slot_num: 0,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::SwitchPrevious,
            score: 1000,
        }];
    }

    if let Some(rest) = strip_cmd_prefix(q, &["save ", "new ", "s ", "保存 ", "新建 "]) {
        let name = rest.trim();
        if !name.is_empty() {
            return vec![PaletteRow {
                title: if is_zh {
                    format!("保存当前桌面为「{}」", name)
                } else {
                    format!("Save Desktop as \"{}\"", name)
                },
                subtitle: if is_zh {
                    "捕获所有桌面空间与窗口层级（重名自动备份）".into()
                } else {
                    "Capture all Spaces & Z-order (auto-backs up existing)".into()
                },
                badge: "\u{21a9}".into(),
                icon: PaletteIcon::Add,
                slot_num: 0,
                can_delete: false,
                is_destructive: false,
                action: PaletteAction::SaveDirect(name.to_string()),
                score: 1000,
            }];
        }
    }

    if ql == "del"
        || ql == "rm"
        || ql == "删除"
        || ql.starts_with("del ")
        || ql.starts_with("rm ")
        || ql.starts_with("d ")
        || ql.starts_with("删除 ")
    {
        let sub_q = if ql == "del" || ql == "rm" || ql == "删除" {
            ""
        } else if let Some(r) = strip_cmd_prefix(q, &["del ", "rm ", "d ", "删除 "]) {
            r.trim()
        } else {
            ""
        };
        return build_delete_rows(layouts, sub_q, is_zh);
    }

    let mut rows = Vec::new();
    let mut exact_match = false;

    for item in layouts {
        if item.name.to_lowercase() == ql {
            exact_match = true;
        }
        let summary = summarize_snapshot_i18n(item, true, is_zh);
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
                .map(|s| format!("{}{}", slot_mods_pretty, s))
                .unwrap_or_else(|| "\u{21a9}".into());
            rows.push(PaletteRow {
                title: item.name.clone(),
                subtitle: if is_zh {
                    format!("{} 个窗口 · {}", item.windows.len(), summary)
                } else {
                    format!("{} windows · {}", item.windows.len(), summary)
                },
                badge,
                icon: PaletteIcon::Session,
                slot_num: item.slot.unwrap_or(0),
                can_delete: true,
                is_destructive: false,
                action: PaletteAction::RestoreLayout(item.name.clone()),
                score: sc,
            });
        }
    }

    rows.sort_by_key(|a| std::cmp::Reverse(a.score));

    // When query is empty: show ONLY saved sessions + 1 clean "Save Current Desktop" row!
    if q.is_empty() {
        rows.push(PaletteRow {
            title: if is_zh {
                "保存当前桌面为新会话…".into()
            } else {
                "Save Current Desktop Session…".into()
            },
            subtitle: if is_zh {
                "捕获所有桌面空间与窗口层级".into()
            } else {
                "Capture all Spaces & window Z-order".into()
            },
            badge: "\u{2303}\u{2325}\u{2318}S".into(),
            icon: PaletteIcon::Add,
            slot_num: 0,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::SaveInteractive,
            score: -20,
        });
        return rows;
    }

    // Non-empty query: offer 1-Enter instant creation + matching utility commands
    let reserved = [
        "save", "new", "reload", "config", "settings", "icon", "menu", "quit", "exit", "r",
        "remind", "lang", "language", "english", "chinese", "保存", "新建", "设置", "快捷键",
        "语言", "英文", "中文", "图标", "菜单", "重载", "刷新", "退出",
    ];
    if !exact_match && !reserved.contains(&ql.as_str()) {
        rows.push(PaletteRow {
            title: if is_zh {
                format!("保存当前桌面为「{}」", q)
            } else {
                format!("Save Current Desktop as \"{}\"", q)
            },
            subtitle: if is_zh {
                "按 \u{21a9} 捕获所有桌面空间与窗口层级，并自动分配槽位".into()
            } else {
                "Press \u{21a9} to capture all Spaces & Z-order and assign next slot".into()
            },
            badge: "\u{21a9}".into(),
            icon: PaletteIcon::Add,
            slot_num: 0,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::SaveDirect(q.to_string()),
            score: -10,
        });
    }

    if "save".contains(&ql) || "new".contains(&ql) || "保存".contains(&ql) || "新建".contains(&ql) {
        rows.push(PaletteRow {
            title: if is_zh {
                "保存当前桌面为新会话…".into()
            } else {
                "Save Current Desktop Session…".into()
            },
            subtitle: if is_zh {
                "捕获所有桌面空间与窗口层级".into()
            } else {
                "Capture all Spaces & window Z-order".into()
            },
            badge: "\u{2303}\u{2325}\u{2318}S".into(),
            icon: PaletteIcon::Add,
            slot_num: 0,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::SaveInteractive,
            score: -20,
        });
    }

    if "settings".contains(&ql)
        || "preferences".contains(&ql)
        || "shortcuts".contains(&ql)
        || "设置".contains(&ql)
        || "快捷键".contains(&ql)
    {
        rows.push(PaletteRow {
            title: if is_zh {
                "设置与快捷键…".into()
            } else {
                "Settings & Shortcuts…".into()
            },
            subtitle: if is_zh {
                "管理会话、开机自启、语言、快捷键与快捷启动".into()
            } else {
                "Manage sessions, Launch at Login, Language & Hotkeys".into()
            },
            badge: "\u{2318},".into(),
            icon: PaletteIcon::Settings,
            slot_num: 0,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::OpenSettings,
            score: -22,
        });
    }

    if "language".contains(&ql)
        || "english".contains(&ql)
        || "chinese".contains(&ql)
        || "语言".contains(&ql)
        || "英文".contains(&ql)
        || "中文".contains(&ql)
    {
        rows.push(PaletteRow {
            title: if is_zh {
                "切换界面语言为 English".into()
            } else {
                "Switch UI Language to 中文".into()
            },
            subtitle: if is_zh {
                "将菜单栏、设置与搜索面板切换为纯英文".into()
            } else {
                "Switch Menu Bar, Settings & Palette to Chinese".into()
            },
            badge: if is_zh { "EN".into() } else { "中文".into() },
            icon: PaletteIcon::Language,
            slot_num: 0,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::ToggleLanguage,
            score: -24,
        });
    }

    if "icon".contains(&ql) || "menu".contains(&ql) || "图标".contains(&ql) || "菜单".contains(&ql) {
        rows.push(PaletteRow {
            title: if is_zh {
                if menu_visible { "隐藏菜单栏图标".into() } else { "显示菜单栏图标".into() }
            } else if menu_visible {
                "Hide Menu Bar Icon".into()
            } else {
                "Show Menu Bar Icon".into()
            },
            subtitle: if is_zh {
                "切换顶部状态栏图标显示状态".into()
            } else {
                "Toggle top-right status bar icon".into()
            },
            badge: "".into(),
            icon: PaletteIcon::Command,
            slot_num: 0,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::ToggleMenuIcon,
            score: -25,
        });
    }

    if "config".contains(&ql) || "toml".contains(&ql) || "配置".contains(&ql) {
        rows.push(PaletteRow {
            title: if is_zh {
                "编辑配置文件 (config.toml)".into()
            } else {
                "Edit Configuration (config.toml)".into()
            },
            subtitle: "~/.config/spacemux/config.toml".into(),
            badge: "TOML".into(),
            icon: PaletteIcon::Command,
            slot_num: 0,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::OpenConfig,
            score: -30,
        });
    }

    if "reload".contains(&ql) || "重载".contains(&ql) || "刷新".contains(&ql) {
        rows.push(PaletteRow {
            title: if is_zh {
                "重新加载配置".into()
            } else {
                "Reload Configuration".into()
            },
            subtitle: if is_zh {
                "重新读取 config.toml 与 layouts.json".into()
            } else {
                "Re-read config.toml and layouts.json".into()
            },
            badge: "\u{2303}\u{2325}\u{2318}R".into(),
            icon: PaletteIcon::Command,
            slot_num: 0,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::Reload,
            score: -35,
        });
    }

    if "quit".contains(&ql) || "exit".contains(&ql) || "退出".contains(&ql) {
        rows.push(PaletteRow {
            title: if is_zh { "退出 Spacemux".into() } else { "Quit Spacemux".into() },
            subtitle: if is_zh {
                "停止后台热键与桌面会话引擎".into()
            } else {
                "Stop background hotkey & desktop session engine".into()
            },
            badge: "\u{2318}Q".into(),
            icon: PaletteIcon::Command,
            slot_num: 0,
            can_delete: false,
            is_destructive: false,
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::ActiveSpaceRef;

    fn sample_layout(name: &str, slot: Option<u8>) -> LayoutSnapshot {
        LayoutSnapshot {
            name: name.into(),
            slot,
            monitor_count: 1,
            displays: vec![],
            windows: vec![],
            active_space: ActiveSpaceRef::default(),
            saved_at: String::new(),
        }
    }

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
    fn reminder_mode_is_clean_without_prefix() {
        let empty = build_palette_rows_for_mode(&[], PaletteMode::Reminder, "", true, "\u{2303}\u{2325}\u{2318}", true);
        assert!(empty.is_empty());

        let typed = build_palette_rows_for_mode(
            &[],
            PaletteMode::Reminder,
            "明天下午3点开会 #工作",
            true,
            "\u{2303}\u{2325}\u{2318}",
            true,
        );
        assert_eq!(typed.len(), 1);
        assert_eq!(typed[0].action, PaletteAction::AddReminder("明天下午3点开会 #工作".into()));
        assert_eq!(typed[0].icon, PaletteIcon::Reminder);
        assert!(typed[0].title.contains("开会"));
    }

    #[test]
    fn empty_normal_palette_is_decluttered() {
        let layouts = vec![sample_layout("Base", Some(1))];
        let zh_rows = build_palette_rows_i18n(&layouts, "", true, "\u{2303}\u{2325}\u{2318}", true);
        // Only 1 session + 1 SaveInteractive row — zero clutter rows
        assert_eq!(zh_rows.len(), 2);
        assert!(zh_rows[0].can_delete);
        assert_eq!(zh_rows[0].icon, PaletteIcon::Session);
        assert_eq!(zh_rows[1].action, PaletteAction::SaveInteractive);

        let del_rows = build_palette_rows_for_mode(&layouts, PaletteMode::Delete, "", true, "\u{2303}\u{2325}\u{2318}", true);
        assert_eq!(del_rows.len(), 1);
        assert!(del_rows[0].can_delete);
        assert!(del_rows[0].is_destructive);
        assert_eq!(del_rows[0].action, PaletteAction::DeleteDirect("Base".into()));

        for is_zh in [true, false] {
            for mode in [PaletteMode::Normal, PaletteMode::Delete, PaletteMode::Reminder] {
                let rows = build_palette_rows_for_mode(&layouts, mode, "b", true, "\u{2303}\u{2325}\u{2318}", is_zh);
                assert!(rows.iter().all(|r| !r.title.is_empty()));
            }
        }
    }
}
