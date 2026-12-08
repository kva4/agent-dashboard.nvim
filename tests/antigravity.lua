vim.opt.runtimepath:prepend(vim.fn.getcwd())
package.path = vim.fn.getcwd() .. "/lua/?.lua;" .. vim.fn.getcwd() .. "/lua/?/init.lua;" .. package.path

local root = vim.fn.tempname()
local agy_dir = root .. "/antigravity-cli"
local agy_config = root .. "/gemini-config"
local project = root .. "/my project"
local other_project = root .. "/other-project"
vim.fn.mkdir(agy_dir .. "/conversations", "p")
vim.fn.mkdir(agy_dir .. "/annotations", "p")
vim.fn.mkdir(agy_dir .. "/cache", "p")
vim.fn.mkdir(agy_config, "p")
vim.fn.mkdir(project, "p")
vim.fn.mkdir(other_project, "p")

vim.api.nvim_create_autocmd("VimLeavePre", {
    once = true,
    callback = function() vim.fn.delete(root, "rf") end,
})

local id_annotated = "11111111-1111-4111-8111-111111111111"
local id_transcript = "22222222-2222-4222-8222-222222222222"
local id_subagent = "33333333-3333-4333-8333-333333333333"
local id_archived = "44444444-4444-4444-8444-444444444444"
local id_deleted = "55555555-5555-4555-8555-555555555555"
local id_other = "66666666-6666-4666-8666-666666666666"
local id_windows = "77777777-7777-4777-8777-777777777777"

for _, id in ipairs({ id_annotated, id_transcript, id_subagent, id_archived, id_other, id_windows }) do
    vim.fn.writefile({ "db" }, agy_dir .. "/conversations/" .. id .. ".db")
end

-- Custom title annotation and archived annotation.
vim.fn.writefile({ 'title:"Renamed \\"OS\\" session"' }, agy_dir .. "/annotations/" .. id_annotated .. ".pbtxt")
vim.fn.writefile({ 'title:"Archived thread"\narchived: true' }, agy_dir .. "/annotations/" .. id_archived .. ".pbtxt")

-- Transcript fallback title for id_transcript.
local transcript_dir = agy_dir .. "/brain/" .. id_transcript .. "/.system_generated/logs"
vim.fn.mkdir(transcript_dir, "p")
vim.fn.writefile({
    vim.json.encode({
        step_index = 0, type = "USER_INPUT",
        content = "<USER_REQUEST>\nRecover title from transcript\n</USER_REQUEST>\n<ADDITIONAL_METADATA>meta</ADDITIONAL_METADATA>",
    }),
}, transcript_dir .. "/transcript.jsonl")

-- history.jsonl + cache/last_conversations.json + jetbox_summaries_proto.pb for pure-Lua fallback.
vim.fn.writefile({
    vim.json.encode({ display = "/model", timestamp = 1796740000000, workspace = project, conversationId = id_annotated, type = "slash_command" }),
    vim.json.encode({ display = "History prompt fallback", timestamp = 1796740001000, workspace = project, conversationId = id_annotated }),
    vim.json.encode({ display = "Other workspace", timestamp = 1796740005000, workspace = other_project, conversationId = id_other }),
    vim.json.encode({ display = "Windows project prompt", timestamp = 1796740009000, workspace = "C:\\Users\\Dev\\My App", conversationId = id_windows }),
}, agy_dir .. "/history.jsonl")
vim.fn.writefile({ vim.json.encode({ [project] = id_transcript }) }, agy_dir .. "/cache/last_conversations.json")

