--!strict
-- Lists of a project's merge requests, issues or pipelines, and without a
-- project those of the user's own on a host.

local cache = require("./cache")
local desk = require("./desk")
local feed = require("./feed")
local filter = require("./filter")
local gitlab = require("./gitlab")
local hosts = require("./hosts")
local keymap = require("./keymap")
local look = require("./look")
local rows = require("./rows")

local ui = tern.ui

local POLL_MS = 2 * 60 * 1000
local PAUSE_MS = 300 -- in typing, before GitLab is asked
local REST_MS = 200 -- on a row, before what it leads to is asked for
local RECOUNT_S = 10
local PAGE = 30
local MOST = 100 -- what GitLab gives at once

type Answer = {
	items: { any },
	counts: { [string]: number }?,
	more: string?,
	query: string?, -- the field query this answer was asked for
	searched: string?, -- the ordinary text sent to GitLab, nil when local
	exact: boolean?,
}

export type State = {
	cx: BlockCx,
	shell: desk.Shell,
	target: hosts.Target,
	personal: boolean,
	tab: string,
	filter: filter.Filter,
	fields: { [string]: string }, -- of the pipelines: "ref" and "user"
	field: string?, -- the one being typed in
	source: string, -- "" for all
	items: { any },
	shown: { any }, -- `items` through the filter
	query: string, -- the ordinary text GitLab has searched `items` for
	answer_query: string?, -- the search field query the items answered
	answer_exact: boolean?, -- the items came from one exact IID/URL lookup
	counts: { [string]: number },
	counted: string, -- the filter `counts` is of
	counted_at: number,
	rest: TimerHandle?, -- runs out once the cursor stays on a row
	more: string?, -- where the next page begins
	growing: boolean, -- it is being read
	pool: { [string]: any }, -- every row seen, for the picker
	cursor: string?,
	feed: feed.Feed,
	pause: TimerHandle?,
}

local local_loaded: (State) -> boolean

-- By kind: the tabs of a project's list and of one's own.
local TABS: { [string]: { { string } } } = {
	mrs = { { "opened", "Open" }, { "merged", "Merged" }, { "closed", "Closed" }, { "all", "All" } },
	issues = { { "opened", "Open" }, { "closed", "Closed" }, { "all", "All" } },
	pipelines = { { "all", "All" }, { "running", "Running" }, { "success", "Passed" }, { "failed", "Failed" } },
}
local OWN_TABS: { [string]: { { string } } } = {
	mrs = { { "mine", "Mine" }, { "review", "To review" } },
	issues = { { "assigned", "Assigned" }, { "created", "Created" } },
	pipelines = TABS.pipelines,
}

local NOUNS: { [string]: string } = { mrs = "merge requests", issues = "issues", pipelines = "pipelines" }
local ICONS: { [string]: string } = { mrs = "pull", issues = "info", pipelines = "activity" }

local M = {}

M.TITLES = { mrs = "Merge requests", issues = "Issues", pipelines = "Pipelines" } :: { [string]: string }

local function tabs_of(state: State): { { any } }
	local out: { { any } } = {}
	for _, tab in (if state.personal then OWN_TABS else TABS)[state.target.kind] do
		table.insert(out, { tab[1], tab[2], if local_loaded(state) then nil else state.counts[tab[1]] })
	end
	return out
end

-- Asking -------------------------------------------------------------------

local ARGS = "search: $s, %s: $l, authorUsername: $a"
local LIST = "first: $n, after: $after) { pageInfo { hasNextPage endCursor } nodes { ...%s } }"
local TARGET_KINDS: { [string]: string } = { mrs = "mr", issues = "issue", pipelines = "pipeline" }

local function mr_query(state: string): string
	local args = string.format(ARGS, "labels")
	return "query($p: ID!, $n: Int!, $after: String, $s: String, $l: [String!], $a: String) { "
		.. "currentUser { username } project(fullPath: $p) { "
		.. string.format("list: mergeRequests(state: %s, %s, sort: CREATED_DESC, ", state, args)
		.. string.format(LIST, "D")
		.. " } } "
		.. gitlab.DETAILS
end

local function issue_query(state: string): string
	local args = string.format(ARGS, "labelName")
	return "query($p: ID!, $n: Int!, $after: String, $s: String, $l: [String], $a: String) { "
		.. "currentUser { username } project(fullPath: $p) { "
		.. string.format("list: issues(state: %s, %s, sort: CREATED_DESC, ", state, args)
		.. string.format(LIST, "I")
		.. " } } "
		.. gitlab.ISSUE
end

-- The counts of all tabs, apart from the list: in a large project counting
-- takes GitLab longer than listing.
local function count_query(kind: string): string
	if kind == "issues" then
		return "query($p: ID!, $s: String, $l: [String], $a: String) { project(fullPath: $p) { "
			.. string.format("issueStatusCounts(%s) { opened closed all } } }", string.format(ARGS, "labelName"))
	end
	local args = string.format(ARGS, "labels")
	local out = "query($p: ID!, $s: String, $l: [String!], $a: String) { project(fullPath: $p) { "
		.. string.format("all: mergeRequests(%s) { count } ", args)
	for _, name in { "opened", "merged", "closed" } do
		out ..= string.format("%s: mergeRequests(state: %s, %s) { count } ", name, name, args)
	end
	return out .. "} }"
