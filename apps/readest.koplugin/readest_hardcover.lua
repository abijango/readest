local logger = require("logger")
local json = require("json")
local ok_i18n, gettext = pcall(require, "readest_i18n")
local _ = ok_i18n and gettext or function(s) return s end

-- Progress-only Hardcover push for the KOReader plugin. Mirrors the Readest
-- app client (HardcoverClient.pushProgress): ISBN lookup, prefer the user's
-- existing edition, scale local page/total onto Hardcover pages, update the
-- active read. Notes/journals are out of scope for v1.
-- See https://github.com/readest/readest/issues/5743

local Hardcover = {}

local ENDPOINT = "https://api.hardcover.app/v1/graphql"
local USER_AGENT = "Readest-KOReader-plugin"

local QUERY_GET_USER_ID = [[
query GetUserId {
  me { id username }
}
]]

local QUERY_GET_EDITION = [[
query GetEdition($isbn: [String!]!, $user_id: Int!) {
  editions(
    where: { _or: [ { asin: { _in: $isbn } }, { isbn_10: { _in: $isbn } }, { isbn_13: { _in: $isbn } } ] }
    limit: 1
  ) {
    id
    pages
    reading_format_id
    book {
      id
      pages
      user_books(where: { user_id: { _eq: $user_id } }) {
        id
        status_id
        edition { id pages reading_format_id }
        user_book_reads(
          where: { finished_at: { _is_null: true } }
          order_by: { started_at: desc }
          limit: 1
        ) {
          id
          started_at
          edition { id pages reading_format_id }
        }
      }
    }
  }
}
]]

local QUERY_SEARCH_BOOK = [[
query SearchBook($query: String!) {
  search(query: $query, query_type: "Book", per_page: 1) { results }
}
]]

local QUERY_GET_BOOK_USER_DATA = [[
query GetBookUserData($book_id: Int!, $user_id: Int!) {
  editions(where: { book_id: { _eq: $book_id } }, limit: 1) {
    book {
      id
      pages
      user_books(where: { user_id: { _eq: $user_id } }) {
        id
        status_id
        edition { id pages reading_format_id }
        user_book_reads(
          where: { finished_at: { _is_null: true } }
          order_by: { started_at: desc }
          limit: 1
        ) {
          id
          started_at
          edition { id pages reading_format_id }
        }
      }
    }
  }
}
]]

local MUTATION_INSERT_USER_BOOK = [[
mutation InsertUserBook($object: UserBookCreateInput!) {
  insert_user_book(object: $object) {
    error
    user_book {
      id
      user_book_reads(
        where: { finished_at: { _is_null: true } }
        order_by: { started_at: desc }
        limit: 1
      ) { id started_at }
    }
  }
}
]]

local MUTATION_UPDATE_USER_BOOK = [[
mutation UpdateUserBook($user_book_id: Int!, $object: UserBookUpdateInput!) {
  update_user_book(id: $user_book_id, object: $object) {
    id
    error
    user_book {
      user_book_reads(
        where: { finished_at: { _is_null: true } }
        order_by: { started_at: desc }
        limit: 1
      ) { id started_at }
    }
  }
}
]]

local MUTATION_INSERT_READ = [[
mutation InsertRead($user_book_id: Int!, $edition_id: Int, $progress_pages: Int!, $started_at: date!) {
  insert_user_book_read(
    user_book_id: $user_book_id
    user_book_read: {
      edition_id: $edition_id
      progress_pages: $progress_pages
      started_at: $started_at
    }
  ) { id error }
}
]]

local MUTATION_UPDATE_READ = [[
mutation UpdateRead($id: Int!, $progress_pages: Int!, $edition_id: Int, $started_at: date!) {
  update_user_book_read(
    id: $id
    object: {
      edition_id: $edition_id
      started_at: $started_at
      progress_pages: $progress_pages
    }
  ) { id error }
}
]]

