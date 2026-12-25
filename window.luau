--!strict
-- The window half: the widget with the merge request of the focused pane's
-- branch, the commands and their keys, and the tabs and reviews the blocks
-- ask for.

local cache = require("./cache")
local gitlab = require("./gitlab")
local hosts = require("./hosts")
local keymap = require("./keymap")

local TICK_MS = 60 * 1000
local KEEP_MS = 45 * 1000

-- `remote` is the server of the folder's repository, a GitLab or not.
type Answer = {
	remote: string?,
	host: string?,
	project: string?,
	branch: string?,
	mr: gitlab.Mr?,
	error: string?,
	at: number,
}

-- The last answer for each folder.
local answers: { [string]: Answer } = {}
local asking: { [string]: boolean } = {}

-- The pane of this id, nil when it is not in this window.
local function pane_at(cx: WindowCx, id: number?): PaneInfo?
	for _, pane in cx.session:panes() do
		if pane.pane == id then
			return pane
		end
	end
	return nil
end

local function is_own(pane: PaneInfo?): boolean
	return pane ~= nil and string.find(pane.block or "", "^gitlab%.") ~= nil
end

-- nil on a remote host too: `git` runs on this machine.
local function focused_cwd(cx: WindowCx): string?
	local pane = if cx.hosts:current().kind == "local" then pane_at(cx, cx.session:focused()) else nil
	return if pane and pane.cwd ~= "" then pane.cwd else nil
end

-- The repository and branch checked out in `cwd`.
local function repository(cwd: string, done: (found: Answer, cx: WindowCx) -> ())
	local script = 'git -C "$1" config --get remote.origin.url; git -C "$1" symbolic-ref --short -q HEAD'
	gitlab.run("/bin/sh", { "-c", script, "sh", cwd }, { timeout_ms = 10000 }, function(result, cx)
		local lines = string.split(result.stdout, "\n")
		local host, project = hosts.remote(lines[1])
		local authority = string.match(lines[1], "^%a[%w+]*://([^/]+)/") or string.match(lines[1], "^([^/:]+):")
		done({
			remote = if authority then string.match(authority, "([^@:]+):?%d*$") else nil,
			host = host,
			project = project,
			branch = if lines[2] ~= "" then lines[2] else nil,
			at = tern.now(),
		}, cx)
	end)
end

-- Which merge request belongs to the branch checked out in the focused
-- folder? GitLab is asked again after KEEP_MS, on another branch, or when
-- `fresh`: the merge request may just have changed.
local function ask(cx: WindowCx, fresh: boolean)
	local cwd = focused_cwd(cx)
	if not cwd or asking[cwd] then
		return
	end
	asking[cwd] = true
	repository(cwd, function(now)
		local kept = answers[cwd]
		local host, project, branch = now.host, now.project, now.branch
		if not host or not project or not branch then
			asking[cwd] = nil
			answers[cwd] = now
			tern.chrome.refresh()
		elseif
			kept
			and not fresh
			and not kept.error
			and kept.host == host
			and kept.project == project
			and kept.branch == branch
			and tern.now() - kept.at < KEEP_MS
		then
			asking[cwd] = nil
		else
			gitlab.by_branch(host, project, { branch }, function(found, err)
				asking[cwd] = nil
				now.mr, now.error, now.at = found[branch], err, tern.now()
				answers[cwd] = now
				tern.chrome.refresh()
			end)
		end
	end)
end

local function tick(cx: WindowCx?)
	ask(cx :: WindowCx, false)
	tern.timer(TICK_MS, tick)
end
tern.timer(200, tick)

local function on_change(_ev: any, cx: WindowCx)
	ask(cx, false)
end
tern.on("focus", on_change)
tern.on("cwd", on_change)
tern.on("git_changed", on_change)

tern.on("command_finished", function(ev: CommandFinishedEvent, cx: WindowCx)
	if string.find(ev.line, "^%s*git%s") or string.find(ev.line, "^%s*glab%s") then
		ask(cx, true)
	end
end)

local PIPELINE_TONES: { [string]: string } = { success = "ok", failed = "error", running = "accent" }

