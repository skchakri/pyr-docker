# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A Rails 8.1 control dashboard for starting, stopping and working on the PYR Rails clients and the personal apps on this machine: one card per app, with terminals (console, logs, Claude, ...) below the cards. It lives in `/home/kalyan/pyr-docker/dashboard/` inside the larger `pyr-docker/` project — the dashboard's parent directory contains the `docker-compose.yml` it controls.

## Common commands

```bash
# Run dashboard (port 3000)
bin/dev                        # exec rails server (reads PORT env if set)
bin/rails server -p 3000

# Lint / security
bin/ci                         # setup and all of the below
bin/rubocop -f github
bin/brakeman --no-pager
bin/bundler-audit
bin/importmap audit

# Setup after fresh clone
bin/setup                      # bundle install, clears logs/tmp, restarts server
```

There are **no tests** in this repo, and GitHub never runs `.github/workflows/ci.yml`: it only looks for workflows at the top of the repository. So run `bin/ci` yourself. Brakeman reports ten known warnings (as of December 2026): two about Ruby 3.2, which gets no more fixes, and eight about shell commands and paths. Those are built from app names that are looked up in the config files first.

On the dev machine the dashboard runs as the systemd user service `pyr-dashboard`, with `RAILS_ENV=development` and a short `PATH`. `systemctl --user restart pyr-dashboard` ends all open terminals and the host apps that were started from their cards.

The parent project has a `pyr.sh` wrapper for the docker-compose lifecycle:
```bash
../pyr.sh build                       # build all images
../pyr.sh up stampinup avon           # start specific clients
../pyr.sh down [client]               # stop
../pyr.sh logs <client>
../pyr.sh console <client>            # docker exec rails console
../pyr.sh status
../pyr.sh restart <client>
```

## Architecture

### No database
`config/application.rb` explicitly removes `active_record`, `active_storage`, `action_mailer`, `action_mailbox`, `action_text`, and `rails/test_unit`. Only ActionCable, ActionPack, ActionView, ActiveJob, ActiveModel are loaded. **Do not add ActiveRecord models** — there is no DB connection. Persistent state lives in memory (`PtySessionStore`) or `localStorage` on the client.

### The services that do the work

**`app/services/docker_service.rb`**: single source of truth for client definitions and lifecycle. It merges two sources:
1. **Compose services** parsed from `../docker-compose.yml`, each with a port, container name, host path and database.
2. **Extra clients** from `config/extra_clients.yml`: apps with a compose file of their own, and apps that run on the host.

`config/brands.yml` has the name, logo and colours for each card. `clients` adds the live part: container state, whether the port answers (`serving`), git branch and number of changed files, running terminals (`sessions`), whether there is a Gemfile (`gemfile`), and whether this is the dashboard that is answering (`own`). `stop` and `restart` refuse for `own`: the dashboard can't end itself and still answer.

Each client has a **type** that controls how start/stop/restart/logs work:
- `pyr` — `docker compose -f ../docker-compose.yml up/stop <name>` (PYR clients in the main compose file)
- `docker_compose` — `docker compose -f <compose_dir>/docker-compose.yml up/stop <service>` (apps with their own compose file, e.g. ownsites)
- `process` — host process; status via `lsof -i :PORT`, kill via PID lookup. `log_file` names the file that its `start_cmd` writes to. Without it, or as long as that file doesn't exist, Logs shows `log/development.log`

When adding a new client, decide which type fits and add to the appropriate source. **Do not memoize `client_definitions` at the class level** — it caches across requests and was previously a bug; the current code intentionally rebuilds each call.

**`app/services/pty_session.rb`**: one program in a terminal, with its last megabyte of output and the pages that show it. This is **the** mechanism that makes terminals survive page refresh: a page that leaves only detaches, and the program goes on until it ends or a person clicks "End session" (`stop`). `PtySessionStore` finds the running ones by `"#{client}__#{type}"` (e.g. `"stampinup__console"`).

### Terminal channel

`app/channels/terminal_channel.rb` is the only ActionCable channel. On subscribe, it either:
- **Reattaches**: if there is a running session, sends what the terminal showed so far as `{replay: ...}`.
- **Reports the end**: with `params[:resume]` and no such session, sends `{exited: true}`. A page that comes back must not start a new program by accident.
- **Starts one**: builds a shell command based on `params[:type]` (`console`, `bash`, `terminal`, `claude`, `logs`, `worker`, `scheduler`) and the client's type for a new `PtySession`. The command form differs for `pyr`/`docker_compose` (uses `docker exec`) vs `process` types (runs on the host, with the app's own Ruby).

Things that are easy to break:
- **All terminals share one Action Cable worker** (`worker_pool_size = 1` in `config/application.rb`). With more, letters typed quickly arrive in the wrong order. So nothing in the channel may wait. Programs start in a thread, and input goes through a queue and a thread per session, because writing waits while a program doesn't read.
- **Output goes to the pages directly**, under the lock of the session, and not through `ActionCable.server.broadcast`. Broadcasts go through a pool of threads, where the end of a program can overtake its last output.
- **Never cut output in the middle of a character.** The JSON encoder refuses it, and the page waits forever. When old output is dropped, the switches in it are kept, because programs set them only once. `\e[?2004h`, for example, makes the terminal mark text as pasted.
- **Classes in `app/` are replaced when code changes**, for example by a `git pull`. That's why the list of running terminals and the environment for programs are in `config.x`.
- **Interactive shells ignore TERM**, and a signal only reaches `docker exec`, not the program in the container. So ending a session types Ctrl+C and Ctrl+D, one after the other, and only then sends HUP and KILL.
- **Programs don't get the dashboard's environment** but the one from the person's own shell (`app/services/shell_environment.rb`). Otherwise `claude` isn't found, other apps load the dashboard's gems, and with `RAILS_ENV=development` their tests run against their development database.

