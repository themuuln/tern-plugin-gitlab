--!strict
-- The `checkouts` block: ovnfs checkouts of repositories on GitLab, each with the
-- merge request of its branch. Refreshed every five minutes while open.

local cache = require("./cache")
local desk = require("./desk")
local filter = require("./filter")
local gitlab = require("./gitlab")
local hosts = require("./hosts")
local keymap = require("./keymap")
local look = require("./look")
local mr = require("./mr")
local ovnfs = require("./ovnfs")
local rows = require("./rows")

local ui = tern.ui

local POLL_MS = 5 * 60 * 1000

type Checkout = {
	key: string, -- its ovnfs id
	name: string,
	path: string,
	host: string,
	project: string,
	branch: string?, -- nil on a detached HEAD
	created: number,
	mr: gitlab.Mr?,
}

-- A removal being checked (`lines` nil) or waiting for `y`.
type Removal = { item: Checkout, touched: string?, lines: { Span }? }

-- The merge request of the row at the cursor, over the list.
type Sheet = { key: string, state: mr.State }

type State = {
	cx: BlockCx,
	all: { Checkout }?,
	matching: { Checkout }, -- `all` through the filter
	shown: { Checkout }, -- those of the tab
	filter: filter.Filter,
	tab: string,
	cursor: string?,
	sheet: Sheet?,
	help: boolean,
	removal: Removal?,
	loading: boolean,
	fetched: number?,
	problem: string?,
	timer: TimerHandle?,
	closed: boolean,
}

local function state_of(item: Checkout): string
	return if item.mr then item.mr.state else "none"
end

-- The groups of the All tab: state and heading.
local GROUPS = {
	{ "opened", "Open" },
	{ "merged", "Merged" },
	{ "closed", "Closed" },
	{ "locked", "Locked" },
	{ "none", "No merge request" },
}

-- Right-click actions of a row.
local MENU = {
	"open-in-tab",
	"review-changes",
	"show-merge-request",
	"open-in-browser",
	"reveal-in-finder",
	"copy-full-path",
	"copy-branch-name",
	"copy-link",
	"remove-checkout",
}
local MENU_NO_MR = {
	"open-in-tab",
	"review-changes",
	"reveal-in-finder",
	"copy-full-path",
	"copy-branch-name",
	"remove-checkout",
}

local function describe(item: Checkout): filter.Subject
	local own = item.mr
	return {
		text = item.name .. " " .. (item.branch or "") .. " " .. (if own
			then "!" .. own.iid .. " " .. own.title
			else ""),
		project = item.project,
		labels = if own then own.labels else nil,
		author = if own then own.author else nil,
		pipeline = if own then own.pipeline or "none" else nil,
	}
end

local function of_tab(state: State, items: { Checkout }): { Checkout }
	if state.tab == "all" then
		return items
	end
	local out: { Checkout } = {}
	for _, item in items do
		if state_of(item) == state.tab then
			table.insert(out, item)
		end
	end
	return out
end

-- All rows of the current tab.
local function listed(state: State): { Checkout }
	return of_tab(state, state.all or {})
end

local function refilter(state: State)
	local was = rows.index(state.shown, state.cursor)
	state.matching = filter.apply(state.filter, state.all or {}, describe)
	local shown = of_tab(state, state.matching)
	if state.tab == "all" then
		local grouped: { Checkout } = {}
		for _, group in GROUPS do
			for _, item in shown do
				if state_of(item) == group[1] then
					table.insert(grouped, item)
				end
			end
		end
		shown = grouped
	end
	state.shown = shown
	state.cursor = rows.keep(shown, state.cursor, was)
end

