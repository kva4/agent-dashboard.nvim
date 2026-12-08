-- Background status report polling, process ownership validation, notifications,
-- and reporter-gated topic prompt delivery.
local M = {}
local config = require("agent_dashboard.config")
local harnesses = require("agent_dashboard.harnesses")
local platform = require("agent_dashboard.platform")
local prompts = require("agent_dashboard.prompts")
local topic_source = require("agent_dashboard.topics")
local state = require("agent_dashboard.state")

local function report_stale(report)
    return report.heartbeat == true and math.abs(os.time() - report.time) > 10
end

local function slot_owns_report(term, pid)
    if type(pid) ~= "number" or not vim.api.nvim_get_proc then return true end
    local ok, shell_pid = pcall(vim.fn.jobpid, term.job_id)
    if not ok or type(shell_pid) ~= "number" or shell_pid <= 0 then return true end
    local current = pid
    local windows = platform.is_windows()
    for _ = 1, 10 do
        if current == shell_pid then return true end
        local got_proc, process = pcall(vim.api.nvim_get_proc, current)
        if not got_proc or type(process) ~= "table" or type(process.ppid) ~= "number" then return true end
        if process.ppid == shell_pid then return true end
        if process.ppid <= 0 or process.ppid == current or (not windows and process.ppid == 1) then return false end
        current = process.ppid
    end
    return false
end

local function is_valid_report(report, id)
    return type(report) == "table" and report.slot == id
        and type(report.time) == "number" and type(report.session) == "string"
        and type(report.turn) == "number"
        and (report.pid == nil or (type(report.pid) == "number" and report.pid > 0))
        and (report.heartbeat == nil or type(report.heartbeat) == "boolean")
        and (report.state == "idle" or report.state == "working"
            or report.state == "blocked" or report.state == "unknown")
end

local function read_report(term, id, file)
    local stat = vim.uv.fs_stat(file)
    if not stat or stat.type ~= "file" then
        term.report_cache = nil
        return false, nil
    end
    local mtime_sec = stat.mtime and stat.mtime.sec or 0
    local stamp = table.concat({
        stat.ino or 0, stat.size or 0, mtime_sec, stat.mtime and stat.mtime.nsec or 0,
    }, ":")
    local cache = term.report_cache
    if cache and cache.stamp == stamp and (os.time() - mtime_sec) >= 2 then
        return cache.valid, cache.report
    end
    local raw = vim.fn.filereadable(file) == 1 and vim.fn.readfile(file) or nil
    local ok, report = pcall(vim.json.decode, raw and table.concat(raw, "\n") or "")
    local valid_report = ok and is_valid_report(report, id)
    term.report_cache = { stamp = stamp, valid = valid_report, report = valid_report and report or nil }
    return valid_report, valid_report and report or nil
end

local function notify_user(message)
    local notifications = config.notifications()
    if not message or not notifications.enabled then return end
    vim.notify(message, vim.log.levels.INFO, { title = "Agent Dashboard" })
    if notifications.macos and vim.fn.executable("osascript") == 1 then
        pcall(vim.system, {
            "osascript", "-e",
            'on run argv\ndisplay notification (item 1 of argv) with title "Agent Dashboard"\nend run',
            "--", message,
        })
    end
end

function M.arm_topic_delivery(id, term)
    local cfg = config.get()
    local topic = cfg.topics.enabled and cfg.topics.deliver ~= false and term.topic_id
        and topic_source.get(term.topic_id)
    if not topic then return end
    local brief = topic_source.brief_path(topic.id)
    term.pending_topic = {
        topic = topic.id,
        session = term.session_id,
        deadline = vim.uv.hrtime() + (cfg.topics.opencode_prompt_timeout_ms or 15000) * 1000000,
        prompt = prompts.opencode_delivery(brief, topic.dir .. "/notes"),
    }
end

function M.mark_seen(id, render)
    local entry = state.states[id]
    if entry and entry.state == "idle" and not entry.seen then
        entry.seen = true
        if render then render() end
    end
end

