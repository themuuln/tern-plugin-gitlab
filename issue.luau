--!strict
-- An issue: its conversation, and closing and reopening it.

local desk = require("./desk")
local feed = require("./feed")
local gitlab = require("./gitlab")
local hosts = require("./hosts")
local keymap = require("./keymap")
local lists = require("./lists")
local look = require("./look")
local rows = require("./rows")
local talk = require("./talk")

local POLL_MS = 2 * 60 * 1000

local QUERY = [[
query($p: ID!, $iid: String!) { project(fullPath: $p) { issue(iid: $iid) {
  ...I id description dueDate weight
  userPermissions { createNote updateIssue }
  relatedMergeRequests(first: 20) { nodes { iid title state draft project { fullPath } } }
]] .. talk.DISCUSSIONS .. [[
} } currentUser { username } }
]] .. gitlab.ISSUE

export type State = {
	cx: BlockCx,
	shell: desk.Shell,
	target: hosts.Target,
	issue: gitlab.Issue?,
	raw: any, -- the QUERY's issue
	me: string?,
	desk: desk.Desk,
	talk: talk.Talk,
	feed: feed.Feed,
}

local M = {}

local function name_of(target: hosts.Target): string
	return table.concat({ "issue", target.host, target.project, target.id }, "\n")
end

local function ask(target: hosts.Target, done: feed.Done)
	gitlab.graphql(target.host, QUERY, { p = target.project, iid = target.id }, function(data, err)
		if data and not (data.project and data.project.issue) then
			done(nil, gitlab.missing(target.host, data, "issue"))
		else
			done(data, err)
		end
	end)
end

function M.ahead(target: hosts.Target)
	feed.ahead(name_of(target), function(done)
		ask(target, done)
	end)
end

function M.open(cx: BlockCx, target: hosts.Target, shell: desk.Shell): State
	local of: feed.Feed
	local own = desk.new(target.host, "#" .. target.id, function()
		feed.refresh(of)
		shell.changed()
	end)
	local state: State = {
		cx = cx,
		shell = shell,
		target = target,
		issue = nil,
		raw = nil,
		me = nil,
		desk = own,
		talk = talk.new(own),
		feed = nil :: any,
	}
	of = feed.new(cx, name_of(target), function()
		return POLL_MS
	end, function(done)
		ask(target, done)
	end, function(data)
		local raw = data.project.issue
		state.raw = raw
		state.issue = gitlab.to_issue(target.host, raw)
		state.me = if data.currentUser then data.currentUser.username else nil
		talk.apply(state.talk, raw.id, raw.userPermissions.createNote == true, raw.discussions)
	end)
	state.feed = of
	feed.start(of)
	return state
end

function M.close(state: State)
	feed.close(state.feed)
end

function M.title(state: State): string
	local ref = "#" .. state.target.id
	return if state.issue then ref .. " " .. state.issue.title else ref
end

function M.url(state: State): string
	local to = state.target
	return hosts.address(to.host, to.project .. "/-/issues/" .. to.id)
end

local function actions_of(state: State): { desk.Action }
	local issue = state.issue
	if not issue then
		return {}
	end
	local open = issue.state == "opened"
	return {
		{
			id = "close",
			label = if open then "Close issue" else "Reopen issue",
			why_not = if state.raw.userPermissions.updateIssue then nil else "You can't change this one",
			run = desk.mutation(
				state.desk,
				state.cx,
				(if open then "Close #" else "Reopen #") .. issue.iid .. "?",
				if open then "close" else "reopen",
				if open then "closed" else "reopened",
				"updateIssue",
				{
					projectPath = issue.project,
					iid = issue.iid,
					stateEvent = if open then "CLOSE" else "REOPEN",
				}
			),
		},
	}
end

function M.typing(state: State): boolean
	return talk.typing(state.talk)
end

function M.press(state: State, id: string, key: string?): boolean
	if id == "refresh" then
		feed.refresh(state.feed)
		return true
	elseif not state.issue then
		return false
	end
	return talk.press(state.talk, state.cx, id, key)
		or desk.run(state.desk, state.cx, actions_of(state), id)
		or lists.act_on(state.issue, id, state.cx, state.shell)
end

