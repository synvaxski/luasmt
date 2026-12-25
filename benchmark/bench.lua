-- This Source Code Form is subject to the terms of the Mozilla Public
-- License, v. 2.0. If a copy of the MPL was not distributed with this
-- file, You can obtain one at https://mozilla.org/MPL/2.0/.

---@diagnostic disable: undefined-field, need-check-nil, assign-type-mismatch
-- Generate by Claude
-- Benchmarks for luasmt.
-- Usage: luajit bench.lua [path/to/libluasmt.so]
-- Env:   BENCH_SCALE (default 1), BENCH_REPEAT (default 3), BENCH_SPINS (default 100)

local ffi = require "ffi"
local arch_map = { x64 = "x86_64", arm64 = "aarch64" }
local os_map   = { Windows = "windows", OSX = "macos", Linux = "linux", BSD = "freebsd" }

local arch = arch_map[jit.arch] or jit.arch
local os_name = os_map[jit.os] or jit.os:lower()
local abi = (os_name == "linux" or os_name == "windows") and "gnu" or "none"
local ext = (jit.os == "Windows") and "dll" or "so"

package.cpath = string.format("./zig-out/%s-%s-%s/?.%s;", arch, os_name, abi,ext) .. package.cpath

local M = require "luasmt"

local LIBPATH = arg[1] or assert(package.searchpath("luasmt", package.cpath))
local SCALE = tonumber(os.getenv("BENCH_SCALE")) or 1
local REPEAT = tonumber(os.getenv("BENCH_REPEAT")) or 3
local SPINS = tonumber(os.getenv("BENCH_SPINS")) or 100

local lib = assert(M.load(LIBPATH))

-- ---------------------------------------------------------------------------
-- Code shared by the main state and the workers
-- ---------------------------------------------------------------------------

local YIELD_SRC = [==[
local ffi = require "ffi"
if ffi.os == "Windows" then
    ffi.cdef "int SwitchToThread(void);"
    return function() ffi.C.SwitchToThread() end
end
ffi.cdef "int sched_yield(void);"
return function() ffi.C.sched_yield() end
]==]

---@type function
local yield = assert(loadstring(YIELD_SRC))()

local WORKER_COMMON = [==[
local args = ...
local ffi = require "ffi"
local M = require "luasmt"
local lib = assert(M.load(libpath))

local a = ffi.cast("const uintptr_t*", args)
local function channel(i) return ffi.cast("SMT_Channel*", a[i]) end
local function group(i) return ffi.cast("SMT_Group*", a[i]) end
local function int(i) return tonumber(a[i]) end

local msg = lib.ByteSlice()

local function send(ch, value)
    msg.len = value
    while not ch:push(msg) do yield() end
end

local function recv(ch)
    while not ch:pop(msg) do yield() end
    return tonumber(msg.len)
end

-- BENCH_SPINS=0 sleeps immediately
local function recv_wait(ch, g)
    while not ch:popWait(msg, g, SPINS, 1000) do end
    return tonumber(msg.len)
end

-- Control channels are always the first two arguments
local ready, start = channel(0), channel(1)
send(ready, 1)
recv(start)
]==]


local function spawn(body, ...)
    local header = string.format(
        "package.path, package.cpath = %q, %q\nlocal libpath = %s\nlocal SPINS = %d\nlocal yield = (function()\n",
        package.path, package.cpath,
        LIBPATH and string.format("%q", LIBPATH) or "nil",
        SPINS)
    local code = header .. YIELD_SRC .. "end)()\n" .. WORKER_COMMON .. body

    local n = select("#", ...)
    local words = ffi.new("uintptr_t[?]", n)
    for i = 1, n do
        words[i - 1] = ffi.cast("uintptr_t", (select(i, ...)))
    end
    assert(lib.newThread(code, ffi.string(words, ffi.sizeof(words))))
end

local msg = lib.ByteSlice()

local function send(ch, value)
    msg.len = value
    while not ch:push(msg) do yield() end
end

local function recv(ch)
    while not ch:pop(msg) do yield() end
    return tonumber(msg.len)