end

local PIPELINE_STATES: { [string]: string } =
	{ all = "", running = "scope: RUNNING, ", success = "status: SUCCESS, ", failed = "status: FAILED, " }

local function pipeline_query(state: string): string
	return "query($p: ID!, $n: Int!, $after: String, $ref: String, $user: String, $source: String) { "
		.. "currentUser { username } project(fullPath: $p) { "
		.. string.format("list: pipelines(%sref: $ref, username: $user, source: $source, ", PIPELINE_STATES[state])
		.. string.format(LIST, "P")
		.. " } } "
		.. gitlab.PIPELINE
end

local OWN_MRS: { [string]: string } = { mine = "authoredMergeRequests", review = "reviewRequestedMergeRequests" }

local function own_mr_query(tab: string): string
	local counts = ""
	for name, field in OWN_MRS do
		counts ..= string.format("%s: %s(state: opened, search: $s) { count } ", name, field)
	end
	return "query($n: Int!, $after: String, $s: String) { currentUser { username "
		.. counts
		.. string.format("list: %s(state: opened, search: $s, sort: UPDATED_DESC, ", OWN_MRS[tab])
		.. string.format(LIST, "D")
		.. " } } "
		.. gitlab.DETAILS
end

local OWN_ISSUES: { [string]: string } = { assigned = "assigneeUsernames: [$me]", created = "authorUsername: $me" }

local function own_issue_query(tab: string): string
	local counts = ""
	for name, args in OWN_ISSUES do
		counts ..= string.format("%s: issues(%s, state: opened, search: $s) { count } ", name, args)
	end
	return "query($me: String!, $n: Int!, $after: String, $s: String) { currentUser { username } "
		.. counts
		.. string.format("list: issues(%s, state: opened, search: $s, sort: UPDATED_DESC, ", OWN_ISSUES[tab])
		.. string.format(LIST, "I")
		.. " } "
		.. gitlab.ISSUE
end

-- Those of one's open merge requests: GitLab has no other list of one's own.
local OWN_PIPELINES = [[
{ currentUser { username list: authoredMergeRequests(state: opened, sort: UPDATED_DESC, first: 50) {
  nodes { headPipeline { ...P } } } } }
]] .. gitlab.PIPELINE

local function own_pipelines(state: State, done: (answer: Answer?, err: string?) -> ())
	gitlab.graphql(state.target.host, OWN_PIPELINES, nil, function(data, err)
		if err or not data.currentUser then
			done(nil, err or gitlab.signed_out(state.target.host))
			return
		end
		local items: { any } = {}
		for _, node in data.currentUser.list.nodes do
			if node.headPipeline then
				table.insert(items, gitlab.to_pipeline(state.target.host, node.headPipeline))
			end
		end
		table.sort(items, function(a: gitlab.Pipeline, b: gitlab.Pipeline): boolean
			return a.created > b.created
		end)
		done({ items = items, counts = {}, more = nil }, nil)
	end)
end

local function none_if_empty(text: string): string?
	return if text ~= "" then text else nil
end

-- A list for GraphQL: an empty one would match nothing.
local function names(list: { string }): any
	return if #list > 0 then tern.json.array(list) else nil
end

-- The name of who is signed in, which one's own issues are asked by.
local function whoami(host: string, done: (me: string?, err: string?) -> ())
	local name = "me on " .. host
	local kept = cache.get(name)
	if kept then
		done(kept.value, nil)
		return
	end
	gitlab.graphql(host, "{ currentUser { username } }", nil, function(data, err)
		local me = data and data.currentUser and data.currentUser.username
		if me then
			cache.put(name, me)
		end
		done(me, err or gitlab.signed_out(host))
	end)
end

-- A query that names one IID exactly: bare digits, or the kind's own prefix
-- (`!` for merge requests, `#` for issues and pipelines).
local function id_of(kind: string, query: string): string?
	if kind ~= "mrs" and kind ~= "issues" and kind ~= "pipelines" then
		return nil
	end
	local mark = if kind == "mrs" then "!" else "#"
	local seen, digits = string.match(query, "^%s*([!#]?)%s*(%d+)%s*$")
	if not digits or (seen ~= "" and seen ~= mark) or #digits > 15 then
		return nil
	end
	local n = tonumber(digits)
	if not n or n < 1 then
		return nil
	end
	return tostring(math.floor(n))
end

local function trimmed(text: string): string
	return string.match(text, "^%s*(.-)%s*$") or ""
end

-- A pasted detail URL only names a lookup in this list when its host, project
-- and kind are the ones this list shows.
local function url_id(state: State): string?
	if state.personal then
		return nil
	end
	local text = trimmed(state.filter.query)
	if not string.find(text, "^https?://") then
		return nil
	end
	local target = hosts.web(text, state.target.host)
	if not target or target.id == "" then
		return nil
	end
	if target.host ~= state.target.host or target.project ~= state.target.project
		or target.kind ~= TARGET_KINDS[state.target.kind]
	then
		return nil
	end
	return target.id
