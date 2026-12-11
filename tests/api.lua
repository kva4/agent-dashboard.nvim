vim.opt.runtimepath:prepend(vim.fn.getcwd())
package.path = vim.fn.getcwd() .. "/lua/?.lua;" .. vim.fn.getcwd() .. "/lua/?/init.lua;" .. package.path

-- Public slot API and code blocks read from session transcripts.
local blocks = require("agent_dashboard.blocks")

-- Fence parsing: languages, tildes, longer closing fences, indented fences,
-- nested fence characters, blank blocks, and an unclosed final block.
local extracted = blocks.extract(table.concat({
    "Run this:",
    "```bash",
    "git status",
    "git diff --stat",
    "```",
    "Then:",
    "  ```lua {title=x}",
    "  local a = 1",
    "    nested()",
    "  ```",
    "~~~",
    "```not a close",
    "~~~~",
    "```",
    "   ",
    "```",
    "````sh",
    "echo tail",
}, "\n"))
assert(#extracted == 4, vim.inspect(extracted))
assert(extracted[1].lang == "bash" and extracted[1].text == "git status\ngit diff --stat")
assert(extracted[2].lang == "lua" and extracted[2].text == "local a = 1\n  nested()", vim.inspect(extracted[2]))
assert(extracted[3].lang == "" and extracted[3].text == "```not a close")
assert(extracted[4].lang == "sh" and extracted[4].text == "echo tail")
assert(#blocks.extract(nil) == 0)

vim.o.columns, vim.o.lines = 160, 40
local root = vim.fn.tempname()
local project = vim.fn.tempname()
vim.fn.mkdir(project, "p")
local dashboard = require("agent_dashboard")
dashboard.setup({ tmux = false, topics = false, restore = false, claude_projects = root })
local state = require("agent_dashboard.state")

-- Opening a slot tags its buffer and announces it.
local entered = {}
vim.api.nvim_create_autocmd("User", {
    pattern = "AgentDashboardSlotEnter",
    callback = function(event) entered[#entered + 1] = event.data end,
})
assert(not dashboard.is_open() and #dashboard.slots() == 0)
dashboard.toggle_slot(1)
dashboard.toggle_slot(2)
local ids = dashboard.slots()
assert(#ids == 2 and dashboard.slot_index(ids[2]) == 2)
ids[1] = -1
assert(dashboard.slots()[1] ~= -1, "slots() returns a copy")
local first, second = dashboard.slots()[1], dashboard.slots()[2]
assert(vim.b.agent_dashboard_slot == second and dashboard.selected_slot() == second)
assert(entered[#entered].slot == second and entered[#entered].index == 2
    and entered[#entered].buf == vim.api.nvim_get_current_buf())
assert(dashboard.is_open() and not dashboard.list_visible())

-- open_slot shows a slot without toggling it away, and rejects unknown ids.
assert(dashboard.open_slot(second))
assert(dashboard.open_slot(second), "an already visible slot stays visible")
assert(dashboard.open_slot(first) and vim.b.agent_dashboard_slot == first)
assert(dashboard.open_slot(99999) == false and dashboard.open_slot("1") == false)
dashboard.hide()
assert(not dashboard.is_open())
assert(dashboard.open_slot(second, { list = true }))
assert(dashboard.list_visible() and vim.b.agent_dashboard_slot == second)
dashboard.hide()

-- Code blocks need a known session.
local found, err = dashboard.code_blocks(first)
assert(found == nil and err:find("No session", 1, true))
assert(select(2, dashboard.code_blocks(99999)):find("No agent slot", 1, true))

-- Claude transcripts: newest reply first, sub-agent and user records skipped.
local uuid = "12345678-1234-1234-1234-123456789abc"
local dir = root .. "/" .. project:gsub("[^%w%-]", "-")
vim.fn.mkdir(dir, "p")
local function assistant(text, extra)
    return vim.json.encode(vim.tbl_extend("force", { type = "assistant", message = {
        content = { { type = "thinking", thinking = "```\nhidden\n```" }, { type = "text", text = text } },
    } }, extra or {}))
end
vim.fn.writefile({
    assistant("Old:\n```sh\nold command\n```"),
    vim.json.encode({ type = "user", message = { content = "```\nuser paste\n```" } }),
    assistant("```\nsub-agent\n```", { isSidechain = true }),
    "not json",
    assistant("New:\n```bash\nnew one\n```\nand\n```python\nprint(1)\n```"),
    assistant("No code here."),
}, dir .. "/" .. uuid .. ".jsonl")
state.terminals[first].session_id, state.terminals[first].agent = uuid, "claude"
state.terminals[first].cwd = project
found = assert(dashboard.code_blocks(first))
assert(#found == 3, vim.inspect(found))
assert(found[1].text == "new one" and found[1].lang == "bash" and found[1].reply == 1)
assert(found[2].text == "print(1)" and found[2].reply == 1)
assert(found[3].text == "old command" and found[3].reply == 2)
assert(#dashboard.code_blocks(first, { limit = 1 }) == 1)

-- A session started in another directory is still found.
local moved = root .. "/-somewhere-else"
vim.fn.mkdir(moved, "p")
vim.fn.rename(dir .. "/" .. uuid .. ".jsonl", moved .. "/" .. uuid .. ".jsonl")
assert(#assert(dashboard.code_blocks(first)) == 3)

-- Only the tail of a long transcript is read; a cut first line is dropped.
local fs = require("agent_dashboard.fs")
local tail_file = vim.fn.tempname()
vim.fn.writefile({ "first line", "second line", "third" }, tail_file)
assert(fs.read_tail(tail_file, 1000) == "first line\nsecond line\nthird\n")
assert(fs.read_tail(tail_file, 15) == "third\n")

-- Unsupported harnesses explain themselves.
state.terminals[second].session_id, state.terminals[second].agent = "ses_abc", "opencode"
assert(select(2, dashboard.code_blocks(second)):find("not available for opencode", 1, true))

-- The picker copies the chosen block, or hands it to on_choice.
local select_fn = vim.ui.select
local offered
vim.ui.select = function(items, opts, choose)
    offered = vim.tbl_map(opts.format_item, items)
    choose(items[2])
end
dashboard.pick_block({ slot = first })
assert(offered[1] == "[bash] new one" and offered[3] == "[sh] old command", vim.inspect(offered))
assert(vim.fn.getreg('"') == "print(1)")
local chosen
dashboard.pick_block({ slot = first, on_choice = function(block) chosen = block end })
assert(chosen.text == "print(1)")
vim.cmd("AgentDashboard blocks 1")
assert(vim.fn.getreg('"') == "print(1)")
local cmds = require("agent_dashboard.commands")
assert(vim.tbl_contains(cmds.complete("", "AgentDashboard "), "blocks"))
assert(vim.deep_equal(cmds.complete("", "AgentDashboard blocks "), { "1", "2" }))
vim.ui.select = select_fn

vim.fn.delete(root, "rf")
vim.fn.delete(project, "rf")
print("api tests passed")
vim.cmd("qa!")
