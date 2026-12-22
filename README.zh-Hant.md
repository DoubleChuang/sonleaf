<div align="center">

<img src="docs/assets/sonleaf-hero-banner.jpg" alt="Sonleaf 聲箋 — Apple 全生態本機優先開源會議錄音與 AI 紀要工作台" width="100%" />

# Sonleaf 聲箋

**開源、本機優先、自帶金鑰（BYOK）的 macOS／iPhone／iPad／Apple Watch 原生會議錄音與 AI 紀要工作台。**

[![License: MIT](https://img.shields.io/badge/License-MIT-0ea5a4.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/Platform-macOS%2014%2B%20%7C%20iOS%2017%2B%20%7C%20watchOS%2010%2B-111827.svg)](#快速開始)
[![Swift](https://img.shields.io/badge/Swift-6.0-F05138.svg)](#快速開始)
[![Privacy](https://img.shields.io/badge/Telemetry-零遙測-10b981.svg)](PRIVACY.md)

[English](README.md) · [繁體中文](README.zh-Hant.md) · [安全性說明](SECURITY.md) · [隱私原則](PRIVACY.md) · [參與貢獻](CONTRIBUTING.md)

*由 **OlK** 開發並以 MIT 授權開源*

</div>

---

## 為什麼做 Sonleaf 聲箋？

市面上多數 AI 會議錄音軟體要不是綁定高額月費訂閱、預設把所有錄音上傳到開發者伺服器，就是在會議室裡插進一個尷尬的機器人。

**Sonleaf 聲箋** 走完全相反的路線：

- **開箱即錄，無需登入與金鑰**：打開就能直接錄音，不綁帳號、不綁訂閱；想整理逐字稿與紀要時再接上自己的 API Key。
- **不進會議室插機器人**：在 macOS 上直接以原生 `ScreenCaptureKit` 擷取電腦內部系統音訊（支援 Microsoft Teams、Zoom、Google Meet、WeChat、騰訊會議、瀏覽器等）與麥克風雙軌混音。
- **真正 BYOK，內建 12+ 家 AI 供應商＋Apple 本機語音**：API 金鑰僅保存在裝置本身的 Apple 鑰匙圈並綁定供應商與網址，支援自動拉取模型清單，不必手動記模型名稱。
- **本機「即時雙語紀要」（macOS 26+，選用）**：預設關閉；開啟後在錄音當下透過 Apple 語音辨識、Apple Intelligence（`FoundationModels`）與本機翻譯即時整理中英雙語重點、決定與待辦事項，資料不離本機。
- **檔案與筆記完全由你掌控**：支援儲存至 App 空間、iCloud Drive、Google Drive 或自訂資料夾，並可選配同步至 **Notion**、**Obsidian**、**電子郵件（Apple Mail／SMTP／Resend／SendGrid）** 與 **Webhook（Slack／Discord／自訂 JSON）**。
- **原生三語介面**：Mac、iPhone、iPad、Apple Watch 皆可獨立即時切換 **繁體中文**、**简体中文**、**English**。

---

## 介面預覽

<div align="center">

| macOS AI 供應商與模型選擇器 | iPhone 首次引導（繁體中文） | iPhone 首次引導（English） |
| :---: | :---: | :---: |
| <img src="docs/assets/mac-model-picker.png" alt="macOS 模型選擇器" width="380" /> | <img src="docs/assets/iphone-onboarding-zh-hant.png" alt="iPhone 繁體中文引導" width="175" /> | <img src="docs/assets/iphone-onboarding-en.png" alt="iPhone 英文引導" width="175" /> |

</div>

<div align="center">
<img src="docs/assets/sonleaf-architecture-card.jpg" alt="Sonleaf 聲箋 架構總覽" width="92%" />
</div>

---

## 核心功能

### 1. Apple 全生態原生錄音
- **macOS（`SonleafMac`）**：選單列快速錄音＋完整主工作台，支援「電腦內部聲音」、「外部麥克風」、「雙軌混音」，並可選配螢幕簡報擷取產出畫面 Brief。
- **iPhone & iPad（`SonleafApple`）**：支援背景與鎖屏安全分段錄音（防中斷自動救回）、ReplayKit 內部音訊廣播擴充，以及錄音後的本機發言人標記。
- **Apple Watch（`MeetingRecorderWatch`）**：手錶獨立長錄音並分段自動回傳 iPhone，亦可直接從手腕遙控 iPhone 開始／停止錄音。

### 2. 12+ 家 AI 供應商與本機語音
| 用途 | 內建預設供應商 |
| :--- | :--- |
| **語音轉逐字稿＋會議紀要** | Google Gemini、OpenAI、Groq、Mistral、Together AI |
| **會議紀要（搭配 Apple 語音或其他轉錄服務）** | Anthropic Claude、DeepSeek、OpenRouter、xAI、Cohere、Qwen International、Cerebras |
| **自架／相容端點** | 任何 OpenAI 相容 HTTPS 網址，或本機 loopback（`localhost`／`127.0.0.1`，如 Ollama／LM Studio） |
| **裝置端語音辨識** | Apple `SFSpeechRecognizer`（macOS & iOS） |

### 3. 安全與隱私邊界
- **零後端、零遙測**：沒有任何開發者伺服器或追蹤碼，所有請求皆由你的裝置直連你選擇的供應商。
- **嚴格 macOS App Sandbox**：僅申請 5 項最小權限（沙盒、網路用戶端、麥克風、使用者選取檔案、書籤），原始碼中無任何 `Process()` 外部指令執行、無 LaunchAgent 寫入、無自訂 URL Scheme 後門。
- **目的地綁定鑰匙圈**：金鑰以 `ThisDeviceOnly` 儲存於 Apple 鑰匙圈；更換供應商或端點網址會自動失效重填，絕不誤送金鑰至其他服務。
- **自動化上架安全閘門**：內建 `SonleafMac/scripts/verify_public.py`，對打包後的 `.app` 執行檔案白名單、權限白名單、Hardened Runtime 與敏感字串掃描。

---

## 快速開始

### 環境需求
- macOS 14.0 以上（若啟用本機 `FoundationModels` 即時雙語紀要需 macOS 26 以上）
- Xcode 16 以上／Swift 6.0 工具鏈

### 1. 編譯並驗證 macOS 版 Sonleaf 聲箋
```bash
git clone https://github.com/OwenLi725/sonleaf.git
cd sonleaf

# 執行完整單元測試、編譯 Release 版沙盒 App 並通過 verify_public.py 安全驗證
./SonleafMac/scripts/build_app.sh /tmp/Sonleaf.app

# 開啟使用
open /tmp/Sonleaf.app
```

如需在本機打包預覽用 DMG：
```bash
./SonleafMac/scripts/build_dmg.sh --preview /tmp/Sonleaf-Preview.dmg
```

### 2. 編譯並執行 iPhone／iPad／Apple Watch 版
```bash
# 檢查 Xcode 專案完整性、權限設定、SwiftPM 核心測試與 iOS 模擬器編譯
./SonleafApple/scripts/validate_ios_project.sh
```

用 Xcode 開啟 `SonleafApple/MeetingRecorderIOS.xcodeproj`：
1. 在 Signing & Capabilities 選擇你自己的 **Development Team**。
2. 如需安裝至實體 iPhone／Apple Watch，請將 Bundle Identifier（`dev.olk.sonleaf`）與 App Group（`group.dev.olk.sonleaf`）改為你的唯一前綴。
3. 選擇 **`MeetingRecorderIOS`** Scheme 即可編譯執行。

---

## 開源授權

本專案採用 [MIT License](LICENSE) 釋出。Copyright (c) 2026 **OlK**。
