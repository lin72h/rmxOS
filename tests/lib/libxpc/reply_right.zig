// SPDX-License-Identifier: BSD-2-Clause
// op-757: a send-once reply right per request. connection.h on
// xpc_connection_send_message_with_reply: "If the remote service exits
// prematurely before the reply was received, the
// XPC_ERROR_CONNECTION_INTERRUPTED error will be returned." A request that
// expects a reply carries its own send-once right to a reply port of its
// own; a server that drops the request unanswered (releases it, or exits
// holding it) makes the kernel send MACH_NOTIFY_SEND_ONCE to that port, and
// the call completes once with an error.
//
// The program links libxpc.so.5 by its soname with no run path, so
// LD_LIBRARY_PATH selects the library under test; each case prints the path
// of the libxpc it loaded. A forked child keeps its parent's library.
//
// Port names on rmxOS are file descriptors (kern.proc.filedesc, KF_TYPE_PORT
// 17); mach_port_names is not implemented.
const std = @import("std");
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
    @cInclude("sys/sysctl.h");
    @cInclude("sys/user.h");
    @cInclude("sys/wait.h");
    @cInclude("dlfcn.h");
    @cInclude("poll.h");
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

// A named service served from a forked child (stage_a.zig's listeners serve
// theirs in one process). The child exits holding the first request, before
// it has sent the client anything.
//
// op-775: a forked child's checked-in service port dies with it, and the
// client's dead-name path then interrupts the connection on any library. So
// before it exits the child gives the service port's receive right back to
// the parent, on a channel port the parent checked in. The service port
// lives on; only the held request's send-once right ends at exit.
extern var bootstrap_port: u32;
extern fn bootstrap_check_in(u32, [*:0]const u8, *u32) c_int;
extern fn bootstrap_look_up(u32, [*:0]const u8, *u32) c_int;
const PortMessage = extern struct { header: c.mach_msg_header_t, count: u32, port: PortDescriptor, trailer: [128]u8 };
var child_held: c_int = -1;
var child_service: u32 = 0;
var child_back: u32 = 0;
fn childServer(name: [*:0]const u8, back_name: [*:0]const u8, ready: c_int, held: c_int) noreturn {
    _ = c.alarm(10);
    child_held = held;
    const l = xpc_connection_create_mach_service(name, dispatch_queue_create("op757.child", null), LISTENER);
    if (l == null) c._exit(80);
    setHandler(l, &childListener, null, null);
    xpc_connection_resume(l);
    // In one task a send right shares the name of its receive right: the
    // look-up names the receive right the listener checked in.
    if (bootstrap_look_up(bootstrap_port, name, &child_service) != 0) c._exit(83);
    if ((portType(child_service) & c.MACH_PORT_TYPE_RECEIVE) == 0) c._exit(84);
    if (bootstrap_look_up(bootstrap_port, back_name, &child_back) != 0) c._exit(85);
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
    // Hold the request, give the service port back, say so, and exit with
    // the request unanswered.
    _ = xpc_retain(o);
    var m = std.mem.zeroes(PortMessage);
    m.header.msgh_bits = COMPLEX | c.MACH_MSG_TYPE_COPY_SEND;
    m.header.msgh_size = @offsetOf(PortMessage, "trailer");
    m.header.msgh_remote_port = child_back;
    m.header.msgh_id = 775;
    m.count = 1;
    m.port = .{ .name = child_service, .pad1 = 0, .pad2 = 0, .disposition = c.MACH_MSG_TYPE_MOVE_RECEIVE, .kind = c.MACH_MSG_PORT_DESCRIPTOR };
    if (c.mach_msg(&m.header, c.MACH_SEND_MSG | c.MACH_SEND_TIMEOUT, m.header.msgh_size, 0, 0, 1000, 0) != 0) c._exit(86);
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
    var back_buf: [96]u8 = undefined;
    const bn = c.snprintf(&back_buf, back_buf.len, "org.rmxos.op757.back.%d", c.getpid());
    need(bn > 0 and bn < back_buf.len, "channel name");
    const back_name: [*:0]const u8 = @ptrCast(&back_buf);
    var back: u32 = 0;
    need(bootstrap_check_in(bootstrap_port, back_name, &back) == 0, "channel check-in");
    var ready: [2]c_int = undefined;
    var held: [2]c_int = undefined;
    need(c.pipe(&ready) == 0 and c.pipe(&held) == 0, "pipes");
    // Fork before this process uses libdispatch or libxpc.
    const pid = c.fork();
    need(pid >= 0, "fork");
    if (pid == 0) {
        _ = c.close(ready[0]);
        _ = c.close(held[0]);
        childServer(name, back_name, ready[1], held[1]);
    }
    _ = c.close(ready[1]);
    _ = c.close(held[1]);
    const served = readByte(ready[0], 'r', 3000);
    fact(case, "child_serving", 1, @intFromBool(served));
    if (!served) {
        _ = c.kill(pid, c.SIGKILL);
        _ = c.waitpid(pid, null, 0);
        conclude(case);
    }
    const client = &exit_client;
    client.init();
    const conn = xpc_connection_create_mach_service(name, dispatch_queue_create("op757.exit.client", null), 0);
    need(conn != null, "named client");
    setHandler(conn, &recordInto, client, newEnd("named_client"));
    xpc_connection_resume(conn);
    const reply = &exit_reply;
    reply.init();
    sendWithReply(conn, 7, reply);
    const holding = readByte(held[0], 'h', 3000);
    const t0 = nowMs();
    fact(case, "server_held_request", 1, @intFromBool(holding));
    // The service port's receive right, back from the child: it outlives it.
    var m = std.mem.zeroes(PortMessage);
    const got = c.mach_msg(&m.header, c.MACH_RCV_MSG | c.MACH_RCV_TIMEOUT, 0, @sizeOf(PortMessage), back, 2000, 0);
    const returned = got == 0 and (m.header.msgh_bits & COMPLEX) != 0 and m.count == 1 and m.port.disposition == c.MACH_MSG_TYPE_PORT_RECEIVE;
    const service: u32 = if (returned) m.port.name else 0;
    fact(case, "service_port_returned", 1, @intFromBool(returned));
    const done = reply.waitFor(1, LIMIT_MS);
    const elapsed = if (done) load(&reply.first_ms) -| t0 else nowMs() - t0;
    _ = c.printf("xpc_b0 case=%s reply_ms_after_hold=%llu service_type=0x%x\n", case, elapsed, if (returned) portType(service) else 0);
    var status: c_int = -1;
    var reaped: c_int = 0;
    const w0 = nowMs();
    while (reaped == 0 and nowMs() - w0 < 3000) {
        reaped = c.waitpid(pid, &status, c.WNOHANG);
        if (reaped == 0) _ = c.usleep(10_000);
    }
    if (reaped == 0) {
        _ = c.kill(pid, c.SIGKILL);
        _ = c.waitpid(pid, &status, 0);
    }
    // A second completion, or the connection's own interruption, would
    // arrive here; the service port is alive, so the connection has none.
    _ = c.usleep(200_000);
    fact(case, "exit_reply", INTERRUPTED, if (done) reply.first() else NONE);
    fact(case, "exit_within_limit", 1, @intFromBool(done and elapsed <= LIMIT_MS));
    fact(case, "exit_completions", 1, reply.count());
    fact(case, "connection_events_while_service_lives", 0, client.count());
    fact(case, "child_exited_zero", 1, @intFromBool(reaped == pid and status == 0));
    xpc_connection_cancel(conn);
    xpc_release(conn);
    if (returned) _ = c.mach_port_mod_refs(c.mach_task_self(), service, c.MACH_PORT_RIGHT_RECEIVE, -1);
    _ = c.mach_port_mod_refs(c.mach_task_self(), back, c.MACH_PORT_RIGHT_RECEIVE, -1);
    _ = c.close(ready[0]);
    _ = c.close(held[0]);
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
    sendValue(conn, 9);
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
const service_program = "/usr/tests/lib/libxpc/reply_right_test";
var job_path = [_:0]u8{0} ** 96;
var job_name: [96:0]u8 = undefined;
var job_events: Events = undefined;

fn launchctl(action: [*:0]const u8, system: bool) c_int {
    const binary = "/bin/launchctl";
    const pid = c.fork();
    if (pid < 0) return -1;
    if (pid == 0) {
        const args = [_:null]?[*:0]const u8{ binary, action, if (system) "system" else &job_path, if (system) &job_path else null };
        _ = c.execv(binary, @ptrCast(&args));
        c._exit(127);
    }
    var status: c_int = 0;
    if (c.waitpid(pid, &status, 0) != pid) return -1;
    return status;
}
fn removeJob() callconv(.c) void {
    if (job_path[0] == 0) return;
    _ = launchctl("unload", false);
    _ = c.unlink(&job_path);
    job_path[0] = 0;
}
fn startJob() void {
    _ = c.snprintf(&job_name, job_name.len, "org.rmxos.op922.declared.%d", c.getpid());
    _ = c.snprintf(&job_path, job_path.len, "/tmp/%s.plist", &job_name);
    need(c.atexit(&removeJob) == 0, "register job cleanup");
    const file = c.fopen(&job_path, "wx") orelse c.atf_tc_fail("create job plist");
    // The launchd child uses the same library selection as the test process.
    const base = c.getenv("LD_LIBRARY_PATH");
    need(c.fprintf(
        file,
        "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict>" ++
            "<key>Label</key><string>%s</string>" ++
            "<key>LimitLoadToSessionType</key><array><string>System</string></array>" ++
            "<key>MachServices</key><dict><key>%s</key><true/></dict>" ++
            "<key>ThrottleInterval</key><integer>0</integer>" ++
            "<key>ProgramArguments</key><array><string>%s</string><string>--declared-service</string><string>%s</string></array>" ++
            "<key>EnvironmentVariables</key><dict><key>LD_LIBRARY_PATH</key><string>%s</string></dict>" ++
            "</dict></plist>\n",
        &job_name,
        &job_name,
        service_program,
        &job_name,
        if (base == null) @as([*:0]const u8, "/usr/lib") else base,
    ) > 0 and c.fclose(file) == 0, "write job plist");
    need(launchctl("bootstrap", true) == 0, "load declared Mach service");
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
fn head(t: [*c]c.atf_tc_t) callconv(.c) void {
    _ = c.atf_tc_set_md_var(t, "timeout", "%s", "25");
}
fn declaredHead(t: [*c]c.atf_tc_t) callconv(.c) void {
    head(t);
    _ = c.atf_tc_set_md_var(t, "require.user", "%s", "root");
}
var cases: [11]c.atf_tc_t = undefined;
fn add(tp: [*c]c.atf_tp_t) callconv(.c) c.atf_error_t {
    const ids = [_][*:0]const u8{ "unrepliedRequestInterrupted_released", "unrepliedRequestInterrupted_exit", "unexpectedDescriptorReleased", "replyPortsReleased", "replyAfterCancel", "claimedReplyBeforeCancel", "declaredServiceExit", "replyThenExit", "replyQueueIsCurrent", "defaultReplyDoesNotHoldTheConnection", "peerIds" };
    const bodies = [_]*const fn ([*c]const c.atf_tc_t) callconv(.c) void{ &unrepliedReleased, &unrepliedExit, &unexpectedDescriptorReleased, &replyPortsReleased, &replyAfterCancel, &claimedReplyBeforeCancel, &declaredServiceExit, &replyThenExit, &replyQueueIsCurrent, &defaultReplyDoesNotHoldTheConnection, &peerIds };
    for (&cases, ids, bodies, 0..) |*tc, id, body, i| {
        const metadata = if (i < 6) &head else &declaredHead;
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
    return atf_tp_main(argc, argv, &add);
}
