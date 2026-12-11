// SPDX-License-Identifier: BSD-2-Clause
// mdnsd as the base starts it. launchd runs exactly one mdnsd from
// org.rmxos.mdnsd. Through it, dns-sd(1) finds this host as <hostname>.local
// and finds a service it registered. With no network interface, mdnsd
// registers lo0 for self-discovery
// (contrib/mDNSResponder/mDNSPosix/mDNSPosix.c, SetupInterfaceList).
const std = @import("std");
const c = @cImport({
    // Zig 0.16 cannot translate the unused BSD bintime_shift inline
    // (tests/lib/launchd/receive_capacity.zig does the same).
    @cInclude("sys/cdefs.h");
    @cInclude("sys/types.h");
    @cUndef("__BSD_VISIBLE");
    @cDefine("__BSD_VISIBLE", "0");
    @cInclude("sys/time.h");
    @cUndef("__BSD_VISIBLE");
    @cDefine("__BSD_VISIBLE", "1");
    @cInclude("atf-c.h");
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
    @cInclude("unistd.h");
    @cInclude("fcntl.h");
    @cInclude("poll.h");
    @cInclude("signal.h");
    @cInclude("errno.h");
    @cInclude("time.h");
    @cInclude("sys/wait.h");
    @cInclude("sys/socket.h");
    @cInclude("netinet/in.h");
    @cInclude("arpa/inet.h");
});
extern fn atf_tp_main(c_int, [*c][*c]u8, *const fn ([*c]c.atf_tp_t) callconv(.c) c.atf_error_t) c_int;

const job_label = "org.rmxos.mdnsd";
const dns_sd = "/usr/bin/dns-sd";
const service_type = "_rmxtest._tcp";
const service_port = "8080";
const limit_ms: i64 = 5000;

// Every dns-sd this program starts, so that a failure stops them first.
var children: [4]c.pid_t = @splat(0);

fn stopChildren() void {
    for (&children) |*pid| {
        if (pid.* <= 0) continue;
        _ = c.kill(pid.*, c.SIGTERM);
        var status: c_int = 0;
        _ = c.waitpid(pid.*, &status, 0);
        pid.* = 0;
    }
}

fn need(ok: bool, message: [*:0]const u8) void {
    if (!ok) {
        stopChildren();
        c.atf_tc_fail("%s", message);
    }
}

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(@as(i64, ts.tv_nsec), 1000000);
}

var captured: [65536]u8 = undefined;

// Run a command to completion; stdout and stderr together.
fn command(args: []const [*:0]const u8) struct { status: c_int, text: []const u8 } {
    need(args.len < 16, "command argument bound");
    const file = c.tmpfile();
    need(file != null, "command capture");
    defer _ = c.fclose(file);
    const pid = c.fork();
    need(pid >= 0, "fork command");
    if (pid == 0) {
        _ = c.dup2(c.fileno(file), 1);
        _ = c.dup2(c.fileno(file), 2);
        var argv: [16][*c]u8 = @splat(null);
        for (args, 0..) |arg, i| argv[i] = @constCast(arg);
        _ = c.execv(args[0], &argv);
        c._exit(127);
    }
    var status: c_int = 0;
    need(c.waitpid(pid, &status, 0) == pid, "reap command");
    _ = c.rewind(file);
    const n = c.fread(&captured, 1, captured.len, file);
    need(n < captured.len and c.ferror(file) == 0, "bounded complete capture");
    return .{ .status = status, .text = captured[0..n] };
}

