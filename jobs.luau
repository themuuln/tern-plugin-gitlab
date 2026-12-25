--!strict
-- The jobs of a pipeline: by stage, one's log, and starting them.

local desk = require("./desk")
local gitlab = require("./gitlab")
local keymap = require("./keymap")
local look = require("./look")
local rows = require("./rows")

local ui = tern.ui

local M = {}

M.FRAGMENT = [[
fragment J on Pipeline {
  id status duration cancelable retryable userPermissions { updatePipeline cancelPipeline }
  stages(first: 50) { nodes { name } }
  jobs(first: 100, retried: false) { pageInfo { hasNextPage } nodes {
    id name status duration allowFailure retryable playable webPath stage { name } } }
}]]

export type Job = {
	key: string,
	id: string,
	name: string,
	stage: string,
	status: string,
	tone: string,
	duration: number?,
	retryable: boolean,
	playable: boolean,
	url: string?,
}

export type Jobs = {
	desk: desk.Desk,
	project: string,
	raw: any, -- the pipeline as FRAGMENT gives it, nil without one
	list: { Job },
	cursor: string?,
	open: string?, -- whose log is shown
	logs: { [string]: string },
}

function M.new(of: desk.Desk, project: string): Jobs
	return { desk = of, project = project, raw = nil, list = {}, cursor = nil, open = nil, logs = {} }
end

-- By stage in the pipeline's order; inside one, what failed first. `url` is
-- any address on the same GitLab.
function M.apply(jobs: Jobs, pipeline: any, url: string)
	local was = rows.index(jobs.list, jobs.cursor)
	jobs.raw = pipeline
	jobs.list = {}
	if not pipeline then
		jobs.cursor, jobs.open = nil, nil
		return
	end
	local origin = string.match(url, "^(%a+://[^/]+)") or ""
	local order: { [string]: number } = {}
	for i, stage in pipeline.stages.nodes do
		order[stage.name] = i
	end
	for _, node in pipeline.jobs.nodes do
		local status = string.lower(node.status)
		table.insert(jobs.list, {
			key = node.id,
			id = string.match(node.id, "(%d+)$") or "",
			name = node.name,
			stage = if node.stage then node.stage.name else "",
			status = status,
			tone = if status == "failed" and node.allowFailure then "warning" else gitlab.pipeline_tone(status),
			duration = node.duration,
			retryable = node.retryable == true,
			playable = node.playable == true,
			url = if node.webPath then origin .. node.webPath else nil,
		})
	end
	local function rank(job: Job): number
		return if job.tone == "error" then 0 elseif job.status == "running" then 1 else 2
	end
	table.sort(jobs.list, function(a: Job, b: Job): boolean
		local x, y = order[a.stage] or 0, order[b.stage] or 0
		if x ~= y then
			return x < y
		elseif rank(a) ~= rank(b) then
			return rank(a) < rank(b)
		end
		return a.name < b.name
	end)
	jobs.cursor = rows.keep(jobs.list, jobs.cursor, was)
	if jobs.open and rows.index(jobs.list, jobs.open) == 0 then
		jobs.open = nil
	end
end

function M.at(jobs: Jobs, key: string?): Job?
	return jobs.list[rows.index(jobs.list, key)]
end

function M.failed(jobs: Jobs): number
	local n = 0
	for _, job in jobs.list do
		if job.tone == "error" then
			n += 1
		end
	end
	return n
end

local function load_log(jobs: Jobs, cx: BlockCx, job: Job)
	gitlab.job_log(jobs.desk.host, jobs.project, job.id, function(log, err)
		jobs.logs[job.key] = log or err or ""
		cx:render()
	end)
end

function M.show(jobs: Jobs, cx: BlockCx, key: string?)
	local job = M.at(jobs, key)
	if job then
		jobs.open, jobs.cursor = job.key, job.key
		load_log(jobs, cx, job)
	end
end

-- Reads on in the log of a running job.
function M.follow(jobs: Jobs, cx: BlockCx)
	local job = M.at(jobs, jobs.open)
	if job and job.status == "running" then
		load_log(jobs, cx, job)
	end
end

-- Starts a manual job, or runs a finished one again.
function M.start(jobs: Jobs, cx: BlockCx, key: string?)
	local job = M.at(jobs, key)
	if not job or desk.waits(jobs.desk, cx) then
		return
	elseif job.playable then
		desk.mutation(
			jobs.desk,
			cx,
			"Start " .. job.name .. "?",
			"job start",
			job.name .. " started",
			"jobPlay",
			{ id = job.key }
		)()
	elseif job.retryable then
		desk.mutation(
			jobs.desk,
			cx,
			"Run " .. job.name .. " again?",
			"job retry",
			job.name .. " runs again",
			"jobRetry",
			{ id = job.key }
		)()
	else
		cx:toast("info", job.name .. " can't be started now", gitlab.pipeline_text(job.status))
	end
