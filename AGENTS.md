# Repository Guide

- `src/` & `csrc/`: Native Rust + ObjC/AppKit/SkyLight desktop session manager (`Cargo.toml`).
- `docs/`: GitHub Pages bilingual website.
- `scripts/`: Packaging (`package.sh`) and Homebrew cask bump (`bump_cask.sh`).
- Verify changes with `cargo clippy --all-targets -- -D warnings && cargo test`.
- Never modify live `$HOME/.config/spacemux`; use `SPACEMUX_CONFIG_DIR` for CLI tests.
