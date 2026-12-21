(() => {
  "use strict";

  const FALLBACK_VERSION = "v0.5.4";
  const FALLBACK_DMG =
    "https://github.com/Amosqiang/spacemux/releases/download/v0.5.4/Spacemux-v0.5.4-universal.dmg";

  const I18N = {
    zh: {
      pageTitle: "Spacemux — macOS 桌面版 tmux",
      "nav.demo": "交互演示",
      "nav.features": "核心特性",
      "nav.cli": "CLI & AI",
      "nav.shortcuts": "快捷键",
      "nav.install": "安装",
      "hero.eyebrow": "纯 Rust + 原生 AppKit / SkyLight / EventKit · 支持 Apple Silicon & Intel",
      "hero.title": "macOS 桌面版 tmux。",
      "hero.subtitle":
        "毫秒级保存、分离与恢复整台 Mac 的多桌面工作区——精准还原窗口前后层级（Z-Order），内置快捷键录制面板、0ms 窗口分屏、左 Option 秒切桌面、EventKit 极速提醒与 AI 原生 CLI。",
      "hero.copy": "复制命令",
      "hero.copied": "✓ 已复制",
      "hero.download": "下载 Universal .dmg",
      "hero.releases": "查看全部版本",
      "hero.tipBadge": "直装提示",
      "hero.tipText":
        "Homebrew 安装已自动免检；若直接下载 .dmg 首次打开提示未签名，终端运行：",
      "hero.copyShort": "复制",
      "stats.binary": "单文件原生体积",
      "stats.ram": "常驻物理内存",
      "stats.reminder": "EventKit 写入提醒",
      "stats.tiling": "原生分屏与层级还原",
      "demo.kicker": "交互演示",
      "demo.title": "像切换 tmux 会话一样，毫秒切换整台 Mac 桌面",
      "demo.desc":
        "点击下方工作区快照或窗口分屏快捷键，实时体验 Spacemux 的 Z-Order 窗口还原、深色 HUD 面板与 0ms 分屏。",
      "demo.presetCode": "专注编程",
      "demo.presetPaper": "论文研读",
      "demo.presetRemind": "极速提醒",
      "demo.toggleHud": "呼出 HUD 面板",
      "demo.hudRemindTitle": "极速提醒事项（EventKit <2ms）",
      "demo.hudRemindSub": "r 明天下午3点产品评审 #工作",
      "demo.snapLabel": "0ms 窗口分屏试用（作用于主窗口）：",
      "demo.snapLeft": "左半屏",
      "demo.snapRight": "右半屏",
      "demo.snapThird": "1/3 切换",
      "demo.snapTwoThirds": "2/3 切换",
      "demo.snapMax": "最大化",
      "demo.snapReset": "复位布局",
      "features.kicker": "极致性能",
      "features.title": "一个 1 MB 原生引擎，替代整套桌面效率工具链",
      "features.desc":
        "告别沉重的脚本运行时与菜单栏图标堆砌，所有核心高频能力均以 Rust + 原生 macOS 框架零延迟实现。",
      "features.f1Title": "多桌面快照与 Z-Order 精准还原",
      "features.f1Desc":
        "捕获跨显示器与多 Space 的每个窗口位置、尺寸及 WindowServer 前后堆叠顺序（zIndex）。即便某个桌面重叠了 3 个最大化应用，并行按 PID 排版 + 自底向上堆叠也能确保还原后置顶顺序丝毫不差。",
      "features.f2Title": "原生 4 标签设置与快捷键录制",
      "features.f2Desc":
        "内置纯中文 / 纯英文一键切换、可视化快捷键录制器、独立会话管理页与深色 HUD 面板，并支持隐藏菜单栏图标。",
      "features.f3Title": "Option + 1..6 零监控秒切桌面",
      "features.f3Desc":
        "基于原生 Carbon RegisterEventHotKey 实现 ⌥1–6 瞬切桌面与 ⇧⌥1–6 移动当前窗口，彻底告别全局 CGEventTap 键盘监控。",
      "features.f4Title": "当前桌面瞬启（⌥⌘W 访达 & ⌘L 应用库）",
      "features.f4Desc":
        "在当前桌面直接唤出 ~/Downloads 访达窗口，告别 macOS 自动跳去其他桌面的烦恼；支持 ⌘L 切换应用库及无限自定义热键。",
      "features.f5Title": "内置 0ms 窗口分屏引擎",
      "features.f5Desc":
        "上下左右半屏、最大化、⌃⌘T（1/3）与 ⌃⌘Y（2/3）循环切换以及跨显示器穿梭，无需再常驻 Rectangle 或 Magnet。",
      "features.f6Title": "< 2ms 原生 EventKit 极速提醒",
      "features.f6Desc":
        "按下 ⌥⌘R 或在面板输入 r 明天下午3点开会 #工作 / r 30分钟后关火，通过 EKEventStore 直接写入 Apple 提醒事项并自动设定闹钟——全程无需弹出笨重的 Reminders.app。",
      "cli.kicker": "轻量 · CLI · AI 原生",
      "cli.title": "极致克制的资源占用，原生拥抱 CLI 与 AI 编程助手",
      "cli.desc":
        "既可以像 tmux 一样在终端编排桌面，也能用一句自然语言让 Claude Code、Antigravity 或 Cursor 精准修改配置。",
      "cli.compareTitle": "资源占用直观对比",
      "cli.spacemuxNote":
        "单二进制，0–1 个菜单栏图标，涵盖快照 + 分屏 + 切桌面 + 极速提醒",
      "cli.legacyName": "传统三件套（Hammerspoon + Rectangle + Alfred）",
      "cli.legacyNote": "3 个常驻进程与菜单栏图标，多份脚本与偏好设置分散维护",
      "cli.badge1": "零 Electron / 零 Lua 运行时",
      "cli.badge2": "Universal (M 芯片 + Intel)",
      "cli.badge3": "MIT 开源免费",
      "cli.aiPromptLabel": "对任意 AI 助手说一句话（无需复杂 MCP）：",
      "cli.aiPromptText":
        "“先运行 spacemux ai，然后帮我把 ⌥⌘T 绑定为打开 Ghostty，切换会话时保留微信不退出，并热重载 Spacemux。”",
      "shortcuts.kicker": "键盘优先",
      "shortcuts.title": "开箱即用的默认快捷键（设置面板全可自定义）",
      "shortcuts.colKey": "快捷键",
      "shortcuts.colAction": "功能说明",
      "shortcuts.s1": "呼出高对比度会话与命令面板（选中后 ⌘⌫ 直接删除会话）",
      "shortcuts.s2": "预览并保存 / 覆盖当前多桌面工作区快照",
      "shortcuts.s3": "呼出专用删除会话面板",
      "shortcuts.s4": "毫秒级一键切换至 1–9 号工作区槽位",
      "shortcuts.s5": "呼出 EventKit 极速提醒输入框（<2ms 直写 Apple 提醒事项）",
      "shortcuts.s6": "在当前桌面直接打开 / 聚焦访达（~/Downloads），绝不跨桌面跳转",
      "shortcuts.s7": "一键开关 macOS 原生应用库（Apps.app / Launchpad）",
      "shortcuts.s8": "瞬切桌面 1–6 或将当前窗口移至指定桌面（零键盘监控）",
      "shortcuts.s9": "0ms 四向半屏与最大化分屏（支持多显示器连续跨屏）",
      "shortcuts.s10": "1/3 与 2/3 窗口宽度循环切换",
      "cta.title": "10 秒上手，把多桌面秩序交还给肌肉记忆",
      "cta.desc":
        "免费开源，支持 macOS 13 Ventura 及以上版本（Apple Silicon & Intel Universal）。",
      "cta.copyBrew": "复制 Homebrew 安装命令",
      "cta.downloadDmg": "下载最新 .dmg",
      "cta.star": "前往 GitHub Star",
      toastCopied: "已复制到剪贴板",
      toastCode: "已切换至「专注编程」· 18ms 还原 3 桌面与 Z-Order",
      toastPaper: "已清退无关窗口 · 精准还原「论文研读」Z-Order 层级",
      toastRemind: "✓ 1.4ms 已通过 EventKit 写入 Apple 提醒事项（无弹窗）",
      toastSnap: "0ms 原生分屏已应用",
    },
    en: {
      pageTitle: "Spacemux — tmux for macOS Desktops",
      "nav.demo": "Live Demo",
      "nav.features": "Features",
      "nav.cli": "CLI & AI",
      "nav.shortcuts": "Shortcuts",
      "nav.install": "Install",
      "hero.eyebrow": "Pure Rust + AppKit / SkyLight / EventKit · macOS 13+ Universal",
      "hero.title": "tmux for macOS Desktops.",
      "hero.subtitle":
        "Save, detach, and millisecond-attach your entire multi-Space macOS desktop — with exact WindowServer Z-order, native Shortcut Recorder, 0ms window snapping, Left-Option Space switching, EventKit Reminders, and AI-native CLI.",
      "hero.copy": "Copy",
      "hero.copied": "✓ Copied",
      "hero.download": "Download Universal .dmg",
      "hero.releases": "All Releases",
      "hero.tipBadge": "Direct .dmg Tip",
      "hero.tipText":
        "Homebrew auto-clears quarantine. If opening the .dmg directly for the first time, run:",
      "hero.copyShort": "Copy",
      "stats.binary": "Single Binary",
      "stats.ram": "Resident RAM",
      "stats.reminder": "EventKit Reminder",
      "stats.tiling": "Tiling & Z-Order",
      "demo.kicker": "INTERACTIVE PREVIEW",
      "demo.title": "Switch Entire macOS Desktops Like tmux Sessions",
      "demo.desc":
        "Click a saved workspace snapshot or window-snapping hotkey below to preview Z-order restoration, the frosted-glass HUD palette, and 0ms tiling.",
      "demo.presetCode": "Deep Code",
      "demo.presetPaper": "Paper & Notes",
      "demo.presetRemind": "Quick Reminder",
      "demo.toggleHud": "Toggle HUD Palette",
      "demo.hudRemindTitle": "Quick Apple Reminders (EventKit <2ms)",
      "demo.hudRemindSub": "r Tomorrow 3pm Design Review #Work",
      "demo.snapLabel": "Try 0ms Window Snapping (active window):",
      "demo.snapLeft": "Left 1/2",
      "demo.snapRight": "Right 1/2",
      "demo.snapThird": "1/3 Cycle",
      "demo.snapTwoThirds": "2/3 Cycle",
      "demo.snapMax": "Maximize",
      "demo.snapReset": "Reset",
      "features.kicker": "BUILT FOR SPEED",
      "features.title": "One ~1 MB Native Engine Replacing Three Background Apps",
      "features.desc":
        "Ditch heavy scripting runtimes and cluttered menu bar icons. Every daily workflow runs natively in Rust + macOS frameworks with zero lag.",
      "features.f1Title": "Exact Multi-Space Snapshots & Z-Order Restore",
      "features.f1Desc":
        "Captures every window across all displays and Spaces along with its exact WindowServer front-to-back stacking order (zIndex). Parallel per-PID resizing + deterministic bottom-to-top stacking keeps the right overlapping window on top.",
      "features.f2Title": "Native 4-Tab Settings & Visual Shortcut Recorder",
      "features.f2Desc":
        "1-click pure English or Chinese UI switch, visual Shortcut Recorder, dedicated Sessions manager tab, dark HUD palette, and hideable menu bar icon.",
      "features.f3Title": "Zero-Monitoring Option + 1..6 Space Switch",
      "features.f3Desc":
        "Native Carbon RegisterEventHotKey switches Desktop 1–6 (⌥1–6) and moves the focused window (⇧⌥1–6) with zero CGEventTap keystroke monitoring.",
      "features.f4Title": "Quick Launch on Current Space (⌥⌘W Finder & ⌘L Apps)",
      "features.f4Desc":
        "Summon Finder (~/Downloads) right on your current Space without macOS jumping you away, toggle native App Library, and add unlimited custom hotkeys.",
      "features.f5Title": "Built-In 0ms Window Tiler",
      "features.f5Desc":
        "Instant halves, maximize, ⌃⌘T (1/3) and ⌃⌘Y (2/3) cycling, plus cross-monitor wrap — no need to keep Rectangle or Magnet running.",
      "features.f6Title": "< 2ms Native EventKit Reminders",
      "features.f6Desc":
        "Press ⌥⌘R or type r call Bob tomorrow 9am #Work in the palette to write straight to Apple Reminders via EKEventStore with automatic alarms — zero Reminders.app popup.",
      "cli.kicker": "ULTRA-LIGHTWEIGHT & AI-NATIVE",
      "cli.title": "Minimal Footprint, Built for Terminals and AI Coding Agents",
      "cli.desc":
        "Script desktop sessions from the shell like tmux, or customize your setup in one sentence with Claude Code, Antigravity, Cursor, or Codex.",
      "cli.compareTitle": "Footprint Comparison",
      "cli.spacemuxNote":
        "Single binary, 0–1 menu bar icon: sessions + snapping + Spaces + reminders",
      "cli.legacyName": "Typical Stack (Hammerspoon + Rectangle + Alfred)",
      "cli.legacyNote":
        "3 background processes & menu bar icons, scattered Lua/GUI configs",
      "cli.badge1": "Zero Electron / Lua Runtime",
      "cli.badge2": "Universal (Apple Silicon + Intel)",
      "cli.badge3": "MIT Open Source",
      "cli.aiPromptLabel": "Tell any AI assistant in one sentence (zero MCP setup):",
      "cli.aiPromptText":
        "\"Run spacemux ai, then bind ⌥⌘T to open Ghostty, keep Slack alive on session switch, and reload Spacemux.\"",
      "shortcuts.kicker": "KEYBOARD-FIRST",
      "shortcuts.title": "Sensible Default Shortcuts (All Customizable in Settings)",
      "shortcuts.colKey": "Shortcut",
      "shortcuts.colAction": "Action",
      "shortcuts.s1":
        "Open high-contrast Session & Command Palette (⌘⌫ deletes selected session)",
      "shortcuts.s2": "Preview and save / overwrite current multi-Space session",
      "shortcuts.s3": "Open dedicated Delete Session palette",
      "shortcuts.s4": "Instant attach saved session slots 1–9",
      "shortcuts.s5": "Quick Add to Apple Reminders via EventKit (<2ms)",
      "shortcuts.s6": "Open / focus Finder (~/Downloads) on current Space",
      "shortcuts.s7": "Toggle macOS native App Library (Apps.app / Launchpad)",
      "shortcuts.s8": "Switch to Desktop 1–6 or move focused window (zero keystroke monitoring)",
      "shortcuts.s9": "0ms window tiling (Left/Right/Top/Bottom/Maximize)",
      "shortcuts.s10": "Cycle 1/3 and 2/3 window widths",
      "cta.title": "10 Seconds to Install. Milliseconds to Switch.",
      "cta.desc":
        "Free and open source for macOS 13 Ventura and later (Apple Silicon & Intel Universal).",
      "cta.copyBrew": "Copy Homebrew Command",
      "cta.downloadDmg": "Download Latest .dmg",
      "cta.star": "Star on GitHub",
      toastCopied: "Copied to clipboard",
      toastCode: "Attached 'Deep Code' · Restored 3 Spaces & Z-Order in 18ms",
      toastPaper: "Cleaned stray windows · Restored 'Paper & Notes' exact Z-Order",
      toastRemind: "✓ Saved to Apple Reminders in 1.4ms via EventKit (zero popup)",
      toastSnap: "0ms native window snap applied",
    },
  };

  let currentLang = detectLang();
  let currentPreset = "code";
  let thirdToggle = false;
  let twoThirdsToggle = false;
  let stageToastTimer = null;
  let globalToastTimer = null;

  function detectLang() {
    try {
      const saved = localStorage.getItem("spacemux_lang");
      if (saved === "zh" || saved === "en") return saved;
    } catch (_) {}
    return navigator.language && navigator.language.toLowerCase().startsWith("zh")
      ? "zh"
      : "en";
  }

  function applyLanguage(lang) {
    currentLang = lang === "en" ? "en" : "zh";
    try {
      localStorage.setItem("spacemux_lang", currentLang);
    } catch (_) {}
    document.documentElement.lang = currentLang === "zh" ? "zh-CN" : "en";
    const dict = I18N[currentLang];
    document.title = dict.pageTitle;

    document.querySelectorAll("[data-i18n]").forEach((el) => {
      const key = el.getAttribute("data-i18n");
      if (dict[key]) el.textContent = dict[key];
    });

    document.querySelectorAll(".lang-btn").forEach((btn) => {
      btn.classList.toggle("active", btn.dataset.lang === currentLang);
    });

    renderPreset(currentPreset, false);
  }

  function showGlobalToast(message) {
    const el = document.getElementById("global-toast");
    if (!el) return;
    el.textContent = message;
    el.classList.add("show");
    clearTimeout(globalToastTimer);
    globalToastTimer = setTimeout(() => el.classList.remove("show"), 2200);
  }

  function showStageToast(message) {
    const el = document.getElementById("stage-toast");
    if (!el) return;
    el.textContent = message;
    el.classList.add("show");
    clearTimeout(stageToastTimer);
    stageToastTimer = setTimeout(() => el.classList.remove("show"), 2600);
  }

  async function copyText(text, triggerBtn) {
    try {
      await navigator.clipboard.writeText(text);
    } catch (_) {
      const ta = document.createElement("textarea");
      ta.value = text;
      ta.style.position = "fixed";
      ta.style.opacity = "0";
      document.body.appendChild(ta);
      ta.select();
      document.execCommand("copy");
      document.body.removeChild(ta);
    }
    showGlobalToast(I18N[currentLang].toastCopied);
    if (triggerBtn && triggerBtn.classList.contains("btn-copy")) {
      const prev = triggerBtn.textContent;
      triggerBtn.textContent = I18N[currentLang]["hero.copied"];
      triggerBtn.classList.add("copied");
      setTimeout(() => {
        triggerBtn.textContent = I18N[currentLang]["hero.copy"] || prev;
        triggerBtn.classList.remove("copied");
      }, 1600);
    }
  }

  /* Interactive macOS Desktop Stage */
  const PRESETS = {
    code: {
      space: "1",
      app: "Ghostty",
      sessionZh: "会话: 专注编程",
      sessionEn: "Session: Deep Code",
      hudOpen: false,
      hudInputZh: "搜索会话，或输入 r <提醒内容>...",
      hudInputEn: "Search sessions or type r <reminder>...",
      windows: [
        {
          id: "win-1",
          left: "3%",
          top: "5%",
          width: "52%",
          height: "88%",
          zIndex: 6,
          title: "Ghostty — ~/spacemux",
          zLabel: "zIndex: 0 · Top",
          body: `<div class="code-line"><span class="c-muted">$</span> <span class="c-cyan">spacemux</span> attach -t DeepCode</div>
                 <div class="code-line"><span class="c-emerald">✓</span> Restored 3 Spaces · 4 windows in <span class="c-blue">18ms</span></div>
                 <div class="code-line"><span class="c-emerald">✓</span> Exact WindowServer Z-order preserved</div>
                 <div class="code-line"><span class="c-muted">$</span> cargo test --release</div>
                 <div class="code-line"><span class="c-emerald">test result: ok.</span> 24 passed; 0 failed</div>`,
        },
        {
          id: "win-2",
          left: "57%",
          top: "5%",
          width: "40%",
          height: "45%",
          zIndex: 4,
          title: "Cursor — src/engine.rs",
          zLabel: "zIndex: 1",
          body: `<div class="code-line"><span class="c-blue">pub fn</span> restore_z_order(wins: &amp;[Win]) {</div>
                 <div class="code-line">&nbsp;&nbsp;<span class="c-emerald">stack_bottom_to_top</span>(wins);</div>
                 <div class="code-line">}</div>`,
        },
        {
          id: "win-3",
          left: "57%",
          top: "53%",
          width: "40%",
          height: "40%",
          zIndex: 3,
          title: "Safari — localhost:3000",
          zLabel: "zIndex: 2",
          body: `<div class="mini-browser-bar">https://amosqiang.github.io/spacemux/</div>
                 <div class="mini-cards"><span></span><span></span><span></span></div>`,
        },
      ],
    },
    paper: {
      space: "2",
      app: "Preview",
      sessionZh: "会话: 论文研读",
      sessionEn: "Session: Paper & Notes",
      hudOpen: false,
      hudInputZh: "搜索会话，或输入 r <提醒内容>...",
      hudInputEn: "Search sessions or type r <reminder>...",
      windows: [
        {
          id: "win-1",
          left: "3%",
          top: "5%",
          width: "63%",
          height: "88%",
          zIndex: 6,
          title: "Preview — Attention_Is_All_You_Need.pdf",
          zLabel: "zIndex: 0 · Top",
          body: `<div class="code-line"><span class="c-blue">Section 3.2</span> Multi-Head Attention</div>
                 <div class="code-line"><span class="c-muted">Attention(Q, K, V) = softmax(QKᵀ / √d_k) V</span></div>
                 <div class="code-line"><span class="c-emerald">●</span> Highlight synced · Space 2 locked</div>
                 <div class="code-line"><span class="c-muted">Stray Finder &amp; chat popups auto-cleaned</span></div>`,
        },
        {
          id: "win-2",
          left: "68%",
          top: "5%",
          width: "29%",
          height: "88%",
          zIndex: 5,
          title: "Obsidian — Notes.md",
          zLabel: "zIndex: 1",
          body: `<div class="code-line"><span class="c-cyan"># Reading Notes</span></div>
                 <div class="code-line">- Scaled dot-product</div>
                 <div class="code-line">- Positional encoding</div>
                 <div class="code-line"><span class="c-emerald">- [x]</span> Compare runtime</div>`,
        },
        {
          id: "win-3",
          left: "12%",
          top: "14%",
          width: "56%",
          height: "74%",
          zIndex: 2,
          title: "Zotero — References (Stacked Behind)",
          zLabel: "zIndex: 2 · Behind",
          body: `<div class="mini-browser-bar">arXiv:1706.03762 · BibTeX Library</div>`,
        },
      ],
    },
    remind: {
      space: "1",
      app: "Spacemux HUD",
      sessionZh: "EventKit 极速提醒",
      sessionEn: "EventKit Quick Remind",
      hudOpen: true,
      hudInputZh: "r 明天下午3点产品评审 #工作",
      hudInputEn: "r Tomorrow 3pm Design Review #Work",
      windows: null,
    },
  };

  function setActiveSpacePill(spaceNum) {
    document.querySelectorAll(".space-pill").forEach((p) => {
      p.classList.toggle("active", p.dataset.space === String(spaceNum));
    });
  }

  function renderPreset(presetKey, announce = true) {
    currentPreset = presetKey;
    const cfg = PRESETS[presetKey] || PRESETS.code;

    document.querySelectorAll(".preset-btn").forEach((btn) => {
      const isActive = btn.dataset.preset === presetKey;
      btn.classList.toggle("active", isActive);
      btn.setAttribute("aria-selected", String(isActive));
    });

    document.querySelectorAll(".hud-row").forEach((row) => {
      row.classList.toggle("active", row.dataset.hudPreset === presetKey);
    });

    const appEl = document.getElementById("stage-active-app");
    const sessEl = document.getElementById("stage-session-label");
    if (appEl) appEl.textContent = cfg.app;
    if (sessEl) sessEl.textContent = currentLang === "zh" ? cfg.sessionZh : cfg.sessionEn;
    setActiveSpacePill(cfg.space);

    const hud = document.getElementById("hud-palette");
    const hudInput = document.getElementById("hud-input-text");
    if (hud) {
      hud.classList.toggle("open", !!cfg.hudOpen);
      hud.setAttribute("aria-hidden", String(!cfg.hudOpen));
    }
    if (hudInput) {
      hudInput.textContent = currentLang === "zh" ? cfg.hudInputZh : cfg.hudInputEn;
    }

    const wins = cfg.windows || PRESETS.code.windows;
    wins.forEach((w, idx) => {
      const el = document.getElementById(w.id);
      if (!el) return;
      el.style.left = w.left;
      el.style.top = w.top;
      el.style.width = w.width;
      el.style.height = w.height;
      el.style.zIndex = String(w.zIndex);
      el.classList.toggle("focused", idx === 0);
      const t = document.getElementById(`${w.id}-title`);
      const z = document.getElementById(`${w.id}-z`);
      const b = document.getElementById(`${w.id}-body`);
      if (t) t.textContent = w.title;
      if (z) z.textContent = w.zLabel;
      if (b) b.innerHTML = w.body;
    });

    if (announce) {
      const dict = I18N[currentLang];
      if (presetKey === "code") showStageToast(dict.toastCode);
      if (presetKey === "paper") showStageToast(dict.toastPaper);
      if (presetKey === "remind") showStageToast(dict.toastRemind);
    }
  }

  function applySnap(mode) {
    const win1 = document.getElementById("win-1");
    const hud = document.getElementById("hud-palette");
    if (!win1) return;
    if (hud) {
      hud.classList.remove("open");
      hud.setAttribute("aria-hidden", "true");
    }

    if (mode === "reset") {
      renderPreset(currentPreset === "remind" ? "code" : currentPreset, false);
      return;
    }

    win1.style.top = "4%";
    win1.style.height = "92%";
    win1.style.zIndex = "10";

    if (mode === "left") {
      win1.style.left = "2%";
      win1.style.width = "47.5%";
    } else if (mode === "right") {
      win1.style.left = "50.5%";
      win1.style.width = "47.5%";
    } else if (mode === "third") {
      thirdToggle = !thirdToggle;
      win1.style.left = thirdToggle ? "2%" : "65%";
      win1.style.width = "33%";
    } else if (mode === "two-thirds") {
      twoThirdsToggle = !twoThirdsToggle;
      win1.style.left = twoThirdsToggle ? "2%" : "32%";
      win1.style.width = "66%";
    } else if (mode === "max") {
      win1.style.left = "2%";
      win1.style.width = "96%";
    }

    showStageToast(I18N[currentLang].toastSnap);
  }

  /* Dynamic GitHub Release & Stars Hydration */
  async function hydrateGitHubMetadata() {
    try {
      const [relRes, repoRes] = await Promise.all([
        fetch("https://api.github.com/repos/Amosqiang/spacemux/releases/latest"),
        fetch("https://api.github.com/repos/Amosqiang/spacemux"),
      ]);

      if (relRes.ok) {
        const rel = await relRes.json();
        const tag = rel.tag_name || FALLBACK_VERSION;
        const navVer = document.getElementById("nav-version");
        const dmgVer = document.getElementById("dmg-version-tag");
        if (navVer) navVer.textContent = tag;
        if (dmgVer) dmgVer.textContent = tag;

        const universalAsset = (rel.assets || []).find(
          (a) => typeof a.name === "string" && a.name.endsWith("-universal.dmg")
        );
        const dmgUrl = universalAsset ? universalAsset.browser_download_url : FALLBACK_DMG;
        const heroDmg = document.getElementById("dmg-download-btn");
        const bottomDmg = document.getElementById("bottom-dmg-btn");
        if (heroDmg) heroDmg.href = dmgUrl;
        if (bottomDmg) bottomDmg.href = dmgUrl;
      }

      if (repoRes.ok) {
        const repo = await repoRes.json();
        const starEl = document.getElementById("gh-stars");
        if (starEl && typeof repo.stargazers_count === "number" && repo.stargazers_count > 0) {
          starEl.textContent = `★ ${repo.stargazers_count}`;
          starEl.hidden = false;
        }
      }
    } catch (_) {
      // Graceful fallback already baked into HTML
    }
  }

  /* Wire Up Events */
  function init() {
    // Language switch
    document.querySelectorAll(".lang-btn").forEach((btn) => {
      btn.addEventListener("click", () => applyLanguage(btn.dataset.lang));
    });

    // Copy buttons
    document.querySelectorAll("[data-copy-target]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const target = document.getElementById(btn.getAttribute("data-copy-target"));
        if (target) copyText(target.textContent.trim(), btn);
      });
    });

    document.querySelectorAll("[data-copy-text]").forEach((btn) => {
      btn.addEventListener("click", () => {
        copyText(btn.getAttribute("data-copy-text"), btn);
      });
    });

    // Preset tabs
    document.querySelectorAll(".preset-btn").forEach((btn) => {
      btn.addEventListener("click", () => renderPreset(btn.dataset.preset, true));
    });

    // HUD toggle & rows
    const toggleHudBtn = document.getElementById("toggle-hud-btn");
    const hud = document.getElementById("hud-palette");
    if (toggleHudBtn && hud) {
      toggleHudBtn.addEventListener("click", () => {
        const isOpen = hud.classList.toggle("open");
        hud.setAttribute("aria-hidden", String(!isOpen));
      });
    }

    document.querySelectorAll(".hud-row").forEach((row) => {
      row.addEventListener("click", () => {
        renderPreset(row.dataset.hudPreset, true);
      });
    });

    // Space pills in mock menubar
    document.querySelectorAll(".space-pill").forEach((pill) => {
      pill.addEventListener("click", () => {
        setActiveSpacePill(pill.dataset.space);
        renderPreset(pill.dataset.space === "2" ? "paper" : "code", true);
      });
    });

    // Snap buttons
    document.querySelectorAll(".snap-btn").forEach((btn) => {
      btn.addEventListener("click", () => applySnap(btn.dataset.snap));
    });

    // Terminal tabs
    document.querySelectorAll(".term-tab").forEach((tab) => {
      tab.addEventListener("click", () => {
        const target = tab.dataset.termTab;
        document.querySelectorAll(".term-tab").forEach((t) => {
          t.classList.toggle("active", t.dataset.termTab === target);
        });
        const tmuxEl = document.getElementById("term-tmux");
        const aiEl = document.getElementById("term-ai");
        if (tmuxEl) tmuxEl.hidden = target !== "tmux";
        if (aiEl) aiEl.hidden = target !== "ai";
      });
    });

    applyLanguage(currentLang);
    hydrateGitHubMetadata();
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})();
