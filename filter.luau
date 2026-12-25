--!strict
-- Narrows a list: by typed text (`/`) and by repository, label, author and
-- pipeline, chosen in a picker (`f`).
-- Choices of one group are alternatives, every group must match. A scoped
-- label (`type::bug`) is in the group of its scope, any other is its own.

local gitlab = require("./gitlab")
local hosts = require("./hosts")
local keymap = require("./keymap")
local look = require("./look")

local ui = tern.ui

local M = {}

-- The search field's node id in the page block's view: main → gl → bar → search → input.
M.SEARCH_ID = "main.gl.bar.search.input"

type Option = { id: string, group: string, kind: string, label: string }
-- `toggled` is the highlighted option when the user just ticked it on or off.
type Menu = { query: string, selected: string?, toggled: string? }

export type Filter = {
	picks: { Option },
	query: string,
	typing: boolean,
	menu: Menu?, -- the open picker
}

-- What a row is matched by.
export type Subject = {
	text: string,
	project: string,
	host: string?,
	kind: string?, -- mr | issue | pipeline
	id: string?,
	url: string?,
	labels: { gitlab.Label }?,
	author: string?,
	author_name: string?,
	branch: string?,
	status: string?,
	statuses: { string }?,
	sha: string?,
	pipeline: string?, -- "none" without one, nil where there never is one
}
export type Describe = (item: any) -> Subject

local KINDS = {
	{ "repo", "Repository", "folder" },
	{ "label", "Label", "tag" },
	{ "author", "Author", "user" },
	{ "pipeline", "Pipeline", "activity" },
}

local function options_of(subject: Subject): { Option }
	local out: { Option } = {
		{
			id = "repo:" .. subject.project,
			group = "repo",
			kind = "repo",
			label = gitlab.short(subject.project),
		},
	}
	for _, label in subject.labels or {} do
		table.insert(out, {
			id = "label:" .. label.title,
			group = "label:" .. (string.match(label.title, "^(.+)::") or label.title),
			kind = "label",
			label = label.title,
		})
	end
	local author, pipeline = subject.author, subject.pipeline
	if author then
		table.insert(out, { id = "author:" .. author, group = "author", kind = "author", label = "@" .. author })
	end
	if pipeline then
		table.insert(out, {
			id = "pipeline:" .. pipeline,
			group = "pipeline",
			kind = "pipeline",
			label = gitlab.pipeline_text(pipeline),
		})
	end
	return out
end

local function pick_index(filter: Filter, id: string): number
	for i, pick in filter.picks do
		if pick.id == id then
			return i
		end
	end
	return 0
end

local function toggle(filter: Filter, menu: Menu, option: Option?)
	if not option then
		return
	end
	menu.selected = option.id
	menu.toggled = option.id
	local at = pick_index(filter, option.id)
	if at > 0 then
		table.remove(filter.picks, at)
	else
		table.insert(filter.picks, option)
	end
end

-- Whether Enter adds `option`: one just ticked off stays off.
local function adds(filter: Filter, menu: Menu, option: Option?): boolean
	return option ~= nil and menu.toggled ~= option.id and pick_index(filter, option.id) == 0
end

-- Enter: takes the highlighted option and closes the picker, which stays open
-- only when nothing matches what was typed.
local function accept(filter: Filter, menu: Menu, option: Option?)
	if option and adds(filter, menu, option) then
		table.insert(filter.picks, option)
	elseif not option and menu.query ~= "" then
		return
	end
	filter.menu = nil
end

local FIELDS: { [string]: boolean } = {
	author = true,
	label = true,
	repo = true,
	branch = true,
	status = true,
	id = true,
	sha = true,
}

type Term = {
	neg: boolean,
	text: string,
	quoted: boolean,
	field: string?,
	value: string?,
	url: boolean,
}

local function trim(text: string): string
	return string.match(text, "^%s*(.-)%s*$") or ""
end

local function is_space(c: string): boolean
	return c == " " or c == "\t" or c == "\n" or c == "\r"
end

