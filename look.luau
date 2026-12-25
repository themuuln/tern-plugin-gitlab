--!strict
-- The pieces all views are drawn from, after Tern's GitHub block. Their looks
-- are in gitlab.css, by the same class names.

local gitlab = require("./gitlab")

local ui = tern.ui

local M = {}

-- The nodes there are among `...`: a list with a hole in it ends there.
function M.some(...: Node?): { Node }
	local out: { Node } = {}
	for i = 1, select("#", ...) do
		local node = select(i, ...)
		if node then
			table.insert(out, node)
		end
	end
	return out
end

-- A box of class `class`.
function M.box(class: string, children: { Node }?, props: { [string]: any }?): Node
	local own: { [string]: any } = props or {}
	own.class = class
	return ui.el("div", own, children)
end

function M.text(class: string, text: string, props: { [string]: any }?): Node
	local own: { [string]: any } = props or {}
	own.class = class
	own.text = text
	return ui.el("span", own)
end

-- Tern has no icon of these: they are in icons/, painted by gitlab.css.
local OWN = { pull = true, draft = true, issue = true, ok = true, bad = true, wait = true, run = true, reload = true }

function M.icon(name: string, tone: string?): Node
	if (OWN :: any)[name] then
		return ui.el("span", { class = "gl-ico gl-i-" .. name, tone = tone })
	end
	return ui.node("icon", { name = name, tone = tone })
end

-- A button that is only an icon.
function M.tool(icon: string, title: string, click: string, off: boolean?): Node
	return ui.el("div", {
		class = if off then "gl-tool off" else "gl-tool",
		title = title,
		aria = title,
		attrs = { role = "button", ["aria-disabled"] = off == true },
		actions = if off then nil else { click = click },
	}, { M.icon(icon) })
end

function M.avatar(username: string, size: string?): Node
	return ui.node("avatar", { text = username, seed = username, size = size or "sm", title = "@" .. username })
end

function M.avatars(users: { gitlab.User }): Node?
	if #users == 0 then
		return nil
	end
	local out: { Node } = {}
	for i, user in users do
		if i <= 3 then
			table.insert(out, M.avatar(user.username))
		end
	end
	return M.box("gl-people", out)
end

function M.labels(labels: { gitlab.Label }): { Node }
	local out: { Node } = {}
	for _, label in labels do
		table.insert(out, M.text("gl-label", label.title, { attrs = { ["data-hue"] = label.hue } }))
	end
	return out
end

function M.branch(name: string, props: { [string]: any }?): Node
	return M.text("gl-branch", name, props)
end

-- `text` in a rounded chip of `tone`, after an icon.
function M.pill(text: string, tone: string, icon: string?): Node
	return ui.el(
		"span",
		{ class = "gl-pill", tone = tone },
		M.some(if icon then M.icon(icon) else nil, M.text("gl-t", text))
	)
end

function M.count(n: number | string): Node
	return M.text("gl-count", tostring(n))
end

local STATUS_ICONS: { [string]: string } = {
	success = "ok",
	failed = "bad",
	running = "wait",
	manual = "run",
	canceled = "slash-circle",
	canceling = "slash-circle",
	skipped = "minus",
}

function M.status_icon(status: string): string
	return STATUS_ICONS[status] or "wait"
end

-- The mark of a pipeline's or job's status.
function M.status(status: string, tone: string?): Node
	return ui.el("span", {
		class = "gl-status",
		tone = tone or gitlab.pipeline_tone(status),
		title = gitlab.pipeline_text(status),
	}, { M.icon(M.status_icon(status)) })
end

-- State of a merge request: words, tone, icon.
function M.mr_state(mr: gitlab.Mr): (string, string, string)
	if mr.state == "merged" then
		return "Merged", "accent", "merge"
	elseif mr.state == "closed" then
		return "Closed", "error", "bad"
	elseif mr.state == "locked" then
		return "Locked", "warning", "lock"
	elseif mr.draft then
		return "Draft", "muted", "draft"
	end
	return "Open", "success", "pull"
end

function M.issue_mark(issue: gitlab.Issue): Node
	local open = issue.state == "opened"
	return ui.el("span", {
		class = "gl-status",
		tone = if open then "success" else "accent",
		title = if open then "Open" else "Closed",
	}, { M.icon(if open then "issue" else "ok") })
end

-- Choices joined in one control: `{id, label, count?}`, a click sends `act`
-- with the id.
function M.segmented(tabs: { { any } }, current: string, act: string, key: string?): Node
	local out: { Node } = {}
	for _, tab in tabs do
		table.insert(
			out,
			M.box(
				if tab[1] == current then "gl-seg on" else "gl-seg",
				M.some(M.text("gl-t", tab[2]), if tab[3] then M.text("gl-n", tostring(tab[3])) else nil),
				{
					key = tab[1],
					attrs = { role = "tab", ["aria-selected"] = tab[1] == current },
					actions = { click = act .. "=" .. tab[1] },
				}
			)
		)
	end
	return M.box("gl-segs", out, { key = key or "segs", attrs = { role = "tablist" } })
