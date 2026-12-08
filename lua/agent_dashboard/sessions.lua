local M = {}
local platform = require("agent_dashboard.platform")
local title_cache = {}
local project_cache = {}
local uuid_pattern = "^[%x]+%-%x+%-%x+%-%x+%-%x+$"

local function read_range(path, offset, length)
    local fd = vim.uv.fs_open(path, "r", 0)
    if not fd then return nil end
    local data = vim.uv.fs_read(fd, length, offset)
    vim.uv.fs_close(fd)
    return data
end

local function read_all(path)
    local info = vim.uv.fs_stat(path)
    if not info or info.type ~= "file" then return nil end
    return read_range(path, 0, info.size or 0)
end

local function title_for(path, info)
    local key = table.concat({ info.size or 0, info.mtime.sec or 0, info.mtime.nsec or 0 }, ":")
    local cached = title_cache[path]
    if cached and cached.key == key then return cached.title end

    local size = info.size or 0
    local first = read_range(path, 0, math.min(size, 32768)) or ""
    local last = size > 32768 and (read_range(path, math.max(0, size - 32768), 32768) or "") or ""
    local custom_title, ai_title, prompt
    local function inspect(data)
        for line in data:gmatch("([^\n]+)") do
            local ok, record = pcall(vim.json.decode, line)
            if ok and type(record) == "table" then
                if record.type == "custom-title" then
                    custom_title = record.customTitle or record.title or record.name
                elseif record.type == "ai-title" then
                    ai_title = record.aiTitle or record.title
                elseif not prompt and record.type == "user" and type(record.message) == "table" then
                    local content = record.message.content
                    if type(content) == "table" then
                        for _, part in ipairs(content) do
                            if type(part) == "table" and part.type == "text" then
                                content = part.text
                                break
                            end
                        end
                    end
                    if type(content) == "string" then
                        content = content:gsub("^%s+", "")
                        if content:match("%S") and content:sub(1, 1) ~= "<" then prompt = content end
                    end
                end
            end
        end
    end
    inspect(first)
    if last ~= "" and last ~= first then inspect(last) end
    local title = type(custom_title) == "string" and custom_title ~= "" and custom_title
        or type(ai_title) == "string" and ai_title ~= "" and ai_title
        or prompt
    title_cache[path] = { key = key, title = title }
    return title
end

local function read_index(path)
    if vim.fn.filereadable(path) ~= 1 then return nil end
    local ok, index = pcall(function()
        return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
    end)
    return ok and type(index) == "table" and index or nil
end

local function directory_matches_cwd(dir, cwd)
    local files = vim.uv.fs_scandir(dir)
    if not files then return false end
    local checked = 0
    while true do
        local file, kind = vim.uv.fs_scandir_next(files)
        if not file then break end
        if kind == "file" and file:match("%.jsonl$") then
            checked = checked + 1
            local data = read_range(dir .. "/" .. file, 0, 32768) or ""
            for line in data:gmatch("([^\n]+)") do
                local ok, record = pcall(vim.json.decode, line)
                if ok and type(record) == "table" and platform.same_path(record.cwd, cwd) then return true end
            end
            if checked >= 8 then break end
        end
    end
    return false
end

local function path_stamp(path)
    local stat = path and vim.uv.fs_stat(path)
    if not stat then return "missing" end
    return table.concat({ stat.mtime.sec or 0, stat.mtime.nsec or 0 }, ":")
end

local function project_stamp(root, cwd, cached_dir)
    local expected = root .. "/" .. cwd:gsub("[^%w%-]", "-")
    return table.concat({ path_stamp(root), path_stamp(expected), path_stamp(cached_dir) }, "|")
end