// A dns-sd that runs until stopped, its output read as it arrives.
const Watch = struct {
    slot: usize,
    pid: c.pid_t,
    fd: c_int,
    name: []const u8,
    buf: [16384]u8 = undefined,
    len: usize = 0,
    done: usize = 0,

    fn start(w: *Watch, slot: usize, name: []const u8, args: []const [*:0]const u8) void {
        need(args.len < 16, "dns-sd argument bound");
        need(children[slot] == 0, "child slot free");
        var fds: [2]c_int = undefined;
        need(c.pipe(&fds) == 0, "pipe");
        const pid = c.fork();
        need(pid >= 0, "fork dns-sd");
        if (pid == 0) {
            _ = c.dup2(fds[1], 1);
            _ = c.dup2(fds[1], 2);
            _ = c.close(fds[0]);
            _ = c.close(fds[1]);
            var argv: [16][*c]u8 = @splat(null);
            for (args, 0..) |arg, i| argv[i] = @constCast(arg);
            _ = c.execv(args[0], &argv);
            c._exit(127);
        }
        _ = c.close(fds[1]);
        children[slot] = pid;
        w.* = .{ .slot = slot, .pid = pid, .fd = fds[0], .name = name };
    }

    // The first complete line that `want` accepts, or null at the deadline.
    fn expect(w: *Watch, deadline: i64, want: *const Want) ?[]const u8 {
        while (true) {
            while (std.mem.indexOfScalarPos(u8, w.buf[0..w.len], w.done, '\n')) |end| {
                const line = w.buf[w.done..end];
                w.done = end + 1;
                if (want.accepts(line)) return line;
            }
            const left = deadline - nowMs();
            if (left <= 0 or w.len == w.buf.len) return null;
            var p = c.struct_pollfd{ .fd = w.fd, .events = c.POLLIN, .revents = 0 };
            const r = c.poll(&p, 1, @intCast(left));
            if (r < 0 and c.__error().* == c.EINTR) continue;
            need(r >= 0, "poll dns-sd output");
            if (r == 0) return null;
            const n = c.read(w.fd, &w.buf[w.len], w.buf.len - w.len);
            if (n <= 0) return null; // dns-sd exited
            w.len += @intCast(n);
        }
    }

    fn stop(w: *Watch) void {
        _ = c.kill(w.pid, c.SIGTERM);
        var status: c_int = 0;
        _ = c.waitpid(w.pid, &status, 0);
        children[w.slot] = 0;
        _ = c.close(w.fd);
        _ = c.printf("mdnsd_test output=%.*s bytes=%zu\n%.*s\nmdnsd_test end_output=%.*s\n", @as(c_int, @intCast(w.name.len)), w.name.ptr, w.len, @as(c_int, @intCast(w.len)), w.buf[0..].ptr, @as(c_int, @intCast(w.name.len)), w.name.ptr);
        _ = c.fflush(null);
    }
};

const dns_sd_lines = @import("dns_sd_lines.zig");
const Want = dns_sd_lines.Want;
const addressIn = dns_sd_lines.addressIn;

// An address as inet_pton(3) reads it, scope suffix removed: the family
// (AF_INET or AF_INET6) and its bytes.
const Bytes = struct { family: c_int, len: usize, b: [16]u8 };
fn addressBytes(text: []const u8) ?Bytes {
    const bare = dns_sd_lines.unscoped(text);
    var z: [64:0]u8 = @splat(0);
    if (bare.len >= z.len) return null;
    @memcpy(z[0..bare.len], bare);
    var r = Bytes{ .family = c.AF_INET, .len = 4, .b = @splat(0) };
    if (c.inet_pton(c.AF_INET, &z, &r.b) == 1) return r;
    r = .{ .family = c.AF_INET6, .len = 16, .b = @splat(0) };
    if (c.inet_pton(c.AF_INET6, &z, &r.b) == 1) return r;
    return null;
}

var host_buf: [256:0]u8 = @splat(0);

// mdnsd's name for this host: gethostname(3) up to the first dot
// (mDNSPosix.c, GetUserSpecifiedRFC1034ComputerName).
fn hostLabel() []const u8 {
    need(c.gethostname(&host_buf, host_buf.len - 1) == 0, "gethostname");
    const full = std.mem.span(@as([*:0]const u8, &host_buf));
    const label = full[0 .. std.mem.indexOfScalar(u8, full, '.') orelse full.len];
    need(label.len > 0, "hostname is set");
    return label;
}

fn fact(case: []const u8, name: []const u8, expected: []const u8, observed: []const u8, elapsed: i64) void {
    _ = c.printf("mdnsd_test case=%.*s fact=%.*s expected=%.*s observed=%.*s elapsed_ms=%lld\n", @as(c_int, @intCast(case.len)), case.ptr, @as(c_int, @intCast(name.len)), name.ptr, @as(c_int, @intCast(expected.len)), expected.ptr, @as(c_int, @intCast(observed.len)), observed.ptr, @as(c_longlong, elapsed));
    _ = c.fflush(null);
}

