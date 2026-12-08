-- Capture request editor and compact job controls. Capture execution and result
-- persistence belong to capture.lua; this module never sends data to an agent terminal.
local M = {}
local backend, dialog, review_brief, accept_brief, open_result, validate_retry, create_topic
local opening = false
local diagnostic_windows = {}

-- Interactive fields keep fixed rows; diagnostics retain physical line breaks.
local function single_line(value)
    return (tostring(value):gsub("[\r\n]+", " "))
end
local function buffer_lines(values)
    local lines = {}
    for _, value in ipairs(values) do
        local text = value:gsub("\r\n", "\n"):gsub("\r", "\n")
        for _, line in ipairs(vim.split(text, "\n", { plain = true })) do lines[#lines + 1] = line end
    end
    return lines
end

local function current() return backend and backend.current() end
local function close(restore)
    if not dialog then return end
    local d = dialog
    dialog = nil
    if vim.api.nvim_win_is_valid(d.win) then vim.api.nvim_win_close(d.win, true) end
    if vim.api.nvim_buf_is_valid(d.buf) then vim.api.nvim_buf_delete(d.buf, { force = true }) end
    if restore and d.restore then d.restore() end
end
local function redraw(row)
    if not dialog or not vim.api.nvim_win_is_valid(dialog.win) then return end
    local d, topic = dialog, dialog.topics[dialog.topic_index]
    row = row or vim.api.nvim_win_get_cursor(d.win)[1]
    local focus = dialog.focus
    local lines = {
        " Source: " .. single_line(d.request.source.harness) .. " / " .. single_line(d.request.source.session),
        " Project: " .. single_line(d.request.source.project),
        " Topic:   " .. (topic and (single_line(topic.title or topic.id) .. " [" .. single_line(topic.id) .. "]") or "<choose topic>"),
        " Focus:   " .. single_line(focus ~= "" and focus or "<optional>") .. " [f]",
        " Notes model: " .. single_line(d.models.note or "<harness default>") .. " [m]",
        " Brief model: " .. single_line(d.models.brief or "<harness default>") .. " [M]",
        "", " [n] New topic", " [s] Save findings", " [b] Propose brief",
    }
    if dialog.error then lines[#lines + 1] = " Error: " .. single_line(dialog.error) end
    lines[#lines + 1] = ""
    lines[#lines + 1] = " Tab/Shift-Tab or j/k navigate · Enter activate · Esc close"
    vim.bo[d.buf].modifiable = true
    vim.api.nvim_buf_set_lines(d.buf, 0, -1, false, lines)
    vim.bo[d.buf].modifiable = false
    vim.api.nvim_win_set_cursor(d.win, { math.min(row, #lines), 0 })
end
local function fail(message)
    dialog.error = tostring(message or "Capture failed")
    redraw()
end
local function submit(kind)
    local d = dialog
    local topic = d.topics[d.topic_index]
    if not topic then return fail("Choose a topic first") end
    local request = vim.deepcopy(d.request)
    request.kind, request.topic_id = kind, topic.id
    request.model = d.models[kind]
    request.focus = d.focus ~= "" and d.focus or nil
    if d.validate then
        local valid, validation_error = d.validate(request)
        if not valid then return fail(validation_error or "Source is no longer eligible for capture") end
    end
    local job, err = backend.start(request)
    if not job then return fail(err) end
    close(true)
    if d.on_change then d.on_change() end
end
function M.setup(api, options)
    backend = api
    options = options or {}
    review_brief, open_result = options.review_brief, options.open_result
    accept_brief = options.accept_brief
    validate_retry = options.validate_retry
    create_topic = options.create_topic
end
function M.open(request, topics, on_change, restore, validate)
    close(false)
    vim.cmd("stopinsert")
    if vim.o.columns < 50 or vim.o.lines < 15 then return nil, "Capture window requires at least 50 columns and 15 lines" end
    local buf = vim.api.nvim_create_buf(false, true)
    local width, height = math.min(72, vim.o.columns - 6), math.min(13, vim.o.lines - 4)
    opening = true
    local win = vim.api.nvim_open_win(buf, true, { relative = "editor", style = "minimal", border = "rounded",
        title = " Capture from selected agent ", title_pos = "center", width = width, height = height,
        row = math.max(0, math.floor((vim.o.lines - height) / 2)), col = math.max(0, math.floor((vim.o.columns - width) / 2)) })
    opening = false
    vim.bo[buf].buftype, vim.bo[buf].bufhidden, vim.bo[buf].swapfile = "nofile", "wipe", false
    vim.wo[win].cursorline, vim.wo[win].wrap = true, true
    local choices = vim.deepcopy(topics or {})
    local index = 1
    if request.topic_id then for i, t in ipairs(choices) do if t.id == request.topic_id then index = i end end end
    dialog = { buf = buf, win = win, request = vim.deepcopy(request), topics = choices,
        topic_index = #choices > 0 and index or 0, focus = request.focus or "",
        models = {},
        restore = restore, on_change = on_change, validate = validate }
    for _, kind in ipairs({ "note", "brief" }) do
        local candidate = vim.deepcopy(request)
        candidate.kind = kind
        local options, err
        if backend.model_options then options, err = backend.model_options(candidate) end
        dialog.models[kind] = options and options.current or request.model
        if err and kind == request.kind then dialog.error = err end
    end
    if validate and choices[index] then
        local initial = vim.deepcopy(request)
        initial.topic_id = choices[index].id
        initial.model = dialog.models[initial.kind]
        local valid, err = validate(initial)
        if not valid then dialog.error = err end
    end
    local function map(key, fn) vim.keymap.set("n", key, fn, { buffer = buf, nowait = true, silent = true }) end
    local navigable = { 3, 4, 5, 6, 8, 9, 10 }
    local function move(delta)
        local row = vim.api.nvim_win_get_cursor(dialog.win)[1]
        if delta > 0 then
            for _, target in ipairs(navigable) do if target > row then return redraw(target) end end
            redraw(navigable[1])
        else
            for i = #navigable, 1, -1 do if navigable[i] < row then return redraw(navigable[i]) end end
            redraw(navigable[#navigable])
        end
    end
    local function edit_focus()
        local d = dialog
        vim.api.nvim_win_set_cursor(d.win, { 4, 0 })
        vim.ui.input({ prompt = "Capture focus (optional): ", default = d.focus }, function(value)
            if value ~= nil and dialog == d then d.focus = value; redraw(4) end
        end)
    end
    local function new_topic()
        if not create_topic then return fail("Topic creation is unavailable") end
        local d = dialog
        vim.ui.input({ prompt = "New topic ID (lowercase letters, numbers, hyphens): " }, function(id)
            if dialog ~= d or id == nil or vim.trim(id) == "" then return end
            local topic, err = create_topic(vim.trim(id), vim.deepcopy(d.request.source))
            if not topic then return fail(err or "Could not create topic") end
            d.topics[#d.topics + 1] = vim.deepcopy(topic)
            table.sort(d.topics, function(a, b) return a.id < b.id end)
            for i, item in ipairs(d.topics) do if item.id == topic.id then d.topic_index = i end end
            d.error = nil
            redraw(3)
            if d.on_change then d.on_change() end
        end)
    end
    local function choose_model(kind)
        local d = dialog
        local candidate = vim.deepcopy(d.request)
        candidate.kind = kind
        local options = backend.model_options and backend.model_options(candidate) or { default = candidate.model, choices = {} }
        local items, seen = {}, {}
        local selected = d.models[kind]
        if selected == nil then
            items[#items + 1] = { label = "Use configured default (harness default) (selected)" }
        end
        local function add(model)
            if type(model) ~= "string" or seen[model] then return end
            seen[model] = true
            items[#items + 1] = { model = model, label = model .. (model == selected and " (selected)" or "") }
        end
        add(selected)
        for _, model in ipairs(options.choices) do add(model) end
        if selected ~= nil or options.default ~= nil then
            items[#items + 1] = { model = options.default, label = "Use configured default (" .. tostring(options.default or "harness default") .. ")" }
        end
        items[#items + 1] = { custom = true, label = "Enter model ID…" }
        local function apply(model)
            if dialog ~= d then return end
            if backend.validate_model then
                local valid, err = backend.validate_model(d.request.source.harness, model)
                if not valid then return fail(err) end
            end
            d.models[kind], d.error = model, nil
            redraw()
        end
        local label = kind == "note" and "Notes" or "Brief"
        vim.ui.select(items, { prompt = label .. " capture model (" .. d.request.source.harness .. ")",
            format_item = function(item) return item.label end }, function(item)
            if not item or dialog ~= d then return end
            if item.custom then
                vim.ui.input({ prompt = label .. " model ID: ", default = type(selected) == "string" and selected or "" }, function(value)
                    if value ~= nil and dialog == d then apply(vim.trim(value)) end
                end)
            else apply(item.model) end
        end)
    end
    local function activate()
        local d = dialog
        local row = vim.api.nvim_win_get_cursor(d.win)[1]
        if row == 3 then
            if #d.topics == 0 then return fail("No topics available; press n to create one") end
            vim.ui.select(d.topics, { prompt = "Capture destination topic", format_item = function(t) return t.title .. " (" .. t.id .. ")" end }, function(t)
                if t and dialog == d then for i, item in ipairs(d.topics) do if item.id == t.id then d.topic_index = i end end; d.error = nil; redraw() end
            end)
        elseif row == 4 then edit_focus()
        elseif row == 5 then choose_model("note")
        elseif row == 6 then choose_model("brief")
        elseif row == 8 then new_topic()
        elseif row == 9 then submit("note")
        elseif row == 10 then submit("brief") end
    end
    map("<Tab>", function() move(1) end); map("<S-Tab>", function() move(-1) end)
    map("j", function() move(1) end); map("k", function() move(-1) end)
    map("<CR>", activate); map("<Space>", activate)
    map("f", edit_focus)
    map("n", new_topic)
    map("m", function() choose_model("note") end); map("M", function() choose_model("brief") end)
    map("s", function() submit("note") end); map("b", function() submit("brief") end)
    map("<Esc>", function() close(true) end); map("q", function() close(true) end)
    redraw(3)
    return win, buf
end
function M.action(action, on_change)
    local job = current()
    if not job then return false, "No capture result" end
    if action == "accept" then
        if job.state ~= "complete" or not job.request or job.request.kind ~= "brief" then
            return false, "No completed brief proposal to accept"
        end
        if not accept_brief then return false, "Brief acceptance is unavailable" end
        local ok, err = accept_brief(job.request.topic_id)
        if ok and on_change then on_change() end
        return ok, err
    elseif action == "error" then
        local buf = vim.api.nvim_create_buf(false, true)
        vim.bo[buf].buftype, vim.bo[buf].bufhidden, vim.bo[buf].swapfile = "nofile", "wipe", false
        local source = job.request and job.request.source or {}
        local lines = { "Capture diagnostics", "", "State: " .. tostring(job.state),
            "Source: " .. tostring(source.harness) .. " / " .. tostring(source.session),
            "Model: " .. tostring(job.request and job.request.model or "harness default"),
            "Save error: " .. tostring(job.error or "none"),
            "Helper cleanup error: " .. tostring(job.cleanup_error or "none"),
            "Saved path: " .. tostring(job.path or "none"),
            "Recovery path: " .. tostring(job.recovery_path or "none"), "", "Press q or Esc to close" }
        lines = buffer_lines(lines)
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines); vim.bo[buf].modifiable = false
        local width, height = math.min(70, vim.o.columns - 6), math.min(#lines, vim.o.lines - 4)
        opening = true
        local win = vim.api.nvim_open_win(buf, true, { relative = "editor", style = "minimal", border = "rounded",
            title = " Capture diagnostics ", width = width, height = height,
            row = math.max(0, math.floor((vim.o.lines - height) / 2)), col = math.max(0, math.floor((vim.o.columns - width) / 2)) })
        diagnostic_windows[win] = true
        opening = false
        vim.api.nvim_create_autocmd("WinClosed", {
            pattern = tostring(win),
            once = true,
            callback = function() diagnostic_windows[win] = nil end,
        })
        local function quit()
            diagnostic_windows[win] = nil
            if vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end
            if vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
        end
        vim.keymap.set("n", "q", quit, { buffer = buf, nowait = true }); vim.keymap.set("n", "<Esc>", quit, { buffer = buf, nowait = true })
        return true
    elseif action == "open" or action == "review" then
        if action == "review" and job.request and job.request.kind == "brief" and review_brief then
            if job.state ~= "complete" and not job.path then
                return false, "Capture has no saved output yet"
            end
            review_brief(job.request.topic_id)
            return true
        end
        local path = job.path or job.recovery_path
        if path then
            if open_result then open_result(path)
            else vim.cmd("edit " .. vim.fn.fnameescape(path)) end
            return true
        end
        return false, "Capture has no saved output yet"
    end
    local method = ({ cancel = "cancel", retry = "retry", dismiss = "dismiss" })[action]
    if not method then return false, "Unknown capture action" end
    if action == "retry" and validate_retry then
        local valid, err = validate_retry(job.request)
        if not valid then return false, err end
    end
    local ok, err = backend[method]()
    if ok and on_change then on_change() end
    return ok, err
end
function M.summary(slot_id, source_open)
    local job = current()
    if not job then return nil end
    local req = job.request or {}; local src = req.source or {}
    local labels = { starting = "Starting capture…", capturing = "Capturing findings…", saving = "Saving result…",
        cleaning = "Cleaning up…", complete = req.kind == "brief" and "Brief proposed" or "Note saved",
        failed = "Capture failed", cancelled = "Capture cancelled" }
    local text = " ↳ " .. (labels[job.state] or tostring(job.state))
    if req.focus and req.focus ~= "" then text = text .. " · " .. single_line(req.focus) end
    if job.cleanup_error then text = text .. " · cleanup pending" end
    if src.slot_id == slot_id then return text end
    if slot_id == nil and not source_open then return " Orphan capture: " .. text .. " · source " .. single_line(src.session) end
end
function M.source_slot() local job = current(); return job and job.request and job.request.source and job.request.source.slot_id end
function M.row_items()
    local job = current(); if not job then return {} end
    if job.state == "capturing" or job.state == "starting" or job.state == "saving" or job.state == "cleaning" then
        return { "cancel" }
    elseif job.state == "failed" then return { "error", "open", "retry", "dismiss" }
    elseif job.state == "complete" then
        local result = { job.request.kind == "brief" and "review" or "open" }
        if job.request.kind == "brief" then result[#result + 1] = "accept" end
        if job.cleanup_error then result[#result + 1] = "error" end
        result[#result + 1] = "dismiss"
        return result
    elseif job.state == "cancelled" then
        return job.cleanup_error and { "error", "retry", "dismiss" } or { "retry", "dismiss" }
    end
    return {}
end
function M._dialog() return dialog end
function M.owns_window(win)
    return opening or (dialog and dialog.win == win) or diagnostic_windows[win] == true
end
return M