local function find_mrs(state: State, cx: BlockCx)
	local branches: { [string]: { host: string, project: string, names: { string } } } = {}
	local seen: { [string]: boolean } = {}
	for _, item in state.all or {} do
		local place = item.host .. "/" .. item.project
		local key = place .. "\n" .. (item.branch or "")
		if item.branch and item.branch ~= "main" and item.branch ~= "master" and not seen[key] then
			seen[key] = true
			local own = branches[place] or { host = item.host, project = item.project, names = {} }
			branches[place] = own
			table.insert(own.names, item.branch)
		end
	end
	local pending = 1
	local function settle()
		pending -= 1
		if pending == 0 and not state.closed then
			state.loading = false
			-- Grouping by MR state reorders the first list: an unmoved cursor stays on top.
			if not state.fetched and state.shown[1] and state.cursor == state.shown[1].key then
				state.cursor = nil
			end
			state.fetched = cache.put("checkouts", state.all)
			refilter(state)
			cx:render()
		end
	end
	for _, own in branches do
		pending += 1
		gitlab.by_branch(own.host, own.project, own.names, function(found, err)
			state.problem = state.problem or err
			for _, item in state.all or {} do
				-- A failed request says nothing about a branch: keep what is known.
				local its = item.host == own.host and item.project == own.project
				if its and item.branch and (found[item.branch] or not err) then
					item.mr = found[item.branch]
				end
			end
			settle()
		end)
	end
	settle()
end

local function refresh(state: State, cx: BlockCx)
	if state.loading then
		return
	end
	state.loading = true
	ovnfs.list(function(items, err)
		if state.closed then
			return
		end
		if not items then
			state.loading = false
			state.problem = err
			cx:render()
			return
		end
		local sources: { string } = {}
		local seen: { [string]: boolean } = {}
		for _, item in items do
			if not seen[item.source] then
				seen[item.source] = true
				table.insert(sources, item.source)
			end
		end
		ovnfs.projects_of(sources, function(projects)
			if state.closed then
				return
			end
			local known: { [string]: gitlab.Mr } = {}
			for _, item in state.all or {} do
				if item.mr then
					known[item.key .. "\n" .. item.mr.branch] = item.mr
				end
			end
			local all: { Checkout } = {}
			for _, item in items do
				local place = projects[item.source]
				if place then
					local branch = ovnfs.branch_of(item.name)
					table.insert(all, {
						key = item.id,
						name = item.name,
						path = item.path,
						host = place.host,
						project = place.project,
						branch = branch,
						created = gitlab.epoch(item.created),
						mr = if branch then known[item.id .. "\n" .. branch] else nil,
					})
				end
			end
			table.sort(all, function(a: Checkout, b: Checkout): boolean
				return a.created > b.created
			end)
			state.all = all
			state.problem = nil
			refilter(state)
			cx:render()
			find_mrs(state, cx)
		end)
	end)
end

local function poll(state: State, cx: BlockCx)
	state.timer = tern.timer(POLL_MS, function()
		refresh(state, cx)
		cx:render()
		poll(state, cx)
	end)
end

