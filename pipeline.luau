--!strict
-- A pipeline: its jobs and their logs.

local desk = require("./desk")
local feed = require("./feed")
local gitlab = require("./gitlab")
local hosts = require("./hosts")
local jobs = require("./jobs")
local keymap = require("./keymap")
local lists = require("./lists")
local look = require("./look")
local rows = require("./rows")

local POLL_MS = 2 * 60 * 1000
local RUNNING_POLL_MS = 20 * 1000

local QUERY = [[
query($p: ID!, $id: CiPipelineID!) { project(fullPath: $p) { webUrl pipeline(id: $id) {
  ...P ...J queuedDuration yamlErrorMessages
} } currentUser { username } }
]] .. gitlab.PIPELINE .. "\n" .. jobs.FRAGMENT

export type State = {
	cx: BlockCx,
	shell: desk.Shell,
	target: hosts.Target,
	pipeline: gitlab.Pipeline?,
	raw: any, -- the QUERY's pipeline
	desk: desk.Desk,
	jobs: jobs.Jobs,
	feed: feed.Feed,
}

local M = {}

function M.open(cx: BlockCx, target: hosts.Target, shell: desk.Shell): State
	local of: feed.Feed
	local own = desk.new(target.host, "Pipeline #" .. target.id, function()
		feed.refresh(of)
		shell.changed()
	end)
	local state: State = {
		cx = cx,
		shell = shell,
		target = target,
		pipeline = nil,
		raw = nil,
		desk = own,
		jobs = jobs.new(own, target.project),
		feed = nil :: any,
	}
	of = feed.new(cx, table.concat({ "pipeline", target.host, target.project, target.id }, "\n"), function()
		return if state.raw and state.raw.cancelable then RUNNING_POLL_MS else POLL_MS
	end, function(done)
		local variables = { p = target.project, id = "gid://gitlab/Ci::Pipeline/" .. target.id }
		gitlab.graphql(target.host, QUERY, variables, function(data, err)
			if data and not (data.project and data.project.pipeline) then
				done(nil, gitlab.missing(target.host, data, "pipeline"))
			else
				done(data, err)
			end
		end)
	end, function(data)
		local raw = data.project.pipeline
		state.raw = raw
		state.pipeline = gitlab.to_pipeline(target.host, raw)
		jobs.apply(state.jobs, raw, data.project.webUrl)
		jobs.follow(state.jobs, cx)
	end)
	state.feed = of
	feed.start(of)
	return state
end

function M.close(state: State)
	feed.close(state.feed)
end

function M.title(state: State): string
	return "Pipeline #" .. state.target.id
end

function M.url(state: State): string
	local to = state.target
	return hosts.address(to.host, to.project .. "/-/pipelines/" .. to.id)
end

function M.typing(_state: State): boolean
	return false
end

function M.press(state: State, id: string, key: string?): boolean
	if id == "refresh" then
		feed.refresh(state.feed)
		return true
	elseif not state.pipeline then
		return false
	elseif (id == "run-job" or state.jobs.open or key) and jobs.press(state.jobs, state.cx, id, key) then
		return true
	end
	return desk.run(state.desk, state.cx, jobs.actions(state.jobs, state.cx), id)
		or lists.act_on(state.pipeline, id, state.cx, state.shell)
end

function M.key(state: State, key: Key): boolean
	if desk.key(state.desk, key) then
		return true
	elseif key.ctrl or key.alt or key.meta then
		return false
	end
	return jobs.key(state.jobs, state.cx, key) or rows.scroll(state.cx, key, state.shell.scope)
end

function M.event(state: State, ev: UiEvent): boolean
	if desk.event(state.desk, ev) or jobs.event(state.jobs, ev, state.cx) then
		return true
	elseif ev.ev ~= "action" then
		return false
	elseif ev.act == "do" then
		return M.press(state, ev.value, nil)
	end
	return M.press(state, ev.act :: string, nil)
end

local MORE = { "refresh", "show-merge-request", "open-in-browser", "copy-link", "copy-branch-name" }

local function head(state: State): Node
	local pipeline = state.pipeline :: gitlab.Pipeline
	local more: { any } = {}
	for _, entry in keymap.menu(state.shell.scope, MORE, "") do
		table.insert(more, { id = string.gsub(entry.id, "=$", ""), label = entry.label, keys = entry.keys })
	end
	local buttons = desk.buttons(state.desk, state.shell.scope, jobs.actions(state.jobs, state.cx))
	table.insert(buttons, look.more(more))
	local status = pipeline.status
	return look.head(
		pipeline.title,
		"#" .. pipeline.id,
		buttons,
		look.some(
			look.pill(gitlab.pipeline_text(status), gitlab.pipeline_tone(status), look.status_icon(status)),
			look.box(
				"gl-says",
				look.some(
					look.text("gl-t", lists.source(pipeline.source)),
					if pipeline.user then look.text("gl-t", "by") else nil,
					if pipeline.user then look.text("gl-who", pipeline.user.username) else nil,
					look.text("gl-t", gitlab.age(pipeline.created) .. " ago"),
					if pipeline.ref ~= "" then look.text("gl-t", "on") else nil,
					if pipeline.ref ~= ""
						then look.branch(pipeline.ref, {
							title = "Copy " .. pipeline.ref,
							actions = { click = "copy-branch-name" },
						})
						else nil,
					look.text("gl-sha", pipeline.sha),
					if pipeline.mr
						then look.text("gl-link", "!" .. pipeline.mr, { actions = { click = "show-merge-request" } })
						else nil
				)
			)
		)
	)
end

local function fact(label: string, value: string): Node
	return look.box("gl-fact", { look.text("gl-dim", label), look.text("gl-fact-v", value) })
end

local function facts(state: State): Node
	local raw = state.raw
	local failed = jobs.failed(state.jobs)
	return look.box("gl-facts", {
		fact("Status", gitlab.pipeline_text(string.lower(raw.status))),
		fact("Duration", gitlab.took(raw.duration)),
		fact("Waited", gitlab.took(raw.queuedDuration)),
		fact("Jobs", #state.jobs.list .. (if failed > 0 then ", " .. failed .. " failed" else "")),
	}, { key = "facts" })
end

function M.main(state: State): { Node }
	local problem = state.feed.problem
	local out: { Node } = {}
	if problem then
		table.insert(out, look.trouble(problem, state.target.host))
	end
	if not state.pipeline then
		if not problem then
			table.insert(out, look.loading(10))
		end
		return out
	end
	table.insert(out, head(state))
	local errors = state.raw.yamlErrorMessages
	if errors and errors ~= "" then
		table.insert(
			out,
			look.box("gl-trouble", {
				look.box("gl-trouble-t", { look.icon("warn", "warning"), look.text("gl-t", "The CI file has errors") }),
				look.text("gl-trouble-err", errors),
			}, { key = "errors" })
		)
	end
	if not state.jobs.open then
		table.insert(out, facts(state))
	end
	table.insert(out, jobs.view(state.jobs, state.shell.scope))
	return out
end

function M.dock(state: State): Node?
	return desk.dock(state.desk)
end

function M.layer(_state: State): Node?
	return nil
end

return M
