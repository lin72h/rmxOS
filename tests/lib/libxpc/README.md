# Asynchronous libxpc receive regressions

The Zig ATF program uses actual libxpc connections, Mach messages and dispatch
sources. Test-only C code projects private fields and bridges Blocks to Zig
callbacks. `XPC_CONSUMER_FIXTURE` builds these projections; ordinary builds omit
them. Hooks default to inactive, including when PID 1 loads the fixture library.

- `stale_readiness`: pause the real source handler, drain its queued message with
  another receiver, then resume. Observe whether receive returns within 300 ms,
  its timeout option and result. A next/rescue message bounds a blocking base and
  checks subsequent delivery exactly once.
- `failed_receive`: receive a valid wire buffer but inject `MACH_RCV_INTERRUPTED`,
  releasing the injected copied reply right. Observe the pipe result, unpack
  attempts and parsed-object deliveries; then check the next valid message.
- `local_port_gone`: pause a copied source handler, close its actual local receive
  right, then resume. The native invalid-name result remains real. Zeroing the
  failed receive buffer keeps the faulty base's speculative parse bounded.
  The existing send/dead-name uref reserves the name until owned cancellation;
  no unrelated allocation can reuse it during the controlled window.
  No EOF or automatic close notification is claimed.
- `remote_pending`: send two real requests and drain them without replies, then
  destroy the remote receive right. Observe each reply handler's identity,
  invocation count and error, plus the connection's cancellation state.
- `cancel_inflight`: hold an actual source-cancel callback, repeat cancellation
  and drop the initial connection reference. Pending calls complete once; owned
  ports stay present until the held callback returns, then release once.

Every case observes owned port release attempts, finalization and the actual
remaining fixture send/dead-name uref. The local name must be invalid after
completion. A serial-queue fence ensures callback observations are complete.
The Elixir self-check validator checks exact fact count/order, inputs, terminal
ATF status and false-green controls. Baseline expectations are source-derived
negative controls until a contained run records them.
# Object-model contract cases (op-211)

`object_model.zig` uses the public C XPC API. Build its ATF executable with
the existing `XPC_CONSUMER_FIXTURE=yes` library; `coordination.c` adds only an
atomic read-only reference-count projection. Ordinary installed libraries need
not export that observation. macOS omits reference-count checks and tests only
publicly observable behavior. `decode_lifetime.zig` is rmxOS-only and injects a
valid private nvlist message through the existing receive seam; it runs the
real pipe decoder, not a replacement. Its allocator check flushes the thread
cache, refreshes the jemalloc statistics epoch and compares live allocated
bytes after warmup, not RSS. No new wire protocol is introduced.

