require("spec_helper")

local Hardcover = require("readest_hardcover")

describe("Hardcover.extractIsbn", function()
    it("accepts a 13-digit isbn field", function()
        assert.are.equal("9780316362467", Hardcover.extractIsbn("9780316362467"))
    end)

    it("strips hyphens", function()
        assert.are.equal("9780316362467", Hardcover.extractIsbn("978-0-316-36246-7"))
    end)

    it("reads isbn: prefixes from identifiers", function()
        assert.are.equal(
            "9788075777980",
            Hardcover.extractIsbn(nil, "uuid:abc\nisbn:9788075777980")
        )
    end)

    it("accepts ISBN-10 with X", function()
        assert.are.equal("059382024X", Hardcover.extractIsbn("059382024X"))
    end)

    it("ignores non-isbn identifiers", function()
        assert.is_nil(Hardcover.extractIsbn(nil, "uuid:19e09d64-b1f4-45cd-980d-b3711f644af9"))
    end)
end)

describe("Hardcover.scaleProgressPages", function()
    it("scales local progress onto the Hardcover edition", function()
        -- 73/726 of a 544-page edition → 55 pages (10%)
        assert.are.equal(55, Hardcover.scaleProgressPages(73, 726, 544))
    end)

    it("returns nil when totals are missing", function()
        assert.is_nil(Hardcover.scaleProgressPages(10, 0, 400))
        assert.is_nil(Hardcover.scaleProgressPages(10, 100, 0))
    end)

    it("returns 0 at the start of the book", function()
        assert.are.equal(0, Hardcover.scaleProgressPages(0, 726, 544))
    end)

    it("clamps to the Hardcover page count", function()
        assert.are.equal(544, Hardcover.scaleProgressPages(726, 726, 544))
    end)
end)

describe("Hardcover.selectEdition", function()
    it("prefers the active read edition over the ISBN edition", function()
        local selected = Hardcover.selectEdition(
            { id = 1, pages = 422, reading_format_id = 4 },
            {
                edition = { id = 2, pages = 544, reading_format_id = 1 },
                user_book_reads = {
                    { edition = { id = 2, pages = 544, reading_format_id = 1 } },
                },
            }
        )
        assert.are.equal(2, selected.id)
        assert.are.equal(544, selected.pages)
    end)

    it("skips audiobook editions (reading_format_id 2)", function()
        local selected = Hardcover.selectEdition(
            { id = 9, pages = 400, reading_format_id = 1 },
            { edition = { id = 8, pages = 12, reading_format_id = 2 } }
        )
        assert.are.equal(9, selected.id)
    end)

    it("does not invent an edition from a book id", function()
        assert.is_nil(Hardcover.selectEdition(nil, nil))
    end)
end)

describe("Hardcover.isConfigured", function()
    it("requires enabled plus a token", function()
        assert.is_false(Hardcover.isConfigured({ hardcover_enabled = true }))
        assert.is_false(Hardcover.isConfigured({
            hardcover_enabled = false,
            hardcover_token = "tok",
        }))
        assert.is_true(Hardcover.isConfigured({
            hardcover_enabled = true,
            hardcover_token = "tok",
        }))
    end)

    it("requires auto flag for isAutoEnabled", function()
        assert.is_false(Hardcover.isAutoEnabled({
            hardcover_enabled = true,
            hardcover_token = "tok",
        }))
        assert.is_true(Hardcover.isAutoEnabled({
            hardcover_enabled = true,
            hardcover_token = "tok",
            hardcover_auto = true,
        }))
    end)
end)

describe("Hardcover.pushProgress", function()
    local calls

    local function reply_for(query)
        if query:find("GetUserId", 1, true) then
            return { me = { { id = 7 } } }
        end
        if query:find("GetEdition", 1, true) then
            return {
                editions = {{
                    id = 100,
                    pages = 422,
                    reading_format_id = 4,
                    book = {
                        id = 50,
                        pages = 422,
                        user_books = {{
                            id = 9,
                            status_id = 2,
                            edition = { id = 200, pages = 544, reading_format_id = 1 },
                            user_book_reads = {{
                                id = 3,
                                started_at = "2026-08-14",
                                edition = { id = 200, pages = 544, reading_format_id = 1 },
                            }},
                        }},
                    },
                }},
            }
        end
        if query:find("UpdateRead", 1, true) then
            return { update_user_book_read = { id = 3, error = nil } }
        end
        return {}
    end

    before_each(function()
        calls = {}
        Hardcover._request = function(_token, query, variables)
            calls[#calls + 1] = { query = query, variables = variables }
            return reply_for(query)
        end
    end)

    after_each(function()
        Hardcover._request = nil
    end)

    it("updates the existing read with scaled progress_pages", function()
        local ui = {
            getCurrentPage = function() return 73 end,
            document = { getPageCount = function() return 726 end },
            doc_settings = {
                readSetting = function(_, key)
                    if key == "doc_props" then
                        return { isbn = "9780316362467", title = "Example Book" }
                    end
                end,
            },
        }
        local ok = Hardcover.pushProgress(ui, {
            hardcover_enabled = true,
            hardcover_token = "tok",
        }, false)
        assert.is_true(ok)

        local update
        for _, call in ipairs(calls) do
            if call.query:find("UpdateRead", 1, true) then
                update = call
            end
        end
        assert.is_truthy(update)
        assert.are.equal(3, update.variables.id)
        assert.are.equal(55, update.variables.progress_pages)
        assert.are.equal(200, update.variables.edition_id)
        assert.are.equal("2026-08-14", update.variables.started_at)
    end)
end)
