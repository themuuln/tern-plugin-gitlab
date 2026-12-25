--!strict
-- What changes something on GitLab: every such action asks first and waits for
-- `y`, one at a time. A comment is sent by its own Enter.

local gitlab = require("./gitlab")
local hosts = require("./hosts")
local keymap = require("./keymap")

local ui = tern.ui

-- GitLab works out a merge or a new pipeline after it has answered.
local SETTLE_MS = 4 * 1000

local M = {}

-- What a view needs of the block or the sheet it is in.
export type Shell = {
	scope: string, -- its keys in the keymap: "page" or "sheet"
	go: (to: hosts.Target) -> (),
	back: () -> (),
	changed: () -> (), -- GitLab did what the user asked
	ahead: ((target: hosts.Target) -> ())?, -- asks for what a page will show
}

export type Action = {
	id: string, -- of the keymap
	label: string,
	variant: ButtonVariant?,
	why_not: string?, -- shown, but can't be done now
	run: () -> (),
}

export type Desk = {
	host: string,
	name: string, -- "!12", what the toasts speak of
	confirm: { text: { Span }, run: () -> () }?,
	busy: string?,
	reread: () -> (),
}

function M.new(host: string, name: string, reread: () -> ()): Desk
	return { host = host, name = name, confirm = nil, busy = nil, reread = reread }
end

function M.copy(cx: BlockCx, what: string, text: string)
	cx:copy(text)
	cx:toast("success", "Copied " .. what, text)
end

function M.ask(desk: Desk, text: { Span }, run: () -> ())
	desk.confirm = { text = text, run = run }
end

-- Does what the user confirmed, says how it went and reads GitLab again.
function M.perform(desk: Desk, cx: BlockCx, doing: string, success: string, call: (done: (err: string?) -> ()) -> ())
	desk.busy = doing
	call(function(err)
		if err then
			cx:toast("error", desk.name .. " " .. doing .. " failed", err)
		else
			cx:toast("success", desk.name .. " " .. success)
		end
		desk.busy = nil
		desk.reread()
		tern.timer(SETTLE_MS, function()
			desk.reread()
		end)
		cx:render()
	end)
end

-- Asks `question`, then runs the mutation.
function M.mutation(
	desk: Desk,
	cx: BlockCx,
	question: string,
	doing: string,
	success: string,
	name: string,
	input: { [string]: any }
): () -> ()
	return function()
		M.ask(desk, { ui.span(question, "strong") }, function()
			M.perform(desk, cx, doing, success, function(done)
				gitlab.mutate(desk.host, name, input, done)
			end)
		end)
	end
end

-- Whether another change is still under way, which it says.
function M.waits(desk: Desk, cx: BlockCx): boolean
	if desk.busy then
		cx:toast("info", "Wait: " .. desk.busy)
		return true
	end
	return false
end

function M.run(desk: Desk, cx: BlockCx, actions: { Action }, wanted: string): boolean
	for _, action in actions do
		if action.id == wanted then
			if M.waits(desk, cx) then
				return true
			elseif action.why_not then
				cx:toast("info", action.label .. " is not possible now", action.why_not)
			else
				action.run()
			end
			return true
		end
	end
	return false
end

-- Those of `actions` in `ids`, or without `ids` all, as buttons.
function M.buttons(desk: Desk, scope: string, actions: { Action }, ids: { string }?, size: string?): { Node }
	local out: { Node } = {}
	for _, action in actions do
		if not ids or table.find(ids, action.id) then
			table.insert(
				out,
				ui.button(action.label, {
					key = action.id,
					size = size :: any,
					keys = keymap.caps(scope, action.id),
					variant = action.variant,
					disabled = action.why_not or desk.busy ~= nil,
					actions = { click = "do=" .. action.id },
				})
			)
		end
	end
	return out
end

-- True when the question took `key`.
function M.key(desk: Desk, key: Key): boolean
	local confirm = desk.confirm
	if not confirm then
		return false
	elseif key.name == "escape" or key.text == "n" then
		desk.confirm = nil
	elseif key.text == "y" then
		desk.confirm = nil
		confirm.run()
	else
		return false
	end
	return true
end

function M.event(desk: Desk, ev: UiEvent): boolean
	local confirm = desk.confirm
	if not confirm or ev.ev ~= "action" or (ev.act ~= "yes" and ev.act ~= "no") then
		return false
	end
	desk.confirm = nil
	if ev.act == "yes" then
		confirm.run()
	end
	return true
end

-- The question, or what is under way.
function M.dock(desk: Desk): Node?
	local confirm = desk.confirm
	if confirm then
		return ui.el("div", { class = "gl-ask" }, {
			ui.el("div", { class = "gl-ask-t" }, { ui.text(confirm.text :: { any }) }),
			ui.button("Cancel", { keys = { "esc" }, variant = "quiet", actions = { click = "no" } }),
			ui.button("Confirm", { keys = { "y" }, variant = "primary", actions = { click = "yes" } }),
		})
	elseif desk.busy then
		return ui.el("div", { class = "gl-ask" }, { ui.progress(nil, desk.busy .. "…") })
	end
	return nil
end

return M
