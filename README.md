# riptide-macos-driver

Native Swift 6 macOS desktop driver speaking the **Model Context Protocol (MCP)** over `stdio` — built as the macOS companion backend for [Riptide](https://github.com/ghchinoy/riptide) (`--driver macos`, `genai.EnvironmentDesktop`) and usable standalone from Antigravity, Claude Code, Gemini CLI, or Cursor.

## Architecture

- **Zero external dependencies:** Pure Apple frameworks (`ScreenCaptureKit`, `ApplicationServices` / `AXUIElement`, `CoreGraphics` / `CGEvent`, `AppKit`, `ImageIO`).
- **Logical 1:1 window capture:** Captures the target window via `SCScreenshotManager.captureImage` at logical point dimensions (`WindowInfo.width x WindowInfo.height`), avoiding Retina 2× coordinate drift.
- **Window-pinned `capture_id`:** `observe_window` returns a monotonic `capture_id` (`mac-cap-N`) alongside PNG `ImageContent` and a bounded `AXUIElement` tree; `act_window` pins actions to that window and translates local pixel coordinates to global screen coordinates.
- **LaunchServices Aqua Agent + `mcp` stdio relay (`v0.2.0`):** When spawned inside terminals/servers that sit behind `/usr/bin/login` or lack local TCC trust (such as Rex Server, tmux, or SSH), `riptide-macos-driver mcp` automatically launches `RiptideMacOSDriver.app` via macOS LaunchServices (`open -g -n`) and bridges JSON-RPC `stdio` over a `0600` Unix domain socket — so macOS TCC grants bind cleanly once to `/Applications/RiptideMacOSDriver.app`.
- **Focus-loss safety guard & native AX fallback:** Verifies the target PID is alive, auto-launches `--target-app` when needed, raises the target window (`AXFrontmost`/`AXRaise`), and falls back to native `AXPress` when `CGEvent` Post Event access is missing.
- **`.app` bundle packaging:** `make bundle` packages `dist/RiptideMacOSDriver.app` (`com.ghchinoy.riptide-macos-driver`, `LSUIElement=true`) so macOS Accessibility, Post Event, and Screen Recording TCC grants bind cleanly.

## Install

### Homebrew (Recommended)

```bash
brew install --cask ghchinoy/tap/riptide-macos-driver
```

This installs `/Applications/RiptideMacOSDriver.app` and links `riptide-macos-driver` onto your `PATH`.

### Build from Source

```bash
swift test
make build
make bundle
```

## Code Signing & Avoiding TCC Churn

`scripts/bundle-app.sh` defaults to `SIGN_IDENTITY=auto`, which automatically detects an `Apple Development` or `Developer ID Application` certificate in your macOS Keychain (`make sign-identities` to inspect) and signs with Hardened Runtime (`--options runtime`). That keeps the designated requirement stable across rebuilds so macOS does **not** invalidate your Accessibility / Screen Recording TCC grants every time you recompile.

- **Explicit identity:** `SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" make bundle` (or pass the 40-char SHA-1 hash from `make sign-identities` if multiple matching certs exist).
- **Force ad-hoc (CI / no local cert):** `SIGN_IDENTITY=- make bundle`
- **No Apple Developer account?** Create a free self-signed code-signing certificate once in **Keychain Access → Certificate Assistant → Create a Certificate…** (Name: `Riptide Local Sign`, Certificate Type: **Code Signing**), then run `SIGN_IDENTITY="Riptide Local Sign" make bundle`.
- **Universal release archive:** `make release-archive` builds an `arm64 + x86_64` fat `.app` bundle tarball and `.sha256` checksum in `dist/`.

## macOS Permissions (TCC) — Guided Setup & Troubleshooting

macOS enforces **three separate TCC checks** for desktop automation:
1. **Accessibility** (`AXIsProcessTrusted`) — read `AXUIElement` trees and raise windows
2. **Post Event** (`CGPreflightPostEventAccess`) — synthesize `CGEvent` mouse clicks, typing, hotkeys, and scrolling
3. **Screen Recording** (`CGPreflightScreenCaptureAccess`) — capture windows via `ScreenCaptureKit`

Run `doctor` first to see exactly which app macOS attributes TCC permissions to, or run `setup` for guided configuration:

```bash
# Full diagnostics (responsible parent app, code signature, all 3 TCC gates, AX probe)
riptide-macos-driver doctor

# Guided interactive setup (triggers prompts, opens System Settings panes, polls until ready)
riptide-macos-driver setup
```

### Common macOS Gotchas
- **Terminal / `Rex Server` behind `/usr/bin/login`:** When installed via Homebrew (`brew install --cask ghchinoy/tap/riptide-macos-driver`), `riptide-macos-driver mcp`, `doctor`, and `setup` automatically launch and bridge to `/Applications/RiptideMacOSDriver.app` via macOS LaunchServices, completely bypassing `/usr/bin/login` and terminal-parent TCC fragmentation. Grant **Accessibility** and **Screen & System Audio Recording** once to **`/Applications/RiptideMacOSDriver.app`**.
- **Direct mode (`--direct`):** Pass `--direct` (or `RIPTIDE_MACOS_DRIVER_DIRECT=1`) to `doctor`, `setup`, or `mcp` to bypass the Aqua agent bridge and inspect or run in the calling terminal's own TCC context.
- **`Accessibility: GRANTED` yet `Post Event: MISSING`:** macOS frequently caches an older `Post Event` refusal inside a running session. Run `riptide-macos-driver agent stop` once after enabling Accessibility, then re-verify with `riptide-macos-driver doctor`.
- **Ad-Hoc Signing CDHash Churn:** Ad-hoc signed binaries (`codesign --sign -`) generate a new CDHash every rebuild. Use `SIGN_IDENTITY=auto` with a stable local/Apple cert (release builds are signed with `Developer ID Application`).

## Using with Riptide

If `riptide-macos-driver` is installed via Homebrew (or on `PATH`), `--driver-cmd` can be omitted:

```bash
riptide run \
  --driver macos \
  --target-app "Calculator" \
  --prompt "Calculate 42 * 17 and report the result" \
  --gif
```

Or point explicitly at a local build:

```bash
riptide run \
  --driver macos \
  --driver-cmd "$(pwd)/dist/RiptideMacOSDriver.app/Contents/MacOS/riptide-macos-driver mcp" \
  --target-app "com.ghchinoy.elvish" \
  --prompt "..." \
  --gif
```

## Using Standalone in Antigravity (`agy`)

```bash
agy mcp add riptide-macos riptide-macos-driver mcp
```

## MCP Tools

| Tool | Read-Only | Description |
| :--- | :---: | :--- |
| `permissions_status` | Yes | Check Accessibility, Post Event, and Screen Recording TCC grants (with optional `prompt: true`). |
| `doctor` | Yes | Run full TCC, responsible parent app, code-signature stability, window enumeration, and live AX probe diagnostics. |
| `list_windows` | Yes | List visible on-screen macOS windows (`window_id`, `pid`, `app`, `bundle_id`, `title`, bounds, `is_frontmost`). |
| `observe_window` | Yes | Capture window PNG `ImageContent`, logical dimensions, `capture_id`, and optional `AXUIElement` tree (`include_axt: true`). |
| `act_window` | No | Execute `ENVIRONMENT_DESKTOP` or direct AX-first actions (`click`, `ax_press`, `ax_set_value`, `double_click`, `triple_click`, `right_click`, `middle_click`, `mouse_down`, `mouse_up`, `move`, `drag_and_drop`, `type`, `press_key`, `key_down`, `key_up`, `hotkey`, `scroll`, `wait`). |
| `start_recording` | No | Start native `ScreenCaptureKit` (`SCStream`) + `AVAssetWriter` H.264 MP4 recording (`session.mp4`) of the target window. |
| `stop_recording` | No | Stop active `SCStream` window recording, finalize `session.mp4`, and return recorded frame count. |
