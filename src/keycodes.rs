pub const CANONICAL_MODIFIERS: &[&str] = &["cmd", "alt", "ctrl", "shift"];

pub const CANONICAL_KEYS: &[&str] = &[
    "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q", "r", "s",
    "t", "u", "v", "w", "x", "y", "z", "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "left",
    "right", "up", "down", "return", "space", "tab", "delete", "escape", "-", "=", "[", "]", "\\",
    ";", "'", ",", ".", "/", "`", "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10",
    "f11", "f12",
];

// Carbon modifier masks (Events.h)
pub const CMD_KEY: u32 = 1 << 8;     // 0x0100
pub const SHIFT_KEY: u32 = 1 << 9;   // 0x0200
pub const OPTION_KEY: u32 = 1 << 11; // 0x0800
pub const CONTROL_KEY: u32 = 1 << 12;// 0x1000

pub fn is_valid_modifier(m: &str) -> bool {
    matches!(
        m.trim().to_lowercase().as_str(),
        "cmd"
            | "command"
            | "super"
            | "\u{2318}"
            | "alt"
            | "opt"
            | "option"
            | "\u{2325}"
            | "ctrl"
            | "control"
            | "\u{2303}"
            | "shift"
            | "\u{21e7}"
    )
}

pub fn validate_combo(spec: &[String]) -> Result<(), String> {
    if spec.is_empty() {
        return Err("hotkey combo cannot be empty".into());
    }
    let mods = &spec[..spec.len() - 1];
    for m in mods {
        if !is_valid_modifier(m) {
            return Err(format!(
                "invalid modifier {:?}; valid modifiers: {}",
                m,
                CANONICAL_MODIFIERS.join(", ")
            ));
        }
    }
    let key = spec.last().unwrap();
    if mac_keycode(key).is_none() {
        return Err(format!("unknown key {:?}", key));
    }
    Ok(())
}

pub fn parse_carbon_mods(mods: &[String]) -> u32 {
    let mut mask = 0u32;
    for m in mods {
        match m.trim().to_lowercase().as_str() {
            "cmd" | "command" | "super" | "\u{2318}" => mask |= CMD_KEY,
            "alt" | "opt" | "option" | "\u{2325}" => mask |= OPTION_KEY,
            "ctrl" | "control" | "\u{2303}" => mask |= CONTROL_KEY,
            "shift" | "\u{21e7}" => mask |= SHIFT_KEY,
            _ => {}
        }
    }
    mask
}

pub fn parse_combo(spec: &[String]) -> Option<(u32, u32)> {
    if spec.is_empty() {
        return None;
    }
    let key_str = spec.last()?;
    let kc = mac_keycode(key_str)?;
    let mods = parse_carbon_mods(&spec[..spec.len() - 1]);
    Some((kc, mods))
}

#[allow(dead_code)]
pub fn parse_combo_str(s: &str) -> Option<(u32, u32)> {
    let parts = string_to_combo(s);
    parse_combo(&parts)
}

pub fn combo_to_string(spec: &[String]) -> String {
    spec.iter()
        .map(|s| s.trim().to_lowercase())
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join("+")
}

pub fn string_to_combo(s: &str) -> Vec<String> {
    s.split('+')
        .map(|p| p.trim().to_lowercase())
        .filter(|p| !p.is_empty())
        .collect()
}

pub fn pretty_mods(mods: &[String]) -> String {
    let mask = parse_carbon_mods(mods);
    let mut out = String::new();
    if (mask & CONTROL_KEY) != 0 {
        out.push('\u{2303}');
    }
    if (mask & OPTION_KEY) != 0 {
        out.push('\u{2325}');
    }
    if (mask & SHIFT_KEY) != 0 {
        out.push('\u{21e7}');
    }
    if (mask & CMD_KEY) != 0 {
        out.push('\u{2318}');
    }
    out
}

