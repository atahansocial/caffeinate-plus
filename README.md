> [!WARNING]
> **This is a "vibecoded" project.** Most of the code was written with AI assistance and has not been audited by a professional software engineering team. It is provided **as-is**, with no warranty of any kind. Always inspect the source code and build script before running commands with administrator privileges (`pmset -a disablesleep`), and verify power/sleep behavior on your own Mac.

<div align="center">

<img src="assets/banner-dark.png" alt="Caffeinate+ Banner" width="100%" />

<br/><br/>

# Caffeinate+

[![CI](https://github.com/atahansocial/caffeinate-plus/actions/workflows/ci.yml/badge.svg)](https://github.com/atahansocial/caffeinate-plus/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![macOS](https://img.shields.io/badge/macOS-14.0%2B%20(Apple%20Silicon)-1e293b.svg)](#)
[![Swift](https://img.shields.io/badge/Swift-Zero%20Dependencies-0f766e.svg)](#build-and-install)

**Native SwiftUI macOS menu bar utility for keep-awake assertions, per-power-source idle/lid-closed sleep rules, and scheduled sleep, restart, or shutdown timers.**

[Features](#features) · [Safety & Permissions](#safety-and-permissions) · [Architecture](#architecture) · [Build & Install](#build-and-install) · [Usage](#usage)

</div>

---

## Features

- **Native Keep Awake (`IOKit.pwr_mgt`)**
  - Holds power assertions natively via `IOPMAssertionCreateWithName` without spawning external subprocesses.
  - Supports **Indefinitely**, **30 Minutes**, **1 Hour**, **2 Hours**, **4 Hours**, and **8 Hours** presets, with an optional toggle to keep the system awake even when the lid is closed.
- **Per-Power-Source Sleep & Lid Rules**
  - Configure independent **Idle** and **Lid Closed** behaviors (`Sleep` vs. `Stay Awake`) separately for **On Power Adapter** and **On Battery**.
  - Continuously reconciles active `IOKit` assertions and `pmset` sleep state as power source changes.
- **One-Time Full Power Permission & Persistent Warning**
  - Prompts once on launch (or anytime via the top warning banner / Settings) to install a scoped `/etc/sudoers.d/caffeinate-plus` rule for `pmset` (`disablesleep`, `sleepnow`) and `shutdown` (`-h`, `-r`).
  - Displays a persistent warning indicator in both the menu bar icon and popover until full permission is granted; once granted, Caffeinate+ never prompts for a password again and restores normal sleep (`disablesleep 0`) on quit.
- **Countdown Timer (`Sleep` / `Restart` / `Shut Down`)**
  - Schedule Sleep, Restart, or Shut Down with quick presets or custom minutes, displaying a live countdown in the menu bar and sending a `UserNotifications` alert prior to execution.
- **Native Launch at Login & Zero-Dependency Build**
  - Registers via `SMAppService.mainApp` and compiles directly with Apple's `swiftc` (`build.sh` + procedural icon rendering in `make_icon.swift`)—no Xcode project file or third-party dependencies required.

---

## Safety and Permissions

| Feature / API | Mechanism | Requires Admin | Notes |
|---|---|---|---|
| Power source & battery level | `IOKit.ps` (`IOPSCopyPowerSourcesInfo`) | No | Read-only local telemetry |
| Keep Awake assertions | `IOKit.pwr_mgt` (`IOPMAssertionCreateWithName`) | No | Released automatically on timer end or app quit |
| Lid-closed & full power helper | `/etc/sudoers.d/caffeinate-plus` (`pmset` + `shutdown`) | Once on grant | Never prompts again; removable anytime in Settings |
| Sleep timer action | `sudo -n /usr/bin/pmset sleepnow` (or `pmset sleepnow`) | No (uses helper if granted) | Executes when countdown reaches zero |
| Restart / Shut Down timer | `sudo -n /sbin/shutdown -r/-h now` (or `System Events` fallback) | No (uses helper if granted) | Passwordless when full permission is granted |
| Launch at Login | `ServiceManagement` (`SMAppService`) | No | Standard macOS Login Items integration |

---

## Architecture

```text
CaffeinatePlusApp.swift
   ├── SystemReader (IOKit.ps / pmset -g) ──► Live PowerSource, battery %, SleepDisabled state
   ├── PowerManager (reconcile loop)
   │      ├── IOKit.pwr_mgt assertions (Idle / Display sleep prevention)
   │      ├── pmset -a disablesleep 0/1 (Lid-closed control + restoreOnQuit)
   │      └── Countdown Timer ──► pmset sleepnow / System Events (Restart / Shut Down)
   └── SwiftUI MenuBarExtra (.window) ──► ContentView + SettingsView
```

---

## Repository Structure

```text
caffeinate-plus/
├── assets/
│   ├── banner-dark.png        # 1280x640 README banner (dark-mode UI)
│   └── screenshot-dark.png    # 2x Retina dark-mode popover screenshot
├── CaffeinatePlusApp.swift    # Complete SwiftUI app, IOKit readers, PowerManager & UI views
├── Info.plist                 # Bundle metadata (LSUIElement=true, macOS 14.0+, AppleEvents usage)
├── build.sh                   # Compiles binary, renders AppIcon.icns, signs & installs to /Applications
├── make_icon.swift            # Procedural AppKit renderer generating AppIcon.iconset
├── CONTRIBUTING.md            # Contribution guidelines
├── CODE_OF_CONDUCT.md         # Contributor Covenant v2.1
├── SECURITY.md                # Safety & regression reporting policy
└── LICENSE                    # MIT License
```

---

## Build and Install

Requires **macOS 14.0+** and **Xcode Command Line Tools** (`xcode-select --install`).

```bash
git clone https://github.com/atahansocial/caffeinate-plus.git
cd caffeinate-plus
chmod +x build.sh
./build.sh
```

To build and install to `/Applications/Caffeinate+.app` without launching immediately:

```bash
./build.sh --no-launch
```

---

## Usage

1. Click the **Caffeinate+** icon in the menu bar.
2. Toggle **Keep Awake** and choose a duration (`Indefinitely`, `30 Minutes`, `1 Hour`, `2 Hours`, `4 Hours`, `8 Hours`).
3. Set independent **Idle** and **Lid Closed** rules under **On Power Adapter** and **On Battery**.
4. Use **Timer** to schedule `Sleep`, `Restart`, or `Shut Down` after a set number of minutes.
5. Open Settings inside the popover to toggle **Launch at Login** or manage the optional lid-sleep helper.

---

## License

MIT © [atahansocial](https://github.com/atahansocial)