end

local function exact_id(state: State): string?
	if state.personal then
		return nil
	end
	return url_id(state) or id_of(state.target.kind, state.filter.query)
end

local function personal_id(state: State): string?
	if not state.personal then
		return nil
	end
	return id_of(state.target.kind, state.filter.query)
end

local function server_search(state: State): string?
	if state.personal or state.target.kind == "pipelines" or exact_id(state) then
		return nil
	end
	return filter.search_text(state.filter.query)
end

local_loaded = function(state: State): boolean
	local q = state.filter.query
	if q == "" then
		return false
	end
	if state.answer_exact and state.answer_query == q then
		return false
	end
	if state.target.kind == "pipelines" or state.personal then
		return true
	end
	return filter.local_query(q) or exact_id(state) ~= nil
end

-- Reads `n` rows from `after` on.
local function ask(state: State, n: number, after: string?, done: (answer: Answer?, err: string?) -> ())
	local kind, tab, host = state.target.kind, state.tab, state.target.host
	local requested = state.filter.query
	local function finish(answer: Answer?, err: string?)
		if answer then
			answer.query = requested
		end
		done(answer, err)
	end
	if state.personal and kind == "pipelines" then
		own_pipelines(state, function(answer, err)
			finish(answer, err)
		end)
		return
	end
	local iid = exact_id(state)
	if iid then
		local function reply(answer: Answer?, err: string?)
			if answer then
				answer.exact = true
			end
			finish(answer, err)
		end
		if kind == "pipelines" then
			gitlab.graphql(
				host,
				gitlab.PIPELINE_LOOKUP,
				{ p = state.target.project, id = "gid://gitlab/Ci::Pipeline/" .. iid },
				function(data, err)
					if err then
						reply(nil, err)
						return
					end
					if not (data and data.project) then
						reply(nil, gitlab.missing(host, data, "pipeline"))
						return
					end
					local node = data.project.pipeline
					local items: { any } = {}
					if node then
						table.insert(items, gitlab.to_pipeline(host, node))
					end
					reply({ items = items, counts = nil, more = nil, searched = nil }, nil)
				end
			)
			return
		end
		local singular = if kind == "mrs"
			then "query($p: ID!, $iid: String!) { project(fullPath: $p) { mergeRequest(iid: $iid) { ...D } } } "
				.. gitlab.DETAILS
			else "query($p: ID!, $iid: String!) { project(fullPath: $p) { issue(iid: $iid) { ...I } } } "
				.. gitlab.ISSUE
		gitlab.graphql(host, singular, { p = state.target.project, iid = iid }, function(data, err)
			if err then
				reply(nil, err)
				return
			end
			if not (data and data.project) then
				reply(nil, gitlab.missing(host, data, "project"))
				return
			end
			local node = if kind == "mrs" then data.project.mergeRequest else data.project.issue
			local items: { any } = {}
			if node then
				table.insert(items, if kind == "mrs" then gitlab.to_mr(host, node) else gitlab.to_issue(host, node))
			end
			reply({ items = items, counts = nil, more = nil, searched = nil }, nil)
		end)
		return
	end
	local searched = server_search(state)
	local personal = personal_id(state)
	local query: string
	local variables: { [string]: any } = { p = none_if_empty(state.target.project), n = n, after = after }
	if kind == "pipelines" then
		query = pipeline_query(tab)
		variables.ref = none_if_empty(state.fields.ref)
		variables.user = none_if_empty(state.fields.user)
		variables.source = none_if_empty(state.source)
	else
		variables.s = searched
		if not state.personal then
			query = if kind == "mrs" then mr_query(tab) else issue_query(tab)
			variables.l = names(filter.alone(state.filter, "label"))
			variables.a = filter.alone(state.filter, "author")[1]
		else
			query = if kind == "mrs" then own_mr_query(tab) else own_issue_query(tab)
		end
	end
	local function send()
		gitlab.graphql(host, query, variables, function(data, err)
			if err then
				finish(nil, err)
				return
			end
			local from = if not state.personal
				then data.project
				elseif not data.currentUser then nil
				elseif kind == "mrs" then data.currentUser
				else data
			if not from then
				finish(nil, if state.personal then gitlab.signed_out(host) else gitlab.missing(host, data, "project"))
				return
			end
			local convert: (host: string, node: any) -> any = if kind == "mrs"
				then gitlab.to_mr
				elseif kind == "issues" then gitlab.to_issue
				else gitlab.to_pipeline
			local items: { any } = {}
			for _, node in from.list.nodes do
				table.insert(items, convert(host, node))
			end
			local counts: { [string]: number }? = nil
			if state.personal then
				counts = {}
				for _, one in tabs_of(state) do
					counts[one[1]] = if from[one[1]] then from[one[1]].count else nil
				end
			end
			local page = from.list.pageInfo
			finish({ items = items, counts = counts, more = if page.hasNextPage then page.endCursor else nil, searched = searched }, nil)
		end)
	end
	if state.personal and kind == "issues" then
		whoami(host, function(me, err)
			if me then
				variables.me = me
				send()
			else
				finish(nil, err)
			end
		end)
	else
		send()
	end
