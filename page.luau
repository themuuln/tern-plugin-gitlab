--!strict
-- The `page` block: lists, merge requests, issues and pipelines, one at a time
-- with a history, as Tern's GitHub block is.

local cache = require("./cache")
local desk = require("./desk")
local feed = require("./feed")
local filter = require("./filter")
local gitlab = require("./gitlab")
local hosts = require("./hosts")
local issue = require("./issue")
local keymap = require("./keymap")
local lists = require("./lists")
local look = require("./look")
local mr = require("./mr")
local ovnfs = require("./ovnfs")
local pipeline = require("./pipeline")
local rows = require("./rows")

local ui = tern.ui

local MOST_VISITS = 30
local RECENT = 12

-- What each view module has.
type View = {
	open: (cx: BlockCx, target: hosts.Target, shell: desk.Shell, saved: any) -> any,
	close: (state: any) -> (),
	title: (state: any) -> string,
	url: (state: any) -> string,
	typing: (state: any) -> boolean,
	press: (state: any, id: string, key: string?) -> boolean,
	key: (state: any, key: Key) -> boolean,
	event: (state: any, ev: UiEvent) -> boolean,
	main: (state: any) -> { Node },
	dock: (state: any) -> Node?,
	layer: (state: any) -> Node?,
	ahead: ((target: hosts.Target) -> ())?,
}

type Visit = { target: hosts.Target, view: View, state: any }

type State = {
	cx: BlockCx,
	visits: { Visit },
	at: number,
	jump: { query: string, selected: string? }?, -- the open project picker
	projects: { hosts.Target }, -- the user's, for the picker
	asked: boolean, -- for them
	help: boolean,
	closed: boolean,
}

local VIEWS: { [string]: View } = {
	mrs = lists :: any,
	issues = lists :: any,
	pipelines = lists :: any,
	mr = mr :: any,
	issue = issue :: any,
	pipeline = pipeline :: any,
}

local LIST_OF: { [string]: string } = { mr = "mrs", issue = "issues", pipeline = "pipelines" }
local LIST_ACTIONS: { [string]: string } =
	{ ["list-merge-requests"] = "mrs", ["list-issues"] = "issues", ["list-pipelines"] = "pipelines" }
local function is_list(kind: string): boolean
	return kind == "mrs" or kind == "issues" or kind == "pipelines"
end

local M = {}

local function current(state: State): Visit
	return state.visits[state.at]
end

local function list_target(kind: string, host: string, project: string): hosts.Target
	return { kind = kind, host = host, project = project, id = "", tab = nil }
end

-- The projects shown last, newest first.
local function recent(): { hosts.Target }
	local kept = cache.get("recent")
	return if kept then kept.value else {}
end

local function remember(target: hosts.Target)
	if target.project == "" then
		return
	end
	local out = { list_target("mrs", target.host, target.project) }
	for _, one in recent() do
		if (one.host ~= target.host or one.project ~= target.project) and #out < RECENT then
			table.insert(out, one)
		end
	end
	cache.put("recent", out)
end

local go: (state: State, target: hosts.Target) -> ()
local move: (state: State, step: number) -> boolean

local function visit(state: State, target: hosts.Target, saved: any): Visit
	local view = VIEWS[target.kind] or VIEWS.mrs
	local own: Visit
	local shell: desk.Shell = {
		scope = "page",
		go = function(to)
			go(state, to)
		end,
		back = function()
			move(state, -1)
		end,
		changed = function()
			for _, other in state.visits do
				if other ~= own then
					other.state.feed.fetched = nil
				end
			end
		end,
	}
	shell.ahead = function(to)
		local next = VIEWS[to.kind]
		if next and next.ahead then
			next.ahead(to)
		end
	end
	own = { target = target, view = view, state = nil }
	own.state = view.open(state.cx, target, shell, saved)
	remember(target)
	return own
end

local function drop(state: State, from: number, to: number)
	for i = to, from, -1 do
		local gone = table.remove(state.visits, i)
		if gone then
			gone.view.close(gone.state)
		end
	end
end

