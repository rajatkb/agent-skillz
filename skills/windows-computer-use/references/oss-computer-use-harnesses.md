# Open-source computer-use / agentic harness landscape — snapshot Jan 2027

Researched when the user asked: "best open-source computer-use agentic harness that lets me
fully utilize my machine autonomously". Recommendations were split by what "fully utilize"
means. GitHub numbers via `curl https://api.github.com/repos/<owner>/<repo>` (works from WSL;
the API is a plain JSON endpoint, no browser needed) — re-check stars/pushed_at before
quoting, this goes stale.

## 1. Desktop GUI computer-use (clicks/typing/screen)

| Project | Repo | License | Snapshot (Jan 2027) | Notes |
|---|---|---|---|---|
| **Agent S** | `simular-ai/Agent-S` | Apache-2.0 | ~13.4k★, pushed 2026-12-31 | Open computer-use agent framework; ships **Windows x64 installer + portable zip** (also macOS/Linux); local Ollama "on-device" mode; S3 claimed first to surpass human on OSWorld (72.6%), S4 = 27B open model that builds tools (21.3% OSWorld 2.0, ~$1.10/task) |
| **Cua** | `trycua/cua` | MIT | ~37.6k★, pushed 2027-01-01 | "Cua Driver" gives ANY agent GUI + browser automation over CLI and **MCP**; free "Cua Spaces" desktop app; SDK/CLI/Lume/Cua Bench; paid cloud for parallel macOS VMs |
| **Windows-MCP** | `CursorTouch/Windows-MCP` | MIT | ~13.4k★, pushed 2026-12-30 | MCP server for Windows OS/UI control (files, apps, UI interaction); ~2M users via Claude Desktop extensions; lightest way to bolt Windows control onto an existing agent (`hermes mcp add`) |
| **UFO³** | `microsoft/UFO` | MIT | ~10.3k★, pushed 2026-10-30 | Microsoft's Windows-native UI agent (UIA + vision), now multi-device "Galaxy" framework with AIP protocol; UFO² for single Windows tasks |
| **OmniParser** | `microsoft/OmniParser` | CC-BY-4.0 | ~25.7k★ | Pure-vision screen parsing model/tool — component, not a harness |

Avoid / gone: **bytedance/UI-TARS-desktop** repo is 404 (deleted) and `bytedance/UI-TARS`
(model repo) is **archived** (last push Jan 2026); **bytebot-ai/bytebot** archived Sep 2025.
Don't recommend them.

## 2. Autonomous coding / terminal harnesses (sandboxed code+shell, not GUI)

- **OpenHands** — `OpenHands/OpenHands` (MIT, ~97k★, active) — "Agent Canvas": self-hosted
  control center running OpenHands / Claude Code / Codex / other ACP agents with Docker/VM
  sandbox backends and automations.
- **Open Interpreter** — `openinterpreter/openinterpreter` (Apache-2.0, ~69k★, active) —
  terminal coding-agent harness (Codex fork, low-cost-model focus, `/harness` emulation).
- **Magentic-UI** — `microsoft/magentic-ui` (MIT, ~10k★) — AutoGen-based browser + local-file
  multi-agent UI (not full Windows desktop control).

## 3. Always-on personal assistant harness (any OS, chat channels)

- **OpenClaw** — `openclaw/openclaw` (MIT, ~397k★, updated daily Jan 2027) — gateway on your
  own hardware; chat-channel UI (Discord/Slack/Telegram/WhatsApp/…) + native apps for
  Windows/macOS/Linux/iOS/Android; models & harnesses are swappable plugins (Claude, Codex,
  local models); companion apps add voice/canvas/camera/screen; sandboxing built in.
  README caveats: daily update check + telemetry on by default (`update.checkOnStart: false`
  disables); host tools run unsandboxed unless you configure sandboxing → read the security
  guide before exposing the gateway.
- Benchmark (not an agent): `microsoft/WindowsAgentArena` (MIT, ~0.9k★) — reproducible
  Windows eval environment.

## Recommendation pattern for this user

They already run Hermes (UIA/winappcli + browser + terminal + MCP + cron/voice). Frame advice as:

1. **Highest leverage = a driver MCP, not a second agent stack**: add `Windows-MCP` or Cua
   Driver to Hermes via MCP to get mouse/keyboard/screen control; keep Hermes as the brain.
2. **Dedicated GUI agent when wanted**: Agent S Windows installer (local model options).
3. **Full-harness swap candidates**: OpenClaw (assistant), OpenHands (coding).
4. Always add the safety caveat: computer-use agent = full root on the machine → sandbox,
   gate destructive actions, don't leave it unattended with unsandboxed host tools.