end

-- BENCH_SPINS=0 sleeps immediately
local function recv_wait(ch, g)
    while not ch:popWait(msg, g, SPINS, 1000) do end
    return tonumber(msg.len)
end

-- ---------------------------------------------------------------------------
-- Timing
-- ---------------------------------------------------------------------------

local now
if ffi.os == "Windows" then
    ffi.cdef [[
        int QueryPerformanceCounter(int64_t* count);
        int QueryPerformanceFrequency(int64_t* frequency);
    ]]
    local value = ffi.new("int64_t[1]")
    ffi.C.QueryPerformanceFrequency(value)
    local frequency = tonumber(value[0])
    now = function()
        ffi.C.QueryPerformanceCounter(value)
        return tonumber(value[0]) / frequency
    end
else
    ffi.cdef [[
        typedef struct { long tv_sec; long tv_nsec; } bench_timespec;
        int clock_gettime(int clock_id, bench_timespec* ts);
    ]]
    local CLOCK_MONOTONIC = (ffi.os == "OSX") and 6 or 1
    local ts = ffi.new("bench_timespec")
    now = function()
        ffi.C.clock_gettime(CLOCK_MONOTONIC, ts)
        return tonumber(ts.tv_sec) + tonumber(ts.tv_nsec) * 1e-9
    end
end