end

-- Running the whole pipeline again, and stopping it.
function M.actions(jobs: Jobs, cx: BlockCx): { desk.Action }
	local raw = jobs.raw
	local out: { desk.Action } = {}
	if raw and raw.retryable then
		table.insert(out, {
			id = "retry",
			label = "Retry pipeline",
			why_not = if raw.userPermissions.updatePipeline then nil else "You can't retry this pipeline",
			run = desk.mutation(
				jobs.desk,
				cx,
				"Run the pipeline's failed and cancelled jobs again?",
				"pipeline retry",
				"pipeline runs again",
				"pipelineRetry",
				{ id = raw.id }
			),
		})
	end
	if raw and raw.cancelable then
		table.insert(out, {
			id = "cancel",
			label = "Cancel pipeline",
			why_not = if raw.userPermissions.cancelPipeline then nil else "You can't cancel this pipeline",
			run = desk.mutation(
				jobs.desk,
				cx,
				"Cancel the running pipeline?",
				"pipeline cancel",
				"pipeline cancelled",
				"pipelineCancel",
				{ id = raw.id }
			),
		})
	end
	return out
end

-- Does action `id` of the keymap to the job at the cursor; false when it is
-- none of a job's.
function M.press(jobs: Jobs, cx: BlockCx, id: string, key: string?): boolean
	local job = M.at(jobs, key or jobs.open or jobs.cursor)
	if id == "run-job" then
		M.start(jobs, cx, job and job.key)
	elseif not job or (id ~= "open-in-browser" and id ~= "copy-link") then
		return false
	elseif not job.url then
		cx:toast("info", job.name .. " has no page")
	elseif id == "copy-link" then
		cx:copy(job.url)
		cx:toast("success", "Copied the link of " .. job.name, job.url)
	else
		cx:open(job.url)
	end
	return true
end

-- Movement, Enter and Escape among the jobs. In a log they are the page's.
function M.key(jobs: Jobs, cx: BlockCx, key: Key): boolean
	if jobs.open then
		if key.name == "escape" then
			jobs.open = nil
			return true
		end
		return false
	end
	local moved = rows.move(jobs.list, jobs.cursor, key)
	if moved then
		jobs.cursor = moved
		rows.reveal(cx, jobs.list, moved)
	elseif key.name == "enter" then
		M.show(jobs, cx, jobs.cursor)
	else
		return false
	end
	return true
end

function M.event(jobs: Jobs, ev: UiEvent, cx: BlockCx): boolean
	if ev.ev ~= "action" then
		return false
	elseif ev.act == "job" then
		M.show(jobs, cx, ev.value)
	elseif ev.act == "all-jobs" then
		jobs.open = nil
	elseif ev.act == "run-job" then
		M.start(jobs, cx, ev.value)
	elseif (ev.act == "open-in-browser" or ev.act == "copy-link") and M.at(jobs, ev.value) then
		return M.press(jobs, cx, ev.act, ev.value)
	else
		return false
	end
	return true
end

-- Drawing ------------------------------------------------------------------

local MENU = { "run-job", "open-in-browser", "copy-link" }

type Stage = { name: string, from: number, to: number, tone: string, status: string }

local WORST = { "muted", "success", "warning", "accent", "error" }

local function stages_of(jobs: Jobs): { Stage }
	local out: { Stage } = {}
	local last: Stage? = nil
	for i, job in jobs.list do
		if not last or last.name ~= job.stage then
			last = { name = job.stage, from = i, to = i, tone = job.tone, status = job.status }
			table.insert(out, last :: Stage)
		else
			local stage = last :: Stage
			stage.to = i
			if (table.find(WORST, job.tone) or 0) > (table.find(WORST, stage.tone) or 0) then
				stage.tone, stage.status = job.tone, job.status
			end
		end
	end
	return out
end

local function job_row(jobs: Jobs, i: number, scope: string): Node
	local job = jobs.list[i]
	local startable = job.playable or job.retryable
	return look.box(
		if job.key == jobs.cursor then "gl-job cur" else "gl-job",
		look.some(
			look.status(job.status, job.tone),
			look.text("gl-job-t", job.name),
			look.text("gl-dim", gitlab.pipeline_text(job.status)),
			look.text("gl-took", gitlab.took(job.duration)),
			if startable
				then look.tool(
					if job.playable then "play" else "repeat",
					if job.playable then "Start" else "Run again",
					"run-job=" .. job.key
				)
				else look.box("gl-tool-room")
		),
		{
			id = rows.id(i),
			key = rows.id(i),
			actions = { click = "job=" .. job.key, menu = keymap.menu(scope, MENU, job.key) },
		}
	)
