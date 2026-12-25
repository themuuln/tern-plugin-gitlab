--!strict
-- The cursor of a keyed list.

local M = {}

type Row = { key: string }

function M.index(rows: { any }, cursor: string?): number
	for i, row: Row in rows do
		if row.key == cursor then
			return i
		end
	end
	return 0
end

-- `cursor` while its row is still listed, else the row now at `was`.
function M.keep(rows: { any }, cursor: string?, was: number): string?
	if M.index(rows, cursor) > 0 then
		return cursor
	end
	local row = rows[math.clamp(was, 1, math.max(1, #rows))]
	return if row then row.key else nil
end

-- The cursor after a movement key, nil when `key` moves nothing.
function M.move(rows: { any }, cursor: string?, key: Key): string?
	local i = M.index(rows, cursor)
	local k = key.text or key.name
	local to: number
	if key.name == "up" or k == "k" then
		to = i - 1
	elseif key.name == "down" or k == "j" then
		to = i + 1
	elseif key.name == "page_up" then
		to = i - 10
	elseif key.name == "page_down" then
		to = i + 10
	elseif key.name == "home" or k == "g" then
		to = 1
	elseif key.name == "end" or k == "G" then
		to = #rows
	else
		return nil
	end
	local row = rows[math.clamp(to, 1, math.max(1, #rows))]
	return if row then row.key else nil
end

-- The node a row is drawn as, for `reveal`.
function M.id(i: number): string
	return "row-" .. i
end

-- Scrolls the row at `cursor` into view, once it is drawn there.
function M.reveal(cx: BlockCx, rows: { any }, cursor: string?)
	local i = M.index(rows, cursor)
	if i > 0 then
		cx:render()
		cx:frame({ { "reveal", M.id(i), "nearest" } })
	end
end

local SCROLLS: { [string]: string } = {
	up = "line-up",
	k = "line-up",
	down = "line-down",
	j = "line-down",
	page_up = "page-up",
	page_down = "page-down",
	space = "page-down",
	home = "start",
	g = "start",
	["end"] = "end",
	G = "end",
}

-- Scrolls the page of a block, or of a sheet; false when `key` doesn't scroll.
function M.scroll(cx: BlockCx, key: Key, scope: string): boolean
	local to = SCROLLS[key.name] or SCROLLS[key.text or ""]
	if to and key.name == "g" and key.shift then
		to = "end"
	end
	if to then
		cx:frame({ { "scroll", if scope == "sheet" then "layer.detail.body" else "main", to } })
	end
	return to ~= nil
end

-- The id after `current` in `{id, …}` tabs, going around.
function M.next_tab(tabs: { { any } }, current: string, step: number): string
	for i, tab in tabs do
		if tab[1] == current then
			return tabs[(i - 1 + step) % #tabs + 1][1]
		end
	end
	return tabs[1][1]
end

return M
