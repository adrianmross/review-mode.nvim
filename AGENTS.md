# Agent instructions

## Layout

- `lua/review_mode/` — the plugin. `init.lua` is the session lifecycle
  (`M.start`/`teardown`), `state.lua` the shared mutable session state (it may
  not require other plugin modules — the requires cycle), `providers/` the
  forge layer (`github`, `gitlab`, `local`, external SCM via `scm.lua`).
- `plugin/review_mode.lua` — the entry point.
- `scripts/` — `validate.sh` (static checks + the fixture suite), mocks in
  `scripts/mock/` (fake `gh`/`glab`), the harness in `scripts/lib/prelude.lua`.
- `doc/review-mode.txt` — vimdoc. `check-docs.lua` fails a command or event the
  vimdoc does not name, so docs ship in the same change as the command.

## Verify

- `devenv shell -- bash scripts/validate.sh` — the full gate: helptags,
  check-docs, the API-boundary check, stylua, whitespace, release-check, then
  every fixture. `stylua` exists only inside the devenv shell. Name fixtures to
  run a subset (`bash scripts/validate.sh remotes`, globs ok);
  `REVIEW_MODE_VERBOSE=1` shows every run's output.
- The fixture grammar and isolation model are documented at the top of
  `scripts/validate.sh`; read it before writing one. In short: each
  `scripts/*_fixture.lua` runs once per `-- fixture:` header line, `gh` puts
  the mocks on PATH, `pr` seeds `GH_REVIEW_*` env vars, `NAME=value` exports
  (`{tmp}` is the run's scratch dir).
- Mock call logs for assertions: `GLAB_LOG`, `REVIEW_MODE_GH_LOG`, and opt-in
  `REVIEW_MODE_GH_ENV_LOG` (spawn env). A fixture must end in `harness.done()`
  or it is failed regardless of exit code.
- Each fixture starts in a copy of a template repo whose `origin` is a *path*
  remote (`.`) with no host — add real-URL remotes inside the fixture when the
  behavior under test is remote routing.
- The bundled UI (`panel`, `picker`, `integrations`, `diagnostics`, the
  buffers, `inbox`) consumes `review_mode.api` only; validate.sh greps for
  internal requires. If a UI needs something the API lacks, extend the API.

## Conventions

- Conventional-commit subjects (`feat:`, `fix:`, `chore(main): …`); PRs are
  squash-merged, so one commit per PR is the norm.
- The root checkout stays on `main` — machine hooks can revert it mid-command.
  Do work in a worktree: `wt switch --create <branch>` inside the repo.
- No AI attribution in commits or PR descriptions.
- Comments in `scripts/validate.sh` and the fixture files are load-bearing
  documentation — they are the spec for the harness, not decoration.