### Who may use it

There is no login, and a terminal is a shell on this machine. Two checks keep other websites out, so leave them on:
- `/cable` only accepts pages served by the dashboard: `allow_same_origin_as_host` is on and `allowed_request_origins` is empty. Without the empty list, Rails in development lets in every app on localhost. Never set `disable_request_forgery_protection`.
- Every POST and DELETE under `/api` needs the CSRF token. The `api()` helper in the page sends it.

Bind the server to localhost only, never to `0.0.0.0`.

### Claude usage and setup

- The usage in the header comes from `tmp/claude_usage.json`. Claude Code gives these numbers only to its status line, so `bin/save-claude-usage` has to be called from the status line script. Until then the header offers "Connect Claude usage".
- "Claude setup" (`Api::ManagerController`) reads Claude Code's files, but changes plugins and MCP servers through the `claude` command, because running sessions write to the same files. `~/.claude/skills/synced` belongs to Claude Code (skills from claude.ai) and is left alone.

### Frontend

One page: `app/views/dashboard/index.html.erb`, with all logic in one inline `<script>`. No framework: no Stimulus, no Turbo Drive, no React. Icons are in `_icons.html.erb` (`icon("name")` in ERB and in the script). It uses:
- `api()` for all requests. It throws an `Error` with a sentence that can be shown to the person
- ``html`...` `` for all markup made in the script. It escapes every value, and drops `false`, `null` and `undefined` (use `String(value)` for `aria-checked` and the like)
- `setHtml()`, which only touches the page when the content changed and keeps the focus. The cards are updated piece by piece on every poll, so never rebuild the whole grid
- `toast()`, `ask()` (instead of `confirm`) and `showOutput()` for messages and questions. No `alert`, no `window.open`
- A small ActionCable client in `TerminalTab` (not the `@rails/actioncable` lib), which reconnects by itself
- `xterm.js` from CDN (v5.5.0) with `FitAddon` and `WebLinksAddon`
- `localStorage`: `pyr_dashboard_group`, `pyr_card_order_v2`, `pyr_card_buttons`, `pyr_open_terminals`, `pyr_terminal_full`, `pyr_input_queues`, `pyr_claude_settings`

Terminals are one row of tabs, one per client and type, with the tools for the open one on the right. The × only closes the tab, and the program goes on (except for logs); "End session" ends it. Only one pane is visible at a time inside `.terminal-panes`, and xterm can only measure a visible one: show the tab first, then call `start()` or `fit()`.

The whole layout is `flex-direction: column` from `<body>` down so the terminal fills remaining viewport height under the cards. **Do not break this flex chain** when editing CSS, or the terminal will either collapse to zero height or push cards off-screen (both have happened). Below 760px width or 480px height the page scrolls as a whole instead.

Colours and sizes are variables at the top of `application.css`. A card gets its colours from `brands.yml` as `--c-bg`, `--c-fg`, `--c-accent` and `--c-on-accent`.

### Auto-login (`/api/clients/:name/dev_login`)

`Api::ClientsController#dev_login` proxies a Devise sign-in: it POSTs JSON to `http://localhost:<port>/users/sign_in` with hardcoded credentials, captures the `_pyr_session` cookie from the response, and forwards it to the browser before redirecting. The session cookie is set with `domain=localhost` so it's port-agnostic across all clients. CSRF is bypassed because Devise treats JSON content type as `verified_request?`. **Do not add `.json` to the sign-in URL** — Devise returns 406 for that path; the plain `/users/sign_in` with `Content-Type: application/json` is what works.

## Configuration

- `config/cable.yml` — `async` adapter in dev (in-process), `redis` in production
- `config/routes.rb` — mounts `/cable`, the `/api` routes for apps, Claude usage, prompt history and Claude setup, root → `dashboard#index`
- `config/extra_clients.yml` — apps that aren't in `../docker-compose.yml`
- `config/brands.yml` — name, logo and colours of each card
- `../docker-compose.yml` — authoritative source of PYR client services; `DockerService` parses it
- `../pyr_override_config.yml` — mounted into PYR containers as `/opt/.pyr/config.yml`

## Conventions specific to this repo

- **Importmap, not a JS bundler.** No `package.json`, no esbuild, no node_modules. Add JS deps via `bin/importmap pin` or pull from CDN.
- **Propshaft, not Sprockets.** CSS lives in `app/assets/stylesheets/application.css` as plain CSS (no SCSS).
- **Vanilla JS in ERB, not Stimulus.** When modifying frontend behavior, edit the inline `<script>` in `app/views/dashboard/index.html.erb`. Don't introduce Stimulus controllers unless restructuring the whole frontend.
- **Use Redis for shared data, Rails cache for repetitive data** (per global preference).
- The PYR clients run on host network mode and talk to local MySQL (3306), MongoDB (27017), Elasticsearch (9200), and Redis (6379) — assume these are running on the host when debugging client startup issues.
