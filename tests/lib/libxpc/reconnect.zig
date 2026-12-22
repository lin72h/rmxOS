// SPDX-License-Identifier: BSD-2-Clause
// Bounded real queue cycles and native child-server port watchers.
const std = @import("std");
const c = @cImport({
    @cInclude("atf-c.h");
    @cInclude("mach/mach.h");
    @cInclude("stdio.h");
    @cInclude("semaphore.h");
    @cInclude("pthread.h");
    @cInclude("time.h");
    @cInclude("unistd.h");
    @cInclude("poll.h");
    @cInclude("sys/wait.h");
    @cInclude("signal.h");
    @cInclude("dlfcn.h");
});
const O = ?*anyopaque;
extern fn xpc_connection_create_mach_service([*:0]const u8, O, u64) O;
extern fn xpc_connection_send_message(O, O) void;
extern fn xpc_connection_resume(O) void;
extern fn xpc_connection_suspend(O) void;
extern fn xpc_connection_cancel(O) void;
extern fn xpc_connection_set_finalizer_f(O, *const fn (O) callconv(.c) void) void;
extern fn xpc_release(O) void;
extern fn xpc_dictionary_create(O, O, usize) O;
extern fn xpc_dictionary_set_uint64(O, [*:0]const u8, u64) void;
extern fn xpc_dictionary_get_uint64(O, [*:0]const u8) u64;
extern var _xpc_error_connection_invalid: u8;
extern var _xpc_error_connection_interrupted: u8;
extern fn dispatch_queue_create([*:0]const u8, O) O;
extern fn dispatch_async_f(O, O, *const fn (O) callconv(.c) void) void;
extern fn dispatch_sync_f(O, O, *const fn (O) callconv(.c) void) void;
extern fn dispatch_release(O) void;
extern fn op500_local(O) u32;
extern fn op500_recv_queue(O) O;
extern fn op500_send_queue(O) O;
extern fn op500_event_handler(O, O, *const fn (O, O) callconv(.c) void) void;
extern fn op500_reply(O, O, O, O, *const fn (O, O) callconv(.c) void) void;
extern fn op500_pipe_send(O, u32, u32, u64) c_int;
extern fn op507_barrier(O, O, *const fn (O) callconv(.c) void) void;
extern fn op922_peer_port(O) u32;
extern fn op507_remote_pid(O) c_int;
extern fn op502_interrupted(O) u32;
extern var bootstrap_port: u32;
extern fn bootstrap_check_in(u32, [*:0]const u8, *u32) c_int;
extern fn bootstrap_look_up(u32, [*:0]const u8, *u32) c_int;
extern fn bootstrap_register(u32, [*:0]const u8, u32) c_int;
const Hooks = extern struct {
    before_handler: ?*const fn (O) callconv(.c) void = null,
    after_receive: ?*const fn (O, c_int) callconv(.c) void = null,
    receive: ?*const fn (*c.mach_msg_header_t, c_int, u32, u32, u32, u32, u32) callconv(.c) c_int = null,
    unpack: ?*const fn (O, usize) callconv(.c) void = null,
    source_cancelled: ?*const fn (O) callconv(.c) void = null,
    port_release: ?*const fn (O, u32, u32) callconv(.c) void = null,
    pending_free: ?*const fn (O) callconv(.c) void = null,
    lookup: ?*const fn (u32, [*:0]const u8, *u32) callconv(.c) c_int = null,
};
extern fn op500_install(*const Hooks) void;
var conn: O = null;
var target: O = null;
var replies: O = null;
var remote: u32 = 0;
var replacement: u32 = 0;
var which: u32 = 0;
var events: c.sem_t = undefined;
var done: c.sem_t = undefined;
var finalized: c.sem_t = undefined;
var reply_done: c.sem_t = undefined;
var acknowledged: c.sem_t = undefined;
var lookups: u64 = 0;
var interruptions: u64 = 0;
var invalids: u64 = 0;
var barriers: u64 = 0;
var valid_replies: u64 = 0;
var pending_calls: u64 = 0;
var pending_interrupted: u64 = 0;
var local_releases: u64 = 0;
var remote_releases: u64 = 0;
var old_releases: u64 = 0;
fn get(p: *u64) u64 {
    return @atomicLoad(u64, p, .seq_cst);
}
fn add(p: *u64) void {
    _ = @atomicRmw(u64, p, .Add, 1, .seq_cst);
}
fn need(ok: bool, msg: [*:0]const u8) void {
    if (!ok) c.atf_tc_fail("fixture setup: %s", msg);
}
fn wait(s: *c.sem_t, ms: u64) bool {
    var t: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_REALTIME, &t);
    const ns: @TypeOf(ms) = @as(u64, @intCast(t.tv_nsec)) + ms * 1_000_000;
    t.tv_sec += @intCast(ns / 1_000_000_000);
    t.tv_nsec = @intCast(ns % 1_000_000_000);
    return c.sem_timedwait(s, &t) == 0;
}
fn port() u32 {
    var p: u32 = 0;
    need(c.mach_port_allocate(c.mach_task_self(), c.MACH_PORT_RIGHT_RECEIVE, &p) == 0, "receive right");
    need(c.mach_port_insert_right(c.mach_task_self(), p, p, c.MACH_MSG_TYPE_MAKE_SEND) == 0, "send right");
    return p;
}
fn lookup(_: u32, name: [*:0]const u8, out: *u32) callconv(.c) c_int {
    if (!std.mem.eql(u8, std.mem.span(name), "op507.fixture.service")) return 1102;
    const n = @atomicRmw(u64, &lookups, .Add, 1, .seq_cst);
    const p = if (n == 0) remote else replacement;
    const kr = c.mach_port_mod_refs(c.mach_task_self(), p, c.MACH_PORT_RIGHT_SEND, 1);
    if (kr == 0) out.* = p;
    return kr;
}
fn release(p: O, _: u32, kind: u32) callconv(.c) void {
    if (p != conn) return;
    if (kind == 1) add(&remote_releases) else if (kind == 2) add(&local_releases) else if (kind == 3) add(&old_releases);
}
fn final(_: O) callconv(.c) void {
    _ = c.sem_post(&finalized);
}
// The barrier's block runs on the target queue, which the event handler and
// mode 3's own block hold while they send: the case waits for it, not they.
fn markBarrier(_: O) callconv(.c) void {
    add(&barriers);
    _ = c.sem_post(&done);
}
fn retry(_: O) callconv(.c) void {
    const obj = xpc_dictionary_create(null, null, 0);
    xpc_dictionary_set_uint64(obj, "value", 42);
    xpc_connection_send_message(conn, obj);
    xpc_release(obj);
    op507_barrier(conn, null, &markBarrier);
}
fn thread(_: O) callconv(.c) O {
    retry(null);
    return null;
}
fn event(_: O, obj: O) callconv(.c) void {
    if (obj == @as(O, @ptrCast(&_xpc_error_connection_interrupted))) {
        add(&interruptions);
        _ = c.sem_post(&events);
        if (which == 2 and get(&interruptions) == 1) retry(null);
    } else if (obj == @as(O, @ptrCast(&_xpc_error_connection_invalid))) add(&invalids);
}
fn reply(ctx: O, obj: O) callconv(.c) void {
    if (ctx == null) {
        if (obj != @as(O, @ptrCast(&_xpc_error_connection_invalid)) and obj != @as(O, @ptrCast(&_xpc_error_connection_interrupted)) and xpc_dictionary_get_uint64(obj, "value") == 42) add(&valid_replies);
    } else {
        add(&pending_calls);
        if (obj == @as(O, @ptrCast(&_xpc_error_connection_interrupted))) add(&pending_interrupted);
    }
    _ = c.sem_post(&reply_done);
}
fn noop(_: O) callconv(.c) void {}
fn acknowledge(_: O) callconv(.c) void {
    _ = c.sem_post(&acknowledged);
}
fn fence(q: O) void {
    for (0..2) |_| {
        dispatch_async_f(q, null, &acknowledge);
        need(wait(&acknowledged, 3000), "queue fence exceeded bound");
    }
}
fn setup(mode: u32) void {
    which = mode;
    for ([_]*c.sem_t{ &events, &done, &finalized, &reply_done, &acknowledged }) |s| need(c.sem_init(s, 0, 0) == 0, "semaphore");
    const hooks = Hooks{ .lookup = &lookup, .port_release = &release };
    op500_install(&hooks);
    target = dispatch_queue_create("op507.target", null);
    replies = dispatch_queue_create("op507.replies", null);
    conn = xpc_connection_create_mach_service("op507.fixture.service", target, 0);
    need(conn != null, "named client");
    op500_event_handler(conn, null, &event);
    xpc_connection_set_finalizer_f(conn, &final);
    xpc_connection_resume(conn);
}
fn finish() void {
    xpc_connection_cancel(conn);
    xpc_release(conn);
    need(wait(&finalized, 3000), "final cancellation");
    if (target != null) dispatch_release(target);
    if (replies != null) dispatch_release(replies);
}
// op-757: a request that expects a reply is complex: after the header, one
// port descriptor with its send-once reply right, then size, ID and bytes.
pub const PortDescriptor = extern struct { name: u32, pad1: u32, pad2: u16, disposition: u8, kind: u8 };
pub const RequestWire = extern struct { header: c.mach_msg_header_t, count: u32, port: PortDescriptor, size: usize, id: u64 };
extern fn op922_pipe_reply(O, u32, u32, u64) c_int;
// Answer a received request as its server would, with "value" on its own
// send-once right. That right is used then: its name is cleared so that
// mach_msg_destroy of the request does not release it a second time.
pub fn replyOnce(bytes: *align(8) [8192]u8, value: u64) c_int {
    return replyFrom(bytes, value, 0);
}
fn replyFrom(bytes: *align(8) [8192]u8, value: u64, local: u32) c_int {
    const w: *RequestWire = @ptrCast(bytes);
    if ((w.header.msgh_bits & c.MACH_MSGH_BITS_COMPLEX) == 0 or w.count != 1 or
        w.port.kind != c.MACH_MSG_PORT_DESCRIPTOR or w.port.disposition != c.MACH_MSG_TYPE_PORT_SEND_ONCE) return -1;
    const obj = xpc_dictionary_create(null, null, 0);
    xpc_dictionary_set_uint64(obj, "value", value);
    const kr = op922_pipe_reply(obj, w.port.name, local, w.id);
    xpc_release(obj);
    if (kr == 0) w.port.name = 0;
    return kr;
}
fn receive(p: u32, ms: u32, reply_port: ?u32) bool {
    var bytes: [8192]u8 align(8) = @splat(0);
    const h: *c.mach_msg_header_t = @ptrCast(&bytes);
    if (c.mach_msg(h, c.MACH_RCV_MSG | c.MACH_RCV_TIMEOUT, 0, bytes.len, p, ms, 0) != 0) return false;
    if (reply_port) |local| {
        const kr = replyFrom(&bytes, 42, local);
        // As a libxpc peer, this server keeps its right to the client's port:
        // a client learns that its peer went when the last one goes (op-144).
        h.msgh_remote_port = 0;
        c.mach_msg_destroy(h);
        return kr == 0;
    }
    c.mach_msg_destroy(h);
    return true;
}
fn report(name: [*:0]const u8, want: []const u64, got: []const u64) void {
    var bad = false;
    for (want, got, 0..) |e, o, i| {
        _ = c.printf("xpc507 case=%s fact=%u expected=%llu observed=%llu\n", name, @as(c_uint, @intCast(i)), e, o);
        bad = bad or e != o;
    }
    if (bad) c.atf_tc_fail("libxpc reconnect observations differ");
}
fn queueCase(mode: u32) void {
    remote = port();
    replacement = port();
    setup(mode);
    need(c.mach_port_mod_refs(c.mach_task_self(), remote, c.MACH_PORT_RIGHT_RECEIVE, -1) == 0, "service interruption");
    need(wait(&events, 3000), "interruption delivered");
    var worker: c.pthread_t = undefined;
    if (mode == 1) {
        xpc_connection_suspend(conn);
        need(c.pthread_create(&worker, null, &thread, null) == 0, "independent sender");
        need(c.pthread_detach(worker) == 0, "detached bounded sender");
    } else if (mode == 3) dispatch_async_f(target, null, &retry);
    const completed = wait(&done, 500);
    const before_lookups = get(&lookups);
    const arrived = receive(replacement, 0, null);
    if (mode == 1) {
        // Rescue occurs only after the observation, on both images.
        xpc_connection_resume(conn);
        if (!completed) need(wait(&done, 3000), "suspension rescue");
    }
    if (!completed and mode != 1) {
        // The event/target cycle cannot be unwound without changing its order.
        // ATF exits this process after the bounded facts; the guest keeps going.
        report(if (mode == 2) "handler_barrier" else "target_barrier", &.{ 1, 2, 1, 1, 1, 1 }, &.{ 0, before_lookups, @intFromBool(arrived), get(&barriers), 0, 0 });
        return;
    }
    finish();
    var refs: u32 = 0;
    _ = c.mach_port_get_refs(c.mach_task_self(), remote, c.MACH_PORT_RIGHT_DEAD_NAME, &refs);
    const old_refs = refs;
    _ = c.mach_port_destroy(c.mach_task_self(), remote);
    _ = c.mach_port_destroy(c.mach_task_self(), replacement);
    report(if (mode == 1) "suspended_barrier" else if (mode == 2) "handler_barrier" else "target_barrier", &.{ 1, 2, 1, 1, 1, 1 }, &.{ @intFromBool(completed), before_lookups, @intFromBool(arrived), get(&barriers), get(&old_releases), old_refs });
}
pub fn suspended() void {
    queueCase(1);
}
pub fn handler() void {
    queueCase(2);
}
pub fn targetQueue() void {
    queueCase(3);
}
const Transfer = extern struct {
    header: c.mach_msg_header_t,
    count: u32,
    descriptor: PortDescriptor,
    trailer: c.mach_msg_trailer_t,
};
fn returnService(p: u32, back_name: [*:0]const u8) void {
    var back: u32 = 0;
    if (bootstrap_look_up(bootstrap_port, back_name, &back) != 0) c._exit(5);
    var m = std.mem.zeroes(Transfer);
    m.header.msgh_bits = c.MACH_MSGH_BITS_COMPLEX | c.MACH_MSG_TYPE_COPY_SEND;
    m.header.msgh_remote_port = back;
    m.header.msgh_size = @offsetOf(Transfer, "trailer");
    m.count = 1;
    m.descriptor = .{ .name = p, .pad1 = 0, .pad2 = 0, .disposition = c.MACH_MSG_TYPE_MOVE_RECEIVE, .kind = c.MACH_MSG_PORT_DESCRIPTOR };
    if (c.mach_msg(&m.header, c.MACH_SEND_MSG | c.MACH_SEND_TIMEOUT, m.header.msgh_size, 0, 0, 1000, 0) != 0) c._exit(6);
}
fn readCommand(fd: c_int, ms: c_int) ?u8 {
    var ready = c.struct_pollfd{ .fd = fd, .events = c.POLLIN, .revents = 0 };
    var cmd: u8 = 0;
    if (c.poll(&ready, 1, ms) != 1 or c.read(fd, &cmd, 1) != 1) return null;
    return cmd;
}
const Child = struct { pid: c.pid_t, commands: c_int, service: u32 };
fn childServer(name: [*:0]const u8, back_name: [*:0]const u8) Child {
    var commands: [2]c_int = undefined;
    var ready: [2]c_int = undefined;
    need(c.pipe(&commands) == 0 and c.pipe(&ready) == 0, "child pipes");
    const pid = c.fork();
    need(pid >= 0, "private Mach space for child server");
    if (pid == 0) {
        _ = c.close(commands[1]);
        _ = c.close(ready[0]);
        var p: u32 = 0;
        if (bootstrap_check_in(bootstrap_port, name, &p) != 0) c._exit(1);
        const local = port();
        if (c.write(ready[1], "r", 1) != 1) c._exit(2);
        _ = c.close(ready[1]);
        while (true) {
            switch (readCommand(commands[0], 10000) orelse c._exit(3)) {
                'r' => if (!receive(p, 2000, local)) c._exit(4),
                'd' => if (c.mach_port_mod_refs(c.mach_task_self(), p, c.MACH_PORT_RIGHT_RECEIVE, -1) != 0) c._exit(7),
                'x' => c._exit(0),
                'b' => {
                    returnService(p, back_name);
                    c._exit(0);
                },
                else => c._exit(8),
            }
        }
    }
    _ = c.close(commands[0]);
    _ = c.close(ready[1]);
    need(readCommand(ready[0], 3000) == @as(?u8, 'r'), "child ready");
    _ = c.close(ready[0]);
    var service: u32 = 0;
    need(bootstrap_look_up(bootstrap_port, name, &service) == 0, "look up child service");
    return .{ .pid = pid, .commands = commands[1], .service = service };
}
fn command(child: Child, cmd: u8) void {
    need(c.write(child.commands, &cmd, 1) == 1, "child command");
}
fn reap(child: Child) void {
    var status: c_int = 0;
    var elapsed: u32 = 0;
    while (elapsed < 3000) : (elapsed += 10) {
        const rc = c.waitpid(child.pid, &status, c.WNOHANG);
        if (rc == child.pid) {
            need(status == 0, "child status");
            return;
        }
        need(rc == 0, "wait child");
        _ = c.usleep(10000);
    }
    _ = c.kill(child.pid, c.SIGKILL);
    c.atf_tc_fail("child exit exceeded bound");
}
fn request(ctx: O) void {
    const obj = xpc_dictionary_create(null, null, 0);
    need(obj != null, "request");
    xpc_dictionary_set_uint64(obj, "value", 42);
    op500_reply(conn, obj, replies, ctx, &reply);
    xpc_release(obj);
    fence(op500_send_queue(conn));
}
pub fn processWatcher() void {
    var a_name: [96]u8 = undefined;
    var b_name: [96]u8 = undefined;
    var back_name: [96]u8 = undefined;
    _ = c.snprintf(&a_name, a_name.len, "org.rmxos.op922.a.%d", c.getpid());
    _ = c.snprintf(&b_name, b_name.len, "org.rmxos.op922.b.%d", c.getpid());
    _ = c.snprintf(&back_name, back_name.len, "org.rmxos.op922.back.%d", c.getpid());
    var back: u32 = 0;
    need(bootstrap_check_in(bootstrap_port, @ptrCast(&back_name), &back) == 0, "service return channel");
    const a = childServer(@ptrCast(&a_name), @ptrCast(&back_name));
    const b = childServer(@ptrCast(&b_name), @ptrCast(&back_name));
    remote = a.service;
    replacement = b.service;
    setup(4);
    request(null);
    command(a, 'r');
    need(wait(&reply_done, 3000), "A native reply");
    fence(op500_recv_queue(conn));
    const a_port = op922_peer_port(conn);
    const saw_a = @intFromBool(op507_remote_pid(conn) == a.pid and a_port != 0 and a_port != remote);
    // Reserve A's name across reconnect so B cannot reuse its descriptor.
    need(c.mach_port_mod_refs(c.mach_task_self(), a_port, c.MACH_PORT_RIGHT_SEND, 1) == 0, "retain A watch name");
    command(a, 'd');
    need(wait(&events, 3000), "A send-right death");
    request(null);
    command(b, 'r');
    need(wait(&reply_done, 3000), "B native reply");
    fence(op500_recv_queue(conn));
    const saw_b = @intFromBool(op507_remote_pid(conn) == b.pid);
    const b_port = op922_peer_port(conn);
    const watched_b = @intFromBool(b_port != 0 and b_port != replacement and b_port != a_port);
    request(@ptrFromInt(1));
    command(a, 'x');
    reap(a);
    _ = wait(&events, 500);
    const a_events = get(&interruptions) - 1;
    const a_pending = get(&pending_calls);
    command(b, 'b');
    var m = std.mem.zeroes(Transfer);
    need(c.mach_msg(&m.header, c.MACH_RCV_MSG | c.MACH_RCV_TIMEOUT, 0, @sizeOf(Transfer), back, 2000, 0) == 0 and
        m.count == 1 and m.descriptor.disposition == c.MACH_MSG_TYPE_PORT_RECEIVE and m.descriptor.name == replacement, "B returned live service port");
    reap(b);
    need(wait(&events, 2000), "B peer port death interruption");
    need(!wait(&events, 1000), "exactly one B interruption");
    fence(op500_recv_queue(conn));
    fence(replies);
    const b_events = get(&interruptions) - 1 - a_events;
    const total_pending = get(&pending_calls);
    const error_pending = get(&pending_interrupted);
    const bad = get(&invalids);
    finish();
    _ = c.mach_port_deallocate(c.mach_task_self(), a_port);
    _ = c.mach_port_deallocate(c.mach_task_self(), remote);
    _ = c.mach_port_destroy(c.mach_task_self(), replacement);
    _ = c.mach_port_mod_refs(c.mach_task_self(), back, c.MACH_PORT_RIGHT_RECEIVE, -1);
    for ([_]Child{ a, b }) |child| _ = c.close(child.commands);
    report("process_watcher", &.{ 1, 1, 1, 0, 0, 1, 1, 1, 0, 2, 1, 1 }, &.{ saw_a, saw_b, watched_b, a_events, a_pending, b_events, total_pending, error_pending, bad, get(&valid_replies), get(&old_releases), get(&local_releases) });
}

