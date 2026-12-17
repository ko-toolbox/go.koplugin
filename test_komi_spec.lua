-- Komi is a per-game setting (menu: Komi: 6.5, presets plus a custom value)
-- and the final score is the area score plus that komi. The result line has to
-- appear whichever side's pass ends the game -- the computer's included, which
-- used to leave the screen saying "The computer passed."
local DIR = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"

package.path = DIR .. "common/?.lua;" .. DIR .. "?.lua;" .. package.path

describe("Go komi and result", function()
    local saved = {}
    local Screen, Board, Settings, MenuSink

    local function stub()
        return setmetatable({}, {
            __index = function(t, k) local s = stub(); rawset(t, k, s); return s end,
            __call  = function(_, a, b) if b ~= nil then return b end return a end,
        })
    end
    local function stubSearcher(name)
        return function() return stub() end, name
    end

    -- T(_("%1 wins! Black: %2  White: %3"), label, b, w) has to really
    -- substitute, or the result line cannot be checked.
    local function template(s, ...)
        local args = { ... }
        return (tostring(s):gsub("%%(%d+)", function(i)
            local v = args[tonumber(i)]
            return v ~= nil and tostring(v) or ""
        end))
    end

    setup(function()
        for k, v in pairs(package.loaded) do saved[k] = v end
        require("grid_utils")
        for _, name in ipairs{ "menu_helper", "i18n", "grid_widget_base",
                                "ui/uimanager", "board_zoom", "ui/widget/spinwidget" } do
            package.loaded[name] = stub()
        end
        package.loaded["ffi/util"] = { template = template }
        -- Status text lands in self.status (ScreenBase is the stub screen.lua
        -- holds); the menu and the spinner are captured for the komi tests.
        local screen_base = stub()
        screen_base.updateStatus = function(self, msg) self.status = msg end
        screen_base.getRoundOverButtons = function()
            return { { text = "New game", callback = function() end } }
        end
        package.loaded["screen_base"] = screen_base
        package.loaded["menu_helper"].openPickerMenu = function(opts) MenuSink = opts end
        local searchers = package.searchers or package.loaders
        searchers[#searchers + 1] = stubSearcher
        Screen = dofile(DIR .. "screen.lua")
        Board = package.loaded[DIR .. "board"]
    end)

    teardown(function()
        local searchers = package.searchers or package.loaders
        for i = #searchers, 1, -1 do
            if searchers[i] == stubSearcher then table.remove(searchers, i) end
        end
        for k in pairs(package.loaded) do
            if saved[k] == nil then package.loaded[k] = nil end
        end
        for k, v in pairs(saved) do package.loaded[k] = v end
    end)

    local function newScreen(settings)
        settings = settings or { opponent = "ai" }
        Settings = settings
        local scr
        scr = setmetatable({
            plugin = {
                getSetting  = function(_, k, d) if settings[k] == nil then return d end return settings[k] end,
                saveSetting = function(_, k, v) settings[k] = v end,
                saveState   = function() end,
                loadState   = function() return nil end,
            },
            board_widget = { refresh = function() end },
            pending      = {},
            schedule     = function(self, _, fn) self.pending[#self.pending + 1] = fn end,
            cancelScheduled = function(self) self.pending = {} end,
            buildLayout  = function(self) self.board_widget = { refresh = function() end } end,
        }, { __index = function(_, k)
            if Screen[k] ~= nil then return Screen[k] end
            if k == "suggestion" or k == "_suggest_seq" or k == "ai_thinking"
                or k == "status" then return nil end
            return function() end
        end })
        scr.board = Board:new{ komi = scr:getKomiSetting() }
        return scr
    end

    local function runPending(scr)
        local list = scr.pending
        scr.pending = {}
        for _, fn in ipairs(list) do fn() end
    end

    describe("GoBoard", function()
        it("scores with the komi it was given", function()
            local b = Board:new()
            assert.equals(6.5, b.komi)

            b = Board:new{ komi = 0.5 }
            assert.equals(0.5, b.komi)

            b:pass()
            b:pass()
            assert.equals(0.5, b.final_score.white)
        end)

        it("keeps the komi across a new game and a save", function()
            local b = Board:new{ komi = 7.5 }
            b:placeStone(5, 5)
            b:reset("13x13")
            assert.equals(7.5, b.komi)

            local data = b:serialize()
            assert.equals(7.5, data.komi)
            local c = Board:new()
            assert.is_true(c:load(data))
            assert.equals(7.5, c.komi)

            local old = Board:new()          -- a save from before komi existed
            data.komi = nil
            assert.is_true(old:load(data))
            assert.equals(Board.KOMI, old.komi)
        end)

        it("re-scores an ended game when the komi changes", function()
            local b = Board:new{ komi = 6.5 }
            b.grid[5][5] = Board.BLACK
            b:pass()
            b:pass()
            assert.equals("black", b.winner)   -- 81 to 6.5
            assert.equals(6.5, b.final_score.white)

            b:setKomi(100)
            assert.equals("white", b.winner)
            assert.equals(81, b.final_score.black)
            assert.equals(100.5, b.final_score.white)   -- snapped to a half point
        end)
    end)

    describe("GoScreen", function()
        it("shows the score when the computer's pass ends the game", function()
            local scr = newScreen()
            scr.board.turn = "white"
            scr.board.pass_count = 1          -- one pass already: this one ends it
            scr.board.getAIMove = function() return nil end
            scr:maybeRunAI()
            runPending(scr)

            -- The pass opens the scoring phase, and the score is shown from
            -- there on: before this the screen said only that the computer
            -- had passed, with no score anywhere.
            assert.equals("scoring", scr.board.status)
            assert.is_not_nil(scr.status)
            assert.is_truthy(scr.status:find("Black"))
            assert.is_truthy(scr.status:find("6.5"))
            assert.is_nil(scr.status:find("computer passed"))
        end)

        it("labels komi without needless decimals", function()
            local scr = newScreen()
            assert.equals("6.5", scr:_komiLabel())
            assert.equals("7", scr:_komiLabel(7))
            assert.equals("0", scr:_komiLabel(0))
        end)

        it("offers the presets, the current value and a custom entry", function()
            local scr = newScreen{ opponent = "ai", komi = 3 }
            scr:onKomi()
            local ids = {}
            for _, item in ipairs(MenuSink.items) do ids[#ids + 1] = item.id end
            -- 3.5, not 3: the setting is snapped to a half point on the way in.
            assert.same({ 0.5, 5.5, 6.5, 7.5, 3.5, "custom" }, ids)
            assert.equals(3.5, MenuSink.current_id)
        end)

        it("remembers the komi and uses it for the next game", function()
            local scr = newScreen()
            scr:onKomi()
            MenuSink.on_select(7.5)

            assert.equals(7.5, Settings.komi)
            assert.equals(7.5, scr.board.komi)

            scr:onNewGame()
            assert.equals(7.5, scr.board.komi)
        end)

        it("snaps a whole-number komi to a half point", function()
            local scr = newScreen()
            scr:setKomi(0)
            assert.equals(0.5, scr.board.komi)
            assert.equals(0.5, Settings.komi)
            scr:setKomi(7)
            assert.equals(7.5, scr.board.komi)
            scr:setKomi(6.5)
            assert.equals(6.5, scr.board.komi)
        end)

        it("says Draw when the sides are level", function()
            -- Not reachable through the settings any more (komi is always a
            -- half point); this is the code path should one ever get there.
            local scr = newScreen{ opponent = "ai", komi = 0 }
            scr.board.komi = 0
            for i = 1, 9 do
                scr.board.grid[1][i] = Board.BLACK
                scr.board.grid[9][i] = Board.WHITE
            end
            scr.board:pass(); scr.board:pass()
            assert.equals("draw", scr.board.winner)
            assert.is_truthy(scr:_resultText():find("Draw"))
        end)

        it("says nothing changed when the custom entry is cancelled", function()
            local scr = newScreen()
            scr:onKomi()
            MenuSink.on_select("custom")
            assert.equals(6.5, scr.board.komi)
        end)
    end)
end)
