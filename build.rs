fn main() {
    let sources = [
        "csrc/sls_spaces.m",
        "csrc/ax_window.m",
        "csrc/app_launcher.m",
        "csrc/hotkeys.m",
        "csrc/ui_palette.m",
        "csrc/ui_settings.m",
        "csrc/ui_menubar.m",
    ];

    println!("cargo:rerun-if-changed=csrc/mac_bridge.h");
    println!("cargo:rerun-if-changed=csrc/bridge_internal.h");
    for src in &sources {
        println!("cargo:rerun-if-changed={}", src);
    }

    let mut build = cc::Build::new();
    for src in &sources {
        build.file(src);
    }
    build
        .flag("-fobjc-arc")
        .flag("-O3")
        .flag("-Wno-deprecated-declarations")
        .compile("mac_bridge");

    println!("cargo:rustc-link-lib=framework=AppKit");
    println!("cargo:rustc-link-lib=framework=Foundation");
    println!("cargo:rustc-link-lib=framework=CoreFoundation");
    println!("cargo:rustc-link-lib=framework=CoreGraphics");
    println!("cargo:rustc-link-lib=framework=ApplicationServices");
    println!("cargo:rustc-link-lib=framework=Carbon");
    println!("cargo:rustc-link-lib=framework=EventKit");
    println!("cargo:rustc-link-lib=framework=QuartzCore");
    println!("cargo:rustc-link-search=framework=/System/Library/PrivateFrameworks");
    println!("cargo:rustc-link-lib=framework=SkyLight");
}
