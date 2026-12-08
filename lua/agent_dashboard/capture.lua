-- Isolated topic capture. Only this coordinator writes results and owns helpers.
local M = {}
local fs = require("agent_dashboard.fs")
local harnesses = require("agent_dashboard.harnesses")
local model_history = require("agent_dashboard.capture_model_history")
local platform = require("agent_dashboard.platform")
local latest, config, sequence = nil, {}, 0
local pending = {}
local active_states = { starting = true, capturing = true, saving = true, cleaning = true }
local workflow = "agent-dashboard-capture-v1"

local function changed()
    if config.on_change then vim.schedule(function() config.on_change(latest) end) end
end

local function persist(record)
    local path = config.dir .. "/" .. record.id .. ".json"
    return fs.write_atomic(path, vim.json.encode(record))
end

local function record_for(job)
    local source = job.request.source
    -- Never put prompts, focus, brief text, or model output in the cleanup journal.
    return {
        schema = 1, workflow = workflow, id = job.id, owner_pid = vim.fn.getpid(),
        harness = source.harness, source_id = source.session, project = source.project,
        slot_id = source.slot_id, topic_id = job.request.topic_id, kind = job.request.kind,
        state = job.state, helper_id = job.helper_id, pid = job.pid, path = job.path,
        recovery_path = job.recovery_path, error = job.error, cleanup_error = job.cleanup_error,
        cleanup_done = job.cleanup_done, cancelled = job.cancelled,
        fork_pending = job.fork_pending, dismissed = job.dismissed,
    }
end

local function save_job(job)
    local record = record_for(job)
    local ok, err = persist(record)
    if ok then
        if job.cleanup_done then pending[job.id] = nil else pending[job.id] = record end
    end
    return ok, err
end

local function transition(job, state)
    job.state = state
    local ok, err = save_job(job)
    if not ok then job.cleanup_error = "Could not update cleanup journal: " .. tostring(err) end
    changed()
    return ok
end

local function adapter_for(harness)
    return config.adapters and config.adapters[harness] or require("agent_dashboard.capture." .. harness)
end

local function finish_cleanup(job, ok, err)
    job.cleanup_done = ok == true
    job.cleanup_error = nil
    if not ok then job.cleanup_error = err or "Helper cleanup failed; retry on next dashboard startup" end
    job.state = job.cancelled and "cancelled" or (job.error and "failed" or "complete")
    if job.path and job.recovery_path then
        vim.fn.delete(job.recovery_path)
        job.recovery_path = nil
    end
    save_job(job)
    changed()
end

local function cleanup(job, adapter)
    if job.cleanup_started then return end
    job.cleanup_started = true
    transition(job, "cleaning")
    if not job.helper_id then
        if job.fork_pending then
            local msg = job.request.source.harness == "antigravity"
                and "Antigravity init response was lost; helper identity cannot be verified. No session was deleted."
                or "OpenCode fork response was lost; helper identity cannot be verified. No session was deleted."
            finish_cleanup(job, false, msg)
        else finish_cleanup(job, true) end
        return
    end
    if job.helper_id == job.request.source.session then
        finish_cleanup(job, false, "Refusing to delete the original investigation session")
        return
    end
    local called = false
    adapter.cleanup(job.request, job.helper_id, function(ok, err)
        if called then return end
        called = true
        finish_cleanup(job, ok, err)
    end, job.handle)
end

