--!strict
-- A merge request: its conversation, commits, jobs and changes, and what can
-- be done to it.

local cache = require("./cache")
local desk = require("./desk")
local feed = require("./feed")
local gitlab = require("./gitlab")
local hosts = require("./hosts")
local jobs = require("./jobs")
local keymap = require("./keymap")
local lists = require("./lists")
local look = require("./look")
local ovnfs = require("./ovnfs")
local rows = require("./rows")
local talk = require("./talk")

local ui = tern.ui

local POLL_MS = 2 * 60 * 1000
local RUNNING_POLL_MS = 20 * 1000
local DIFFS_PER_PAGE = 100
-- Changed lines whose files are drawn unfolded.
local UNFOLDED_LINES = 2000
local DEPTHS = 8

local QUERY = [[
query($p: ID!, $iid: String!) { project(fullPath: $p) { mergeRequest(iid: $iid) {
  ...D id description targetBranch diffHeadSha diffRefs { baseSha headSha }
  detailedMergeStatus approvalsRequired approvalsLeft mergedAt closedAt mergeUser { username }
  approvedBy { nodes { username } }
  reviews: reviewers { nodes { username name mergeRequestInteraction { reviewState } } }
  milestone { title } commitCount
  autoMergeEnabled availableAutoMergeStrategies squashOnMerge forceRemoveSourceBranch shouldRemoveSourceBranch
  diffStatsSummary { additions deletions } diffStats { path additions deletions }
  userPermissions { canApprove canMerge updateMergeRequest createNote }
]] .. talk.DISCUSSIONS .. [[
  pipeline: headPipeline { ...J }
} } currentUser { username } }
]] .. gitlab.DETAILS .. "\n" .. jobs.FRAGMENT

local COMMITS = [[
query($p: ID!, $iid: String!) { project(fullPath: $p) { mergeRequest(iid: $iid) {
  commits(first: 100) { nodes { sha title authoredDate authorName author { username } webUrl } }
} } }]]

type File = { key: string, additions: number, deletions: number }

export type State = {
	cx: BlockCx,
	shell: desk.Shell,
	target: hosts.Target,
	mr: gitlab.Mr?,
	raw: any, -- the QUERY's merge request
	me: string?,
	tab: string,
	desk: desk.Desk,
	talk: talk.Talk,
	jobs: jobs.Jobs,
	files: { File },
	file: string?, -- the cursor among them
	folds: { [string]: boolean }, -- by path, what the user chose
	diffs: { [string]: any }?,
	diffs_sha: string?, -- what `diffs` was asked for
	commits: { any }?,
	commits_sha: string?,
	no_folder: boolean, -- Tern's Review needs a local folder of the project
	feed: feed.Feed,
}

local MERGE_STATUS: { [string]: { string } } = {
	MERGEABLE = { "can be merged", "success" },
	CONFLICT = { "has conflicts", "error" },
	NEED_REBASE = { "needs a rebase", "error" },
	CI_MUST_PASS = { "the pipeline must pass first", "error" },
	CI_STILL_RUNNING = { "the pipeline is still running", "accent" },
	DISCUSSIONS_NOT_RESOLVED = { "has unresolved threads", "warning" },
	REQUESTED_CHANGES = { "changes were requested", "warning" },
	NOT_APPROVED = { "waits for approval", "warning" },
	DRAFT_STATUS = { "is a draft", "muted" },
	NOT_OPEN = { "is not open", "muted" },
	CHECKING = { "GitLab is still checking", "muted" },
	UNCHECKED = { "GitLab is still checking", "muted" },
	PREPARING = { "GitLab is still checking", "muted" },
}

local function merge_status(raw: any): (string, string)
	local known = MERGE_STATUS[raw.detailedMergeStatus]
	if known then
		return known[1], known[2]
	end
	return string.lower((string.gsub(raw.detailedMergeStatus or "unknown", "_", " "))), "warning"
end

local M = {}

-- Loading ------------------------------------------------------------------

-- Every file's diff, a page of files at a time, once per pushed commit.
local function load_diffs(state: State)
	local sha = state.raw.diffHeadSha
	if state.diffs_sha == sha then
		return
	end
	state.diffs_sha = sha
	state.diffs = nil
	local to = state.target
	local diffs: { [string]: any } = {}
	local function page(n: number)
		local path = gitlab.api_path(
			to.project,
			"merge_requests/" .. to.id .. "/diffs?per_page=" .. DIFFS_PER_PAGE .. "&page=" .. n
		)
		gitlab.rest(to.host, "GET", path, {}, function(list, err)
			if state.feed.closed or state.diffs_sha ~= sha then
				return
			end
			if err then
				state.diffs = {}
				state.cx:toast("error", "Can't load the changes", err)
				state.cx:render()
				return
			end
			for _, file in list do
				diffs[file.new_path] = file
			end
			if #list == DIFFS_PER_PAGE then
				page(n + 1)
				return
			end
			state.diffs = diffs
			state.cx:render()
		end)
	end
	page(1)
