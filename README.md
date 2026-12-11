# agent-dashboard.nvim

A floating Neovim dashboard for multiple agent terminals on Linux, macOS, and
Windows. The sidebar shows live agent states and recent sessions for the current
directory, merging OpenCode, Claude Code, and Antigravity CLI (`agy`) by last
activity. Resume a session in an unused terminal (or a new slot if all are
occupied), switch slots without stopping their jobs, and see an optional status
badge in tmux.

![agent-dashboard.nvim demo](assets/demo.gif)

*The agents in this recording are simulated. The dashboard, status reporting,
and session resume are the real plugin.*

## Why it exists

When several AI agents run at once, it's hard to tell which one needs you. One
is waiting for permission, one has finished, and one is still working.

This plugin was inspired by herdr. It brings a similar overview into Neovim, so
it fits workflows where tmux already manages windows and panes.

## Philosophy

- **Stay inside Neovim.** Agents run in Neovim terminals. Hiding the dashboard
  never stops a job.
- **Work alongside tmux.** tmux keeps managing windows and panes. The plugin
  only adds an optional status badge to your existing window format.
- **Use the agents' own tools.** Sessions come from what OpenCode, Claude Code,
  and Antigravity CLI already store, and resume with their own commands.
- **Keep the status contract small.** Any agent that writes one JSON file per
  terminal can report live status.
- **Make everything optional.** Reporters, tmux, and notifications are all
  optional. The plugin has no dependencies.
- **Stay out of your config.** The plugin creates no global shortcuts. Its
  terminal keys apply only inside agent terminals.
- **Focus on the current project.** Recent sessions come only from Neovim's
  current working directory.

## Requirements

- Neovim 0.10+ (Linux, macOS, or Windows)
- `opencode`, `claude`, and/or `agy` on `PATH` to resume sessions
- `jq` for the bundled Claude Code bash reporter
- `sqlite3` (optional; Antigravity session discovery falls back to Python or a built-in Lua reader when unavailable)
- `tmux` for the optional badge (Linux/macOS)

## Install with lazy.nvim

The repository is private, so ensure GitHub SSH access works first. A minimal
setup that keeps shortcuts under your control:

```lua
{
    "kva4/agent-dashboard.nvim",
    url = "git@github.com:kva4/agent-dashboard.nvim.git",
    lazy = false,
    config = function()
        local dashboard = require("agent_dashboard")
        dashboard.setup()
        vim.keymap.set("n", "<leader>ca", dashboard.toggle, { desc = "Agent dashboard" })
        for index = 1, 3 do
            vim.keymap.set("n", "<leader>c" .. index, function()
                dashboard.toggle_slot(index)
            end, { desc = "Agent terminal " .. index })
        end
    end,
}
```

`setup()` accepts optional values:

```lua
dashboard.setup({
    recent_limit = 10,
    opencode_timeout = 5000, -- ms before giving up on `opencode` listing sessions
    antigravity_timeout = 5000, -- ms before falling back on Antigravity SQLite discovery
    height = 0.78, -- fraction of the available editor height
    tmux = true,
    notifications = { enabled = true, macos = false },
    restore = "session", -- "session", "manual", or false
    -- slots_dir = vim.fn.stdpath("state") .. "/agent-dashboard/slots",
    -- claude_projects = vim.fn.expand("~/.claude/projects"),
    -- antigravity_dir = vim.fn.expand("~/.gemini/antigravity-cli"),
    -- antigravity_config_dir = vim.fn.expand("~/.gemini/config"),
    keys = {
        list = "<C-h>", next = "<M-j>", previous = "<M-k>",
        hide = "<C-q>", escape = "jk", capture = "<M-c>",
    },
})
```

The `keys` options are buffer-local in agent terminals. The plugin does not
create global shortcuts; configure those in your Neovim setup. It does not
depend on ToggleTerm.

## Dashboard controls

