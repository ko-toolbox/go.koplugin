-- Undo: the board keeps a snapshot per move and takes them back one press at a
-- time. Against the computer the reply goes back too, otherwise White would
-- just replay the stone; with two humans on the device it is one move each.
local DIR = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"

package.path = DIR .. "common/?.lua;" .. DIR .. "?.lua;" .. package.path

describe("Go undo", function()
    local saved = {}
    local Screen, Board

    -- Every other module is a stub: any field is another stub, and calling
    -- one returns its last argument, so Class:extend{} returns its table
    -- and _("x") returns "x".
    local function stub()
        return setmetatable({}, {
            __index = function(t, k) local s = stub(); rawset(t, k, s); return s end,
            __call  = function(_, a, b) if b ~= nil then return b end return a end,
        })
    end
    local function stubSearcher(name)
        return function() return stub() end, name
    end

    setup(function()
        for k, v in pairs(package.loaded) do saved[k] = v end
        -- The board is the thing under test: keep the real grid module.
        require("grid_utils")
        for _, name in ipairs{ "screen_base", "menu_helper", "i18n", "grid_widget_base",
                                "ui/uimanager", "board_zoom" } do
            package.loaded[name] = stub()
        end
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

    -- A screen on a fresh 9×9 game; deferred actions queue up in `pending`
    -- and cancelScheduled drops them, as ScreenBase does.
    local function newScreen(settings)
        settings = settings or { opponent = "ai" }
        local scr
        scr = setmetatable({
            plugin = {
                getSetting  = function(_, k, d) if settings[k] == nil then return d end return settings[k] end,
                saveSetting = function(_, k, v) settings[k] = v end,
                saveState   = function() end,
            },
            board_widget = { refresh = function() end },
            pending      = {},
            schedule     = function(self, _, fn) self.pending[#self.pending + 1] = fn end,
            cancelScheduled = function(self) self.pending = {} end,
            buildLayout  = function(self) self.board_widget = { refresh = function() end,
                                                                  suggestion = self.suggestion } end,
            updateStatus = function(self, msg) self.status = msg end,
        }, { __index = function(_, k)
            if Screen[k] ~= nil then return Screen[k] end
            if k == "suggestion" or k == "_suggest_seq" or k == "ai_thinking"
                or k == "status" then return nil end
            return function() end
        end })
        scr.board = Board:new()
        return scr
    end

    local function grid(b, r, c) return b.grid[r][c] end

    describe("GoBoard", function()
        it("takes back a move", function()
            local b = Board:new()
            assert.is_false(b:canUndo())
            assert.is_false(b:undo())

            assert.equals("ok", b:placeStone(5, 5))
            assert.is_true(b:canUndo())
            assert.equals("white", b.turn)

            assert.is_true(b:undo())
            assert.equals(Board.EMPTY, grid(b, 5, 5))
            assert.equals("black", b.turn)
            assert.is_false(b:canUndo())
        end)

        it("brings back captured stones and their count", function()
            local b = Board:new()
            b.grid[5][5] = Board.WHITE
            b.grid[4][5], b.grid[6][5], b.grid[5][4] = Board.BLACK, Board.BLACK, Board.BLACK

            assert.equals("ok", b:placeStone(5, 6))
            assert.equals(1, b.captures.black)
            assert.equals(Board.EMPTY, grid(b, 5, 5))

            b:undo()
            assert.equals(Board.WHITE, grid(b, 5, 5))
            assert.equals(Board.EMPTY, grid(b, 5, 6))
            assert.equals(0, b.captures.black)
        end)

        it("resumes a game that a double pass ended", function()
            local b = Board:new()
            b:placeStone(5, 5)
            b:pass()
            b:pass()
            assert.equals("ended", b.status)
            assert.is_not_nil(b.final_score)

            b:undo()
            assert.equals("playing", b.status)
            assert.is_nil(b.final_score)
            assert.is_nil(b.winner)
            assert.equals("black", b.turn)  -- the pass that ended it is back to play
        end)

        it("keeps the board size and starts a new game with nothing to undo", function()
            local b = Board:new{ size_id = "19x19" }
            b:placeStone(10, 10)
            b:undo()
            assert.equals("19x19", b.size_id)
            assert.equals(19, b.n)

            b:placeStone(10, 10)
            b:reset("13x13")
            assert.is_false(b:canUndo())
            assert.equals(13, b.n)
        end)
    end)

    describe("GoScreen", function()
        it("against the computer takes back its reply too", function()
            local scr = newScreen()
            scr.board:placeStone(5, 5)  -- the player, Black
            scr.board:placeStone(5, 6)  -- the computer, White
            assert.equals("black", scr.board.turn)

            scr:onUndo()
            assert.equals("black", scr.board.turn)
            assert.equals(Board.EMPTY, grid(scr.board, 5, 5))
            assert.equals(Board.EMPTY, grid(scr.board, 5, 6))
            assert.equals("Last move undone.", scr.status)
        end)

        it("with two humans takes back one move", function()
            local scr = newScreen{ opponent = "human" }
            scr.board:placeStone(5, 5)
            scr.board:placeStone(5, 6)

            scr:onUndo()
            assert.equals("white", scr.board.turn)
            assert.equals(Board.BLACK, grid(scr.board, 5, 5))
            assert.equals(Board.EMPTY, grid(scr.board, 5, 6))

            scr:onUndo()
            assert.equals("black", scr.board.turn)
            assert.equals(Board.EMPTY, grid(scr.board, 5, 5))
        end)

        it("says so when there is nothing to undo", function()
            local scr = newScreen()
            scr:onUndo()
            assert.equals("Nothing to undo.", scr.status)
        end)

        it("drops a computer move still waiting on the position taken back", function()
            local scr = newScreen()
            scr.board:placeStone(5, 5)
            scr:schedule(0.35, function() error("stale computer move ran") end)
            scr:onUndo()
            assert.equals(0, #scr.pending)
        end)
    end)
end)