end

local function load_commits(state: State)
	local sha = state.raw.diffHeadSha
	if state.commits_sha == sha then
		return
	end
	state.commits_sha = sha
	local to = state.target
	gitlab.graphql(to.host, COMMITS, { p = to.project, iid = to.id }, function(data, err)
		if state.feed.closed or state.commits_sha ~= sha then
			return
		end
		if err then
			state.commits_sha = nil
			state.commits = state.commits or {}
			state.cx:toast("error", "Can't load the commits", err)
		else
			state.commits = data.project.mergeRequest.commits.nodes
		end
		state.cx:render()
	end)
end

-- What the shown tab needs beyond QUERY.
local function load_tab(state: State)
	if not state.raw then
		return
	elseif state.tab == "files" then
		load_diffs(state)
	elseif state.tab == "commits" then
		load_commits(state)
	elseif state.tab == "jobs" then
		jobs.follow(state.jobs, state.cx)
	end
end

type Folder = { name: string, folders: { Folder }, files: { File } }

-- The files by folder, folders first; a folder with only one in it is one
-- with that.
local function tree_of(files: { File }): Folder
	local root: Folder = { name = "", folders = {}, files = {} }
	local known: { [string]: Folder } = { [""] = root }
	local function folder(path: string): Folder
		local found = known[path]
		if found then
			return found
		end
		local parent, name = string.match(path, "^(.*)/([^/]*)$")
		local new: Folder = { name = name or path, folders = {}, files = {} }
		known[path] = new
		table.insert(folder(parent or "").folders, new)
		return new
	end
	for _, file in files do
		table.insert(folder(string.match(file.key, "^(.*)/") or "").files, file)
	end
	local function tidy(at: Folder)
		for i, child in at.folders do
			local one = child
			while #one.folders == 1 and #one.files == 0 do
				one = {
					name = one.name .. "/" .. one.folders[1].name,
					folders = one.folders[1].folders,
					files = one.folders[1].files,
				}
			end
			at.folders[i] = one
			tidy(one)
		end
		table.sort(at.folders, function(a: Folder, b: Folder): boolean
			return string.lower(a.name) < string.lower(b.name)
		end)
		table.sort(at.files, function(a: File, b: File): boolean
			return string.lower(a.key) < string.lower(b.key)
		end)
	end
	tidy(root)
	return root
end

local function walk(at: Folder, depth: number, visit: (folder: Folder?, file: File?, depth: number) -> ())
	for _, child in at.folders do
		visit(child, nil, depth)
		walk(child, depth + 1, visit)
	end
	for _, file in at.files do
		visit(nil, file, depth)
	end
end

-- Fills `state` from QUERY's answer, new or kept.
local function apply(state: State, data: any)
	local raw = data.project.mergeRequest
	state.raw = raw
	state.mr = gitlab.to_mr(state.target.host, raw)
	state.me = if data.currentUser then data.currentUser.username else nil
	jobs.apply(state.jobs, raw.pipeline, raw.webUrl)
	talk.apply(state.talk, raw.id, raw.userPermissions.createNote == true, raw.discussions)
	local was = rows.index(state.files, state.file)
	local files: { File } = {}
	for _, stat in raw.diffStats or {} do
		table.insert(files, { key = stat.path, additions = stat.additions, deletions = stat.deletions })
	end
	state.files = {}
	walk(tree_of(files), 1, function(_, file)
		if file then
			table.insert(state.files, file)
		end
	end)
	state.file = rows.keep(state.files, state.file, was)
	load_tab(state)
end

local function show_tab(state: State, tab: string)
	state.tab = tab
	state.target.tab = tab
	load_tab(state)
end

local function name_of(target: hosts.Target): string
	return table.concat({ "mr", target.host, target.project, target.id }, "\n")
end

