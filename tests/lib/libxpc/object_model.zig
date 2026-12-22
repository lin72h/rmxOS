// SPDX-License-Identifier: BSD-2-Clause
// Public API contracts. SDK citations refer to staged macOS 27 xpc/xpc.h.
// Portable run: zig test object_model.zig -lc --sysroot "$SDK" -I"$SDK/usr/include" -L"$SDK/usr/lib" -lSystem
const std = @import("std");
const builtin = @import("builtin");
const c = @cImport({
    @cDefine("OS_OBJECT_USE_OBJC", "0");
    @cInclude("Availability.h");
    @cInclude("xpc/xpc.h");
    @cInclude("stdlib.h");
    @cInclude("string.h");
    @cInclude("unistd.h");
    @cInclude("dlfcn.h");
    @cInclude("stdio.h");
    @cInclude("time.h");
});
const th = @cImport({
    @cInclude("pthread.h");
});
const O = c.xpc_object_t;
// Zig cannot import extern objects with incomplete C struct types. These are
// the public header's backing symbols; only their addresses are used.
extern const _xpc_bool_true: u8;
extern const _xpc_bool_false: u8;
extern const _xpc_type_bool: u8;
extern fn xpc_copy_entitlement_for_token([*:0]const u8, *[8]u32) O; // xpc/launchd.h
const Failure = error{ContractViolation};
fn check(label: []const u8, ok: bool) Failure!void {
    if (!ok) {
        std.debug.print("object_model FAIL {s}\n", .{label});
        return error.ContractViolation;
    }
}
fn string(o: O, expected: [:0]const u8) Failure!void {
    const p = c.xpc_string_get_string_ptr(o);
    try check("retained/copied string contents", p != null and c.strcmp(p, expected.ptr) == 0);
}
fn refs(o: O, expected: u32) Failure!void {
    if (builtin.os.tag == .freebsd) {
        const raw = c.dlsym(c.RTLD_DEFAULT, "op211_reference_count");
        try check("consumer fixture reference-count projection available", raw != null);
        const f: *const fn (O) callconv(.c) u32 = @ptrCast(raw);
        const observed = f(o);
        std.debug.print("object_model refs expected={d} observed={d}\n", .{ expected, observed });
        try check("collection owns exactly its reference(s)", observed == expected);
    }
}

// ---- One message through a connection -----------------------------------
//
// An anonymous listener in this process and a client made from its endpoint;
// what the listener's peer receives is the message the wire carried. The
// handlers' blocks capture nothing: what they reach is static, so a final
// event after the case has returned finds it.
extern fn xpc_connection_create(?[*:0]const u8, O) O;
extern fn xpc_connection_create_from_endpoint(O) O;
extern fn xpc_endpoint_create(O) O;
extern fn xpc_connection_set_event_handler(O, *const Block) void;
extern fn xpc_connection_resume(O) void;
extern fn xpc_connection_cancel(O) void;
extern fn xpc_connection_send_message(O, O) void;
extern fn dispatch_semaphore_create(c_long) O;
extern fn dispatch_semaphore_signal(O) c_long;
extern fn dispatch_semaphore_wait(O, u64) c_long;
extern fn dispatch_time(u64, i64) u64;
extern fn dispatch_data_create(?*const anyopaque, usize, O, O) O;
extern fn dispatch_data_create_concat(O, O) O;
extern fn dispatch_release(O) void;
extern fn xpc_data_create_with_dispatch_data(O) O;
extern const _dispatch_data_empty: u8;
extern const _xpc_type_connection: u8;
extern const _xpc_type_dictionary: u8;
extern const _xpc_type_data: u8;
extern const _xpc_type_array: u8;
extern const _xpc_type_uuid: u8;
extern const _xpc_type_null: u8;
extern const _xpc_type_date: u8;
extern var _NSConcreteGlobalBlock: [32]?*anyopaque;
const Descriptor = extern struct { reserved: c_ulong, size: c_ulong };
const Block = extern struct {
    isa: *anyopaque,
    flags: c_int = 1 << 28, // BLOCK_IS_GLOBAL: never copied
    reserved: c_int = 0,
    invoke: *const fn (*const Block, O) callconv(.c) void,
    descriptor: *const Descriptor = &.{ .reserved = 0, .size = @sizeOf(Block) },
};
var on_listener: Block = undefined;
var on_peer: Block = undefined;
var on_client: Block = undefined;
var arrived: O = null;
var received: O = null;
fn isType(o: O, t: *const u8) bool {
    return c.xpc_get_type(o) == @as(c.xpc_type_t, @ptrCast(t));
}
fn listenerEvent(_: *const Block, o: O) callconv(.c) void {
    if (!isType(o, &_xpc_type_connection)) return;
    xpc_connection_set_event_handler(o, &on_peer);
    xpc_connection_resume(o);
}
fn peerEvent(_: *const Block, o: O) callconv(.c) void {
    if (!isType(o, &_xpc_type_dictionary)) return;
    received = c.xpc_retain(o);
    _ = dispatch_semaphore_signal(arrived);
}
fn clientEvent(_: *const Block, _: O) callconv(.c) void {}
// message as its receiver has it, +1; an error when nothing came in 5 s.
fn transported(message: O) Failure!O {
    on_listener = .{ .isa = @ptrCast(&_NSConcreteGlobalBlock), .invoke = &listenerEvent };
    on_peer = .{ .isa = @ptrCast(&_NSConcreteGlobalBlock), .invoke = &peerEvent };
    on_client = .{ .isa = @ptrCast(&_NSConcreteGlobalBlock), .invoke = &clientEvent };
    arrived = dispatch_semaphore_create(0);
    const listener = xpc_connection_create(null, null);
    try check("anonymous listener", listener != null);
    xpc_connection_set_event_handler(listener, &on_listener);
    xpc_connection_resume(listener);
    const endpoint = xpc_endpoint_create(listener);
    const client = xpc_connection_create_from_endpoint(endpoint);
    try check("client of the listener's endpoint", client != null);
    xpc_connection_set_event_handler(client, &on_client);
    xpc_connection_resume(client);
    xpc_connection_send_message(client, message);
    const came = dispatch_semaphore_wait(arrived, dispatch_time(0, 5_000_000_000)) == 0;
    xpc_connection_cancel(client);
    xpc_connection_cancel(listener);
    c.xpc_release(endpoint);
    c.xpc_release(client);
    c.xpc_release(listener);
    try check("message received", came);
    return received;
}

