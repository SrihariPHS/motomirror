# cu-core: reverse-engineering notes

Source reviewed: `cu-core/main.swift` (407 lines), `cu-core/client.c` (62),
`cu-core/client.swift` (71), `bench-loop.sh`. cu-core is a persistent macOS
computer-use daemon. This note records how it is built, what it measures, and
which of its ideas MotoMirror's phone stack can use.

## Shape

```text
agent ── cu-cli (C, ~1 ms) ──▶ ~/.cu/core.sock ──▶ cu-core (Swift daemon)
                                                    ├─ AppleScript lane (main thread)
                                                    ├─ AX lane (concurrent queue)
                                                    └─ screen.shot (screencapture)
```

- The daemon owns `~/.cu/core.sock` (AF_UNIX, SOCK_STREAM, backlog 16) and
  answers one request at a time per client connection.
- The client is deliberately tiny and written in C, linking only libSystem:
  its comment claims ~1 ms startup versus ~8 ms for the Swift runtime. It
  auto-starts the daemon when `connect` fails (fork/exec, 150 ms, retry).
- `client.swift` and a `cu` wrapper exist for the JSON path and for reading
  replies, but the hot path is the C client.

## Protocol

Two encodings on the same socket, both newline-framed:

- **Text fast path** from the C client: one tab-separated line,
  `op\targ\targ...`. Example: `ax.click\te12`.
- **JSON path**: `{"id":1,"op":"safari.js","args":{"code":"1+1"}}` and a reply
  `{"id":1,"ok":true,"result":"2"}`.

The daemon answers text clients with the raw result text (or `ERROR: ...`) and
JSON clients with the envelope. That keeps the fast client's parse cost at
zero while rich clients still get structure.

Operations: `ping`, `safari.js|open|goto|batch|title|tabs`, `ax.apps|state|click|type|key`,
`window.bounds|set`, `screen.shot`.

## The two lanes

`perform(op:args:)` chooses a lane, dispatches, and waits on a semaphore box:

- **AppleScript lane = main queue.** `NSAppleScript` is not thread-safe and
  deadlocks when a cached compiled script is executed on another thread, so
  every Safari/AppleScript op runs where the run loop lives.
- **AX lane = concurrent queue.** Accessibility calls are thread-safe and must
  not wait behind a slow AppleScript.

Lane isolation is the core idea: a hung Safari script cannot block AX clicks.

## Timeouts

Each request gets a deadline (`ax.*` 6 s, everything else 12 s). On timeout the
daemon answers `ERROR: timed out (native call still running)` and the lane
thread keeps going - the client is told the truth instead of being blocked
forever. `AXUIElementSetMessagingTimeout(app, 2.0)` caps each AX IPC, and the
snapshot walk has a 3 s wall-clock deadline plus depth/node/visited caps.

## Snapshots and ids

- One global monotonically increasing id (`e12`), stored in
  `Snapshot.byId[id] = (pid, AXUIElement)`; the latest snapshot per pid is also
  kept. Ids are never reused.
- The walk batches attributes with
  `AXUIElementCopyMultipleAttributeValues` for role, title, description, value,
  placeholder and children: **one IPC instead of four or five per node**.
- Bounds: depth 18, 700 interactive nodes, 4000 visited, 120 children per node,
  120-character labels. A WebArea is noted and skipped (`use safari.js`).

## Safari

`NSAppleScript("tell application \"Safari\" to do JavaScript ... in current tab of front window")`,
with a compiled-script cache keyed by source (capped at 200). `safari.batch`
wraps each snippet in try/catch and returns one JSON array.

## Screenshots

`screen.shot` shells out to `/usr/sbin/screencapture -x path`. That process
spawn is why the measured screenshot latency is the largest number in the set.

## Measured latencies (owner's numbers)

| Op | Latency |
| --- | --- |
| ping | 5 ms |
| AX click | 6 ms |
| Safari JS | 15 ms |
| screenshot | 202 ms |

These match the design: a socket round trip plus one batched AX IPC is cheap;
AppleScript compilation is cached; the screenshot pays a process spawn.

## What transfers to the phone stack

Applied in MotoMirror:

- **Deadlines**: the companion now runs each command on a worker with a
  timeout and answers `timed out (native call still running)` instead of
  hanging the relay.
- **Keep the connection warm**: the relay is a launchd daemon and the phone
  dials out; commands cost a socket round trip (measured 17-29 ms ping on a
  Moto G85).
- **Batch and bound reads**: the accessibility walk is capped and only reads
  what it needs; labels use text/description before ids, like `axBatch`.

Worth considering next:

- **A fast text protocol** for the relay (tab-separated `tap\t540\t1200`)
  alongside JSON, to cut parse/serialize cost.
- **A dedicated lane for cheap ops** so a 200-700 ms screenshot does not delay
  pings or global actions.
- **A compiled matcher cache** for repeated selector lookups, the analogue of
  cu-core's compiled AppleScript cache.
- **A tiny native client** if CLI process startup ever dominates; today the
  Swift CLI's start is a few milliseconds against a 17 ms round trip.