local function find_project_dir(root, cwd)
    local root_cache = project_cache[root]
    local cached = root_cache and root_cache[cwd]
    local stamp = project_stamp(root, cwd, cached and cached.dir or nil)
    if cached and cached.stamp == stamp then
        local dir = cached.dir or nil
        return dir, dir and read_index(dir .. "/sessions-index.json") or nil
    end

    local expected = root .. "/" .. cwd:gsub("[^%w%-]", "-")
    local stat = vim.uv.fs_stat(expected)
    local dir, index
    if stat and stat.type == "directory" then
        index = read_index(expected .. "/sessions-index.json")
        if index and (not index.originalPath or platform.same_path(index.originalPath, cwd)) then
            dir = expected
        elseif not index and directory_matches_cwd(expected, cwd) then
            dir = expected
        end
    end

    if not dir then
        local scan = vim.uv.fs_scandir(root)
        if scan then
            while true do
                local name, kind = vim.uv.fs_scandir_next(scan)
                if not name then break end
                if kind == "directory" then
                    local candidate = root .. "/" .. name
                    local candidate_index = read_index(candidate .. "/sessions-index.json")
                    if (candidate_index and platform.same_path(candidate_index.originalPath, cwd))
                        or directory_matches_cwd(candidate, cwd) then
                        dir, index = candidate, candidate_index
                        break
                    end
                end
            end
        end
    end

    root_cache = root_cache or {}
    project_cache[root] = root_cache
    root_cache[cwd] = { stamp = project_stamp(root, cwd, dir), dir = dir or false }
    return dir, index
end

local function claude_sessions(cwd, limit, projects_dir)
    local root = projects_dir or vim.fn.expand("~/.claude/projects")
    local dir, index = find_project_dir(root, cwd)
    if not dir then return {} end

    local titles = {}
    for _, entry in ipairs(index and type(index.entries) == "table" and index.entries or {}) do
        if type(entry) == "table" and (not entry.projectPath or platform.same_path(entry.projectPath, cwd))
            and type(entry.sessionId) == "string" then
            local title = entry.customTitle or entry.aiTitle or entry.title
            if not title and type(entry.firstPrompt) == "string" then
                local prompt = entry.firstPrompt:gsub("^%s+", "")
                if prompt:sub(1, 1) ~= "<" then title = prompt end
            end
            titles[entry.sessionId] = title
        end
    end
    local sessions = {}
    local files = vim.uv.fs_scandir(dir)
    if not files then return sessions end
    while true do
        local file, kind = vim.uv.fs_scandir_next(files)
        if not file then break end
        local id = file:match("^([%x%-]+)%.jsonl$")
        if id and kind == "file" and id:match(uuid_pattern) then
            local path = dir .. "/" .. file
            local info = vim.uv.fs_stat(path)
            if info then
                sessions[#sessions + 1] = {
                    harness = "claude", id = id, title = titles[id],
                    updated = info.mtime.sec * 1000, path = path, info = info,
                }
            end
        end
    end
    table.sort(sessions, function(a, b) return a.updated > b.updated end)
    while #sessions > limit do table.remove(sessions) end
    for _, session in ipairs(sessions) do
        session.title = title_for(session.path, session.info) or session.title
        session.path, session.info = nil, nil
    end
    return sessions
end

