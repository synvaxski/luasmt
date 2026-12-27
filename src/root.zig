// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// Channel's queue based on Vyukov Bounded MPMC Queue
const std = @import("std");
const lua = @import("luajit");
const LuaState = lua.lua_State;
const builtin = @import("builtin");

var debug_allocator: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
const global_allocator = switch (builtin.optimize) {
    .debug, .safe => debug_allocator.allocator(),
    .fast, .small => std.heap.smp_allocator,
};

var threads: std.ArrayList(std.Thread) = .empty;
var list_mutex: std.Io.Mutex = .init;

var th: std.Io.Threaded = undefined; // Don't use this for multithread
var is_initialized: bool = false;

var global_io: std.Io = undefined;

const max_align = @alignOf(std.c.max_align_t);
const c_alignment: std.mem.Alignment = .fromByteUnits(@alignOf(std.c.max_align_t));

inline fn panicOutMem() noreturn {
    @panic("Out Of Memory");
}

// This fn gen by AI
fn luaAlloc(ud: ?*anyopaque, ptr: ?*anyopaque, osize: usize, nsize: usize) callconv(.c) ?*anyopaque {
    const allocator: *std.mem.Allocator = @ptrCast(@alignCast(ud orelse return null));

    if (ptr == null) {
        if (nsize == 0) return null;
        const slice = allocator.alignedAlloc(u8, c_alignment, nsize) catch return null;
        return slice.ptr;
    }

    const old_ptr: [*]align(max_align) u8 = @ptrCast(@alignCast(ptr.?));
    const old_slice = old_ptr[0..osize];

    if (nsize == 0) {
        allocator.free(old_slice);
        return null;
    }

    const new_slice = allocator.realloc(old_slice, nsize) catch return null;
    return new_slice.ptr;
}

var inject_to_newthread: lua.lua_CFunction = null;
// For host
pub export fn smt_injectWhenNewthread(func: lua.lua_CFunction) callconv(.c) void {
    inject_to_newthread = func;
}

fn createThread(fnbuf: [*c]const u8, len: usize, name: [*c]const u8, args_buf: [*c]const u8, argslen: usize) callconv(.c) c_int {
    const funcbuf = fnbuf[0..len];

    const newlua = lua.lua_newstate(luaAlloc, @constCast(&global_allocator)) orelse panicOutMem();
    newlua.openlibs();

    if (inject_to_newthread) |func| {
        const status = func(newlua);
        newlua.settop(0);
        if (status != 0) {
            newlua.close();
            return 6;
        }
    }

    newlua.getfield(lua.LUA_GLOBALSINDEX, "debug");
    newlua.getfield(-1, "traceback");
    newlua.lua_remove(-2);
    const msg_handler = newlua.gettop();

    switch (newlua.loadbuffer(funcbuf.ptr, funcbuf.len, name)) {
        lua.LUA_OK => {},
        lua.LUA_ERRSYNTAX => {
            newlua.close();
            return 1;
        },
        lua.LUA_ERRMEM => panicOutMem(),
        else => unreachable,
    }

    newlua.pushlstring(args_buf, argslen);

    const thread = std.Thread.spawn(.{}, threadRun, .{ newlua, msg_handler }) catch |err| switch (err) {
        error.ThreadQuotaExceeded => {
            newlua.close();
            return 2;
        },
        error.SystemResources => {
            newlua.close();
            return 3;
        },
        error.LockedMemoryLimitExceeded => {
            newlua.close();
            return 4;
        },
        error.OutOfMemory => panicOutMem(),
        error.Unexpected => {
            newlua.close();
            return 5;
        },
    };
    list_mutex.lockUncancelable(global_io);
    defer list_mutex.unlock(global_io);
    threads.append(global_allocator, thread) catch panicOutMem();
    return 0;
}

fn waitThreadsEnd() callconv(.c) void {
    if (!is_initialized) return;

    while (true) {
        list_mutex.lockUncancelable(global_io);
        const next = threads.pop();
        list_mutex.unlock(global_io);
        const thread = next orelse break;
        thread.join();
    }
    threads.deinit(global_allocator);
    threads = .empty;
}

