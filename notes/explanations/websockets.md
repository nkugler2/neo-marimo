---
up: "[Explanations](MOC.md)"
type: explanation
tags: [explanation]
---

# WebSockets — in general, and in neo-marimo

_Explained 2026-08-29 · `/learn` · covers `python/ws_client.py`,
`lua/neo-marimo/server.lua`, `lua/neo-marimo/ws_handlers.lua`,
`lua/neo-marimo/init.lua`, `lua/neo-marimo/output.lua`_

---

## 1. What it does (plain)

Press `<leader>mr` on a cell. Nothing about that keypress travels over a
WebSocket — nvim makes an ordinary HTTP request ("run cell `Hbol`") and gets a
two-line reply that means "ok, queued." Then nvim goes quiet and *waits*.

A second later the answer starts arriving, and it arrives on a completely
different wire: a connection that was already open before you pressed anything,
that nobody had to ask for, and that the marimo server pushes down whenever it
feels like it. First a message saying that cell is `queued`. Then `running`.
Then the actual output — text, a DataFrame, a 4 MB matplotlib PNG. Then a
message saying every *other* cell that depends on the variable you just changed
is now queued too, and their outputs, one at a time.

That open connection is the WebSocket. HTTP is how nvim asks; the WebSocket is
how marimo answers — and, crucially, how it tells you about things you never
asked about at all: someone edited a cell in the browser, the file changed on
disk, the kernel restarted, a slider moved in another tab.

There's one twist that shapes everything downstream. Neovim can't speak the
WebSocket protocol — it has no client built in. So the plugin spawns a small
Python process (`python/ws_client.py`) whose entire job is: hold the WebSocket
open, and re-print every message it receives as one line of JSON on its stdout.
Neovim already knows how to read a process's stdout. That's the whole trick —
the WebSocket is translated into a pipe of newline-delimited JSON, and nvim
reads the pipe.

> [!note] The shape to hold onto
> **Out over HTTP, in over the WebSocket.** Every command the plugin issues
> (run, instantiate, interrupt, move a slider, save) is an HTTP POST from
> `server.lua`. Every *result* comes back over the WS. They are joined by a
> session id that both wires carry.

---

## 2. Terms you need first

**HTTP request/response.** Client asks, server answers, connection done. The
server cannot start a conversation. If you want to know whether something
changed, you have to ask again — polling. Fine for "run this cell," useless for
"tell me when the output is ready."

**WebSocket.** A connection that *starts* as an HTTP request carrying
`Upgrade: websocket`, and after the server agrees, stops being HTTP entirely.
The same TCP socket stays open and both sides can send whenever they want, in
either direction, until someone closes it. That's the one thing HTTP can't do:
the server speaking first.

**Frame.** The unit a WebSocket sends. Not a "packet" and not a stream — one
`send()` on one side surfaces as exactly one complete message on the other,
with its length known up front. Frames can be text (UTF-8) or binary. Marimo
sends text frames containing JSON.

**Close codes.** When a WebSocket ends it carries a numeric reason. `1000`/
`1001` are normal ("going away"). The ones that matter here: **`1009`
MESSAGE_TOO_BIG** (a frame exceeded the receiver's configured limit — the
receiver kills the connection rather than truncate) and abnormal closure when
the peer vanishes.

**Ping/pong.** Built-in keepalive frames. The client sends a ping every N
seconds; if no pong comes back within the timeout, the connection is declared
dead. This is how you notice a peer that died without closing properly.

**marimo's session.** The marimo server keeps a kernel per open notebook,
identified by a `session_id` the client invents. `EDIT` mode allows exactly
**one main consumer** per file — but unlimited **kiosk** (observer) consumers.
That single-slot rule is why the browser and nvim have to negotiate.

**Neovim job / channel.** `vim.fn.jobstart` runs a child process and gives you
callbacks for its stdout/stderr. This is nvim's only route to a WebSocket here,
since it has no WS client of its own.

**Reactive notebook.** In marimo, cells form a dependency graph. Running one
cell reruns everything downstream automatically — which is why *one* HTTP POST
produces *many* unsolicited messages coming back. The asymmetry is the entire
reason a WebSocket is needed rather than a request/response API.

---

## 3. How it works (technical, simple)

Three processes, two wires:

```mermaid
flowchart LR
    subgraph nvim["Neovim process"]
        SRV["server.lua<br/>HTTP + job control"]
        WSH["ws_handlers.lua<br/>dispatch table"]
        OUT["output.lua<br/>render"]
    end
    WSC["ws_client.py<br/>(child process)"]
    MAR["marimo edit server<br/>+ kernel"]

    SRV -- "HTTP POST /api/kernel/run<br/>Marimo-Session-Id header" --> MAR
    SRV -- "jobstart, args: port session file" --> WSC
    WSC <-- "WebSocket ws://127.0.0.1:PORT/ws?session_id=…" --> MAR
    WSC -- "stdout: one JSON per line" --> SRV
    SRV -- "on_message(msg)" --> WSH
    WSH --> OUT
```

**Startup.** `server.start` spawns `marimo edit --headless --no-token`, polls
`/health` until it answers, scrapes a skew-protection token out of the served
HTML, then calls `connect_ws`. `connect_ws` `jobstart`s `ws_client.py` with the
port, a freshly minted session UUID, and the notebook path. Python opens
`ws://127.0.0.1:<port>/ws?session_id=…&file=…`, and the *first thing it prints*
is a synthetic message the marimo server never sent —
`{"op": "neo_marimo_connected"}` — which is how the Lua side learns the
handshake succeeded. Only then may the browser be opened, or the notebook
instantiated.

**Inbound.** Every frame marimo sends is JSON. `ws_client.py` decodes it and
re-prints it, one message per line, on stdout. `server.lua` receives that
stdout in **chunks that do not respect line boundaries**, stitches them back
into whole lines, decodes each, and hands the message to `nb._on_ws_message`
(built in `init.lua` at attach time). That closure unwraps marimo's
`{op, data}` envelope and calls `ws_handlers.dispatch(op, payload, ctx)`, which
looks the op up in a table of registered handlers and runs it inside `pcall`.

**Outbound.** Two different paths, and it's worth being precise about which:

| What nvim wants | Wire | Where |
| --- | --- | --- |
| Run cells | HTTP POST `/api/kernel/run` | `server.lua:796` |
| Start the kernel | HTTP POST `/api/kernel/instantiate` | `server.lua:754` |
| Interrupt | HTTP POST `/api/kernel/interrupt` | `server.lua:776` |
| Move a slider / set a widget | HTTP POST `/api/kernel/set_ui_element_value` | `widgets.lua:610` |
| Anything at all over the WS | (nothing, in practice) | `server.lua:640` |

> [!important] The WS is effectively one-directional here
> marimo's `/ws` endpoint is server→client; its receive loop only uses incoming
> frames to detect disconnect. `send_ws` and `_pump_stdin_to_ws` exist and
> work, but nothing in normal operation uses them — they're there for future
> protocol growth (RTC) and for `:MarimoWsPing`, which verifies the pipe is
> alive. Documented at `python/ws_client.py:17-21` and `server.lua:636-639`.

**Three failure modes the code is shaped around**, each of which cost a real
debugging session and each of which has a "why" comment guarding it:

1. **Oversized frames.** The `websockets` library defaults to a 1 MiB frame
   cap. A matplotlib PNG or a big DataFrame blows past it, and the library
   responds by *closing the connection* with 1009. Result: the oversized
   cell-op vanished, every message after it was lost, and the now-detached
   session made subsequent HTTP runs 500 with "Invalid session id." Fix:
   `max_size=None` (`ws_client.py:133`).
2. **Chunked stdout.** Neovim delivers a job's stdout as a list of strings
   split on `\n`, where the first element continues the previous chunk and the
   last is incomplete until the next. Decoding each element directly meant
   every fragment of a large output failed to parse and was dropped — small
   outputs rendered, images never did. Fix: `_reassemble_stdout`
   (`server.lua:54`).
3. **Silent death.** An abnormal close raised on an asyncio task that nobody
   inspected, so the exception was discarded and the process exited **0** —
   indistinguishable from clean shutdown, leaving the run stuck at "queued."
   Fix: the explicit `task.exception()` sweep (`ws_client.py:157-161`).

