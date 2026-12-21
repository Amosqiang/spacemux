use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedReminder {
    pub title: String,
    pub list_name: Option<String>,
    pub due_epoch_secs: Option<i64>,
    pub human_due: Option<String>,
}

fn local_tm_from_epoch(epoch: i64) -> libc::tm {
    let t = epoch as libc::time_t;
    let mut out: libc::tm = unsafe { std::mem::zeroed() };
    unsafe {
        libc::localtime_r(&t, &mut out);
    }
    out
}

fn epoch_from_local_tm(mut tm: libc::tm) -> i64 {
    tm.tm_isdst = -1;
    unsafe { libc::mktime(&mut tm) as i64 }
}

fn format_tm(tm: &libc::tm) -> String {
    format!(
        "{:04}-{:02}-{:02} {:02}:{:02}",
        tm.tm_year + 1900,
        tm.tm_mon + 1,
        tm.tm_mday,
        tm.tm_hour,
        tm.tm_min
    )
}

pub fn parse_reminder_input(raw: &str) -> ParsedReminder {
    let now_epoch = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    parse_reminder_input_at(raw, now_epoch)
}

pub fn parse_reminder_input_at(raw: &str, now_epoch: i64) -> ParsedReminder {
    let original = raw.trim();
    if original.is_empty() {
        return ParsedReminder {
            title: String::new(),
            list_name: None,
            due_epoch_secs: None,
            human_due: None,
        };
    }

    // 1. Extract optional `#ListName`
    let mut list_name: Option<String> = None;
    let mut tokens_without_list: Vec<String> = Vec::new();
    for tok in original.split_whitespace() {
        if let Some(rest) = tok.strip_prefix('#') {
            if !rest.is_empty() && list_name.is_none() {
                list_name = Some(rest.to_string());
                continue;
            }
        }
        tokens_without_list.push(tok.to_string());
    }
    let mut work = tokens_without_list.join(" ");
    let fallback_title = work.clone();

    // 2. Check relative offset first (e.g. "30分钟后", "2小时后", "in 30 min", "in 2 hours", "3天后")
    if let Some((offset_secs, stripped)) = extract_relative_offset(&work) {
        let due = now_epoch + offset_secs;
        let tm = local_tm_from_epoch(due);
        let title = clean_title(&stripped, &fallback_title);
        return ParsedReminder {
            title,
            list_name,
            due_epoch_secs: Some(due),
            human_due: Some(format_tm(&tm)),
        };
    }

    let now_tm = local_tm_from_epoch(now_epoch);
    let mut target_tm = now_tm;
    let mut has_day = false;
    let mut has_time = false;
    let mut evening_hint = false;

    // 3. Extract explicit YYYY-MM-DD or M月D日/号
    if let Some((y, m, d, stripped)) = extract_explicit_date(&work, now_tm.tm_year + 1900) {
        target_tm.tm_year = y - 1900;
        target_tm.tm_mon = m - 1;
        target_tm.tm_mday = d;
        has_day = true;
        work = stripped;
    } else if let Some((day_delta, is_tonight, stripped)) = extract_day_keyword(&work, now_tm.tm_wday) {
        target_tm.tm_mday += day_delta;
        has_day = true;
        evening_hint = is_tonight;
        work = stripped;
    }

    // 4. Extract time of day (Chinese or English)
    if let Some((hour, min, stripped)) = extract_time_of_day(&work, evening_hint) {
        target_tm.tm_hour = hour;
        target_tm.tm_min = min;
        target_tm.tm_sec = 0;
        has_time = true;
        work = stripped;
    }

    if !has_day && !has_time {
        return ParsedReminder {
            title: clean_title(&work, &fallback_title),
            list_name,
            due_epoch_secs: None,
            human_due: None,
        };
    }

    if has_day && !has_time {
        target_tm.tm_hour = if evening_hint { 20 } else { 9 };
        target_tm.tm_min = 0;
        target_tm.tm_sec = 0;
    } else if !has_day && has_time {
        // If only a time was given and it already passed today, schedule for tomorrow
        let candidate = epoch_from_local_tm(target_tm);
        if candidate <= now_epoch {
            target_tm.tm_mday += 1;
        }
    }

    // For month/day dates without an explicit year (e.g. "1月5日" typed in December),
    // roll forward to next year if that date has already passed today.
    let mut due = epoch_from_local_tm(target_tm);
    if has_day && !original.contains(&(now_tm.tm_year + 1900).to_string()) && due + 86400 <= now_epoch {
        target_tm.tm_year += 1;
        due = epoch_from_local_tm(target_tm);
    }
    let norm_tm = local_tm_from_epoch(due);
    ParsedReminder {
        title: clean_title(&work, &fallback_title),
        list_name,
        due_epoch_secs: Some(due),
        human_due: Some(format_tm(&norm_tm)),
    }
}