local function complete(job, adapter, result, err)
    if job.completion_received then return end
    job.completion_received = true
    -- Cancellation owns the stop handshake; a racing completion alone does not
    -- prove that a server-backed worker has stopped.
    if job.cancelled then return end
    if not result then
        job.error = tostring(err or "Capture worker failed"):sub(1, 2000)
        cleanup(job, adapter)
        return
    end
    if result.helper_id ~= job.helper_id or result.helper_id == job.request.source.session
        or type(result.text) ~= "string" or vim.trim(result.text) == "" then
        job.error = "Capture returned invalid content or an unowned session identity"
        cleanup(job, adapter)
        return
    end
    local topics = require("agent_dashboard.topics")
    job.recovery_path = config.dir .. "/" .. job.id .. ".output.md"
    local recovered, recovery_err = fs.write_new(job.recovery_path, result.text)
    if not recovered then
        local recovery_dir = vim.fn.stdpath("data") .. "/agent-dashboard/capture-results"
        pcall(vim.fn.mkdir, recovery_dir, "p", 448)
        local fallback = recovery_dir .. "/" .. job.id .. ".md"
        recovered, recovery_err = fs.write_new(fallback, result.text)
        if recovered then job.recovery_path = fallback end
    end
    if not recovered then
        job.result_text = result.text
        job.error = "Could not preserve generated output: " .. tostring(recovery_err)
        job.cleanup_error = "Helper retained until output can be recovered"
        job.state = "failed"
        save_job(job); changed()
        return
    end
    transition(job, "saving")
    local source = job.request.source
    local ok, saved, save_err = pcall(topics.capture_save, job.request.topic_id, job.request.kind, result.text,
        { harness = source.harness, session = source.session, project = source.project }, job.snapshot)
    if not ok then save_err, saved = saved, nil end
    if saved then job.path = saved
    else job.error = "Save failed; output recovered at " .. job.recovery_path .. ": " .. tostring(save_err) end
    cleanup(job, adapter)
end

local function capture_model(request)
    if request.model ~= nil then return request.model end
    local models = config.models
    if models == nil then return nil end
    if type(models) ~= "table" then return nil, "Capture models must be a table" end
    local overrides = models[request.kind]
    if overrides ~= nil then
        if type(overrides) ~= "table" then
            return nil, "Capture models for " .. request.kind .. " must be a harness-to-model table"
        end
        if overrides[request.source.harness] ~= nil then return overrides[request.source.harness] end
    end
    return models[request.source.harness]
end

