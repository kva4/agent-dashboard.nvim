-- Topic workflows, capture dialog orchestration, skills browsing, and the
-- :AgentDashboard user command router + tab completion.
local M = {}
local config = require("agent_dashboard.config")
local harnesses = require("agent_dashboard.harnesses")
local platform = require("agent_dashboard.platform")
local fs = require("agent_dashboard.fs")
local topic_source = require("agent_dashboard.topics")
local prompts = require("agent_dashboard.prompts")
local capture = require("agent_dashboard.capture")
local capture_ui = require("agent_dashboard.capture_ui")
local state = require("agent_dashboard.state")
local terminal = require("agent_dashboard.terminal")
local ui = require("agent_dashboard.ui")
local blocks = require("agent_dashboard.blocks")

local function canonical_path(path)
    return platform.path_key(vim.uv.fs_realpath(path) or vim.fn.fnamemodify(path, ":p"))
end

local function choose_topic(callback)
    local choices = topic_source.list()
    if #choices == 0 then
        vim.notify("No topics yet; create one with :AgentDashboard topic new <id>", vim.log.levels.INFO)
        return
    end
    vim.ui.select(choices, {
        prompt = "Choose a topic",
        format_item = function(topic) return topic.title .. " (" .. topic.id .. ")" end,
    }, function(topic)
        if topic then callback(topic.id) end
    end)
end

local function fill_prompt(template, values)
    if type(template) ~= "string" then return "" end
    return (template:gsub("{{([%w_]+)}}", function(key)
        return tostring(values[key] or "")
    end))
end

function M.open_topic(id)
    local path, err = topic_source.brief_path(id)
    if not path then
        vim.notify(err, vim.log.levels.WARN)
        return
    end
    ui.edit_in_editor(path)
end

function M.pick_note(id)
    local notes, err = topic_source.notes(id)
    if not notes then vim.notify(err, vim.log.levels.WARN); return end
    if #notes == 0 then vim.notify("No notes for " .. id, vim.log.levels.INFO); return end
    vim.ui.select(notes, {
        prompt = "Notes: " .. id,
        format_item = function(note) return note.date .. "  " .. note.title end,
    }, function(note)
        if not note then return end
        vim.ui.select({ "Open note", "Resume source session" }, { prompt = note.title }, function(action)
            if action == "Open note" then
                ui.edit_in_editor(note.path)
            elseif action == "Resume source session" and note.source.session and note.source.harness then
                terminal.open_session({
                    id = note.source.session,
                    harness = note.source.harness,
                    title = note.title,
                    project = note.source.project,
                })
            end
        end)
    end)
end

local function save_note(id, text, source)
    local path, err = topic_source.note(id, text, source)
    if not path then vim.notify(err, vim.log.levels.ERROR); return end
    vim.notify("Saved topic note: " .. path, vim.log.levels.INFO)
    state.refresh_topics()
    ui.render()
end

function M.note(id, line_range)
    local text, range = terminal.selected_text("selection", line_range)
    if not text then return false end
    if vim.bo.buftype == "" and range then
        local path = vim.api.nvim_buf_get_name(0)
        if path ~= "" then
            path = vim.fn.fnamemodify(path, ":.")
            text = text .. string.format("\n\nSource: `%s:%d-%d`", path, range[1], range[2])
        end
    end
    local source = vim.bo.buftype == "terminal" and state.selected_source() or { project = vim.fn.getcwd() }
    local function save(topic_id) save_note(topic_id, text, source) end
    if id then return save(id) end
    local term = state.terminals[state.selected]
    if term and term.topic_id then return save(term.topic_id) end
    choose_topic(save)
end

function M.attach_topic(index, id, opts)
    opts = opts or {}
    local cfg = config.get()
    local slot = state.slots[index]
    if not slot then return nil, "No agent slot " .. tostring(index) end
    local topic = id and topic_source.get(id)
    if id and not topic then return nil, "Topic not found: " .. tostring(id) end
    local path = state.state_dir .. "/" .. slot .. ".topic"
    -- An empty file is an explicit detach, including for old shells with topic env vars.
    local content = topic and cfg.topics.enabled and cfg.topics.deliver ~= false
        and (table.concat({ id, topic.dir, tostring(cfg.topics.brief_max_lines) }, "\n") .. "\n") or ""
    local ok, err = fs.write_atomic(path, content)
    if not ok then return nil, "Could not update slot attachment: " .. tostring(err) end
    state.terminals[slot].topic_id = id
    state.terminals[slot].pending_topic = nil
    if opts.persist ~= false then terminal.remember(slot) end
    if opts.render ~= false then ui.render() end
    return true
