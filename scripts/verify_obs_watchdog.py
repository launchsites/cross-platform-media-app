#!/usr/bin/env python3
"""Run native-policy Lua state tests with an installed compatible Lua runtime.

This is a policy/ABI-free fixture, not proof that OBS's bundled LuaJIT or capture
hardware works. A missing Lua library returns77 rather than fabricating success.
"""
import ctypes
import ctypes.util
import json
from pathlib import Path
import sys

root = Path(__file__).resolve().parents[1]
library = next((ctypes.util.find_library(name) for name in ('lua5.4', 'lua5.3') if ctypes.util.find_library(name)), None)
if library is None:
    print('Lua shared library unavailable; OBS watchdog policy tests were not run.', file=sys.stderr)
    raise SystemExit(77)
lua = ctypes.CDLL(library)
lua.luaL_newstate.restype = ctypes.c_void_p
lua.luaL_openlibs.argtypes = [ctypes.c_void_p]
lua.luaL_loadstring.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
lua.luaL_loadstring.restype = ctypes.c_int
lua.lua_pcallk.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_longlong, ctypes.c_void_p]
lua.lua_pcallk.restype = ctypes.c_int
lua.lua_tolstring.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_size_t)]
lua.lua_tolstring.restype = ctypes.c_char_p
lua.lua_close.argtypes = [ctypes.c_void_p]
state = lua.luaL_newstate()
if not state:
    raise RuntimeError('Lua state allocation failed')
try:
    lua.luaL_openlibs(state)
    # JSON's quoted ASCII path syntax is valid for these simple Lua paths. Avoid
    # shell evaluation and use forward slashes for Windows developer paths.
    policy = str(root / 'scripts/windows-segment-watchdog.lua').replace('\\', '/')
    fixture = str(root / 'engines/windows/test/watchdog_fixture.lua').replace('\\', '/')
    if any(ord(c) > 127 for c in policy + fixture):
        raise RuntimeError('Run this developer fixture from an ASCII checkout path.')
    source = f'WATCHDOG_PATH={json.dumps(policy)}; dofile({json.dumps(fixture)})'.encode()
    status = lua.luaL_loadstring(state, source)
    if status == 0:
        status = lua.lua_pcallk(state, 0, 0, 0, 0, None)
    if status:
        raise RuntimeError(lua.lua_tolstring(state, -1, None).decode())
    print('OBS watchdog policy/journal/view passed: deferred registration, nil idle output, duration, pause, native UUID/generation splits, write failure, late boundary, separate stream video binding, encoder-sharing refusal and reference cleanup.')
finally:
    lua.lua_close(state)
