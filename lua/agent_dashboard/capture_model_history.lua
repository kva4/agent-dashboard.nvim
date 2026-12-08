-- Model preferences are independent of helper ownership and capture output.
local M = {}
local harnesses = require("agent_dashboard.harnesses")
local fs = require("agent_dashboard.fs")
local path, last, recent
local kinds = { "note", "brief" }

M.validate = harnesses.validate_model

function M.setup(filename)
    path, last, recent = filename, {}, {}
    local data = fs.read_json(path)
    if not data or data.schema ~= 1 then return end
    for _, harness in ipairs(harnesses.ORDER) do
        last[harness], recent[harness] = {}, {}
        local saved = type(data.last) == "table" and data.last[harness]
        for _, kind in ipairs(kinds) do
            local model = type(saved) == "table" and saved[kind]
            if type(model) == "string" and M.validate(harness, model) then last[harness][kind] = model end
        end
        local models = type(data.recent) == "table" and data.recent[harness]
        if type(models) == "table" then
            for _, model in ipairs(models) do
                if #recent[harness] >= 8 then break end
                if type(model) == "string" and M.validate(harness, model) and not vim.tbl_contains(recent[harness], model) then
                    recent[harness][#recent[harness] + 1] = model
                end
            end
        end
    end
end

function M.get(harness, kind) return last and last[harness] and last[harness][kind] end
function M.choices(harness) return vim.deepcopy(recent and recent[harness] or {}) end

function M.remember(harness, kind, model)
    if not path then return true end
    if not harnesses.is_known(harness) or not vim.tbl_contains(kinds, kind) then
        return nil, "Invalid capture model preference"
    end
    local valid, err = M.validate(harness, model)
    if not valid then return nil, err end
    last[harness] = last[harness] or {}
    last[harness][kind] = model
    recent[harness] = recent[harness] or {}
    if model then
        local models = { model }
        for _, previous in ipairs(recent[harness]) do
            if previous ~= model and #models < 8 then models[#models + 1] = previous end
        end
        recent[harness] = models
    end
    local text = vim.json.encode({ schema = 1, last = last, recent = recent })
    return fs.write_atomic(path, text)
end

return M