local function median(fn)
    local samples = {}
    for i = 1, REPEAT do
        samples[i] = fn()
    end
    table.sort(samples)
    return samples[math.ceil(#samples / 2)]
end

local function report(name, ops, seconds)
    print(string.format("%-38s %10.3f M ops/s %12.1f ns/op",
        name, ops / seconds / 1e6, seconds / ops * 1e9))
    io.stdout:flush()
end

local function new_control()
    return {
        ready = lib.newChannel(64, 1),
        start = lib.newChannel(64, 1),
        pdone = lib.newChannel(64, 1),
        cdone = lib.newChannel(64, 1),
    }
end

local function delete_control(ctl)
    ctl.ready:delete()
    ctl.start:delete()
    ctl.pdone:delete()
    ctl.cdone:delete()
end

-- Waits until every worker is loaded, then releases them all at once
local function release(ctl, workers)
    for _ = 1, workers do recv(ctl.ready) end
    local t0 = now()
    for _ = 1, workers do send(ctl.start, 1) end
    return t0
end

-- ---------------------------------------------------------------------------
-- Single thread baselines
-- ---------------------------------------------------------------------------

local function bench_push_pop()
    local count = 2000000 * SCALE
    local ch = lib.newChannel(1024, 1)
    local seconds = median(function()
        local t0 = now()
        for i = 1, count do
            msg.len = i
            ch:push(msg)
            ch:pop(msg)
        end
        return now() - t0
    end)
    ch:delete()
    report("push + pop, 1 thread", count, seconds)
end

local function bench_alloc_free(size)
    local count = 500000 * SCALE
    local seconds = median(function()
        local t0 = now()
        for _ = 1, count do
            lib.free(
                lib.alloc(size)
            )
        end
        return now() - t0
    end)
    report("alloc + free, " .. size .. " bytes", count, seconds)
end

-- ---------------------------------------------------------------------------
-- Throughput
-- ---------------------------------------------------------------------------

local PRODUCER = [==[
local data, pdone, count = channel(2), channel(3), int(4)
for i = 1, count do send(data, i) end
send(pdone, 1)
]==]

-- A message with len == 0 stops the consumer
local CONSUMER = [==[
local data, cdone, g, blocking = channel(2), channel(3), group(4), int(5) == 1
local received = 0
while true do
    local value
    if blocking then
        value = recv_wait(data, g)
    else
        value = recv(data)
    end
    if value == 0 then break end
    received = received + 1
end
send(cdone, received)
]==]

local function run_throughput(producers, consumers, capacity, per_producer, blocking)
    local ctl = new_control()
    local data = lib.newChannel(capacity, 1)
    local g = lib.newGroup()
    if blocking then
        assert(data:addGroup(g))
    end

    for _ = 1, consumers do
        spawn(CONSUMER, ctl.ready, ctl.start, data, ctl.cdone, g, blocking and 1 or 0)
    end
    for _ = 1, producers do
        spawn(PRODUCER, ctl.ready, ctl.start, data, ctl.pdone, per_producer)
    end

    local t0 = release(ctl, producers + consumers)
    for _ = 1, producers do recv(ctl.pdone) end
    for _ = 1, consumers do send(data, 0) end

    local received = 0
    for _ = 1, consumers do received = received + recv(ctl.cdone) end
    local seconds = now() - t0

    lib.deinit()
    data:delete()
    g:delete()
    delete_control(ctl)

    assert(received == producers * per_producer, "lost or duplicated messages")
    return seconds
end

local function bench_throughput(producers, consumers, capacity, blocking)
    local per_producer = math.floor(400000 * SCALE / producers)
    local seconds = median(function()
        return run_throughput(producers, consumers, capacity, per_producer, blocking)
    end)
    local name = string.format("%dP/%dC cap %d %s",
        producers, consumers, capacity, blocking and "wait" or "spin")
    report(name, producers * per_producer, seconds)
end

-- ---------------------------------------------------------------------------
-- Latency
-- ---------------------------------------------------------------------------

local ECHO = [==[
local ping, pong, g = channel(2), channel(3), group(4)
local rounds, blocking = int(5), int(6) == 1
for _ = 1, rounds do
    local value
    if blocking then
        value = recv_wait(ping, g)
    else
        value = recv(ping)
    end
    send(pong, value)
end
]==]

local function run_ping_pong(rounds, blocking)
    local ctl = new_control()
    local ping, pong = lib.newChannel(2, 1), lib.newChannel(2, 1)
    local g_echo, g_main = lib.newGroup(), lib.newGroup()
    if blocking then
        assert(ping:addGroup(g_echo))
        assert(pong:addGroup(g_main))
    end

    spawn(ECHO, ctl.ready, ctl.start, ping, pong, g_echo, rounds, blocking and 1 or 0)

    local t0 = release(ctl, 1)
    for i = 1, rounds do
        send(ping, i)
        if blocking then
            recv_wait(pong, g_main)
        else
            recv(pong)
        end
    end
    local seconds = now() - t0

    lib.deinit()
    ping:delete()
    pong:delete()
    g_echo:delete()
    g_main:delete()
    delete_control(ctl)
    return seconds
end

local function bench_ping_pong(blocking)
    local rounds = 50000 * SCALE
    local seconds = median(function()
        return run_ping_pong(rounds, blocking)
    end)
    report("ping-pong round trip, " .. (blocking and "wait" or "spin"), rounds, seconds)
end

-- ---------------------------------------------------------------------------
-- Thread creation
-- ---------------------------------------------------------------------------

local function bench_threads(count)
    local create, join = {}, {}
    for i = 1, REPEAT do
        local t0 = now()
        for _ = 1, count do
            assert(lib.newThread("return"))
        end
        local t1 = now()
        lib.deinit()
        create[i], join[i] = t1 - t0, now() - t1
    end
    table.sort(create)
    table.sort(join)
    local mid = math.ceil(REPEAT / 2)
    report("newThread (new lua_State + spawn)", count, create[mid])
    report("deinit (join + close), per thread", count, join[mid])
end

-- ---------------------------------------------------------------------------

print(string.format("scale=%g repeat=%d spins=%d (median)", SCALE, REPEAT, SPINS))

print("\n-- baseline")
bench_push_pop()
bench_alloc_free(64)
bench_alloc_free(4096)

print("\n-- throughput")
for _, blocking in ipairs { false, true } do
    bench_throughput(1, 1, 1024, blocking)
    bench_throughput(4, 4, 2, blocking)
    bench_throughput(4, 4, 1024, blocking)
    bench_throughput(8, 1, 1024, blocking)
    bench_throughput(1, 8, 1024, blocking)
end

print("\n-- latency")
bench_ping_pong(false)
bench_ping_pong(true)

print("\n-- threads")
bench_threads(100)