pub fn pretty_combo(spec: &[String]) -> String {
    if spec.is_empty() {
        return String::new();
    }
    let mut out = String::new();
    let mods = if spec.len() > 1 {
        parse_carbon_mods(&spec[..spec.len() - 1])
    } else {
        0
    };
    if (mods & CONTROL_KEY) != 0 {
        out.push('\u{2303}');
    }
    if (mods & OPTION_KEY) != 0 {
        out.push('\u{2325}');
    }
    if (mods & SHIFT_KEY) != 0 {
        out.push('\u{21e7}');
    }
    if (mods & CMD_KEY) != 0 {
        out.push('\u{2318}');
    }
    if let Some(last) = spec.last() {
        let pretty_key = match last.trim().to_lowercase().as_str() {
            "left" => "\u{2190}".to_string(),
            "right" => "\u{2192}".to_string(),
            "up" => "\u{2191}".to_string(),
            "down" => "\u{2193}".to_string(),
            "return" | "enter" => "\u{21a9}".to_string(),
            "space" => "Space".to_string(),
            "tab" => "\u{21e5}".to_string(),
            "escape" | "esc" => "\u{238b}".to_string(),
            "delete" | "backspace" => "\u{232b}".to_string(),
            other => other.to_uppercase(),
        };
        out.push_str(&pretty_key);
    }
    out
}

pub fn mac_keycode(key: &str) -> Option<u32> {
    match key.trim().to_lowercase().as_str() {
        "a" => Some(0x00),
        "s" => Some(0x01),
        "d" => Some(0x02),
        "f" => Some(0x03),
        "h" => Some(0x04),
        "g" => Some(0x05),
        "z" => Some(0x06),
        "x" => Some(0x07),
        "c" => Some(0x08),
        "v" => Some(0x09),
        "b" => Some(0x0B),
        "q" => Some(0x0C),
        "w" => Some(0x0D),
        "e" => Some(0x0E),
        "r" => Some(0x0F),
        "y" => Some(0x10),
        "t" => Some(0x11),
        "1" => Some(0x12),
        "2" => Some(0x13),
        "3" => Some(0x14),
        "4" => Some(0x15),
        "6" => Some(0x16),
        "5" => Some(0x17),
        "=" | "equal" => Some(0x18),
        "9" => Some(0x19),
        "7" => Some(0x1A),
        "-" | "minus" => Some(0x1B),
        "8" => Some(0x1C),
        "0" => Some(0x1D),
        "]" => Some(0x1E),
        "o" => Some(0x1F),
        "u" => Some(0x20),
        "[" => Some(0x21),
        "i" => Some(0x22),
        "p" => Some(0x23),
        "return" | "enter" => Some(0x24),
        "l" => Some(0x25),
        "j" => Some(0x26),
        "'" | "quote" => Some(0x27),
        "k" => Some(0x28),
        ";" => Some(0x29),
        "\\" | "backslash" => Some(0x2A),
        "," => Some(0x2B),
        "/" => Some(0x2C),
        "n" => Some(0x2D),
        "m" => Some(0x2E),
        "." => Some(0x2F),
        "tab" => Some(0x30),
        "space" => Some(0x31),
        "`" | "grave" => Some(0x32),
        "delete" | "backspace" => Some(0x33),
        "escape" | "esc" => Some(0x35),
        "f5" => Some(0x60),
        "f6" => Some(0x61),
        "f7" => Some(0x62),
        "f3" => Some(0x63),
        "f8" => Some(0x64),
        "f9" => Some(0x65),
        "f11" => Some(0x67),
        "f10" => Some(0x6D),
        "f12" => Some(0x6F),
        "f4" => Some(0x76),
        "f2" => Some(0x78),
        "f1" => Some(0x7A),
        "left" => Some(0x7B),
        "right" => Some(0x7C),
        "down" => Some(0x7D),
        "up" => Some(0x7E),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pretty_mods_formats_modifier_slice_cleanly() {
        let mods = vec!["ctrl".to_string(), "alt".to_string(), "cmd".to_string()];
        assert_eq!(pretty_mods(&mods), "\u{2303}\u{2325}\u{2318}");
    }

    #[test]
    fn canonical_modifiers_and_keys_are_all_valid() {
        for m in CANONICAL_MODIFIERS {
            assert!(is_valid_modifier(m), "invalid canonical modifier: {}", m);
            assert_ne!(parse_carbon_mods(&[(*m).to_string()]), 0);
        }
        for k in CANONICAL_KEYS {
            assert!(mac_keycode(k).is_some(), "missing keycode for {}", k);
        }
        assert!(validate_combo(&["ctrl".into(), "alt".into(), "cmd".into(), "escape".into()]).is_ok());
        assert!(validate_combo(&["meta".into(), "w".into()]).is_err());
        assert!(validate_combo(&["cmd".into(), "nonexistent".into()]).is_err());
    }
}