end

-- What went wrong, with the way out when signing in to `host` is one.
function M.trouble(problem: string, host: string, act: string?): Node
	local sign_in = gitlab.needs_sign_in(problem)
	return M.box(
		"gl-trouble",
		M.some(
			M.box("gl-trouble-t", {
				M.icon("warn", "warning"),
				M.text("gl-t", if sign_in then problem else "GitLab did not answer as expected"),
			}),
			if sign_in then nil else M.text("gl-trouble-err", problem),
			ui.row(M.some(
				if sign_in
					then ui.button("Sign in to " .. host, {
						size = "sm",
						variant = "primary",
						actions = { click = "sign-in=" .. host },
					})
					else nil,
				ui.button("Try again", { size = "sm", actions = { click = act or "refresh" } })
			))
		),
		{ key = "trouble" }
	)
end

function M.loading(rows: number): Node
	return M.box("gl-loading", { ui.node("skeleton", { shape = "rows", rows = rows }) }, { key = "loading" })
end

function M.nothing(icon: string, title: string, text: string?): Node
	return M.box("gl-nothing", {
		ui.node("empty", { icon = icon, title = title, text = text }),
	}, { key = "nothing" })
end

-- One part of the column beside a page.
function M.rail(title: string, children: { Node }, chips: boolean?): Node
	return M.box("gl-rs", {
		M.text("gl-rs-t", title),
		M.box(if chips then "gl-rs-body chips" else "gl-rs-body", children),
	}, { key = "rail-" .. string.lower((string.gsub(title, "%s", "-"))) })
end

function M.none(text: string): Node
	return M.text("gl-dim", text)
end

function M.person(user: gitlab.User, mark: Node?): Node
	return M.box(
		"gl-rs-person",
		M.some(M.avatar(user.username), M.text("gl-rs-name", user.username, { title = user.name }), mark)
	)
end

function M.people_rail(title: string, users: { gitlab.User }): Node
	local out: { Node } = {}
	for _, user in users do
		table.insert(out, M.person(user))
	end
	return M.rail(title, if #out > 0 then out else { M.none("Nobody") })
end

function M.labels_rail(labels: { gitlab.Label }): Node
	return M.rail("Labels", if #labels > 0 then M.labels(labels) else { M.none("None") }, true)
end

function M.rails(parts: { Node }): Node
	return M.box("gl-rail", parts, { key = "rail" })
end

-- A conversation with the column beside it.
function M.convo(thread: { Node }, rail: Node): Node
	return M.box("gl-convo", { M.box("gl-thread", thread, { key = "thread" }), rail }, { key = "convo" })
end

-- The button of all else that can be done.
function M.more(items: { any }): Node
	return ui.node(
		"menu",
		{ key = "more", icon = "more", trigger = "quiet", align = "end", title = "More", items = items }
	)
end

-- What a page is about: title with number, buttons, and a line of facts.
function M.head(title: string, ref: string, buttons: { Node }, meta: { Node }): Node
	return M.box("gl-head", {
		M.box("gl-head-top", {
			M.box("gl-head-t", { M.text("gl-t", title), M.text("gl-ref", ref) }),
			M.box("gl-head-acts", buttons),
		}),
		M.box("gl-meta", meta),
	}, { key = "head" })
end

type Tab = { id: string, label: string, icon: string, count: number, mark: Node?, tail: Node? }

function M.tabs(tabs: { Tab }, current: string): Node
	local out: { Node } = {}
	for _, tab in tabs do
		table.insert(
			out,
			M.box(
				if tab.id == current then "gl-tab on" else "gl-tab",
				M.some(
					M.icon(tab.icon),
					M.text("gl-t", tab.label),
					tab.mark,
					if tab.count ~= 0 then M.count(tab.count) else nil,
					tab.tail
				),
				{
					key = tab.id,
					attrs = { role = "tab", ["aria-selected"] = tab.id == current },
					actions = { click = "tab=" .. tab.id },
				}
			)
		)
	end
	return M.box("gl-tabs", out, { key = "tabs", attrs = { role = "tablist" } })
end

-- Lines added and removed.
function M.changed(additions: number, deletions: number): Node
	return M.box("gl-changed", {
		M.text("gl-t", "+" .. additions, { tone = "success" }),
		M.text("gl-t", "−" .. deletions, { tone = "error" }),
	})
end

function M.freshness(loading: boolean, fetched: number?): string
	return if loading then "Refreshing…" elseif fetched then "Updated " .. os.date("%H:%M", fetched) else ""
end

return M
