// SPDX-License-Identifier: BSD-2-Clause
// op-757: a send-once reply right per request. connection.h on
// xpc_connection_send_message_with_reply: "If the remote service exits
// prematurely before the reply was received, the
// XPC_ERROR_CONNECTION_INTERRUPTED error will be returned." A request that
// expects a reply carries its own send-once right to a reply port of its
// own. A server that releases the request unanswered says so there
// (XPC_PIPE_UNANSWERED_ID), and one that exits holding it makes the kernel send
// MACH_NOTIFY_SEND_ONCE: either way the call completes once with an error.
//
// The program links libxpc.so.5 by its soname with no run path, so
// LD_LIBRARY_PATH selects the library under test; each case prints the path
// of the libxpc it loaded. A job a case starts uses the same library.
//
// Port names on rmxOS are file descriptors (kern.proc.filedesc, KF_TYPE_PORT
// 17); mach_port_names is not implemented.
const std = @import("std");
const job = @import("job.zig");
const c = @cImport({
    @cInclude("sys/cdefs.h");
    @cInclude("sys/types.h");
    // sys/time.h's bintime inlines do not translate; hide them as the
    // launchd cases do.
    @cUndef("__BSD_VISIBLE");
    @cDefine("__BSD_VISIBLE", "0");
    @cInclude("sys/time.h");
    @cUndef("__BSD_VISIBLE");
    @cDefine("__BSD_VISIBLE", "1");
    @cInclude("atf-c.h");
    @cInclude("mach/mach.h");
    @cInclude("mach/notify.h");
    @cInclude("sys/resource.h");
    @cInclude("sys/sysctl.h");
    @cInclude("sys/user.h");
    @cInclude("sys/wait.h");
    @cInclude("dlfcn.h");
    @cInclude("fcntl.h");
    @cInclude("poll.h");
    @cInclude("pthread.h");
    @cInclude("semaphore.h");
    @cInclude("signal.h");
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
    @cInclude("string.h");
    @cInclude("time.h");
    @cInclude("unistd.h");
});
const O = ?*anyopaque;
extern fn xpc_connection_create(?[*:0]const u8, O) O;
extern fn xpc_connection_create_mach_service([*:0]const u8, O, u64) O;
extern fn xpc_connection_create_from_endpoint(O) O;
extern fn xpc_endpoint_create(O) O;
extern fn xpc_connection_set_event_handler(O, ?*anyopaque) void;
extern fn xpc_connection_resume(O) void;
extern fn xpc_connection_cancel(O) void;
extern fn xpc_connection_send_message(O, O) void;
extern fn xpc_connection_send_message_with_reply(O, O, O, ?*anyopaque) void;
extern fn xpc_connection_send_barrier(O, *const anyopaque) void;
extern fn xpc_connection_get_pid(O) c.pid_t;
extern fn xpc_connection_get_euid(O) c.uid_t;
extern fn xpc_dictionary_create(O, O, usize) O;
extern fn xpc_dictionary_create_reply(O) O;
extern fn xpc_dictionary_set_uint64(O, [*:0]const u8, u64) void;
extern fn xpc_dictionary_get_uint64(O, [*:0]const u8) u64;
extern fn xpc_get_type(O) ?*const anyopaque;
extern fn xpc_retain(O) O;
extern fn xpc_release(O) void;
extern fn dispatch_queue_create([*:0]const u8, O) O;
extern fn dispatch_get_current_queue() O;
extern fn dispatch_release(O) void;
extern const _xpc_error_connection_invalid: u8;
extern const _xpc_error_connection_interrupted: u8;
extern const _xpc_type_connection: u8;
extern const _xpc_type_dictionary: u8;
extern var _NSConcreteStackBlock: [32]?*anyopaque;
extern fn _Block_copy(?*const anyopaque) ?*anyopaque;
extern fn _Block_release(?*const anyopaque) void;
const LISTENER: u64 = 1; // XPC_CONNECTION_MACH_SERVICE_LISTENER

// Event codes: a dictionary's "value" (always below INVALID), or these.
const INVALID: u64 = 1 << 32;
const INTERRUPTED: u64 = INVALID + 1;
const PEER: u64 = INVALID + 2;
const OTHER: u64 = INVALID + 3;
const NONE: u64 = INVALID + 4;
fn eventCode(o: O) u64 {
    if (o == @as(O, @ptrCast(@constCast(&_xpc_error_connection_invalid)))) return INVALID;
    if (o == @as(O, @ptrCast(@constCast(&_xpc_error_connection_interrupted)))) return INTERRUPTED;
    const t = xpc_get_type(o);
    if (t == @as(?*const anyopaque, @ptrCast(&_xpc_type_connection))) return PEER;
    if (t == @as(?*const anyopaque, @ptrCast(&_xpc_type_dictionary))) return xpc_dictionary_get_uint64(o, "value");
    return OTHER;
}
const LIMIT_MS: u64 = 2000;

fn bump(p: *u64) void {
    _ = @atomicRmw(u64, p, .Add, 1, .seq_cst);
}
fn load(p: *u64) u64 {
    return @atomicLoad(u64, p, .seq_cst);
}
fn nowMs() u64 {
    var t: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &t);
    return @as(u64, @intCast(t.tv_sec)) * 1000 + @as(u64, @intCast(t.tv_nsec)) / 1_000_000;
}
fn waitMs(s: *c.sem_t, ms: u64) bool {
    var t: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_REALTIME, &t);
    const ns: u64 = @as(u64, @intCast(t.tv_nsec)) + ms * 1_000_000;
    t.tv_sec += @intCast(ns / 1_000_000_000);
    t.tv_nsec = @intCast(ns % 1_000_000_000);
    return c.sem_timedwait(s, &t) == 0;
}

// The events one handler saw, in order, with the time of the first.
const Events = struct {
    sem: c.sem_t = undefined,
    log: [16]u64 = @splat(0),
    n: u64 = 0,
    first_ms: u64 = 0,
    fn init(e: *Events) void {
        e.* = .{};
        _ = c.sem_init(&e.sem, 0, 0);
    }
    fn record(e: *Events, code: u64) void {
        const i = @atomicRmw(u64, &e.n, .Add, 1, .seq_cst);
        if (i == 0) @atomicStore(u64, &e.first_ms, nowMs(), .seq_cst);
        if (i < e.log.len) e.log[@intCast(i)] = code;
        _ = c.sem_post(&e.sem);
    }
    fn count(e: *Events) u64 {
        return load(&e.n);
    }
    // Read only after waitFor has seen the event.
    fn first(e: *Events) u64 {
        return if (e.count() > 0) e.log[0] else NONE;
    }
    fn waitFor(e: *Events, n: u64, ms: u64) bool {
        var seen: u64 = 0;
        while (seen < n) : (seen += 1) if (!waitMs(&e.sem, ms)) return false;
        return true;
    }
};

// ---- Final events (op-805) -------------------------------------------------
//
// xpc_connection_cancel is asynchronous (lib/libxpc/xpc_connection.c): the
// connection's final INVALID comes later, on its receive queue, and its
// rights go separately, from its send queue. Each case runs in its own
// process, and exit() runs at the depth of the case's returned frame, so
// what a handler can reach lives in static storage. Each connection a case
// gives a handler has an End here, carried in its handler's block: what the
// handler received, its INVALIDs, and every event after the first INVALID.
// The case waits for every End's INVALID before it goes on. INVALID is the
// last event a connection's handler receives (connection.h), so an event
// after it is a libxpc defect, never the case's.
const End = struct {
    label: [*:0]const u8 = "",
    events: u64 = 0,
    invalid: u64 = 0,
    after: u64 = 0,
};
const END_SLOTS = 512;
var ends: [END_SLOTS]End = @splat(.{});
var ends_made: u64 = 0;
// Past END_SLOTS: counted as made, never ended, so the case fails.
var end_overflow: End = .{ .label = "overflow" };
fn newEnd(label: [*:0]const u8) *End {
    const i = @atomicRmw(u64, &ends_made, .Add, 1, .seq_cst);
    if (i >= END_SLOTS) return &end_overflow;
    ends[@intCast(i)].label = label;
    return &ends[@intCast(i)];
}
fn endsMade() []End {
    return ends[0..@intCast(@min(load(&ends_made), END_SLOTS))];
}
fn hasInvalid(e: *End) bool {
    return load(&e.invalid) != 0;
}
// Until e has its INVALID, or ms.
fn awaitEnd(e: *End, ms: u64) bool {
    const start = nowMs();
    while (!hasInvalid(e) and nowMs() - start < ms) _ = c.usleep(1_000);
    return hasInvalid(e);
}
// Until every End made so far has its INVALID, or ms: how many have.
fn awaitEnds(ms: u64) u64 {
    const start = nowMs();
    while (true) {
        var n: u64 = 0;
        for (endsMade()) |*e| n += @intFromBool(hasInvalid(e));
        if (n == load(&ends_made) or nowMs() - start >= ms) return n;
        _ = c.usleep(2_000);
    }
}
// After the last INVALID: the time an event after it has to arrive.
const QUIET_MS = 50;
// A case's last step: every End's INVALID, the quiet window, then the facts.
fn finalEvents(case: [*:0]const u8) void {
    const have = awaitEnds(3000);
    _ = c.usleep(QUIET_MS * 1000);
    var after: u64 = load(&end_overflow.after);
    var events: u64 = 0;
    for (endsMade()) |*e| {
        after += load(&e.after);
        events += load(&e.events);
        if (!hasInvalid(e) or load(&e.after) != 0) _ = c.printf("xpc_b0 case=%s end=%s events=%llu invalid=%llu after_invalid=%llu\n", case, e.label, load(&e.events), load(&e.invalid), load(&e.after));
    }
    _ = c.printf("xpc_b0 case=%s final ends=%llu invalid=%llu events=%llu after_invalid=%llu quiet_ms=%u\n", case, load(&ends_made), have, events, after, @as(c_uint, QUIET_MS));
    fact(case, "final_invalids", load(&ends_made), have);
    fact(case, "events_after_invalid", 0, after);
}

// Blocks ABI (BlocksRuntime runtime.c), as in endpoint_listener.zig. A
// connection's handler block carries the connection's End; a reply block
// carries none.
const Fn = *const fn (?*anyopaque, O, O) callconv(.c) void;
const Descriptor = extern struct { reserved: c_ulong, size: c_ulong };
const Block = extern struct {
    isa: ?*anyopaque,
    flags: c_int,
    reserved: c_int,
    invoke: *const fn (*Block, O) callconv(.c) void,
    descriptor: *const Descriptor,
    f: Fn,
    ctx: ?*anyopaque,
    conn: O,
    end: ?*End,
};
fn blockInvoke(b: *Block, o: O) callconv(.c) void {
    if (b.end) |e| if (hasInvalid(e)) bump(&e.after);
    b.f(b.ctx, b.conn, o);
    if (b.end) |e| {
        bump(&e.events);
        if (o == @as(O, @ptrCast(@constCast(&_xpc_error_connection_invalid)))) bump(&e.invalid);
    }
}
const descriptor = Descriptor{ .reserved = 0, .size = @sizeOf(Block) };
fn block(f: Fn, ctx: ?*anyopaque, conn: O, end: ?*End) ?*anyopaque {
    var literal = Block{ .isa = @ptrCast(&_NSConcreteStackBlock), .flags = 0, .reserved = 0, .invoke = &blockInvoke, .descriptor = &descriptor, .f = f, .ctx = ctx, .conn = conn, .end = end };
    return _Block_copy(&literal);
}
fn setHandler(conn: O, f: Fn, ctx: ?*anyopaque, end: ?*End) void {
    const b = block(f, ctx, conn, end);
    xpc_connection_set_event_handler(conn, b);
    _Block_release(b);
}
fn recordInto(ctx: ?*anyopaque, _: O, o: O) callconv(.c) void {
    const e: *Events = @ptrCast(@alignCast(ctx.?));
    e.record(eventCode(o));
}
fn message(value: u64) O {
    const m = xpc_dictionary_create(null, null, 0);
    need(m != null, "message dictionary");
    xpc_dictionary_set_uint64(m, "value", value);
    return m;
}
fn sendValue(conn: O, value: u64) void {
    const m = message(value);
    xpc_connection_send_message(conn, m);
    xpc_release(m);
}
fn sendWithReply(conn: O, value: u64, replies: *Events) void {
    const m = message(value);
    const b = block(&recordInto, replies, null, null);
    xpc_connection_send_message_with_reply(conn, m, null, b);
    _Block_release(b);
    xpc_release(m);
}

// Facts: every observation printed with what the case expects; a case fails
// after printing all of its facts when any differs.
var failed = false;
fn need(ok: bool, what: [*:0]const u8) void {
    if (!ok) c.atf_tc_fail("setup: %s", what);
}
fn fact(case: [*:0]const u8, label: [*:0]const u8, expected: u64, observed: u64) void {
    _ = c.printf("xpc_b0 case=%s fact=%s expected=%llu observed=%llu\n", case, label, expected, observed);
    _ = c.fflush(null);
    if (expected != observed) failed = true;
}
fn conclude(case: [*:0]const u8) void {
    if (failed) c.atf_tc_fail("%s: an observation differs from its expected value", case);
}
fn library(case: [*:0]const u8) void {
    var info: c.Dl_info = undefined;
    const found = c.dladdr(@ptrCast(&xpc_connection_create), &info) != 0 and info.dli_fname != null;
    const path: [*c]const u8 = if (found) info.dli_fname else "unknown";
    _ = c.printf("xpc_b0 case=%s library=%s codes=invalid:%llu,interrupted:%llu,peer:%llu,none:%llu limit_ms=%llu\n", case, path, INVALID, INTERRUPTED, PEER, NONE, LIMIT_MS);
    _ = c.fflush(null);
}
fn refs(name: u32, right: c.mach_port_right_t) u64 {
    var n: c.mach_port_urefs_t = 0;
    return if (c.mach_port_get_refs(c.mach_task_self(), name, right, &n) == 0) n else 0;
}
fn settleRefs(name: u32, right: c.mach_port_right_t, target: u64, ms: u64) u64 {
    const start = nowMs();
    var n = refs(name, right);
    while (n != target and nowMs() - start < ms) {
        _ = c.usleep(10_000);
        n = refs(name, right);
    }
    return n;
}
fn portType(name: u32) c.mach_port_type_t {
    var t: c.mach_port_type_t = 0;
    return if (c.mach_port_type(c.mach_task_self(), name, &t) == 0) t else 0;
}

// ---- The task's port names -------------------------------------------------

const Names = struct {
    fds: [2048]c_int = undefined,
    types: [2048]u32 = undefined,
    n: usize = 0,
    receive_only: u64 = 0, // a receive right without a send right
    contexts: [2048]u64 = undefined, // a receive right's context, else 0
    reply_ports: u64 = 0, // receive rights that carry libxpc's reply-port mark
};
// libxpc's mark on each call's reply port (XPC_REPLY_PORT_CONTEXT, op-775,
// lib/libxpc/xpc_internal.h): "xpc.rply". A thread's MIG reply port, the other
// receive-only right a task makes per thread, has none. op-751's and op-757's
// libraries mark nothing.
const REPLY_PORT_CONTEXT: u64 = 0x7870632e72706c79;
fn contextOf(name: u32) u64 {
    var v: c.mach_vm_address_t = 0;
    return if (c.mach_port_get_context(c.mach_task_self(), name, &v) == 0) v else 0;
}
fn names(s: *Names) void {
    s.* = .{};
    var mib = [_]c_int{ c.CTL_KERN, c.KERN_PROC, c.KERN_PROC_FILEDESC, c.getpid() };
    var size: usize = 0;
    need(c.sysctl(&mib, mib.len, null, &size, null, 0) == 0, "file table size");
    size += size / 2 + 65536;
    const bytes: [*]u8 = @ptrCast(c.malloc(size) orelse c.atf_tc_fail("setup: file table buffer"));
    defer c.free(bytes);
    need(c.sysctl(&mib, mib.len, bytes, &size, null, 0) == 0, "file table");
    // kern_descrip.c:pack_kinfo trims kf_path and rounds each record to 8.
    const minimum = @offsetOf(c.kinfo_file, "kf_fd") + @sizeOf(c_int);
    var offset: usize = 0;
    while (offset < size) {
        need(size - offset >= minimum, "file record truncated");
        const f: *align(1) const c.kinfo_file = @ptrCast(&bytes[offset]);
        need(f.kf_structsize >= minimum and f.kf_structsize <= size - offset, "file record extent");
        if (f.kf_type == 17) {
            const t = portType(@intCast(f.kf_fd));
            if ((t & c.MACH_PORT_TYPE_RECEIVE) != 0 and (t & c.MACH_PORT_TYPE_SEND) == 0) s.receive_only += 1;
            need(s.n < s.fds.len, "port names fit the snapshot");
            s.fds[s.n] = f.kf_fd;
            s.types[s.n] = t;
            s.contexts[s.n] = if ((t & c.MACH_PORT_TYPE_RECEIVE) != 0) contextOf(@intCast(f.kf_fd)) else 0;
            if (s.contexts[s.n] == REPLY_PORT_CONTEXT) s.reply_ports += 1;
            s.n += 1;
        }
        offset += @intCast(f.kf_structsize);
    }
}
fn receiveOnly() u64 {
    var s: Names = undefined;
    names(&s);
    return s.receive_only;
}
// The count once it is at or below target, or its last value after ms. A
// worker thread keeps the MIG reply port it made (mig_support.c,
// mig_get_reply_port) until it exits, so threads that end lower the count;
// a reply port that stays raises it.
fn settleReceiveOnly(target: u64, ms: u64) u64 {
    const start = nowMs();
    var n = receiveOnly();
    while (n > target and nowMs() - start < ms) {
        _ = c.usleep(10_000);
        n = receiveOnly();
    }
    return n;
}
fn stableReceiveOnly(ms: u64) u64 {
    const start = nowMs();
    var last = receiveOnly();
    var same: u32 = 0;
    while (same < 5 and nowMs() - start < ms) {
        _ = c.usleep(50_000);
        const n = receiveOnly();
        same = if (n == last) same + 1 else 0;
        last = n;
    }
    return last;
}
// The one name made between two snapshots that holds a receive right and a
// send right, as a new connection's own port does.
fn onlyNew(a: *const Names, b: *const Names) ?u32 {
    var found: ?u32 = null;
    var count: u32 = 0;
    for (b.fds[0..b.n], b.types[0..b.n]) |fd, t| {
        var old = false;
        for (a.fds[0..a.n]) |x| old = old or x == fd;
        const both = c.MACH_PORT_TYPE_RECEIVE | c.MACH_PORT_TYPE_SEND;
        if (!old and (t & both) == both) {
            count += 1;
            found = @intCast(fd);
        }
    }
    return if (count == 1) found else null;
}

// ---- An in-process server ----------------------------------------------------

// Its peer answers an even value with value + 1 and releases an odd one
// unanswered: the request's last reference goes after the handler returns.
const Server = struct {
    listener_events: Events = .{},
    peer_events: Events = .{},
    answered: u64 = 0,
    released: u64 = 0,
    fn init(s: *Server) void {
        s.* = .{};
        s.listener_events.init();
        s.peer_events.init();
    }
};
fn peerEvent(ctx: ?*anyopaque, peer: O, o: O) callconv(.c) void {
    const s: *Server = @ptrCast(@alignCast(ctx.?));
    const code = eventCode(o);
    if (code < INVALID) {
        if (code % 2 == 0) {
            const r = xpc_dictionary_create_reply(o);
            if (r != null) {
                xpc_dictionary_set_uint64(r, "value", code + 1);
                xpc_connection_send_message(peer, r);
                xpc_release(r);
            }
            bump(&s.answered);
        } else bump(&s.released);
    }
    s.peer_events.record(code);
}
fn listenerEvent(ctx: ?*anyopaque, _: O, o: O) callconv(.c) void {
    const s: *Server = @ptrCast(@alignCast(ctx.?));
    const code = eventCode(o);
    s.listener_events.record(code);
    if (code != PEER) return;
    setHandler(o, &peerEvent, s, newEnd("peer"));
    xpc_connection_resume(o);
}
// An anonymous listener, resumed, and a client made from its endpoint.
const Pair = struct { listener: O, client: O };
fn pair(s: *Server, client_events: *Events, tag: [*:0]const u8) Pair {
    return pairWithHandler(s, &recordInto, client_events, tag);
}
fn pairWithHandler(s: *Server, handler: Fn, ctx: ?*anyopaque, tag: [*:0]const u8) Pair {
    const l = xpc_connection_create(null, dispatch_queue_create(tag, null));
    need(l != null, "listener");
    setHandler(l, &listenerEvent, s, newEnd("listener"));
    xpc_connection_resume(l);
    const e = xpc_endpoint_create(l);
    need(e != null, "listener's endpoint");
    const conn = xpc_connection_create_from_endpoint(e);
    need(conn != null, "connection from the endpoint");
    xpc_release(e);
    setHandler(conn, handler, ctx, newEnd("client"));
    xpc_connection_resume(conn);
    return .{ .listener = l, .client = conn };
}
fn retire(p: Pair) void {
    xpc_connection_cancel(p.client);
    xpc_release(p.client);
    xpc_connection_cancel(p.listener);
    xpc_release(p.listener);
}

