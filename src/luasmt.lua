-- This Source Code Form is subject to the terms of the Mozilla Public
-- License, v. 2.0. If a copy of the MPL was not distributed with this
-- file, You can obtain one at https://mozilla.org/MPL/2.0/.

assert(pcall(require, "jit"), "Incompatible version, requires LuaJIT")
local ffi = require "ffi"
local table_new = require "table.new"

---@language c
ffi.cdef[[
    typedef struct {
        uint8_t* ptr;
        size_t len;
    } SMT_ByteSlice;

    typedef struct SMT_Group SMT_Group;
    typedef struct SMT_Channel SMT_Channel;

    typedef struct {
        int  (*createThread)(const char *fnbuf, size_t len, const char *name,
        const char *args_buf, size_t argslen);

        void (*waitThreadsEnd)();
        SMT_Group* (*newGroup)();
        void (*deleteGroup)(SMT_Group* g);
        SMT_Channel* (*newChannel)(size_t cap, size_t max_group);
        void (*deleteChannel)(SMT_Channel* channel);

        bool (*addGroupToChannel)(SMT_Channel* channel, SMT_Group* group);
        bool (*pushToChannel)(SMT_Channel* channel, const SMT_ByteSlice* data);
        bool (*popInChannel)(SMT_Channel* channel, SMT_ByteSlice* output);
        bool (*wait)(SMT_Group* group, SMT_Channel** channels, size_t count, uint32_t timeout_ms);

        void (*alloc)(size_t size, SMT_ByteSlice* out);
        void (*free)(const SMT_ByteSlice* slice);
    } SMT_VTable;
    SMT_VTable luasmt_get();
]]

local yield
if ffi.os == "Windows" then
    ffi.cdef "int SwitchToThread(void);"
    yield = function() ffi.C.SwitchToThread() end
else
    ffi.cdef "int sched_yield(void);"
    yield = function() ffi.C.sched_yield() end
end

local function createChannelsArray(...)
    local len = select("#", ...)
    local ptr = ffi.new("SMT_Channel*[?]", len)
    for i = 0, len - 1 do
        ptr[i] = select(i + 1, ...)
    end
    return ptr, len
end

local int = ffi.typeof("int")
local NewThreadCode = {
    [0] = function()
        return true
    end,
    [1] = function()
        return nil, "SyntaxError"
    end,
    [2] = function ()
        return nil, "ThreadQuotaExceeded"
    end,
    [3] = function()
        return nil, "SystemResources"
    end,
    [4] = function()
        return nil, "LockedMemoryLimitExceeded"
    end,
    [5] = function()
        return nil, "Unexpected"
    end,
    [6] = function()
        return nil, "UserInjectFunctionError"
    end,
}

local function pack(...)
    local n = select("#", ...)
    local arr = ffi.new("uintptr_t[?]", n)
    for i = 1, n do
        arr[i-1] = ffi.cast("uintptr_t", (select(i, ...)))
    end
    return ffi.string(arr, ffi.sizeof(arr))
end

local function unpackPtrs(buf, ...)
    local ptr = ffi.cast("const uintptr_t*", buf)
    local n = select("#", ...)
    local t = table_new(n, 0)
    for i = 1, n do
        t[i] = ffi.cast((select(i, ...)), ptr[i-1])
    end
    return t
end

local loaded = false
local function load(lib)
    if loaded then return nil, "The module loaded" end
    if not lib or type(lib) == "string" then
        lib = ffi.load(lib or assert(package.searchpath("luasmt", package.cpath)))
    end
    local vt = lib.luasmt_get()
    
    local GroupMT = {
        __index = {
            delete = vt.deleteGroup
        }
    }
    local Group = ffi.metatype("SMT_Group", GroupMT)

    -- Pops a message, spinning `spins` times before sleeping on `group`.
    -- `group` must have been added to the channel.
    -- `timeout_ms` limits each sleep; returns false if one times out.
    local function popWait(channel, output, group, spins, timeout_ms)
        spins = spins or 100
        timeout_ms = timeout_ms or 0xFFFFFFFF
        local channels
        while true do
            if vt.popInChannel(channel, output) then return true end
            for _ = 1, spins do
                yield()
                if vt.popInChannel(channel, output) then return true end
            end
            channels = channels or ffi.new("SMT_Channel*[1]", channel)
            if not vt.wait(group, channels, 1, timeout_ms) then
                return vt.popInChannel(channel, output)
            end
        end
    end

    local ChannelMT = {
        __index = {
            delete = vt.deleteChannel,
            addGroup = vt.addGroupToChannel,
            push = vt.pushToChannel,
            pop = vt.popInChannel,
            popWait = popWait,
        }
    }
    local Channel = ffi.metatype("SMT_Channel", ChannelMT)

    local ByteSlice = ffi.typeof("SMT_ByteSlice")
    local function alloc(size)
        local out = ByteSlice()
        vt.alloc(size, out)
        return out
    end

    local function wait(group, channels_arr, count, timeout_ms)
        return vt.wait(group, channels_arr, count, timeout_ms or 0xFFFFFFFF)
    end

    local thread_idx = 1
    local function newThread(fnbuf, args, name)
        args = args or ""
        name = name or "worker#" .. tostring(thread_idx)
        if type(fnbuf) == "function" then
            fnbuf = string.dump(fnbuf)
        end

        thread_idx = thread_idx + 1
        return NewThreadCode[tonumber(vt.createThread(fnbuf, #fnbuf, name, args, #args))]()
    end
    loaded = true
    return {
        lib = lib, vt = vt,
        Group = Group, Channel = Channel, ByteSlice = ByteSlice,
        newGroup = vt.newGroup, newChannel = vt.newChannel,
        wait = wait, alloc = alloc, free = vt.free,
        newThread = newThread, deinit = vt.waitThreadsEnd,
        createChannelsArray = createChannelsArray,
        pack = pack, unpack = unpackPtrs,
    }
end

return {
    load = load,
}