-- Minimal protobuf encoder to build a valid jetbox_summaries_proto.pb fixture.
local function pb_varint(n)
    local out = {}
    repeat
        local b = n % 128
        n = math.floor(n / 128)
        if n > 0 then b = b + 128 end
        out[#out + 1] = string.char(b)
    until n == 0
    return table.concat(out)
end
local function pb_len(field, bytes)
    return pb_varint(field * 8 + 2) .. pb_varint(#bytes) .. bytes
end
local function pb_ts(secs)
    return pb_varint(1 * 8 + 0) .. pb_varint(secs)
end
local function file_uri(path)
    return "file://" .. (path:gsub(" ", "%%20"))
end
local project_uri = file_uri(project)
local other_uri = file_uri(other_project)
local win_uri = "file:///c%3A/Users/Dev/My%20App"

local jetbox_bytes = table.concat({
    pb_len(1, pb_len(1, id_annotated) .. pb_len(2,
        pb_len(1, "Summary title")
        .. pb_len(3, pb_ts(1796745000))
        .. pb_len(9, pb_len(1, project_uri)))),
    pb_len(1, pb_len(1, id_windows) .. pb_len(2,
        pb_len(1, "Windows session")
        .. pb_len(3, pb_ts(1796746000))
        .. pb_len(9, pb_len(1, win_uri)))),
    pb_len(1, pb_len(1, id_deleted) .. pb_len(2,
        pb_len(1, "Deleted session")
        .. pb_len(3, pb_ts(1796747000))
        .. pb_len(9, pb_len(1, project_uri)))),
})
local pb_fd = assert(vim.uv.fs_open(agy_dir .. "/jetbox_summaries_proto.pb", "w", 384))
vim.uv.fs_write(pb_fd, jetbox_bytes, 0)
vim.uv.fs_close(pb_fd)

-- Create real conversation_summaries.db using python3 or sqlite3 when available.
local db_path = agy_dir .. "/conversation_summaries.db"
local db_created = false
if vim.fn.executable("python3") == 1 then
    local script = [[
import json, sqlite3, sys
db, proj_uri, other_uri, win_uri, a, t, s, ar, d, o, w = sys.argv[1:]
con = sqlite3.connect(db)
con.execute("""CREATE TABLE conversation_summaries (
    conversation_id text PRIMARY KEY,
    title text NOT NULL DEFAULT "",
    preview text NOT NULL DEFAULT "",
    step_count integer NOT NULL DEFAULT 0,
    last_modified_time datetime NOT NULL,
    workspace_uris text NOT NULL,
    parent_conversation_id text NOT NULL DEFAULT "",
    nesting_depth integer NOT NULL DEFAULT 0,
    last_user_input_time datetime NOT NULL
)""")
rows = [
    (a, "Summary title", "Preview", 10, "2026-12-08 15:55:27.500+00:00", json.dumps([proj_uri]), "", 0, "2026-12-08 15:47:33+00:00"),
    (t, "", "", 0, "0001-01-01 00:00:00+00:00", json.dumps([proj_uri]), "", 0, "0001-01-01 00:00:00+00:00"),
    (s, "Subagent task", "", 3, "2026-12-08 16:00:00+00:00", json.dumps([proj_uri]), a, 1, "2026-12-08 16:00:00+00:00"),
    (ar, "Archived", "", 2, "2026-12-08 16:01:00+00:00", json.dumps([proj_uri]), "", 0, "2026-12-08 16:01:00+00:00"),
    (d, "Deleted", "", 2, "2026-12-08 16:02:00+00:00", json.dumps([proj_uri]), "", 0, "2026-12-08 16:02:00+00:00"),
    (o, "Other", "", 2, "2026-12-08 16:03:00+00:00", json.dumps([other_uri]), "", 0, "2026-12-08 16:03:00+00:00"),
    (w, "Windows session", "", 4, "2026-12-08 16:04:00+00:00", json.dumps([win_uri]), "", 0, "2026-12-08 16:04:00+00:00"),
]
con.executemany("INSERT INTO conversation_summaries VALUES (?,?,?,?,?,?,?,?,?)", rows)
con.commit()
con.close()
]]
    local res = vim.system({ "python3", "-c", script, db_path, project_uri, other_uri, win_uri,
        id_annotated, id_transcript, id_subagent, id_archived, id_deleted, id_other, id_windows }):wait()
    db_created = res.code == 0
end

local sessions = require("agent_dashboard.sessions")
assert(sessions._utc_timestamp_ms("0001-01-01 00:00:00+00:00") == 0)
assert(sessions._utc_timestamp_ms("1970-01-01T00:00:01.250Z") == 1250)
assert(sessions._utc_timestamp_ms("1970-01-01 01:00:01+01:00") == 1000)

-- Test all discovery backends (sqlite3, python, and pure-Lua).
local orig_exec = vim.fn.executable
vim.fn.executable = function(name)
    if name == "opencode" then return 0 end
    return orig_exec(name)
end

local backends = { "lua" }
if db_created and orig_exec("sqlite3") == 1 then backends[#backends + 1] = "sqlite3" end
if db_created and orig_exec("python3") == 1 then backends[#backends + 1] = "python" end

for _, backend in ipairs(backends) do
    local list
    sessions.refresh(project, function(res) list = res end, {
        claude_projects = root .. "/no-claude",
        antigravity_dir = agy_dir,
        antigravity_backend = backend,
    })
    assert(vim.wait(3000, function() return list ~= nil end), "backend timed out: " .. backend)
    local by_id = {}
    for _, item in ipairs(list) do
        assert(item.harness == "antigravity")
        by_id[item.id] = item
    end
    assert(#list == 2, backend .. " expected 2 sessions, got " .. vim.inspect(list))
    assert(by_id[id_annotated] and by_id[id_annotated].title == 'Renamed "OS" session',
        backend .. ": " .. vim.inspect(by_id[id_annotated]))
    assert(by_id[id_transcript] and by_id[id_transcript].title == "Recover title from transcript",
        backend .. ": " .. vim.inspect(by_id[id_transcript]))
    assert(by_id[id_transcript].updated > 0, "0001-01-01 falls back to .db mtime")
    assert(not by_id[id_subagent] and not by_id[id_archived] and not by_id[id_deleted] and not by_id[id_other])

    -- Windows workspace URI matching (encoded c%3A drive letter + spaces + backslashes).
    local win_list
    sessions.refresh("C:\\Users\\Dev\\My App", function(res) win_list = res end, {
        claude_projects = root .. "/no-claude",
        antigravity_dir = agy_dir,
        antigravity_backend = backend,
    })
    assert(vim.wait(3000, function() return win_list ~= nil end))
    assert(#win_list == 1 and win_list[1].id == id_windows and win_list[1].title == "Windows session",
        backend .. ": " .. vim.inspect(win_list))
end

-- Async partial refresh reports only the refreshed harnesses so Antigravity sessions do not flicker.
if db_created and (orig_exec("sqlite3") == 1 or orig_exec("python3") == 1) then
    local partials, final_list = {}, nil
    sessions.refresh(project, function(res) final_list = res end, {
        claude_projects = root .. "/no-claude",
        antigravity_dir = agy_dir,
        antigravity_backend = orig_exec("sqlite3") == 1 and "sqlite3" or "python",
    }, function(list, refreshed)
        partials[#partials + 1] = { list = list, refreshed = refreshed }
    end)
    assert(vim.wait(3000, function() return final_list ~= nil end))
    assert(#partials >= 1 and partials[1].refreshed and partials[1].refreshed.claude == true
        and not partials[1].refreshed.antigravity,
        "initial partial must not mark in-flight antigravity as refreshed: " .. vim.inspect(partials))
    assert(#final_list == 2)
end

-- Session deletion via `agy conversations clean --yes <id>`, including skipped-active handling.
do
    local orig_system = vim.system
    local calls = {}
    local mode = "ok"
    vim.fn.executable = function(name)
        if name == "agy" then return 1 end
        return orig_exec(name)
    end
    vim.system = function(args, _, cb)
        calls[#calls + 1] = args
        vim.schedule(function()
            if mode == "ok" then
                vim.fn.delete(agy_dir .. "/conversations/" .. args[5] .. ".db")
                cb({ code = 0, stdout = "Deleted 1 conversation.\n", stderr = "" })
            elseif mode == "skipped" then
                cb({ code = 0, stdout = "No conversations matched.\nSkipped 1 active conversation(s) currently open in another process.\n", stderr = "" })
            else
                cb({ code = 1, stdout = "", stderr = "clean failed" })
            end
        end)
        return {}
    end

    local ok, err
    sessions.delete({ harness = "antigravity", id = "../evil" }, project, function(a, b) ok, err = a, b end, { antigravity_dir = agy_dir })
    assert(ok == false and err:find("Invalid Antigravity session id", 1, true))

    mode = "skipped"
    ok, err = nil, nil
    sessions.delete({ harness = "antigravity", id = id_annotated }, project, function(a, b) ok, err = a, b end, { antigravity_dir = agy_dir })
    assert(vim.wait(1000, function() return ok ~= nil end))
    assert(ok == false and err:find("Skipped 1 active", 1, true))
    assert(vim.deep_equal(calls[1], { "agy", "conversations", "clean", "--yes", id_annotated }))

    mode = "fail"
    ok, err = nil, nil
    sessions.delete({ harness = "antigravity", id = id_annotated }, project, function(a, b) ok, err = a, b end, { antigravity_dir = agy_dir })
    assert(vim.wait(1000, function() return ok ~= nil end))
    assert(ok == false and err == "clean failed")

    mode = "ok"
    ok, err = nil, nil
    sessions.delete({ harness = "antigravity", id = id_annotated }, project, function(a, b) ok, err = a, b end, { antigravity_dir = agy_dir })
    assert(vim.wait(1000, function() return ok ~= nil end))
    assert(ok == true and err == nil)
    vim.system = orig_system
end
vim.fn.executable = orig_exec

-- Cross-platform Lua reporter tests (`extras/antigravity/agent-dashboard-report.lua`).
do
    local reporter = vim.fn.getcwd() .. "/extras/antigravity/agent-dashboard-report.lua"
    local report_dir = root .. "/reports"
    vim.fn.mkdir(report_dir, "p")
    local function run_reporter(action, payload, env_override)
        local env = {}
        for k, v in pairs(vim.fn.environ()) do
            if not k:match("^NVIM_AGENT_") then env[k] = v end
        end
        for k, v in pairs(env_override or {}) do env[k] = v end
        return vim.system({ "nvim", "--headless", "-u", "NONE", "-i", "NONE", "-l", reporter, action }, {
            stdin = payload or "", env = env, clear_env = true, text = true, timeout = 5000,
        }):wait()
    end

    -- Outside a dashboard terminal: no-op (hooks still return valid protojson `{}`).
    local out = run_reporter("status", vim.json.encode({ conversation_id = id_annotated, agent_state = "working" }))
    assert(out.code == 0 and out.stdout == "")
    out = run_reporter("start", vim.json.encode({ conversationId = id_annotated }))
    assert(out.code == 0 and out.stdout == "{}")

    -- Unknown action fails cleanly.
    out = run_reporter("bogus", "{}")
    assert(out.code ~= 0)

    local slot_env = { NVIM_AGENT_DASHBOARD_DIR = report_dir, NVIM_AGENT_SLOT = "205" }
    local state_file = report_dir .. "/205.json"
    local function read_state()
        return vim.json.decode(table.concat(vim.fn.readfile(state_file), "\n"))
    end

    -- Status mode: empty home screen -> session = "none", idle.
    out = run_reporter("status", vim.json.encode({ conversation_id = "", agent_state = "idle", cwd = project }), slot_env)
    assert(out.code == 0 and out.stdout == "")
    local st = read_state()
    assert(st.agent == "antigravity" and st.session == "none" and st.state == "idle" and st.turn == 0 and st.project == project)

    -- Status mode: working with Windows project path and live title.
    out = run_reporter("status", vim.json.encode({
        conversation_id = id_windows, agent_state = "working",
        conversation_title = "Windows Fix", workspace = { project_dir = "C:\\Users\\Dev\\My App" },
    }), slot_env)
    assert(out.code == 0)
    st = read_state()
    assert(st.session == id_windows and st.state == "working" and st.turn == 0
        and st.title == "Windows Fix" and st.project == "C:\\Users\\Dev\\My App")

    -- Tool confirmation pending marks slot as blocked even if agent_state is working/idle.
    out = run_reporter("status", vim.json.encode({
        conversation_id = id_windows, agent_state = "working", tool_confirmation_pending = true,
    }), slot_env)
    assert(out.code == 0 and read_state().state == "blocked")

    -- `thinking` reports working; `reviewing` (unreviewed /plan artifacts at the prompt) reports idle
    -- unless tool_confirmation_pending is true.
    out = run_reporter("status", vim.json.encode({
        conversation_id = id_windows, agent_state = "thinking",
    }), slot_env)
    assert(out.code == 0 and read_state().state == "working")
    out = run_reporter("status", vim.json.encode({
        conversation_id = id_windows, agent_state = "reviewing", tool_confirmation_pending = true,
    }), slot_env)
    assert(out.code == 0 and read_state().state == "blocked")

    -- Transition blocked -> idle (including reviewing without confirmation) increments turn once;
    -- repeated idle does not increment again.
    out = run_reporter("status", vim.json.encode({
        conversation_id = id_windows, agent_state = "reviewing",
    }), slot_env)
    assert(out.code == 0)
    st = read_state()
    assert(st.state == "idle" and st.turn == 1 and st.title == "Windows Fix")

    out = run_reporter("status", vim.json.encode({
        conversation_id = id_windows, agent_state = "idle",
    }), slot_env)
    assert(out.code == 0 and read_state().turn == 1)

    -- Hook `idle` (Stop) right after status `idle` does not double-increment turn.
    out = run_reporter("idle", vim.json.encode({ conversationId = id_windows, cwd = "C:\\Users\\Dev\\My App" }), slot_env)
    assert(out.code == 0 and out.stdout == "{}" and read_state().turn == 1)

    -- Hook `working` -> `idle` increments turn to 2 and preserves live title.
    out = run_reporter("working", vim.json.encode({ conversationId = id_windows, cwd = "C:\\Users\\Dev\\My App" }), slot_env)
    assert(out.code == 0 and out.stdout == "{}" and read_state().state == "working")
    out = run_reporter("idle", vim.json.encode({ conversationId = id_windows, cwd = "C:\\Users\\Dev\\My App" }), slot_env)
    assert(out.code == 0 and out.stdout == "{}")
    st = read_state()
    assert(st.state == "idle" and st.turn == 2 and st.title == "Windows Fix")

    -- SessionStart hook delivers attached topic brief as strict protojson injectSteps (including CRLF & truncation).
    local topic_dir = report_dir .. "/topic with spaces"
    vim.fn.mkdir(topic_dir, "p")
    vim.fn.writefile({ "Cross-OS topic", topic_dir, "2" }, report_dir .. "/205.topic")
    vim.fn.writefile({ "# Brief\r", "Fact one\r", "Hidden fact\r" }, topic_dir .. "/brief.md", "b")
    out = run_reporter("start", vim.json.encode({ conversationId = id_transcript, cwd = project }), slot_env)
    assert(out.code == 0, out.stderr)
    local injected = vim.json.decode(out.stdout)
    local msg = injected.injectSteps[1].systemMessage.systemMessage
    assert(msg:find('You are working on the topic "Cross-OS topic".', 1, true))
    assert(msg:find("# Brief\nFact one\n", 1, true))
    assert(not msg:find("Hidden fact", 1, true))
    assert(not msg:find("\r", 1, true))
    assert(msg:find("(Brief truncated at 2 lines.", 1, true))

    -- Exact-limit brief does not claim truncation.
    vim.fn.writefile({ "# Brief", "Fact one" }, topic_dir .. "/brief.md")
    out = run_reporter("start", vim.json.encode({ conversationId = id_transcript, cwd = project }), slot_env)
    msg = vim.json.decode(out.stdout).injectSteps[1].systemMessage.systemMessage
    assert(msg:find("# Brief\nFact one\n", 1, true) and not msg:find("Brief truncated", 1, true))

    -- Empty .topic file detaches even if env vars are set.
    vim.fn.writefile({}, report_dir .. "/205.topic")
    local env_with_topic = vim.tbl_extend("force", slot_env, { NVIM_AGENT_TOPIC = "stale", NVIM_AGENT_TOPIC_DIR = topic_dir })
    out = run_reporter("start", vim.json.encode({ conversationId = id_transcript, cwd = project }), env_with_topic)
    assert(out.code == 0 and out.stdout == "{}")
end

-- Slots validation & restoration, dashboard UI, hooks output, skills export, and healthcheck.
do
    local slots_store = require("agent_dashboard.slots")
    local slots_dir = root .. "/slots"
    slots_store.setup(slots_dir)
    slots_store.save(project, {
        { agent = "antigravity", session = id_transcript, cwd = project, title = "Saved AGY" },
        { agent = "antigravity", session = "not-a-uuid" },
    })
    local loaded = slots_store.load(project)
    assert(#loaded == 1 and loaded[1].agent == "antigravity" and loaded[1].session == id_transcript)

    -- Topics skill export for Antigravity.
    local topics = require("agent_dashboard.topics")
    topics.setup({ dir = root .. "/topics" })
    assert(topics.create("agy-topic", { title = "Antigravity topic", projects = { project } }))
    local old_expand = vim.fn.expand
    vim.fn.expand = function(p)
        if p == "~/.gemini/config" then return agy_config end
        if p == "~/.gemini/antigravity-cli" then return agy_dir end
        return old_expand(p)
    end
    local exported = assert(topics.export_skill("agy-topic", "antigravity"))
    assert(exported == agy_config .. "/skills/topic-agy-topic/SKILL.md" and vim.fn.filereadable(exported) == 1)

    -- Healthcheck for Antigravity settings & hooks.
    vim.fn.writefile({ vim.json.encode({
        title = { type = "command", command = "nvim --headless -u NONE -i NONE -l /plugin/agent-dashboard-report.lua status" },
    }) }, agy_dir .. "/settings.json")
    vim.fn.writefile({ vim.json.encode({
        ["agent-dashboard"] = {
            SessionStart = { { type = "command", command = "nvim --headless -u NONE -i NONE -l /plugin/agent-dashboard-report.lua start" } },
        },
    }) }, agy_config .. "/hooks.json")
    local health_buf = vim.api.nvim_get_current_buf()
    vim.cmd("checkhealth agent_dashboard")
    local health_text = ""
    assert(vim.wait(5000, function()
        health_text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
        return health_text:find("Antigravity status reporter is configured", 1, true)
            and health_text:find("Antigravity hooks reference agent-dashboard-report.lua", 1, true)
    end), health_text)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if win ~= vim.api.nvim_get_current_win() then vim.api.nvim_win_close(win, true) end
    end
    vim.api.nvim_set_current_buf(health_buf)
    vim.fn.expand = old_expand

    -- Dashboard integration: hooks snippets, AG badge, agy --conversation resume, live title & notifications.
    local mock_recent = {
        { harness = "antigravity", id = id_transcript, title = "Antigravity chat", updated = os.time() * 1000 },
    }
    package.loaded["agent_dashboard.sessions"] = {
        refresh = function(_, cb) cb(mock_recent) end,
        delete = function(_, _, cb) cb(true) end,
    }
    vim.o.columns, vim.o.lines = 120, 40
    local dashboard = require("agent_dashboard")
    local agy_hooks = vim.json.decode(assert(dashboard.hooks("antigravity")))
    assert(agy_hooks["agent-dashboard"].SessionStart[1].command:find("agent-dashboard-report.lua", 1, true))
    assert(agy_hooks["agent-dashboard"].PreInvocation[1].command:find(" working", 1, true))
    assert(agy_hooks["agent-dashboard"].Stop[1].command:find(" idle", 1, true))
    local agy_settings = vim.json.decode(assert(dashboard.hooks("antigravity-settings")))
    assert(agy_settings.title.command:find("agent-dashboard-report.lua", 1, true))
    assert(agy_settings.title.command:find(" status", 1, true))
    assert(dashboard.hooks("unknown-harness") == nil)

    local sent_cmds = {}
    local orig_chan_send = vim.api.nvim_chan_send
    vim.api.nvim_chan_send = function(_, text) sent_cmds[#sent_cmds + 1] = text end
    local orig_executable = vim.fn.executable
    vim.fn.executable = function(name)
        if name == "agy" then return 1 end
        return orig_executable(name)
    end

    dashboard.setup({ tmux = false, restore = false, topics = { dir = root .. "/topics" }, capture_dir = root .. "/cap" })
    dashboard.toggle()
    assert(dashboard.attach_topic(1, "agy-topic"))
    dashboard.focus_list()
    local sidebar_buf = vim.api.nvim_get_current_buf()
    local lines = vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)
    local ag_row
    for i, line in ipairs(lines) do
        if line:find("AG Antigravity chat", 1, true) then ag_row = i; break end
    end
    assert(ag_row, "sidebar must show AG badge: " .. table.concat(lines, "\n"))
    vim.api.nvim_win_set_cursor(0, { ag_row, 0 })
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "xt", false)
    assert(vim.wait(1000, function() return #sent_cmds >= 1 end))
    assert(sent_cmds[1]:find("agy --conversation ", 1, true) and sent_cmds[1]:find(id_transcript, 1, true), sent_cmds[1])

    -- Live status report updates title immediately, triggers Antigravity notification, and delivers topic on resume.
    local state_dirs = vim.fn.glob(vim.fn.stdpath("state") .. "/agent-dashboard/" .. vim.fn.getpid() .. "-*", false, true)
    local report_path = state_dirs[1] .. "/101.json"
    local notifications, orig_notify = {}, vim.notify
    vim.notify = function(msg) notifications[#notifications + 1] = msg end
    vim.fn.writefile({ vim.json.encode({
        slot = 101, time = os.time(), session = id_transcript, turn = 0,
        state = "idle", agent = "antigravity", title = "Live AGY Title", project = project,
    }) }, report_path)
    assert(vim.wait(1600, function() return #sent_cmds >= 2 end), "resumed AGY session delivers attached topic brief")
    assert(sent_cmds[2]:find("Before we start, read the topic brief", 1, true))

    -- Hidden slot blocked notification names Antigravity (not OpenCode).
    dashboard.toggle() -- hide dashboard
    vim.fn.writefile({ vim.json.encode({
        slot = 101, time = os.time(), session = id_transcript, turn = 0,
        state = "blocked", agent = "antigravity", title = "Live AGY Title", project = project,
    }) }, report_path)
    assert(vim.wait(1600, function() return #notifications > 0 end))
    assert(notifications[1] == "Antigravity is waiting for permission", tostring(notifications[1]))

    vim.fn.writefile({ vim.json.encode({
        slot = 101, time = os.time(), session = id_transcript, turn = 1,
        state = "idle", agent = "antigravity", title = "Live AGY Title", project = project,
    }) }, report_path)
    assert(vim.wait(1600, function() return #notifications > 1 end))
    assert(notifications[2] == "Antigravity finished a turn", tostring(notifications[2]))

    vim.notify = orig_notify
    vim.api.nvim_chan_send = orig_chan_send
    vim.fn.executable = orig_executable
end

print("antigravity tests passed")
vim.cmd("qa!")