fn threadRun(luastate: *LuaState, msghandler: c_int) void {
    defer luastate.close();
    switch (luastate.pcall(1, 0, msghandler)) {
        lua.LUA_OK => return,
        lua.LUA_ERRRUN, lua.LUA_ERRERR => {
            var len: usize = undefined;
            const ptr = luastate.tolstring(-1, &len);
            if (ptr == null) std.debug.panic("SMT: Lua vm Unknown Error", .{});
            const msg = ptr[0..len];
            std.debug.panic("{s}\n", .{msg});
        },
        lua.LUA_ERRMEM => panicOutMem(),
        else => unreachable,
    }
}

pub export fn luaopen_luasmt(yourlua: *LuaState) callconv(.c) c_int {
    const code: []const u8 = @embedFile("luasmt.lua");
    if (!is_initialized) {
        th = .init(global_allocator, .{});
        global_io = th.io();
        is_initialized = true;
    }
    // Without this reference, luasmt_get was missing from the macOS test binary exports
    std.mem.doNotOptimizeAway(&luasmt_get);
    switch (yourlua.loadbuffer(code.ptr, code.len, "@luasmt.lua")) {
        lua.LUA_OK => {},
        lua.LUA_ERRSYNTAX => @panic("Syntax Error on luasmt.lua"),
        lua.LUA_ERRMEM => panicOutMem(),
        else => unreachable,
    }
    yourlua.call(0, 1);
    return 1;
}

const VTable = extern struct {
    createThread: *const @TypeOf(createThread),
    waitThreadsEnd: *const @TypeOf(waitThreadsEnd),
    newGroup: *const @TypeOf(SMT_Thread_NewGroup),
    deleteGroup: *const @TypeOf(SMT_Thread_DeleteGroup),
    newChannel: *const @TypeOf(SMT_Thread_NewChannel),
    deleteChannel: *const @TypeOf(SMT_Thread_DeleteChannel),
    addGroupToChannel: *const @TypeOf(SMT_Thread_ChannelAddGroup),
    pushToChannel: *const @TypeOf(SMT_Thread_PushToChannel),
    popInChannel: *const @TypeOf(SMT_Thread_PopInChannel),
    wait: *const @TypeOf(SMT_Thread_Wait),
    alloc: *const @TypeOf(SMT_Memory_Alloc),
    free: *const @TypeOf(SMT_Memory_Free),
};

pub export fn luasmt_get() callconv(.c) VTable {
    return .{
        .createThread = createThread,
        .waitThreadsEnd = waitThreadsEnd,
        .newGroup = SMT_Thread_NewGroup,
        .deleteGroup = SMT_Thread_DeleteGroup,
        .newChannel = SMT_Thread_NewChannel,
        .deleteChannel = SMT_Thread_DeleteChannel,
        .addGroupToChannel = SMT_Thread_ChannelAddGroup,
        .pushToChannel = SMT_Thread_PushToChannel,
        .popInChannel = SMT_Thread_PopInChannel,
        .wait = SMT_Thread_Wait,
        .alloc = SMT_Memory_Alloc,
        .free = SMT_Memory_Free,
    };
}

// ==========================================
// Group and channel
// ==========================================

const SMT_Group = extern struct {
    state_code: std.atomic.Value(u32) align(64) = .init(0),
    waiters_count: std.atomic.Value(u32) = .init(0),
    io: *std.Io,

    pub inline fn notify(self: *SMT_Group) void {
        _ = self.state_code.fetchAdd(1, .seq_cst);

        if (self.waiters_count.load(.seq_cst) > 0) {
            self.io.futexWake(u32, &self.state_code.raw, std.math.maxInt(u32));
        }
    }

    pub inline fn park(self: *SMT_Group, expected_state: u32, timeout: std.Io.Timeout) void {
        _ = self.waiters_count.fetchAdd(1, .seq_cst);
        defer _ = self.waiters_count.fetchSub(1, .monotonic);

        if (self.state_code.load(.seq_cst) != expected_state) return;

        if (timeout == .none) {
            self.io.futexWaitUncancelable(u32, &self.state_code.raw, expected_state);
        } else {
            self.io.futexWaitTimeout(u32, &self.state_code.raw, expected_state, timeout) catch {};
        }
    }
};