// ---- unrepliedRequestInterrupted_released ----------------------------------

// What the case's handlers and reply blocks reach (op-805).
var released_server: Server = undefined;
var released_client: Events = undefined;
var released_first: Events = undefined;
var released_second: Events = undefined;
fn unrepliedReleased(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "unrepliedRequestInterrupted_released";
    library(case);
    const s = &released_server;
    s.init();
    const client = &released_client;
    client.init();
    const p = pair(s, client, "op757.released");
    // The server releases value 1 unanswered, while it lives.
    const first = &released_first;
    first.init();
    const t0 = nowMs();
    sendWithReply(p.client, 1, first);
    const done = first.waitFor(1, LIMIT_MS);
    const elapsed = if (done) load(&first.first_ms) - t0 else nowMs() - t0;
    _ = c.printf("xpc_b0 case=%s first_reply_ms=%llu\n", case, elapsed);
    fact(case, "released_reply", INTERRUPTED, if (done) first.first() else NONE);
    fact(case, "released_within_limit", 1, @intFromBool(done and elapsed <= LIMIT_MS));
    fact(case, "server_released", 1, load(&s.released));
    // The connection stays usable: value 2 is answered with 3.
    const second = &released_second;
    second.init();
    sendWithReply(p.client, 2, second);
    const answered = second.waitFor(1, LIMIT_MS);
    // A second completion of either call would arrive here.
    _ = c.usleep(200_000);
    fact(case, "next_reply", 3, if (answered) second.first() else NONE);
    fact(case, "released_completions", 1, first.count());
    fact(case, "next_completions", 1, second.count());
    fact(case, "client_events", 0, client.count());
    fact(case, "listener_peers", 1, s.listener_events.count());
    retire(p);
    finalEvents(case);
    conclude(case);
}

// ---- unrepliedRequestInterrupted_exit --------------------------------------

// A named service served from a job of its own. It exits holding the first
// request, before it has sent the client anything.
//
// launchd keeps a declared service's port across the job's exit (op-144; until
// then a forked child gave its undeclared port's receive right back to this
// process, op-775). The service port lives on; only the held request's
// send-once right ends at exit.
extern var bootstrap_port: u32;
extern fn bootstrap_look_up(u32, [*:0]const u8, *u32) c_int;
var child_held: c_int = -1;
fn exitServer(name: [*:0]const u8, ready_path: [*:0]const u8, held_path: [*:0]const u8) noreturn {
    _ = c.alarm(10);
    const ready = c.open(ready_path, c.O_WRONLY);
    child_held = c.open(held_path, c.O_WRONLY);
    if (ready < 0 or child_held < 0) c._exit(83);
    const l = xpc_connection_create_mach_service(name, dispatch_queue_create("op757.child", null), LISTENER);
    if (l == null) c._exit(80);
    setHandler(l, &childListener, null, null);
    xpc_connection_resume(l);
    var b: u8 = 'r';
    if (c.write(ready, &b, 1) != 1) c._exit(81);
    while (true) _ = c.pause();
}
fn childListener(_: ?*anyopaque, _: O, o: O) callconv(.c) void {
    if (eventCode(o) != PEER) return;
    setHandler(o, &childPeer, null, null);
    xpc_connection_resume(o);
}
fn childPeer(_: ?*anyopaque, _: O, o: O) callconv(.c) void {
    if (eventCode(o) >= INVALID) return;
    // Hold the request, say so, and exit with the request unanswered.
    _ = xpc_retain(o);
    var b: u8 = 'h';
    if (c.write(child_held, &b, 1) != 1) c._exit(82);
    c._exit(0);
}
fn readByte(fd: c_int, want: u8, ms: c_int) bool {
    var ready = c.struct_pollfd{ .fd = fd, .events = c.POLLIN, .revents = 0 };
    var b: u8 = 0;
    return c.poll(&ready, 1, ms) == 1 and c.read(fd, &b, 1) == 1 and b == want;
}
var exit_client: Events = undefined;
var exit_reply: Events = undefined;
fn unrepliedExit(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "unrepliedRequestInterrupted_exit";
    library(case);
    var buf: [96]u8 = undefined;
    const n = c.snprintf(&buf, buf.len, "org.rmxos.op757.exit.%d", c.getpid());
    need(n > 0 and n < buf.len, "service name");
    const name: [*:0]const u8 = @ptrCast(&buf);
    const ready = job.fifo(std.mem.span(name), "ready");
    const held = job.fifo(std.mem.span(name), "held");
    job.start(.{
        .label = std.mem.span(name),
        .services = &.{std.mem.span(name)},
        .args = &.{ "--exit-server", std.mem.span(name), ready.path, held.path },
        .at_load = true,
    });
    const served = readByte(ready.fd, 'r', 3000);
    fact(case, "child_serving", 1, @intFromBool(served));
    if (!served) {
        _ = job.output();
        conclude(case);
    }
    var service: u32 = 0;
    need(bootstrap_look_up(bootstrap_port, name, &service) == 0, "look up the service port");
    const client = &exit_client;
    client.init();
    const conn = xpc_connection_create_mach_service(name, dispatch_queue_create("op757.exit.client", null), 0);
    need(conn != null, "named client");
    setHandler(conn, &recordInto, client, newEnd("named_client"));
    xpc_connection_resume(conn);
    const reply = &exit_reply;
    reply.init();
    sendWithReply(conn, 7, reply);
    const holding = readByte(held.fd, 'h', 3000);
    const t0 = nowMs();
    fact(case, "server_held_request", 1, @intFromBool(holding));
    const done = reply.waitFor(1, LIMIT_MS);
    const elapsed = if (done) load(&reply.first_ms) -| t0 else nowMs() - t0;
    const status = job.waitExit(std.mem.span(name), 3000);
    // The service port outlives the server: the name still leads to it.
    var again: u32 = 0;
    const found = bootstrap_look_up(bootstrap_port, name, &again) == 0;
    _ = c.printf("xpc_b0 case=%s reply_ms_after_hold=%llu service_type=0x%x\n", case, elapsed, portType(service));
    fact(case, "service_port_lives", 1, @intFromBool(found and again == service and portType(service) & c.MACH_PORT_TYPE_SEND != 0));
    // A second completion would arrive here. The connection is interrupted
    // once: the service port is alive, but the peer went with its process
    // (op-144; until then nothing told the connection).
    _ = c.usleep(200_000);
    fact(case, "exit_reply", INTERRUPTED, if (done) reply.first() else NONE);
    fact(case, "exit_within_limit", 1, @intFromBool(done and elapsed <= LIMIT_MS));
    fact(case, "exit_completions", 1, reply.count());
    fact(case, "connection_events_while_service_lives", 1, client.count());
    fact(case, "connection_event", INTERRUPTED, client.first());
    fact(case, "child_exited_zero", 1, @intFromBool(status != null and status.? == 0));
    xpc_connection_cancel(conn);
    xpc_release(conn);
    _ = c.mach_port_deallocate(c.mach_task_self(), service);
    if (found) _ = c.mach_port_deallocate(c.mach_task_self(), again);
    finalEvents(case);
    conclude(case);
}

// ---- unexpectedDescriptorReleased ------------------------------------------

const PortDescriptor = extern struct { name: u32, pad1: u32, pad2: u16, disposition: u8, kind: u8 };
const COMPLEX: u32 = 0x80000000;
// header, body count, up to two port descriptors, size, ID, nvlist bytes.
const Bad = extern struct {
    header: c.mach_msg_header_t,
    count: u32,
    ports: [2]PortDescriptor,
    rest: [1040]u8, // size and ID right after the last descriptor used, then bytes
};
// Each name of a snapshot: its descriptor, type and receive right's context.
fn printNames(case: [*:0]const u8, label: [*:0]const u8, s: *const Names) void {
    for (s.fds[0..s.n], s.types[0..s.n], s.contexts[0..s.n]) |fd, t, ctx| _ = c.printf("xpc_b0 case=%s snapshot=%s name=%d type=0x%x context=0x%llx\n", case, label, fd, t, ctx);
    _ = c.printf("xpc_b0 case=%s snapshot=%s names=%u\n", case, label, @as(c_uint, @intCast(s.n)));
    _ = c.fflush(null);
}
// The one new name of a receive and a send right between two snapshots; with
// none or more than one, both snapshots are printed and the case fails.
fn oneNewPort(case: [*:0]const u8, a: *const Names, b: *const Names, what: [*:0]const u8) u32 {
    if (onlyNew(a, b)) |name| return name;
    printNames(case, "before", a);
    printNames(case, "after", b);
    c.atf_tc_fail("setup: one new port for the %s", what);
}
// A name that still holds a connection's port: its receive right with a send
// right, or a dead name left by a send right that outlived the receive right.
// Either keeps the descriptor number in use.
fn stillHeld(name: u32) bool {
    const both = c.MACH_PORT_TYPE_RECEIVE | c.MACH_PORT_TYPE_SEND;
    const t = portType(name);
    return (t & both) == both or (t & c.MACH_PORT_TYPE_DEAD_NAME) != 0;
}
// The nvlist bytes a real libxpc message carries, from a message this
// process sends itself: whichever wire form the library uses, its payload.
// Its listener and client end before it returns (op-805): their final
// INVALIDs, then both names gone, so no name of theirs is freed while the
// caller snapshots its own.
var capture_before: Names = .{};
var capture_after: Names = .{};
var capture_listener: Events = undefined;
var capture_client: Events = undefined;
fn capture(case: [*:0]const u8, out: *[1024]u8) usize {
    const before = &capture_before;
    const after = &capture_after;
    names(before);
    const l = xpc_connection_create(null, null);
    names(after);
    need(l != null, "capture listener");
    const port = oneNewPort(case, before, after, "capture listener");
    // Never resumed: the message stays queued on its port. A handler sees
    // its INVALID and does not activate it.
    const listener_events = &capture_listener;
    listener_events.init();
    const listener_end = newEnd("capture_listener");
    setHandler(l, &recordInto, listener_events, listener_end);
    const e = xpc_endpoint_create(l);
    need(e != null, "capture endpoint");
    names(before);
    const conn = xpc_connection_create_from_endpoint(e);
    names(after);
    need(conn != null, "capture connection");
    const cport = oneNewPort(case, before, after, "capture connection");
    xpc_release(e);
    const client_events = &capture_client;
    client_events.init();
    const client_end = newEnd("capture_client");
    setHandler(conn, &recordInto, client_events, client_end);
    xpc_connection_resume(conn);
    sendValue(conn, 8);
    var bytes: [8192]u8 align(8) = @splat(0);
    const h: *c.mach_msg_header_t = @ptrCast(&bytes);
    need(c.mach_msg(h, c.MACH_RCV_MSG | c.MACH_RCV_TIMEOUT, 0, bytes.len, port, 3000, 0) == 0, "captured message");
    const offset: usize = if ((h.msgh_bits & COMPLEX) != 0) 40 else 24;
    const size = std.mem.readInt(u64, bytes[offset..][0..8], .little);
    need(size <= out.len and offset + 16 + size <= h.msgh_size, "captured payload fits");
    @memcpy(out[0..size], bytes[offset + 16 ..][0..size]);
    c.mach_msg_destroy(h);
    xpc_connection_cancel(conn);
    xpc_release(conn);
    xpc_connection_cancel(l);
    xpc_release(l);
    const client_ended = awaitEnd(client_end, 3000);
    const listener_ended = awaitEnd(listener_end, 3000);
    const start = nowMs();
    while ((stillHeld(port) or stillHeld(cport)) and nowMs() - start < 3000) _ = c.usleep(1_000);
    const gone_ms = nowMs() - start;
    _ = c.printf("xpc_b0 case=%s capture listener_port=%u client_port=%u listener_type=0x%x client_type=0x%x names_gone_ms=%llu\n", case, port, cport, portType(port), portType(cport), gone_ms);
    fact(case, "capture_client_invalid", 1, @intFromBool(client_ended));
    fact(case, "capture_listener_invalid", 1, @intFromBool(listener_ended));
    fact(case, "capture_names_released", 1, @intFromBool(!stillHeld(port) and !stillHeld(cport)));
    return size;
}
fn sendBad(dest: u32, reply: u32, ports: []const PortDescriptor, payload: []const u8) c_int {
    var m = std.mem.zeroes(Bad);
    const used = @offsetOf(Bad, "ports") + ports.len * @sizeOf(PortDescriptor);
    // The size, ID and bytes follow the descriptors the count names.
    const bytes: [*]u8 = @ptrCast(&m);
    const total = (used + 16 + payload.len + 7) & ~@as(usize, 7);
    m.header.msgh_bits = COMPLEX | c.MACH_MSGH_BITS(c.MACH_MSG_TYPE_COPY_SEND, c.MACH_MSG_TYPE_MAKE_SEND);
    m.header.msgh_size = @intCast(total);
    m.header.msgh_remote_port = dest;
    m.header.msgh_local_port = reply;
    m.header.msgh_id = 0x10000000; // XPC_PIPE_MESSAGE_ID
    m.count = @intCast(ports.len);
    for (ports, 0..) |p, i| m.ports[i] = p;
    std.mem.writeInt(u64, bytes[used..][0..8], payload.len, .little);
    std.mem.writeInt(u64, bytes[used + 8 ..][0..8], 757, .little);
    @memcpy(bytes[used + 16 ..][0..payload.len], payload);
    return c.mach_msg(&m.header, c.MACH_SEND_MSG | c.MACH_SEND_TIMEOUT, m.header.msgh_size, 0, 0, 1000, 0);
}
fn newReceive() u32 {
    var p: u32 = 0;
    need(c.mach_port_allocate(c.mach_task_self(), c.MACH_PORT_RIGHT_RECEIVE, &p) == 0, "receive right");
    return p;
}
var unexpected_server: Server = undefined;
var unexpected_client: Events = undefined;
fn unexpectedDescriptorReleased(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "unexpectedDescriptorReleased";
    library(case);
    var payload: [1024]u8 = undefined;
    const len = capture(case, &payload);
    // A send right of the test's own (one reference), a port that receives
    // send-once notices, the receive right of a port the test keeps a send
    // right to, and the client port for each message's header reply right.
    const sendable = newReceive();
    need(c.mach_port_insert_right(c.mach_task_self(), sendable, sendable, c.MACH_MSG_TYPE_MAKE_SEND) == 0, "send right");
    const notices = newReceive();
    const given = newReceive();
    need(c.mach_port_insert_right(c.mach_task_self(), given, given, c.MACH_MSG_TYPE_MAKE_SEND) == 0, "kept send right");
    const client_port = newReceive();
    const s = &unexpected_server;
    s.init();
    var before: Names = undefined;
    var after: Names = undefined;
    names(&before);
    const l = xpc_connection_create(null, dispatch_queue_create("op757.unexpected", null));
    names(&after);
    need(l != null, "listener");
    const port = oneNewPort(case, &before, &after, "listener");
    setHandler(l, &listenerEvent, s, newEnd("listener"));
    const SO = c.MACH_MSG_TYPE_MAKE_SEND_ONCE;
    // Queued before the listener is resumed, each ahead of the next: a
    // port descriptor with a send right, two send-once rights, a receive
    // right, then the real client's message.
    fact(case, "send_right_descriptor_sent", 0, @bitCast(@as(i64, sendBad(port, client_port, &.{.{ .name = sendable, .pad1 = 0, .pad2 = 0, .disposition = c.MACH_MSG_TYPE_COPY_SEND, .kind = c.MACH_MSG_PORT_DESCRIPTOR }}, payload[0..len]))));
    fact(case, "two_send_once_sent", 0, @bitCast(@as(i64, sendBad(port, client_port, &.{ .{ .name = notices, .pad1 = 0, .pad2 = 0, .disposition = SO, .kind = c.MACH_MSG_PORT_DESCRIPTOR }, .{ .name = notices, .pad1 = 0, .pad2 = 0, .disposition = SO, .kind = c.MACH_MSG_PORT_DESCRIPTOR } }, payload[0..len]))));
    fact(case, "receive_right_descriptor_sent", 0, @bitCast(@as(i64, sendBad(port, client_port, &.{.{ .name = given, .pad1 = 0, .pad2 = 0, .disposition = c.MACH_MSG_TYPE_MOVE_RECEIVE, .kind = c.MACH_MSG_PORT_DESCRIPTOR }}, payload[0..len]))));
    conclude(case);
    const e = xpc_endpoint_create(l);
    need(e != null, "endpoint");
    const conn = xpc_connection_create_from_endpoint(e);
    need(conn != null, "client");
    xpc_release(e);
    const client = &unexpected_client;
    client.init();
    setHandler(conn, &recordInto, client, newEnd("client"));
    xpc_connection_resume(conn);
    sendValue(conn, 12);
    // Let the client's message reach the listener's queue, then serve.
    _ = c.usleep(100_000);
    xpc_connection_resume(l);
    const delivered = s.peer_events.waitFor(1, 3000);
    fact(case, "next_message_delivered", 12, if (delivered) s.peer_events.first() else NONE);
    // Each right of the refused messages, released once.
    var notice_ids: [2]i64 = .{ -1, -1 };
    for (&notice_ids) |*id| {
        var bytes: [256]u8 align(8) = @splat(0);
        const h: *c.mach_msg_header_t = @ptrCast(&bytes);
        if (c.mach_msg(h, c.MACH_RCV_MSG | c.MACH_RCV_TIMEOUT, 0, bytes.len, notices, @intCast(LIMIT_MS), 0) == 0) id.* = h.msgh_id;
    }
    var extra: [256]u8 align(8) = @splat(0);
    const third = c.mach_msg(@ptrCast(&extra), c.MACH_RCV_MSG | c.MACH_RCV_TIMEOUT, 0, extra.len, notices, 200, 0);
    _ = c.usleep(200_000);
    fact(case, "send_once_notice_1", c.MACH_NOTIFY_SEND_ONCE, @bitCast(notice_ids[0]));
    fact(case, "send_once_notice_2", c.MACH_NOTIFY_SEND_ONCE, @bitCast(notice_ids[1]));
    fact(case, "no_third_notice", c.MACH_RCV_TIMED_OUT, @bitCast(@as(i64, third)));
    fact(case, "send_right_refs", 1, settleRefs(sendable, c.MACH_PORT_RIGHT_SEND, 1, 2000));
    fact(case, "header_reply_refs", 0, settleRefs(client_port, c.MACH_PORT_RIGHT_SEND, 0, 2000));
    const start = nowMs();
    while ((portType(given) & c.MACH_PORT_TYPE_DEAD_NAME) == 0 and nowMs() - start < 2000) _ = c.usleep(10_000);
    fact(case, "receive_right_destroyed", 1, @intFromBool((portType(given) & c.MACH_PORT_TYPE_DEAD_NAME) != 0));
    fact(case, "listener_peers", 1, s.listener_events.count());
    fact(case, "peer_events", 1, s.peer_events.count());
    // The same bytes with one send-once right are a request. Its reply carries
    // the request's number, here one of an older client (op-171).
    fact(case, "request_sent", 0, @bitCast(@as(i64, sendBad(port, client_port, &.{.{ .name = notices, .pad1 = 0, .pad2 = 0, .disposition = SO, .kind = c.MACH_MSG_PORT_DESCRIPTOR }}, payload[0..len]))));
    var answer_bytes: [4096]u8 align(8) = @splat(0);
    fact(case, "request_answered", 0, @bitCast(@as(i64, c.mach_msg(@ptrCast(&answer_bytes), c.MACH_RCV_MSG | c.MACH_RCV_TIMEOUT, 0, answer_bytes.len, notices, @intCast(LIMIT_MS), 0))));
    const answer_header: *c.mach_msg_header_t = @ptrCast(&answer_bytes);
    fact(case, "reply_number", 757, std.mem.readInt(u64, answer_bytes[32..40], .little));
    c.mach_msg_destroy(answer_header);
    xpc_connection_cancel(conn);
    xpc_release(conn);
    xpc_connection_cancel(l);
    xpc_release(l);
    for ([_]u32{ sendable, notices, client_port }) |p| _ = c.mach_port_destroy(c.mach_task_self(), p);
    _ = c.mach_port_deallocate(c.mach_task_self(), given);
    finalEvents(case);
    conclude(case);
}

// ---- replyPortsReleased ------------------------------------------------------

