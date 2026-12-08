-- OpenCode session discovery (V2 API with V1 CLI fallback) and deletion.
local M = {}
local harnesses = require("agent_dashboard.harnesses")
local platform = require("agent_dashboard.platform")

function M.available()
    return vim.fn.executable("opencode") == 1
end

function M.list_async(cwd, limit, opts, callback)
    opts = opts or {}
    if not M.available() then
        callback({})
        return
    end

    local finished, job, timer = false, nil, vim.uv.new_timer()
    local function finish(sessions)
        if finished then return end
        finished = true
        timer:stop()
        timer:close()
        callback(sessions or {})
    end

    timer:start(opts.opencode_timeout or 5000, 0, vim.schedule_wrap(function()
        if finished then return end
        local running = job
        finish({})
        if running and running > 0 then pcall(vim.fn.jobstop, running) end
    end))

    local count = tostring(math.max(10, limit * 2))
    local function list(legacy)
        -- V2's project-scoped CLI can miss sessions after project identity changes.
        -- Query the directory explicitly, using the CLI's service/auth discovery.
        local args = legacy and { "opencode", "session", "list", "--format", "json", "--max-count", count }
            or { "opencode", "api", "session.list", "--param", "directory=" .. cwd,
                "--param", "parentID=null", "--param", "order=desc", "--param", "limit=" .. count }
        local stdout = {}
        job = vim.fn.jobstart(args, {
            cwd = cwd,
            stdout_buffered = true,
            on_stdout = function(_, data) stdout = data end,
            on_exit = function(_, code)
                if finished then return end
                local ok, parsed = false, nil
                if code == 0 then ok, parsed = pcall(vim.json.decode, table.concat(stdout, "\n")) end
                local entries = ok and type(parsed) == "table" and (legacy and parsed or parsed.data) or nil
                if not legacy and type(entries) ~= "table" then list(true); return end
                local sessions = {}
                for _, entry in ipairs(type(entries) == "table" and entries or {}) do
                    if type(entry) == "table" then
                        local directory = legacy and entry.directory
                            or type(entry.location) == "table" and entry.location.directory
                        local updated = legacy and entry.updated
                            or type(entry.time) == "table" and entry.time.updated
                        if platform.same_path(directory, cwd) and not entry.parentID
                            and harnesses.valid_session_id("opencode", entry.id)
                            and type(updated) == "number" then
                            sessions[#sessions + 1] = {
                                harness = "opencode", id = entry.id, title = entry.title, updated = updated,
                            }
                        end
                    end
                end
                finish(sessions)
            end,
        })
        if job <= 0 then
            if legacy then finish({}) else list(true) end
        end
    end
    list(false)
end

function M.delete(session, cwd, callback, _opts)
    local id = session and session.id
    if not harnesses.valid_session_id("opencode", id) then
        callback(false, "Invalid OpenCode session id")
        return
    end
    local stderr = {}
    local job = vim.fn.jobstart({ "opencode", "session", "delete", id }, {
        cwd = cwd,
        stderr_buffered = true,
        on_stderr = function(_, data) stderr = data end,
        on_exit = function(_, code)
            callback(code == 0, code ~= 0 and vim.trim(table.concat(stderr, "\n")) or nil)
        end,
    })
    if job <= 0 then callback(false, "Could not start opencode") end
end

return M