function M.poll(callbacks)
    local cfg = config.get()
    if state.list_visible() and os.time() - state.refresh_at >= 30 then
        callbacks.refresh_sessions()
    end
    for _, id in ipairs(state.slots) do
        local term, entry = state.terminals[id], state.states[id]
        if term and term.pending_topic and vim.uv.hrtime() >= term.pending_topic.deadline then
            term.pending_topic = nil
        end
        if term and term.bufnr and vim.api.nvim_buf_is_valid(term.bufnr) and not term.exited then
            local file = state.state_dir .. "/" .. id .. ".json"
            local valid_report, report = read_report(term, id, file)
            local dead_report = valid_report and type(report.pid) == "number"
                and not platform.process_alive(report.pid)
            if dead_report then
                vim.fn.delete(file)
                term.report_cache = nil
                valid_report = false
            end
            local ignored_report = valid_report and not slot_owns_report(term, report.pid)
            if valid_report and not ignored_report then
                term.claimed = true
                local stale = report_stale(report)
                local pending = term.pending_topic
                if pending and (report.agent == nil or harnesses.needs_prompt_delivery(report.agent))
                    and report.session == pending.session
                    and report.state == "idle" and not stale and term.topic_id == pending.topic then
                    term.pending_topic = nil
                    local sent = pcall(vim.api.nvim_chan_send, term.job_id,
                        "\27[200~" .. pending.prompt .. "\27[201~")
                    if sent then term.topic_delivered = pending.topic end
                end
                if not entry or entry.session ~= report.session then
                    if term.session_id ~= report.session then term.title = nil end
                    term.session_id = report.session
                    entry = { session = report.session, seen = report.turn == 0, turn = 0 }
                    state.states[id] = entry
                end
                if type(report.project) == "string" and platform.is_abs(report.project) then
                    entry.project = report.project
                end
                local title_changed = false
                if type(report.title) == "string" and report.title ~= "" and term.title ~= report.title then
                    term.title = report.title
                    title_changed = true
                end
                if entry.state ~= report.state or entry.stale ~= stale
                    or entry.turn ~= report.turn or entry.pid ~= report.pid or title_changed then
                    local previous_state, previous_turn = entry.state, entry.turn
                    if report.state == "working" then entry.seen = false end
                    if report.state == "idle" and report.turn > entry.turn then
                        entry.seen = state.valid_win(state.terminal_win)
                            and vim.api.nvim_get_current_win() == state.terminal_win
                            and state.selected == id
                    end
                    entry.state, entry.stale, entry.turn = report.state, stale, report.turn
                    entry.agent = type(report.agent) == "string" and report.agent or "opencode"
                    entry.pid = report.pid
                    term.agent = entry.agent
                    if (state.selected ~= id or not state.valid_win(state.terminal_win)) and not stale then
                        local spec = harnesses.get(entry.agent)
                        local agent_name = spec and spec.name or tostring(entry.agent)
                        if report.state == "blocked" and previous_state ~= "blocked" then
                            notify_user(agent_name .. " is waiting for permission")
                        elseif report.state == "idle" and report.turn > previous_turn then
                            notify_user(agent_name .. " finished a turn")
                        end
                    end
                    if report.state == "idle" and report.turn > previous_turn and term.topic_id
                        and cfg.topics.auto_distill == "remind" and not stale
                        and term.reminded_session ~= report.session then
                        term.reminded_session = report.session
                        vim.notify("Turn finished with topic " .. term.topic_id
                            .. " attached; run :AgentDashboard distill to capture findings",
                            vim.log.levels.INFO, { title = "Agent Dashboard" })
                    end
                    callbacks.remember(id)
                    callbacks.render()
                end
            elseif dead_report or (entry and not ignored_report) then
                state.states[id] = nil
                term.title, term.session_id, term.agent = nil, nil, nil
                term.claimed = false
                callbacks.render()
            end
        elseif entry then
            state.states[id] = nil
            term.title, term.session_id, term.agent = nil, nil, nil
            callbacks.render()
        end
    end
end

return M
