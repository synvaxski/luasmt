# LuaSMT
**Simple MultiThreading for LuaJIT**, written in Zig.
- One OS thread per lua_State, so Lua code runs in parallel.
- Bounded lock-free MPMC channels (based on Vyukov's queue).
- Groups put a thread to sleep until one of its channels has data.
- Used from Lua through the LuaJIT FFI.
️*API may change before 1.0*
## Requirements
- Zig Compiler(0.17.1 recommended) for build
- LuaJIT v2.1

## Build
| Platform | Static | Dynamic | Status |
| :--- | :--- | :--- | :--- |
| **Linux** | ✅ Supported | ✅ Supported | ✅ Tested |
| **Windows** | ✅ Supported | ✅ Supported | ⚠️ Untested (Compiles) |
| **macOS** | ✅ Supported | ✅ Supported | ⚠️ Untested (Compiles) |
| **Android** | ✅ Supported | ⚠️ Requires NDK | ⚠️ Untested (Compiles) |
| **iOS** | ✅ Supported | 🚫 NaH | ⚠️ Untested (Compiles) |
| **BSD** | ✅ Supported | ✅ Supported | ⚠️ Untested (Compiles) |
| **WASM** | ❌ Unsupported | ❌ Still Unsupported | ❌ I said unsupported |

- Build for your platform: `zig build -Doptimize=fast`

## Quick start
- Example:
```lua
local luasmt = require "luasmt"
local mtlib = assert(luasmt.load())

assert(mtlib.newThread(function()
    print("Hello from another thread")
end))
mtlib.deinit() -- wait for all threads
```
## Channels
A worker is a separate Lua state. It shares no variables with the main thread, so it has to load the library itself and receive its channels through `args`.

```lua
local luasmt = require "luasmt"
local mtlib = assert(luasmt.load())
local ffi = require "ffi"

local ch = mtlib.newChannel(16, 1) -- capacity, maximum number of groups
local group = mtlib.newGroup()
assert(ch:addGroup(group))       -- before the first push or pop

assert(mtlib.newThread(function(args)
    local ffi = require "ffi"
    local luasmt = require "luasmt"
    local mtlib = assert(luasmt.load())

    local ptrs = mtlib.unpack(args, "SMT_Channel*", "SMT_Group*")
    local ch, group = ptrs[1], ptrs[2]

    local msg = mtlib.ByteSlice()
    while true do
        ch:popWait(msg, group)
        if msg.len == 0 then break end -- our stop message
        print("received: " .. ffi.string(msg.ptr, msg.len))
        mtlib.free(msg)
    end
end, mtlib.pack(ch, group))) -- pointers travel as a string

local function send(text)
    local buf = mtlib.alloc(#text)
    ffi.copy(buf.ptr, text, #text)
    while not ch:push(buf) do end -- false means the channel is full
end

send("one")
send("two")
send("") -- stop

mtlib.deinit()
ch:delete()
group:delete()
```

## API
 
### Module
 
| Function | Description |
|---|---|
| `require("luasmt").load(path?)` | Loads the library, once per Lua state. `path` defaults to the file found on `package.cpath`. Returns the library, or `nil, err`. |
 
### Threads
 
| Function | Description |
|---|---|
| `lib.newThread(code, args?, name?)` | Starts a thread. `code` is a function or a string of Lua source; `args` is a string, received as `...`. Returns `true`, or `nil, err`. |
| `lib.deinit()` | Waits for all threads to finish. |
 
### Channels and groups
 
| Function | Description |
|---|---|
| `lib.newChannel(capacity, max_groups)` | Creates a channel. Capacity is rounded up to a power of two (at least 2). |
| `ch:addGroup(group)` | Wakes `group` on every push. Returns `false` if the channel has no free group slot. |
| `ch:push(slice)` | Returns `false` if the channel is full. |
| `ch:pop(out)` | Returns `false` if the channel is empty. |
| `ch:popWait(out, group, spins?, timeout_ms?)` | Tries `spins` times (default 100), then sleeps. `timeout_ms` limits each sleep; returns `false` if it expires with no data. |
| `ch:delete()` | Deletes the channel and frees the messages still in it. |
| `lib.newGroup()` | Creates a group. |
| `lib.createChannelsArray(...)` | Builds a channel array for `lib.wait`. Returns `array, count`. |
| `lib.wait(group, channels, count, timeout_ms?)` | Sleeps until one of the channels has data. Returns `false` on timeout. `0` only checks. |
| `group:delete()` | Deletes the group. |
 
### Memory
 
| Function | Description |
|---|---|
| `lib.alloc(size)` | Returns a new `ByteSlice` (`ptr`, `len`). |
| `lib.free(slice)` | Frees a buffer returned by `alloc`. |
| `lib.ByteSlice()` | Creates an empty `ByteSlice` to receive into. |

### Pointers
 
| Function | Description |
|---|---|
| `lib.pack(...)` | Copies the addresses of cdata pointers into a string, e.g. for thread arguments. |
| `lib.unpack(buf, ...)` | Reads one pointer per type name from `buf`. Returns a table. |

## Rules
 
Breaking these can crash the whole process.
 
- **An uncaught Lua error in a worker stops the program.** Use `pcall` if you want to handle it.
- **Worker functions cannot use upvalues.** Pass data through `args`.
- **Add groups to a channel before the first `push` or `pop`.**
- **Only send buffers returned by `alloc`.** After a successful `push` the buffer belongs to the receiver, who must `free` it. If `push` fails, it is still yours.
- **Call `deinit` from the main thread**, before the program exits.
- **Delete channels and groups only after no thread uses them.**
- **`pack` does not keep objects alive**, and `unpack` must not ask for more pointers than were packed.

## Benchmark
```sh
zig build -Doptimize=fast
luajit ./benchmark/bench.lua
```

Measured on the author's machine (CPU: Intel core i5 8250U):
| Test | Result |
|---|---|
| push + pop, 1 thread | ~22 ns |
| alloc + free | ~50–70 ns |
| 1 producer / 8 consumers, sleeping | ~4.7 M messages/s |
| Ping-pong round trip, sleeping | ~1.1 µs |
| `newThread` | ~80–95 µs |