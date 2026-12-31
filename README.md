# Jengo Sessions

A small Windows app (PowerShell + WPF, no build step) with three tabs: **Wachtrij** (what waits for you), **Sessies** (all your Claude Code sessions in Windows Terminal windows) and **Verslagen** (session reports).

- One row per session, named like its tab title. Click a row to bring that window to the front.
- Indicators per row: **A** listens on the agent board (`board.py wait`), **W** polls WhatsApp (`wa_team_poll`), **M** polls a meeting (`meeting_poll`).
- **Stash** button: asks that session to save its own handoff with the stash MCP tool (pastes a prompt into its window, after confirmation).
- Always on top, refreshes every 2 seconds.

## Run

    JengoSessions.cmd

Requires Windows 10/11, Windows PowerShell 5.1 and Windows Terminal. Sessions are read from `~/.claude/sessions`, titles from the session transcripts, windows via UI Automation.

The A/W/M detection looks for the Jengo-specific tools named above; adapt the patterns in `JengoSessions.ps1` for your own setup.

## Install (MSI)

Download `JengoSessions-1.0.0.msi` from the [latest release](https://github.com/scp-jengo/jengo-session-switcher/releases/latest) and run it. It installs per user (no admin needed) and adds a **Jengo Sessions** shortcut to the Start menu. Rebuild with `installer\build-msi.ps1 -Version x.y.z` (needs the WiX 5 dotnet tool).

## Tabs

- **Sessies**: the list described above. Each row has a priority badge (value x urgency / effort^2, the same formula as JengoWork; grey dash = not scored yet). Click it to see and edit the three scores (Fibonacci 1-21); the priority recalculates live. Sessions are sorted: Top 3 pins first, then highest priority. Scores live in `~/.jengo-board/session-scores.json` (override: `$env:SESSION_SCORES_JSON`).
- **Wachtrij**: everything that waits for a human decision, highest risk and longest waiting first, click a row to open it. Source: `client/approvals_queue.py` of [jengo-agent-board](https://github.com/martiendejong/jengo-agent-board) (vault approvals plus JengoWork tasks in a human-gate lane), run with `--json` every 60 s. It looks for the script at `$env:JENGO_APPROVALS_QUEUE`, then `F:\projects\jengo-agent-board\clientpprovals_queue.py`. For the JengoWork part put a `tm_` key in `$env:JENGOWORK_KEY` or in `~/.jengo-board/jengowork.key`.
- **Verslagen**: the session reports (topic `reports`) of the agent board, newest first, click to open; refreshed every 30 s. Needs the board config (`~/.jengo-board/config.json`, with `admin_key`). Format: `client/report.py` in jengo-agent-board.
- Each tab has a reserved, hidden "Top 3" panel (`$tabs['<name>'].top3`) for the top 3 view that comes later.

## WhatsApp Monitor

Button **WhatsApp Monitor** in the window header. Pick one or more contacts, type what should happen, then **Nu checken** or **Periodiek checken** (every N minutes, at least 2). Several jobs can run side by side.

- First use: **WhatsApp koppelen** and scan the QR code. The monitor has its own browser profile and shows up on your phone as an extra linked device. **Contacten verversen** fills the list.
- Needs Python with `playwright`, Chrome, and the `claude` CLI.
- By default a Claude run **without any tools** summarises new incoming messages and prepares a draft reply. With the checkbox on, a visible Jengo session carries out the instruction and asks for permission according to your Claude settings. Nothing is ever sent to WhatsApp.
- Reading marks messages as read. Polling runs while the sessions window is open.
- A job stops after 3 failed checks in a row. State and results (they contain chat text) stay in `~/.jengo-wa-monitor`.

## Tests

    python -m unittest discover -s tests

    powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Data.ps1

Covers the report parser, ages, and reading reports and the queue against fake local sources. `JengoSessions.ps1 -NoUi` loads only the functions.

Top 3 (jw-8821): the reserved panel at the top of every tab shows the constant Top 3 from `~/.jengo-board/top3.json` (written by jengo-agent-board `client/top3.py`); sessions whose title or folder names a top-3 task (jw-N, #N) are pinned to the top of Sessies with a star and their place.