// xpc.h:363-410, 2026-2032, 1246: borrowed get may be retained independently.
pub fn retainedChild() !void {
    for ([_]bool{ false, true }) |array| {
        const parent = if (array) c.xpc_array_create(null, 0) else c.xpc_dictionary_create(null, null, 0);
        const created = c.xpc_string_create("retained-child");
        if (array) c.xpc_array_append_value(parent, created) else c.xpc_dictionary_set_value(parent, "child", created);
        c.xpc_release(created);
        const child = c.xpc_retain(if (array) c.xpc_array_get_value(parent, 0) else c.xpc_dictionary_get_value(parent, "child"));
        c.xpc_release(parent);
        try string(child, "retained-child");
        try refs(child, 1);
        c.xpc_release(child);
    }
}
// xpc.h:1170-1177, 1221-1229, 2002: every occupied slot retains its value.
pub fn sharedSlots() !void {
    for (0..2) |order| {
        const child = c.xpc_string_create("shared");
        const a = c.xpc_array_create(null, 0);
        const b = c.xpc_array_create(null, 0);
        const d = c.xpc_dictionary_create(null, null, 0);
        c.xpc_array_append_value(a, child);
        c.xpc_array_append_value(a, child);
        c.xpc_array_append_value(b, child);
        c.xpc_dictionary_set_value(d, "child", child);
        try check("duplicate slots count", c.xpc_array_get_count(a) == 2 and c.xpc_array_get_count(b) == 1);
        try check("same object in all slots", c.xpc_array_get_value(a, 0) == child and c.xpc_array_get_value(a, 1) == child and c.xpc_array_get_value(b, 0) == child);
        try refs(child, 5);
        if (order == 0) {
            c.xpc_release(a);
            try string(c.xpc_array_get_value(b, 0), "shared");
            c.xpc_release(d);
            c.xpc_release(b);
        } else {
            c.xpc_release(b);
            try string(c.xpc_array_get_value(a, 1), "shared");
            c.xpc_release(d);
            c.xpc_release(a);
        }
        try string(child, "shared");
        try refs(child, 1);
        c.xpc_release(child);
    }
}
// xpc.h:1918-1934 permits NULL values; 2002-2005 requires replace/delete.
pub fn replaceRemove() !void {
    const a = c.xpc_int64_create(11);
    const b = c.xpc_int64_create(22);
    const keys = [_][*c]const u8{ "a", "b", "c" };
    const values = [_]O{ a, b, a };
    const three = c.xpc_dictionary_create(&keys, &values, 3);
    try check("three input keys count=3", c.xpc_dictionary_get_count(three) == 3);
    const sparse_values = [_]O{ a, null, b };
    const sparse = c.xpc_dictionary_create(&keys, &sparse_values, 3);
    try check("NULL creation value skipped", c.xpc_dictionary_get_count(sparse) == 2 and c.xpc_dictionary_get_value(sparse, "b") == null);
    const d = c.xpc_dictionary_create(null, null, 0);
    c.xpc_dictionary_set_value(d, "k", a);
    c.xpc_dictionary_set_value(d, "k", a);
    try refs(a, 5); // caller, three's two slots, sparse, d.
    c.xpc_dictionary_set_value(d, "k", b);
    try check("replacement value", c.xpc_dictionary_get_int64(d, "k") == 22);
    c.xpc_dictionary_set_value(d, "k", null);
    c.xpc_dictionary_set_value(d, "absent", null);
    try check("NULL removes, absent removal no-op", c.xpc_dictionary_get_value(d, "k") == null and c.xpc_dictionary_get_count(d) == 0);
    const arr = c.xpc_array_create(null, 0);
    c.xpc_array_append_value(arr, a);
    c.xpc_array_set_value(arr, 0, a);
    c.xpc_array_set_value(arr, 0, b);
    try check("array replacement", c.xpc_array_get_int64(arr, 0) == 22);
    c.xpc_release(arr);
    c.xpc_release(d);
    c.xpc_release(sparse);
    c.xpc_release(three);
    try refs(a, 1);
    try refs(b, 1);
    c.xpc_release(a);
    c.xpc_release(b);
}
// xpc.h:1918-1924 key copies, 773-776 data copies; string oracle below.
pub fn inputCopies() !void {
    const key = c.strdup("original-key");
    const bytes: [*]u8 = @ptrCast(c.malloc(4));
    @memcpy(bytes[0..4], "DATA");
    const d = c.xpc_dictionary_create(null, null, 0);
    const n = c.xpc_int64_create(7);
    c.xpc_dictionary_set_value(d, key, n);
    c.xpc_release(n);
    const data = c.xpc_data_create(bytes, 4);
    key[0] = 'X';
    bytes[0] = 'X';
    // Check while the mutated buffers are still allocated for a precise red.
    var bad = false;
    check("dictionary copied key bytes", c.xpc_dictionary_get_int64(d, "original-key") == 7) catch {
        bad = true;
    };
    check("data copied bytes", std.mem.eql(u8, @as([*]const u8, @ptrCast(c.xpc_data_get_bytes_ptr(data)))[0..4], "DATA")) catch {
        bad = true;
    };
    c.free(key);
    c.free(bytes);
    if (bad) return error.ContractViolation;
    try check("key survives input free", c.xpc_dictionary_get_int64(d, "original-key") == 7);
    try check("data survives input free", std.mem.eql(u8, @as([*]const u8, @ptrCast(c.xpc_data_get_bytes_ptr(data)))[0..4], "DATA"));
    c.xpc_release(data);
    c.xpc_release(d);
}
// ORACLE_REQUIRED string-buffer independence: xpc.h:876-888 (not explicit copy wording).
pub fn stringBufferIndependence() !void {
    const text = c.strdup("original-string");
    const s = c.xpc_string_create(text);
    text[0] = 'X';
    try string(s, "original-string");
    c.free(text);
    try string(s, "original-string");
    c.xpc_release(s);
}
// xpc.h:164-179, 363-410; macOS 27.3.1 (op-128): a boolean is one of the two
// constants, made or received, retained or released.
pub fn booleanConstants() !void {
    for ([_]bool{ true, false }) |value| {
        const o = c.xpc_bool_create(value);
        const constant: O = @ptrCast(@constCast(if (value) &_xpc_bool_true else &_xpc_bool_false));
        try check("bool_create returns canonical constant", o == constant);
        try check("constant has Boolean type/value", c.xpc_get_type(constant) == @as(c.xpc_type_t, @ptrCast(&_xpc_type_bool)) and c.xpc_bool_get_value(constant) == value);
        try check("retain constant identity", c.xpc_retain(constant) == constant);
        c.xpc_release(constant);
        c.xpc_release(o);
        try check("constant survives balancing", c.xpc_bool_get_value(constant) == value);
    }
    const yes: O = @ptrCast(@constCast(&_xpc_bool_true));
    const no: O = @ptrCast(@constCast(&_xpc_bool_false));
    try check("the constants are two objects", yes != no);
    try check("xpc_equal tells them apart", !c.xpc_equal(yes, no) and !c.xpc_equal(no, yes));
    try check("each equals itself", c.xpc_equal(yes, c.xpc_bool_create(true)) and c.xpc_equal(no, c.xpc_bool_create(false)));

    // In a dictionary and, more than once, in an array; here and received.
    const d = c.xpc_dictionary_create(null, null, 0);
    c.xpc_dictionary_set_bool(d, "yes", true);
    c.xpc_dictionary_set_value(d, "no", no);
    const a = c.xpc_array_create(null, 0);
    c.xpc_array_append_value(a, yes);
    c.xpc_array_append_value(a, no);
    c.xpc_array_set_bool(a, c.XPC_ARRAY_APPEND, true);
    c.xpc_array_set_bool(a, 1, true);
    c.xpc_array_set_value(a, 0, no);
    c.xpc_dictionary_set_value(d, "array", a);
    c.xpc_release(a);
    const r = try transported(d);
    for ([_]O{ d, r }) |m| {
        try check("dictionary holds the constants", c.xpc_dictionary_get_value(m, "yes") == yes and c.xpc_dictionary_get_value(m, "no") == no);
        try check("dictionary getters", c.xpc_dictionary_get_bool(m, "yes") and !c.xpc_dictionary_get_bool(m, "no"));
        const v = c.xpc_dictionary_get_value(m, "array");
        try check("array count", v != null and c.xpc_array_get_count(v) == 3);
        try check("array holds the constants", c.xpc_array_get_value(v, 0) == no and c.xpc_array_get_value(v, 1) == yes and c.xpc_array_get_value(v, 2) == yes);
        try check("array getters", !c.xpc_array_get_bool(v, 0) and c.xpc_array_get_bool(v, 1) and c.xpc_array_get_bool(v, 2));
    }
    c.xpc_release(r);
    c.xpc_release(d);
    try check("constants survive their containers", c.xpc_bool_get_value(yes) and !c.xpc_bool_get_value(no));
}
fn holds(data: O, expected: []const u8) bool {
    if (data == null or !isType(data, &_xpc_type_data)) return false;
    if (c.xpc_data_get_length(data) != expected.len) return false;
    const p: [*]const u8 = @ptrCast(c.xpc_data_get_bytes_ptr(data) orelse return expected.len == 0);
    return std.mem.eql(u8, p[0..expected.len], expected);
}
// macOS 27.3.1 (op-128): an empty data value arrives as data of length 0. Its
// own bytes pointer is NULL, but xpc_dictionary_get_data is not, so a program
// can tell an empty value from a missing key.
pub fn emptyData() !void {
    const d = c.xpc_dictionary_create(null, null, 0);
    const from_null = c.xpc_data_create(null, 0);
    const from_pointer = c.xpc_data_create("x", 0);
    c.xpc_dictionary_set_value(d, "null", from_null);
    c.xpc_dictionary_set_value(d, "pointer", from_pointer);
    c.xpc_dictionary_set_data(d, "set", "x", 0);
    c.xpc_dictionary_set_data(d, "five", "bytes", 5);
    c.xpc_release(from_null);
    c.xpc_release(from_pointer);
    const r = try transported(d);
    c.xpc_release(d);
    for ([_][*:0]const u8{ "null", "pointer", "set" }) |key| {
        const v = c.xpc_dictionary_get_value(r, key);
        std.debug.print("object_model emptyData key={s} present={}\n", .{ key, v != null });
        try check("empty value arrives as data of length 0", holds(v, ""));
        try check("its bytes pointer is NULL", c.xpc_data_get_bytes_ptr(v) == null);
        var length: usize = 99;
        try check("xpc_dictionary_get_data is not NULL", c.xpc_dictionary_get_data(r, key, &length) != null);
        try check("and its length is 0", length == 0);
    }
    var length: usize = 99;
    try check("an absent key is NULL with length 0", c.xpc_dictionary_get_data(r, "absent", &length) == null and length == 0);
    try check("the five bytes beside them", holds(c.xpc_dictionary_get_value(r, "five"), "bytes"));
    c.xpc_release(r);
}
// macOS 27.3.1: a UUID arrives, in a dictionary and in an array.
fn holdsUuid(o: O, expected: *const [16]u8) bool {
    if (o == null or !isType(o, &_xpc_type_uuid)) return false;
    return std.mem.eql(u8, c.xpc_uuid_get_bytes(o)[0..16], expected);
}
pub fn uuidArrives() !void {
    const one: [16]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const two: [16]u8 = @splat(0xa5);
    const zero: [16]u8 = @splat(0);
    const d = c.xpc_dictionary_create(null, null, 0);
    c.xpc_dictionary_set_uuid(d, "one", &one);
    c.xpc_dictionary_set_uuid(d, "zero", &zero);
    const a = c.xpc_array_create(null, 0);
    c.xpc_array_set_uuid(a, c.XPC_ARRAY_APPEND, &two);
    c.xpc_array_set_uuid(a, c.XPC_ARRAY_APPEND, &one);
    c.xpc_dictionary_set_value(d, "array", a);
    c.xpc_release(a);
    c.xpc_dictionary_set_int64(d, "beside", 7);
    const r = try transported(d);
    c.xpc_release(d);
    try check("a UUID in a dictionary", holdsUuid(c.xpc_dictionary_get_value(r, "one"), &one));
    try check("one of all zero bytes", holdsUuid(c.xpc_dictionary_get_value(r, "zero"), &zero));
    const v = c.xpc_dictionary_get_value(r, "array");
    try check("two UUIDs in an array", v != null and c.xpc_array_get_count(v) == 2 and holdsUuid(c.xpc_array_get_value(v, 0), &two) and holdsUuid(c.xpc_array_get_value(v, 1), &one));
    try check("the value beside them", c.xpc_dictionary_get_int64(r, "beside") == 7);
    c.xpc_release(r);
}
// macOS 27.3.1: a null keeps its key in a dictionary and its place in an array.
pub fn nullArrives() !void {
    const none = c.xpc_null_create();
    const d = c.xpc_dictionary_create(null, null, 0);
    c.xpc_dictionary_set_value(d, "null", none);
    c.xpc_dictionary_set_int64(d, "beside", 7);
    const a = c.xpc_array_create(null, 0);
    c.xpc_array_set_int64(a, c.XPC_ARRAY_APPEND, 1);
    c.xpc_array_append_value(a, none);
    c.xpc_array_set_int64(a, c.XPC_ARRAY_APPEND, 3);
    c.xpc_dictionary_set_value(d, "array", a);
    c.xpc_release(a);
    c.xpc_release(none);
    const r = try transported(d);
    c.xpc_release(d);
    const n = c.xpc_dictionary_get_value(r, "null");
    const v = c.xpc_dictionary_get_value(r, "array");
    std.debug.print("object_model nullArrives key={} elements={d}\n", .{ n != null, if (v == null) 0 else c.xpc_array_get_count(v) });
    try check("a null under its key", n != null and isType(n, &_xpc_type_null));
    try check("the value beside it", c.xpc_dictionary_get_int64(r, "beside") == 7);
    try check("three elements", v != null and c.xpc_array_get_count(v) == 3);
    try check("each in its place", c.xpc_array_get_int64(v, 0) == 1 and isType(c.xpc_array_get_value(v, 1), &_xpc_type_null) and c.xpc_array_get_int64(v, 2) == 3);
    c.xpc_release(r);
}
// xpc.h:744-762; macOS 27.3.1 (op-128): the bytes of every region, in order.
pub fn dispatchData() !void {
    const none = xpc_data_create_with_dispatch_data(@ptrCast(@constCast(&_dispatch_data_empty)));
    try check("dispatch_data_empty gives data of length 0", holds(none, ""));
    c.xpc_release(none);
    const first = dispatch_data_create("first ", 6, null, null);
    const second = dispatch_data_create("second", 6, null, null);
    const joined = dispatch_data_create_concat(first, second);
    const data = xpc_data_create_with_dispatch_data(joined);
    dispatch_release(joined);
    dispatch_release(second);
    dispatch_release(first);
    try check("two joined regions in order", holds(data, "first second"));
    const d = c.xpc_dictionary_create(null, null, 0);
    c.xpc_dictionary_set_value(d, "joined", data);
    c.xpc_release(data);
    const r = try transported(d);
    c.xpc_release(d);
    try check("and at the receiver", holds(c.xpc_dictionary_get_value(r, "joined"), "first second"));
    c.xpc_release(r);
}
// xpc.h, xpc_date_create_from_current: nanoseconds since 1970.
fn realtime() i64 {
    var t: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_REALTIME, &t);
    return @as(i64, t.tv_sec) * 1_000_000_000 + t.tv_nsec;
}
pub fn dateFromCurrent() !void {
    const before = realtime();
    const date = c.xpc_date_create_from_current();
    const after = realtime();
    try check("a date", date != null and isType(date, &_xpc_type_date));
    const value = c.xpc_date_get_value(date);
    std.debug.print("object_model dateFromCurrent before={d} value={d} after={d}\n", .{ before, value, after });
    try check("between two readings of the clock", before <= value and value <= after);
    c.xpc_release(date);
}
// xpc.h, xpc_data_get_bytes: from the offset, the smaller of the two lengths.
pub fn dataGetBytes() !void {
    const data = c.xpc_data_create("0123456789", 10);
    const empty = c.xpc_data_create(null, 0);
    const text = c.xpc_string_create("0123456789");
    const Get = struct { o: O, off: usize, length: usize, want: []const u8 };
    const max = std.math.maxInt(usize);
    for ([_]Get{
        .{ .o = data, .off = 0, .length = 10, .want = "0123456789" },
        .{ .o = data, .off = 0, .length = 4, .want = "0123" },
        .{ .o = data, .off = 3, .length = 4, .want = "3456" },
        .{ .o = data, .off = 8, .length = 16, .want = "89" },
        .{ .o = data, .off = 9, .length = max, .want = "9" },
        .{ .o = data, .off = 2, .length = 0, .want = "" },
        .{ .o = data, .off = 10, .length = 16, .want = "" },
        .{ .o = data, .off = 11, .length = 16, .want = "" },
        .{ .o = data, .off = max, .length = 16, .want = "" },
        .{ .o = empty, .off = 0, .length = 16, .want = "" },
        .{ .o = text, .off = 0, .length = 16, .want = "" },
    }) |g| {
        var buffer: [16]u8 = @splat('#');
        const n = c.xpc_data_get_bytes(g.o, &buffer, g.off, g.length);
        std.debug.print("object_model dataGetBytes off={d} length={d} want={d} copied={d}\n", .{ g.off, g.length, g.want.len, n });
        try check("the count copied", n == g.want.len);
        try check("the bytes copied", std.mem.eql(u8, buffer[0..n], g.want));
        try check("nothing after them", std.mem.allEqual(u8, buffer[n..], '#'));
    }
    c.xpc_release(text);
    c.xpc_release(empty);
    c.xpc_release(data);
}
// xpc.h, xpc_array_get_data: the length is optional.
pub fn arrayGetData() !void {
    const a = c.xpc_array_create(null, 0);
    c.xpc_array_set_data(a, c.XPC_ARRAY_APPEND, "bytes", 5);
    c.xpc_array_set_int64(a, c.XPC_ARRAY_APPEND, 7);
    var length: usize = 99;
    const bytes = c.xpc_array_get_data(a, 0, &length);
    try check("bytes and length", bytes != null and length == 5 and std.mem.eql(u8, @as([*]const u8, @ptrCast(bytes))[0..5], "bytes"));
    length = 99;
    try check("an element that is not data: NULL and 0", c.xpc_array_get_data(a, 1, &length) == null and length == 0);
    try check("the same bytes without a length", c.xpc_array_get_data(a, 0, null) == bytes);
    try check("not data, without a length", c.xpc_array_get_data(a, 1, null) == null);
    c.xpc_release(a);
}
// Apple's names that rmxOS lacked (op-128), found by name, so a library
// without one fails here and not at the program's link.
extern const _xpc_type_error: u8;
pub fn laterNames() !void {
    const raw = c.dlsym(c.RTLD_DEFAULT, "xpc_array_create_empty");
    try check("xpc_array_create_empty exists", raw != null);
    const create: *const fn () callconv(.c) O = @ptrCast(@alignCast(raw.?));
    const a = create();
    try check("an array", a != null and isType(a, &_xpc_type_array));
    try check("with no values", c.xpc_array_get_count(a) == 0);
    c.xpc_array_set_uint64(a, c.XPC_ARRAY_APPEND, 7);
    try check("that takes one", c.xpc_array_get_count(a) == 1 and c.xpc_array_get_uint64(a, 0) == 7);
    c.xpc_release(a);
    var seen: [2]O = undefined;
    for ([_][*:0]const u8{ "_xpc_error_termination_imminent", "_xpc_error_peer_code_signing_requirement" }, &seen) |name, *slot| {
        const e: O = c.dlsym(c.RTLD_DEFAULT, name);
        std.debug.print("object_model laterNames symbol={s} present={}\n", .{ name, e != null });
        try check("the error object exists", e != null);
        try check("is an error", isType(e, &_xpc_type_error));
        _ = c.xpc_retain(e);
        c.xpc_release(e);
        c.xpc_release(e);
        const text = c.xpc_dictionary_get_string(e, "XPCErrorDescription");
        try check("has a description", text != null and text[0] != 0);
        slot.* = e;
    }
    try check("the two differ", seen[0] != seen[1] and !c.xpc_equal(seen[0], seen[1]));
}
// rmxOS has no entitlements: NULL for any key and token. launchd's
// xpc_process_attach refuses a caller whose attach entitlement is NULL
// (EPERM). Its caller, xpc_process_demux, is itself called by nothing: launchd
// receives with XPC_PIPE_RECEIVE_MIG_ONLY and drops every XPC request unread,
// so no client can see that EPERM.
pub fn noEntitlements() !void {
    if (builtin.os.tag != .freebsd) return;
    var token: [8]u32 = @splat(0);
    try check("no attach entitlement", xpc_copy_entitlement_for_token("XPC service entitlement attach", &token) == null);
    try check("no entitlement by any key", xpc_copy_entitlement_for_token("org.rmxos.absent", &token) == null);
}
// xpc.h:56-58, 398-410, 2002: scalar setters own only the collection ref.
pub fn temporaryBalance() !void {
    const d = c.xpc_dictionary_create(null, null, 0);
    const a = c.xpc_array_create(null, 0);
    c.xpc_dictionary_set_int64(d, "int", -7);
    c.xpc_dictionary_set_uint64(d, "uint", 8);
    c.xpc_dictionary_set_double(d, "double", 1.5);
    c.xpc_dictionary_set_date(d, "date", 1234);
    c.xpc_dictionary_set_string(d, "string", "scalar");
    c.xpc_dictionary_set_data(d, "data", "bytes", 5);
    c.xpc_dictionary_set_bool(d, "bool", true);
    const uuid: [16]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    c.xpc_dictionary_set_uuid(d, "uuid", &uuid);
    c.xpc_array_set_int64(a, c.XPC_ARRAY_APPEND, -7);
    c.xpc_array_set_uint64(a, c.XPC_ARRAY_APPEND, 8);
    c.xpc_array_set_double(a, c.XPC_ARRAY_APPEND, 1.5);
    c.xpc_array_set_date(a, c.XPC_ARRAY_APPEND, 1234);
    c.xpc_array_set_string(a, c.XPC_ARRAY_APPEND, "scalar");
    c.xpc_array_set_data(a, c.XPC_ARRAY_APPEND, "bytes", 5);
    c.xpc_array_set_bool(a, c.XPC_ARRAY_APPEND, true);
    c.xpc_array_set_uuid(a, c.XPC_ARRAY_APPEND, &uuid);
    try check("portable scalar setter values", c.xpc_dictionary_get_int64(d, "int") == -7 and c.xpc_array_get_uint64(a, 1) == 8 and c.xpc_array_get_count(a) == 8);
    try check("all scalar getters preserve inputs", c.xpc_dictionary_get_uint64(d, "uint") == 8 and c.xpc_array_get_int64(a, 0) == -7 and
        c.xpc_dictionary_get_double(d, "double") == 1.5 and c.xpc_array_get_double(a, 2) == 1.5 and
        c.xpc_dictionary_get_date(d, "date") == 1234 and c.xpc_array_get_date(a, 3) == 1234 and
        c.xpc_dictionary_get_bool(d, "bool") and c.xpc_array_get_bool(a, 6));
    try string(c.xpc_dictionary_get_value(d, "string"), "scalar");
    try string(c.xpc_array_get_value(a, 4), "scalar");
    var data_size: usize = 0;
    const dictionary_bytes = c.xpc_dictionary_get_data(d, "data", &data_size);
    try check("dictionary data setter", data_size == 5 and dictionary_bytes != null and std.mem.eql(u8, @as([*]const u8, @ptrCast(dictionary_bytes))[0..5], "bytes"));
    const array_bytes = c.xpc_array_get_data(a, 5, &data_size);
    try check("array data setter", data_size == 5 and array_bytes != null and std.mem.eql(u8, @as([*]const u8, @ptrCast(array_bytes))[0..5], "bytes"));
    try check("UUID setters", std.mem.eql(u8, c.xpc_dictionary_get_uuid(d, "uuid")[0..16], &uuid) and std.mem.eql(u8, c.xpc_array_get_uuid(a, 7)[0..16], &uuid));
    for ([_][*:0]const u8{ "int", "uint", "double", "date", "string", "data" }, 0..) |key, i| {
        try refs(c.xpc_dictionary_get_value(d, key), 1);
        try refs(c.xpc_array_get_value(a, i), 1);
    }
    try refs(c.xpc_dictionary_get_value(d, "uuid"), 1);
    try refs(c.xpc_array_get_value(a, 7), 1);
    // Booleans may be immortal; no numeric count asserted for them.
    c.xpc_release(d);
    c.xpc_release(a);
}
fn copy(o: O) !O {
    const raw = c.dlsym(c.RTLD_DEFAULT, "xpc_copy");
    try check("public xpc_copy entry available", raw != null);
    const f: *const fn (O) callconv(.c) O = @ptrCast(raw);
    const result = f(o);
    try check("supported object copy returned value", result != null);
    return result;
}
// xpc.h:459-467: deep collection copy; scalar identity reuse permitted.
pub fn deepCopy() !void {
    const child = c.xpc_dictionary_create(null, null, 0);
    c.xpc_dictionary_set_int64(child, "n", 1);
    const original = c.xpc_array_create(null, 0);
    c.xpc_array_append_value(original, child);
    c.xpc_release(child);
    const other = try copy(original);
    c.xpc_dictionary_set_int64(c.xpc_array_get_value(original, 0), "n", 2);
    try check("deep copy independent from original mutation", c.xpc_dictionary_get_int64(c.xpc_array_get_value(other, 0), "n") == 1);
    c.xpc_dictionary_set_int64(c.xpc_array_get_value(other, 0), "n", 3);
    try check("original independent from copy mutation", c.xpc_dictionary_get_int64(c.xpc_array_get_value(original, 0), "n") == 2);
    c.xpc_release(original);
    try check("copy survives original release", c.xpc_dictionary_get_int64(c.xpc_array_get_value(other, 0), "n") == 3);
    c.xpc_release(other);
}
// xpc.h:487-495: type-sensitive equality and equal-hash implication.
pub fn valueEquality() !void {
    const a = c.xpc_int64_create(17);
    const b = c.xpc_int64_create(17);
    const u = c.xpc_uint64_create(17);
    try check("distinct scalar objects compare by value", c.xpc_equal(a, b));
    try check("equality implies same hash", c.xpc_hash(a) == c.xpc_hash(b));
    try check("numeric types distinct", !c.xpc_equal(a, u));
    const d1 = c.xpc_dictionary_create(null, null, 0);
    const d2 = c.xpc_dictionary_create(null, null, 0);
    c.xpc_dictionary_set_value(d1, "a", a);
    c.xpc_dictionary_set_value(d1, "b", u);
    c.xpc_dictionary_set_value(d2, "b", u);
    c.xpc_dictionary_set_value(d2, "a", b);
    try check("dictionary insertion order irrelevant", c.xpc_equal(d1, d2) and c.xpc_hash(d1) == c.xpc_hash(d2));
    const aa = [_]O{ a, u };
    const bb = [_]O{ u, b };
    const ar1 = c.xpc_array_create(&aa, 2);
    const ar2 = c.xpc_array_create(&bb, 2);
    try check("array order significant", !c.xpc_equal(ar1, ar2));
    c.xpc_release(ar1);
    c.xpc_release(ar2);
    c.xpc_release(d1);
    c.xpc_release(d2);
    c.xpc_release(a);
    c.xpc_release(b);
    c.xpc_release(u);
}
// macOS 27.3.1: the same type and the same value, all the way down. Items of
// one group are equal, all others are not; a group of 0 is equal to nothing,
// itself included.
const Item = struct { name: [*:0]const u8, o: O, group: u32 };
var items: [96]Item = undefined;
var item_count: usize = 0;
var group: u32 = 0;
fn item(name: [*:0]const u8, o: O) void {
    items[item_count] = .{ .name = name, .o = o, .group = group };
    item_count += 1;
}
fn next(name: [*:0]const u8, o: O) void {
    group = items[item_count - 1].group + 1;
    item(name, o);
}
fn arrayOf(values: []const O) O {
    return c.xpc_array_create(values.ptr, values.len);
}
fn dictionaryOf(keys: []const [*c]const u8, values: []const O) O {
    return c.xpc_dictionary_create(keys.ptr, values.ptr, keys.len);
}
fn checkItems() !void {
    var bad: usize = 0;
    for (items[0..item_count]) |x| for (items[0..item_count]) |y| {
        const want = x.group == y.group and x.group != 0;
        const equal = c.xpc_equal(x.o, y.o);
        const same_hash = c.xpc_hash(x.o) == c.xpc_hash(y.o);
        // Values that are not equal to themselves may have one hash.
        const ok = equal == want and (same_hash == want or x.group + y.group == 0);
        // The first ten: a thousand lines are too many for a serial console.
        if (!ok and bad < 10) std.debug.print("object_model equalAndHash {s} / {s}: want={} equal={} same_hash={}\n", .{ x.name, y.name, want, equal, same_hash });
        bad += @intFromBool(!ok);
    };
    std.debug.print("object_model equalAndHash items={d} pairs={d} wrong={d}\n", .{ item_count, item_count * item_count, bad });
    try check("each pair's answer and hashes", bad == 0);
}
pub fn equalAndHash() !void {
    const n = c.xpc_int64_create;
    const s = c.xpc_string_create;
    const nan = std.math.nan(f64);
    const uuid: [16]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const other_uuid: [16]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 16 };
    group = 0;
    item("NaN", c.xpc_double_create(nan));
    item("NaN again", c.xpc_double_create(nan));
    item("[NaN]", arrayOf(&.{c.xpc_double_create(nan)}));
    item("{a: NaN}", dictionaryOf(&.{"a"}, &.{c.xpc_double_create(nan)}));
    next("null", c.xpc_null_create());
    item("null again", c.xpc_null_create());
    next("true", c.xpc_bool_create(true));
    next("false", c.xpc_bool_create(false));
    next("int64 3", n(3));
    item("int64 3 again", n(3));
    next("int64 4", n(4));
    // The last byte of either end, and one character at the end.
    next("int64 low byte 7", n(0x0102030405060707));
    next("int64 low byte 8", n(0x0102030405060708));
    next("int64 high byte 2", n(0x0202030405060708));
    next("uint64 low byte 7", c.xpc_uint64_create(0x0102030405060707));
    next("uint64 low byte 8", c.xpc_uint64_create(0x0102030405060708));
    next("uint64 high byte 2", c.xpc_uint64_create(0x0202030405060708));
    next("string ending in a", s("a string of more than sixteen characters a"));
    next("string ending in b", s("a string of more than sixteen characters b"));
    next("uint64 3", c.xpc_uint64_create(3));
    item("uint64 3 again", c.xpc_uint64_create(3));
    next("date 3", c.xpc_date_create(3));
    item("date 3 again", c.xpc_date_create(3));
    next("double 3", c.xpc_double_create(3));
    item("double 3 again", c.xpc_double_create(3));
    next("0.0", c.xpc_double_create(0.0));
    item("-0.0", c.xpc_double_create(-0.0));
    next("string 3", s("3"));
    item("string 3 again", s("3"));
    next("string 34", s("34"));
    next("empty string", s(""));
    next("data 3", c.xpc_data_create("3", 1));
    item("data 3 again", c.xpc_data_create("3", 1));
    next("empty data", c.xpc_data_create(null, 0));
    item("empty data again", c.xpc_data_create("x", 0));
    next("uuid", c.xpc_uuid_create(&uuid));
    item("uuid again", c.xpc_uuid_create(&uuid));
    next("other uuid", c.xpc_uuid_create(&other_uuid));
    next("[]", arrayOf(&.{}));
    item("[] again", arrayOf(&.{}));
    next("[1, 2]", arrayOf(&.{ n(1), n(2) }));
    item("[1, 2] again", arrayOf(&.{ n(1), n(2) }));
    next("[2, 1]", arrayOf(&.{ n(2), n(1) }));
    next("[1]", arrayOf(&.{n(1)}));
    next("[true, null]", arrayOf(&.{ c.xpc_bool_create(true), c.xpc_null_create() }));
    item("[true, null] again", arrayOf(&.{ c.xpc_bool_create(true), c.xpc_null_create() }));
    next("{}", dictionaryOf(&.{}, &.{}));
    item("{} again", dictionaryOf(&.{}, &.{}));
    next("{a: 1, b: x}", dictionaryOf(&.{ "a", "b" }, &.{ n(1), s("x") }));
    item("{b: x, a: 1}", dictionaryOf(&.{ "b", "a" }, &.{ s("x"), n(1) }));
    next("{a: 1, c: x}", dictionaryOf(&.{ "a", "c" }, &.{ n(1), s("x") }));
    next("{a: x, b: 1}", dictionaryOf(&.{ "a", "b" }, &.{ s("x"), n(1) }));
    next("{a: 1}", dictionaryOf(&.{"a"}, &.{n(1)}));
    next("[{a: 1, b: [x]}]", arrayOf(&.{dictionaryOf(&.{ "a", "b" }, &.{ n(1), arrayOf(&.{s("x")}) })}));
    item("[{b: [x], a: 1}]", arrayOf(&.{dictionaryOf(&.{ "b", "a" }, &.{ arrayOf(&.{s("x")}), n(1) })}));
    next("[{a: 1, b: [y]}]", arrayOf(&.{dictionaryOf(&.{ "a", "b" }, &.{ n(1), arrayOf(&.{s("y")}) })}));
    const raw = c.dlsym(c.RTLD_DEFAULT, "xpc_fd_create");
    try check("public fd constructor available", raw != null);
    const fdCreate: *const fn (c_int) callconv(.c) O = @ptrCast(raw);
    const fd = fdCreate(2);
    next("fd object", fd);
    next("another of the same descriptor", fdCreate(2));
    next("{a: fd object}", dictionaryOf(&.{"a"}, &.{fd}));
    item("{a: the same fd object}", dictionaryOf(&.{"a"}, &.{fd}));
    next("{a: another}", dictionaryOf(&.{"a"}, &.{fdCreate(2)}));
    for ([_][*:0]const u8{ "_xpc_error_connection_invalid", "_xpc_error_connection_interrupted", "_xpc_error_termination_imminent", "_xpc_error_peer_code_signing_requirement" }) |name| {
        const e: O = c.dlsym(c.RTLD_DEFAULT, name);
        try check("the error object exists", e != null);
        next(name, e);
    }
    try checkItems();

    // With Mach: endpoints, connections, and a value beside its received copy.
    const one = xpc_connection_create(null, null);
    const two = xpc_connection_create(null, null);
    try check("two listeners", one != null and two != null);
    next("listener one", one);
    next("listener two", two);
    next("endpoint of one", xpc_endpoint_create(one));
    item("endpoint of one again", xpc_endpoint_create(one));
    next("endpoint of two", xpc_endpoint_create(two));
    const keys = [_][*c]const u8{ "null", "double", "uuid", "list" };
    const values = [_]O{ c.xpc_null_create(), c.xpc_double_create(-0.0), c.xpc_uuid_create(&uuid), arrayOf(&.{ n(1), c.xpc_null_create(), s("x") }) };
    const sent = dictionaryOf(&keys, &values);
    next("sent", sent);
    item("received", try transported(sent));
    try checkItems();
    for ([_]O{ one, two }) |l| {
        xpc_connection_set_event_handler(l, &on_client);
        xpc_connection_cancel(l);
    }
}
// ORACLE_REQUIRED floating equality: ordinary equal values are documented;
// signed-zero and NaN outcomes are observations, not guessed expectations.
pub fn floatingEquality() !void {
    const a = c.xpc_double_create(1.5);
    const b = c.xpc_double_create(1.5);
    const zero = c.xpc_double_create(0.0);
    const negative = c.xpc_double_create(-0.0);
    const nan1 = c.xpc_double_create(std.math.nan(f64));
    const nan2 = c.xpc_double_create(std.math.nan(f64));
    std.debug.print("ORACLE floating ordinary_equal={} signed_zero_equal={} nan_equal={} nan_self={}\n", .{ c.xpc_equal(a, b), c.xpc_equal(zero, negative), c.xpc_equal(nan1, nan2), c.xpc_equal(nan1, nan1) });
    try check("equal ordinary floating values", c.xpc_equal(a, b));
    try check("equal floating hashes", c.xpc_hash(a) == c.xpc_hash(b));
    for ([_]O{ a, b, zero, negative, nan1, nan2 }) |o| c.xpc_release(o);
}
// ORACLE_REQUIRED resource copies: xpc.h:1027-1040, descriptor dup and pointer equality.
pub fn resourceCopies() !void {
    const raw_create = c.dlsym(c.RTLD_DEFAULT, "xpc_fd_create");
    const raw_dup = c.dlsym(c.RTLD_DEFAULT, "xpc_fd_dup");
    try check("public fd constructor and dup available", raw_create != null and raw_dup != null);
    const create: *const fn (c_int) callconv(.c) O = @ptrCast(raw_create);
    const dup: *const fn (O) callconv(.c) c_int = @ptrCast(raw_dup);
    var pipe: [2]c_int = undefined;
    try check("pipe fixture", c.pipe(&pipe) == 0);
    const boxed = create(pipe[0]);
    try check("fd boxed", boxed != null);
    _ = c.close(pipe[0]);
    const other = try copy(boxed);
    std.debug.print("ORACLE resource copy_identity={} copy_equal={}\n", .{ other == boxed, c.xpc_equal(boxed, other) });
    try check("copied fd object has distinct identity/equality", other != boxed and !c.xpc_equal(boxed, other));
    c.xpc_release(boxed);
    const fd = dup(other);
    try check("copy owns descriptor independently", fd >= 0);
    var byte: u8 = 'Q';
    try check("resource write", c.write(pipe[1], &byte, 1) == 1);
    byte = 0;
    try check("resource copy readable after source closed/released", c.read(fd, &byte, 1) == 1 and byte == 'Q');
    _ = c.close(fd);
    _ = c.close(pipe[1]);
    c.xpc_release(other);
}