**Cell ids are the thing that keeps desyncing.** The Python bridge mints local
ids at parse time; marimo replaces them on connect and after every reload. Most
of `ws_handlers.lua` exists to re-key nvim's cell table to the server's
authoritative ids — by code when codes are available, positionally when counts
match, by reloading from disk otherwise. If that fails, a later `cell-op`
arrives under an id nvim doesn't know, and `output.lua` **self-heals by
reconnecting the WebSocket**, because a fresh connection makes marimo replay
`kernel-ready` (which carries the codes needed to re-key) and re-emit the
outputs.

---

## 4. The granular terms

### Python side — `python/ws_client.py`

| Symbol | Where | What it is |
| --- | --- | --- |
| `emit(msg)` | `ws_client.py:29` | `print(json.dumps(msg), flush=True)` — the *only* way anything reaches nvim. |
| `main(port, session_id, filepath, access_token, kiosk)` | `ws_client.py:97` | Builds the URL, opens the connection, runs both pumps. |
| `websockets.connect(...)` | `ws_client.py:117` | `ping_interval=20`, `ping_timeout=10`, `open_timeout=10`, `max_size=None`. |
| `max_size=None` | `ws_client.py:133` | No frame cap. The 1009 fix. |
| `_pump_ws_to_stdout(ws)` | `ws_client.py:63` | `async for raw in ws` → decode → `emit`. Deliberately lets `ConnectionClosedError` escape. |
| `_pump_stdin_to_ws(ws)` | `ws_client.py:34` | stdin lines → `ws.send`. Validates JSON first so a bad line can't kill the socket. |
| `asyncio.wait(..., FIRST_COMPLETED)` | `ws_client.py:142` | Either pump ending winds the whole connection down. |
| `task.exception()` sweep | `ws_client.py:157` | Turns a silently-dropped task exception into `neo_marimo_error` + `sys.exit(1)`. |
| `--kiosk` | `ws_client.py:180` | Connect as observer, not main consumer. |
| `neo_marimo_connected` / `neo_marimo_error` | `ws_client.py:135`, `:160` | Synthetic ops — invented by this file, not by marimo. |

### Lua side — transport (`lua/neo-marimo/server.lua`)

| Symbol | Where | What it is |
| --- | --- | --- |
| `M.connect_ws(filepath, on_message, opts)` | `server.lua:525` | Spawns `ws_client.py`; `opts.kiosk` picks the consumer role. |
| `dispatch_line(line)` | `server.lua:549` | Decode one line, flip `ws_connected` on the sentinel, `vim.schedule` the handler. |
| `stdout_buf` | `server.lua:583` | Closure upvalue holding the partial line between chunks. Fresh per connect. |
| `M._reassemble_stdout(buf, data, emit)` | `server.lua:54` | Stitches nvim's chunked stdout back into whole lines. |
| `M._decode_ws_line(line)` | `server.lua:501` | JSON-decode + log-and-swallow. Logs *length*, never the line (can be megabytes). |
| `M.send_ws(filepath, msg)` | `server.lua:640` | `chansend` into ws_client's stdin. |
| `M.release_ws(filepath)` | `server.lua:656` | Give up the main slot for the browser; sets `browser_active`. |
| `M.resync_ws(filepath)` | `server.lua:674` | Kill + reconnect (forced kiosk if the browser holds main). The self-heal. |
| `M.reclaim_ws(filepath, opts)` | `server.lua:709` | Take the connection back; `as_main` for nvim-only mode. |
| `srv.ws_job_id` / `ws_connected` / `ws_kiosk` / `browser_active` | `server.lua:33-38`, `:625-626` | Per-notebook connection state. |
| `new_session_id()` | `server.lua:269` | UUID-v4-ish; the same value goes in the WS query *and* the `Marimo-Session-Id` header (`server.lua:163`). |
| `fetch_server_token(port, filepath, cb)` | `server.lua:254` | Scrapes `<marimo-server-token data-token="…">` out of the HTML. |
| `poll_until(pred, timeout, interval, cb)` | `server.lua:89` | Non-blocking wait — used to wait on `ws_connected` before opening the browser. |

### Lua side — dispatch (`lua/neo-marimo/ws_handlers.lua`)

