--!strict
-- What the keys of the blocks do. The blocks take their keys, keycaps and the
-- sheet of `?` from here, and row menus use the same ids. The window makes each
-- action a command, so that Settings › Keyboard can give it another key.

local M = {}

-- The label, unless given, is the id in words, as in the row menus. `on` names
-- the pages that know the action, by default all.
type Action = { id: string, key: string?, label: string?, on: { string }? }

local LISTS = { "mrs", "issues", "pipelines" }
local ITEMS = { "mrs", "issues", "mr", "issue" }

local COMMON: { Action } = {
	{ id = "next-tab", key = "tab" },
	{ id = "previous-tab", key = "shift+tab" },
	{ id = "refresh", key = "r" },
	{ id = "help", key = "?", label = "Show all keys" },
}

local MR: { Action } = {
	{ id = "review-changes", key = "d" },
	{ id = "merge", key = "m" },
	{ id = "approve", key = "a", label = "Approve or unapprove" },
	{ id = "draft", key = "w", label = "Mark draft or ready" },
	{ id = "checkout", key = "n", label = "Open checkout" },
}

local TALK: { Action } = {
	{ id = "comment", key = "c" },
	{ id = "next-thread", key = "." },
	{ id = "previous-thread", key = "," },
	{ id = "reply", key = "e", label = "Reply to thread" },
	{ id = "resolve-thread", key = "v", label = "Resolve or reopen thread" },
	{ id = "close", key = "x", label = "Close or reopen" },
}

local JOBS: { Action } = {
	{ id = "run-job", key = "s" },
	{ id = "retry", key = "t", label = "Retry pipeline" },
	{ id = "cancel", key = "z", label = "Cancel pipeline" },
}

local COPY: { Action } = {
	{ id = "open-in-browser", key = "o" },
	{ id = "copy-link", key = "y" },
}

