local _dir = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"
local function lrequire(name)
    local key = _dir .. name
    if not package.loaded[key] then
        package.loaded[key] = assert(loadfile(_dir .. name .. ".lua"))()
    end
    return package.loaded[key]
end

local FrameContainer  = require("ui/widget/container/framecontainer")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local Size            = require("ui/size")
local UIManager       = require("ui/uimanager")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local _               = require("i18n")
local T               = require("ffi/util").template

local BoardZoom  = require("board_zoom")
local MenuHelper = require("menu_helper")
local ScreenBase = require("screen_base")
local SpinWidget = require("ui/widget/spinwidget")

local GoBoard       = lrequire("board")
local GoBoardWidget = lrequire("board_widget")

local GAME_RULES_EN = _([[
Go — Rules

Two players (Black and White) alternate placing stones on the intersections of the grid. Black plays first.

A group of connected same-color stones is captured and removed when it has no empty adjacent intersection (liberty) left. You may not play a move that would leave your own stone(s) with no liberties, unless it captures an opponent group first.

Ko rule: you may not immediately recapture in a way that recreates the board position from just before your opponent's last move.

The game ends when both players pass in a row. Territory (surrounded empty points) plus stones on the board are scored per color; White receives a %1 point komi to offset Black's first-move advantage.

Note: there is no dead-stone marking step -- capture any dead groups yourself before passing twice, or the score won't reflect them.
]])

local GAME_RULES_FR = [[
Go — Règles

Deux joueurs (Noir et Blanc) posent alternativement des pierres sur les intersections de la grille. Noir joue en premier.

Un groupe de pierres connectées de même couleur est capturé et retiré quand il n'a plus aucune intersection adjacente vide (liberté). Vous ne pouvez pas jouer un coup qui laisserait votre propre groupe sans liberté, sauf s'il capture d'abord un groupe adverse.

Règle du Ko : vous ne pouvez pas reprendre immédiatement d'une façon qui recréerait la position du plateau juste avant le dernier coup de l'adversaire.

La partie se termine quand les deux joueurs passent d'affilée. Le territoire (points vides entourés) plus les pierres sur le plateau sont comptés par couleur ; Blanc reçoit un komi de %1 points pour compenser l'avantage du premier coup de Noir.

Remarque : il n'y a pas d'étape de marquage des pierres mortes -- capturez vous-même les groupes morts avant de passer deux fois, sinon le score n'en tiendra pas compte.
]]

local GoScreen = ScreenBase:extend{}

function GoScreen:init()
    local state   = self.plugin:loadState()
    local size_id = self.plugin:getSetting("size_id", GoBoard.DEFAULT_SIZE)
    self.board = GoBoard:new{ size_id = size_id, komi = self:getKomiSetting() }
    if not self.board:load(state) then
        self.board:reset(size_id)
    end
    ScreenBase.init(self)
    -- A saved game may reopen on the computer's turn: nothing else would
    -- start it.
    self:maybeRunAI()
end

-- ---------------------------------------------------------------------------
-- Opponent
--
-- The computer plays White, so a solo player keeps the first move. It is a
-- beginner and says so: no search, just the things beginners actually lose
-- games to -- captures on offer, its own groups in atari, and never filling
-- its own eyes. See board:getAIMove().
-- ---------------------------------------------------------------------------

local AI_COLOR = "white"
local AI_DELAY = 0.35

function GoScreen:isSolo()
    return self.plugin:getSetting("opponent", "human") == "ai"
end

function GoScreen:getOpponentButtonText()
    return self:isSolo() and _("Opponent: Computer") or _("Opponent: Human")
end

function GoScreen:toggleOpponent()
    self:clearSuggestion()
    self.plugin:saveSetting("opponent", self:isSolo() and "human" or "ai")
    self:updateStatus(self:isSolo()
        and _("The computer now plays White.")
        or  _("Two players on one device."))
    self:maybeRunAI()
end

function GoScreen:maybeRunAI()
    local board = self.board
    if not self:isSolo() then return end
    if board.status ~= "playing" or board.turn ~= AI_COLOR then return end
    if self.ai_thinking then return end
    self.ai_thinking = true

    self:schedule(AI_DELAY, function()
        self.ai_thinking = false
        -- Re-checked: the opponent may have been switched to a human meanwhile.
        if not self:isSolo() or board.status ~= "playing" or board.turn ~= AI_COLOR then return end
        local mv = board:getAIMove()
        if mv and board:placeStone(mv.r, mv.c) == "ok" then
            -- A zoomed board shows the computer's stone, wherever it is.
            self:revealOnZoom(mv)
            self.board_widget:refresh(self)
            self:updateStatus()
        else
            local result = board:pass()
            self.board_widget:refresh(self)
            if result == "ended" then
                self:showResult()
            elseif result == "scoring" then
                self:beginScoring()
            else
                self:updateStatus(_("The computer passed."))
            end
        end
        self.plugin:saveState(self:serializeState())
    end)