end

-- The question the state asks, and whether to keep its answer.
local function question(state: State): (string, boolean)
	local to = state.target
	local asked: { string } = {
		exact_id(state) or "",
		server_search(state) or "",
		state.fields.ref,
		state.fields.user,
		state.source,
	}
	if not state.personal then
		table.insert(asked, table.concat(filter.alone(state.filter, "label"), ","))
		table.insert(asked, table.concat(filter.alone(state.filter, "author"), ","))
	end
	local special = table.concat(asked, "\n")
	return table.concat({ to.kind, to.host, to.project, state.tab, special }, "\n"), not string.find(special, "[^\n]")
end

local function describe(item: any): filter.Subject
	if item.branch then
		local mr: gitlab.Mr = item
		local pipeline = mr.pipeline or "none"
		local statuses: { string } = { mr.state, pipeline }
		if mr.state == "opened" then
			table.insert(statuses, "open")
		end
		if mr.draft then
			table.insert(statuses, "draft")
		end
		if mr.approved then
			table.insert(statuses, "approved")
		end
		return {
			text = "!" .. mr.iid .. " " .. mr.title .. " " .. mr.branch .. " " .. mr.state .. " " .. pipeline,
			project = mr.project,
			host = mr.host,
			kind = "mr",
			id = mr.iid,
			url = mr.url,
			labels = mr.labels,
			author = mr.author,
			branch = mr.branch,
			status = mr.state,
			statuses = statuses,
			pipeline = pipeline,
		}
	elseif item.labels then
		local issue: gitlab.Issue = item
		local statuses: { string } = { issue.state }
		if issue.state == "opened" then
			table.insert(statuses, "open")
		end
		return {
			text = "#" .. issue.iid .. " " .. issue.title .. " " .. issue.state,
			project = issue.project,
			host = issue.host,
			kind = "issue",
			id = issue.iid,
			url = issue.url,
			labels = issue.labels,
			author = issue.author,
			status = issue.state,
			statuses = statuses,
		}
	end
	local pipeline: gitlab.Pipeline = item
	local username = if pipeline.user then pipeline.user.username else nil
	local name = if pipeline.user then pipeline.user.name else nil
	local statuses: { string } = { pipeline.status, string.lower(gitlab.pipeline_text(pipeline.status)) }
	return {
		text = "#" .. pipeline.id .. " " .. pipeline.title .. " " .. pipeline.ref .. " " .. pipeline.sha_full .. " " .. pipeline.status .. " " .. pipeline.source
			.. (if username then " " .. username else "")
			.. (if name then " " .. name else "")
			.. (if pipeline.mr then " !" .. pipeline.mr else ""),
		project = pipeline.project,
		host = pipeline.host,
		kind = "pipeline",
		id = pipeline.id,
		url = pipeline.url,
		author = username,
		author_name = name,
		branch = pipeline.ref,
		status = pipeline.status,
		statuses = statuses,
		sha = pipeline.sha_full,
		pipeline = pipeline.status,
	}
end

local function pooled(state: State): { any }
	local out: { any } = {}
	for _, item in state.pool do
		table.insert(out, item)
	end
	return out
end

local RUNNING = { "running", "pending", "created", "preparing", "waiting_for_resource" }

local function refilter(state: State)
	local was = rows.index(state.shown, state.cursor)
	local iid = personal_id(state)
	local query = state.filter.query
	local exact_now = state.answer_exact == true and state.answer_query == query
	local found = not exact_now
		and query ~= ""
		and filter.plain(query)
		and state.query ~= ""
		and state.query == trimmed(query)
	local items: { any }
	if iid then
		local picked = filter.apply(
			{ picks = state.filter.picks, query = "", typing = false, menu = nil },
			state.items,
			describe,
			false
		)
		items = {}
		for _, item in picked do
			local value = if state.target.kind == "pipelines" then item.id else item.iid
			if tostring(value or "") == iid then
				table.insert(items, item)
			end
		end
	elseif exact_now then
		items = filter.apply(
			{ picks = state.filter.picks, query = "", typing = false, menu = nil },
			state.items,
			describe,
			true
		)
	else
		items = filter.apply(state.filter, state.items, describe, found)
	end
	local out: { any } = {}
	if state.personal and state.target.kind == "mrs" then
		for _, stage in gitlab.STAGES do
			for _, mr in items do
				if gitlab.stage(mr) == stage[1] then
					table.insert(out, mr)
				end
			end
		end
	elseif state.personal and state.target.kind == "pipelines" and state.tab ~= "all" then
		for _, item in items do
			local running = table.find(RUNNING, item.status) ~= nil
			if item.status == state.tab or (running and state.tab == "running") then
				table.insert(out, item)
			end
		end
	else
		out = items
	end
	state.shown = out
	state.cursor = rows.keep(out, state.cursor, was)
end

local function take(state: State, answer: Answer)
	state.items = answer.items
	state.counts = answer.counts or state.counts
	state.more = answer.more
	state.query = answer.searched or ""
	state.answer_query = answer.query or state.filter.query
	state.answer_exact = answer.exact == true
	for _, item in answer.items do
		state.pool[item.key] = item
	end
	refilter(state)
