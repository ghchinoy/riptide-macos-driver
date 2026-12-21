# Agent Instructions — riptide-macos-driver

Native Swift 6 companion MCP server for Riptide's `--driver macos` (`ProfileRiptideMacOS` in `~/projects/riptide/pkg/computer/driver_mcp.go`).

## Key Rules
- **Stdio JSON-RPC Hygiene:** Never write logs or debug prints to `stdout` during `mcp` mode; `stdout` carries newline-delimited JSON-RPC 2.0 exclusively.
- **Wire Contract Compatibility:** Keep `observe_window` (`capture_id`, `window_id`, `pid`, `app`, `bundle_id`, `title`, `location`, `width`, `height`, `ax_tree` + PNG `ImageContent`) and `act_window` (`action`, `args`, `capture_id`, `app`, `pid`, `window_id`) aligned with `riptide/pkg/computer/driver_mcp.go`.
- **Swift 6 Concurrency:** Keep all core types `Sendable` with zero warnings under `swift test` and `swift build -c release`.
- **macOS TCC Safety:** Always check `AXIsProcessTrusted()` and `CGPreflightScreenCaptureAccess()` before capturing or posting `CGEvent`s, returning clear remediation messages rather than failing silently.
