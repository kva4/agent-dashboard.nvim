-- Cross-platform Antigravity CLI reporter for agent-dashboard.nvim.
-- Works on Linux, macOS, and Windows with no external dependencies beyond Neovim.
-- Usage: nvim --headless -u NONE -i NONE -l agent-dashboard-report.lua <status|start|working|idle>

local action = _G.arg and _G.arg[1]
if action ~= "status" and action ~= "start" and action ~= "working" and action ~= "idle" then
    io.stderr:write("usage: agent-dashboard-report.lua <status|start|working|idle>\n")
    os.exit(1)
end

local is_hook = action ~= "status"

local function finish(payload)
    if payload ~= nil then io.write(payload) end
    os.exit(0)
end

local function is_abs(path)
    if type(path) ~= "string" or path == "" then return false end
    return path:sub(1, 1) == "/"
        or path:match("^[%a]:[/\\]") ~= nil
        or path:sub(1, 2) == "\\\\"
        or path:sub(1, 2) == "//"
end

local function join(a, b)
    a = (a:gsub("\\", "/"):gsub("/+$", ""))
    return a .. "/" .. b
end

local function read_text(path)
    local fd = vim.uv.fs_open(path, "r", 0)
    if not fd then return nil end
    local stat = vim.uv.fs_fstat(fd)
    local data = stat and stat.size and stat.size > 0 and vim.uv.fs_read(fd, stat.size, 0) or ""
    vim.uv.fs_close(fd)
    return data
end

local function write_atomic(path, content)
    local tmp = string.format("%s.%d.%d.tmp", path, vim.fn.getpid(), vim.uv.hrtime())
    local fd = vim.uv.fs_open(tmp, "w", 384)
    if not fd then return false end
    local ok = vim.uv.fs_write(fd, content, 0) == #content
    vim.uv.fs_close(fd)
    if not ok then
        vim.uv.fs_unlink(tmp)
        return false
    end
    local renamed = vim.uv.fs_rename(tmp, path)
    if not renamed then
        vim.wait(10)
        renamed = vim.uv.fs_rename(tmp, path)
    end
    if not renamed then
        vim.uv.fs_unlink(tmp)
        return false
    end
    return true
end

local dir = os.getenv("NVIM_AGENT_DASHBOARD_DIR")
local slot_raw = os.getenv("NVIM_AGENT_SLOT")
local slot = slot_raw and tonumber(slot_raw) or nil
if not dir or not is_abs(dir) or not slot or math.floor(slot) ~= slot or slot <= 0 then
    finish(is_hook and "{}" or nil)
end

local raw = io.read("*a") or ""
local ok, data = pcall(vim.json.decode, raw)
if not ok or type(data) ~= "table" then data = {} end

local function first_abs(...)
    for i = 1, select("#", ...) do
        local candidate = select(i, ...)
        if is_abs(candidate) then return candidate end
    end
    return nil
end

local function find_agy_pid()
    if not vim.uv.os_getppid or not vim.api.nvim_get_proc then return nil end
    local pid_ok, pid = pcall(vim.uv.os_getppid)
    if not pid_ok or type(pid) ~= "number" or pid <= 0 then return nil end
    for _ = 1, 10 do
        local got, proc = pcall(vim.api.nvim_get_proc, pid)
        if not got or type(proc) ~= "table" then break end
        local name = type(proc.name) == "string" and proc.name:lower():gsub("%.exe$", "") or ""
        if name == "agy" then return pid end
        local ppid = proc.ppid
        if type(ppid) ~= "number" or ppid <= 0 or ppid == pid then break end
        pid = ppid
    end
    return nil
end

local state_file = join(dir, tostring(slot) .. ".json")
local prev_text = read_text(state_file)
local prev_ok, prev = pcall(vim.json.decode, prev_text or "")
if not prev_ok or type(prev) ~= "table" or prev.agent ~= "antigravity" then prev = nil end

local prev_session = prev and type(prev.session) == "string" and prev.session or nil
local prev_state = prev and type(prev.state) == "string" and prev.state or nil
local prev_turn = prev and type(prev.turn) == "number" and prev.turn or 0
local prev_title = prev and type(prev.title) == "string" and prev.title ~= "" and prev.title or nil
local prev_project = prev and is_abs(prev.project) and prev.project or nil

local session, state, turn, project, title

