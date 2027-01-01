# Public behavior

The [method inventory](api.md) maps every exported project method to one of
these contracts and its source. The [field catalog](fields.md) defines each
metadata field's type, wire spelling, null sentinel and relation coverage.
The shipped RBS files define argument and return shapes; this page describes
I/O, defaults, ownership, empty results and failure behavior.

Unless a section says otherwise, live core operations block the calling
thread, use a five-second total operation deadline and accept `cancel: nil`.
Async facades perform those operations on their owning scheduler. A deadline
includes admission and all commands needed by one operation; it does not
make a compound operation transactional. Cancellation retires owned clients,
not effects already queued at tmux. Local values, equality, hashes and
inspection perform no tmux I/O. Explicit raw bytes and exports can contain
caller data even when diagnostic inspection omits it.

## Endpoints

`Endpoint.new` takes a socket path or a socket name, and raises
`ArgumentError` when given both. It expands the path and resolves
`executable: "tmux"` through PATH without starting a client. Socket names use
`socket_directory`, then `TMUX_TMPDIR`, then `/tmp`, with tmux's per-user
directory. Invalid paths/names or an unavailable executable raise
`ArgumentError`.

With neither a path nor a name, `Endpoint.new` picks the socket as tmux does
when it is given neither `-S` nor `-L`, reading `environment:`, which is the
process environment by default. The path in `LIBTMUX_SOCKET_PATH` wins; else
the name in `LIBTMUX_SOCKET`; else the socket path before the first comma of
`TMUX`, when run inside tmux; else tmux's `default` socket name. When both
variables are set, the path wins. An empty variable counts as unset, and
tmux ignores an empty `TMUX` or one that starts with a comma. A path or name
passed as an argument ignores every variable. An invalid variable raises
`ArgumentError` whose message names the variable and never its value.

