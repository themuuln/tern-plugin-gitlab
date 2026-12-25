--!strict
-- The GitLab hosts there are: gitlab.com, the ones `glab` is set up for, and
-- any other whose name begins with `gitlab.`. And what an address on one names.

local M = {}

M.DEFAULT = "gitlab.com"

-- What `glab` reads again and again in one tick, from one read of the file.
local KEEP_MS = 5 * 1000

export type Host = {
	name: string, -- as `glab --hostname` takes it, with a port if it has one
	ssh: string?, -- where git goes instead
	folder: string, -- what GitLab is installed under, "" or "gitlab"
	signed_in: boolean,
}

-- What a block shows a page of. `project` is "" for the user's own lists.
export type Target = {
	kind: string, -- mrs | issues | pipelines | mr | issue | pipeline
	host: string,
	project: string,
	id: string, -- of one thing: the number in its address
	tab: string?,
}

local function config(): string
	local home = tern.getenv("HOME") or ""
	local dir = tern.getenv("GLAB_CONFIG_DIR")
	local places = if dir
		then { dir }
		else {
			(tern.getenv("XDG_CONFIG_HOME") or home .. "/.config") .. "/glab-cli",
			home .. "/Library/Application Support/glab-cli",
		}
	for _, place in places do
		local ok, text = pcall(tern.fs.read, place .. "/config.yml")
		if ok then
			return text
		end
	end
	return ""
end

