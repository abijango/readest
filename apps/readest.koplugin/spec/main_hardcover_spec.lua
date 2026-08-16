require("spec_helper")
local stubs = require("spec.koreader_stubs")

local UIManagerStub = stubs.UIManager
local ReadestSync = require("main")

local function makePlugin(opts)
    local plugin = setmetatable({
        settings = {
            auto_sync = opts.auto_sync,
            access_token = opts.access_token,
            hardcover_enabled = opts.hardcover_enabled,
            hardcover_token = opts.hardcover_token,
            hardcover_auto = opts.hardcover_auto,
        },
        ui = { document = opts.document or {} },
        calls = {},
    }, { __index = ReadestSync })
    plugin.pushBookConfig = function(self, interactive)
        table.insert(self.calls, { method = "pushBookConfig", interactive = interactive })
    end
    plugin.pushHardcoverProgress = function(self, interactive)
        table.insert(self.calls, { method = "pushHardcoverProgress", interactive = interactive })
    end
    plugin.pushBookNotes = function() end
    plugin.pushBookStats = function() end
    plugin.pushOpenBook = function() end
    return plugin
end

local function called(plugin, method)
    for _, c in ipairs(plugin.calls) do
        if c.method == method then return c end
    end
    return nil
end

describe("ReadestSync Hardcover auto-push", function()
    before_each(function() stubs.reset() end)

    it("schedules a Hardcover push on page turn when Hardcover auto sync is on", function()
        local plugin = makePlugin({
            hardcover_enabled = true,
            hardcover_token = "tok",
            hardcover_auto = true,
        })
        plugin:onPageUpdate(12)
        assert.are.equal(1, #UIManagerStub._scheduled)
        UIManagerStub._scheduled[1].fn()
        assert.truthy(called(plugin, "pushHardcoverProgress"))
        assert.is_false(called(plugin, "pushHardcoverProgress").interactive)
        assert.is_nil(called(plugin, "pushBookConfig"))
    end)

    it("still pushes Readest progress when both autosyncs are on", function()
        local plugin = makePlugin({
            auto_sync = true,
            access_token = "tok",
            hardcover_enabled = true,
            hardcover_token = "tok",
            hardcover_auto = true,
        })
        plugin:onPageUpdate(12)
        UIManagerStub._scheduled[1].fn()
        assert.truthy(called(plugin, "pushBookConfig"))
        assert.truthy(called(plugin, "pushHardcoverProgress"))
    end)

    it("does not schedule Hardcover work without a token", function()
        local plugin = makePlugin({
            hardcover_enabled = true,
            hardcover_auto = true,
        })
        plugin:onPageUpdate(12)
        assert.are.equal(0, #UIManagerStub._scheduled)
    end)

    it("pushes Hardcover on book close even when Readest auto sync is off", function()
        local plugin = makePlugin({
            auto_sync = false,
            hardcover_enabled = true,
            hardcover_token = "tok",
            hardcover_auto = true,
        })
        plugin:onCloseDocument()
        assert.truthy(called(plugin, "pushHardcoverProgress"))
        assert.is_nil(called(plugin, "pushBookConfig"))
    end)
end)
