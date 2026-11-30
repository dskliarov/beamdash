---
name: elixir-liveview
description: Conventions for beamdash's Phoenix LiveView code (on_mount hooks, background work, stream and assign patterns, tests). Use when adding or changing a LiveView, a hook, or a context module.
---

# elixir-liveview

## Repo facts

- No Ecto and no Postgres. Persistence is `Beamdash.Store` (SQLite through `exqlite`), plus `Beamdash.Settings` and `Beamdash.LastConnection` for saved configuration. Do not add Ecto without asking.
- Pages are `BeamdashWeb.*Live` modules in `lib/beamdash_web/live/`, routed in `lib/beamdash_web/router.ex`. All share the `live_session :default` on_mount chain: `Syntax`, `Connection`, `Ask`.
- `BeamdashWeb.Connection` attaches `handle_event` and `handle_info` hooks to every page. New cross-page events go there, not into each page.
- Background work runs in a `Task`, which sends its result back to the LiveView pid. `connect_saved_many` is the pattern to follow: busy flag in `connecting`, result message handled in `handle_info`.
- Multi-node logic lives in `Beamdash.Connections`, one `Beamdash.Target` per connection. Read `connections.ex` before touching connect or disconnect flows.

## Rules

1. **Validate every `handle_event` param** against server state. An id from the client must match an entry the server knows, as `connect_saved_many` filters `conn.saved` by `ids`.
2. **Long lists that can grow large use `stream/3`.** Few pages do this today (`sys_panel.ex` does), so check the nearby pages and keep the same pattern as that page rather than inventing one.
3. **Keep `mount/3` cheap.** Load data after the socket connects (`connected?(socket)`) or in `handle_params`.
4. **Share one source of truth.** If two pages show the same state, read it from `Beamdash.Connections` or the hook assign, do not copy it.
5. **Tests**: `Phoenix.LiveViewTest` with `Beamdash.Test.Fixture`. Cover the happy path, the refused path (for example, a different application in a batch), and the busy state.

## Before finishing

- `scripts/harness/verify.sh` passes with no warnings.
- Run `graphify update .` after code changes, so the knowledge graph stays current.
