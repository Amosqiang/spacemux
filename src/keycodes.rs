// Carbon modifier masks (Events.h)
pub const CMD_KEY: u32 = 1 << 8;     // 0x0100
pub const SHIFT_KEY: u32 = 1 << 9;   // 0x0200
pub const OPTION_KEY: u32 = 1 << 11; // 0x0800
pub const CONTROL_KEY: u32 = 1 << 12;// 0x1000

pub fn parse_carbon_mods(mods: &[String]) -> u32 {
    let mut mask = 0u32;
    for m in mods {
        match m.trim().to_lowercase().as_str() {
            "cmd" | "command" | "super" => mask |= CMD_KEY,
            "alt" | "opt" | "option" => mask |= OPTION_KEY,
            "ctrl" | "control" => mask |= CONTROL_KEY,
            "shift" => mask |= SHIFT_KEY,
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
        "k" => Some(0x28),
        ";" => Some(0x29),
        "," => Some(0x2B),
        "/" => Some(0x2C),
        "n" => Some(0x2D),
        "m" => Some(0x2E),
        "." => Some(0x2F),
        "tab" => Some(0x30),
        "space" => Some(0x31),
        "escape" | "esc" => Some(0x35),
        "left" => Some(0x7B),
        "right" => Some(0x7C),
        "down" => Some(0x7D),
        "up" => Some(0x7E),
        _ => None,
    }
}
