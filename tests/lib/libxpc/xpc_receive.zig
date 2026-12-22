// SPDX-License-Identifier: BSD-2-Clause
// Runtime facts and controlled interleavings for the real libxpc consumer.
const std = @import("std");
const c = @cImport({
    @cInclude("atf-c.h");
    @cInclude("mach/mach.h");
    @cInclude("stdio.h");
    @cInclude("semaphore.h");
    @cInclude("time.h");
    @cInclude("unistd.h");
});
const O = ?*anyopaque;
const Handler = *const fn (O, O) callconv(.c) void;
extern fn xpc_connection_create(?[*:0]const u8, O) O;
extern fn xpc_connection_create_mach_service([*:0]const u8, O, u64) O;
extern fn xpc_connection_resume(O) void;
extern fn xpc_connection_suspend(O) void;
extern fn dispatch_suspend(O) void;
extern fn dispatch_resume(O) void;
extern fn xpc_connection_cancel(O) void;
extern fn xpc_connection_set_context(O, O) void;
extern fn xpc_connection_set_finalizer_f(O, *const fn (O) callconv(.c) void) void;
extern fn xpc_release(O) void;
extern fn xpc_dictionary_create(O, O, usize) O;
extern fn xpc_dictionary_create_reply(O) O;
extern fn xpc_dictionary_set_uint64(O, [*:0]const u8, u64) void;
extern fn xpc_dictionary_get_uint64(O, [*:0]const u8) u64;
extern var _xpc_error_connection_invalid: u8;
extern var _xpc_error_connection_interrupted: u8;
extern fn dispatch_queue_create([*:0]const u8, O) O;
extern fn dispatch_sync_f(O, O, *const fn (O) callconv(.c) void) void;
extern fn dispatch_release(O) void;
extern fn op500_event_handler(O, O, Handler) void;
extern fn op500_reply(O, O, O, O, Handler) void;
extern fn op500_local(O) u32;
extern fn op500_remote(O, u32) void;
extern fn op500_cancel_count(O) u32;
extern fn op500_cancelled(O) u32;
extern fn op500_send_queue(O) O;
extern fn op500_recv_queue(O) O;
extern fn op502_interrupted(O) u32;
extern fn op502_peer(O) void;
extern fn xpc_connection_send_message(O, O) void;
extern fn xpc_retain(O) O;
extern fn xpc_connection_create_from_endpoint(O) O;
extern fn xpc_endpoint_create(O) O;
extern fn op751_ordinary(O) void;
extern fn op500_pipe_send(O, u32, u32, u64) c_int;
const Hooks = extern struct {
    before_handler: *const fn (O) callconv(.c) void,
    after_receive: *const fn (O, c_int) callconv(.c) void,
    receive: *const fn (*c.mach_msg_header_t, c_int, u32, u32, u32, u32, u32) callconv(.c) c_int,
    unpack: *const fn (O, usize) callconv(.c) void,
    source_cancelled: *const fn (O) callconv(.c) void,
    port_release: *const fn (O, u32, u32) callconv(.c) void,
    pending_free: *const fn (O) callconv(.c) void,
    lookup: ?*const fn (u32, [*:0]const u8, *u32) callconv(.c) c_int = null,
};
extern fn op500_install(*const Hooks) void;
const Slot = struct { calls: u64 = 0, invalid: u64 = 0, interrupted: u64 = 0 };
var slots: [2]Slot = @splat(.{});
var conn: O = null;
var local: u32 = 0;
var remote: u32 = 0;
var mode: u32 = 0;
var paused: u32 = 0;
var cancel_paused: u32 = 0;
var injected: u32 = 0;
var entered: c.sem_t = undefined;
var gate: c.sem_t = undefined;
var after: c.sem_t = undefined;
var event_done: c.sem_t = undefined;
var reply_done: c.sem_t = undefined;
var finished: c.sem_t = undefined;
var cancel_entered: c.sem_t = undefined;
var cancel_gate: c.sem_t = undefined;
var receives: u64 = 0;
var first_result: u32 = 0;
var first_options: u32 = 0;
var native_result: u32 = 0;
var parses: u64 = 0;
var events: u64 = 0;
var valid: u64 = 0;
var invalid: u64 = 0;
var interrupted: u64 = 0;
var values: u64 = 0;
var local_releases: u64 = 0;
var remote_releases: u64 = 0;
var finalizers: u64 = 0;
var source_completions: u64 = 0;
var pending_frees: u64 = 0;
var observation_mismatch = false;
var lookup_port: u32 = 0;
var lookup_calls: u64 = 0;
var retired_releases: u64 = 0;
var reply_values: u64 = 0;
var retired_done: c.sem_t = undefined;
var named_remote = false;
fn lookup(_: u32, name: [*:0]const u8, out: *u32) callconv(.c) c_int {
    if (!std.mem.eql(u8, std.mem.span(name), "op502.fixture.service")) return 1102;
    add(&lookup_calls);
    if (lookup_port == 0) return 1102;
    const kr = c.mach_port_mod_refs(c.mach_task_self(), lookup_port, c.MACH_PORT_RIGHT_SEND, 1);
    if (kr == 0) out.* = lookup_port;
    return kr;
}
fn get(v: *u64) u64 {
    return @atomicLoad(u64, v, .seq_cst);
}
fn add(v: *u64) void {
    _ = @atomicRmw(u64, v, .Add, 1, .seq_cst);
}
fn wait(s: *c.sem_t, ms: u64) bool {
    var t: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_REALTIME, &t);
    const ns: u64 = @as(u64, @intCast(t.tv_nsec)) + ms * 1_000_000;
    t.tv_sec += @intCast(ns / 1_000_000_000);
    t.tv_nsec = @intCast(ns % 1_000_000_000);
    return c.sem_timedwait(s, &t) == 0;
}
fn need(ok: bool, what: [*:0]const u8) void {
    if (!ok) c.atf_tc_fail("fixture setup: %s", what);
}
fn noop(_: O) callconv(.c) void {}
fn fence(q: O) void {
    // A first fence may precede delivery enqueued by the running handler.
    // A second fence necessarily follows that delivery on this serial queue.
    dispatch_sync_f(q, null, &noop);
    dispatch_sync_f(q, null, &noop);
}
fn beforeHandler(p: O) callconv(.c) void {
    if (p != conn or (mode != 1 and mode != 3)) return;
    if (@cmpxchgStrong(u32, &paused, 0, 1, .seq_cst, .seq_cst) != null) return;
    _ = c.sem_post(&entered);
    _ = c.sem_wait(&gate);
}
fn afterReceive(p: O, kr: c_int) callconv(.c) void {
    if (p != conn) return;
    if (@atomicRmw(u64, &receives, .Add, 1, .seq_cst) == 0) first_result = @bitCast(kr);
    _ = c.sem_post(&after);
}
fn receive(h: *c.mach_msg_header_t, opts: c_int, send_size: u32, size: u32, name: u32, timeout: u32, notify: u32) callconv(.c) c_int {
    if (name != local) return c.mach_msg(h, opts, send_size, size, name, timeout, notify);
    if (get(&receives) == 0) first_options = @bitCast(opts);
    var kr = c.mach_msg(h, opts, send_size, size, name, timeout, notify);
    if (mode == 2 and kr == 0 and @cmpxchgStrong(u32, &injected, 0, 1, .seq_cst, .seq_cst) == null) {
        // Seed the buffer with a real valid wire message, then report a receive
        // failure. Drop its copied reply right: it belongs to this injection.
        if (h.msgh_remote_port != 0) _ = c.mach_port_deallocate(c.mach_task_self(), h.msgh_remote_port);
        h.msgh_remote_port = 0;
        kr = c.MACH_RCV_INTERRUPTED;
    } else if (kr != 0) {
        native_result = @bitCast(kr);
        // Keep the faulty baseline's speculative parse bounded. The real
        // receive result is preserved; only inaccessible wire data is zeroed.
        const bytes: [*]u8 = @ptrCast(h);
        @memset(bytes[0..size], 0);
    }
    return kr;
}
fn unpack(_: O, _: usize) callconv(.c) void {
    add(&parses);
}
fn sourceCancelled(p: O) callconv(.c) void {
    if (p != conn) return;
    add(&source_completions);
    if (mode != 5 or @cmpxchgStrong(u32, &cancel_paused, 0, 1, .seq_cst, .seq_cst) != null) return;
    _ = c.sem_post(&cancel_entered);
    _ = c.sem_wait(&cancel_gate);
}
fn portRelease(p: O, _: u32, kind: u32) callconv(.c) void {
    if (p != conn) return;
    if (kind == 1) add(&remote_releases) else if (kind == 2) add(&local_releases);
    if (kind == 3) {
        add(&retired_releases);
        _ = c.sem_post(&retired_done);
    }
}
fn pendingFree(_: O) callconv(.c) void {
    add(&pending_frees);
}
fn event(_: O, obj: O) callconv(.c) void {
    add(&events);
    if (obj == @as(O, @ptrCast(&_xpc_error_connection_invalid))) add(&invalid) else if (obj == @as(O, @ptrCast(&_xpc_error_connection_interrupted))) add(&interrupted) else {
        add(&valid);
        const n = xpc_dictionary_get_uint64(obj, "value");
        if (n < 64) _ = @atomicRmw(u64, &values, .Or, @as(u64, 1) << @intCast(n), .seq_cst);
    }
    _ = c.sem_post(&event_done);
}
fn reply(ctx: O, obj: O) callconv(.c) void {
    const slot: *Slot = @ptrCast(@alignCast(ctx.?));
    add(&slot.calls);
    if (obj == @as(O, @ptrCast(&_xpc_error_connection_invalid))) add(&slot.invalid);
    if (obj == @as(O, @ptrCast(&_xpc_error_connection_interrupted))) add(&slot.interrupted);
    if (obj != @as(O, @ptrCast(&_xpc_error_connection_invalid)) and obj != @as(O, @ptrCast(&_xpc_error_connection_interrupted)) and xpc_dictionary_get_uint64(obj, "value") == 42) add(&reply_values);
    _ = c.sem_post(&reply_done);
}
fn finalize(_: O) callconv(.c) void {
    add(&finalizers);
    _ = c.sem_post(&finished);
}
fn port() u32 {
    var p: u32 = 0;
    need(c.mach_port_allocate(c.mach_task_self(), c.MACH_PORT_RIGHT_RECEIVE, &p) == 0, "allocate right");
    need(c.mach_port_insert_right(c.mach_task_self(), p, p, c.MACH_MSG_TYPE_MAKE_SEND) == 0, "make send");
    return p;
}
fn start(which: u32) O {
    mode = which;
    for ([_]*c.sem_t{ &entered, &gate, &after, &event_done, &reply_done, &finished, &cancel_entered, &cancel_gate, &retired_done }) |s| need(c.sem_init(s, 0, 0) == 0, "semaphore");
    const hooks = Hooks{ .before_handler = &beforeHandler, .after_receive = &afterReceive, .receive = &receive, .unpack = &unpack, .source_cancelled = &sourceCancelled, .port_release = &portRelease, .pending_free = &pendingFree, .lookup = &lookup };
    op500_install(&hooks);
    const target = dispatch_queue_create("op500.target", null);
    need(target != null, "target queue");
    remote = port();
    lookup_port = remote;
    conn = if (mode == 7 or mode == 8) xpc_connection_create_mach_service("op502.fixture.service", target, 0) else xpc_connection_create(null, target);
    dispatch_release(target);
    need(conn != null, "connection");
    local = op500_local(conn);
    // op-775: the fixture's mark on the connection's own port, so that report()
    // can tell it from another right under the same number.
    need(c.mach_port_set_context(c.mach_task_self(), local, OWN_CONTEXT) == 0, "mark the connection's port");
    if (mode != 7 and mode != 8) {
        // xpc_connection_create(NULL) makes an anonymous listener; this
        // fixture's connection is an ordinary one whose remote it projects.
        op751_ordinary(conn);
        need(c.mach_port_mod_refs(c.mach_task_self(), remote, c.MACH_PORT_RIGHT_SEND, 1) == 0, "owned remote uref");
        op500_remote(conn, remote);
    }
    op500_event_handler(conn, null, &event);
    xpc_connection_set_context(conn, null);
    xpc_connection_set_finalizer_f(conn, &finalize);
    xpc_connection_resume(conn);
    if (mode == 4 or mode == 6) op502_peer(conn);
    return op500_recv_queue(conn);
}
fn send(value: u64) void {
    const obj = xpc_dictionary_create(null, null, 0);
    need(obj != null, "dictionary");
    xpc_dictionary_set_uint64(obj, "value", value);
    need(op500_pipe_send(obj, local, remote, value) == 0, "send wire message");
    xpc_release(obj);
}
fn drain(name: u32) void {
    var bytes: [8192]u8 align(8) = @splat(0);
    const h: *c.mach_msg_header_t = @ptrCast(&bytes);
    need(c.mach_msg(h, c.MACH_RCV_MSG | c.MACH_RCV_TIMEOUT, 0, bytes.len, name, 0, 0) == 0, "competing receive");
    c.mach_msg_destroy(h);
}
fn finish() void {
    xpc_connection_cancel(conn);
    xpc_release(conn);
    need(wait(&finished, 3000), "cancellation finalizer");
}
fn fact(name: [*:0]const u8, i: usize, expected: u64, observed: u64) void {
    _ = c.printf("xpc case=%s fact=%u expected=%llu observed=%llu\n", name, @as(c_uint, @intCast(i)), expected, observed);
}
// "op775own": the fixture's context on the connection's port.
const OWN_CONTEXT: c.mach_vm_address_t = 0x6f703737356f776e;
fn refsOf(name: u32, right: c.mach_port_right_t) c_uint {
    var n: c.mach_port_urefs_t = 0;
    return if (c.mach_port_get_refs(c.mach_task_self(), name, right, &n) == 0) n else 0;
}
fn report(name: [*:0]const u8, want: []const u64, got: []const u64) void {
    for (want, got, 0..) |e, o, i| fact(name, i, e, o);
    var differs = false;
    for (want, got) |e, o| differs = differs or e != o;
    // rmxOS port names are descriptor numbers, given out again at once: after
    // finish() this number may name another right (op-757: named_pending's
    // send-error phase found it present once). The connection's own right is
    // the receive right this fixture marked in start(), or the dead name its
    // send right becomes when that receive right goes first. Any other right
    // under the number is not the connection's; its type and references are
    // printed whenever the number names anything.
    var kind: c.mach_port_type_t = 0;
    const type_rc = c.mach_port_type(c.mach_task_self(), local, &kind);
    var context: c.mach_vm_address_t = 0;
    const marked = type_rc == 0 and (kind & c.MACH_PORT_TYPE_RECEIVE) != 0 and
        c.mach_port_get_context(c.mach_task_self(), local, &context) == 0 and context == OWN_CONTEXT;
    const own_kept = type_rc == 0 and (marked or (kind & c.MACH_PORT_TYPE_DEAD_NAME) != 0);
    if (type_rc != c.KERN_INVALID_NAME) _ = c.printf("xpc name case=%s local=%u type_rc=%d type=0x%x context=0x%llx marked=%u own_kept=%u send=%u receive=%u send_once=%u dead=%u\n", name, local, type_rc, kind, @as(c_ulonglong, context), @as(c_uint, @intFromBool(marked)), @as(c_uint, @intFromBool(own_kept)), refsOf(local, c.MACH_PORT_RIGHT_SEND), refsOf(local, c.MACH_PORT_RIGHT_RECEIVE), refsOf(local, c.MACH_PORT_RIGHT_SEND_ONCE), refsOf(local, c.MACH_PORT_RIGHT_DEAD_NAME));
    const local_gone = @intFromBool(!own_kept);
    var count: u32 = 0;
    const right: u32 = if (mode == 4 or mode == 6 or mode == 7 or mode == 8) c.MACH_PORT_RIGHT_DEAD_NAME else c.MACH_PORT_RIGHT_SEND;
    var remaining = if (c.mach_port_get_refs(c.mach_task_self(), remote, right, &count) == 0) count else 0;
    if (right == c.MACH_PORT_RIGHT_DEAD_NAME) {
        // Connection queues/finalization do not fence the dispatch manager's
        // dead-name notification. It carries one uref until its MIG handler
        // returns from mach_port_deallocate. Keep our own uref (and thus this
        // name) alive until that independent cleanup settles. A persistent
        // extra right, a lost name or any count other than 1 still fails.
        const first = remaining;
        var begin: c.timespec = undefined;
        var now: c.timespec = undefined;
        need(c.clock_gettime(c.CLOCK_MONOTONIC, &begin) == 0, "reference wait clock");
        var elapsed_ms: u64 = 0;
        while (remaining == 2 and elapsed_ms < 3000) {
            _ = c.usleep(1000);
            remaining = if (c.mach_port_get_refs(c.mach_task_self(), remote, right, &count) == 0) count else 0;
            need(c.clock_gettime(c.CLOCK_MONOTONIC, &now) == 0, "reference wait clock");
            const ns = (@as(i128, now.tv_sec) - begin.tv_sec) * 1_000_000_000 + now.tv_nsec - begin.tv_nsec;
            elapsed_ms = @intCast(@divTrunc(ns, 1_000_000));
        }
        _ = c.printf("xpc refs case=%s first=%u remaining=%u limit_ms=3000 elapsed_ms=%llu\n", name, first, remaining, elapsed_ms);
    }
    fact(name, want.len, 1, local_gone);
    fact(name, want.len + 1, 1, remaining);
    differs = differs or local_gone != 1 or remaining != 1;
    _ = c.mach_port_destroy(c.mach_task_self(), remote);
    observation_mismatch = observation_mismatch or differs;
}
fn conclude() void {
    if (observation_mismatch) c.atf_tc_fail("xpc consumer observations differ");
}
fn released() [4]u64 {
    return .{ get(&local_releases), get(&remote_releases), get(&finalizers), get(&source_completions) };
}
fn stale(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const q = start(1);
    send(1);
    need(wait(&entered, 3000), "handler entered");
    drain(local);
    _ = c.sem_post(&gate);
    const returned = wait(&after, 300);
    // Same rescue/next message on both images. Base uses it to escape a
    // blocking receive; fixed receives it during a later source invocation.
    send(2);
    need(wait(&event_done, 3000), "next event");
    fence(q);
    const result = first_result;
    const options = first_options;
    const seen = get(&valid);
    const mask = get(&values);
    finish();
    const r = released();
    report("stale_readiness", &.{ 1, 1, c.MACH_RCV_TIMED_OUT, 1, 4, 1, 1, 1, 2 }, &.{ @intFromBool(returned), @intFromBool((options & c.MACH_RCV_TIMEOUT) != 0), result, seen, mask, r[0], r[1], r[2], r[3] });
    conclude();
}
fn failed(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const q = start(2);
    send(1);
    need(wait(&after, 3000), "failed receive returned");
    fence(q);
    const p = get(&parses);
    const v = get(&valid);
    const kr = first_result;
    while (c.sem_trywait(&event_done) == 0) {}
    send(2);
    need(wait(&event_done, 3000), "next event");
    fence(q);
    const sum = get(&values);
    finish();
    report("failed_receive", &.{ 1, c.MACH_RCV_INTERRUPTED, 0, 0, 4, 1, 1, 1 }, &.{ injected, kr, p, v, sum, get(&local_releases), get(&remote_releases), get(&finalizers) });
    conclude();
}
fn gone(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const q = start(3);
    send(1);
    need(wait(&entered, 3000), "local handler entered");
    // The connection's existing send/dead-name uref reserves this name until
    // its own cancellation closes it. Revoke the receive right, not the name.
    need(c.mach_port_mod_refs(c.mach_task_self(), local, c.MACH_PORT_RIGHT_RECEIVE, -1) == 0, "external local receive revocation");
    _ = c.sem_post(&gate);
    need(wait(&after, 3000), "terminal receive returned");
    fence(q);
    const cancelled = op500_cancelled(conn);
    const terminal_event = get(&invalid);
    const kr = first_result;
    const p = get(&parses);
    finish();
    report("local_port_gone", &.{ c.MACH_RCV_INVALID_NAME, c.MACH_RCV_INVALID_NAME, 0, 1, 1, 1, 1, 1, 2 }, &.{ native_result, kr, p, cancelled, terminal_event, get(&invalid), get(&local_releases), get(&remote_releases), get(&source_completions) });
    conclude();
}
// The two requests, as the remote holds them (op-757): each carries a
// send-once reply right, and a request the remote destroys is one it
// released unanswered. The remote keeps them until the phase under test has
// completed the calls, then lets them go.
var held_requests: [2][8192]u8 align(8) = undefined;
var held_count: usize = 0;
fn hold(name: u32) void {
    const h: *c.mach_msg_header_t = @ptrCast(&held_requests[held_count]);
    @memset(&held_requests[held_count], 0);
    need(c.mach_msg(h, c.MACH_RCV_MSG | c.MACH_RCV_TIMEOUT, 0, held_requests[held_count].len, name, 0, 0) == 0, "competing receive");
    held_count += 1;
}
fn releaseHeld() void {
    for (held_requests[0..held_count]) |*m| c.mach_msg_destroy(@ptrCast(m));
    held_count = 0;
}
fn pending() O {
    const q = dispatch_queue_create("op500.replies", null);
    need(q != null, "reply queue");
    const obj = xpc_dictionary_create(null, null, 0);
    need(obj != null, "request dictionary");
    for (&slots) |*slot| op500_reply(conn, obj, q, slot, &reply);
    xpc_release(obj);
    fence(op500_send_queue(conn));
    held_count = 0;
    hold(remote);
    hold(remote);
    return q;
}
fn remoteDeath(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const q = start(if (named_remote) 7 else 4);
    const replies = pending();
    need(c.mach_port_mod_refs(c.mach_task_self(), remote, c.MACH_PORT_RIGHT_RECEIVE, -1) == 0, "remote receive death");
    need(wait(&reply_done, 3000) and wait(&reply_done, 3000), "two remote-death replies");
    need(wait(&event_done, 3000), "remote-death event");
    // The remote's death came first; its requests go now, unanswered.
    releaseHeld();
    fence(q);
    fence(replies);
    const cancelled = op500_cancelled(conn);
    const event_invalid = get(&invalid);
    finish();
    dispatch_release(replies);
    report(if (named_remote) "named_pending" else "peer_pending", if (named_remote) &.{ 1, 1, 0, 0, 1, 1, 0, 0, 2, 1, 1, 1 } else &.{ 1, 1, 1, 1, 0, 0, 1, 1, 2, 1, 1, 1 }, &.{ get(&slots[0].calls), get(&slots[1].calls), get(&slots[0].invalid), get(&slots[1].invalid), get(&slots[0].interrupted), get(&slots[1].interrupted), cancelled, event_invalid, get(&pending_frees), get(&local_releases), get(&remote_releases), get(&finalizers) });
    remoteSendError();
    conclude();
}
fn namedDeath(t: [*c]const c.atf_tc_t) callconv(.c) void {
    named_remote = true;
    remoteDeath(t);
}
fn resetPhase() void {
    for ([_]*c.sem_t{ &entered, &gate, &after, &event_done, &reply_done, &finished, &cancel_entered, &cancel_gate, &retired_done }) |s| _ = c.sem_destroy(s);
    slots = @splat(.{});
    conn = null;
    local = 0;
    remote = 0;
    paused = 0;
    cancel_paused = 0;
    injected = 0;
    receives = 0;
    first_result = 0;
    first_options = 0;
    native_result = 0;
    parses = 0;
    events = 0;
    valid = 0;
    invalid = 0;
    interrupted = 0;
    values = 0;
    local_releases = 0;
    remote_releases = 0;
    finalizers = 0;
    source_completions = 0;
    pending_frees = 0;
    lookup_calls = 0;
    retired_releases = 0;
    reply_values = 0;
}
fn remoteSendError() void {
    resetPhase();
    const q = start(if (named_remote) 8 else 6);
    // Prevent the send-death callback from completing the requests first.
    xpc_connection_suspend(conn);
    const sends = op500_send_queue(conn);
    dispatch_suspend(sends);
    const replies = dispatch_queue_create("op500.send-error.replies", null);
    need(replies != null, "send-error reply queue");
    const obj = xpc_dictionary_create(null, null, 0);
    need(obj != null, "send-error dictionary");
    for (&slots) |*slot| op500_reply(conn, obj, replies, slot, &reply);
    xpc_release(obj);
    need(c.mach_port_mod_refs(c.mach_task_self(), remote, c.MACH_PORT_RIGHT_RECEIVE, -1) == 0, "death before send");
    dispatch_resume(sends);
    need(wait(&reply_done, 3000) and wait(&reply_done, 3000), "two send-error replies");
    xpc_connection_resume(conn);
    fence(sends);
    need(wait(&event_done, 3000), "send-error event");
    fence(q);
    fence(replies);
    const cancelled = op500_cancelled(conn);
    const event_invalid = get(&invalid);
    finish();
    dispatch_release(replies);
    report(if (named_remote) "named_send_error" else "peer_send_error", if (named_remote) &.{ 1, 1, 0, 0, 1, 1, 0, 0, 2, 1, 1, 1 } else &.{ 1, 1, 1, 1, 0, 0, 1, 1, 2, 1, 1, 1 }, &.{ get(&slots[0].calls), get(&slots[1].calls), get(&slots[0].invalid), get(&slots[1].invalid), get(&slots[0].interrupted), get(&slots[1].interrupted), cancelled, event_invalid, get(&pending_frees), get(&local_releases), get(&remote_releases), get(&finalizers) });
}

