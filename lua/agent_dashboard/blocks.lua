-- Fenced code blocks from an agent's recent replies. They are read from the
-- session transcript on disk, not from the terminal screen, so long lines are
-- not wrapped and the agent's interface (borders, bullets, indents) is absent.
local M = {}
local fs = require("agent_dashboard.fs")
local platform = require("agent_dashboard.platform")
local state = require("agent_dashboard.state")

-- Recent replies live at the end of a transcript; reading only the tail keeps
-- long sessions fast.
local TAIL_BYTES = 2 * 1024 * 1024
local DEFAULT_LIMIT = 30

-- Returns the fenced code blocks of a Markdown text in document order, as
-- { lang = string, text = string }. An unclosed fence runs to the end.
function M.extract(text)
    local blocks = {}
    if type(text) ~= "string" then return blocks end
    local fence, indent, lang, body
    local function finish()
        local code = table.concat(body, "\n")
        if code:match("%S") then blocks[#blocks + 1] = { lang = lang, text = code } end
        fence, body = nil, nil
    end
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        line = line:gsub("\r$", "")
        if not fence then
            local spaces, marks, info = line:match("^( *)(```+)%s*([^`]*)$")
            if not marks then spaces, marks, info = line:match("^( *)(~~~+)%s*(.*)$") end
            if marks and #spaces <= 3 then
                fence, indent, body = marks, #spaces, {}
                lang = vim.trim(info):match("^([^%s{]+)") or ""
            end
        else
            local spaces, marks = line:match("^( *)([`~]+)%s*$")
            if marks and #spaces <= 3 and marks:sub(1, 1) == fence:sub(1, 1) and #marks >= #fence then
                finish()
            else
                -- Content keeps its own indentation relative to the fence.
                local leading = #line:match("^ *")
                body[#body + 1] = line:sub(math.min(leading, indent) + 1)
            end
        end
    end
    if fence then finish() end
    return blocks
end

local readers = {}

-- Claude Code writes one JSON record per message part; reply text is in the
-- "text" parts of assistant records. Sub-agent records are skipped.
function readers.claude(session, opts)
    local claude = require("agent_dashboard.sessions.claude")
    local path, err = claude.transcript_path(session.id, session.project, opts)
    if not path then return nil, err end
    local data = fs.read_tail(path, TAIL_BYTES)
    if not data then return nil, "Could not read " .. path end
    local replies = {}
    for line in data:gmatch("[^\n]+") do
        if line:find('"assistant"', 1, true) then
            local ok, record = pcall(vim.json.decode, line)
            if ok and type(record) == "table" and record.type == "assistant" and not record.isSidechain
                and type(record.message) == "table" and type(record.message.content) == "table" then
                for _, part in ipairs(record.message.content) do
                    if type(part) == "table" and part.type == "text" and type(part.text) == "string" then
                        replies[#replies + 1] = part.text
                    end
                end
            end
        end
    end
    return replies
end

function readers.antigravity(session, opts)
    local path = platform.join(platform.antigravity_dir(opts), "brain", session.id,
        ".system_generated", "logs", "transcript.jsonl")
    local data = fs.read_tail(path, TAIL_BYTES)
    if not data then return nil, "Antigravity conversation transcript not found" end
    local replies = {}
    for line in data:gmatch("[^\r\n]+") do
        local ok, entry = pcall(vim.json.decode, line)
        if ok and type(entry) == "table" and entry.type == "PLANNER_RESPONSE"
            and type(entry.content) == "string" and entry.content:match("%S") then
            replies[#replies + 1] = entry.content
        end
    end
    return replies
end

-- Returns the session a slot is running, or nil and a reason.
local function slot_session(slot_id)
    local term = state.terminals[slot_id]
    if not term then return nil, "No agent slot " .. tostring(slot_id) end
    local entry = state.states[slot_id]
    local id = term.session_id or (entry and entry.session)
    local harness = term.agent or (entry and entry.agent)
    if not id or id == "none" or not harness then
        return nil, "No session is known for this slot yet; status reports provide it"
    end
    return {
        id = id,
        harness = harness,
        project = (entry and entry.project) or term.cwd or vim.fn.getcwd(),
    }
end

-- Returns code blocks from the slot's latest replies, newest reply first and in
-- document order within a reply: { lang, text, reply } where reply is 1 for
-- the latest reply. opts.limit caps the count (default 30).
function M.list(slot_id, opts)
    opts = opts or {}
    slot_id = slot_id or state.selected
    local session, err = slot_session(slot_id)
    if not session then return nil, err end
    local reader = readers[session.harness]
    if not reader then
        return nil, "Code blocks are not available for " .. tostring(session.harness) .. " sessions"
    end
    local replies, read_err = reader(session, vim.tbl_extend("keep", opts, require("agent_dashboard.config").get()))
    if not replies then return nil, read_err end
    local limit = opts.limit or DEFAULT_LIMIT
    local result = {}
    local reply = 0
    for index = #replies, 1, -1 do
        local found = M.extract(replies[index])
        if #found > 0 then
            reply = reply + 1
            for _, block in ipairs(found) do
                if #result >= limit then return result end
                block.reply = reply
                result[#result + 1] = block
            end
        end
    end
    return result
end

return M