function M.key(state: State, key: Key): boolean
	if desk.key(state.desk, key) or talk.key(state.talk, key, state.cx) then
		return true
	elseif key.ctrl or key.alt or key.meta or talk.typing(state.talk) then
		return false
	end
	return rows.scroll(state.cx, key, state.shell.scope)
end

function M.event(state: State, ev: UiEvent): boolean
	if desk.event(state.desk, ev) or talk.event(state.talk, ev, state.cx) then
		return true
	elseif ev.ev ~= "action" then
		return false
	elseif ev.act == "do" then
		return M.press(state, ev.value, nil)
	elseif ev.act == "show-mr" then
		local project, iid = string.match(ev.value, "^(.+)!(%d+)$")
		state.shell.go({
			kind = "mr",
			host = state.target.host,
			project = project or "",
			id = iid or "",
			tab = nil,
		})
		return true
	end
	return M.press(state, ev.act :: string, ev.value)
end

local MORE = { "refresh", "open-in-browser", "copy-link", "copy-full-path", "copy-title" }

local function head(state: State): Node
	local issue = state.issue :: gitlab.Issue
	local open = issue.state == "opened"
	local more: { any } = {}
	for _, entry in keymap.menu(state.shell.scope, MORE, "") do
		table.insert(more, { id = string.gsub(entry.id, "=$", ""), label = entry.label, keys = entry.keys })
	end
	local buttons = desk.buttons(state.desk, state.shell.scope, actions_of(state))
	table.insert(buttons, look.more(more))
	return look.head(
		issue.title,
		"#" .. issue.iid,
		buttons,
		look.some(
			look.pill(
				if open then "Open" else "Closed",
				if open then "success" else "accent",
				if open then "issue" else "ok"
			),
			if issue.confidential then look.pill("Confidential", "warning", "lock") else nil,
			look.box("gl-says", {
				look.text("gl-who", issue.author),
				look.text(
					"gl-t",
					"opened this "
						.. gitlab.age(issue.created)
						.. " ago · "
						.. gitlab.plural(issue.comments, "comment")
						.. (if issue.closed then " · closed " .. gitlab.age(issue.closed) .. " ago" else "")
				),
			})
		)
	)
end

local function rail(state: State): Node
	local issue, raw = state.issue :: gitlab.Issue, state.raw
	local related: { Node } = {}
	for _, node in raw.relatedMergeRequests.nodes do
		local text, tone, icon = look.mr_state({ state = node.state, draft = node.draft } :: any)
		local ref = "!" .. node.iid
		table.insert(
			related,
			look.box("gl-related", {
				look.box("gl-glyph", { look.icon(icon) }, { tone = tone, title = text }),
				look.text("gl-t", ref .. " " .. node.title, { title = node.title }),
			}, { actions = { click = "show-mr=" .. node.project.fullPath .. ref } })
		)
	end
	return look.rails(
		look.some(
			look.people_rail("Assignees", issue.assignees),
			look.labels_rail(issue.labels),
			look.rail("Milestone", {
				if issue.milestone then look.text("gl-t", issue.milestone) else look.none("None"),
			}),
			if raw.weight then look.rail("Weight", { look.text("gl-t", tostring(raw.weight)) }) else nil,
			if raw.dueDate then look.rail("Due", { look.text("gl-t", string.sub(raw.dueDate, 1, 10)) }) else nil,
			look.rail("Merge requests", if #related > 0 then related else { look.none("None") })
		)
	)
end

function M.main(state: State): { Node }
	local problem = state.feed.problem
	local out: { Node } = {}
	if problem then
		table.insert(out, look.trouble(problem, state.target.host))
	end
	local issue = state.issue
	if not issue then
		if not problem then
			table.insert(out, look.loading(10))
		end
		return out
	end
	table.insert(out, head(state))
	local thread: { Node } = {
		talk.opening(issue.author, state.raw.createdAt, state.raw.description or "", "No description."),
	}
	for _, node in talk.timeline(state.talk, issue.author, nil, state.shell.scope) do
		table.insert(thread, node)
	end
	local composer = talk.composer(state.talk, state.me or "")
	if composer then
		table.insert(thread, composer)
	end
	table.insert(out, look.convo(thread, rail(state)))
	return out
end

function M.dock(state: State): Node?
	return desk.dock(state.desk)
end

function M.layer(_state: State): Node?
	return nil
end

return M
