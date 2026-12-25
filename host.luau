--!strict
-- The host half: the blocks, and the commands the window sends them.

local cache = require("./cache")
local checkouts = require("./checkouts")
local keymap = require("./keymap")
local page = require("./page")

type Kind = {
	block: any,
	typing: (state: any) -> boolean, -- whether keys are text now
	command: (state: any, id: string, cx: BlockCx) -> (),
}

-- The open blocks, by pane.
local live: { [number]: { scope: string, kind: Kind, state: any, cx: BlockCx } } = {}

local function define(scope: string, kind: Kind)
	local block = table.clone(kind.block)
	block.init = function(cx: BlockCx, args: { string }, saved: any): any
		local state = kind.block.init(cx, args, saved)
		live[cx.pane] = { scope = scope, kind = kind, state = state, cx = cx }
		return state
	end
	block.unmount = function(state: any)
		for pane, one in live do
			if one.state == state then
				live[pane] = nil
			end
		end
		kind.block.unmount(state)
	end
	tern.block.define(scope, block)
end

define("page", page :: any)
define("checkouts", checkouts :: any)

-- The user's chords, sent when a block gets the focus and with every command;
-- and where a page is to go.
tern.on("message", function(ev: HostMessage)
	local message = ev.data
	if message.get == "scope" then
		local one = live[message.pane]
		if one and one.scope == "page" then
			local target = page.target(one.state)
			return { kind = target.kind, host = target.host, project = target.project, id = target.id }
		end
		return { kind = "", host = "", project = "", id = "" }
	end
	keymap.set_chords(message.chords)
	local one = live[message.pane]
	if not one then
		return
	end
	if message.go and one.scope == "page" then
		page.go(one.state, message.go)
	elseif message.action and not one.kind.typing(one.state) then
		one.kind.command(one.state, message.action, one.cx)
	elseif message.action then
		-- A chord of one character is what the user meant to type.
		local text = keymap.typed(one.scope, message.action)
		if text then
			local key: Key = { name = text, text = text, ctrl = false, alt = false, shift = false, meta = false }
			one.kind.block.key(one.state, key, one.cx)
		end
	end
	one.cx:render()
end)

cache.prune()