-- The hosts in glab's config.yml.
function M.parse(text: string): { Host }
	local hosts: { Host } = {}
	local inside, depth = false, 0
	for line in string.gmatch(text, "[^\r\n]+") do
		local indent = #(string.match(line, "^ *") or "")
		if indent == 0 then
			inside = string.match(line, "^hosts:%s*$") ~= nil
			depth = 0
		elseif inside and (depth == 0 or indent == depth) then
			local name = string.match(line, "^ +[\"']?([^\"'#%s]+)[\"']?:%s*$")
			if name then
				depth = indent
				table.insert(hosts, { name = name, ssh = nil, folder = "", signed_in = false })
			end
		elseif inside and hosts[#hosts] then
			local host = hosts[#hosts]
			local key, value = string.match(line, "^ +([%w_]+):%s*[\"']?(.-)[\"']?%s*$")
			if not value or value == "" then
				continue
			elseif key == "ssh_host" then
				host.ssh = value
			elseif key == "subfolder" then
				host.folder = string.match(value, "^/*(.-)/*$") or ""
			elseif key == "user" or key == "token" then
				host.signed_in = true
			end
		end
	end
	return hosts
end

local kept: { Host } = {}
local read_at = -math.huge

-- gitlab.com is always one of them.
function M.known(): { Host }
	if tern.now() - read_at > KEEP_MS then
		kept = M.parse(config())
		read_at = tern.now()
		for _, host in kept do
			if host.name == M.DEFAULT then
				return kept
			end
		end
		table.insert(kept, { name = M.DEFAULT, ssh = nil, folder = "", signed_in = false })
	end
	return kept
end

-- Whose work to show when nothing says which host: one the user is signed in
-- to, gitlab.com first.
function M.usual(): string
	local found: string? = nil
	for _, host in M.known() do
		if host.signed_in and (not found or host.name == M.DEFAULT) then
			found = host.name
		end
	end
	return found or M.DEFAULT
end

local function without_port(name: string): string
	return (string.gsub(name, ":%d+$", ""))
end

-- The host of `authority` in a git remote or web address, nil when it is no
-- GitLab. The port of an SSH address says nothing about the web one.
local function host_at(authority: string): Host?
	local name = string.lower((string.gsub(authority, "^.*@", "")))
	if name == "altssh.gitlab.com:443" or name == "altssh.gitlab.com" then
		name = M.DEFAULT
	end
	local close: Host? = nil
	for _, host in M.known() do
		if host.name == name or host.ssh == name then
			return host
		elseif without_port(host.name) == without_port(name) or host.ssh == without_port(name) then
			close = host
		end
	end
	if not close and string.find(name, "^gitlab%.") then
		return { name = name, ssh = nil, folder = "", signed_in = false }
	end
	return close
end

-- `path` without the folder GitLab is installed under.
local function below(host: Host, path: string): string
	local folder = host.folder .. "/"
	return if host.folder ~= "" and string.sub(path, 1, #folder) == folder then string.sub(path, #folder + 1) else path
end

-- The host and project path of a git remote (`git@`, `ssh://` or `https://`),
-- nil when it is not on GitLab.
function M.remote(url: string): (string?, string?)
	local authority: string?, path: string? = string.match(url, "^%a[%w+]*://([^/]+)/(.+)$")
	if not authority then
		authority, path = string.match(url, "^([^/:]+):/*(.+)$")
	end
	local host = authority and host_at(authority)
	if not host or not path then
		return nil, nil
	end
	local project = string.gsub(string.gsub(path :: string, "/+$", ""), "%.git$", "")
	return host.name, below(host, project)
end

-- The web address of `path` on `host`.
function M.address(host: string, path: string): string
	local folder = ""
	for _, known in M.known() do
		if known.name == host and known.folder ~= "" then
			folder = known.folder .. "/"
		end
	end
	return "https://" .. host .. "/" .. folder .. path
end

local LISTS: { [string]: string } = { merge_requests = "mrs", issues = "issues", pipelines = "pipelines" }
local THINGS: { [string]: string } =
	{ merge_requests = "mr", issues = "issue", work_items = "issue", pipelines = "pipeline" }
local TABS: { [string]: string } = {
	[""] = "conversation",
	["/"] = "conversation",
	["/diffs"] = "files",
	["/commits"] = "commits",
	["/pipelines"] = "jobs",
}

-- What a web address on a host the user is signed in to names, or on
-- `current_host` when searching that host. Nil for what the block has no page
-- of (a file, a filtered list, `.diff`).
function M.web(url: string, current_host: string?): Target?
	local authority, path = string.match(url, "^https?://([^/]+)/(.+)$")
	local host = authority and host_at(authority)
	if not host or not path or (not host.signed_in and host.name ~= current_host) then
		return nil
	end
	local project, what, rest = string.match(below(host, path), "^(.-)/%-/([%l_]+)(.*)$")
	if not project or not what or not rest then
		return nil
	end
	local id, tail = string.match(rest, "^/(%d+)([^?#]*)")
	if id and THINGS[what] then
		local tab = if what == "merge_requests" then TABS[tail or ""] else nil
		if what == "merge_requests" and not tab or what ~= "merge_requests" and tail ~= "" and tail ~= "/" then
			return nil
		end
		return { kind = THINGS[what], host = host.name, project = project, id = id, tab = tab }
	elseif LISTS[what] and (rest == "" or rest == "/") then
		return { kind = LISTS[what], host = host.name, project = project, id = "", tab = nil }
	end
	return nil
end

-- What the user types to go somewhere: an address, `group/project`, or that
-- after a host. Otherwise nil.
function M.typed(text: string, host: string): Target?
	local said = string.match(text, "^%s*(.-)[%s/]*$") or ""
	local web = M.web(said)
	if web then
		return web
	end
	local from, path = string.match(said, "^https?://([^/]+)/(.+)$")
	if not from then
		local first, rest = string.match(said, "^([^/%s]+%.[^/%s]+)/([^/%s]+/[^%s]+)$")
		if first and host_at(first) then
			from, path = first, rest
		end
	end
	local at = if from then host_at(from) else nil
	if from and not at then
		return nil
	end
	local project = if at and path then below(at, path) else said
	project = string.gsub(string.gsub(project, "/%-/.*$", ""), "%.git$", "")
	if not string.find(project, "^[%w_%.][%w_%.%-]*/[%w_%.%-/]+$") then
		return nil
	end
	return { kind = "mrs", host = if at then at.name else host, project = project, id = "", tab = nil }
end

return M
