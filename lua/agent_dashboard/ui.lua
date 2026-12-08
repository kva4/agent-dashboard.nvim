-- Dashboard layout geometry, sidebar rendering, floating windows, and keymaps.
local M = {}
local config = require("agent_dashboard.config")
local harnesses = require("agent_dashboard.harnesses")
local tmux = require("agent_dashboard.tmux")
local capture = require("agent_dashboard.capture")
local capture_ui = require("agent_dashboard.capture_ui")
local state = require("agent_dashboard.state")

local deps = {}

local capture_action_labels = {
    error = "e errors",
    open = "o open",
    review = "r review",
    accept = "A accept",
    retry = "R retry",
    cancel = "X cancel",
    dismiss = "d dismiss",
}

local status_hl_groups = {
    blocked = "AgentDashboardBlocked",
    done = "AgentDashboardDone",
    working = "AgentDashboardWorking",
    unknown = "AgentDashboardUnknown",
}

function M.setup(wiring)
    deps = wiring or {}
end

function M.geometry()
    local columns, lines = vim.o.columns, vim.o.lines
    if columns < 70 or lines < 14 then return nil end
    local width = math.min(columns - 4, math.floor(columns * 0.94))
    local sidebar = math.min(27, math.max(22, math.floor(width * 0.3)))
    local height = math.max(10, math.floor((lines - 2) * config.get().height))
    return {
        row = math.max(0, math.floor((lines - height - 2) / 2)),
        col = math.floor((columns - width - 2) / 2),
        height = height,
        sidebar = sidebar,
        terminal = width - sidebar - 2,
    }
end

local function terminal_title(width)
    local title = state.active_title(state.selected)
    local term = state.terminals[state.selected]
    local topic = term and term.topic_id and (" · " .. term.topic_id) or ""
    title = title and (title .. topic) or ("Agent " .. state.selected_index() .. topic)
    return " " .. state.fit_title(title, math.max(1, width - 4)) .. " "
end

function M.terminal_config()
    local rect = M.geometry()
    if not rect then return nil end
    local visible = state.list_visible()
    local width = visible and rect.terminal or math.floor(vim.o.columns * 0.9)
    local height = visible and rect.height or math.floor((vim.o.lines - 2) * config.get().height)
    local row = visible and rect.row or math.max(0, math.floor((vim.o.lines - height - 2) / 2))
    local col = visible and rect.col + rect.sidebar + 2
        or math.max(0, math.floor((vim.o.columns - width - 2) / 2))
    return {
        relative = "editor",
        style = "minimal",
        border = "rounded",
        width = width,
        height = height,
        row = row,
        col = col,
        title = terminal_title(width),
        title_pos = "center",
    }
end

local function close_window(win)
    if state.valid_win(win) then vim.api.nvim_win_close(win, true) end
end

function M.hide()
    state.with_changing(function()
        close_window(state.help_win)
        close_window(state.list_win)
        close_window(state.terminal_win)
        state.help_win, state.list_win, state.terminal_win = nil, nil, nil
    end)
    if state.valid_win(state.origin_win) then vim.api.nvim_set_current_win(state.origin_win) end
end

function M.edit_in_editor(path)
    local current = vim.api.nvim_get_current_win()
    if (current == state.list_win or current == state.terminal_win) and state.valid_win(state.origin_win) then
        M.hide()
    end
    vim.cmd("edit " .. vim.fn.fnameescape(path))
end

