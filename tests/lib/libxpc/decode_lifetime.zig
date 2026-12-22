// SPDX-License-Identifier: BSD-2-Clause
// rmxOS-only wire fixture. Exercise the existing real pipe decoder through
// XPC_CONSUMER_FIXTURE's receive seam; no Mach call or fake decoder is used.
// Only malformedListRefused's last part, not in a host's `zig test`, sends a
// message: to a job of its own.
const std = @import("std");
const builtin = @import("builtin");
const c = @cImport({
    @cDefine("OS_OBJECT_USE_OBJC", "0");
    @cInclude("Availability.h");
    @cInclude("xpc/xpc.h");
    @cInclude("mach/mach.h");
    @cInclude("errno.h");
    @cInclude("fcntl.h");
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
    @cInclude("unistd.h");
    @cInclude("nv.h");
    @cInclude("projection.h");
});
extern fn op736_pipe_receive(u32, *u32, *c.xpc_object_t, *u64) c_int;
extern fn mallctl([*:0]const u8, ?*anyopaque, ?*usize, ?*anyopaque, usize) c_int;
var wire_buffer: ?*anyopaque = null;
var packed_size: usize = 0;
var source: ?*c.nvlist_t = null;
var nested: ?*c.nvlist_t = null;
var hooks: c.struct_op500_hooks = undefined;
fn check(label: []const u8, ok: bool) !void {
    if (!ok) {
        std.debug.print("decode_lifetime FAIL {s}\n", .{label});
        return error.ContractViolation;
    }
}
fn receive(h: [*c]c.mach_msg_header_t, _: c.mach_msg_option_t, _: u32, capacity: u32, _: u32, _: u32, _: u32) callconv(.c) c_int {
    // Native wire layout: header, size_t size, uint64_t id, wire_buffer bytes.
    const data_offset = std.mem.alignForward(usize, @sizeOf(c.mach_msg_header_t), @alignOf(usize)) + 16;
    const body_end = std.mem.alignForward(usize, data_offset + packed_size, 4);
    if (body_end + @sizeOf(c.mach_msg_audit_trailer_t) > capacity) return c.MACH_RCV_TOO_LARGE;
    const bytes: [*]u8 = @ptrCast(h);
    @memset(bytes[0..capacity], 0);
    h.* = std.mem.zeroes(c.mach_msg_header_t);
    h.*.msgh_size = @intCast(body_end);
    h.*.msgh_id = 211;
    @as(*usize, @ptrCast(@alignCast((bytes + data_offset - 16)))).* = packed_size;
    @as(*u64, @ptrCast(@alignCast((bytes + data_offset - 8)))).* = 211;
    @memcpy(bytes[data_offset..][0..packed_size], @as([*]const u8, @ptrCast(wire_buffer))[0..packed_size]);
    const trailer: *align(4) c.mach_msg_audit_trailer_t = @ptrCast(@alignCast(bytes + body_end));
    trailer.* = std.mem.zeroes(c.mach_msg_audit_trailer_t);
    trailer.msgh_trailer_type = c.MACH_MSG_TRAILER_FORMAT_0;
    trailer.msgh_trailer_size = @sizeOf(c.mach_msg_audit_trailer_t);
    return 0;
}
fn setup() !void {
    source = c.nvlist_create_dictionary(0);
    nested = c.nvlist_create_dictionary(0);
    try check("fixture nvlist allocations", source != null and nested != null);
    c.nvlist_add_string(nested, "text", "decoded-child");
    const payload: [4096]u8 = @splat('P');
    c.nvlist_add_binary(nested, "data", &payload, payload.len);
    const uuid: [16]u8 = @splat(0x5a);
    c.nvlist_add_uuid(nested, "uuid", @ptrCast(&uuid));
    c.nvlist_add_null(nested, "null");
    c.nvlist_add_nvlist_dictionary(source, "nested", nested);
    wire_buffer = c.nvlist_pack_buffer(source, null, &packed_size);
    try check("fixture wire_buffer", wire_buffer != null);
    hooks = std.mem.zeroes(c.struct_op500_hooks);
    hooks.receive = &receive;
    c.op500_install(&hooks);
}
fn teardown() void {
    c.free(wire_buffer);
    c.nvlist_destroy(source);
    c.nvlist_destroy(nested);
    hooks = std.mem.zeroes(c.struct_op500_hooks);
    c.op500_install(&hooks);
}
fn decode() !c.xpc_object_t {
    var root: c.xpc_object_t = null;
    var remote: u32 = 0;
    var id: u64 = 0;
    try check("real pipe decode result", op736_pipe_receive(0, &remote, &root, &id) == 0 and root != null and id == 211 and remote == 0);
    return root;
}
pub fn retainedDecodedChild() !void {
    try setup();
    defer teardown();
    const root = try decode();
    const container = c.xpc_dictionary_get_value(root, "nested");
    const child = c.xpc_retain(c.xpc_dictionary_get_value(container, "text"));
    const blob = c.xpc_retain(c.xpc_dictionary_get_value(container, "data"));
    c.xpc_release(root);
    const text = c.xpc_string_get_string_ptr(child);
    try check("retained decoded child survives root release", text != null and std.mem.eql(u8, std.mem.span(text), "decoded-child"));
    // Overwrite/free the original wire bytes before the final child access.
    @memset(@as([*]u8, @ptrCast(wire_buffer))[0..packed_size], 0x5a);
    c.free(wire_buffer);
    wire_buffer = null;
    const data: [*]const u8 = @ptrCast(c.xpc_data_get_bytes_ptr(blob));
    try check("decoded data independent of wire", data[0] == 'P' and data[4095] == 'P');
    c.xpc_release(child);
    c.xpc_release(blob);
}
fn allocated() !usize {
    _ = mallctl("thread.tcache.flush", null, null, null, 0);
    var epoch: u64 = 1;
    var size: usize = @sizeOf(u64);
    try check("allocator epoch", mallctl("epoch", &epoch, &size, &epoch, @sizeOf(u64)) == 0);
    var bytes: usize = 0;
    size = @sizeOf(usize);
    try check("allocator live bytes available", mallctl("stats.allocated", &bytes, &size, null, 0) == 0);
    return bytes;
}
pub fn repeatedDecodeHeap() !void {
    try setup();
    defer teardown();
    // Warm the same decoder, size classes and allocator-stat path first.
    for (0..32) |_| c.xpc_release(try decode());
    _ = try allocated();
    const before = try allocated();
    for (0..1024) |_| c.xpc_release(try decode());
    const after = try allocated();
    std.debug.print("decode_lifetime heap iterations=1024 before={d} after={d} growth={d}\n", .{ before, after, @as(i128, after) - before });
    try check("decode/release leaves live heap flat", after <= before);
}
// A UUID has 16 bytes. The list is packed with a binary value of n bytes under
// the only key, and the pair's type byte is then made a UUID's: an nvpair's
// header is type (1 byte), name size (2) and data size (8), then the name.
fn uuidOf(n: usize) !void {
    source = c.nvlist_create_dictionary(0);
    nested = null;
    const bytes: [32]u8 = @splat(0x5a);
    c.nvlist_add_binary(source, "uuid-key", &bytes, n);
    wire_buffer = c.nvlist_pack_buffer(source, null, &packed_size);
    try check("fixture wire_buffer", wire_buffer != null);
    const wire = @as([*]u8, @ptrCast(wire_buffer))[0..packed_size];
    const name = std.mem.indexOf(u8, wire, "uuid-key\x00") orelse return error.ContractViolation;
    try check("fixture pair header", name >= 11 and wire[name - 11] == c.NV_TYPE_BINARY);
    wire[name - 11] = c.NV_TYPE_UUID;
    hooks = std.mem.zeroes(c.struct_op500_hooks);
    hooks.receive = &receive;
    c.op500_install(&hooks);
}
pub fn uuidLengthRefused() !void {
    for ([_]usize{ 0, 1, 8, 15, 17, 32 }) |n| {
        try uuidOf(n);
        defer teardown();
        var root: c.xpc_object_t = null;
        var remote: u32 = 0;
        var id: u64 = 0;
        const rc = op736_pipe_receive(0, &remote, &root, &id);
        std.debug.print("decode_lifetime uuid length={d} rc={d} object={}\n", .{ n, rc, root != null });
        try check("a UUID of another length is refused", rc == c.EINVAL and root == null);
    }
    // The same list with 16 bytes is read, by the same process.
    try uuidOf(16);
    defer teardown();
    const root = try decode();
    const uuid = c.xpc_dictionary_get_uuid(root, "uuid-key");
    try check("a UUID of 16 bytes is read", uuid != null and std.mem.allEqual(u8, uuid[0..16], 0x5a));
    c.xpc_release(root);
}
// ---- Lists that libxpc cannot use (op-171) ----------------------------------
//
// Written byte by byte, as nvlist_pack() writes none of them. A list is its
// header (magic, version, flags and type of 1 byte, descriptors and size of 8)
// and its pairs; a pair is its header (type of 1 byte, name size of 2, data
// size of 8), its name with a NUL, and its data. A nested list's size counts
// all that follows it in the message, and a pair of type 255 ends it.
const DICTIONARY: u8 = c.NV_TYPE_NVLIST_DICTIONARY;
const ARRAY: u8 = c.NV_TYPE_NVLIST_ARRAY;
const list_header = 20;
const Wire = struct {
    bytes: [7168]u8 = undefined,
    n: usize = 0,
    lists: [160]usize = undefined, // where each list's header is
    count: usize = 0,
    fn put(w: *Wire, data: []const u8) void {
        @memcpy(w.bytes[w.n..][0..data.len], data);
        w.n += data.len;
    }
    fn number(w: *Wire, comptime T: type, v: T) void {
        w.put(std.mem.asBytes(&v));
    }
    fn list(w: *Wire, kind: u8) void {
        w.lists[w.count] = w.n;
        w.count += 1;
        w.put(&.{ 0x6c, 0, 0, kind });
        w.number(u64, 0);
        w.number(u64, 0);
    }
    fn pair(w: *Wire, kind: u8, name: []const u8, data: []const u8) void {
        w.header(kind, name, data.len);
        w.put(data);
    }
    fn header(w: *Wire, kind: u8, name: []const u8, size: u64) void {
        w.put(&.{kind});
        w.number(u16, @intCast(name.len + 1));
        w.number(u64, size);
        w.put(name);
        w.put(&.{0});
    }
    fn nest(w: *Wire, pair_kind: u8, name: []const u8, list_kind: u8) void {
        w.header(pair_kind, name, list_header);
        w.list(list_kind);
    }
    fn up(w: *Wire) void {
        w.header(255, "", 0);
    }
    // Every list's size, now that the message's end is known.
    fn close(w: *Wire) void {
        for (w.lists[0..w.count]) |at| {
            const left: u64 = w.n - at - list_header;
            @memcpy(w.bytes[at + 12 ..][0..8], std.mem.asBytes(&left));
        }
    }
};
const eight: [8]u8 = @splat(1);
const Bad = enum {
    nested_magic,
    nested_size,
    nested_cut,
    nested_empty,
    key_twice,
    key_twice_nested,
    list_twice,
    array_as_dictionary,
    dictionary_as_array,
    plain_as_dictionary,
    lists_129,
    number,
    pointer,
    plain_list,
    null_with_bytes,
    descriptor,
    up_at_top,
};
fn deep(w: *Wire, lists: usize) void {
    w.list(DICTIONARY);
    for (1..lists) |_| w.nest(DICTIONARY, "d", DICTIONARY);
    w.pair(c.NV_TYPE_UINT64, "bottom", &eight);
    for (1..lists) |_| w.up();
    w.close();
}
fn write(w: *Wire, bad: Bad) void {
    w.* = .{};
    if (bad == .lists_129) return deep(w, 129);
    w.list(DICTIONARY);
    w.pair(c.NV_TYPE_STRING, "text", "before\x00");
    switch (bad) {
        .nested_magic, .nested_size => {
            w.nest(DICTIONARY, "nested", DICTIONARY);
            w.pair(c.NV_TYPE_UINT64, "value", &eight);
            w.up();
        },
        .nested_cut => {
            w.header(DICTIONARY, "nested", 5);
            w.put(&.{ 0x6c, 0, 0, DICTIONARY, 0 });
        },
        .nested_empty => w.header(DICTIONARY, "nested", 0),
        .key_twice => for (0..2) |_| w.pair(c.NV_TYPE_STRING, "twice", "value\x00"),
        .key_twice_nested => {
            w.nest(ARRAY, "nested", ARRAY);
            for (0..2) |_| w.pair(c.NV_TYPE_BINARY, "0", "value");
            w.up();
        },
        .list_twice => for (0..2) |_| {
            w.nest(DICTIONARY, "twice", DICTIONARY);
            w.pair(c.NV_TYPE_STRING, "text", "inside\x00");
            w.up();
        },
        .array_as_dictionary, .dictionary_as_array, .plain_as_dictionary => {
            w.nest(if (bad == .dictionary_as_array) ARRAY else DICTIONARY, "nested", switch (bad) {
                .array_as_dictionary => ARRAY,
                .dictionary_as_array => DICTIONARY,
                else => c.NV_TYPE_NVLIST,
            });
            w.pair(c.NV_TYPE_UINT64, "0", &eight);
            w.up();
        },
        .number => w.pair(c.NV_TYPE_NUMBER, "value", &eight),
        .pointer => w.pair(c.NV_TYPE_PTR, "value", &eight),
        .plain_list => {
            w.nest(c.NV_TYPE_NVLIST, "nested", c.NV_TYPE_NVLIST);
            w.up();
        },
        .null_with_bytes => w.pair(c.NV_TYPE_NULL, "null", "x"),
        .descriptor => w.pair(c.NV_TYPE_DESCRIPTOR, "fd", &eight),
        .up_at_top => w.up(),
        .lists_129 => unreachable,
    }
    w.close();
    if (bad == .nested_magic) w.bytes[w.lists[1]] = 0;
    if (bad == .nested_size) w.bytes[w.lists[1] + 12] +%= 1;
}
fn offer(w: *Wire) struct { rc: c_int, root: c.xpc_object_t } {
    wire_buffer = &w.bytes;
    packed_size = w.n;
    hooks = std.mem.zeroes(c.struct_op500_hooks);
    hooks.receive = &receive;
    c.op500_install(&hooks);
    var root: c.xpc_object_t = null;
    var remote: u32 = 0;
    var id: u64 = 0;
    const rc = op736_pipe_receive(0, &remote, &root, &id);
    hooks.receive = null;
    c.op500_install(&hooks);
    wire_buffer = null;
    return .{ .rc = rc, .root = root };
}
fn refuseAll(print: bool) !void {
    var w: Wire = undefined;
    for (std.enums.values(Bad)) |bad| {
        write(&w, bad);
        const got = offer(&w);
        if (print) std.debug.print("decode_lifetime list={s} rc={d} object={}\n", .{ @tagName(bad), got.rc, got.root != null });
        try check("a list that libxpc cannot use is refused", got.rc == c.EINVAL and got.root == null);
        // The same process reads the next one: 128 lists, the most there are.
        w = .{};
        deep(&w, 128);
        const good = offer(&w);
        if (good.rc != 0) std.debug.print("decode_lifetime good list rc={d} bytes={d}\n", .{ good.rc, w.n });
        try check("the list after it is read", good.rc == 0 and good.root != null);
        var o = good.root;
        for (1..128) |_| o = c.xpc_dictionary_get_value(o, "d");
        try check("down to its last level", c.xpc_dictionary_get_uint64(o, "bottom") == 0x0101010101010101);
        c.xpc_release(good.root);
    }
}
pub fn malformedListRefused() !void {
    // A refused descriptor's pair says 0: it must not close descriptor 0.
    const null_device = c.open("/dev/null", c.O_RDONLY);
    try check("descriptor 0 is open", null_device >= 0 and c.dup2(null_device, 0) == 0);
    try refuseAll(true);
    try check("descriptor 0 is still open", c.fcntl(0, c.F_GETFD) != -1);
    // Nothing of a refused list stays.
    for (0..32) |_| try refuseAll(false);
    _ = try allocated();
    const before = try allocated();
    for (0..256) |_| try refuseAll(false);
    const after = try allocated();
    std.debug.print("decode_lifetime refused before={d} after={d}\n", .{ before, after });
    try check("refusing leaves the live heap flat", after <= before);
    if (!builtin.is_test) try refusedElsewhere();
}