const Tally = struct {
    replies: u64 = 0,
    interrupted: u64 = 0,
    invalid: u64 = 0,
    other: u64 = 0,
    sem: c.sem_t = undefined,
};
fn tallyReply(ctx: ?*anyopaque, _: O, o: O) callconv(.c) void {
    const t: *Tally = @ptrCast(@alignCast(ctx.?));
    const code = eventCode(o);
    if (code == INTERRUPTED) bump(&t.interrupted) else if (code == INVALID) bump(&t.invalid) else if (code < INVALID) bump(&t.replies) else bump(&t.other);
    _ = c.sem_post(&t.sem);
}
// count requests: even values answered, odd ones released unanswered.
fn burst(conn: O, t: *Tally, count: u64) void {
    for (0..count) |i| {
        const m = message(i);
        const b = block(&tallyReply, t, null, null);
        xpc_connection_send_message_with_reply(conn, m, null, b);
        _Block_release(b);
        xpc_release(m);
    }
}
fn awaitCount(what: *u64, n: u64, ms: u64) bool {
    const start = nowMs();
    while (load(what) < n and nowMs() - start < ms) _ = c.usleep(5_000);
    return load(what) >= n;
}
const ROUNDS = 100;
fn replyPorts() u64 {
    var s: Names = undefined;
    names(&s);
    return s.reply_ports;
}
// The reply-port count once it is at or below target, or its last value
// after ms.
fn settleReplyPorts(target: u64, ms: u64) u64 {
    const start = nowMs();
    var n = replyPorts();
    while (n > target and nowMs() - start < ms) {
        _ = c.usleep(10_000);
        n = replyPorts();
    }
    return n;
}
// The task's threads (kern.proc.pid with KERN_PROC_INC_THREAD: one record each).
fn threads() u64 {
    var mib = [_]c_int{ c.CTL_KERN, c.KERN_PROC, c.KERN_PROC_PID | c.KERN_PROC_INC_THREAD, c.getpid() };
    var size: usize = 0;
    if (c.sysctl(&mib, mib.len, null, &size, null, 0) != 0) return 0;
    return size / @sizeOf(c.struct_kinfo_proc);
}
// Each receive-only name of b that a is without, with its receive status
// (MACH_PORT_RECEIVE_STATUS) and its context: what tells a reply port from
// a thread's MIG reply port.
fn printAddedReceive(case: [*:0]const u8, a: *const Names, b: *const Names) void {
    var added: u32 = 0;
    for (b.fds[0..b.n], b.types[0..b.n], b.contexts[0..b.n]) |fd, t, ctx| {
        if ((t & c.MACH_PORT_TYPE_RECEIVE) == 0 or (t & c.MACH_PORT_TYPE_SEND) != 0) continue;
        var old = false;
        for (a.fds[0..a.n], a.types[0..a.n]) |x, u| old = old or (x == fd and u == t);
        if (old) continue;
        added += 1;
        var st: c.mach_port_status_t = std.mem.zeroes(c.mach_port_status_t);
        var count: c.mach_msg_type_number_t = @sizeOf(c.mach_port_status_t) / @sizeOf(c.natural_t);
        const rc = c.mach_port_get_attributes(c.mach_task_self(), @intCast(fd), c.MACH_PORT_RECEIVE_STATUS, @ptrCast(&st), &count);
        _ = c.printf("xpc_b0 case=%s added_receive=%d reply_port=%u context=0x%llx status_rc=%d sorights=%u pset=%u msgcount=%u seqno=%u qlimit=%u srights=%u\n", case, fd, @as(c_uint, @intFromBool(ctx == REPLY_PORT_CONTEXT)), ctx, rc, st.mps_sorights, st.mps_pset, st.mps_msgcount, st.mps_seqno, st.mps_qlimit, @as(c_uint, @intCast(st.mps_srights)));
    }
    _ = c.printf("xpc_b0 case=%s added_receive_names=%u\n", case, added);
    _ = c.fflush(null);
}
var ports_server: Server = undefined;
var ports_client: Events = undefined;
var ports_warm: Tally = .{};
var ports_tally: Tally = .{};
fn replyPortsReleased(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "replyPortsReleased";
    library(case);
    const s = &ports_server;
    s.init();
    const client = &ports_client;
    client.init();
    const p = pair(s, client, "op757.ports");
    // A first burst of the same size lets libdispatch and libxpc make their
    // threads and one-time names.
    const warm = &ports_warm;
    warm.* = .{};
    _ = c.sem_init(&warm.sem, 0, 0);
    burst(p.client, warm, 2 * ROUNDS);
    _ = awaitCount(&warm.replies, ROUNDS, 5000);
    _ = awaitCount(&warm.interrupted, ROUNDS, 2000);
    const reply_start = settleReplyPorts(0, 3000);
    var start: Names = undefined;
    names(&start);
    const threads_start = threads();
    const t = &ports_tally;
    t.* = .{};
    _ = c.sem_init(&t.sem, 0, 0);
    burst(p.client, t, 2 * ROUNDS);
    var during: Names = undefined;
    names(&during);
    const answered = awaitCount(&t.replies, ROUNDS, 5000);
    const dropped = awaitCount(&t.interrupted, ROUNDS, 3000);
    const settled = settleReplyPorts(reply_start, 5000);
    var end: Names = undefined;
    names(&end);
    const threads_end = threads();
    _ = c.printf("xpc_b0 case=%s observed answered=%u dropped=%u replies=%llu interrupted=%llu invalid=%llu other=%llu server_answered=%llu server_released=%llu\n", case, @as(c_uint, @intFromBool(answered)), @as(c_uint, @intFromBool(dropped)), load(&t.replies), load(&t.interrupted), load(&t.invalid), load(&t.other), load(&s.answered), load(&s.released));
    _ = c.printf("xpc_b0 case=%s reply_ports_start=%llu reply_ports_during=%llu reply_ports_settled=%llu receive_only_start=%llu receive_only_end=%llu threads_start=%llu threads_end=%llu\n", case, reply_start, during.reply_ports, settled, start.receive_only, end.receive_only, threads_start, threads_end);
    printAddedReceive(case, &start, &end);
    // Only names that carry libxpc's reply-port mark count: a thread's MIG
    // reply port is receive-only too, and threads come and go.
    fact(case, "reply_ports_over_start", 0, if (settled > reply_start) settled - reply_start else 0);
    retire(p);
    finalEvents(case);
    conclude(case);
}

// ---- replyAfterCancel --------------------------------------------------------

// A reply that reaches its reply port after cancel's flush has completed the
// call (op-775). The client's target queue is held, so the reply source and
// its cancel handler, which run on the connection's receive queue, wait while
// the server answers. The call completes once, with INVALID, and the reply
// port goes once, with the reply still in it.
const Holder = struct {
    request: O = null,
    peer: O = null,
    sem: c.sem_t = undefined,
};
fn holdPeer(ctx: ?*anyopaque, peer: O, o: O) callconv(.c) void {
    const h: *Holder = @ptrCast(@alignCast(ctx.?));
    if (eventCode(o) >= INVALID or h.request != null) return;
    h.peer = xpc_retain(peer);
    h.request = xpc_retain(o);
    _ = c.sem_post(&h.sem);
}
fn holdListener(ctx: ?*anyopaque, _: O, o: O) callconv(.c) void {
    if (eventCode(o) != PEER) return;
    setHandler(o, &holdPeer, ctx, newEnd("peer"));
    xpc_connection_resume(o);
}
const Gate = struct { entered: c.sem_t = undefined, release: c.sem_t = undefined };
fn blockQueue(ctx: ?*anyopaque) callconv(.c) void {
    const g: *Gate = @ptrCast(@alignCast(ctx.?));
    _ = c.sem_post(&g.entered);
    _ = c.sem_wait(&g.release);
}
// True once the one marked reply port holds one message, within ms.
fn replyInPort(ms: u64) bool {
    const start = nowMs();
    while (nowMs() - start < ms) {
        var s: Names = undefined;
        names(&s);
        for (s.fds[0..s.n], s.contexts[0..s.n]) |fd, ctx| {
            if (ctx != REPLY_PORT_CONTEXT) continue;
            var st: c.mach_port_status_t = std.mem.zeroes(c.mach_port_status_t);
            var count: c.mach_msg_type_number_t = @sizeOf(c.mach_port_status_t) / @sizeOf(c.natural_t);
            if (c.mach_port_get_attributes(c.mach_task_self(), @intCast(fd), c.MACH_PORT_RECEIVE_STATUS, @ptrCast(&st), &count) == 0 and st.mps_msgcount == 1) return true;
        }
        _ = c.usleep(10_000);
    }
    return false;
}
extern fn dispatch_async_f(O, ?*anyopaque, *const fn (?*anyopaque) callconv(.c) void) void;
extern fn xpc_connection_set_target_queue(O, O) void;
var after_holder: Holder = .{};
var after_gate: Gate = .{};
var after_client: Events = undefined;
var after_replies: Events = undefined;
fn replyAfterCancel(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "replyAfterCancel";
    library(case);
    const ports_start = settleReplyPorts(0, 2000);
    const h = &after_holder;
    h.* = .{};
    _ = c.sem_init(&h.sem, 0, 0);
    const l = xpc_connection_create(null, dispatch_queue_create("op775.hold", null));
    need(l != null, "listener");
    setHandler(l, &holdListener, h, newEnd("listener"));
    xpc_connection_resume(l);
    const e = xpc_endpoint_create(l);
    need(e != null, "endpoint");
    const conn = xpc_connection_create_from_endpoint(e);
    need(conn != null, "client");
    xpc_release(e);
    const q = dispatch_queue_create("op775.client", null);
    xpc_connection_set_target_queue(conn, q);
    const client = &after_client;
    client.init();
    setHandler(conn, &recordInto, client, newEnd("client"));
    xpc_connection_resume(conn);
    const replies = &after_replies;
    replies.init();
    sendWithReply(conn, 1, replies);
    need(waitMs(&h.sem, 3000), "server holds the request");
    const g = &after_gate;
    g.* = .{};
    _ = c.sem_init(&g.entered, 0, 0);
    _ = c.sem_init(&g.release, 0, 0);
    dispatch_async_f(q, g, &blockQueue);
    need(waitMs(&g.entered, 3000), "client queue held");
    // The server answers now. The reply waits in the call's reply port: its
    // source cannot run while the queue is held.
    const r = xpc_dictionary_create_reply(h.request);
    need(r != null, "reply");
    xpc_dictionary_set_uint64(r, "value", 2);
    xpc_connection_send_message(h.peer, r);
    xpc_release(r);
    const in_port = replyInPort(2000);
    // The flush takes the call before the source sees the reply; the call's
    // INVALID waits on the held queue too.
    xpc_connection_cancel(conn);
    _ = c.usleep(100_000);
    const ports_held = replyPorts();
    const early = replies.count();
    _ = c.sem_post(&g.release);
    const done = replies.waitFor(1, 3000);
    // A second completion would arrive here.
    _ = c.usleep(200_000);
    const settled = settleReplyPorts(ports_start, 3000);
    _ = c.printf("xpc_b0 case=%s reply_ports_start=%llu reply_ports_while_held=%llu reply_ports_settled=%llu client_events=%llu client_first=%llu\n", case, ports_start, ports_held, settled, client.count(), client.first());
    fact(case, "reply_waiting_in_port", 1, @intFromBool(in_port));
    fact(case, "completions_while_held", 0, early);
    fact(case, "completion", INVALID, if (done) replies.first() else NONE);
    fact(case, "completions", 1, replies.count());
    fact(case, "reply_port_kept_until_release", 1, @intFromBool(ports_held == ports_start + 1));
    fact(case, "reply_ports_over_start", 0, if (settled > ports_start) settled - ports_start else 0);
    xpc_release(h.request);
    xpc_release(h.peer);
    xpc_release(conn);
    xpc_connection_cancel(l);
    xpc_release(l);
    finalEvents(case);
    conclude(case);
}

const ClaimedReply = struct {
    entered: c.sem_t = undefined,
    release: c.sem_t = undefined,
    code: u64 = NONE,
    returned: u64 = 0,
    invalid_after_reply: u64 = 0,
};
var claimed_reply: ClaimedReply = .{};
var claimed_server: Server = undefined;
var claimed_events: Events = undefined;

fn holdClaimedReply(ctx: ?*anyopaque, _: O, obj: O) callconv(.c) void {
    const reply: *ClaimedReply = @ptrCast(@alignCast(ctx.?));
    reply.code = eventCode(obj);
    _ = c.sem_post(&reply.entered);
    if (waitMs(&reply.release, 5000)) @atomicStore(u64, &reply.returned, 1, .seq_cst);
}

fn claimedCancelEvent(_: ?*anyopaque, _: O, obj: O) callconv(.c) void {
    const code = eventCode(obj);
    if (code == INVALID) claimed_reply.invalid_after_reply = load(&claimed_reply.returned);
    claimed_events.record(code);
}

fn claimedReplyBeforeCancel(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "claimedReplyBeforeCancel";
    library(case);
    claimed_server.init();
    claimed_events.init();
    need(c.sem_init(&claimed_reply.entered, 0, 0) == 0, "reply entered semaphore");
    need(c.sem_init(&claimed_reply.release, 0, 0) == 0, "reply release semaphore");

    const p = pairWithHandler(&claimed_server, &claimedCancelEvent, null, "op939.cancel.listener");
    const m = message(40);
    const callback = block(&holdClaimedReply, &claimed_reply, null, null);
    xpc_connection_send_message_with_reply(p.client, m, null, callback);
    _Block_release(callback);
    xpc_release(m);
    need(waitMs(&claimed_reply.entered, 3000), "claimed default reply entered");

    xpc_connection_cancel(p.client);
    const early = claimed_events.waitFor(1, 250);
    _ = c.sem_post(&claimed_reply.release);
    const delivered = early or claimed_events.waitFor(1, 3000);
    fact(case, "reply", 41, claimed_reply.code);
    fact(case, "event_while_reply_held", 0, @intFromBool(early));
    fact(case, "event", INVALID, if (delivered) claimed_events.first() else NONE);
    fact(case, "invalid_after_reply", 1, if (delivered) claimed_reply.invalid_after_reply else 0);
    retire(p);
    finalEvents(case);
    conclude(case);
}

// launchd keeps the declared service port across job exit. Use one serial
// target for both callbacks so the order observed is the application order.
var job_name: [96:0]u8 = undefined;
var job_events: Events = undefined;

fn removeJob() void {
    job.removeAll();
}
fn startJob() void {
    _ = c.snprintf(&job_name, job_name.len, "org.rmxos.op922.declared.%d", c.getpid());
    const name = std.mem.sliceTo(&job_name, 0);
    job.start(.{ .label = name, .services = &.{name}, .args = &.{ "--declared-service", name } });
}
const BarrierBlock = extern struct {
    isa: *anyopaque,
    flags: c_int = 0,
    reserved: c_int = 0,
    invoke: *const fn (*const BarrierBlock) callconv(.c) void,
    descriptor: *const Descriptor,
};
const barrier_descriptor = Descriptor{ .reserved = 0, .size = @sizeOf(BarrierBlock) };
// Behind the reply's send. The handler that issues the barrier may hold the
// queue this block needs, so the block exits, and no one waits for it.
fn sent(_: *const BarrierBlock) callconv(.c) void {
    c._exit(0);
}
// By name: a library that only declares xpc_connection_get_egid then fails a
// fact and not the program's link.
fn egidOf(conn: O) u64 {
    const raw = c.dlsym(c.RTLD_DEFAULT, "xpc_connection_get_egid") orelse return NONE;
    const get: *const fn (O) callconv(.c) c.gid_t = @ptrCast(@alignCast(raw));
    return get(conn);
}
fn declaredRequest(_: ?*anyopaque, peer: O, request: O) callconv(.c) void {
    if (xpc_get_type(request) != @as(?*const anyopaque, @ptrCast(&_xpc_type_dictionary))) return;
    if (xpc_dictionary_get_uint64(request, "exit") == 1) c._exit(0);
    if (xpc_dictionary_get_uint64(request, "eventReady") == 1) {
        sendValue(peer, 43);
        return;
    }
    const reply = xpc_dictionary_create_reply(request) orelse c._exit(91);
    xpc_dictionary_set_uint64(reply, "value", 42);
    if (xpc_dictionary_get_uint64(request, "peerIds") == 1) {
        xpc_dictionary_set_uint64(reply, "egid", egidOf(peer));
        xpc_dictionary_set_uint64(reply, "euid", xpc_connection_get_euid(peer));
        xpc_dictionary_set_uint64(reply, "pid", @intCast(xpc_connection_get_pid(peer)));
    }
    xpc_connection_send_message(peer, reply);
    xpc_release(reply);
    if (xpc_dictionary_get_uint64(request, "replyThenExit") == 1) {
        const barrier = BarrierBlock{ .isa = @ptrCast(&_NSConcreteStackBlock), .invoke = &sent, .descriptor = &barrier_descriptor };
        xpc_connection_send_barrier(peer, &barrier);
    }
}
fn declaredPeer(_: ?*anyopaque, _: O, peer: O) callconv(.c) void {
    if (eventCode(peer) != PEER) return;
    setHandler(peer, &declaredRequest, null, null);
    xpc_connection_resume(peer);
}
fn declaredServer(name: [*:0]const u8) noreturn {
    const queue = dispatch_queue_create("op922.declared.server", null);
    const listener = xpc_connection_create_mach_service(name, queue, LISTENER) orelse c._exit(92);
    setHandler(listener, &declaredPeer, null, null);
    xpc_connection_resume(listener);
    while (true) _ = c.pause();
}
fn declareCall(conn: O, key: [*:0]const u8, wants_reply: bool) void {
    const request = xpc_dictionary_create(null, null, 0);
    need(request != null, "create declared service request");
    xpc_dictionary_set_uint64(request, key, 1);
    if (wants_reply) {
        const callback = block(&recordInto, &job_events, null, null);
        xpc_connection_send_message_with_reply(conn, request, null, callback);
        _Block_release(callback);
    } else xpc_connection_send_message(conn, request);
    xpc_release(request);
}
fn expectJobEvent(case: [*:0]const u8, label: [*:0]const u8, index: usize, expected: u64) void {
    fact(case, label, expected, if (waitMs(&job_events.sem, LIMIT_MS)) job_events.log[index] else NONE);
}
fn declaredCase(case: [*:0]const u8, immediate_exit: bool) void {
    library(case);
    startJob();
    job_events.init();
    const queue = dispatch_queue_create("op922.declared.client", null);
    const conn = xpc_connection_create_mach_service(&job_name, queue, 0);
    need(conn != null, "declared service client");
    const end = newEnd("declared_client");
    setHandler(conn, &recordInto, &job_events, end);
    xpc_connection_resume(conn);

    declareCall(conn, if (immediate_exit) "replyThenExit" else "request", true);
    expectJobEvent(case, "first_reply", 0, 42);
    const first_pid = xpc_connection_get_pid(conn);
    fact(case, "server_pid_distinct", 1, @intFromBool(first_pid > 0 and first_pid != c.getpid()));
    if (!immediate_exit) declareCall(conn, "exit", false);
    expectJobEvent(case, "interrupted", 1, INTERRUPTED);
    if (!immediate_exit) {
        declareCall(conn, "request", true);
        expectJobEvent(case, "reconnected_reply", 2, 42);
        const next_pid = xpc_connection_get_pid(conn);
        fact(case, "pid_changed", 1, @intFromBool(next_pid > 0 and next_pid != first_pid and next_pid != c.getpid()));
    }
    fact(case, "quiet_for_one_second", 1, @intFromBool(!waitMs(&job_events.sem, 1000)));
    fact(case, "event_count", if (immediate_exit) 2 else 3, job_events.count());
    xpc_connection_cancel(conn);
    xpc_release(conn);
    dispatch_release(queue);
    finalEvents(case);
    removeJob();
    conclude(case);
}
fn declaredServiceExit(_: [*c]const c.atf_tc_t) callconv(.c) void {
    declaredCase("declaredServiceExit", false);
}
fn replyThenExit(_: [*c]const c.atf_tc_t) callconv(.c) void {
    declaredCase("replyThenExit", true);
}

// ---- peerIds -------------------------------------------------------------------

