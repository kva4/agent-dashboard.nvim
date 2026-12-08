-- Remembers which agent sessions were open so they can be resumed after nvim
-- restarts. One JSON file per key (an nvim session file or a cwd).
local M = {}
local harnesses = require("agent_dashboard.harnesses")
local fs = require("agent_dashboard.fs")
local dir
local written = {}

local function file_for(key)
    return dir .. "/" .. vim.fn.sha256(key) .. ".json"
end

function M.valid(entry)
    return type(entry) == "table" and harnesses.valid_session_id(entry.agent, entry.session)
end

function M.setup(path)
    dir = path
    written = {}
end

-- Replaces the saved slots for `key`. An empty list removes the file.
function M.save(key, entries)
    if not dir then return end
    local encoded = vim.json.encode({ key = key, slots = entries })
    if written[key] == encoded then return end
    local path = file_for(key)
    if #entries == 0 then
        vim.fn.delete(path)
    else
        vim.fn.mkdir(dir, "p", 448)
        if not fs.write_atomic(path, encoded .. "\n") then return end
    end
    written[key] = encoded
end

function M.load(key)
    if not dir then return {} end
    local data = fs.read_json(file_for(key))
    if not data or data.key ~= key or type(data.slots) ~= "table" then return {} end
    local entries = {}
    for _, entry in ipairs(data.slots) do
        if M.valid(entry) then entries[#entries + 1] = entry end
    end
    return entries
end

return M