fn clean_title(s: &str, fallback: &str) -> String {
    let trimmed = s
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    let cleaned = trimmed
        .trim_matches(|c: char| c.is_whitespace() || c == ',' || c == '，' || c == '-' || c == '—' || c == ':')
        .trim()
        .to_string();
    if cleaned.is_empty() {
        fallback.trim().to_string()
    } else {
        cleaned
    }
}

fn extract_relative_offset(s: &str) -> Option<(i64, String)> {
    // Shorthand: "半小时后" / "半个小时后"
    for kw in ["半个小时后", "半小时后"] {
        if let Some(pos) = s.find(kw) {
            let mut out = String::new();
            out.push_str(&s[..pos]);
            out.push(' ');
            out.push_str(&s[pos + kw.len()..]);
            return Some((1800, out));
        }
    }
    // Chinese patterns: `<num>分钟后`, `<num>分后`, `<num>小时后`, `<num>个小时后`, `<num>天后`
    let zh_units: &[(&str, i64)] = &[
        ("分钟后", 60),
        ("分后", 60),
        ("个小时后", 3600),
        ("小时后", 3600),
        ("天后", 86400),
    ];
    for &(unit, mult) in zh_units {
        if let Some(pos) = s.find(unit) {
            let before = &s[..pos];
            let num_end = before.trim_end().len();
            let trimmed_before = &before[..num_end];
            let digit_start = trimmed_before
                .char_indices()
                .rev()
                .take_while(|(_, c)| c.is_ascii_digit())
                .last()
                .map(|(i, _)| i)?;
            let val: i64 = trimmed_before[digit_start..].parse().ok()?;
            if val > 0 {
                let mut out = String::new();
                out.push_str(&s[..digit_start]);
                out.push(' ');
                out.push_str(&s[pos + unit.len()..]);
                return Some((val * mult, out));
            }
        }
    }

    // English patterns: `in <num> m/min/mins/minutes/h/hr/hrs/hours/d/day/days`
    let tokens: Vec<&str> = s.split_whitespace().collect();
    for i in 0..tokens.len() {
        if tokens[i].eq_ignore_ascii_case("in") && i + 2 < tokens.len() {
            if let Ok(val) = tokens[i + 1].parse::<i64>() {
                let unit = tokens[i + 2].to_lowercase();
                let mult = match unit.as_str() {
                    "m" | "min" | "mins" | "minute" | "minutes" => Some(60),
                    "h" | "hr" | "hrs" | "hour" | "hours" => Some(3600),
                    "d" | "day" | "days" => Some(86400),
                    _ => None,
                };
                if let Some(m) = mult {
                    let mut rest = Vec::new();
                    for (idx, &t) in tokens.iter().enumerate() {
                        if idx < i || idx > i + 2 {
                            rest.push(t);
                        }
                    }
                    return Some((val * m, rest.join(" ")));
                }
            }
        }
    }
    None
}