// The declared job is the server, as root with egid 0; this process is its
// client and takes another egid first. Each side reads the other's ids.
const CLIENT_EGID: c.gid_t = 65534;
const PeerIds = struct { done: c.sem_t = undefined, code: u64 = NONE, egid: u64 = NONE, euid: u64 = NONE, pid: u64 = NONE };
var peer_ids: PeerIds = undefined;
fn peerIdsReply(_: ?*anyopaque, _: O, reply: O) callconv(.c) void {
    peer_ids.code = eventCode(reply);
    if (peer_ids.code < INVALID) {
        peer_ids.egid = xpc_dictionary_get_uint64(reply, "egid");
        peer_ids.euid = xpc_dictionary_get_uint64(reply, "euid");
        peer_ids.pid = xpc_dictionary_get_uint64(reply, "pid");
    }
    _ = c.sem_post(&peer_ids.done);
}
fn peerIds(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "peerIds";
    library(case);
    startJob();
    peer_ids = .{};
    need(c.sem_init(&peer_ids.done, 0, 0) == 0, "reply semaphore");
    job_events.init();
    const own = c.getegid();
    need(own != CLIENT_EGID and c.setegid(CLIENT_EGID) == 0, "the client's own egid");
    const queue = dispatch_queue_create("op128.ids.client", null);
    const conn = xpc_connection_create_mach_service(&job_name, queue, 0);
    need(conn != null, "declared service client");
    setHandler(conn, &recordInto, &job_events, newEnd("declared_client"));
    xpc_connection_resume(conn);
    const request = message(1);
    xpc_dictionary_set_uint64(request, "peerIds", 1);
    const callback = block(&peerIdsReply, null, null, null);
    xpc_connection_send_message_with_reply(conn, request, null, callback);
    _Block_release(callback);
    xpc_release(request);
    const replied = waitMs(&peer_ids.done, 2 * LIMIT_MS);
    fact(case, "reply", 42, if (replied) peer_ids.code else NONE);
    fact(case, "client_egid_at_server", CLIENT_EGID, peer_ids.egid);
    fact(case, "client_euid_at_server", c.geteuid(), peer_ids.euid);
    fact(case, "client_pid_at_server", @intCast(c.getpid()), peer_ids.pid);
    fact(case, "server_egid_at_client", 0, egidOf(conn));
    need(c.setegid(own) == 0, "the egid restored");
    xpc_connection_cancel(conn);
    xpc_release(conn);
    dispatch_release(queue);
    finalEvents(case);
    removeJob();
    conclude(case);
}

// ---- undeclaredListenerInvalid (op-144) ------------------------------------------

// No job declares the name, so the listener's check-in is refused: one INVALID
// for it and nothing more, and the name leads nowhere for a client either.
var undeclared_listener: Events = undefined;
var undeclared_client: Events = undefined;
// The same in a job that declares another name: it exits with REFUSED when the
// listener for name had one INVALID, with 1 when it had something else, or
// nothing. Not 0, which launchctl shows for a job that has not run, too.
const REFUSED = 7;
fn undeclaredServer(name: [*:0]const u8) noreturn {
    const e = &undeclared_listener;
    e.init();
    const l = xpc_connection_create_mach_service(name, null, LISTENER) orelse c._exit(80);
    setHandler(l, &recordInto, e, null);
    xpc_connection_resume(l);
    const refused = e.waitFor(1, LIMIT_MS) and e.first() == INVALID;
    _ = c.usleep(200_000);
    c._exit(if (refused and e.count() == 1) REFUSED else 1);
}
fn undeclaredListenerInvalid(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "undeclaredListenerInvalid";
    library(case);
    var buf: [96]u8 = undefined;
    const n = c.snprintf(&buf, buf.len, "org.rmxos.op144.undeclared.%d", c.getpid());
    need(n > 0 and n < buf.len, "service name");
    const name: [*:0]const u8 = @ptrCast(&buf);
    const listener_events = &undeclared_listener;
    const client_events = &undeclared_client;
    listener_events.init();
    client_events.init();
    const l = xpc_connection_create_mach_service(name, dispatch_queue_create("op144.undeclared.listener", null), LISTENER);
    need(l != null, "listener object");
    setHandler(l, &recordInto, listener_events, newEnd("listener"));
    xpc_connection_resume(l);
    const refused = listener_events.waitFor(1, LIMIT_MS);
    const conn = xpc_connection_create_mach_service(name, dispatch_queue_create("op144.undeclared.client", null), 0);
    need(conn != null, "client object");
    setHandler(conn, &recordInto, client_events, newEnd("client"));
    xpc_connection_resume(conn);
    const absent = client_events.waitFor(1, LIMIT_MS);
    _ = c.usleep(200_000);
    fact(case, "listener_event", INVALID, if (refused) listener_events.first() else NONE);
    fact(case, "listener_events", 1, listener_events.count());
    fact(case, "client_event", INVALID, if (absent) client_events.first() else NONE);
    fact(case, "client_events", 1, client_events.count());
    xpc_connection_cancel(conn);
    xpc_release(conn);
    xpc_connection_cancel(l);
    xpc_release(l);
    var declared: [96]u8 = undefined;
    const label = std.fmt.bufPrint(&declared, "org.rmxos.op171.declared.{d}", .{c.getpid()}) catch unreachable;
    job.start(.{ .label = label, .services = &.{label}, .args = &.{ "--undeclared-server", std.mem.span(name) }, .at_load = true });
    var status: i64 = 0;
    const from = nowMs();
    while (status == 0 and nowMs() - from < 5000) {
        _ = c.usleep(100_000);
        status = job.lastExit(label) orelse 0;
    }
    _ = job.output();
    fact(case, "listener_in_a_job_refused", REFUSED << 8, @bitCast(status));
    finalEvents(case);
    conclude(case);
}

// ---- A client whose peer is cancelled (op-144) -----------------------------------
//
// The client gets one INTERRUPTED at the cancel and nothing more, no INVALID;
// a request that waits gets INTERRUPTED too; the next message makes a new peer.
// Which of the two comes first is not checked. Each case has an anonymous
// listener in this process; three have a named service in a job as well.

// Turns away the first peers, then accepts. An accepted peer keeps its first
// message, or answers an even value with value + 1 and an odd one not at all.
const Turn = struct {
    away: u64 = 0,
    keep: bool = false,
    cancel_at_keep: bool = false, // keep KEEP's message and cancel its peer
    hold: ?*Gate = null, // held in the listener's handler before a cancel
    peers: u64 = 0,
    served: u64 = 0, // messages that reached a peer's handler
    end: ?*End = null, // the last accepted peer's
    accepted: [2]O = .{ null, null },
    kept: O = null,
    got: c.sem_t = undefined,
};
var turn: Turn = .{};
const KEEP = 5;
fn turnPeer(ctx: ?*anyopaque, peer: O, o: O) callconv(.c) void {
    const s: *Turn = @ptrCast(@alignCast(ctx.?));
    const code = eventCode(o);
    if (code >= INVALID) return;
    bump(&s.served);
    if (s.cancel_at_keep and code == KEEP) {
        s.kept = xpc_retain(o);
        xpc_connection_cancel(peer);
    } else if (s.keep) {
        if (s.kept == null) s.kept = xpc_retain(o);
        _ = c.sem_post(&s.got);
    } else if (code % 2 == 0) {
        const r = xpc_dictionary_create_reply(o) orelse return;
        xpc_dictionary_set_uint64(r, "value", code + 1);
        xpc_connection_send_message(peer, r);
        xpc_release(r);
    }
}
fn turnListener(ctx: ?*anyopaque, _: O, o: O) callconv(.c) void {
    const s: *Turn = @ptrCast(@alignCast(ctx.?));
    if (eventCode(o) != PEER) return;
    const n = @atomicRmw(u64, &s.peers, .Add, 1, .seq_cst);
    if (n < s.away) {
        if (s.hold) |g| blockQueue(g);
        xpc_connection_cancel(o);
        return;
    }
    const i: usize = @intCast(n - s.away);
    if (i < s.accepted.len) s.accepted[i] = xpc_retain(o);
    s.end = newEnd("peer");
    setHandler(o, &turnPeer, s, s.end);
    xpc_connection_resume(o);
}
fn turningServer(name: [*:0]const u8, how: Turn) noreturn {
    turn = how;
    const l = xpc_connection_create_mach_service(name, dispatch_queue_create("op144.turning", null), LISTENER) orelse c._exit(92);
    setHandler(l, &turnListener, &turn, null);
    xpc_connection_resume(l);
    while (true) _ = c.pause();
}
var turned_target: O = null; // the anonymous client's target queue
var turned_listener_queue: O = null;
const Turned = struct { listener: O, client: O, port: u32 = 0 };
var turned_events: [2]Events = undefined;
var turned_replies: [2]Events = undefined;
fn turnedAnonymous(case: [*:0]const u8, away: u64, keep: bool) Turned {
    turn = .{ .away = away, .keep = keep };
    need(c.sem_init(&turn.got, 0, 0) == 0, "message semaphore");
    turned_listener_queue = dispatch_queue_create("op144.listener", null);
    const l = xpc_connection_create(null, turned_listener_queue);
    need(l != null, "listener");
    setHandler(l, &turnListener, &turn, newEnd("listener"));
    const e = xpc_endpoint_create(l);
    need(e != null, "listener's endpoint");
    names(&capture_before);
    const conn = xpc_connection_create_from_endpoint(e);
    names(&capture_after);
    need(conn != null, "client from the endpoint");
    // Only when nothing else came or went meanwhile; else 0.
    const port = onlyNew(&capture_before, &capture_after) orelse 0;
    _ = c.printf("xpc_b0 case=%s client_port=%u\n", case, port);
    xpc_release(e);
    turned_events[0].init();
    turned_replies[0].init();
    setHandler(conn, &recordInto, &turned_events[0], newEnd("anonymous_client"));
    if (turned_target != null) xpc_connection_set_target_queue(conn, turned_target);
    xpc_connection_resume(l);
    xpc_connection_resume(conn);
    return .{ .listener = l, .client = conn, .port = port };
}
var turned_name: [96:0]u8 = undefined;
fn turnedNamed() Turned {
    return turnedNamedAs("--turning-server");
}
fn turnedNamedAs(role: []const u8) Turned {
    _ = c.snprintf(&turned_name, turned_name.len, "org.rmxos.op144.turning.%d", c.getpid());
    const name = std.mem.sliceTo(&turned_name, 0);
    job.start(.{ .label = name, .services = &.{name}, .args = &.{ role, name } });
    turned_events[1].init();
    turned_replies[1].init();
    const conn = xpc_connection_create_mach_service(&turned_name, dispatch_queue_create("op144.named", null), 0);
    need(conn != null, "client of the service");
    setHandler(conn, &recordInto, &turned_events[1], newEnd("named_client"));
    xpc_connection_resume(conn);
    return .{ .listener = null, .client = conn };
}
fn retireTurned(p: Turned) void {
    xpc_connection_cancel(p.client);
    xpc_release(p.client);
    if (p.listener == null) return;
    for (&turn.accepted) |*x| if (x.* != null) {
        xpc_connection_cancel(x.*);
        xpc_release(x.*);
        x.* = null;
    };
    xpc_connection_cancel(p.listener);
    xpc_release(p.listener);
}
const QUIET_AFTER = 300;
// The client's one event, and nothing after it for a while.
fn oneInterruption(case: [*:0]const u8, comptime kind: []const u8, e: *Events, told: bool) void {
    _ = c.usleep(QUIET_AFTER * 1000);
    fact(case, kind ++ "_event", INTERRUPTED, if (told) e.first() else NONE);
    fact(case, kind ++ "_events", 1, e.count());
}
fn turnedPlain(case: [*:0]const u8, comptime kind: []const u8, i: usize, conn: O) void {
    sendValue(conn, 1);
    oneInterruption(case, kind, &turned_events[i], turned_events[i].waitFor(1, 2 * LIMIT_MS));
}
fn peerTurnedAway(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "peerTurnedAway";
    library(case);
    const a = turnedAnonymous(case, 1, false);
    turnedPlain(case, "anonymous", 0, a.client);
    retireTurned(a);
    const n = turnedNamed();
    turnedPlain(case, "named", 1, n.client);
    retireTurned(n);
    finalEvents(case);
    conclude(case);
}
fn turnedRequest(case: [*:0]const u8, comptime kind: []const u8, i: usize, conn: O) void {
    const replies = &turned_replies[i];
    sendWithReply(conn, 2, replies);
    const done = replies.waitFor(1, 2 * LIMIT_MS);
    const told = turned_events[i].waitFor(1, LIMIT_MS);
    oneInterruption(case, kind, &turned_events[i], told);
    fact(case, kind ++ "_reply", INTERRUPTED, if (done) replies.first() else NONE);
    fact(case, kind ++ "_replies", 1, replies.count());
}
fn peerTurnedAwayRequest(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "peerTurnedAwayRequest";
    library(case);
    const a = turnedAnonymous(case, 1, false);
    turnedRequest(case, "anonymous", 0, a.client);
    retireTurned(a);
    const n = turnedNamed();
    turnedRequest(case, "named", 1, n.client);
    retireTurned(n);
    finalEvents(case);
    conclude(case);
}
// After the INTERRUPTED, the next message on the same connection reaches the
// listener as a new peer, which answers it.
fn turnedAgain(case: [*:0]const u8, comptime kind: []const u8, i: usize, conn: O) void {
    const replies = &turned_replies[i];
    sendValue(conn, 1);
    const told = turned_events[i].waitFor(1, 2 * LIMIT_MS);
    sendWithReply(conn, 4, replies);
    const done = replies.waitFor(1, LIMIT_MS);
    oneInterruption(case, kind, &turned_events[i], told);
    fact(case, kind ++ "_next_reply", 5, if (done) replies.first() else NONE);
    fact(case, kind ++ "_next_replies", 1, replies.count());
}
fn sendAfterInterrupted(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "sendAfterInterrupted";
    library(case);
    const a = turnedAnonymous(case, 1, false);
    turnedAgain(case, "anonymous", 0, a.client);
    fact(case, "anonymous_peers", 2, load(&turn.peers));
    retireTurned(a);
    const n = turnedNamed();
    turnedAgain(case, "named", 1, n.client);
    retireTurned(n);
    finalEvents(case);
    conclude(case);
}
// Anyone with a right to the client's port can send it the notification's ID.
// Only the kernel's counts: this one, from the case, says nothing.
fn forgeNotice(port: u32) c_int {
    var n = std.mem.zeroes(c.mach_no_senders_notification_t);
    n.not_header.msgh_bits = c.MACH_MSGH_BITS(c.MACH_MSG_TYPE_MAKE_SEND, 0);
    n.not_header.msgh_size = @offsetOf(c.mach_no_senders_notification_t, "trailer");
    n.not_header.msgh_remote_port = port;
    n.not_header.msgh_id = c.MACH_NOTIFY_NO_SENDERS;
    n.not_count = 1000;
    return c.mach_msg(&n.not_header, c.MACH_SEND_MSG | c.MACH_SEND_TIMEOUT, n.not_header.msgh_size, 0, 0, 1000, 0);
}
fn peerCancelledAfterAnswer(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "peerCancelledAfterAnswer";
    library(case);
    const a = turnedAnonymous(case, 0, false);
    const e = &turned_events[0];
    const replies = &turned_replies[0];
    sendWithReply(a.client, 2, replies);
    fact(case, "answer", 3, if (replies.waitFor(1, LIMIT_MS)) replies.first() else NONE);
    need(a.port != 0, "the client's port");
    fact(case, "forged_notice_sent", 0, @bitCast(@as(i64, forgeNotice(a.port))));
    _ = c.usleep(QUIET_AFTER * 1000);
    fact(case, "events_before_cancel", 0, e.count());
    need(turn.accepted[0] != null, "the server's peer");
    xpc_connection_cancel(turn.accepted[0]);
    oneInterruption(case, "anonymous", e, e.waitFor(1, LIMIT_MS));
    sendWithReply(a.client, 4, replies);
    const again = replies.waitFor(1, LIMIT_MS);
    fact(case, "next_answer", 5, if (again) replies.log[1] else NONE);
    _ = c.usleep(QUIET_AFTER * 1000);
    fact(case, "answers", 2, replies.count());
    fact(case, "events_at_end", 1, e.count());
    fact(case, "peers", 2, load(&turn.peers));
    retireTurned(a);
    finalEvents(case);
    conclude(case);
}
// The server still holds the request when it cancels the peer.
fn peerCancelledMessageKept(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "peerCancelledMessageKept";
    library(case);
    const a = turnedAnonymous(case, 0, true);
    const e = &turned_events[0];
    const replies = &turned_replies[0];
    sendWithReply(a.client, 2, replies);
    need(waitMs(&turn.got, LIMIT_MS), "the server has the request");
    _ = c.usleep(QUIET_AFTER * 1000);
    fact(case, "events_before_cancel", 0, e.count() + replies.count());
    xpc_connection_cancel(turn.accepted[0]);
    const told = e.waitFor(1, LIMIT_MS);
    const done = replies.waitFor(1, LIMIT_MS);
    oneInterruption(case, "anonymous", e, told);
    fact(case, "reply", INTERRUPTED, if (done) replies.first() else NONE);
    fact(case, "replies", 1, replies.count());
    fact(case, "message_kept", 2, xpc_dictionary_get_uint64(turn.kept, "value"));
    // Its release brings nothing more.
    xpc_release(turn.kept);
    _ = c.usleep(QUIET_AFTER * 1000);
    fact(case, "events_at_end", 2, e.count() + replies.count());
    retireTurned(a);
    finalEvents(case);
    conclude(case);
}

