# stunt

Test doubles for Erlang, with the parts of [meck](https://hex.pm/packages/meck)'s
API tests use most, built on
[jhn_shadow](https://hexdocs.pm/jhn_stdlib/jhn_shadow.html).

Moving a test suite from meck is a search and replace of `meck:` with
`stunt:`. On one project with 60 test files that mock, the tests that mock
ran in about half the time.

## Use

```erlang
{profiles, [{test, [{deps, [stunt]}]}]}.
```

```erlang
ok = stunt:new(my_repo, [passthrough]),
ok = stunt:expect(my_repo, get, fun(Id) -> {ok, #{id => Id}} end),
ok = stunt:expect(my_repo, delete, 1, ok),

{ok, _} = my_service:load(~"42"),

true = stunt:called(my_repo, get, [~"42"]),
1 = stunt:num_calls(my_repo, get, '_'),
ok = stunt:unload(my_repo).
```

| Function | What it does |
| --- | --- |
| `new(Mod, Opts)` | Mock `Mod`. `passthrough` runs the real code for every function nothing expects. |
| `expect(Mod, Name, Fun)` | `Mod:Name` calls `Fun`, which may call `stunt:passthrough(Args)`. |
| `expect(Mod, Name, Arity, Value)` | `Mod:Name/Arity` returns `Value`, or with `stunt:seq([A, B])` returns `A`, then `B` from then on. |
| `history(Mod)` | Every call, in order: `{Pid, {Mod, Name, Args}, Result}`, or `{Pid, Call, Class, Reason, Stacktrace}` if it raised. |
| `num_calls(Mod, Name, Pattern)` / `called(...)` | Calls matching `Pattern`: `'_'`, or a list of arguments where `'_'` matches at any depth. |
| `capture(Occur, Mod, Name, Pattern, ArgNum)` | Argument `ArgNum` of the `first`, `last` or Nth call matching `Pattern`. |
| `reset(Mod)` | Forget the calls, keep the expectations. |
| `unload(Mod)` | Put the real module back. |

`reset/1` and `unload/1` also take a list of modules, and `unload/0` unloads every mocked module.

## Private mocks

With `private`, the test process owns its own expectations and history, as
with Elixir's Mox, so tests that mock the same module can run at the same
time, for example in an EUnit `inparallel` group:

```erlang
ok = stunt:new(my_repo, [private, passthrough]),
ok = stunt:expect(my_repo, get, 1, {ok, #{id => 1}}),
ok = stunt:allow(my_repo, self(), my_cache),
```

A call is answered from the first owner found: the calling process, a
process allowed with `allow/3` (by pid, or by a registered name looked up at
each call), the pids in `'$callers'` and `'$ancestors'`, then the parent
chain. Processes the test spawns, also through `proc_lib`, need no
allowance. A process with no owner, such as a server the application
started before the test, raises `{unowned, {Mod, Name, Arity}, Pid}` until
it is allowed.

Expectations go when their owner exits or calls `unload/1`, and the real
module comes back with the last owner. A module is mocked either globally or
privately at a time. A mock made in a CT `init_per_suite` belongs to a
process that exits when it returns, so suite-wide mocks stay global.

## Like meck

- `expect` on a module nothing called `new` for mocks it with `passthrough`.
- A module that does not exist is created with only the expected functions.
- A function the real module does not export can be expected, for an
  optional callback checked with `erlang:function_exported/3`.
- Calls that raised are counted by `num_calls/3`.
- A cover compiled module keeps its coverage after `unload/1`.
- Mocks are global to the node unless made `private`. Tests that mock the
  same module globally must not run at the same time.

## Unlike meck

- `?MODULE` in the real code still names the module while it is mocked, as
  long as it was compiled with `debug_info`, so a process registered under
  it, an ETS table named after it or config keyed on it keeps working in
  passthrough calls.
- `new/2` puts back a module an earlier test left mocked by crashing before
  `unload/1`, where meck raises `already_started`.
- No argument matchers or clause lists in `expect`, no `validate/1`, `wait/4`,
  `loop/1` or `raise/2`. Write a fun.

## Licence

MIT