| Symbol | Where | What it is |
| --- | --- | --- |
| `handlers` | `ws_handlers.lua:28` | Module-local op → function table. Not public; `M.register` is the write path. |
| `M.register(op, fn)` | `ws_handlers.lua:37` | Register, or deregister with `nil`. One of the four extension registries. |
| `M.dispatch(op, payload, ctx)` | `ws_handlers.lua:54` | `pcall`s the handler; warns once per op then stays silent. |
| `M._handler_errors` | `ws_handlers.lua:43` | Per-op failure counts, so a suppressed error is still diagnosable. |
| `rekey_cells_from_server(nb, cell_ids, codes)` | `ws_handlers.lua:167` | The re-key ladder: by code → positional → reload-from-disk → give up. |
| `rekey_by_code` / `rekey_by_position` | `ws_handlers.lua:124`, `:104` | The two matching strategies. |
| `migrate_registries(nb, moves)` | `ws_handlers.lua:96` | Moves image/widget state to new ids — skipping it strands an orphan image that keeps repainting. |
| `nb._last_cell_ids_at` | `ws_handlers.lua:244`, `:359` | "ids are safe to run against" stamp; `actions.flush_pending_edits` blocks on it. |

### The ops themselves

| Op | Handler | Meaning |
| --- | --- | --- |
| `cell-op` | `ws_handlers.lua:73` | The workhorse: status transitions + output for one cell. |
| `kernel-ready` | `ws_handlers.lua:213` | Session established; carries authoritative `cell_ids` **and** `codes`. |
| `update-cell-ids` | `ws_handlers.lua:232` | ≤0.19 — ids only, after a reload. |
| `update-cell-codes` | `ws_handlers.lua:311` | ≤0.19 — another client edited; patch the buffer. |
| `reload` | `ws_handlers.lua:357` | 0.23+ replacement for both of the above. Payload-less; re-read from disk. |
| `variables` | `ws_handlers.lua:406` | Dependency graph — which cell declares which name. |
| `variable-values` | `ws_handlers.lua:421` | New runtime values; how a slider moved elsewhere reaches nvim's glyph. |
| `remove-ui-elements` | `ws_handlers.lua:263` | Documented no-op (render already clears before drawing). |
| `datasets` | `ws_handlers.lua:273` | Documented no-op (browser-only Data Sources panel). |
| `reconnected` | `ws_handlers.lua:287` | Documented no-op (session survived; nothing to re-key). |
| `completed-run` | `ws_handlers.lua:370` | Batch finished. Currently unused. |
| `neo_marimo_connected` / `neo_marimo_error` | `ws_handlers.lua:289`, `:293` | Ours, not marimo's. |

> [!tip] Why the no-ops are explicit
> `dispatch` returning `false` means "marimo sent an op we silently drop." The
> T2 replay coverage guard treats that as a gap. Registering an empty function
> is how the code says *we looked at this one and it needs nothing* — as
> opposed to *nobody has ever looked at this*.

---

## 5. The walkthrough (fully technical, cited)

### A. Connecting

1. `server.start` (`server.lua:335`) spawns `marimo edit --headless --no-token`
   and builds the per-notebook state table, minting `session_id` via
   `new_session_id()` (`server.lua:269`) and setting `instantiated = false`
   (`server.lua:387`), `ws_job_id = nil` (`server.lua:382`).
2. `wait_for_server` (`server.lua:225`) polls `/health` every 200 ms until the
   body contains `healthy`. It re-reads `srv.port` each tick, because marimo
   may report a different port on stdout than the one we asked for.
3. `fetch_server_token` (`server.lua:254`) GETs the notebook HTML and regex-
   matches `data-token="…"` out of the `<marimo-server-token>` element. This is
   marimo's skew-protection token; from here on it rides on every POST as the
   `Marimo-Server-Token` header (`server.lua:167`).
4. `start_and_open` (`server.lua:967`) sets `srv.ws_connected = false`
   (`server.lua:871`) and calls `M.connect_ws(filepath, on_message)`
   (`server.lua:872`).
5. `connect_ws` (`server.lua:525`) assembles the argv —
   `{python, ws_client.py, port, session_id, filepath, ""}` (`server.lua:540`),
   appending `--kiosk` when `opts.kiosk` (`server.lua:544`). The empty string is
   the access_token slot, intentionally blank because `--no-token` is set.
6. `vim.fn.jobstart(ws_args, {...})` (`server.lua:584`) with `on_stdout`,
   `on_stderr`, `on_exit`. On success the job id is stored as `srv.ws_job_id`
   (`server.lua:625`) and the role as `srv.ws_kiosk` (`server.lua:626`).

