// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// For c or c++ only
#include <lua.h>
#include <stdint.h>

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

int luaopen_luasmt(lua_State *L);
void smt_injectWhenNewthread(lua_CFunction func);