fn SMT_Thread_NewGroup() callconv(.c) *SMT_Group {
    const g = global_allocator.create(SMT_Group) catch @panic("Out of memory");
    g.* = .{ .io = &global_io };
    return g;
}
fn SMT_Thread_DeleteGroup(g: ?*SMT_Group) callconv(.c) void {
    if (g == null) return;
    global_allocator.destroy(g.?);
}

const SMT_Channel = extern struct {
    enqueue: std.atomic.Value(usize) align(64) = .init(0),
    dequeue: std.atomic.Value(usize) align(64) = .init(0),

    mask: usize,

    slots: [*]Slot,
    capacity: usize,

    groups: [*]?*SMT_Group,
    groups_len: std.atomic.Value(usize) = .init(0),
    max_groups: usize,

    const Slot = struct {
        sequence: std.atomic.Value(usize),
        data: SMT_ByteSlice,
    };

    pub fn init(allocator: std.mem.Allocator, capacity: usize, max_groups: usize) error{OutOfMemory}!?*SMT_Channel {
        const cap = std.math.ceilPowerOfTwo(usize, @max(capacity, 2)) catch return null;
        const grp_cap = @max(max_groups, 1);

        const res = try allocator.create(SMT_Channel);
        errdefer allocator.destroy(res);

        const groups = try allocator.alloc(?*SMT_Group, grp_cap);
        errdefer allocator.free(groups);
        @memset(groups, null);

        const slots = try allocator.alloc(Slot, cap);
        errdefer allocator.free(slots);
        for (slots, 0..) |*slot, i| {
            slot.* = .{
                .sequence = .init(i),
                .data = .{ .ptr = null, .len = 0 },
            };
        }

        res.* = .{
            .mask = cap - 1,

            .slots = slots.ptr,
            .capacity = cap,

            .groups = groups.ptr,
            .max_groups = grp_cap,
        };
        return res;
    }

    pub fn push(self: *SMT_Channel, data: SMT_ByteSlice) bool {
        var pos = self.enqueue.load(.monotonic);
        while (true) {
            const slot = &self.slots[pos & self.mask];
            const seq = slot.sequence.load(.acquire);
            const dif: isize = @as(isize, @bitCast(seq)) -% @as(isize, @bitCast(pos));

            if (dif == 0) {
                if (self.enqueue.cmpxchgWeak(pos, pos +% 1, .monotonic, .monotonic)) |now_enqueue| {
                    pos = now_enqueue;
                    continue;
                }
                slot.data = data;
                slot.sequence.store(pos +% 1, .release);

                const group_count = self.groups_len.load(.acquire);
                for (self.groups[0..group_count]) |groupable| {
                    if (groupable) |g| g.notify();
                }
                return true;
            } else if (dif < 0) {
                return false;
            } else {
                pos = self.enqueue.load(.monotonic);
            }
        }
    }

    pub fn pop(self: *SMT_Channel, out: *SMT_ByteSlice) bool {
        var pos = self.dequeue.load(.monotonic);
        while (true) {
            const slot = &self.slots[pos & self.mask];
            const seq = slot.sequence.load(.acquire);
            const dif = @as(isize, @bitCast(seq)) -% @as(isize, @bitCast(pos +% 1));

            if (dif == 0) {
                if (self.dequeue.cmpxchgWeak(pos, pos +% 1, .monotonic, .monotonic)) |now_dequeue| {
                    pos = now_dequeue;
                    continue;
                }
                out.* = slot.data;
                slot.sequence.store(pos +% self.capacity, .release); // In original document, they use pos + mask + 1 but here we have cap so we use + cap
                return true;
            } else if (dif < 0) {
                return false;
            } else {
                pos = self.dequeue.load(.monotonic);
            }
        }
    }
    // Note: You have to call only before push/pop
    pub fn addGroup(self: *SMT_Channel, group: *SMT_Group) bool {
        var idx = self.groups_len.load(.monotonic);
        while (true) {
            if (idx >= self.max_groups) return false;
            if (self.groups_len.cmpxchgWeak(idx, idx + 1, .monotonic, .monotonic)) |now_idx| {
                idx = now_idx;
                continue;
            }
            break;
        }
        self.groups[idx] = group;
        return true;
    }

    pub inline fn isEmpty(self: *const SMT_Channel) bool {
        const pos = self.dequeue.load(.monotonic);
        const slot = &self.slots[pos & self.mask];
        const seq = slot.sequence.load(.acquire);
        return (@as(isize, @bitCast(seq)) -% @as(isize, @bitCast(pos +% 1))) < 0;
    }

    pub fn deinit(self: *SMT_Channel, allocator: std.mem.Allocator) void {
        allocator.free(self.slots[0..self.capacity]);
        allocator.free(self.groups[0..self.max_groups]);
        allocator.destroy(self);
    }
};

