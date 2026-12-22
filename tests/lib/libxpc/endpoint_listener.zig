// SPDX-License-Identifier: BSD-2-Clause
// xpc-lite B0: an anonymous listener hands out peers; an endpoint and each
// connection made from it hold their own reference on the listener's port;
// a connection gives that reference up when it is cancelled or its listener
// goes, while its object is still held. All within one process. Quotations
// are from lib/libxpc/xpc/connection.h.
//
// Port names on rmxOS are file descriptors and mach_port_names is not
// implemented (sys/compat/mach/ipc/mach_port.c:233), so the task's names are
// its descriptor table's port entries (kern.proc.filedesc, KF_TYPE_PORT 17
// and KF_TYPE_PORTSET 18, as tests/lib/launchd/fd_inventory.zig counts them).
// The count the cases compare is the names a connection can own
// (mach_port_type): a port's receive right together with its send right, as
// a connection's own port is, and dead names (op-757). It leaves out every
// thread's MIG reply port, a receive right alone, and the send right that
// libdispatch caches to each worker thread's port
// (lib/libdispatch/src/shims/tsd.h:147), a send right alone: both come and
// go with threads.
//
// The program links libxpc.so.5 by its soname with no run path, so
// LD_LIBRARY_PATH selects the library under test. Each case prints the path
// of the libxpc it loaded.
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
    @cInclude("sys/sysctl.h");
    @cInclude("sys/user.h");
    @cInclude("dlfcn.h");
    @cInclude("errno.h");
    @cInclude("pthread.h");
    @cInclude("semaphore.h");
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
    @cInclude("time.h");
    @cInclude("unistd.h");
});
const O = ?*anyopaque;
extern fn xpc_connection_create(?[*:0]const u8, O) O;
extern fn xpc_connection_create_from_endpoint(O) O;
extern fn xpc_endpoint_create(O) O;
extern fn xpc_connection_set_event_handler(O, ?*anyopaque) void;
extern fn xpc_connection_set_context(O, ?*anyopaque) void;
extern fn xpc_connection_set_finalizer_f(O, *const fn (?*anyopaque) callconv(.c) void) void;
extern fn xpc_connection_resume(O) void;
extern fn xpc_connection_cancel(O) void;
extern fn xpc_connection_set_target_queue(O, O) void;
extern fn xpc_connection_send_barrier(O, ?*anyopaque) void;
extern fn dispatch_queue_set_specific(O, *const anyopaque, ?*anyopaque, ?*const fn (?*anyopaque) callconv(.c) void) void;
extern fn dispatch_get_specific(*const anyopaque) ?*anyopaque;
extern fn dispatch_async_f(O, ?*anyopaque, *const fn (?*anyopaque) callconv(.c) void) void;
extern fn xpc_connection_send_message(O, O) void;
extern fn xpc_connection_send_message_with_reply(O, O, O, ?*anyopaque) void;
extern fn xpc_dictionary_create(O, O, usize) O;
extern fn xpc_dictionary_create_reply(O) O;
extern fn xpc_dictionary_set_uint64(O, [*:0]const u8, u64) void;
extern fn xpc_dictionary_get_uint64(O, [*:0]const u8) u64;
extern fn xpc_get_type(O) ?*const anyopaque;
extern fn xpc_release(O) void;
extern fn dispatch_queue_create([*:0]const u8, O) O;
extern const _xpc_error_connection_invalid: u8;
extern const _xpc_error_connection_interrupted: u8;
extern const _xpc_type_connection: u8;
extern const _xpc_type_dictionary: u8;
extern var _NSConcreteStackBlock: [32]?*anyopaque;
extern fn _Block_copy(?*const anyopaque) ?*anyopaque;
extern fn _Block_release(?*const anyopaque) void;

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