// ---- the same, asked for by a client in another process -----------------------
//
// The service is a job. This program's own mach_msg_send, which libxpc calls for
// each message, spoils one request of the real client's: a key comes twice in it.
const O = c.xpc_object_t;
const Block = extern struct {
    isa: ?*anyopaque,
    flags: c_int = 1 << 28, // a global block: never copied
    reserved: c_int = 0,
    invoke: *const fn (*Block, O) callconv(.c) void,
    descriptor: *const extern struct { reserved: c_ulong, size: c_ulong } = &.{ .reserved = 0, .size = @sizeOf(Block) },
};
extern var _NSConcreteGlobalBlock: [32]?*anyopaque;
extern const _xpc_error_connection_interrupted: u8;
extern const _xpc_type_connection: u8;
extern const _xpc_type_dictionary: u8;
extern fn xpc_connection_create_mach_service([*:0]const u8, ?*anyopaque, u64) O;
extern fn xpc_connection_set_event_handler(O, *Block) void;
extern fn xpc_connection_resume(O) void;
extern fn xpc_connection_cancel(O) void;
extern fn xpc_connection_send_message(O, O) void;
extern fn xpc_connection_send_message_with_reply_sync(O, O) O;
extern fn xpc_get_type(O) ?*const anyopaque;
var on_listener: Block = undefined;
var on_peer: Block = undefined;
var on_client: Block = undefined;
var peers: u64 = 0;
var the_peer: O = null; // the last one
var client_events: u64 = 0;
var spoil: bool = false;
var spoiled: u64 = 0;
fn spoilingSend(h: *c.mach_msg_header_t) callconv(.c) c_int {
    const bytes = @as([*]u8, @ptrCast(h))[0..h.msgh_size];
    if (@atomicLoad(bool, &spoil, .seq_cst)) if (std.mem.indexOf(u8, bytes, "twicf\x00")) |at| {
        bytes[at + 4] = 'e';
        spoiled += 1;
    };
    return c.mach_msg(h, c.MACH_SEND_MSG, h.msgh_size, 0, 0, c.MACH_MSG_TIMEOUT_NONE, 0);
}
fn isA(o: O, kind: *const u8) bool {
    return xpc_get_type(o) == @as(?*const anyopaque, @ptrCast(kind));
}
fn listenerEvent(_: *Block, o: O) callconv(.c) void {
    if (!isA(o, &_xpc_type_connection)) return;
    peers += 1;
    the_peer = c.xpc_retain(o);
    xpc_connection_set_event_handler(o, &on_peer);
    xpc_connection_resume(o);
}
fn peerEvent(_: *Block, o: O) callconv(.c) void {
    if (!isA(o, &_xpc_type_dictionary)) return;
    const r = c.xpc_dictionary_create_reply(o) orelse return;
    c.xpc_dictionary_set_uint64(r, "peers", peers);
    c.xpc_dictionary_set_uint64(r, "pid", @intCast(c.getpid()));
    xpc_connection_send_message(the_peer, r);
    c.xpc_release(r);
}
fn clientEvent(_: *Block, _: O) callconv(.c) void {
    _ = @atomicRmw(u64, &client_events, .Add, 1, .seq_cst);
}
fn badListServer(name: [*:0]const u8) noreturn {
    _ = c.alarm(60);
    on_listener = .{ .isa = @ptrCast(&_NSConcreteGlobalBlock), .invoke = &listenerEvent };
    on_peer = .{ .isa = @ptrCast(&_NSConcreteGlobalBlock), .invoke = &peerEvent };
    const l = xpc_connection_create_mach_service(name, null, 1) orelse c._exit(80);
    xpc_connection_set_event_handler(l, &on_listener);
    xpc_connection_resume(l);
    while (true) _ = c.pause();
}
fn request(conn: O) O {
    const m = c.xpc_dictionary_create(null, null, 0);
    c.xpc_dictionary_set_uint64(m, "twice", 1);
    c.xpc_dictionary_set_uint64(m, "twicf", 2);
    defer c.xpc_release(m);
    return xpc_connection_send_message_with_reply_sync(conn, m);
}
fn refusedElsewhere() !void {
    var buffer: [96:0]u8 = undefined;
    const name = try std.fmt.bufPrintZ(&buffer, "org.rmxos.op182.badlist.{d}", .{c.getpid()});
    job.start(.{ .label = name, .services = &.{name}, .args = &.{ "--bad-list-server", name } });
    on_client = .{ .isa = @ptrCast(&_NSConcreteGlobalBlock), .invoke = &clientEvent };
    const conn = xpc_connection_create_mach_service(name, null, 0);
    try check("a client of the service", conn != null);
    xpc_connection_set_event_handler(conn, &on_client);
    xpc_connection_resume(conn);
    const before = request(conn);
    try check("the request before it is answered", isA(before, &_xpc_type_dictionary));
    @atomicStore(bool, &spoil, true, .seq_cst);
    const refused = request(conn);
    @atomicStore(bool, &spoil, false, .seq_cst);
    try check("one request was spoiled", spoiled == 1);
    try check("it is interrupted", @intFromPtr(refused) == @intFromPtr(&_xpc_error_connection_interrupted));
    const after = request(conn);
    try check("the request after it is answered", isA(after, &_xpc_type_dictionary));
    _ = c.usleep(300_000);
    std.debug.print("decode_lifetime elsewhere pid={d},{d} peers={d} events={d}\n", .{ c.xpc_dictionary_get_uint64(before, "pid"), c.xpc_dictionary_get_uint64(after, "pid"), c.xpc_dictionary_get_uint64(after, "peers"), @atomicLoad(u64, &client_events, .seq_cst) });
    try check("by the same process", c.xpc_dictionary_get_uint64(before, "pid") == c.xpc_dictionary_get_uint64(after, "pid"));
    try check("at the same peer", c.xpc_dictionary_get_uint64(after, "peers") == 1);
    try check("the client gets no event", @atomicLoad(u64, &client_events, .seq_cst) == 0);
    c.xpc_release(before);
    c.xpc_release(after);
    xpc_connection_cancel(conn);
    c.xpc_release(conn);
}
test "malformedListRefused" {
    try malformedListRefused();
}
test "uuidLengthRefused" {
    try uuidLengthRefused();
}
test "retainedDecodedChild" {
    try retainedDecodedChild();
}
test "repeatedDecodeHeap" {
    try repeatedDecodeHeap();
}
const job = if (builtin.is_test) struct {} else @import("job.zig");
const atf = if (builtin.is_test) struct {} else @cImport({
    @cInclude("atf-c.h");
});
extern fn atf_tp_main(c_int, [*c][*c]u8, *const fn ([*c]atf.atf_tp_t) callconv(.c) atf.atf_error_t) c_int;
const names = [_][*:0]const u8{ "retainedDecodedChild", "repeatedDecodeHeap", "uuidLengthRefused", "malformedListRefused" };
const functions = [_]*const fn () anyerror!void{ &retainedDecodedChild, &repeatedDecodeHeap, &uuidLengthRefused, &malformedListRefused };
var cases: if (builtin.is_test) void else [names.len]atf.atf_tc_t = undefined;
fn body(t: [*c]const atf.atf_tc_t) callconv(.c) void {
    _ = c.alarm(40);
    for (names, functions) |name, f| if (std.mem.eql(u8, std.mem.span(atf.atf_tc_get_ident(t)), std.mem.span(name))) {
        f() catch atf.atf_tc_fail("decoder contract failed; see named check");
        return;
    };
    atf.atf_tc_fail("unknown case");
}
fn head(t: [*c]atf.atf_tc_t) callconv(.c) void {
    // It loads a job.
    if (std.mem.eql(u8, std.mem.span(atf.atf_tc_get_ident(t)), "malformedListRefused"))
        _ = atf.atf_tc_set_md_var(t, "require.user", "%s", "root");
}
fn add(tp: [*c]atf.atf_tp_t) callconv(.c) atf.atf_error_t {
    for (names, 0..) |name, i| {
        const err = atf.atf_tc_init(&cases[i], name, &head, &body, null, atf.atf_tp_get_config(tp));
        if (atf.atf_is_error(err)) return err;
        _ = atf.atf_tp_add_tc(tp, &cases[i]);
    }
    return atf.atf_no_error();
}
pub fn main(argc: c_int, argv: [*c][*c]u8) callconv(.c) c_int {
    if (argc == 3 and std.mem.eql(u8, std.mem.span(argv[1]), "--bad-list-server")) badListServer(argv[2]);
    return atf_tp_main(argc, argv, &add);
}
comptime {
    if (!builtin.is_test) {
        @export(&main, .{ .name = "main" });
        @export(&spoilingSend, .{ .name = "mach_msg_send" });
    }
}