-- Terms separated by whitespace, with `"quoted phrases"`, leading `-`
-- exclusions, `@author`, and known `field:value` operators.
local function parse_terms(query: string): { Term }
	local terms: { Term } = {}
	local i, n = 1, #query
	while i <= n do
		while i <= n and is_space(string.sub(query, i, i)) do
			i += 1
		end
		if i > n then
			break
		end
		local neg = false
		if string.sub(query, i, i) == "-" and i < n and not is_space(string.sub(query, i + 1, i + 1)) then
			neg = true
			i += 1
		end
		local quoted_start = string.sub(query, i, i) == "\""
		local quoted = quoted_start
		local in_quote = false
		local buf: { string } = {}
		while i <= n do
			local c = string.sub(query, i, i)
			if c == "\\" and i < n then
				table.insert(buf, string.sub(query, i + 1, i + 1))
				i += 2
			elseif c == "\"" then
				in_quote = not in_quote
				quoted = true
				i += 1
			elseif not in_quote and is_space(c) then
				break
			else
				table.insert(buf, c)
				i += 1
			end
		end
		local text = table.concat(buf)
		if text ~= "" then
			local field, value = nil, nil
			if not quoted_start then
				local name, rest = string.match(text, "^([%a][%w_]*):(.*)$")
				if name and FIELDS[string.lower(name)] and rest ~= "" then
					field, value = string.lower(name), rest
				elseif string.sub(text, 1, 1) == "@" and #text > 1 then
					field, value = "author", string.sub(text, 2)
				end
			end
			if field == "author" and value then
				value = string.gsub(value, "^@", "")
			end
			local url = not field and not quoted_start and string.find(text, "^https?://") ~= nil
			table.insert(terms, { neg = neg, text = text, quoted = quoted, field = field, value = value, url = url })
		end
	end
	return terms
end