local function format_capture_hints(prefix, actions)
    if #actions == 0 then return nil end
    local hints = {}
    for _, action in ipairs(actions) do
        hints[#hints + 1] = capture_action_labels[action] or action
    end
    return prefix .. table.concat(hints, " · ")
end

function M.render()
    local cfg = config.get()
    tmux.publish(state.badge())
    if state.valid_win(state.terminal_win) then
        vim.api.nvim_win_set_config(state.terminal_win, {
            title = terminal_title(vim.api.nvim_win_get_width(state.terminal_win)),
            title_pos = "center",
        })
    end

    if not state.list_visible() or not state.list_buf or not vim.api.nvim_buf_is_valid(state.list_buf) then return end
    local list_width = vim.api.nvim_win_get_width(state.list_win)
    local list_height = vim.api.nvim_win_get_height(state.list_win)

    local lines = { " AGENTS", "" }
    local rows, slot_lines = {}, {}
    state.rows, state.slot_lines = rows, slot_lines

    for index, id in ipairs(state.slots) do
        local entry = state.states[id]
        local agent = entry and entry.agent or "terminal"
        local slot_state = state.status(id)
        local symbol = state.STATUS_SYMBOLS[slot_state] or slot_state
        local title = state.active_title(id)
        local topic = state.terminals[id] and state.terminals[id].topic_id
        if title then
            local prefix = " " .. index .. " "
            local avail = list_width - vim.fn.strdisplaywidth(prefix) - vim.fn.strdisplaywidth(symbol) - 1
            lines[#lines + 1] = prefix .. state.fit_title(title, avail) .. " " .. symbol
        else
            lines[#lines + 1] = string.format(" %d %-8s %s", index, state.harness_label(agent), symbol)
        end
        rows[#lines] = { slot = id }
        slot_lines[id] = #lines - 1

        local slot_capture = capture_ui.summary(id)
        if slot_capture then
            lines[#lines + 1] = state.fit_title("   " .. slot_capture, math.max(1, list_width - 2))
            rows[#lines] = { slot = id, capture = true }
            local hint = format_capture_hints("   c capture · ", capture_ui.row_items())
            if hint then
                lines[#lines + 1] = hint
                rows[#lines] = { slot = id, capture = true }
            end
        end
        if topic then
            lines[#lines + 1] = "   ↳ " .. state.fit_title(topic, math.max(1, list_width - 6))
            rows[#lines] = { slot = id }
        end
    end

    local capture_slot = capture_ui.source_slot()
    local source_term = capture_slot and state.terminals[capture_slot]
    local orphan_capture = capture_ui.summary(nil, source_term ~= nil and not source_term.exited)
    if orphan_capture then
        lines[#lines + 1] = ""
        lines[#lines + 1] = state.fit_title(orphan_capture, math.max(1, list_width - 2))
        rows[#lines] = { capture = true }
        local hint = format_capture_hints("   Capture: ", capture_ui.row_items())
        if hint then
            lines[#lines + 1] = hint
            rows[#lines] = { capture = true }
        end
    end

    if cfg.topics.enabled and #state.cached_topics > 0 then
        lines[#lines + 1] = ""
        lines[#lines + 1] = " TOPICS"
        local limit = math.min(#state.cached_topics, math.max(1, math.floor(list_height / 4)))
        for index = 1, limit do
            local topic = state.cached_topics[index]
            local marker = topic.project_match and "*" or " "
            local count = topic.new_notes > 0 and (" " .. topic.new_notes .. " new") or ""
            local id_text = state.fit_title(topic.id, math.max(1, list_width - 4))
            local remaining = list_width - 4 - #id_text
            if count ~= "" and remaining >= #count then
                local pad = string.rep(" ", remaining - #count)
                lines[#lines + 1] = string.format(" %s %s%s%s", marker, id_text, pad, count)
            else
                lines[#lines + 1] = state.fit_title(
                    string.format(" %s %s%s", marker, id_text, count),
                    math.max(1, list_width - 1)
                )
            end
            rows[#lines] = { topic = topic }
        end
        if #state.cached_topics > limit then
            lines[#lines + 1] = "   +" .. (#state.cached_topics - limit) .. " more"
        end
    end

    lines[#lines + 1] = ""
    lines[#lines + 1] = " RECENT"
    local available = math.max(0, list_height - #lines - 4)
    local max_title = math.max(1, list_width - 6)
    for index = 1, math.min(#state.recent, available, cfg.recent_limit) do
        local session = state.recent[index]
        local spec = harnesses.get(session.harness)
        local badge = spec and spec.badge or "??"
        lines[#lines + 1] = string.format(" %s %s", badge, state.fit_title(state.session_title(session), max_title))
        rows[#lines] = { session = session }
    end
    lines[#lines + 1] = " " .. string.rep("─", math.max(1, list_width - 2))
    local divider_row = #lines - 1
    lines[#lines + 1] = " a add   x remove   ? help"
    lines[#lines + 1] = " Enter open  Tab terminal"
    lines[#lines + 1] = " q close"

    vim.bo[state.list_buf].modifiable = true
    vim.api.nvim_buf_set_lines(state.list_buf, 0, -1, false, lines)
    vim.bo[state.list_buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(state.list_buf, state.ns, 0, -1)

    local function highlight(row, group, start_col, end_col)
        if not lines[row + 1] then return end
        vim.api.nvim_buf_set_extmark(state.list_buf, state.ns, row, start_col or 0, {
            end_col = end_col or #lines[row + 1],
            hl_group = group,
        })
    end
    highlight(0, "AgentDashboardTitle")
    local selected_row = slot_lines[state.selected]
    if selected_row then highlight(selected_row, "Visual") end
    highlight(divider_row, "Comment")
    for row, line in ipairs(lines) do
        if line == " TOPICS" or line == " RECENT" then highlight(row - 1, "AgentDashboardTitle") end
    end
    for _, id in ipairs(state.slots) do
        local st = state.status(id)
        local group = status_hl_groups[st]
        if group then
            local symbol = state.STATUS_SYMBOLS[st]
            local row = slot_lines[id]
            local line = lines[row + 1]
            if row and line then highlight(row, group, #line - #symbol) end
        end
    end
end

function M.refresh_sessions()
    if state.refresh_pending or not state.list_visible() then return end
    state.refresh_topics()
    state.refresh_pending = true
    state.refresh_at = os.time()
    state.refresh_generation = state.refresh_generation + 1
    local generation = state.refresh_generation
    local cwd = vim.fn.getcwd()
    if state.recent_cwd ~= cwd then
        state.recent, state.recent_cwd = {}, cwd
        M.render()
    end
    local function show(sessions)
        state.recent = {}
        for _, session in ipairs(sessions) do
            if not capture.is_helper(session.harness, session.id) then
                state.recent[#state.recent + 1] = session
            end
        end
        M.render()
    end
    local session_source = require("agent_dashboard.sessions")
    session_source.refresh(cwd, function(sessions)
        if generation ~= state.refresh_generation then return end
        state.refresh_pending = false
        if cwd ~= vim.fn.getcwd() then state.refresh_at = 0; return end
        show(sessions)
    end, config.get(), function(immediate, refreshed)
        if generation ~= state.refresh_generation or cwd ~= vim.fn.getcwd() then return end
        local replaced = {}
        if type(refreshed) == "table" then
            for harness, done in pairs(refreshed) do
                if done then replaced[harness] = true end
            end
        else
            for _, session in ipairs(immediate) do replaced[session.harness] = true end
        end
        local sessions = vim.list_extend(vim.tbl_filter(function(session)
            return not replaced[session.harness]
        end, state.recent), immediate)
        table.sort(sessions, function(a, b) return a.updated > b.updated end)
        show(sessions)
    end)
end

function M.show_help()
    if state.valid_win(state.help_win) then
        vim.api.nvim_set_current_win(state.help_win)
        return
    end
    local cfg = config.get()
    local help_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[help_buf].buftype = "nofile"
    vim.bo[help_buf].bufhidden = "wipe"
    vim.bo[help_buf].swapfile = false
    local help_lines = {
        "Agent Dashboard keys", "", "Sidebar",
        "  j / k       Move between rows",
        "  Enter       Open slot, session, or topic brief",
        "  1-9         Open a slot (create the next slot)",
        "  a           Add a slot",
        "  x           Remove slot / delete recent session",
        "  Tab / C-l   Return to the active terminal",
        "  l / Right   Return to the active terminal",
        "  C-w l       Return to the active terminal",
        "  t           Attach / detach topic on a slot",
        "  n           Browse notes on a topic",
        "  D / C       Topic row: capture note / consolidate",
        "  c           Slot/topic row: capture findings",
        "  o / e / r   Capture: open / diagnostics / review",
        "  A / R / X   Capture: accept / retry / cancel",
        "  d           Capture: dismiss result",
        "  y           Copy the session id of the row",
        "  D           Recent row: delete the session",
        "  ?           Show this help",
        "  q / Esc     Hide the dashboard", "", "Agent terminal",
        "  " .. (cfg.keys.list or "") .. "       Focus the sidebar",
        "  Tab / C-w h Focus sidebar (normal mode)",
        "  " .. (cfg.keys.next or "") .. " / " .. (cfg.keys.previous or "") .. "   Cycle slots",
        "  " .. (cfg.keys.hide or "") .. "       Hide the dashboard",
        "  " .. (cfg.keys.capture or "") .. "       Capture findings from this idle session",
        "", "Press q or Esc to close",
    }
    vim.api.nvim_buf_set_lines(help_buf, 0, -1, false, help_lines)
    vim.bo[help_buf].modifiable = false
    local width = math.min(48, vim.o.columns - 4)
    local height = math.min(#help_lines, vim.o.lines - 4)
    local win = state.with_changing(function()
        local opened = vim.api.nvim_open_win(help_buf, true, {
            relative = "editor",
            style = "minimal",
            border = "rounded",
            width = width,
            height = height,
            row = math.max(0, math.floor((vim.o.lines - height - 2) / 2)),
            col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
        })
        state.help_win = opened
        return opened
    end)
    vim.api.nvim_create_autocmd("WinClosed", {
        pattern = tostring(win),
        once = true,
        callback = function()
            if state.help_win == win then state.help_win = nil end
        end,
    })
    local function close()
        if state.help_win == win then state.help_win = nil end
        if vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end
        if vim.api.nvim_buf_is_valid(help_buf) then vim.api.nvim_buf_delete(help_buf, { force = true }) end
        if state.list_visible() then vim.api.nvim_set_current_win(state.list_win) end
    end
    vim.keymap.set("n", "q", close, { buffer = help_buf, nowait = true })
    vim.keymap.set("n", "<Esc>", close, { buffer = help_buf, nowait = true })
end

local function current_row()
    return state.rows[vim.api.nvim_win_get_cursor(state.list_win)[1]]
end

local function copy_session_id()
    local row = current_row()
    local session_id = row and (row.session and row.session.id
        or row.slot and state.states[row.slot] and state.states[row.slot].session)
    if type(session_id) ~= "string" or session_id == "none" or session_id == "unknown" then
        vim.notify("No session id on this row", vim.log.levels.INFO)
        return
    end
    vim.fn.setreg("+", session_id)
    vim.fn.setreg('"', session_id)
    vim.notify("Copied session id " .. session_id, vim.log.levels.INFO)
end

local function delete_recent_session()
    local row = current_row()
    local session = row and row.session
    if not session then
        vim.notify("Select a recent session to delete", vim.log.levels.INFO)
        return
    end
    for _, id in ipairs(state.slots) do
        local term, entry = state.terminals[id], state.states[id]
        local open_id = entry and entry.session or term and term.session_id
        if term and not term.exited and open_id == session.id then
            vim.notify("Close the agent terminal before deleting its session", vim.log.levels.WARN)
            return
        end
    end
    local spec = harnesses.get(session.harness)
    local label = spec and spec.name or tostring(session.harness)
    if vim.fn.confirm(
        "Delete " .. label .. ' session "' .. state.session_title(session) .. "\"? This can't be undone.",
        "&Yes\n&No", 2
    ) ~= 1 then return end
    local session_source = require("agent_dashboard.sessions")
    session_source.delete(session, vim.fn.getcwd(), function(ok, err)
        vim.schedule(function()
            if not ok then
                vim.notify("Could not delete session: " .. (err ~= "" and err or "unknown error"), vim.log.levels.ERROR)
                return
            end
            vim.notify("Deleted session " .. session.id, vim.log.levels.INFO)
            state.refresh_at = 0
            M.refresh_sessions()
        end)
    end, config.get())
end

local function attach_list_keymaps()
    local opts = { buffer = state.list_buf, silent = true }
    vim.keymap.set("n", "y", copy_session_id, opts)
    vim.keymap.set("n", "q", M.hide, opts)
    vim.keymap.set("n", "<Esc>", M.hide, opts)
    vim.keymap.set("n", "a", function() deps.add_slot() end, opts)
    vim.keymap.set("n", "x", function()
        local row = current_row()
        if row and row.slot then deps.remove_slot(row.slot)
        elseif row and row.session then delete_recent_session()
        else vim.notify("Select a terminal slot or recent session to remove", vim.log.levels.INFO) end
    end, opts)
    vim.keymap.set("n", "?", M.show_help, opts)

    local function capture_action(action)
        local row = current_row()
        if row and (row.capture or (row.slot and row.slot == capture_ui.source_slot())) then
            local ok, err = capture_ui.action(action, M.render)
            if not ok then vim.notify(err, vim.log.levels.WARN) end
        else
            vim.notify("Select the capture result row first", vim.log.levels.INFO)
        end
    end
    vim.keymap.set("n", "o", function() capture_action("open") end, opts)
    vim.keymap.set("n", "e", function() capture_action("error") end, opts)
    vim.keymap.set("n", "r", function() capture_action("review") end, opts)
    vim.keymap.set("n", "A", function()
        local row = current_row()
        if row and row.topic then
            local ok, err = deps.accept_brief_proposal(row.topic.id)
            if not ok then vim.notify(err, vim.log.levels.WARN) end
        elseif row and (row.capture or (row.slot and row.slot == capture_ui.source_slot())) then
            capture_action("accept")
        else
            vim.notify("Select a topic or completed brief capture row to accept", vim.log.levels.INFO)
        end
    end, opts)
    vim.keymap.set("n", "R", function() capture_action("retry") end, opts)
    vim.keymap.set("n", "X", function() capture_action("cancel") end, opts)
    vim.keymap.set("n", "d", function() capture_action("dismiss") end, opts)
    vim.keymap.set("n", "t", function()
        local row = current_row()
        if row and row.slot then deps.attach_row_topic(row.slot) end
    end, opts)
    vim.keymap.set("n", "n", function()
        local row = current_row()
        if row and row.topic then deps.pick_note(row.topic.id) end
    end, opts)
    vim.keymap.set("n", "D", function()
        local row = current_row()
        if row and row.topic then deps.distill(row.topic.id)
        elseif row and row.session then delete_recent_session()
        else vim.notify("Select a topic or recent session", vim.log.levels.INFO) end
    end, opts)
    vim.keymap.set("n", "c", function()
        local row = current_row()
        if row and row.slot then
            local request = deps.selected_capture_request("note", row.slot)
            if request then deps.open_capture_dialog(request) end
        elseif row and row.topic then
            deps.distill(row.topic.id)
        end
    end, opts)
    vim.keymap.set("n", "C", function()
        local row = current_row()
        if row and row.topic then deps.consolidate(row.topic.id) end
    end, opts)
    vim.keymap.set("n", "<CR>", function()
        local row = current_row()
        if row and row.session then deps.open_session(row.session)
        elseif row and row.capture then capture_action("open")
        elseif row and row.slot then deps.open_slot(row.slot)
        elseif row and row.topic then deps.open_topic(row.topic.id) end
    end, opts)
    for _, key in ipairs({ "<Tab>", "<C-l>", "l", "<Right>", "<C-w>l", "<C-w><C-l>" }) do
        vim.keymap.set("n", key, function() deps.open_slot(state.selected) end, opts)
    end
    for index = 1, 9 do
        local slot_index = index
        vim.keymap.set("n", tostring(slot_index), function()
            if state.slots[slot_index] then deps.open_slot(state.slots[slot_index])
            elseif slot_index == #state.slots + 1 then deps.add_slot() end
        end, opts)
    end
    for key, delta in pairs({ j = 1, k = -1 }) do
        vim.keymap.set("n", key, function()
            local row = vim.api.nvim_win_get_cursor(state.list_win)[1]
            repeat
                row = row + delta
            until state.rows[row] or row < 1 or row > vim.api.nvim_buf_line_count(state.list_buf)
            if state.rows[row] then vim.api.nvim_win_set_cursor(state.list_win, { row, 0 }) end
        end, opts)
    end
end

function M.toggle()
    if state.list_visible() then M.hide(); return end
    state.refresh_topics()
    local rect = M.geometry()
    if not rect then
        vim.notify("Agent dashboard needs at least 70 columns and 14 lines", vim.log.levels.WARN)
        return
    end
    if #state.slots == 0 then deps.create_slot({ silent = true }) end
    if not state.valid_win(state.terminal_win) then state.origin_win = vim.api.nvim_get_current_win() end
    if not state.list_buf or not vim.api.nvim_buf_is_valid(state.list_buf) then
        state.list_buf = vim.api.nvim_create_buf(false, true)
        vim.bo[state.list_buf].bufhidden = "hide"
        vim.bo[state.list_buf].modifiable = false
        attach_list_keymaps()
    end
    state.with_changing(function()
        state.list_win = vim.api.nvim_open_win(state.list_buf, false, {
            relative = "editor",
            style = "minimal",
            border = "rounded",
            row = rect.row,
            col = rect.col,
            width = rect.sidebar,
            height = rect.height,
            title = " Agents ",
            title_pos = "center",
        })
        vim.wo[state.list_win].cursorline = true
        vim.wo[state.list_win].number = false
        vim.wo[state.list_win].relativenumber = false
        vim.wo[state.list_win].wrap = false
    end)
    deps.open_slot(state.selected)
    M.refresh_sessions()
end

function M.focus_list()
    if not state.list_visible() then M.toggle() end
    if not state.list_visible() then return end
    vim.cmd("stopinsert")
    vim.api.nvim_set_current_win(state.list_win)
    vim.api.nvim_win_set_cursor(state.list_win, { (state.slot_lines[state.selected] or state.selected_index() + 1) + 1, 0 })
end

function M.on_resize()
    if not state.valid_win(state.terminal_win) and not state.list_visible() then return end
    local rect = M.geometry()
    if not rect then M.hide(); return end
    if state.list_visible() then
        vim.api.nvim_win_set_config(state.list_win, {
            relative = "editor",
            row = rect.row,
            col = rect.col,
            width = rect.sidebar,
            height = rect.height,
        })
        M.render()
    end
    if state.valid_win(state.terminal_win) then
        vim.api.nvim_win_set_config(state.terminal_win, M.terminal_config())
    end
end

return M