// These cases use the real bootstrap lookup and a default target and reply
// queue. The consumer fixture supplies the server wire and reads the
// connection's original queue, watch and transition fields.
var held_entered: c.sem_t = undefined;
var held_release: c.sem_t = undefined;
var held_value: u64 = 0;
var held_returned: u64 = 0;
var events_while_held: u64 = 0;

fn heldReply(_: O, obj: O) callconv(.c) void {
    held_value = xpc_dictionary_get_uint64(obj, "value");
    _ = c.sem_post(&held_entered);
    if (wait(&held_release, 8000)) @atomicStore(u64, &held_returned, 1, .seq_cst);
    _ = c.sem_post(&done);
}

fn nativeEvent(_: O, obj: O) callconv(.c) void {
    if (obj == @as(O, @ptrCast(&_xpc_error_connection_interrupted))) {
        if (get(&held_returned) == 0) add(&events_while_held);
        add(&interruptions);
        _ = c.sem_post(&events);
    }
}

fn nativeSetup(case: [*:0]const u8, name: [*:0]const u8) void {
    var info: c.Dl_info = undefined;
    need(c.dladdr(@ptrCast(&xpc_connection_create_mach_service), &info) != 0 and info.dli_fname != null, "selected libxpc");
    _ = c.printf("xpc_b0 case=%s library=%s pid=%d\n", case, info.dli_fname, c.getpid());
    for ([_]*c.sem_t{ &events, &done, &finalized, &reply_done, &acknowledged, &held_entered, &held_release }) |s| {
        need(c.sem_init(s, 0, 0) == 0, "semaphore");
    }
    conn = xpc_connection_create_mach_service(name, null, 0);
    need(conn != null, "native client");
    op500_event_handler(conn, null, &nativeEvent);
    xpc_connection_set_finalizer_f(conn, &final);
    xpc_connection_resume(conn);
}

