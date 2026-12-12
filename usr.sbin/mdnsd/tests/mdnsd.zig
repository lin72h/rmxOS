// SPDX-License-Identifier: BSD-2-Clause
// mdnsd as the base starts it. launchd runs exactly one mdnsd from
// org.rmxos.mdnsd. Through it, dns-sd(1) finds this host as <hostname>.local
// and finds a service it registered. mdnsd registers the machine's
// interfaces, and lo0 only when it finds no other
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
    @cInclude("ifaddrs.h");
    @cInclude("sys/param.h");
    @cInclude("sys/sysctl.h");
    @cInclude("sys/user.h");
    @cInclude("pwd.h");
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

const Address = dns_sd_lines.Address;
comptime {
    std.debug.assert(c.AF_INET == dns_sd_lines.af_inet and c.AF_INET6 == dns_sd_lines.af_inet6);
}

// Every AF_INET and AF_INET6 address getifaddrs(3) lists, any interface,
// with its interface's name; at most addrs.len of them.
// IFNAMSIZ (net/if.h), which this program does not import.
const ifnamsiz = 16;
var if_names: [64][ifnamsiz]u8 = undefined;
fn machineAddresses(addrs: []Address, names: [][]const u8) usize {
    var list: [*c]c.struct_ifaddrs = null;
    need(c.getifaddrs(&list) == 0, "getifaddrs succeeds");
    var n: usize = 0;
    var it = list;
    while (it != null and n < addrs.len and n < if_names.len) : (it = it.*.ifa_next) {
        const sa = it.*.ifa_addr;
        if (sa == null) continue;
        // Copy the bytes out: ifa_addr need not be aligned for a cast.
        switch (@as(c_int, sa.*.sa_family)) {
            c.AF_INET => {
                var sin: c.struct_sockaddr_in = undefined;
                @memcpy(std.mem.asBytes(&sin), @as([*]const u8, @ptrCast(sa))[0..@sizeOf(c.struct_sockaddr_in)]);
                addrs[n] = Address.v4(@bitCast(sin.sin_addr.s_addr));
            },
            c.AF_INET6 => {
                var sin6: c.struct_sockaddr_in6 = undefined;
                @memcpy(std.mem.asBytes(&sin6), @as([*]const u8, @ptrCast(sa))[0..@sizeOf(c.struct_sockaddr_in6)]);
                addrs[n] = Address.v6(@bitCast(sin6.sin6_addr));
            },
            else => continue,
        }
        const name = std.mem.span(@as([*:0]const u8, it.*.ifa_name));
        const len = @min(name.len, ifnamsiz);
        @memcpy(if_names[n][0..len], name[0..len]);
        names[n] = if_names[n][0..len];
        n += 1;
    }
    c.freeifaddrs(list);
    return n;
}