local function scalar_matches(subject: Subject, name: string, value: string): boolean
	local lower = string.lower(trim(value))
	if name == "author" then
		local wanted = string.gsub(lower, "^@", "")
		return (subject.author ~= nil and string.lower(subject.author) == wanted)
			or (subject.author_name ~= nil and string.lower(subject.author_name) == wanted)
	elseif name == "label" then
		for _, label in subject.labels or {} do
			if string.lower(label.title) == lower then
				return true
			end
		end
		return false
	elseif name == "repo" then
		return string.lower(subject.project) == lower
			or (subject.project ~= "" and string.lower(gitlab.short(subject.project)) == lower)
	elseif name == "branch" then
		local wanted = string.gsub(lower, "^refs/heads/", "")
		return subject.branch ~= nil and string.lower(subject.branch) == wanted
	elseif name == "status" then
		if subject.status and string.lower(subject.status) == lower then
			return true
		end
		for _, one in subject.statuses or {} do
			if string.lower(one) == lower then
				return true
			end
		end
		return false
	elseif name == "id" then
		local wanted = string.gsub(lower, "^[!#]", "")
		local id = string.lower(tostring(subject.id or ""))
		return id ~= "" and id == wanted
	elseif name == "sha" then
		return subject.sha ~= nil and string.lower(string.sub(subject.sha, 1, #lower)) == lower
	end
	return false
end

local function url_matches(subject: Subject, text: string): boolean
	local target = hosts.web(text, subject.host)
	if not target or target.id == "" then
		return false
	end
	return subject.host == target.host
		and subject.project == target.project
		and subject.kind == target.kind
		and subject.id == target.id
end

local function haystack(subject: Subject): string
	local parts: { string } = {
		subject.text,
		subject.project,
		gitlab.short(subject.project),
		"@" .. (subject.author or ""),
		subject.author_name or "",
		subject.branch or "",
		subject.status or "",
		subject.pipeline or "",
		subject.url or "",
	}
	for _, label in subject.labels or {} do
		table.insert(parts, label.title)
	end
	for _, one in subject.statuses or {} do
		table.insert(parts, one)
	end
	return string.lower(table.concat(parts, " "))
end

local function matches_terms(terms: { Term }, subject: Subject): boolean
	local text: string? = nil
	for _, term in terms do
		local matched: boolean
		if term.field and term.value then
			matched = scalar_matches(subject, term.field, term.value)
		elseif term.url then
			matched = url_matches(subject, term.text)
		else
			text = text or haystack(subject)
			matched = string.find(text, string.lower(term.text), 1, true) ~= nil
		end
		if term.neg then
			if matched then
				return false
			end
		elseif not matched then
			return false
		end
	end
	return true
end

-- Whether an ordinary plain text query can be sent to GitLab unchanged.
function M.plain(query: string): boolean
	local text = trim(query)
	if text == "" then
		return true
	end
	local terms = parse_terms(text)
	if #terms == 0 then
		return true
	end
	if #terms > 1 then
		return false
	end
	for _, term in terms do
		if term.neg or term.quoted or term.field or term.url then
			return false
		end
	end
	return true
end

-- One ordinary positive term for GitLab's search: operators are never sent as
-- text, and multi-term AND is checked against the loaded rows instead of
-- relying on the server's phrase matching.
function M.search_text(query: string): string?
	local text = trim(query)
	if text == "" then
		return nil
	end
	local best: string? = nil
	for _, term in parse_terms(text) do
		if not term.neg and not term.quoted and not term.field and not term.url then
			if not best or #term.text > #best then
				best = term.text
			end
		end
	end
	return best
end

-- Whether `query` has operators that a project's server text search cannot take.
function M.local_query(query: string): boolean
	return trim(query) ~= "" and not M.plain(query)
end

-- The picked groups `options` has no choice of.
local function misses(filter: Filter, options: { Option }): { [string]: boolean }
	local missing: { [string]: boolean } = {}
	for _, pick in filter.picks do
		missing[pick.group] = true
	end
	for _, option in options do
		if missing[option.group] and pick_index(filter, option.id) > 0 then
			missing[option.group] = nil
		end
	end
	return missing
end

function M.new(saved: any): Filter
	local kept = if type(saved) == "table" then saved else {}
	return { picks = kept.picks or {}, query = kept.query or "", typing = false, menu = nil }
end

function M.save(filter: Filter): any
	return { picks = filter.picks, query = filter.query }
end

function M.active(filter: Filter): boolean
	return #filter.picks > 0 or filter.query ~= ""
end

function M.clear(filter: Filter)
	filter.picks = {}
	filter.query = ""
end

-- Those of `items` the filter lets through. `found`: GitLab has searched them
-- for the text already.
function M.apply(filter: Filter, items: { any }, describe: Describe, found: boolean?): { any }
	if not M.active(filter) then
		return items
	end
	local out = {}
	local terms = parse_terms(filter.query)
	for _, item in items do
		local subject = describe(item)
		if (found or matches_terms(terms, subject)) and next(misses(filter, options_of(subject))) == nil then
			table.insert(out, item)
		end
	end
	return out
end

-- The names picked in groups of `kind` where it is the only one: every row has
-- them, so GitLab can be asked for just those.
function M.alone(filter: Filter, kind: string): { string }
	local size: { [string]: number } = {}
	for _, pick in filter.picks do
		size[pick.group] = (size[pick.group] or 0) + 1
	end
	local out: { string } = {}
	for _, pick in filter.picks do
		if pick.kind == kind and size[pick.group] == 1 then
			table.insert(out, string.sub(pick.id, #kind + 2))
		end
	end
	return out
end

-- The picker's options by kind, with the rows each would show beside the
-- choices of the other groups. An option every row has narrows nothing and is
-- left out.
local function choices(
	filter: Filter,
	items: { any },
	describe: Describe
): ({ [string]: { Option } }, { [string]: number })
	local known: { [string]: Option } = {}
	local having: { [string]: number } = {}
	local counts: { [string]: number } = {}
	local terms = parse_terms(filter.query)
	for _, item in items do
		local subject = describe(item)
		local options = options_of(subject)
		local missing = if matches_terms(terms, subject) then misses(filter, options) else nil
		local first = missing and next(missing)
		local only = if missing and first and next(missing, first) == nil then first else nil
		for _, option in options do
			known[option.id] = option
			having[option.id] = (having[option.id] or 0) + 1
			if missing and (not first or option.group == only) then
				counts[option.id] = (counts[option.id] or 0) + 1
			end
		end
	end
	for _, pick in filter.picks do
		known[pick.id] = pick
	end
	local wanted = string.lower((filter.menu :: Menu).query)
	local out: { [string]: { Option } } = {}
	for _, kind in KINDS do
		out[kind[1]] = {}
	end
	for id, option in known do
		if
			(having[id] ~= #items or pick_index(filter, id) > 0)
			and string.find(string.lower(option.label), wanted, 1, true)
		then
			table.insert(out[option.kind], option)
		end
	end
	for _, options in out do
		table.sort(options, function(a: Option, b: Option): boolean
			return a.label < b.label
		end)
	end
	return out, counts
end

local function flat(filter: Filter, items: { any }, describe: Describe): { Option }
	local by_kind = choices(filter, items, describe)
	local out: { Option } = {}
	for _, kind in KINDS do
		table.move(by_kind[kind[1]], 1, #by_kind[kind[1]], #out + 1, out)
	end
	return out
end

local function index_of(options: { Option }, id: string?): number
	for i, option in options do
		if option.id == id then
			return i
		end
	end
	return 1
end

function M.layer(filter: Filter, items: { any }, describe: Describe): Node?
	local menu = filter.menu
	if not menu then
		return nil
	end
	local by_kind, counts = choices(filter, items, describe)
	local rows: { any } = {}
	local order: { any } = {}
	for _, kind in KINDS do
		local options = by_kind[kind[1]]
		if #options > 0 then
			table.insert(order, { group = kind[1], label = kind[2] })
		end
		for _, option in options do
			table.insert(rows, {
				id = option.id,
				label = option.label,
				icon = kind[3],
				facts = { rows = tostring(counts[option.id] or 0) },
			})
			table.insert(order, option.id)
		end
	end
	local current: { string } = {}
	for _, pick in filter.picks do
		table.insert(current, pick.id)
	end
	local shown = flat(filter, items, describe)
	local selected = shown[index_of(shown, menu.selected)]
	return ui.col({
		ui.node("picker", {
			key = "filter",
			size = "md",
			title = "Filter",
			noun = "filters",
			placeholder = "Search repositories, labels, authors…",
			query = menu.query,
			items = rows,
			order = order,
			selected = if selected then selected.id else nil,
			current = current,
			columns = { { id = "rows", format = "num" } },
			actions = {
				{ id = "clear-all", label = "Clear all", disabled = #filter.picks == 0 },
				{ id = "close", label = "Close", keys = { "escape" } },
				{
					id = "accept",
					label = if adds(filter, menu, selected) then "Select" else "Done",
					keys = { "enter" },
					primary = true,
				},
				if selected then { id = "toggle", label = "Pick several", keys = { "tab" } } else nil,
			},
		}),
	})
end

-- `text` after an editing key, nil when `key` edits nothing. What is pasted
-- comes as one key; its line breaks become spaces.
function M.edited(text: string, key: Key): string?
	if key.name == "backspace" then
		if key.meta then
			return ""
		elseif key.alt then
			return string.match(text, "^(.-)%S*%s*$") or ""
		end
		return string.sub(text, 1, (utf8.offset(text, -1) or 1) - 1)
	elseif key.ctrl then
		return if key.name == "u" then "" else nil
	elseif key.text and key.name ~= "tab" and not key.alt and not key.meta then
		return text .. string.gsub(key.text, "%s+", " ")
	end
	return nil
end

local STEPS: { [string]: number } = { up = -1, down = 1, page_up = -10, page_down = 10 }

-- Keys of the open picker. It takes them all but chords it has no use for.
local function menu_key(filter: Filter, menu: Menu, key: Key, items: { any }, describe: Describe): boolean
	local options = flat(filter, items, describe)
	local at = index_of(options, menu.selected)
	local step = STEPS[key.name]
	if key.ctrl and (key.name == "n" or key.name == "p") then
		step = if key.name == "n" then 1 else -1
	end
	local to: number? = nil
	if step == 1 or step == -1 then
		to = (at - 1 + step) % math.max(1, #options) + 1
	elseif step then
		to = math.clamp(at + step, 1, math.max(1, #options))
	elseif key.name == "home" then
		to = 1
	elseif key.name == "end" then
		to = #options
	end
	if to then
		menu.selected = if options[to] then options[to].id else nil
		menu.toggled = nil
	elseif key.name == "escape" then
		filter.menu = nil
	elseif key.name == "enter" then
		accept(filter, menu, options[at])
	elseif key.name == "tab" then
		toggle(filter, menu, options[at])
	else
		local query = M.edited(menu.query, key)
		if not query then
			return not (key.ctrl or key.alt or key.meta)
		end
		menu.query, menu.selected, menu.toggled = query, nil, nil
	end
	return true
end

local function open_menu(filter: Filter)
	filter.menu = { query = "", selected = nil, toggled = nil }
end

local function focus(filter: Filter, cx: BlockCx, on: boolean)
	filter.typing = on
	cx:render()
	cx:frame({ { "focus", if on then M.SEARCH_ID else tern.json.null } })
end

-- Does action `id` of the keymap; false when it is not the filter's.
function M.press(filter: Filter, id: string, cx: BlockCx): boolean
	if id == "filter" then
		open_menu(filter)
	elseif id == "search" then
		focus(filter, cx, true)
	else
		return false
	end
	return true
end

-- Whether keys are text now.
function M.typing(filter: Filter): boolean
	return filter.menu ~= nil or filter.typing
end

-- True when the filter took `key`: the picker, the text being typed, or Escape
-- to clear them. Movement keys pass while typing.
function M.key(filter: Filter, key: Key, items: { any }, describe: Describe, cx: BlockCx): boolean
	if filter.menu then
		return menu_key(filter, filter.menu, key, items, describe)
	elseif filter.typing then
		if key.name == "enter" then
			focus(filter, cx, false)
		elseif key.name == "escape" then
			filter.query = ""
			focus(filter, cx, false)
		else
			local query = M.edited(filter.query, key)
			if not query then
				return false
			end
			filter.query = query
		end
	elseif key.name == "escape" and M.active(filter) then
		M.clear(filter)
	else
		return false
	end
	return true
end

-- What was clicked or picked in the open picker.
local function menu_event(filter: Filter, menu: Menu, ev: UiEvent, items: { any }, describe: Describe)
	local act = ev.act
	if ev.ev == "select" or ev.ev == "activate" or act == "toggle" or act == "accept" then
		-- A click ticks an option. A second one, or one on the highlighted
		-- option, is Enter.
		local options = flat(filter, items, describe)
		local option = options[index_of(options, if ev.ev == "action" then menu.selected else ev.item)]
		if ev.ev == "select" or act == "toggle" then
			toggle(filter, menu, option)
		else
			accept(filter, menu, option)
		end
	elseif act == "clear-all" then
		filter.picks = {}
		menu.toggled = nil
	elseif act == "clear" then
		menu.query, menu.selected, menu.toggled = "", nil, nil
	elseif act == "close" then
		filter.menu = nil
	end
end

-- True when `ev` was the filter's.
function M.event(filter: Filter, ev: UiEvent, items: { any }, describe: Describe, cx: BlockCx): boolean
	local menu = filter.menu
	if ev.ev == "focus" and ev.id == M.SEARCH_ID then
		focus(filter, cx, true)
	elseif menu and ev.id == "layer.filter" then
		menu_event(filter, menu, ev, items, describe)
	elseif ev.ev ~= "action" then
		return false
	elseif ev.id == M.SEARCH_ID and ev.act == "clear" then
		filter.query = ""
	elseif ev.act == "filter" then
		open_menu(filter)
	elseif ev.act == "unpick" then
		table.remove(filter.picks, tonumber(ev.value) or 0)
	elseif ev.act == "unfilter" then
		M.clear(filter)
	else
		return false
	end
	return true
end

-- The search field and the Filter button.
function M.tools(filter: Filter, placeholder: string, scope: string): { Node }
	return {
		look.box("gl-search", {
			ui.node("input", {
				key = "input",
				text = filter.query,
				cursor = utf8.len(filter.query),
				placeholder = placeholder,
				icon = "search",
				clear = filter.query ~= "",
			}),
		}, { key = "search" }),
		look.tool("funnel", keymap.tip(scope, "filter", "Filter"), "filter"),
	}
end

-- What is picked, each to be taken off by a click.
function M.chips(filter: Filter): Node?
	if #filter.picks == 0 then
		return nil
	end
	local chips: { Node } = {}
	for i, pick in filter.picks do
		table.insert(
			chips,
			look.box("gl-chip", { look.text("gl-t", pick.label), look.icon("x") }, {
				key = pick.id,
				title = "Remove this filter",
				actions = { click = "unpick=" .. i },
			})
		)
	end
	table.insert(chips, look.box("gl-chip quiet", { look.text("gl-t", "Clear") }, { actions = { click = "unfilter" } }))
	return look.box("gl-chips", chips, { key = "chips" })
end

return M