// ---- xpc_main (op-144) -------------------------------------------------------------
//
// This program is the service: with --main it calls xpc_main(), in a job or
// not. Its handler takes connections by their number: 0, 1 and 2 are served,
// 3 is cancelled, and 4 is activated 200 ms after the handler has returned.
extern fn xpc_main(*const fn (O) callconv(.c) void) noreturn;
extern fn dispatch_after_f(u64, O, ?*anyopaque, *const fn (?*anyopaque) callconv(.c) void) void;
extern fn dispatch_time(u64, i64) u64;
extern fn dispatch_get_global_queue(c_long, c_ulong) O;
extern var _dispatch_main_q: u8;
const LATE_MS = 200;
var main_calls: u64 = 0;
var main_on_main: u64 = 0;
var main_block: u64 = 0;
fn onMainQueue() bool {
    return dispatch_get_current_queue() == @as(O, @ptrCast(&_dispatch_main_q));
}
fn mainBlock(_: ?*anyopaque) callconv(.c) void {
    if (onMainQueue()) bump(&main_block);
}
fn mainPeer(_: ?*anyopaque, peer: O, o: O) callconv(.c) void {
    const code = eventCode(o);
    if (code >= INVALID) return;
    const r = xpc_dictionary_create_reply(o) orelse return;
    xpc_dictionary_set_uint64(r, "value", code + 1);
    xpc_dictionary_set_uint64(r, "calls", load(&main_calls));
    xpc_dictionary_set_uint64(r, "on_main", load(&main_on_main));
    xpc_dictionary_set_uint64(r, "block", load(&main_block));
    xpc_connection_send_message(peer, r);
    xpc_release(r);
}
fn activateLate(ctx: ?*anyopaque) callconv(.c) void {
    setHandler(ctx, &mainPeer, null, null);
    xpc_connection_resume(ctx);
    xpc_release(ctx);
}
fn mainHandler(peer: O) callconv(.c) void {
    const n = @atomicRmw(u64, &main_calls, .Add, 1, .seq_cst);
    if (onMainQueue()) bump(&main_on_main);
    if (n == 0) dispatch_async_f(@ptrCast(&_dispatch_main_q), null, &mainBlock);
    switch (n) {
        3 => xpc_connection_cancel(peer),
        4 => dispatch_after_f(dispatch_time(0, LATE_MS * 1_000_000), dispatch_get_global_queue(0, 0), xpc_retain(peer), &activateLate),
        else => {
            setHandler(peer, &mainPeer, null, null);
            xpc_connection_resume(peer);
        },
    }
}
fn mainRole() noreturn {
    // Two cases want its abort(), and no core file.
    const none = c.struct_rlimit{ .rlim_cur = 0, .rlim_max = 0 };
    _ = c.setrlimit(c.RLIMIT_CORE, &none);
    xpc_main(&mainHandler);
}
fn abortedBy(status: ?i64) bool {
    const s = status orelse return false;
    return s & 0x7f == c.SIGABRT;
}
// One line, and what it is about.
fn oneLine(case: [*:0]const u8, comptime kind: []const u8, text: []const u8, about: []const u8) void {
    fact(case, kind ++ "_stderr_lines", 1, std.mem.count(u8, text, "\n"));
    fact(case, kind ++ "_says_why", 1, @intFromBool(std.mem.indexOf(u8, text, about) != null));
}
fn mainFromShell(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "mainFromShell";
    library(case);
    var p: [2]c_int = undefined;
    need(c.pipe(&p) == 0, "pipe");
    const self = job.selfPath();
    const pid = c.fork();
    need(pid >= 0, "fork");
    if (pid == 0) {
        _ = c.dup2(p[1], 2);
        const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", "exec \"$0\" --main", self };
        _ = c.execv("/bin/sh", @ptrCast(&argv));
        c._exit(127);
    }
    _ = c.close(p[1]);
    var status: c_int = 0;
    var reaped: c_int = 0;
    const start = nowMs();
    while (reaped == 0 and nowMs() - start < 3000) {
        reaped = c.waitpid(pid, &status, c.WNOHANG);
        if (reaped == 0) _ = c.usleep(10_000);
    }
    if (reaped == 0) {
        _ = c.kill(pid, c.SIGKILL);
        _ = c.waitpid(pid, &status, 0);
    }
    var text: [1024]u8 = undefined;
    const n = c.read(p[0], &text, text.len);
    const said = text[0..if (n > 0) @intCast(n) else 0];
    _ = c.printf("xpc_b0 case=%s stderr=%.*s\n", case, @as(c_int, @intCast(said.len)), said.ptr);
    fact(case, "shell_aborted", 1, @intFromBool(reaped == pid and abortedBy(status)));
    oneLine(case, "shell", said, "not a launchd job");
    conclude(case);
}
fn mainRefused(case: [*:0]const u8, comptime kind: []const u8, services: []const []const u8, label: []const u8, about: []const u8) void {
    job.start(.{ .label = label, .services = services, .args = &.{"--main"}, .at_load = true });
    const status = job.waitFailure(label, 3000);
    const said = job.output();
    fact(case, kind ++ "_aborted", 1, @intFromBool(abortedBy(status)));
    oneLine(case, kind, said, about);
}
fn mainWithoutOneName(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "mainWithoutOneName";
    library(case);
    var buffers: [4][96]u8 = undefined;
    var text: [4][]const u8 = undefined;
    for (&buffers, &text, [_][]const u8{ "none", "two", "a", "b" }) |*b, *t, tag|
        t.* = std.fmt.bufPrint(b, "org.rmxos.op144.main.{s}.{d}", .{ tag, c.getpid() }) catch unreachable;
    mainRefused(case, "none", &.{}, text[0], "lists 0 names under MachServices");
    mainRefused(case, "two", text[2..4], text[1], "lists 2 names under MachServices");
    conclude(case);
}
const MainReply = struct {
    done: c.sem_t = undefined,
    code: u64 = NONE,
    n: u64 = 0,
    ms: u64 = 0,
    calls: u64 = NONE,
    on_main: u64 = NONE,
    block: u64 = NONE,
};
var main_replies: [7]MainReply = undefined;
var main_events: [4]Events = undefined;
var main_name: [96:0]u8 = undefined;
fn mainReply(ctx: ?*anyopaque, _: O, o: O) callconv(.c) void {
    const r: *MainReply = @ptrCast(@alignCast(ctx.?));
    r.code = eventCode(o);
    r.ms = nowMs();
    if (r.code < INVALID) {
        r.calls = xpc_dictionary_get_uint64(o, "calls");
        r.on_main = xpc_dictionary_get_uint64(o, "on_main");
        r.block = xpc_dictionary_get_uint64(o, "block");
    }
    bump(&r.n);
    _ = c.sem_post(&r.done);
}
fn mainClient(name: [*:0]const u8, i: usize) O {
    main_events[i].init();
    const conn = xpc_connection_create_mach_service(name, null, 0);
    need(conn != null, "client");
    setHandler(conn, &recordInto, &main_events[i], newEnd("main_client"));
    xpc_connection_resume(conn);
    return conn;
}
fn mainAsk(conn: O, value: u64, i: usize) *MainReply {
    const r = &main_replies[i];
    r.* = .{};
    need(c.sem_init(&r.done, 0, 0) == 0, "reply semaphore");
    const m = message(value);
    const b = block(&mainReply, r, null, null);
    xpc_connection_send_message_with_reply(conn, m, null, b);
    _Block_release(b);
    xpc_release(m);
    return r;
}
fn answer(r: *MainReply) u64 {
    return if (waitMs(&r.done, 2 * LIMIT_MS)) r.code else NONE;
}
// The second client, a process of its own: 0 when its request was answered.
fn mainClientRole(name: [*:0]const u8) c_int {
    _ = c.alarm(10);
    const conn = mainClient(name, 0);
    const code = answer(mainAsk(conn, 30, 0));
    xpc_connection_cancel(conn);
    xpc_release(conn);
    _ = awaitEnds(2000);
    return if (code == 31) 0 else 3;
}
fn mainAsJob(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "mainAsJob";
    library(case);
    _ = c.snprintf(&main_name, main_name.len, "org.rmxos.op144.main.%d", c.getpid());
    const name = std.mem.sliceTo(&main_name, 0);
    job.start(.{ .label = name, .services = &.{name}, .args = &.{"--main"} });
    // Two connections of this client.
    const first = mainClient(name, 0);
    const served = answer(mainAsk(first, 10, 0));
    fact(case, "first_reply", 11, served);
    if (served != 11) {
        xpc_connection_cancel(first);
        xpc_release(first);
        _ = job.output();
        conclude(case);
    }
    const second = mainClient(name, 1);
    fact(case, "second_reply", 21, answer(mainAsk(second, 20, 1)));
    // A second client.
    const self = job.selfPath();
    const pid = c.fork();
    need(pid >= 0, "fork");
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ self, "--main-client", name };
        _ = c.execv(self, @ptrCast(&argv));
        c._exit(127);
    }
    var status: c_int = -1;
    need(c.waitpid(pid, &status, 0) == pid, "wait for the second client");
    fact(case, "second_client_status", 0, @intCast(status));
    // A connection that the handler cancels.
    const turned = mainClient(name, 2);
    const lost = mainAsk(turned, 40, 2);
    fact(case, "cancelled_reply", INTERRUPTED, answer(lost));
    const told = main_events[2].waitFor(1, LIMIT_MS);
    fact(case, "cancelled_event", INTERRUPTED, if (told) main_events[2].first() else NONE);
    // Two requests at once, on one the handler does not activate itself.
    const late = mainClient(name, 3);
    const sent_ms = nowMs();
    const one = mainAsk(late, 50, 3);
    const two = mainAsk(late, 60, 4);
    fact(case, "late_first_reply", 51, answer(one));
    fact(case, "late_second_reply", 61, answer(two));
    _ = c.printf("xpc_b0 case=%s late_ms=%llu,%llu\n", case, one.ms -| sent_ms, two.ms -| sent_ms);
    fact(case, "held_until_activated", 1, @intFromBool(one.ms -| sent_ms >= LATE_MS and two.ms -| sent_ms >= LATE_MS));
    // What the service counted.
    const stats = mainAsk(first, 70, 5);
    fact(case, "last_reply", 71, answer(stats));
    fact(case, "handler_calls", 5, stats.calls);
    fact(case, "handler_calls_on_main_queue", 0, stats.on_main);
    fact(case, "main_queue_block_ran", 1, stats.block);
    var replies: u64 = 0;
    for (main_replies[0..6]) |*r| replies += load(&r.n);
    fact(case, "replies", 6, replies);
    fact(case, "events", 1, main_events[0].count() + main_events[1].count() + main_events[2].count() + main_events[3].count());
    for ([_]O{ first, second, turned, late }) |conn| {
        xpc_connection_cancel(conn);
        xpc_release(conn);
    }
    finalEvents(case);
    conclude(case);
}

// ---- What goes with a peer (op-148u, op-154u) ---------------------------------------
//
// What the client sent before the cancel is lost with the peer: it makes no
// second peer and is not delivered. The listener's handler holds its queue
// until a second message is on its port, and only then cancels the peer.
extern fn xpc_dictionary_set_value(O, [*:0]const u8, O) void;
extern fn xpc_dictionary_get_value(O, [*:0]const u8) O;
const OutBlock = extern struct {
    isa: *anyopaque,
    flags: c_int = 0,
    reserved: c_int = 0,
    invoke: *const fn (*const OutBlock) callconv(.c) void,
    descriptor: *const Descriptor,
    done: *c.sem_t,
};
const out_descriptor = Descriptor{ .reserved = 0, .size = @sizeOf(OutBlock) };
fn outInvoke(b: *const OutBlock) callconv(.c) void {
    _ = c.sem_post(b.done);
}
var out_done: c.sem_t = undefined;
// Until every message sent so far on conn is with the kernel.
fn awaitOut(conn: O) void {
    need(c.sem_init(&out_done, 0, 0) == 0, "barrier semaphore");
    const b = OutBlock{ .isa = @ptrCast(&_NSConcreteStackBlock), .invoke = &outInvoke, .descriptor = &out_descriptor, .done = &out_done };
    xpc_connection_send_barrier(conn, @ptrCast(&b));
    need(waitMs(&out_done, LIMIT_MS), "the messages went out");
}
fn initGate(g: *Gate) void {
    g.* = .{};
    need(c.sem_init(&g.entered, 0, 0) == 0 and c.sem_init(&g.release, 0, 0) == 0, "gate");
}
var behind_gate: Gate = .{};
var behind_next: [2]Events = undefined;
fn behindCancelled(case: [*:0]const u8, comptime kind: []const u8, comptime requests: bool) void {
    const a = turnedAnonymous(case, 1, false);
    const next = &behind_next[@intFromBool(requests)];
    next.init();
    turned_replies[1].init();
    initGate(&behind_gate);
    turn.hold = &behind_gate;
    if (requests) sendWithReply(a.client, 2, &turned_replies[0]) else sendValue(a.client, 2);
    need(waitMs(&behind_gate.entered, LIMIT_MS), "the listener has the first message");
    if (requests) sendWithReply(a.client, 4, &turned_replies[1]) else sendValue(a.client, 4);
    awaitOut(a.client);
    _ = c.sem_post(&behind_gate.release);
    const e = &turned_events[0];
    oneInterruption(case, kind, e, e.waitFor(1, LIMIT_MS));
    fact(case, kind ++ "_peers", 1, load(&turn.peers));
    fact(case, kind ++ "_delivered", 0, load(&turn.served));
    if (requests) for (&turned_replies) |*r| {
        fact(case, kind ++ "_reply", INTERRUPTED, r.first());
        fact(case, kind ++ "_replies", 1, r.count());
    };
    // The connection goes on with a new peer.
    sendWithReply(a.client, 6, next);
    fact(case, kind ++ "_next_reply", 7, if (next.waitFor(1, LIMIT_MS)) next.first() else NONE);
    fact(case, kind ++ "_peers_after", 2, load(&turn.peers));
    fact(case, kind ++ "_events_at_end", 1, e.count());
    retireTurned(a);
    _ = awaitEnds(LIMIT_MS);
}
fn messagesBehindCancelledPeer(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "messagesBehindCancelledPeer";
    library(case);
    behindCancelled(case, "messages", false);
    behindCancelled(case, "requests", true);
    finalEvents(case);
    conclude(case);
}

// A message and a request sent after the cancel, while the client's target
// queue keeps the news of it waiting. Both are lost with the old peer, as on
// macOS: the client gets one INTERRUPTED and so does the request, and neither
// makes a new peer. Which of the two comes first is not checked.
var late_gate: Gate = .{};
var late_reply: Events = undefined;
var late_next: Events = undefined;
fn sendAfterPeerCancelled(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "sendAfterPeerCancelled";
    library(case);
    late_reply.init();
    late_next.init();
    turned_target = dispatch_queue_create("op144.late", null);
    const a = turnedAnonymous(case, 0, false);
    const e = &turned_events[0];
    sendWithReply(a.client, 2, &turned_replies[0]);
    fact(case, "answer", 3, if (turned_replies[0].waitFor(1, LIMIT_MS)) turned_replies[0].first() else NONE);
    initGate(&late_gate);
    dispatch_async_f(turned_target, &late_gate, &blockQueue);
    need(waitMs(&late_gate.entered, LIMIT_MS), "the target queue is held");
    xpc_connection_cancel(turn.accepted[0]);
    // The peer's rights go on a queue of its own.
    _ = c.usleep(100_000);
    sendValue(a.client, 1);
    sendWithReply(a.client, 4, &late_reply);
    _ = c.usleep(200_000);
    fact(case, "events_while_held", 0, e.count() + late_reply.count());
    _ = c.sem_post(&late_gate.release);
    oneInterruption(case, "client", e, e.waitFor(1, LIMIT_MS));

    const code = late_reply.first();
    _ = c.printf("xpc_b0 case=%s request_outcome=%llu peers=%llu delivered=%llu\n", case, code, load(&turn.peers), load(&turn.served));
    fact(case, "request_outcomes", 1, late_reply.count());
    fact(case, "request_error", INTERRUPTED, code);
    fact(case, "peers_then", 1, load(&turn.peers));
    fact(case, "delivered_then", 1, load(&turn.served));
    sendWithReply(a.client, 6, &late_next);
    fact(case, "next_reply", 7, if (late_next.waitFor(1, LIMIT_MS)) late_next.first() else NONE);
    _ = c.usleep(QUIET_AFTER * 1000);
    fact(case, "events_at_end", 1, e.count());
    fact(case, "request_outcomes_at_end", 1, late_reply.count());
    retireTurned(a);
    finalEvents(case);
    conclude(case);
}

// A thread of the client sends without a pause, so a right to the client's
// port is always on its way and the kernel never reports the cancel. The
// server answers one request, keeps a second one and cancels the peer.
const Sender = struct {
    conn: O,
    stop: u64 = 0,
    sent: u64 = 0,
    thread: c.pthread_t = undefined,
};
const DEEP = 512;
// Each message that waits on the send queue holds a reference on its object
// (struct xpc_object's xo_refcnt), so the thread can keep some there without a
// barrier, which would pause the sending.
fn unsent(m: O) u32 {
    const words: [*]const u32 = @ptrCast(@alignCast(m.?));
    return @atomicLoad(u32, &words[1], .seq_cst) - 1;
}
fn sendWithoutPause(ctx: ?*anyopaque) callconv(.c) ?*anyopaque {
    const s: *Sender = @ptrCast(@alignCast(ctx.?));
    const m = message(1);
    while (load(&s.stop) == 0) {
        if (unsent(m) >= DEEP) {
            _ = c.usleep(100);
            continue;
        }
        xpc_connection_send_message(s.conn, m);
        bump(&s.sent);
    }
    xpc_release(m);
    return null;
}
const Busy = struct { answer: Events = undefined, kept: Events = undefined, next: Events = undefined, sender: Sender = undefined };
var busy: [2]Busy = undefined;
fn cancelBusy(case: [*:0]const u8, comptime kind: []const u8, x: *Busy, p: Turned, e: *Events) void {
    x.answer.init();
    x.kept.init();
    x.next.init();
    x.sender = .{ .conn = p.client };
    const s = &x.sender;
    sendWithReply(p.client, 2, &x.answer);
    fact(case, kind ++ "_answer", 3, if (x.answer.waitFor(1, 2 * LIMIT_MS)) x.answer.first() else NONE);
    need(c.pthread_create(&s.thread, null, &sendWithoutPause, s) == 0, "sending thread");
    while (load(&s.sent) < 2 * DEEP) _ = c.usleep(1_000);
    fact(case, kind ++ "_events_before", 0, e.count());
    sendWithReply(p.client, KEEP, &x.kept);
    const start = nowMs();
    const told = e.waitFor(1, 2000);
    const took = nowMs() - start;
    const sent_then = load(&s.sent);
    fact(case, kind ++ "_event_within_2s", 1, @intFromBool(told));
    fact(case, kind ++ "_kept_error", INTERRUPTED, if (x.kept.waitFor(1, LIMIT_MS)) x.kept.first() else NONE);
    sendWithReply(p.client, 6, &x.next);
    fact(case, kind ++ "_next_reply", 7, if (x.next.waitFor(1, LIMIT_MS)) x.next.first() else NONE);
    oneInterruption(case, kind, e, told);
    fact(case, kind ++ "_still_sending", 1, @intFromBool(load(&s.sent) > sent_then));
    @atomicStore(u64, &s.stop, 1, .seq_cst);
    need(c.pthread_join(s.thread, null) == 0, "sending thread's end");
    _ = c.usleep(QUIET_AFTER * 1000);
    fact(case, kind ++ "_events_at_end", 1, e.count());
    fact(case, kind ++ "_kept_outcomes", 1, x.kept.count());
    fact(case, kind ++ "_next_outcomes", 1, x.next.count());
    _ = c.printf("xpc_b0 case=%s %s sent=%llu event_after_ms=%llu\n", case, @as([*:0]const u8, kind ++ ""), load(&s.sent), took);
}
fn cancelWhileClientSends(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "cancelWhileClientSends";
    library(case);
    const a = turnedAnonymous(case, 0, false);
    turn.cancel_at_keep = true;
    cancelBusy(case, "anonymous", &busy[0], a, &turned_events[0]);
    fact(case, "anonymous_peers", 2, load(&turn.peers));
    xpc_release(turn.kept);
    retireTurned(a);
    const n = turnedNamedAs("--keeping-server");
    cancelBusy(case, "named", &busy[1], n, &turned_events[1]);
    retireTurned(n);
    finalEvents(case);
    conclude(case);
}

// The server's process: answers an even value, keeps an odd one, hands out
// its anonymous listener's endpoint for ENDPOINT, and exits on EXIT.
const ENDPOINT = 8;
const EXIT = 100;
var exiting_anonymous: O = null;
fn exitingPeer(_: ?*anyopaque, peer: O, o: O) callconv(.c) void {
    const code = eventCode(o);
    if (code >= INVALID) return;
    if (code == EXIT) c._exit(0);
    if (code % 2 != 0) {
        _ = xpc_retain(o);
        return;
    }
    const r = xpc_dictionary_create_reply(o) orelse return;
    xpc_dictionary_set_uint64(r, "value", code + 1);
    if (code == ENDPOINT) {
        const e = xpc_endpoint_create(exiting_anonymous);
        xpc_dictionary_set_value(r, "ep", e);
        xpc_release(e);
    }
    xpc_connection_send_message(peer, r);
    xpc_release(r);
}
fn exitingListener(_: ?*anyopaque, _: O, o: O) callconv(.c) void {
    if (eventCode(o) != PEER) return;
    setHandler(o, &exitingPeer, null, null);
    xpc_connection_resume(o);
}
fn exitingServer(name: [*:0]const u8) noreturn {
    _ = c.alarm(20);
    exiting_anonymous = xpc_connection_create(null, null) orelse c._exit(91);
    setHandler(exiting_anonymous, &exitingListener, null, null);
    xpc_connection_resume(exiting_anonymous);
    const l = xpc_connection_create_mach_service(name, null, LISTENER) orelse c._exit(92);
    setHandler(l, &exitingListener, null, null);
    xpc_connection_resume(l);
    while (true) _ = c.pause();
}
const Exiting = struct { events: Events = undefined, warm: Events = undefined, reply: Events = undefined };
var exiting: [4]Exiting = undefined;
var exiting_names: [2][96:0]u8 = undefined;
fn exitingClient(i: usize) O {
    const name = std.fmt.bufPrintZ(&exiting_names[i], "org.rmxos.op144.exiting.{d}.{d}", .{ i, c.getpid() }) catch unreachable;
    job.start(.{ .label = name, .services = &.{name}, .args = &.{ "--exiting-server", name } });
    const conn = xpc_connection_create_mach_service(name.ptr, null, 0);
    need(conn != null, "client of the service");
    return conn;
}
fn startExiting(x: *Exiting, conn: O, label: [*:0]const u8) void {
    x.events.init();
    x.warm.init();
    x.reply.init();
    setHandler(conn, &recordInto, &x.events, newEnd(label));
    xpc_connection_resume(conn);
}
// One answer, a request that waits or none, and the server's end.
fn endServer(case: [*:0]const u8, comptime kind: []const u8, x: *Exiting, conn: O, waiting: bool) void {
    sendWithReply(conn, 2, &x.warm);
    fact(case, kind ++ "_answer", 3, if (x.warm.waitFor(1, 2 * LIMIT_MS)) x.warm.first() else NONE);
    if (waiting) sendWithReply(conn, 3, &x.reply);
    sendValue(conn, EXIT);
}
fn serverExits(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "serverExits";
    library(case);
    inline for (.{ "idle", "waiting" }, 0..) |kind, i| {
        const x = &exiting[i];
        const conn = exitingClient(i);
        startExiting(x, conn, "named_client");
        endServer(case, kind, x, conn, i == 1);
        const told = x.events.waitFor(1, 2 * LIMIT_MS);
        if (i == 1) _ = x.reply.waitFor(1, LIMIT_MS);
        oneInterruption(case, kind, &x.events, told);
        fact(case, kind ++ "_errors", i, x.reply.count());
        if (i == 1) fact(case, kind ++ "_error", INTERRUPTED, x.reply.first());
        xpc_connection_cancel(conn);
        xpc_release(conn);
    }
    finalEvents(case);
    conclude(case);
}
// INVALID comes without a send and is the last event. One INTERRUPTED may
// come before it; the request that waits gets one error, either of the two.
fn lastInvalid(case: [*:0]const u8, comptime kind: []const u8, e: *Events, reply: ?*Events) void {
    const start = nowMs();
    while (nowMs() - start < 2 * LIMIT_MS) {
        const n: usize = @intCast(e.count());
        if (n > 0 and n <= e.log.len and e.log[n - 1] == INVALID) break;
        _ = c.usleep(5_000);
    }
    if (reply) |r| _ = r.waitFor(1, LIMIT_MS);
    _ = c.usleep(QUIET_AFTER * 1000);
    const n: usize = @intCast(@min(e.count(), e.log.len));
    fact(case, kind ++ "_last_event", INVALID, if (n > 0) e.log[n - 1] else NONE);
    fact(case, kind ++ "_one_before_it_at_most", 1, @intFromBool(n == 1 or (n == 2 and e.log[0] == INTERRUPTED)));
    _ = c.printf("xpc_b0 case=%s %s events=%llu\n", case, @as([*:0]const u8, kind ++ ""), @as(u64, n));
    const r = reply orelse return;
    fact(case, kind ++ "_errors", 1, r.count());
    fact(case, kind ++ "_error_is_one_of_two", 1, @intFromBool(r.first() == INVALID or r.first() == INTERRUPTED));
}
const EndpointReply = struct { done: c.sem_t = undefined, conn: O = null };
fn takeEndpoint(ctx: ?*anyopaque, _: O, o: O) callconv(.c) void {
    const r: *EndpointReply = @ptrCast(@alignCast(ctx.?));
    if (eventCode(o) == ENDPOINT + 1) r.conn = xpc_connection_create_from_endpoint(xpc_dictionary_get_value(o, "ep"));
    _ = c.sem_post(&r.done);
}
var endpoint_replies: [2]EndpointReply = undefined;
fn anonymousServerExits(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "anonymousServerExits";
    library(case);
    inline for (.{ "idle", "waiting" }, 0..) |kind, i| {
        const named = exitingClient(i);
        startExiting(&exiting[2 + i], named, "named_client");
        const r = &endpoint_replies[i];
        r.* = .{};
        need(c.sem_init(&r.done, 0, 0) == 0, "endpoint semaphore");
        const m = message(ENDPOINT);
        const b = block(&takeEndpoint, r, null, null);
        xpc_connection_send_message_with_reply(named, m, null, b);
        _Block_release(b);
        xpc_release(m);
        need(waitMs(&r.done, 2 * LIMIT_MS) and r.conn != null, "the other process's endpoint");
        const x = &exiting[i];
        startExiting(x, r.conn, "endpoint_client");
        endServer(case, kind, x, r.conn, i == 1);
        lastInvalid(case, kind, &x.events, if (i == 1) &x.reply else null);
        for ([_]O{ named, r.conn }) |conn| {
            xpc_connection_cancel(conn);
            xpc_release(conn);
        }
    }
    // The same when the listener is cancelled while its peer lives; the peer
    // ends too.
    inline for (.{ "listener_cancelled_idle", "listener_cancelled_waiting" }, 0..) |kind, i| {
        const a = turnedAnonymous(case, 0, i == 1);
        const replies = &turned_replies[0];
        sendWithReply(a.client, 2, replies);
        if (i == 1) {
            need(waitMs(&turn.got, LIMIT_MS), "the server has the request");
        } else fact(case, kind ++ "_answer", 3, if (replies.waitFor(1, LIMIT_MS)) replies.first() else NONE);
        xpc_connection_cancel(a.listener);
        lastInvalid(case, kind, &turned_events[0], if (i == 1) replies else null);
        fact(case, kind ++ "_peer_ended", 1, @intFromBool(awaitEnd(turn.end.?, LIMIT_MS)));
        if (i == 1) xpc_release(turn.kept);
        retireTurned(a);
        _ = awaitEnds(LIMIT_MS);
    }
    finalEvents(case);
    conclude(case);
}

