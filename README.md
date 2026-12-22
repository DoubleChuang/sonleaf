<div align="center">

<img src="docs/assets/sonleaf-hero-banner.jpg" alt="Sonleaf 聲箋 — Local-First Open-Source Meeting Recorder for Apple Ecosystem" width="100%" />

# Sonleaf 聲箋

**Open-source, local-first, Bring-Your-Own-Key (BYOK) meeting recorder and AI minutes workspace for macOS, iPhone, iPad, and Apple Watch.**

[![License: MIT](https://img.shields.io/badge/License-MIT-0ea5a4.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/Platform-macOS%2014%2B%20%7C%20iOS%2017%2B%20%7C%20watchOS%2010%2B-111827.svg)](#quick-start)
[![Swift](https://img.shields.io/badge/Swift-6.0-F05138.svg)](#quick-start)
[![Privacy](https://img.shields.io/badge/Telemetry-Zero-10b981.svg)](PRIVACY.md)

[English](README.md) · [繁體中文](README.zh-Hant.md) · [Security](SECURITY.md) · [Privacy](PRIVACY.md) · [Contributing](CONTRIBUTING.md)

*Created & open-sourced by **OlK***

</div>

---

## Why Sonleaf?

Most AI meeting recorders lock your audio behind monthly subscriptions, upload recordings to proprietary servers by default, or inject bots into your calls.

**Sonleaf (聲箋)** takes the opposite approach:

- **Record first, AI optional**: Start recording immediately with zero account sign-in and zero API keys required.
- **No meeting bots**: Captures system audio natively via macOS `ScreenCaptureKit` (Microsoft Teams, Zoom, Google Meet, WeChat, Tencent/VooV Meeting, browsers) and microphone input via `AVAudioEngine` — silently and locally.
- **True BYOK across 12+ AI providers**: Paste your own API key (stored only in Apple Keychain, bound to provider + base URL) and pick from live-discovered models — or transcribe on-device with **Apple Speech**.
- **On-device Live Bilingual Notes (macOS 26+, opt-in)**: Generate real-time Chinese/English highlights, decisions, and action items locally using Apple Speech + Apple Intelligence (`FoundationModels`) + Apple `Translation`.
- **Own your archive**: Save `.m4a` recordings locally, in iCloud Drive, Google Drive, or any custom folder, and optionally export structured minutes to **Notion**, **Obsidian**, **Email (Apple Mail / SMTP / Resend / SendGrid)**, or **Webhooks (Slack / Discord / custom JSON)**.
- **Three built-in UI languages**: Instant per-device switching across **Traditional Chinese (繁體中文)**, **Simplified Chinese (简体中文)**, and **English**.

---

## Screenshots

<div align="center">

| macOS AI Provider & Model Picker | iPhone Onboarding (English) | iPhone Onboarding (繁體中文) |
| :---: | :---: | :---: |
| <img src="docs/assets/mac-model-picker.png" alt="macOS Model Picker" width="380" /> | <img src="docs/assets/iphone-onboarding-en.png" alt="iPhone Onboarding EN" width="175" /> | <img src="docs/assets/iphone-onboarding-zh-hant.png" alt="iPhone Onboarding ZH-Hant" width="175" /> |

</div>

<div align="center">
<img src="docs/assets/sonleaf-architecture-card.jpg" alt="Sonleaf Architecture Overview" width="92%" />
</div>

---

## Key Features

### 1. Native Apple Ecosystem Capture
- **macOS (`SonleafMac`)**: Menu bar + full workspace app supporting **Internal System Audio** (`ScreenCaptureKit` or virtual loopback), **External Microphone**, and **Dual-Track Mix**, plus optional smart slide/screen capture for visual meeting briefs.
- **iPhone & iPad (`SonleafApple`)**: Background-safe external mic capture with rolling segment recovery (`ResilientAudioSegmentManager`) and internal app audio via **ReplayKit Broadcast Extension** (`MeetingRecorderBroadcastExtension`), plus post-recording local speaker labeling.
- **Apple Watch (`MeetingRecorderWatch`)**: Standalone wrist recording with rolling transfer over `WatchConnectivity`, plus remote start/stop control of iPhone recording.

### 2. Bring Your Own Key — 12+ AI Providers & Apple Speech
| Capability | Supported Providers |
| :--- | :--- |
| **Audio Transcription + Minutes** | Google Gemini, OpenAI, Groq, Mistral, Together AI |
| **Minutes (paired with Apple Speech or another transcriber)** | Anthropic Claude, DeepSeek, OpenRouter, xAI, Cohere, Qwen International, Cerebras |
| **Custom Hosted / Local Gateways** | Any OpenAI-compatible HTTPS endpoint (or loopback `localhost` / `127.0.0.1` for Ollama / LM Studio) |
| **On-Device Speech** | Apple `SFSpeechRecognizer` (macOS & iOS) |

- Split-provider support: mix one provider for audio transcription and another for meeting minutes (e.g., Apple Speech or Groq Whisper + Claude / DeepSeek / Gemini).
- Live model discovery via provider `/models` endpoints — no manual model ID typing.
- Automatic cloud processing starts **off** by default so nothing leaves your device without your consent.

### 3. On-Device Live Bilingual Notes (macOS 26+, Opt-In)
- Select your primary spoken language (**Cantonese**, **English**, or **Mandarin**) before starting a recording on macOS, or leave it **Off** (default).
- Streams live audio through on-device speech recognition, extracts timestamped **Highlights**, **Decisions**, and **Actions** in both formal Traditional Chinese and English, and keeps the draft strictly on your Mac.

### 4. Flexible Multi-Destination Delivery
- **Obsidian / Markdown Vault**: Writes structured `.md` transcripts and minutes directly into your chosen vault folder (link-only media invariant — raw audio is never duplicated).
- **Notion**: Publishes structured meeting cards with executive summary, decisions, and action checklists to your Notion database or parent page.
- **Google Drive**: Supports local synced folder or Google Drive REST API upload.
- **Email**: Native Apple Mail compose draft, direct SMTP with TLS/STARTTLS, or Resend / SendGrid API, with Chinese, English, or Bilingual executive recap templates.
- **Webhooks**: Slack Block Kit, Discord Embeds, or generic JSON over HTTPS.

---

## Security & Privacy Highlights

- **Zero backend & zero telemetry**: Sonleaf never contacts any developer server.
- **Minimal macOS App Sandbox**: Only 5 entitlements (`app-sandbox`, `network.client`, `device.audio-input`, `files.user-selected.read-write`, `files.bookmarks.app-scope`). Zero subprocess/shell execution (`Process()`), zero LaunchAgent injection, zero custom URL schemes.
- **Destination-Bound Keychain**: Credentials live exclusively in Apple Keychain (`ThisDeviceOnly`) and are invalidated if you switch provider type or base URL.
- **Ephemeral, No-Redirect HTTP Client**: Prevents credential forwarding on HTTP redirects and enforces HTTPS for all non-loopback endpoints.
- **Automated Bundle Verification**: `SonleafMac/scripts/verify_public.py` fails closed on unexpected files, extra entitlements, or secret patterns.

See [SECURITY.md](SECURITY.md) and [PRIVACY.md](PRIVACY.md) for details.

---

## Repository Structure

```text
sonleaf/
├── SonleafMac/                  # Native macOS app, MacRecorderCore, CLI utilities, tests & DMG scripts
│   ├── Package.swift
│   ├── Sources/
│   │   ├── App/                 # SwiftUI workspace, menu bar, onboarding, settings, Live Bilingual Notes
│   │   ├── Core/                # ScreenCaptureKit, AVAudioEngine, LiveAudioFeed, LiveBilingualNotes
│   │   ├── CLI/                 # Headless audio capture utility
│   │   └── SpeechTranscriber/   # On-device Apple Speech CLI
│   ├── Resources/               # Sandboxed Info.plist, Entitlements, PrivacyInfo, AppIcon, 3-lang strings
│   ├── Tests/
│   └── scripts/                 # build_app.sh, build_dmg.sh, verify_public.py
├── SonleafApple/                # Shared SwiftPM libraries + iOS / iPadOS / watchOS Xcode project
│   ├── Package.swift
│   ├── Sources/
│   │   ├── MeetingRecorderCore/ # Audio config, App Group storage, resilient segments, 3-lang catalog
│   │   └── MeetingRecorderKit/  # 12+ AI providers, destination-bound Keychain, Notion/Obsidian/Email/Drive/Webhook
│   ├── MeetingRecorderIOS/
│   ├── MeetingRecorderBroadcastExtension/
│   ├── MeetingRecorderWatch/
│   ├── MeetingRecorderIOS.xcodeproj/
│   ├── Tests/
│   └── scripts/validate_ios_project.sh
└── docs/assets/                 # Banner, icon, architecture card, UI screenshots
```

---

## Quick Start

### Prerequisites
- macOS 14.0+ (macOS 26+ for on-device `FoundationModels` Live Bilingual Notes)
- Xcode 16+ / Swift 6.0+

### 1. Build & Verify macOS App
```bash
git clone https://github.com/OwenLi725/sonleaf.git
cd sonleaf

# Run all Swift tests, compile Release binary, package sandboxed Sonleaf.app, and run verify_public.py
./SonleafMac/scripts/build_app.sh /tmp/Sonleaf.app

# Launch the app
open /tmp/Sonleaf.app
```

To package a DMG locally:
```bash
./SonleafMac/scripts/build_dmg.sh --preview /tmp/Sonleaf-Preview.dmg
```

### 2. Build & Run iOS / iPadOS / watchOS App
```bash
# Validate project structure, entitlements, SwiftPM tests, and iOS Simulator build
./SonleafApple/scripts/validate_ios_project.sh
```

Then open `SonleafApple/MeetingRecorderIOS.xcodeproj` in Xcode:
1. Select your **Development Team** under Signing & Capabilities.
2. Update the Bundle Identifier prefix (`dev.olk.sonleaf`) and App Group (`group.dev.olk.sonleaf`) to your own unique identifier if deploying to a physical device.
3. Select the **`MeetingRecorderIOS`** scheme and run on your iPhone, iPad, or Simulator.

---

## License

Released under the [MIT License](LICENSE). Copyright (c) 2026 **OlK**.