fn recovery(fail_lookup: bool) void {
    const q = start(7);
    const replies = pending();
    need(c.mach_port_mod_refs(c.mach_task_self(), remote, c.MACH_PORT_RIGHT_RECEIVE, -1) == 0, "first service death");
    need(wait(&reply_done, 3000) and wait(&reply_done, 3000) and wait(&event_done, 3000), "first death completions");
    releaseHeld();
    fence(q);
    fence(replies);
    const old = remote;
    var request_seen: u64 = 0;
    var failure_reply: u64 = 0;
    if (op500_cancelled(conn) == 0) {
        slots[0] = .{};
        lookup_port = if (fail_lookup) 0 else port();
        const obj = xpc_dictionary_create(null, null, 0);
        need(obj != null, "recovery request");
        xpc_dictionary_set_uint64(obj, "value", 42);
        op500_reply(conn, obj, replies, &slots[0], &reply);
        xpc_release(obj);
        fence(op500_send_queue(conn));
        if (fail_lookup) {
            need(wait(&reply_done, 3000) and wait(&event_done, 3000), "lookup failure reports interruption");
            failure_reply = get(&slots[0].interrupted);
        } else {
            remote = lookup_port;
            var bytes: [8192]u8 align(8) = @splat(0);
            const h: *c.mach_msg_header_t = @ptrCast(&bytes);
            need(c.mach_msg(h, c.MACH_RCV_MSG | c.MACH_RCV_TIMEOUT, 0, bytes.len, remote, 3000, 0) == 0, "request on replacement right");
            request_seen = 1;
            // The reply goes on the request's own send-once right (op-757).
            need(op507.replyOnce(&bytes, 42) == 0, "reply over replacement right");
            // The service keeps its right to the client's port until it dies:
            // that death is the one interruption under test (op-144).
            const client_port = h.msgh_remote_port;
            h.msgh_remote_port = 0;
            c.mach_msg_destroy(h);
            need(wait(&reply_done, 3000), "replacement reply received");
            need(wait(&retired_done, 3000), "old send source cancellation completed");
            need(c.mach_port_mod_refs(c.mach_task_self(), remote, c.MACH_PORT_RIGHT_RECEIVE, -1) == 0, "second service death");
            need(wait(&event_done, 3000), "second interruption");
            need(c.mach_port_deallocate(c.mach_task_self(), client_port) == 0, "release the client's port");
        }
        fence(q);
        fence(replies);
    }
    var refs: u32 = 0;
    _ = c.mach_port_get_refs(c.mach_task_self(), old, c.MACH_PORT_RIGHT_DEAD_NAME, &refs);
    const got = [_]u64{ get(&lookup_calls), request_seen, get(&reply_values), get(&interrupted), get(&invalid), op500_cancelled(conn), get(&retired_releases), refs, failure_reply, op502_interrupted(conn) };
    finish();
    dispatch_release(replies);
    report(if (fail_lookup) "lookup_failure" else "reconnect", if (fail_lookup) &.{ 2, 0, 0, 2, 0, 0, 0, 2, 1, 1 } else &.{ 2, 1, 1, 2, 0, 0, 1, 1, 0, 1 }, &got);
    if (old != remote) _ = c.mach_port_destroy(c.mach_task_self(), old);
    conclude();
}
fn reconnect(_: [*c]const c.atf_tc_t) callconv(.c) void {
    recovery(false);
}
fn lookupFailure(_: [*c]const c.atf_tc_t) callconv(.c) void {
    recovery(true);
}

