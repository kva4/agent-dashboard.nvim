-- Public API facade and lifecycle setup for agent-dashboard.nvim.
local M = {}
local config = require("agent_dashboard.config")
local harnesses = require("agent_dashboard.harnesses")
local tmux = require("agent_dashboard.tmux")
local topic_source = require("agent_dashboard.topics")
local capture = require("agent_dashboard.capture")
local capture_ui = require("agent_dashboard.capture_ui")
local slot_store = require("agent_dashboard.slots")
local state = require("agent_dashboard.state")
local status_mod = require("agent_dashboard.status")
local terminal = require("agent_dashboard.terminal")
local ui = require("agent_dashboard.ui")
local commands = require("agent_dashboard.commands")

-- Wire acyclic module callbacks once at load time.
terminal.setup({
    render = ui.render,
    hide = ui.hide,
    terminal_config = ui.terminal_config,
    focus_list = ui.focus_list,
    distill = commands.distill,
    attach_topic = commands.attach_topic,
})

ui.setup({
    create_slot = terminal.create_slot,
    open_slot = terminal.open_slot,
    open_session = terminal.open_session,
    add_slot = terminal.add_slot,
    remove_slot = terminal.remove_slot,
    attach_row_topic = commands.attach_row_topic,
    pick_note = commands.pick_note,
    open_topic = commands.open_topic,
    distill = commands.distill,
    consolidate = commands.consolidate,
    accept_brief_proposal = commands.accept_brief_proposal,
    selected_capture_request = commands.selected_capture_request,
    open_capture_dialog = commands.open_capture_dialog,
})

-- Public API
M.toggle = ui.toggle
M.toggle_slot = terminal.toggle_slot
M.focus_list = ui.focus_list
M.cycle_slot = terminal.cycle_slot
M.status = state.badge
M.send_context = terminal.send_context
M.attach_topic = commands.attach_topic
M.attached_topic = commands.attached_topic
M.note = commands.note
M.distill = commands.distill
M.brief = commands.brief
M.consolidate = commands.consolidate
M.review_consolidation = commands.review_consolidation
M.restore = terminal.restore
M.claude_hook_path = harnesses.claude_hook_path
M.antigravity_reporter_path = harnesses.antigravity_reporter_path
M.antigravity_settings = harnesses.antigravity_settings
M.hooks = harnesses.hooks
M.pick_block = commands.pick_block
M.hide = ui.hide
M.list_visible = state.list_visible
M.slot_index = state.slot_index

-- Slot ids stay the same for the life of the Neovim instance; indexes shift
-- when a slot is removed, so integrations should store ids.
function M.slots()
    return vim.deepcopy(state.slots)
end

function M.selected_slot()
    return state.selected
end

function M.is_open()
    return state.valid_win(state.terminal_win) or state.list_visible()
end

-- Shows a slot without toggling: an already visible slot stays visible.
-- opts.list also opens the sidebar. Returns false for an unknown slot id.
function M.open_slot(id, opts)
    if type(id) ~= "number" or not state.terminals[id] then return false end
    if opts and opts.list and not state.list_visible() then
        state.selected = id
        ui.toggle()
    else
        terminal.open_slot(id)
    end
    return state.selected == id and state.valid_win(state.terminal_win) or false
end

function M.code_blocks(slot_id, opts)
    return require("agent_dashboard.blocks").list(slot_id, opts)
end

function M.setup(opts)
    if state.timer then return end
    local cfg = config.apply(opts)
    topic_source.setup(cfg.topics)
    capture.setup({
        dir = cfg.capture_dir or (vim.fn.stdpath("state") .. "/agent-dashboard/capture"),
        models = cfg.capture_models,
        antigravity_dir = cfg.antigravity_dir,
        claude_projects = cfg.claude_projects,
        on_change = function()
            state.refresh_topics()
            ui.render()
        end,
    })
    capture_ui.setup(capture, {
        review_brief = commands.review_consolidation,
        accept_brief = commands.accept_brief_proposal,
        open_result = ui.edit_in_editor,
        create_topic = function(id, source)
            local topic, err = topic_source.create(id, { projects = { source.project } })
            if topic then state.refresh_topics() end
            return topic, err
        end,
        validate_retry = function(request)
            local source = request.source
            local term, entry = state.terminals[source.slot_id], state.states[source.slot_id]
            if not term or term.exited or not entry or entry.stale or entry.state ~= "idle"
                or entry.session ~= source.session or entry.agent ~= source.harness then
                return nil, "Resume the original source in an idle slot before retrying capture"
            end
            return capture.validate(request)
        end,
    })

    state.ns = vim.api.nvim_create_namespace("agent_dashboard")
    M.ns = state.ns
    for group, target in pairs({
        AgentDashboardBlocked = "DiagnosticError",
        AgentDashboardWorking = "DiagnosticInfo",
        AgentDashboardDone = "DiagnosticWarn",
        AgentDashboardUnknown = "DiagnosticHint",
        AgentDashboardTitle = "Title",
    }) do
        vim.api.nvim_set_hl(0, group, { default = true, link = target })
    end

    state.state_dir = vim.fn.stdpath("state") .. "/agent-dashboard/" .. vim.fn.getpid() .. "-"
        .. string.format("%d", vim.uv.hrtime())
    vim.fn.mkdir(state.state_dir, "p", 448)
    slot_store.setup(cfg.restore and (cfg.slots_dir or (vim.fn.stdpath("state") .. "/agent-dashboard/slots")) or nil)

    local group = vim.api.nvim_create_augroup("AgentDashboard", { clear = true })
    if cfg.restore == "session" then
        vim.api.nvim_create_autocmd("SessionLoadPost", {
            group = group,
            callback = function() terminal.restore() end,
        })
    end
    if cfg.tmux then tmux.setup(state.state_dir) end

    local poll_callbacks = {
        refresh_sessions = ui.refresh_sessions,
        remember = terminal.remember,
        render = ui.render,
    }
    state.timer = vim.uv.new_timer()
    state.timer:start(0, 1000, vim.schedule_wrap(function()
        status_mod.poll(poll_callbacks)
    end))

    vim.api.nvim_create_autocmd("DirChanged", {
        group = group,
        callback = function()
            state.refresh_generation = state.refresh_generation + 1
            state.refresh_pending = false
            state.refresh_at = 0
            ui.refresh_sessions()
        end,
    })
    commands.register()
    vim.api.nvim_create_autocmd("WinEnter", {
        group = group,
        callback = function()
            if not state.changing and state.list_visible() then
                local current = vim.api.nvim_get_current_win()
                if current ~= state.list_win and current ~= state.terminal_win and not state.owns_popup(current) then
                    ui.hide()
                end
            end
            if state.valid_win(state.terminal_win) and vim.api.nvim_get_current_win() == state.terminal_win then
                status_mod.mark_seen(state.selected, ui.render)
            end
        end,
    })
    vim.api.nvim_create_autocmd("WinClosed", {
        group = group,
        callback = function(event)
            if state.changing then return end
            local closed = tonumber(event.match)
            if closed == state.list_win then state.list_win = nil end
            if closed == state.terminal_win then state.terminal_win = nil end
            if closed == state.help_win then state.help_win = nil end
        end,
    })
    vim.api.nvim_create_autocmd("VimResized", {
        group = group,
        callback = ui.on_resize,
    })
    vim.api.nvim_create_autocmd("VimLeavePre", {
        group = group,
        callback = function()
            if state.timer then
                state.timer:stop()
                state.timer:close()
            end
            tmux.teardown()
            vim.fn.delete(state.state_dir, "rf")
        end,
    })
end

return M