function go(state: State, target: hosts.Target)
	local now = current(state)
	local same = now.target.kind == target.kind
		and now.target.host == target.host
		and now.target.project == target.project
		and now.target.id == target.id
	if same then
		if target.tab and target.tab ~= now.target.tab then
			now.view.event(now.state, { ev = "action", id = "", act = "tab", value = target.tab } :: any)
		end
		return
	end
	feed.sleep(now.state.feed)
	drop(state, state.at + 1, #state.visits)
	table.insert(state.visits, visit(state, target, nil))
	if #state.visits > MOST_VISITS then
		drop(state, 1, 1)
	end
	state.at = #state.visits
	state.cx:render()
	state.cx:frame({ { "scroll", "main", "start" } })
end

function move(state: State, step: number): boolean
	local to = state.at + step
	if not state.visits[to] then
		return false
	end
	feed.sleep(current(state).state.feed)
	state.at = to
	local now = current(state)
	feed.wake(now.state.feed)
	local cursor = now.state.cursor
	state.cx:render()
	if LIST_OF[now.target.kind] == nil and cursor then
		rows.reveal(state.cx, now.state.shown, cursor)
	else
		state.cx:frame({ { "scroll", "main", "start" } })
	end
	return true
end

-- Shows the item after or before this one in the list it was opened from.
local function step_item(state: State, step: number)
	local now, before = current(state), state.visits[state.at - 1]
	if not before or before.view ~= VIEWS.mrs then
		state.cx:toast("info", "Opened from no list")
		return
	end
	local target = lists.neighbor(before.state, now.target, step)
	if not target then
		return
	end
	target.tab = now.target.tab
	drop(state, state.at, #state.visits)
	table.insert(state.visits, visit(state, target, nil))
	state.cx:render()
	state.cx:frame({ { "scroll", "main", "start" } })
end

-- Going to a project -------------------------------------------------------

local PROJECTS = [[
{ projects(membership: true, first: 100, sort: "latest_activity_desc") { nodes { fullPath } } }]]

local function open_goto(state: State)
	state.jump = { query = "", selected = nil }
	if state.asked then
		return
	end
	state.asked = true
	for _, host in hosts.known() do
		if host.signed_in then
			gitlab.graphql(host.name, PROJECTS, nil, function(data)
				if data and data.projects and not state.closed then
					for _, node in data.projects.nodes do
						table.insert(state.projects, list_target("mrs", host.name, node.fullPath))
					end
					state.cx:render()
				end
			end)
		end
	end
end

type Place = { id: string, label: string, icon: string, target: hosts.Target, group: string }

-- What the picker offers for what is typed.
local function places(state: State): { Place }
	local out: { Place } = {}
	local menu = state.jump
	if not menu then
		return out
	end
	local wanted = string.lower(menu.query)
	local seen: { [string]: boolean } = {}
	local function add(group: string, icon: string, target: hosts.Target, label: string)
		local id = target.host .. "/" .. target.project
		if not seen[id] and string.find(string.lower(label .. " " .. target.host), wanted, 1, true) then
			seen[id] = true
			table.insert(out, { id = id, label = label, icon = icon, target = target, group = group })
		end
	end
	for _, one in recent() do
		add("recent", "clock", one, one.project)
	end
	for _, host in hosts.known() do
		if host.signed_in then
			add("mine", "user", list_target("mrs", host.name, ""), "My work")
		end
	end
	for _, one in state.projects do
		add("projects", "folder", one, one.project)
	end
	local typed = hosts.typed(menu.query, current(state).target.host)
	if typed and not seen[typed.host .. "/" .. typed.project] then
		table.insert(out, { id = "typed", label = menu.query, icon = "forward", target = typed, group = "typed" })
	end
	return out
end

local function chosen(all: { Place }, id: string?): number
	for i, place in all do
		if place.id == id then
			return i
		end
	end
	return 1
end

local function accept(state: State, place: Place?)
	if place then
		state.jump = nil
		go(state, place.target)
	end
end

local function goto_key(state: State, key: Key): boolean
	local menu = state.jump :: any
	local all = places(state)
	local at = chosen(all, menu.selected)
	if key.name == "escape" then
		state.jump = nil
	elseif key.name == "enter" then
		accept(state, all[at])
	elseif key.name == "down" or key.name == "up" then
		local place = all[(at - 1 + (if key.name == "down" then 1 else -1)) % math.max(1, #all) + 1]
		menu.selected = place and place.id
	else
		local query = filter.edited(menu.query, key)
		if not query then
			return not (key.ctrl or key.alt or key.meta)
		end
		menu.query, menu.selected = query, nil
	end
	return true
end

local function goto_event(state: State, ev: UiEvent)
	local menu = state.jump :: any
	local all = places(state)
	if ev.ev == "select" or ev.ev == "activate" then
		accept(state, all[chosen(all, ev.item)])
	elseif ev.ev == "action" and ev.act == "accept" then
		accept(state, all[chosen(all, menu.selected)])
	elseif ev.ev == "action" and ev.act == "clear" then
		menu.query, menu.selected = "", nil
	elseif ev.ev == "action" and ev.act == "close" then
		state.jump = nil
	end
end

local GROUPS = {
	{ "typed", "Go to" },
	{ "recent", "Recent" },
	{ "mine", "Mine" },
	{ "projects", "Projects" },
}

local function goto_layer(state: State): Node
	local menu = state.jump :: any
	local all = places(state)
	local items: { any }, order: { any } = {}, {}
	for _, group in GROUPS do
		local began = false
		for _, place in all do
			if place.group == group[1] then
				if not began then
					began = true
					table.insert(order, { group = group[1], label = group[2] })
				end
				table.insert(items, {
					id = place.id,
					label = place.label,
					icon = place.icon,
					facts = { host = place.target.host },
				})
				table.insert(order, place.id)
			end
		end
	end
	local selected = all[chosen(all, menu.selected)]
	return ui.col({
		ui.node("picker", {
			key = "goto",
			size = "md",
			title = "Go to a project",
			noun = "projects",
			placeholder = "group/project or an address…",
			query = menu.query,
			items = items,
			order = order,
			selected = if selected then selected.id else nil,
			columns = { { id = "host" } },
			actions = {
				{ id = "close", label = "Close", keys = { "escape" } },
				{ id = "accept", label = "Open", keys = { "enter" }, primary = true },
			},
		}),
	})
end

-- Drawing ------------------------------------------------------------------

local function crumbs(state: State): { Node }
	local now = current(state)
	local to = now.target
	local group, name = string.match(to.project, "^(.*/)([^/]+)$")
	local kind = LIST_OF[to.kind] or to.kind
	local kinds: { any } = {}
	for _, list in { "mrs", "issues", "pipelines" } do
		table.insert(kinds, { list, lists.TITLES[list] })
	end
	return look.some(
		look.box("gl-crumb", {
			look.text("gl-crumb-g", group or ""),
			look.text("gl-crumb-n", name or "My work"),
		}, {
			key = "project",
			title = keymap.tip("page", "go-to-project", "Go to a project"),
			attrs = { role = "button" },
			actions = { click = "go-to-project" },
		}),
		look.text("gl-crumb-s", "›"),
		look.segmented(kinds, kind, "list-kind", "kinds"),
		if to.id ~= "" then look.text("gl-crumb-s", "›") else nil,
		if to.id ~= "" then look.text("gl-crumb-i", (if to.kind == "mr" then "!" else "#") .. to.id) else nil
	)
end

local function toolbar(state: State): Node
	local now = current(state)
	local of = now.state.feed
	local caption = if of.loading then "Refreshing…" else "Refresh"
	local fresh = look.freshness(false, of.fetched)
	return look.box("gl-top", {
		look.box("gl-nav", {
			look.tool("back", keymap.tip("page", "go-back", "Back"), "go-back", state.at == 1),
			look.tool("chev-r", keymap.tip("page", "go-forward", "Forward"), "go-forward", state.at == #state.visits),
		}),
		look.box("gl-crumbs", crumbs(state), { key = "crumbs" }),
		look.box("gl-sp"),
		look.text("gl-host", now.target.host),
		look.box(if of.loading then "gl-reload busy" else "gl-reload", {
			look.tool(
				"reload",
				keymap.tip("page", "refresh", caption) .. (if fresh ~= "" then "\n" .. fresh else ""),
				"refresh"
			),
		}),
		look.tool("open", keymap.tip("page", "open-in-browser", "Open in browser"), "browse"),
	}, { key = "top" })
end

-- The block ----------------------------------------------------------------

function M.typing(state: State): boolean
	local now = current(state)
	return state.jump ~= nil or now.view.typing(now.state)
end

-- Switching between a project's merge requests, issues and pipelines keeps
-- the same project and replaces a list page in place; the back history comes
-- back from a detail page instead.
local function switch_list(state: State, kind: string)
	if not is_list(kind) then
		return
	end
	local now = current(state)
	if now.target.kind == kind then
		return
	end
	local target = list_target(kind, now.target.host, now.target.project)
	if is_list(now.target.kind) then
		feed.sleep(now.state.feed)
		if state.at < #state.visits then
			drop(state, state.at + 1, #state.visits)
		end
		drop(state, state.at, state.at)
		state.visits[state.at] = visit(state, target, nil)
		state.cx:render()
		state.cx:frame({ { "scroll", "main", "start" } })
	else
		go(state, target)
	end
end

local function press(state: State, id: string, key: string?): boolean
	local now = current(state)
	if id == "help" then
		state.help = true
	elseif id == "go-back" then
		move(state, -1)
	elseif id == "go-forward" then
		move(state, 1)
	elseif id == "go-to-project" then
		open_goto(state)
	elseif LIST_ACTIONS[id] then
		switch_list(state, (LIST_ACTIONS :: any)[id])
	elseif now.view.press(now.state, id, key) then
		return true
	elseif id == "open-in-browser" then
		state.cx:open(now.view.url(now.state))
	elseif id == "copy-link" then
		desk.copy(state.cx, "the link", now.view.url(now.state))
	else
		return false
	end
	return true
end

-- A command of the window.
function M.command(state: State, id: string, _cx: BlockCx)
	state.help = false
	press(state, id, nil)
end

function M.go(state: State, target: hosts.Target)
	state.help, state.jump = false, nil
	go(state, target)
end

function M.target(state: State): hosts.Target
	return current(state).target
end

local function target_from(args: { string }): hosts.Target
	local kind, host = args[1] or "", args[2] or ""
	return {
		kind = if VIEWS[kind] then kind else "mrs",
		host = if host ~= "" then host else hosts.usual(),
		project = args[3] or "",
		id = args[4] or "",
		tab = if args[5] ~= "" then args[5] else nil,
	}
end

-- A new block opened without an explicit target (from the palette or a new
-- pane) starts on the focused folder's GitLab project when it is one.
local function detect_repo(state: State)
	local cwd = state.cx.cwd
	if not cwd or cwd == "" then
		return
	end
	local script = 'git -C "$1" config --get remote.origin.url'
	gitlab.run("/bin/sh", { "-c", script, "sh", cwd }, { timeout_ms = 10000 }, function(result)
		if state.closed or result.status ~= 0 then
			return
		end
		local url = string.match(result.stdout, "^[^\r\n]+") or ""
		local host, project = hosts.remote(url)
		if not host or not project or project == "" then
			return
		end
		local first = state.visits[1] and state.visits[1].target
		if state.at ~= 1 or #state.visits ~= 1 or not first or first.kind ~= "mrs" or first.id ~= "" or first.project ~= "" then
			return
		end
		go(state, { kind = "mrs", host = host, project = project, id = "", tab = nil })
	end)
end

M.block = {
	font = "sans",

	init = function(cx: BlockCx, args: { string }, saved: any): State
		local kept = type(saved) == "table" and saved.target
		local state: State = {
			cx = cx,
			visits = {},
			at = 1,
			jump = nil,
			projects = {},
			asked = false,
			help = false,
			closed = false,
		}
		local target = if kept then kept else target_from(args)
		state.visits[1] = visit(state, target, if kept then saved.view else nil)
		if not kept and #args == 0 then
			detect_repo(state)
		end
		return state
	end,

	unmount = function(state: State)
		state.closed = true
		drop(state, 1, #state.visits)
	end,

	title = function(state: State): string?
		local now = current(state)
		return now.view.title(now.state)
	end,

	view = function(state: State, _cx: BlockCx): BlockView
		local now = current(state)
		local out: { Node } = { toolbar(state) }
		for _, node in now.view.main(now.state) do
			table.insert(out, node)
		end
		local dock = now.view.dock(now.state)
		return {
			main = ui.col({ look.box("gl", out, { key = "gl" }) }),
			dock = if dock then ui.col({ dock }) else nil,
			layer = if state.help
				then ui.col({ keymap.help("page", now.target.kind) })
				elseif state.jump then goto_layer(state)
				else now.view.layer(now.state),
		}
	end,

	key = function(state: State, key: Key, _cx: BlockCx): boolean?
		local now = current(state)
		if state.help then
			state.help = false
			return true
		elseif state.jump then
			return goto_key(state, key)
		elseif now.view.typing(now.state) then
			return now.view.key(now.state, key)
		end
		-- `m`, `d` and the like are actions here; movement and what a view does
		-- with a key itself come first.
		if now.view.key(now.state, key) then
			return true
		end
		local id = keymap.action("page", key, now.target.kind)
		if id then
			return press(state, id, nil)
		elseif key.ctrl or key.alt or key.meta then
			return false
		elseif key.name == "escape" then
			if state.at > 1 then
				return move(state, -1)
			elseif now.target.id ~= "" then
				state.cx:exit(0)
				return true
			end
			return false
		elseif (key.text == "[" or key.text == "]") and now.target.id ~= "" then
			step_item(state, if key.text == "]" then 1 else -1)
			return true
		end
		return false
	end,

	event = function(state: State, ev: UiEvent, cx: BlockCx)
		local now = current(state)
		local act = ev.act or ""
		if state.help then
			state.help = false
		elseif state.jump and ev.id == "layer.goto" then
			goto_event(state, ev)
		elseif ev.ev == "action" and ev.act == "sign-in" then
			ovnfs.ask_window(cx, "signin", ev.value)
		elseif ev.ev == "action" and ev.act == "browse" then
			cx:open(now.view.url(now.state))
		elseif ev.ev == "action" and ev.act == "list-kind" and ev.value then
			switch_list(state, ev.value)
		elseif
			ev.ev == "action"
			and not ev.value
			and (LIST_ACTIONS[act] or table.find({ "go-back", "go-forward", "go-to-project" }, act))
		then
			press(state, act, nil)
		elseif not now.view.event(now.state, ev) and ev.ev == "action" then
			press(state, act, ev.value)
		end
	end,

	save = function(state: State): any
		local now = current(state)
		return {
			target = now.target,
			view = if now.view == VIEWS.mrs then lists.save(now.state) else nil,
		}
	end,
}

return M