local function ask(target: hosts.Target, done: feed.Done)
	gitlab.graphql(target.host, QUERY, { p = target.project, iid = target.id }, function(data, err)
		if data and not (data.project and data.project.mergeRequest) then
			done(nil, gitlab.missing(target.host, data, "merge request"))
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
	local function reread()
		feed.refresh(of)
		shell.changed()
	end
	local own = desk.new(target.host, "!" .. target.id, reread)
	local state: State = {
		cx = cx,
		shell = shell,
		target = target,
		mr = nil,
		raw = nil,
		me = nil,
		tab = target.tab or "conversation",
		desk = own,
		talk = talk.new(own),
		jobs = jobs.new(own, target.project),
		files = {},
		file = nil,
		folds = {},
		diffs = nil,
		diffs_sha = nil,
		commits = nil,
		commits_sha = nil,
		no_folder = false,
		feed = nil :: any,
	}
	of = feed.new(cx, name_of(target), function()
		return if state.raw and state.raw.pipeline and state.raw.pipeline.cancelable then RUNNING_POLL_MS else POLL_MS
	end, function(done)
		ask(target, done)
	end, function(data)
		apply(state, data)
	end)
	state.feed = of
	feed.start(of)
	return state
end

function M.close(state: State)
	feed.close(state.feed)
end

function M.title(state: State): string
	local ref = "!" .. state.target.id
	return if state.mr then ref .. " " .. gitlab.title(state.mr) else ref
end

local PATHS: { [string]: string } = { files = "/diffs", commits = "/commits", jobs = "/pipelines" }

function M.url(state: State): string
	local to = state.target
	return hosts.address(to.host, to.project .. "/-/merge_requests/" .. to.id .. (PATHS[state.tab] or ""))
end

-- Actions ------------------------------------------------------------------

local function merge_action(state: State): desk.Action
	local raw, mr, cx = state.raw, state.mr :: gitlab.Mr, state.cx
	local text, tone = merge_status(raw)
	local allowed = if raw.userPermissions.canMerge then nil else "You can't merge into " .. raw.targetBranch
	if raw.autoMergeEnabled then
		return {
			id = "merge",
			label = "Cancel auto-merge",
			why_not = allowed,
			run = function()
				desk.ask(state.desk, { ui.span("Cancel the auto-merge of !" .. mr.iid .. "?", "strong") }, function()
					desk.perform(state.desk, cx, "cancelling auto-merge", "won't merge by itself", function(done)
						local path = "merge_requests/" .. mr.iid .. "/cancel_merge_when_pipeline_succeeds"
						gitlab.rest(mr.host, "POST", gitlab.api_path(mr.project, path), {}, function(_, err)
							done(err)
						end)
					end)
				end)
			end,
		}
	end
	local strategy: string? = nil
	for _, name in raw.availableAutoMergeStrategies or {} do
		if string.upper(name) == "MERGE_WHEN_CHECKS_PASS" then
			strategy = "MERGE_WHEN_CHECKS_PASS"
		end
	end
	local ready = strategy ~= nil or raw.detailedMergeStatus == "MERGEABLE"
	return {
		id = "merge",
		label = if strategy then "Auto-merge" else "Merge",
		variant = "primary",
		why_not = allowed or if ready then nil else "!" .. mr.iid .. ": " .. text,
		run = function()
			local remove = raw.forceRemoveSourceBranch == true or raw.shouldRemoveSourceBranch == true
			local open = talk.unresolved(state.talk)
			local what = {
				ui.span("Merge !" .. mr.iid .. " into " .. raw.targetBranch, "strong"),
				ui.span(if strategy then " once its checks pass?" else " now?", "strong"),
				ui.span("  pipeline " .. gitlab.pipeline_text(mr.pipeline), gitlab.pipeline_tone(mr.pipeline)),
				ui.span(" · " .. gitlab.plural(open, "unresolved thread"), if open > 0 then "warning" else "muted"),
			}
			if not ready then
				table.insert(what, ui.span(" · " .. text, tone))
			end
			if raw.squashOnMerge then
				table.insert(what, ui.span(" · squashed", "muted"))
			end
			if remove then
				table.insert(what, ui.span(" · deletes " .. mr.branch, "muted"))
			end
			desk.ask(state.desk, what, function()
				local success = if strategy then "will merge once its checks pass" else "merged"
				desk.perform(state.desk, cx, "merge", success, function(done)
					-- With the commit shown here: GitLab refuses when another was pushed.
					gitlab.mutate(mr.host, "mergeRequestAccept", {
						projectPath = mr.project,
						iid = mr.iid,
						sha = raw.diffHeadSha,
						strategy = strategy,
						squash = raw.squashOnMerge == true,
						shouldRemoveSourceBranch = remove,
					}, done)
				end)
			end)
		end,
	}
end

local function approved_by(state: State, username: string?): boolean
	for _, user in state.raw.approvedBy.nodes do
		if user.username == username then
			return true
		end
	end
	return false
end

local function approve_action(state: State): desk.Action
	local raw, mr = state.raw, state.mr :: gitlab.Mr
	local mine = approved_by(state, state.me)
	local verb = if mine then "unapprove" else "approve"
	return {
		id = "approve",
		label = if mine then "Unapprove" else "Approve",
		why_not = if mine or raw.userPermissions.canApprove then nil else "You can't approve this one",
		run = function()
			desk.ask(state.desk, {
				ui.span((if mine then "Take back your approval of !" else "Approve !") .. mr.iid .. "?", "strong"),
				ui.span("  @" .. mr.author .. " · commit " .. string.sub(raw.diffHeadSha or "", 1, 8), "muted"),
			}, function()
				desk.perform(state.desk, state.cx, verb, verb .. "d", function(done)
					local path = gitlab.api_path(mr.project, "merge_requests/" .. mr.iid .. "/" .. verb)
					local fields: { [string]: string } = if mine then {} else { sha = raw.diffHeadSha }
					gitlab.rest(mr.host, "POST", path, fields, function(_, err)
						done(err)
					end)
				end)
			end)
		end,
	}
end

local function no_folder(state: State, advice: string)
	state.cx:toast("info", "No folder of " .. gitlab.short(state.target.project) .. " is known", advice)
end

local function open_checkout(state: State)
	local mr, cx, own = state.mr :: gitlab.Mr, state.cx, state.desk
	own.busy = "looking for a checkout"
	ovnfs.find_branch(mr.host, mr.project, mr.branch, function(found, err)
		own.busy = nil
		if state.feed.closed then
			return
		end
		if not found then
			cx:toast("error", "Can't list checkouts", err)
		elseif found.path ~= "" then
			ovnfs.ask_window(cx, "tab", found.path)
		elseif not found.source then
			no_folder(state, "Open one checkout of it with ovnfs first.")
		else
			local source = found.source
			local last = string.match(mr.branch, "([^/]+)$") or mr.branch
			local name = string.gsub(string.lower(last), "[^a-z0-9._-]", "-") .. "-" .. mr.iid
			desk.ask(own, {
				ui.span("Open a checkout of " .. mr.branch .. "?", "strong"),
				ui.span("  " .. name .. " from " .. source, "muted"),
			}, function()
				own.busy = "opening a checkout"
				ovnfs.create(source, name, mr.branch, function(path, failed)
					own.busy = nil
					if path then
						cx:toast("success", "Checked out " .. mr.branch, path)
						ovnfs.ask_window(cx, "tab", path)
					else
						cx:toast("error", "No checkout of " .. mr.branch, failed)
					end
					cx:render()
				end)
			end)
		end
		cx:render()
	end)
end

-- What Tern takes at most for its inline notes.
local MAX_NOTES = 256
local MAX_NOTE_BYTES = 2048

local function cut(text: string, bytes: number): string
	if #text <= bytes then
		return text
	end
	local last = bytes - #"…"
	while bit32.band(string.byte(text, last + 1), 0xC0) == 0x80 do
		last -= 1
	end
	return string.sub(text, 1, last) .. "…"
end

-- The threads on lines, as the inline notes and file badges of Tern's Review.
-- One on lines a later push changed keeps the old position: it is left out.
local function review_notes(state: State): { notes: { any }, files: { [string]: any } }
	local notes: { any } = {}
	local counts: { [string]: number } = {}
	for _, thread in state.talk.threads do
		local path, line = thread.file, thread.line
		if path and line and thread.head == state.raw.diffRefs.headSha and #notes < MAX_NOTES then
			local first = thread.notes[1]
			local said: { string } = {}
			for i, note in thread.notes do
				if not note.system then
					local who = if note.author then note.author.username else "ghost"
					table.insert(said, (if i > 1 then "@" .. who .. ": " else "") .. gitlab.plain(note.body))
				end
			end
			local open = thread.resolvable and not thread.resolved
			local text = table.concat(said, "\n\n")
			table.insert(notes, {
				id = thread.key,
				path = path,
				side = if first.position.newLine then "new" else "old",
				to = line,
				title = "@"
					.. (if first.author then first.author.username else "ghost")
					.. (if open then " · unresolved" elseif thread.resolved then " · resolved" else ""),
				text = if text == "" then "(no text)" else cut(text, MAX_NOTE_BYTES),
				tone = if open then "warning" else "info",
			})
			counts[path] = (counts[path] or 0) + 1
		end
	end
	local files: { [string]: any } = {}
	for path, count in counts do
		files[path] = { badge = tostring(count) }
	end
	return { notes = notes, files = files }
end

-- Opens Tern's Review on the file under the cursor, or the first one. Without
-- a local folder of the project, the changes are shown here instead.
local function open_review(state: State)
	local mr, cx = state.mr :: gitlab.Mr, state.cx
	local file = state.files[math.max(rows.index(state.files, state.file), 1)]
	state.desk.busy = "opening the review"
	ovnfs.review(mr.host, mr.project, mr.iid, state.raw.diffRefs, function(path, err)
		state.desk.busy = nil
		if state.feed.closed then
			return
		end
		if path then
			cache.put("review " .. mr.key, review_notes(state))
			ovnfs.ask_window(cx, "review", path .. "\n" .. file.key .. "\n" .. mr.key)
		else
			if err then
				cx:toast("error", "Can't open the review", err)
			else
				state.no_folder = true
				no_folder(state, "Open one checkout of it with ovnfs to use Tern's Review.")
			end
			show_tab(state, "files")
		end
		cx:render()
	end)
end

-- What can be done to the merge request.
local function actions_of(state: State): { desk.Action }
	local raw, mr, cx = state.raw, state.mr, state.cx
	if not raw or not mr then
		return {}
	end
	local out: { desk.Action } = {}
	local cant_edit = if raw.userPermissions.updateMergeRequest then nil else "You can't change this one"
	if mr.state == "opened" then
		table.insert(out, merge_action(state))
		table.insert(out, approve_action(state))
		table.insert(out, {
			id = "draft",
			label = if mr.draft then "Mark ready" else "Mark draft",
			why_not = cant_edit,
			run = desk.mutation(
				state.desk,
				cx,
				if mr.draft then "Mark !" .. mr.iid .. " ready for review?" else "Turn !" .. mr.iid .. " into a draft?",
				"draft change",
				if mr.draft then "is ready" else "is a draft",
				"mergeRequestSetDraft",
				{ projectPath = mr.project, iid = mr.iid, draft = not mr.draft }
			),
		})
	end
	table.insert(out, {
		id = "review-changes",
		label = "Review changes",
		why_not = if raw.diffRefs and #state.files > 0 then nil else "It changes nothing",
		run = function()
			open_review(state)
		end,
	})
	table.insert(out, {
		id = "checkout",
		label = "Checkout",
		run = function()
			open_checkout(state)
		end,
	})
	for _, action in jobs.actions(state.jobs, cx) do
		table.insert(out, action)
	end
	if mr.state == "opened" or mr.state == "closed" then
		local open = mr.state == "opened"
		table.insert(out, {
			id = "close",
			label = if open then "Close" else "Reopen",
			variant = (if open then "danger" else nil) :: ButtonVariant?,
			why_not = cant_edit,
			run = desk.mutation(
				state.desk,
				cx,
				(if open then "Close !" else "Reopen !") .. mr.iid .. (if open then " without merging?" else "?"),
				if open then "close" else "reopen",
				if open then "closed" else "reopened",
				"mergeRequestUpdate",
				{ projectPath = mr.project, iid = mr.iid, state = if open then "CLOSED" else "OPEN" }
			),
		})
	end
	return out
end

local TALKS = { "comment", "next-thread", "previous-thread", "reply", "resolve-thread" }
local TAB_IDS = { { "conversation" }, { "commits" }, { "jobs" }, { "files" } }

function M.typing(state: State): boolean
	return talk.typing(state.talk)
end

local function is_open(state: State, path: string): boolean
	local chosen = state.folds[path]
	if chosen ~= nil then
		return not chosen
	end
	local lines = 0
	for _, file in state.files do
		lines += file.additions + file.deletions
		if file.key == path then
			break
		end
	end
	return lines <= UNFOLDED_LINES
end

-- Does action `id` of the keymap; `key` is what it is about, if not what the
-- cursor is on.
function M.press(state: State, id: string, key: string?): boolean
	if id == "refresh" then
		feed.refresh(state.feed)
		return true
	elseif not state.mr then
		return false
	elseif id == "next-tab" or id == "previous-tab" then
		show_tab(state, rows.next_tab(TAB_IDS, state.tab, if id == "next-tab" then 1 else -1))
		return true
	elseif id == "run-job" and state.tab ~= "jobs" then
		show_tab(state, "jobs")
		return true
	elseif state.tab == "jobs" and jobs.press(state.jobs, state.cx, id, key) then
		return true
	elseif table.find(TALKS, id) then
		if state.tab ~= "conversation" then
			show_tab(state, "conversation")
		end
		return talk.press(state.talk, state.cx, id, key)
	end
	return desk.run(state.desk, state.cx, actions_of(state), id) or lists.act_on(state.mr, id, state.cx, state.shell)
end

function M.key(state: State, key: Key): boolean
	local cx = state.cx
	if desk.key(state.desk, key) or talk.key(state.talk, key, cx) then
		return true
	elseif key.ctrl or key.alt or key.meta or talk.typing(state.talk) then
		return false
	elseif state.tab == "jobs" and jobs.key(state.jobs, cx, key) then
		return true
	elseif state.tab == "files" then
		local text = key.text
		if key.name == "enter" and state.file then
			state.folds[state.file] = is_open(state, state.file)
			return true
		elseif text == "j" or text == "k" then
			state.file = rows.move(state.files, state.file, key)
			local i = rows.index(state.files, state.file)
			if i > 0 then
				cx:render()
				cx:frame({ { "reveal", rows.id(i), "start" } })
			end
			return true
		end
	end
	return rows.scroll(cx, key, state.shell.scope)
end

function M.event(state: State, ev: UiEvent): boolean
	if desk.event(state.desk, ev) or talk.event(state.talk, ev, state.cx) then
		return true
	elseif jobs.event(state.jobs, ev, state.cx) then
		if ev.act == "job" and state.tab ~= "jobs" then
			show_tab(state, "jobs")
		end
		return true
	elseif ev.ev ~= "action" then
		return false
	elseif ev.act == "tab" then
		show_tab(state, ev.value)
	elseif ev.act == "do" then
		return M.press(state, ev.value, nil)
	elseif ev.act == "fold" then
		state.file = ev.value
		state.folds[ev.value] = is_open(state, ev.value)
	elseif ev.act == "file" then
		state.file = ev.value
		state.folds[ev.value] = false
		state.cx:render()
		state.cx:frame({ { "reveal", rows.id(rows.index(state.files, ev.value)), "start" } })
	elseif ev.act == "visit" then
		state.cx:open(ev.value)
	elseif ev.act == "copy-path" then
		desk.copy(state.cx, "the path", ev.value)
	elseif ev.act == "copy-sha" then
		desk.copy(state.cx, "the commit", ev.value)
	else
		return M.press(state, ev.act :: string, ev.value)
	end
	return true
end

-- Drawing ------------------------------------------------------------------

local MORE = {
	"draft",
	"retry",
	"cancel",
	"close",
	"refresh",
	"open-in-browser",
	"copy-link",
	"copy-full-path",
	"copy-branch-name",
	"copy-title",
}

local function head(state: State): Node
	local mr, raw = state.mr :: gitlab.Mr, state.raw
	local text, tone, icon = look.mr_state(mr)
	local actions = actions_of(state)
	local more: { any } = {}
	for _, entry in keymap.menu(state.shell.scope, MORE, "") do
		local id = string.gsub(entry.id, "=$", "")
		local own: desk.Action? = nil
		for _, action in actions do
			if action.id == id then
				own = action
			end
		end
		if own then
			table.insert(more, { id = "do=" .. id, label = own.label, keys = entry.keys })
		elseif not table.find({ "draft", "retry", "cancel", "close" }, id) then
			table.insert(more, { id = id, label = entry.label, keys = entry.keys })
		end
	end
	local buttons = desk.buttons(state.desk, state.shell.scope, actions, { "review-changes", "checkout" })
	table.insert(buttons, look.more(more))
	return look.head(gitlab.title(mr), "!" .. mr.iid, buttons, {
		look.pill(text, tone, icon),
		look.box("gl-says", {
			look.text("gl-who", mr.author),
			look.text(
				"gl-t",
				(if mr.state == "merged" then "merged " else "wants to merge ")
					.. gitlab.plural(raw.commitCount or 0, "commit")
					.. " into"
			),
			look.branch(raw.targetBranch, { title = raw.targetBranch }),
			look.text("gl-t", "from"),
			look.branch(mr.branch, {
				title = "Copy " .. mr.branch,
				actions = { click = "copy-branch-name" },
			}),
		}),
	})
end

local function tabs(state: State): Node
	local raw = state.raw
	local summary = raw.diffStatsSummary
	return look.tabs({
		{ id = "conversation", label = "Conversation", icon = "message", count = #state.talk.threads },
		{ id = "commits", label = "Commits", icon = "commit", count = raw.commitCount or 0 },
		{
			id = "jobs",
			label = "Pipeline",
			icon = "activity",
			count = #state.jobs.list,
			mark = if raw.pipeline then look.status(string.lower(raw.pipeline.status)) else nil,
		},
		{
			id = "files",
			label = "Files changed",
			icon = "diff",
			count = #state.files,
			tail = if summary then look.changed(summary.additions, summary.deletions) else nil,
		},
	}, state.tab)
end

local function check(icon: string, tone: string, title: string, text: string?, click: string?): Node
	return look.box(
		"gl-check",
		look.some(
			look.box("gl-glyph", { look.icon(icon) }, { tone = tone }),
			look.box(
				"gl-main",
				look.some(look.text("gl-check-t", title), if text then look.text("gl-sub", text) else nil)
			),
			if click then look.icon("chev-r") else nil
		),
		if click then { actions = { click = click } } else nil
	)
end

local PIPELINE_ICONS: { [string]: string } = { success = "ok", error = "bad", accent = "wait" }

-- Whether it can be merged and what is in the way, over the buttons.
local function merge_box(state: State): Node
	local mr, raw = state.mr :: gitlab.Mr, state.raw
	local out: { Node } = {}
	if mr.state == "merged" then
		table.insert(
			out,
			check(
				"merge",
				"accent",
				"Merged" .. (if raw.mergeUser then " by " .. raw.mergeUser.username else ""),
				if raw.mergedAt then gitlab.age(gitlab.epoch(raw.mergedAt)) .. " ago into " .. raw.targetBranch else nil
			)
		)
	elseif mr.state == "closed" then
		table.insert(
			out,
			check(
				"slash-circle",
				"error",
				"Closed without merging",
				if raw.closedAt then gitlab.age(gitlab.epoch(raw.closedAt)) .. " ago" else nil
			)
		)
	else
		local left, names = raw.approvalsLeft or 0, {} :: { string }
		for _, user in raw.approvedBy.nodes do
			table.insert(names, user.username)
		end
		table.insert(
			out,
			if left > 0
				then check(
					"user",
					"warning",
					"Needs " .. gitlab.plural(left, "more approval"),
					table.concat(names, ", ")
				)
				elseif #names > 0 then check("ok", "success", "Approved", "by " .. table.concat(names, ", "))
				else check("user", "muted", "No approval needed", "Nobody has approved it yet")
		)
	end
	if raw.pipeline then
		local title, text = jobs.summary(state.jobs)
		local tone = gitlab.pipeline_tone(string.lower(raw.pipeline.status))
		table.insert(out, check(PIPELINE_ICONS[tone] or "clock", tone, title, text, "tab=jobs"))
	elseif mr.state == "opened" then
		table.insert(out, check("minus", "muted", "No pipeline", "Nothing has run for its last commit"))
	end
	if mr.state == "opened" then
		local open = talk.unresolved(state.talk)
		if open > 0 then
			table.insert(
				out,
				check("message", "warning", gitlab.plural(open, "unresolved thread"), ". and , go through them")
			)
		end
		local text, tone = merge_status(raw)
		table.insert(
			out,
			check(
				if tone == "success" then "ok" elseif tone == "error" then "bad" else "info",
				tone,
				if raw.autoMergeEnabled then "Merges by itself once its checks pass" else "Merging",
				(string.gsub(text, "^%l", string.upper))
			)
		)
	end
	local buttons =
		desk.buttons(state.desk, state.shell.scope, actions_of(state), { "merge", "approve", "draft", "close" })
	if #buttons > 0 then
		table.insert(out, look.box("gl-foot", buttons))
	end
	return look.box("gl-item last", {
		look.box("gl-gut", {
			look.box("gl-mark", { look.icon(if mr.state == "closed" then "pull" else "merge") }, {
				tone = select(2, look.mr_state(mr)),
			}),
		}),
		look.box("gl-box", out),
	}, { key = "merge-box" })
end

local REVIEWS: { [string]: { string } } = {
	APPROVED = { "ok", "success", "Approved" },
	REQUESTED_CHANGES = { "bad", "error", "Requested changes" },
	REVIEWED = { "message", "info", "Reviewed" },
	REVIEW_STARTED = { "message", "muted", "Is reviewing" },
}

local function rail(state: State): Node
	local mr, raw = state.mr :: gitlab.Mr, state.raw
	local reviewers: { Node } = {}
	local seen: { [string]: boolean } = {}
	for _, user in raw.reviews.nodes do
		seen[user.username] = true
		local interaction = user.mergeRequestInteraction
		local said = REVIEWS[if approved_by(state, user.username)
			then "APPROVED"
			elseif interaction then interaction.reviewState
			else ""] or { "clock", "muted", "Has not reviewed yet" }
		table.insert(
			reviewers,
			look.person(
				user,
				ui.el("span", { class = "gl-status", tone = said[2], title = said[3] }, { look.icon(said[1]) })
			)
		)
	end
	for _, user in raw.approvedBy.nodes do
		if not seen[user.username] then
			table.insert(
				reviewers,
				look.person(
					{ username = user.username, name = user.username },
					ui.el("span", { class = "gl-status", tone = "success", title = "Approved" }, { look.icon("ok") })
				)
			)
		end
	end
	return look.rails({
		look.rail("Reviewers", if #reviewers > 0 then reviewers else { look.none("Nobody") }),
		look.people_rail("Assignees", mr.assignees),
		look.labels_rail(mr.labels),
		look.rail("Milestone", {
			if raw.milestone then look.text("gl-t", raw.milestone.title) else look.none("None"),
		}),
	})
end

local function conversation(state: State): Node
	local mr, raw = state.mr :: gitlab.Mr, state.raw
	local scope = state.shell.scope
	local thread: { Node } = {
		talk.opening(mr.author, raw.createdAt, raw.description or "", "No description."),
	}
	for _, node in talk.timeline(state.talk, mr.author, raw.diffHeadSha, scope) do
		table.insert(thread, node)
	end
	table.insert(thread, merge_box(state))
	local composer = talk.composer(state.talk, state.me or "")
	if composer then
		table.insert(thread, composer)
	end
	return look.convo(thread, rail(state))
end

local function commit_list(state: State): { Node }
	local commits = state.commits
	if not commits then
		return { look.loading(6) }
	elseif #commits == 0 then
		return { look.nothing("commit", "No commits") }
	end
	local out: { Node } = {}
	local day: string?, box: { Node } = nil, {}
	for i, commit in commits do
		local on = os.date("%b %d, %Y", gitlab.epoch(commit.authoredDate)) :: string
		if on ~= day then
			day, box = on, {}
			table.insert(out, look.text("gl-day", "Commits on " .. on, { key = "day-" .. i }))
			table.insert(out, look.box("gl-box", box, { key = "box-" .. i }))
		end
		local who = if commit.author then commit.author.username else commit.authorName or "unknown"
		table.insert(
			box,
			look.box("gl-commit", {
				look.box("gl-main", {
					look.text("gl-commit-t", commit.title or "", {
						title = "Open in browser",
						actions = { click = "visit=" .. commit.webUrl },
					}),
					look.box("gl-line", {
						look.avatar(who, "xs"),
						look.text("gl-who", who),
						look.text("gl-dim", "committed " .. gitlab.age(gitlab.epoch(commit.authoredDate)) .. " ago"),
					}),
				}),
				look.text("gl-sha", string.sub(commit.sha, 1, 8)),
				look.tool("copy", "Copy the commit's hash", "copy-sha=" .. commit.sha),
			}, { key = "commit-" .. i })
		)
	end
	if (state.raw.commitCount or 0) > #commits then
		table.insert(out, look.text("gl-dim", "The first " .. #commits .. " commits."))
	end
	return out
end

-- A letter for what became of a file, and its tone.
local function change_of(state: State, path: string): (string, string, string)
	local diff = state.diffs and state.diffs[path]
	if diff and diff.new_file then
		return "A", "success", "Added"
	elseif diff and diff.deleted_file then
		return "D", "error", "Deleted"
	elseif diff and diff.renamed_file then
		return "R", "info", "Renamed"
	end
	return "M", "warning", "Modified"
end

local function letter(state: State, path: string): Node
	local text, tone, title = change_of(state, path)
	return ui.el("span", { class = "gl-letter", tone = tone, title = title, text = text })
end

local function file_tree(state: State): Node
	local out: { Node } = {}
	walk(tree_of(state.files), 1, function(folder, file, depth)
		local class = "gl-side-row gl-d" .. math.min(depth, DEPTHS)
		if folder then
			table.insert(
				out,
				look.box(
					class .. " dir",
					{ look.icon("folder"), look.text("gl-job-t", folder.name, { title = folder.name }) }
				)
			)
		elseif file then
			local name = string.match(file.key, "[^/]+$") or file.key
			table.insert(
				out,
				look.box(if file.key == state.file then class .. " on" else class, {
					letter(state, file.key),
					look.text("gl-job-t", name, { title = file.key }),
					look.changed(file.additions, file.deletions),
				}, { actions = { click = "file=" .. file.key } })
			)
		end
	end)
	return look.box("gl-side", out, { key = "side" })
end

local function file_body(state: State, file: File): Node
	local diffs = state.diffs
	if not diffs then
		return look.loading(3)
	end
	local diff = diffs[file.key]
	if not diff or diff.diff == "" then
		return look.box("gl-file-none", {
			look.none(
				if diff and (diff.too_large or diff.collapsed)
					then "GitLab leaves this diff out: it is too large."
					else "No text changed (renamed, binary or mode only)."
			),
		})
	end
	local from = if diff.new_file then "/dev/null" else "a/" .. diff.old_path
	local to = if diff.deleted_file then "/dev/null" else "b/" .. diff.new_path
	return look.box("gl-diff", { ui.diff("--- " .. from .. "\n+++ " .. to .. "\n" .. diff.diff, file.key) })
end

local function file_box(state: State, i: number, threads: number): Node
	local file = state.files[i]
	local open = is_open(state, file.key)
	local diff = state.diffs and state.diffs[file.key]
	local folder, name = string.match(file.key, "^(.*/)([^/]+)$")
	local title = if diff and diff.renamed_file then diff.old_path .. " → " .. file.key else file.key
	return look.box(
		if file.key == state.file then "gl-box gl-file cur" else "gl-box gl-file",
		look.some(
			look.box(
				if open then "gl-file-head open" else "gl-file-head",
				look.some(
					look.icon(if open then "chev" else "chev-r"),
					look.box("gl-file-t", {
						look.text("gl-file-d", folder or ""),
						look.text("gl-file-n", name or file.key),
					}, { title = title }),
					letter(state, file.key),
					look.changed(file.additions, file.deletions),
					if threads > 0
						then look.box("gl-notes", { look.icon("message"), look.text("gl-t", tostring(threads)) })
						else nil,
					look.box("gl-sp"),
					look.tool("copy", "Copy the path", "copy-path=" .. file.key)
				),
				{ actions = { click = "fold=" .. file.key } }
			),
			if open then file_body(state, file) else nil
		),
		{ id = rows.id(i), key = rows.id(i) }
	)
end

local function changes(state: State): Node
	if #state.files == 0 then
		return look.nothing("diff", "No changes")
	end
	local threads: { [string]: number } = {}
	for _, thread in state.talk.threads do
		if thread.file then
			threads[thread.file] = (threads[thread.file] or 0) + 1
		end
	end
	local boxes: { Node } = {}
	for i, file in state.files do
		table.insert(boxes, file_box(state, i, threads[file.key] or 0))
	end
	return look.box("gl-split", { file_tree(state), look.box("gl-pane pad", boxes) }, { key = "files" })
end

function M.main(state: State): { Node }
	local problem = state.feed.problem
	local out: { Node } = {}
	if problem then
		table.insert(out, look.trouble(problem, state.target.host))
	end
	if not state.mr then
		if not problem then
			table.insert(out, look.loading(10))
		end
		return out
	end
	table.insert(out, head(state))
	table.insert(out, tabs(state))
	if state.tab == "commits" then
		table.insert(out, look.box("gl-body", commit_list(state), { key = "commits" }))
	elseif state.tab == "jobs" then
		table.insert(out, jobs.view(state.jobs, state.shell.scope))
	elseif state.tab == "files" then
		table.insert(out, changes(state))
	else
		table.insert(out, conversation(state))
	end
	return out
end

function M.dock(state: State): Node?
	return desk.dock(state.desk)
end

function M.layer(_state: State): Node?
	return nil
end

return M
