--!strict
-- What the blocks and the widget need from GitLab. Every request goes through
-- `glab`, which holds the logins: no token passes through here.

local M = {}

M.NO_GLAB = "glab, which talks to GitLab, is not installed."

function M.signed_out(host: string): string
	return "Not signed in to " .. host .. "."
end

-- Whether signing in fixes `problem`.
function M.needs_sign_in(problem: string?): boolean
	return problem ~= nil and (problem == M.NO_GLAB or string.find(problem, "^Not signed in to ") ~= nil)
end

local TIMEOUT_MS = 30 * 1000
-- Looked in before PATH, which may lack Homebrew's directory or name an older
-- ovnfs first (one without `rm --if-id`).
local BIN_DIRS = { "/opt/homebrew/bin/", "/usr/local/bin/", "/Applications/Tern.app/Contents/MacOS/" }

-- Branches per alias and aliases per request: a request of five aliases
-- scores 204 of the 250 complexity points GitLab allows.
local BRANCHES_PER_ALIAS = 40
local ALIASES_PER_REQUEST = 4

export type User = { username: string, name: string }
export type Label = { title: string, hue: string } -- "0" to "11", or "none" for a gray one

export type Mr = {
	key: string, -- git.example.com/group/project!2614
	host: string,
	iid: string,
	project: string,
	title: string,
	url: string,
	state: string, -- opened | merged | closed | locked
	draft: boolean,
	approved: boolean,
	conflicts: boolean,
	branch: string,
	author: string,
	created: number,
	updated: number,
	comments: number,
	pipeline: string?, -- GitLab's status in lower case
	pipeline_id: string?,
	pipeline_url: string?,
	labels: { Label },
	assignees: { User },
	reviewers: { User },
}

export type Issue = {
	key: string, -- git.example.com/group/project#12
	host: string,
	iid: string,
	project: string,
	title: string,
	url: string,
	state: string, -- opened | closed
	confidential: boolean,
	author: string,
	created: number,
	closed: number?,
	comments: number,
	merge_requests: number,
	labels: { Label },
	assignees: { User },
	milestone: string?,
}

export type Pipeline = {
	key: string, -- git.example.com/group/project~68640
	host: string,
	id: string,
	project: string,
	title: string,
	url: string,
	status: string,
	source: string,
	ref: string,
	sha: string,
	sha_full: string,
	user: User?,
	created: number,
	duration: number?,
	mr: string?, -- its number
}

-- Kept small for `by_branch`; lists and pages ask for DETAILS too.
M.FRAGMENT = [[
fragment F on MergeRequest {
  iid title webUrl draft state sourceBranch approved conflicts updatedAt
  project { fullPath } author { username } headPipeline { id status path }
  labels { nodes { title color } }
}]]

M.DETAILS = M.FRAGMENT
	.. [[

fragment D on MergeRequest {
  ...F createdAt userNotesCount
  assignees(first: 5) { nodes { username name } } reviewers(first: 5) { nodes { username name } }
}]]

M.ISSUE = [[
fragment I on Issue {
  iid title webUrl state confidential createdAt closedAt userNotesCount mergeRequestsCount reference(full: true)
  author { username } assignees(first: 5) { nodes { username name } }
  labels { nodes { title color } } milestone { title }
}]]

M.PIPELINE = [[
fragment P on Pipeline {
  id status path source ref sha createdAt duration commitTitle
  project { fullPath webUrl } user { username name } mergeRequest { iid title }
}]]

M.PIPELINE_LOOKUP = [[
query($p: ID!, $id: CiPipelineID!) { project(fullPath: $p) { webUrl pipeline(id: $id) { ...P } } currentUser { username } }
]] .. M.PIPELINE

function M.first_lines(text: string, n: number): string
	local out: { string } = {}
	for line in string.gmatch(text, "[^\r\n]+") do
		table.insert(out, line)
		if #out == n then
			break
		end
	end
	return table.concat(out, "\n")
end

-- A comment as plain text: without what GitLab hides (bots mark their comments
-- so), heading and bold marks.
function M.plain(markdown: string): string
	local seen = string.gsub(markdown, "<!%-%-.-%-%->%s*", "")
	seen = string.gsub("\n" .. seen, "\n#+%s+", "\n")
	return string.match(string.gsub(seen, "%*%*", ""), "^%s*(.-)%s*$") or ""
end

-- `program` in BIN_DIRS, else its name for PATH to find.
function M.resolve(program: string): string
	for _, dir in BIN_DIRS do
		if tern.fs.exists(dir .. program) then
			return dir .. program
		end
	end
	return program
end

