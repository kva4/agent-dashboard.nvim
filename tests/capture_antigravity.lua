vim.opt.runtimepath:prepend(vim.fn.getcwd())
package.path = vim.fn.getcwd() .. "/lua/?.lua;" .. vim.fn.getcwd() .. "/lua/?/init.lua;" .. package.path

local root = vim.fn.tempname()
local agy_dir = root .. "/antigravity-cli"
local project = root .. "/project"
vim.fn.mkdir(agy_dir .. "/conversations", "p")
vim.fn.mkdir(project, "p")

vim.api.nvim_create_autocmd("VimLeavePre", {
    once = true,
    callback = function() vim.fn.delete(root, "rf") end,
})

local source_id = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
local helper_id = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
local capture_id = string.rep("c", 32)

local transcript_dir = agy_dir .. "/brain/" .. source_id .. "/.system_generated/logs"
vim.fn.mkdir(transcript_dir, "p")
vim.fn.writefile({
    vim.json.encode({
        step_index = 0, type = "USER_INPUT",
        content = "<USER_REQUEST>\nInvestigate Windows path normalization.\n</USER_REQUEST>\n<ADDITIONAL_METADATA>ignored</ADDITIONAL_METADATA>",
    }),
    vim.json.encode({
        step_index = 1, type = "PLANNER_RESPONSE",
        thinking = "SECRET INTERNAL THINKING",
        content = "Found that file:///C:/ paths need drive-letter handling.",
    }),
    vim.json.encode({
        step_index = 2, type = "GENERIC",
        content = "Command exited with code 0.\n" .. string.rep("x", 2500),
    }),
}, transcript_dir .. "/transcript.jsonl")

local adapter = require("agent_dashboard.capture.antigravity")
local topics = require("agent_dashboard.topics")
local capture = require("agent_dashboard.capture")
local model_history = require("agent_dashboard.capture_model_history")

topics.setup({ dir = root .. "/topics" })
assert(topics.create("cross-os", { title = "Cross-OS support" }))

-- Transcript formatting unwraps USER_REQUEST, skips thinking, and truncates long tool outputs.
local formatted, fmt_err = adapter.format_transcript(source_id, { antigravity_dir = agy_dir })
assert(formatted and not fmt_err, tostring(fmt_err))
assert(formatted:find("User:\nInvestigate Windows path normalization.", 1, true))
assert(formatted:find("Assistant:\nFound that file:///C:/ paths need drive-letter handling.", 1, true))
assert(not formatted:find("SECRET INTERNAL THINKING", 1, true))
assert(not formatted:find("ADDITIONAL_METADATA", 1, true))
assert(formatted:find("... [truncated]", 1, true))

local missing, missing_err = adapter.format_transcript("99999999-9999-4999-8999-999999999999", { antigravity_dir = agy_dir })
assert(not missing and missing_err:find("transcript not found", 1, true))

-- Command & environment isolation.
local inherited = {}
for _, name in ipairs({ "NVIM", "NVIM_AGENT_SLOT", "NVIM_AGENT_DASHBOARD_DIR", "ANTIGRAVITY_CONVERSATION_ID", "ANTIGRAVITY_CSRF_TOKEN" }) do
    inherited[name] = vim.env[name]
    vim.env[name] = "parent-secret"
end

local request = {
    kind = "note",
    topic_id = "cross-os",
    capture_id = capture_id,
    model = "gemini-4-neon-medium",
    antigravity_dir = agy_dir,
    source = {
        harness = "antigravity",
        session = source_id,
        project = project,
        slot_id = 101,
        status = "idle",
        reported = true,
    },
}