// An address as inet_ntop(3) writes it.
fn addressText(a: Address, buf: *[64]u8) []const u8 {
    const p = c.inet_ntop(a.family, &a.b, buf, buf.len);
    if (p == null) return "?";
    return std.mem.span(@as([*:0]const u8, @ptrCast(buf)));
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

// The pid of the job's one mdnsd: launchctl lists the job once with a
// process, pgrep finds exactly one mdnsd, and it is the job's. Its facts
// are reported under `case`.
fn jobMdnsd(case: []const u8) c.pid_t {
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
    fact(case, "job_loaded", "1", std.fmt.bufPrint(&buf, "{d}", .{jobs}) catch "?", 0);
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
    fact(case, "mdnsd_processes", "1", std.fmt.bufPrint(&b2, "{d}", .{count}) catch "?", 0);
    need(count == 1, "exactly one mdnsd process");
    var b3: [32]u8 = undefined;
    var b4: [32]u8 = undefined;
    fact(case, "job_pid", std.fmt.bufPrint(&b3, "{d}", .{job_pid.?}) catch "?", std.fmt.bufPrint(&b4, "{d}", .{pid}) catch "?", 0);
    need(pid == job_pid.?, "the mdnsd process is the job's");
    return pid;
}

fn jobRunsOnce(_: [*c]const c.atf_tc_t) callconv(.c) void {
    _ = jobMdnsd("jobRunsOnce");
}

const credentials = @import("credentials.zig");
comptime {
    std.debug.assert(c.KI_NGROUPS == credentials.max_groups);
}

// mdnsd, started by launchd as root, runs as "nobody" with nobody's gid
// and no supplementary group (PosixDaemon.c: setgroups, setgid, setuid).
fn dropsPrivileges(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const pid = jobMdnsd("dropsPrivileges");
    const pw = c.getpwnam("nobody");
    need(pw != null, "user nobody exists");
    const uid: u32 = pw.*.pw_uid;
    const gid: u32 = pw.*.pw_gid;

    var mib = [4]c_int{ c.CTL_KERN, c.KERN_PROC, c.KERN_PROC_PID, pid };
    var kp: c.struct_kinfo_proc = undefined;
    var len: usize = @sizeOf(c.struct_kinfo_proc);
    need(c.sysctl(&mib, mib.len, &kp, &len, null, 0) == 0, "sysctl kern.proc.pid.<mdnsd> succeeds");
    need(len == @sizeOf(c.struct_kinfo_proc), "sysctl returns one whole kinfo_proc");
    need(kp.ki_structsize == @sizeOf(c.struct_kinfo_proc), "ki_structsize is this program's kinfo_proc");
    need(kp.ki_pid == pid, "the kinfo_proc is mdnsd's");
    need(kp.ki_ngroups >= 0 and kp.ki_ngroups <= c.KI_NGROUPS, "ki_ngroups within KI_NGROUPS");

    var cr = credentials.Credentials{
        .uid = kp.ki_uid,
        .ruid = kp.ki_ruid,
        .svuid = kp.ki_svuid,
        .rgid = kp.ki_rgid,
        .svgid = kp.ki_svgid,
        .ngroups = @intCast(kp.ki_ngroups),
        .groups = @splat(0),
        .overflow = (kp.ki_cr_flags & c.KI_CRF_GRP_OVERFLOW) != 0,
    };
    for (0..cr.ngroups) |i| cr.groups[i] = kp.ki_groups[i];

    var gbuf: [16 * 11]u8 = undefined;
    var glen: usize = 0;
    for (cr.groups[0..cr.ngroups], 0..) |g, i| {
        const part = std.fmt.bufPrint(gbuf[glen..], "{s}{d}", .{ if (i == 0) "" else ",", g }) catch unreachable;
        glen += part.len;
    }
    _ = c.printf("mdnsd_test case=dropsPrivileges pid=%d nobody_uid=%u nobody_gid=%u ki_uid=%u ki_ruid=%u ki_svuid=%u ki_rgid=%u ki_svgid=%u ki_ngroups=%d ki_groups=%.*s ki_cr_flags=%u\n", pid, uid, gid, cr.uid, cr.ruid, cr.svuid, cr.rgid, cr.svgid, @as(c_int, kp.ki_ngroups), @as(c_int, @intCast(glen)), &gbuf, @as(c_uint, kp.ki_cr_flags));
    _ = c.fflush(null);

    for (credentials.checks(cr, uid, gid)) |ch| {
        var eb: [24]u8 = undefined;
        var ob: [24]u8 = undefined;
        fact("dropsPrivileges", @tagName(ch.field), std.fmt.bufPrint(&eb, "{d}", .{ch.expected}) catch "?", std.fmt.bufPrint(&ob, "{d}", .{ch.observed}) catch "?", 0);
    }
    need(credentials.firstMismatch(cr, uid, gid) == null, "mdnsd runs as nobody:nobody with no supplementary group");
}

// mdnsd registers the machine's interfaces, lo0 only when it finds no
// other (mDNSPosix.c, SetupInterfaceList), and either family; so the case
// asks for either family and accepts any address of this machine's.
fn hostnameResolves(_: [*c]const c.atf_tc_t) callconv(.c) void {
    const label = hostLabel();
    var name_buf: [300:0]u8 = @splat(0);
    const query = std.fmt.bufPrintZ(&name_buf, "{s}.local", .{label}) catch unreachable;
    var host_buf2: [300]u8 = undefined;
    const answer_host = std.fmt.bufPrint(&host_buf2, "{s}.local.", .{label}) catch unreachable;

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
    const got = dns_sd_lines.answerAddress(addr_text);
    need(got != null, "the answer's address parses");
    var tb: [64]u8 = undefined;
    const family: []const u8 = if (got.?.family == c.AF_INET) "inet" else "inet6";
    const got_text = addressText(got.?, &tb);
    _ = c.printf("mdnsd_test case=hostnameResolves host=%s answer=%.*s family=%.*s address=%.*s\n", query.ptr, @as(c_int, @intCast(addr_text.len)), addr_text.ptr, @as(c_int, @intCast(family.len)), family.ptr, @as(c_int, @intCast(got_text.len)), got_text.ptr);

    var addrs: [64]Address = undefined;
    var names: [64][]const u8 = undefined;
    const count = machineAddresses(&addrs, &names);
    for (addrs[0..count], names[0..count]) |a, name| {
        var b: [64]u8 = undefined;
        const t = addressText(a, &b);
        _ = c.printf("mdnsd_test case=hostnameResolves machine_address=%.*s interface=%.*s\n", @as(c_int, @intCast(t.len)), t.ptr, @as(c_int, @intCast(name.len)), name.ptr);
    }
    const hit = dns_sd_lines.matchIndex(got.?, addrs[0..count], names[0..count], dns_sd_lines.scopeName(addr_text));
    if (hit) |i| {
        var b: [64]u8 = undefined;
        const t = addressText(addrs[i], &b);
        _ = c.printf("mdnsd_test case=hostnameResolves matched family=%.*s address=%.*s interface=%.*s\n", @as(c_int, @intCast(family.len)), family.ptr, @as(c_int, @intCast(t.len)), t.ptr, @as(c_int, @intCast(names[i].len)), names[i].ptr);
    }
    fact("hostnameResolves", "address_is_machine", "yes", if (hit != null) "yes" else "no", elapsed);
    need(hit != null, "the address is one of this machine's");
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

var cases: [4]c.atf_tc_t = undefined;
fn add(tp: [*c]c.atf_tp_t) callconv(.c) c.atf_error_t {
    const table = [_]struct { [*:0]const u8, *const fn ([*c]const c.atf_tc_t) callconv(.c) void }{
        .{ "jobRunsOnce", &jobRunsOnce },
        .{ "hostnameResolves", &hostnameResolves },
        .{ "serviceBrowseResolve", &serviceBrowseResolve },
        .{ "dropsPrivileges", &dropsPrivileges },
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
