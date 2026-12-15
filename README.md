# UsageBar

A lightweight, native macOS menu-bar app (`LSUIElement`, SwiftUI + AppKit) that shows real-time AI subscription usage limits across your local Mac, remote HTTPS servers (e.g., Ubuntu), CLIProxyAPI pools, and HTTP quota endpoints—without duplicates and without cloning a browser or Electron window.

**Website & Downloads:** [https://usagebar.subdomain.wtf](https://usagebar.subdomain.wtf)

## Highlights

- **Menu-bar native (~30 MB RSS):** Pure Swift 6 + SwiftUI/AppKit, no Electron, notch-aware popover anchoring, dynamic gauge icon with `>=75%` percentage badge.
- **Multi-host deduplication:** Combines local Mac + remote HTTPS hosts + CLIProxyAPI + HTTP quota sources using normalized email, `credentialFingerprint`, single-workspace inference, and shared endpoint deduplication.
- **Real-time & fresh:** Consumes `snapshot`, `compactSnapshot`, `providerStatuses`, `usageLimitSourcesUpdated`, and `checkStampsUpdated` with a WebSocket ping watchdog, `5m` periodic refresh, and explicit staleness + probe-failure notices.
- **Secure by default:** Read-only `orchestration:read` OAuth token exchange with RFC 9449 DPoP proofs backed by **Apple Silicon Secure Enclave** P-256 keys, 30-day sliding token renewal, `0700`/`0600` config isolation (`~/.config/usagebar`), and automatic Time Machine backup exclusion.

## Install

Download `UsageBar-macOS-arm64.dmg` from [usagebar.subdomain.wtf](https://usagebar.subdomain.wtf) or [GitHub Releases](https://github.com/07rjain/usagebar/releases/latest), or run:

```zsh
curl -fsSL https://usagebar.subdomain.wtf/install.sh | zsh
```

> **Note:** Releases are currently ad-hoc signed. If installing via `.dmg`, run `xattr -dr com.apple.quarantine /Applications/UsageBar.app` (the `install.sh` script handles this automatically and verifies SHA-256).

## Build from Source

Requires macOS 14+ (Apple Silicon) and Xcode Command Line Tools (Swift 6+):

```zsh
swift run UsageBarTestRunner
./scripts/build-release.sh
```

## License

MIT — see [LICENSE](./LICENSE).
