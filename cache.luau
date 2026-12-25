--!strict
-- What GitLab last answered, so a block opens with it at once and reads again
-- behind it. Kept in memory for the blocks of this machine and as one JSON file
-- per answer for the next start.

local M = {}

-- Raise it when the shape of a kept value changes: older files are left out.
local FORMAT = 3
local KEEP_S = 7 * 24 * 3600

export type Entry = { at: number, value: any }

local DIR = tern.plugin.data .. "/cache"
local entries: { [string]: Entry } = {}

local function path_of(name: string): string
	return DIR .. "/" .. string.gsub(name, "[^%w%-]", "_") .. ".json"
end

local function read(path: string): (Entry?, string?)
	local ok, kept = pcall(function()
		return tern.json.decode(tern.fs.read(path))
	end)
	if ok and type(kept) == "table" and kept.format == FORMAT and os.time() - kept.at < KEEP_S then
		return { at = kept.at, value = kept.value }, kept.name
	end
	return nil, nil
end

-- What the other half of the plugin kept: it shares the files, not the memory.
function M.from_file(name: string): Entry?
	local entry, of = read(path_of(name))
	return if of == name then entry else nil
end

function M.get(name: string): Entry?
	if not entries[name] then
		entries[name] = M.from_file(name)
	end
	return entries[name]
end

-- Returns when it was kept. A file that can't be written only costs the next
-- start its head start.
function M.put(name: string, value: any): number
	local at = os.time()
	entries[name] = { at = at, value = value }
	pcall(function()
		tern.fs.mkdir(DIR)
		tern.fs.write(path_of(name), tern.json.encode({ format = FORMAT, name = name, at = at, value = value }))
	end)
	return at
end

-- Deletes the files `get` would refuse.
function M.prune()
	pcall(function()
		for _, file in tern.fs.list(DIR) do
			local path = DIR .. "/" .. file
			if not read(path) then
				tern.fs.remove(path)
			end
		end
	end)
end

return M
