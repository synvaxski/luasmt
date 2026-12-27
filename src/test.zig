// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Generate by claude
//! Unit tests for root.zig. Run with: zig build test
//!
//! A Lua error in a worker thread (including a failed assert) panics
//! and aborts the whole test runner (see threadRun in root.zig).

const std = @import("std");
const testing = std.testing;
const lua = @import("luajit");
const root = @import("root.zig");

const ByteSlice = root.SMT_ByteSlice;
const VTable = @TypeOf(root.luasmt_get());
const ChannelPtr = @typeInfo(@TypeOf(root.luasmt_get().newChannel(0, 0))).optional.child;
const GroupPtr = @TypeOf(root.luasmt_get().newGroup());

comptime {
    _ = &root.luasmt_get;
}

/// Increase for heavier stress tests.
const stress_scale = 1;

const forever = std.math.maxInt(u32);

/// Main lua_State with the module loaded as the global `luasmt`.
/// luaopen_luasmt also initializes global_io, so group/thread tests must call init.
const Host = struct {
    L: *lua.lua_State,
    vt: VTable,

    fn init() !Host {
        const L = lua.luaL_newstate() orelse return error.OutOfMemory;
        L.openlibs();
        _ = root.luaopen_luasmt(L);
        L.setfield(lua.LUA_GLOBALSINDEX, "luasmt");
        return .{ .L = L, .vt = root.luasmt_get() };
    }

    fn deinit(self: Host) void {
        self.vt.waitThreadsEnd();
        self.L.close();
    }

    fn run(self: Host, code: []const u8) !void {
        if (self.L.loadbuffer(code.ptr, code.len, "=test") != lua.LUA_OK or
            self.L.pcall(0, 0, 0) != lua.LUA_OK)
        {
            var len: usize = 0;
            const msg = self.L.tolstring(-1, &len);
            if (msg != null) std.debug.print("\nLua error: {s}\n", .{msg[0..len]});
            return error.LuaError;
        }
    }
};

/// A message that carries only a number and owns no memory.
fn num(value: usize) ByteSlice {
    return .{ .ptr = null, .len = value };
}

fn pushSlice(vt: VTable, ch: ?ChannelPtr, data: ByteSlice) bool {
    return vt.pushToChannel(ch, &data);
}

fn allocSlice(vt: VTable, size: usize) ByteSlice {
    var out: ByteSlice = undefined;
    vt.alloc(size, &out);
    return out;
}

fn freeSlice(vt: VTable, slice: ByteSlice) void {
    vt.free(&slice);
}

fn nowMs() i64 {
    return std.Io.Timestamp.now(testing.io, .awake).toMilliseconds();
}

fn sleepMs(ms: i64) void {
    testing.io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

fn yield() void {
    std.Thread.yield() catch {};
}

fn newChannel(vt: VTable, cap: usize, max_groups: usize) !ChannelPtr {
    return vt.newChannel(cap, max_groups) orelse error.TestUnexpectedResult;
}

fn spawnLua(vt: VTable, code: []const u8, args: []const u8) c_int {
    return vt.createThread(code.ptr, code.len, "=child", args.ptr, args.len);
}

test "channel: rounds up capacity and max_groups" {
    const vt = root.luasmt_get();
    const cases = [_][2]usize{
        .{ 0, 2 }, .{ 1, 2 },  .{ 2, 2 },       .{ 3, 4 },
        .{ 8, 8 }, .{ 9, 16 }, .{ 1000, 1024 },
    };
    for (cases) |case| {
        const ch = try newChannel(vt, case[0], 0);
        defer vt.deleteChannel(ch);
        try testing.expectEqual(case[1], ch.capacity);
        try testing.expectEqual(case[1] - 1, ch.mask);
        try testing.expectEqual(@as(usize, 1), ch.max_groups);
    }
    // ceilPowerOfTwo overflows: returns null instead of panicking
    try testing.expect(vt.newChannel(std.math.maxInt(usize), 1) == null);
}

test "channel: empty, full, FIFO" {
    const vt = root.luasmt_get();
    const ch = try newChannel(vt, 4, 1);
    defer vt.deleteChannel(ch);

    var out: ByteSlice = undefined;
    try testing.expect(ch.isEmpty());
    try testing.expect(!vt.popInChannel(ch, &out));

    for (0..4) |i| try testing.expect(pushSlice(vt, ch, num(i)));
    try testing.expect(!pushSlice(vt, ch, num(99)));
    try testing.expect(!ch.isEmpty());

    try testing.expect(vt.popInChannel(ch, &out));
    try testing.expectEqual(@as(usize, 0), out.len);
    try testing.expect(pushSlice(vt, ch, num(4)));
    try testing.expect(!pushSlice(vt, ch, num(99)));

    for (1..5) |i| {
        try testing.expect(vt.popInChannel(ch, &out));
        try testing.expectEqual(i, out.len);
    }
    try testing.expect(!vt.popInChannel(ch, &out));
    try testing.expect(ch.isEmpty());
}

test "channel: wraps around many times" {
    const vt = root.luasmt_get();
    const ch = try newChannel(vt, 4, 1);
    defer vt.deleteChannel(ch);

    var next_in: usize = 0;
    var next_out: usize = 0;
    var out: ByteSlice = undefined;
    for (0..10_000) |round| {
        const n = round % 4 + 1;
        for (0..n) |_| {
            try testing.expect(pushSlice(vt, ch, num(next_in)));
            next_in += 1;
        }
        for (0..n) |_| {
            try testing.expect(vt.popInChannel(ch, &out));
            try testing.expectEqual(next_out, out.len);
            next_out += 1;
        }
    }
}

test "channel: null arguments" {
    const vt = root.luasmt_get();
    const ch = try newChannel(vt, 2, 1);
    defer vt.deleteChannel(ch);

    var out: ByteSlice = undefined;
    try testing.expect(!pushSlice(vt, null, num(1)));
    try testing.expect(!vt.popInChannel(null, &out));
    try testing.expect(!vt.popInChannel(ch, null));
    vt.deleteChannel(null);
    vt.deleteGroup(null);
}

const Channel = std.meta.Child(ChannelPtr);

fn initAndDeinit(allocator: std.mem.Allocator, cap: usize, max_groups: usize) !void {
    const ch = try Channel.init(allocator, cap, max_groups) orelse return error.TestUnexpectedResult;
    ch.deinit(allocator);
}

test "channel: init leaks nothing when an allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, initAndDeinit, .{ 8, 4 });
}