// ---- What a program can build, it can send, or it is told (op-171) ----------
extern const _xpc_error_connection_interrupted: u8;
extern fn dispatch_async_f(O, ?*anyopaque, *const fn (?*anyopaque) callconv(.c) void) void;
extern fn dispatch_get_global_queue(c_long, c_ulong) O;
// One client and one listener for a refused message and the good one after it.
// Each has a block of its own: the last one's INVALID can come after the next one
// began. A case has four at most.
var on_told: [4]Block = undefined;
var rounds_told: usize = 0;
var told: O = null;
var told_count: u32 = 0;
var told_other: u32 = 0;
fn toldEvent(_: *const Block, o: O) callconv(.c) void {
    if (o == @as(O, @ptrCast(@constCast(&_xpc_error_connection_interrupted)))) {
        _ = @atomicRmw(u32, &told_count, .Add, 1, .seq_cst);
        _ = dispatch_semaphore_signal(told);
    } else _ = @atomicRmw(u32, &told_other, .Add, 1, .seq_cst);
}
// message is not sent: its client is told once, as for one over a cap, and the
// next message, {after: 1}, is the first that arrives.
fn refused(what: []const u8, message: O) Failure!void {
    on_listener = .{ .isa = @ptrCast(&_NSConcreteGlobalBlock), .invoke = &listenerEvent };
    on_peer = .{ .isa = @ptrCast(&_NSConcreteGlobalBlock), .invoke = &peerEvent };
    const on_this = &on_told[rounds_told];
    rounds_told += 1;
    on_this.* = .{ .isa = @ptrCast(&_NSConcreteGlobalBlock), .invoke = &toldEvent };
    arrived = dispatch_semaphore_create(0);
    told = dispatch_semaphore_create(0);
    told_count = 0;
    told_other = 0;
    const listener = xpc_connection_create(null, null);
    xpc_connection_set_event_handler(listener, &on_listener);
    xpc_connection_resume(listener);
    const endpoint = xpc_endpoint_create(listener);
    const client = xpc_connection_create_from_endpoint(endpoint);
    xpc_connection_set_event_handler(client, on_this);
    xpc_connection_resume(client);
    xpc_connection_send_message(client, message);
    const heard = dispatch_semaphore_wait(told, dispatch_time(0, 5_000_000_000)) == 0;
    const good = c.xpc_dictionary_create(null, null, 0);
    c.xpc_dictionary_set_int64(good, "after", 1);
    xpc_connection_send_message(client, good);
    const came = dispatch_semaphore_wait(arrived, dispatch_time(0, 5_000_000_000)) == 0;
    const events = @atomicLoad(u32, &told_count, .seq_cst);
    const others = @atomicLoad(u32, &told_other, .seq_cst);
    // Its INVALID comes later, to a handler that counts nothing here.
    on_this.invoke = &clientEvent;
    xpc_connection_cancel(client);
    xpc_connection_cancel(listener);
    c.xpc_release(endpoint);
    c.xpc_release(client);
    c.xpc_release(listener);
    c.xpc_release(good);
    std.debug.print("object_model refused {s}: told={} events={d} others={d} next={}\n", .{ what, heard, events, others, came });
    try check("the sender is told once", heard and events == 1 and others == 0);
    try check("the next message arrives", came and c.xpc_dictionary_get_int64(received, "after") == 1);
    c.xpc_release(received);
}
// levels dictionaries inside one another, the message counted, with a UUID and
// a null in the innermost.
fn nested(levels: usize) O {
    const uuid: [16]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    var o = c.xpc_dictionary_create(null, null, 0);
    c.xpc_dictionary_set_uuid(o, "uuid", &uuid);
    const none = c.xpc_null_create();
    c.xpc_dictionary_set_value(o, "null", none);
    c.xpc_release(none);
    for (1..levels) |i| {
        // Every other level an array, so that both kinds are nested.
        const outer = if ((levels - i) % 2 == 0) c.xpc_dictionary_create(null, null, 0) else c.xpc_array_create(null, 0);
        if ((levels - i) % 2 == 0) c.xpc_dictionary_set_value(outer, "d", o) else c.xpc_array_append_value(outer, o);
        c.xpc_release(o);
        o = outer;
    }
    if (!isType(o, &_xpc_type_dictionary)) {
        const outer = c.xpc_dictionary_create(null, null, 0);
        c.xpc_dictionary_set_value(outer, "d", c.xpc_array_get_value(o, 0));
        c.xpc_release(o);
        o = outer;
    }
    return o;
}
// How much of a dispatch worker's stack a message takes. Workers fill the span
// below them with a pattern before it, and look how far it is gone after it.
const span = 512 * 1024;
const Worker = struct { id: usize = 0, used: usize = 0 };
const Look = struct { workers: [6]Worker = @splat(.{}), n: usize = 0, paint: bool, in: O = null, out: O = null, done: O = null };
noinline fn lookBelow(paint: bool) usize {
    const top = (@frameAddress() - 4096) & ~@as(usize, 15);
    const words: [*]volatile u64 = @ptrFromInt(top - span);
    if (paint) {
        for (0..span / 8) |i| words[i] = 0xa5a5a5a5a5a5a5a5;
        return 0;
    }
    if (words[0] != 0xa5a5a5a5a5a5a5a5) return 0; // not painted
    var i: usize = 0;
    while (i < span / 8 and words[i] == 0xa5a5a5a5a5a5a5a5) i += 1;
    return span - i * 8;
}
fn look(ctx: ?*anyopaque) callconv(.c) void {
    const l: *Look = @ptrCast(@alignCast(ctx.?));
    const i = @atomicRmw(usize, &l.n, .Add, 1, .seq_cst);
    l.workers[i] = .{ .id = @frameAddress(), .used = lookBelow(l.paint) };
    // Every worker at once, so that each is another thread.
    _ = dispatch_semaphore_signal(l.in);
    _ = dispatch_semaphore_wait(l.out, dispatch_time(0, 1_000_000_000));
    _ = dispatch_semaphore_signal(l.done);
}
fn allWorkers(l: *Look) void {
    l.in = dispatch_semaphore_create(0);
    l.out = dispatch_semaphore_create(0);
    l.done = dispatch_semaphore_create(0);
    for (l.workers) |_| dispatch_async_f(dispatch_get_global_queue(0, 0), l, &look);
    for (l.workers) |_| _ = dispatch_semaphore_wait(l.in, dispatch_time(0, 1_000_000_000));
    for (l.workers) |_| _ = dispatch_semaphore_signal(l.out);
    for (l.workers) |_| _ = dispatch_semaphore_wait(l.done, dispatch_time(0, 2_000_000_000));
}
fn stackOf(levels: usize) Failure!usize {
    var most: usize = 0;
    for (0..3) |_| {
        var before: Look = .{ .paint = true };
        allWorkers(&before);
        const d = nested(levels);
        const r = try transported(d);
        c.xpc_release(d);
        c.xpc_release(r);
        var after: Look = .{ .paint = false };
        allWorkers(&after);
        for (after.workers) |w| most = @max(most, w.used);
    }
    return most;
}
pub fn deepNesting() !void {
    for ([_]usize{ 8, 128 }) |levels| {
        const d = nested(levels);
        const r = try transported(d);
        std.debug.print("object_model deepNesting levels={d} equal={}\n", .{ levels, c.xpc_equal(d, r) });
        try check("equal on arrival", c.xpc_equal(d, r));
        c.xpc_release(r);
        c.xpc_release(d);
    }
    const over = nested(129);
    try refused("129 levels", over);
    c.xpc_release(over);
    const flat = try stackOf(1);
    const deep = try stackOf(128);
    std.debug.print("object_model deepNesting worker_stack levels_1={d} levels_128={d} looked_at={d}\n", .{ flat, deep, span });
    // Each level takes some of it, or a painted worker was not the one used.
    try check("the workers looked at carried the message", flat > 0 and deep > flat + 128 * 64);
    // Workers have the default size of a thread, 2 MiB.
    var attr: th.pthread_attr_t = undefined;
    var size: usize = 0;
    try check("the default stack's size", th.pthread_attr_init(&attr) == 0 and th.pthread_attr_getstacksize(&attr, &size) == 0);
    std.debug.print("object_model deepNesting stack_size={d}\n", .{size});
    try check("more than half of the stack is left", deep < size / 2 and deep < span);
}
// The empty key, beside another, at the top and in a nested dictionary.
pub fn emptyKey() !void {
    const inner = c.xpc_dictionary_create(null, null, 0);
    c.xpc_dictionary_set_string(inner, "", "inside");
    const d = c.xpc_dictionary_create(null, null, 0);
    c.xpc_dictionary_set_int64(d, "", 5);
    c.xpc_dictionary_set_value(d, "nested", inner);
    c.xpc_release(inner);
    const r = try transported(d);
    try check("equal on arrival", c.xpc_equal(d, r));
    try check("the value of the empty key", c.xpc_dictionary_get_int64(r, "") == 5);
    try string(c.xpc_dictionary_get_value(c.xpc_dictionary_get_value(r, "nested"), ""), "inside");
    c.xpc_release(r);
    c.xpc_release(d);
}
// A value that no message can carry was left out: [1, connection, 3] arrived
// as [1, 3]. The whole message is refused.
pub fn unsendableValue() !void {
    const connection = xpc_connection_create(null, null);
    const failure: O = @ptrCast(@constCast(&_xpc_error_connection_interrupted));
    const a = c.xpc_array_create(null, 0);
    c.xpc_array_set_int64(a, c.XPC_ARRAY_APPEND, 1);
    c.xpc_array_append_value(a, connection);
    c.xpc_array_set_int64(a, c.XPC_ARRAY_APPEND, 3);
    try check("three elements", c.xpc_array_get_count(a) == 3);
    // An array takes no error object: that one goes into a dictionary.
    for ([_]O{ a, failure }, [_][]const u8{ "[1, connection, 3]", "an error" }) |value, what| {
        const d = c.xpc_dictionary_create(null, null, 0);
        c.xpc_dictionary_set_int64(d, "before", 1);
        c.xpc_dictionary_set_value(d, "value", value);
        try refused(what, d);
        c.xpc_release(d);
    }
    c.xpc_release(a);
    // Its INVALID is no client's news.
    on_client = .{ .isa = @ptrCast(&_NSConcreteGlobalBlock), .invoke = &clientEvent };
    xpc_connection_set_event_handler(connection, &on_client);
    xpc_connection_cancel(connection);
    // A key too long, for a double alone it was left out; at the top, and below.
    var long: [2049]u8 = @splat('k');
    long[2048] = 0;
    for ([_]bool{ false, true }) |below| {
        const inner = c.xpc_dictionary_create(null, null, 0);
        c.xpc_dictionary_set_double(inner, @ptrCast(&long), 1.5);
        const d = if (below) c.xpc_dictionary_create(null, null, 0) else inner;
        if (below) {
            c.xpc_dictionary_set_value(d, "nested", inner);
            c.xpc_release(inner);
        }
        try refused(if (below) "a key of 2048 bytes, nested" else "a key of 2048 bytes", d);
        c.xpc_release(d);
    }
}
test "deepNesting" {
    try deepNesting();
}
test "emptyKey" {
    try emptyKey();
}
test "unsendableValue" {
    try unsendableValue();
}
test "retainedChild" {
    try retainedChild();
}
test "sharedSlots" {
    try sharedSlots();
}
test "replaceRemove" {
    try replaceRemove();
}
test "inputCopies" {
    try inputCopies();
}
test "stringBufferIndependence ORACLE_REQUIRED" {
    try stringBufferIndependence();
}
test "booleanConstants" {
    try booleanConstants();
}
test "emptyData" {
    try emptyData();
}
test "uuidArrives" {
    try uuidArrives();
}
test "nullArrives" {
    try nullArrives();
}
test "dispatchData" {
    try dispatchData();
}
test "dateFromCurrent" {
    try dateFromCurrent();
}
test "dataGetBytes" {
    try dataGetBytes();
}
test "arrayGetData" {
    try arrayGetData();
}
test "laterNames" {
    try laterNames();
}
test "noEntitlements" {
    try noEntitlements();
}
test "temporaryBalance" {
    try temporaryBalance();
}
test "deepCopy" {
    try deepCopy();
}
test "valueEquality" {
    try valueEquality();
}
test "equalAndHash" {
    try equalAndHash();
}
test "floatingEquality ORACLE_REQUIRED" {
    try floatingEquality();
}
test "resourceCopies ORACLE_REQUIRED" {
    try resourceCopies();
}