end

-- ---------------------------------------------------------------------------
-- Suggest a move (against the computer, on the human's turn)
--
-- The computer's own rules of thumb, played for Black: they search nothing,
-- so a suggestion costs what the computer's move does. A beginner's advice,
-- but the one that matters most against this opponent -- captures on offer,
-- groups in atari, stones played into capture, own eyes left alone. Deferred
-- like the computer's move; the board widget rings the point without
-- playing it, and the next move, pass or new game clears it. It never
-- suggests a pass: when nothing is worth playing, nothing is marked.
-- ---------------------------------------------------------------------------

function GoScreen:canSuggest()
    return self:isSolo() and self.board.status == "playing"
        and self.board.turn ~= AI_COLOR and not self.ai_thinking
end

-- Drops the mark and any suggestion still being worked out.
function GoScreen:clearSuggestion()
    self._suggest_seq = (self._suggest_seq or 0) + 1
    self.suggestion = nil
    if self.board_widget then self.board_widget.suggestion = nil end
end

function GoScreen:onSuggest()
    if not self:canSuggest() then return end
    self:clearSuggestion()
    local seq = self._suggest_seq
    self:updateStatus(_("Thinking…"))
    self:schedule(0.05, function()
        if seq == self._suggest_seq then self:showSuggestion() end
    end)
end

function GoScreen:findSuggestion()
    return self.board:getAIMove()
end

-- Moves a zoomed board's view (common/board_zoom.lua) onto a point.
function GoScreen:revealOnZoom(move)
    local zoom = rawget(self, "board_zoom")
    if zoom then zoom:reveal(move.r, move.c) end
end

function GoScreen:showSuggestion()
    local move = self:canSuggest() and self:findSuggestion()
    if move then
        self.suggestion = move
        self.board_widget.suggestion = move
        -- A zoomed board moves its view onto the suggested point.
        self:revealOnZoom(move)
    end
    self:updateStatus()
end

-- Two passes in a row end the game.
function GoScreen:isRoundOver()
    return self.board.status ~= "playing"
end

function GoScreen:serializeState()
    return self.board:serialize()
end

-- ---------------------------------------------------------------------------
-- Komi
--
-- Half points keep draws off the board, so the choices are the usual ones
-- (and 7.5, the even value for the area scoring this game uses); anything else
-- goes through a spinner. The setting is remembered and applies to the game
-- in progress -- an ended game is re-scored at once.
-- ---------------------------------------------------------------------------

-- Half points only: a whole komi could leave the game level (see snapKomi).
local KOMI_CHOICES = { 0.5, 5.5, 6.5, 7.5 }

-- Trimmed to the decimals the value actually has: 6.5, 0.5.
function GoScreen:_komiLabel(komi)
    return string.format("%g", komi or self.board.komi)
end

function GoScreen:getKomiSetting()
    return self.plugin:getSetting("komi", GoBoard.KOMI)
end

function GoScreen:setKomi(komi)
    komi = tonumber(komi)
    if not komi then return end
    self.board:setKomi(komi)                 -- snaps to a half point
    self.plugin:saveSetting("komi", self.board.komi)
    self.plugin:saveState(self:serializeState())
    self:updateStatus()   -- an ended game shows the re-scored result
end

function GoScreen:onKomi()
    local current = self.board.komi
    local items, seen = {}, {}
    local function add(value)
        value = tonumber(value)
        if seen[value] then return end
        seen[value] = true
        items[#items + 1] = { id = value, text = self:_komiLabel(value) }
    end
    for _, value in ipairs(KOMI_CHOICES) do add(value) end
    add(current)  -- a value typed in earlier keeps its tick
    items[#items + 1] = { id = "custom", text = _("Custom…") }

    MenuHelper.openPickerMenu{
        title      = _("Komi"),
        items      = items,
        current_id = current,
        parent     = self,
        on_select  = function(id)
            if id == "custom" then return self:askKomi() end
            self:setKomi(id)
        end,
    }
end

function GoScreen:askKomi()
    UIManager:show(SpinWidget:new{
        title_text = _("Komi"),
        value      = self.board.komi,
        value_min  = 0.5,
        value_max  = 100.5,
        value_step = 1,
        precision  = "%2.1f",
        callback   = function(widget) self:setKomi(widget.value) end,
    })
end

-- ---------------------------------------------------------------------------
-- Result
-- ---------------------------------------------------------------------------

-- A double pass asks the players which groups are dead: the score means
-- nothing until they say, and no position analysis can settle it for them.
function GoScreen:beginScoring()
    -- A first guess at what is dead, so the player corrects instead of marking
    -- everything: no eyes and nowhere left to play but the opponent's.
    self.board:suggestDead()
    self.board_widget:refresh(self)
    self.plugin:saveState(self:serializeState())
    self:updateStatus()
    self:showMessage(_("Both players passed. Groups that look dead are crossed out — tap to change, then Score, or keep playing."), 4)
end

-- The bottom bar offers the one thing left to do: settle the score.
function GoScreen:getRoundOverButtons()
    if self.board.status == "scoring" then
        return {
            { text = _("Score"),        callback = function() self:onScore() end },
            { text = _("Keep playing"), callback = function() self:onResume() end },
        }
    end
    return ScreenBase.getRoundOverButtons(self)
end

-- Disagreement about a group is settled by playing on, not by arguing with the
-- score: the position stands and the passes are cancelled.
function GoScreen:onResume()
    if not self.board:resume() then return end
    self.plugin:saveState(self:serializeState())
    self:buildLayout()
    UIManager:setDirty(self, function() return "ui", self.dimen end)
    self:updateStatus()
    self:maybeRunAI()
end

function GoScreen:onScore()
    if not self.board:finish() then return end
    self.plugin:saveState(self:serializeState())
    -- The bar goes from Score to New game, which only a rebuild does.
    self:buildLayout()
    UIManager:setDirty(self, function() return "ui", self.dimen end)
    self:showResult()
end

-- The status line keeps each side's score (updateStatus with no message), and
-- a message says who won by. Both the player's pass and the computer's end
-- here, so the score never goes missing.
-- A whole-number komi can leave the sides level, so this is not always a win.
function GoScreen:_resultText()
    local fs = self.board.final_score
    if self.board.winner == "draw" then
        return T(_("Draw: Black %1  White %2"), fs.black, fs.white)
    end
    local label = self.board.winner == "black" and _("Black side") or _("White side")
    return T(_("%1 wins! Black: %2  White: %3"), label, fs.black, fs.white)
end

function GoScreen:showResult()
    self:updateStatus()
    self:showMessage(self:_resultText(), 5)
end

function GoScreen:buildLayout()
    local is_landscape = self:isLandscape()

    local title_bar = self:buildTitleBar(_("Go"), function()
        local items = {
            { text = _("New game"),     callback = function() self:onNewGame() end },
            { text = T(_("Size: %1"), self:_sizeLabel()), callback = function() self:openSizeMenu() end },
            { text = T(_("Komi: %1"), self:_komiLabel()), callback = function() self:onKomi() end },
            { text = self:getOpponentButtonText(), callback = function() self:toggleOpponent() end },
            { text = _("Pass"),         callback = function() self:onPass() end },
            self:makeRulesButtonConfig(T(GAME_RULES_EN, self:_komiLabel()),
                                       T(GAME_RULES_FR, self:_komiLabel())),
        }
        if self.board.status == "scoring" then
            table.insert(items, 2, { text = _("Score"), callback = function() self:onScore() end })
            table.insert(items, 3, { text = _("Keep playing"), callback = function() self:onResume() end })
        end
        -- Only on the human's turn against the computer, right after "New game".
        if self:canSuggest() then
            table.insert(items, 2, { text = _("Suggest a move"), callback = function() self:onSuggest() end })
        end
        return items
    end)

    local controls_w = self:getControlsWidth()
    self.status_text:setMaxWidth(controls_w)
    local controls = VerticalGroup:new{
        align = "center",
        self.status_text,
        VerticalSpan:new{ width = Size.span.vertical_large },
        self:buildActionBar({
            { text = _("Pass"), callback = function() self:onPass() end },
        }),
    }

    local frame_pad = Size.padding.default
    local frame_extra = 2 * (frame_pad + Size.border.window)
    local budget_w, budget_h = self:getBoardBudget(title_bar, controls)
    local size = math.min(budget_w, budget_h) - frame_extra
    local function makeWidget(scale)
        return GoBoardWidget:new{
            board        = self.board,
            suggestion   = self.suggestion,
            size         = math.floor(size * scale),
            onCellAction = function(r, c) self:onCellAction(r, c) end,
        }
    end
    self.board_widget = makeWidget(1)
    -- 19×19 (and 13×13 in landscape) has points about 4 mm apart.
    BoardZoom.attach(self, self.board_widget, {
        cell   = self.board_widget.cell,
        build  = makeWidget,
        share  = { "suggestion" },
        locate = function(big, r, c)
            local x, y = big:_toXY(r, c)
            return x - big.cell / 2, y - big.cell / 2, big.cell, big.cell
        end,
    })

    local board_frame = FrameContainer:new{
        padding = frame_pad,
        margin  = 0,
        self.board_widget,
    }

    if is_landscape then
        local content = HorizontalGroup:new{
            align  = "center",
            board_frame,
            HorizontalSpan:new{ width = self:getGutter() },
            controls,
        }
        self:buildLandscapeLayout(title_bar, content)
    else
        self:buildPortraitLayout(title_bar, board_frame,
            VerticalGroup:new{ align = "center", controls, VerticalSpan:new{ width = self:getGutter() } })
    end
    self:updateStatus()
end

function GoScreen:onCellAction(r, c)
    local board = self.board
    if board.status == "scoring" then
        -- A tap marks the group under it dead, or brings it back.
        if board:toggleDead(r, c) then
            self.board_widget:refresh(self)
            self.plugin:saveState(self:serializeState())
            self:updateStatus()
        end
        return
    end
    if board.status ~= "playing" then return end

    local result = board:placeStone(r, c)
    if result == "invalid" then
        self:updateStatus(_("Invalid move."))
        return
    end
    self:clearSuggestion()

    self.board_widget:refresh(self)
    self.plugin:saveState(self:serializeState())
    self:updateStatus()
    self:maybeRunAI()
end

function GoScreen:onPass()
    local board = self.board
    if board.status ~= "playing" then return end
    self:clearSuggestion()

    local result = board:pass()
    self.board_widget:refresh(self)
    self.plugin:saveState(self:serializeState())

    if result == "ended" then
        self:showResult()
    elseif result == "scoring" then
        self:beginScoring()
    else
        self:updateStatus()
        self:maybeRunAI()
    end
end

function GoScreen:onNewGame()
    self:cancelScheduled()  -- an AI move still pending belongs to the old game
    self:clearSuggestion()
    self.ai_thinking = false
    self.board:reset(self.plugin:getSetting("size_id", GoBoard.DEFAULT_SIZE), self:getKomiSetting())
    self.plugin:saveState(self.board:serialize())
    self:buildLayout()
    UIManager:setDirty(self, function() return "ui", self.dimen end)
    self:maybeRunAI()
end

function GoScreen:openSizeMenu()
    local items = {}
    for _, cfg in ipairs(GoBoard.SIZES) do
        items[#items + 1] = { id = cfg.id, text = cfg.label }
    end
    MenuHelper.openPickerMenu{
        title      = _("Size"),
        items      = items,
        current_id = self.board.size_id,
        parent     = self,
        on_select  = function(id)
            self.plugin:saveSetting("size_id", id)
            self:cancelScheduled()  -- a pending AI move belongs to the old board
            self:clearSuggestion()
            self.ai_thinking = false
            self.board:reset(id, self:getKomiSetting())
            self.plugin:saveState(self.board:serialize())
            self:buildLayout()
            UIManager:setDirty(self, function() return "ui", self.dimen end)
        end,
    }
end

function GoScreen:_sizeLabel()
    for _, cfg in ipairs(GoBoard.SIZES) do
        if cfg.id == self.board.size_id then return cfg.label end
    end
    return self.board.size_id
end

function GoScreen:updateStatus(msg)
    -- Any move clears the suggestion first, so this lasts until the next one.
    if not msg and self.suggestion then msg = _("Suggested move highlighted") end
    local status
    if msg then
        status = msg
    elseif self.board.status == "scoring" then
        local fs = self.board.final_score
        status = T(_("Black %1  White %2 — tap dead stones, then Score"), fs.black, fs.white)
    elseif self.board.status == "ended" then
        status = self:_resultText()
    else
        status = self:joinStatus(
            T("%1×%1", self.board.n),
            self.board.turn == "black" and _("Black to play") or _("White to play"),
            T(_("Captures: B%1 W%2"), self.board.captures.black, self.board.captures.white))
    end
    ScreenBase.updateStatus(self, status)
    -- Every move and pass (player's or computer's) ends here.
    self:refreshActionBar()
end

return GoScreen