local function trim(s)
    if not s then return "" end
    return (tostring(s):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function bearer(token)
    token = trim(token)
    if token:sub(1, 7):lower() == "bearer " then
        return token
    end
    return "Bearer " .. token
end

local function round(n)
    if n >= 0 then
        return math.floor(n + 0.5)
    end
    return math.ceil(n - 0.5)
end

function Hardcover.normalizeIsbn(value)
    if not value then return nil end
    local s = tostring(value):gsub("[%- ]", "")
    if s:match("^urn:") then
        s = s:match("([^:]+)$") or s
    elseif s:find(":") then
        s = s:match("^[^:]+:(.+)$") or s
        s = s:gsub("[%- ]", "")
    end
    if s:match("^%d%d%d%d%d%d%d%d%d%d%d%d%d$") then
        return s
    end
    if s:match("^%d%d%d%d%d%d%d%d%d[%dXx]$") then
        return s:upper()
    end
    return nil
end

-- isbn_field: doc_props.isbn; identifiers: newline-separated string or list.
function Hardcover.extractIsbn(isbn_field, identifiers)
    local direct = Hardcover.normalizeIsbn(isbn_field)
    if direct then return direct end

    local list = {}
    if type(identifiers) == "table" then
        for _, item in ipairs(identifiers) do
            if type(item) == "string" then
                list[#list + 1] = item
            elseif type(item) == "table" and item.value then
                list[#list + 1] = tostring(item.value)
            end
        end
    elseif type(identifiers) == "string" and identifiers ~= "" then
        for line in (identifiers .. "\n"):gmatch("(.-)\n") do
            if line ~= "" then
                list[#list + 1] = line
            end
        end
    end

    for _, raw in ipairs(list) do
        local lower = raw:lower()
        if lower:find("isbn", 1, true) or Hardcover.normalizeIsbn(raw) then
            local normalized = Hardcover.normalizeIsbn(raw)
            if normalized then return normalized end
        end
    end
    return nil
end

-- Scale KOReader page/total onto the Hardcover edition page count.
-- Same formula as HardcoverClient.getHardcoverProgressPages.
function Hardcover.scaleProgressPages(current, total, hardcover_pages)
    current = tonumber(current) or 0
    total = tonumber(total) or 0
    hardcover_pages = tonumber(hardcover_pages) or 0
    if total <= 0 or hardcover_pages <= 0 then
        return nil
    end
    if current < 0 then current = 0 end
    if current > total then current = total end
    if current <= 0 then
        return 0
    end
    local scaled = round((current / total) * hardcover_pages)
    if scaled < 1 then scaled = 1 end
    if scaled > hardcover_pages then scaled = hardcover_pages end
    return scaled
end

-- reading_format_id 2 is audiobook; skip those when choosing an edition.
function Hardcover.isReadableEdition(edition)
    return type(edition) == "table"
        and edition.id ~= nil
        and edition.reading_format_id ~= 2
end

-- Prefer the user's existing Hardcover edition (the one on their account),
-- then the ISBN-matched edition. Never fall back to book_id as edition_id
-- (#4792).
function Hardcover.selectEdition(isbn_edition, user_book)
    local active = user_book
        and user_book.user_book_reads
        and user_book.user_book_reads[1]
    if Hardcover.isReadableEdition(active and active.edition) then
        return active.edition
    end
    if Hardcover.isReadableEdition(user_book and user_book.edition) then
        return user_book.edition
    end
    if Hardcover.isReadableEdition(isbn_edition) then
        return isbn_edition
    end
    return nil
end

-- Prefer the plugin folder (next to main.lua) so the token file is easy to
-- keep with the sideloaded plugin. On Kobo:
--   .adds/koreader/plugins/readest.koplugin/hardcover_config.lua
-- The filename cannot be readest_hardcover.lua — that is this module.
-- KOReader's settings dir is still checked as a fallback.
Hardcover.CONFIG_LUA = "hardcover_config.lua"
Hardcover.CONFIG_TXT = "hardcover_token.txt"

local MODULE_DIR = (function()
    local info = debug.getinfo(1, "S")
    local source = info and info.source
    if source and source:sub(1, 1) == "@" then
        source = source:sub(2)
    end
    local dir = source and source:match("(.*/)")
    if dir then
        return dir:gsub("/$", "")
    end
    return nil
end)()

function Hardcover.pluginDir()
    if Hardcover._plugin_dir then return Hardcover._plugin_dir end
    return MODULE_DIR
end

function Hardcover.settingsDir()
    if Hardcover._settings_dir then return Hardcover._settings_dir end
    local ok, DataStorage = pcall(require, "datastorage")
    if not ok or not DataStorage or not DataStorage.getSettingsDir then
        return nil
    end
    return DataStorage:getSettingsDir()
end

function Hardcover.configDir()
    return Hardcover.pluginDir()
end

function Hardcover.configLuaPath()
    local dir = Hardcover.pluginDir()
    return dir and (dir .. "/" .. Hardcover.CONFIG_LUA) or nil
end

function Hardcover.configTxtPath()
    local dir = Hardcover.pluginDir()
    return dir and (dir .. "/" .. Hardcover.CONFIG_TXT) or nil
end

function Hardcover.configDirs()
    local dirs, seen = {}, {}
    for _, dir in ipairs({ Hardcover.pluginDir(), Hardcover.settingsDir() }) do
        if dir and dir ~= "" and not seen[dir] then
            seen[dir] = true
            dirs[#dirs + 1] = dir
        end
    end
    return dirs
end

local function readFile(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local body = f:read("*a")
    f:close()
    return body
end

local function usableToken(raw)
    local token = trim(raw)
    token = token:gsub("^\239\187\191", "")
    token = trim(token)
    if #token >= 2 then
        local first, last = token:sub(1, 1), token:sub(-1)
        if (first == '"' and last == '"') or (first == "'" and last == "'") then
            token = trim(token:sub(2, -2))
        end
    end
    if token == "" then return nil end
    if token:find("PASTE_YOUR", 1, true) then return nil end
    return token
end

local function loadFromDir(dir, lua_name, txt_name)
    local lua_path = dir .. "/" .. lua_name
    local body = readFile(lua_path)
    if body and trim(body) ~= "" then
        local ok, conf = pcall(dofile, lua_path)
        if ok and type(conf) == "table" then
            local token = usableToken(conf.token or conf.access_token)
            if token then
                local auto = conf.auto
                if auto == nil then auto = conf.hardcover_auto end
                if auto == nil then auto = true end
                return { token = token, auto = auto and true or false }
            end
        elseif trim(body) ~= "" then
            logger.warn("Hardcover: could not load", lua_path, conf)
        end
    end

    local token = usableToken(readFile(dir .. "/" .. txt_name))
    if token then
        return { token = token, auto = true }
    end
    return nil
end

-- File config wins over leftover plugin-menu settings. Lua form:
--   return { token = "…", auto = true }
-- Plain-text form: the token alone in hardcover_token.txt
-- Plugin folder is checked first, then KOReader's settings dir (including
-- the hardcover-2 filenames readest_hardcover.lua / .txt).
function Hardcover.loadFileConfig()
    local plugin = Hardcover.pluginDir()
    if plugin then
        local conf = loadFromDir(plugin, Hardcover.CONFIG_LUA, Hardcover.CONFIG_TXT)
        if conf then return conf end
    end
    local settings = Hardcover.settingsDir()
    if settings and settings ~= plugin then
        local conf = loadFromDir(settings, Hardcover.CONFIG_LUA, Hardcover.CONFIG_TXT)
            or loadFromDir(settings, "readest_hardcover.lua", "readest_hardcover.txt")
        if conf then return conf end
    end
    return nil
end

function Hardcover.resolvedConfig(settings)
    local file = Hardcover.loadFileConfig()
    if file and file.token then
        return file
    end
    settings = settings or {}
    local token = settings.hardcover_enabled and trim(settings.hardcover_token or "") or ""
    if token == "" then
        return { token = nil, auto = false }
    end
    return { token = token, auto = settings.hardcover_auto == true }
end

function Hardcover.isConfigured(settings)
    local conf = Hardcover.resolvedConfig(settings)
    return conf.token ~= nil
end

function Hardcover.isAutoEnabled(settings)
    local conf = Hardcover.resolvedConfig(settings)
    return conf.token ~= nil and conf.auto == true
end

function Hardcover.token(settings)
    return Hardcover.resolvedConfig(settings).token
end

local function firstMe(me)
    if type(me) == "table" and me[1] then
        return me[1]
    end
    return me
end

local function parseSearchHits(raw)
    if type(raw) == "string" then
        local ok, decoded = pcall(json.decode, raw)
        if ok then raw = decoded else return {} end
    end
    if type(raw) == "table" and type(raw.hits) == "table" then
        return raw.hits
    end
    if type(raw) == "table" and raw[1] then
        return raw
    end
    return {}
end

function Hardcover.httpRequest(token, query, variables)
    local http = require("socket.http")
    local ltn12 = require("ltn12")
    local socketutil = require("socketutil")
    local sink = {}
    local body = json.encode({ query = query, variables = variables or {} })
    socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
    local _, code = http.request{
        url = ENDPOINT,
        method = "POST",
        headers = {
            ["content-type"] = "application/json",
            ["content-length"] = tostring(#body),
            ["authorization"] = bearer(token),
            ["user-agent"] = USER_AGENT,
        },
        source = ltn12.source.string(body),
        sink = ltn12.sink.table(sink),
    }
    socketutil:reset_timeout()
    local raw = table.concat(sink)
    if tonumber(code) ~= 200 then
        return nil, "Hardcover API Error: " .. tostring(code)
    end
    local ok, decoded = pcall(json.decode, raw)
    if not ok or type(decoded) ~= "table" then
        return nil, "Hardcover API returned invalid JSON"
    end
    if decoded.errors then
        return nil, "GraphQL Errors: " .. json.encode(decoded.errors)
    end
    return decoded.data
end

function Hardcover.graphql(token, query, variables)
    local fn = Hardcover._request or Hardcover.httpRequest
    return fn(token, query, variables)
end

local function authenticate(token)
    local data, err = Hardcover.graphql(token, QUERY_GET_USER_ID, {})
    if not data then return nil, err end
    local me = firstMe(data.me)
    if not me or not me.id then
        return nil, "Invalid Hardcover token: user ID not found"
    end
    return tonumber(me.id)
end

local function contextFromEdition(edition)
    local user_book = edition.book and edition.book.user_books and edition.book.user_books[1]
    local selected = Hardcover.selectEdition(edition, user_book)
    return {
        edition_id = selected and selected.id or edition.id,
        pages = (selected and selected.pages) or edition.pages,
        book_id = edition.book and edition.book.id,
        book_pages = edition.book and edition.book.pages,
        user_book = user_book,
    }
end

local function searchBookByTitle(token, title, author)
    local q = trim(title .. " " .. (author or ""))
    if q == "" then return nil end
    local data, err = Hardcover.graphql(token, QUERY_SEARCH_BOOK, { query = q })
    if not data then return nil, err end
    local hits = parseSearchHits(data.search and data.search.results)
    local hit = hits[1] or {}
    local document = hit.document or hit
    local book_id = tonumber(hit.id or document.id)
    if not book_id then return nil end
    -- Only a real featured edition id; never substitute the book id (#4792).
    local featured = hit.featured_edition_id or document.featured_edition_id
    local edition_id = featured ~= nil and tonumber(featured) or nil
    local pages = tonumber(hit.pages or document.pages)
    return {
        edition_id = edition_id,
        pages = pages,
        book_id = book_id,
        book_pages = pages,
        user_book = nil,
    }
end

local function fetchBookContext(token, user_id, isbn, title, author)
    if isbn then
        local data, err = Hardcover.graphql(token, QUERY_GET_EDITION, {
            isbn = { isbn },
            user_id = user_id,
        })
        if not data then return nil, err end
        local edition = data.editions and data.editions[1]
        if edition then
            return contextFromEdition(edition)
        end
    end

    if title and title ~= "" then
        local title_ctx, err = searchBookByTitle(token, title, author)
        if not title_ctx then return nil, err end
        local book_result, book_err = Hardcover.graphql(token, QUERY_GET_BOOK_USER_DATA, {
            book_id = title_ctx.book_id,
            user_id = user_id,
        })
        if not book_result then return title_ctx, book_err end
        local book_data = book_result.editions and book_result.editions[1] and book_result.editions[1].book
        if not book_data then return title_ctx end
        local user_book = book_data.user_books and book_data.user_books[1]
        local selected = Hardcover.selectEdition(nil, user_book)
        title_ctx.edition_id = (selected and selected.id) or title_ctx.edition_id
        title_ctx.pages = (selected and selected.pages) or title_ctx.pages
        title_ctx.book_pages = book_data.pages or title_ctx.book_pages
        title_ctx.user_book = user_book
        return title_ctx
    end

    return nil, "no ISBN or title"
end

local function hydrateReads(context, reads)
    if not context.user_book then return end
    context.user_book.user_book_reads = reads or {}
end

local function updateUserBookStatus(token, context, status_id)
    if not context.user_book or context.user_book.status_id == status_id then
        return true
    end
    local data, err = Hardcover.graphql(token, MUTATION_UPDATE_USER_BOOK, {
        user_book_id = context.user_book.id,
        object = { status_id = status_id },
    })
    if not data then return nil, err end
    local payload = data.update_user_book
    if payload and payload.error then
        return nil, payload.error
    end
    context.user_book.status_id = status_id
    hydrateReads(context, payload and payload.user_book and payload.user_book.user_book_reads)
    return true
end

local function ensureBookInLibrary(token, user_id, isbn, title, author)
    local context, err = fetchBookContext(token, user_id, isbn, title, author)
    if not context then return nil, err end
    if context.user_book then return context end

    local object = {
        book_id = context.book_id,
        status_id = 2,
    }
    if context.edition_id ~= nil then
        object.edition_id = context.edition_id
    end
    local data, insert_err = Hardcover.graphql(token, MUTATION_INSERT_USER_BOOK, { object = object })
    if not data then return nil, insert_err end
    local inserted = data.insert_user_book
    if not inserted or not inserted.user_book or not inserted.user_book.id then
        return nil, (inserted and inserted.error) or "no user_book returned"
    end
    context.user_book = {
        id = inserted.user_book.id,
        status_id = 2,
        user_book_reads = inserted.user_book.user_book_reads or {},
    }
    return context
end

local function toast(text, timeout)
    local UIManager = require("ui/uimanager")
    local InfoMessage = require("ui/widget/infomessage")
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout or 2 })
end

local function fail(interactive, err)
    logger.err("Hardcover progress sync failed:", err)
    if interactive then
        toast(_("Hardcover progress sync failed:") .. " " .. tostring(err), 4)
    end
    return false, err
end

function Hardcover.docProgress(ui)
    if not ui or not ui.getCurrentPage or not ui.document or not ui.document.getPageCount then
        return nil, nil
    end
    return ui:getCurrentPage(), ui.document:getPageCount()
end

function Hardcover.docIsbn(ui)
    if not ui or not ui.doc_settings then return nil end
    local doc_props = ui.doc_settings:readSetting("doc_props") or {}
    return Hardcover.extractIsbn(doc_props.isbn, doc_props.identifiers)
end

function Hardcover.docTitleAuthor(ui)
    if not ui or not ui.doc_settings then return nil, nil end
    local doc_props = ui.doc_settings:readSetting("doc_props") or {}
    local title = doc_props.title
    local authors = doc_props.authors
    if type(authors) == "string" then
        authors = authors:gsub("\n", ", ")
    end
    return title, authors
end

-- Push current KOReader progress to Hardcover. interactive=true shows toasts.
function Hardcover.pushProgress(ui, settings, interactive)
    if not Hardcover.isConfigured(settings) then
        if interactive then
            local path = Hardcover.configLuaPath() or Hardcover.CONFIG_LUA
            toast(_("No Hardcover token. Copy hardcover_config.lua to:") .. " " .. path, 4)
        end
        return false, "not configured"
    end

    local current, total = Hardcover.docProgress(ui)
    if not current or not total or total <= 0 then
        if interactive then
            toast(_("Cannot read progress for this book."), 2)
        end
        return false, "no progress"
    end

    local token = Hardcover.token(settings)
    local user_id, auth_err = authenticate(token)
    if not user_id then return fail(interactive, auth_err) end

    local isbn = Hardcover.docIsbn(ui)
    local title, author = Hardcover.docTitleAuthor(ui)
    local context, ctx_err = ensureBookInLibrary(token, user_id, isbn, title, author)
    if not context or not context.user_book then
        return fail(interactive, ctx_err or "book not found on Hardcover")
    end

    local ok_status, status_err = updateUserBookStatus(token, context, 2)
    if not ok_status then return fail(interactive, status_err) end

    local hardcover_total = context.pages or context.book_pages or 0
    local progress_pages = Hardcover.scaleProgressPages(current, total, hardcover_total)
    if progress_pages == nil then
        return fail(interactive, "missing Hardcover page count")
    end

    local percent = (current / total) * 100
    local active = context.user_book.user_book_reads and context.user_book.user_book_reads[1]
    local started_at = (active and active.started_at) or os.date("!%Y-%m-%d")
    local variables = {
        progress_pages = progress_pages,
        started_at = started_at,
    }
    if context.edition_id ~= nil then
        variables.edition_id = context.edition_id
    end

    local data, mut_err
    if active and active.id then
        variables.id = active.id
        data, mut_err = Hardcover.graphql(token, MUTATION_UPDATE_READ, variables)
        if data and data.update_user_book_read and data.update_user_book_read.error then
            mut_err = data.update_user_book_read.error
            data = nil
        end
    else
        variables.user_book_id = context.user_book.id
        data, mut_err = Hardcover.graphql(token, MUTATION_INSERT_READ, variables)
        if data and data.insert_user_book_read and data.insert_user_book_read.error then
            mut_err = data.insert_user_book_read.error
            data = nil
        end
    end
    if not data then return fail(interactive, mut_err) end

    if percent >= 100 then
        updateUserBookStatus(token, context, 3)
    end

    if interactive then
        toast(_("Reading progress synced to Hardcover"), 2)
    end
    return true
end

return Hardcover
