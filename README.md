<p align="center">
  <img src="./docs/screenshots/merge-requests.png" alt="The GitLab block in Tern: your merge requests, grouped by what they need next" width="100%" />
</p>

# GitLab for Tern

Merge requests, issues, pipelines and ovnfs checkouts inside [Tern](https://github.com/stencil-hq/tern) — on **gitlab.com** and your own GitLab.

A GitLab block designed like Tern's built-in GitHub block, built with `tern.ui` and the plugin SDK: native panes, keyboard-first navigation, light and dark themes, and no tokens handled by the plugin (everything goes through [`glab`](https://gitlab.com/gitlab-org/cli)).

- **Merge requests** — your open requests and requests to review, grouped by what they need next (*Needs fixing*, *Pipeline running*, *Ready*, *Drafts*). Open one for its conversation, commits, changes, pipeline jobs, reviewers, labels and merge checks; comment, reply, resolve threads, approve, merge, draft/ready, close/reopen.
- **Issues** — assigned and created issues (or a project's open/closed/all), with conversation, labels, milestone, related merge requests, and close/reopen/reply.
- **Pipelines** — project pipelines by branch/tag, username and status, plus your own open MRs' pipelines; open a pipeline for its jobs, run a job, retry or cancel, and read job logs.
- **Checkouts** — an ovnfs block listing your checkouts on GitLab repositories, each with its branch and merge request status; open one in a tab, review its changes, reveal it in Finder, or remove it safely.
- **Anywhere in Tern** — click a GitLab merge request, issue, pipeline or list link and it opens in a block (hold Option to open it in the browser instead). The *Merge request* widget keeps the focused folder's branch MR and pipeline on the widget bar.
- **gitlab.com and custom domains** — every host signed in through `glab`, `gitlab.com` by default, and any host under a `gitlab.*` domain. `ssh_host` and `subfolder` entries in `glab`'s config are respected too.

Screenshots use demo data (`acme/*` projects).

## Screenshots

<p align="center">
  <img src="./docs/screenshots/merge-request.png" alt="A merge request: conversation, reviewers, labels, merge checks and pipeline" width="100%" />
</p>

| Issues | Pipelines |
| --- | --- |
| <img src="./docs/screenshots/issues.png" alt="Assigned issues with labels, assignees, comment counts and linked merge requests" width="100%" /> | <img src="./docs/screenshots/pipelines.png" alt="Pipelines for your open merge requests with status, duration and commit" width="100%" /> |

<p align="center">
  <img src="./docs/screenshots/checkouts.png" alt="The Checkouts block: ovnfs checkouts with branch and merge request state" width="100%" />
</p>

<details>
<summary><b>Dark theme screenshots</b></summary>

| Merge requests | Merge request |
| --- | --- |
| <img src="./docs/screenshots/merge-requests-dark.png" alt="Merge requests, dark theme" width="100%" /> | <img src="./docs/screenshots/merge-request-dark.png" alt="Merge request page, dark theme" width="100%" /> |

| Issues | Pipelines |
| --- | --- |
| <img src="./docs/screenshots/issues-dark.png" alt="Issues, dark theme" width="100%" /> | <img src="./docs/screenshots/pipelines-dark.png" alt="Pipelines, dark theme" width="100%" /> |

<p align="center">
  <img src="./docs/screenshots/checkouts-dark.png" alt="Checkouts, dark theme" width="100%" />
</p>

</details>

## Install

Requirements:

- [Tern](https://github.com/stencil-hq/tern) with plugin support (uses plugin manifest `schema = 1`).
- The GitLab CLI, [`glab`](https://gitlab.com/gitlab-org/cli): `brew install glab` (or the package for your platform). All GitLab requests go through `glab`.
- Optional: `ovnfs` (the checkout CLI) for the **Checkouts** block and the *Checkout* / *Review changes* actions on merge requests.

Install from GitHub:

```sh
tern plugin install github.com/themuuln/tern-plugin-gitlab
```

Or link a local checkout:

```sh
git clone https://github.com/themuuln/tern-plugin-gitlab.git
tern plugin link ./tern-plugin-gitlab
```

Reload after pulling changes, and check that it loaded:

```sh
tern plugin reload gitlab
tern plugin list
```

The catalog shows two blocks: **GitLab** for merge requests, issues and pipelines, and **Checkouts**.

## Sign in

The plugin has no login of its own: it reads the hosts `glab` is signed in to. Use `glab` directly:

```sh
glab auth login --hostname gitlab.com
```

or for your own instance:

```sh
glab auth login --hostname git.example.com
```

Or run **Sign in to GitLab** from Tern's command palette. It opens your browser to create a personal access token with the `api` and `write_repository` scopes, validates it, and stores it with `glab auth login --hostname <host> --stdin` (installing `glab` with Homebrew first if it is missing). The token is typed into that terminal and never enters the plugin.

Hosts the plugin recognises:

- `gitlab.com`, always.
- Every host in `glab`'s config (any host you signed in to with `glab auth login`, including self-hosted instances on any domain).
- Any host whose name starts with `gitlab.` (for example `gitlab.example.com`), even before sign-in.

The plugin reads `glab`'s config (`$GLAB_CONFIG_DIR/config.yml`, or `glab-cli/config.yml` under `~/.config`, `$XDG_CONFIG_HOME` or `~/Library/Application Support`) to find the hosts and their `ssh_host` / `subfolder` entries.

## Using it

### Blocks

- **GitLab** (`gitlab.page`) — lists and pages for merge requests, issues and pipelines, with a back/forward history. Open it from the command palette (**New GitLab block**, which starts on the focused folder's project when it is on GitLab) or with any of the list commands below. The toolbar's **Merge requests / Issues / Pipelines** tabs switch between a project's lists in place.
- **Checkouts** (`gitlab.checkouts`) — ovnfs checkouts of GitLab repositories (open from **New Checkouts block** or **Show ovnfs checkouts**).

### Commands

Every command is in the palette and can be bound in Settings › Keyboard.

Blocks open to the right of the focused pane when it is at least 180 columns wide, else in a new tab. A block that is already open is focused where it is.

| Command | Action | Default key | What it does |
| --- | --- | --- | --- |
| List merge requests | `plugin.gitlab.list_mrs` | — | Lists merge requests of the focused folder's project — or switches the focused GitLab block to merge requests. Without a project, your own. |
| List issues | `plugin.gitlab.list_issues` | — | Same for issues. |
| List pipelines | `plugin.gitlab.list_pipelines` | — | Project pipelines, or your own open MRs' pipelines without a project. |
| List my merge requests | `plugin.gitlab.my_mrs` | `Ctrl+Alt+M` | Opens the block on your open merge requests. |
| List my issues | `plugin.gitlab.my_issues` | — | Your assigned issues. |
| Show ovnfs checkouts | `plugin.gitlab.checkouts` | `Ctrl+Alt+C` | Focuses the Checkouts block, or opens it. |
| Show this branch's merge request | `plugin.gitlab.mr_detail` | `Ctrl+Alt+D` | The open MR of the focused folder's checked-out branch. |
| Open this branch's merge request in the browser | `plugin.gitlab.open_mr` | — | Opens its web URL. |
| Show this branch's pipeline | `plugin.gitlab.open_pipeline` | — | The branch MR's pipeline, or opens its URL. |
| Open merge request by number… | `plugin.gitlab.mr_by_id` | — | Asks for an id (`!2614` or `2614`) and opens it in the focused project: the GitLab block's project, or the focused folder's repository. |
| Open issue by number… | `plugin.gitlab.issue_by_id` | — | Asks for an id (`#42` or `42`) and opens it in the focused project. |
| Open pipeline by ID… | `plugin.gitlab.pipeline_by_id` | — | Asks for an id (`#68640` or `68640`) and opens it in the focused project. |
| Sign in to GitLab | `plugin.gitlab.sign_in` | — | Asks for a host and runs `glab auth login` for it in a tab. |

Every action of the blocks is also a command (`GitLab: …` and `Checkouts: …`, ids `plugin.gitlab.page-<action>` and `plugin.gitlab.checkouts-<action>`), so any key shown below can be rebound.

### Keys — GitLab block

Press `?` in the block for the current sheet. Defaults:

| Key | Action |
| --- | --- |
| `1` / `2` / `3` (or the toolbar tabs) | Merge requests / Issues / Pipelines list of the same project, in place |
| `u` | Go to a project (recent, your work, your projects, or type `group/project` or an address) |
| `h` / `l` | Back / forward |
| `Tab` / `Shift+Tab` | Next / previous tab (list tabs, or a merge request's tabs) |
| `r` | Refresh |
| `?` | Show the keys |
| `Esc` | Clear the filter, go back, or close a page opened straight from a link |
| `[` / `]` | Previous / next merge request from the list it was opened from |

**In lists**

| Key | Action |
| --- | --- |
| `↑` `↓` or `j` `k` | Move |
| `PgUp` / `PgDn` | Move a page |
| `g` / `G` | First / last |
| `Enter` | Open |
| `/` | Search |
| `f` | Filter |
| `Shift+L` | Load more |
| `p` | Open the merge request's pipeline (on a merge request row) |
| `o` / `y` | Open in browser / copy link |
| `Shift+Y` | Copy full path (`group/project!412`) |
| `b` | Copy branch name |

**In a merge request**

| Key | Action |
| --- | --- |
| `m` | Merge |
| `a` | Approve / unapprove |
| `w` | Mark draft / ready |
| `d` | Review changes in Tern's Review (uses an ovnfs checkout; without one, shows *Files changed*) |
| `n` | Open a checkout on the MR branch |
| `p` | Open its pipeline |
| `s` | Run the selected job (opens *Pipeline* if needed) |
| `t` / `z` | Retry / cancel the pipeline |
| `c` | Comment |
| `e` | Reply to the selected thread |
| `v` | Resolve / reopen the selected thread |
| `,` / `.` | Previous / next thread |
| `x` | Close / reopen the merge request |
| `Enter` | Fold / unfold a file in *Files changed*, or open a job log |
| `↑` `↓` / `k` `j` | Scroll |

**In a pipeline**

| Key | Action |
| --- | --- |
| `s` | Run the selected job |
| `t` / `z` | Retry / cancel the pipeline |
| `m` | Show its merge request |

The same `c`, `e`, `v`, `,`, `.` and `x` keys work in an issue's conversation; `o`, `y`, `Shift+Y` and `b` work wherever they make sense.

### Keys — Checkouts block

| Key | Action |
| --- | --- |
| `Enter` | Open the checkout in a new tab |
| `d` | Review its changes in Tern's Review |
| `o` | Show the merge request of its branch |
| `Shift+O` | Open the checkout in the browser |
| `y` / `b` / `Shift+Y` | Copy path / branch name / link |
| `x` | Remove the checkout (asks first; checks what would be lost) |
| `/` | Search |
| `f` | Filter |
| `r` | Refresh |
| `?` | Show the keys |

Right-click a checkout for *Reveal in Finder* and the same actions.

### Search and filters

- `/` searches the loaded rows (`?` shows the syntax). Terms are case-insensitive and ANDed; `"quoted phrases"` match as a phrase; `-term` and `-"phrase"` exclude; `@user`, `author:`, `label:`, `repo:`, `branch:` and `status:` filter existing row metadata (exact, case-insensitive). Plain text on project merge requests and issues is still sent to GitLab's server search; operators are never sent as text. Local filtering is limited to the loaded rows, shown in the list footer, and **Load more** remains available even when there are no local matches yet.
- Numeric IIDs (`2430`, `!2430`, `#88`) and pasted same-host, same-project detail URLs (`.../-/merge_requests/2430`, `.../-/issues/88`, `.../-/pipelines/68640`) look up that item directly, even outside the loaded page. A URL of another host, project or kind never triggers a lookup.
- `f` opens a picker for **Repository**, **Label** (scoped labels are grouped by scope), **Author** and **Pipeline**. Choices within a group are alternatives; every group must match.
- Pipeline lists add the general search above (`/`) for ID/`#ID`, short/full SHA prefix, branch, status, source and user, alongside the branch/tag and username server fields (`f` focuses username) and a source filter.

### Links and the widget

- Clicking a GitLab merge request, issue, pipeline, or a project's list URL (`/-/merge_requests`, `/-/issues`, `/-/pipelines`, with the MR tabs `/diffs`, `/commits`, `/pipelines`) opens it in the GitLab block. Holding Option opens the web page instead.
- The **Merge request** widget shows the focused folder's branch MR (`!412 passed`, `draft`, `approved`, `no MR`, or `GitLab: sign in`) with a card of title, state, pipeline (linked) and branch. Clicking it opens the MR or the sign-in command.

## How it talks to GitLab

- All requests run through `glab api` (GraphQL and REST). The plugin never handles your token: `glab` keeps it in the keychain and reports the hosts from its config.
- Reads use `glab`'s GraphQL and REST endpoints; writes (merge, approve, draft, close/reopen, comment, resolve threads, retry/cancel jobs, and so on) are GraphQL mutations or REST POSTs through the same path.
- Merge request diffs, commits, job logs and checkouts are fetched lazily, when their tab or page is shown.
- Blocks refresh on focus, `r`, and after `git`/`glab` commands in the focused pane; open merge request and pipeline pages poll every 2 minutes (every 20 seconds while a pipeline runs), and the Checkouts block every 5 minutes.

## Development

```sh
git clone https://github.com/themuuln/tern-plugin-gitlab.git
cd tern-plugin-gitlab
tern plugin link .
tern plugin reload gitlab
tern plugin types .     # writes tern.d.luau for luau-lsp
```

Run scenarios against the local package with the plugin test harness:

```sh
tern plugin test . scenario.txt --out target/shots
```

A scenario is a plain-text script of Tern commands, for example:

```text
ready
palette "New GitLab"
key Enter
expect-node ".gl-row"
shot gitlab-mrs
```

The UI is built with `tern.ui` (`look.luau` has the shared pieces, `gitlab.css` has the styles), so the block follows Tern's light and dark themes.