fn nativeRequest(child: Child, callback: *const fn (O, O) callconv(.c) void) void {
    const obj = xpc_dictionary_create(null, null, 0);
    need(obj != null, "native request");
    xpc_dictionary_set_uint64(obj, "value", 42);
    op500_reply(conn, obj, null, null, callback);
    xpc_release(obj);
    fence(op500_send_queue(conn));
    command(child, 'r');
}

fn liveSend(port_name: u32) bool {
    var kind: c.mach_port_type_t = 0;
    return c.mach_port_type(c.mach_task_self(), port_name, &kind) == 0 and
        kind & c.MACH_PORT_TYPE_SEND != 0;
}

fn nativePeer(child: Child) u32 {
    fence(op500_recv_queue(conn));
    const peer = op922_peer_port(conn);
    need(peer != child.service and liveSend(peer) and op507_remote_pid(conn) == child.pid, "live peer watch distinct from service");
    return peer;
}

fn waitForTransition() void {
    for (0..200) |_| {
        if (op502_interrupted(conn) != 0) break;
        _ = c.usleep(10_000);
    }
    need(op502_interrupted(conn) != 0, "service or peer watch marked the connection interrupted");
    fence(op500_recv_queue(conn));
}

fn awaitEvents(want: u64, max_ms: u64) bool {
    while (get(&interruptions) < want) {
        if (!wait(&events, max_ms)) return get(&interruptions) >= want;
    }
    return true;
}