fn jobRunsOnce(_: [*c]const c.atf_tc_t) callconv(.c) void {
    // "<pid>\t<status>\t<label>" per job (bin/launchctl/launchctl.c, cmd_list).
    const list = command(&.{ "/bin/launchctl", "list" });
    need(list.status == 0, "launchctl list succeeds");
    var jobs: usize = 0;
    var job_pid: ?c.pid_t = null;
    var lines = std.mem.tokenizeScalar(u8, list.text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const pid_text = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const label = fields.next() orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, label, " \r"), job_label)) continue;
        jobs += 1;
        job_pid = std.fmt.parseInt(c.pid_t, pid_text, 10) catch null;
    }
    var buf: [32]u8 = undefined;
    fact("jobRunsOnce", "job_loaded", "1", std.fmt.bufPrint(&buf, "{d}", .{jobs}) catch "?", 0);
    need(jobs == 1, "launchctl lists org.rmxos.mdnsd once");
    need(job_pid != null, "org.rmxos.mdnsd has a process");

    const procs = command(&.{ "/bin/pgrep", "-x", "mdnsd" });
    var count: usize = 0;
    var pid: c.pid_t = -1;
    var plines = std.mem.tokenizeAny(u8, procs.text, "\r\n");
    while (plines.next()) |line| {
        count += 1;
        pid = std.fmt.parseInt(c.pid_t, std.mem.trim(u8, line, " "), 10) catch -1;
    }
    var b2: [32]u8 = undefined;
    fact("jobRunsOnce", "mdnsd_processes", "1", std.fmt.bufPrint(&b2, "{d}", .{count}) catch "?", 0);
    need(count == 1, "exactly one mdnsd process");
    var b3: [32]u8 = undefined;
    var b4: [32]u8 = undefined;
    fact("jobRunsOnce", "job_pid", std.fmt.bufPrint(&b3, "{d}", .{job_pid.?}) catch "?", std.fmt.bufPrint(&b4, "{d}", .{pid}) catch "?", 0);
    need(pid == job_pid.?, "the mdnsd process is the job's");
}

// With no network interface mdnsd registers only lo0's first address
// (mDNSPosix.c, SetupInterfaceList), which on FreeBSD is ::1; so the case
// asks for either family and accepts any address of lo0's.
fn hostnameResolves(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const label = hostLabel();
    var name_buf: [300:0]u8 = @splat(0);
    const query = std.fmt.bufPrintZ(&name_buf, "{s}.local", .{label}) catch unreachable;
    var host_buf2: [300]u8 = undefined;
    const answer_host = std.fmt.bufPrint(&host_buf2, "{s}.local.", .{label}) catch unreachable;

    const lo0 = command(&.{ "/sbin/ifconfig", "lo0" });
    need(lo0.status == 0, "ifconfig lo0 succeeds");
    var lo0_text: [4096]u8 = undefined;
    need(lo0.text.len <= lo0_text.len, "ifconfig lo0 output bound");
    @memcpy(lo0_text[0..lo0.text.len], lo0.text);
    var lo0_addrs: [16][]const u8 = undefined;
    const lo0_count = dns_sd_lines.ifconfigAddresses(lo0_text[0..lo0.text.len], &lo0_addrs);
    for (lo0_addrs[0..lo0_count]) |addr|
        _ = c.printf("mdnsd_test case=hostnameResolves lo0_address=%.*s\n", @as(c_int, @intCast(addr.len)), addr.ptr);
    need(lo0_count > 0, "lo0 has an address");

    var w: Watch = undefined;
    const t0 = nowMs();
    w.start(0, "getaddrinfo", &.{ dns_sd, "-G", "v4v6", query.ptr });
    const want = Want{ .address = answer_host };
    const line = w.expect(t0 + limit_ms, &want);
    const elapsed = nowMs() - t0;
    w.stop();
    fact("hostnameResolves", "answered_within_ms", "5000", if (line != null) "yes" else "no", elapsed);
    need(line != null, "dns-sd -G v4v6 <hostname>.local answers within 5 s");

    const addr_text = addressIn(line.?, answer_host).?;
    const got = addressBytes(addr_text);
    need(got != null, "the answer's address parses");
    var on_lo0 = false;
    for (lo0_addrs[0..lo0_count]) |addr| {
        const have = addressBytes(addr) orelse continue;
        if (have.family == got.?.family and std.mem.eql(u8, have.b[0..have.len], got.?.b[0..got.?.len])) on_lo0 = true;
    }
    const family: []const u8 = if (got.?.family == c.AF_INET) "inet" else "inet6";
    _ = c.printf("mdnsd_test case=hostnameResolves host=%s family=%.*s address=%.*s\n", query.ptr, @as(c_int, @intCast(family.len)), family.ptr, @as(c_int, @intCast(addr_text.len)), addr_text.ptr);
    fact("hostnameResolves", "address_is_lo0", "yes", if (on_lo0) "yes" else "no", elapsed);
    need(on_lo0, "the address is one of lo0's");
}

