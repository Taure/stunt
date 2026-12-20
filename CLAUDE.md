# stunt

Test doubles with a meck-like API over `jhn_shadow` (jhn_stdlib). One module,
`src/stunt.erl`. Its first user is asobi, which moved its whole test suite
from meck to the same code as `test/asobi_mock.erl`.

## How it works

- `jhn_shadow:hide/3` loads a stand-in under the module's name that calls
  `stunt:hide/3`, and keeps the original as `hidden_<Mod>`.
- Expectations, call history and per-module flags live in one public
  `ordered_set` ETS table, `stunt`, owned by a process spawned on first use.
- jhn_shadow builds `hidden_<Mod>` by renaming the module atom in the beam,
  which also renames `?MODULE` inside it. `original/1` replaces it with a copy
  compiled from `debug_info` with only `-module` changed, cached per module.
- jhn_shadow's `reveal/1` loads the module from disk and drops cover
  compilation. `keep_cover/1` exports the coverage before hiding and
  `restore_cover/1` cover compiles again and imports it.
- Both workarounds are upstream as JanHenryNystrom/jhn_stdlib#83 and #84.
  When a jhn_stdlib release has them, `original/1`, `keep_cover/1` and
  `restore_cover/1` can go.
- A function the real module does not export (`extend/1`) and a module that
  does not exist (`fake`) are built with `jhn_shadow:load_mod/2`; `restore/1`
  puts those back by hand, since `jhn_shadow:reveal/1` only accepts its own
  shadow modules.

## Rules

- Funs in expectations cross the module boundary on purpose, as in meck.
- Keep the meck names and argument order: moving a suite is meant to be a
  search and replace.
