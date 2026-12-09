-- Antigravity session discovery (sqlite3, python, and pure-Lua backends) and deletion.
local M = {}
local fs = require("agent_dashboard.fs")
local harnesses = require("agent_dashboard.harnesses")
local platform = require("agent_dashboard.platform")

local title_cache = {}
local jetbox_cache = {}
local history_cache = {}

local function stat_key(info)
    if not info or info.type ~= "file" then return nil end
    return table.concat({ info.size or 0, info.mtime.sec or 0, info.mtime.nsec or 0 }, ":")
end

-- Pure-math UTC timestamp parser (RFC 3339 / SQLite datetime) -> epoch ms.
-- Avoids OS/timezone/DST differences across Linux, macOS, and Windows.
function M.utc_timestamp_ms(str)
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
    local text = fs.read_all(platform.join(root, "annotations", id .. ".pbtxt"))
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

function M.conversation_stat(root, id)
    for _, ext in ipairs({ ".db", ".pb" }) do
        local info = vim.uv.fs_stat(platform.join(root, "conversations", id .. ext))
        if info and info.type == "file" then return info end
    end
    return nil
end

function M.conversation_exists(root, id)
    return M.conversation_stat(root, id) ~= nil
end

function M.clean_user_content(content)
    local inner = content:match("<USER_REQUEST>%s*(.-)%s*</USER_REQUEST>")
    if inner then return vim.trim(inner) end
    local cleaned = content:gsub("<ADDITIONAL_METADATA>.-</ADDITIONAL_METADATA>", "")
        :gsub("<USER_SETTINGS_CHANGE>.-</USER_SETTINGS_CHANGE>", "")
    return vim.trim(cleaned)
end

local function transcript_prompt(root, id)
    local path = platform.join(root, "brain", id, ".system_generated", "logs", "transcript.jsonl")
    local info = vim.uv.fs_stat(path)
    local key = stat_key(info)
    if not key then return nil end
    local cached = title_cache[path]
    if cached and cached.key == key then return cached.title end

    local data = fs.read_range(path, 0, math.min(info.size or 0, 32768)) or ""
    local prompt
    for line in data:gmatch("([^\r\n]+)") do
        local ok, record = pcall(vim.json.decode, line)
        if ok and type(record) == "table" and record.type == "USER_INPUT" and type(record.content) == "string" then
            local text = M.clean_user_content(record.content)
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

