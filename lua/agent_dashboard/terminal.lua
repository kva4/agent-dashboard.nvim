-- Terminal slot lifecycle, session resuming, persistence/restore, and editor
-- context transmission via bracketed paste.
local M = {}
local config = require("agent_dashboard.config")
local harnesses = require("agent_dashboard.harnesses")
local platform = require("agent_dashboard.platform")
local slot_store = require("agent_dashboard.slots")
local topic_source = require("agent_dashboard.topics")
local state = require("agent_dashboard.state")
local status_mod = require("agent_dashboard.status")

local deps = {}

function M.setup(wiring)
    deps = wiring or {}
end

-- Slots belong to the loaded nvim session when there is one, so they come
-- back with it; otherwise to the current directory.
function M.slots_key()
    return vim.v.this_session ~= "" and vim.v.this_session or vim.fn.getcwd()
end

function M.save_slots()
    if not config.get().restore then return end
    local entries = {}
    for _, id in ipairs(state.slots) do
        if state.saved[id] then entries[#entries + 1] = state.saved[id] end
    end
    slot_store.save(M.slots_key(), entries)
end

-- Saved entries survive the agent exiting, so a shutdown that kills agents
-- before nvim doesn't wipe them; removing the slot forgets it.
function M.remember(id)
    local term = state.terminals[id]
    if not term then return end
    local entry = {
        agent = term.agent,
        session = term.session_id,
        cwd = term.cwd,
        topic = term.topic_id,
        title = term.title,
    }
    if not slot_store.valid(entry) then return end
    state.saved[id] = entry
    M.save_slots()
end

function M.forget(id)
    state.saved[id] = nil
    M.save_slots()
end

function M.create_slot(opts)
    state.next_id = state.next_id + 1
    local id = state.next_id
    state.slots[#state.slots + 1] = id
    state.terminals[id] = {}
    state.selected = id
    if not (opts and opts.silent) then deps.render() end
    return id
end

local function start_terminal(id, command)
    local cfg = config.get()
    local term = state.terminals[id]
    local buf = term.bufnr
    term.exited = false
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].buflisted = false
    vim.bo[buf].swapfile = false
    -- Lets other code tell which slot a terminal buffer belongs to.
    vim.b[buf].agent_dashboard_slot = id

    local function map(key, modes, callback, desc)
        if type(key) == "string" and key ~= "" then
            vim.keymap.set(modes, key, callback, { buffer = buf, desc = desc })
        end
    end
    map(cfg.keys.list, { "n", "t" }, function() deps.focus_list() end, "Focus agent list")
    map("<Tab>", "n", function() deps.focus_list() end, "Focus agent list")
    map("<C-w>h", "n", function() deps.focus_list() end, "Focus agent list")
    map("<C-w><C-h>", "n", function() deps.focus_list() end, "Focus agent list")
    map(cfg.keys.next, { "n", "t" }, function() M.cycle_slot(1) end, "Next agent terminal")
    map(cfg.keys.previous, { "n", "t" }, function() M.cycle_slot(-1) end, "Previous agent terminal")
    map(cfg.keys.escape, "t", [[<C-\><C-n>]], "Leave terminal mode")
    map(cfg.keys.hide, { "n", "t" }, function() deps.hide() end, "Hide agent dashboard")
    map(cfg.keys.capture, { "n", "t" }, function() deps.distill() end, "Capture session findings")

    vim.api.nvim_buf_call(buf, function()
        local opts = {
            cwd = term.cwd or vim.fn.getcwd(),
            env = { NVIM_AGENT_DASHBOARD_DIR = state.state_dir, NVIM_AGENT_SLOT = tostring(id) },
            on_exit = function()
                vim.schedule(function()
                    if state.terminals[id] ~= term or term.bufnr ~= buf then return end
                    term.exited = true
                    term.report_cache = nil
                    state.states[id] = nil
                    vim.fn.delete(state.state_dir .. "/" .. id .. ".json")
                    deps.render()
                end)
            end,
        }
        local open_terminal = vim.fn.has("nvim-0.11") == 1 and function(shell_cmd, options)
            return vim.fn.jobstart(shell_cmd, vim.tbl_extend("force", options, { term = true }))
        end or vim.fn.termopen
        local ok, job = pcall(open_terminal, vim.o.shell, opts)
        term.job_id = ok and job or -1
    end)
    if term.job_id <= 0 then
        term.exited = true
        vim.notify("Could not start agent shell " .. state.selected_index(), vim.log.levels.ERROR)
    elseif command then
        vim.api.nvim_chan_send(term.job_id, command .. platform.term_newline())
    end
end

function M.open_slot(id, command, session)
    if not state.terminals[id] then return end
    if not deps.terminal_config() then
        vim.notify("Agent dashboard needs at least 70 columns and 14 lines", vim.log.levels.WARN)
        return
    end
    state.with_changing(function()
        state.selected = id
        local term = state.terminals[id]
        -- A restored slot resumes its saved session the first time it's opened.
        local restored = not command and not session and term.restore
        if restored then
            term.restore = nil
            session = { id = term.session_id, harness = term.agent, title = term.title, project = term.cwd }
            local info = harnesses.get(session.harness)
            if info and vim.fn.executable(info.exe) == 1 then
                command = info.resume .. vim.fn.shellescape(session.id)
            elseif info then
                vim.notify(info.exe .. " is not available on PATH", vim.log.levels.WARN)
            else
                vim.notify("No resume command configured for " .. tostring(session.harness), vim.log.levels.WARN)
            end
        end
        local old_cwd = term.cwd or vim.fn.getcwd()
        local requested_cwd
        if session then
            local target_dir = session.project and session.project ~= "" and session.project or vim.fn.getcwd()
            if target_dir:sub(1, 1) == "~" then target_dir = vim.fn.expand(target_dir) end
            requested_cwd = platform.is_abs(target_dir) and target_dir or vim.fn.fnamemodify(target_dir, ":p")
        end
        local cwd_changed = requested_cwd and not platform.same_path(requested_cwd, old_cwd)
        term.cwd = requested_cwd or old_cwd
        local spawn = not term.bufnr or not vim.api.nvim_buf_is_valid(term.bufnr) or term.exited
            or (term.job_id and vim.fn.jobwait({ term.job_id }, 0)[1] ~= -1)
            or cwd_changed
        if spawn then
            if cwd_changed and term.job_id and term.job_id > 0 and not term.exited then
                vim.fn.jobstop(term.job_id)
            end
            term.claimed = command ~= nil
            term.pending_topic, term.topic_delivered, term.report_cache = nil, nil, nil
            term.session_id, term.agent, term.title = nil, nil, nil
            state.states[id] = nil
            vim.fn.delete(state.state_dir .. "/" .. id .. ".json")
            if term.bufnr and vim.api.nvim_buf_is_valid(term.bufnr) then
                vim.api.nvim_buf_delete(term.bufnr, { force = true })
            end
            term.bufnr = vim.api.nvim_create_buf(false, false)
        end
        if session then
            term.session_id, term.agent, term.title = session.id, session.harness, state.session_title(session)
        end
        if state.valid_win(state.terminal_win) then
            vim.api.nvim_win_set_buf(state.terminal_win, term.bufnr)
            vim.api.nvim_win_set_config(state.terminal_win, deps.terminal_config())
            vim.api.nvim_set_current_win(state.terminal_win)
        else
            state.origin_win = vim.api.nvim_get_current_win()
            state.terminal_win = vim.api.nvim_open_win(term.bufnr, true, deps.terminal_config())
        end
        if spawn then
            start_terminal(id, command)
            if restored and command and harnesses.needs_prompt_delivery(session.harness) then
                status_mod.arm_topic_delivery(id, term)
            end
        elseif command then
            term.claimed = true
            term.report_cache = nil
            state.states[id] = nil
            vim.fn.delete(state.state_dir .. "/" .. id .. ".json")
            term.pending_topic, term.topic_delivered = nil, nil
            vim.api.nvim_chan_send(term.job_id, command .. platform.term_newline())
        end
    end)
    status_mod.mark_seen(id, deps.render)
    deps.render()
    vim.cmd("startinsert")
    vim.api.nvim_exec_autocmds("User", {
        pattern = "AgentDashboardSlotEnter",
        modeline = false,
        data = { slot = id, index = state.slot_index(id), buf = state.terminals[id].bufnr },
    })
end

function M.cycle_slot(delta)
    if #state.slots < 2 then return end
    local index = (state.selected_index() - 1 + delta) % #state.slots + 1
    M.open_slot(state.slots[index])
end

function M.add_slot()
    if state.next_id >= state.MAX_SLOT_ID then
        vim.notify("Agent dashboard slot limit reached", vim.log.levels.WARN)
        return
    end
    M.open_slot(M.create_slot())
end

function M.toggle_slot(index)
    if type(index) ~= "number" or index < 1 or math.floor(index) ~= index then
        vim.notify("Slot index must be a positive integer", vim.log.levels.WARN)
        return
    end
    if not deps.terminal_config() then
        vim.notify("Agent dashboard needs at least 70 columns and 14 lines", vim.log.levels.WARN)
        return
    end
    if index > #state.slots then
        local needed = index - #state.slots
        if state.next_id + needed > state.MAX_SLOT_ID then
            vim.notify("Agent dashboard slot limit reached", vim.log.levels.WARN)
            return
        end
        for _ = 1, needed do M.create_slot({ silent = true }) end
        M.open_slot(state.slots[index])
        return
    end
    local id = state.slots[index]
    if id == state.selected and state.valid_win(state.terminal_win)
        and vim.api.nvim_get_current_win() == state.terminal_win then
        deps.hide()
    else
        M.open_slot(id)
    end
end

local function shell_busy(term)
    if not term or not term.job_id or term.job_id <= 0 then return false end
    local ok, pid = pcall(vim.fn.jobpid, term.job_id)
    if not ok or type(pid) ~= "number" or pid <= 0 then return false end
    if not vim.api.nvim_get_proc_children then return false end
    local got_children, children = pcall(vim.api.nvim_get_proc_children, pid)
    return got_children and type(children) == "table" and #children > 0
end

local function slot_available(id)
    local term = state.terminals[id]
    local st = state.status(id)
    return term and not term.claimed and not shell_busy(term) and (st == "shell" or st == "empty")
end

function M.open_session(session)
    for _, id in ipairs(state.slots) do
        local entry = state.states[id]
        local term = state.terminals[id]
        if ((entry and entry.session == session.id and entry.agent == session.harness)
            or (term and term.session_id == session.id and term.agent == session.harness))
            and state.status(id) ~= "exited" then
            M.open_slot(id)
            return
        end
    end
    local info = harnesses.get(session.harness)
    if not info then
        vim.notify("No resume command configured for " .. tostring(session.harness), vim.log.levels.WARN)
        return
    end
    if vim.fn.executable(info.exe) == 0 then
        vim.notify(info.exe .. " is not available on PATH", vim.log.levels.WARN)
        return
    end
    local target
    if slot_available(state.selected) then
        target = state.selected
    else
        for _, id in ipairs(state.slots) do
            if slot_available(id) then target = id; break end
        end
    end
    if not target and state.next_id >= state.MAX_SLOT_ID then
        vim.notify("Agent dashboard slot limit reached", vim.log.levels.WARN)
        return
    end
    local id = target or M.create_slot({ silent = true })
    local term = state.terminals[id]
    M.open_slot(id, info.resume .. vim.fn.shellescape(session.id), session)
    if harnesses.needs_prompt_delivery(session.harness) then
        status_mod.arm_topic_delivery(id, term)
    end
    M.remember(id)
end

function M.remove_slot(id)
    if not id or not state.terminals[id] then return end
    if #state.slots == 1 then
        vim.notify("Keep at least one agent terminal", vim.log.levels.INFO)
        return
    end
    local index = state.slot_index(id) or state.selected_index()
    if vim.fn.confirm("Stop and remove agent terminal " .. index .. "?", "&Yes\n&No", 2) ~= 1 then return end
    local term = state.terminals[id]
    state.with_changing(function()
        state.terminals[id], state.states[id] = nil, nil
        vim.fn.delete(state.state_dir .. "/" .. id .. ".json")
        if term.job_id and term.job_id > 0 and not term.exited then vim.fn.jobstop(term.job_id) end
        if term.bufnr and vim.api.nvim_buf_is_valid(term.bufnr) then
            vim.api.nvim_buf_delete(term.bufnr, { force = true })
        end
        table.remove(state.slots, index)
        M.forget(id)
        vim.fn.delete(state.state_dir .. "/" .. id .. ".topic")
        if state.selected == id then state.selected = state.slots[math.min(index, #state.slots)] end
        M.open_slot(state.selected)
    end)
    deps.focus_list()
end

-- Recreates the slots saved for the current project. Each one resumes its
-- session when first opened. Returns how many slots were added.
function M.restore()
    local cfg = config.get()
    local added = 0
    local entries = slot_store.load(M.slots_key())
    if #entries == 0 and vim.v.this_session ~= "" then
        entries = slot_store.load(vim.fn.getcwd())
    end
    local pending_topics = {}
    for _, entry in ipairs(entries) do
        local open = false
        for _, id in ipairs(state.slots) do
            local term = state.terminals[id]
            if term.session_id == entry.session and term.agent == entry.agent then open = true end
        end
        if not open and state.next_id < state.MAX_SLOT_ID then
            local id = M.create_slot({ silent = true })
            local term = state.terminals[id]
            term.restore = true
            term.session_id, term.agent = entry.session, entry.agent
            term.title = type(entry.title) == "string" and entry.title or nil
            term.cwd = type(entry.cwd) == "string" and vim.fn.isdirectory(entry.cwd) == 1 and entry.cwd or nil
            state.saved[id] = entry
            if cfg.topics.enabled and type(entry.topic) == "string" and topic_source.get(entry.topic) then
                pending_topics[#pending_topics + 1] = { index = #state.slots, topic = entry.topic }
            end
            added = added + 1
        end
    end
    for _, item in ipairs(pending_topics) do
        deps.attach_topic(item.index, item.topic, { persist = false, render = false })
    end
    if added > 0 then
        state.selected = state.slots[#state.slots - added + 1]
        deps.render()
    end
    return added
end

-- Returns (text, line_range) or false when no context is available.
function M.selected_text(kind, line_range)
    kind = kind or "selection"
    if line_range then
        local text = table.concat(vim.api.nvim_buf_get_lines(0, line_range[1] - 1, line_range[2], false), "\n")
        return text, { line_range[1], line_range[2] }
    elseif kind == "selection" then
        local visual_mode = vim.fn.mode(1)
        local active_visual = visual_mode == "v" or visual_mode == "V" or visual_mode == "\22"
        local start_pos = vim.fn.getpos(active_visual and "v" or "'<")
        local end_pos = vim.fn.getpos(active_visual and "." or "'>")
        if start_pos[2] == 0 or end_pos[2] == 0 then
            vim.notify("No previous visual selection", vim.log.levels.WARN)
            return false
        end
        local selection_type = active_visual and visual_mode or vim.fn.visualmode()
        local region = vim.fn.getregion(start_pos, end_pos, { type = selection_type })
        local range = { math.min(start_pos[2], end_pos[2]), math.max(start_pos[2], end_pos[2]) }
        return table.concat(region, "\n"), range
    elseif kind == "file" or kind == "location" then
        local path = vim.api.nvim_buf_get_name(0)
        if path == "" then
            vim.notify("Current buffer has no file name", vim.log.levels.WARN)
            return false
        end
        path = vim.fn.fnamemodify(path, ":.")
        local line = vim.api.nvim_win_get_cursor(0)[1]
        return "@" .. path .. (kind == "location" and ":" .. line or "") .. " ", { line, line }
    end
    vim.notify("Use send with selection, file, or location", vim.log.levels.WARN)
    return false
end

function M.send_to_selected(text, request)
    if type(text) ~= "string" or text == "" then return false end
    local term = state.terminals[state.selected]
    if not term or not term.job_id or term.job_id <= 0 or term.exited
        or vim.fn.jobwait({ term.job_id }, 0)[1] ~= -1 then
        vim.notify("Selected agent terminal is not running", vim.log.levels.WARN)
        return false
    end
    -- Keep the explicit request outside the paste: harnesses may treat pasted
    -- instructions as quoted context. The request has no newline/Enter.
    vim.api.nvim_chan_send(term.job_id, (request or "") .. "\27[200~" .. text .. "\27[201~")
    if not state.valid_win(state.terminal_win) or vim.api.nvim_get_current_win() ~= state.terminal_win then
        vim.notify("Sent context to agent slot " .. state.selected_index(), vim.log.levels.INFO)
    end
    return true
end

function M.send_context(kind, line_range)
    local text = M.selected_text(kind, line_range)
    if not text then return false end
    return M.send_to_selected(text)
end

return M