-- Pure-math UTC timestamp parser (RFC 3339 / SQLite datetime) -> epoch ms.
-- Avoids OS/timezone/DST differences across Linux, macOS, and Windows.
local function utc_timestamp_ms(str)
    if type(str) ~= "string" or str == "" then return 0 end
    local y, mo, d, h, mi, s, rest = str:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)(.*)$")
    y, mo, d, h, mi, s = tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(s)
    if not y or y < 1970 then return 0 end
    local yy = mo <= 2 and (y - 1) or y
    local era = math.floor(yy / 400)
    local yoe = yy - era * 400
    local doy = math.floor((153 * (mo + (mo > 2 and -3 or 9)) + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    local days = era * 146097 + doe - 719468
    local secs = days * 86400 + h * 3600 + mi * 60 + s
    local frac = rest:match("^%.(%d+)")
    local ms = frac and math.floor(tonumber(frac:sub(1, 3) .. string.rep("0", math.max(0, 3 - #frac))) or 0) or 0
    local sign, tzh, tzm = rest:match("([+-])(%d%d):?(%d%d)$")
    if sign then
        local offset = (tonumber(tzh) * 60 + tonumber(tzm)) * 60
        secs = sign == "+" and (secs - offset) or (secs + offset)
    end
    return secs * 1000 + ms
end

local function from_hex(hex)
    if type(hex) ~= "string" or hex == "" or (#hex % 2) ~= 0 then return "" end
    local out = {}
    for index = 1, #hex, 2 do
        local byte = tonumber(hex:sub(index, index + 1), 16)
        if not byte then return "" end
        out[#out + 1] = string.char(byte)
    end
    return table.concat(out)
end

local function unescape_pbtxt(text)
    local out = {}
    local i, n = 1, #text
    while i <= n do
        local ch = text:sub(i, i)
        if ch == "\\" and i < n then
            local nxt = text:sub(i + 1, i + 1)
            if nxt == "n" then out[#out + 1] = "\n"; i = i + 2
            elseif nxt == "r" then out[#out + 1] = "\r"; i = i + 2
            elseif nxt == "t" then out[#out + 1] = "\t"; i = i + 2
            elseif nxt == '"' or nxt == "'" or nxt == "\\" then out[#out + 1] = nxt; i = i + 2
            elseif nxt:match("[0-7]") then
                local oct = text:sub(i + 1, i + 3):match("^([0-7][0-7]?[0-7]?)")
                out[#out + 1] = string.char(tonumber(oct, 8) % 256)
                i = i + 1 + #oct
            else
                out[#out + 1] = nxt; i = i + 2
            end
        else
            out[#out + 1] = ch; i = i + 1
        end
    end
    return table.concat(out)
end

local function read_antigravity_annotation(root, id)
    local text = read_all(platform.join(root, "annotations", id .. ".pbtxt"))
    if not text then return nil end
    local result = {}
    local raw
    local start = text:find('title:%s*"')
    if start then
        local q = text:find('"', start)
        if q then
            local i, n, escaped = q + 1, #text, false
            while i <= n do
                local ch = text:sub(i, i)
                if escaped then escaped = false
                elseif ch == "\\" then escaped = true
                elseif ch == '"' then raw = text:sub(q + 1, i - 1); break end
                i = i + 1
            end
        end
    end
    if raw and raw ~= "" then result.title = unescape_pbtxt(raw) end
    if text:match("archived:%s*true") then result.archived = true end
    return result
end

local function antigravity_conversation_stat(root, id)
    for _, ext in ipairs({ ".db", ".pb" }) do
        local info = vim.uv.fs_stat(platform.join(root, "conversations", id .. ext))
        if info and info.type == "file" then return info end
    end
    return nil
end

local function antigravity_transcript_prompt(root, id)
    local path = platform.join(root, "brain", id, ".system_generated", "logs", "transcript.jsonl")
    local info = vim.uv.fs_stat(path)
    if not info or info.type ~= "file" then return nil end
    local key = table.concat({ "agy", info.size or 0, info.mtime.sec or 0, info.mtime.nsec or 0 }, ":")
    local cached = title_cache[path]
    if cached and cached.key == key then return cached.title end

    local data = read_range(path, 0, math.min(info.size or 0, 32768)) or ""
    local prompt
    for line in data:gmatch("([^\n]+)") do
        local ok, record = pcall(vim.json.decode, line)
        if ok and type(record) == "table" and record.type == "USER_INPUT" and type(record.content) == "string" then
            local text = record.content:match("<USER_REQUEST>%s*(.-)%s*</USER_REQUEST>") or record.content
            text = vim.trim(text)
            if text ~= "" and text:sub(1, 1) ~= "/" then
                prompt = text
                break
            end
        end
    end
    title_cache[path] = { key = key, title = prompt }
    return prompt
end

local function workspaces_match_cwd(uris, cwd)
    if type(uris) ~= "table" then return false end
    for _, uri in ipairs(uris) do
        local path = platform.file_uri_to_path(uri)
        if path and platform.same_path(path, cwd) then return true end
    end
    return false
end

-- Minimal wire-format protobuf reader for jetbox_summaries_proto.pb.
-- Uses IEEE-754 double arithmetic so 64-bit timestamps never overflow 32-bit bitops.
local function pb_read_varint(buf, pos)
    local val, mult, len = 0, 1, #buf
    while pos <= len do
        local b = buf:byte(pos)
        pos = pos + 1
        val = val + (b % 128) * mult
        if b < 128 then return val, pos end
        mult = mult * 128
        if mult > 1e18 then return nil, pos end
    end
    return nil, pos
end

local function pb_iter(buf, on_field)
    local pos, len = 1, #buf
    while pos <= len do
        local tag
        tag, pos = pb_read_varint(buf, pos)
        if not tag then return false end
        local field = math.floor(tag / 8)
        local wire = tag % 8
        if wire == 0 then
            local val
            val, pos = pb_read_varint(buf, pos)
            if not val then return false end
            on_field(field, 0, val)
        elseif wire == 1 then
            if pos + 7 > len then return false end
            pos = pos + 8
        elseif wire == 2 then
            local size
            size, pos = pb_read_varint(buf, pos)
            if not size or pos + size - 1 > len then return false end
            local chunk = buf:sub(pos, pos + size - 1)
            pos = pos + size
            on_field(field, 2, chunk)
        elseif wire == 5 then
            if pos + 3 > len then return false end
            pos = pos + 4
        else
            return false
        end
    end
    return true
end

local function pb_timestamp_ms(buf)
    local secs = 0
    pb_iter(buf, function(field, wire, val)
        if field == 1 and wire == 0 then secs = val end
    end)
    return secs > 0 and (secs * 1000) or 0
end

local function parse_jetbox_summaries(path)
    local data = read_all(path)
    if not data or data == "" then return {} end
    local entries = {}
    pb_iter(data, function(field, wire, entry_buf)
        if field ~= 1 or wire ~= 2 then return end
        local id, summary_buf
        pb_iter(entry_buf, function(ef, ew, ev)
            if ef == 1 and ew == 2 then id = ev
            elseif ef == 2 and ew == 2 then summary_buf = ev end
        end)
        if type(id) ~= "string" or not id:match(uuid_pattern) or not summary_buf then return end
        local title, updated, workspaces = nil, 0, {}
        pb_iter(summary_buf, function(sf, sw, sv)
            if sf == 1 and sw == 2 and sv ~= "" then
                title = sv
            elseif (sf == 3 or sf == 7 or sf == 10) and sw == 2 then
                local ts = pb_timestamp_ms(sv)
                if ts > updated then updated = ts end
            elseif sf == 9 and sw == 2 then
                pb_iter(sv, function(wf, ww, wv)
                    if (wf == 1 or wf == 2) and ww == 2 and wv ~= "" then
                        workspaces[#workspaces + 1] = wv
                    end
                end)
            elseif sf == 17 and sw == 2 then
                pb_iter(sv, function(mf, mw, mv)
                    if mf == 7 and mw == 2 and mv ~= "" then
                        workspaces[#workspaces + 1] = mv
                    end
                end)
            end
        end)
        entries[id] = { id = id, title = title, updated = updated, workspaces = workspaces }
    end)
    return entries
end

local function finalize_antigravity_sessions(root, candidates, limit)
    local conv_dir_exists = vim.uv.fs_stat(platform.join(root, "conversations")) ~= nil
    local sessions = {}
    for _, item in ipairs(candidates) do
        local stat = antigravity_conversation_stat(root, item.id)
        if not conv_dir_exists or stat then
            local annotation = read_antigravity_annotation(root, item.id)
            if not (annotation and annotation.archived) then
                local updated = item.updated or 0
                if updated <= 0 and stat and stat.mtime then updated = (stat.mtime.sec or 0) * 1000 end
                local title = annotation and annotation.title
                    or (type(item.title) == "string" and item.title ~= "" and item.title)
                    or (type(item.preview) == "string" and item.preview ~= "" and item.preview)
                    or nil
                sessions[#sessions + 1] = {
                    harness = "antigravity", id = item.id, title = title, updated = updated,
                }
            end
        end
    end
    table.sort(sessions, function(a, b) return a.updated > b.updated end)
    while #sessions > limit do table.remove(sessions) end
    for _, session in ipairs(sessions) do
        if not session.title or session.title == "" then
            session.title = antigravity_transcript_prompt(root, session.id)
        end
    end
    return sessions
end

-- Pure-Lua fallback: works on Windows, macOS, and Linux with zero external tools.
local function antigravity_sessions_lua(root, cwd, limit)
    local by_id = {}
    local function ensure(id)
        if type(id) ~= "string" or not id:match(uuid_pattern) then return nil end
        by_id[id] = by_id[id] or { id = id, updated = 0, workspaces = {} }
        return by_id[id]
    end

    for id, summary in pairs(parse_jetbox_summaries(platform.join(root, "jetbox_summaries_proto.pb"))) do
        local entry = ensure(id)
        if entry then
            entry.title = summary.title
            entry.updated = summary.updated or 0
            for _, ws in ipairs(summary.workspaces or {}) do entry.workspaces[#entry.workspaces + 1] = ws end
        end
    end

    local history = read_all(platform.join(root, "history.jsonl"))
    if history then
        for line in history:gmatch("([^\n]+)") do
            local ok, record = pcall(vim.json.decode, line)
            if ok and type(record) == "table" and type(record.conversationId) == "string" then
                local entry = ensure(record.conversationId)
                if entry then
                    if type(record.workspace) == "string" and record.workspace ~= "" then
                        entry.workspaces[#entry.workspaces + 1] = record.workspace
                    end
                    if type(record.timestamp) == "number" and record.timestamp > entry.updated then
                        entry.updated = record.timestamp
                    end
                    if not entry.preview and record.type ~= "slash_command" and type(record.display) == "string" then
                        local text = vim.trim(record.display)
                        if text ~= "" and text:sub(1, 1) ~= "/" then entry.preview = text end
                    end
                end
            end
        end
    end

    local cache_text = read_all(platform.join(root, "cache", "last_conversations.json"))
    if cache_text then
        local ok, map = pcall(vim.json.decode, cache_text)
        if ok and type(map) == "table" then
            for ws, id in pairs(map) do
                if type(ws) == "string" and type(id) == "string" then
                    local entry = ensure(id)
                    if entry then entry.workspaces[#entry.workspaces + 1] = ws end
                end
            end
        end
    end

    local matched = {}
    for _, entry in pairs(by_id) do
        if workspaces_match_cwd(entry.workspaces, cwd) then
            matched[#matched + 1] = entry
        end
    end
    return finalize_antigravity_sessions(root, matched, limit)
end

local function find_python()
    for _, name in ipairs({ "python3", "python" }) do
        if vim.fn.executable(name) == 1 then
            local resolved = vim.fn.exepath(name) or ""
            -- Skip the Microsoft Store app-execution alias stub on Windows.
            if not (platform.is_windows() and resolved:lower():find("windowsapps", 1, true)) then
                return name
            end
        end
    end
    return nil
end

local antigravity_sql = "SELECT conversation_id, hex(title), hex(preview), last_modified_time, "
    .. "last_user_input_time, hex(workspace_uris) FROM conversation_summaries "
    .. "WHERE parent_conversation_id = '' AND nesting_depth = 0 ORDER BY last_modified_time DESC;"

local antigravity_python = [[
import json, pathlib, sqlite3, sys
uri = pathlib.Path(sys.argv[1]).resolve().as_uri() + "?mode=ro"
con = sqlite3.connect(uri, uri=True, timeout=2.0)
try:
    cur = con.execute(
        "SELECT conversation_id, title, preview, last_modified_time, last_user_input_time, workspace_uris "
        "FROM conversation_summaries WHERE parent_conversation_id = '' AND nesting_depth = 0 "
        "ORDER BY last_modified_time DESC"
    )
    rows = [
        {
            "id": r[0], "title": r[1], "preview": r[2],
            "modified": r[3], "last_input": r[4], "workspaces": r[5],
        }
        for r in cur.fetchall()
    ]
    print(json.dumps(rows))
finally:
    con.close()
]]

local function parse_sqlite_rows(stdout, cwd)
    local matched = {}
    for line in (stdout or ""):gmatch("([^\r\n]+)") do
        local fields = vim.split(line, "|", { plain = true })
        local id = fields[1]
        if type(id) == "string" and id:match(uuid_pattern) then
            local ok, uris = pcall(vim.json.decode, from_hex(fields[6] or ""))
            if ok and workspaces_match_cwd(uris, cwd) then
                local updated = math.max(utc_timestamp_ms(fields[4]), utc_timestamp_ms(fields[5]))
                matched[#matched + 1] = {
                    id = id,
                    title = from_hex(fields[2] or ""),
                    preview = from_hex(fields[3] or ""),
                    updated = updated,
                }
            end
        end
    end
    return matched
end

local function parse_python_rows(stdout, cwd)
    local ok, rows = pcall(vim.json.decode, stdout or "")
    if not ok or type(rows) ~= "table" then return nil end
    local matched = {}
    for _, row in ipairs(rows) do
        if type(row) == "table" and type(row.id) == "string" and row.id:match(uuid_pattern) then
            local wok, uris = pcall(vim.json.decode, row.workspaces or "")
            if wok and workspaces_match_cwd(uris, cwd) then
                local updated = math.max(utc_timestamp_ms(row.modified), utc_timestamp_ms(row.last_input))
                matched[#matched + 1] = {
                    id = row.id,
                    title = type(row.title) == "string" and row.title or "",
                    preview = type(row.preview) == "string" and row.preview or "",
                    updated = updated,
                }
            end
        end
    end
    return matched
end

local function antigravity_query_async(root, cwd, limit, opts, callback)
    local db = platform.join(root, "conversation_summaries.db")
    local backend = opts.antigravity_backend or "auto"
    local timeout = opts.antigravity_timeout or 5000
    local db_exists = vim.uv.fs_stat(db) ~= nil

    if not db_exists or backend == "lua" then
        callback(antigravity_sessions_lua(root, cwd, limit), true)
        return
    end

    local use_sqlite = (backend == "auto" or backend == "sqlite3") and vim.fn.executable("sqlite3") == 1
    local python = (backend == "auto" or backend == "python") and find_python() or nil
    if not use_sqlite and not python then
        callback(antigravity_sessions_lua(root, cwd, limit), true)
        return
    end

    local function run_python()
        if not python then
            callback(antigravity_sessions_lua(root, cwd, limit), false)
            return
        end
        local ok = pcall(vim.system, { python, "-c", antigravity_python, db }, { text = true, timeout = timeout }, function(result)
            vim.schedule(function()
                local matched = result.code == 0 and parse_python_rows(result.stdout, cwd) or nil
                if matched then
                    callback(finalize_antigravity_sessions(root, matched, limit), false)
                else
                    callback(antigravity_sessions_lua(root, cwd, limit), false)
                end
            end)
        end)
        if not ok then callback(antigravity_sessions_lua(root, cwd, limit), false) end
    end

    if use_sqlite then
        local args = { "sqlite3", "-readonly", "-batch", "-noheader", "-separator", "|", "-cmd", ".timeout 2000", db, antigravity_sql }
        local ok = pcall(vim.system, args, { text = true, timeout = timeout }, function(result)
            vim.schedule(function()
                if result.code == 0 then
                    callback(finalize_antigravity_sessions(root, parse_sqlite_rows(result.stdout, cwd), limit), false)
                elseif backend == "auto" and python then
                    run_python()
                else
                    callback(antigravity_sessions_lua(root, cwd, limit), false)
                end
            end)
        end)
        if not ok then
            if backend == "auto" and python then run_python()
            else callback(antigravity_sessions_lua(root, cwd, limit), true) end
        end
        return
    end

    run_python()
end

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
    opts = opts or {}
    if session.harness == "claude" then
        local id = session.id
        if type(id) ~= "string" or not id:match(uuid_pattern) then
            callback(false, "Invalid Claude session id"); return
        end
        local dir = find_project_dir(opts.claude_projects or vim.fn.expand("~/.claude/projects"), cwd)
        if not dir then callback(false, "Claude project directory not found"); return end
        local path = dir .. "/" .. id .. ".jsonl"
        if vim.fn.delete(path) ~= 0 then callback(false, "Could not delete " .. path); return end
        -- Subagent transcripts and tool results live in a folder named after the session.
        vim.fn.delete(dir .. "/" .. id, "rf")
        title_cache[path] = nil
        callback(true)
    elseif session.harness == "opencode" then
        if type(session.id) ~= "string" or not session.id:match("^ses_[%w]+$") then
            callback(false, "Invalid OpenCode session id"); return
        end
        local stderr = {}
        local job = vim.fn.jobstart({ "opencode", "session", "delete", session.id }, {
            cwd = cwd,
            stderr_buffered = true,
            on_stderr = function(_, data) stderr = data end,
            on_exit = function(_, code)
                callback(code == 0, code ~= 0 and vim.trim(table.concat(stderr, "\n")) or nil)
            end,
        })
        if job <= 0 then callback(false, "Could not start opencode") end
    elseif session.harness == "antigravity" then
        local id = session.id
        if type(id) ~= "string" or not id:match(uuid_pattern) then
            callback(false, "Invalid Antigravity session id"); return
        end
        if vim.fn.executable("agy") == 0 then
            callback(false, "agy is not available on PATH"); return
        end
        local root = platform.antigravity_dir(opts)
        local ok, err = pcall(vim.system, { "agy", "conversations", "clean", "--yes", id }, {
            cwd = cwd, text = true, timeout = 30000,
        }, function(result)
            vim.schedule(function()
                local output = vim.trim((result.stderr or "") .. "\n" .. (result.stdout or ""))
                if result.code ~= 0 then
                    callback(false, output ~= "" and output or ("agy exited with code " .. tostring(result.code)))
                    return
                end
                -- `agy conversations clean` exits 0 even when skipping an active session.
                if output:find("Skipped ", 1, true) or output:find("No conversations matched", 1, true)
                    or antigravity_conversation_stat(root, id) ~= nil then
                    callback(false, output ~= "" and output or "Antigravity conversation could not be deleted")
                    return
                end
                callback(true)
            end)
        end)
        if not ok then callback(false, "Could not start agy: " .. tostring(err)) end
    else
        callback(false, "Unknown harness")
    end
end

-- `opencode` can hang (e.g. a wrapper waiting on an interactive login), so local
-- sessions go to `on_partial` at once and slow queries are dropped on timeout.
function M.refresh(cwd, callback, opts, on_partial)
    opts = opts or {}
    local limit = opts.recent_limit or 10
    local claude = claude_sessions(cwd, limit, opts.claude_projects)
    local agy_root = platform.antigravity_dir(opts)
    local has_agy = vim.uv.fs_stat(agy_root) ~= nil
    local has_opencode = vim.fn.executable("opencode") == 1

    local opencode_done = not has_opencode
    local agy_done = not has_agy
    local opencode_list, agy_list = {}, {}
    local delivered = false

    local function maybe_finish()
        if delivered or not opencode_done or not agy_done then return end
        delivered = true
        callback(merge_lists({ opencode_list, claude, agy_list }, limit))
    end

    if has_agy then
        antigravity_query_async(agy_root, cwd, limit, opts, function(sessions, sync)
            agy_list = sessions or {}
            agy_done = true
            if not sync and not opencode_done and on_partial and #agy_list > 0 then
                on_partial(merge_lists({ claude, agy_list }, limit))
            end
            maybe_finish()
        end)
    end

    if not has_opencode then
        maybe_finish()
        return
    end

    if on_partial then
        local immediate = agy_done and merge_lists({ claude, agy_list }, limit) or vim.list_slice(claude, 1, limit)
        on_partial(immediate)
    end

    local finished, job, timer = false, nil, vim.uv.new_timer()
    local function finish_opencode(opencode)
        if finished then return end
        finished = true
        timer:stop()
        timer:close()
        opencode_list = opencode or {}
        opencode_done = true
        maybe_finish()
    end
    timer:start(opts.opencode_timeout or 5000, 0, vim.schedule_wrap(function()
        if finished then return end
        local running = job
        finish_opencode({})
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
                            and type(entry.id) == "string" and entry.id:match("^ses_[%w]+$")
                            and type(updated) == "number" then
                            sessions[#sessions + 1] = {
                                harness = "opencode", id = entry.id, title = entry.title, updated = updated,
                            }
                        end
                    end
                end
                finish_opencode(sessions)
            end,
        })
        if job <= 0 then
            if legacy then finish_opencode({}) else list(true) end
        end
    end
    list(false)
end

-- Exposed for unit tests.
M._utc_timestamp_ms = utc_timestamp_ms
M._parse_jetbox_summaries = parse_jetbox_summaries

return M
