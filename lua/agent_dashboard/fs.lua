-- Shared durable file I/O, JSON reading, and worker environment isolation helpers.
local M = {}
local platform = require("agent_dashboard.platform")

function M.read_range(path, offset, length)
    local fd = vim.uv.fs_open(path, "r", 0)
    if not fd then return nil end
    local data = vim.uv.fs_read(fd, length, offset)
    vim.uv.fs_close(fd)
    return data
end

function M.read_all(path)
    local info = vim.uv.fs_stat(path)
    if not info or info.type ~= "file" then return nil end
    if (info.size or 0) == 0 then return "" end
    return M.read_range(path, 0, info.size)
end

-- Reads at most the last max_bytes of a file. When the file is longer, the
-- partial first line is dropped so callers only see whole lines.
function M.read_tail(path, max_bytes)
    local info = vim.uv.fs_stat(path)
    if not info or info.type ~= "file" then return nil end
    local size = info.size or 0
    if size <= max_bytes then return M.read_all(path) end
    local data = M.read_range(path, size - max_bytes, max_bytes)
    if not data then return nil end
    local newline = data:find("\n", 1, true)
    return newline and data:sub(newline + 1) or ""
end

function M.read_text(path, flags)
    if vim.fn.filereadable(path) ~= 1 then return nil end
    local ok, lines = pcall(vim.fn.readfile, path, flags or "")
    if not ok or type(lines) ~= "table" then return nil end
    return table.concat(lines, "\n")
end

function M.read_json(path, flags)
    local text = M.read_text(path, flags)
    if not text then return nil end
    local ok, decoded = pcall(vim.json.decode, text)
    return ok and type(decoded) == "table" and decoded or nil
end

local function write_and_sync(fd, text)
    local offset = 0
    while offset < #text do
        local written, err = vim.uv.fs_write(fd, text:sub(offset + 1), offset)
        if not written or written <= 0 then
            return nil, err or "Write failed"
        end
        offset = offset + written
    end
    local synced, sync_err = vim.uv.fs_fsync(fd)
    if not synced then return nil, sync_err or "Fsync failed" end
    return true
end

-- Exclusive creation prevents silently overwriting pre-existing or concurrently
-- created files. Writes are looped and fsynced before closing.
function M.write_new(path, text)
    if type(path) ~= "string" or type(text) ~= "string" then
        return nil, "Invalid write"
    end
    local fd, err = vim.uv.fs_open(path, "wx", 384)
    if not fd then return nil, err or "File already exists" end
    local ok, failure = write_and_sync(fd, text)
    local close_ok, close_err = vim.uv.fs_close(fd)
    if not ok then
        vim.uv.fs_unlink(path)
        return nil, failure
    end
    if not close_ok then
        vim.uv.fs_unlink(path)
        return nil, close_err or "Close failed"
    end
    return true
end

-- Writes via a PID-scoped temporary file with fsync + atomic rename so readers
-- never observe partial content and concurrent Neovim processes don't collide.
function M.write_atomic(path, text, opts)
    if type(path) ~= "string" or type(text) ~= "string" then
        return nil, "Invalid write"
    end
    opts = opts or {}
    local temporary = opts.tmp_path or (path .. ".tmp." .. vim.fn.getpid())
    local fd, open_err = vim.uv.fs_open(temporary, "w", 384)
    if not fd then return nil, open_err end
    local ok, write_err = write_and_sync(fd, text)
    local closed, close_err = vim.uv.fs_close(fd)
    if not ok or not closed then
        vim.uv.fs_unlink(temporary)
        return nil, write_err or close_err or "Incomplete atomic write"
    end
    local renamed, rename_err = vim.uv.fs_rename(temporary, path)
    if not renamed and platform.is_windows() then
        vim.wait(10)
        renamed, rename_err = vim.uv.fs_rename(temporary, path)
    end
    if not renamed then
        vim.uv.fs_unlink(temporary)
        return nil, rename_err
    end
    return true
end

-- Builds an isolated subprocess environment without Neovim/dashboard reporter
-- identity variables, while preserving user credentials and tool configuration.
function M.clean_env(extra_strip_patterns, extra_vars)
    local env = {}
    for key, value in pairs(vim.fn.environ()) do
        local strip = key == "NVIM" or key:match("^NVIM_AGENT_") ~= nil
        if not strip and extra_strip_patterns then
            for _, pattern in ipairs(extra_strip_patterns) do
                if key:match(pattern) ~= nil then
                    strip = true
                    break
                end
            end
        end
        if not strip then env[key] = value end
    end
    if type(extra_vars) == "table" then
        for key, value in pairs(extra_vars) do
            env[key] = value
        end
    end
    return env
end

-- Neovim < 0.11.3 passes `opts.env` straight to `uv.spawn` when `clear_env = true`
-- without converting `{ K = V }` into `{ "K=V", ... }`, leaving the child with an
-- empty environment (no PATH -> ENOENT). On those versions, attach the array form
-- alongside the string keys so `uv.spawn` receives the full env while callers and
-- tests inspecting `env.KEY` work identically across all Neovim versions.
function M.system_env(env)
    if type(env) ~= "table" or vim.fn.has("nvim-0.11.3") == 1 then
        return env
    end
    local out = {}
    for key, value in pairs(env) do
        if type(key) == "string" then
            out[key] = value
            out[#out + 1] = key .. "=" .. tostring(value)
        end
    end
    return out
end

return M