### B. Python opens the socket

7. `__main__` (`ws_client.py:174`) pops `--kiosk` out of argv so positional
   indexing stays simple (`ws_client.py:180-182`), then
   `asyncio.run(main(...))` (`ws_client.py:196`).
8. `main` (`ws_client.py:97`) builds the query — `session_id`, plus `file`,
   `access_token`, `kiosk=true` when present (`ws_client.py:106-113`) — and the
   URL `ws://127.0.0.1:<port>/ws?<query>` (`ws_client.py:114`).
9. `websockets.connect(...)` (`ws_client.py:117`) performs the HTTP Upgrade
   handshake. `ping_interval=20`/`ping_timeout=10` install keepalive;
   `open_timeout=10` bounds the handshake; **`max_size=None`**
   (`ws_client.py:133`) removes the 1 MiB frame cap — the 1009 fix.
10. On success, `emit({"op": "neo_marimo_connected", ...})`
    (`ws_client.py:135`) prints the sentinel. Nothing from marimo has arrived
    yet; this line is manufactured locally.
11. Two tasks start: `_pump_ws_to_stdout` (`ws_client.py:140`) and
    `_pump_stdin_to_ws` (`ws_client.py:141`), joined by
    `asyncio.wait(..., FIRST_COMPLETED)` (`ws_client.py:142`). Whichever
    finishes first, the other is cancelled (`ws_client.py:146-147`).

### C. The sentinel reaches Lua

12. nvim's `on_stdout` (`server.lua:585`) fires with a chunk list and calls
    `M._reassemble_stdout(stdout_buf, data, dispatch_line)` (`server.lua:586`).
13. `_reassemble_stdout` (`server.lua:54`) appends `data[1]` to the carried
    buffer, then for each subsequent element emits the completed line and
    restarts the buffer from that element — returning the still-incomplete
    tail (`server.lua:55-60`).
14. `dispatch_line` (`server.lua:549`) calls `M._decode_ws_line`
    (`server.lua:551`); an undecodable line is logged as `ws:drop-undecodable`
    with its *length only* (`server.lua:513`) and dropped.
15. Seeing `msg.op == "neo_marimo_connected"` (`server.lua:558`), it sets
    `current_srv.ws_connected = true` (`server.lua:560`) and logs the
    `established` phase (`server.lua:561`).
16. Meanwhile `poll_until(function() return srv.ws_connected == true end, 5000,
    50, ...)` (`server.lua:879`) has been waiting. **This gate is load-bearing**:
    open the browser before it flips and the browser's own WS wins marimo's
    single EDIT-mode slot, our session never gets created, and every subsequent
    POST 500s with "Invalid session id" (`server.lua:874-878`).
17. Once connected, `M.instantiate` (`server.lua:754`) POSTs
    `/api/kernel/instantiate` and the kernel starts executing.

### D. Every message after that

18. `dispatch_line` wraps the handler call in `vim.schedule`
    (`server.lua:563`) — job callbacks run in a fast-event context where most
    of the API is forbidden — and invokes `current_srv.on_message(msg)`
    (`server.lua:566`). Note it re-reads `M._servers[filepath]` rather than
    closing over `srv`, so a reconnect can't route messages to a dead table.
19. `on_message` is `nb._on_ws_message`, built during attach
    (`init.lua:149`). It extracts `op = msg.op or msg.name`
    (`init.lua:150`) and unwraps the envelope:
    `payload = (type(msg.data) == "table" and msg.data) or msg`
    (`init.lua:153`) — marimo wraps everything as `{op, data}`, our own
    `neo_marimo_*` messages are flat.
20. If `_G.neo_marimo_ws_log` is set (`:MarimoWsDebug`), the op and payload are
    appended to a file (`init.lua:157-162`).
21. `ws_handlers.dispatch(op, payload, {nb = nb, bufnr = nb_bufnr_ref, raw =
    msg})` (`init.lua:165`). `nb_bufnr_ref` is an upvalue filled in *after*
    buffer creation (`init.lua:174`) — the closure is built first so keymaps
    can hand it to `start_and_open` later without rebuilding it.
