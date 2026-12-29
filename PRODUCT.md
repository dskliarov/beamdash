# Product

<!-- impeccable:product-schema 1 -->

## Platform

web

## Users

BEAM developers (Erlang and Elixir) debugging a running node: locally during development, or on a remote node reached through a kubectl tunnel. The job is inspecting what a live node is doing (processes, memory, load, applications, logs, crashes, traces) to find and understand a problem.

## Product Purpose

beamdash is an Erlang and Elixir node inspection tool built with Elixir and Phoenix LiveView. It connects to a running node and shows what is happening inside it, reproducing the views of Erlang's Observer (System, Load Charts, Applications, Processes) in a browser, plus log-derived crash incidents, tracing, and profiling. Success means a developer can answer "what is this node doing right now, and why" without installing tooling on the target.

## Positioning

Observer-faithful and live in a browser. It attaches to the target as a hidden node and reads the same data Observer reads (for example `observer_backend:sys_info/0` calls), so the target needs no `runtime_tools` and no code changes. Views are labelled with Observer's own names so Observer users can map them directly.

## Operating Context

Used alongside a terminal and the developer's own code: connecting to a local dev node, or to a pod through `kubectl`. Used in two moments: exploratory inspection during development, and bug hunts or incident follow-up against a live node. The Usage guide (docs/usage.md) and the demo script (docs/demo.exs) are how people learn the workflows.

## Capabilities and Constraints

- Tabs grouped as the node (System, Load, Apps, Memory, Nodes, Logs), its processes (Processes, GC, Crashes) and tracing (Trace, Seq, Profile); Settings at the end.
- Keyboard-first: `g` then a key opens a tab; `?` lists shortcuts; shortcuts are off while typing in a field.
- Live refresh cadences from 1 s to 10 s per view, and an automatic reconnect policy.
- Connects to nodes directly or through kubectl tunnels; direct connections only (a pod's peers are not reachable through its tunnel).
- Target needs no `runtime_tools`; the tool does not change the target beyond the documented sampler and tracing switches the user turns on.
- Terminology follows Observer and OTP (gen_server, gen_statem, supervisor, reductions, scheduler wall time).

## Brand Commitments

None established. No name, voice, or identity constraints have been confirmed beyond the project name, beamdash.

## Evidence on Hand

- Usage guide with screenshots: docs/usage.md and docs/screenshots/
- Local demo to try the workflows: docs/demo.exs
- MCP notes: docs/mcp.md

No testimonials, case studies, benchmarks, or pricing exist; none should be invented.

## Product Principles

- Match Observer's semantics and names, so existing Observer knowledge transfers.
- Stay read-mostly and non-invasive on the target: sample on demand, switch off what was switched on when the user leaves a view or disconnects.
- Keep the whole workflow keyboard-reachable and dense enough for long debugging sessions.
- Explain, do not guess: surface supervision chains and error sources as observed, not inferred.

## Accessibility & Inclusion

Not yet established. Keyboard operation is already a core workflow (see Capabilities); no formal accessibility standard has been confirmed.