fn nativeName(buffer: *[96:0]u8, suffix: [*:0]const u8) void {
    _ = c.snprintf(buffer, buffer.len, "org.rmxos.op939.%s.%d", suffix, c.getpid());
}

pub fn claimedReplyBeforeServiceInterrupt() void {
    const case = "claimedReplyBeforeServiceInterrupt";
    var name: [96:0]u8 = undefined;
    nativeName(&name, "service");
    const a = childServer(&name, &name);
    nativeSetup(case, &name);
    nativeRequest(a, &heldReply);
    need(wait(&held_entered, 3000), "A successful reply handler entered");
    const peer = nativePeer(a);
    command(a, 'd');
    waitForTransition();
    const service_only = !liveSend(a.service) and liveSend(peer);
    const early = get(&interruptions);
    _ = c.sem_post(&held_release);
    need(wait(&done, 3000), "A reply handler returned");
    const delivered = awaitEvents(1, 2000);
    finish();
    command(a, 'x');
    reap(a);
    _ = c.close(a.commands);
    _ = c.mach_port_deallocate(c.mach_task_self(), a.service);
    report(case, &.{ 42, 1, 0, 1, 0 }, &.{ held_value, @intFromBool(service_only), early, @intFromBool(delivered), get(&events_while_held) });
}