22. `M.dispatch` (`ws_handlers.lua:54`) looks up `handlers[op]`, returns
    `false` if there is none, and otherwise `pcall`s it (`ws_handlers.lua:57`).
    On error it bumps `M._handler_errors[op]` and warns only on the first
    (`ws_handlers.lua:59-65`) — marimo streams dozens of messages per run, so
    an unguarded error would repeat per message and make the session unusable.

### E. `kernel-ready` — the re-key

23. Handler at `ws_handlers.lua:213`. Bails unless `payload.cell_ids`
    (`:218`), then calls `rekey_cells_from_server(ctx.nb, payload.cell_ids,
    payload.codes)` (`:221`). `kernel-ready` is the good case: it carries codes.
24. `rekey_cells_from_server` (`ws_handlers.lua:167`) logs `rekey:in` when
    debug logging is on (`:170-176`), then tries in order:
    - **By code** — `rekey_by_code` (`:124`) pairs each server `(id, code)`
      with the first unconsumed nvim cell whose `code` matches exactly
      (`:129-134`). `used[j]` ensures two identical cells still map 1:1.
      Returns `false` if any server id finds no match (`:135`).
    - **Positionally** — when `#cell_ids == #nb.cells` (`:187`),
      `rekey_by_position` (`:104`) assigns the i-th server id to the i-th cell.
    - **Reload from disk** — `sync.reload_from_file(nb)` (`sync.lua:249`, called
      at `:200`), re-parsing the same file marimo just parsed so order and count
      align by construction, then positional. Skipped entirely if
      `sync.is_writing(nb)` (`sync.lua:72`, checked at `:196`) — don't clobber
      unsaved edits mid-write.
25. Both re-key paths build a `moves` map of **old → new** *before* mutating
    any `cell.id` (`:108-111`, `:139-142`), then call `migrate_registries`
    (`:96`) → `image.migrate_keys` (`:98`) and `widgets.migrate_keys` (`:99`).
    Skipping this strands the old image placement (unreachable, so never
    closed) while the new id finds nothing to clear — the next render paints a
    *second* image on top, and the orphan keeps painting until session end.
26. `rebuild_index(nb)` (`:83`) re-keys `nb.cell_by_id` from scratch in one
    pass — assigning ids cell-by-cell while mutating the index can null an
    entry you just set, when one cell's new id equals another's old id.
27. On success, `nb._unknown_cell_ids = nil` (`:184`, `:190`, `:203`) — a
    reconcile makes prior "unknown id" marks stale, and leaving them would
    block a future self-heal forever.

### F. `cell-op` — the output path

28. Handler at `ws_handlers.lua:73`, guarded on a valid `ctx.bufnr`
    (`:74`), calls `output.handle_cell_op(ctx.bufnr, ctx.nb, payload)`
    (`:75`).
29. `handle_cell_op` (`output.lua:886`) resolves `nb.cell_by_id[cell_id]`
    (`output.lua:892`).
30. **Unknown id → self-heal** (`output.lua:902-938`): warn once per id via
    `nb._unknown_cell_ids` (`:914-927`), then debounce on `nb._resync_at` — no
    more than one resync per 3000 ms (`:929-931`) — and
    `vim.schedule(server.resync_ws(nb.filepath))` (`:932`).