function M.model_options(request)
    local configured = vim.deepcopy(request)
    configured.model = nil
    local default, err = capture_model(configured)
    local harness = request.source.harness
    local preferred = request.model
    if preferred == nil then preferred = model_history.get(harness, request.kind) end
    if preferred == nil then preferred = default end
    local choices = {}
    local function add(model)
        if model ~= nil and model_history.validate(harness, model) and not vim.tbl_contains(choices, model) then
            choices[#choices + 1] = model
        end
    end
    add(preferred); add(default)
    for _, kind in ipairs({ "note", "brief" }) do
        configured.kind = kind
        add(capture_model(configured))
    end
    if type(config.models) == "table" then add(config.models[harness]) end
    for _, model in ipairs(model_history.choices(harness)) do add(model) end
    return { current = preferred, default = default, choices = choices }, err
end

M.validate_model = model_history.validate

local function validate_request(request)
    if type(request) ~= "table" or (request.kind ~= "note" and request.kind ~= "brief")
        or type(request.topic_id) ~= "string" or type(request.source) ~= "table" then
        return nil, "Choose a topic and capture type"
    end
    local source = request.source
    if not harnesses.is_known(source.harness)
        or type(source.session) ~= "string" or source.session == "" or source.session == "none"
        or source.session == "unknown" or type(source.project) ~= "string" or source.project == ""
        or source.status ~= "idle" or source.reported ~= true then
        return nil, "Capture requires an idle, reported Claude, OpenCode, or Antigravity session"
    end
    if vim.fn.isdirectory(source.project) ~= 1 then return nil, "Source project directory no longer exists" end
    local model, model_error = capture_model(request)
    if model_error then return nil, model_error end
    local valid_model, validation_error = M.validate_model(source.harness, model)
    if not valid_model then return nil, validation_error end
    local topics = require("agent_dashboard.topics")
    local topic = topics.get(request.topic_id)
    if not topic then return nil, "Topic not found: " .. request.topic_id end
    local snapshot
    if request.kind == "brief" then
        local err
        snapshot, err = topics.capture_snapshot(request.topic_id)
        if not snapshot then return nil, err end
    end
    return { model = model, topic = topic, snapshot = snapshot }
end

function M.validate(request)
    local resolved, err = validate_request(request)
    if not resolved then return nil, err end
    return true
end

local function generate_capture_id()
    local ok, bytes = pcall(vim.uv.random, 16)
    if ok and type(bytes) == "string" and #bytes == 16 then
        return (bytes:gsub(".", function(byte) return string.format("%02x", byte:byte()) end))
    end
    return vim.fn.sha256(os.time() .. ":" .. sequence .. ":" .. tostring({})):sub(1, 32)
end

local function busy() return latest and active_states[latest.state] end

function M.start(request)
    if not config.dir then M.setup() end
    if busy() then return nil, "A capture is already active; wait or cancel it" end
    local resolved, err = validate_request(request)
    if not resolved then return nil, err end
    sequence = sequence + 1
    local frozen = vim.deepcopy(request)
    frozen.model = resolved.model
    if config.antigravity_dir and not frozen.antigravity_dir then frozen.antigravity_dir = config.antigravity_dir end
    if config.claude_projects and not frozen.claude_projects then frozen.claude_projects = config.claude_projects end
    local job = {
        id = generate_capture_id(),
        request = frozen, snapshot = resolved.snapshot, topic_title = resolved.topic.title, state = "starting",
    }
    frozen.capture_id = job.id
    latest = job
    local adapter = adapter_for(frozen.source.harness)
    if adapter.prepare then
        job.helper_id, err = adapter.prepare(frozen, job.id)
        if not job.helper_id then job.error = err; job.state = "failed"; changed(); return nil, err end
        if job.helper_id == frozen.source.session then
            job.helper_id = nil
            job.error = "Refusing to treat the source session as a helper"
            job.state = "failed"
            changed()
            return nil, job.error
        end
    end
    local journaled, journal_err = save_job(job)
    if not journaled then job.state = "failed"; job.error = "Cannot journal helper ownership: " .. tostring(journal_err); changed(); return nil, job.error end
    local function owned(helper_id, stage)
        if stage == "forking" then job.fork_pending = true; return save_job(job) == true end
        if helper_id == frozen.source.session or (job.helper_id and job.helper_id ~= helper_id) then return false end
        job.helper_id = helper_id
        job.fork_pending = false
        local saved = save_job(job)
        changed()
        return saved == true
    end
    local callback = function(result, worker_err)
        vim.schedule(function() complete(job, adapter, result, worker_err) end)
    end
    local handle, start_err = adapter.start(frozen, require("agent_dashboard.prompts").capture(job), owned, callback)
    job.handle = handle
    if not handle then
        job.error = start_err or "Could not start capture worker"
        cleanup(job, adapter)
        return nil, job.error
    end
    job.pid = handle.pid
    transition(job, "capturing")
    local remembered, remember_error = model_history.remember(frozen.source.harness, frozen.kind, frozen.model)
    if not remembered then vim.notify("Capture started, but could not remember model: " .. tostring(remember_error), vim.log.levels.WARN) end
    return job
end

function M.current() return latest end
function M.cancel()
    if not latest or (latest.state ~= "starting" and latest.state ~= "capturing") then return false, "No active capture to cancel" end
    local job, adapter = latest, adapter_for(latest.request.source.harness)
    job.cancelled = true
    transition(job, "cleaning")
    adapter.cancel(job.handle, function(stopped, err)
        if stopped then cleanup(job, adapter)
        else
            job.cleanup_error = err or "Worker stop could not be confirmed"
            job.state = "cancelled"
            save_job(job); changed()
        end
    end)
    return true
end
function M.retry()
    if busy() then return nil, "Cannot retry while capture is active" end
    if not latest or (latest.state ~= "failed" and latest.state ~= "cancelled") then return nil, "No failed capture to retry" end
    return M.start(latest.request)
end
function M.dismiss()
    if busy() then return false, "Cannot dismiss an active capture" end
    if latest then
        local dismissed = latest
        local record = pending[dismissed.id]
        if not record and config.dir and type(dismissed.id) == "string" then
            local path = config.dir .. "/" .. dismissed.id .. ".json"
            local decoded, loaded = pcall(vim.json.decode, fs.read_text(path, "b") or "")
            if decoded and type(loaded) == "table" and loaded.id == dismissed.id then
                record = loaded
            end
        end
        if record then
            record.dismissed = true
            -- Known helpers remain in `pending` so they stay hidden from recent
            -- sessions and get cleaned up on startup; entries without a verifiable
            -- helper ID cannot be auto-cleaned and should stop haunting future runs.
            if not record.helper_id then
                pending[dismissed.id] = nil
            end
            persist(record)
        end
    end
    latest = nil
    changed()
    return true
end
function M.is_helper(harness, id)
    if latest and latest.request.source.harness == harness and latest.helper_id == id then return true end
    for _, record in pairs(pending) do
        if record.harness == harness and record.helper_id == id and id ~= record.source_id then return true end
    end
    return false
end
function M.cleanup_pending()
    local result = {}
    for _, record in pairs(pending) do result[#result + 1] = vim.deepcopy(record) end
    return result
end

local function valid_record(record, filename)
    return type(record) == "table" and record.schema == 1 and record.workflow == workflow
        and type(record.id) == "string" and record.id:match("^%x+$") and #record.id == 32
        and platform.same_path(filename, config.dir .. "/" .. record.id .. ".json")
        and harnesses.is_known(record.harness)
        and type(record.source_id) == "string" and type(record.project) == "string"
        and (not record.helper_id or record.helper_id ~= record.source_id)
end

local function kill_and_wait(pid, callback)
    pcall(vim.uv.kill, pid, "sigterm")
    local attempts = 0
    local function wait()
        if not platform.process_alive(pid) then callback(true)
        elseif attempts >= 50 then callback(false, "Capture worker has not stopped")
        else attempts = attempts + 1; vim.defer_fn(wait, 100) end
    end
    wait()
end

-- PIDs can be reused. Verify the capture-specific marker before signalling one.
local function stop_record_windows(record, callback)
    if not record.pid or not platform.process_alive(record.pid) then callback(true); return end
    local script = string.format("(Get-CimInstance Win32_Process -Filter 'ProcessId=%d').CommandLine", record.pid)
    local ok = pcall(vim.system, { "powershell", "-NoProfile", "-Command", script }, { text = true, timeout = 10000 }, function(result)
        vim.schedule(function()
            if result.code ~= 0 or vim.trim(result.stdout or "") == "" then
                if not platform.process_alive(record.pid) then callback(true)
                else callback(false, "Recorded PID cannot be verified as this capture worker") end
                return
            end
            local marker = record.harness == "claude" and record.helper_id or record.id
            if not marker or not result.stdout:find(marker, 1, true) then
                callback(false, "Recorded PID cannot be verified as this capture worker")
                return
            end
            kill_and_wait(record.pid, callback)
        end)
    end)
    if not ok then callback(false, "Cannot confirm the capture worker stopped") end
end

local function stop_record(record, callback)
    if platform.is_windows() then
        stop_record_windows(record, callback)
        return
    end
    if not record.pid then
        if record.harness ~= "claude" or not record.helper_id then callback(true); return end
        -- The host may have crashed between spawn and persisting the PID. A
        -- preassigned Claude UUID also identifies that short launch window.
        local ok = pcall(vim.system, { "ps", "ax", "-o", "pid=", "-o", "command=" }, { text = true }, function(result)
            vim.schedule(function()
                if result.code ~= 0 then callback(false, "Cannot confirm the capture worker stopped"); return end
                for line in (result.stdout or ""):gmatch("[^\n]+") do
                    if line:find("--session-id " .. record.helper_id, 1, true)
                        and line:find("--fork-session", 1, true) then
                        record.pid = tonumber(line:match("^%s*(%d+)"))
                        stop_record(record, callback)
                        return
                    end
                end
                callback(true)
            end)
        end)
        if not ok then callback(false, "Cannot confirm the capture worker stopped") end
        return
    end
    if not platform.process_alive(record.pid) then callback(true); return end
    local ok = pcall(vim.system, { "ps", "eww", "-p", tostring(record.pid), "-o", "command=" }, { text = true }, function(result)
        vim.schedule(function()
            if result.code ~= 0 or vim.trim(result.stdout or "") == "" then callback(true); return end
            local marker = record.harness == "claude" and record.helper_id or ("AGENT_DASHBOARD_CAPTURE_ID=" .. record.id)
            if not marker or not result.stdout:find(marker, 1, true) then
                callback(false, "Recorded PID cannot be verified as this capture worker")
                return
            end
            kill_and_wait(record.pid, callback)
        end)
    end)
    if not ok then callback(false, "Cannot confirm the capture worker stopped") end
end

function M._reconcile()
    local self_pid = vim.fn.getpid()
    for _, filename in ipairs(vim.fn.globpath(config.dir, "*.json", false, true)) do
        local decoded, record = pcall(vim.json.decode, fs.read_text(filename, "b") or "")
        if decoded and valid_record(record, filename) and not record.cleanup_done then
            -- Never interfere with a capture owned by another still-running Neovim session.
            local owned_by_other_live_nvim = type(record.owner_pid) == "number"
                and record.owner_pid > 0
                and record.owner_pid ~= self_pid
                and platform.process_alive(record.owner_pid)
            -- Already-dismissed records without a known helper have nothing left to clean.
            if not owned_by_other_live_nvim and not (record.dismissed and not record.helper_id) then
                local was_active = active_states[record.state] == true
                if not record.recovery_path and vim.fn.filereadable(config.dir .. "/" .. record.id .. ".output.md") == 1 then
                    record.recovery_path = config.dir .. "/" .. record.id .. ".output.md"
                end
                if record.helper_id or was_active then
                    pending[record.id] = record
                end
                stop_record(record, function(stopped, stop_err)
                    local function done(clean, cleanup_err)
                        record.cleanup_done = clean == true
                        record.state = record.path and "complete" or (record.cancelled and "cancelled" or "failed")
                        record.error = record.error or (not record.path and "Capture interrupted; retry from an idle session" or nil)
                        record.cleanup_error = nil
                        if not clean then record.cleanup_error = cleanup_err end
                        persist(record)
                        if clean then pending[record.id] = nil end
                        if clean and record.path and record.recovery_path then
                            vim.fn.delete(record.recovery_path)
                            record.recovery_path = nil
                            persist(record)
                        end
                        -- Only surface interrupted (crashed) captures in the new session's UI,
                        -- never already-finished failures from an earlier/unrelated Neovim session,
                        -- and never bind a prior session's process-local slot_id onto this session's slots.
                        if not latest and was_active and not record.dismissed then
                            latest = { id = record.id, state = record.state, path = record.path,
                                error = record.error, cleanup_error = record.cleanup_error, recovery_path = record.recovery_path,
                                request = { kind = record.kind, topic_id = record.topic_id, source = {
                                    harness = record.harness, session = record.source_id, project = record.project,
                                    slot_id = nil, reported = true, status = "idle",
                                } }, helper_id = record.helper_id, cleanup_done = record.cleanup_done }
                        end
                        changed()
                    end
                    if not stopped then done(false, stop_err)
                    elseif not record.helper_id and record.fork_pending then
                        local msg = record.harness == "antigravity"
                            and "Antigravity init response was lost; helper identity cannot be verified. No session was deleted."
                            or "OpenCode fork response was lost; helper identity cannot be verified. No session was deleted."
                        done(false, msg)
                    elseif not record.helper_id then done(true)
                    else
                        if config.antigravity_dir and not record.antigravity_dir then record.antigravity_dir = config.antigravity_dir end
                        if config.claude_projects and not record.claude_projects then record.claude_projects = config.claude_projects end
                        adapter_for(record.harness).cleanup_record(record, done)
                    end
                end)
            end
        end
    end
end

function M.setup(options)
    if busy() then return M end
    config = options or {}
    config.dir = platform.normalize_path(vim.fn.fnamemodify(config.dir or (vim.fn.stdpath("state") .. "/agent-dashboard/capture"), ":p"))
    vim.fn.mkdir(config.dir, "p", 448)
    model_history.setup(config.dir .. "/model-history.json")
    pending = {}
    M._reconcile()
    local group = vim.api.nvim_create_augroup("AgentDashboardCapture", { clear = true })
    vim.api.nvim_create_autocmd("VimLeavePre", { group = group, callback = function()
        if busy() and latest.handle then M.cancel() end
    end })
    return M
end

return M