Both new programs are intentionally red at `f108926b`. Do not mark their ATF
cases as expected failures: later ownership fixes must make them pass.
The host runner isolates each case in its own process with allocator junking.
It suppresses Mach/dispatch process initialization using the existing host
registration shim; object functions and decode use the real library code.
These checks do not prove transport or connection behavior. The cases that
also send their object (`booleanConstants` and op-128's others) go through an
anonymous listener in the same process and need Mach.

For explorer2 on macOS 27, use the same `object_model.zig`, Zig 0.16 and the
installed SDK (never copy SDK headers into the source tree):

```zsh
SDK=$(xcrun --sdk macosx --show-sdk-path)
sw_vers
xcrun --sdk macosx --show-sdk-version
zig version
zig test object_model.zig -lc --sysroot "$SDK" \
  -I"$SDK/usr/include" -L"$SDK/usr/lib" -lSystem
```

Use `--test-filter retainedChild` (or another test name) to isolate a case.
No ATF installation or rmxOS fixture/library is required in this form.
`OS_OBJECT_USE_OBJC=0` is set inside the import: C ownership, no ARC. The
three public constant backing symbols are declared by address only because
Zig cannot import an extern variable of incomplete C struct type; no private
object layout is imported. `xpc_copy` and fd functions are resolved by their
public names so a declared-only rmxOS function becomes a test failure rather
than preventing all other cases from linking.

Three names carry `ORACLE_REQUIRED`:
`stringBufferIndependence`, `floatingEquality` and `resourceCopies`. Record the
normal assertion outcomes and the `ORACLE` floating/resource observations.
Signed-zero and NaN equality are observations, not guessed expectations. No
numeric hash value is compared across platforms; only equal-hash implication.
The staged macOS 27 header explicitly permits NULL dictionary-create values
(`xpc.h:1921-1924`), overriding op-213's contrary proposed interpretation.

`raw_drop_test` covers `XPC_PIPE_RECEIVE_MIG_ONLY`, including send rights,
native descriptor pipe-writer lifetime, OOL memory and OOL port arrays; a MIG
request/reply follows a non-MIG message on the same port set. Its heap case
uses jemalloc `stats.allocated`, like `repeatedDecodeHeap`, and the real receive
seam with valid nvlist bytes on hosts without Mach. Set `OP233_REAL_MACH=1`
in a Mach guest to additionally repeat the resource-bearing drops 1,024 times.
`fixture/` builds the `XPC_CONSUMER_FIXTURE` library and installs that test-only
library under `/usr/tests/lib/libxpc/lib` (`XPC_TEST_RPATH`); `XPC_SO` names
another build of it instead. The system library
and PID 1 do not need the fixture. `launchd_flood.zig` is the guest workload:
load/unload a job, send 10,000 XPC messages to the bootstrap port, compare PID 1
RSS via `ps`, and use `launchctl list` as a final MIG barrier.
The fixture DSO must use the distinct SONAME `libxpc_fixture.so.5`, and test
binaries must name that dependency explicitly. Reusing the system library's
SONAME can select an already-loaded system `libxpc` before RUNPATH is used.

# Connection contracts (op-246)

`stage_a.zig` also holds the stage A connection cases. Listeners check in
with PID 1 launchd and clients look the name up through it; each case uses
its own name, `org.rmxos.op246.<case>.<pid>`, runs as a launchd job that
declares it (`job.zig`, op-144), and runs as root under the guest batch. Handlers are Blocks ABI literals built in Zig, so a handler can
retain the connection it serves the way a capturing Swift closure does.

- `tokenFields` re-executes the program as a client. The client looks the
  name up as root and then drops to the `tests` user (977:977) before it
  sends: launchd sends a non-root anonymous caller to a per-user bootstrap
  (`sbin/launchd/core.c:9293`). The kernel stamps the audit token at send.
- `retentionCheckInFails` has a job that declares
  `org.rmxos.logd.retention` hold it, loads another
  job running logd-retention, and reads the job's `LastExitStatus` from
  `launchctl list <label>`.
- The base programs under `/usr/tests/op246-base/` bind the 8e9c9656
  fixture libxpc and the parent image's `libbsm.so.3` through their run path,
  and `retentionCheckInFails` runs the parent image's logd-retention there.

These cases need Mach and launchd; they run in the guest only.

op-257 adds `cancelNotifiesPeerChild`: the client of `cancelNotifiesPeer` runs
in a child process, cancels, keeps its reference and stays alive while the
server's peer must be told. The in-process cases stay in one process: macOS
supports both ends in one task. In the burst cases the server does not reply
to the burst request; rmxOS `xpc_dictionary_create_reply` answers any wire
message that carries an ID.

`bsm_header_test` includes only `<bsm/libbsm.h>` and calls the audit-token
field accessors: it builds only where the header declares them with
`audit_token_t` visible.

op-260 adds `noStderr` beside `noStdout`: a client and server exchange ten
messages with standard error on a pipe, and the pipe must stay empty. libxpc's
`debugf` trace exists only in builds that define `XPC_DEBUG`.
# Pack release (op-780)

`pack_release.zig` links the product `libxpc.so.5` by its soname with no run
path, so `LD_LIBRARY_PATH` selects the library under test. `heapAfterSends`
sends one dictionary (data, a nested dictionary and an array) 1,000 times on an
in-process connection and bounds the live heap (jemalloc `stats.allocated`
after an epoch refresh) at 1 MiB over the warmed start.
`descriptorsAfterRefusedSends` sends a dictionary holding an `xpc_fd_create`
value 100 times. Until op-844 each pack was refused; since op-844 a file goes
as a port descriptor, so each send arrives, carrying an fd object, and once
every received dictionary is released the open descriptors other than port
names (the sender's and the receiver's, in one process) are as they were. The
case keeps its name, and so its plan row.

# The listener's reference on a new peer (op-780)

`peer_reference.zig` links the consumer fixture, whose `op780_after_handler`
hook the listener calls after its handler returns with a new peer and before
its last read of that peer. `listenerHoldsNewPeer`: the handler gives the peer
a finalizer and cancels it; the hook waits up to 1 s for the finalizer, which
must not run before the listener's last read and must run once after it.

# Messages up to 1 MiB (op-780)

`large_message.zig` links the product `libxpc.so.5` by its soname with no run
path. libxpc's cap, `XPC_MAX_MESSAGE` (1 MiB), is the largest `msgh_size` it
sends or reads; an ordinary message has 40 bytes before its packed nvlist, a
request 56. Each case learns a dictionary's packed size from the wire, from a
listener that is never resumed.

- `sizeThreshold`: replies of 8000, 8100 and 8200 packed bytes arrive, bytes
  compared.
- `largeReply`, `largeRequest`: 64 KiB of data each way, bytes compared.
- `capBoundary`: the largest ordinary message and the largest request arrive;
  one byte more is refused at the sender (the client is interrupted), and a
  small message on the same connection arrives afterwards.
- `oversizeDropped`: a message of the cap plus 4 bytes (the smallest over the
  cap the kernel takes), built with `mach_msg`, then an ordinary one, both
  queued before the listener is resumed; the ordinary one arrives within 1 s.
- `oversizeReplyDropped`: the case answers a request on its send-once right
  with a message of the cap plus 4 bytes; the call completes once with an error
  within 1 s, and its reply port goes.

`receive_pending_test:sizes` checks the sender's `EMSGSIZE` itself, through
the fixture's `op500_pipe_send`, one byte over the cap.

# Endpoints in messages (op-796)

`endpoint_message.zig` links the product `libxpc.so.5` by its soname with no
run path. An endpoint value in a dictionary, at any depth, travels as a port
descriptor with a copy of its send right, after a request's send-once reply
right, and the packed list holds its index among the endpoint descriptors;
the receiver's endpoint object owns the right it received. In one task a send
right shares its port's name, so the in-process cases count references on the
target listener's own name (`mach_port_get_refs`); in another task a received
endpoint's name is read from its description, `(endpoint) <name>`.

- `endpointInReply` (`container`'s shape): a job holds an anonymous
  and a named listener and answers on the named one with an endpoint of the
  anonymous one. The parent connects from the endpoint after the reply has
  gone and makes three request-and-reply exchanges, the first held while the
  other two complete; the child reads each audit token. When the child exits,
  the connection's last event is `XPC_ERROR_CONNECTION_INVALID` and no dead
  name for the endpoint remains once the endpoint is released.
- `endpointInMessage`: an endpoint at `list[0].ep` (a dictionary in an array
  in the dictionary) in an ordinary message; the server connects from it and
  one message reaches the target. Then the wire as built: an ordinary message
  and a request read from a listener that is never resumed, and the server's
  reply to a request the case sends itself, read from a port of its own.
- `endpointReleasedBeforeUse`: the reply handler connects from the reply's
  endpoint and lets it go; one exchange follows.
- `secondEndpoint`: two endpoints of one listener from two replies, two
  clients; destroying one endpoint and cancelling its client leaves the
  listener and the other client working.
- `endpointNames`: 20 round trips, each carrying an endpoint out and back;
  the send rights on the target's name return to where they started.
- `endpointCapRefused`: 64 endpoints (the cap) arrive, 65 are refused at the
  sender (logged, the client interrupted) and a small message follows; a
  request with 64 endpoints is answered.

# The decoder's refusals and a reply's lost right (op-813, op-823)

The raw cases send their own messages to a listener's port from a reply port
R of their own (`sendRaw`, `sendRawSlot`: xpc_pipe_send_msg's layout), then a
valid message, and check that the server's descriptors and R's references
come back to where they started.

- `replyEndpointRefused`: a reply whose endpoint the kernel refuses at body
  copyin has lost its send-once right; the program's own `mach_msg_send` is
  the hook that puts a sentinel on the freed name, which the sender must not
  release again.
- `fileInEndpointSlot`: a pipe's descriptor in an endpoint's slot refuses
  the message, the file is closed once, and the next message arrives.
- `endpointIndexOutOfRange`, `endpointIndexTwice`, `endpointsOverCapReceived`:
  the decoder's other refusals, each followed by a message that arrives.
- `fileInSendOnceSlot` (op-823): a pipe's descriptor in a request's
  send-once slot (MAKE_SEND_ONCE on a file) refuses the request, the file is
  closed once, and the next request arrives.

# File descriptor values in messages (op-844)

An fd value in a dictionary or an array, at any depth, goes as one more port
descriptor after the endpoints' (COPY_SEND: the kernel copies the file), and
the list holds its index among the message's file descriptors. The receiver
makes each file close-on-exec and gives it to an fd object. The cases look up
`xpc_dictionary_set_fd`, `xpc_dictionary_dup_fd`, `xpc_array_set_fd` and
`xpc_array_dup_fd` with `dlsym`; on the base library an fd value is an
`xpc_fd_create` object, and the base's packer refuses the message. Each case
compares its descriptors other than port names from after one plain exchange
to after its objects are released.

- `fdInMessage`: a pipe's write end, with data beside it, goes to a
  child, a job, that holds no end of the pipe; the child writes one byte through its
  `xpc_dictionary_dup_fd`, and the parent reads it. The child's received
  copy is close-on-exec.
- `threeFdsWithData`: three descriptors under three keys, with data and an
  endpoint beside them, on a connection made from an endpoint; a byte written
  through each arrives on its own pipe.
- `fdInArray`: `xpc_array_set_fd` and `xpc_array_dup_fd` in the sender's
  array, and with the array inside a dictionary at the server.
- `fdInReply`: a reply from `xpc_dictionary_create_reply` carries the
  server's own pipe's write end back to the requester.

## op-856

- `fdInRequest`: a request made with a reply expected carries a pipe's write
  end (the send-once reply right first, then the file) to `fdInMessage`'s
  child, which writes one byte through its `xpc_dictionary_dup_fd`,
  closes its copy and replies with a plain value. Each side's descriptors
  other than port names are back where they started.
- `fdAfterInterruptedSend`: a never-resumed listener's port holds five plain
  messages (its queue limit), so a client's send of a dictionary holding a
  pipe's write end waits in the kernel on libxpc's send-queue thread. The
  case picks that thread (the one newly in the Mach wait, `thread_block`),
  sends it `SIGUSR1`, which it handles, and then reads the port. The
  dictionary arrives once, a byte written through its received file reaches
  the pipe, and the sender's descriptor count equals its count before the
  message was built. On a library that sends the message given back as it
  came (libmach's resend for `mach_msg_send`), the count fact is there to
  show a descriptor the kernel made for the message and left open.

# Values that arrive (op-144)

- `object_model_test:uuidArrives`: UUIDs in a dictionary and in an array.
- `decode_lifetime_test:uuidLengthRefused`: a list whose UUID has 0, 1, 8, 15,
  17 or 32 bytes is refused, and the same process reads one of 16.
- `object_model_test:nullArrives`: a null in a dictionary with a value beside
  it, and `[1, null, 3]` with its three elements in their places.

`dateFromCurrent`, `dataGetBytes` and `arrayGetData` call three functions that
had no body, or wrote through a NULL length, until op-144.

`equalAndHash` compares every pair of a table of objects, each with itself
too: equal and with one hash inside a group, unequal and with two outside it.
The groups are macOS 27.3.1's answers. A received dictionary equals the one
sent: the message number libxpc keeps in it is no part of its value.
`valueEquality` and `floatingEquality` pass since op-144.

# A listener's name is declared (op-144)

`xpc_connection_create_mach_service` with the listener flag checks in only a
name that the process's launchd job lists under `MachServices`.
`reply_right_test:undeclaredListenerInvalid`: a listener on any other name gets
one INVALID, and so does a client of that name.

`job.zig` runs a case's server as such a job (`start`), or the whole case when
it looks at both ends in one process (`runCase`): the case then has the job's
result, and prints what the job wrote.

# Lists that libxpc cannot use (op-171)

`decode_lifetime_test:malformedListRefused` writes lists byte by byte that no
libxpc sends: a nested list whose header cannot be read, a key twice in one
list, a nested list whose own type is not its pair's, 129 lists inside one
another, the types `NV_TYPE_NUMBER`, `NV_TYPE_PTR` and `NV_TYPE_NVLIST`, a null
with bytes behind it. Each is refused with `EINVAL` and no object, leaves
nothing on the heap, and the same process reads the next list, which has 128
lists inside one another, the most there are. Its last part sends such a list
(op-182): a client's request to a service in a job, in which the program's own
`mach_msg_send` spells a key like the one before it. That request gets
INTERRUPTED, and the next one is answered at the same peer.

# What a program can build, it can send, or it is told (op-171)

In `object_model_test`:

- `deepNesting`: 8 and 128 levels of dictionaries and arrays, with a UUID and a
  null in the innermost, are equal on arrival; 129 are refused. The case also
  prints how much of a dispatch worker's stack 128 levels take, and fails when
  less than half of it is left.
- `emptyKey`: the key `""` arrives, at the top and in a nested dictionary.
- `unsendableValue`: `[1, connection, 3]`, an error, and a key of 2048 bytes.
  The whole message is refused, as one over a cap: one line in the log says
  why, the client gets one INTERRUPTED, and its next message arrives. Before,
  the connection was left out and `[1, 3]` arrived.

# Conversations: a client that loses its peer (op-171)

A client numbers its conversations with a service or a listener, from 1, and
each message carries the number that was current when the program sent it. The
first message of a conversation says so, and it alone makes a peer. When the
peer is lost the conversation is over: the handler gets one
`XPC_ERROR_CONNECTION_INTERRUPTED` and so does each request that waits. The next
one begins when the program learns of that, in its event handler or in the reply
handler of a request that the loss ended. What was sent before is lost with the
peer, wherever it is by then: the client does not send it, the listener drops
it. A sign of a loss counts only for the conversation it is about, so each loss
is told once.

In `reply_right_test`, with a listener in the case's process unless it says
job, and measured on macOS unless it says ours:

- `peerTurnedAway`, `peerTurnedAwayRequest`, `sendAfterInterrupted` (also a
  job): the listener's handler cancels the new peer; the next message makes
  another one.
- `peerCancelledAfterAnswer`: a cancel after an answer. Before it the case sends
  the client's port a message with the kernel notification's ID: nothing
  happens, since only the kernel's own counts.
- `peerCancelledMessageKept`: the server still holds the request it received.
- `messagesBehindCancelledPeer`, `backlogLostWithPeer`: messages and requests are
  queued at the listener, or at the client behind a full port, at the cancel.
- `sendAfterPeerCancelled`: a message and a request sent after the cancel, before
  the client is told. Neither makes a peer.
- `cancelBeforeLookup` (`xpc_receive_test`): the cancel comes when the listener
  has received a message and not yet looked up its peer.
- `portChangedIsNoEnd` (`xpc_receive_test`): every second receive returns
  `MACH_RCV_PORT_CHANGED`, as one does when dispatch moves the port into its set
  or out of it meanwhile. Each request is answered and nobody is told of an end
  (ours).
- `burstAcrossCancel`: the second peer's messages begin with the one that is
  sent when the client's event handler starts, give or take two.
- `refusedSendNewPeer`: a message over the cap, then a small one. The first peer
  gets INVALID, a second one the small message (ours).
- `lateGone`: word of an old conversation is no news of the next one (ours).
- `cancelWhileClientSends` (also a job): a thread of the client sends without a
  pause. One INTERRUPTED within 2 s.
- `serverExits`, `serviceEndsWithWaiting` (jobs): the service's process exits, or
  is killed, idle or with messages waiting. Those are lost; the next process gets
  what the client sends after it was told, and nothing else.
- `serviceEndsUnserved` (job): the process ends before a peer was made, with its
  queue held or its listener never activated. The next process gets everything,
  at one peer, and the client is told nothing.
- `replyThenKilled` (job): a reply that was sent comes before the event.
- `resendFromReplyHandler`, `requestRetriedOnce` (jobs): the reply handler sends
  the request again, after an exit and after SIGKILL. The next process answers
  it, every time.
- `waitingRequestsRetried` (job, ours): the same with three requests that wait.
- `requestReleasedByLiveServer` (job): the server releases one request of three
  that wait, or a reply made from it that it never sent. That one gets
  INTERRUPTED, the others their answers, the client no event, and the next
  request goes to the same peer.
- `anonymousServerExits`: a client of an endpoint gets INVALID as its last event
  when the listener is gone, without a send (ours; on macOS it waits for one).
- `receivedDictionarySentOn`: a received dictionary is a server's first message
  to another listener; the number in it is not used.
- `olderClient`, `olderListener` (jobs): one side uses the library of
  `/usr/tests/lib/libxpc/op144`, from before conversations. A request that is
  released unanswered interrupts itself alone there too. Skipped without it.

A cancelled peer tells its client itself, as the last thing on its own send
queue (`XPC_PIPE_PEER_GONE_ID`):

- `sentBeforeCancelArrives`: ten messages, a reply and the cancel in one handler.
  All eleven arrive, and then the event.
- `peerSendsWhileCancelled`: one thread sends on the peer while another cancels
  it. One event, and no message after it.
- `cancelWhileListenerHeld`: the listener's queue is held with a message on its
  port. The client is told meanwhile (ours).
- `cancelOnFullPort`: the client's port has no room at the cancel (ours).

A new peer introduces itself to a client in another process
(`XPC_PIPE_PEER_HERE_ID`), which then watches the peer's port:

- `serverKilledWithQueue` (job): SIGKILL while a message is queued and the client
  has had no word from the server. It is told within a second.

A process that lives says so when it releases a numbered request unanswered: a
note on the request's send-once right (`XPC_PIPE_UNANSWERED_ID`), whether the
program released the request or an unsent reply to it, the reply could not be
sent, or libxpc refused the request. So the kernel's own notice on that right
means that the process ended, and with it the conversation, when the peer has
introduced itself. The request is then completed as part of the loss, and what
its handler sends is the next conversation's (op-182).

- `namedListenerCancelled` (jobs): a cancelled listener ends its peers. Each peer
  and the listener get INVALID, the client one INTERRUPTED. Its next request
  waits, without an error, until the process ends and the next one serves it.

Known bounds:

- (a) The process is killed right after it took a conversation's first message,
  before its introduction is on the client's port, and another message of that
  conversation is queued: the client is told when the next process takes that
  one.
- (b) The peer's word that it is gone goes behind everything the peer still has
  to send. A send barrier whose block cannot run holds it back, and so does a
  send that waits for room on the client's full port. The word itself waits for
  room too: without limit for a client in the same process, and for
  `XPC_PART_TIMEOUT_MS` for another process that nothing of this peer has
  reached.
- (c) A server that releases a request and ends at once: the client has the note
  before any sign of the end, so a retry from that reply handler can still belong
  to the old conversation, and then gets INTERRUPTED as well. So it can after a
  process whose introduction did not arrive (an older library's, or the client's
  port was full).
- A request that a living server drops because it cancelled the peer: the client
  can have the request's INTERRUPTED before the peer's word. A retry from that
  reply handler can then still belong to the old conversation, and gets
  INTERRUPTED as well.
- A request that the kernel releases in a server that lives ends the
  conversation: one INTERRUPTED, and the next message makes a new peer. There
  are four causes: the request is over the cap; there is no memory for its
  buffer; its reply carries a right that the kernel refuses; the server has no
  free descriptor for the request's right.
- (d) An older listener does not know the numbers: a message sent before the
  client is told can make a new peer there.
- launchd starts a job for messages that the new process then drops. macOS does
  not start it before the client sends again.

A case that reads a client's messages from the port itself, without a libxpc
peer, plays the peer's part: it keeps the message's header right for as long as
the client is to think that its peer is there.

# xpc_main (op-144)

`xpc_main()` serves the one name that its launchd job lists under
`MachServices`. In `reply_right_test`, whose own program is the service:

- `mainFromShell`: started by a shell, it writes one line and aborts.
- `mainWithoutOneName`: so it does in a job without a name, and with two.
- `mainAsJob`: two connections of one client and one of a second process are
  answered; one that the handler cancels is interrupted; a block the handler
  sends to the main queue runs there, and the handler itself does not. The fifth
  connection gets two requests at once and is activated 200 ms after the
  handler returned: both are answered.

# The send barrier, continued (op-144)

In `endpoint_listener_test`, after op-128's `barrierOrder`,
`barrierBeforeActivation` and `barrierCancelled`:

- `barrierNested`: a barrier's block issues a second barrier, cancels the
  connection and releases its last reference. Each block runs once, in order, on
  the target queue; the finalizer runs once, after the second.
- `barrierTargetChanged`: the target queue changes while the first block is held;
  the second block runs on the new queue.
- `barrierFromTargetQueue`: a block on the client's serial target queue issues a
  barrier, sends a message and a request, and keeps the queue. Nothing arrives and
  the barrier's block does not run until the queue is free. Without the barrier
  both arrive while it is held.

# A received dictionary (op-144)

`reply_right_test:receivedDictionaryCount`: the count, and what
`xpc_dictionary_apply` shows, are those of what was sent: for a received
dictionary, a new reply (none), that reply when it arrives, a received dictionary
sent on inside another, and a reply that nothing was put into. libxpc kept its message's number there under a
key of its own; that is now a field of the object.
