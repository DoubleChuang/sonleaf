# Security Policy

Sonleaf (聲箋) is designed as a **local-first, sandboxed, Bring-Your-Own-Key (BYOK)** Apple-ecosystem meeting recorder.

## Security Architecture

- **Strict App Sandbox (macOS)**: Built with only five minimal entitlements (`app-sandbox`, `network.client`, `device.audio-input`, `files.user-selected.read-write`, `files.bookmarks.app-scope`). Zero arbitrary shell execution (`Process()`), zero LaunchAgent plist injection, zero custom URL scheme entry points, and zero privileged helpers.
- **Destination-Bound Keychain Storage**: All API keys, OAuth tokens, SMTP passwords, Notion tokens, and Webhook secrets are stored exclusively in Apple Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) — never in `UserDefaults`, logs, or disk exports. AI credentials are bound to both provider type and base URL; switching provider or base path invalidates reuse so keys are never replayed against a different host.
- **HTTPS-Only Network Transport**: Non-loopback endpoints must use `https://`. Ephemeral `URLSession` configurations without automatic redirects prevent credential leakage across redirects.
- **Automatic Secret Redaction**: Error surfaces and diagnostic strings redact common token patterns before display.
- **Automated Verification Gate**: Run `python3 SonleafMac/scripts/verify_public.py --preview <Sonleaf.app>` to enforce exact bundle payload allowlisting, entitlement allowlisting, hardened runtime checks, and forbidden-pattern scanning.

## Supported Versions

Only the latest release on `main` receives security updates.

## Reporting a Vulnerability

Please do **not** open a public issue for undisclosed security vulnerabilities. Instead, use GitHub **Private Vulnerability Reporting** (Security Advisories) on this repository so we can triage, fix, and coordinate disclosure responsibly.