fn registerNative(name: [*:0]const u8, service: u32) void {
    // The launchd dead-name handler removes generation A's registration.
    for (0..200) |_| {
        const rc = bootstrap_register(bootstrap_port, name, service);
        if (rc == 0) return;
        _ = c.usleep(10_000);
    }
    need(false, "register current generation's service");
}

// The program learns that A is lost from a request's reply handler, while the
// event waits for the reply handler that is still running.
var late_told: c.sem_t = undefined;
var late_error: u32 = 0;
fn lateReply(_: O, obj: O) callconv(.c) void {
    if (obj == @as(O, @ptrCast(&_xpc_error_connection_interrupted))) late_error = 1;
    _ = c.sem_post(&late_told);
}
pub fn reconnectSeparatesDefaultReplyGroups() void {
    const case = "reconnectSeparatesDefaultReplyGroups";
    var a_name: [96:0]u8 = undefined;
    var b_name: [96:0]u8 = undefined;
    var back_name: [96:0]u8 = undefined;
    var service: [96:0]u8 = undefined;
    nativeName(&a_name, "a");
    nativeName(&b_name, "b");
    nativeName(&back_name, "back");
    nativeName(&service, "reconnect");
    var back: u32 = 0;
    need(bootstrap_check_in(bootstrap_port, &back_name, &back) == 0, "service return channel");
    const a = childServer(&a_name, &back_name);
    const b = childServer(&b_name, &back_name);
    registerNative(&service, a.service);
    nativeSetup(case, &service);
    nativeRequest(a, &heldReply);
    need(wait(&held_entered, 3000), "A successful reply handler entered");
    const a_peer = nativePeer(a);
    need(c.mach_port_mod_refs(c.mach_task_self(), a_peer, c.MACH_PORT_RIGHT_SEND, 1) == 0, "retain A watch name across reconnect");
    command(a, 'd');
    waitForTransition();
    const a_service_only = !liveSend(a.service) and liveSend(a_peer);
    const a_events = get(&interruptions);

    // Too late for A, so interrupted; what the program sends then is for B.
    need(c.sem_init(&late_told, 0, 0) == 0, "semaphore");
    const late = xpc_dictionary_create(null, null, 0);
    need(late != null, "late request");
    op500_reply(conn, late, null, null, &lateReply);
    xpc_release(late);
    need(wait(&late_told, 3000) and late_error == 1, "the late request is interrupted");
    registerNative(&service, b.service);
    nativeRequest(b, &reply);
    need(wait(&reply_done, 3000), "B default reply completed");
    const b_peer = nativePeer(b);
    need(b_peer != a_peer and op502_interrupted(conn) == 0, "B active with a new peer watch");
    command(b, 'b');
    var m = std.mem.zeroes(Transfer);
    need(c.mach_msg(&m.header, c.MACH_RCV_MSG | c.MACH_RCV_TIMEOUT, 0, @sizeOf(Transfer), back, 2000, 0) == 0 and
        m.count == 1 and m.descriptor.disposition == c.MACH_MSG_TYPE_PORT_RECEIVE and m.descriptor.name == b.service, "B returned live service port");
    reap(b);
    waitForTransition();
    const b_peer_only = !liveSend(b_peer) and liveSend(b.service);
    const b_while_held = awaitEvents(a_events + 1, 350);
    const a_still_held = get(&held_returned) == 0;
    _ = c.sem_post(&held_release);
    need(wait(&done, 3000), "A reply handler returned");
    const both = awaitEvents(2, 2000);

    finish();
    command(a, 'x');
    reap(a);
    for ([_]Child{ a, b }) |child| _ = c.close(child.commands);
    _ = c.mach_port_deallocate(c.mach_task_self(), a_peer);
    _ = c.mach_port_deallocate(c.mach_task_self(), a.service);
    _ = c.mach_port_destroy(c.mach_task_self(), b.service);
    _ = c.mach_port_mod_refs(c.mach_task_self(), back, c.MACH_PORT_RIGHT_RECEIVE, -1);
    _ = c.printf("xpc_b0 case=%s a_events_before_reconnect=%llu b_event_while_a_held=%llu\n", case, a_events, @as(u64, @intFromBool(b_while_held)));
    report(case, &.{ 42, 1, 1, 1, 1, 1, 1, 2 }, &.{ held_value, @intFromBool(a_service_only), get(&valid_replies), @intFromBool(b_peer_only), @intFromBool(b_while_held), @intFromBool(a_still_held), @intFromBool(both), get(&interruptions) });
}
