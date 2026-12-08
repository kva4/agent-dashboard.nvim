-- Single source of truth for supported agent harnesses, session ID rules,
-- model validation, and reporter/hook configuration snippets.
local M = {}
local platform = require("agent_dashboard.platform")

M.UUID_PATTERN = "^[%x]+%-%x+%-%x+%-%x+%-%x+$"
M.OPENCODE_ID_PATTERN = "^ses_[%w]+$"
M.ORDER = { "claude", "opencode", "antigravity" }

M.specs = {
    claude = {
        id = "claude",
        exe = "claude",
        name = "Claude",
        badge = "CC",
        slot_label = "claude",
        resume = "claude --resume ",
        id_pattern = M.UUID_PATTERN,
        prompt_delivery = false,
    },
    opencode = {
        id = "opencode",
        exe = "opencode",
        name = "OpenCode",
        badge = "OC",
        slot_label = "opencode",
        resume = "opencode --session ",
        id_pattern = M.OPENCODE_ID_PATTERN,
        prompt_delivery = true,
        model_pattern = "^[^/]+/.+$",
        model_error = "OpenCode capture model must use provider/model format",
    },
    antigravity = {
        id = "antigravity",
        exe = "agy",
        name = "Antigravity",
        badge = "AG",
        slot_label = "agy",
        resume = "agy --conversation ",
        id_pattern = M.UUID_PATTERN,
        prompt_delivery = true,
    },
}

function M.get(id)
    return M.specs[id]
end

function M.is_known(id)
    return M.specs[id] ~= nil
end

function M.valid_uuid(id)
    return type(id) == "string" and id:match(M.UUID_PATTERN) ~= nil
end

function M.valid_session_id(harness, id)
    local spec = M.specs[harness]
    return spec ~= nil and type(id) == "string" and id:match(spec.id_pattern) ~= nil
end

function M.needs_prompt_delivery(harness)
    local spec = M.specs[harness]
    return spec ~= nil and spec.prompt_delivery == true
end

function M.validate_model(harness, model)
    if model == nil then return true end
    if type(model) ~= "string" or vim.trim(model) == "" then
        return nil, "Capture model must be a non-empty string"
    end
    local spec = M.specs[harness]
    if spec and spec.model_pattern and not model:match(spec.model_pattern) then
        return nil, spec.model_error
    end
    return true
end

function M.claude_hook_path()
    return platform.plugin_root() .. "/extras/claude/agent-dashboard-report.sh"
end

function M.antigravity_reporter_path()
    return platform.plugin_root() .. "/extras/antigravity/agent-dashboard-report.lua"
end

local function antigravity_command(action)
    return "nvim --headless -u NONE -i NONE -l "
        .. platform.command_quote(M.antigravity_reporter_path()) .. " " .. action
end

function M.antigravity_settings()
    return vim.json.encode({
        title = {
            type = "command",
            command = antigravity_command("status"),
        },
    })
end

function M.hooks(target)
    if target == "antigravity" then
        return vim.json.encode({
            ["agent-dashboard"] = {
                SessionStart = { { type = "command", command = antigravity_command("start") } },
                PreInvocation = { { type = "command", command = antigravity_command("working") } },
                Stop = { { type = "command", command = antigravity_command("idle") } },
            },
        })
    elseif target == "antigravity-settings" then
        return M.antigravity_settings()
    elseif target ~= nil and target ~= "claude" then
        return nil, "Usage: AgentDashboard hooks [claude|antigravity|antigravity-settings]"
    end
    local command = "bash " .. platform.command_quote(M.claude_hook_path())
    local hooks = {
        hooks = {
            SessionStart = { { hooks = { { type = "command", command = command .. " start" } } } },
            UserPromptSubmit = { { hooks = { { type = "command", command = command .. " working" } } } },
            Stop = { { hooks = { { type = "command", command = command .. " idle" } } } },
            Notification = { {
                matcher = "permission_prompt",
                hooks = { { type = "command", command = command .. " blocked" } },
            } },
            SessionEnd = { { hooks = { { type = "command", command = command .. " end" } } } },
        },
    }
    return vim.json.encode(hooks)
end

return M