fn extract_explicit_date(s: &str, default_year: i32) -> Option<(i32, i32, i32, String)> {
    // Pattern 1: YYYY-MM-DD
    for tok in s.split_whitespace() {
        let parts: Vec<&str> = tok.split('-').collect();
        if parts.len() == 3 {
            if let (Ok(y), Ok(m), Ok(d)) = (
                parts[0].parse::<i32>(),
                parts[1].parse::<i32>(),
                parts[2].parse::<i32>(),
            ) {
                if (2020..=2100).contains(&y) && (1..=12).contains(&m) && (1..=31).contains(&d) {
                    let stripped = s.replacen(tok, " ", 1);
                    return Some((y, m, d, stripped));
                }
            }
        }
    }

    // Pattern 2: Chinese `M月D日` or `M月D号`
    if let Some(m_pos) = s.find('月') {
        let before = &s[..m_pos];
        let m_start = before
            .char_indices()
            .rev()
            .take_while(|(_, c)| c.is_ascii_digit())
            .last()
            .map(|(i, _)| i)?;
        let month: i32 = before[m_start..].parse().ok()?;
        let after = &s[m_pos + '月'.len_utf8()..];
        let d_digits: String = after.chars().take_while(|c| c.is_ascii_digit()).collect();
        if !d_digits.is_empty() {
            let day: i32 = d_digits.parse().ok()?;
            let after_d = &after[d_digits.len()..];
            let suffix_len = if after_d.starts_with('日') {
                '日'.len_utf8()
            } else if after_d.starts_with('号') {
                '号'.len_utf8()
            } else {
                0
            };
            if suffix_len > 0 && (1..=12).contains(&month) && (1..=31).contains(&day) {
                let end_pos = m_pos + '月'.len_utf8() + d_digits.len() + suffix_len;
                let mut stripped = String::new();
                stripped.push_str(&s[..m_start]);
                stripped.push(' ');
                stripped.push_str(&s[end_pos..]);
                return Some((default_year, month, day, stripped));
            }
        }
    }
    None
}

fn extract_day_keyword(s: &str, today_wday: i32) -> Option<(i32, bool, String)> {
    // Longer keywords first
    let fixed: &[(&str, i32, bool)] = &[
        ("大后天", 3, false),
        ("后天", 2, false),
        ("明天", 1, false),
        ("明日", 1, false),
        ("今晚", 0, true),
        ("今天", 0, false),
        ("今日", 0, false),
    ];
    for &(kw, delta, tonight) in fixed {
        if let Some(pos) = s.find(kw) {
            let mut stripped = String::new();
            stripped.push_str(&s[..pos]);
            stripped.push(' ');
            stripped.push_str(&s[pos + kw.len()..]);
            return Some((delta, tonight, stripped));
        }
    }

    // Chinese weekday: 下周X / 周X / 星期X
    let prefixes: &[(&str, bool)] = &[("下星期", true), ("下周", true), ("星期", false), ("周", false)];
    let days: &[(char, i32)] = &[
        ('日', 0),
        ('天', 0),
        ('一', 1),
        ('二', 2),
        ('三', 3),
        ('四', 4),
        ('五', 5),
        ('六', 6),
    ];
    for &(pref, force_next_week) in prefixes {
        if let Some(pos) = s.find(pref) {
            let after = &s[pos + pref.len()..];
            if let Some(ch) = after.chars().next() {
                if let Some(&(_, target_wday)) = days.iter().find(|&&(c, _)| c == ch) {
                    let mut delta = (target_wday - today_wday + 7) % 7;
                    if delta == 0 || force_next_week {
                        delta += 7;
                    }
                    let mut stripped = String::new();
                    stripped.push_str(&s[..pos]);
                    stripped.push(' ');
                    stripped.push_str(&after[ch.len_utf8()..]);
                    return Some((delta, false, stripped));
                }
            }
        }
    }

    // English day words
    let tokens: Vec<&str> = s.split_whitespace().collect();
    for (i, &tok) in tokens.iter().enumerate() {
        let low = tok.to_lowercase();
        let matched = match low.as_str() {
            "today" => Some((0, false)),
            "tonight" => Some((0, true)),
            "tomorrow" | "tmr" => Some((1, false)),
            _ => None,
        };
        if let Some((delta, tonight)) = matched {
            let mut rest = Vec::new();
            for (idx, &t) in tokens.iter().enumerate() {
                if idx != i {
                    rest.push(t);
                }
            }
            return Some((delta, tonight, rest.join(" ")));
        }
    }

    None
}

