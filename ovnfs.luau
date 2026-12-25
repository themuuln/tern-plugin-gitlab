--!strict
-- ovnfs checkouts: listing them, and opening one on a branch.

local cache = require("./cache")
local gitlab = require("./gitlab")
local hosts = require("./hosts")

local M = {}

-- ovnfs keeps each checkout's git directory in its state directory. Reading
-- HEAD there takes 0.2 s for 378 checkouts; through their mount, 30 s.
function M.branch_of(name: string): string?
	local state_dir = tern.getenv("OVNFS_STATE") or (tern.getenv("HOME") or "") .. "/.local/state/ovnfs"
	local ok, head = pcall(function(): string
		return tern.fs.read(state_dir .. "/git/" .. name .. "/HEAD")
	end)
	return if ok then string.match(head, "^ref: refs/heads/([^\r\n]+)") else nil
end

function M.list(done: (items: { any }?, err: string?) -> ())
	gitlab.run("ovnfs", { "ls", "--json" }, { timeout_ms = 30000 }, function(result)
		local ok, body = pcall(tern.json.decode, result.stdout)
		if result.status ~= 0 or not ok or type(body) ~= "table" or type(body.checkouts) ~= "table" then
			done(nil, "ovnfs ls failed: " .. gitlab.first_lines(result.stderr, 3))
		else
			done(body.checkouts, nil)
		end
	end)
end

export type Place = { host: string, project: string }

-- The GitLab project of each source folder; folders of other hosts, and
-- folders that are gone, have none.
function M.projects_of(sources: { string }, done: ({ [string]: Place }) -> ())
	local script = 'for d; do git -C "$d" config --get remote.origin.url 2>/dev/null || echo; done'
	local args = { "-c", script, "sh" }
	for _, source in sources do
		table.insert(args, source)
	end
	gitlab.run("/bin/sh", args, { timeout_ms = 30000 }, function(result)
		local projects: { [string]: Place } = {}
		for i, line in string.split(result.stdout, "\n") do
			local source = sources[i]
			local host, project = hosts.remote(line)
			if source and host and project then
				projects[source] = { host = host, project = project }
			end
		end
		done(projects)
	end)
end

-- Asks the window half: the host half can't open tabs, reviews or blocks.
function M.ask_window(cx: BlockCx, verb: string, what: string)
	local encoded = string.gsub(what, "[^%w%-%._~/]", function(c)
		return string.format("%%%02X", string.byte(c))
	end)
	cx:open("tern-gitlab:" .. verb .. "?" .. encoded)
end

-- The checkouts of `project`, and the folder most of them were opened on.
local function checkouts_of(host: string, project: string, done: (items: { any }?, source: string?, err: string?) -> ())
	M.list(function(items, err)
		if not items then
			done(nil, nil, err)
			return
		end
		local sources: { string } = {}
		local uses: { [string]: number } = {}
		for _, item in items do
			if not uses[item.source] then
				table.insert(sources, item.source)
			end
			uses[item.source] = (uses[item.source] or 0) + 1
		end
		M.projects_of(sources, function(projects)
			local function its(folder: string): boolean
				local place = projects[folder]
				return place ~= nil and place.host == host and place.project == project
			end
			local source: string? = nil
			for folder, count in uses do
				if its(folder) and (not source or count > uses[source]) then
					source = folder
				end
			end
			local own: { any } = {}
			for _, item in items do
				if its(item.source) then
					table.insert(own, item)
				end
			end
			done(own, source, nil)
		end)
	end)
end

-- The checkout that has `branch` of `project`, and the folder to open one on.
function M.find_branch(
	host: string,
	project: string,
	branch: string,
	done: (found: { path: string, source: string? }?, err: string?) -> ()
)
	checkouts_of(host, project, function(items, source, err)
		if not items then
			done(nil, err)
			return
		end
		for _, item in items do
			if M.branch_of(item.name) == branch then
				done({ path = item.path, source = source }, nil)
				return
			end
		end
		done({ path = "", source = source }, nil)
	end)