tern.chrome.widget("mr", {
	name = "Merge request",
	description = "The GitLab merge request of the focused pane's branch, and its pipeline",
	icon = "merge",
	render = function(pane: StatusPaneInfo?): WidgetView?
		local answer = pane and pane.cwd and answers[pane.cwd]
		if not answer or not answer.project then
			return nil
		end
		if gitlab.needs_sign_in(answer.error) then
			return {
				text = "GitLab: sign in",
				tone = "accent",
				title = answer.error,
				command = "plugin.gitlab.sign_in",
			}
		elseif answer.error then
			return { text = "GitLab ?", tone = "muted", title = answer.error, command = "plugin.gitlab.list_mrs" }
		end
		local mr = answer.mr
		if not mr then
			if not answer.branch or answer.branch == "main" or answer.branch == "master" then
				return nil
			end
			return {
				text = "no MR",
				tone = "muted",
				title = answer.branch .. " has no merge request",
				command = "plugin.gitlab.list_mrs",
			}
		end
		local pipeline = if mr.pipeline == "success" then "passed" else mr.pipeline
		local open = mr.state == "opened"
		local state = if not open
			then mr.state
			elseif mr.conflicts then "conflicts"
			elseif mr.draft then "draft"
			elseif mr.approved then "approved"
			else "open"
		local tone = if not open
			then "muted"
			elseif mr.conflicts then "error"
			else PIPELINE_TONES[mr.pipeline or ""] or "muted"
		return {
			text = "!" .. mr.iid .. " " .. (if open and not mr.conflicts and pipeline then pipeline else state),
			tone = tone,
			command = "plugin.gitlab.mr_detail",
			card = {
				{
					text = string.sub(
						mr.title,
						1,
						utf8.offset(mr.title, 120) and utf8.offset(mr.title, 120) :: number - 1 or -1
					),
					heading = true,
				},
				{ label = "State", text = state, tone = if mr.conflicts then "error" else nil },
				{
					label = "Pipeline",
					text = pipeline or "none",
					tone = PIPELINE_TONES[mr.pipeline or ""] or "muted",
					href = mr.pipeline_url,
				},
				{ label = "Branch", text = string.sub(mr.branch, 1, 200) },
			},
		}
	end,
})

-- Showing pages ------------------------------------------------------------

-- Tells the block in `pane` the user's chords, and what to do if anything:
-- `action`, or show the page `go`.
local function tell_block(cx: WindowCx, pane: number?, action: string?, go: hosts.Target?)
	local chords: { [string]: { [string]: string } } = { page = {}, checkouts = {} }
	for chord, ids in cx.actions:keys() do
		for _, id in ids do
			local scope, name = string.match(id, "^plugin%.gitlab%.(%a+)%-(.+)$")
			if scope and name and chords[scope] then
				chords[scope][name] = chord
			end
		end
	end
	cx.hosts:send(nil, { pane = pane, chords = chords, action = action, go = go })
end

-- The narrowest pane, in cells, that a block opens beside: half is left to each.
local SPLIT_COLS = 180

-- The focused pane when it is wide enough to share, else nil, for a tab. The
-- window has no call for a pane's size, but `tern inspect` tells it.
local function find_room(cx: WindowCx, done: (cx: WindowCx, beside: number?) -> ())
	local focused = pane_at(cx, cx.session:focused())
	if not focused or focused.floating then
		done(cx, nil)
		return
	end
	gitlab.run("tern", { "inspect", "--json" }, { timeout_ms = 1000 }, function(result, now: WindowCx?)
		local beside: number? = nil
		if result.status == 0 then
			for _, session in tern.json.decode(result.stdout).sessions do
				for _, tab in session.tabs do
					for _, pane in tab.blocks do
						if pane.id == focused.pane and (tonumber(pane.cols) or 0) >= SPLIT_COLS then
							beside = focused.pane
						end
					end
				end
			end
		end
		local after = now or cx
		done(after, if pane_at(after, beside) then beside else nil)
	end)
end

-- Right of the pane `beside`, else in a tab of its own.
local function open_block(cx: WindowCx, block: string, args: { string }?, beside: number?): number?
	local pane = if beside
		then cx:new_block("gitlab." .. block, args, "beside", { target = beside, dir = "right" })
		else cx:new_block("gitlab." .. block, args, "tab")
	if not pane then
		cx:toast("error", "GitLab is not available on this host", "Install the gitlab plugin there.")
	end
	return pane