31. `M.resync_ws` (`server.lua:674`) computes
    `kiosk = (srv.ws_kiosk == true) or (srv.browser_active == true)`
    (`server.lua:690`) — forcing kiosk whenever the browser is active so a
    stray main reconnect can't kick it off — then `jobstop`s the old job,
    nils `ws_job_id` (`:692-695`), and calls `connect_ws` again (`:697`). The
    fresh connection makes marimo resend `kernel-ready` (with codes, so step
    24's first branch works) and re-emit the outputs, so the dropped op comes
    back under an id nvim now knows.
32. Known id → status update and render, down through `output.render`
    (`output.lua:673`) → `tree_render` → `widgets`/`dataframe`/`markdown`/
    `image` → extmark `virt_lines`.

### G. Editing from the other side

33. **≤0.19:** `update-cell-ids` (`ws_handlers.lua:232`) re-keys and, *only if
    the re-key actually landed* (`:243`), stamps `nb._last_cell_ids_at`
    (`:244`). Stamping unconditionally was the "queued forever" bug: a bailed
    re-key leaves stale ids, a run POSTs under one, the real re-key later drops
    the mapping, the terminal cell-op lands unknown, and the optimistic
    "queued" never clears.
34. `update-cell-codes` (`ws_handlers.lua:311`) returns immediately if
    `sync.is_writing(ctx.nb)` (`:314`) — marimo broadcasts to *every* consumer
    including the one whose write triggered it, so without this guard
    characters typed between `:w` and the echo get clobbered by the older saved
    version coming back. Otherwise it re-keys by code (`:323`), bails on a
    count mismatch (`:325-330`, since the payload carries no names/options to
    synthesize new cells with), and calls `sync.apply_remote_changes`
    (`sync.lua:338`, called at `:339`) for a minimal-disturbance patch.
35. **0.23+:** both of the above were replaced by a single payload-less
    `reload` (`ws_handlers.lua:357`). It stamps `_last_cell_ids_at`
    (`:359`) — otherwise every run eats the full 1.5 s
    `actions.flush_pending_edits` timeout waiting for a message that will never
    come — and calls `sync.reload_from_file` outside the write window
    (`:361-363`).

### H. Widgets, both directions

36. **nvim → kernel is HTTP, not WS.** `widgets.set_value`
    (`widgets.lua:610`) POSTs `/api/kernel/set_ui_element_value`
    (`widgets.lua:646`) with the widget's `object_id`.
37. **Other client → nvim is WS.** marimo recomputes dependents (those
    `cell-op`s render normally) but **never re-broadcasts the widget's own
    cell** — so the glyph would sit still. The value arrives instead on
    `variable-values`. To map a variable back to a widget you first need
    `variables` (`ws_handlers.lua:406`), which records
    `nb._var_decl[name] = declared_by[1]` (`:412`).
38. `variable-values` (`ws_handlers.lua:421`) coerces each value with
    `coerce_var_value` (`:390`) — ints/floats/bools/strings only, `nil` for
    nulls and non-scalars like a range slider's tuple — looks up the declaring
    cell, and finds widgets by `widgets.find_by_object_prefix(bufnr, cell_id ..
    "-")` (`:431`, defined `widgets.lua:135`), since an object id is
    `<declaring-cell>-<n>`. It acts **only when exactly one widget matches**
    (`:432`); more than one is ambiguous. Then `widgets.set_override`
    (`widgets.lua:116`, called at `:433`) and a re-render of each dirty cell
    (`:438-441`).
39. The reverse — nvim moving a slider repositioning the *browser's* glyph —
    is not fixable here: the browser receives the same `variable-values`
    broadcast and marimo's own frontend doesn't reposition another session's
    widget from it either (`ws_handlers.lua:382-385`).

### I. Teardown, and the browser handoff

40. `on_exit` (`server.lua:597`) computes
    `expected = not (current_srv and current_srv.ws_job_id == job_id)`
    (`:605`) — both `release_ws` and `resync_ws` nil out `ws_job_id` *before*
    `jobstop`, so an expected teardown is exactly the case where the exiting
    job is no longer the registered one. It clears `ws_connected`/`ws_job_id`
    only when the exiting job *is* the current one (`:607-610`), so a stale
    job's delayed exit can't clobber a fresh reconnect. Nonzero exit warns
    (`:614-618`) — which is only meaningful because of `ws_client.py:157`'s
    `task.exception()` sweep making abnormal closes exit 1 instead of 0.
41. `release_ws` (`server.lua:656`) hands the single EDIT slot to the browser
    and sets `browser_active = true` so the rest of the code can tell an
    intentionally-absent WS from a crashed one. `reclaim_ws`
    (`server.lua:709`) takes it back, polling `ws_connected` for 5 s
    (`:730`) and only clearing `browser_active` on success (`:736`). The
    handoff uses a fixed `server.browser_handoff_delay_ms` (default 1200 ms) to
    let the browser win main before our kiosk reconnect — a timing race, not a
    handshake, and a slow machine can lose it (`server.lua:931-936`).
42. `start_headless` (`server.lua:894`) is nvim-only mode: keep main forever,
    never open a browser, no kiosk re-key churn — which makes it the most
    stable path.

---

## See also

- [architecture.md](../../docs/architecture.md) — the module map and the four
  extension registries (`register_ws_handler` is the one this document is
  about).
- `python/ws_client.py:12-21` — the module docstring, which states the kiosk
  rule and the send-direction caveat in the author's own words.
