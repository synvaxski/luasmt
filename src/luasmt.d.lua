-- This Source Code Form is subject to the terms of the Mozilla Public
-- License, v. 2.0. If a copy of the MPL was not distributed with this
-- file, You can obtain one at https://mozilla.org/MPL/2.0/.
---@meta luasmt

---@class SMTByteSlice: ffi.cdata*
---@field ptr ffi.cdata*|integer[]
---@field len integer

---@class SMTGroup: ffi.cdata*
---@field delete fun(self: SMTGroup)

---@class SMTChannel: ffi.cdata*
---@field delete fun(self: SMTChannel)
---@field addGroup fun(self: SMTChannel, group: SMTGroup): boolean
---@field push fun(self: SMTChannel, data: SMTByteSlice): boolean
---@field pop fun(self: SMTChannel, output: SMTByteSlice): boolean
---@field popWait fun(self: SMTChannel, output: SMTByteSlice, group: SMTGroup, spins: integer?, timeout_ms: integer?): boolean

---@class SMTVTable
---@field createThread fun(fnbuf: string|ffi.cdata*, len: integer, name: string|ffi.cdata*, args_buf: string|ffi.cdata*, argslen: integer): integer
---@field waitThreadsEnd fun()
---@field newGroup fun(): SMTGroup?
---@field deleteGroup fun(g: SMTGroup?)
---@field newChannel fun(cap: integer, max_group: integer): SMTChannel?
---@field deleteChannel fun(channel: SMTChannel?)
---@field addGroupToChannel fun(channel: SMTChannel?, group: SMTGroup?): boolean
---@field pushToChannel fun(channel: SMTChannel?, data: SMTByteSlice|ffi.cdata*): boolean
---@field popInChannel fun(channel: SMTChannel?, output: SMTByteSlice[]|ffi.cdata*): boolean
---@field wait fun(group: SMTGroup?, channels: SMTChannel[]|ffi.cdata*, count: integer, timeout_ms: integer): boolean
---@field alloc fun(size: integer, out: SMTByteSlice|ffi.cdata*)
---@field free fun(slice: SMTByteSlice|ffi.cdata*)

---@alias SMTNewThreadCode "SyntaxError" | "ThreadQuotaExceeded" | "SystemResources" | "LockedMemoryLimitExceeded" | "Unexpected"

---@class SMTLibrary
---@field lib ffi.namespace*
---@field vt SMTVTable
---@field Group ffi.ctype*
---@field Channel ffi.ctype*
---@field ByteSlice ffi.ctype* | fun(ptr: ffi.cdata*?, len: integer?): SMTByteSlice
---@field newGroup fun(): SMTGroup
---Returns a NULL cdata on invalid capacity: check with `== nil`.
---@field newChannel fun(cap: integer, max_group: integer): SMTChannel
---@field wait fun(group: SMTGroup, channels_arr: SMTChannel[], count: integer, timeout_ms: integer?): boolean
---@field alloc fun(size: integer): SMTByteSlice
---@field free fun(data: SMTByteSlice)
---@field newThread fun(fnbuf: string|function, args: string?, name: string?): boolean?, SMTNewThreadCode?
---@field deinit fun()
---@field createChannelsArray fun(...: SMTChannel): SMTChannel[], integer
---Copies the addresses of the pointers into a string. It does not keep the objects alive.
---@field pack fun(...: ffi.cdata*): string
---Reads one pointer per type from `buf`. The number of types must not exceed the number packed.
---@field unpack fun(buf: string|ffi.cdata*, ...: string|ffi.ctype*): ffi.cdata*[]

---@class SMTModule
local M = {}

---@param lib string | ffi.namespace* | nil
---@return SMTLibrary? library
---@return string? err
function M.load(lib) end

return M