// ---- receivedDictionaryCount (op-160u) ---------------------------------------------
//
// A dictionary holds what was sent and no key of libxpc's own: as it is
// received, as a new reply, as that reply when it arrives, and as a received
// dictionary sent on inside another.
extern fn xpc_dictionary_get_count(O) usize;
extern fn xpc_dictionary_apply(O, *const anyopaque) bool;
const Shown = struct { count: u64 = NONE, keys: u64 = 0, ours: u64 = 0 };
const ShowBlock = extern struct {
    isa: *anyopaque,
    flags: c_int = 0,
    reserved: c_int = 0,
    invoke: *const fn (*const ShowBlock, [*:0]const u8, O) callconv(.c) bool,
    descriptor: *const Descriptor,
    shown: *Shown,
};
const show_descriptor = Descriptor{ .reserved = 0, .size = @sizeOf(ShowBlock) };
fn showKey(b: *const ShowBlock, key: [*:0]const u8, _: O) callconv(.c) bool {
    b.shown.keys += 1;
    for ([_][]const u8{ "value", "first", "second", "inner" }) |k| if (std.mem.eql(u8, std.mem.span(key), k)) {
        b.shown.ours += 1;
    };
    return true;
}
fn show(o: O) Shown {
    if (o == null or xpc_get_type(o) != @as(?*const anyopaque, @ptrCast(&_xpc_type_dictionary))) return .{};
    var s = Shown{ .count = xpc_dictionary_get_count(o) };
    const b = ShowBlock{ .isa = @ptrCast(&_NSConcreteStackBlock), .invoke = &showKey, .descriptor = &show_descriptor, .shown = &s };
    _ = xpc_dictionary_apply(o, @ptrCast(&b));
    return s;
}
var shown_received: Shown = .{};
var shown_reply: Shown = .{};
var shown_reply_set: Shown = .{};
var shown_arrived: Shown = .{};
var shown_inner: Shown = .{};
var shown_empty: Shown = .{};
var shown_done: c.sem_t = undefined;
var shown_client: Events = undefined;
fn showPeer(_: ?*anyopaque, peer: O, o: O) callconv(.c) void {
    const code = eventCode(o);
    if (code >= INVALID) return;
    const r = xpc_dictionary_create_reply(o) orelse return;
    if (code == 8) {
        xpc_connection_send_message(peer, r);
        xpc_release(r);
        return;
    }
    shown_received = show(o);
    shown_reply = show(r);
    xpc_dictionary_set_uint64(r, "value", 4);
    xpc_dictionary_set_value(r, "inner", o);
    shown_reply_set = show(r);
    xpc_connection_send_message(peer, r);
    xpc_release(r);
}
fn showListener(_: ?*anyopaque, _: O, o: O) callconv(.c) void {
    if (eventCode(o) != PEER) return;
    setHandler(o, &showPeer, null, newEnd("peer"));
    xpc_connection_resume(o);
}
fn showArrived(_: ?*anyopaque, _: O, o: O) callconv(.c) void {
    const s = show(o);
    if (shown_arrived.count == NONE) {
        shown_arrived = s;
        if (s.count != NONE) shown_inner = show(xpc_dictionary_get_value(o, "inner"));
    } else shown_empty = s;
    _ = c.sem_post(&shown_done);
}
fn shows(case: [*:0]const u8, comptime what: []const u8, expected: u64, s: Shown) void {
    fact(case, what ++ "_count", expected, s.count);
    fact(case, what ++ "_keys_applied", expected, s.keys);
    fact(case, what ++ "_keys_sent", expected, s.ours);
}
fn receivedDictionaryCount(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "receivedDictionaryCount";
    library(case);
    need(c.sem_init(&shown_done, 0, 0) == 0, "reply semaphore");
    shown_client.init();
    const l = xpc_connection_create(null, null);
    need(l != null, "listener");
    setHandler(l, &showListener, null, newEnd("listener"));
    const e = xpc_endpoint_create(l);
    const conn = xpc_connection_create_from_endpoint(e);
    need(conn != null, "client");
    xpc_release(e);
    setHandler(conn, &recordInto, &shown_client, newEnd("client"));
    xpc_connection_resume(l);
    xpc_connection_resume(conn);
    const m = message(3);
    xpc_dictionary_set_uint64(m, "first", 1);
    xpc_dictionary_set_uint64(m, "second", 2);
    const b = block(&showArrived, null, null, null);
    xpc_connection_send_message_with_reply(conn, m, null, b);
    need(waitMs(&shown_done, LIMIT_MS), "the reply");
    // A reply that nothing was put into arrives too.
    const empty = message(8);
    xpc_connection_send_message_with_reply(conn, empty, null, b);
    xpc_release(empty);
    _Block_release(b);
    fact(case, "empty_reply_arrived", 1, @intFromBool(waitMs(&shown_done, LIMIT_MS)));
    shows(case, "received", 3, shown_received);
    shows(case, "new_reply", 0, shown_reply);
    shows(case, "filled_reply", 2, shown_reply_set);
    shows(case, "arrived_reply", 2, shown_arrived);
    shows(case, "inner", 3, shown_inner);
    shows(case, "empty_reply", 0, shown_empty);
    shows(case, "sender_own", 3, show(m));
    xpc_release(m);
    for ([_]O{ conn, l }) |x| {
        xpc_connection_cancel(x);
        xpc_release(x);
    }
    finalEvents(case);
    conclude(case);
}

const QueueReply = struct {
    queue: O,
    done: c.sem_t = undefined,
    event: c.sem_t = undefined,
    code: u64 = NONE,
    current: bool = false,
    received_event: bool = false,
};
var queue_reply: QueueReply = undefined;

fn queueReplyEvent(ctx: ?*anyopaque, _: O, event: O) callconv(.c) void {
    const reply: *QueueReply = @ptrCast(@alignCast(ctx.?));
    if (eventCode(event) == 43) _ = c.sem_post(&reply.event);
}

fn queueReplyHandler(ctx: ?*anyopaque, conn: O, event: O) callconv(.c) void {
    const reply: *QueueReply = @ptrCast(@alignCast(ctx.?));
    reply.code = eventCode(event);
    reply.current = dispatch_get_current_queue() == reply.queue;
    if (reply.queue == null and reply.code == 42) {
        // Let the server send its next event now that the reply handler is
        // running. An event received before the reply could mask the defect.
        declareCall(conn, "eventReady", false);
        reply.received_event = waitMs(&reply.event, LIMIT_MS);
    }
    xpc_release(conn);
    _ = c.sem_post(&reply.done);
}

fn replyQueueCase(case: [*:0]const u8, queue: O) void {
    library(case);
    startJob();
    const reply = &queue_reply;
    reply.* = .{ .queue = queue };
    need(c.sem_init(&reply.done, 0, 0) == 0, "reply completion semaphore");
    need(c.sem_init(&reply.event, 0, 0) == 0, "connection event semaphore");
    const conn = xpc_connection_create_mach_service(&job_name, queue, 0);
    need(conn != null, "declared service client");
    setHandler(conn, &queueReplyEvent, reply, newEnd("declared_client"));
    xpc_connection_resume(conn);

    const request = message(1);
    const callback = block(&queueReplyHandler, reply, xpc_retain(conn), null);
    xpc_connection_send_message_with_reply(conn, request, null, callback);
    _Block_release(callback);
    xpc_release(request);
    const done = waitMs(&reply.done, 2 * LIMIT_MS);
    fact(case, "reply", 42, if (done) reply.code else NONE);
    if (queue != null)
        fact(case, "current_queue_is_target", 1, @intFromBool(done and reply.current))
    else
        fact(case, "event_during_reply", 1, @intFromBool(done and reply.received_event));
    xpc_connection_cancel(conn);
    xpc_release(conn);
    finalEvents(case);
    removeJob();
    conclude(case);
}

fn replyQueueIsCurrent(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const queue = dispatch_queue_create("op931.reply.client", null);
    need(queue != null, "serial reply target");
    defer dispatch_release(queue);
    replyQueueCase("replyQueueIsCurrent", queue);
}

fn defaultReplyDoesNotHoldTheConnection(_: [*c]const c.atf_tc_t) callconv(.c) void {
    replyQueueCase("defaultReplyDoesNotHoldTheConnection", null);
}

extern fn atf_tp_main(c_int, [*c][*c]u8, *const fn ([*c]c.atf_tp_t) callconv(.c) c.atf_error_t) c_int;
// ---- Conversations (op-171) ------------------------------------------------------
//
// A client numbers its conversations; each message carries the number that was
// current when the program sent it. README.md has the rule and what each of
// these cases proves of it. macOS's part was measured in op-131 to op-166.
extern fn xpc_dictionary_set_data(O, [*:0]const u8, *const anyopaque, usize) void;
extern fn xpc_dictionary_set_int64(O, [*:0]const u8, i64) void;
extern fn xpc_dictionary_get_int64(O, [*:0]const u8) i64;
const OVER_CAP = 1 << 20; // XPC_MAX_MESSAGE, without the header
fn overCap() O {
    const m = message(1);
    const bytes = c.calloc(1, OVER_CAP) orelse c.atf_tc_fail("setup: a large buffer");
    xpc_dictionary_set_data(m, "large", bytes, OVER_CAP);
    c.free(bytes);
    return m;
}

// ---- with a listener in this process --------------------------------------------

var backlog_gate: Gate = .{};
var backlog_replies: [3]Events = undefined;
var backlog_next: Events = undefined;
fn backlogLostWithPeer(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "backlogLostWithPeer";
    library(case);
    const a = turnedAnonymous(case, 1, false);
    const e = &turned_events[0];
    initGate(&backlog_gate);
    turn.hold = &backlog_gate;
    for (0..20) |i| sendValue(a.client, 200 + i);
    for (&backlog_replies, 0..) |*r, i| {
        r.init();
        sendWithReply(a.client, 300 + 2 * i, r);
    }
    need(waitMs(&backlog_gate.entered, LIMIT_MS), "the listener has the first message");
    // The listener's port is full by now, and the rest waits at the client.
    _ = c.usleep(100_000);
    _ = c.sem_post(&backlog_gate.release);
    oneInterruption(case, "client", e, e.waitFor(1, LIMIT_MS));
    for (&backlog_replies) |*r| {
        fact(case, "request_outcomes", 1, r.count());
        fact(case, "request_error", INTERRUPTED, r.first());
    }
    fact(case, "peers", 1, load(&turn.peers));
    fact(case, "delivered", 0, load(&turn.served));
    backlog_next.init();
    sendWithReply(a.client, 6, &backlog_next);
    fact(case, "next_reply", 7, if (backlog_next.waitFor(1, LIMIT_MS)) backlog_next.first() else NONE);
    fact(case, "peers_after", 2, load(&turn.peers));
    fact(case, "delivered_after", 1, load(&turn.served));
    fact(case, "events_at_end", 1, e.count());
    retireTurned(a);
    finalEvents(case);
    conclude(case);
}

// A message over the cap goes nowhere, and the peer lives. The client is told,
// and its next message ends that peer and makes a new one.
fn refusedSendNewPeer(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "refusedSendNewPeer";
    library(case);
    const a = turnedAnonymous(case, 0, false);
    const e = &turned_events[0];
    const replies = &turned_replies[0];
    sendWithReply(a.client, 2, replies);
    fact(case, "answer", 3, if (replies.waitFor(1, LIMIT_MS)) replies.first() else NONE);
    const old = turn.end.?;
    const big = overCap();
    xpc_connection_send_message(a.client, big);
    xpc_release(big);
    const told = e.waitFor(1, 2 * LIMIT_MS);
    fact(case, "old_peer_lives", 0, load(&old.invalid));
    sendWithReply(a.client, 4, replies);
    fact(case, "next_answer", 5, if (replies.waitFor(1, LIMIT_MS)) replies.log[1] else NONE);
    oneInterruption(case, "client", e, told);
    fact(case, "peers", 2, load(&turn.peers));
    fact(case, "old_peer_invalid", 1, @intFromBool(awaitEnd(old, LIMIT_MS)));
    retireTurned(a);
    finalEvents(case);
    conclude(case);
}

// The cancel comes from another thread while the listener takes nothing.
var held_gate: Gate = .{};
fn cancelWhileListenerHeld(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "cancelWhileListenerHeld";
    library(case);
    const a = turnedAnonymous(case, 0, false);
    const e = &turned_events[0];
    sendWithReply(a.client, 2, &turned_replies[0]);
    fact(case, "answer", 3, if (turned_replies[0].waitFor(1, LIMIT_MS)) turned_replies[0].first() else NONE);
    initGate(&held_gate);
    dispatch_async_f(turned_listener_queue, &held_gate, &blockQueue);
    need(waitMs(&held_gate.entered, LIMIT_MS), "the listener's queue is held");
    sendValue(a.client, 200);
    awaitOut(a.client);
    xpc_connection_cancel(turn.accepted[0]);
    const told = e.waitFor(1, 1000);
    fact(case, "told_while_held", 1, @intFromBool(told));
    _ = c.sem_post(&held_gate.release);
    oneInterruption(case, "client", e, told);
    fact(case, "peers", 1, load(&turn.peers));
    fact(case, "delivered", 1, load(&turn.served));
    retireTurned(a);
    finalEvents(case);
    conclude(case);
}

// The client's port has no room when its peer is cancelled.
var full_gate: Gate = .{};
fn cancelOnFullPort(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "cancelOnFullPort";
    library(case);
    turned_target = dispatch_queue_create("op171.full", null);
    const a = turnedAnonymous(case, 1, false);
    const e = &turned_events[0];
    need(a.port != 0, "the client's port");
    initGate(&full_gate);
    dispatch_async_f(turned_target, &full_gate, &blockQueue);
    need(waitMs(&full_gate.entered, LIMIT_MS), "the client's queue is held");
    var filled: u64 = 0;
    while (filled < 100) : (filled += 1) {
        var h = std.mem.zeroes(c.mach_msg_header_t);
        h.msgh_bits = c.MACH_MSGH_BITS(c.MACH_MSG_TYPE_MAKE_SEND, 0);
        h.msgh_size = @sizeOf(c.mach_msg_header_t);
        h.msgh_remote_port = a.port;
        h.msgh_id = 99;
        if (c.mach_msg(&h, c.MACH_SEND_MSG | c.MACH_SEND_TIMEOUT, h.msgh_size, 0, 0, 0, 0) != 0) {
            // It comes back with the right that was made for it.
            if (c.MACH_MSGH_BITS_REMOTE(h.msgh_bits) == c.MACH_MSG_TYPE_PORT_SEND) _ = c.mach_port_deallocate(c.mach_task_self(), h.msgh_remote_port);
            break;
        }
    }
    _ = c.printf("xpc_b0 case=%s filled=%llu\n", case, filled);
    fact(case, "port_is_full", 1, @intFromBool(filled > 0 and filled < 100));
    sendValue(a.client, 1);
    need(awaitCount(&turn.peers, 1, LIMIT_MS), "the peer was made and cancelled");
    _ = c.usleep(200_000);
    fact(case, "events_while_held", 0, e.count());
    _ = c.sem_post(&full_gate.release);
    oneInterruption(case, "client", e, e.waitFor(1, LIMIT_MS));
    sendWithReply(a.client, 4, &turned_replies[0]);
    fact(case, "next_answer", 5, if (turned_replies[0].waitFor(1, LIMIT_MS)) turned_replies[0].first() else NONE);
    fact(case, "events_at_end", 1, e.count());
    retireTurned(a);
    finalEvents(case);
    conclude(case);
}

// Word about a conversation that is over says nothing about the next one. The
// case sends it by hand; for the current one the same message counts.
const PEER_GONE_ID = 0x58504302; // XPC_PIPE_PEER_GONE_ID
const NUMBERED: u64 = 1 << 63; // XPC_ID_NUMBERED
fn sayGone(port: u32, number: u64) u64 {
    const Note = extern struct { header: c.mach_msg_header_t, number: u64 };
    var n = std.mem.zeroes(Note);
    n.header.msgh_bits = c.MACH_MSGH_BITS(c.MACH_MSG_TYPE_MAKE_SEND, 0);
    n.header.msgh_size = @sizeOf(Note);
    n.header.msgh_remote_port = port;
    n.header.msgh_id = PEER_GONE_ID;
    n.number = NUMBERED | number;
    return @bitCast(@as(i64, c.mach_msg(&n.header, c.MACH_SEND_MSG | c.MACH_SEND_TIMEOUT, n.header.msgh_size, 0, 0, 1000, 0)));
}
fn lateGone(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "lateGone";
    library(case);
    const a = turnedAnonymous(case, 0, false);
    const e = &turned_events[0];
    const replies = &turned_replies[0];
    need(a.port != 0, "the client's port");
    sendWithReply(a.client, 2, replies);
    fact(case, "answer", 3, if (replies.waitFor(1, LIMIT_MS)) replies.first() else NONE);
    xpc_connection_cancel(turn.accepted[0]);
    oneInterruption(case, "client", e, e.waitFor(1, LIMIT_MS));
    sendWithReply(a.client, 4, replies);
    fact(case, "next_answer", 5, if (replies.waitFor(1, LIMIT_MS)) replies.log[1] else NONE);
    fact(case, "late_sent", 0, sayGone(a.port, 1));
    _ = c.usleep(QUIET_AFTER * 1000);
    fact(case, "events_after_the_late_one", 1, e.count());
    fact(case, "current_sent", 0, sayGone(a.port, 2));
    fact(case, "current_one_counts", 1, @intFromBool(e.waitFor(1, LIMIT_MS)));
    retireTurned(a);
    finalEvents(case);
    conclude(case);
}

