# riptide-macos-driver

Native Swift 6 macOS desktop driver speaking the **Model Context Protocol (MCP)** over `stdio` — built as the macOS companion backend for [Riptide](https://github.com/ghchinoy/riptide) (`--driver macos`, `genai.EnvironmentDesktop`) and usable standalone from Antigravity, Claude Code, Gemini CLI, or Cursor.

## Architecture

- **Zero external dependencies:** Pure Apple frameworks (`ScreenCaptureKit`, `ApplicationServices` / `AXUIElement`, `CoreGraphics` / `CGEvent`, `AppKit`, `ImageIO`).
- **Logical 1:1 window capture:** Captures the target window via `SCScreenshotManager.captureImage` at logical point dimensions (`WindowInfo.width x WindowInfo.height`), avoiding Retina 2× coordinate drift.
- **Window-pinned `capture_id`:** `observe_window` returns a monotonic `capture_id` (`mac-cap-N`) alongside PNG `ImageContent` and a bounded `AXUIElement` tree; `act_window` pins actions to that window and translates local pixel coordinates to global screen coordinates.
- **Focus-loss safety guard:** Verifies the target PID is alive and brings it frontmost before dispatching `CGEvent` input.
- **`.app` bundle packaging:** `make bundle` packages `dist/RiptideMacOSDriver.app` (`com.ghchinoy.riptide-macos-driver`, `LSUIElement=true`) so macOS Accessibility & Screen Recording TCC grants bind cleanly.

## Build & Test

```bash
swift test
make build
make bundle
```

## macOS Permissions (TCC) — Guided Setup & Troubleshooting

macOS enforces **three separate TCC checks** for desktop automation:
1. **Accessibility** (`AXIsProcessTrusted`) — read `AXUIElement` trees and raise windows
2. **Post Event** (`CGPreflightPostEventAccess`) — synthesize `CGEvent` mouse clicks, typing, hotkeys, and scrolling
3. **Screen Recording** (`CGPreflightScreenCaptureAccess`) — capture windows via `ScreenCaptureKit`

Run `doctor` first to see exactly which app macOS attributes TCC permissions to, or run `setup` for guided configuration:

```bash
# Full diagnostics (responsible parent app, code signature, all 3 TCC gates, AX probe)
make doctor

# Guided interactive setup (triggers prompts, opens System Settings panes, polls until ready)
make setup
```

### Common macOS Gotchas
- **Responsible Parent App:** When `riptide` spawns `riptide-macos-driver` as a child `stdio` process inside your terminal (e.g. **Rex** `/Applications/Rex.app`, **iTerm2**, **Terminal**, **Cursor**), macOS checks TCC against that **parent GUI `.app`**, not just the child binary. `doctor` prints the exact `.app` path to add via **`+`** in **System Settings → Privacy & Security → Accessibility** and **Screen & System Audio Recording**.
- **`Accessibility: GRANTED` yet `Post Event: MISSING`:** macOS frequently caches an older `Post Event` refusal inside a running terminal session. Fully quit (`Cmd+Q`) and reopen your terminal app once after enabling Accessibility, then re-verify with `riptide-macos-driver doctor`.
- **Ad-Hoc Signing CDHash Churn:** `make bundle` defaults to ad-hoc signing (`codesign --sign -`), which generates a new CDHash every rebuild. Either grant TCC to your stable terminal app (recommended for local dev) or pass a stable local certificate (`SIGN_IDENTITY="My Local Cert" make bundle`).

## Using with Riptide

```bash
riptide run \
  --driver macos \
  --driver-cmd "$(pwd)/dist/RiptideMacOSDriver.app/Contents/MacOS/riptide-macos-driver mcp" \
  --target-app "Calculator" \
  --prompt "Calculate 42 * 17 and report the result" \
  --gif
```

If `riptide-macos-driver` is installed on `PATH`, `--driver-cmd` can be omitted:

```bash
riptide run --driver macos --target-app "com.ghchinoy.elvish" --prompt "..."
```

## Using Standalone in Antigravity (`agy`)

```bash
agy mcp add riptide-macos "$(pwd)/.build/release/riptide-macos-driver" mcp
```

## MCP Tools

| Tool | Read-Only | Description |
| :--- | :---: | :--- |
| `permissions_status` | Yes | Check Accessibility & Screen Recording TCC grants (with optional `prompt: true`). |
| `list_windows` | Yes | List visible on-screen macOS windows (`window_id`, `pid`, `app`, `bundle_id`, `title`, bounds, `is_frontmost`). |
| `observe_window` | Yes | Capture window PNG `ImageContent`, logical dimensions, `capture_id`, and optional `AXUIElement` tree (`include_axt: true`). |
| `act_window` | No | Execute `ENVIRONMENT_DESKTOP` actions (`click`, `double_click`, `triple_click`, `right_click`, `middle_click`, `mouse_down`, `mouse_up`, `move`, `drag_and_drop`, `type`, `press_key`, `key_down`, `key_up`, `hotkey`, `scroll`, `wait`). |