/// Moves an empty channel to `start`. Slot sequences must follow the positions.
fn seek(ch: ChannelPtr, start: usize) void {
    ch.enqueue.store(start, .monotonic);
    ch.dequeue.store(start, .monotonic);
    for (0..ch.capacity) |i| {
        const pos = start +% i;
        ch.slots[pos & ch.mask].sequence.store(pos, .monotonic);
    }
}

test "channel: positions wrap around usize" {
    const vt = root.luasmt_get();
    // Unsigned overflow, and the sign flip of the isize difference
    const starts = [_]usize{ std.math.maxInt(usize) - 1, std.math.maxInt(isize) - 1 };

    for (starts) |start| {
        const ch = try newChannel(vt, 4, 1);
        defer vt.deleteChannel(ch);
        seek(ch, start);

        var out: ByteSlice = undefined;
        for (0..3) |round| {
            try testing.expect(ch.isEmpty());
            try testing.expect(!vt.popInChannel(ch, &out));
            for (0..4) |i| try testing.expect(pushSlice(vt, ch, num(round * 4 + i)));
            try testing.expect(!pushSlice(vt, ch, num(99)));
            try testing.expect(!ch.isEmpty());
            for (0..4) |i| {
                try testing.expect(vt.popInChannel(ch, &out));
                try testing.expectEqual(round * 4 + i, out.len);
            }
        }
        try testing.expectEqual(start +% 12, ch.enqueue.load(.monotonic));
        try testing.expectEqual(start +% 12, ch.dequeue.load(.monotonic));
    }
}

test "memory: alloc and free" {
    const vt = root.luasmt_get();

    const empty = allocSlice(vt, 0);
    try testing.expect(empty.ptr == null);
    try testing.expectEqual(@as(usize, 0), empty.len);
    freeSlice(vt, empty);

    for ([_]usize{ 1, 7, 16, 17, 4096, 1 << 20 }) |size| {
        const slice = allocSlice(vt, size);
        defer freeSlice(vt, slice);
        try testing.expectEqual(size, slice.len);
        try testing.expect(slice.ptr != null);
        try testing.expectEqual(@as(usize, 0), @intFromPtr(slice.ptr.?) % @alignOf(std.c.max_align_t));

        const bytes: []u8 = @constCast(slice.toSlice());
        @memset(bytes, 0xAB);
        try testing.expectEqual(@as(u8, 0xAB), bytes[0]);
        try testing.expectEqual(@as(u8, 0xAB), bytes[size - 1]);
    }
}

test "memory: buffer keeps pointer and content through a channel" {
    const vt = root.luasmt_get();
    const ch = try newChannel(vt, 2, 1);
    defer vt.deleteChannel(ch);

    const sent = allocSlice(vt, 5);
    @memcpy(@constCast(sent.toSlice()), "hello");
    try testing.expect(pushSlice(vt, ch, sent));

    var got: ByteSlice = undefined;
    try testing.expect(vt.popInChannel(ch, &got));
    defer freeSlice(vt, got);
    try testing.expectEqual(sent.ptr, got.ptr);
    try testing.expectEqualStrings("hello", got.toSlice());
}

test "memory: deleteChannel with pending items (after wrap-around)" {
    const vt = root.luasmt_get();
    const ch = try newChannel(vt, 4, 1);

    var out: ByteSlice = undefined;
    for (0..3) |_| try testing.expect(pushSlice(vt, ch, allocSlice(vt, 32)));
    for (0..3) |_| {
        try testing.expect(vt.popInChannel(ch, &out));
        freeSlice(vt, out);
    }
    for (1..4) |i| try testing.expect(pushSlice(vt, ch, allocSlice(vt, i * 100)));
    try testing.expect(pushSlice(vt, ch, allocSlice(vt, 0)));

    // In Debug/Safe, SafeAllocator reports an invalid free
    vt.deleteChannel(ch);
}

test "group: addGroup over the limit and with null" {
    const h = try Host.init();
    defer h.deinit();
    const vt = h.vt;

    const g1 = vt.newGroup();
    defer vt.deleteGroup(g1);
    const g2 = vt.newGroup();
    defer vt.deleteGroup(g2);
    const g3 = vt.newGroup();
    defer vt.deleteGroup(g3);
    const ch = try newChannel(vt, 2, 2);
    defer vt.deleteChannel(ch);

    try testing.expect(!vt.addGroupToChannel(null, g1));
    try testing.expect(!vt.addGroupToChannel(ch, null));
    try testing.expect(vt.addGroupToChannel(ch, g1));
    try testing.expect(vt.addGroupToChannel(ch, g2));
    try testing.expect(!vt.addGroupToChannel(ch, g3));
    try testing.expectEqual(@as(usize, 2), ch.groups_len.load(.monotonic));
}

test "wait: invalid arguments and zero timeout" {
    const h = try Host.init();
    defer h.deinit();
    const vt = h.vt;

    const g = vt.newGroup();
    defer vt.deleteGroup(g);
    const ch = try newChannel(vt, 2, 1);
    defer vt.deleteChannel(ch);
    try testing.expect(vt.addGroupToChannel(ch, g));
    var chans = [_]?ChannelPtr{ch};

    try testing.expect(!vt.wait(null, &chans, 1, 0));
    try testing.expect(!vt.wait(g, null, 1, 0));
    try testing.expect(!vt.wait(g, &chans, 0, 0));

    try testing.expect(!vt.wait(g, &chans, 1, 0));
    try testing.expect(pushSlice(vt, ch, num(1)));
    try testing.expect(vt.wait(g, &chans, 1, 0));
    // wait does not consume the data
    try testing.expect(vt.wait(g, &chans, 1, forever));
}