fn parse_zh_hour_num(s: &str) -> Option<(usize, i32)> {
    // Returns (byte_start_index_in_s, hour) matching trailing ASCII digits or Chinese numerals 0..=23
    if let Some((i, _)) = s
        .char_indices()
        .rev()
        .take_while(|(_, c)| c.is_ascii_digit())
        .last()
    {
        if let Ok(v) = s[i..].parse::<i32>() {
            return Some((i, v));
        }
    }
    let zh_table: &[(&str, i32)] = &[
        ("二十三", 23), ("二十二", 22), ("二十一", 21), ("二十", 20),
        ("十九", 19), ("十八", 18), ("十七", 17), ("十六", 16), ("十五", 15),
        ("十四", 14), ("十三", 13), ("十二", 12), ("十一", 11),
        ("零", 0), ("一", 1), ("二", 2), ("两", 2), ("三", 3), ("四", 4),
        ("五", 5), ("六", 6), ("七", 7), ("八", 8), ("九", 9), ("十", 10),
    ];
    for &(tok, val) in zh_table {
        if let Some(stripped) = s.strip_suffix(tok) {
            return Some((stripped.len(), val));
        }
    }
    None
}

fn extract_time_of_day(s: &str, default_pm: bool) -> Option<(i32, i32, String)> {
    // Detect Chinese period hints
    let periods: &[(&str, i32)] = &[
        ("凌晨", -2), // midnight/early AM: 12 -> 0
        ("半夜", -2),
        ("早上", -1),
        ("上午", -1),
        ("中午", 1),
        ("下午", 1),
        ("傍晚", 1),
        ("晚上", 1),
    ];
    let mut period_found: Option<(&str, usize, i32)> = None;
    for &(kw, sign) in periods {
        if let Some(pos) = s.find(kw) {
            period_found = Some((kw, pos, sign));
            break;
        }
    }

    // Pattern A: Chinese `X点半`, `X点Y分`, `X点Y`, `X点`, `X时Y分`
    for sep in ['点', '时'] {
        if let Some(sep_pos) = s.find(sep) {
            let before = &s[..sep_pos];
            if let Some((hs, mut hour)) = parse_zh_hour_num(before) {
                if (0..=23).contains(&hour) {
                    let after = &s[sep_pos + sep.len_utf8()..];
                    let (min, consumed_after) = if after.starts_with('半') {
                        (30, '半'.len_utf8())
                    } else {
                        let m_digits: String = after.chars().take_while(|c| c.is_ascii_digit()).collect();
                        if !m_digits.is_empty() {
                            let m_val = m_digits.parse::<i32>().unwrap_or(0).clamp(0, 59);
                            let rest_m = &after[m_digits.len()..];
                            let fen_len = if rest_m.starts_with('分') { '分'.len_utf8() } else { 0 };
                            (m_val, m_digits.len() + fen_len)
                        } else {
                            (0, 0)
                        }
                    };
                    let period_sign = period_found.map(|(_, _, sign)| sign).unwrap_or(if default_pm { 1 } else { 0 });
                    if period_sign > 0 && hour < 12 {
                        hour += 12;
                    } else if period_sign == -2 && hour == 12 {
                        hour = 0;
                    }
                    let mut stripped = String::new();
                    stripped.push_str(&s[..hs]);
                    stripped.push(' ');
                    stripped.push_str(&after[consumed_after..]);
                    if let Some((kw, _, _)) = period_found {
                        stripped = stripped.replacen(kw, " ", 1);
                    }
                    return Some((hour, min, stripped));
                }
            }
        }
    }

    // Pattern B: `HH:MM`, `HH：MM`, `9am`, `3pm`, `3:30pm`, optionally preceded by `at`
    let tokens: Vec<&str> = s.split_whitespace().collect();
    for (i, &tok) in tokens.iter().enumerate() {
        let low = tok.to_lowercase();
        let (core, am_pm): (&str, Option<bool>) = if let Some(c) = low.strip_suffix("am") {
            (c, Some(false))
        } else if let Some(c) = low.strip_suffix("pm") {
            (c, Some(true))
        } else {
            (low.as_str(), None)
        };

        let parsed_hm = if let Some((h_s, m_s)) = core.split_once(':').or_else(|| core.split_once('：')) {
            if let (Ok(h), Ok(m)) = (h_s.parse::<i32>(), m_s.parse::<i32>()) {
                if (0..=23).contains(&h) && (0..=59).contains(&m) {
                    Some((h, m))
                } else {
                    None
                }
            } else {
                None
            }
        } else if am_pm.is_some() {
            if let Ok(h) = core.parse::<i32>() {
                if (1..=12).contains(&h) {
                    Some((h, 0))
                } else {
                    None
                }
            } else {
                None
            }
        } else {
            None
        };

        if let Some((mut hour, min)) = parsed_hm {
            match am_pm {
                Some(true) if hour < 12 => hour += 12,
                Some(false) if hour == 12 => hour = 0,
                None => {
                    let pm = period_found.map(|(_, _, sign)| sign > 0).unwrap_or(default_pm);
                    if pm && hour < 12 {
                        hour += 12;
                    }
                }
                _ => {}
            }
            let drop_at = i > 0 && tokens[i - 1].eq_ignore_ascii_case("at");
            let mut rest = Vec::new();
            for (idx, &t) in tokens.iter().enumerate() {
                if idx == i || (drop_at && idx == i - 1) {
                    continue;
                }
                rest.push(t);
            }
            let mut stripped = rest.join(" ");
            if let Some((kw, _, _)) = period_found {
                stripped = stripped.replacen(kw, " ", 1);
            }
            return Some((hour, min, stripped));
        }
    }

    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_plain_reminder_without_time() {
        let r = parse_reminder_input_at("买牛奶", 1_764_590_400);
        assert_eq!(r.title, "买牛奶");
        assert!(r.due_epoch_secs.is_none());
        assert!(r.list_name.is_none());
    }

    #[test]
    fn parses_chinese_date_time_and_list() {
        let base = 1_764_590_400; // fixed timestamp
        let r = parse_reminder_input_at("明天下午3点半跟产品开会 #工作", base);
        assert_eq!(r.title, "跟产品开会");
        assert_eq!(r.list_name.as_deref(), Some("工作"));
        let due = r.due_epoch_secs.expect("due timestamp");
        let tm = local_tm_from_epoch(due);
        assert_eq!(tm.tm_hour, 15);
        assert_eq!(tm.tm_min, 30);
    }

    #[test]
    fn parses_relative_minutes() {
        let base = 1_764_590_400;
        let r = parse_reminder_input_at("30分钟后关火", base);
        assert_eq!(r.title, "关火");
        assert_eq!(r.due_epoch_secs, Some(base + 1800));
    }

    #[test]
    fn parses_english_tomorrow_am() {
        let base = 1_764_590_400;
        let r = parse_reminder_input_at("call Bob tomorrow at 9am", base);
        assert_eq!(r.title, "call Bob");
        let due = r.due_epoch_secs.expect("due timestamp");
        let tm = local_tm_from_epoch(due);
        assert_eq!(tm.tm_hour, 9);
        assert_eq!(tm.tm_min, 0);
    }

    #[test]
    fn parses_year_wrap_midnight_and_zh_numerals() {
        // 2026-12-21T12:00:00Z
        let dec21 = 1_797_854_400;
        let r = parse_reminder_input_at("1月5日交报告", dec21);
        let due = r.due_epoch_secs.expect("due");
        let tm = local_tm_from_epoch(due);
        assert_eq!(tm.tm_year + 1900, 2027);
        assert_eq!(tm.tm_mon + 1, 1);
        assert_eq!(tm.tm_mday, 5);

        let midnight = parse_reminder_input_at("明天凌晨12点重启服务", dec21);
        let mtm = local_tm_from_epoch(midnight.due_epoch_secs.expect("due"));
        assert_eq!(mtm.tm_hour, 0);

        let zh = parse_reminder_input_at("下午三点开会", dec21);
        let ztm = local_tm_from_epoch(zh.due_epoch_secs.expect("due"));
        assert_eq!(ztm.tm_hour, 15);
        assert_eq!(zh.title, "开会");

        let half_hr = parse_reminder_input_at("半小时后喝水", dec21);
        assert_eq!(half_hr.due_epoch_secs, Some(dec21 + 1800));
        assert_eq!(half_hr.title, "喝水");
    }
}
