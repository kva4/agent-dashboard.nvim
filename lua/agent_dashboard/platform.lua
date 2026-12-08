-- Cross-platform helpers for Linux, macOS, and Windows.
local M = {}

function M.is_windows()
    return vim.fn.has("win32") == 1 or vim.fn.has("win64") == 1
end

function M.is_macos()
    return vim.fn.has("mac") == 1 or vim.fn.has("macunix") == 1
end

function M.is_abs(path)
    if type(path) ~= "string" or path == "" then return false end
    return path:sub(1, 1) == "/"
        or path:match("^[%a]:[/\\]") ~= nil
        or path:sub(1, 2) == "\\\\"
        or path:sub(1, 2) == "//"
end

function M.join(...)
    local parts = {}
    for _, part in ipairs({ ... }) do
        if type(part) == "string" and part ~= "" then
            parts[#parts + 1] = (part:gsub("\\", "/"))
        end
    end
    if #parts == 0 then return "" end
    local unc = parts[1]:sub(1, 2) == "//"
    local joined = table.concat(parts, "/"):gsub("/+", "/")
    if unc then joined = "/" .. joined end
    if #joined > 1 and not joined:match("^[%a]:/$") then
        joined = joined:gsub("/+$", "")
    end
    return joined
end

local function is_windows_path(path)
    return path:match("^[%a]:[/\\]") ~= nil or path:sub(1, 2) == "\\\\" or path:sub(1, 2) == "//"
end

function M.normalize_path(path)
    if type(path) ~= "string" or path == "" then return "" end
    local normalized = path:gsub("\\", "/")
    local unc = normalized:sub(1, 2) == "//"
    normalized = normalized:gsub("/+", "/")
    if unc then normalized = "/" .. normalized end
    if normalized:match("^[%a]:$") then normalized = normalized .. "/" end
    normalized = normalized:gsub("^([%a]):/", function(drive) return drive:upper() .. ":/" end)
    if #normalized > 1 and not normalized:match("^[%a]:/$") then
        normalized = normalized:gsub("/+$", "")
    end
    return normalized
end

function M.path_key(path, windows)
    local normalized = M.normalize_path(path)
    if normalized == "" then return "" end
    if windows == nil then windows = M.is_windows() or is_windows_path(normalized) end
    return windows and normalized:lower() or normalized
end

function M.same_path(a, b, windows)
    if type(a) ~= "string" or type(b) ~= "string" or a == "" or b == "" then return false end
    local key_a, key_b = M.path_key(a, windows), M.path_key(b, windows)
    if key_a == key_b then return true end
    local real_a = vim.uv.fs_realpath(a)
    local real_b = vim.uv.fs_realpath(b)
    if real_a and real_b then
        return M.path_key(real_a, windows) == M.path_key(real_b, windows)
    end
    if real_a and M.path_key(real_a, windows) == key_b then return true end
    if real_b and key_a == M.path_key(real_b, windows) then return true end
    return false
end

local function resolve_abs(path)
    if path:sub(1, 1) == "~" then path = vim.fn.expand(path) end
    if M.is_abs(path) then return path end
    return vim.fn.fnamemodify(path, ":p")
end

function M.path_in_project(project, cwd, windows)
    if type(project) ~= "string" or project == "" or type(cwd) ~= "string" or cwd == "" then return false end
    local proj = M.path_key(resolve_abs(project), windows)
    local dir = M.path_key(resolve_abs(cwd), windows)
    if proj == "" or dir == "" then return false end
    if dir == proj then return true end
    local prefix = proj:sub(-1) == "/" and proj or (proj .. "/")
    return dir:sub(1, #prefix) == prefix
end

local function percent_decode(str)
    return (str:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end

-- Converts file:// URIs (Unix, macOS, Windows drive, and Windows UNC) to normalized paths.
function M.file_uri_to_path(uri)
    if type(uri) ~= "string" or uri == "" then return nil end
    if not uri:match("^[fF][iI][lL][eE]://") then return M.normalize_path(uri) end
    local rest = uri:sub(8)
    local path
    if rest:sub(1, 1) == "/" then
        path = percent_decode(rest)
    elseif rest:lower():sub(1, 10) == "localhost/" then
        path = percent_decode(rest:sub(10))
    else
        local host, tail = rest:match("^([^/]+)(/.*)$")
        if not host then return nil end
        path = "//" .. percent_decode(host) .. percent_decode(tail)
    end
    -- Strip leading slash before Windows drive letters: /C:/Users/... -> C:/Users/...
    if path:match("^/[%a]:[/\\]") or path:match("^/[%a]:$") then
        path = path:sub(2)
    end
    return M.normalize_path(path)
end

-- ConPTY on Windows expects CR to submit a command; Unix PTYs expect LF.
function M.term_newline(windows)
    if windows == nil then windows = M.is_windows() end
    return windows and "\r" or "\n"
end

-- Quotes a path for commands invoked via `sh -c` (Unix) or `cmd /c` (Windows).
function M.command_quote(path, windows)
    if windows == nil then windows = M.is_windows() end
    if windows then
        local native = tostring(path):gsub("/", "\\"):gsub('"', '\\"')
        return '"' .. native .. '"'
    end
    return vim.fn.shellescape(tostring(path))
end

function M.plugin_root()
    local source = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")
    return (source:gsub("/lua/agent_dashboard/platform%.lua$", ""))
end

function M.process_alive(pid)
    if type(pid) ~= "number" or pid <= 0 then return true end
    local ok, result, err = pcall(vim.uv.kill, pid, 0)
    if not ok then return false end
    if result == 0 or result == true then return true end
    return err ~= nil and tostring(err):find("EPERM", 1, true) ~= nil
end

function M.antigravity_dir(opts)
    return (opts and opts.antigravity_dir) or vim.fn.expand("~/.gemini/antigravity-cli")
end

function M.antigravity_config_dir(opts)
    return (opts and opts.antigravity_config_dir) or vim.fn.expand("~/.gemini/config")
end

function M.claude_projects_dir(opts)
    return (opts and opts.claude_projects) or vim.fn.expand("~/.claude/projects")
end

return M