test "wait: returns false on timeout" {
    const h = try Host.init();
    defer h.deinit();
    const vt = h.vt;

    const g = vt.newGroup();
    defer vt.deleteGroup(g);
    const ch = try newChannel(vt, 2, 1);
    defer vt.deleteChannel(ch);
    try testing.expect(vt.addGroupToChannel(ch, g));
    var chans = [_]?ChannelPtr{ch};

    const start = nowMs();
    try testing.expect(!vt.wait(g, &chans, 1, 100));
    const elapsed = nowMs() - start;
    try testing.expect(elapsed >= 90);
    try testing.expect(elapsed < 5_000);
}

test "wait: skips null entries and sees the last channel" {
    const h = try Host.init();
    defer h.deinit();
    const vt = h.vt;

    const g = vt.newGroup();
    defer vt.deleteGroup(g);
    const a = try newChannel(vt, 2, 1);
    defer vt.deleteChannel(a);
    const b = try newChannel(vt, 2, 1);
    defer vt.deleteChannel(b);
    try testing.expect(vt.addGroupToChannel(a, g));
    try testing.expect(vt.addGroupToChannel(b, g));
    var chans = [_]?ChannelPtr{ null, a, null, b };

    try testing.expect(!vt.wait(g, &chans, chans.len, 0));
    try testing.expect(pushSlice(vt, b, num(1)));
    try testing.expect(vt.wait(g, &chans, chans.len, 0));
}

fn delayedPush(vt: VTable, ch: ChannelPtr, delay_ms: i64) void {
    sleepMs(delay_ms);
    _ = pushSlice(vt, ch, num(1));
}

fn testWakeup(timeout_ms: u32) !void {
    const h = try Host.init();
    defer h.deinit();
    const vt = h.vt;

    const g = vt.newGroup();
    defer vt.deleteGroup(g);
    const ch = try newChannel(vt, 2, 1);
    defer vt.deleteChannel(ch);
    try testing.expect(vt.addGroupToChannel(ch, g));
    var chans = [_]?ChannelPtr{ch};

    const start = nowMs();
    const t = try std.Thread.spawn(.{}, delayedPush, .{ vt, ch, 100 });
    defer t.join();

    try testing.expect(vt.wait(g, &chans, 1, timeout_ms));
    try testing.expect(nowMs() - start < 5_000);
}

test "wait: woken by a push from another thread (with timeout)" {
    try testWakeup(10_000);
}

test "wait: woken by a push from another thread (infinite)" {
    // Hangs if the wakeup is lost
    try testWakeup(forever);
}

fn waitOne(vt: VTable, g: GroupPtr, ch: ChannelPtr, woke: *std.atomic.Value(u32)) void {
    var chans = [_]?ChannelPtr{ch};
    if (vt.wait(g, &chans, 1, 10_000)) _ = woke.fetchAdd(1, .seq_cst);
}

test "wait: one channel wakes several groups and waiters" {
    const h = try Host.init();
    defer h.deinit();
    const vt = h.vt;

    const g1 = vt.newGroup();
    defer vt.deleteGroup(g1);
    const g2 = vt.newGroup();
    defer vt.deleteGroup(g2);
    const ch = try newChannel(vt, 2, 2);
    defer vt.deleteChannel(ch);
    try testing.expect(vt.addGroupToChannel(ch, g1));
    try testing.expect(vt.addGroupToChannel(ch, g2));

    var woke: std.atomic.Value(u32) = .init(0);
    const start = nowMs();
    {
        var threads: [4]std.Thread = undefined;
        var spawned: usize = 0;
        defer for (threads[0..spawned]) |t| t.join();
        for (&threads, 0..) |*t, i| {
            t.* = try std.Thread.spawn(.{}, waitOne, .{ vt, if (i % 2 == 0) g1 else g2, ch, &woke });
            spawned += 1;
        }
        sleepMs(100);
        try testing.expect(pushSlice(vt, ch, num(1)));
    }
    try testing.expectEqual(@as(u32, 4), woke.load(.seq_cst));
    try testing.expect(nowMs() - start < 5_000);
}

const PingPong = struct {
    vt: VTable,
    group: GroupPtr,
    in: ChannelPtr,
    out: ChannelPtr,
    failed: bool = false,

    fn receive(self: *PingPong) ?usize {
        var chans = [_]?ChannelPtr{self.in};
        var msg: ByteSlice = undefined;
        while (!self.vt.popInChannel(self.in, &msg)) {
            if (!self.vt.wait(self.group, &chans, 1, 5_000)) return null;
        }
        return msg.len;
    }

    fn echo(self: *PingPong, rounds: usize) void {
        for (0..rounds) |_| {
            const value = self.receive() orelse {
                self.failed = true;
                return;
            };
            _ = pushSlice(self.vt, self.out, num(value + 1));
        }
    }
};

test "stress: ping-pong without lost wakeups" {
    const h = try Host.init();
    defer h.deinit();
    const vt = h.vt;
    const rounds = 50_000 * stress_scale;

    const g_main = vt.newGroup();
    defer vt.deleteGroup(g_main);
    const g_echo = vt.newGroup();
    defer vt.deleteGroup(g_echo);
    const ping = try newChannel(vt, 2, 1);
    defer vt.deleteChannel(ping);
    const pong = try newChannel(vt, 2, 1);
    defer vt.deleteChannel(pong);
    try testing.expect(vt.addGroupToChannel(ping, g_echo));
    try testing.expect(vt.addGroupToChannel(pong, g_main));

    var main_side: PingPong = .{ .vt = vt, .group = g_main, .in = pong, .out = ping };
    var echo_side: PingPong = .{ .vt = vt, .group = g_echo, .in = ping, .out = pong };
    {
        const t = try std.Thread.spawn(.{}, PingPong.echo, .{ &echo_side, rounds });
        defer t.join();
        for (0..rounds) |i| {
            try testing.expect(pushSlice(vt, ping, num(i)));
            const reply = main_side.receive() orelse return error.LostWakeup;
            try testing.expectEqual(i + 1, reply);
        }
    }
    try testing.expect(!echo_side.failed);
}