// One thread sends on the peer while another cancels it.
const Heard = struct { messages: u64 = 0, interrupted: u64 = 0, invalid: u64 = 0, after: u64 = 0 };
var heard: Heard = .{};
fn hear(_: ?*anyopaque, _: O, o: O) callconv(.c) void {
    switch (eventCode(o)) {
        INTERRUPTED => bump(&heard.interrupted),
        INVALID => bump(&heard.invalid),
        else => {
            bump(&heard.messages);
            if (load(&heard.interrupted) != 0) bump(&heard.after);
        },
    }
}
var peer_sender: Sender = undefined;
fn peerSendsWhileCancelled(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "peerSendsWhileCancelled";
    library(case);
    const a = turnedAnonymous(case, 0, false);
    heard = .{};
    setHandler(a.client, &hear, null, newEnd("hearing_client"));
    sendWithReply(a.client, 2, &turned_replies[0]);
    fact(case, "answer", 3, if (turned_replies[0].waitFor(1, LIMIT_MS)) turned_replies[0].first() else NONE);
    // The first handler's End is not in use any more.
    for (endsMade()) |*x| if (std.mem.eql(u8, std.mem.span(x.label), "anonymous_client")) bump(&x.invalid);
    peer_sender = .{ .conn = turn.accepted[0] };
    need(c.pthread_create(&peer_sender.thread, null, &sendWithoutPause, &peer_sender) == 0, "sending thread");
    need(awaitCount(&heard.messages, 50, 2 * LIMIT_MS), "messages of the peer");
    xpc_connection_cancel(turn.accepted[0]);
    const told = awaitCount(&heard.interrupted, 1, 2 * LIMIT_MS);
    @atomicStore(u64, &peer_sender.stop, 1, .seq_cst);
    need(c.pthread_join(peer_sender.thread, null) == 0, "sending thread's end");
    _ = c.usleep(QUIET_AFTER * 1000);
    fact(case, "told", 1, @intFromBool(told));
    fact(case, "events", 1, load(&heard.interrupted));
    fact(case, "messages_after_it", 0, load(&heard.after));
    fact(case, "invalid", 0, load(&heard.invalid));
    _ = c.printf("xpc_b0 case=%s messages=%llu\n", case, load(&heard.messages));
    retireTurned(a);
    finalEvents(case);
    conclude(case);
}

// What a server sent before it cancelled the peer arrives, all of it: ten
// messages and the reply, and then the cancel, in one handler.
var farewell: O = null;
fn farewellPeer(_: ?*anyopaque, peer: O, o: O) callconv(.c) void {
    if (eventCode(o) != 2) return;
    for (0..10) |i| sendValue(peer, 200 + i);
    const r = xpc_dictionary_create_reply(o);
    xpc_dictionary_set_uint64(r, "value", 3);
    xpc_connection_send_message(peer, r);
    xpc_release(r);
    xpc_connection_cancel(peer);
}
fn farewellListener(_: ?*anyopaque, _: O, o: O) callconv(.c) void {
    if (eventCode(o) != PEER) return;
    setHandler(o, &farewellPeer, null, newEnd("farewell_peer"));
    xpc_connection_resume(o);
}
fn sentBeforeCancelArrives(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "sentBeforeCancelArrives";
    library(case);
    farewell = xpc_connection_create(null, dispatch_queue_create("op171.farewell", null));
    setHandler(farewell, &farewellListener, null, newEnd("listener"));
    xpc_connection_resume(farewell);
    const ep = xpc_endpoint_create(farewell);
    const conn = xpc_connection_create_from_endpoint(ep);
    xpc_release(ep);
    heard = .{};
    turned_replies[0].init();
    setHandler(conn, &hear, null, newEnd("client"));
    xpc_connection_resume(conn);
    sendWithReply(conn, 2, &turned_replies[0]);
    fact(case, "reply", 3, if (turned_replies[0].waitFor(1, LIMIT_MS)) turned_replies[0].first() else NONE);
    fact(case, "told", 1, @intFromBool(awaitCount(&heard.interrupted, 1, LIMIT_MS)));
    _ = c.usleep(QUIET_AFTER * 1000);
    fact(case, "messages", 10, load(&heard.messages));
    fact(case, "messages_after_the_event", 0, load(&heard.after));
    fact(case, "events", 1, load(&heard.interrupted));
    xpc_connection_cancel(conn);
    xpc_release(conn);
    xpc_connection_cancel(farewell);
    xpc_release(farewell);
    finalEvents(case);
    conclude(case);
}

// A thread sends 1, 2, 3 and on for half a second; its first peer is cancelled
// after a fifth of that. One gap, cut where the client's event handler starts.
const Burst = struct {
    conn: O = null,
    next: u64 = 1, // the number that is sent next
    noted: u64 = 0,
    interrupted: u64 = 0,
    peers: u64 = 0,
    first: [2]u64 = .{ 0, 0 },
    last: [2]u64 = .{ 0, 0 },
    gaps: u64 = 0,
    peer: [2]O = .{ null, null },
};
var across: Burst = .{};
fn acrossClient(_: ?*anyopaque, _: O, o: O) callconv(.c) void {
    if (eventCode(o) != INTERRUPTED) return;
    if (load(&across.interrupted) == 0) @atomicStore(u64, &across.noted, load(&across.next), .seq_cst);
    bump(&across.interrupted);
}
fn acrossPeer(ctx: ?*anyopaque, _: O, o: O) callconv(.c) void {
    const n = eventCode(o);
    if (n >= INVALID) return;
    const i = @intFromPtr(ctx) - 1;
    if (across.first[i] == 0) across.first[i] = n else if (n != load(&across.last[i]) + 1) bump(&across.gaps);
    @atomicStore(u64, &across.last[i], n, .seq_cst);
}
fn acrossListener(_: ?*anyopaque, _: O, o: O) callconv(.c) void {
    if (eventCode(o) != PEER) return;
    const n: usize = @intCast(@atomicRmw(u64, &across.peers, .Add, 1, .seq_cst));
    if (n > 1) return xpc_connection_cancel(o);
    across.peer[n] = xpc_retain(o);
    setHandler(o, &acrossPeer, @ptrFromInt(n + 1), newEnd("peer"));
    xpc_connection_resume(o);
}
fn burstAcrossCancel(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "burstAcrossCancel";
    library(case);
    across = .{};
    const l = xpc_connection_create(null, dispatch_queue_create("op171.across", null));
    setHandler(l, &acrossListener, null, newEnd("listener"));
    xpc_connection_resume(l);
    const ep = xpc_endpoint_create(l);
    across.conn = xpc_connection_create_from_endpoint(ep);
    xpc_release(ep);
    setHandler(across.conn, &acrossClient, null, newEnd("client"));
    xpc_connection_resume(across.conn);
    // The last DEEP messages: one is reused when it has gone out, so that no
    // more than those wait at the client.
    var ring: [DEEP]O = @splat(null);
    const start = nowMs();
    var cancelled = false;
    while (nowMs() - start < 500) {
        const n = load(&across.next);
        const slot = &ring[@intCast(n % DEEP)];
        if (slot.* != null) {
            while (unsent(slot.*) != 0) _ = c.usleep(50);
            xpc_release(slot.*);
        }
        slot.* = message(n);
        xpc_connection_send_message(across.conn, slot.*);
        @atomicStore(u64, &across.next, n + 1, .seq_cst);
        if (!cancelled and nowMs() - start >= 100 and across.peer[0] != null) {
            cancelled = true;
            xpc_connection_cancel(across.peer[0]);
        }
    }
    const last = load(&across.next) - 1;
    _ = awaitCount(&across.last[1], last, 2 * LIMIT_MS);
    for (ring) |m| if (m != null) xpc_release(m);
    _ = c.printf("xpc_b0 case=%s sent=%llu first_peer=%llu..%llu noted=%llu second_peer=%llu..%llu\n", case, last, across.first[0], load(&across.last[0]), across.noted, across.first[1], load(&across.last[1]));
    fact(case, "events", 1, load(&across.interrupted));
    fact(case, "peers", 2, load(&across.peers));
    fact(case, "first_peer_from", 1, across.first[0]);
    fact(case, "gaps_within_a_peer", 0, load(&across.gaps));
    fact(case, "second_peer_to", last, load(&across.last[1]));
    const off = @as(i64, @intCast(across.first[1])) - @as(i64, @intCast(across.noted));
    fact(case, "cut_within_two_of_the_handler", 1, @intFromBool(off >= -2 and off <= 2));
    xpc_connection_cancel(across.conn);
    xpc_release(across.conn);
    for (across.peer) |p| if (p != null) {
        xpc_connection_cancel(p);
        xpc_release(p);
    };
    xpc_connection_cancel(l);
    xpc_release(l);
    finalEvents(case);
    conclude(case);
}

// A server passes on a dictionary it received, as its first message to another
// listener. The number in it is another connection's.
var onward_server: Server = undefined;
var onward_client: Events = undefined;
fn receivedDictionarySentOn(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "receivedDictionarySentOn";
    library(case);
    // Two conversations end first, so that the message is of the third.
    const a = turnedAnonymous(case, 2, true);
    for (0..2) |_| {
        sendValue(a.client, 1);
        need(turned_events[0].waitFor(1, LIMIT_MS), "the client was turned away");
    }
    // Odd: the other listener's peer answers an even one, with an event here.
    sendValue(a.client, 11);
    need(waitMs(&turn.got, LIMIT_MS), "the server has the message");
    onward_server.init();
    onward_client.init();
    const p = pair(&onward_server, &onward_client, "op171.onward");
    xpc_connection_send_message(p.client, turn.kept);
    const came = onward_server.peer_events.waitFor(1, LIMIT_MS);
    fact(case, "delivered", 11, if (came) onward_server.peer_events.first() else NONE);
    fact(case, "events", 0, onward_client.count());
    xpc_release(turn.kept);
    retire(p);
    retireTurned(a);
    finalEvents(case);
    conclude(case);
}

// ---- with a service in a job ------------------------------------------------------
//
// One queue, held or not, is the target of the listener and of every peer. The
// server answers an even value with value + 1 and what this process has seen,
// keeps an odd one, and does what these ask for besides.
const HOLD = 7; // takes nothing more
const PUSH = 20; // sends PUSHED as well
const PUSHED = 1000;
const DROP_PEER = 25; // cancels this peer, holding the request
const DROP_LISTENER = 26; // cancels the listener after the reply
const LAST_REPLY = 102; // ends when the reply is out
const DROP_REQUEST = 30; // releases this request unanswered
const KEPT = 41; // this, 43 and 45 are kept for the next three
const DROP_KEPT = 50; // releases the second one
const DROP_REPLY = 52; // makes the second one's reply, and releases both unsent
const ANSWER_KEPT = 54; // answers the first and the third
var life_queue: O = null;
var life_listener: O = null;
var life_fifo: c_int = -1;
var life_peers: u64 = 0;
var life_served: u64 = 0;
var life_first: u64 = 0;
var life_kept: [3]O = @splat(null);
fn lifeTell() void {
    const pid = c.getpid();
    _ = c.write(life_fifo, &pid, @sizeOf(c.pid_t));
}
fn lifeSay(comptime format: []const u8, args: anytype) void {
    var buffer: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&buffer, format ++ " pid={d}\n", args ++ .{c.getpid()}) catch return;
    _ = c.write(1, line.ptr, line.len);
}
fn lifeEnd(_: *const OutBlock) callconv(.c) void {
    c._exit(0);
}
fn lifeAnswer(peer: O, o: O, code: u64) void {
    const r = xpc_dictionary_create_reply(o) orelse return;
    xpc_dictionary_set_uint64(r, "value", code + 1);
    xpc_dictionary_set_int64(r, "pid", c.getpid());
    xpc_dictionary_set_uint64(r, "peers", load(&life_peers));
    xpc_dictionary_set_uint64(r, "served", load(&life_served));
    xpc_dictionary_set_uint64(r, "first", life_first);
    xpc_connection_send_message(peer, r);
    xpc_release(r);
}
fn lifePeer(_: ?*anyopaque, peer: O, o: O) callconv(.c) void {
    const code = eventCode(o);
    if (code == INVALID) lifeSay("life peer INVALID", .{});
    if (code >= INVALID) return;
    lifeSay("life served={d}", .{code});
    bump(&life_served);
    if (life_first == 0) life_first = code;
    switch (code) {
        DROP_REQUEST => return,
        DROP_KEPT, DROP_REPLY => {
            if (code == DROP_REPLY) xpc_release(xpc_dictionary_create_reply(life_kept[1]) orelse return);
            return xpc_release(life_kept[1]);
        },
        ANSWER_KEPT => {
            for ([_]usize{ 0, 2 }) |i| {
                lifeAnswer(peer, life_kept[i], KEPT + 2 * i);
                xpc_release(life_kept[i]);
            }
            return;
        },
        else => {},
    }
    if (code % 2 != 0) {
        _ = xpc_retain(o);
        if (code >= KEPT and code < KEPT + 2 * life_kept.len) life_kept[@intCast((code - KEPT) / 2)] = o;
        if (code == DROP_PEER) return xpc_connection_cancel(peer);
        lifeTell();
        if (code == HOLD) while (true) {
            _ = c.pause();
        };
        return;
    }
    if (code == PUSH) sendValue(peer, PUSHED);
    lifeAnswer(peer, o, code);
    if (code == DROP_LISTENER) xpc_connection_cancel(life_listener);
    if (code == LAST_REPLY) {
        const b = OutBlock{ .isa = @ptrCast(&_NSConcreteStackBlock), .invoke = &lifeEnd, .descriptor = &out_descriptor, .done = &out_done };
        xpc_connection_send_barrier(peer, @ptrCast(&b));
    }
}
fn lifeListener(_: ?*anyopaque, _: O, o: O) callconv(.c) void {
    if (eventCode(o) == INVALID) lifeSay("life listener INVALID", .{});
    if (eventCode(o) != PEER) return;
    bump(&life_peers);
    xpc_connection_set_target_queue(o, life_queue);
    setHandler(o, &lifePeer, null, null);
    xpc_connection_resume(o);
}
fn lifeSignal(_: c_int) callconv(.c) void {
    c._exit(0);
}
fn lifeHeld(_: ?*anyopaque) callconv(.c) void {
    lifeTell();
    while (true) _ = c.pause();
}
// how: "serves"; the first process only, "held": takes nothing from the start,
// or "inactive": never activates its listener.
fn lifeServer(name: [*:0]const u8, how: []const u8, fifo_path: [*:0]const u8) noreturn {
    _ = c.alarm(60);
    _ = c.signal(c.SIGUSR1, &lifeSignal);
    life_fifo = c.open(fifo_path, c.O_WRONLY | c.O_CLOEXEC);
    if (life_fifo < 0) c._exit(83);
    lifeSay("life start", .{});
    var path: [160:0]u8 = undefined;
    const marker = std.fmt.bufPrintZ(&path, "/tmp/{s}.once", .{std.mem.span(name)}) catch c._exit(84);
    const fd = c.open(marker, c.O_CREAT | c.O_EXCL | c.O_WRONLY | c.O_CLOEXEC, @as(c_int, 0o600));
    const first = fd >= 0;
    if (first) _ = c.close(fd);
    life_queue = dispatch_queue_create("server.all", null);
    life_listener = xpc_connection_create_mach_service(name, life_queue, LISTENER) orelse c._exit(80);
    setHandler(life_listener, &lifeListener, null, null);
    if (first and !std.mem.eql(u8, how, "serves")) dispatch_async_f(life_queue, null, &lifeHeld);
    if (!first or !std.mem.eql(u8, how, "inactive")) xpc_connection_resume(life_listener);
    while (true) _ = c.pause();
}
// A reply, with what the server's process had seen.
const Told = struct {
    done: c.sem_t = undefined,
    code: u64 = NONE,
    n: u64 = 0,
    order: u64 = 0,
    pid: i64 = 0,
    peers: u64 = 0,
    served: u64 = 0,
    first: u64 = 0,
};
var order: u64 = 0;
fn toldBy(ctx: ?*anyopaque, _: O, o: O) callconv(.c) void {
    const t: *Told = @ptrCast(@alignCast(ctx.?));
    const code = eventCode(o);
    if (code < INVALID) {
        t.pid = xpc_dictionary_get_int64(o, "pid");
        t.peers = xpc_dictionary_get_uint64(o, "peers");
        t.served = xpc_dictionary_get_uint64(o, "served");
        t.first = xpc_dictionary_get_uint64(o, "first");
    }
    t.order = @atomicRmw(u64, &order, .Add, 1, .seq_cst) + 1;
    t.code = code;
    bump(&t.n);
    _ = c.sem_post(&t.done);
}
fn ask(conn: O, value: u64, t: *Told) void {
    t.* = .{};
    need(c.sem_init(&t.done, 0, 0) == 0, "reply semaphore");
    askBy(conn, value, t, &toldBy);
}
fn askBy(conn: O, value: u64, t: *Told, f: Fn) void {
    const m = message(value);
    const b = block(f, t, conn, null);
    xpc_connection_send_message_with_reply(conn, m, null, b);
    _Block_release(b);
    xpc_release(m);
}
fn outcome(t: *Told, ms: u64) u64 {
    return if (waitMs(&t.done, ms)) t.code else NONE;
}
const Life = struct {
    name: [96:0]u8 = undefined,
    fifo: job.Fifo = undefined,
    conn: O = null,
    events: Events = undefined,
    event_order: u64 = 0,
    told: [6]Told = @splat(.{}),
    job: usize = 0,
    fn label(l: *Life) []const u8 {
        return std.mem.sliceTo(&l.name, 0);
    }
    // The pid of a server's process that has got as far as it was asked to.
    fn pid(l: *Life, ms: c_int) c.pid_t {
        var ready = c.struct_pollfd{ .fd = l.fifo.fd, .events = c.POLLIN, .revents = 0 };
        var p: c.pid_t = 0;
        need(c.poll(&ready, 1, ms) == 1 and c.read(l.fifo.fd, &p, @sizeOf(c.pid_t)) == @sizeOf(c.pid_t), "word from the server's process");
        return p;
    }
};
var lives: [2]Life = @splat(.{});
fn lifeEvent(ctx: ?*anyopaque, _: O, o: O) callconv(.c) void {
    const l: *Life = @ptrCast(@alignCast(ctx.?));
    if (l.event_order == 0) l.event_order = @atomicRmw(u64, &order, .Add, 1, .seq_cst) + 1;
    l.events.record(eventCode(o));
}
fn lifeJob(l: *Life, i: usize, how: []const u8) void {
    l.* = .{ .job = i };
    _ = std.fmt.bufPrintZ(&l.name, "org.rmxos.op171.{s}.{d}.{d}", .{ how, i, c.getpid() }) catch unreachable;
    l.fifo = job.fifo(l.label(), "fifo");
    job.start(.{ .label = l.label(), .services = &.{l.label()}, .args = &.{ "--life-server", l.label(), how, l.fifo.path } });
}
fn lifeClient(l: *Life) void {
    l.events.init();
    l.conn = xpc_connection_create_mach_service(&l.name, null, 0);
    need(l.conn != null, "client of the service");
    setHandler(l.conn, &lifeEvent, l, newEnd("life_client"));
    xpc_connection_resume(l.conn);
}
fn life(i: usize, how: []const u8) *Life {
    const l = &lives[i];
    lifeJob(l, i, how);
    lifeClient(l);
    return l;
}
fn retireLives() void {
    for (&lives) |*l| if (l.conn != null) {
        xpc_connection_cancel(l.conn);
        xpc_release(l.conn);
        l.conn = null;
    };
}
// launchd starts a job again 10 s after its last start at the earliest.
const AGAIN_MS = 25_000;
fn endProcess(p: c.pid_t, sigkill: bool) void {
    need(c.kill(p, if (sigkill) c.SIGKILL else c.SIGUSR1) == 0, "end the server's process");
}
// The next process served value, and nothing before it.
fn servedAnew(case: [*:0]const u8, comptime kind: []const u8, t: *Told, old: c.pid_t, value: u64) void {
    fact(case, kind ++ "_next_answer", value + 1, outcome(t, AGAIN_MS));
    fact(case, kind ++ "_another_process", 1, @intFromBool(t.pid != 0 and t.pid != old));
    fact(case, kind ++ "_its_peers", 1, t.peers);
    fact(case, kind ++ "_its_messages", 1, t.served);
    fact(case, kind ++ "_its_first", value, t.first);
}

fn serviceEndsWithWaiting(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "serviceEndsWithWaiting";
    library(case);
    var pids: [2]c.pid_t = undefined;
    for (0..2) |i| {
        const l = life(i, "serves");
        ask(l.conn, 2, &l.told[0]);
    }
    for (&lives) |*l| {
        fact(case, "answer", 3, outcome(&l.told[0], 2 * LIMIT_MS));
        sendValue(l.conn, HOLD);
    }
    for (&lives, &pids) |*l, *p| {
        p.* = l.pid(3000);
        sendValue(l.conn, 200);
        sendValue(l.conn, 202);
        ask(l.conn, 204, &l.told[1]);
        awaitOut(l.conn);
    }
    inline for (.{ "exit", "sigkill" }, 0..) |kind, i| {
        const l = &lives[i];
        endProcess(pids[i], i == 1);
        const told = l.events.waitFor(1, 1000);
        fact(case, kind ++ "_waiting_request", INTERRUPTED, outcome(&l.told[1], 1000));
        oneInterruption(case, kind, &l.events, told);
        ask(l.conn, 4, &l.told[2]);
    }
    inline for (.{ "exit", "sigkill" }, 0..) |kind, i| {
        const l = &lives[i];
        servedAnew(case, kind, &l.told[2], pids[i], 4);
        fact(case, kind ++ "_events_at_end", 1, l.events.count());
        fact(case, kind ++ "_waiting_outcomes", 1, load(&l.told[1].n));
    }
    retireLives();
    finalEvents(case);
    conclude(case);
}