const atf = if (builtin.is_test) struct {} else @cImport({
    @cInclude("atf-c.h");
});
extern fn atf_tp_main(c_int, [*c][*c]u8, *const fn ([*c]atf.atf_tp_t) callconv(.c) atf.atf_error_t) c_int;
const names = [_][*:0]const u8{ "retainedChild", "sharedSlots", "replaceRemove", "inputCopies", "stringBufferIndependence", "booleanConstants", "emptyData", "uuidArrives", "nullArrives", "dispatchData", "dateFromCurrent", "dataGetBytes", "arrayGetData", "laterNames", "noEntitlements", "temporaryBalance", "deepCopy", "valueEquality", "equalAndHash", "floatingEquality", "resourceCopies", "deepNesting", "emptyKey", "unsendableValue" };
const functions = [_]*const fn () anyerror!void{ &retainedChild, &sharedSlots, &replaceRemove, &inputCopies, &stringBufferIndependence, &booleanConstants, &emptyData, &uuidArrives, &nullArrives, &dispatchData, &dateFromCurrent, &dataGetBytes, &arrayGetData, &laterNames, &noEntitlements, &temporaryBalance, &deepCopy, &valueEquality, &equalAndHash, &floatingEquality, &resourceCopies, &deepNesting, &emptyKey, &unsendableValue };
var cases: if (builtin.is_test) void else [names.len]atf.atf_tc_t = undefined;
fn body(t: [*c]const atf.atf_tc_t) callconv(.c) void {
    _ = c.alarm(15);
    for (names, functions) |name, f| if (std.mem.eql(u8, std.mem.span(atf.atf_tc_get_ident(t)), std.mem.span(name))) {
        f() catch atf.atf_tc_fail("object model contract failed; see named check");
        return;
    };
    atf.atf_tc_fail("unknown case");
}
fn add(tp: [*c]atf.atf_tp_t) callconv(.c) atf.atf_error_t {
    for (names, 0..) |name, i| {
        const err = atf.atf_tc_init(&cases[i], name, null, &body, null, atf.atf_tp_get_config(tp));
        if (atf.atf_is_error(err)) return err;
        _ = atf.atf_tp_add_tc(tp, &cases[i]);
    }
    return atf.atf_no_error();
}
pub fn main(argc: c_int, argv: [*c][*c]u8) callconv(.c) c_int {
    return atf_tp_main(argc, argv, &add);
}
comptime {
    if (!builtin.is_test) @export(&main, .{ .name = "main" });
}
