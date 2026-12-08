-- Shared runtime state and pure state queries for the dashboard.
local M = {}
local config = require("agent_dashboard.config")
local harnesses = require("agent_dashboard.harnesses")
local topic_source = require("agent_dashboard.topics")
local capture_ui = require("agent_dashboard.capture_ui")

M.MAX_SLOT_ID = 9999

M.STATUS_SYMBOLS = {
    blocked = "!",
    done = "✓",
    working = "●",
    idle = "○",
    unknown = "?",
    restored = "↻",
}

M.slots = {}
M.terminals = {}
M.states = {}
M.saved = {}
M.recent = {}
M.rows = {}
M.slot_lines = {}
M.cached_topics = {}
M.recent_cwd = nil
M.refresh_at = 0
M.refresh_pending = false
M.refresh_generation = 0
M.next_id = 100
M.selected = nil
M.list_buf = nil
M.list_win = nil
M.terminal_win = nil
M.origin_win = nil
M.help_win = nil
M.timer = nil
M.state_dir = nil
M.ns = nil
M.changing = false

function M.valid_win(win)
    return win and vim.api.nvim_win_is_valid(win)
end

function M.list_visible()
    return M.valid_win(M.list_win)
end

function M.owns_popup(win)
    return (M.help_win ~= nil and win == M.help_win) or capture_ui.owns_window(win)
end

-- Executes `fn` while suppressing WinEnter/WinClosed side-effects, guaranteeing
-- `changing` is restored even on early return or error.
function M.with_changing(fn)
    local previous = M.changing
    M.changing = true
    local results = { pcall(fn) }
    M.changing = previous
    if not results[1] then error(results[2], 0) end
    return unpack(results, 2)
end

function M.slot_index(id)
    for index, slot in ipairs(M.slots) do
        if slot == id then return index end
    end
    return nil
end

function M.selected_index()
    return M.slot_index(M.selected) or 1
end

function M.session_title(session)
    local title = type(session.title) == "string" and session.title:gsub("%s+", " "):gsub("^%s+", "") or ""
    return title ~= "" and title or session.id
end

function M.fit_title(title, width)
    width = math.max(1, width)
    title = vim.fn.strcharpart(title, 0, width)
    while vim.fn.strdisplaywidth(title) > width do
        title = vim.fn.strcharpart(title, 0, vim.fn.strchars(title) - 1)
    end
    return title
end

function M.active_title(id)
    local term = M.terminals[id]
    if not term or term.exited then return nil end
    local entry = M.states[id]
    local session_id = entry and entry.session or term.session_id
    if not session_id then return nil end
    for _, session in ipairs(M.recent) do
        if session.id == session_id and (not entry or entry.agent == session.harness) then
            term.title = M.session_title(session)
            return term.title
        end
    end
    return term.title
end

function M.status(id)
    local term = M.terminals[id]
    if not term or not term.bufnr or not vim.api.nvim_buf_is_valid(term.bufnr) then
        return term and term.restore and "restored" or "empty"
    end
    if term.exited then return "exited" end
    local entry = M.states[id]
    if not entry then return "shell" end
    if entry.stale then return "unknown" end
    -- A running agent with no session selected (e.g. the OpenCode home screen) is idle, not unknown.
    if entry.session == "none" then return "idle" end
    if entry.state == "idle" and not entry.seen then return "done" end
    return entry.state
end

function M.badge()
    local present = {}
    for _, id in ipairs(M.slots) do present[M.status(id)] = true end
    for _, state_name in ipairs({ "blocked", "working", "unknown", "idle", "done" }) do
        if present[state_name] then return M.STATUS_SYMBOLS[state_name] end
    end
    return ""
end

function M.refresh_topics()
    local cfg = config.get()
    if not cfg.topics.enabled then
        M.cached_topics = {}
        return
    end
    local topics = topic_source.list()
    if cfg.topics.suggest_for_cwd ~= false then
        local matching = {}
        for _, topic in ipairs(topic_source.for_cwd(vim.fn.getcwd(), topics)) do
            matching[topic.id] = true
        end
        for _, topic in ipairs(topics) do
            topic.project_match = matching[topic.id] == true
        end
    end
    M.cached_topics = topics
end

function M.selected_source(slot_id)
    local id = slot_id or M.selected
    local term, entry = M.terminals[id], M.states[id]
    local project = entry and entry.project or term and term.cwd or vim.fn.getcwd()
    local source = { project = project }
    source.harness = entry and entry.agent or term and term.agent
    source.session = entry and entry.session or term and term.session_id
    if source.session == "none" or source.session == "unknown" then source.session = nil end
    return source
end

function M.harness_label(agent)
    local spec = harnesses.get(agent)
    return spec and spec.slot_label or agent
end

return M