// No peer was ever made: the next process gets all, and the client hears nothing.
fn serviceEndsUnserved(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "serviceEndsUnserved";
    library(case);
    var pids: [2]c.pid_t = undefined;
    for ([_][]const u8{ "held", "inactive" }, 0..) |how, i| {
        const l = life(i, how);
        sendValue(l.conn, 1);
        sendValue(l.conn, 3);
        ask(l.conn, 4, &l.told[0]);
        awaitOut(l.conn);
    }
    for (&lives, &pids) |*l, *p| p.* = l.pid(5000);
    _ = c.usleep(200_000);
    for (pids) |p| endProcess(p, false);
    inline for (.{ "held", "inactive" }, 0..) |kind, i| {
        const l = &lives[i];
        const t = &l.told[0];
        fact(case, kind ++ "_answer", 5, outcome(t, AGAIN_MS));
        fact(case, kind ++ "_another_process", 1, @intFromBool(t.pid != 0 and t.pid != pids[i]));
        fact(case, kind ++ "_its_peers", 1, t.peers);
        fact(case, kind ++ "_its_messages", 3, t.served);
        fact(case, kind ++ "_its_first", 1, t.first);
        fact(case, kind ++ "_events", 0, l.events.count());
    }
    retireLives();
    finalEvents(case);
    conclude(case);
}

// The client has had no word from its peer, and a message is queued.
fn serverKilledWithQueue(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "serverKilledWithQueue";
    library(case);
    const l = life(0, "serves");
    sendValue(l.conn, HOLD);
    const p = l.pid(5000);
    sendValue(l.conn, 200);
    awaitOut(l.conn);
    fact(case, "events_before", 0, l.events.count());
    const start = nowMs();
    endProcess(p, true);
    const told = l.events.waitFor(1, 1000);
    _ = c.printf("xpc_b0 case=%s event_after_ms=%llu\n", case, nowMs() - start);
    fact(case, "told_within_1s", 1, @intFromBool(told));
    oneInterruption(case, "client", &l.events, told);
    ask(l.conn, 4, &l.told[0]);
    servedAnew(case, "client", &l.told[0], p, 4);
    fact(case, "events_at_end", 1, l.events.count());
    retireLives();
    finalEvents(case);
    conclude(case);
}

// The reply is out when the process ends, and another message is queued.
fn replyThenKilled(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "replyThenKilled";
    library(case);
    const l = life(0, "serves");
    ask(l.conn, LAST_REPLY, &l.told[0]);
    sendValue(l.conn, 200);
    fact(case, "reply", LAST_REPLY + 1, outcome(&l.told[0], 5000));
    const told = l.events.waitFor(1, LIMIT_MS);
    oneInterruption(case, "client", &l.events, told);
    fact(case, "replies", 1, load(&l.told[0].n));
    fact(case, "reply_before_event", 1, @intFromBool(l.told[0].order < l.event_order));
    retireLives();
    finalEvents(case);
    conclude(case);
}

// The process ends with a request that it kept; the request's reply handler
// sends it again, once.
fn retryOnce(ctx: ?*anyopaque, conn: O, o: O) callconv(.c) void {
    const t: *Told = @ptrCast(@alignCast(ctx.?));
    const l = &lives[0];
    if (eventCode(o) == INTERRUPTED and load(&t.n) == 0) {
        l.told[2].order = l.events.count();
        ask(conn, 6, &l.told[1]);
    }
    toldBy(ctx, conn, o);
}
fn retried(case: [*:0]const u8, sigkill: bool) u64 {
    const l = life(0, "serves");
    l.told[0] = .{};
    need(c.sem_init(&l.told[0].done, 0, 0) == 0, "reply semaphore");
    askBy(l.conn, 5, &l.told[0], &retryOnce);
    const p = l.pid(10_000);
    endProcess(p, sigkill);
    fact(case, "first_error", INTERRUPTED, outcome(&l.told[0], LIMIT_MS));
    const again = outcome(&l.told[1], AGAIN_MS);
    _ = c.usleep(QUIET_AFTER * 1000);
    fact(case, "events", 1, l.events.count());
    fact(case, "event", INTERRUPTED, l.events.first());
    fact(case, "first_outcomes", 1, load(&l.told[0].n));
    fact(case, "retry_outcomes", 1, load(&l.told[1].n));
    return again;
}
fn resendFromReplyHandler(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "resendFromReplyHandler";
    library(case);
    fact(case, "retry_answered", 7, retried(case, false));
    fact(case, "by_another_process_as_its_first", 6, lives[0].told[1].first);
    retireLives();
    finalEvents(case);
    conclude(case);
}
fn requestRetriedOnce(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "requestRetriedOnce";
    library(case);
    const again = retried(case, true);
    const had = std.mem.count(u8, job.output(), "life served=6 ");
    _ = c.printf("xpc_b0 case=%s events_seen_before_retry=%llu\n", case, lives[0].told[2].order);
    fact(case, "retry_answered", 7, again);
    fact(case, "processes_that_had_it", 1, had);
    retireLives();
    finalEvents(case);
    conclude(case);
}

// Three requests wait when the process is killed, and each one's reply handler
// sends it again: all three are answered, by one peer of the next process.
fn retryEach(ctx: ?*anyopaque, conn: O, o: O) callconv(.c) void {
    const t: *Told = @ptrCast(@alignCast(ctx.?));
    const l = &lives[0];
    for (0..3) |i| if (t == &l.told[i] and eventCode(o) == INTERRUPTED and load(&t.n) == 0) ask(conn, 4, &l.told[3 + i]);
    toldBy(ctx, conn, o);
}
fn waitingRequestsRetried(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "waitingRequestsRetried";
    library(case);
    const l = life(0, "serves");
    var p: c.pid_t = 0;
    for (0..3) |i| {
        l.told[i] = .{};
        need(c.sem_init(&l.told[i].done, 0, 0) == 0, "reply semaphore");
        askBy(l.conn, KEPT + 2 * i, &l.told[i], &retryEach);
        p = l.pid(10_000);
    }
    endProcess(p, true);
    for (l.told[0..3]) |*t| fact(case, "first_error", INTERRUPTED, outcome(t, LIMIT_MS));
    for (l.told[3..6]) |*t| {
        fact(case, "retry_answered", 5, outcome(t, AGAIN_MS));
        fact(case, "by_another_process", 1, @intFromBool(t.pid != 0 and t.pid != p));
        fact(case, "its_peers", 1, t.peers);
    }
    _ = c.usleep(QUIET_AFTER * 1000);
    fact(case, "events", 1, l.events.count());
    fact(case, "event", INTERRUPTED, l.events.first());
    for (&l.told) |*t| fact(case, "outcomes", 1, load(&t.n));
    retireLives();
    finalEvents(case);
    conclude(case);
}

// The service lives and releases one request of three that wait: that one alone
// is interrupted, and the conversation goes on. Once with the request itself,
// once with a reply made from it that is never sent.
fn requestReleasedByLiveServer(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "requestReleasedByLiveServer";
    library(case);
    const l = life(0, "serves");
    inline for (.{ DROP_KEPT, DROP_REPLY }, .{ "request", "reply" }) |command, kind| {
        for (0..3) |i| {
            ask(l.conn, KEPT + 2 * i, &l.told[i]);
            _ = l.pid(10_000);
        }
        sendValue(l.conn, command);
        fact(case, kind ++ "_released", INTERRUPTED, outcome(&l.told[1], LIMIT_MS));
        _ = c.usleep(QUIET_AFTER * 1000);
        fact(case, kind ++ "_others_wait", 0, load(&l.told[0].n) + load(&l.told[2].n));
        fact(case, kind ++ "_events", 0, l.events.count());
        sendValue(l.conn, ANSWER_KEPT);
        fact(case, kind ++ "_first_answer", KEPT + 1, outcome(&l.told[0], LIMIT_MS));
        fact(case, kind ++ "_third_answer", KEPT + 5, outcome(&l.told[2], LIMIT_MS));
        ask(l.conn, 4, &l.told[3]);
        fact(case, kind ++ "_next_answer", 5, outcome(&l.told[3], LIMIT_MS));
        fact(case, kind ++ "_same_process", @intCast(l.told[0].pid), @intCast(l.told[3].pid));
        fact(case, kind ++ "_peers", 1, l.told[3].peers);
        _ = c.usleep(QUIET_AFTER * 1000);
        fact(case, kind ++ "_events_at_end", 0, l.events.count());
        for (l.told[0..4]) |*t| fact(case, kind ++ "_outcomes", 1, load(&t.n));
    }
    retireLives();
    finalEvents(case);
    conclude(case);
}

// The listener ends its peers. The name stays the job's: what the client sends
// then waits, until the process ends and the next one takes it.
fn namedListenerCancelled(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "namedListenerCancelled";
    library(case);
    for (0..2) |i| ask(life(i, "serves").conn, DROP_LISTENER, &lives[i].told[0]);
    inline for (.{ "process_stays", "process_ends" }, 0..) |kind, i| {
        const l = &lives[i];
        fact(case, kind ++ "_answer", DROP_LISTENER + 1, outcome(&l.told[0], 5000));
        oneInterruption(case, kind, &l.events, l.events.waitFor(1, LIMIT_MS));
        const said = job.outputOf(l.job);
        fact(case, kind ++ "_peer_invalid", 1, std.mem.count(u8, said, "life peer INVALID"));
        fact(case, kind ++ "_listener_invalid", 1, std.mem.count(u8, said, "life listener INVALID"));
        ask(l.conn, 4, &l.told[1]);
    }
    fact(case, "waits", NONE, outcome(&lives[1].told[1], 1000));
    const p: c.pid_t = @intCast(lives[1].told[0].pid);
    endProcess(p, true);
    servedAnew(case, "process_ends", &lives[1].told[1], p, 4);
    // By now the other request has waited longer than launchd's 10 s.
    _ = outcome(&lives[0].told[1], 3000);
    fact(case, "process_stays_outcomes", 0, load(&lives[0].told[1].n));
    fact(case, "process_stays_starts", 1, std.mem.count(u8, job.outputOf(0), "life start"));
    for (&lives) |*l| fact(case, "events_at_end", 1, l.events.count());
    retireLives();
    finalEvents(case);
    conclude(case);
}

// ---- beside an older library ---------------------------------------------------------
//
// OLDER is a libxpc from before conversations. The service and its client each
// use one library: messages go both ways, a request is released unanswered, the
// peer is cancelled, and the next request makes a new one.
const OLDER = "/usr/tests/lib/libxpc/op144";
fn needOlder() void {
    if (c.access(OLDER ++ "/libxpc.so.5", c.R_OK) != 0) c.atf_tc_skip("no older library at " ++ OLDER);
}
fn talk(case: [*:0]const u8, l: *Life) void {
    ask(l.conn, 2, &l.told[0]);
    fact(case, "answer", 3, outcome(&l.told[0], 5000));
    ask(l.conn, PUSH, &l.told[1]);
    fact(case, "second_answer", PUSH + 1, outcome(&l.told[1], LIMIT_MS));
    fact(case, "message", PUSHED, if (l.events.waitFor(1, LIMIT_MS)) l.events.first() else NONE);
    ask(l.conn, DROP_REQUEST, &l.told[4]);
    fact(case, "released_request", INTERRUPTED, outcome(&l.told[4], LIMIT_MS));
    _ = c.usleep(QUIET_AFTER * 1000);
    fact(case, "events_after_the_release", 1, l.events.count());
    ask(l.conn, DROP_PEER, &l.told[2]);
    fact(case, "request_kept_by_a_cancelled_peer", INTERRUPTED, outcome(&l.told[2], LIMIT_MS));
    _ = l.events.waitFor(1, LIMIT_MS);
    _ = c.usleep(QUIET_AFTER * 1000);
    fact(case, "events", 2, l.events.count());
    fact(case, "event", INTERRUPTED, l.events.log[1]);
    ask(l.conn, 4, &l.told[3]);
    fact(case, "next_answer", 5, outcome(&l.told[3], LIMIT_MS));
    fact(case, "peers", 2, l.told[3].peers);
    _ = c.usleep(QUIET_AFTER * 1000);
    fact(case, "events_at_end", 2, l.events.count());
    for (l.told[0..5]) |*t| fact(case, "outcomes", 1, load(&t.n));
}
fn olderListener(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "olderListener";
    library(case);
    needOlder();
    const mine = c.getenv("LD_LIBRARY_PATH");
    need(c.setenv("LD_LIBRARY_PATH", OLDER, 1) == 0, "the service's library");
    lifeJob(&lives[0], 0, "serves");
    if (mine) |p| _ = c.setenv("LD_LIBRARY_PATH", p, 1) else _ = c.unsetenv("LD_LIBRARY_PATH");
    lifeClient(&lives[0]);
    talk(case, &lives[0]);
    retireLives();
    finalEvents(case);
    conclude(case);
}
// The client, in a process of its own: 0 when each fact was as expected.
fn olderClientRole(name: [*:0]const u8) c_int {
    const case = "olderClient";
    _ = c.alarm(20);
    library(case);
    const l = &lives[0];
    _ = c.snprintf(&l.name, l.name.len, "%s", name);
    lifeClient(l);
    talk(case, l);
    retireLives();
    finalEvents(case);
    return if (failed) 3 else 0;
}
fn olderClient(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "olderClient";
    library(case);
    needOlder();
    lifeJob(&lives[0], 0, "serves");
    const self = job.selfPath();
    _ = c.fflush(null);
    const pid = c.fork();
    need(pid >= 0, "fork");
    if (pid == 0) {
        if (c.setenv("LD_LIBRARY_PATH", OLDER, 1) != 0) c._exit(126);
        const argv = [_:null]?[*:0]const u8{ self, "--older-client", &lives[0].name };
        _ = c.execv(self, @ptrCast(&argv));
        c._exit(127);
    }
    var status: c_int = -1;
    need(c.waitpid(pid, &status, 0) == pid, "wait for the older client");
    fact(case, "older_client_status", 0, @intCast(status));
    conclude(case);
}

fn head(t: [*c]c.atf_tc_t) callconv(.c) void {
    _ = c.atf_tc_set_md_var(t, "timeout", "%s", "25");
}
fn declaredHead(t: [*c]c.atf_tc_t) callconv(.c) void {
    head(t);
    _ = c.atf_tc_set_md_var(t, "require.user", "%s", "root");
}
// These wait for launchd to start a job again.
fn againHead(t: [*c]c.atf_tc_t) callconv(.c) void {
    declaredHead(t);
    _ = c.atf_tc_set_md_var(t, "timeout", "%s", "90");
}
var cases: [46]c.atf_tc_t = undefined;
fn add(tp: [*c]c.atf_tp_t) callconv(.c) c.atf_error_t {
    const ids = [_][*:0]const u8{ "unrepliedRequestInterrupted_released", "unrepliedRequestInterrupted_exit", "unexpectedDescriptorReleased", "replyPortsReleased", "replyAfterCancel", "claimedReplyBeforeCancel", "declaredServiceExit", "replyThenExit", "replyQueueIsCurrent", "defaultReplyDoesNotHoldTheConnection", "peerIds", "undeclaredListenerInvalid", "peerTurnedAway", "peerTurnedAwayRequest", "sendAfterInterrupted", "peerCancelledAfterAnswer", "peerCancelledMessageKept", "messagesBehindCancelledPeer", "sendAfterPeerCancelled", "cancelWhileClientSends", "serverExits", "anonymousServerExits", "backlogLostWithPeer", "refusedSendNewPeer", "cancelWhileListenerHeld", "cancelOnFullPort", "lateGone", "peerSendsWhileCancelled", "sentBeforeCancelArrives", "burstAcrossCancel", "receivedDictionarySentOn", "serviceEndsWithWaiting", "serviceEndsUnserved", "serverKilledWithQueue", "replyThenKilled", "resendFromReplyHandler", "requestRetriedOnce", "waitingRequestsRetried", "requestReleasedByLiveServer", "namedListenerCancelled", "olderListener", "olderClient", "mainFromShell", "mainWithoutOneName", "mainAsJob", "receivedDictionaryCount" };
    const bodies = [_]*const fn ([*c]const c.atf_tc_t) callconv(.c) void{ &unrepliedReleased, &unrepliedExit, &unexpectedDescriptorReleased, &replyPortsReleased, &replyAfterCancel, &claimedReplyBeforeCancel, &declaredServiceExit, &replyThenExit, &replyQueueIsCurrent, &defaultReplyDoesNotHoldTheConnection, &peerIds, &undeclaredListenerInvalid, &peerTurnedAway, &peerTurnedAwayRequest, &sendAfterInterrupted, &peerCancelledAfterAnswer, &peerCancelledMessageKept, &messagesBehindCancelledPeer, &sendAfterPeerCancelled, &cancelWhileClientSends, &serverExits, &anonymousServerExits, &backlogLostWithPeer, &refusedSendNewPeer, &cancelWhileListenerHeld, &cancelOnFullPort, &lateGone, &peerSendsWhileCancelled, &sentBeforeCancelArrives, &burstAcrossCancel, &receivedDictionarySentOn, &serviceEndsWithWaiting, &serviceEndsUnserved, &serverKilledWithQueue, &replyThenKilled, &resendFromReplyHandler, &requestRetriedOnce, &waitingRequestsRetried, &requestReleasedByLiveServer, &namedListenerCancelled, &olderListener, &olderClient, &mainFromShell, &mainWithoutOneName, &mainAsJob, &receivedDictionaryCount };
    for (&cases, ids, bodies, 0..) |*tc, id, body, i| {
        const metadata = if (i < 6 and i != 1) &head else if (i >= 31 and i < 42) &againHead else &declaredHead;
        var err = c.atf_tc_init(tc, id, metadata, body, null, c.atf_tp_get_config(tp));
        if (c.atf_is_error(err)) return err;
        err = c.atf_tp_add_tc(tp, tc);
        if (c.atf_is_error(err)) return err;
    }
    return c.atf_no_error();
}
pub export fn main(argc: c_int, argv: [*c][*c]u8) c_int {
    if (argc == 3 and std.mem.eql(u8, std.mem.span(@as([*:0]const u8, @ptrCast(argv[1]))), "--declared-service"))
        declaredServer(@ptrCast(argv[2]));
    if (argc == 2 and std.mem.eql(u8, std.mem.span(@as([*:0]const u8, @ptrCast(argv[1]))), "--main")) mainRole();
    if (argc == 3 and std.mem.eql(u8, std.mem.span(@as([*:0]const u8, @ptrCast(argv[1]))), "--main-client"))
        return mainClientRole(@ptrCast(argv[2]));
    if (argc == 3 and std.mem.eql(u8, std.mem.span(@as([*:0]const u8, @ptrCast(argv[1]))), "--turning-server"))
        turningServer(@ptrCast(argv[2]), .{ .away = 1 });
    if (argc == 3 and std.mem.eql(u8, std.mem.span(@as([*:0]const u8, @ptrCast(argv[1]))), "--keeping-server"))
        turningServer(@ptrCast(argv[2]), .{ .cancel_at_keep = true });
    if (argc == 3 and std.mem.eql(u8, std.mem.span(@as([*:0]const u8, @ptrCast(argv[1]))), "--exiting-server"))
        exitingServer(@ptrCast(argv[2]));
    if (argc == 5 and std.mem.eql(u8, std.mem.span(@as([*:0]const u8, @ptrCast(argv[1]))), "--exit-server"))
        exitServer(@ptrCast(argv[2]), @ptrCast(argv[3]), @ptrCast(argv[4]));
    if (argc == 3 and std.mem.eql(u8, std.mem.span(@as([*:0]const u8, @ptrCast(argv[1]))), "--undeclared-server"))
        undeclaredServer(@ptrCast(argv[2]));
    if (argc == 5 and std.mem.eql(u8, std.mem.span(@as([*:0]const u8, @ptrCast(argv[1]))), "--life-server"))
        lifeServer(@ptrCast(argv[2]), std.mem.span(@as([*:0]const u8, @ptrCast(argv[3]))), @ptrCast(argv[4]));
    if (argc == 3 and std.mem.eql(u8, std.mem.span(@as([*:0]const u8, @ptrCast(argv[1]))), "--older-client"))
        return olderClientRole(@ptrCast(argv[2]));
    return atf_tp_main(argc, argv, &add);
}