fn SMT_Thread_NewChannel(cap: usize, max_group: usize) callconv(.c) ?*SMT_Channel {
    return SMT_Channel.init(global_allocator, cap, max_group) catch @panic("OutOfMemory");
}
fn SMT_Thread_DeleteChannel(channel: ?*SMT_Channel) callconv(.c) void {
    const ch = channel orelse return;
    var item: SMT_ByteSlice = undefined;
    while (ch.pop(&item)) freeAligned(item.toSlice());
    ch.deinit(global_allocator);
}

fn SMT_Thread_ChannelAddGroup(channel: ?*SMT_Channel, group: ?*SMT_Group) callconv(.c) bool {
    if (channel == null or group == null) return false;
    return channel.?.addGroup(group.?);
}

fn SMT_Thread_PushToChannel(channel: ?*SMT_Channel, data: *const SMT_ByteSlice) callconv(.c) bool {
    const ch = channel orelse return false;
    return ch.push(data.*);
}

fn SMT_Thread_PopInChannel(channel: ?*SMT_Channel, output: ?*SMT_ByteSlice) callconv(.c) bool {
    if (channel) |ch| if (output) |out| {
        return ch.pop(out);
    };
    return false;
}

fn SMT_Thread_Wait(group: ?*SMT_Group, chans: [*c]?*SMT_Channel, count: usize, timeout_ms: u32) callconv(.c) bool {
    if (chans == null or count == 0 or group == null) return false;

    const channels = chans[0..count];
    const grp = group.?;

    const has_timeout = (timeout_ms != std.math.maxInt(u32) and timeout_ms > 0);
    const deadline: ?std.Io.Timestamp = if (has_timeout)
        std.Io.Timestamp.now(grp.io.*, .awake).addDuration(.fromMilliseconds(timeout_ms))
    else
        null;

    const wait_timeout: std.Io.Timeout = if (deadline) |d| .{
        .deadline = .{ .raw = d, .clock = .awake },
    } else .none;

    while (true) {
        const expected_state = grp.state_code.load(.acquire);
        for (channels) |maybe_ch| {
            if (maybe_ch) |ch| {
                if (!ch.isEmpty()) return true;
            }
        }
        if (timeout_ms == 0) return false;

        if (deadline) |d| {
            if (std.Io.Timestamp.now(grp.io.*, .awake).nanoseconds >= d.nanoseconds) {
                return false;
            }
        }

        grp.park(expected_state, wait_timeout);
    }
}

// ==========================================
// SMT_ByteSlice and memory allocator
// ==========================================

/// Buffers returned by Lua / SMT_Memory_Alloc are allocated with c_alignment,
/// so they must be freed with the same alignment AND the same length.
fn freeAligned(slice: []const u8) void {
    if (slice.len == 0) return;
    global_allocator.rawFree(@constCast(slice), c_alignment, @returnAddress());
}

pub const SMT_ByteSlice = extern struct {
    ptr: ?[*]const u8,
    len: usize,

    pub fn get(slice: []const u8) SMT_ByteSlice {
        return .{
            .ptr = slice.ptr,
            .len = slice.len,
        };
    }
    pub fn toSlice(self: SMT_ByteSlice) []const u8 {
        if (self.ptr) |ptr| {
            return ptr[0..self.len];
        } else {
            return "";
        }
    }
};

fn SMT_Memory_Alloc(size: usize, out: *SMT_ByteSlice) callconv(.c) void {
    if (size == 0) {
        out.* = .{ .ptr = null, .len = 0 };
        return;
    }
    const slice = global_allocator.alignedAlloc(u8, c_alignment, size) catch @panic("Out of memory");
    out.* = SMT_ByteSlice.get(slice);
}

fn SMT_Memory_Free(slice: *const SMT_ByteSlice) callconv(.c) void {
    freeAligned(slice.toSlice());
}
