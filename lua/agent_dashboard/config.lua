-- Central configuration defaults and normalized runtime access.
local M = {}

local function make_defaults()
    return {
        recent_limit = 10,
        opencode_timeout = 5000,
        antigravity_timeout = 5000,
        -- "session": resume saved slots when an nvim session loads; "manual": only
        -- via :AgentDashboard restore; false: don't remember slots at all.
        restore = "session",
        height = 0.78,
        tmux = true,
        capture_models = {
            claude = "claude-sonnet-5-5",
            opencode = "openai/gpt-6.1-sol",
            note = {},
            brief = {},
        },
        notifications = { enabled = true, macos = false },
        keys = {
            list = "<C-h>",
            next = "<M-j>",
            previous = "<M-k>",
            hide = "<C-q>",
            escape = "jk",
            capture = "<M-c>",
        },
        topics = {
            enabled = true,
            dir = vim.fn.stdpath("data") .. "/agent-dashboard/topics",
            brief_max_lines = 150,
            suggest_for_cwd = true,
            deliver = true,
            auto_distill = false,
        },
    }
end

local current = make_defaults()

function M.defaults()
    return make_defaults()
end

function M.get()
    return current
end

function M.apply(opts)
    current = vim.tbl_deep_extend("force", current, opts or {})
    if type(current.topics) ~= "table" then
        local enabled = current.topics ~= false
        current.topics = make_defaults().topics
        current.topics.enabled = enabled
    end
    return current
end

function M.set_brief_max_lines(limit)
    if type(limit) == "number" and limit > 0 then
        current.topics.brief_max_lines = math.floor(limit)
    end
end

function M.notifications()
    local notifications = current.notifications
    if type(notifications) == "table" then
        return { enabled = notifications.enabled ~= false, macos = notifications.macos == true }
    end
    return { enabled = notifications ~= false, macos = false }
end

function M.reset()
    current = make_defaults()
    return current
end

return M