const stop_msg = std.math.maxInt(usize);
const max_producers = 32;
const max_consumers = 32;

const Mpmc = struct {
    vt: VTable,
    ch: ChannelPtr,
    group: GroupPtr,
    per_producer: usize,
    blocking: bool,
    seen: []std.atomic.Value(u8),
    deadline_ms: i64,
    failed: std.atomic.Value(bool) = .init(false),

    fn fail(self: *Mpmc, reason: []const u8) void {
        if (!self.failed.swap(true, .seq_cst)) std.debug.print("\nMPMC fail: {s}\n", .{reason});
    }

    fn pushRetry(self: *Mpmc, value: usize) bool {
        while (!pushSlice(self.vt, self.ch, num(value))) {
            if (self.failed.load(.monotonic)) return false;
            if (nowMs() > self.deadline_ms) {
                self.fail("push deadline exceeded");
                return false;
            }
            yield();
        }
        return true;
    }

    fn produce(self: *Mpmc, id: usize) void {
        for (0..self.per_producer) |i| {
            if (!self.pushRetry(id * self.per_producer + i)) return;
        }
    }

    fn consume(self: *Mpmc) void {
        var chans = [_]?ChannelPtr{self.ch};
        // Per producer, the indexes seen by one consumer must increase
        var next_min: [max_producers]usize = @splat(0);
        var msg: ByteSlice = undefined;

        while (true) {
            if (!self.vt.popInChannel(self.ch, &msg)) {
                if (self.failed.load(.monotonic)) return;
                if (nowMs() > self.deadline_ms) return self.fail("pop deadline exceeded");
                if (!self.blocking) {
                    yield();
                } else if (!self.vt.wait(self.group, &chans, 1, 10_000)) {
                    return self.fail("wait timed out (lost wakeup?)");
                }
                continue;
            }
            if (msg.len == stop_msg) return;
            if (msg.len >= self.seen.len) return self.fail("unexpected value");

            const producer = msg.len / self.per_producer;
            const index = msg.len % self.per_producer;
            if (index < next_min[producer]) return self.fail("FIFO order violated");
            next_min[producer] = index + 1;
            _ = self.seen[msg.len].fetchAdd(1, .monotonic);
        }
    }
};

fn runMpmc(producers: usize, consumers: usize, cap: usize, per_producer: usize, blocking: bool) !void {
    const h = try Host.init();
    defer h.deinit();
    const vt = h.vt;

    const g = vt.newGroup();
    defer vt.deleteGroup(g);
    const ch = try newChannel(vt, cap, 1);
    defer vt.deleteChannel(ch);
    try testing.expect(vt.addGroupToChannel(ch, g));

    const seen = try testing.allocator.alloc(std.atomic.Value(u8), producers * per_producer);
    defer testing.allocator.free(seen);
    @memset(seen, .init(0));

    var ctx: Mpmc = .{
        .vt = vt,
        .ch = ch,
        .group = g,
        .per_producer = per_producer,
        .blocking = blocking,
        .seen = seen,
        .deadline_ms = nowMs() + 120_000,
    };

    {
        var cons: [max_consumers]std.Thread = undefined;
        var n_cons: usize = 0;
        defer for (cons[0..n_cons]) |t| t.join();
        errdefer ctx.failed.store(true, .seq_cst);
        for (cons[0..consumers]) |*t| {
            t.* = try std.Thread.spawn(.{}, Mpmc.consume, .{&ctx});
            n_cons += 1;
        }
        {
            var prods: [max_producers]std.Thread = undefined;
            var n_prods: usize = 0;
            defer for (prods[0..n_prods]) |t| t.join();
            for (prods[0..producers], 0..) |*t, id| {
                t.* = try std.Thread.spawn(.{}, Mpmc.produce, .{ &ctx, id });
                n_prods += 1;
            }
        }
        // All producers are done: send one stop message per consumer
        for (0..consumers) |_| {
            if (!ctx.pushRetry(stop_msg)) break;
        }
    }

    try testing.expect(!ctx.failed.load(.seq_cst));
    for (seen) |*count| try testing.expectEqual(@as(u8, 1), count.load(.monotonic));
}

test "stress: MPMC 8x8, cap 2" {
    try runMpmc(8, 8, 2, 50_000 * stress_scale, false);
}

test "stress: MPMC 8x8, cap 64" {
    try runMpmc(8, 8, 64, 200_000 * stress_scale, false);
}

test "stress: MPMC 16x16, cap 1024" {
    try runMpmc(16, 16, 1024, 100_000 * stress_scale, false);
}

test "stress: MPMC 1 producer, 16 consumer" {
    try runMpmc(1, 16, 4, 200_000 * stress_scale, false);
}

test "stress: MPMC 16 producer, 1 consumer" {
    try runMpmc(16, 1, 4, 20_000 * stress_scale, false);
}

test "stress: MPMC using wait, 4x4, cap 2" {
    try runMpmc(4, 4, 2, 50_000 * stress_scale, true);
}

test "stress: MPMC using wait, 8x2, cap 16" {
    try runMpmc(8, 2, 16, 50_000 * stress_scale, true);
}

const buffers_per_thread = 10_000 * stress_scale;

fn produceBuffers(vt: VTable, ch: ChannelPtr, id: u8, ok: *std.atomic.Value(bool)) void {
    const deadline = nowMs() + 120_000;
    for (0..buffers_per_thread) |i| {
        const slice = allocSlice(vt, i % 257 + 1);
        @memset(@constCast(slice.toSlice()), id);
        while (!pushSlice(vt, ch, slice)) {
            if (nowMs() > deadline) {
                freeSlice(vt, slice);
                return ok.store(false, .seq_cst);
            }
            yield();
        }
    }
}

