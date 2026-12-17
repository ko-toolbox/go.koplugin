-- The scoring phase on screen: two passes open it, a tap marks a group dead,
-- and Score or Keep playing settles it. The komi and the result text are
-- covered by test_komi_spec.lua.
local DIR = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"

package.path = DIR .. "common/?.lua;" .. DIR .. "?.lua;" .. package.path

describe("Go scoring phase on screen", function()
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
    end)

    describe("GoScreen", function()
        it("shows the score when the computer's pass ends the game", function()
            local scr = newScreen()
            scr.board.turn = "white"
            scr.board.pass_count = 1          -- one pass already: this one ends it
            scr.board.getAIMove = function() return nil end
            scr:maybeRunAI()
            runPending(scr)

            -- The second pass opens the scoring phase, and the score is shown
            -- from there on: the line says what each side has so far.
            assert.equals("scoring", scr.board.status)
            assert.is_not_nil(scr.status)
            assert.is_truthy(scr.status:find("Black"))
            assert.is_truthy(scr.status:find("6.5"))
            assert.is_nil(scr.status:find("computer passed"))
        end)

        it("opens the scoring phase on the second pass", function()
            local scr = newScreen()
            scr:onPass()
            scr:onPass()
            assert.equals("scoring", scr.board.status)
            assert.is_truthy(scr.status:find("Score"))
        end)

        it("marks a group dead on a tap instead of playing it", function()
            local scr = newScreen()
            scr.board.grid[5][5] = Board.WHITE
            scr:onPass(); scr:onPass()
            local before = scr.board.grid[5][5]

            scr:onCellAction(5, 5)
            assert.is_true(scr.board:isDead(5, 5))
            assert.equals(before, scr.board.grid[5][5])   -- still on the board

            scr:onCellAction(5, 5)                        -- and back to life
            assert.is_false(scr.board:isDead(5, 5))
        end)

        it("offers Score in the bottom bar, then ends the game with it", function()
            local scr = newScreen()
            scr.board.grid[5][5] = Board.WHITE
            scr:onPass(); scr:onPass()
            assert.equals("Score", scr:getRoundOverButtons()[1].text)

            scr:onCellAction(5, 5)
            scr:onScore()
            assert.equals("ended", scr.board.status)
            -- The board is empty once that stone is dead, so komi decides.
            assert.equals("white", scr.board.winner)
        end)

        it("offers Keep playing next to Score, and resumes play", function()
            local scr = newScreen()
            scr:onPass(); scr:onPass()
            local bar = scr:getRoundOverButtons()
            assert.equals(2, #bar)
            assert.equals("Score", bar[1].text)
            assert.equals("Keep playing", bar[2].text)

            scr:onResume()
            assert.equals("playing", scr.board.status)
            assert.equals(0, scr.board.pass_count)
        end)

    end)
end)