fn cancelling(_: [*c]const c.atf_tc_t) callconv(.c) void {
    _ = start(5);
    const replies = pending();
    xpc_connection_cancel(conn);
    need(wait(&cancel_entered, 3000), "cancellation completion held");
    xpc_connection_cancel(conn);
    xpc_release(conn);
    need(wait(&reply_done, 3000) and wait(&reply_done, 3000), "cancellation replies");
    releaseHeld();
    fence(replies);
    const held = @intFromBool(op500_cancel_count(conn) > 0);
    const early_local = get(&local_releases);
    const early_remote = get(&remote_releases);
    var kind: c.mach_port_type_t = 0;
    const alive_local = @intFromBool(c.mach_port_type(c.mach_task_self(), local, &kind) == 0 and (kind & c.MACH_PORT_TYPE_RECEIVE) != 0);
    const alive_remote = @intFromBool(c.mach_port_type(c.mach_task_self(), remote, &kind) == 0 and (kind & c.MACH_PORT_TYPE_SEND) != 0);
    _ = c.sem_post(&cancel_gate);
    need(wait(&finished, 3000), "completion finalizer");
    dispatch_release(replies);
    report("cancel_inflight", &.{ 1, 0, 0, 1, 1, 1, 1, 1, 2, 2, 1, 1, 1, 2 }, &.{ held, early_local, early_remote, alive_local, alive_remote, get(&invalid), get(&slots[0].calls), get(&slots[1].calls), get(&slots[0].invalid) + get(&slots[1].invalid), get(&pending_frees), get(&local_releases), get(&remote_releases), get(&finalizers), get(&source_completions) });
    conclude();
}
// op-171: the listener has received a message and not yet looked up its peer
// when another party cancels that peer. The message is lost with the peer: it
// makes no second one. In the second round the peer has also had time to leave
// the listener's list before the lookup.
const Before = struct {
    listener: O = null,
    peer: O = null,
    peers: u64 = 0,
    delivered: u64 = 0,
    interrupted: u64 = 0,
    other: u64 = 0,
    received: u64 = 0,
    linger_ms: u32 = 0,
};
var before: Before = .{};
fn beforeAfterReceive(p: O, kr: c_int) callconv(.c) void {
    if (p != before.listener or kr != 0) return;
    if (@atomicRmw(u64, &before.received, .Add, 1, .seq_cst) != 1) return;
    xpc_connection_cancel(before.peer);
    _ = c.usleep(before.linger_ms * 1000);
}
fn beforePeer(_: O, obj: O) callconv(.c) void {
    if (obj != @as(O, @ptrCast(&_xpc_error_connection_invalid))) add(&before.delivered);
    _ = c.sem_post(&event_done);
}
fn beforeListener(_: O, obj: O) callconv(.c) void {
    if (obj == @as(O, @ptrCast(&_xpc_error_connection_invalid))) return;
    if (@atomicRmw(u64, &before.peers, .Add, 1, .seq_cst) == 0) before.peer = xpc_retain(obj);
    op500_event_handler(obj, null, &beforePeer);
    xpc_connection_resume(obj);
}
fn beforeClient(_: O, obj: O) callconv(.c) void {
    add(if (obj == @as(O, @ptrCast(&_xpc_error_connection_interrupted))) &before.interrupted else &before.other);
    _ = c.sem_post(&reply_done);
}
fn beforeSend(client: O, value: u64) void {
    const obj = xpc_dictionary_create(null, null, 0);
    need(obj != null, "dictionary");
    xpc_dictionary_set_uint64(obj, "value", value);
    xpc_connection_send_message(client, obj);
    xpc_release(obj);
}
fn beforeSource(_: O) callconv(.c) void {}
fn beforeRelease(_: O, _: u32, _: u32) callconv(.c) void {}
fn cancelBeforeLookup(_: [*c]const c.atf_tc_t) callconv(.c) void {
    for ([_]*c.sem_t{ &event_done, &reply_done }) |s| need(c.sem_init(s, 0, 0) == 0, "semaphore");
    const hooks = Hooks{ .before_handler = &beforeSource, .after_receive = &beforeAfterReceive, .receive = &c.mach_msg, .unpack = &unpack, .source_cancelled = &beforeSource, .port_release = &beforeRelease, .pending_free = &pendingFree };
    op500_install(&hooks);
    var bad = false;
    for ([_]u32{ 0, 100 }) |linger| {
        before = .{ .linger_ms = linger, .listener = xpc_connection_create(null, null) };
        need(before.listener != null, "listener");
        op500_event_handler(before.listener, null, &beforeListener);
        xpc_connection_resume(before.listener);
        const e = xpc_endpoint_create(before.listener);
        const client = xpc_connection_create_from_endpoint(e);
        need(client != null, "client");
        xpc_release(e);
        op500_event_handler(client, null, &beforeClient);
        xpc_connection_resume(client);
        beforeSend(client, 1);
        need(wait(&event_done, 3000), "the first message is delivered");
        beforeSend(client, 2);
        const told = wait(&reply_done, 3000);
        _ = c.usleep(300_000);
        const got = [_]u64{ @intFromBool(told), get(&before.interrupted), get(&before.other), get(&before.peers), get(&before.delivered) };
        beforeSend(client, 3);
        _ = c.usleep(300_000);
        const name: [*:0]const u8 = if (linger == 0) "cancel_before_lookup" else "cancel_and_leave_before_lookup";
        for ([_]u64{ 1, 1, 0, 1, 1, 2, 2, 1 }, got ++ [_]u64{ get(&before.peers), get(&before.delivered), get(&before.interrupted) }, 0..) |want, have, i| {
            fact(name, i, want, have);
            bad = bad or want != have;
        }
        xpc_connection_cancel(client);
        xpc_release(client);
        xpc_connection_cancel(before.listener);
        _ = c.usleep(100_000);
        while (c.sem_trywait(&event_done) == 0) {}
        while (c.sem_trywait(&reply_done) == 0) {}
    }
    if (bad) c.atf_tc_fail("a message behind the cancel made a peer, or the client was not told once");
}
// op-182: dispatch moves a port into its set and out of it, and a receive at
// that moment returns MACH_RCV_PORT_CHANGED with nothing received. Here every
// second receive does. Each request is answered, and no one is told of an end.
const Changed = struct {
    receives: u64 = 0,
    listener_ends: u64 = 0,
    peers: u64 = 0,
    peer_ends: u64 = 0,
    client_events: u64 = 0,
    answered: u64 = 0,
};
var changed: Changed = .{};
fn changedReceive(h: *c.mach_msg_header_t, o: c_int, s: u32, r: u32, p: u32, t: u32, n: u32) callconv(.c) c_int {
    if (@atomicRmw(u64, &changed.receives, .Add, 1, .seq_cst) % 2 == 0) return c.MACH_RCV_PORT_CHANGED;
    return c.mach_msg(h, o, s, r, p, t, n);
}
fn changedPeer(peer: O, obj: O) callconv(.c) void {
    if (obj == @as(O, @ptrCast(&_xpc_error_connection_invalid))) return add(&changed.peer_ends);
    const r = xpc_dictionary_create_reply(obj) orelse return;
    xpc_dictionary_set_uint64(r, "value", xpc_dictionary_get_uint64(obj, "value") + 1);
    xpc_connection_send_message(peer, r);
    xpc_release(r);
}
fn changedListener(_: O, obj: O) callconv(.c) void {
    if (obj == @as(O, @ptrCast(&_xpc_error_connection_invalid))) return add(&changed.listener_ends);
    add(&changed.peers);
    op500_event_handler(obj, obj, &changedPeer);
    xpc_connection_resume(obj);
}
fn changedClient(_: O, _: O) callconv(.c) void {
    add(&changed.client_events);
}
fn changedReply(_: O, obj: O) callconv(.c) void {
    if (obj != @as(O, @ptrCast(&_xpc_error_connection_invalid)) and
        obj != @as(O, @ptrCast(&_xpc_error_connection_interrupted)) and
        xpc_dictionary_get_uint64(obj, "value") == 8) add(&changed.answered);
    _ = c.sem_post(&reply_done);
}
fn portChangedIsNoEnd(_: [*c]const c.atf_tc_t) callconv(.c) void {
    need(c.sem_init(&reply_done, 0, 0) == 0, "semaphore");
    const hooks = Hooks{ .before_handler = &beforeSource, .after_receive = &noReceive, .receive = &changedReceive, .unpack = &unpack, .source_cancelled = &beforeSource, .port_release = &beforeRelease, .pending_free = &pendingFree };
    op500_install(&hooks);
    const listener = xpc_connection_create(null, null);
    need(listener != null, "listener");
    op500_event_handler(listener, null, &changedListener);
    xpc_connection_resume(listener);
    const e = xpc_endpoint_create(listener);
    const client = xpc_connection_create_from_endpoint(e);
    need(client != null, "client");
    xpc_release(e);
    op500_event_handler(client, null, &changedClient);
    xpc_connection_resume(client);
    var outcomes: u64 = 0;
    for (0..20) |_| {
        const m = xpc_dictionary_create(null, null, 0);
        xpc_dictionary_set_uint64(m, "value", 7);
        op500_reply(client, m, null, null, &changedReply);
        xpc_release(m);
        if (!wait(&reply_done, 2000)) break;
        outcomes += 1;
    }
    _ = c.usleep(100_000);
    const want = [_]u64{ 20, 20, 1, 0, 0, 0 };
    const have = [_]u64{ outcomes, get(&changed.answered), get(&changed.peers), get(&changed.client_events), get(&changed.listener_ends), get(&changed.peer_ends) };
    var bad = false;
    for (want, have, 0..) |w, h, i| {
        fact("port_changed", i, w, h);
        bad = bad or w != h;
    }
    if (bad) c.atf_tc_fail("a receive that only had to be repeated lost a message or ended a connection");
}
fn noReceive(_: O, _: c_int) callconv(.c) void {}
extern fn atf_tp_main(c_int, [*c][*c]u8, *const fn ([*c]c.atf_tp_t) callconv(.c) c.atf_error_t) c_int;
const op507 = @import("reconnect.zig");
fn suspendedBarrier(_: [*c]const c.atf_tc_t) callconv(.c) void {
    op507.suspended();
}
fn handlerBarrier(_: [*c]const c.atf_tc_t) callconv(.c) void {
    op507.handler();
}
fn targetBarrier(_: [*c]const c.atf_tc_t) callconv(.c) void {
    op507.targetQueue();
}
fn procWatcher(_: [*c]const c.atf_tc_t) callconv(.c) void {
    op507.processWatcher();
}
fn claimedReplyBeforeServiceInterrupt(_: [*c]const c.atf_tc_t) callconv(.c) void {
    op507.claimedReplyBeforeServiceInterrupt();
}
fn reconnectSeparatesDefaultReplyGroups(_: [*c]const c.atf_tc_t) callconv(.c) void {
    op507.reconnectSeparatesDefaultReplyGroups();
}
var cases: [16]c.atf_tc_t = undefined;
fn head(t: [*c]c.atf_tc_t) callconv(.c) void {
    _ = c.atf_tc_set_md_var(t, "timeout", "%s", "25");
}
fn addTests(tp: [*c]c.atf_tp_t) callconv(.c) c.atf_error_t {
    const names = [_][*:0]const u8{ "stale_readiness", "failed_receive", "local_port_gone", "named_pending", "peer_pending", "reconnect", "lookup_failure", "cancel_inflight", "suspended_barrier", "handler_barrier", "target_barrier", "process_watcher", "claimedReplyBeforeServiceInterrupt", "reconnectSeparatesDefaultReplyGroups", "cancelBeforeLookup", "portChangedIsNoEnd" };
    const bodies = .{ &stale, &failed, &gone, &namedDeath, &remoteDeath, &reconnect, &lookupFailure, &cancelling, &suspendedBarrier, &handlerBarrier, &targetBarrier, &procWatcher, &claimedReplyBeforeServiceInterrupt, &reconnectSeparatesDefaultReplyGroups, &cancelBeforeLookup, &portChangedIsNoEnd };
    inline for (0..cases.len) |i| {
        const err = c.atf_tc_init(&cases[i], names[i], &head, bodies[i], null, c.atf_tp_get_config(tp));
        if (c.atf_is_error(err)) return err;
        const added = c.atf_tp_add_tc(tp, &cases[i]);
        if (c.atf_is_error(added)) return added;
    }
    return c.atf_no_error();
}
pub export fn main(argc: c_int, argv: [*c][*c]u8) c_int {
    return atf_tp_main(argc, argv, &addTests);
}