end

-- Counts what the filter leaves in each tab of a project's list.
local function count(state: State)
	local to = state.target
	if state.personal or to.kind == "pipelines" or exact_id(state) or filter.local_query(state.filter.query) then
		return
	end
	local labels = names(filter.alone(state.filter, "label"))
	local author = filter.alone(state.filter, "author")[1]
	local search = filter.search_text(state.filter.query)
	local plain = not labels and not author and not search
	local of = table.concat({ search or "", author or "", table.concat(labels or {}, ",") }, "\n")
	if state.counted == of and os.time() - state.counted_at < RECOUNT_S then
		return
	end
	local name = table.concat({ "counts", to.kind, to.host, to.project }, "\n")
	if state.counted ~= of then
		local kept = if plain then cache.get(name) else nil
		state.counts = if kept then kept.value else {}
	end
	state.counted, state.counted_at = of, os.time()
	local variables = { p = to.project, l = labels, a = author, s = search }
	gitlab.graphql(to.host, count_query(to.kind), variables, function(data)
		local from = data and data.project
		if not from or state.feed.closed or state.counted ~= of then
			return
		end
		local counts: { [string]: number } = {}
		for _, one in tabs_of(state) do
			local id = one[1]
			counts[id] = if from.issueStatusCounts then from.issueStatusCounts[id] else from[id].count
		end
		if plain then
			cache.put(name, counts)
		end
		state.counts = counts
		state.cx:render()
	end)
end

-- Asks for what the tab, the filter and the fields now say.
local function turn(state: State)
	if state.pause then
		state.pause:cancel()
		state.pause = nil
	end
	local name, keep = question(state)
	if name ~= state.feed.name then
		state.growing = false
		if keep and feed.reuse(state.feed, name, keep) then
			return
		end
		feed.turn(state.feed, name, keep)
	end
end

local function turn_soon(state: State)
	if state.pause then
		state.pause:cancel()
	end
	state.pause = tern.timer(PAUSE_MS, function()
		state.pause = nil
		if not state.feed.closed then
			turn(state)
			state.cx:render()
		end
	end)
end

local function show_tab(state: State, tab: string)
	if state.tab == tab then
		return
	end
	state.tab = tab
	if not (state.personal and state.target.kind == "pipelines") then
		state.items, state.more = {}, nil
	end
	state.cursor = nil
	refilter(state)
	turn(state)
end

local function grow(state: State)
	if not state.more or state.growing or state.feed.loading then
		return
	end
	state.growing = true
	local name = state.feed.name
	ask(state, PAGE, state.more, function(answer, err)
		if state.feed.closed or state.feed.name ~= name or not state.growing then
			return
		end
		state.growing = false
		if answer then
			local items: { any } = table.clone(state.items) :: { any }
			for _, item in answer.items do
				if rows.index(items, item.key) == 0 then
					table.insert(items, item)
				end
			end
			answer.items = items
			take(state, answer)
		else
			state.cx:toast("error", "Can't load more", err)
		end
		state.cx:render()
	end)
end

