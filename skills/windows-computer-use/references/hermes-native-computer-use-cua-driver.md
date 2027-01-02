# Hermes' native `computer_use` toolset (cua-driver) — what it is & status (Jan 2027)

Hermes ships its OWN computer-use layer — distinct from this skill's winappcli/UIA + CDP-bridge
stack. Both aim at the same "background, no focus steal" property; know which one you're talking about.

## What exists in the Hermes package

- `tools/computer_use/` package (`schema.py`, `cua_backend.py`, `doctor.py`, `permissions.py`,
  `vision_routing.py`) + `tools/computer_use_tool.py` shim registering one `computer_use` tool
  (toolset `computer_use`).
- One consolidated tool with an `action` discriminator:
  `capture` (modes `som` = screenshot with numbered element overlays + AX tree, `vision`, `ax`),
  `click` / `double_click` / `right_click` / `middle_click`, `drag`, `scroll`, `type`, `key`,
  `set_value`, `wait`, `list_apps`, `focus_app`.
- Description claim: *"Drive the desktop in the background via cua-driver … without stealing the
  user's cursor or keyboard focus … Works on any window — hidden, minimized, or behind another app."*
- Preferred workflow per schema: `capture(mode='som')` → `click(element=N)` (element index, not
  pixel coords). `set_value` selects popup/select options directly without opening the menu.
- Approval: `capture` is free; every other action needs approval unless auto-approved
  (`set_approval_callback`).
- Backend = **cua-driver**, the MIT trycua/cua driver. `tools/computer_use/cua_backend.py` looks
  for `cua-driver` on `$PATH` (`shutil.which`) **or** the env override `HERMES_CUA_DRIVER_CMD`.
- CLI: `hermes computer-use {install,status,doctor,permissions}` —
  `install` fetches/runs the upstream cua-driver installer (same hook `hermes tools` runs when the
  Computer Use toolset is first enabled); `status` prints installed/PATH state; `doctor` runs
  cua-driver's `health_report`; `permissions` is macOS TCC only.

## How to tell whether it is active / has been used

- `hermes computer-use status` → `cua-driver: not installed` when absent.
- If the binary is missing, the toolset silently disappears every turn: agent.log shows
  `tools.registry: check_fn check_computer_use_requirements returned False; dependent tools will be
  unavailable this turn` (function at `tools/computer_use/tool.py`:
  `check_computer_use_requirements()` = platform in (darwin, win32, linux) AND
  `cua_driver_binary_available()`).
- Grep the log for actual usage: `grep -c "computer_use" ~/.hermes/logs/agent.log` counts mostly
  those warnings; a real call shows as a tool invocation (`agent.tool_executor`). On this box
  (Jan 2027): **not installed, never used** — all work went through winappcli/UIA + CDP bridge.

## WSL caveat (decide topology before installing)

- cua-driver is per-OS. The Linux/WSL build targets the WSLg display (X11 via XWayland; pure-Wayland
  incomplete) → it drives **WSL GUI apps**, not native Windows apps.
- To drive **Windows** apps from a Hermes running in WSL: install the Windows `cua-driver.exe` and
  point Hermes at it with `HERMES_CUA_DRIVER_CMD=/path/to/cua-driver.exe` (honoured by
  `_CUA_DRIVER_CMD`/`shutil.which`). Verify with `hermes computer-use doctor` that the IPC works
  across the WSL↔Windows boundary before promising it.
- Where the native path overlaps with this skill: keep using winappcli/UIA for native Windows apps
  today; the native toolset is the alternative once installed and wired to the Windows binary.

## Installed Windows build (Jan 2027 — final home: WSL ext4 `~/.hermes/cua-driver/`)

User preference: keep the Windows driver in a Hermes-specific place under the username folder — **not** `%LOCALAPPDATA%\Programs`. Skipped the official installer (it puts a PATH junction under `%LOCALAPPDATA%\Programs\Cua\cua-driver\bin`) and used the release zip directly:

