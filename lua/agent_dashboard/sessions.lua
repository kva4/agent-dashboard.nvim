-- Session discovery and deletion orchestrator across all supported harnesses.
local M = {}
local antigravity = require("agent_dashboard.sessions.antigravity")
local claude = require("agent_dashboard.sessions.claude")
local opencode = require("agent_dashboard.sessions.opencode")

local sources = {
    claude = claude,
    opencode = opencode,
    antigravity = antigravity,
}

local function merge_lists(lists, limit)
    local combined = {}
    for _, list in ipairs(lists) do
        if type(list) == "table" then vim.list_extend(combined, list) end
    end
    table.sort(combined, function(a, b) return a.updated > b.updated end)
    while #combined > limit do table.remove(combined) end
    return combined
end

-- Deletes a recent session through its harness. `callback(ok, err)` runs once the data is gone.
function M.delete(session, cwd, callback, opts)
    local source = type(session) == "table" and sources[session.harness] or nil
    if not source then
        callback(false, "Unknown harness")
        return
    end
    source.delete(session, cwd, callback, opts or {})
end

-- `opencode` can hang (e.g. a wrapper waiting on an interactive login), so local
-- sessions go to `on_partial(sessions, refreshed)` at once and slow queries drop on timeout.
function M.refresh(cwd, callback, opts, on_partial)
    opts = opts or {}
    local limit = opts.recent_limit or 10
    local claude_list = claude.list(cwd, limit, opts)
    local has_opencode = opencode.available()

    local opencode_done = not has_opencode
    local agy_done = false
    local opencode_list, agy_list = {}, {}
    local delivered = false

    local function maybe_finish()
        if delivered or not opencode_done or not agy_done then return end
        delivered = true
        callback(merge_lists({ opencode_list, claude_list, agy_list }, limit))
    end

    antigravity.list_async(cwd, limit, opts, function(sessions, sync)
        agy_list = sessions or {}
        agy_done = true
        if not sync and not opencode_done and on_partial then
            on_partial(merge_lists({ claude_list, agy_list }, limit), { claude = true, antigravity = true })
        end
        maybe_finish()
    end)

    if not has_opencode then
        if not agy_done and on_partial then
            on_partial(vim.list_slice(claude_list, 1, limit), { claude = true })
        end
        maybe_finish()
        return
    end

    if on_partial then
        if agy_done then
            on_partial(merge_lists({ claude_list, agy_list }, limit), { claude = true, antigravity = true })
        else
            on_partial(vim.list_slice(claude_list, 1, limit), { claude = true })
        end
    end

    opencode.list_async(cwd, limit, opts, function(sessions)
        opencode_list = sessions or {}
        opencode_done = true
        maybe_finish()
    end)
end

-- Exposed for unit tests.
M._utc_timestamp_ms = antigravity.utc_timestamp_ms
M._parse_jetbox_summaries = antigravity.parse_jetbox_summaries

return M