| Where | Keys | Action |
| --- | --- | --- |
| Agent terminal | `<C-h>` | Focus the sidebar |
| Agent terminal (normal mode) | `<Tab>` / `<C-w>h` | Focus the sidebar |
| Agent terminal | `<M-j>` / `<M-k>` | Next / previous slot (wraps) |
| Agent terminal | `<C-q>` | Hide dashboard without stopping agents |
| Sidebar | `j` / `k`, `<CR>` | Select and open a slot or recent session |
| Sidebar | `1`–`9` | Open a slot (or create the next one) |
| Sidebar | `<Tab>`, `<C-l>`, `l`, `<Right>`, `<C-w>l` | Return to the active terminal and enter terminal mode |
| Sidebar | `a`, `?` | Add a slot / show key help |
| Sidebar | `x` | Remove a terminal slot or delete a recent session (asks for confirmation) |
| Sidebar | `D` | Delete a recent session (asks for confirmation) or open note capture on a topic row |
| Sidebar | `y` | Copy the session ID of the row |
| Sidebar | `C`, `t`, `n`, `c` | Consolidate topic / attach or detach topic / browse topic notes / capture findings for the selected source |
| Sidebar | `q` / `<Esc>` | Hide dashboard |

The dashboard starts with an unused shell. You can launch any agent yourself;
recent sessions appear in the sidebar and can be resumed with the matching CLI.
Slot names show session titles once known. A running session is opened in its
existing slot, rather than resumed a second time. Only sessions belonging to
Neovim's current working directory are shown. Recent sessions refresh when the
dashboard opens and every 30 seconds while visible.
OpenCode V2 sessions are queried by directory through `opencode api`, so changes
to the repository's project identity do not hide existing conversations. Older
OpenCode releases fall back to `opencode session list`.
Antigravity sessions are discovered from `~/.gemini/antigravity-cli` (matching
workspace `file://` URIs across Linux, macOS, and Windows paths, including drive
letters and symlinks) using `sqlite3` when available, falling back to Python's
`sqlite3` module or a built-in pure-Lua reader when neither is installed. Recent
sessions are badged `CC` (Claude Code), `OC` (OpenCode), or `AG` (Antigravity).

The status symbols are `!` blocked, `●` working, `○` idle, `✓` unseen completed
turn, `?` unknown, and `↻` restored but not resumed yet. Status reports are optional; without one, the terminal
still works and shows `shell`.

Hidden slots notify with `vim.notify` when they become blocked or finish a turn.
Set `notifications = false` to disable notifications, or use
`notifications = { enabled = true, macos = true }` to also show a macOS banner.
`require("agent_dashboard").status()` returns the same badge used by tmux and can
be included in a statusline.

## Restoring slots

The dashboard remembers which Claude Code, OpenCode, and Antigravity sessions are open in each
slot, under `slots_dir`. Slots are saved for the loaded Neovim session file
(`v:this_session`), or for the working directory when no session is loaded. With the default
`restore = "session"`, loading a Neovim session (`nvim -S`, for example from
tmux-resurrect) recreates those slots. Each restored slot shows `↻` and resumes
its session with `claude --resume`, `opencode --session`, or `agy --conversation` the first time you
open it, so no agents start in the background. Attached topics are reattached.

Use `restore = "manual"` to restore only with `:AgentDashboard restore`, or
`restore = false` to stop saving slots. A saved slot is kept when its agent
exits and is forgotten when you remove the slot. Two Neovim instances using the
same session or directory share one saved list, and the last one to change wins.

## Commands and editor context

`:AgentDashboard` toggles the dashboard. Subcommands include `open N`, `add`, `restore`,
`send [selection|file|location]`, `blocks [N]`, and `hooks [claude|antigravity|antigravity-settings]`.
The `hooks` command prints a ready-to-paste JSON snippet using the installed
reporter path and OS-appropriate command quoting (`sh -c` on Unix, `cmd /c` on
Windows).