1. Release: `trycua/cua` tag `cua-driver-rs-v0.91.1` → asset `cua-driver-rs-0.91.1-windows-x86_64.zip` (~27.7 MB) + `checksums.txt` (same tag). Other assets exist (`-binary.zip`, `-cli.zip`, `-windows-arm64.zip`, `cua_driver-*.whl`, npm tgz) — the plain `windows-x86_64.zip` is the one with the full set.
2. `curl -sL` both to `/tmp`, verify `sha256sum` of the zip against the `checksums.txt` line (matched: `2445a6db…`).
3. Extract with Python `zipfile` (WSL has no `unzip`) into `~/.hermes/cua-driver/` — the FINAL home (the first extraction went to `/mnt/c/Users/<user>/.hermes/cua-driver/`, then the user asked for it on the WSL side; moved to `~/.hermes/cua-driver/` and the C: copy deleted — no C: footprint left). Yields `cua-driver-rs-0.91.1-windows-x86_64/{cua-driver.exe, cua-driver-uia.exe, cua_driver_sdk.dll, cua_driver_node_runtime.node, cua_driver_abi.h, LICENSE, THIRD_PARTY_NOTICES.md}`.
4. Verify from WSL: `~/.hermes/cua-driver/cua-driver-rs-0.91.1-windows-x86_64/cua-driver.exe --version` → `cua-driver 0.91.1`. WSL interop runs the Windows PE from ext4 fine; the daemon's `\\.\pipe\cua-driver` is OS-level so `status` / `call list_windows` / an MCP session all work from the WSL-resident binary (verified).

Runtime:

- CLI verbs: `mcp` (stdio MCP server), `serve` (daemon on `\\.\pipe\cua-driver`), `stop`, `status` (prints socket/pid/tool-call permission mode), `list-tools`, `describe <tool>`, `call <tool> '<json>'`, `grant`/`revoke`, `permissions` (macOS), `recording`, `config`, `telemetry`, `update`/`check-update`, `channel`, `connect`, `mcp-config`, `skills`, `doctor`/`test`/`diagnose`, `autostart`, `kwin-capture` (Linux).
- **`call` fails with "daemon is not running" unless `serve` was started** — start it backgrounded (`cua-driver.exe serve`), then `status` shows `Cua Driver daemon is running / socket: \\.\pipe\cua-driver / pid: N / permission mode: standard (built_in_default)`.
- `cua-driver.exe call list_windows '{}'` → JSON `{ "current_space_id": null, "windows": [ {app_name, bounds{x,y,width,height}, is_on_screen, layer, minimized, pid, title, window_id, z_index} ] }` — verified over WSL interop.
- SOM / `get_window_state` / element-token click flow exercised end-to-end 2027-01-01 (Calculator 7×6=42 via UIA Invoke, `delivery: {mode: "background"}`); see SKILL.md "Layer 4" and the browser sections.
- Existing-profile Chrome needs `serve --grant existing-profile` (see SKILL.md "Driving the user's OWN signed-in Chrome" — the `browser` CDP tool refuses default-profile Chrome anyway; use the `computer` UIA tool).
- Native Hermes `computer_use` toolset could later be pointed at this exe via `HERMES_CUA_DRIVER_CMD=/mnt/c/.../cua-driver.exe`; not configured.

## Related

- Advisory notes about external OSS harnesses (Agent S, Cua Driver, Windows-MCP, UFO³, … and dead
  repos): `references/oss-computer-use-harnesses.md`.

## Verified CLI/MCP flow with the Windows build (2027-01-01)

- Binary: `~/.hermes/cua-driver/cua-driver-rs-0.91.1-windows-x86_64/cua-driver.exe` (WSL ext4; runs over interop — no C: copy); daemon `cua-driver.exe serve` must be running.
- Element tokens (`<snapshot_id>:<N>`) are scoped to ONE MCP session: each one-shot `cua-driver call` is a new session, so a token from a previous `call get_window_state` is refused (`stale_element_token`). Use `scripts/cua_session.py '<json actions>'` (spawns `cua-driver.exe mcp`, JSON-RPC over stdio, runs the batch in one session).
- Verified: Calculator `get_window_state` → 36 buttons → token clicks `One/Plus/Two/Equals` report `delivery: {mode: "background"}, route: "accessibility"` (UIA Invoke, no cursor/focus steal) → `Display is 3`.