end

function M.attached_topic(index)
    local term = state.terminals[state.slots[index]]
    return term and term.topic_id
end

function M.attach_row_topic(slot_id)
    local index = state.slot_index(slot_id)
    local term = state.terminals[slot_id]
    if not index or not term then return end
    if term.topic_id then
        M.attach_topic(index, nil)
        vim.notify("Detached topic from slot " .. index, vim.log.levels.INFO)
    else
        choose_topic(function(id)
            local ok, err = M.attach_topic(index, id)
            if not ok then vim.notify(err, vim.log.levels.WARN) end
        end)
    end
end

function M.selected_capture_request(kind, slot_id)
    local id = slot_id or state.selected
    local source = state.selected_source(id)
    local entry = state.states[id]
    local term = state.terminals[id]
    if not term or not term.bufnr or term.exited then
        vim.notify("Open a source agent terminal before capturing findings", vim.log.levels.WARN)
        return nil
    end
    source.slot_id = id
    source.status = entry and entry.state or "unknown"
    source.reported = entry ~= nil and not entry.stale
    return { kind = kind, source = source, topic_id = term.topic_id }
end

function M.open_capture_dialog(request)
    local source_slot = request.source.slot_id
    local source_term = state.terminals[source_slot]
    local source_buffer = source_term and source_term.bufnr
    local function restore()
        if state.terminals[source_slot] == source_term and source_term and source_term.bufnr == source_buffer
            and state.valid_win(state.terminal_win) then
            terminal.open_slot(source_slot)
            vim.cmd("startinsert")
        end
    end
    capture_ui.open(request, state.cached_topics, ui.render, restore, function(candidate)
        local entry = state.states[source_slot]
        if not entry or entry.stale or entry.state ~= "idle" or entry.session ~= candidate.source.session
            or entry.agent ~= candidate.source.harness then
            return nil, "Source session is no longer reported idle; capture was not started"
        end
        candidate.source.status, candidate.source.reported = "idle", true
        return capture.validate(candidate)
    end)
end

local function open_capture_for(kind, id, focus)
    local request = M.selected_capture_request(kind)
    if not request then return end
    local term = state.terminals[state.selected]
    request.topic_id = id or (term and term.topic_id) or request.topic_id
    request.focus = focus
    M.open_capture_dialog(request)
end

function M.distill(id, focus)
    open_capture_for("note", id, focus)
end

function M.brief(id, focus)
    open_capture_for("brief", id, focus)
end

local function send_topic_prompt(id, prompt, request)
    local term, entry = state.terminals[state.selected], state.states[state.selected]
    if not entry or entry.stale or entry.session == "none" or entry.session == "unknown" then
        vim.notify("Selected slot has no reported running agent session", vim.log.levels.WARN)
        return false
    end
    if term and term.topic_id and term.topic_id ~= id then
        vim.notify("Selected slot is attached to a different topic: " .. term.topic_id, vim.log.levels.WARN)
        return false
    end
    return terminal.send_to_selected(prompt, request)
end

function M.consolidate(id)
    local cfg = config.get()
    local function send(topic_id)
        local topic = topic_source.get(topic_id)
        if not topic then vim.notify("Topic not found: " .. tostring(topic_id), vim.log.levels.WARN); return end
        local brief_limit = topic_source.brief_max_lines()
        local prompt = fill_prompt(
            type(cfg.topics.prompts) == "table" and cfg.topics.prompts.consolidate or prompts.consolidate_default(),
            {
                title = topic.title,
                notes_path = topic.dir .. "/notes",
                brief_path = topic.dir .. "/brief.md",
                proposal_path = topic.dir .. "/brief.proposed.md",
                brief_guidance = prompts.brief_guidance(brief_limit),
                brief_max_lines = brief_limit,
            }
        )
        if send_topic_prompt(topic_id, prompt,
            "Please consolidate the topic notes using the pasted instructions. ") then
            topic_source.begin_consolidation(topic_id)
            vim.notify("Consolidation prompt is pasted; press Enter to send it", vim.log.levels.INFO)
            return true
        end
        return false
    end
    if id then return send(id) end
    local term = state.terminals[state.selected]
    if term and term.topic_id then return send(term.topic_id) end
    choose_topic(send)