-- A program that can't start answers like one that failed, so callers handle
-- one kind of failure. In the window, `done` gets its cx too when it did start.
function M.run(program: string, args: { string }, opts: ProcessOptions, done: (ProcessResult, any) -> ())
	local ok, err = pcall(function()
		tern.process.run({ M.resolve(program), table.unpack(args) }, opts, done)
	end)
	if not ok then
		local stderr = program .. " could not start: " .. tostring(err)
		done({ status = -1, stdout = "", stderr = stderr, timed_out = false }, nil)
	end
end

local GLAB_ENV = { NO_COLOR = "1", GLAB_CHECK_UPDATE = "false", GLAB_SEND_TELEMETRY = "false" }

-- Why a `glab` call to `host` failed, nil when it didn't.
local function failure(host: string, result: ProcessResult): string?
	if result.timed_out then
		return host .. " did not answer within 30 seconds."
	elseif result.status == 0 then
		return nil
	end
	local err = if result.stderr ~= "" then result.stderr else result.stdout
	if string.find(err, "401", 1, true) or string.find(err, "glab auth login", 1, true) then
		return M.signed_out(host)
	elseif string.find(err, "^glab could not start") then
		return M.NO_GLAB
	end
	return M.first_lines(err, 4)
end

-- The REST path of a project's resource.
function M.api_path(project: string, rest: string): string
	return "projects/" .. string.gsub(project, "/", "%%2F") .. "/" .. rest
end

function M.rest(
	host: string,
	method: string,
	path: string,
	fields: { [string]: string },
	done: (data: any, err: string?) -> ()
)
	local args = { "api", "--hostname", host, "-X", method, path }
	for name, value in fields do
		table.insert(args, "-f")
		table.insert(args, name .. "=" .. value)
	end
	M.run("glab", args, { timeout_ms = TIMEOUT_MS, env = GLAB_ENV }, function(result)
		local err = failure(host, result)
		if err then
			done(nil, err)
			return
		end
		local ok, body = pcall(tern.json.decode, result.stdout)
		if ok then
			done(body, nil)
		else
			done(nil, "GitLab answered with something other than JSON.")
		end
	end)
end

-- The end of a job's log, without the markers GitLab folds sections by.
function M.job_log(host: string, project: string, job: string, done: (log: string?, err: string?) -> ())
	local script = '"$1" api --hostname "$2" "$3" | tail -c 60000'
	local path = M.api_path(project, "jobs/" .. job .. "/trace")
	M.run(
		"/bin/bash",
		{ "-o", "pipefail", "-c", script, "bash", M.resolve("glab"), host, path },
		{ timeout_ms = TIMEOUT_MS, env = GLAB_ENV },
		function(result)
			local err = failure(host, result)
			if err then
				done(nil, err)
				return
			end
			local log = string.gsub(result.stdout, "section_%a+:%d+:[^\r\n]*\r", "")
			log = string.gsub(string.gsub(log, "\27%[0K", ""), "\r\n", "\n")
			done(log, nil)
		end
	)
end

function M.graphql(host: string, query: string, variables: { [string]: any }?, done: (data: any, err: string?) -> ())
	M.run("glab", { "api", "graphql", "--hostname", host, "--input", "-", "-H", "Content-Type: application/json" }, {
		stdin = tern.json.encode({ query = query, variables = variables }),
		timeout_ms = TIMEOUT_MS,
		env = GLAB_ENV,
	}, function(result)
		local failed = failure(host, result)
		if failed then
			done(nil, failed)
			return
		end
		local ok, body = pcall(tern.json.decode, result.stdout)
		if not ok or type(body) ~= "table" then
			done(nil, "GitLab answered with something other than JSON.")
		elseif type(body.errors) == "table" and body.errors[1] then
			done(nil, "GitLab: " .. tostring(body.errors[1].message))
		else
			done(body.data or {}, nil)
		end
	end)
end

-- Runs mutation `name`; `err` is what GitLab refused it with.
function M.mutate(host: string, name: string, input: { [string]: any }, done: (err: string?) -> ())
	local kind = string.upper(string.sub(name, 1, 1)) .. string.sub(name, 2) .. "Input"
	local query = string.format("mutation($i: %s!) { %s(input: $i) { errors } }", kind, name)
	M.graphql(host, query, { i = input }, function(data, err)
		local answer = data and data[name]
		if err or not answer then
			done(err or "GitLab did not do it: you may lack the permission.")
		elseif answer.errors and answer.errors[1] then
			done(tostring(answer.errors[1]))
		else
			done(nil)
		end
	end)
end

-- Why a project or something in it is missing from an answer. Signed out,
-- GitLab hides what is private without saying so.
function M.missing(host: string, data: any, what: string): string
	return if data.currentUser then "There is no such " .. what .. ", or you can't see it." else M.signed_out(host)
end

