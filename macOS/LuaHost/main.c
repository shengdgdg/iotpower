#include <errno.h>
#include <stdio.h>
#include <time.h>

#include "lauxlib.h"
#include "lua.h"
#include "lualib.h"

static int monotonic(lua_State *state) {
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) {
        return luaL_error(state, "monotonic clock unavailable");
    }
    lua_pushnumber(state, now.tv_sec * 1000.0 + now.tv_nsec / 1000000.0);
    return 1;
}

static int sleep_ms(lua_State *state) {
    double milliseconds = luaL_checknumber(state, 1);
    if (!(milliseconds >= 0 && milliseconds <= 1000)) {
        return luaL_argerror(state, 1, "expected 0 to 1000 milliseconds");
    }
    struct timespec remaining = { .tv_sec = 0, .tv_nsec = (long)(milliseconds * 1000000.0) };
    if (remaining.tv_nsec == 1000000000L) {
        remaining.tv_sec = 1;
        remaining.tv_nsec = 0;
    }
    while (nanosleep(&remaining, &remaining) != 0) {
        if (errno != EINTR) return luaL_error(state, "timer failed");
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 8 && argc != 9) {
        fputs("usage: IOTPowerLua bootstrap scheduler source scriptDir sharedModules replay initialChunkName\n", stderr);
        return 64;
    }
    setvbuf(stdout, NULL, _IOLBF, 0);
    lua_State *state = luaL_newstate();
    if (!state) return 1;
    luaL_openlibs(state);
    lua_register(state, "_iotMonotonic", monotonic);
    lua_register(state, "_iotSleep", sleep_ms);

    lua_createtable(state, argc - 2, 0);
    for (int i = 2; i < argc; i++) {
        lua_pushstring(state, argv[i]);
        lua_rawseti(state, -2, i - 1);
    }
    lua_setglobal(state, "arg");

    int code = luaL_loadfilex(state, argv[1], "t");
    if (code == LUA_OK) code = lua_pcall(state, 0, 0, 0);
    if (code != LUA_OK) fprintf(stderr, "%s\n", lua_tostring(state, -1));
    lua_close(state);
    return code == LUA_OK ? 0 : 1;
}