fn consumeBuffers(vt: VTable, ch: ChannelPtr, ok: *std.atomic.Value(bool)) void {
    const deadline = nowMs() + 120_000;
    var msg: ByteSlice = undefined;
    for (0..buffers_per_thread) |_| {
        while (!vt.popInChannel(ch, &msg)) {
            if (nowMs() > deadline) return ok.store(false, .seq_cst);
            yield();
        }
        const bytes = msg.toSlice();
        for (bytes) |byte| {
            if (byte != bytes[0]) ok.store(false, .seq_cst);
        }
        freeSlice(vt, msg);
    }
}

test "stress: allocate on one thread, free on another" {
    const vt = root.luasmt_get();
    const ch = try newChannel(vt, 8, 1);
    defer vt.deleteChannel(ch);

    var ok: std.atomic.Value(bool) = .init(true);
    {
        var threads: [8]std.Thread = undefined;
        var spawned: usize = 0;
        defer for (threads[0..spawned]) |t| t.join();
        for (0..4) |i| {
            threads[spawned] = try std.Thread.spawn(.{}, consumeBuffers, .{ vt, ch, &ok });
            spawned += 1;
            threads[spawned] = try std.Thread.spawn(.{}, produceBuffers, .{ vt, ch, @as(u8, @intCast(i + 1)), &ok });
            spawned += 1;
        }
    }
    try testing.expect(ok.load(.seq_cst));
    try testing.expect(ch.isEmpty());
}

/// Reuses the cdef block from luasmt.lua so workers never drift from the VTable layout.
const module_cdef = blk: {
    @setEvalBranchQuota(100_000);
    var head = std.mem.splitSequence(u8, @embedFile("luasmt.lua"), "ffi.cdef[[");
    _ = head.next();
    var body = std.mem.splitSequence(u8, head.next().?, "]]");
    break :blk body.next().?;
};

/// Workers are fresh states without the module: declare the types and go through ffi.C.
const prelude =
    \\local args = ...
    \\local ffi = require "ffi"
    \\ffi.cdef[==[
    \\
++ module_cdef ++
    \\
    \\]==]
    \\-- sched_yield does not exist on Windows
    \\local yield
    \\if ffi.os == "Windows" then
    \\    ffi.cdef "int SwitchToThread(void);"
    \\    yield = function() ffi.C.SwitchToThread() end
    \\else
    \\    ffi.cdef "int sched_yield(void);"
    \\    yield = function() ffi.C.sched_yield() end
    \\end
    \\local vt = ffi.C.luasmt_get()
    \\local a = ffi.cast("const uintptr_t*", args)
    \\
;

test "thread: repeated waitThreadsEnd with no threads" {
    const h = try Host.init();
    defer h.deinit();
    h.vt.waitThreadsEnd();
    h.vt.waitThreadsEnd();
}

test "thread: syntax error returns 1" {
    const h = try Host.init();
    defer h.deinit();

    try testing.expectEqual(@as(c_int, 1), spawnLua(h.vt, "this is not lua (", ""));
    // Threads can still be created after a failure
    try testing.expectEqual(@as(c_int, 0), spawnLua(h.vt, "assert(... == '')", ""));
    h.vt.waitThreadsEnd();
}

