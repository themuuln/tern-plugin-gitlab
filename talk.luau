--!strict
-- The conversation of a merge request or an issue: what happened to it and what
-- people wrote, oldest first, and the field to write in.

local desk = require("./desk")
local gitlab = require("./gitlab")
local keymap = require("./keymap")
local look = require("./look")
local rows = require("./rows")

local ui = tern.ui

-- Events in a row beyond which only the last SHOWN are drawn.
local FOLD = 6
local SHOWN = 3
local COMMITS = 5

local M = {}

-- The newest 100: that is where the conversation is.
M.DISCUSSIONS = [[
  discussions(last: 100) { pageInfo { hasPreviousPage } nodes { id resolvable resolved resolvedBy { username }
    notes(first: 50) { nodes { author { username } body createdAt system systemNoteIconName lastEditedAt url
      position { filePath newLine oldLine diffRefs { headSha } } } } } }
]]

export type Thread = {
	key: string,
	resolvable: boolean,
	resolved: boolean,
	resolver: string?,
	file: string?,
	line: number?,
	head: string?, -- the commit its line is of
	notes: { any },
}
type Entry = { key: string, thread: Thread?, note: any }
-- Text around the caret.
type Draft = { before: string, after: string }

export type Talk = {
	desk: desk.Desk,
	noteable: string, -- its global id
	may: boolean, -- write here
	entries: { Entry },
	threads: { Thread },
	cut: boolean, -- there is more than was read
	drafts: { [string]: Draft }, -- by thread, "" for a new comment
	at: string?, -- the draft that takes the keys
	cursor: string?, -- thread
	unfolded: { [string]: boolean },
}

function M.new(of: desk.Desk): Talk
	return {
		desk = of,
		noteable = "",
		may = false,
		entries = {},
		threads = {},
		cut = false,
		drafts = {},
		at = nil,
		cursor = nil,
		unfolded = {},
	}
end

function M.apply(talk: Talk, noteable: string, may: boolean, discussions: any)
	talk.noteable = noteable
	talk.may = may
	talk.cut = discussions.pageInfo.hasPreviousPage == true
	talk.entries, talk.threads = {}, {}
	for _, node in discussions.nodes do
		local first = node.notes.nodes[1]
		if not first then
			continue
		elseif first.system then
			table.insert(talk.entries, { key = node.id, thread = nil, note = first })
			continue
		end
		local at = first.position
		local thread: Thread = {
			key = node.id,
			resolvable = node.resolvable == true,
			resolved = node.resolved == true,
			resolver = if node.resolvedBy then node.resolvedBy.username else nil,
			file = at and at.filePath,
			line = at and (at.newLine or at.oldLine),
			head = at and at.diffRefs and at.diffRefs.headSha,
			notes = node.notes.nodes,
		}
		table.insert(talk.threads, thread)
		table.insert(talk.entries, { key = node.id, thread = thread, note = first })
	end
	table.sort(talk.entries, function(a: Entry, b: Entry): boolean
		if a.note.createdAt ~= b.note.createdAt then
			return a.note.createdAt < b.note.createdAt
		end
		return a.key < b.key
	end)
	talk.cursor = rows.keep(talk.threads, talk.cursor, 0)
end

function M.unresolved(talk: Talk): number
	local n = 0
	for _, thread in talk.threads do
		if thread.resolvable and not thread.resolved then
			n += 1
		end
	end
	return n
end

local function thread_at(talk: Talk, key: string?): Thread?
	return talk.threads[rows.index(talk.threads, key)]
end

-- Writing ------------------------------------------------------------------

local function field(key: string): string
	return if key == "" then "comment" else "reply"
end

function M.typing(talk: Talk): boolean
	return talk.at ~= nil
end

-- Puts the caret in the field of thread `key`, or that of a new comment.
function M.write(talk: Talk, cx: BlockCx, key: string)
	if not talk.may then
		cx:toast("info", "You can't comment here")
		return
	end
	talk.drafts[key] = talk.drafts[key] or { before = "", after = "" }
	talk.at = key
	if key ~= "" then
		talk.cursor = key
		talk.unfolded[key] = true
	end
	cx:render()
	cx:frame({ { "focus", field(key) }, { "reveal", field(key), "nearest" } })
