use std::fs;
use std::path::PathBuf;

const LABEL: &str = "io.github.amosqiang.spacesnap";

fn plist_path() -> Option<PathBuf> {
    let home = std::env::var("HOME").ok()?;
    Some(
        PathBuf::from(home)
            .join("Library")
            .join("LaunchAgents")
            .join(format!("{}.plist", LABEL)),
    )
}

pub fn sync_auto_launch(enabled: bool) {
    // Never touch real LaunchAgents when running isolated tests
    if std::env::var("SPACESNAP_CONFIG_DIR").is_ok() {
        return;
    }
    let Some(path) = plist_path() else { return };
    if !enabled {
        let _ = fs::remove_file(path);
        return;
    }
    let Ok(exe) = std::env::current_exe() else { return };
    let exe_str = exe.to_string_lossy();
    // Only register LaunchAgent when running from an installed .app bundle or /opt/homebrew
    if !exe_str.contains(".app/Contents/MacOS/") && !exe_str.contains("/homebrew/") {
        return;
    }
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let content = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>{label}</string>
    <key>ProgramArguments</key>
    <array>
        <string>{exe}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
"#,
        label = LABEL,
        exe = exe_str
    );
    let _ = fs::write(path, content);
}