test "thread: args containing zero bytes arrive intact" {
    const h = try Host.init();
    defer h.deinit();

    var out: [16]u8 = @splat(0xFF);
    const payload = "a\x00b\x00c\x00";
    const address: usize = @intFromPtr(&out);
    var args: [@sizeOf(usize) + payload.len]u8 = undefined;
    @memcpy(args[0..@sizeOf(usize)], std.mem.asBytes(&address));
    @memcpy(args[@sizeOf(usize)..], payload);

    defer h.vt.waitThreadsEnd();
    try testing.expectEqual(@as(c_int, 0), spawnLua(h.vt,
        \\local args = ...
        \\local ffi = require "ffi"
        \\local out = ffi.cast("uint8_t*", ffi.cast("const uintptr_t*", args)[0])
        \\local payload = args:sub(ffi.sizeof("uintptr_t") + 1)
        \\out[0] = #payload
        \\ffi.copy(out + 1, payload, #payload)
    , &args));
    h.vt.waitThreadsEnd();

    try testing.expectEqual(@as(u8, payload.len), out[0]);
    try testing.expectEqualSlices(u8, payload, out[1..][0..payload.len]);
}

test "thread: many threads over several rounds" {
    const h = try Host.init();
    defer h.deinit();

    for (0..5) |_| {
        var out: [64]u32 = @splat(0);
        defer h.vt.waitThreadsEnd();
        for (0..out.len) |i| {
            const words = [_]usize{ @intFromPtr(&out), i };
            try testing.expectEqual(@as(c_int, 0), spawnLua(h.vt,
                \\local args = ...
                \\local ffi = require "ffi"
                \\local a = ffi.cast("const uintptr_t*", args)
                \\local i = tonumber(a[1])
                \\ffi.cast("uint32_t*", a[0])[i] = i + 1
            , std.mem.asBytes(&words)));
        }
        h.vt.waitThreadsEnd();
        for (out, 0..) |value, i| try testing.expectEqual(i + 1, value);
    }
}

test "thread: workers spawn threads while main is joining" {
    const h = try Host.init();
    defer h.deinit();

    const parents = 8;
    const children = 8;
    var out: [parents * children]u32 = @splat(0);
    defer h.vt.waitThreadsEnd();

    const code = prelude ++
        \\local grandchild = [=[
        \\  local args = ...
        \\  local ffi = require "ffi"
        \\  local a = ffi.cast("const uintptr_t*", args)
        \\  ffi.cast("uint32_t*", a[0])[tonumber(a[1])] = 1
        \\]=]
        \\local first, count = tonumber(a[1]), tonumber(a[2])
        \\for i = first, first + count - 1 do
        \\  local words = ffi.new("uintptr_t[2]", a[0], i)
        \\  local s = ffi.string(words, ffi.sizeof(words))
        \\  assert(vt.createThread(grandchild, #grandchild, "=grandchild", s, #s) == 0)
        \\end
    ;

    for (0..parents) |p| {
        const words = [_]usize{ @intFromPtr(&out), p * children, children };
        try testing.expectEqual(@as(c_int, 0), spawnLua(h.vt, code, std.mem.asBytes(&words)));
    }
    h.vt.waitThreadsEnd();

    for (out) |value| try testing.expectEqual(@as(u32, 1), value);
}

test "stress: many Lua threads push, Zig receives with wait" {
    const h = try Host.init();
    defer h.deinit();
    const vt = h.vt;

    const producers = 8;
    const count = 20_000 * stress_scale;

    const g = vt.newGroup();
    defer vt.deleteGroup(g);
    const ch = try newChannel(vt, 4, 1);
    defer vt.deleteChannel(ch);
    try testing.expect(vt.addGroupToChannel(ch, g));
    var chans = [_]?ChannelPtr{ch};

    const seen = try testing.allocator.alloc(u8, producers * count);
    defer testing.allocator.free(seen);
    @memset(seen, 0);

    // Declared last so it runs before deleteChannel
    defer vt.waitThreadsEnd();

    const code = prelude ++
        \\local ch = ffi.cast("SMT_Channel*", a[0])
        \\local id, count = tonumber(a[1]), tonumber(a[2])
        \\local msg = ffi.new("SMT_ByteSlice")
        \\local deadline = os.time() + 120
        \\for i = 0, count - 1 do
        \\  msg.len = id * count + i
        \\  while not vt.pushToChannel(ch, msg) do
        \\    if os.time() > deadline then return end
        \\    yield()
        \\  end
        \\end
    ;
    for (0..producers) |id| {
        const words = [_]usize{ @intFromPtr(ch), id, count };
        try testing.expectEqual(@as(c_int, 0), spawnLua(vt, code, std.mem.asBytes(&words)));
    }

    var received: usize = 0;
    var msg: ByteSlice = undefined;
    while (received < seen.len) {
        if (!vt.popInChannel(ch, &msg)) {
            const start = nowMs();
            // Generous limit: TSan is very slow on small CI runners
            const woke = vt.wait(g, &chans, 1, 60_000);
            const elapsed = nowMs() - start;
            // Report slow wakeups even when the test still passes
            if (!woke or elapsed > 5_000) {
                std.debug.print("slow wait: {d} ms, woke={}, received {d}/{d}\n", .{ elapsed, woke, received, seen.len });
            }
            try testing.expect(woke);
            continue;
        }
        try testing.expect(msg.len < seen.len);
        try testing.expectEqual(@as(u8, 0), seen[msg.len]);
        seen[msg.len] = 1;
        received += 1;
    }
}

test "thread: Lua worker receives with wait and replies" {
    const h = try Host.init();
    defer h.deinit();
    const vt = h.vt;

    const g_worker = vt.newGroup();
    defer vt.deleteGroup(g_worker);
    const g_main = vt.newGroup();
    defer vt.deleteGroup(g_main);
    const in = try newChannel(vt, 2, 1);
    defer vt.deleteChannel(in);
    const out = try newChannel(vt, 2, 1);
    defer vt.deleteChannel(out);
    try testing.expect(vt.addGroupToChannel(in, g_worker));
    try testing.expect(vt.addGroupToChannel(out, g_main));

    defer vt.waitThreadsEnd();

    const code = prelude ++
        \\local input = ffi.cast("SMT_Channel*", a[0])
        \\local output = ffi.cast("SMT_Channel*", a[1])
        \\local group = ffi.cast("SMT_Group*", a[2])
        \\local chans = ffi.new("SMT_Channel*[1]", input)
        \\local msg = ffi.new("SMT_ByteSlice")
        \\while true do
        \\  if vt.popInChannel(input, msg) then
        \\    if msg.len == 0 then break end
        \\    msg.len = msg.len * 2
        \\    assert(vt.pushToChannel(output, msg))
        \\  else
        \\    assert(vt.wait(group, chans, 1, 10000), "worker: wait timeout")
        \\  end
        \\end
    ;
    const words = [_]usize{ @intFromPtr(in), @intFromPtr(out), @intFromPtr(g_worker) };
    try testing.expectEqual(@as(c_int, 0), spawnLua(vt, code, std.mem.asBytes(&words)));

    var receiver: PingPong = .{ .vt = vt, .group = g_main, .in = out, .out = in };
    for (1..1001) |i| {
        try testing.expect(pushSlice(vt, in, num(i)));
        const reply = receiver.receive() orelse return error.NoReply;
        try testing.expectEqual(i * 2, reply);
    }
    try testing.expect(pushSlice(vt, in, num(0)));
}

test "lua: load, and a second load is rejected" {
    const h = try Host.init();
    defer h.deinit();
    try h.run(
        \\local ffi = require "ffi"
        \\local M = assert(luasmt.load(ffi.C))
        \\assert(M.vt and M.ByteSlice and M.Channel and M.Group)
        \\local again, err = luasmt.load(ffi.C)
        \\assert(again == nil and err == "The module loaded", tostring(err))
    );
}

test "lua: createChannelsArray is zero-indexed" {
    const h = try Host.init();
    defer h.deinit();
    try h.run(
        \\local ffi = require "ffi"
        \\local M = assert(luasmt.load(ffi.C))
        \\local a, b, c = M.newChannel(2, 1), M.newChannel(2, 1), M.newChannel(2, 1)
        \\local arr, n = M.createChannelsArray(a, b, c)
        \\assert(n == 3, "count")
        \\assert(ffi.sizeof(arr) == 3 * ffi.sizeof("void*"), "size")
        \\assert(arr[0] == a and arr[1] == b and arr[2] == c, "order")
        \\local _, zero = M.createChannelsArray()
        \\assert(zero == 0)
        \\a:delete(); b:delete(); c:delete()
    );
}

test "lua: alloc, push, wait, pop, free" {
    const h = try Host.init();
    defer h.deinit();
    try h.run(
        \\local ffi = require "ffi"
        \\local M = assert(luasmt.load(ffi.C))
        \\local g = M.newGroup()
        \\local ch = M.newChannel(2, 1)
        \\assert(ch:addGroup(g))
        \\local arr, n = M.createChannelsArray(ch)
        \\assert(not M.wait(g, arr, n, 0))
        \\
        \\local buf = M.alloc(5)
        \\ffi.copy(buf.ptr, "he\0lo", 5)
        \\assert(ch:push(buf))
        \\assert(M.wait(g, arr, n, 1000))
        \\
        \\local out = M.ByteSlice()
        \\assert(ch:pop(out))
        \\assert(ffi.string(out.ptr, out.len) == "he\0lo")
        \\M.free(out)
        \\assert(not ch:pop(out))
        \\ch:delete(); g:delete()
    );
}

test "lua: newThread with source, function, args and syntax error" {
    const h = try Host.init();
    defer h.deinit();
    try h.run(
        \\local ffi = require "ffi"
        \\local M = assert(luasmt.load(ffi.C))
        \\local out = ffi.new("int[2]")
        \\local address = ffi.new("uintptr_t[1]", ffi.cast("uintptr_t", out))
        \\local args = ffi.string(address, ffi.sizeof(address))
        \\
        \\assert(M.newThread([[
        \\  local args = ...
        \\  local ffi = require "ffi"
        \\  ffi.cast("int*", ffi.cast("const uintptr_t*", args)[0])[0] = 1
        \\]], args))
        \\
        \\local function worker(args)
        \\  local ffi = require "ffi"
        \\  ffi.cast("int*", ffi.cast("const uintptr_t*", args)[0])[1] = 2
        \\end
        \\assert(M.newThread(worker, args, "named"))
        \\
        \\assert(M.newThread(function(a) assert(a == "") end))
        \\local ok, err = M.newThread("syntax error (")
        \\assert(ok == nil and err == "SyntaxError", tostring(err))
        \\
        \\M.deinit()
        \\assert(out[0] == 1, "source worker")
        \\assert(out[1] == 2, "function worker")
    );
}

// ==========================================
// popWait
// ==========================================

/// Exposes C pointers to the main state as the global `ptrs`.
fn setPointers(h: Host, pointers: []const usize) void {
    const bytes = std.mem.sliceAsBytes(pointers);
    h.L.pushlstring(bytes.ptr, bytes.len);
    h.L.setfield(lua.LUA_GLOBALSINDEX, "ptrs");
}

test "popWait: queued message and timeout" {
    const h = try Host.init();
    defer h.deinit();
    try h.run(
        \\local ffi = require "ffi"
        \\local M = assert(luasmt.load(ffi.C))
        \\local g = M.newGroup()
        \\local ch = M.newChannel(2, 1)
        \\assert(ch:addGroup(g))
        \\local msg = M.ByteSlice()
        \\
        \\assert(ch:popWait(msg, g, 0, 0) == false, "zero timeout")
        \\assert(ch:popWait(msg, g, 0, 50) == false, "no spin")
        \\assert(ch:popWait(msg, g, 100, 50) == false, "spin then sleep")
        \\
        \\for _, spins in ipairs { 0, 100 } do
        \\  msg.len = 7
        \\  assert(ch:push(msg))
        \\  msg.len = 0
        \\  assert(ch:popWait(msg, g, spins, 50))
        \\  assert(msg.len == 7)
        \\end
        \\msg.len = 8
        \\assert(ch:push(msg))
        \\msg.len = 0
        \\assert(ch:popWait(msg, g), "default arguments")
        \\assert(msg.len == 8)
        \\ch:delete(); g:delete()
    );
}

test "popWait: woken by a push from another thread" {
    const h = try Host.init();
    defer h.deinit();
    const vt = h.vt;

    const g = vt.newGroup();
    defer vt.deleteGroup(g);
    const ch = try newChannel(vt, 2, 1);
    defer vt.deleteChannel(ch);
    try testing.expect(vt.addGroupToChannel(ch, g));
    setPointers(h, &.{ @intFromPtr(ch), @intFromPtr(g) });

    const start = nowMs();
    const t = try std.Thread.spawn(.{}, delayedPush, .{ vt, ch, 100 });
    defer t.join();

    try h.run(
        \\local ffi = require "ffi"
        \\local M = assert(luasmt.load(ffi.C))
        \\local a = ffi.cast("const uintptr_t*", ptrs)
        \\local ch = ffi.cast("SMT_Channel*", a[0])
        \\local g = ffi.cast("SMT_Group*", a[1])
        \\local msg = M.ByteSlice()
        \\assert(ch:popWait(msg, g, 0, 10000))
        \\assert(msg.len == 1)
    );
    // A lost wakeup would only return after the 10 s timeout
    try testing.expect(nowMs() - start < 5_000);
}

test "popWait: stress against a Lua producer, with and without spinning" {
    const h = try Host.init();
    defer h.deinit();
    const vt = h.vt;

    const count = 50_000 * stress_scale;

    const g = vt.newGroup();
    defer vt.deleteGroup(g);
    const ch = try newChannel(vt, 4, 1);
    defer vt.deleteChannel(ch);
    try testing.expect(vt.addGroupToChannel(ch, g));

    // Declared last so it runs before deleteChannel
    defer vt.waitThreadsEnd();

    const producer = prelude ++
        \\local ch = ffi.cast("SMT_Channel*", a[0])
        \\local msg = ffi.new("SMT_ByteSlice")
        \\local deadline = os.time() + 120
        \\for _, round in ipairs { 1, 2 } do
        \\  for i = 1, tonumber(a[1]) do
        \\    msg.len = i
        \\    while not vt.pushToChannel(ch, msg) do
        \\      if os.time() > deadline then return end
        \\      yield()
        \\    end
        \\  end
        \\end
    ;
    const words = [_]usize{ @intFromPtr(ch), count };
    try testing.expectEqual(@as(c_int, 0), spawnLua(vt, producer, std.mem.asBytes(&words)));

    setPointers(h, &.{ @intFromPtr(ch), @intFromPtr(g), count });
    try h.run(
        \\local ffi = require "ffi"
        \\local M = assert(luasmt.load(ffi.C))
        \\local a = ffi.cast("const uintptr_t*", ptrs)
        \\local ch = ffi.cast("SMT_Channel*", a[0])
        \\local g = ffi.cast("SMT_Group*", a[1])
        \\local count = tonumber(a[2])
        \\local msg = M.ByteSlice()
        \\for _, spins in ipairs { 0, 100 } do
        \\  for i = 1, count do
        \\    local start = os.time()
        \\    assert(ch:popWait(msg, g, spins, 10000), "timed out")
        \\    assert(os.time() - start < 9, "lost wakeup")
        \\    assert(msg.len == i, "wrong order")
        \\  end
        \\end
        \\assert(not ch:pop(msg), "extra message")
    );
}

test "thread: a finished worker closes its lua_State" {
    const h = try Host.init();
    defer h.deinit();

    var closed: u32 = 0;
    const address: usize = @intFromPtr(&closed);
    defer h.vt.waitThreadsEnd();

    // The finalizer only runs when the worker's state is closed
    try testing.expectEqual(@as(c_int, 0), spawnLua(h.vt,
        \\local args = ...
        \\local ffi = require "ffi"
        \\local flag = ffi.cast("uint32_t*", ffi.cast("const uintptr_t*", args)[0])
        \\_G.guard = ffi.gc(ffi.new("int[1]"), function() flag[0] = 1 end)
    , std.mem.asBytes(&address)));

    // No waitThreadsEnd yet: the worker must clean up by itself
    const deadline = nowMs() + 5_000;
    while (@atomicLoad(u32, &closed, .acquire) == 0 and nowMs() < deadline) sleepMs(1);
    try testing.expectEqual(@as(u32, 1), @atomicLoad(u32, &closed, .acquire));
}

// ==========================================
// pack / unpack
// ==========================================

test "lua: pack and unpack pointers" {
    const h = try Host.init();
    defer h.deinit();
    try h.run(
        \\local ffi = require "ffi"
        \\local M = assert(luasmt.load(ffi.C))
        \\local num, out = ffi.new("int[1]"), ffi.new("int[1]")
        \\local ch = M.newChannel(2, 1)
        \\
        \\local s = M.pack(num, ch)
        \\assert(#s == 2 * ffi.sizeof("uintptr_t"), "size")
        \\
        \\local t = M.unpack(s, "int*", "SMT_Channel*")
        \\assert(#t == 2, "count")
        \\assert(t[1] == num and t[2] == ch, "pointers")
        \\t[1][0] = 5
        \\assert(num[0] == 5, "same memory")
        \\
        \\-- The source may also be a raw pointer, s keeps the bytes alive
        \\local raw = M.unpack(ffi.cast("const uint8_t*", s), "int*", "SMT_Channel*")
        \\assert(raw[1] == num and raw[2] == ch, "from pointer")
        \\
        \\assert(M.pack() == "", "empty pack")
        \\assert(next(M.unpack("")) == nil, "empty unpack")
        \\
        \\-- Packed pointers are usable as thread arguments
        \\assert(M.newThread([[
        \\  local args = ...
        \\  local ffi = require "ffi"
        \\  local a = ffi.cast("const uintptr_t*", args)
        \\  local num, out = ffi.cast("int*", a[0]), ffi.cast("int*", a[1])
        \\  out[0] = num[0] * 2
        \\]], M.pack(num, out)))
        \\M.deinit()
        \\assert(out[0] == 10, "worker")
        \\ch:delete()
    );
}

// ==========================================
// smt_injectWhenNewthread
// ==========================================

fn injectGlobal(L: ?*lua.lua_State) callconv(.c) c_int {
    L.?.pushlstring("yes", 3);
    L.?.setfield(lua.LUA_GLOBALSINDEX, "injected");
    return 0;
}

fn injectFail(_: ?*lua.lua_State) callconv(.c) c_int {
    return 1;
}

test "inject: runs in every new state, null removes it" {
    const h = try Host.init();
    defer h.deinit();

    // The hook is process wide: always reset it for the other tests
    defer root.smt_injectWhenNewthread(null);

    var out: u32 = 0;
    const address: usize = @intFromPtr(&out);
    defer h.vt.waitThreadsEnd();

    const code =
        \\local args = ...
        \\local ffi = require "ffi"
        \\local out = ffi.cast("uint32_t*", ffi.cast("const uintptr_t*", args)[0])
        \\out[0] = injected == "yes" and 1 or 2
    ;

    root.smt_injectWhenNewthread(injectGlobal);
    try testing.expectEqual(@as(c_int, 0), spawnLua(h.vt, code, std.mem.asBytes(&address)));
    h.vt.waitThreadsEnd();
    try testing.expectEqual(@as(u32, 1), out);

    root.smt_injectWhenNewthread(null);
    try testing.expectEqual(@as(c_int, 0), spawnLua(h.vt, code, std.mem.asBytes(&address)));
    h.vt.waitThreadsEnd();
    try testing.expectEqual(@as(u32, 2), out);
}

test "inject: a failing hook aborts thread creation" {
    const h = try Host.init();
    defer h.deinit();
    defer root.smt_injectWhenNewthread(null);
    root.smt_injectWhenNewthread(injectFail);

    try testing.expectEqual(@as(c_int, 6), spawnLua(h.vt, "return", ""));
    try h.run(
        \\local ffi = require "ffi"
        \\local M = assert(luasmt.load(ffi.C))
        \\local ok, err = M.newThread("return")
        \\assert(ok == nil and err == "UserInjectFunctionError", tostring(err))
    );

    // Creation works again once the hook is removed
    root.smt_injectWhenNewthread(null);
    try testing.expectEqual(@as(c_int, 0), spawnLua(h.vt, "return", ""));
    h.vt.waitThreadsEnd();
}