-- Finds out what removing `item` would lose, then waits for `y`. When that
-- can't be found out, nothing can be confirmed.
local function check_removal(state: State, cx: BlockCx, item: Checkout)
	local removal: Removal = { item = item, touched = nil, lines = nil }
	state.removal = removal
	local function fail(why: string)
		if state.removal == removal and not state.closed then
			state.removal = nil
			cx:toast("error", "Can't remove " .. item.name, why)
			cx:render()
		end
	end
	local script = 'git --no-optional-locks -C "$1" status --porcelain | wc -l && '
		.. 'git -C "$1" rev-list --count HEAD --not --remotes'
	gitlab.run(
		"/bin/bash",
		{ "-o", "pipefail", "-c", script, "bash", item.path },
		{ timeout_ms = 60000 },
		function(result)
			local files, commits = string.match(result.stdout, "^%s*(%d+)%s+(%d+)")
			if result.status ~= 0 or not files or not commits then
				fail(if result.timed_out then "git took over a minute." else gitlab.first_lines(result.stderr, 3))
				return
			end
			ovnfs.list(function(items, err)
				for _, now in items or {} do
					if now.id == item.key then
						removal.touched = now.touched
					end
				end
				if not removal.touched then
					fail(err or "It is already gone.")
					return
				end
				if state.removal ~= removal or state.closed then
					return
				end
				local panes = 0
				for _, pane in tern.pane.list() do
					if pane.cwd and string.sub(pane.cwd .. "/", 1, #item.path + 1) == item.path .. "/" then
						panes += 1
					end
				end
				local lines: { Span } = {}
				local function add(n: number, noun: string, rest: string)
					table.insert(lines, ui.span(gitlab.plural(n, noun) .. rest, if n > 0 then "warning" else "muted"))
				end
				add(tonumber(files) :: number, "uncommitted file", "")
				add(tonumber(commits) :: number, "commit", " not on GitLab")
				add(panes, "open pane", " in it")
				local own = item.mr
				table.insert(
					lines,
					ui.span(if own then "!" .. own.iid .. " " .. own.state else "no merge request", "muted")
				)
				removal.lines = lines
				cx:render()
			end)
		end
	)
end

local function remove(state: State, cx: BlockCx, removal: Removal)
	state.removal = nil
	local item = removal.item
	-- No --force: ovnfs itself refuses a checkout holding commits its folder
	-- lacks. The guards refuse one replaced or changed since the check.
	local args = { "rm", item.name, "--if-id=" .. item.key, "--if-touched=" .. removal.touched :: string }
	gitlab.run("ovnfs", args, { timeout_ms = 60000 }, function(result)
		if result.status ~= 0 then
			cx:toast("error", "ovnfs kept " .. item.name, gitlab.first_lines(result.stderr, 3))
			return
		end
		cx:toast("success", "Removed " .. item.name)
		if state.closed then
			return
		end
		local index = rows.index(state.all or {}, item.key)
		if state.all and index > 0 then
			table.remove(state.all, index)
		end
		refilter(state)
		cx:render()
	end)
end

-- The sheet ----------------------------------------------------------------

local function close_sheet(state: State)
	if state.sheet then
		mr.close(state.sheet.state)
		state.sheet = nil
	end
end

-- Shows the merge request of row `item`, on the tab the last one was on.
-- False when something half written or unconfirmed is in the way.
local function show_sheet(state: State, item: Checkout): boolean
	local own = item.mr
	local was = state.sheet
	if not own then
		return false
	elseif was and was.key == own.key then
		return true
	elseif was and (was.state.desk.confirm or mr.typing(was.state)) then
		state.cx:toast("info", "Finish or discard what you started on !" .. was.state.target.id .. " first")
		return false
	end
	local tab = if was then was.state.tab else nil
	close_sheet(state)
	local cx = state.cx
	local target: hosts.Target = { kind = "mr", host = own.host, project = own.project, id = own.iid, tab = tab }
	state.sheet = {
		key = own.key,
		state = mr.open(cx, target, {
			scope = "sheet",
			go = function(to)
				ovnfs.ask_window(cx, "page", table.concat({ to.kind, to.host, to.project, to.id, to.tab or "" }, "\n"))
			end,
			back = function()
				close_sheet(state)
			end,
			changed = function()
				if not state.closed then
					refresh(state, cx)
				end
			end,
		}),
	}
	state.cursor = item.key
	return true
end

-- The sheet for the next row that has a merge request.
local function step_sheet(state: State, step: number)
	local i = rows.index(state.shown, state.cursor) + step
	while state.shown[i] do
		if state.shown[i].mr then
			show_sheet(state, state.shown[i])
			return
		end
		i += step
	end
end

local function sheet_press(state: State, sheet: Sheet, id: string, key: string?)
	if id == "help" then
		state.help = true
	elseif id == "full-tab" then
		sheet.state.shell.go(sheet.state.target)
		close_sheet(state)
	else
		mr.press(sheet.state, id, key)
	end
end

local function sheet_key(state: State, sheet: Sheet, key: Key): boolean
	if mr.key(sheet.state, key) then
		return true
	elseif mr.typing(sheet.state) then
		return false
	end
	local id = keymap.action("sheet", key)
	if id then
		sheet_press(state, sheet, id, nil)
	elseif key.ctrl or key.alt or key.meta then
		return false
	elseif key.name == "escape" then
		close_sheet(state)
	elseif key.text == "[" or key.text == "]" then
		step_sheet(state, if key.text == "]" then 1 else -1)
	else
		return false
	end
	return true
end

local function sheet_layer(state: State, sheet: Sheet): Node
	local target = sheet.state.target
	local parts: { Node } = {
		-- The `scroll` op moves a scroll node, not the overlay's own body.
		ui.node(
			"scroll",
			{ key = "body", max = { h = 1 } },
			{ look.box("gl sheet", mr.main(sheet.state), { key = "gl" }) }
		),
		ui.node("row", { key = "end", gap = "sm" }, {
			ui.button("Full tab", {
				size = "sm",
				variant = "quiet",
				keys = keymap.caps("sheet", "full-tab"),
				actions = { click = "full-tab" },
			}),
			ui.button("Close", { size = "sm", variant = "quiet", keys = { "esc" }, actions = { click = "leave" } }),
		}),
	}
	local dock = mr.dock(sheet.state)
	if dock then
		table.insert(parts, ui.node("col", { key = "foot" }, { dock }))
	end
	return ui.col(look.some(
		ui.node("overlay", {
			key = "detail",
			side = "right",
			variant = "inset",
			size = if state.cx.cols < 130 then 0.94 else 0.64,
			icon = "merge",
			head = gitlab.short(target.project) .. "!" .. target.id,
			["end"] = "layer.detail.end",
			foot = if dock then "layer.detail.foot" else nil,
		}, parts),
		if state.help then keymap.help("sheet") else nil
	))
end

-- The list -----------------------------------------------------------------

local function tabs_of(state: State): { { any } }
	local counts: { [string]: number } = { opened = 0, merged = 0, closed = 0, none = 0, locked = 0 }
	for _, item in state.matching do
		counts[state_of(item)] += 1
	end
	return {
		{ "all", "All", #state.matching },
		{ "opened", "Open", counts.opened },
		{ "merged", "Merged", counts.merged },
		{ "closed", "Closed", counts.closed },
		{ "none", "No MR", counts.none },
	}
end

local function show_tab(state: State, tab: string)
	state.tab = tab
	state.cursor = nil
	refilter(state)
end

local function reveal(cx: BlockCx, path: string)
	gitlab.run("/usr/bin/open", { "-R", path }, { timeout_ms = 10000 }, function(result)
		if result.status ~= 0 then
			cx:toast("error", "Can't show " .. path, gitlab.first_lines(result.stderr, 3))
		end
	end)
end

-- Does action `id` of the keymap, to the row `key` if it is about one.
local function press(state: State, cx: BlockCx, id: string, key: string?)
	local item = state.shown[rows.index(state.shown, key)]
	if filter.press(state.filter, id, cx) then
		return
	elseif id == "help" then
		state.help = true
	elseif id == "refresh" then
		refresh(state, cx)
	elseif id == "next-tab" or id == "previous-tab" then
		show_tab(state, rows.next_tab(tabs_of(state), state.tab, if id == "next-tab" then 1 else -1))
	elseif not item then
		return
	elseif id == "open-in-tab" then
		ovnfs.ask_window(cx, "tab", item.path)
	elseif id == "review-changes" then
		ovnfs.ask_window(cx, "diff", item.path)
	elseif id == "reveal-in-finder" then
		reveal(cx, item.path)
	elseif id == "copy-full-path" then
		desk.copy(cx, "the path", item.path)
	elseif id == "copy-branch-name" then
		if item.branch then
			desk.copy(cx, "the branch name", item.branch)
		else
			cx:toast("info", item.name .. " is on no branch")
		end
	elseif id == "remove-checkout" then
		check_removal(state, cx, item)
	elseif not item.mr then
		cx:toast("info", item.name .. " has no merge request")
	elseif id == "show-merge-request" then
		show_sheet(state, item)
	elseif id == "open-in-browser" then
		cx:open(item.mr.url)
	elseif id == "copy-link" then
		desk.copy(cx, "the link", item.mr.url)
	end
end

local function row(state: State, i: number): Node
	local item = state.shown[i]
	local own = item.mr
	local text, tone, icon = "No merge request", "muted", "branch"
	if own then
		text, tone, icon = look.mr_state(own)
	end
	local sub = gitlab.short(item.project)
		.. " · "
		.. (if own then "!" .. own.iid .. " " .. gitlab.title(own) else "no merge request")
	return look.box(if item.key == state.cursor then "gl-row cur" else "gl-row", {
		look.box("gl-glyph", { look.icon(icon) }, { tone = tone, title = text }),
		look.box("gl-main", {
			look.box("gl-title", { look.text("gl-t", item.name) }),
			look.text("gl-sub", sub),
		}),
		look.box(
			"gl-cell ref",
			look.some(if item.branch then look.branch(item.branch, { title = item.branch }) else look.none("detached"))
		),
		look.box("gl-cell pipe", look.some(if own and own.pipeline then look.status(own.pipeline) else nil)),
		look.box("gl-when", { look.text("gl-t", gitlab.age(item.created) .. " ago") }),
	}, {
		id = rows.id(i),
		key = rows.id(i),
		title = item.path,
		actions = {
			click = "pick=" .. item.key,
			menu = keymap.menu("checkouts", if own then MENU else MENU_NO_MR, item.key),
		},
	})
end

local function list(state: State): Node
	local out: { Node } = {}
	if state.problem then
		local host = string.match(state.problem, "^Not signed in to (.+)%.$") or hosts.usual()
		table.insert(out, look.trouble(state.problem, host))
	end
	if not state.all then
		if not state.problem then
			table.insert(out, look.loading(8))
		end
	elseif #state.shown == 0 then
		table.insert(
			out,
			look.nothing(
				"branch",
				"No checkouts",
				if filter.active(state.filter) then "Nothing matches the filter." else nil
			)
		)
	end
	local counts: { [string]: number } = {}
	for _, item in state.shown do
		counts[state_of(item)] = (counts[state_of(item)] or 0) + 1
	end
	local group: string? = nil
	for i, item in state.shown do
		if state.tab == "all" and state_of(item) ~= group then
			group = state_of(item)
			for _, known in GROUPS do
				if known[1] == group then
					table.insert(
						out,
						look.box(
							"gl-group",
							{ look.text("gl-t", known[2]), look.count(counts[known[1]]) },
							{ key = "group-" .. known[1] }
						)
					)
				end
			end
		end
		table.insert(out, row(state, i))
	end
	return look.box("gl-rows", out, { key = "rows" })
end

local function dock_view(state: State): Node?
	local removal = state.removal
	if not removal then
		return nil
	elseif not removal.lines then
		return look.box("gl-ask", {
			look.box("gl-ask-t", { ui.progress(nil, "Checking what " .. removal.item.name .. " holds…") }),
			ui.button("Cancel", { keys = { "esc" }, variant = "quiet", actions = { click = "keep" } }),
		})
	end
	local what: { any } = { ui.span("Remove " .. removal.item.name .. "?  ", "strong") }
	for i, part in removal.lines do
		if i > 1 then
			table.insert(what, ui.span(" · ", "dim"))
		end
		table.insert(what, part)
	end
	return look.box("gl-ask", {
		look.box("gl-ask-t", { ui.text(what) }),
		ui.button("Keep", { keys = { "esc" }, variant = "quiet", actions = { click = "keep" } }),
		ui.button("Remove for good", { keys = { "y" }, variant = "danger", actions = { click = "remove" } }),
	})
end

local function toolbar(state: State): Node
	local tools: { Node } = { look.segmented(tabs_of(state), state.tab, "tab") }
	for _, node in filter.tools(state.filter, "Search checkouts", "checkouts") do
		table.insert(tools, node)
	end
	local fresh = look.freshness(false, state.fetched)
	table.insert(
		tools,
		look.box(if state.loading then "gl-reload busy" else "gl-reload", {
			look.tool(
				"repeat",
				keymap.tip("checkouts", "refresh", "Refresh") .. (if fresh ~= "" then "\n" .. fresh else ""),
				"refresh"
			),
		})
	)
	return look.box("gl-bar first", tools, { key = "bar" })
end

local M = {}

function M.typing(state: State): boolean
	return filter.typing(state.filter) or (state.sheet ~= nil and mr.typing(state.sheet.state))
end

-- A command of the window: for the sheet when it is open. A removal waiting
-- for `y` hears none.
function M.command(state: State, id: string, cx: BlockCx)
	state.help = false
	if state.sheet then
		sheet_press(state, state.sheet, id, nil)
	elseif not state.removal then
		press(state, cx, id, state.cursor)
	end
end

M.block = {
	font = "sans",

	init = function(cx: BlockCx, _args: { string }, saved: any): State
		local kept = cache.get("checkouts")
		local was: any = if type(saved) == "table" then saved else {}
		local state: State = {
			cx = cx,
			all = if kept then kept.value else nil,
			matching = {},
			shown = {},
			filter = filter.new(was.filter),
			tab = was.tab or "all",
			cursor = nil,
			sheet = nil,
			help = false,
			removal = nil,
			loading = false,
			fetched = if kept then kept.at else nil,
			problem = nil,
			timer = nil,
			closed = false,
		}
		refilter(state)
		refresh(state, cx)
		poll(state, cx)
		return state
	end,

	unmount = function(state: State)
		state.closed = true
		close_sheet(state)
		if state.timer then
			state.timer:cancel()
		end
	end,

	title = function(_state: State): string?
		return "Checkouts"
	end,

	view = function(state: State, _cx: BlockCx): BlockView
		local dock = dock_view(state)
		local main = look.some(toolbar(state), filter.chips(state.filter), list(state))
		return {
			main = ui.col({ look.box("gl", main, { key = "gl" }) }),
			dock = if dock then ui.col({ dock }) else nil,
			layer = if state.sheet
				then sheet_layer(state, state.sheet)
				elseif state.help then ui.col({ keymap.help("checkouts") })
				else filter.layer(state.filter, listed(state), describe),
		}
	end,

	key = function(state: State, key: Key, cx: BlockCx): boolean?
		if state.help then
			state.help = false
			return true
		elseif state.sheet then
			return sheet_key(state, state.sheet, key)
		end
		local removal = state.removal
		if removal then
			if key.ctrl or key.alt or key.meta then
				return false
			elseif key.name == "escape" then
				state.removal = nil
			elseif key.name == "y" and removal.lines then
				remove(state, cx, removal)
			else
				return false
			end
			return true
		end
		if filter.key(state.filter, key, listed(state), describe, cx) then
			refilter(state)
			return true
		elseif key.ctrl or key.alt or key.meta then
			return false
		end
		local moved = rows.move(state.shown, state.cursor, key)
		local id = keymap.action("checkouts", key)
		if moved then
			state.cursor = moved
			rows.reveal(cx, state.shown, moved)
		elseif id then
			press(state, cx, id, state.cursor)
		else
			return false
		end
		return true
	end,

	event = function(state: State, ev: UiEvent, cx: BlockCx)
		local sheet = state.sheet
		if state.help then
			state.help = false
		elseif ev.ev == "action" and ev.act == "sign-in" then
			ovnfs.ask_window(cx, "signin", ev.value)
		elseif sheet and ev.ev == "action" and ev.act == "pick" then
			local item = state.shown[rows.index(state.shown, ev.value)]
			if item then
				show_sheet(state, item)
			end
		elseif sheet then
			if
				ev.ev == "action"
				and (ev.act == "leave" or ev.act == "outside" or ev.act == "close")
				and not ev.value
			then
				close_sheet(state)
			elseif ev.ev == "action" and ev.act == "full-tab" then
				sheet_press(state, sheet, "full-tab", nil)
			else
				mr.event(sheet.state, ev)
			end
		elseif filter.event(state.filter, ev, listed(state), describe, cx) then
			refilter(state)
		elseif ev.ev ~= "action" then
			return
		elseif ev.act == "keep" then
			state.removal = nil
		elseif state.removal then
			if ev.act == "remove" and state.removal.lines then
				remove(state, cx, state.removal)
			end
		elseif ev.act == "tab" then
			show_tab(state, ev.value)
		elseif ev.act == "pick" then
			state.cursor = ev.value
			press(state, cx, "open-in-tab", ev.value)
		elseif ev.act then
			state.cursor = if ev.value then ev.value else state.cursor
			press(state, cx, ev.act, ev.value)
		end
	end,

	save = function(state: State): any
		return { tab = state.tab, filter = filter.save(state.filter) }
	end,
}

return M