-- Seconds since the epoch of an ISO 8601 time, by the days-from-civil
-- algorithm: `os.time` with a table reads local time.
function M.epoch(iso: string?): number
	local y, m, d, hh, mm, ss = string.match(iso or "", "^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
	if not y then
		return 0
	end
	local sign, zone_h, zone_m = string.match(iso or "", "([+-])(%d%d):?(%d%d)$")
	local ahead = if sign then (tonumber(zone_h) :: number) * 3600 + (tonumber(zone_m) :: number) * 60 else 0
	local year, month, day = tonumber(y) :: number, tonumber(m) :: number, tonumber(d) :: number
	if month <= 2 then
		year -= 1
	end
	local era = year // 400
	local yoe = year - era * 400
	local doy = (153 * (if month > 2 then month - 3 else month + 9) + 2) // 5 + day - 1
	local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
	return (era * 146097 + doe - 719468) * 86400
		+ (tonumber(hh) :: number) * 3600
		+ (tonumber(mm) :: number) * 60
		+ (tonumber(ss) :: number)
		- (if sign == "-" then -ahead else ahead)
end

function M.age(t: number): string
	local s = math.max(0, os.time() - t)
	if s < 3600 then
		return math.max(1, s // 60) .. "m"
	elseif s < 86400 then
		return s // 3600 .. "h"
	elseif s < 365 * 86400 then
		return s // 86400 .. "d"
	end
	return s // (365 * 86400) .. "y"
end

function M.took(seconds: number?): string
	if not seconds then
		return "—"
	end
	local s = math.floor(seconds)
	return if s < 60
		then s .. "s"
		elseif s < 3600 then string.format("%dm %02ds", s // 60, s % 60)
		else string.format("%dh %02dm", s // 3600, s % 3600 // 60)
end

function M.plural(n: number, noun: string): string
	return n .. " " .. noun .. (if n == 1 then "" else "s")
end

-- GitLab's color of a label as one of twelve hues, which the style sheet draws
-- to read on the theme.
local function hue_of(color: string?): string
	local r, g, b = string.match(color or "", "^#(%x%x)(%x%x)(%x%x)$")
	if not r or not g or not b then
		return "none"
	end
	local red, green, blue = tonumber(r, 16) :: number, tonumber(g, 16) :: number, tonumber(b, 16) :: number
	local high, low = math.max(red, green, blue), math.min(red, green, blue)
	local range = high - low
	if range < 24 then
		return "none"
	end
	local sixth = if high == red
		then ((green - blue) / range) % 6
		elseif high == green then (blue - red) / range + 2
		else (red - green) / range + 4
	return tostring(math.floor(sixth * 2 + 0.5) % 12)
end

local function labels_of(node: any): { Label }
	local labels: { Label } = {}
	for _, label in node.labels.nodes do
		table.insert(labels, { title = label.title, hue = hue_of(label.color) })
	end
	return labels
end

local function users_of(connection: any): { User }
	return if connection then connection.nodes else {}
end

-- Scheme and host of a web address: the paths GitLab gives start after them.
local function origin(url: string): string
	return string.match(url, "^(%a+://[^/]+)") or ""
end

local function number_of(id: string): string
	return string.match(id, "(%d+)$") or ""
end

function M.to_mr(host: string, node: any): Mr
	local project = node.project.fullPath
	local pipeline = node.headPipeline
	return {
		key = host .. "/" .. project .. "!" .. node.iid,
		host = host,
		iid = tostring(node.iid),
		project = project,
		title = node.title,
		url = node.webUrl,
		state = node.state,
		draft = node.draft == true,
		approved = node.approved == true,
		conflicts = node.conflicts == true,
		branch = node.sourceBranch,
		author = if node.author then node.author.username else "ghost",
		created = M.epoch(node.createdAt),
		updated = M.epoch(node.updatedAt),
		comments = node.userNotesCount or 0,
		pipeline = if pipeline then string.lower(pipeline.status) else nil,
		pipeline_id = if pipeline then number_of(pipeline.id) else nil,
		pipeline_url = if pipeline and pipeline.path then origin(node.webUrl) .. pipeline.path else nil,
		labels = labels_of(node),
		assignees = users_of(node.assignees),
		reviewers = users_of(node.reviewers),
	}
end

function M.to_issue(host: string, node: any): Issue
	local project = string.match(node.reference, "^(.+)#%d+$") or ""
	return {
		key = host .. "/" .. project .. "#" .. node.iid,
		host = host,
		iid = tostring(node.iid),
		project = project,
		title = node.title,
		url = node.webUrl,
		state = if node.state == "closed" then "closed" else "opened",
		confidential = node.confidential == true,
		author = if node.author then node.author.username else "ghost",
		created = M.epoch(node.createdAt),
		closed = if node.closedAt then M.epoch(node.closedAt) else nil,
		comments = node.userNotesCount or 0,
		merge_requests = node.mergeRequestsCount or 0,
		labels = labels_of(node),
		assignees = users_of(node.assignees),
		milestone = if node.milestone then node.milestone.title else nil,
	}
end

function M.to_pipeline(host: string, node: any): Pipeline
	local id, mr = number_of(node.id), node.mergeRequest
	local ref = node.ref or ""
	return {
		key = host .. "/" .. node.project.fullPath .. "~" .. id,
		host = host,
		id = id,
		project = node.project.fullPath,
		title = node.commitTitle or (if mr then mr.title else nil) or "Pipeline #" .. id,
		url = origin(node.project.webUrl) .. (node.path or ""),
		status = string.lower(node.status),
		source = node.source or "",
		ref = if string.find(ref, "^refs/merge%-requests/") then "" else ref,
		sha = string.sub(node.sha or "", 1, 8),
		sha_full = node.sha or "",
		user = node.user,
		created = M.epoch(node.createdAt),
		duration = node.duration,
		mr = if mr then tostring(mr.iid) else nil,
	}
end

-- `backend/ecp`: the last segment alone is ambiguous (`frontend/ecp`).
function M.short(project: string): string
	return string.match(project, "([^/]+/[^/]+)$") or project
end

-- The merge request of each of `branches` in `project`: the open one, else
-- the one updated last. `done` runs once, when every request has answered.
function M.by_branch(
	host: string,
	project: string,
	branches: { string },
	done: (found: { [string]: Mr }, err: string?) -> ()
)
	local found: { [string]: Mr } = {}
	local per_request = BRANCHES_PER_ALIAS * ALIASES_PER_REQUEST
	local pending = math.ceil(#branches / per_request)
	local problem: string? = nil
	if pending == 0 then
		done(found, nil)
		return
	end
	for start = 1, #branches, per_request do
		local params, fields = { "$p: ID!" }, {}
		local variables: { [string]: any } = { p = project }
		for alias = 0, ALIASES_PER_REQUEST - 1 do
			local from = start + alias * BRANCHES_PER_ALIAS
			if from > #branches then
				break
			end
			local to = math.min(from + BRANCHES_PER_ALIAS - 1, start + per_request - 1, #branches)
			variables["b" .. alias] = tern.json.array(table.move(branches, from, to, 1, {}))
			table.insert(params, "$b" .. alias .. ": [String!]")
			table.insert(
				fields,
				string.format(
					"m%d: mergeRequests(sourceBranches: $b%d, first: 100, sort: UPDATED_DESC) { nodes { ...F } }",
					alias,
					alias
				)
			)
		end
		local query = string.format(
			"query(%s) { currentUser { username } project(fullPath: $p) { %s } } %s",
			table.concat(params, ", "),
			table.concat(fields, " "),
			M.FRAGMENT
		)
		M.graphql(host, query, variables, function(data, err)
			pending -= 1
			problem = problem or err
			if data and data.project then
				for _, connection in data.project do
					for _, node in connection.nodes do
						local mr = M.to_mr(host, node)
						local known = found[mr.branch]
						if not known or (mr.state == "opened" and known.state ~= "opened") then
							found[mr.branch] = mr
						end
					end
				end
			elseif data and not data.currentUser then
				problem = problem or M.signed_out(host)
			end
			if pending == 0 then
				done(found, problem)
			end
		end)
	end
end

local PIPELINE_TONES: { [string]: string } = {
	success = "success",
	failed = "error",
	running = "accent",
	pending = "warning",
	created = "warning",
	preparing = "warning",
	waiting_for_resource = "warning",
	manual = "warning",
	scheduled = "warning",
}

function M.pipeline_text(status: string?): string
	if not status then
		return "none"
	end
	return if status == "success" then "passed" else (string.gsub(status, "_", " "))
end

function M.pipeline_tone(status: string?): string
	return status and PIPELINE_TONES[status] or "muted"
end

-- A title without its "Draft:", which the badge says.
function M.title(mr: Mr): string
	return (string.gsub(mr.title, "^Draft:%s*", ""))
end

-- What an open merge request needs next, most urgent first: id, heading.
M.STAGES = {
	{ "fix", "Needs fixing" },
	{ "wait", "Pipeline running" },
	{ "ready", "Ready" },
	{ "draft", "Drafts" },
}

function M.stage(mr: Mr): string
	if mr.draft then
		return "draft"
	elseif mr.conflicts or mr.pipeline == "failed" or mr.pipeline == "canceled" then
		return "fix"
	elseif mr.pipeline and mr.pipeline ~= "success" and mr.pipeline ~= "manual" and mr.pipeline ~= "skipped" then
		return "wait"
	end
	return "ready"
end

return M