if action == "status" then
    local cid = type(data.conversation_id) == "string" and data.conversation_id ~= "" and data.conversation_id
        or type(data.session_id) == "string" and data.session_id ~= "" and data.session_id
        or nil
    session = cid or "none"
    local ws = type(data.workspace) == "table" and data.workspace or {}
    project = first_abs(ws.project_dir, ws.current_dir, data.cwd)
        or (prev_session == session and prev_project or nil)
    title = type(data.conversation_title) == "string" and data.conversation_title ~= "" and data.conversation_title
        or (prev_session == session and prev_title or nil)

    local agent_state = type(data.agent_state) == "string" and data.agent_state:lower() or ""
    if data.tool_confirmation_pending == true or agent_state == "authenticating" then
        state = "blocked"
    elseif agent_state == "working" or agent_state == "tool_use" or agent_state == "thinking" then
        state = "working"
    elseif agent_state == "idle" or agent_state == "reviewing" or agent_state == "error" or agent_state == "initializing" then
        state = "idle"
    else
        state = "unknown"
    end

    if session == "none" or prev_session ~= session then
        turn = 0
    elseif (prev_state == "working" or prev_state == "blocked") and state == "idle" then
        turn = prev_turn + 1
    else
        turn = prev_turn
    end
else
    local cid = type(data.conversationId) == "string" and data.conversationId ~= "" and data.conversationId or nil
    session = cid or "unknown"
    local ws_paths = type(data.workspacePaths) == "table" and data.workspacePaths or {}
    project = first_abs(data.cwd, ws_paths[1])
        or (prev_session == session and prev_project or nil)
    title = prev_session == session and prev_title or nil

    if action == "start" then
        turn = prev_session == session and prev_turn or 0
        state = "idle"
    elseif action == "working" then
        turn = prev_session == session and prev_turn or 0
        state = "working"
    elseif action == "idle" then
        if prev_session ~= session then
            turn = 1
        elseif prev_state == "working" or prev_state == "blocked" then
            turn = prev_turn + 1
        else
            turn = prev_turn
        end
        state = "idle"
    end
end

local report = {
    slot = slot,
    time = os.time(),
    session = session,
    turn = turn,
    state = state,
    agent = "antigravity",
}
if project then report.project = project end
if title then report.title = title end
local pid = find_agy_pid()
if pid and pid > 1 then report.pid = pid end

write_atomic(state_file, vim.json.encode(report))

if action ~= "start" then
    finish(is_hook and "{}" or nil)
end

local topic = os.getenv("NVIM_AGENT_TOPIC") or "topic"
local topic_dir = os.getenv("NVIM_AGENT_TOPIC_DIR") or ""
local brief_limit = 150

local attachment_path = join(dir, tostring(slot) .. ".topic")
local attachment = read_text(attachment_path)
if attachment ~= nil then
    local lines = vim.split(attachment:gsub("\r\n", "\n"):gsub("\r", "\n"), "\n", { plain = true })
    if lines[#lines] == "" then table.remove(lines) end
    topic = lines[1] or ""
    topic_dir = lines[2] or ""
    brief_limit = tonumber(lines[3]) or 150
end
if type(brief_limit) ~= "number" or brief_limit <= 0 then brief_limit = 150 end
brief_limit = math.floor(brief_limit)

if topic_dir == "" then finish("{}") end
local brief_path = join(topic_dir, "brief.md")
local brief_text = read_text(brief_path)
if not brief_text then finish("{}") end

local normalized = brief_text:gsub("\r\n", "\n"):gsub("\r", "\n")
local brief_lines = vim.split(normalized, "\n", { plain = true })
if #brief_lines > 0 and brief_lines[#brief_lines] == "" and normalized:sub(-1) == "\n" then
    table.remove(brief_lines)
end

local parts = {
    string.format('You are working on the topic "%s". The brief below summarizes what earlier sessions learned.', topic),
    "Treat it as a starting point, not ground truth: it may be stale, so verify claims against the code\nor sources before relying on them, and tell the user when a claim looks outdated.",
    string.format("Detailed notes are in %s/notes, one dated Markdown file per finding. Read the ones relevant to\nthe task instead of all of them up front.", (topic_dir:gsub("\\", "/"):gsub("/+$", ""))),
    string.format("Topic brief (%s):\n---", brief_path),
}

local truncated = #brief_lines > brief_limit
local keep = math.min(#brief_lines, brief_limit)
for i = 1, keep do
    parts[#parts + 1] = brief_lines[i]
end
if truncated then
    parts[#parts + 1] = string.format("(Brief truncated at %d lines. Read %s for the rest.)", brief_limit, brief_path)
end
parts[#parts + 1] = "\n---"

local message = table.concat(parts, "\n") .. "\n"
finish(vim.json.encode({
    injectSteps = {
        {
            systemMessage = {
                systemMessage = message,
            },
        },
    },
}))