end

local function args_of(target: hosts.Target): { string }
	return { target.kind, target.host, target.project, target.id, target.tab or "" }
end

-- The pane that shows lists: one per window, as each open one polls.
local list_pane: number? = nil

-- Focuses the pane `id` on `target`, if it still is a GitLab block.
local function reuse(cx: WindowCx, id: number?, target: hosts.Target): boolean
	local pane = pane_at(cx, id)
	if not pane or not is_own(pane) then
		return false
	end
	cx.layout:focus(pane.pane)
	tell_block(cx, pane.pane, nil, target)
	return true
end

local function show_list(cx: WindowCx, target: hosts.Target)
	if reuse(cx, list_pane, target) then
		return
	end
	find_room(cx, function(now, beside)
		-- Asked twice in a row, the first answer has opened it.
		if not reuse(now, list_pane, target) then
			list_pane = open_block(now, "page", args_of(target), beside)
		end
	end)
end

-- The pane each merge request, issue or pipeline was opened in.
local details: { [string]: number } = {}

-- Beside the focused pane or in a tab, as there is room, or floating over it.
local function show_detail(cx: WindowCx, target: hosts.Target, how: "room" | "float")
	local key = table.concat({ target.kind, target.host, target.project, target.id }, " ")
	if reuse(cx, details[key], target) then
		return
	end
	if how == "room" then
		find_room(cx, function(now, beside)
			if not reuse(now, details[key], target) then
				details[key] = open_block(now, "page", args_of(target), beside) :: any
			end
		end)
		return
	end
	local over = cx.session:focused()
	local opened = open_block(cx, "page", args_of(target), over)
	if not opened then
		return
	end
	details[key] = opened
	if over then
		cx.layout:float(opened, over, "tr", { focus = true, size = { 0.64, 0.9 } })
		cx.layout:focus(opened)
	end
end

local function show(cx: WindowCx, target: hosts.Target)
	if target.id == "" then
		show_list(cx, target)
	else
		show_detail(cx, target, "room")
	end
end

-- Commands -----------------------------------------------------------------

-- Runs `with` the repository of the focused folder, if it is one on GitLab.
local function in_repository(cx: WindowCx, with: (cx: WindowCx, host: string, project: string) -> ())
	local cwd = focused_cwd(cx)
	local known = cwd and answers[cwd]
	if known and known.host and known.project then
		with(cx, known.host, known.project)
	elseif cwd then
		repository(cwd, function(found, now)
			with(now, found.host or hosts.usual(), found.project or "")
		end)
	else
		with(cx, hosts.usual(), "")
	end
end

-- In a GitLab block the list is of the project shown there, elsewhere of the
-- focused folder's, or the user's own when that is not on GitLab.
local function list(kind: string, action: string): (WindowCx) -> ()
	return function(cx: WindowCx)
		local focused = pane_at(cx, cx.session:focused())
		if focused and focused.block == "gitlab.page" then
			tell_block(cx, focused.pane, action)
			return
		end
		in_repository(cx, function(now, host, project)
			show_list(now, { kind = kind, host = host, project = project, id = "" })
		end)
	end
end

local function mine(kind: string): (WindowCx) -> ()
	return function(cx: WindowCx)
		show_list(cx, { kind = kind, host = hosts.usual(), project = "", id = "" })
	end
end

local LISTS: { CommandDef } = {
	{ id = "list_mrs", title = "List merge requests", icon = "pull", run = list("mrs", "list-merge-requests") },
	{ id = "list_issues", title = "List issues", icon = "issue", run = list("issues", "list-issues") },
	{ id = "list_pipelines", title = "List pipelines", icon = "run", run = list("pipelines", "list-pipelines") },
	{ id = "my_mrs", title = "List my merge requests", icon = "pull", keys = { "ctrl+alt+m" }, run = mine("mrs") },
	{ id = "my_issues", title = "List my issues", icon = "issue", run = mine("issues") },
}
for _, command in LISTS do
	tern.command(command)
end