fn serviceBrowseResolve(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const label = hostLabel();
    var name_buf: [64:0]u8 = @splat(0);
    const name = std.fmt.bufPrintZ(&name_buf, "rmxtest-{d}", .{c.getpid()}) catch unreachable;
    var full_buf: [128]u8 = undefined;
    const full = std.fmt.bufPrint(&full_buf, "{s}.{s}.local.", .{ name, service_type }) catch unreachable;
    var target_buf: [300]u8 = undefined;
    const target = std.fmt.bufPrint(&target_buf, "can be reached at {s}.local.:{s}", .{ label, service_port }) catch unreachable;

    // Register; the registration lives until the case stops it.
    var reg: Watch = undefined;
    const t0 = nowMs();
    reg.start(0, "register", &.{ dns_sd, "-R", name.ptr, service_type, "local", service_port });
    const registered = reg.expect(t0 + limit_ms, &Want{ .registered = full });
    const t_reg = nowMs() - t0;
    fact("serviceBrowseResolve", "registered_within_ms", "5000", if (registered != null) "yes" else "no", t_reg);
    if (registered == null) reg.stop();
    need(registered != null, "dns-sd -R registers within 5 s");

    var browse: Watch = undefined;
    const t1 = nowMs();
    browse.start(1, "browse", &.{ dns_sd, "-B", service_type });
    const found = browse.expect(t1 + limit_ms, &Want{ .browsed = .{ .service_type = service_type, .name = name } });
    const t_browse = nowMs() - t1;
    browse.stop();
    fact("serviceBrowseResolve", "browsed_within_ms", "5000", if (found != null) "yes" else "no", t_browse);
    if (found == null) reg.stop();
    need(found != null, "dns-sd -B finds the service within 5 s");

    var resolve: Watch = undefined;
    const t2 = nowMs();
    resolve.start(2, "resolve", &.{ dns_sd, "-L", name.ptr, service_type });
    const reached = resolve.expect(t2 + limit_ms, &Want{ .resolved = .{ .full = full, .target = target } });
    const t_resolve = nowMs() - t2;
    resolve.stop();
    reg.stop();
    fact("serviceBrowseResolve", "resolved_within_ms", "5000", if (reached != null) "yes" else "no", t_resolve);
    need(reached != null, "dns-sd -L resolves to <hostname>.local.:8080 within 5 s");
}

var cases: [3]c.atf_tc_t = undefined;
fn add(tp: [*c]c.atf_tp_t) callconv(.c) c.atf_error_t {
    const table = [_]struct { [*:0]const u8, *const fn ([*c]const c.atf_tc_t) callconv(.c) void }{
        .{ "jobRunsOnce", &jobRunsOnce },
        .{ "hostnameResolves", &hostnameResolves },
        .{ "serviceBrowseResolve", &serviceBrowseResolve },
    };
    for (table, 0..) |entry, i| {
        const err = c.atf_tc_init(&cases[i], entry[0], null, entry[1], null, c.atf_tp_get_config(tp));
        if (c.atf_is_error(err)) return err;
        const added = c.atf_tp_add_tc(tp, &cases[i]);
        if (c.atf_is_error(added)) return added;
    }
    return c.atf_no_error();
}

pub export fn main(argc: c_int, argv: [*c][*c]u8) c_int {
    return atf_tp_main(argc, argv, &add);
}
