use crate::reminder::parse_reminder_input;
use crate::store::{summarize_snapshot_i18n, LayoutSnapshot};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PaletteAction {
    RestoreLayout(String),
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
    pub app_path: Option<String>,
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
    build_palette_rows_i18n(layouts, raw_query, menu_visible, "\u{2303}\u{2325}\u{2318}", false)
}

pub fn build_palette_rows_i18n(
    layouts: &[LayoutSnapshot],
    raw_query: &str,
    menu_visible: bool,
    slot_mods_pretty: &str,
    is_zh: bool,
) -> Vec<PaletteRow> {
    let q = raw_query.trim();
    let ql = q.to_lowercase();

    // 0. Quick Reminder (`r` / `remind` / `提醒`)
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
                    "添加到系统「提醒事项」…".into()
                } else {
                    "Add to Apple Reminders…".into()
                },
                subtitle: if is_zh {
                    "示例: r 明天下午3点开会  ·  r 30分钟后拿快递  ·  r #工作 交周报".into()
                } else {
                    "e.g. 'r call Bob tomorrow 9am' · 'r in 30m check oven' · 'r #Work report'".into()
                },
                badge: if is_zh { "提醒".into() } else { "EventKit".into() },
                app_path: None,
                can_delete: false,
                is_destructive: false,
                action: PaletteAction::Noop,
                score: 1000,
            }];
        }

        let parsed = parse_reminder_input(body);
        let due_part = match &parsed.human_due {
            Some(d) => {
                if is_zh {
                    format!("时间: {} (开启提醒)", d)
                } else {
                    format!("Due: {} (Alarm ON)", d)
                }
            }
            None => {
                if is_zh {
                    "无截止时间".into()
                } else {
                    "No due time".into()
                }
            }
        };
        let list_part = match &parsed.list_name {
            Some(l) => {
                if is_zh {
                    format!("列表: #{}", l)
                } else {
                    format!("List: #{}", l)
                }
            }
            None => {
                if is_zh {
                    "默认列表".into()
                } else {
                    "Default List".into()
                }
            }
        };
        return vec![PaletteRow {
            title: if is_zh {
                format!("+ 提醒: {}", parsed.title)
            } else {
                format!("+ Reminder: {}", parsed.title)
            },
            subtitle: if is_zh {
                format!("{}  ·  {}  ·  按 \u{21a9} 直接写入提醒事项", due_part, list_part)
            } else {
                format!("{}  ·  {}  ·  Press \u{21a9} to save via EventKit", due_part, list_part)
            },
            badge: if is_zh { "\u{21a9} 添加".into() } else { "\u{21a9} Add".into() },
            app_path: None,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::AddReminder(body.to_string()),
            score: 1000,
        }];
    }

    // 1. Direct `save <name>` / `new <name>` / `s <name>` / `保存 <name>` / `新建 <name>`
    if let Some(rest) = strip_cmd_prefix(q, &["save ", "new ", "s ", "保存 ", "新建 "]) {
        let name = rest.trim();
        if !name.is_empty() {
            return vec![PaletteRow {
                title: if is_zh {
                    format!("保存 / 覆盖桌面会话「{}」", name)
                } else {
                    format!("Save / Overwrite Session \"{}\"", name)
                },
                subtitle: if is_zh {
                    "按 \u{21a9} 立即记录所有桌面空间与窗口层级（自动备份旧版本）".into()
                } else {
                    "Press \u{21a9} to capture all Spaces & Z-order now (auto-backs up previous)".into()
                },
                badge: if is_zh { "\u{21a9} 保存".into() } else { "\u{21a9} Save".into() },
                app_path: None,
                can_delete: false,
                is_destructive: false,
                action: PaletteAction::SaveDirect(name.to_string()),
                score: 1000,
            }];
        }
    }

    // 2. Direct Delete Mode (`del` / `rm` / `d ` / `删除` / triggered by ⌃⌥⌘D)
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
        let mut rows = Vec::new();
        for item in layouts {
            if let Some(sc) = fuzzy_score(sub_q, &item.name) {
                let badge = item
                    .slot
                    .map(|s| {
                        if is_zh {
                            format!("释放槽位 {}", s)
                        } else {
                            format!("Free Slot {}", s)
                        }
                    })
                    .unwrap_or_else(|| {
                        if is_zh {
                            "\u{21a9} 删除".into()
                        } else {
                            "\u{21a9} Delete".into()
                        }
                    });
                let summary = summarize_snapshot_i18n(item, true, is_zh);
                rows.push(PaletteRow {
                    title: if is_zh {
                        format!("删除会话「{}」", item.name)
                    } else {
                        format!("Delete Session \"{}\"", item.name)
                    },
                    subtitle: if is_zh {
                        format!("{} 个窗口 · {}  ·  按 \u{21a9} 立即删除", item.windows.len(), summary)
                    } else {
                        format!("{} windows · {}  ·  Press \u{21a9} to delete", item.windows.len(), summary)
                    },
                    badge,
                    app_path: primary_app_path(item),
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
                        "暂无已保存的会话可删除".into()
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
                badge: "—".into(),
                app_path: None,
                can_delete: false,
                is_destructive: false,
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
                app_path: primary_app_path(item),
                can_delete: true,
                is_destructive: false,
                action: PaletteAction::RestoreLayout(item.name.clone()),
                score: sc,
            });
        }
    }

    rows.sort_by(|a, b| b.score.cmp(&a.score));

    // Offer 1-Enter instant creation when typing a new session name
    let reserved = [
        "save", "new", "reload", "config", "settings", "icon", "menu", "quit", "exit", "r",
        "remind", "lang", "language", "english", "chinese", "保存", "新建", "设置", "快捷键",
        "语言", "英文", "中文", "图标", "菜单", "重载", "刷新", "退出",
    ];
    if !q.is_empty() && !exact_match && !reserved.contains(&ql.as_str()) {
        rows.push(PaletteRow {
            title: if is_zh {
                format!("+ 将当前桌面保存为「{}」", q)
            } else {
                format!("+ Save Current Desktop as \"{}\"", q)
            },
            subtitle: if is_zh {
                "按 \u{21a9} 捕获所有桌面空间与窗口层级，并自动分配快捷键槽位".into()
            } else {
                "Press \u{21a9} to capture all Spaces & Z-order and auto-assign next slot".into()
            },
            badge: if is_zh { "\u{21a9} 新建".into() } else { "\u{21a9} New".into() },
            app_path: None,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::SaveDirect(q.to_string()),
            score: -10,
        });
    }

    if q.is_empty() || "save".contains(&ql) || "new".contains(&ql) || "保存".contains(&ql) || "新建".contains(&ql) {
        rows.push(PaletteRow {
            title: if is_zh {
                "+ 保存 / 预览当前桌面会话…".into()
            } else {
                "+ Save / Preview Current Session…".into()
            },
            subtitle: if is_zh {
                "提示: 也可直接在上方输入 save <名称> 或 r <提醒内容>".into()
            } else {
                "Tip: type \"save <name>\" or \"r <reminder>\" directly above".into()
            },
            badge: "\u{2303}\u{2325}\u{2318}S".into(),
            app_path: None,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::SaveInteractive,
            score: -20,
        });
    }

    if q.is_empty()
        || "settings".contains(&ql)
        || "preferences".contains(&ql)
        || "shortcuts".contains(&ql)
        || "设置".contains(&ql)
        || "快捷键".contains(&ql)
    {
        rows.push(PaletteRow {
            title: if is_zh {
                "设置、会话管理与快捷键…".into()
            } else {
                "Settings, Sessions & Shortcuts…".into()
            },
            subtitle: if is_zh {
                "管理已保存会话、开机自启、语言切换、快捷键录制与快捷启动".into()
            } else {
                "Manage saved sessions, Launch at Login, Language, Hotkeys & Quick Launch".into()
            },
            badge: "\u{2318},".into(),
            app_path: None,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::OpenSettings,
            score: -22,
        });
    }

    if q.is_empty()
        || "language".contains(&ql)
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
                "将菜单栏、设置窗口与搜索面板切换为纯英文界面".into()
            } else {
                "Switch Menu Bar, Settings, and Palette to Chinese".into()
            },
            badge: if is_zh { "EN".into() } else { "中文".into() },
            app_path: None,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::ToggleLanguage,
            score: -24,
        });
    }

    if q.is_empty() || "icon".contains(&ql) || "menu".contains(&ql) || "图标".contains(&ql) || "菜单".contains(&ql) {
        rows.push(PaletteRow {
            title: if is_zh {
                if menu_visible {
                    "隐藏顶部菜单栏图标".into()
                } else {
                    "显示顶部菜单栏图标".into()
                }
            } else if menu_visible {
                "Hide Menu Bar Icon".into()
            } else {
                "Show Menu Bar Icon".into()
            },
            subtitle: if is_zh {
                "切换右上角 macOS 状态栏图标显示状态".into()
            } else {
                "Toggle top-right macOS status bar icon visibility".into()
            },
            badge: if is_zh { "切换".into() } else { "Toggle".into() },
            app_path: None,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::ToggleMenuIcon,
            score: -25,
        });
    }

    if q.is_empty() || "config".contains(&ql) || "toml".contains(&ql) || "配置".contains(&ql) {
        rows.push(PaletteRow {
            title: if is_zh {
                "编辑配置文件 (config.toml)".into()
            } else {
                "Edit Configuration (config.toml)".into()
            },
            subtitle: if is_zh {
                "使用默认编辑器打开 ~/.config/spacemux/config.toml".into()
            } else {
                "Open ~/.config/spacemux/config.toml in your default editor".into()
            },
            badge: "TOML".into(),
            app_path: None,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::OpenConfig,
            score: -30,
        });
    }

    if q.is_empty() || "reload".contains(&ql) || "重载".contains(&ql) || "刷新".contains(&ql) {
        rows.push(PaletteRow {
            title: if is_zh {
                "重新加载配置与快捷键".into()
            } else {
                "Reload Configuration & Hotkeys".into()
            },
            subtitle: if is_zh {
                "立即重新读取 config.toml 与 layouts.json".into()
            } else {
                "Re-read config.toml and layouts.json immediately".into()
            },
            badge: "\u{2303}\u{2325}\u{2318}R".into(),
            app_path: None,
            can_delete: false,
            is_destructive: false,
            action: PaletteAction::Reload,
            score: -35,
        });
    }

    if !q.is_empty() && ("quit".contains(&ql) || "exit".contains(&ql) || "退出".contains(&ql)) {
        rows.push(PaletteRow {
            title: if is_zh {
                "退出 Spacemux".into()
            } else {
                "Quit Spacemux".into()
            },
            subtitle: if is_zh {
                "停止后台热键与桌面会话引擎".into()
            } else {
                "Stop background hotkey & desktop session engine".into()
            },
            badge: "\u{2318}Q".into(),
            app_path: None,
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

fn primary_app_path(snap: &LayoutSnapshot) -> Option<String> {
    snap.windows
        .iter()
        .find_map(|w| w.path.clone().filter(|p| !p.is_empty()))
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
    fn reminder_prefix_creates_live_reminder_action() {
        let rows = build_palette_rows(&[], "r 明天下午3点开会", true);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].action, PaletteAction::AddReminder("明天下午3点开会".into()));
        assert!(rows[0].title.contains("开会"));
    }

    #[test]
    fn session_rows_are_deletable_and_localized() {
        let layouts = vec![sample_layout("Base", Some(1))];
        let zh_rows = build_palette_rows_i18n(&layouts, "", true, "\u{2303}\u{2325}\u{2318}", true);
        assert!(zh_rows[0].can_delete);
        assert!(!zh_rows[0].is_destructive);
        assert!(zh_rows[0].subtitle.contains("个窗口"));

        let del_rows = build_palette_rows_i18n(&layouts, "del ", true, "\u{2303}\u{2325}\u{2318}", true);
        assert_eq!(del_rows.len(), 1);
        assert!(del_rows[0].can_delete);
        assert!(del_rows[0].is_destructive);
        assert_eq!(del_rows[0].action, PaletteAction::DeleteDirect("Base".into()));
    }
}