tern.command({
	id = "checkouts",
	title = "Show ovnfs checkouts",
	icon = "branch",
	keys = { "ctrl+alt+c" },
	run = function(cx: WindowCx)
		local function focus(now: WindowCx): boolean
			for _, pane in now.session:panes() do
				if pane.block == "gitlab.checkouts" then
					now.layout:focus(pane.pane)
					return true
				end
			end
			return false
		end
		if focus(cx) then
			return
		end
		find_room(cx, function(now, beside)
			if not focus(now) then
				open_block(now, "checkouts", nil, beside)
			end
		end)
	end,
})

local function with_mr(missing: string, run: (cx: WindowCx, mr: gitlab.Mr) -> boolean): (WindowCx) -> ()
	return function(cx: WindowCx)
		local answer = answers[focused_cwd(cx) or ""]
		if not answer or not answer.mr or not run(cx, answer.mr) then
			cx:toast("info", missing)
		end
	end
end

tern.command({
	id = "mr_detail",
	title = "Show this branch's merge request",
	icon = "merge",
	keys = { "ctrl+alt+d" },
	run = with_mr("This branch has no merge request", function(cx, mr)
		show_detail(cx, { kind = "mr", host = mr.host, project = mr.project, id = mr.iid }, "float")
		return true
	end),
})

tern.command({
	id = "open_mr",
	title = "Open this branch's merge request in the browser",
	icon = "merge",
	run = with_mr("This branch has no merge request", function(cx, mr)
		cx:open(mr.url)
		return true
	end),
})

tern.command({
	id = "open_pipeline",
	title = "Show this branch's pipeline",
	icon = "run",
	run = with_mr("This branch has no pipeline", function(cx, mr)
		local target = if mr.pipeline_url then hosts.web(mr.pipeline_url) else nil
		if target then
			show_detail(cx, target, "room")
		elseif mr.pipeline_url then
			cx:open(mr.pipeline_url)
		end
		return mr.pipeline_url ~= nil
	end),
})

-- The project a direct-navigation command acts on: the focused GitLab block's
-- explicit scope, else the focused folder's repository (nested folders work:
-- git finds the root). A missing project is reported before asking for an id.
local function with_project(cx: WindowCx, with: (cx: WindowCx, host: string, project: string) -> ())
	local focused = pane_at(cx, cx.session:focused())
	local function missing(now: WindowCx)
		now:toast(
			"info",
			"No GitLab project here",
			if focused and focused.block == "gitlab.page"
				then "Open a project in this GitLab block first."
				else "Focus a folder in a GitLab repository."
		)
	end
	local function from_cwd(now: WindowCx)
		local cwd = focused_cwd(now)
		if not cwd then
			missing(now)
			return
		end
		local known = answers[cwd]
		if known and known.host and known.project then
			with(now, known.host, known.project)
			return
		end
		repository(cwd, function(found, after)
			if found.host and found.project then
				with(after, found.host, found.project)
			else
				missing(after)
			end
		end)
	end
	if focused and focused.block == "gitlab.page" then
		cx.hosts:send(nil, { pane = focused.pane, get = "scope" }):next(function(scope, err, now)
			if not now then
				return
			end
			if not err and scope and scope.host and scope.project and scope.project ~= "" then
				with(now, scope.host, scope.project)
			else
				from_cwd(now)
			end
		end)
	else
		from_cwd(cx)
	end
end

local function id_number(text: string?, mark: string): string?
	local seen, digits = string.match(text or "", "^%s*([!#~]?)%s*(%d+)%s*$")
	if not digits or (seen ~= "" and seen ~= mark) or #digits > 15 then
		return nil
	end
	local n = tonumber(digits)
	if not n or n < 1 then
		return nil
	end
	return tostring(math.floor(n))
end

local function by_id(
	kind: string,
	id: string,
	title: string,
	icon: string,
	invalid: string,
	mark: string,
	example: string
)
	tern.command({
		id = id,
		title = title,
		icon = icon,
		run = function(cx: WindowCx)
			with_project(cx, function(now, host, project)
				now:prompt({
					placeholder = example .. " in " .. project,
					icon = icon,
					action = "open",
				}):next(function(text, _err, after)
					if not text or not after then
						return
					end
					local number = id_number(text, mark)
					if not number then
						after:toast("error", invalid, "For example, " .. example .. ".")
						return
					end
					show_detail(after, { kind = kind, host = host, project = project, id = number, tab = nil }, "room")
				end)
			end)
		end,
	})