// The events one handler saw, in order.
const Events = struct {
    sem: c.sem_t = undefined,
    log: [16]u64 = @splat(0),
    n: u64 = 0,
    fn init(e: *Events) void {
        e.* = .{};
        _ = c.sem_init(&e.sem, 0, 0);
    }
    fn record(e: *Events, code: u64) void {
        const i = @atomicRmw(u64, &e.n, .Add, 1, .seq_cst);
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

// Blocks ABI (BlocksRuntime runtime.c), as in ool_limit.zig: a stack literal
// copied to the heap once. The handler gets its context and the connection
// it was set on, so a peer's handler can reply on its peer. A connection's
// handler block carries the connection's End; a reply block carries none.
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
fn setHandler(conn: O, f: Fn, ctx: ?*anyopaque, end: *End) void {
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
    _ = c.printf("xpc_b0 case=%s library=%s codes=invalid:%llu,interrupted:%llu,peer:%llu,none:%llu\n", case, path, INVALID, INTERRUPTED, PEER, NONE);
    _ = c.fflush(null);
}

// ---- The task's port names -------------------------------------------------

const Snapshot = struct {
    fds: [2048]c_int = undefined,
    types: [2048]u32 = undefined,
    n: usize = 0,
    ports: u64 = 0, // every port and port-set name
    held: u64 = 0, // names holding a receive and a send right, or a dead name
};
fn snapshot(s: *Snapshot) void {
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
        if (f.kf_type == 17 or f.kf_type == 18) {
            s.ports += 1;
            var t: c.mach_port_type_t = 0;
            if (f.kf_type == 17 and c.mach_port_type(c.mach_task_self(), @intCast(f.kf_fd), &t) == 0) {
                if (ownable(t)) s.held += 1;
            }
            need(s.n < s.fds.len, "port names fit the snapshot");
            s.fds[s.n] = f.kf_fd;
            s.types[s.n] = t;
            s.n += 1;
        }
        offset += @intCast(f.kf_structsize);
    }
}
fn ownable(t: c.mach_port_type_t) bool {
    const both = c.MACH_PORT_TYPE_RECEIVE | c.MACH_PORT_TYPE_SEND;
    return (t & both) == both or (t & c.MACH_PORT_TYPE_DEAD_NAME) != 0;
}
// Each name of b that a is without, or whose type differs, with its rights'
// references: what the end of a case holds that its start did not.
fn printAdded(case: [*:0]const u8, a: *const Snapshot, b: *const Snapshot) void {
    var added: u32 = 0;
    for (b.fds[0..b.n], b.types[0..b.n]) |fd, t| {
        var same = false;
        for (a.fds[0..a.n], a.types[0..a.n]) |x, u| same = same or (x == fd and u == t);
        if (same) continue;
        added += 1;
        const name: u32 = @intCast(fd);
        _ = c.printf("xpc_b0 case=%s added_name=%d type=0x%x ownable=%d send=%llu receive=%llu send_once=%llu dead=%llu\n", case, fd, t, @as(c_int, @intFromBool(ownable(t))), refs(name, c.MACH_PORT_RIGHT_SEND), refs(name, c.MACH_PORT_RIGHT_RECEIVE), refs(name, c.MACH_PORT_RIGHT_SEND_ONCE), refs(name, c.MACH_PORT_RIGHT_DEAD_NAME));
    }
    _ = c.printf("xpc_b0 case=%s added_names=%u\n", case, added);
    _ = c.fflush(null);
}
// The one port name made between two snapshots that holds a receive right
// and a send right, as a new connection's own port does.
fn onlyNew(a: *const Snapshot, b: *const Snapshot) ?u32 {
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
fn held() u64 {
    var s: Snapshot = undefined;
    snapshot(&s);
    return s.held;
}
// The held-name count once it equals target, or its last value after ms.
fn settleHeld(target: u64, ms: u64) u64 {
    const start = nowMs();
    var n = held();
    while (n != target and nowMs() - start < ms) {
        _ = c.usleep(10_000);
        n = held();
    }
    return n;
}
// The held-name count once five readings 50 ms apart agree, within ms.
fn stableHeld(ms: u64) u64 {
    const start = nowMs();
    var last = held();
    var same: u32 = 0;
    while (same < 5 and nowMs() - start < ms) {
        _ = c.usleep(50_000);
        const n = held();
        same = if (n == last) same + 1 else 0;
        last = n;
    }
    return last;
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
fn isDead(name: u32) bool {
    var t: c.mach_port_type_t = 0;
    return c.mach_port_type(c.mach_task_self(), name, &t) == 0 and (t & c.MACH_PORT_TYPE_DEAD_NAME) != 0;
}

// ---- A listener and its peers ----------------------------------------------

const Mode = enum { serve, refuse };
const Listen = struct {
    mode: Mode,
    listener_events: Events = .{},
    peer_events: Events = .{},
    finalized: c.sem_t = undefined,
    fn init(s: *Listen, mode: Mode) void {
        s.* = .{ .mode = mode };
        s.listener_events.init();
        s.peer_events.init();
        _ = c.sem_init(&s.finalized, 0, 0);
    }
};
fn peerFinalized(ctx: ?*anyopaque) callconv(.c) void {
    const s: *Listen = @ptrCast(@alignCast(ctx.?));
    _ = c.sem_post(&s.finalized);
}
// A peer answers each request with value + 1.
fn peerEvent(ctx: ?*anyopaque, peer: O, o: O) callconv(.c) void {
    const s: *Listen = @ptrCast(@alignCast(ctx.?));
    const code = eventCode(o);
    if (code < INVALID) {
        const r = xpc_dictionary_create_reply(o);
        if (r != null) {
            xpc_dictionary_set_uint64(r, "value", code + 1);
            xpc_connection_send_message(peer, r);
            xpc_release(r);
        }
    }
    s.peer_events.record(code);
}
// "listener connections will receive connections and not messages ... You
// must set an event handler and resume the connection. If you do not wish to
// accept the connection, you may simply call xpc_connection_cancel() on it."
fn listenerEvent(ctx: ?*anyopaque, _: O, o: O) callconv(.c) void {
    const s: *Listen = @ptrCast(@alignCast(ctx.?));
    const code = eventCode(o);
    s.listener_events.record(code);
    if (code != PEER) return;
    switch (s.mode) {
        .serve => {
            setHandler(o, &peerEvent, s, newEnd("peer"));
            xpc_connection_resume(o);
        },
        .refuse => {
            xpc_connection_set_context(o, s);
            xpc_connection_set_finalizer_f(o, &peerFinalized);
            xpc_connection_cancel(o);
        },
    }
}

// ---- anonymousListenerPeer ---------------------------------------------------

// What the case's handlers and reply blocks reach (op-805).
var anon_refuse: Listen = undefined;
var anon_refused_client: Events = undefined;
var anon_serve: Listen = undefined;
var anon_client: Events = undefined;
var anon_replies: Events = undefined;
fn anonymousListenerPeer(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "anonymousListenerPeer";
    library(case);
    // A listener that refuses its peer. The client's own port is found
    // before anything is resumed, while nothing else makes or frees names.
    const refuse = &anon_refuse;
    refuse.init(.refuse);
    const refused_client = &anon_refused_client;
    refused_client.init();
    const la = xpc_connection_create(null, dispatch_queue_create("op751.refuse", null));
    need(la != null, "refusing listener");
    setHandler(la, &listenerEvent, refuse, newEnd("refusing_listener"));
    const ea = xpc_endpoint_create(la);
    need(ea != null, "refusing listener's endpoint");
    var before: Snapshot = undefined;
    var after: Snapshot = undefined;
    snapshot(&before);
    const ca = xpc_connection_create_from_endpoint(ea);
    snapshot(&after);
    need(ca != null, "connection from the refusing listener's endpoint");
    xpc_release(ea);
    const local = onlyNew(&before, &after) orelse c.atf_tc_fail("setup: one new port for the connection");
    setHandler(ca, &recordInto, refused_client, newEnd("refused_client"));
    xpc_connection_resume(la);
    xpc_connection_resume(ca);
    sendValue(ca, 7);
    const heard = refuse.listener_events.waitFor(1, 3000);
    const disposed = heard and refuse.listener_events.first() == PEER and waitMs(&refuse.finalized, 3000);
    fact(case, "refuse_listener_first_event", PEER, if (heard) refuse.listener_events.first() else NONE);
    fact(case, "refused_peer_disposed", 1, @intFromBool(disposed));
    // The send right the message carried for replies was the peer's to drop,
    // and an active client keeps none of its own (op-144).
    fact(case, "refused_reply_right_released", 0, settleRefs(local, c.MACH_PORT_RIGHT_SEND, 0, 3000));
    fact(case, "refused_peer_events", 0, refuse.peer_events.count());
    fact(case, "refuse_listener_events", 1, refuse.listener_events.count());
    conclude(case);

    // A listener that serves its peer: one connection to the listener, the
    // message to the peer once it has a handler and is resumed, and the
    // peer's reply to the sender.
    const serve = &anon_serve;
    serve.init(.serve);
    const client = &anon_client;
    client.init();
    const replies = &anon_replies;
    replies.init();
    const lb = xpc_connection_create(null, dispatch_queue_create("op751.serve", null));
    need(lb != null, "serving listener");
    setHandler(lb, &listenerEvent, serve, newEnd("serving_listener"));
    xpc_connection_resume(lb);
    const eb = xpc_endpoint_create(lb);
    need(eb != null, "serving listener's endpoint");
    const cb = xpc_connection_create_from_endpoint(eb);
    need(cb != null, "connection from the serving listener's endpoint");
    xpc_release(eb);
    setHandler(cb, &recordInto, client, newEnd("client"));
    xpc_connection_resume(cb);
    sendWithReply(cb, 751, replies);
    const replied = replies.waitFor(1, 3000);
    const served = serve.peer_events.waitFor(1, 3000);
    fact(case, "reply_value", 752, if (replied) replies.first() else NONE);
    fact(case, "peer_first_event", 751, if (served) serve.peer_events.first() else NONE);
    fact(case, "peer_events", 1, serve.peer_events.count());
    fact(case, "listener_first_event", PEER, serve.listener_events.first());
    fact(case, "listener_events", 1, serve.listener_events.count());
    fact(case, "client_events", 0, client.count());
    xpc_connection_cancel(cb);
    xpc_release(cb);
    xpc_connection_cancel(ca);
    xpc_release(ca);
    xpc_connection_cancel(lb);
    xpc_release(lb);
    xpc_connection_cancel(la);
    xpc_release(la);
    finalEvents(case);
    conclude(case);
}

// ---- endpointOwnsRight -------------------------------------------------------

// In one task every send right to the listener's port shares the name of its
// receive right, so the references on that name are what can be counted.
var owns_serve: Listen = undefined;
var owns_client: Events = undefined;
var owns_replies: Events = undefined;
fn endpointOwnsRight(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "endpointOwnsRight";
    library(case);
    const serve = &owns_serve;
    serve.init(.serve);
    const client = &owns_client;
    client.init();
    const replies = &owns_replies;
    replies.init();
    var before: Snapshot = undefined;
    var after: Snapshot = undefined;
    snapshot(&before);
    const l = xpc_connection_create(null, dispatch_queue_create("op751.owns", null));
    snapshot(&after);
    need(l != null, "listener");
    const name = onlyNew(&before, &after) orelse c.atf_tc_fail("setup: one new port for the listener");
    const send = c.MACH_PORT_RIGHT_SEND;
    fact(case, "send_refs_listener", 1, refs(name, send));
    const e = xpc_endpoint_create(l);
    need(e != null, "endpoint");
    fact(case, "send_refs_with_endpoint", 2, refs(name, send));
    const conn = xpc_connection_create_from_endpoint(e);
    need(conn != null, "connection from the endpoint");
    fact(case, "send_refs_with_connection", 3, refs(name, send));
    xpc_release(e);
    fact(case, "send_refs_endpoint_released", 2, refs(name, send));
    conclude(case);

    setHandler(l, &listenerEvent, serve, newEnd("listener"));
    xpc_connection_resume(l);
    const client_end = newEnd("client");
    setHandler(conn, &recordInto, client, client_end);
    xpc_connection_resume(conn);
    sendWithReply(conn, 41, replies);
    const replied = replies.waitFor(1, 3000);
    fact(case, "reply_after_endpoint_released", 42, if (replied) replies.first() else NONE);
    fact(case, "send_refs_connected", 2, refs(name, send));
    xpc_connection_cancel(conn);
    // Its final INVALID before the count.
    _ = awaitEnd(client_end, 3000);
    fact(case, "send_refs_after_cancel", 1, settleRefs(name, send, 1, 3000));
    const ended = client.waitFor(1, 3000);
    fact(case, "client_final_event", INVALID, if (ended) client.first() else NONE);
    // The last reference: xpc_connection_destroy must not release it again.
    xpc_release(conn);
    _ = c.usleep(100_000);
    fact(case, "send_refs_after_release", 1, refs(name, send));
    fact(case, "client_events", 1, client.count());
    xpc_connection_cancel(l);
    xpc_release(l);
    finalEvents(case);
    conclude(case);
}

// ---- deadEndpointInvalid -----------------------------------------------------

// "this connection will receive XPC_ERROR_CONNECTION_INVALID if the listening
// side crashes, exits or cancels the listener connection."
var dead_events: Events = undefined;
var dead_queued: Events = undefined;
var dead_later: Events = undefined;
var dead_listener: Events = undefined;
fn deadEndpointInvalid(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "deadEndpointInvalid";
    library(case);
    const events = &dead_events;
    events.init();
    const queued = &dead_queued;
    queued.init();
    const later = &dead_later;
    later.init();
    const listener_events = &dead_listener;
    listener_events.init();
    var before: Snapshot = undefined;
    var after: Snapshot = undefined;
    snapshot(&before);
    const l = xpc_connection_create(null, null);
    snapshot(&after);
    need(l != null, "listener");
    const name = onlyNew(&before, &after) orelse c.atf_tc_fail("setup: one new port for the listener");
    const e = xpc_endpoint_create(l);
    need(e != null, "endpoint");
    // Never resumed: a handler sees its INVALID and does not activate it.
    setHandler(l, &recordInto, listener_events, newEnd("listener"));
    xpc_connection_cancel(l);
    xpc_release(l);
    // The listener's receive right goes on its send queue; the endpoint's
    // right then names a dead port.
    const start = nowMs();
    while (!isDead(name) and nowMs() - start < 3000) _ = c.usleep(10_000);
    const dead = c.MACH_PORT_RIGHT_DEAD_NAME;
    fact(case, "endpoint_name_dead", 1, @intFromBool(isDead(name)));
    fact(case, "dead_refs_endpoint", 1, refs(name, dead));
    conclude(case);

    const conn = xpc_connection_create_from_endpoint(e);
    fact(case, "connection_returned", 1, @intFromBool(conn != null));
    conclude(case);
    fact(case, "dead_refs_with_connection", 2, refs(name, dead));
    xpc_release(e);
    fact(case, "dead_refs_endpoint_released", 1, refs(name, dead));
    setHandler(conn, &recordInto, events, newEnd("client"));
    sendWithReply(conn, 1, queued);
    xpc_connection_resume(conn);
    sendWithReply(conn, 2, later);
    const ended = events.waitFor(1, 3000);
    const queued_done = queued.waitFor(1, 3000);
    const later_done = later.waitFor(1, 3000);
    // A second handler event would arrive here.
    _ = c.usleep(200_000);
    fact(case, "handler_first_event", INVALID, if (ended) events.first() else NONE);
    fact(case, "handler_events", 1, events.count());
    fact(case, "queued_send_reply", INVALID, if (queued_done) queued.first() else NONE);
    fact(case, "later_send_reply", INVALID, if (later_done) later.first() else NONE);
    // The connection gives up its dead name at cancellation.
    fact(case, "dead_refs_after_invalid", 0, settleRefs(name, dead, 0, 3000));
    xpc_release(conn);
    finalEvents(case);
    conclude(case);
}

// ---- heldConnectionReleases, cancelledConnectionReleases ---------------------

// One round: a listener stands for a client and gets one progress update
// from a connection made from its endpoint, which stands for the server.
const Round = struct {
    updates: u64 = 0,
    update_sem: c.sem_t = undefined,
    server_invalid: u64 = 0,
    server_interrupted: u64 = 0,
    server_other: u64 = 0,
    server_sem: c.sem_t = undefined,
    peers: u64 = 0,
    fn init(r: *Round) void {
        r.* = .{};
        _ = c.sem_init(&r.update_sem, 0, 0);
        _ = c.sem_init(&r.server_sem, 0, 0);
    }
};
fn clientUpdate(ctx: ?*anyopaque, _: O, o: O) callconv(.c) void {
    const r: *Round = @ptrCast(@alignCast(ctx.?));
    if (eventCode(o) < INVALID) {
        bump(&r.updates);
        _ = c.sem_post(&r.update_sem);
    }
}
// The client's listener accepts its peer. A library whose anonymous
// connection is not a listener gives the update to this handler itself; it
// counts as delivered, so the round goes on to the release under test.
fn clientListener(ctx: ?*anyopaque, x: O, o: O) callconv(.c) void {
    const r: *Round = @ptrCast(@alignCast(ctx.?));
    if (eventCode(o) == PEER) {
        bump(&r.peers);
        setHandler(o, &clientUpdate, r, newEnd("round_peer"));
        xpc_connection_resume(o);
        return;
    }
    clientUpdate(ctx, x, o);
}
fn serverEvent(ctx: ?*anyopaque, _: O, o: O) callconv(.c) void {
    const r: *Round = @ptrCast(@alignCast(ctx.?));
    // The cancelled listener ends its peer, and an INTERRUPTED may say so before
    // the INVALID, which says that the listener is gone.
    switch (eventCode(o)) {
        INVALID => {
            bump(&r.server_invalid);
            _ = c.sem_post(&r.server_sem);
        },
        INTERRUPTED => bump(&r.server_interrupted),
        else => bump(&r.server_other),
    }
}
fn oneRound(r: *Round, value: u64, cancel_server: bool, q: O) O {
    const l = xpc_connection_create(null, q);
    need(l != null, "client listener");
    setHandler(l, &clientListener, r, newEnd("round_listener"));
    xpc_connection_resume(l);
    const e = xpc_endpoint_create(l);
    need(e != null, "client listener's endpoint");
    const s = xpc_connection_create_from_endpoint(e);
    need(s != null, "server connection from the endpoint");
    xpc_release(e);
    setHandler(s, &serverEvent, r, newEnd("round_server"));
    xpc_connection_resume(s);
    sendValue(s, value);
    need(waitMs(&r.update_sem, 3000), "progress update reached the client");
    if (cancel_server) {
        xpc_connection_cancel(s);
        need(waitMs(&r.server_sem, 3000), "cancelled server connection's final event");
    }
    // The request is finished: the client cancels its listener.
    xpc_connection_cancel(l);
    xpc_release(l);
    return s;
}
const ROUNDS = 100;
var held_warm: Round = undefined;
var held_round: Round = undefined;
fn heldRounds(case: [*:0]const u8, cancel_server: bool) void {
    library(case);
    var names_rc: c_int = 0;
    {
        var list: c.mach_port_name_array_t = null;
        var types: c.mach_port_type_array_t = null;
        var n: c.mach_msg_type_number_t = 0;
        var t: c.mach_msg_type_number_t = 0;
        names_rc = c.mach_port_names(c.mach_task_self(), &list, &n, &types, &t);
    }
    _ = c.printf("xpc_b0 case=%s mach_port_names_rc=%d counted=kern.proc.filedesc names_with_receive_and_send_or_dead_name\n", case, names_rc);
    const q = dispatch_queue_create("op751.client", null);
    need(q != null, "client queue");
    // A first round lets libdispatch and libxpc make their one-time names.
    const warm = &held_warm;
    warm.init();
    const w = oneRound(warm, 1000, cancel_server, q);
    if (!cancel_server) _ = waitMs(&warm.server_sem, 3000);
    xpc_release(w);
    // The warm round's listener, server and peer end before the count.
    const warm_ended = awaitEnds(3000);
    const baseline = stableHeld(3000);
    var start: Snapshot = undefined;
    snapshot(&start);

    const r = &held_round;
    r.init();
    var servers: [ROUNDS]O = @splat(null);
    for (&servers, 0..) |*s, i| s.* = oneRound(r, i, cancel_server, q);
    // Held and never cancelled, each server connection still hears that its
    // listener is gone.
    const t0 = nowMs();
    while (load(&r.server_invalid) < ROUNDS and nowMs() - t0 < 5000) _ = c.usleep(10_000);
    // Every round's listener, server and peer ends before the names count.
    const rounds_ended = awaitEnds(5000);
    _ = c.printf("xpc_b0 case=%s ends_before_count warm=%llu rounds=%llu made=%llu\n", case, warm_ended, rounds_ended, load(&ends_made));
    const settled = settleHeld(baseline, 5000);
    var end: Snapshot = undefined;
    snapshot(&end);
    _ = c.printf("xpc_b0 case=%s ports_start=%llu ports_end=%llu held_start=%llu held_end=%llu\n", case, start.ports, end.ports, start.held, end.held);
    printAdded(case, &start, &end);
    fact(case, "rounds_delivered", ROUNDS, load(&r.updates));
    fact(case, "client_peers", ROUNDS, load(&r.peers));
    fact(case, "server_invalid", ROUNDS, load(&r.server_invalid));
    fact(case, "server_other_events", 0, load(&r.server_other));
    _ = c.printf("xpc_b0 case=%s server_interrupted=%llu\n", case, load(&r.server_interrupted));
    fact(case, "interrupted_once_at_most", 1, @intFromBool(load(&r.server_interrupted) <= ROUNDS));
    fact(case, "held_names_after_rounds", baseline, settled);
    for (servers) |s| xpc_release(s);
    fact(case, "held_names_after_release", baseline, settleHeld(baseline, 2000));
    finalEvents(case);
    conclude(case);
}
fn heldConnectionReleases(_: [*c]const c.atf_tc_t) callconv(.c) void {
    heldRounds("heldConnectionReleases", false);
}
fn cancelledConnectionReleases(_: [*c]const c.atf_tc_t) callconv(.c) void {
    heldRounds("cancelledConnectionReleases", true);
}

// ---- nullEndpointInvalid -----------------------------------------------------

fn ownsBoth(name: u32) bool {
    var t: c.mach_port_type_t = 0;
    const both = c.MACH_PORT_TYPE_RECEIVE | c.MACH_PORT_TYPE_SEND;
    return c.mach_port_type(c.mach_task_self(), name, &t) == 0 and (t & both) == both;
}
// An endpoint made from a listener that has already given up its port names
// no remote at all. Nothing is sent, so no failed send and no dead-name
// notification ends the connection: only activation's check of a connection
// from an endpoint (xpc_connection_attach) can.
var null_events: Events = undefined;
var null_listener: Events = undefined;
fn nullEndpointInvalid(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "nullEndpointInvalid";
    library(case);
    const events = &null_events;
    events.init();
    const listener_events = &null_listener;
    listener_events.init();
    var before: Snapshot = undefined;
    var after: Snapshot = undefined;
    snapshot(&before);
    const l = xpc_connection_create(null, null);
    snapshot(&after);
    need(l != null, "listener");
    const name = onlyNew(&before, &after) orelse c.atf_tc_fail("setup: one new port for the listener");
    // Never resumed: a handler sees its INVALID and does not activate it.
    setHandler(l, &recordInto, listener_events, newEnd("listener"));
    xpc_connection_cancel(l);
    // The listener's rights go on its send queue. Then its name holds no
    // receive right with a send right; the number itself may be reused.
    const start = nowMs();
    while (ownsBoth(name) and nowMs() - start < 3000) _ = c.usleep(10_000);
    fact(case, "listener_port_dropped", 1, @intFromBool(!ownsBoth(name)));
    conclude(case);
    const held_before = stableHeld(3000);
    const e = xpc_endpoint_create(l);
    fact(case, "endpoint_returned", 1, @intFromBool(e != null));
    conclude(case);
    const conn = xpc_connection_create_from_endpoint(e);
    fact(case, "connection_returned", 1, @intFromBool(conn != null));
    conclude(case);
    xpc_release(e);
    setHandler(conn, &recordInto, events, newEnd("client"));
    xpc_connection_resume(conn);
    const ended = events.waitFor(1, 3000);
    // A second event would arrive here.
    _ = c.usleep(200_000);
    fact(case, "handler_first_event", INVALID, if (ended) events.first() else NONE);
    fact(case, "handler_events", 1, events.count());
    fact(case, "held_names_after_invalid", held_before, settleHeld(held_before, 3000));
    xpc_release(conn);
    xpc_release(l);
    finalEvents(case);
    conclude(case);
}

// ---- barrierOrder, barrierBeforeActivation, barrierCancelled ----------------

// macOS 27.3.1 (op-128): xpc_connection_send_barrier returns without waiting;
// its block runs once, on the connection's target queue, after every message
// sent before it, and no later message goes out while it runs. How many
// messages the server had when the block started, and whether it had started
// when the call returned, vary there: neither is a fact here.
const Barrier = struct {
    conn: O = null,
    received: ?*Events = null, // the peer's messages
    expect: u64 = 0, // the block waits for this many of them
    issued: u64 = 0, // the call has returned
    later_sent: u64 = 0, // and the send after it
    hold: bool = false, // the block runs until later_sent
    runs: u64 = 0,
    on_target: u64 = 0,
    saw_later_sent: u64 = 0,
    at_end: u64 = 0,
    ended: c.sem_t = undefined,
    key: *const u8 = &target_key, // marks the queue the block is to run on
    order: u64 = 0, // its turn among a case's blocks and finalizer
    received_at_start: u64 = 0,
    then: ?*const fn (*Barrier) void = null, // the block's own work
    fn init(b: *Barrier, conn: O) void {
        b.* = .{ .conn = conn };
        _ = c.sem_init(&b.ended, 0, 0);
    }
};
const target_key: u8 = 0;
const second_key: u8 = 1;
fn targetQueue(label: [*:0]const u8) O {
    return markedQueue(label, &target_key);
}
fn markedQueue(label: [*:0]const u8, key: *const u8) O {
    const q = dispatch_queue_create(label, null);
    need(q != null, "target queue");
    dispatch_queue_set_specific(q, key, @ptrCast(@constCast(key)), null);
    return q;
}
fn awaitAtLeast(p: *u64, n: u64, ms: u64) bool {
    const start = nowMs();
    while (load(p) < n and nowMs() - start < ms) _ = c.usleep(1_000);
    return load(p) >= n;
}
const BarrierBlock = extern struct {
    isa: ?*anyopaque,
    flags: c_int,
    reserved: c_int,
    invoke: *const fn (*BarrierBlock) callconv(.c) void,
    descriptor: *const Descriptor,
    b: *Barrier,
};
const barrier_descriptor = Descriptor{ .reserved = 0, .size = @sizeOf(BarrierBlock) };
fn barrierInvoke(l: *BarrierBlock) callconv(.c) void {
    const b = l.b;
    bump(&b.runs);
    if (dispatch_get_specific(b.key) != null) bump(&b.on_target);
    b.order = turnTaken();
    if (b.received) |e| b.received_at_start = e.count();
    if (b.hold and awaitAtLeast(&b.later_sent, 1, 2000)) bump(&b.saw_later_sent);
    if (b.received) |e| {
        _ = awaitAtLeast(&e.n, b.expect, 2000);
        // A later message that went out while this block runs arrives now.
        _ = c.usleep(200_000);
        @atomicStore(u64, &b.at_end, e.count(), .seq_cst);
    }
    if (b.then) |f| f(b);
    _ = c.sem_post(&b.ended);
}
var turns: u64 = 0;
fn turnTaken() u64 {
    return @atomicRmw(u64, &turns, .Add, 1, .seq_cst) + 1;
}
// The call on a thread of its own: a library whose call waits for the block
// then fails a fact instead of the case's time limit.
fn issue(ctx: ?*anyopaque) callconv(.c) ?*anyopaque {
    sendBarrier(@ptrCast(@alignCast(ctx.?)));
    return null;
}
fn sendBarrier(b: *Barrier) void {
    var literal = BarrierBlock{ .isa = @ptrCast(&_NSConcreteStackBlock), .flags = 0, .reserved = 0, .invoke = &barrierInvoke, .descriptor = &barrier_descriptor, .b = b };
    xpc_connection_send_barrier(b.conn, @ptrCast(&literal));
    bump(&b.issued);
}
fn issueBarrier(b: *Barrier) bool {
    var t: c.pthread_t = undefined;
    need(c.pthread_create(&t, null, &issue, b) == 0, "barrier's calling thread");
    _ = c.pthread_detach(t);
    return awaitAtLeast(&b.issued, 1, 1000);
}
fn ranOnce(case: [*:0]const u8, b: *Barrier) void {
    fact(case, "block_ended", 1, @intFromBool(waitMs(&b.ended, 5000)));
    _ = c.usleep(100_000);
    fact(case, "block_runs", 1, load(&b.runs));
    fact(case, "block_on_target_queue", 1, load(&b.on_target));
}
// A served listener and a client of it with a target queue; not activated.
const Served = struct { listener: O, client: O };
fn servedPair(s: *Listen, client_events: *Events) Served {
    s.init(.serve);
    client_events.init();
    const l = xpc_connection_create(null, dispatch_queue_create("op128.server", null));
    need(l != null, "listener");
    setHandler(l, &listenerEvent, s, newEnd("listener"));
    xpc_connection_resume(l);
    const e = xpc_endpoint_create(l);
    need(e != null, "endpoint");
    const conn = xpc_connection_create_from_endpoint(e);
    need(conn != null, "client");
    xpc_release(e);
    xpc_connection_set_target_queue(conn, targetQueue("op128.target"));
    setHandler(conn, &recordInto, client_events, newEnd("client"));
    return .{ .listener = l, .client = conn };
}
fn retire(p: Served) void {
    xpc_connection_cancel(p.client);
    xpc_release(p.client);
    xpc_connection_cancel(p.listener);
    xpc_release(p.listener);
}
var barrier_serve: Listen = undefined;
var barrier_client: Events = undefined;
var barrier_one: Barrier = undefined;
var barrier_two: Barrier = undefined;
fn barrierOrder(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "barrierOrder";
    library(case);
    const p = servedPair(&barrier_serve, &barrier_client);
    const peer = &barrier_serve.peer_events;
    const b = &barrier_one;
    b.init(p.client);
    b.received = peer;
    b.expect = 5;
    b.hold = true;
    xpc_connection_resume(p.client);
    for (1..6) |i| sendValue(p.client, i);
    const returned = issueBarrier(b);
    sendValue(p.client, 6);
    bump(&b.later_sent);
    fact(case, "call_returned", 1, @intFromBool(returned));
    ranOnce(case, b);
    fact(case, "sixth_send_returned_before_block_end", 1, load(&b.saw_later_sent));
    fact(case, "received_at_block_end", 5, load(&b.at_end));
    fact(case, "received_after", 1, @intFromBool(awaitAtLeast(&peer.n, 6, 3000)));
    for (0..6) |i| fact(case, "message_in_order", i + 1, peer.log[i]);
    retire(p);
    finalEvents(case);
    conclude(case);
}
fn barrierBeforeActivation(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "barrierBeforeActivation";
    library(case);
    const p = servedPair(&barrier_serve, &barrier_client);
    const peer = &barrier_serve.peer_events;
    const b = &barrier_one;
    b.init(p.client);
    b.received = peer;
    b.expect = 1;
    sendValue(p.client, 1);
    fact(case, "call_returned", 1, @intFromBool(issueBarrier(b)));
    _ = c.usleep(200_000);
    fact(case, "block_runs_before_activation", 0, load(&b.runs));
    xpc_connection_resume(p.client);
    ranOnce(case, b);
    fact(case, "received_at_block_end", 1, load(&b.at_end));
    retire(p);
    finalEvents(case);
    conclude(case);
}
// The second half is rmxOS's own: on a connection cancelled and never
// activated, macOS runs the block and gives the INVALID only once it is
// activated; ours gives both at the cancel, as connection.h says ("invoked as
// part of the connection's unwinding process").
fn barrierCancelled(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "barrierCancelled";
    library(case);
    const p = servedPair(&barrier_serve, &barrier_client);
    const peer = &barrier_serve.peer_events;
    xpc_connection_resume(p.client);
    sendValue(p.client, 1);
    fact(case, "message_received", 1, @intFromBool(awaitAtLeast(&peer.n, 1, 3000)));
    xpc_connection_cancel(p.client);
    const b = &barrier_one;
    b.init(p.client);
    fact(case, "call_returned", 1, @intFromBool(issueBarrier(b)));
    ranOnce(case, b);

    const e = xpc_endpoint_create(p.listener);
    need(e != null, "second endpoint");
    const idle = xpc_connection_create_from_endpoint(e);
    need(idle != null, "connection never activated");
    xpc_release(e);
    xpc_connection_set_target_queue(idle, targetQueue("op128.idle"));
    setHandler(idle, &recordInto, &barrier_client, newEnd("idle"));
    const n = &barrier_two;
    n.init(idle);
    fact(case, "idle_call_returned", 1, @intFromBool(issueBarrier(n)));
    fact(case, "idle_block_runs_before_cancel", 0, load(&n.runs));
    xpc_connection_cancel(idle);
    ranOnce(case, n);
    xpc_release(idle);
    retire(p);
    finalEvents(case);
    conclude(case);
}

// The first block issues a second barrier, cancels the connection and lets its
// last reference go: the barriers hold it, so the finalizer comes after both.
var nested_finalizer: u64 = 0;
var nested_finalizer_order: u64 = 0;
fn nestedFinalizer(_: ?*anyopaque) callconv(.c) void {
    nested_finalizer_order = turnTaken();
    bump(&nested_finalizer);
}
fn nestSecond(b: *Barrier) void {
    sendBarrier(&barrier_two);
    xpc_connection_cancel(b.conn);
    xpc_release(b.conn);
}
fn barrierNested(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "barrierNested";
    library(case);
    const p = servedPair(&barrier_serve, &barrier_client);
    const first = &barrier_one;
    const second = &barrier_two;
    first.init(p.client);
    second.init(p.client);
    first.then = &nestSecond;
    xpc_connection_set_finalizer_f(p.client, &nestedFinalizer);
    xpc_connection_resume(p.client);
    fact(case, "call_returned", 1, @intFromBool(issueBarrier(first)));
    ranOnce(case, first);
    ranOnce(case, second);
    fact(case, "finalized", 1, @intFromBool(awaitAtLeast(&nested_finalizer, 1, 3000)));
    _ = c.usleep(100_000);
    fact(case, "finalizer_runs", 1, load(&nested_finalizer));
    fact(case, "first_block_order", 1, first.order);
    fact(case, "second_block_order", 2, second.order);
    fact(case, "finalizer_order", 3, nested_finalizer_order);
    xpc_connection_cancel(p.listener);
    xpc_release(p.listener);
    finalEvents(case);
    conclude(case);
}
fn barrierTargetChanged(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "barrierTargetChanged";
    library(case);
    const p = servedPair(&barrier_serve, &barrier_client);
    const first = &barrier_one;
    const second = &barrier_two;
    first.init(p.client);
    second.init(p.client);
    first.hold = true;
    second.key = &second_key;
    xpc_connection_resume(p.client);
    fact(case, "first_call_returned", 1, @intFromBool(issueBarrier(first)));
    fact(case, "first_block_started", 1, @intFromBool(awaitAtLeast(&first.runs, 1, 1000)));
    fact(case, "second_call_returned", 1, @intFromBool(issueBarrier(second)));
    xpc_connection_set_target_queue(p.client, markedQueue("op144.second", &second_key));
    _ = c.usleep(100_000);
    fact(case, "second_block_runs_while_first_is_held", 0, load(&second.runs));
    bump(&first.later_sent);
    ranOnce(case, first);
    ranOnce(case, second);
    fact(case, "first_block_saw_the_change", 1, load(&first.saw_later_sent));
    retire(p);
    finalEvents(case);
    conclude(case);
}

// A block on the client's serial target queue issues a barrier, sends a message
// and a request, and keeps the queue: both sends wait for the barrier's block,
// and that waits for the queue. Without the barrier both go out at once.
const Holding = struct {
    conn: O,
    barrier: ?*Barrier,
    replies: *Events,
    reply_queue: O,
    sent: c.sem_t = undefined,
    release: c.sem_t = undefined,
};
fn holdTarget(ctx: ?*anyopaque) callconv(.c) void {
    const h: *Holding = @ptrCast(@alignCast(ctx.?));
    if (h.barrier) |b| sendBarrier(b);
    sendValue(h.conn, 1);
    const m = message(2);
    const b = block(&recordInto, h.replies, null, null);
    xpc_connection_send_message_with_reply(h.conn, m, h.reply_queue, b);
    _Block_release(b);
    xpc_release(m);
    _ = c.sem_post(&h.sent);
    _ = c.sem_wait(&h.release);
}
var from_target: Holding = undefined;
var from_target_replies: Events = undefined;
fn heldTarget(case: [*:0]const u8, comptime kind: []const u8, comptime with: bool) void {
    const q = targetQueue("op144.held");
    const p = servedPair(&barrier_serve, &barrier_client);
    xpc_connection_set_target_queue(p.client, q);
    xpc_connection_resume(p.client);
    const peer = &barrier_serve.peer_events;
    const b = &barrier_one;
    b.init(p.client);
    b.received = peer;
    const h = &from_target;
    from_target_replies.init();
    h.* = .{ .conn = p.client, .barrier = if (with) b else null, .replies = &from_target_replies, .reply_queue = dispatch_queue_create("op144.replies", null) };
    need(c.sem_init(&h.sent, 0, 0) == 0 and c.sem_init(&h.release, 0, 0) == 0, "semaphores");
    dispatch_async_f(q, h, &holdTarget);
    need(waitMs(&h.sent, 3000), "the sends returned");
    if (with) {
        _ = c.usleep(300_000);
        fact(case, kind ++ "_received_while_held", 0, peer.count());
        fact(case, kind ++ "_block_runs_while_held", 0, load(&b.runs));
        fact(case, kind ++ "_answers_while_held", 0, from_target_replies.count());
    } else {
        fact(case, kind ++ "_received_while_held", 1, @intFromBool(awaitAtLeast(&peer.n, 2, 3000)));
    }
    _ = c.sem_post(&h.release);
    if (with) {
        ranOnce(case, b);
        fact(case, kind ++ "_received_before_block", 0, b.received_at_start);
        // The block waits 200 ms for a message that should not come.
        fact(case, kind ++ "_received_at_block_end", 0, load(&b.at_end));
    }
    const answered = from_target_replies.waitFor(1, 3000);
    fact(case, kind ++ "_answer", 3, if (answered) from_target_replies.first() else NONE);
    fact(case, kind ++ "_received", 2, peer.count());
    for (0..2) |i| fact(case, kind ++ "_message_in_order", i + 1, peer.log[i]);
    retire(p);
    _ = awaitEnds(3000);
}
fn barrierFromTargetQueue(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "barrierFromTargetQueue";
    library(case);
    heldTarget(case, "barrier", true);
    heldTarget(case, "control", false);
    finalEvents(case);
    conclude(case);
}

// ---- peerRequirementsRefused ---------------------------------------------------

// rmxOS has no code signing: each setter answers ENOTSUP and sets nothing, so
// the connection works as before. They are found by name, so a library without
// one fails a fact here and not the program's link.
fn setter(comptime F: type, name: [*:0]const u8) ?F {
    return @ptrCast(@alignCast(c.dlsym(c.RTLD_DEFAULT, name) orelse return null));
}
fn refused(case: [*:0]const u8, name: [*:0]const u8, rc: ?c_int) void {
    fact(case, name, c.ENOTSUP, if (rc) |r| @intCast(r) else NONE);
}
var refused_serve: Listen = undefined;
var refused_events: Events = undefined;
var refused_replies: Events = undefined;
fn peerRequirementsRefused(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const case = "peerRequirementsRefused";
    library(case);
    const p = servedPair(&refused_serve, &refused_events);
    const S = ?[*:0]const u8;
    const OfString = *const fn (O, S) callconv(.c) c_int;
    const OfValue = *const fn (O, S, O) callconv(.c) c_int;
    const OfObject = *const fn (O, O) callconv(.c) c_int;
    const prefix = "xpc_connection_set_peer_";
    const value = message(1);
    inline for (.{ .{ "code_signing_requirement", "anchor apple" }, .{ "entitlement_exists_requirement", "org.rmxos.absent" }, .{ "team_identity_requirement", "org.rmxos.peer" }, .{ "team_identity_requirement", null }, .{ "platform_identity_requirement", "org.rmxos.peer" }, .{ "platform_identity_requirement", null } }) |x| {
        const f = setter(OfString, prefix ++ x[0]);
        refused(case, x[0], if (f) |g| g(p.client, x[1]) else null);
    }
    const matches = setter(OfValue, prefix ++ "entitlement_matches_value_requirement");
    refused(case, "entitlement_matches_value_requirement", if (matches) |g| g(p.client, "org.rmxos.absent", value) else null);
    const lightweight = setter(OfObject, prefix ++ "lightweight_code_requirement");
    refused(case, "lightweight_code_requirement", if (lightweight) |g| g(p.client, value) else null);
    xpc_release(value);
    refused_replies.init();
    xpc_connection_resume(p.client);
    sendWithReply(p.client, 128, &refused_replies);
    fact(case, "reply_value", 129, if (refused_replies.waitFor(1, 3000)) refused_replies.first() else NONE);
    fact(case, "client_events", 0, refused_events.count());
    retire(p);
    finalEvents(case);
    conclude(case);
}

extern fn atf_tp_main(c_int, [*c][*c]u8, *const fn ([*c]c.atf_tp_t) callconv(.c) c.atf_error_t) c_int;
fn shortHead(t: [*c]c.atf_tc_t) callconv(.c) void {
    _ = c.atf_tc_set_md_var(t, "timeout", "%s", "20");
}
fn longHead(t: [*c]c.atf_tc_t) callconv(.c) void {
    _ = c.atf_tc_set_md_var(t, "timeout", "%s", "30");
}
var cases: [13]c.atf_tc_t = undefined;
fn add(tp: [*c]c.atf_tp_t) callconv(.c) c.atf_error_t {
    const names = [_][*:0]const u8{ "anonymousListenerPeer", "endpointOwnsRight", "deadEndpointInvalid", "heldConnectionReleases", "cancelledConnectionReleases", "nullEndpointInvalid", "barrierOrder", "barrierBeforeActivation", "barrierCancelled", "barrierNested", "barrierTargetChanged", "barrierFromTargetQueue", "peerRequirementsRefused" };
    const bodies = [_]*const fn ([*c]const c.atf_tc_t) callconv(.c) void{ &anonymousListenerPeer, &endpointOwnsRight, &deadEndpointInvalid, &heldConnectionReleases, &cancelledConnectionReleases, &nullEndpointInvalid, &barrierOrder, &barrierBeforeActivation, &barrierCancelled, &barrierNested, &barrierTargetChanged, &barrierFromTargetQueue, &peerRequirementsRefused };
    const heads = [_]*const fn ([*c]c.atf_tc_t) callconv(.c) void{ &shortHead, &shortHead, &shortHead, &longHead, &longHead, &shortHead, &shortHead, &shortHead, &shortHead, &shortHead, &shortHead, &shortHead, &shortHead };
    for (&cases, names, bodies, heads) |*tc, name, body, head| {
        var err = c.atf_tc_init(tc, name, head, body, null, c.atf_tp_get_config(tp));
        if (c.atf_is_error(err)) return err;
        err = c.atf_tp_add_tc(tp, tc);
        if (c.atf_is_error(err)) return err;
    }
    return c.atf_no_error();
}
pub export fn main(argc: c_int, argv: [*c][*c]u8) c_int {
    return atf_tp_main(argc, argv, &add);
}