end

function M.accept_brief_proposal(id)
    local topic = topic_source.get(id)
    local proposal = topic and (topic.dir .. "/brief.proposed.md")
    if proposal then
        local expected = canonical_path(proposal)
        for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
            if vim.api.nvim_buf_is_loaded(buffer)
                and canonical_path(vim.api.nvim_buf_get_name(buffer)) == expected
                and vim.bo[buffer].modified then
                local saved, save_error = pcall(vim.api.nvim_buf_call, buffer, function() vim.cmd("write") end)
                if not saved then return nil, tostring(save_error) end
            end
        end
    end
    local ok, err = topic_source.accept_proposal(id)
    if not ok then return nil, err end
    local job = capture.current()
    if job and job.state == "complete" and job.request.kind == "brief" and job.request.topic_id == id then
        capture.dismiss()
    end
    vim.notify("Accepted topic brief proposal", vim.log.levels.INFO)
    if err then vim.notify(err, vim.log.levels.INFO) end
    state.refresh_topics()
    ui.render()
    local brief = topic_source.brief_path(id)
    if brief then
        local expected = canonical_path(brief)
        for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
            if vim.api.nvim_buf_is_loaded(buffer)
                and canonical_path(vim.api.nvim_buf_get_name(buffer)) == expected then
                pcall(vim.api.nvim_buf_call, buffer, function() vim.cmd("edit!") end)
            end
        end
        ui.edit_in_editor(brief)
    end
    return true, err
end

function M.review_consolidation(id)
    local brief, err = topic_source.brief_path(id)
    if not brief then vim.notify(err, vim.log.levels.WARN); return end
    local proposal = brief:gsub("brief%.md$", "brief.proposed.md")
    if vim.fn.filereadable(proposal) ~= 1 then
        vim.notify("No brief.proposed.md exists for " .. id, vim.log.levels.WARN)
        return
    end
    ui.edit_in_editor(brief)
    vim.cmd("diffthis")
    vim.cmd("vsplit " .. vim.fn.fnameescape(proposal))
    vim.cmd("diffthis")
    vim.notify("Review the diff, then run :AgentDashboard consolidate accept " .. id
        .. " or :AgentDashboard consolidate reject " .. id, vim.log.levels.INFO)
end

