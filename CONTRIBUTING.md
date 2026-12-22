# Contributing to Sonleaf (聲箋)

Thank you for your interest in contributing to **Sonleaf**!

## Development Requirements

- macOS 14.0+ (macOS 26+ for on-device `FoundationModels` Live Bilingual Notes)
- Xcode 16+ / Swift 6 toolchain

## Running Tests Locally

```bash
# 1. Validate iOS / watchOS project & run MeetingRecorderCore + MeetingRecorderKit tests
./SonleafApple/scripts/validate_ios_project.sh

# 2. Run macOS package tests & build a verified sandboxed Sonleaf.app
./SonleafMac/scripts/build_app.sh /tmp/Sonleaf-Dev.app
```

## Security & Privacy Guidelines for Pull Requests

- Never commit real API keys, tokens, `.env` files, personal paths (`/Users/...`), or personal emails.
- Do not add `Process()` / shell execution, custom URL schemes, or broad entitlements to `SonleafMac` or `SonleafApple`.
- Keep all new user-facing UI strings localized across Traditional Chinese (`zh-Hant`), Simplified Chinese (`zh-Hans`), and English (`en`) in `SonleafApple/Sources/MeetingRecorderCore/InterfaceCatalog.swift`.
- Run all unit tests and `verify_public.py` before opening a Pull Request.

## Optional GitHub Actions CI

A ready-to-use macOS CI workflow template is provided at `docs/ci-workflow.example.yml`. Maintainers can copy it to `.github/workflows/ci.yml` to run Swift tests and `build_app.sh` verification on every push and Pull Request.
