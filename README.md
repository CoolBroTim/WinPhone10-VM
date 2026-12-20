# WinPhone 10 VM — Windows 10 Mobile ARM64 Emulator for iOS

**Real Microsoft Windows 10 ARM64 + Metro Live Tiles (`Tablet Mode` + `MobileShell`) running at near-native ARM64→ARM64 JIT speed inside LiveContainer on iPhone 12 Pro Max (iOS 27, BariStore + StikDebug).**

Adapted from [`ammaarreshi/WindowsiOS`](https://github.com/ammaarreshi/WindowsiOS) & [`Leviidev/Henge`](https://github.com/Leviidev/Henge) (`GPL-2.0-or-later`; see [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)).

---

## Key Upgrades for iPhone 12 Pro Max + LiveContainer + iOS 27

1. **100% LiveContainer-Safe Binary:**
   - Removed the 384 MiB static `__DATA` BSS reserve so `dlopen()` inside LiveContainer stays compact and reliable.
   - Zero embedded dynamic frameworks — `libwinvm`, `libslirp`, `glib`, `libintl`, `pcre2`, and `libffi` are statically linked into a single Mach-O executable.
   - Zero special entitlements beyond standard `get-task-allow`.
   - Automatic `AF_UNIX` socket path length check for LiveContainer's deep container paths.
2. **Universal A14 + iOS 27 StikDebug / BariStore JIT (`ios/Sources/Native/winios_jit.c`):**
   - Supports **both** StikDebug/BariStore `BRK #0x69`/`#0xF00D` (`henge-jit.js` / `universal.js`) **and** direct `CS_DEBUGGED` dual-mapped RX/RW on non-TXM chips (A14 Bionic) on iOS 27.
   - Signal-guarded JIT self-test (`SIGTRAP` / `SIGBUS` / `SIGSEGV`) with automatic fallback sizing (`256 → 192 → 128 MiB`).
3. **6 GB RAM Jetsam-Tuned Profile:**
   - Defaults to **2560 MiB Guest RAM** (configurable `2048–3584 MiB` in-app) so Windows 10 ARM64 runs comfortably on a 6 GB iPhone 12 Pro Max without iOS Jetsam termination.
4. **Windows Phone 10 Mobile UI & Controls:**
   - Full-screen Metal display with zero-overhead GPU rotation (`0° / 90° / 180° / 270°`) and Aspect Fit/Fill toggle.
   - Rotation-aware direct touch input, two-finger scroll, long-press right-click, and optional Trackpad mode.
   - Authentic haptic bottom Windows Phone Navigation Bar:
     - `←` **Back** (tap: `Win+Backspace`, hold: `Win+Tab` Task View)
     - `⊞` **Start** (tap: real Windows 10 Tablet Mode Metro Live Tiles)
     - `🔍` **Search** (tap: `Win+S`, hold: `Win+A` Action Center)
     - `⋯` **Controls Drawer** (Keyboard, Touch/Trackpad, Right-Click, Rotate, Fit/Fill, Task Mgr, Power)
   - In-app **Files app importer** for `code.fd`, `vars.fd`, and `windows10m.hvsparse` / `.img`.

---

## Building the `.ipa` on Your Mac (0 GitHub Actions Minutes!)

```bash
brew install xcodegen meson ninja pkg-config
cd WinPhone10-VM
./scripts/build_ipa_mac.sh
```

Output: `build/WinPhone10VM.ipa` — AirDrop or copy to iPhone Files, import into **LiveContainer** via **BariStore**, and launch with **StikDebug JIT**!

---

## Building a Windows 10 ARM64 Mobile Disk Image (`windows10m.hvsparse`)

1. Download an official **Windows 10 ARM64 (21H2 / 22H2)** ESD/ISO (for authentic Microsoft Tablet Mode Metro Live Tiles) and EDK2 `QEMU_EFI.fd` (`work/code.fd`).
2. Run on your Apple Silicon Mac:
   ```bash
   make -j8 all
   python3 scripts/provision_win10_mobile_arm64.py --esd work/downloads/Win10_22H2_ARM64.esd
   ```
   *(Or run `python3 scripts/provision_win10_mobile_arm64.py --export-kit-only` to generate `work/mobile_kit/` containing offline Tablet Mode `.reg` + `setup_win10_mobile_shell.ps1` tweaks for any existing Windows 10 ARM64 image.)*
3. Inside Windows 10, optionally install [`ADeltaX/MobileShell`](https://github.com/ADeltaX/MobileShell) for the authentic Windows 10 Mobile status bar and navigation chrome.
4. Import `code.fd`, `vars.fd`, and `windows10m.hvsparse` inside **WinPhone 10 VM → Import Files** on your iPhone.