local function join(...: { Action }): { Action }
	local out: { Action } = {}
	for _, actions in { ... } do
		table.move(actions, 1, #actions, #out + 1, out)
	end
	return out
end

local function on(kinds: { string }, actions: { Action }): { Action }
	local out: { Action } = {}
	for _, action in actions do
		table.insert(out, { id = action.id, key = action.key, label = action.label, on = action.on or kinds })
	end
	return out
end

-- By block. "sheet" is a merge request over the checkouts: no block, so its
-- keys are fixed.
M.ACTIONS = {
	page = join(
		{
			{ id = "list-merge-requests", key = "1" },
			{ id = "list-issues", key = "2" },
			{ id = "list-pipelines", key = "3" },
			{ id = "go-to-project", key = "u" },
			{ id = "go-back", key = "h" },
			{ id = "go-forward", key = "l" },
		},
			on(LISTS, {
				{ id = "open", key = "enter" },
				{ id = "search", key = "/", label = "Search loaded rows" },
				{ id = "filter", key = "f" },
				{ id = "load-more", key = "shift+l" },
			}),
		on({ "mr" }, MR),
		on({ "mr", "issue" }, TALK),
		on({ "mr", "pipeline" }, JOBS),
		{
			{ id = "open-pipeline", key = "p", on = { "mrs", "mr" } },
			{ id = "show-merge-request", key = "m", on = { "pipeline" } },
		},
		COPY,
		on(ITEMS, { { id = "copy-full-path", key = "shift+y" }, { id = "copy-title" } }),
		{ { id = "copy-branch-name", key = "b", on = { "mrs", "mr", "pipelines", "pipeline" } } },
		COMMON
	),
	checkouts = join({
		{ id = "open-in-tab", key = "enter" },
		{ id = "review-changes", key = "d" },
		{ id = "show-merge-request", key = "o" },
		{ id = "open-in-browser", key = "shift+o" },
		{ id = "reveal-in-finder" },
		{ id = "copy-full-path", key = "y" },
		{ id = "copy-branch-name", key = "b" },
		{ id = "copy-link", key = "shift+y" },
		{ id = "remove-checkout", key = "x" },
		{ id = "search", key = "/" },
		{ id = "filter", key = "f" },
	}, COMMON),
	sheet = join(MR, TALK, JOBS, COPY, {
		{ id = "open-pipeline", key = "p" },
		{ id = "copy-full-path", key = "shift+y" },
		{ id = "copy-branch-name", key = "b" },
		{ id = "full-tab", key = "f" },
	}, COMMON),
} :: { [string]: { Action } }

-- Keys that are no command, for the sheet of `?`.
local LIST_MOVES = { { "↑↓ j k", "Move" }, { "g G", "First, last" }, { "esc", "Clear the filter, go back" } }
local PAGE_MOVES = {
	{ "↑↓ j k", "Scroll, move" },
	{ "⏎", "Open the log, fold the file" },
	{ "[ ]", "Previous, next in the list" },
	{ "esc", "Go back" },
}
local MOVES: { [string]: { { string } } } = {
	mrs = LIST_MOVES,
	issues = LIST_MOVES,
	pipelines = LIST_MOVES,
	mr = PAGE_MOVES,
	issue = PAGE_MOVES,
	pipeline = PAGE_MOVES,
	sheet = PAGE_MOVES,
	checkouts = LIST_MOVES,
}

-- The chords the user gave the commands, by block and action.
local chords: { [string]: { [string]: string } } = {}

function M.set_chords(given: { [string]: { [string]: string } })
	chords = given
end

function M.label(action: Action): string
	return action.label or (string.gsub(string.gsub(action.id, "-", " "), "^%l", string.upper))
end

local function known_on(action: Action, kind: string?): boolean
	return not kind or not action.on or table.find(action.on, kind) ~= nil
end

-- The user's chord, else the key it has here unless the user gave that key to
-- another action.
local function chord_of(scope: string, action: Action): string?
	local given = chords[scope]
	if not given then
		return action.key
	elseif given[action.id] then
		return given[action.id]
	end
	for _, chord in given do
		if chord == action.key then
			return nil
		end
	end
	return action.key
end

local SYMBOLS: { [string]: string } = {
	cmd = "⌘",
	ctrl = "⌃",
	alt = "⌥",
	shift = "⇧",
	enter = "⏎",
	tab = "⇥",
	space = "␣",
	backspace = "⌫",
	escape = "esc",
	up = "↑",
	down = "↓",
	left = "←",
	right = "→",
}

-- `ctrl+a>shift+o` as ⌃A ⇧O.
local function pretty(chord: string): string
	local strokes = string.split(chord, ">")
	for i, stroke in strokes do
		local parts = string.split(stroke, "+")
		for n, part in parts do
			parts[n] = SYMBOLS[part] or if #parts > 1 then string.upper(part) else part
		end
		strokes[i] = table.concat(parts)
	end
	return table.concat(strokes, " ")
end

local function find(scope: string, id: string): Action?
	for _, action in M.ACTIONS[scope] do
		if action.id == id then
			return action
		end
	end
	return nil
end

-- The keycaps of a button.
function M.caps(scope: string, id: string): { string }
	local action = find(scope, id)
	local chord = action and chord_of(scope, action)
	return if chord then { pretty(chord) } else {}
end

-- `text` for a tooltip, with the key of `id` after it.
function M.tip(scope: string, id: string, text: string): string
	local cap = M.caps(scope, id)[1]
	return if cap then text .. "  " .. cap else text
end

-- A right-click menu of `ids`, each telling which row it was opened on.
function M.menu(scope: string, ids: { string }, row: string): { any }
	local menu: { any } = {}
	for _, id in ids do
		local action = find(scope, id)
		if action then
			local chord = chord_of(scope, action)
			table.insert(menu, {
				id = id .. "=" .. row,
				label = M.label(action),
				keys = if chord then string.split(string.gsub(chord, ">", "+"), "+") else nil,
			})
		end
	end
	return menu
end

-- The action `key` stands for on a page of `kind`. A user's chord never gets
-- here: Tern runs its command.
function M.action(scope: string, key: Key, kind: string?): string?
	if key.ctrl or key.alt or key.meta then
		return nil
	end
	for _, action in M.ACTIONS[scope] do
		local want = action.key
		if want and known_on(action, kind) then
			local shifted = string.match(want, "^shift%+(.+)$")
			if shifted then
				if key.shift and key.name == shifted then
					return action.id
				end
			elseif key.text == want or (key.name == want and not key.shift) then
				return action.id
			end
		end
	end
	return nil
end

-- What the user's chord of action `id` types, nil when it is no character.
function M.typed(scope: string, id: string): string?
	local chord = chords[scope] and chords[scope][id]
	if not chord then
		return nil
	end
	local shifted = string.match(chord, "^shift%+(.)$")
	return if shifted then string.upper(shifted) elseif utf8.len(chord) == 1 then chord else nil
end

-- The sheet of `?`: every key of `scope`, on a page of `kind`.
function M.help(scope: string, kind: string?): Node
	local ui = tern.ui
	local out: { any } = {}
	for i, move in MOVES[kind or scope] do
		table.insert(out, { id = "move" .. i, cells = { ui.span(move[1], "accent"), move[2] } :: { Cell } })
	end
	for _, action in M.ACTIONS[scope] do
		local chord = if known_on(action, kind) then chord_of(scope, action) else nil
		if chord then
			table.insert(
				out,
				{ id = action.id, cells = { ui.span(pretty(chord), "accent"), M.label(action) } :: { Cell } }
			)
		end
	end
	if scope == "page" and kind and table.find(LISTS, kind) then
		table.insert(out, {
			id = "search-syntax",
			cells = {
				ui.span("Search", "accent"),
				"Loaded rows: terms AND, \"phrases\", -exclude, @user, author: label: repo: branch: status:, #id, SHA prefix",
			} :: { Cell },
		})
	end
	return ui.node("overlay", {
		key = "keys",
		icon = "keyboard",
		head = "Keys",
		meta = if scope == "sheet" then nil else "Settings › Keyboard changes them",
		size = "sm",
		modal = true,
		actions = { outside = "close-help" },
	}, {
		ui.table({ { id = "key", head = "Key" }, { id = "action", head = "Action", grow = 1 } }, out, {}),
	})
end

return M
