# neo-marimo

Orientation for AI assistants working in this repo. Keep it brief; the real
detail lives in the docs linked below.

## What this is

A Neovim plugin (Lua, ~9,700 lines across `lua/neo-marimo/`) that renders and
**live-syncs marimo reactive notebooks** through a Python bridge + WebSocket.
Requires nvim 0.11+ and `curl` on PATH. Single-developer, pre-release.

## Layout

- `lua/neo-marimo/` — the plugin. Key modules: `init.lua` (attach lifecycle),
  `server.lua` (process + HTTP + WS, ~1000 lines), `sync.lua`, `parser.lua`,
  `output.lua`, `widgets.lua`, `dataframe.lua`, `config.lua` (defaults),
  `health.lua` (`:checkhealth`).
- `python/` — `bridge.py` (parse/generate, spawned per-parse), `ws_client.py`.
- `tests/spec/*.lua` — the spec suite. `tests/fixtures/<series>/` — golden
  `_repr_html_()` captures for marimo 0.19 and 0.23.
- `docs/architecture.md` — the module map (grouped into entry/lifecycle,
  notebook model, kernel connection, output rendering, LSP, and support)
  and the **four extension registries** (`register_output_renderer`,
  `register_widget_renderer`, `register_ws_handler`,
  `register_cell_detector`) — the main contribution surface.
- `docs/plan-release.md` — the current plan (phases **R0–R7**). Pre-release rule:
  **no new features** — correctness, packaging, and contributor on-ramps only.
- `TOCHANGE.md` — the maintainer's backlog. Follow the workflow in its header:
  triage Inbox items into Open, and **delete** items once they ship (the record
  lives in git history / plan docs, never in that file).
- `notes/` — project vault — [home](notes/HOME.md).

## Dev loop

- nvim loads the plugin straight from this dev repo (`make dev-link` /
  rtp `:prepend`). Edits go live on **nvim restart — no commit or push needed**.
- Tests: `make test` (all specs) · `make test FILTER=html` or
  `nvim -l tests/run.lua html` (filter). Marimo-gated specs (bridge round-trips)
  **self-skip** when the interpreter lacks marimo, so the rest run anywhere.
- `scripts/check.sh` wraps `make test` (~25s) as the done-gate: Claude Code's
  Stop hook runs it after any turn that edited this repo and sends failures back.
- Re-capture fixtures: `make fixtures` (needs a marimo-equipped python).
- `make demo [SCENARIO=widgets]` drops you into a real, attached, kernel-running
  nvim session for manual checks — see `docs/testing.md` for the full test story.
- Style gates (`stylua`, `luacheck`) land in plan phase R2; run them once present.

## Gotchas / rules of the codebase

- **Never strip "why" comments** — they encode hard-won bugs (the 1009
  MESSAGE_TOO_BIG fix in `ws_client.py`, chunked-stdout reassembly and the
  port-conflict identity check in `server.lua`). Add rationale for non-obvious
  fixes.
- The plugin is **intentionally single-instance**: module-level state
  (`server._servers`, `init._attached`, `output._render_ctx`) is by design, not
  a reentrancy bug to "fix."
- Match surrounding style (2-space indent, existing naming). Keep changes scoped;
  add a regression test for bug fixes (`editing_spec.lua` for cell-tracking,
  the matching `*_spec.lua` otherwise).

## Pull requests

Work lands on `master` through PRs: one branch per plan batch, named
`<type>/<slug>` (e.g. `feat/r2-style-gates`). The phase-complete report's
**PR:** line says what to do next; these are the facts it uses.

- Default branch `master`. CI (`.github/workflows/test.yml`) runs on every PR:
  the fast job is **`unit + replay (nvim stable)`** (the one to require in a
  ruleset), plus the `marimo …` matrix. Checks step: `gh pr checks --watch`.
  Run `scripts/check.sh` locally first, because CI runs the same suite.
- nvim loads the plugin from this checkout, so **the checked-out branch is the
  plugin you're running** after an nvim restart. That's handy for trying a PR
  live, but rule it out before calling something a regression on `master`.

## AI agent workflow (maintainer's local setup)

Heavy lifting is delegated to **Sonnet subagents** defined in `.claude/agents/`
(local, gitignored):

- `implementer` — one scoped Lua/Python change → runs `make test` → reports.
- `lua-reviewer` — read-only diff review (correctness + the rules above).
- `docs-writer` — CONTRIBUTING / ROADMAP / CHANGELOG / templates.

Delegate token-heavy or context-polluting work (test runs, diff review, prose)
to a subagent; **do trivial one-liners inline**. For codebase search use the
built-in **Explore** agent; for planning a phase use the **Plan** agent — don't
rebuild those. The `understand-anything` plugin is enabled for this repo
(`.claude/settings.json`).

## Learning mode: OFF

<!-- ON | OFF. When ON, the agent applies the learning ladder automatically:
after each phase, on questions, and when pushing back. See /learn. -->
