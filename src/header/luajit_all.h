#include "lua.h"
#include "lualib.h"

// Content lauxlib.h that we use(Cause lauxlib include stdio.h, loss of cross compile capability)
LUALIB_API int (luaL_loadbuffer) (lua_State *L, const char *buff, size_t sz,
                                  const char *name);
LUALIB_API lua_State *(luaL_newstate) (void);