end

type Folder = { source: string, root: string }

-- The folder to open checkouts of `project` on, and where they go. Kept: with
-- hundreds of checkouts, listing them can take ten seconds.
local function folder_of(host: string, project: string, done: (folder: Folder?, err: string?) -> ())
	local name = "folder of " .. host .. "/" .. project
	local kept = cache.get(name)
	if kept and tern.fs.exists(kept.value.source) then
		done(kept.value, nil)
		return
	end
	checkouts_of(host, project, function(items, source, err)
		if not items or not source then
			done(nil, err)
			return
		end
		local folder = { source = source, root = string.match(items[1].path, "^(.*)/") or "" }
		cache.put(name, folder)
		done(folder, nil)
	end)
end

-- Tern's Review shows a repository's staged changes. So each merge request gets
-- a checkout of its own with just its changes staged, apart from the ones the
-- user works in. Neither path nor `err`: no folder of `project` is known.
function M.review(
	host: string,
	project: string,
	iid: string,
	refs: { headSha: string, baseSha: string },
	done: (path: string?, err: string?) -> ()
)
	local name = "review-" .. string.gsub(string.lower(host .. "-" .. project), "[^a-z0-9._-]", "-") .. "-" .. iid
	local function fill(path: string, made: boolean)
		gitlab.run(
			"/bin/sh",
			{ tern.plugin.dir .. "/review.sh", path, iid, refs.headSha, refs.baseSha },
			{ timeout_ms = 120000, env = { GIT_TERMINAL_PROMPT = "0" } },
			function(result)
				if result.status == 0 then
					done(path, nil)
				elseif made then
					gitlab.run("ovnfs", { "rm", name }, { timeout_ms = 60000 }, function()
						done(nil, gitlab.first_lines(result.stderr, 3))
					end)
				else
					done(nil, gitlab.first_lines(result.stderr, 3))
				end
			end
		)
	end
	folder_of(host, project, function(folder, err)
		if not folder then
			done(nil, err)
			return
		elseif tern.fs.exists(folder.root .. "/" .. name) then
			fill(folder.root .. "/" .. name, false)
			return
		end
		local args = { "new", folder.source, "--name", name, "--rev", "HEAD" }
		gitlab.run("ovnfs", args, { timeout_ms = 60000 }, function(made)
			local path = string.match(made.stdout, "([^\r\n]+)%s*$")
			if made.status == 0 and path then
				fill(path, true)
			else
				done(nil, gitlab.first_lines(made.stderr, 3))
			end
		end)
	end)
end

-- Opens a checkout of `source` and puts `branch` as GitLab has it into it. A
-- checkout has branches of its own, so `source` keeps its own as they are.
-- One that can't get the branch is removed again.
function M.create(source: string, name: string, branch: string, done: (path: string?, err: string?) -> ())
	gitlab.run("ovnfs", { "new", source, "--name", name, "--rev", "HEAD" }, { timeout_ms = 60000 }, function(made)
		local path = string.match(made.stdout, "([^\r\n]+)%s*$")
		if made.status ~= 0 or not path then
			done(nil, gitlab.first_lines(made.stderr, 3))
			return
		end
		local script = 'git -C "$1" fetch -q origin "+refs/heads/$2:refs/remotes/origin/$2" && '
			.. 'git -C "$1" switch -q -C "$2" --track "origin/$2"'
		gitlab.run(
			"/bin/sh",
			{ "-c", script, "sh", path, branch },
			{ timeout_ms = 120000, env = { GIT_TERMINAL_PROMPT = "0" } },
			function(result)
				if result.status == 0 then
					done(path, nil)
					return
				end
				gitlab.run("ovnfs", { "rm", name }, { timeout_ms = 60000 }, function()
					done(nil, gitlab.first_lines(result.stderr, 3))
				end)
			end
		)
	end)
end

return M