local command, env = adapter.command(request)
assert(command[1] == "agy")
assert(vim.tbl_contains(command, "--input-format") and vim.tbl_contains(command, "--output-format"))
assert(vim.tbl_contains(command, "--disable-slash-commands"))
assert(command[#command - 1] == "--model" and command[#command] == "gemini-4-neon-medium")
local settings_idx
for i, arg in ipairs(command) do if arg == "--settings" then settings_idx = i end end
local settings = vim.json.decode(command[settings_idx + 1])
assert(settings.toolPermission == "strict")
assert(vim.tbl_contains(settings.permissions.deny, "command(*)"))
assert(vim.tbl_contains(settings.permissions.deny, "write_file(*)"))
assert(settings.title.enabled == false and settings.statusLine.enabled == false)
assert(settings.agentDashboardCaptureId == nil, "agy --settings rejects unknown keys")
assert(env.NVIM == nil and env.NVIM_AGENT_SLOT == nil and env.NVIM_AGENT_DASHBOARD_DIR == nil)
assert(env.ANTIGRAVITY_CONVERSATION_ID == nil and env.ANTIGRAVITY_CSRF_TOKEN == nil)
assert(env.AGENT_DASHBOARD_CAPTURE_ID == capture_id)

for name, value in pairs(inherited) do vim.env[name] = value end

-- Stream parser validation.
local ok_stream = table.concat({
    vim.json.encode({ event = "init", conversation_id = helper_id }),
    vim.json.encode({ event = "step_update", step_update = { conversation_id = helper_id, step_type = "agent_response" } }),
    vim.json.encode({ event = "result", result = { conversation_id = helper_id, status = "SUCCESS", response = "# Finding\n\nVerified." } }),
}, "\n")
local parsed = assert(adapter.parse_stream(ok_stream, source_id))
assert(parsed.helper_id == helper_id and parsed.text == "# Finding\n\nVerified.")
assert(not adapter.parse_stream(vim.json.encode({ event = "result", result = { conversation_id = source_id, status = "SUCCESS", response = "bad" } }), source_id))
assert(not adapter.parse_stream(vim.json.encode({ event = "result", result = { conversation_id = helper_id, status = "ERROR", error = "quota exceeded", response = "" } }), source_id))
assert(not adapter.parse_stream("not-json", source_id))

-- Full coordinator lifecycle: journals ownership on `init`, saves note before cleanup, cleans helper.
local original_system = vim.system
local original_chansend = vim.fn.chansend
local original_nvim_chan_send = vim.api.nvim_chan_send
vim.fn.chansend = function() error("capture must never send to a terminal") end
vim.api.nvim_chan_send = function() error("capture must never send to a terminal") end

local clean_calls, capture_stdin, spawned_proc = {}, nil, nil
local delay_exit
vim.system = function(args, opts, on_exit)
    if args[2] == "conversations" and args[3] == "clean" then
        clean_calls[#clean_calls + 1] = args
        assert(opts.clear_env == true and opts.env.NVIM == nil and opts.env.ANTIGRAVITY_CSRF_TOKEN == nil)
        vim.fn.delete(agy_dir .. "/conversations/" .. args[5] .. ".db")
        vim.schedule(function() on_exit({ code = 0, stdout = "Deleted 1 conversation.\n", stderr = "" }) end)
        return { pid = 99901 }
    end
    capture_stdin = opts.stdin
    assert(opts.clear_env == true and opts.cwd == project)
    vim.fn.writefile({ "helper-db" }, agy_dir .. "/conversations/" .. helper_id .. ".db")
    local killed = false
    local proc = {
        pid = 99902,
        kill = function(_, sig)
            assert(sig == "sigterm")
            killed = true
            vim.schedule(function() on_exit({ code = 143, stdout = "", stderr = "" }) end)
        end,
    }
    spawned_proc = proc
    local function finish()
        if killed then return end
        opts.stdout(nil, vim.json.encode({ event = "init", conversation_id = helper_id }) .. "\n")
        vim.schedule(function()
            if killed then return end
            opts.stdout(nil, vim.json.encode({
                event = "result",
                result = { conversation_id = helper_id, status = "SUCCESS", response = "# Cross-OS Paths\n\nVerified Windows URI handling." },
            }) .. "\n")
            on_exit({ code = 0, stdout = "", stderr = "" })
        end)
    end
    if delay_exit then
        opts.stdout(nil, vim.json.encode({ event = "init", conversation_id = helper_id }) .. "\n")
        delay_exit = finish
    else
        vim.schedule(finish)
    end
    return proc
end

capture.setup({ dir = root .. "/journal", antigravity_dir = agy_dir, models = { antigravity = "gemini-4-neon-medium" } })
assert(capture.validate(request))
local job = assert(capture.start(request))
assert(vim.wait(2000, function() return capture.current().state == "complete" end, 10))
assert(capture.current().path and vim.fn.filereadable(capture.current().path) == 1)
assert(#clean_calls == 1 and vim.deep_equal(clean_calls[1], { "agy", "conversations", "clean", "--yes", helper_id }))
assert(vim.fn.filereadable(agy_dir .. "/conversations/" .. helper_id .. ".db") == 0)
local sent_msg = vim.json.decode(capture_stdin)
assert(sent_msg.event == "user" and sent_msg.message.content:find("Investigate Windows path normalization.", 1, true))
assert(model_history.get("antigravity", "note") == "gemini-4-neon-medium")
assert(capture.dismiss())

-- Cancellation kills worker, waits for exit, does not save, and cleans helper.
delay_exit = true
clean_calls = {}
local cancel_req = vim.deepcopy(request)
cancel_req.capture_id = nil
assert(capture.start(cancel_req))
assert(vim.wait(1000, function() return capture.current().helper_id == helper_id end, 10))
assert(capture.cancel())
assert(vim.wait(2000, function() return capture.current().state == "cancelled" end, 10))
assert(capture.current().path == nil and #clean_calls == 1)
assert(capture.dismiss())
delay_exit = false

-- Crash reconciliation via cleanup_record refuses live PIDs and cleans dead helpers.
local live_ok, live_err
adapter.cleanup_record({
    source_id = source_id, helper_id = helper_id, project = project,
    pid = vim.fn.getpid(), antigravity_dir = agy_dir,
}, function(ok, err) live_ok, live_err = ok, err end)
assert(live_ok == false and live_err:find("still alive", 1, true))

vim.fn.writefile({ "orphan-db" }, agy_dir .. "/conversations/" .. helper_id .. ".db")
clean_calls = {}
local rec_ok
adapter.cleanup_record({
    source_id = source_id, helper_id = helper_id, project = project,
    pid = 99999999, antigravity_dir = agy_dir,
}, function(ok) rec_ok = ok end)
assert(vim.wait(1000, function() return rec_ok ~= nil end))
assert(rec_ok == true and #clean_calls == 1)

vim.system = original_system
vim.fn.chansend = original_chansend
vim.api.nvim_chan_send = original_nvim_chan_send

print("Antigravity capture adapter tests passed")
vim.cmd("qa!")