The choice is made in Ruby, not by tmux, because every client runs with `TMUX`
and `TMUX_PANE` removed and reaches the daemon through a private route to the
socket (see [Borrowed bindings](#borrowed-bindings)). Choosing a socket never
starts a server: a socket that does not exist raises a typed binding error.

`Endpoint.from_env` follows `TMUX` alone: it uses the socket from `TMUX`, or
tmux's `default` socket name when absent, and ignores `LIBTMUX_SOCKET_PATH` and
`LIBTMUX_SOCKET`. Descriptor equality compares resolved executable and socket
path; it does not establish server identity.

## Borrowed bindings

`Server.new` and `Server.open` bind an existing endpoint through a private
socket route; without `endpoint:`, `socket_path:` or `socket_name:` they bind
the endpoint `Endpoint.new` picks. They do filesystem I/O and one version
probe of the running daemon (see [Supported tmux](#supported-tmux)), but do
not start a daemon. The route pins the selected socket incarnation; replacing
the public path or restarting there does not authorize retargeting. Ownership
of the private directory is exclusive; deliberate same-user tampering is
outside this ownership contract.

Defaults admit 32 command requests and four control connections. `open` with
a block closes the binding and returns the block's value; without a block it
returns a caller-owned binding. A missing/replaced socket raises a typed
binding error. References from a separate binding are not interchangeable,
even when descriptors name the same public path. `endpoint` and `owned?` are
local accessors.

## Owned daemons

`Server.start` creates a unique temporary directory and socket, runs a
foreground tmux daemon with explicit configuration, and returns its binding
or yields it to a block. The default configuration is empty, the executable
is `tmux`, and the startup deadline is five seconds. Readiness uses filesystem
events, followed by a real client command. Unsupported platform readiness
fails explicitly; support still requires the platform matrix.
Owned startup has Linux and Darwin readiness backends.

The returned binding owns that daemon, clients and files. Closing it or
leaving the block retires those resources. Startup errors and cancellation
clean up partially established ownership. `owned?` distinguishes this case
from a borrowed binding; it does not grant ownership of another daemon.

## Closing bindings

`Server#close` stops admission, requests cancellation of owned clients and
controls, waits within `close_timeout: 0.5`, then releases the private route.
A borrowed daemon remains running. An owned daemon is retired after its
clients. Incomplete cleanup raises a typed error and remains retryable; a
successful close is idempotent. Closing from the binding's active request is
rejected. In a forked child, close releases inherited local descriptors
without killing the parent's processes or removing its files.

## Killing daemons

`Server#kill` explicitly submits `kill-server` to the bound daemon and returns
a command result. It can destroy a borrowed daemon and all of its sessions;
this mutation is separate from closing the local binding. Successful client
status is command evidence, not a substitute for closing local resources.

## Entity references

An `EntityRef` is an immutable binding key, entity kind and tmux-assigned ID.
A window-link reference also retains its session and index. Equality and
hashing use that identity, not names or current focus. Constructors are
private; creation and captured metadata produce references.

A `CreationReceipt` contains the created entity, initial window and pane,
and command result. Those IDs come from the same framed creation reply;
later lookups do not prove that an observed child was created by the caller.
Ordinary creation returns the entity handle unless `receipt: true` is
requested where supported.

## Live handles

Handle accessors and `Server#session`, `#window`, `#pane` and `#window_link`
validate reference kind and binding without checking current existence.
Window-link `window` and `session` accessors preserve that binding context.
Handles are command targets, not caches of changing metadata. Subsequent I/O
can raise `TargetNotFoundError` after the entity disappears or its guarded
link context changes. Names are never fallback command targets.

Reading an ID or a ref performs no I/O. `list_*`, `snapshot` and the command
methods do.

## Daemon capabilities

`Server#capabilities(timeout: 5.0, cancel: nil)` reads the bound daemon's
identity and returns an immutable `Capabilities` report. `pid`, `start_time`,
`binding_key` and `version` describe that observation. The read uses the
existing retained socket and version fence, starts no daemon and fires no
user hook. Closed, dead, changed or malformed daemon responses raise the
existing typed errors. A later call never refreshes mutation authority.

`features` lists the registry's optional operations. `feature(id)` returns
one feature's `since`, `handling`, `error`, `apis`, native `commands` and
`supported?` decision; `supports?(id)` is the Boolean shortcut. `workarounds`
and `workaround(id)` describe exact-release repairs or refusals, including
`active?` and affected `releases`. Unknown IDs raise `KeyError`. The registry
contains implemented feature gates, not every tmux command or planned API.

Reports and their nested values are frozen. `to_h` returns a JSON-compatible
projection with `server_identity`, `features` and `workarounds`; modifying its
outer containers cannot alter the report. A report remains historical after
its daemon changes or the server closes. It grants no operation authority.

The Async facade inherits this API and performs its request through the
existing fiber-aware dispatcher. The MCP `tmux_capabilities` operation returns
each feature in `optional_features`. Its `available` field matches the core
report’s `supports?(id)` decision. The `workarounds` rows describe the same
daemon. Check `enabled_tools` for operations this MCP server permits.

## Supported tmux

The suite supports tmux 3.3a and newer. Releases compare in full, patch
letter included, so 3.3 is below the minimum. A `next-X.Y` development build
or an `-rc` candidate ranks below the release it names, and a report that is
not a numbered release, such as `master`, is refused as unrecognized. The
refusal names what the daemon or executable reported.

tmux release candidates are not supported: a feature can require one only
until its release ships, and a candidate such as `X.Y-rcN` ranks below
`X.Y`. See [Release candidates](https://libtmux.org/tmux/guides/tmux-support/#release-candidates).

`Server.new` and `Server.open` read the connected daemon's release through the
private route with `run-shell -C`, which fires no tmux hook. The configured
client's `-V` output is not consulted, so a newer client cannot accept an older
daemon. `Server.start` reads the configured executable's `-V` report before
every owned daemon starts; its refusal says "the executable reports" where the
others say "connected version". An unsupported or unreadable release raises
`UnsupportedFeatureError` with `phase: :admission` and `delivery: :not_sent`.
Here `:admission` means "refused before dispatch": no requested command ran.
A probe that fails for another reason, such as a deadline or a spawn error,
keeps its own error class and phase and reports `delivery: :not_sent`. A socket
with no running daemon raises `TargetNotFoundError`. Each refusal says to
upgrade tmux and restart the server, or to pin the previous libtmux release.

A daemon older than tmux 3.2 has no `run-shell -C`. A 3.1 daemon answers the
probe with the `run-shell` usage line, and a 3.0 daemon makes the client report
that the server is too old; both raise the same refusal. These daemons keep
the client's stdout pipe open after the client exits, so the probe sends its
stdout to the null device and reads the answer from stderr and the exit
status.

Every raw command, typed operation, snapshot, Async call, workspace apply and
MCP request dispatches through a binding that passed this version check. Each
dispatched command list begins with an `if-shell` fence naming the checked
release. If the daemon behind the route stops reporting it, tmux rejects a
private marker before any requested command runs and the call raises
`UnsupportedFeatureError`. On tmux 3.5 and newer that rejection fires
`command-error`. Control connections and terminal attachments use the same
route and are not probed again: the route pins the checked daemon's socket
inode, and an interactive client's output cannot carry a fence marker.

The probe and the fence spell `run-shell` and `if-shell` as the unique
prefixes `run-shel` and `if-shel`, because tmux resolves a `command-alias`
entry by exact name: an alias named for the full command, which the guarded
link operations already work around, cannot reach them. The version check
tests the result once. An `if-shel` with a true condition around
`run-shel -C <marker>` must report the marker's parse error, with no failing
command and so no hook. An alias or a future tmux command that shadows either
prefix refuses the server with `UnsupportedFeatureError` instead of silently
disabling the fence. Aliases added after the version check, and other
redefinitions of built-ins, are outside the contract.

`version_timeout:` (default five seconds) bounds each version read made by
`Server.new`, which blocks while it runs.

`Server#tmux_version` returns the checked release text, such as `3.7d` or
`next-3.9`.

`LibTmux::Support` exposes the version check: `Support::MINIMUM`,
`Support.require_supported(text)` and `Support.server_version(server)`, also
reachable as `Support::Versions`. Here "support" means tmux version support,
not helper code.

## Optional tmux features

Optional features keep their own requirements. The checked daemon release
decides each one before any effect, and a refusal raises
`UnsupportedFeatureError` with `delivery: :not_sent` and `phase: :admission`.
None of them raises the 3.3a minimum for subprocess operations, snapshots,
workspace builds or MCP tools that do not need them.

| Feature | Daemon | Older or affected daemon | State |
| --- | --- | --- | --- |
| Control connections: `open_control`, Async control, reconnect | 3.7 and newer | Refused before a control client attaches | Refusal qualified by tests; acquisition operative with synchronization |
| MCP `tmux_wait` condition `screen_contains` | Control events from 3.7 | Polls the pane screen with `capture-pane` and attaches no control client; both paths join wrapped rows and fail a pane or server that ends first as `pane_died` | Qualified in the stated evidence |
| Named buffer deletion and rename (`delete_buffer`, `delete-buffer -b`, `set-buffer -b -n`) | 3.4 and newer | Refused: an absent name acts on an unrelated buffer | Refusal qualified by tests |
| Named paste and delete (`Pane#paste` with `delete: true`) | 3.3a and newer | Exact lookup, available | Qualified in the stated evidence |
| `Pane#break_out` | All supported | Exact 3.7 applies the name again after the move; 3.3a through 3.5 read a sole pane's window back because break-pane prints no ID | Qualified in the stated evidence |
| Raw `break-pane`, including `ControlConnection#exchange` lines | All except exact 3.7 | Refused on exact 3.7, which crashes without a name | Refusal qualified by tests |
| Session and window names with `:` or `.`, typed or in raw `new-session -s`, `new-window -n` and `rename-*` | All except exact 3.7 | Refused on exact 3.7 before dispatch, with the typed call's error | Refusal qualified by tests |
| Raw `split-window -p` | All except 3.4 | Refused on 3.4; typed splits always send `-l N%` | Refusal qualified by tests |
| Raw `refresh-client -l`, including `ControlConnection#exchange` lines | 3.6a and newer | Refused: tmux 3.3a stops when it asks an attached `xterm-256color` or `tmux-256color` terminal for its clipboard, and 3.4 through 3.6 stop when that client leaves before its terminal answers | Refusal qualified by tests |
| Malformed layouts | 3.4 and newer | tmux 3.3a faults on a malformed header, so `select_layout` and raw `select-layout` accept only a checksummed layout or a unique built-in name | Refusal qualified by tests |
| JSON layouts (`layout-json`) in `select_layout` and raw `select-layout`, including `ControlConnection#exchange` lines | 3.8 and newer | Refused before dispatch: tmux before 3.8 cannot read a JSON layout | Refusal qualified by tests |

tmux 3.8 saves layouts as JSON.

The release floors in this table come from one internal registry.
`scripts/emit-capabilities` writes it to `capabilities.json`, which the
docs site reads for its capability pages.

`Server#supports_control?` reports whether the checked daemon accepts control
clients, so callers can choose a polling path before asking for one.

The version check, the snapshot's server identity and the break-out read-back avoid
`display-message`, so a user's `after-display-message` hook never runs as a side
effect of them.

Raw `run` reads literal argv, including `;` separated batches and tmux's
command abbreviations, for the buffer, `break-pane`, `split-window`,
`select-layout` and name rows. `ControlConnection#exchange` applies the same rows to
its command line, which it reads as tmux does: quotes and backslashes group
words, an unquoted `;` ends a command, and a brace block is one word.
Tmux command strings nested inside another command are
not checked: the command given to `if-shell` or `run-shell -C`, the body of a
brace block, a `$VARIABLE` that expands to a command, and the contents of
`command-alias` entries. The guard does not parse these recursively, so a
nested form reaches tmux unchanged, and each command below fails the way tmux
fails on that release:

| Nested command | Affected releases | Failure class |
| --- | --- | --- |
| `break-pane` without `-n` | exactly 3.7 | The server exits when the pane's window has other panes. |
| `select-layout` with a layout string that has no checksum header | 3.3 and 3.3a | The server exits. Tmux 3.4 answers "invalid layout". |
| `refresh-client -l` | below 3.6a | The server exits: at once on 3.3a when an attached client's TERM is xterm-256color or tmux-256color, on 3.4 to 3.6 when that client leaves before its terminal answers. |
| `delete-buffer -b NAME`, `set-buffer -b NAME -n NEW` | below 3.4 | A name that does not exist acts on the newest buffer, silently. |
| `split-window -p` | 3.4 | Tmux answers with an error and nothing changes. |
| `:` or `.` in a session or window name | exactly 3.7 | Tmux answers with an error and nothing changes. |

On exact tmux 3.7 a raw `break-pane` is refused, with or without `-n`; use
`Pane#break_out`. Name every nested or key-bound `break-pane` with `-n`,
including the one inside `if-shell` or `run-shell -C` and the default `prefix !`
binding, or upgrade to 3.7a. Exact 3.7 ignores the `-n` name and gives the
window its default name, so `-n` only avoids the crash. Callers must not nest
any other command that a gate refuses. Shell programs given to `run-shell` are
not read either. The library promises no captured `run-shell` stdout: raw output
is what the client prints, and control event routing of `run-shell` output
differs by release.

## Raw commands

`Server#run` submits an argv array without a shell. Raw tmux separators,
formats and aliases retain their native meaning; leading endpoint flags are
rejected. Input defaults to empty bytes. The core bounds argv to 256 KiB,
stdin/stdout to 1 MiB each and stderr to 256 KiB, with separate half-second
cleanup and drain bounds. Async scope limits are configurable.

It returns `CommandResult`, including a nonzero client status; typed
operations raise `CommandError` for a failed command. Its message names the
tmux command and includes up to 240 bytes of its first stderr line. Control
characters and invalid UTF-8 become question marks. The result retains the
original bytes. Capacity, deadline,
spawn, decoding and cancellation failures carry delivery evidence. No raw
command automatically retries or rolls back a possibly dispatched effect.

Typed arguments preserve literal semicolons and distinguish pane text from key
names. Hook commands, display formats, pipe shell commands and `source_file`
configuration are explicit executable inputs.

## Command evidence

`CommandResult` retains binary stdout/stderr, argv, client PID, final
`Process::Status` and elapsed time. `text(invalid: :strict)` explicitly decodes
stdout and can raise `FieldDecodeError`; `invalid: :replace` scrubs invalid
UTF-8 and bytes remain available. `TerminalResult` retains
status, PID and elapsed time without captured terminal output. Their
`success?` delegates to the final client status and `delivery` is `observed`.
Neither result proves completion of a program running inside a pane.

## Diagnostics

`diagnostics` returns a deeply frozen local Hash from a server, Async scope,
control connection or subscription. It performs no tmux I/O, emits no log or
callback, and includes no paths, command arguments, pane bytes or identifiers.
Snapshots remain readable after close under the object's original process,
thread and scheduler ownership rules. Each snapshot describes one owner;
separate calls do not form an atomic view across owners.

Core server `admitted_requests` and `reserved_process_slots` count admitted
requests, including retirement. `control_connections` counts registrations
retained by that server, including closed controls until pruning or close.
These are ownership counts, not a census of live OS processes.

Async scope snapshots distinguish admitted and waiting requests from active
process slots. Slots remain charged through retirement. Reserved request bytes
cover admitted argv/input; retained output bytes include pending process and
map results. `maps` counts registered map operations; `control_connections`
counts controls that have not retired. The Async server delegates to its scope
and preserves the base Server keys: reserved slots include waiting admissions,
and `limits.close_timeout` is the scope's join budget, twice its cleanup timeout.

Control snapshots report admitted, incomplete, queued, writing and
awaiting-reply requests, reserved wire bytes and retained parsed reply bytes.
Completed replies remain charged until consumed. Parser framing buffers and
caller-owned returned values are outside retained reply accounting.
`stderr_received_bytes` is cumulative, not a retained buffer size.
`subscription_count` includes closed subscriptions retained by the connection.
Stopping, finished and cleanup-error counts describe connection retirement.

Subscription snapshots report queued events, retained event bytes, pending
gaps, reliable overflow, mode and closed state. Overflow leaves the reliable
prefix readable; explicit close discards it. Every snapshot includes the
owner's configured limits. Counts are current values, not historical peaks.
Result `elapsed_seconds` and structured error `phase`, `delivery` and
`cleanup_errors` supply per-operation evidence; snapshots do not retain timing
histories or estimate process liveness.

## Command groups

`run_group` submits ordered argv groups through one client. Execution is not
transactional; earlier commands can mutate tmux before a later failure.
`GroupResult#result` carries aggregate client evidence. Its per-step entries
remain `unknown`, since final client status does not establish each command's
result. WAIT commands and hooks can introduce interleaving. `success?` means
aggregate client success only.

## Creation

`new_session`, `new_window` and `split` return exact tmux-assigned handles.
Omit `command:` to use tmux's `default-command`. When that option is empty,
tmux starts `default-shell`. To run a specific program, supply a nonempty
argv array. A single executable runs literally. To interpret shell syntax,
pass an explicit shell argv. Omit `name:` to let tmux name a session or window.

Names and cwd are escaped against tmux format expansion. Environment values
are literal strings. Environment defaults to empty, cwd to unspecified, and
new windows and splits use `focus: false`.

A supplied cwd is checked as a local directory before dispatch; concurrent
filesystem changes can still trigger tmux's native fallback. Window indexes
are explicit when provided and collisions fail. Initial session window
index changes require a subsequent guarded link operation. `size` is a
positive cell count or percentage string; split direction is required.
`Pane#split` targets that pane, while `Window#split` uses the active pane in
that explicit window context. Receipts are available for session/window
creation. Errors can leave dispatched entities without an observed receipt.

`Server#new_session` passes the requested name to tmux. The daemon release
determines how `.` and `:` affect the stored session name.

| Daemon | Creating `item.v2`, then `item:v2` |
| --- | --- |
| 3.3a through 3.6b | The first becomes `item_v2`. The second raises `CommandError` for the duplicate name. |
| Exact 3.7 | Both raise `UnsupportedFeatureError` before dispatch. |
| 3.7a through 3.8 | The daemon stores both names as supplied. |

Use a name such as `item-v2` across releases. Read `session.snapshot.name`
to report what tmux stored. Keep `session.ref` to target the same session
by ID, including after a rename. With `receipt: true`, the session handle
is `receipt.entity`.

## Live acquisition

`list_sessions`, `list_windows`, `list_panes` and `list_window_links` perform
explicit tmux reads and return arrays of handles. Server methods use global
scope; session/window methods constrain it. Empty arrays represent an empty
successful read. On a live server with no sessions, all three global listings
return frozen empty arrays. Global session/window/pane listings deduplicate IDs and sort
by numeric ID; scoped listings retain tmux's order. Reads can race with
concurrent mutation and do not establish atomic graph coverage.

`list_clients` returns frozen `ClientInfo` records (`name`, `pid`, `created`,
`tty`, `session_id`, `control`, with `control?`). Client tty/name/PID/creation
time observations are not incarnation-safe command references; client refs
and implicit selection of a current/latest client are unsupported.

## Snapshot acquisition

`Server#snapshot` reads a bounded metadata graph and returns `Snapshot`;
`Entity#snapshot` acquires that graph and resolves the exact reference.
Acquisition records its interval, constituent reads and coverage. It does not
claim one atomic instant. Clients are optional and omitted by default. Limits
default to 1 MiB total bytes, 10000 rows and 64 KiB per field.
Malformed framing or typed values fail explicitly rather than producing
partially trusted rows. Identity changes fail instead of following a new
server. Repeated calls acquire fresh evidence.

`CapturedRecord`, `CommandResult`, `ControlEvent`, `GuardedBlock`,
`OptionValue` and `EntityRef` implement `deconstruct_keys` returning frozen
hashes for Ruby pattern matching. Predicate keys drop `?` (`success`,
`guard_success`, `inherited`, `array`, `present`); `GuardedBlock` exposes
`guard`, `body`, `terminator`, `bytesize` and `guard_success` (not `raw`). On
`CapturedRecord`, passing an array of keys reads only the requested catalog
fields (so unloaded unrelated fields do not raise); passing `nil` delegates to
`to_h`.

## Captured records

Snapshots, scalar readers, relations and `resolve` perform no tmux I/O.
Captured membership is immutable and replayable. Record equality includes
capture identity, so equal live IDs from separate captures need not compare
equal. `raw(field)` exposes captured bytes; typed readers validate UTF-8 and
types. Only catalog-declared empty sentinels become `nil`.

A relation uses the captured graph and preserves its declared cardinality.
Missing coverage raises `IncompleteSnapshotError`; unsupported coverage
raises `UnsupportedFeatureError`. Empty complete relations remain empty.
`resolve` checks binding, kind and identity. `ClientSnapshot#ref` raises
`UnsupportedFeatureError`; a client observation cannot become a command
reference merely by retaining it. See the field catalog for every generated
reader and relation.

## Criteria

`FilterExpr.build`, entity-specific `Where.build`, and `from_json` validate
the whole bounded criteria tree before use, including inactive OR branches.
They reject unknown keys/operators, wrong entity types and ambiguous wire
aliases. Boolean composition returns immutable expressions. Evaluation,
`call`, `===` and `to_proc` are local and enforce captured coverage.

Comparisons use catalog types; null is distinct from empty text. Relation
quantifiers preserve correlated child predicates and complete-empty
semantics. `to_h`/`to_json` export the versioned wire form and retain byte/tree
bounds; inspection omits literal payloads. `json_schema` reads the installed
schema file without tmux I/O.

## Selections

`Selection` captures array membership without refreshing it. `each`, Ruby
block `select`/`filter`/`find_all`, and `reject` preserve order; filtering
returns another selection. Without a block, enumeration methods return an
Enumerator. `to_a` returns a separate array of the same record objects.

`where` accepts validated criteria and requires an entity schema. `one`
raises `NoMatchError` or `MultipleMatchesError` unless exactly one record
matches; `one_or_nil` returns nil only for zero matches and still rejects
ambiguity. `one`, `one_or_nil` and `exists?` also accept a Ruby block predicate
when no criteria argument or keyword criteria are passed; mixing criteria and a
block raises `ArgumentError`. `where` does not accept blocks. `exists?`, size
and emptiness are local.

## Source query plans

`explain_panes` validates criteria and returns an immutable plan without tmux
I/O. `pushdown: :auto` and `:required` compile safe scalar pane predicates
(`equals`, `not`, `in`, `lt`, `lte`, `gt`, `gte`, `and`, `or`) to tmux `-f`
filters (`dialect: "tmux-filter-v1"`). Literals containing `{`, `}`, `\r`,
`\n`, or `\0`, empty strings on `empty_is_null` fields, substring operators,
relations, empty predicates, and filters over 4096 bytes stay in `residual` for
local evaluation. `residual` is `nil` when the full predicate pushes down.
`pushdown: :required` is executable only when `pushed` is present and
`residual` is `nil`. `pushdown: :never` skips compilation.

## Source query execution

`search_panes` executes the explicit acquisition plan and returns a captured
`Selection`. Full-graph capture runs in one batched tmux client launch (falling
back to separate empty-root checks when no sessions exist), preserving complete
relations and preflighting the full pane set before applying matched IDs and
any residual filter. Required pushdown that cannot compile the full predicate
raises `UnsupportedFeatureError` before I/O. Other snapshot limits and deadline
options apply to acquisition; local criteria evaluation does not refresh or
silently weaken coverage.

## Formats

`display` accepts authored tmux format text and performs I/O. Entity methods
supply exact reference context; server `target: nil` explicitly uses tmux's
current context. With a target, identity is checked in the same response so
a missing target cannot masquerade as a successful empty display. The result
contains raw formatted bytes. Formats can execute native tmux format jobs;
this API does not reinterpret them as inert text.

## Entity removal

Entity `kill` methods submit the native removal operation. A session kill
can affect all its member windows/panes. Optional `expected_windows` and
`expected_panes` must be supplied together and constrain membership in one
server queue turn; unexpected membership prevents removal. This guard is
used by workspace compensation to preserve borrowed objects. It does not
turn unrestricted kill into a reversible operation.

## Entity mutation

Rename, resize, layout, select, swap, join/move, break-out and respawn methods
perform explicit targeted operations and return their declared command or
handle result. Destination references must share the binding. Pane
join/move require direction and default `before: false`. Resize defaults to
one cell when using a direction and leaves unspecified dimensions unchanged;
zoom is opt-in. Respawn requires a command, defaults `kill: false`, and
accepts the same cwd/environment handling as creation. Layout/focus changes
are observable mutations, not local handle edits.

Layout selection accepts native names, unambiguous native abbreviations and
saved layouts beginning with four hexadecimal checksum digits and a comma. On
tmux 3.8 or newer it also accepts JSON layouts beginning with `{`; older
servers raise `UnsupportedFeatureError`.
Unknown or ambiguous names and malformed headers raise `ArgumentError` before
mutation; tmux validates the remaining checksum and geometry. Mirrored names
require tmux 3.5+, otherwise raising `UnsupportedFeatureError`. Name resolution
uses the binding's captured daemon release.

## Cancellation tokens

`Cancellation.new` creates a caller-owned pipe without starting threads.
`cancel` is thread-safe, irreversible and wakes requests passed this token;
`cancelled?` reports its state. Neither call waits for those requests. Join all
users before `close`, which retires the pipe. Repeated cancel/close is safe;
their return values are unspecified. Do not read or close `reader` directly.
A forked child may close inherited descriptors; querying or cancelling the
parent's token raises `ClosedError`. See [ownership](../ownership-errors.md)
and the [executed example](../../examples/cancel.rb).

## Window links

Link operations preserve session/index/window identity together. `move`,
`swap`, `select`, `unlink`, link-specific display and scoped access guard that
context before mutation. Creating a link requires an explicit index;
collisions are not silently replaced. `unlink(force: false)` follows native
last-link refusal, while explicit forced unlink can destroy the window.
A window shared by several links is still one window. Removing a window
through `kill` affects its links according to tmux semantics.

Link selection, unlinking, movement, swapping and display check the complete
link identity in the same tmux queue turn as their operation. They avoid
configured command aliases by using unshadowed builtin spellings, and hook
waits before dispatch cannot turn a stale link into its replacement.
Concurrent rewriting of command aliases is outside this guarantee, so
applications must coordinate configuration changes.

## Pane input and capture

`send_text` sends literal text without interpreting key names; `send_keys`
uses native key names. Successful dispatch does not establish shell
completion. `capture` returns raw command evidence and defaults to the
visible screen with all capture flags false. Start/end may be integers or
`"-"`; alternate, mode-screen and pending capture modes are mutually
exclusive. Version-dependent flags are checked before dispatch.

`capture` can join wrapped lines, include attribute escapes, escape nonprintable
bytes, preserve trailing spaces and trim unused trailing cells.
`mode_screen: true` reads the mode's backing screen, which is the copy-mode
snapshot without its UI. `alternate: true` reads tmux's saved screen and raises
when it is absent; while an application occupies the alternate screen, this is
the saved main screen. `pending: true` reads an incomplete escape sequence.
Mode-screen and trailing-cell flags are checked against the daemon's advertised
command usage, and unsupported requests raise explicitly. Command results and
binary buffers preserve trailing newlines.

`paste` requires a buffer and defaults `delete: false`, `bracketed: false`,
`separator: nil`. Native newline conversion is CR unless a separator is
provided. Bracketed output also depends on terminal bracket-mode state;
requesting it alone does not guarantee bracket markers.

## Pane pipes

`pipe` accepts authored shell command text, defaults to output only, and
closes an existing pipe when `shell_command: nil`. Input/output directions
are explicit. `only_if_closed` follows native `pipe-pane -o` toggle behavior:
when a pipe already exists, it is closed and no replacement starts. The
command result establishes tmux dispatch, not completion of the piped program.

## Pane text waits

`Pane#wait_for_text` searches the visible screen for a nonempty String.
It joins wrapped rows and decodes UTF-8 the same way as `capture(join: true).text`.
The first capture is immediate. If it matches, the result has
`matched_at_entry: true`. Otherwise the default polling interval is 0.1 seconds
and the default timeout is five seconds. The result's `text` is the matching
screen. Scrollback is outside the search.

Use a distinct reply from the program as the needle. The screen includes
terminal input echo. tmux runs `after-capture-pane` on each capture, and text
printed by that hook is part of the read.

A complete capture can match even when the pane ends during the read.
Without a match, `PaneDied#reason` reports `:pane_exited` when tmux retains
an exited pane, `:pane_gone` when the pane was removed, or `:server_gone`
when the server stops. `PaneDied`, `DeadlineExceeded` and `Cancelled` carry
the latest complete capture in `text`, or an empty string before the first
capture. Other operations leave that field `nil`. The timeout bounds all
reads and pauses. Cancellation wakes a pause, and waits on an Async-owned
pane yield to other tasks. A capture exceeding the process output limit
raises `CapacityError`.

## Copy mode

`copy_mode` enters or changes native pane copy mode; scrolling, mouse drag,
exit-on-bottom, cancellation and page-down flags default false. A source pane
is optional and must have valid binding identity. `copy_command` sends a
native copy-mode command and its arguments. Unsupported flags or commands
fail explicitly; no emulated text-selection behavior is claimed.
Copy-mode flags are checked against the connected daemon's advertised command
usage.

## Options and hooks

Obtaining an options/hooks accessor is local; get/list/set/unset/run perform
I/O at its explicit scope. Server options default to server scope and hooks
to global session scope. Entity/window-link accessors preserve exact context.
`list` defaults `inherited: false`; option `get` defaults true and requires an
index when multiple array entries exist. An absent option raises
`NoMatchError`; an empty present value remains distinct. `get_or_nil` and `[]`
return `nil` for absence while still raising `MultipleMatchesError` for
unindexed arrays; `fetch` returns a default or yields the name on absence and
raises `NoMatchError` otherwise. `[]=` delegates to `set`. `Hooks#get_or_nil`
and `Hooks#fetch` default `inherited: false`.

Set accepts strings, integers and booleans, with booleans encoded as on/off.
Append defaults false. Hook text is authored tmux command syntax, and `run`
executes it. Inherited hook acquisition is unsupported. Array indexes,
inheritance and presence are retained in `OptionValue`, not flattened away.
User option names retain literal asterisks in listings and named lookups.
Use `inherited?` to tell whether tmux found a value in a parent scope.

tmux escapes option values, including octal bytes and line breaks. A bulk
listing preserves spaces in native user option names. Named option methods accept `.` and `:` in user
keys and reject whitespace in names. tmux leaves newlines in names unescaped, so bulk
listings cannot reliably represent those names. Duplicate user option
records and malformed records raise `ProtocolError`.

Indexed `get` acquires the array and selects locally, so a missing index
raises `NoMatchError` while a present empty value
remains present. Append follows tmux's lowest-free-index rule, and indexed
hooks execute in index order. Empty arrays remain distinct from empty String
values.

## Option catalog

`LibTmux::OptionCatalog.options` and `.hooks` return frozen hashes keyed by
canonical tmux name. Each hash is sorted by name. Look up a name with `[]`
to get its definition or `nil`. The catalog describes built-in definitions
from `OptionCatalog.tmux_version`, currently tmux 3.8, and works without a daemon.
Use `Options` and `Hooks` to read or change values on a connected daemon,
which checks names and values against its own release.

An option's `type` corresponds to its tmux table type. `scopes` lists every
scope declared in the table. `range` gives inclusive numeric limits or `nil`.
`choices` gives the choice values in tmux order and is empty for other types.
`array?` reports the upstream array flag. A hook gives its name and scopes.

<!-- example: api_option_catalog/main -->
```ruby
require "libtmux"

catalog = LibTmux::OptionCatalog
history = catalog.options.fetch("history-limit")
position = catalog.options.fetch("status-position")
created = catalog.hooks.fetch("pane-created")

puts "tmux source: #{catalog.tmux_version}"
puts "history-limit: #{history.type}, #{history.scopes.join(', ')}, " \
  "#{history.range}"
puts "status-position: #{position.choices.join(', ')}"
puts "pane-created: #{created.scopes.join(', ')}"
```
<!-- /example -->

## Option values

Option-value accessors are local. `raw` preserves bytes, and `as` explicitly
converts to `:bytes`, `:string`, `:integer` or `:boolean`. Invalid UTF-8 or
invalid numeric/boolean spellings raise `FieldDecodeError`; unknown requested
types raise `ArgumentError`. Booleans accept on/off and 1/0. Missing values,
empty values and inherited values have separate metadata.

## Environment

Server and session environment methods perform explicit acquisition or
mutation at their scope. Names are validated; values are literal strings.
`hidden: false` is the default where supported. Unset is an explicit
operation rather than a nil-valued set. Reading an explicitly unset variable
returns nil; an absent variable can raise a native command error. An existing
empty value remains empty bytes.

## Buffers

Named buffers use explicit names and binary data. Write/read/delete/list
perform tmux I/O without a temporary file. Read returns command bytes;
listing returns captured native buffer metadata in its declared shape.
Reading an absent name raises `CommandError`. `write_buffer` rejects a
zero-byte payload with `UnsupportedFeatureError` (`phase: :admission`,
`delivery: :not_sent`). Native `load-buffer` would report success and leave
the buffer unchanged. Use `delete_buffer` for named removal on tmux 3.4 and
newer.
The binding owns the command client, not the buffer's future lifetime.

## Wait channels

`wait_for` defaults `action: :wait` and accepts explicit native signal/lock/
unlock actions. It blocks or yields according to the execution mode and uses
the shared deadline/cancellation rules. Killing a waiting client does not
roll back server queue effects: an already queued lock can still acquire
after a later unlock. Use event signaling for coordination, not sleeps.

## Source files

`source_file` submits an explicitly authored tmux configuration path.
Configuration syntax, aliases, hooks and commands execute at the server;
this is not an inert parser. Paths are escaped as literal tmux arguments.
A failure can follow earlier effects, and successful client status does not
promise completion of detached jobs started by the configuration.

## Client switching

`switch_client(client:, session:)` resolves an explicit current tmux client
selector at command dispatch and switches it to an exact session reference
from this server binding. The selector is a nonempty string of at most 1024
bytes without NUL. Native matching checks attached clients by exact name,
full TTY path or TTY path without `/dev/`, after trimming one trailing colon.
If several clients match, tmux selects its first match. Missing selectors
raise `CommandError`; the library never omits `-c` or chooses a latest client.

This is a current-selector operation, not a retained client capability.
A reconnect or replacement matching that selector is eligible at dispatch;
client snapshots still cannot establish connection incarnation. The operation
does not acquire ownership of the selected client or its terminal. It uses
unshadowed builtin spelling and preserves the destination session environment
with `-E`. Timeout defaults to five seconds across alias discovery and the
command, with `cancel: nil`. The result is a `CommandResult`; cancellation
after dispatch remains uncertain and does not undo a switch. Async inherits
this command through its scheduler-owned runner.

## Terminal attachment

`attach` requires an exact session reference, a caller-supplied open terminal
IO and TERM value. A CLI can check `Server.valid_terminal_type?(term)`
before applying a workspace. Attachment creates an interactive client and blocks until
that client exits. `read_only` defaults false and `timeout` defaults nil;
cancellation is explicit. Cleanup restores borrowed terminal modes and
preserves the daemon. Output remains on the terminal and the return value is
`TerminalResult`. No terminal or latest client is inferred by the library.

## Control connections

Control connections require tmux 3.7 or newer and are refused earlier on the
checked release (see [Optional tmux features](#optional-tmux-features)).
Open one with `Server#open_control(session: ref)`, which accounts for the
connection in its binding; `ControlConnection.new` and `.open` are private.
Blocks close it on exit; without a block the caller must close it. The
connection retains its own socket route, client and pipes. Core uses an owned
reader thread; Async uses tasks on its scope scheduler.

`exchange` accepts one bounded authored command line and returns
`GuardedReply`. Defaults are 32 admitted exchanges, 256 KiB command/line and
stderr bounds, 1 MiB queued command/reply bounds, and 32 subscriptions. Owned
completed-but-unconsumed exchanges remain charged until transfer to callers.
Malformed frames, EOF, overflow and cancellation can terminate the connection.
Close defaults to half a second and never kills the borrowed daemon.
Generation/PID/cleanup accessors describe this connection only. Reconnect
creates a new generation and reports a continuity gap; it is not replay.

To reconnect, close the old connection, then call
`Server#open_control(session: ref, reconnect: old_connection)` on the same
binding and session. The replacement has a new `generation` and retains
`previous_generation`. Every new subscription begins with a `:reconnect` gap
that names both generations and an unknown loss count. Old subscriptions stay
closed, and requests are never replayed. Event sequences describe one
connection's observations, not durable pane history.

## Control evidence

`GuardedBlock` preserves opening/body/closing bytes and guard identifiers.
`guard_success?` describes `%end` versus `%error`, not shell completion.
`GuardedReply` contains blocks within request boundaries and reports
`attribution: :boundary_window`; unsolicited hooks can share that interval.
It intentionally has no command-result success predicate.

Native `run-shell` output routing depends on tmux: 3.3a–3.4 writes it into
pane view mode; 3.5+ can emit it outside reply blocks as events.
The adapter preserves this behavior. Shell output resembling an unmatched
control terminator fails the connection closed when it reaches the raw stream.
Guarded notification-looking text stays in its reply body.

`ControlEvent` preserves raw bytes plus decoded kind, data, pane and sequence
where available. Gaps expose lost sequence/byte evidence or a continuity
reason; optional fields remain nil when absent. Value constructors and
accessors are local and do not validate a live server's ownership.

## Control subscriptions

`subscribe` returns a connection-owned bounded stream. Defaults are reliable
mode, 1 MiB and 1024 events, with no pane filter. Reliable overflow raises
`SubscriptionOverflow`; tail mode emits explicit gaps. A slow subscriber
never blocks the connection reader. `next(timeout: nil)` waits indefinitely
until an event, finish or failure; explicit timeout is bounded. `each` yields
until completion, propagating exceptions from the caller's block.

Close releases buffered events and wakes waiters. EOF is `StopIteration` for
`next`; stream failures remain errors. `each` without a block returns an
Enumerator. Streams are process-owned, and Async
streams also require their original scheduler/thread. Retained returned
events are caller-owned and outside subscription buffer accounting.

## Control flow

`pause_output` and `resume_output` operate on an exact pane ID in the control
connection and return guarded reply evidence. Native flow control is
capability-gated; unsupported tmux versions refuse it. Events spanning
pause/resume or reconnect include explicit continuity evidence. They do not
promise lossless replay of output omitted by the server.

A pause or resume gap event identifies `:pause_requested` or
`:resume_requested` when no outside-block native notice was observed, including
cancellation after possible dispatch. Native notices use `:pause` and
`:resume`. Loss counts are unknown (`dropped_bytes: nil`), and resume does not
replay skipped output.

## Async scope

`Async.open` requires an existing core server and a live caller-owned Async
parent task. It yields a scope and closes its tasks/clients on exit while
preserving the borrowed core server. Scope construction defaults to four
active requests, 32 admitted requests and four controls. Byte and cleanup
limits are explicit constructor keywords. Queued requests count against
capacity and deadline budgets.

Omitting `parent:` uses the existing current Async task. The source server must
outlive the scope, and references keep their source binding identity. A scope
rejects use from another thread, process or scheduler; create a separate scope
for each scheduler thread.

`scope.server` creates scheduler-bound handles through the Async facade.
Inherited operations share core targeting and result contracts but yield on
this scheduler. Using facades/streams on another scheduler, thread or process
raises `ClosedError`. Closing the facade closes its scope. Incomplete cleanup
is reported; repeated successful close is harmless.

`scope.server.run` returns the same binary `CommandResult` as the core. Scheduler
tasks own its stdin, stdout and stderr, and a bounded native helper observes and
reaps each child only after its final signalling handoff. Cancelling the
calling task retires its client and raises `Cancelled` with `:not_sent` or
`:possibly_sent` delivery. An already observed exit completes its bounded
drain, unless the cancellation comes before the command has started all of
its I/O tasks. Repeated cancellation does not restart cleanup deadlines or
replace an earlier operation failure, and deadlines cannot undo tmux effects.

An `exchange` on an Async control connection returns guarded blocks with
`:boundary_window` attribution and makes no claim of final command completion.
Outside-block events arrive through `events.next` or an explicit `subscribe`,
and consumer callbacks run outside the parser. Cancelling a dispatched,
undrained exchange closes that connection. A replacement from `reconnect:` stays
owned by the scope and reports a new generation plus a gap with unknown loss.

## Async map

`Scope#map` requires a block, limits concurrent tasks, and returns results in
input order. Defaults use the scope concurrency, at most 1024 items, and the
scope output-byte limit. Results count against retained bytes before return;
a custom `result_bytes` callable supports application values. Failure or
caller cancellation stops sibling work and retires owned clients. Empty
input returns an empty array; unbounded input cannot bypass item/byte limits.

Payload accounting covers strings, primitive values, `CommandResult`, Arrays
and Hashes, and cycles and excessive nesting are refused. A `result_bytes`
callable returns a nonnegative Integer for an application-defined result. Keep
measured values unchanged until the map returns. The payload limits complement
item counts and are not exact Ruby heap measurements.

## Async unsupported operations

The Async server refuses `start`, `open` and interactive `attach`. Each raises
`UnsupportedFeatureError` in the `admission` phase and names the supported
path. Create an owned core server before opening the Async scope, and read
the facade from `scope.server`. Open Async control connections with
`open_control` on that facade. Use the core terminal attachment API with an
explicit terminal. These methods do not silently fall back to a blocking
implementation on the scheduler.

`Async::Server`, `Async::ControlConnection` and `Async::ControlSubscription`
have no public constructor. The scope builds the facade and its control
connections, and each connection builds its subscriptions.

## MCP application

`Application` requires an application-owned Async server facade and an
explicit public endpoint alias. Default policy enables capabilities and
snapshot only; every mutation or observation tool requires explicit opt-in.
The application retains at most 16 captures and 8 MiB by default, with a
30-second capture TTL, five-second request deadline and 1 MiB response bound.
Mutations require at least 4096 response bytes for result/error evidence.

`tools` returns SDK tool classes; `sdk_server` creates the configured SDK
server without starting transport. Official SDK schema validation occurs on
first exposure/use, with both input and output schemas checked before any
operation dispatch. Handshake discovery needs only tool metadata. `call`
validates the schema and policy and returns an SDK response with structured
success/error data, delivery and mutation effects where relevant. Errors
omit raw input payloads. Close releases retained captures and tracking
resources, not the borrowed Async scope or daemon. Calls and close require
the creating scheduler/thread/process.

Screen observation requires an empty effective capture hook. On tmux 3.3a–3.4,
applications must coordinate hook configuration changes with captures and
screen waits because sparse-array inspection is a separate preflight.
tmux 3.5+ retains the hook check in the capture queue. Removing the selected
session link refuses the operation on all versions; it cannot select another
session's hook context.

A `tmux_wait` on `screen_contains` joins wrapped rows, so a match that tmux
wrapped across rows is found on the control path from 3.7 and on the polling
path before it. If the pane process, or the tmux server holding it, ends first,
the call fails with code `pane_died` and `delivery: observed`. Its
`error.capture` holds the last rows read, in the shape of a successful capture.
`pane_died` differs from `stale_target`, which means the reference matches no
live entity. When the control stream ends or a read fails, the call asks the daemon one
hook-free question (the `run-shell -C` marker probe). A daemon that does not
answer, including one that a stopped client keeps alive while it shuts down, or
a pane that is gone, is `pane_died`. If the daemon answers and the pane lives,
such as after a detach, the code is `observation_lost`; the polling path holds no
stream to lose.

## MCP transport

`StdioTransport` borrows caller IO streams and a live Async parent. `run`
starts owned reader/writer/request tasks; it cannot be restarted. Defaults
admit four active and 32 total requests, with 1 MiB frames and 4 MiB queued
request/output bytes. Request timeout defaults to 30 seconds, and write and
cleanup timeouts to half a second. The CLI selects its own five-second
request default.

The official SDK handles protocol discovery, envelopes and tool responses.
Notifications and requests retain bounded output ordering. Oversize frames,
invalid protocol, EOF and cancellation close or reject work according to
its delivery state. `send_response` and `send_notification` use the same
output accounting. Server-initiated `send_request` explicitly raises
`UnsupportedFeatureError`. Close retires owned tasks and restores the
SDK transport binding; it does not close caller streams or the scheduler.

## MCP CLI

`CLI.run` parses an argument array and borrows the server that `--socket` or
`--socket-name` names. With neither flag it borrows the one `Endpoint.new`
picks from the `environment:` argument, which is the process environment by
default. The two flags together are invalid, and a flag ignores the socket
variables. Without `--start-session` it never starts a daemon. With
`--start-session NAME` and no server answering at the endpoint, it starts one
with an empty configuration and a session named `NAME`, and stops that server
at exit unless `--keep` is given; a server that answers is borrowed as it is.
It owns protocol tasks/clients, uses the
caller's stdin/stdout/stderr, and keeps stdout protocol-only. Default tools
remain read-only; repeated `--enable-tool` opts into supported operations.
Help/version exit zero, invalid arguments exit two, execution failures exit
one, and interruption exits 130. The library entry point returns the integer
status; the installed executable exits with it.

## Workspace parsing

`Workspace.parse` is inert and requires format and base directory.
`Workspace.load` reads a regular bounded file and infers JSON/YAML from its
extension unless format is explicit. The tmuxp-style subset is version one.
The optional profile and version must appear together. Parsing rejects
unknown features, duplicate keys, YAML tags and aliases, and invalid types.

Defaults bound input/normalized bytes to 1 MiB, depth to 32, nodes to 10000,
strings to 64 KiB, windows to 128 and panes to 1024. Environment expansion is
off by default; opt-in `${NAME}` expansion uses only the supplied mapping.
Shell command text remains authored text. `to_h` returns the immutable
canonical document; it includes normalized paths/expanded values and can be
reloaded. Errors report a structural path without echoing private values.

The declared subset has effective version 1. Optional `profile` and `version`
must appear together as `libtmux-ruby.workspace` and `1`. The root accepts
`session_name`, a nonempty `windows` list, `options` and `window_options`. A
window accepts `window_name`, a nonempty `panes` list, `window_index`, `focus`,
`layout` and `options`. Window indexes are unique nonnegative integers;
unspecified indexes use the lowest available value starting at the declared
`base-index` or zero. A pane is a command string or a mapping with `focus`,
`split` and `size`. Split is `horizontal` or `vertical`. Size is a positive
cell count or `1%` through `99%`; neither applies to the initial pane, and
explicit sizes cannot accompany a final named layout.

Root, window and pane mappings accept `start_directory`, `environment`,
`shell_command` and `shell_command_before`. A relative session directory starts
from the file or parse base directory. A relative window or pane directory
starts from its parent's resolved directory, including paths beginning with
`./` or `../`. Each level inherits its base when it omits the directory.

A leading `~` or `~/` in `start_directory` uses the absolute `HOME` value in
the supplied environment mapping, including when `${NAME}` substitution is
off. Use `--env HOME=PATH` with the command. Named-user forms raise
`ConfigError`.

Environment maps merge from parent to child. Commands inherit unless
overridden, and before-commands append in parent-to-child order. Command
values accept a string or an array of strings.
At most one window and one pane per window can declare focus; each defaults to
the first. Layouts are `even-horizontal`, `even-vertical`, `main-horizontal`,
`main-vertical` and `tiled`. Unknown fields and unsupported features fail with
a `ConfigError` that identifies their configuration position.

Session options accept the booleans `status`, `mouse` and `renumber-windows`;
the nonnegative integers `base-index`, `history-limit` and `status-interval`;
and the enumerated `status-position` and `status-justify`. Window options
accept the booleans `automatic-rename`, `allow-rename`, `remain-on-exit`,
`synchronize-panes` and `aggressive-resize`; the nonnegative integers
`pane-base-index`, `main-pane-width` and `main-pane-height`; the text options
`window-status-format` and `window-status-current-format`; and the enumerated
`pane-border-status`. Option text remains tmux option text, including any
formats that tmux evaluates. `pane-base-index` cannot exceed 65535, and the
other numeric options accept integers through 2147483647.

YAML tags, anchors, aliases, duplicate keys, multiple documents and complex
mapping keys are rejected, and so are duplicate JSON keys. The corresponding
`max_*` parse and load keywords adjust the positive limits. Configuration files
must be regular files. With substitution on, a missing variable fails
validation. Shell command text and option values retain their authored text.
Parsing checks path syntax, and apply checks current accessibility.
Concurrent filesystem changes can still trigger tmux's cwd fallback.

## Workspace plans

`plan(snapshot: nil)` and `Plan.new` create immutable ordered steps without
tmux I/O. An optional snapshot adds binding/conflict preconditions but is
not a promise that future state will match. Steps retain explicit operation,
arguments, produced symbolic IDs and effect category. Plan/step accessors,
Data constructors, `members` and exports are local. Exports can contain
commands and normalized paths; inspection summarizes without printing them.
No planning method implicitly applies the plan.

A plan creates a new session. It does not reconcile, replace or remove a
preexisting workspace, and the first window and pane from each creation command
are reused.

## Workspace apply

`Plan#apply` explicitly authorizes authored configuration commands. It
requires an existing core server and defaults to a five-second total
deadline, `cancel: nil`, and `compensate: false`. It checks the binding,
session name and effective pane directories before executing the ordered
operations. The ledger records dispatch of shell commands.

Apply is synchronous and uses one monotonic timeout across its core operations.
Panes run `/bin/sh`, and explicit initial-pane environment overrides do not
modify the session environment. Window indexes, splits, options, layout and
focus follow the plan's order. Temporary local option overrides disable
renumbering and pane synchronization during setup, and the plan then restores
declared values or inheritance. Shell commands are sent as literal text
followed by Enter. Both insertion and Enter are dispatch effects, so embedded
newlines can execute during text insertion. Success proves that tmux accepted
the dispatch, not that a shell command finished or succeeded, and shell
commands can leave effects beyond tmux.

Session options precede subsequent window/pane creation. On tmux 3.3a–3.6,
the reused initial pane keeps the global history limit inherited at creation;
later panes use the configured session value. Tmux 3.7+ updates existing grids
when `history-limit` changes. Apply preserves global options and initial IDs.
For uniform history on those versions, configure the server's global value
before applying the workspace.

Creation receipts populate a ledger only with positively returned IDs.
Failure raises `ApplyError` carrying completed steps, known creations,
failed action and uncertainty. Opt-in compensation removes only positively
created objects, guarded against newly linked/joined borrowed members; an
unproven cleanup is refused. Compensation cannot undo shell effects or
unknown dispatched creations and has its own bounded cleanup allowance.

The cleanup allowance is 0.5 seconds. The default preserves partial state for
inspection. Applying or compensating does not close the supplied server
binding. Lost creation replies stay uncertain, and names are never used to
guess ownership. Diagnostics omit command payloads and paths.

## Workspace results

`ApplyResult` and its Effect values expose immutable known effects,
created references, failed step/action, cleanup errors and compensation
state. `success?` and `uncertain?` inspect that evidence locally. They do not
query tmux or refresh missing receipts. `ApplyError#result` retains the ledger
and `failure_class` identifies the wrapped failure class without exposing
its raw message. Explicit exports retain caller data; inspection is redacted.

An unavailable working directory raises `ApplyError` during
`check_directories`. Its `path` points to the affected pane by configuration
index, and its `expected` describes the directory requirement. The error
omits the filesystem path and carries an empty ledger with `delivery: :not_sent`.
JSON CLI failures include `error.path` and `error.expected` for this check.

## Workspace CLI

`CLI.run` implements validate, plan, load and standalone attach. Offline
validation and planning read configuration. `plan --live` acquires a
snapshot to add preconditions. Load borrows the server that `--socket` names,
or with no flag the one `Endpoint.new` picks from the `environment:` argument;
`--attach` borrows the terminal on stdin and stdout for the core attach operation.
`load --switch CLIENT` switches that explicit current native selector only
after apply succeeds. It preserves session environment and does not infer a
client from the caller's pane or terminal. It is mutually exclusive with
`--attach`; missing or invalid selector arguments fail before apply. A later
switch failure returns status three with the creation ledger and keeps the
created session. Library `Plan#apply` does not attach or switch clients.

Without a filename, discovery requires exactly one `.tmuxp.yaml`,
`.tmuxp.yml` or `.tmuxp.json` in the current directory. `load --attach` runs an
owned terminal client until you detach. It requires a valid `TERM` and the
same terminal on stdin and stdout, with at least one stream open for reading
and writing. A terminal failure keeps the session and apply ledger and
returns status three.

`attach --socket PATH SESSION_ID` resolves an exact numeric tmux session ID
such as `$1` on the specified server. It reads no configuration, applies no
plan, and borrows the caller's terminal until detach. Stdin and stdout must
refer to the same terminal, with at least one opened for reading and writing.
Missing or invalid arguments return status two. A missing session or a
terminal or connection failure returns status one.

The tmuxp forms `load first.yaml second.yaml --append` and `shell --yes`
return status two. Load one file at a time.

The CLI returns zero for success, two for usage or configuration errors, three
for partial or uncertain effects, one for failures before effects including
preflight conflicts, and 130
for interruption. Authored shell commands are authorized by load without a
second trust prompt. Output streams, the directory and the environment
(`TERM` and the socket variables) can be supplied to the library entry point.

## Errors

`LibTmux::Error` retains phase, delivery, process and structural context, plus
secondary cleanup diagnostics where available. `not_sent` means no dispatch;
`possibly_sent` preserves uncertainty; `observed` reports returned evidence.
Constructors/accessors are local. Raw `CommandError#result` can contain argv
or output even when a high-level message is sanitized.

Bindings reject stale/foreign targets, selections distinguish missing from
ambiguous matches, and schema/coverage/capability failures have separate
classes. Closing a block-owned resource preserves its original failure while
attaching supported cleanup diagnostics; a cleanup failure on a successful
path still raises. A failure is not evidence that server mutations rolled
back.

## Typed command coverage

Typed command coverage includes hierarchy creation and listing; rename, split,
resize, swap, join, break, respawn and layout operations; link operations;
options, hooks and environment; capture, send, paste, pipe and buffers; copy
commands; and display, source-file and wait-for. It does not establish complete
flag parity or every compatibility cell; consult the compatibility workflow
results. Executable recipes run against installed artifacts, and the
documentation gate renders YARD and the guides and checks local destinations
and fragments.

## Signature proof

`scripts/types` inventories exported classes/modules, including inherited
project methods and generated readers, and checks declaration presence,
constructor visibility, source locations and behavioral mappings. RBS
validation checks declaration consistency. Neither check infers all Ruby
implementation paths or proves semantic behavior.

The installed consumer executes selected calls against the shipped RBS with
RBS's runtime argument/block/return checker and concrete expected result
types. It prints the exact exercised method IDs per package. Array values are
checked without sampling; a deliberately wrong implementation return must be
rejected. Generic type variables and `untyped` declarations remain weaker
than concrete declarations. SDK objects have concrete consumer expectations,
while their shipped adapter signatures currently remain untyped.

The checker does not consume live Enumerators or monkeypatch frozen criteria
modules. It exercises observed paths, not every overload or exception path.
Checker-only dependencies are installed after each artifact's minimal
runtime import and executable recipes, so they cannot hide runtime dependency
omissions. Behavioral tests, real-tmux fixtures and the platform matrix remain
separate evidence.

## Owned terminal programs

`LibTmux.start_program(argv)` creates a private daemon. Pass `server:` or
call `server.start_program(argv)` to borrow an existing binding. Each program
owns one terminal in a new private session. Existing sessions and their
options keep their settings. The capabilities `program-owned` and
`program-argv` require tmux 3.7. The library checks the bound daemon before
it creates a pane or starts the application. The helper and Ruby installation
must be accessible to the daemon on the same machine. The helper reaches the
library through a UNIX-domain socket, and it ends the application together
with its own process group.

tmux 3.7 is the first release that looks for unread output on
[every pane](https://github.com/tmux/tmux/blob/3.7/window.c#L372-L384)
before it closes the terminal of one whose program has exited. Through 3.6b
tmux looks only at
[a pane with a pipe](https://github.com/tmux/tmux/blob/3.6b/window.c#L370-L384).
The requirement was set for a method that read such a pane.
[Issue 258](https://github.com/libtmux/libtmux-ruby/issues/258) tracks
whether the method that shipped qualifies on an earlier release.

`server.program_support` returns the bound daemon's identity, minimum
release and support decision in a frozen hash. It queries the binding
without running display hooks or acquiring a pane listing.

Pass an argv array of up to 256 KiB. No shell reads it (`program-argv`):
empty arguments, shell metacharacters, a final `;` and an argv of one element
reach the executable literally. Set `cwd:`, `environment:`, `width:` or
`height:` when launching. Geometry defaults to 80×24 and accepts 1–256
columns and 1–100 rows. `history_lines:` accepts 0–100 and defaults to 100.

The application starts with the environment tmux gives a new pane on that
daemon. Most of it comes from the daemon and not from the calling process. Two
parts come from the caller. tmux sets
[`PATH`](https://github.com/tmux/tmux/blob/3.8/spawn.c#L413-L424) from the
client that creates the pane, and the variables that the tmux option
`update-environment` names, such as `DISPLAY`, from the client that creates
the session. Any other variable that the caller sets after a borrowed daemon
started is absent.

`environment:` sets variables for this program, in place of the values that
tmux would give it. With a `PATH` there, the library also finds the executable
in that `PATH`. The values travel in a file that only the daemon's user can
read, and the supervisor deletes it before it starts the application. They do
not appear in the arguments or the environment of the library's own processes.

The application runs under a supervisor, which is a Ruby process that the
library starts in the pane. Ruby reads variables of its own when it starts,
such as `RUBYLIB`, `RUBYOPT` and `RUBY_BOX`. The library starts the
supervisor through `/usr/bin/env` without any variable whose name begins with
`RUBY`, and the application receives each of them unchanged, whether it comes
from the daemon, from `update-environment` or from `environment:`. Variables of
the system's loader, such as `LD_LIBRARY_PATH` and `LD_PRELOAD`, act on the
supervisor when they come from the daemon, because Ruby can need them to start.
From `environment:` they act on the application only.

The factory retires the temporary pane used to set retention before it
returns or yields the program handle.

Hooks set on a borrowed daemon run for the commands a program sends. Text
that a hook prints does not disturb a program, with two exceptions:
`after-show-options` makes the start raise `UnsupportedFeatureError`, and text
from `after-capture-pane` is part of the screen. A hook that fails makes tmux
report the command as failed, so the start raises `CommandError` and removes
what it created, also when the hook has made another pane active or the daemon
keeps the panes of ended processes. Only a failed `after-show-environment` hook
does not stop it.
A later call raises the same error although tmux did what it asked, such as
sending the text. A hook that opens a pane or a window in the
program's session keeps that session alive after the program closes. The
library leaves it there, because it did not create what the session then
holds.

Through tmux 3.7c, the tmux server itself ends when a client goes away while a
hook's `run-shell` runs a command that prints or fails. A start or another call
that is cancelled or reaches its deadline during such a hook has this effect,
and every session on that daemon is lost. tmux 3.8 keeps running.

A user's `after-kill-pane` hook does not have this effect. To remove a pane, the
library ends the supervisor, and tmux then removes the pane without that hook.
tmux keeps the pane when another client has turned `remain-on-exit` on for it,
when the daemon has that option on and the start failed early, or while a child
still writes to the terminal. The library then has tmux kill the pane in the
background, and no client of the library waits for the hook.

Use the block form for automatic cleanup. `run_program` returns the
completion result after closing its program. Startup, setup and completion
share the caller's timeout and cancellation token. Cancellation of an
owning run retires its resources. Each explicit `Program#wait` has a
separate deadline. Cancelling one waiter leaves the program and its other
waiters running.

The factories, `wait`, `screen`, `capture_screen`, `resize` and the three
send methods take `timeout:` in seconds, and it defaults to 5. `close` takes
none. In `run_program` that one deadline covers startup, the application's
whole run and the final capture: an application that runs longer raises
`DeadlineExceeded` and is retired. Pass a larger finite value, such as
`timeout: 3600`, for a longer run. `nil` and infinity raise `ArgumentError`.
A `Program#wait` whose deadline passes raises `DeadlineExceeded` and leaves
the program running, and the block form closes the program when that error
leaves the block. A waiter that is still running when `close` is called on
another thread or task raises `ClosedError`, unless its final capture
completes first and it returns the result. When the waiter's own token, Async
task or deadline ends it first, it raises what it would without the close.
Async uses the supplied scope or creates a scoped adapter for a core binding.
It shares the same program owner and releases its own adapter at close.

Each waiter uses one of the daemon binding's 32 request slots most of the time.
With more waiters than that, a surplus waiter can raise `CapacityError`, and so
can `close`. The handle stays open then, and `close` can be repeated.

The supervisor observes the application's exit code or signal and sends
it over a one-shot local socket. It then writes a private terminal title,
which tmux processes after the preceding output. Once `wait` has the exit and
sees that title, it captures the screen and returns a frozen result.
Successful waiters share that result. A result has `exit_status` or `signal`
and `nil` for the other. `signal` is the signal's number, such as 15 for
`SIGTERM`.

The title can come late, beside a child that writes without a pause, or stay
out of sight: a child that is still running or another client sets a title of
its own, or the terminal's output is suspended. `wait` then returns the exit
with the screen as it is. It does so one second after it first read the exit,
or sooner when its deadline is near. The application's last output can be
missing from that screen, so `screen_truncated?` is true.

`screen` captures the current terminal on demand. The capture combines
rendered stdout and stderr, wraps at terminal width and retains up to 64 KiB
of valid UTF-8 from the visible rows and configured history.
`program.capture_screen` returns a frozen capture with `text` and
`truncated?`. The flag is true when rows scrolled out of the configured
history or when the 64 KiB cap omitted bytes. A completed result exposes the
same evidence through `screen_truncated?`, which is also true when `wait` did
not see the title that follows the last output. A false flag does not prove that
the text is complete: terminal edits and alternate screens can remove earlier
text, and so can clearing the history. Rows that were lost before the history
was cleared, or before a resize joined wrapped rows, can go unreported. So do
rows below the cursor when the window gets lower, by `resize`, another client's
resize or a split: tmux removes those first and does not keep them.
Polling screens provides snapshots and has no lossless stream or replay.
The text is what tmux drew and not the bytes the application wrote. tmux
shows a byte that is not valid UTF-8 as U+FFFD, a row's trailing spaces are
dropped, and every row of the screen is returned, so a short output is
followed by empty lines.

`program-owned` promises a bounded amount of an application's output and
does not promise its end. tmux can close the terminal of a pane whose
program has exited before it has read the last output, on tmux 3.7 and 3.8
as well as before them. The library does not read such a pane: the
supervisor keeps the terminal open, and `wait` captures after tmux has read
the supervisor's title, or marks the result when it has not. In repeated runs on one Linux machine, on tmux 3.7
and on 3.8, three applications that exit right after writing each kept
their last line every time. That is a measurement and not a guarantee.
Output that a descendant writes after the application itself has exited is
not waited for: a background child that prints later is missing from the
result.

The application shares its process group with the supervisor, so a signal that
it sends to the whole group, as `kill 0` in a shell does, reaches both. The
supervisor ignores every signal that Ruby can catch and still reports the
application's own exit. `SIGKILL` ends the supervisor, and so do `SIGSEGV`,
`SIGBUS`, `SIGILL` and `SIGFPE`, which Ruby keeps for itself. `wait` raises
`OutcomeUnknown` when the supervisor has ended without a report.

When the application stops itself, the supervisor continues it, as tmux does for
the process of a plain pane. When it moves to a process group of its own, as
`timeout` does, the supervisor gives that group the terminal's foreground, so
the application can still read what is typed.

`send_text`, `send_keys` and `resize` operate on the live generation.

Each capture, input, resize and borrowed-pane retirement checks the
supervisor PID and launch token in the daemon command queue. Resize also
requires that the pane still belongs to its original window. A pane respawn
or daemon replacement invalidates the live handle, and a `wait` that is
running then raises `TargetNotFoundError`. So does
`respawn-pane -k -E` of tmux 3.8 and later, which leaves the pane without a
process: the handle neither reads nor removes that pane. Once the supervisor
has ended, tmux 3.8 removes the pane by itself. tmux 3.8b keeps it, and with
it the program's session on a borrowed daemon. If the daemon is gone
before the native client connects, the operation raises a
`TargetNotFoundError` with `delivery: :not_sent`. If a connected native
client loses the daemon before a reply, the error has `delivery: :possibly_sent`.
A failed explicit close can be retried on the same handle. Block exit also runs
cleanup. Use the owner in the process that launched it. After a Ruby fork,
call `close` on the inherited handle in the forked child to release its copies
of the sockets. A child that
keeps those descriptors open can delay detection of owner death.

The factory returns or yields the handle before the application starts.
When the supervisor cannot start the executable, `wait` raises
`TransportError` with `phase: :spawn` and `delivery: :not_sent`, and so does
`run_program`. The message names the system error, such as `Errno::ENOENT`
for a missing file or a missing interpreter on its `#!` line, or
`Errno::EACCES` for a path to a file without execute permission. The search of
a bare name in `PATH` skips such a file, so a name found only there reports
`Errno::ENOENT`. A file with execute permission in a format the kernel does not
recognize, such as a script without a `#!` line, starts all the same: Ruby
passes it to `/bin/sh`, and `wait` returns the result of that shell.

From tmux 3.7, tmux spends at most 100 milliseconds on one format. On a very busy
machine this can cut a reply, and the call then raises `ProtocolError`. A start
removes what it created first.

An external tmux move or resize can grow a pane beyond the program's
256-column or 100-row limit. Capture checks the geometry in the daemon
queue and raises `Program::ScreenGeometryError` before reading the screen.
Input and retirement remain available. Restore the pane size in tmux to
retry a capture or retrieve the observed completion with `wait`.

Closing the program releases its private socket, and so does the death of the
owner process. The supervisor then observes EOF and kills the application,
also when the application moved to a process group or session of its own. It
kills its own process group too, including children that ignore hangup. A
child of the application that moved to another group or session is out of
reach and can outlive this cleanup, and so can an application that changed to
a user the daemon's user cannot signal. The application runs with the daemon
user's filesystem, network and process privileges. The helper consumes and
removes its private launch files before running argv. Once setup completes a
dedicated daemon exits when its last session closes. A forced owner exit can
leave its private directory and socket pathname on disk after the daemon
exits.

On a borrowed daemon, another client or a hook can copy a program's output to a
command with `pipe-pane`. After `wait` has returned the result, `close` leaves
the pane open until that command has read all output, for at most 30 seconds.
`run_program` also stops waiting for it at its own deadline, and then returns
the result. The rest of the output is lost to the command after that, and so is
what it has not read when a program is closed before its result is known.

For recovery records, start the server explicitly and pass it to
`start_program`. Record `server.endpoint.socket_path` and the result of
`server.display('#{pid} #{start_time}').text` while the program runs.
After an interrupted launch, query that socket with
`tmux -N -S "$socket" display-message -p '#{pid} #{start_time}'` and
compare the identity before retiring a surviving dedicated daemon.
Once the recorded daemon has exited, remove its private directory.
On a shared daemon, check the specific program session and pane.

Run a sample migration command and report the failure from its retained
screen.

<!-- example: owned_program/main -->
```ruby
require "libtmux"
require "rbconfig"

command = [
  RbConfig.ruby, "-e", "warn ARGV.fetch(0); exit 7",
  "Migration stopped: café table missing"
]

result = LibTmux.run_program(command)
diagnostic = result.screen.lines(chomp: true).find do |line|
  line.start_with?("Migration stopped:")
end
raise "Expected a migration failure with a diagnostic" unless
  result.exit_status == 7 && diagnostic

puts "Exit #{result.exit_status}. #{diagnostic}"
```
<!-- /example -->

It prints:

```text
Exit 7. Migration stopped: café table missing
```


Send a line to an application on an existing server and check its own reply.

<!-- example: owned_program_input/main -->
```ruby
require "libtmux"
require "rbconfig"

command = [RbConfig.ruby, "-e", 'puts "Received: " + STDIN.readline.chomp']
LibTmux::Server.start do |server|
  server.start_program(command) do |program|
    program.send_text("café")
    program.send_keys("Enter")
    result = program.wait
    reply = result.screen.lines(chomp: true).find { |line| line == "Received: café" }
    raise "Missing confirmation from the program" unless reply && result.exit_status == 0
    puts reply
  end
end
```
<!-- /example -->

The program prints `Received: café`.