Send the last visual selection with `:AgentDashboard send` (or
`:AgentDashboard send selection`), the current file with `:AgentDashboard send file`,
or the current `@path:line` with `:AgentDashboard send location`. Visual-mode Lua
mappings can call `dashboard.send_context()` directly to send the active selection.
Prefix a range, such as `:10,20AgentDashboard send`, to send those lines. Context is
inserted into the selected running terminal using bracketed paste, preserving
multiline selections without submitting them automatically.

`:AgentDashboard blocks` lists the fenced code blocks from the selected slot's
recent replies (or slot `N`'s) and copies the one you choose to the default
register. The blocks are read from the session transcript, not the terminal
screen, so long lines are not wrapped and the agent's interface (borders,
bullets, indents) is not included. This works for Claude Code and Antigravity
sessions whose slot has reported its session (see
[Agent status reporting](#agent-status-reporting)); OpenCode is not supported yet.
`dashboard.code_blocks(slot_id)` returns the same list (newest reply first), and
`dashboard.pick_block({ slot = id, on_choice = fn })` hands the chosen block to
your own function, for example to send it to a shell terminal.

### Integrating with other plugins

These functions let your configuration work with dashboard terminals, for
example to switch between them and other terminals:

| Function | Result |
| --- | --- |
| `slots()` | Slot ids in sidebar order. Ids stay fixed for the Neovim instance; indexes shift when a slot is removed, so store ids |
| `slot_index(id)` / `selected_slot()` | A slot's position / the selected slot's id |
| `open_slot(id, { list = true })` | Show a slot without toggling; `list` also opens the sidebar. Returns `false` for an unknown id |
| `hide()`, `is_open()`, `list_visible()` | Hide the dashboard / whether any of it, or the sidebar, is shown |

Each agent terminal buffer has `vim.b.agent_dashboard_slot` set to its slot id,
and showing a slot fires `User AgentDashboardSlotEnter` with
`{ slot, index, buf }` as the event data:

```lua
vim.api.nvim_create_autocmd("User", {
    pattern = "AgentDashboardSlotEnter",
    callback = function(event) print("agent slot", event.data.index) end,
})
```

## Topics

![Topics and isolated capture demo](assets/topics.gif)

*Attaching a topic, launching isolated brief capture (`c`), reviewing the
side-by-side diff (`r`), and accepting the updated brief (`A`). The agent and
model call are simulated; the dashboard, capture flow, and topic files are the
real plugin.*

Topics keep reviewed knowledge across agent sessions and projects as editable
Markdown files. They are stored under
`stdpath("data") .. "/agent-dashboard/topics"` by default. Create and attach one
to the selected slot with:

```vim
:AgentDashboard topic new billing-migration
:AgentDashboard topic attach billing-migration
```

From an agent terminal, press `<M-c>` (Alt-C; configurable as
`keys.capture`, default `<M-c>`) to open capture for that session. In the
dashboard, press `c` on a slot row to capture from that slot (using its attached
topic when available), or on a topic row to capture that topic from the currently
selected slot. Choose a destination topic, enter
optional focus text (`f` edits it directly), then select **Save findings** or
**Propose brief**. Enter/Space activates the field under the cursor, including
after arrow-key or mouse navigation. In the
capture popup, press `n` (or activate **New topic**) to enter a new topic ID using
lowercase letters, numbers, and hyphens. The new topic is selected as the capture
destination and associated with the source session's project, without changing
the slot's attachment. The popup shows separate **Notes model** and **Brief model**
fields. Press `m` to select the note model or `M` (Shift-M) to select the brief
model; Tab/Enter also activates either field. The picker lists configured and
recently used models, with **Enter model ID…** for another model and **Use configured
default** to return to your setup setting. Press `s` to save findings or `b` to
propose its brief. Capture
requires a session that has an idle status report; an unreported shell or a
working/unknown session is not eligible. The capture runs separately from the
agent terminal, so its response is not pasted into the conversation and is not
submitted as a prompt there. The initial release does not start capture
automatically after an agent turn.

Save findings creates a distinct note with source project/session provenance.
Notes open with a short lead and a body shaped to the session; briefs orient future
sessions with durable facts, decisions, constraints, status, and pointers to details.
Propose brief makes a session-based proposal distinct from note consolidation;
review the proposal and explicitly accept or reject it. Optional focus text
narrows the requested subject. Each capture makes an additional model request.
The capture helper is disposable: known, journaled helper sessions are filtered
from recent sessions and cleaned up after capture. If cleanup cannot be
confirmed, the helper is retained for startup reconciliation rather than
guessing by recency. A failed topic-file save keeps generated output at a
recoverable local path before deleting the helper. Cleanup problems are shown
separately from a successful save. OpenCode's API generates fork IDs server-side:
a crash before its fork response is journaled can leave an unidentified helper
that cannot be automatically deleted. That case is reported explicitly.

Capture has been checked with Claude Code 2.1.286, OpenCode 1.18.30, and OpenCode
2.0.20 (using a local test provider). OpenCode V2 uses an authenticated private
server and transient generation on a disposable fork, without an agent tool
loop or changes to the source conversation. The selected capture model, including
an optional `#variant`, is set only on the helper. Legacy V1 capture uses `curl`;
both versions use `ps` on Unix (and PowerShell `Get-CimInstance` on Windows) for
crash recovery. Antigravity capture reads the source conversation transcript
read-only (`transcript.jsonl`), runs a disposable `agy --input-format stream-json --output-format stream-json`
worker with all tools denied via `--settings`, and removes the helper afterward
with `agy conversations clean --yes`.

Choose shared defaults for note and brief capture by source harness:

```lua
require("agent_dashboard").setup({
    capture_models = {
        claude = "claude-sonnet-5-5",
        opencode = "openai/gpt-6.1-sol",
        -- antigravity = "gemini-4-neon-medium", -- optional; defaults to agy's active model
    },
})
```

Set separate models for **Save findings** (`note`) and **Propose brief** (`brief`)
with optional per-kind overrides:

```lua
require("agent_dashboard").setup({
    capture_models = {
        note = {
            claude = "sonnet",
            opencode = "anthropic/claude-sonnet-4-6",
            -- antigravity = "gemini-4-carbon-medium",
        },
        brief = {
            claude = "opus",
            opencode = "openai/gpt-6.1-sol",
            -- antigravity = "gemini-4-neon-high",
        },
    },
})
```

Use model IDs available in your configured providers. Each kind-specific model
overrides the shared setting for that harness; omitted values fall back to
`capture_models.claude`, `capture_models.opencode`, or `capture_models.antigravity`,
including the plugin defaults. Existing configurations remain valid. Restart Neovim after changing
your setup configuration. The popup initially uses these defaults, then preselects
the last model actually used for each source harness and capture kind. Selections
are remembered only when capture starts, not when the picker is edited or
cancelled. They persist across Neovim restarts in `model-history.json` under
`capture_dir` (default: `stdpath("state") .. "/agent-dashboard/capture"`).

Claude accepts a model alias or full model ID supported by Claude Code. OpenCode
uses `provider/model` identifiers (optionally `#variant` in V2) from your
configured providers. Antigravity accepts model IDs listed by `agy models` (or
leaves selection to `agy`'s default when unset). The shared values in the first example are the plugin
defaults. These settings apply to
isolated capture; consolidation uses the model in the selected agent terminal.

The dashboard shows capture state in the sidebar. While active, `X` cancels;
after failure, `o` opens output, `e` shows diagnostics, `R` retries, and `d`
dismisses; after success, `o` opens a note, `r` reviews a brief proposal, `A`
(Shift-A) accepts it, and `d` dismisses. A capture whose source slot has gone
away is shown in the orphan-capture section with the same
available actions. Retry repeats the latest failed/cancelled request when the
original source is still reported idle.

Review a brief proposal before accepting it. In the sidebar, `A` works on the
completed brief capture or its source slot, or on a topic row with a pending
proposal. Acceptance saves any edited proposal buffer, promotes it to `brief.md`,
opens the accepted brief, and dismisses the matching completed capture result.
Lowercase `a` still adds a terminal slot.

`:AgentDashboard note [topic]` remains available for saving the current editor
selection or range with its project and session source. Topic attachments are
session-local to the current Neovim process.

The older distill/brief prompt-pasting workflow is not the capture interface.
Do not configure or rely on legacy distill/brief prompt settings for capture.

Claude Code and new Antigravity CLI sessions receive the brief from their
configured `SessionStart` reporters. OpenCode and resumed Antigravity sessions
receive a brief-reading prompt only when the dashboard resumes a session in an
attached slot, after the reporter identifies that session as idle.
The prompt is pasted once without submitting it; press Enter to send it. Manual
OpenCode starts do not receive this prompt. Claude's and Antigravity's next
`SessionStart` read the current attachment from a per-slot file, so attaching or
detaching takes effect without restarting the shell. Topic attachments last for the current Neovim process; the files
remain on disk and can be placed in a Git repository if you want to share them.
See [`docs/design/topics.md`](docs/design/topics.md) for the storage format,
configuration, Lua API, and workflow details.

## Agent status reporting

Each dashboard terminal has `NVIM_AGENT_DASHBOARD_DIR` and `NVIM_AGENT_SLOT` in
its environment. A reporter writes JSON to
`$NVIM_AGENT_DASHBOARD_DIR/$NVIM_AGENT_SLOT.json` with
`{slot, time, session, turn, state, agent, pid?, heartbeat?}`. `state` is one of
`idle`, `working`, `blocked`, or `unknown`. Use `session: "none"` when the agent
is running with no session selected; the slot then shows as idle. The bundled integrations below are
optional for resuming sessions, but required for accurate live status and for
recognizing sessions started manually in an existing terminal.

### OpenCode

The OpenCode v2 CLI plugin is the **directory** `extras/opencode`, containing
`tui.js`, `agent-dashboard-tui.js`, and `package.json`. Copy the whole directory
to `~/.config/opencode/agent-dashboard`, then add it to your
`~/.config/opencode/cli.json` plugins array (preserving other settings):

```jsonc
{
  "$schema": "https://opencode.ai/v2/cli.json",
  "plugins": ["./agent-dashboard"]
}
```

This is a TUI plugin: the selected session belongs to the terminal that owns
it. A server-wide plugin cannot reliably identify that terminal. Restart
OpenCode after changing its TUI plugin configuration.
OpenCode v2 does not reload edits to the old `tui.jsonc`; register the reporter
in `cli.json` even if the legacy file still exists.
Alternatively, register the absolute path to your checkout's `extras/opencode`
directory. Do not register `agent-dashboard-tui.js` directly: v2 resolves local
CLI plugins through the directory's `tui.js` entrypoint.

### Claude Code

The hook reporter is in `extras/claude/agent-dashboard-report.sh`. Wire it into
`~/.claude/settings.json`; for example, if lazy.nvim installs the plugin under
`~/.local/share/nvim/lazy/agent-dashboard.nvim`:

```json
{
  "hooks": {
    "SessionStart": [{"hooks": [{"type": "command", "command": "bash $HOME/.local/share/nvim/lazy/agent-dashboard.nvim/extras/claude/agent-dashboard-report.sh start"}]}],
    "UserPromptSubmit": [{"hooks": [{"type": "command", "command": "bash $HOME/.local/share/nvim/lazy/agent-dashboard.nvim/extras/claude/agent-dashboard-report.sh working"}]}],
    "Stop": [{"hooks": [{"type": "command", "command": "bash $HOME/.local/share/nvim/lazy/agent-dashboard.nvim/extras/claude/agent-dashboard-report.sh idle"}]}],
    "Notification": [{"matcher": "permission_prompt", "hooks": [{"type": "command", "command": "bash $HOME/.local/share/nvim/lazy/agent-dashboard.nvim/extras/claude/agent-dashboard-report.sh blocked"}]}],
    "SessionEnd": [{"hooks": [{"type": "command", "command": "bash $HOME/.local/share/nvim/lazy/agent-dashboard.nvim/extras/claude/agent-dashboard-report.sh end"}]}]
  }
}
```

Add `PreToolUse` / `PostToolUse` with `working` if you want more precise live
status. Keep the `Notification` matcher set to `permission_prompt` so idle
notifications do not mark Claude as blocked. Preserve your existing
hooks and adjust the path when installing elsewhere. The script does nothing
outside a dashboard terminal. Restart Claude Code after changing its hooks.

### Antigravity CLI

The cross-platform reporter is in `extras/antigravity/agent-dashboard-report.lua`.
It runs under Neovim (`nvim --headless -u NONE -i NONE -l`), so it works on
Linux, macOS, and Windows with no `bash` or `jq` requirement.

1. **Live status (`idle`, `working`, `blocked`, unseen turns, and live titles):**
   Run `:AgentDashboard hooks antigravity-settings` and merge the `title` block
   into `~/.gemini/antigravity-cli/settings.json` (on Windows,
   `%USERPROFILE%\.gemini\antigravity-cli\settings.json`). Using `title` leaves
   your `statusLine` untouched while still reporting permission prompts
   (`tool_confirmation_pending` / `authenticating`) and `/resume` switches.
2. **Topic brief injection on new sessions (optional, or as fallback status):**
   Run `:AgentDashboard hooks antigravity` and merge the `agent-dashboard` entry
   into `~/.gemini/config/hooks.json` (on Windows,
   `%USERPROFILE%\.gemini\config\hooks.json`). Note that Antigravity loads hooks
   from `~/.gemini/config/hooks.json`, not `settings.json`.

Both commands generate OS-appropriate quoting (`sh -c` on Linux/macOS, `cmd /c`
on Windows). You can enable either or both; turn counts will not double-increment
when both are configured. Outside a dashboard terminal the script is a no-op
(printing `{}` for hooks so Antigravity parses them cleanly). Restart `agy`
after updating its config.

## Check

```sh
nvim --headless -u NONE -i NONE -l tests/platform.lua
nvim --headless -u NONE -i NONE -l tests/agent_dashboard.lua
nvim --headless -u NONE -i NONE -l tests/api.lua
nvim --headless -u NONE -i NONE -l tests/antigravity.lua
nvim --headless -u NONE -i NONE -l tests/restore.lua
nvim --headless -u NONE -i NONE -l tests/topics.lua
nvim --headless -u NONE -i NONE -l tests/topics_dashboard.lua
nvim --headless -u NONE -i NONE -l tests/topics_delivery.lua
nvim --headless -u NONE -i NONE -l tests/capture.lua
nvim --headless -u NONE -i NONE -l tests/capture_opencode.lua
nvim --headless -u NONE -i NONE -l tests/capture_antigravity.lua
nvim --headless -u NONE -i NONE -l tests/capture_model_history.lua
nvim --headless -u NONE -i NONE -l tests/capture_ui.lua
node --check extras/opencode/agent-dashboard-tui.js
bash -n extras/claude/agent-dashboard-report.sh
```

To re-record the demo GIF, install [VHS](https://github.com/charmbracelet/vhs)
and run `vhs assets/demo/demo.tape` from the repo root in a regular terminal.

Run `:checkhealth agent_dashboard` to verify `jq`, the agent CLIs, and reporter
configuration. See `doc/agent-dashboard.txt` for the full command and Lua API
reference.
