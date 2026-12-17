-- Scoring phase: two passes do not decide the game, they ask which groups are
-- dead. Area scoring then counts a dead stone's point for whoever surrounds
-- it, which is the whole reason the score used to be wrong: a stone nobody
-- could ever save still counted as white's, and the territory around it as
-- nobody's.
local DIR = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"

package.path = DIR .. "common/?.lua;" .. DIR .. "?.lua;" .. package.path

describe("Go scoring", function()
    local Board

    local function ring(size)
        -- black wall on the second line all round, so the first line is
        -- black territory and the inside is a region for whoever owns it
        local b = Board:new{ size_id = size or "9x9" }
        local n = b.n
        for i = 2, n - 1 do
            for _, p in ipairs{ { 2, i }, { n - 1, i }, { i, 2 }, { i, n - 1 } } do
                b.grid[p[1]][p[2]] = Board.BLACK
            end
        end
        return b
    end

    setup(function()
        Board = require("board")
    end)

    it("opens on the second pass and scores what is on the board", function()
        local b = ring()
        assert.equals("ok", b:pass())
        assert.equals("scoring", b:pass())
        assert.equals("scoring", b.status)
        assert.is_not_nil(b.final_score)
        assert.equals(6.5, b.final_score.white)  -- komi only: white has nothing
    end)

    it("counts a dead stone's point for the player who surrounds it", function()
        local b = ring()
        b.grid[5][5] = Board.WHITE
        b:pass(); b:pass()

        local alive = b:scoreTerritory()
        assert.equals(1, alive.white)          -- the stone itself
        assert.is_true(alive.black < 81)       -- its region is nobody's

        assert.is_true(b:toggleDead(5, 5))
        assert.equals(81, b.final_score.black) -- 56 + the ring + the dead point
        assert.equals(6.5, b.final_score.white)
        assert.equals("black", b.winner)
    end)

    it("marks a whole group, and brings it back", function()
        local b = ring()
        b.grid[5][5] = Board.WHITE
        b.grid[5][6] = Board.WHITE
        b:pass(); b:pass()

        b:toggleDead(5, 5)
        assert.is_true(b:isDead(5, 6))         -- the group, not one stone
        assert.equals(6.5, b.final_score.white)   -- both stones off the board

        b:toggleDead(5, 6)                        -- back to life, whole group
        assert.is_false(b:isDead(5, 5))
        assert.equals(8.5, b.final_score.white)   -- two stones and komi
    end)

    it("leaves a region both colours border as dame", function()
        local b = Board:new{}
        for i = 1, 9 do
            b.grid[1][i] = Board.BLACK
            b.grid[9][i] = Board.WHITE
        end
        b:pass(); b:pass()
        local s = b:scoreTerritory()
        assert.equals(9, s.black)
        assert.equals(9, s.white)              -- the 63 points between: nobody's
    end)

    it("settles the game, and refuses taps once it has", function()
        local b = ring()
        b.grid[5][5] = Board.WHITE
        b:pass(); b:pass()
        assert.is_true(b:finish())
        assert.equals("ended", b.status)
        assert.is_false(b:toggleDead(5, 5))
        assert.equals("ended", b:placeStone(3, 3))
    end)

    it("calls an exact tie a draw, not a white win", function()
        local b = Board:new{}
        b.komi = 0   -- the settings cannot produce this any more (see snapKomi)
        for i = 1, 9 do
            b.grid[1][i] = Board.BLACK
            b.grid[9][i] = Board.WHITE
        end
        b:pass(); b:pass()
        assert.equals(9, b.final_score.black)
        assert.equals(9, b.final_score.white)
        assert.equals("draw", b.winner)
    end)

    -- Expected values from lightvector/goscorer (MIT), lightvector's own
    -- reference implementation of area scoring with dead stones supplied:
    -- the same code KataGo's author uses. Our scorer must agree exactly.
    it("agrees with the reference scorer on supplied life and death", function()
        local vectors = {
            { stones = "211012100111011011210122002102100210200222102122012220212111112212121012220222212",
              dead   = "000000000000000011000000000000000100000000000000000000000000000000000000000000000",
              black = 30, white = 39.5 },
            { stones = "201121012220222012202021111122111212121111111120222122212222110222221221221121220",
              dead   = "001101010000000010001001111011111010011111111010111100101111110111110000110010000",
              black = 9, white = 25.5 },
            { stones = "001111002101010002210021000011002222000120002202100012000220120210102010000212210",
              dead   = "000000000000000000000000000000000000000000000000000000000000000000001000000001100",
              black = 23, white = 24.5 },
            { stones = "122211021122102100112112121012202112221122112201202222111121012212202222011212202",
              dead   = "011100000011000100001000101001100110000000110000000000000000000000000000000000000",
              black = 24, white = 38.5 },
        }
        for i, v in ipairs(vectors) do
            local b = Board:new{ komi = 6.5 }
            for p = 1, 81 do
                local r, c = math.floor((p - 1) / 9) + 1, (p - 1) % 9 + 1
                b.grid[r][c] = tonumber(v.stones:sub(p, p))
            end
            b.status = "scoring"
            for p = 1, 81 do
                if v.dead:sub(p, p) == "1" then
                    local r, c = math.floor((p - 1) / 9) + 1, (p - 1) % 9 + 1
                    b.dead[r * 1000 + c] = true   -- marks come in whole groups there
                end
            end
            -- whole stones of a marked chain must all be marked, as the UI does
            for r = 1, 9 do
                for c = 1, 9 do
                    if b:isDead(r, c) then
                        local g = b:getGroup(b.grid, r, c)
                        for _, st in ipairs(g.stones) do b.dead[st[1] * 1000 + st[2]] = true end
                    end
                end
            end
            b:computeWinner()
            assert.equals(v.black, b.final_score.black)
            assert.equals(v.white, b.final_score.white)
        end
    end)

    it("suggests the groups that are sealed in with no eye space", function()
        local b = ring()
        b.grid[5][5] = Board.WHITE
        b.grid[5][6] = Board.WHITE
        b:pass(); b:pass()
        assert.equals(1, b:suggestDead())      -- the pair, not the ring around it
        assert.is_true(b:isDead(5, 5))
        assert.equals(81, b.final_score.black)

        -- and nothing else: a wall with eye space, a live two-eyed group, and
        -- two groups in contact are all left alone
        local empty = ring()
        empty:pass(); empty:pass()
        assert.equals(0, empty:suggestDead())

        local eyes = Board:new{}
        for i = 2, 6 do
            eyes.grid[2][i] = Board.BLACK; eyes.grid[6][i] = Board.BLACK
            eyes.grid[i][2] = Board.BLACK; eyes.grid[i][6] = Board.BLACK
        end
        eyes:pass(); eyes:pass()
        assert.equals(0, eyes:suggestDead())

        local contact = Board:new{}
        contact.grid[3][3] = Board.BLACK; contact.grid[4][4] = Board.WHITE
        contact.grid[3][4] = Board.WHITE; contact.grid[4][3] = Board.BLACK
        contact:pass(); contact:pass()
        assert.equals(0, contact:suggestDead())
    end)

    -- A real game pulled off the device: black filled the board, every white
    -- stone is dead. The player marked all 36 by hand, GNU Go's
    -- final_status_list dead agrees, and the geometric test found only 3 --
    -- on a filled board there is no territory to reason from, so the question
    -- is whether each group can be captured.
    it("marks every dead group in a filled real position", function()
        local rows = {
            "o.XXoooo.",
            "oXXoooXXo",
            "oXoooooXo",
            "oXXooXXXo",
            ".X.XXXoX.",
            "XXX.oXo.X",
            "X.XXXXXXX",
            ".XXoXooX.",
            "ooooooooo",
        }
        local b = Board:new{ komi = 6.5 }
        for r = 1, 9 do
            for c = 1, 9 do
                local ch = rows[r]:sub(c, c)
                b.grid[r][c] = ch == "X" and Board.BLACK or ch == "o" and Board.WHITE or Board.EMPTY
            end
        end
        b.status = "scoring"
        b.dead = {}

        b:suggestDead()
        local marked = 0
        for r = 1, 9 do
            for c = 1, 9 do
                if b:isDead(r, c) then marked = marked + 1 end
            end
        end
        assert.equals(36, marked)
        assert.equals(81, b.final_score.black)
        assert.equals(6.5, b.final_score.white)
    end)

    it("goes back to play when the players disagree", function()
        local b = ring()
        b.grid[5][5] = Board.WHITE
        b:pass(); b:pass()
        b:suggestDead()
        assert.equals("scoring", b.status)

        assert.is_true(b:resume())
        assert.equals("playing", b.status)
        assert.is_nil(b.final_score)
        assert.is_nil(b.winner)
        assert.equals(0, b.pass_count)
        assert.equals(0, next(b.dead) and 1 or 0)
        -- the pass that ended the game is taken back, so the other side moves
        assert.equals("black", b.turn)
        assert.is_false(b:resume())            -- only from the scoring phase
    end)

    it("keeps the marks and the phase across a save", function()
        local b = ring()
        b.grid[5][5] = Board.WHITE
        b:pass(); b:pass()
        b:toggleDead(5, 5)

        local data = b:serialize()
        local c = Board:new{}
        assert.is_true(c:load(data))
        assert.equals("scoring", c.status)
        assert.is_true(c:isDead(5, 5))
        assert.equals(b.final_score.black, c.final_score.black)
    end)
end)