end

by_id("mr", "mr_by_id", "Open merge request by number…", "pull", "Enter a merge request number", "!", "!2614")
by_id("issue", "issue_by_id", "Open issue by number…", "issue", "Enter an issue number", "#", "#42")
by_id("pipeline", "pipeline_by_id", "Open pipeline by ID…", "run", "Enter a pipeline ID", "#", "#68640")

-- The actions of the blocks, as commands. They have no default chords: one
-- would take its letter away from the text typed in a block. The blocks know
-- their own keys, these are for the palette and for the user's chords.
local SCOPES: { [string]: string } = { page = "GitLab", checkouts = "Checkouts" }
for scope, title in SCOPES do
	for _, action in keymap.ACTIONS[scope] do
		tern.command({
			id = scope .. "-" .. action.id,
			title = title .. ": " .. keymap.label(action),
			block = "gitlab." .. scope,
			run = function(cx: WindowCx)
				tell_block(cx, cx.session:focused(), action.id)
			end,
		})
	end
end

tern.on("focus", function(_ev: any, cx: WindowCx)
	local focused = cx.session:focused()
	if is_own(pane_at(cx, focused)) then
		tell_block(cx, focused)
	end
end)

-- Signing in ---------------------------------------------------------------

-- The pane asking for the token, while it is open.
local signing_in: { pane: number, host: string }? = nil

local function sign_in(cx: WindowCx, host: string)
	if cx.hosts:current().kind ~= "local" then
		cx:toast("info", "Sign in to GitLab on that machine", "Run this in a Tern window there.")
	elseif signing_in then
		cx.layout:focus(signing_in.pane)
	elseif not string.find(host, "^[%w%.%-]+:?%d*$") then
		cx:toast("error", "That is no host name", "Type one like gitlab.example.com.")
	else
		local script = string.gsub(tern.plugin.dir .. "/signin.sh", "'", "'\\''")
		local command = string.format("/bin/sh '%s' %s '%s'", script, host, hosts.address(host, ""))
		local pane = cx.layout:new_tab({ command = command })
		signing_in = if pane then { pane = pane, host = host } else nil
	end
end

-- The focused folder's server is offered: a GitLab on a domain of its own is
-- not known to be one before the user signs in to it.
tern.command({
	id = "sign_in",
	title = "Sign in to GitLab",
	icon = "user",
	run = function(cx: WindowCx)
		local answer = answers[focused_cwd(cx) or ""]
		local remote = answer and answer.remote
		cx:prompt({
			value = answer and answer.host or (if remote and remote ~= "github.com" then remote else hosts.DEFAULT),
			placeholder = "gitlab.com, or your own GitLab's domain",
			icon = "merge",
			action = "sign in",
		}):next(function(text, _err, now)
			local host = text and string.match(string.gsub(text, "^%s*%a+://", ""), "^%s*([^/%s]+)")
			if host and now then
				sign_in(now, string.lower(host))
			end
		end)
	end,
})

-- The script's pane closes once it is done, or when the user gave up.
tern.on("pane_closed", function(ev: { pane: number }, cx: WindowCx)
	if not signing_in or ev.pane ~= signing_in.pane then
		return
	end
	local host = signing_in.host
	signing_in = nil
	gitlab.run("glab", { "api", "user", "--hostname", host }, { timeout_ms = 30000 }, function(result, now: WindowCx?)
		if now and result.status == 0 then
			now:toast("success", "Signed in to " .. host .. " as " .. tern.json.decode(result.stdout).username)
		end
	end)
	ask(cx, true)
	for _, pane in cx.session:panes() do
		if is_own(pane) then
			tell_block(cx, pane.pane, "refresh")
		end
	end
end)

-- Reviews ------------------------------------------------------------------

-- A merge request in Tern's Review, which opens over a tab whose shell is in
-- the repository. That tab goes with the review unless its shell was used.
type Review = {
	key: string,
	origin: number, -- the pane it was asked from
	shell: number,
	used: boolean,
	pane: number?, -- the review itself, once it is there
	noted: boolean,
	to: string?, -- the file to show; the review opens on its first one
	from: string?, -- where the search for `to` began
}