function M.parse_jetbox_summaries(path)
    if type(path) ~= "string" or path == "" then return {} end
    local info = vim.uv.fs_stat(path)
    local key = stat_key(info)
    if not key then
        jetbox_cache[path] = nil
        return {}
    end
    local cached = jetbox_cache[path]
    if cached and cached.key == key then return cached.entries end

    local data = (info.size or 0) > 0 and fs.read_range(path, 0, info.size) or ""
    if not data or data == "" then
        jetbox_cache[path] = { key = key, entries = {} }
        return {}
    end
    local entries = {}
    pb_iter(data, function(field, wire, entry_buf)
        if field ~= 1 or wire ~= 2 then return end
        local id, summary_buf
        pb_iter(entry_buf, function(ef, ew, ev)
            if ef == 1 and ew == 2 then id = ev
            elseif ef == 2 and ew == 2 then summary_buf = ev end
        end)
        if not harnesses.valid_uuid(id) or not summary_buf then return end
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
    jetbox_cache[path] = { key = key, entries = entries }
    return entries
end

local function parse_history(path)
    if type(path) ~= "string" or path == "" then return {} end
    local info = vim.uv.fs_stat(path)
    local key = stat_key(info)
    if not key then
        history_cache[path] = nil
        return {}
    end
    local cached = history_cache[path]
    if cached and cached.key == key then return cached.entries end

    local data = (info.size or 0) > 0 and fs.read_range(path, 0, info.size) or ""
    local entries, seen_ws = {}, {}
    for line in data:gmatch("([^\r\n]+)") do
        local ok, record = pcall(vim.json.decode, line)
        if ok and type(record) == "table" and harnesses.valid_uuid(record.conversationId) then
            local id = record.conversationId
            local entry = entries[id]
            if not entry then
                entry = { updated = 0, workspaces = {} }
                entries[id] = entry
                seen_ws[id] = {}
            end
            if type(record.workspace) == "string" and record.workspace ~= "" and not seen_ws[id][record.workspace] then
                seen_ws[id][record.workspace] = true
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
    history_cache[path] = { key = key, entries = entries }
    return entries
end

local function finalize_sessions(root, candidates, limit)
    local conv_dir_exists = vim.uv.fs_stat(platform.join(root, "conversations")) ~= nil
    local sessions = {}
    for _, item in ipairs(candidates) do
        local stat = M.conversation_stat(root, item.id)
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
            session.title = transcript_prompt(root, session.id)
        end
    end
    return sessions
end

-- Pure-Lua fallback: works on Windows, macOS, and Linux with zero external tools.
local function list_lua(root, cwd, limit)
    local by_id = {}
    local function ensure(id)
        if not harnesses.valid_uuid(id) then return nil end
        by_id[id] = by_id[id] or { id = id, updated = 0, workspaces = {} }
        return by_id[id]
    end

    for id, summary in pairs(M.parse_jetbox_summaries(platform.join(root, "jetbox_summaries_proto.pb"))) do
        local entry = ensure(id)
        if entry then
            entry.title = summary.title
            entry.updated = summary.updated or 0
            for _, ws in ipairs(summary.workspaces or {}) do entry.workspaces[#entry.workspaces + 1] = ws end
        end
    end

    for id, hist in pairs(parse_history(platform.join(root, "history.jsonl"))) do
        local entry = ensure(id)
        if entry then
            for _, ws in ipairs(hist.workspaces) do entry.workspaces[#entry.workspaces + 1] = ws end
            if hist.updated > entry.updated then entry.updated = hist.updated end
            if not entry.preview and hist.preview then entry.preview = hist.preview end
        end
    end

    local cache_text = fs.read_all(platform.join(root, "cache", "last_conversations.json"))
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
    return finalize_sessions(root, matched, limit)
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
        if harnesses.valid_uuid(id) then
            local ok, uris = pcall(vim.json.decode, from_hex(fields[6] or ""))
            if ok and workspaces_match_cwd(uris, cwd) then
                local updated = math.max(M.utc_timestamp_ms(fields[4]), M.utc_timestamp_ms(fields[5]))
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
        if type(row) == "table" and harnesses.valid_uuid(row.id) then
            local wok, uris = pcall(vim.json.decode, row.workspaces or "")
            if wok and workspaces_match_cwd(uris, cwd) then
                local updated = math.max(M.utc_timestamp_ms(row.modified), M.utc_timestamp_ms(row.last_input))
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

function M.list_async(cwd, limit, opts, callback)
    opts = opts or {}
    local root = platform.antigravity_dir(opts)
    if vim.uv.fs_stat(root) == nil then
        callback({}, true)
        return
    end
    local db = platform.join(root, "conversation_summaries.db")
    local backend = opts.antigravity_backend or "auto"
    local timeout = opts.antigravity_timeout or 5000
    local db_exists = vim.uv.fs_stat(db) ~= nil

    if not db_exists or backend == "lua" then
        callback(list_lua(root, cwd, limit), true)
        return
    end

    local use_sqlite = (backend == "auto" or backend == "sqlite3") and vim.fn.executable("sqlite3") == 1
    local python = (backend == "auto" or backend == "python") and find_python() or nil
    if not use_sqlite and not python then
        callback(list_lua(root, cwd, limit), true)
        return
    end

    local function run_python(sync_fallback)
        if not python then
            callback(list_lua(root, cwd, limit), sync_fallback)
            return
        end
        local ok = pcall(vim.system, { python, "-c", antigravity_python, db }, { text = true, timeout = timeout }, function(result)
            vim.schedule(function()
                local matched = result.code == 0 and parse_python_rows(result.stdout, cwd) or nil
                if matched then
                    callback(finalize_sessions(root, matched, limit), false)
                else
                    callback(list_lua(root, cwd, limit), false)
                end
            end)
        end)
        if not ok then callback(list_lua(root, cwd, limit), sync_fallback) end
    end

    if use_sqlite then
        local args = { "sqlite3", "-readonly", "-batch", "-noheader", "-separator", "|", "-cmd", ".timeout 2000", db, antigravity_sql }
        local ok = pcall(vim.system, args, { text = true, timeout = timeout }, function(result)
            vim.schedule(function()
                if result.code == 0 then
                    callback(finalize_sessions(root, parse_sqlite_rows(result.stdout, cwd), limit), false)
                elseif backend == "auto" and python then
                    run_python(false)
                else
                    callback(list_lua(root, cwd, limit), false)
                end
            end)
        end)
        if not ok then
            if backend == "auto" and python then run_python(true)
            else callback(list_lua(root, cwd, limit), true) end
        end
        return
    end

    run_python(true)
end

-- Deletes an Antigravity conversation via `agy conversations clean --yes <id>`.
-- Optional `opts` fields: `antigravity_dir`, `env`, `clear_env`, `skip_if_missing`, `timeout`.
function M.clean_conversation(project, id, opts, callback)
    opts = opts or {}
    if not harnesses.valid_uuid(id) then
        callback(false, "Invalid Antigravity session id")
        return
    end
    local root = platform.antigravity_dir(opts)
    local conv_dir_exists = vim.uv.fs_stat(platform.join(root, "conversations")) ~= nil
    if opts.skip_if_missing and conv_dir_exists and not M.conversation_exists(root, id) then
        callback(true)
        return
    end
    local sys_opts = {
        cwd = project,
        text = true,
        timeout = opts.timeout or 30000,
    }
    if opts.env ~= nil then sys_opts.env = opts.clear_env and fs.system_env(opts.env) or opts.env end
    if opts.clear_env ~= nil then sys_opts.clear_env = opts.clear_env end
    local ok, err = pcall(vim.system, { "agy", "conversations", "clean", "--yes", id }, sys_opts, function(result)
        vim.schedule(function()
            local output = vim.trim((result.stderr or "") .. "\n" .. (result.stdout or ""))
            if result.code ~= 0 then
                callback(false, output ~= "" and output or ("agy exited with code " .. tostring(result.code)))
                return
            end
            -- `agy conversations clean` exits 0 even when skipping an active session.
            local not_matched = not opts.skip_if_missing and output:find("No conversations matched", 1, true)
            if output:find("Skipped ", 1, true) or not_matched or M.conversation_exists(root, id) then
                callback(false, output ~= "" and output or "Antigravity conversation could not be deleted")
                return
            end
            callback(true)
        end)
    end)
    if not ok then
        callback(false, "Could not start agy: " .. tostring(err))
    end
end

function M.delete(session, cwd, callback, opts)
    local id = session and session.id
    if not harnesses.valid_uuid(id) then
        callback(false, "Invalid Antigravity session id")
        return
    end
    if vim.fn.executable("agy") == 0 then
        callback(false, "agy is not available on PATH")
        return
    end
    M.clean_conversation(cwd, id, opts, callback)
end

return M
