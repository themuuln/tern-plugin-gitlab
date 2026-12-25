--!strict
-- An answer of GitLab that a view shows: the one kept from last time at once,
-- then a new one, and again every while as long as the view is on screen.

local cache = require("./cache")

-- An answer this old is asked for again when its view comes back.
local STALE_S = 45

local M = {}

export type Done = (value: any, err: string?) -> ()

export type Feed = {
	cx: BlockCx,
	name: string, -- of the question, in the cache
	keep: boolean, -- for the next start
	ask: (done: Done) -> (),
	apply: (value: any) -> (),
	every: () -> number, -- milliseconds
	loading: boolean,
	fetched: number?,
	problem: string?,
	asked: number, -- questions so far: only the last one's answer counts
	timer: TimerHandle?,
	closed: boolean,
}

local function show_kept(feed: Feed)
	local kept = cache.get(feed.name)
	feed.fetched = nil
	if kept then
		feed.fetched = kept.at
		feed.apply(kept.value)
	end
end

-- Who waits for the questions asked ahead, by name.
local going: { [string]: { Done } } = {}

function M.refresh(feed: Feed)
	if feed.loading or feed.closed then
		return
	end
	feed.loading = true
	feed.asked += 1
	local turn = feed.asked
	local function done(value: any, err: string?)
		if feed.closed or feed.asked ~= turn then
			return
		end
		feed.loading = false
		feed.problem = err
		if value ~= nil then
			feed.fetched = if feed.keep then cache.put(feed.name, value) else os.time()
			feed.apply(value)
		end
		feed.cx:render()
	end
	local ahead = going[feed.name]
	if ahead then
		table.insert(ahead, done)
	else
		feed.ask(done)
	end
end

-- Asks for what no view shows yet. One that opens meanwhile gets the answer.
function M.ahead(name: string, ask: (done: Done) -> ())
	local kept = cache.get(name)
	if going[name] or kept and os.time() - kept.at < STALE_S then
		return
	end
	local waiting: { Done } = {}
	going[name] = waiting
	ask(function(value, err)
		going[name] = nil
		if value ~= nil then
			cache.put(name, value)
		end
		for _, done in waiting do
			done(value, err)
		end
	end)
end

-- Goes over to the question `name`.
function M.turn(feed: Feed, name: string, keep: boolean)
	feed.asked += 1
	feed.loading = false
	feed.problem = nil
	feed.name, feed.keep = name, keep
	show_kept(feed)
	M.refresh(feed)
end

-- Goes over to `name` when its kept answer is still fresh, without asking
-- again. False when there is nothing fresh to show.
function M.reuse(feed: Feed, name: string, keep: boolean): boolean
	local kept = cache.get(name)
	if not kept or os.time() - kept.at > STALE_S then
		return false
	end
	feed.asked += 1
	feed.loading = false
	feed.problem = nil
	feed.name, feed.keep = name, keep
	show_kept(feed)
	return true
end

local function poll(feed: Feed)
	feed.timer = tern.timer(feed.every(), function()
		M.refresh(feed)
		feed.cx:render()
		poll(feed)
	end)
end

function M.sleep(feed: Feed)
	if feed.timer then
		feed.timer:cancel()
		feed.timer = nil
	end
end

function M.wake(feed: Feed)
	if not feed.fetched or os.time() - feed.fetched > STALE_S then
		M.refresh(feed)
	end
	if not feed.timer then
		poll(feed)
	end
end

function M.close(feed: Feed)
	M.sleep(feed)
	feed.closed = true
end

function M.new(cx: BlockCx, name: string, every: () -> number, ask: (done: Done) -> (), apply: (value: any) -> ()): Feed
	return {
		cx = cx,
		name = name,
		keep = true,
		ask = ask,
		apply = apply,
		every = every,
		loading = false,
		fetched = nil,
		problem = nil,
		asked = 0,
		timer = nil,
		closed = false,
	}
end

-- Shows what is kept and begins to ask. Apart from `new`, as `apply` may need
-- the feed.
function M.start(feed: Feed)
	show_kept(feed)
	M.wake(feed)
end

return M