end

-- An empty reply goes away; whatever was written stays to go on with.
local function stop(talk: Talk, cx: BlockCx)
	local key = talk.at
	local draft = key and talk.drafts[key]
	if key and draft and draft.before .. draft.after == "" then
		talk.drafts[key] = nil
	end
	talk.at = nil
	cx:frame({ { "focus", tern.json.null } })
end

local function send(talk: Talk, cx: BlockCx, key: string)
	local draft = talk.drafts[key]
	if not draft or desk.waits(talk.desk, cx) then
		return
	end
	local body = draft.before .. draft.after
	if not string.find(body, "%S") then
		return
	end
	desk.perform(talk.desk, cx, "comment", "comment sent", function(done)
		gitlab.mutate(
			talk.desk.host,
			"createNote",
			{ noteableId = talk.noteable, body = body, discussionId = if key ~= "" then key else nil },
			function(err)
				-- What was written stays until GitLab has it.
				if not err and talk.drafts[key] == draft then
					talk.drafts[key] = nil
					if talk.at == key then
						talk.at = nil
						cx:frame({ { "focus", tern.json.null } })
					end
				end
				done(err)
			end
		)
	end)
end

-- A key while a comment is written.
local function type_key(talk: Talk, key: Key, cx: BlockCx): boolean
	local at = talk.at :: string
	local draft = talk.drafts[at]
	if key.name == "enter" and not key.shift and not key.alt then
		send(talk, cx, at)
	elseif talk.desk.busy or key.ctrl or key.meta then
		return false
	elseif key.name == "enter" then
		draft.before ..= "\n"
	elseif key.name == "escape" then
		stop(talk, cx)
	elseif key.name == "backspace" then
		if key.alt then
			draft.before = string.match(draft.before, "^(.-)%S*%s*$") or ""
		else
			draft.before = string.sub(draft.before, 1, (utf8.offset(draft.before, -1) or 1) - 1)
		end
	elseif key.name == "delete" then
		draft.after = string.sub(draft.after, utf8.offset(draft.after, 2) or 1)
	elseif key.name == "left" then
		local cut = utf8.offset(draft.before, -1) or 1
		draft.after = string.sub(draft.before, cut) .. draft.after
		draft.before = string.sub(draft.before, 1, cut - 1)
	elseif key.name == "right" then
		local cut = utf8.offset(draft.after, 2) or 1
		draft.before ..= string.sub(draft.after, 1, cut - 1)
		draft.after = string.sub(draft.after, cut)
	elseif key.name == "home" then
		local line = string.match(draft.before, "[^\n]*$") or ""
		draft.after = line .. draft.after
		draft.before = string.sub(draft.before, 1, #draft.before - #line)
	elseif key.name == "end" then
		local line = string.match(draft.after, "^[^\n]*") or ""
		draft.before ..= line
		draft.after = string.sub(draft.after, #line + 1)
	elseif key.text and key.name ~= "tab" and utf8.len(key.text) then
		draft.before ..= string.gsub(key.text, "\r\n?", "\n")
	else
		return false
	end
	return true
end

-- True when the field being written in took `key`.
function M.key(talk: Talk, key: Key, cx: BlockCx): boolean
	return talk.at ~= nil and type_key(talk, key, cx)
end

local function toggle_resolved(talk: Talk, cx: BlockCx, thread: Thread)
	if desk.waits(talk.desk, cx) then
		return
	elseif not thread.resolvable then
		cx:toast("info", "This is a comment, not a thread to resolve")
		return
	end
	desk.mutation(
		talk.desk,
		cx,
		if thread.resolved then "Open this thread again?" else "Resolve this thread?",
		"thread change",
		if thread.resolved then "thread is open again" else "thread resolved",
		"discussionToggleResolve",
		{ id = thread.key, resolve = not thread.resolved }
	)()
end

local function thread_id(i: number): string
	return "thread-" .. i
end

local function step(talk: Talk, cx: BlockCx, by: number)
	local thread = talk.threads[math.clamp(rows.index(talk.threads, talk.cursor) + by, 1, math.max(1, #talk.threads))]
	if thread then
		talk.cursor = thread.key
		cx:render()
		cx:frame({ { "reveal", thread_id(rows.index(talk.threads, thread.key)), "nearest" } })
	end
end

-- Does action `id` of the keymap, to thread `key` or the one at the cursor;
-- false when it is none of the conversation's.
function M.press(talk: Talk, cx: BlockCx, id: string, key: string?): boolean
	local thread = thread_at(talk, key or talk.cursor)
	if id == "comment" then
		M.write(talk, cx, "")
	elseif id == "next-thread" then
		step(talk, cx, 1)
	elseif id == "previous-thread" then
		step(talk, cx, -1)
	elseif id ~= "reply" and id ~= "resolve-thread" then
		return false
	elseif not thread then
		cx:toast("info", "Pick a thread first", ". and , go through them")
	elseif id == "reply" then
		M.write(talk, cx, thread.key)
	else
		talk.cursor = thread.key
		toggle_resolved(talk, cx, thread)
	end
	return true
end

function M.event(talk: Talk, ev: UiEvent, cx: BlockCx): boolean
	if ev.ev == "focus" and (ev.id == "comment" or ev.id == "reply") then
		M.write(talk, cx, if ev.id == "comment" then "" else talk.at or talk.cursor or "")
	elseif ev.ev ~= "action" then
		return false
	elseif ev.act == "send" then
		send(talk, cx, ev.value or "")
	elseif ev.act == "discard" then
		talk.drafts[ev.value or ""] = nil
		if talk.at == (ev.value or "") then
			stop(talk, cx)
		end
	elseif ev.act == "unfold" then
		talk.unfolded[ev.value] = not talk.unfolded[ev.value]
		talk.cursor = if thread_at(talk, ev.value) then ev.value else talk.cursor
	elseif ev.act == "copy-note" then
		cx:copy(ev.value)
		cx:toast("success", "Copied the link of the comment", ev.value)
	elseif ev.act == "comment" or ev.act == "reply" or ev.act == "resolve-thread" then
		return M.press(talk, cx, ev.act, ev.value)
	else
		return false
	end
	return true
end

-- Drawing ------------------------------------------------------------------

local EVENT_ICONS: { [string]: string } = {
	commit = "commit",
	["git-commit"] = "commit",
	["git-merge"] = "merge",
	merge = "merge",
	label = "tag",
	labels = "tag",
	pencil = "pen",
	["pencil-square"] = "pen",
	approval = "check",
	check = "check",
	["check-circle"] = "check",
	unapproval = "x",
	user = "user",
	users = "users",
	assignee = "user",
	["issue-close"] = "slash-circle",
	["merge-request-close"] = "slash-circle",
	issues = "repeat",
	["merge-request-open"] = "pull",
	["merge-request"] = "pull",
	fork = "branch",
	link = "link",
	["comment-dots"] = "message",
	comment = "message",
	comments = "message",
	lock = "lock",
	["lock-open"] = "lock",
	eye = "info",
	["eye-slash"] = "info",
	clock = "clock",
	timer = "clock",
	calendar = "clock",
	milestone = "tag",
	task = "check",
}

local ENTITIES: { [string]: string } =
	{ ["&lt;"] = "<", ["&gt;"] = ">", ["&quot;"] = '"', ["&#39;"] = "'", ["&amp;"] = "&" }

-- What GitLab wrote about an event, without its Markdown and HTML.
local function words(text: string): string
	local seen = string.gsub(text, "%[([^%]]*)%]%([^%)]*%)", "%1")
	seen = string.gsub(string.gsub(seen, "<[^>]+>", ""), "[`*]", "")
	seen = string.gsub(seen, "&[%w#]+;", ENTITIES)
	return string.match(seen, "^%s*(.-)%s*$") or ""
end

local function author_of(note: any): string
	return if note.author then note.author.username else "ghost"
end

local function when(iso: string): Node
	return look.text("gl-dim", gitlab.age(gitlab.epoch(iso)) .. " ago", {
		title = os.date("%Y-%m-%d %H:%M", gitlab.epoch(iso)),
	})
end

local function item(class: string, mark: Node, body: Node, props: { [string]: any }?): Node
	return look.box("gl-item " .. class, { look.box("gl-gut", { mark }), body }, props)
end

-- `sha - title` of the commits a push added.
local function pushed(body: string): { Node }
	local out: { Node } = {}
	local total = 0
	for line in string.gmatch(body, "<li>(.-)</li>") do
		total += 1
		local sha, title = string.match(words(line), "^(%x+)%s+%-%s+(.+)$")
		if total <= COMMITS then
			table.insert(
				out,
				look.box(
					"gl-push",
					look.some(
						look.icon("commit"),
						look.text("gl-push-t", title or words(line)),
						if sha then look.text("gl-sha", sha) else nil
					)
				)
			)
		end
	end
	if total > COMMITS then
		table.insert(out, look.text("gl-dim", "and " .. total - COMMITS .. " more"))
	end
	return out
end

local function event_row(entry: Entry): Node
	local note = entry.note
	local first = string.match(note.body, "^[^\r\n]*") or ""
	local body = look.box("gl-ev", {
		look.box("gl-line", {
			look.text("gl-who", author_of(note)),
			look.text("gl-t", words(first)),
			when(note.createdAt),
		}),
		table.unpack(pushed(note.body)),
	})
	local mark = look.box("gl-mark", { look.icon(EVENT_ICONS[note.systemNoteIconName or ""] or "history") })
	return item("event", mark, body, { key = string.match(entry.key, "[^/]+$") })
end

local function headline(note: any, author: string, verb: string?): { Node }
	local who = author_of(note)
	return look.some(
		look.text("gl-who", who),
		if verb then look.text("gl-t", verb) else nil,
		when(note.createdAt),
		if note.lastEditedAt then look.text("gl-dim", "edited") else nil,
		look.box("gl-sp"),
		if who == author then look.text("gl-role", "Author") else nil
	)
end

local function prose(markdown: string): Node
	return look.box("gl-prose", { ui.md(markdown, { run = false }) })
end

-- What the thing itself says, first in the conversation.
function M.opening(author: string, created: string, description: string, none: string): Node
	return item(
		"",
		look.avatar(author, "md"),
		look.box("gl-post", {
			look.box("gl-post-head", {
				look.text("gl-who", author),
				look.text("gl-t", "opened this"),
				when(created),
				look.box("gl-sp"),
				look.text("gl-role", "Author"),
			}),
			if string.find(description, "%S") then prose(description) else look.text("gl-post-none", none),
		}),
		{ key = "opening" }
	)
end

local function utf16_len(text: string): number
	local n = 0
	for _, code in utf8.codes(text) do
		n += if code > 0xFFFF then 2 else 1
	end
	return n
end

local function editor(talk: Talk, key: string, placeholder: string): { Node }
	local draft = talk.drafts[key]
	local text = if draft then draft.before .. draft.after else ""
	local busy = talk.desk.busy ~= nil
	return look.some(
		ui.node("editor", {
			id = field(key),
			key = field(key),
			text = text,
			cursor = if draft then utf16_len(draft.before) else 0,
			placeholder = placeholder,
			maxLines = 12,
		}),
		look.box(
			"gl-foot",
			look.some(
				look.text("gl-dim", if talk.at == key then "⇧⏎ new line   esc stop" else ""),
				look.box("gl-sp"),
				if text ~= ""
					then ui.button("Discard", {
						size = "sm",
						variant = "quiet",
						disabled = busy,
						actions = { click = "discard=" .. key },
					})
					else nil,
				ui.button(if key == "" then "Comment" else "Reply", {
					size = "sm",
					variant = "primary",
					keys = { "⏎" },
					disabled = busy or not string.find(text, "%S"),
					actions = { click = "send=" .. key },
				})
			)
		)
	)
end

local MENU = { "reply", "resolve-thread" }
local COMMENT_MENU = { "reply" }

local function menu_of(thread: Thread, scope: string): { any }
	local menu = keymap.menu(scope, if thread.resolvable then MENU else COMMENT_MENU, thread.key)
	local url = thread.notes[1].url
	if url then
		table.insert(menu, { id = "copy-note=" .. url, label = "Copy link of the comment" })
	end
	return menu
end

local function thread_card(
	talk: Talk,
	thread: Thread,
	i: number,
	author: string,
	head_sha: string?,
	scope: string
): Node
	local open = not thread.resolved or talk.unfolded[thread.key] == true
	local first = thread.notes[1]
	local body: { Node } = {}
	if thread.file or thread.resolvable then
		local place = if thread.file then thread.file .. (if thread.line then ":" .. thread.line else "") else "Thread"
		table.insert(
			body,
			look.box(
				if open then "gl-th-head open" else "gl-th-head",
				look.some(
					look.icon(if thread.file then "file" else "message"),
					look.text("gl-th-place", place, { title = place }),
					if thread.head
							and head_sha
							and thread.head ~= head_sha
						then look.pill("Outdated", "warning")
						else nil,
					look.box("gl-sp"),
					if thread.resolved
						then look.text(
							"gl-dim",
							"Resolved" .. (if thread.resolver then " by " .. thread.resolver else "")
						)
						else nil,
					if thread.resolved then look.icon(if open then "chev" else "chev-r") else nil
				),
				if thread.resolved then { actions = { click = "unfold=" .. thread.key } } else nil
			)
		)
	end
	if open then
		table.insert(body, look.box("gl-post-head", headline(first, author, if thread.file then nil else "commented")))
		table.insert(body, prose(first.body))
		for n = 2, #thread.notes do
			local note = thread.notes[n]
			if not note.system then
				table.insert(
					body,
					look.box("gl-reply", {
						look.box(
							"gl-post-head",
							{ look.avatar(author_of(note), "xs"), table.unpack(headline(note, author)) }
						),
						prose(note.body),
					})
				)
			end
		end
		if talk.drafts[thread.key] then
			table.insert(body, look.box("gl-write", editor(talk, thread.key, "Reply")))
		elseif thread.resolvable then
			local busy = talk.desk.busy ~= nil
			table.insert(
				body,
				look.box(
					"gl-foot line",
					look.some(
						if talk.may
							then ui.button("Reply", {
								size = "sm",
								disabled = busy,
								actions = { click = "reply=" .. thread.key },
							})
							else nil,
						ui.button(if thread.resolved then "Open again" else "Resolve", {
							size = "sm",
							variant = "quiet",
							icon = if thread.resolved then nil else "check",
							disabled = busy,
							actions = { click = "resolve-thread=" .. thread.key },
						})
					)
				)
			)
		end
	end
	return item(
		"",
		look.avatar(author_of(first), "md"),
		look.box(if talk.cursor == thread.key then "gl-post cur" else "gl-post", body, {
			actions = { menu = menu_of(thread, scope) },
		}),
		{ id = thread_id(i), key = thread_id(i) }
	)
end

-- The events and threads. `head_sha` is the commit now shown: a thread on
-- another is outdated.
function M.timeline(talk: Talk, author: string, head_sha: string?, scope: string): { Node }
	local out: { Node } = {}
	if talk.cut then
		table.insert(
			out,
			look.box("gl-earlier", {
				look.text("gl-dim", "Only the newest 100 entries."),
				ui.button("See all on GitLab", {
					size = "sm",
					variant = "quiet",
					actions = { click = "open-in-browser" },
				}),
			}, { key = "earlier" })
		)
	end
	local i = 1
	while i <= #talk.entries do
		local entry = talk.entries[i]
		if entry.thread then
			local n = rows.index(talk.threads, entry.key)
			table.insert(out, thread_card(talk, entry.thread, n, author, head_sha, scope))
			i += 1
			continue
		end
		local last = i
		while talk.entries[last + 1] and not talk.entries[last + 1].thread do
			last += 1
		end
		local from = i
		if last - i + 1 > FOLD and not talk.unfolded[entry.key] then
			from = last - SHOWN + 1
			table.insert(
				out,
				item(
					"event",
					look.box("gl-mark", { look.icon("more") }),
					look.box("gl-more", { look.text("gl-t", "Show " .. from - i .. " earlier events") }, {
						actions = { click = "unfold=" .. entry.key },
					}),
					{ key = "fold" .. i }
				)
			)
		end
		for n = from, last do
			table.insert(out, event_row(talk.entries[n]))
		end
		i = last + 1
	end
	return out
end

function M.composer(talk: Talk, me: string): Node?
	if not talk.may then
		return nil
	end
	return item(
		"last",
		look.avatar(me, "md"),
		look.box("gl-post gl-write", editor(talk, "", "Leave a comment")),
		{ key = "composer" }
	)
end

return M