function M.browse_skills()
    local cfg = config.get()
    local cwd = vim.fn.getcwd()
    local roots = {
        vim.fn.expand("~/.claude/skills"),
        platform.join(cwd, ".claude", "skills"),
        platform.join(platform.antigravity_config_dir(cfg), "skills"),
        platform.join(cwd, ".agents", "skills"),
        platform.join(cwd, ".agent", "skills"),
    }
    local files, seen = {}, {}
    for _, root in ipairs(roots) do
        for _, path in ipairs(vim.fn.globpath(root, "*/SKILL.md", false, true)) do
            local key = platform.path_key(path)
            if not seen[key] then seen[key] = true; files[#files + 1] = path end
        end
    end
    table.sort(files)
    if #files == 0 then vim.notify("No agent skills found", vim.log.levels.INFO); return end
    vim.ui.select(files, {
        prompt = "Skills",
        format_item = function(path)
            return vim.fn.fnamemodify(vim.fn.fnamemodify(path, ":h"), ":t") .. " — " .. path
        end,
    }, function(path)
        if path then ui.edit_in_editor(path) end
    end)
end

-- Lets the user choose one code block from a slot's recent replies. Without
-- opts.on_choice the block is copied to the default register.
function M.pick_block(opts)
    opts = opts or {}
    local found, err = blocks.list(opts.slot, opts)
    if not found then
        vim.notify(err, vim.log.levels.WARN)
        return
    end
    if #found == 0 then
        vim.notify("No code blocks in this session's recent replies", vim.log.levels.INFO)
        return
    end
    local on_choice = opts.on_choice or function(block)
        local register = vim.v.register ~= "" and vim.v.register or '"'
        vim.fn.setreg(register, block.text)
        local count = select(2, block.text:gsub("\n", "")) + 1
        vim.notify("Copied " .. count .. " line" .. (count == 1 and "" or "s") .. " to register " .. register)
    end
    vim.ui.select(found, {
        prompt = "Code block",
        format_item = function(block)
            local first = vim.trim(block.text:match("^[^\n]*"))
            local count = select(2, block.text:gsub("\n", "")) + 1
            local lang = block.lang ~= "" and ("[" .. block.lang .. "] ") or ""
            return lang .. first .. (count > 1 and ("  (+" .. (count - 1) .. " lines)") or "")
        end,
    }, function(block)
        if block then on_choice(block) end
    end)
end

local function handle_topic_command(args)
    local action, id = args[2], args[3]
    if action == "new" then
        if not id then vim.notify("Usage: AgentDashboard topic new <id>", vim.log.levels.WARN); return end
        local topic, err = topic_source.create(id)
        if not topic then vim.notify(err, vim.log.levels.WARN); return end
        state.refresh_topics()
        ui.render()
        M.open_topic(id)
    elseif action == "open" then
        if id then M.open_topic(id) else choose_topic(M.open_topic) end
    elseif action == "list" then
        choose_topic(M.open_topic)
    elseif action == "attach" then
        if not id then vim.notify("Usage: AgentDashboard topic attach <id>", vim.log.levels.WARN); return end
        local ok, err = M.attach_topic(state.selected_index(), id)
        if not ok then vim.notify(err, vim.log.levels.WARN) end
    elseif action == "detach" then
        local ok, err = M.attach_topic(state.selected_index(), nil)
        if not ok then vim.notify(err, vim.log.levels.WARN) end
    elseif action == "export-skill" then
        if not id then
            vim.notify("Usage: AgentDashboard topic export-skill <id> [claude|antigravity]", vim.log.levels.WARN)
            return
        end
        local path, err = topic_source.export_skill(id, args[4])
        vim.notify(path or err, path and vim.log.levels.INFO or vim.log.levels.ERROR)
    else
        vim.notify("Usage: AgentDashboard topic [new|open|list|attach|detach|export-skill]", vim.log.levels.WARN)
    end
end

local function prompt_arguments(args, offset)
    local id = args[offset]
    if id == "--" then id = nil end
    return id, table.concat(args, " ", offset + 1)
end

local function handle_consolidate_command(args, brief_mode)
    local action, id = args[2], args[3]
    local generate = brief_mode and M.brief or M.consolidate
    if action == "topic" then
        if brief_mode then generate(prompt_arguments(args, 3)) else generate(id) end
    elseif action == "accept" or action == "reject" then
        if not id then
            local term = state.terminals[state.selected]
            id = term and term.topic_id
        end
        if not id then vim.notify("Specify a topic id", vim.log.levels.WARN); return end
        if action == "accept" then
            local ok, err = M.accept_brief_proposal(id)
            if not ok then vim.notify(err, vim.log.levels.ERROR) end
            return
        end
        local ok, err = topic_source.reject_proposal(id)
        if not ok then
            vim.notify(err, vim.log.levels.ERROR)
        else
            vim.notify("Rejected topic brief proposal", vim.log.levels.INFO)
            if err then vim.notify(err, vim.log.levels.INFO) end
            state.refresh_topics()
            ui.render()
        end
    elseif action == "review" then
        if not id then
            local term = state.terminals[state.selected]
            id = term and term.topic_id
        end
        if id then M.review_consolidation(id) else choose_topic(M.review_consolidation) end
    else
        if brief_mode then generate(prompt_arguments(args, 2)) else generate(action) end
    end
end

function M.complete(arg_lead, cmd_line)
    local before = cmd_line:sub(1, #cmd_line - #arg_lead)
    local tokens = vim.split(vim.trim(before), "%s+", { trimempty = true })
    local sub = tokens[2]
    local candidates = {}
    local function topic_ids()
        local ids = {}
        for _, topic in ipairs(topic_source.list()) do ids[#ids + 1] = topic.id end
        return ids
    end
    if #tokens <= 1 then
        candidates = {
            "toggle", "open", "add", "restore", "send", "blocks", "topic",
            "note", "distill", "brief", "consolidate", "skills", "hooks",
        }
    elseif #tokens == 2 then
        if sub == "send" then
            candidates = { "selection", "file", "location" }
        elseif sub == "hooks" then
            candidates = { "claude", "antigravity", "antigravity-settings" }
        elseif sub == "topic" then
            candidates = { "new", "open", "list", "attach", "detach", "export-skill" }
        elseif sub == "open" or sub == "blocks" then
            for i = 1, math.max(1, #state.slots) do candidates[#candidates + 1] = tostring(i) end
        elseif sub == "note" or sub == "distill" then
            candidates = topic_ids()
        elseif sub == "brief" or sub == "consolidate" then
            candidates = vim.list_extend({ "review", "accept", "reject", "topic" }, topic_ids())
        end
    elseif #tokens == 3 then
        local action = tokens[3]
        if sub == "topic" and (action == "open" or action == "attach" or action == "export-skill") then
            candidates = topic_ids()
        elseif (sub == "brief" or sub == "consolidate")
            and (action == "review" or action == "accept" or action == "reject" or action == "topic") then
            candidates = topic_ids()
        end
    elseif #tokens == 4 and sub == "topic" and tokens[3] == "export-skill" then
        candidates = { "claude", "antigravity" }
    end
    local filtered = {}
    for _, item in ipairs(candidates) do
        if vim.startswith(item, arg_lead) then filtered[#filtered + 1] = item end
    end
    return filtered
end

function M.register()
    vim.api.nvim_create_user_command("AgentDashboard", function(command)
        local args = vim.split(command.args, "%s+", { trimempty = true })
        local action = args[1] or "toggle"
        if action == "toggle" then
            ui.toggle()
        elseif action == "open" then
            local index = tonumber(args[2])
            if not index or index < 1 then
                vim.notify("Usage: AgentDashboard open N", vim.log.levels.WARN)
            else
                terminal.toggle_slot(index)
            end
        elseif action == "add" then
            terminal.add_slot()
        elseif action == "restore" then
            local added = terminal.restore()
            vim.notify(added > 0 and ("Restored " .. added .. " agent slot" .. (added == 1 and "" or "s"))
                or "No saved agent slots for this project", vim.log.levels.INFO)
        elseif action == "send" then
            local line_range = command.range > 0 and { command.line1, command.line2 } or nil
            terminal.send_context(args[2] or "selection", line_range)
        elseif action == "topic" then
            handle_topic_command(args)
        elseif action == "note" then
            local line_range = command.range > 0 and { command.line1, command.line2 } or nil
            M.note(args[2], line_range)
        elseif action == "distill" then
            M.distill(prompt_arguments(args, 2))
        elseif action == "brief" then
            handle_consolidate_command(args, true)
        elseif action == "consolidate" then
            handle_consolidate_command(args)
        elseif action == "blocks" then
            local index = args[2] and tonumber(args[2])
            if args[2] and not (index and state.slots[index]) then
                vim.notify("Usage: AgentDashboard blocks [N]", vim.log.levels.WARN)
            else
                M.pick_block({ slot = index and state.slots[index] or nil })
            end
        elseif action == "skills" then
            M.browse_skills()
        elseif action == "hooks" then
            local output, err = harnesses.hooks(args[2])
            if output then vim.api.nvim_echo({ { output } }, true, {})
            else vim.notify(err, vim.log.levels.WARN) end
        else
            vim.notify(
                "Usage: AgentDashboard [toggle|open N|add|restore|send|blocks [N]|topic|note|distill|brief|consolidate|skills|hooks]",
                vim.log.levels.WARN
            )
        end
    end, {
        nargs = "*",
        range = true,
        complete = M.complete,
        desc = "Control the agent dashboard",
    })
end

return M