-- By the name of their checkout.
local reviews: { [string]: Review } = {}

-- Shows the threads once the review is on the merge request's changes, and goes
-- on to the wanted file. It has no call for a file, only for the next one.
local function lead(cx: WindowCx, review: Review)
	local pane = review.pane :: number
	local shown = cx.git:review(pane)
	if not shown or not shown.path or shown.source.kind ~= "worktree" or shown.source.side ~= "staged" then
		return
	end
	if not review.noted then
		local kept = cache.from_file("review " .. review.key)
		review.noted = true
		if kept then
			cx.git:annotate(pane, {
				repo = shown.repo,
				source = shown.source,
				notes = kept.value.notes,
				files = kept.value.files,
			})
		end
	end
	if not review.to then
		return
	elseif shown.path == review.to or shown.path == review.from or cx.session:focused() ~= pane then
		review.to = nil
	else
		review.from = review.from or shown.path
		cx:action("git.next_file")
	end
end

local function open_review(cx: WindowCx, origin: number, path: string, file: string, key: string)
	local name = string.match(path, "[^/]+$") or path
	local open = reviews[name]
	if open and open.pane then
		open.noted, open.to, open.from = false, file, nil
		cx.layout:focus(open.pane)
		lead(cx, open)
		return
	end
	local shell = cx.layout:new_tab({ cwd = path })
	if shell then
		reviews[name] = {
			key = key,
			origin = origin,
			shell = shell,
			used = false,
			pane = nil,
			noted = false,
			to = file,
			from = nil,
		}
		cx:action("review_changes")
	end
end

tern.on("review_changed", function(ev: ReviewChangedEvent, cx: WindowCx)
	local shown = cx.git:review(ev.pane)
	local review = shown and reviews[string.match(shown.repo, "[^/]+$") or ""]
	if review and (review.pane or ev.pane) == ev.pane then
		review.pane = ev.pane
		lead(cx, review)
	end
end)

tern.on("command_started", function(ev: { pane: number }, _cx: WindowCx)
	for _, review in reviews do
		if review.shell == ev.pane then
			review.used = true
		end
	end
end)

tern.on("pane_closed", function(ev: { pane: number }, cx: WindowCx)
	for name, review in reviews do
		if ev.pane == review.shell then
			reviews[name] = nil
		elseif ev.pane == review.pane then
			reviews[name] = nil
			if not review.used then
				cx.layout:close(review.shell)
				for _, pane in cx.session:panes() do
					if pane.pane == review.origin then
						cx.layout:focus(review.origin)
					end
				end
			end
		end
	end
end)

-- What the blocks ask for, by the verb in the address.
local VERBS: { [string]: (cx: WindowCx, what: string, from: number) -> () } = {
	signin = sign_in,
	tab = function(cx, what)
		cx.layout:new_tab({ cwd = what })
	end,
	diff = function(cx, what)
		cx.layout:new_tab({ cwd = what })
		cx:action("review_changes")
	end,
	review = function(cx, what, from)
		local path, file, key = table.unpack(string.split(what, "\n"))
		open_review(cx, from, path, file, key)
	end,
	page = function(cx, what)
		local kind, host, project, id, tab = table.unpack(string.split(what, "\n"))
		show(cx, { kind = kind, host = host, project = project, id = id, tab = if tab ~= "" then tab else nil })
	end,
}

tern.route.link(function(link: LinkRequest, cx: WindowCx): RouteDecision?
	local verb, encoded = string.match(link.url, "^tern%-gitlab:(%a+)%?(.+)$")
	if verb and encoded and VERBS[verb] then
		local what = string.gsub(encoded, "%%(%x%x)", function(hex)
			return string.char(tonumber(hex, 16) :: number)
		end)
		VERBS[verb](cx, what, link.pane)
		return { handled = true }
	end
	-- The blocks open the web page on purpose, and so does ⌥-click.
	local target = if link.mods.alt or is_own(pane_at(cx, link.pane)) then nil else hosts.web(link.url)
	if target then
		show(cx, target)
		return { handled = true }
	end
	return nil
end)