end

-- In one line, what became of the jobs.
function M.summary(jobs: Jobs): (string, string)
	local raw = jobs.raw
	local status = string.lower(raw.status)
	local failed = M.failed(jobs)
	local parts = { gitlab.plural(#jobs.list, "job") }
	if failed > 0 then
		table.insert(parts, failed .. " failed")
	end
	if raw.duration then
		table.insert(parts, "took " .. gitlab.took(raw.duration))
	end
	return "Pipeline " .. gitlab.pipeline_text(status), table.concat(parts, " · ")
end

-- A box per stage.
local function boxes(jobs: Jobs, scope: string): { Node }
	local out: { Node } = {}
	for _, stage in stages_of(jobs) do
		local box: { Node } = {
			look.box("gl-box-head", {
				look.status(stage.status, stage.tone),
				look.text("gl-box-t", stage.name),
				look.text("gl-dim", tostring(stage.to - stage.from + 1)),
			}),
		}
		for i = stage.from, stage.to do
			table.insert(box, job_row(jobs, i, scope))
		end
		table.insert(out, look.box("gl-box", box, { key = "stage-" .. stage.from }))
	end
	if jobs.raw.jobs.pageInfo.hasNextPage then
		table.insert(out, look.text("gl-dim", "The first 100 jobs."))
	end
	return out
end

-- The jobs beside a log.
local function side(jobs: Jobs): { Node }
	local out: { Node } = {
		look.box(
			if jobs.open then "gl-side-row" else "gl-side-row on",
			{ look.icon("activity"), look.text("gl-job-t", "Summary") },
			{ key = "all", actions = { click = "all-jobs" } }
		),
	}
	for _, stage in stages_of(jobs) do
		table.insert(out, look.text("gl-side-h", stage.name, { key = "stage-" .. stage.from }))
		for i = stage.from, stage.to do
			local job = jobs.list[i]
			table.insert(
				out,
				look.box(if job.key == jobs.open then "gl-side-row on" else "gl-side-row", {
					look.status(job.status, job.tone),
					look.text("gl-job-t", job.name, { title = job.name }),
					look.text("gl-took", if job.duration then gitlab.took(job.duration) else ""),
				}, { key = job.id, actions = { click = "job=" .. job.key } })
			)
		end
	end
	return out
end

local function log_view(jobs: Jobs, scope: string): Node
	local job = M.at(jobs, jobs.open) :: Job
	local log = jobs.logs[job.key]
	local startable = job.playable or job.retryable
	return look.box("gl-log", {
		look.box(
			"gl-log-head",
			look.some(
				look.tool("back", "All jobs  esc", "all-jobs"),
				look.status(job.status, job.tone),
				look.box("gl-log-t", {
					look.text("gl-box-t", job.name),
					look.text(
						"gl-dim",
						job.stage .. " · " .. gitlab.pipeline_text(job.status) .. " · " .. gitlab.took(job.duration)
					),
				}),
				look.box("gl-sp"),
				if startable
					then ui.button(if job.playable then "Start" else "Run again", {
						size = "sm",
						keys = keymap.caps(scope, "run-job"),
						disabled = jobs.desk.busy ~= nil,
						actions = { click = "run-job=" .. job.key },
					})
					else nil,
				if job.url then look.tool("open", "Open in browser", "open-in-browser=" .. job.key) else nil
			)
		),
		look.box("gl-log-body", {
			if not log
				then look.loading(12)
				elseif not string.find(log, "%S") then look.none("The log is empty.")
				else ui.ansi(log),
		}),
	}, { key = "log-" .. job.id })
end

-- The jobs, or one's log with the others beside it.
function M.view(jobs: Jobs, scope: string): Node
	if not jobs.raw then
		return look.nothing("activity", "No pipeline", "Nothing has run for the last commit.")
	elseif #jobs.list == 0 then
		return look.nothing("activity", "No jobs")
	end
	return look.box("gl-split", {
		look.box("gl-side", side(jobs), { key = "side" }),
		if jobs.open
			then look.box("gl-pane", { log_view(jobs, scope) })
			else look.box("gl-pane pad", boxes(jobs, scope)),
	}, { key = "jobs" })
end

return M