function M.open(cx: BlockCx, target: hosts.Target, shell: desk.Shell, saved: any): State
	local personal = target.project == ""
	local tabs = (if personal then OWN_TABS else TABS)[target.kind]
	local kept: any = if type(saved) == "table" then saved else {}
	local state: State = {
		cx = cx,
		shell = shell,
		target = target,
		personal = personal,
		tab = tabs[1][1],
		filter = filter.new(kept.filter),
		fields = { ref = kept.ref or "", user = kept.user or "" },
		field = nil,
		source = kept.source or "",
		items = {},
		shown = {},
		query = "",
		answer_query = nil,
		answer_exact = false,
		counts = {},
		counted = "\0",
		counted_at = 0,
		rest = nil,
		more = nil,
		growing = false,
		pool = {},
		cursor = nil,
		feed = nil :: any,
		pause = nil,
	}
	for _, tab in tabs do
		if tab[1] == (target.tab or kept.tab) then
			state.tab = tab[1]
		end
	end
	local name, keep = question(state)
	state.feed = feed.new(cx, name, function()
		return POLL_MS
	end, function(done)
		count(state)
		ask(state, math.clamp(#state.items, PAGE, MOST), nil, done)
	end, function(answer)
		take(state, answer)
	end)
	state.feed.keep = keep
	feed.start(state.feed)
	return state
end

function M.save(state: State): any
	return {
		tab = state.tab,
		filter = filter.save(state.filter),
		ref = state.fields.ref,
		user = state.fields.user,
		source = state.source,
	}
end

function M.close(state: State)
	if state.pause then
		state.pause:cancel()
	end
	if state.rest then
		state.rest:cancel()
	end
	feed.close(state.feed)
end

function M.title(state: State): string
	local title = M.TITLES[state.target.kind]
	return if state.personal then "My " .. string.lower(title) else title
end

local PATHS: { [string]: string } = { mrs = "merge_requests", issues = "issues", pipelines = "pipelines" }

function M.url(state: State): string
	local to = state.target
	local own = if to.kind == "issues" then "issues" else "merge_requests"
	return hosts.address(to.host, if state.personal then "dashboard/" .. own else to.project .. "/-/" .. PATHS[to.kind])
end

-- What a row leads to.
local function target_of(kind: string, item: any): hosts.Target
	return {
		kind = if kind == "mrs" then "mr" elseif kind == "issues" then "issue" else "pipeline",
		host = item.host,
		project = item.project,
		id = item.iid or item.id,
		tab = nil,
	}
end

-- The item `step` rows from the one a page shows, which gets the cursor.
function M.neighbor(state: State, from: hosts.Target, step: number): hosts.Target?
	for i, item in state.shown do
		local at = target_of(state.target.kind, item)
		if at.id == from.id and at.project == from.project then
			local other = state.shown[i + step]
			if other then
				state.cursor = other.key
				return target_of(state.target.kind, other)
			end
		end
	end
	return nil
end

-- What can be done with a merge request, an issue or a pipeline wherever it
-- is shown; false when `id` is none of it.
function M.act_on(item: any, id: string, cx: BlockCx, shell: desk.Shell): boolean
	if id == "open-in-browser" then
		cx:open(item.url)
	elseif id == "copy-link" then
		desk.copy(cx, "the link", item.url)
	elseif id == "copy-full-path" then
		desk.copy(cx, "the full path", item.key)
	elseif id == "copy-title" then
		desk.copy(cx, "the title", item.title)
	elseif id == "copy-branch-name" then
		local branch = item.branch or item.ref
		if branch and branch ~= "" then
			desk.copy(cx, "the branch name", branch)
		else
			cx:toast("info", "It ran on no branch")
		end
	elseif id == "open-pipeline" then
		if item.pipeline_id then
			shell.go({
				kind = "pipeline",
				host = item.host,
				project = item.project,
				id = item.pipeline_id,
				tab = nil,
			})
		else
			cx:toast("info", "!" .. item.iid .. " has no pipeline")
		end
	elseif id == "show-merge-request" then
		if item.mr then
			shell.go({ kind = "mr", host = item.host, project = item.project, id = item.mr, tab = nil })
		else
			cx:toast("info", "It ran for no merge request")
		end
	else
		return false
	end
	return true
end

function M.typing(state: State): boolean
	return state.field ~= nil or filter.typing(state.filter)
end

local function focus_field(state: State, field: string?)
	state.field = field
	state.cx:render()
	state.cx:frame({ { "focus", if field then "main.gl.bar." .. field .. ".input" else tern.json.null } })
end

-- Does action `id` of the keymap, to the row `key` or the one at the cursor.
function M.press(state: State, id: string, key: string?): boolean
	local cx = state.cx
	local item = state.shown[rows.index(state.shown, key or state.cursor)]
	if id == "refresh" then
		feed.refresh(state.feed)
	elseif id == "next-tab" or id == "previous-tab" then
		show_tab(state, rows.next_tab(tabs_of(state), state.tab, if id == "next-tab" then 1 else -1))
	elseif id == "load-more" then
		grow(state)
	elseif state.target.kind == "pipelines" and id == "filter" and not state.personal then
		focus_field(state, "user")
	elseif filter.press(state.filter, id, cx) then
		return true
	elseif not item then
		return false
	elseif id == "open" then
		state.cursor = item.key
		state.shell.go(target_of(state.target.kind, item))
	else
		return M.act_on(item, id, cx, state.shell)
	end
	return true
end

-- Asks for what the row at the cursor leads to, so that it opens at once.
local function read_ahead(state: State)
	local ahead = state.shell.ahead
	if state.rest then
		state.rest:cancel()
	end
	state.rest = tern.timer(REST_MS, function()
		state.rest = nil
		local item = state.shown[rows.index(state.shown, state.cursor)]
		if ahead and item and not state.feed.closed then
			ahead(target_of(state.target.kind, item))
		end
	end)
end

function M.key(state: State, key: Key): boolean
	local field = state.field
	if field then
		if key.name == "enter" then
			focus_field(state, nil)
			turn(state)
		elseif key.name == "escape" then
			state.fields[field] = ""
			focus_field(state, nil)
			turn(state)
		elseif key.name == "tab" then
			focus_field(state, if field == "ref" then "user" else "ref")
		else
			local text = filter.edited(state.fields[field], key)
			if not text then
				return false
			end
			state.fields[field] = text
			turn_soon(state)
		end
		return true
	elseif filter.key(state.filter, key, pooled(state), describe, state.cx) then
		refilter(state)
		turn_soon(state)
		return true
	elseif key.ctrl or key.alt or key.meta then
		return false
	end
	local moved = rows.move(state.shown, state.cursor, key)
	if moved then
		state.cursor = moved
		rows.reveal(state.cx, state.shown, moved)
		read_ahead(state)
		-- Goes on by itself at the end.
		if moved == state.shown[#state.shown].key then
			grow(state)
		end
		return true
	end
	return false
end

function M.event(state: State, ev: UiEvent): boolean
	local field = string.match(ev.id or "", "^main%.gl%.bar%.(ref)%.input$")
		or string.match(ev.id or "", "^main%.gl%.bar%.(user)%.input$")
	if ev.ev == "focus" and field then
		focus_field(state, field)
	elseif ev.ev == "action" and field and ev.act == "clear" then
		state.fields[field] = ""
		turn(state)
	elseif filter.event(state.filter, ev, pooled(state), describe, state.cx) then
		refilter(state)
		turn_soon(state)
	elseif ev.ev ~= "action" then
		return false
	elseif ev.act == "tab" then
		show_tab(state, ev.value)
	elseif ev.act == "source" then
		state.source = ev.value or ""
		state.items, state.more = {}, nil
		refilter(state)
		turn(state)
	elseif ev.act == "load-more" then
		grow(state)
	elseif rows.index(state.shown, ev.value) > 0 then
		return M.press(state, ev.act :: string, ev.value)
	else
		return false
	end
	return true
end

-- Drawing ------------------------------------------------------------------

local MENUS: { [string]: { string } } = {
	mrs = {
		"open",
		"open-in-browser",
		"open-pipeline",
		"copy-link",
		"copy-full-path",
		"copy-branch-name",
		"copy-title",
	},
	issues = { "open", "open-in-browser", "copy-link", "copy-full-path", "copy-title" },
	pipelines = { "open", "show-merge-request", "open-in-browser", "copy-link", "copy-branch-name" },
}

local function row(state: State, i: number, class: string, cells: { Node }): Node
	local item = state.shown[i]
	return look.box(if item.key == state.cursor then class .. " cur" else class, cells, {
		id = rows.id(i),
		key = rows.id(i),
		actions = { click = "open=" .. item.key, menu = keymap.menu("page", MENUS[state.target.kind], item.key) },
	})
end

local function opened(state: State, item: any, ref: string): string
	local place = if state.personal then gitlab.short(item.project) .. ref else ref
	return place .. " opened " .. gitlab.age(item.created) .. " ago by " .. item.author
end

local function title_line(title: string, labels: { gitlab.Label }): Node
	return look.box("gl-title", { look.text("gl-t", title), table.unpack(look.labels(labels)) })
end

local function comments(n: number): Node
	return look.box("gl-notes", if n > 0 then { look.icon("message"), look.text("gl-t", tostring(n)) } else {})
end

local function verdict(mr: gitlab.Mr): Node?
	if mr.state ~= "opened" then
		return nil
	elseif mr.conflicts then
		return look.pill("Conflicts", "error")
	elseif mr.draft then
		return look.pill("Draft", "muted")
	elseif mr.approved then
		return look.pill("Approved", "success")
	end
	return nil
end

local function mr_row(state: State, i: number): Node
	local mr: gitlab.Mr = state.shown[i]
	local text, tone, icon = look.mr_state(mr)
	return row(state, i, "gl-row", {
		look.box("gl-glyph", { look.icon(icon) }, { tone = tone, title = text }),
		look.box("gl-main", {
			title_line(gitlab.title(mr), mr.labels),
			look.text("gl-sub", opened(state, mr, "!" .. mr.iid)),
		}),
		look.box("gl-cell pipe", look.some(if mr.pipeline then look.status(mr.pipeline) else nil)),
		look.box("gl-cell verdict", look.some(verdict(mr))),
		look.box("gl-cell who", look.some(look.avatars(if #mr.reviewers > 0 then mr.reviewers else mr.assignees))),
		comments(mr.comments),
	})
end

local function issue_row(state: State, i: number): Node
	local issue: gitlab.Issue = state.shown[i]
	local sub = opened(state, issue, "#" .. issue.iid)
	if issue.milestone then
		sub ..= " · " .. issue.milestone
	end
	return row(state, i, "gl-row", {
		look.box("gl-glyph", { look.issue_mark(issue) }),
		look.box("gl-main", {
			title_line(issue.title, issue.labels),
			look.box(
				"gl-line",
				look.some(if issue.confidential then look.icon("lock", "warning") else nil, look.text("gl-sub", sub))
			),
		}),
		look.box(
			"gl-notes",
			if issue.merge_requests > 0
				then { look.icon("pull"), look.text("gl-t", tostring(issue.merge_requests)) }
				else {}
		),
		look.box("gl-cell who", look.some(look.avatars(issue.assignees))),
		comments(issue.comments),
	})
end

local SOURCES: { [string]: string } = {
	push = "Push",
	web = "Started by hand",
	trigger = "Trigger",
	schedule = "Schedule",
	api = "API",
	merge_request_event = "Merge request",
	parent_pipeline = "Child pipeline",
	pipeline = "Other project",
}

function M.source(name: string): string
	return SOURCES[name] or (string.gsub(string.gsub(name, "_", " "), "^%l", string.upper))
end

local function pipeline_row(state: State, i: number): Node
	local pipeline: gitlab.Pipeline = state.shown[i]
	local sub = "#" .. pipeline.id .. " " .. M.source(pipeline.source)
	if pipeline.mr then
		sub ..= " !" .. pipeline.mr
	end
	sub ..= " · " .. pipeline.sha
	if pipeline.user then
		sub ..= " by " .. pipeline.user.username
	end
	if state.personal then
		sub = gitlab.short(pipeline.project) .. " " .. sub
	end
	return row(state, i, "gl-row run", {
		look.box("gl-glyph", { look.status(pipeline.status) }),
		look.box("gl-main", { look.box("gl-title", { look.text("gl-t", pipeline.title) }), look.text("gl-sub", sub) }),
		look.box(
			"gl-cell ref",
			look.some(if pipeline.ref ~= "" then look.branch(pipeline.ref, { title = pipeline.ref }) else nil)
		),
		look.box("gl-when", {
			look.text("gl-t", gitlab.age(pipeline.created) .. " ago"),
			look.box("gl-line", { look.icon("clock"), look.text("gl-t", gitlab.took(pipeline.duration)) }),
		}),
	})
end

local ROWS: { [string]: (State, number) -> Node } = { mrs = mr_row, issues = issue_row, pipelines = pipeline_row }

local function input(state: State, id: string, placeholder: string, icon: string): Node
	local text = state.fields[id]
	return look.box("gl-field", {
		ui.node("input", {
			key = "input",
			text = text,
			cursor = utf8.len(text),
			placeholder = placeholder,
			icon = icon,
			clear = text ~= "",
		}),
	}, { key = id })
end

local function bar(state: State): Node
	local children: { Node } = { look.segmented(tabs_of(state), state.tab, "tab") }
	for _, node in filter.tools(state.filter, "Search " .. NOUNS[state.target.kind], "page") do
		table.insert(children, node)
	end
	if state.target.kind == "pipelines" and not state.personal then
		table.insert(children, input(state, "ref", "Branch or tag", "branch"))
		table.insert(children, input(state, "user", "Username", "user"))
	end
	return look.box("gl-bar", children, { key = "bar" })
end

local function list(state: State): Node
	local kind = state.target.kind
	local problem = state.feed.problem
	local out: { Node } = {}
	if problem then
		table.insert(out, look.trouble(problem, state.target.host))
	end
	if #state.shown == 0 and not state.feed.fetched then
		if not problem then
			table.insert(out, look.loading(8))
		end
		elseif #state.shown == 0 then
			local narrowed = filter.active(state.filter) or state.source .. state.fields.ref .. state.fields.user ~= ""
			local reason = if narrowed
				then "Nothing matches the filter." .. (if local_loaded(state) then " Searched " .. #state.items .. " loaded rows." else "")
				elseif state.tab == "review" then "Nothing waits for your review."
				else nil
			table.insert(out, look.nothing(ICONS[kind], "No " .. NOUNS[kind], reason))
		end
	local grouped = state.personal and kind == "mrs"
	local counts: { [string]: number } = {}
	if grouped then
		for _, mr in state.shown do
			local stage = gitlab.stage(mr)
			counts[stage] = (counts[stage] or 0) + 1
		end
	end
	local group: string? = nil
	for i, item in state.shown do
		local stage = if grouped then gitlab.stage(item) else nil
		if stage ~= group then
			group = stage
			for _, known in gitlab.STAGES do
				if known[1] == stage then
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
		table.insert(out, ROWS[kind](state, i))
	end
	local foot: { Node } = {}
	if local_loaded(state) then
		table.insert(foot, look.text("gl-t", "Searched " .. #state.items .. " loaded rows"))
	end
	if state.more then
		table.insert(
			foot,
			ui.button(if state.growing then "Loading…" else "Load more", {
				size = "sm",
				disabled = state.growing,
				keys = keymap.caps("page", "load-more"),
				actions = { click = "load-more" },
			})
		)
	end
	if #foot > 0 then
		table.insert(out, look.box("gl-foot", foot, { key = if state.more then "more" else "scope" }))
	end
	return look.box("gl-rows", out, { key = "rows" })
end

-- What started the pipelines, as GitHub's list has the workflows.
local function sources(state: State): Node
	local seen: { [string]: boolean } = {}
	for _, item in state.pool do
		seen[item.source] = true
	end
	if state.source ~= "" then
		seen[state.source] = true
	end
	local known: { string } = {}
	for source in seen do
		table.insert(known, source)
	end
	table.sort(known, function(a, b)
		return M.source(a) < M.source(b)
	end)
	table.insert(known, 1, "")
	local out: { Node } = {}
	for i, source in known do
		table.insert(
			out,
			look.box(
				if source == state.source then "gl-side-row on" else "gl-side-row",
				{ look.text("gl-job-t", if i == 1 then "All pipelines" else M.source(source)) },
				{ key = if i == 1 then "all" else source, actions = { click = "source=" .. source } }
			)
		)
	end
	return look.box("gl-side", out, { key = "side" })
end

function M.main(state: State): { Node }
	local out: { Node } = look.some(bar(state), filter.chips(state.filter), list(state))
	if state.target.kind == "pipelines" and not state.personal then
		return { look.box("gl-split", { sources(state), look.box("gl-pane", out) }, { key = "split" }) }
	end
	return out
end

function M.dock(_state: State): Node?
	return nil
end

function M.layer(state: State): Node?
	return if state.filter.menu then filter.layer(state.filter, pooled(state), describe) else nil
end

return M
