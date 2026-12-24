-module(stunt).
-moduledoc """
Test doubles over `jhn_shadow`, with the parts of meck's API tests use most.

`new/2` hides a module behind a stand-in. Expected functions answer from
`expect/3` or `expect/4`; with the `passthrough` option every other function
runs the real code. Every call to the module is recorded with the calling
process, and `history/1`, `num_calls/3` and `called/3` read the record.

## Global and private mocks

By default a mock is global to the node, as meck's are: every process sees
the same expectations, and tests that mock the same module must not run at
the same time.

With the `private` option the calling process owns its own expectations and
history for the module, as with Elixir's Mox. Tests running at the same time
can each mock the same module privately without seeing each other's
expectations. A call to the module is answered from the expectations of the
first owner found among:

- the calling process,
- processes allowed with `allow/3`, by pid or registered name,
- the pids in the caller's `'$callers'` and `'$ancestors'`,
- the caller's parent, its parent, and so on.

So processes a test spawns, directly or through `proc_lib`, use the test's
expectations without being allowed. A process outside that tree, such as a
server started by the application before the test, must be allowed. A call
from a process that finds no owner raises `{unowned, {Mod, Name, Arity},
Pid}`.

A private mock lasts as long as its owner: when the owner exits or calls
`unload/1`, its expectations go, and the real module is put back when the
last owner is gone. A module is mocked either globally or privately at a
time: `new/2` without `private` raises `{private, Mod}` while owners hold it.
""".
-behaviour(jhn_shadow).

-export([
    new/2,
    expect/3,
    expect/4,
    allow/3,
    unload/0,
    unload/1,
    reset/1,
    history/1,
    num_calls/3,
    called/3,
    capture/5,
    passthrough/1,
    seq/1,
    format_error/2
]).
-export([hide/3]).
-export([claimed/3, released/2, allowed/3, rebuilt/1, owned/1]).

-define(TABLE, stunt).

-doc """
The arguments a call has to match: `'_'` for any, or a list with one element
for each argument, where `'_'` matches anything at any depth.
""".
-type pattern() :: '_' | [term()].
-doc "Values for `expect/4` to return one per call, made with `seq/1`.".
-opaque seq() :: {?MODULE, seq, [term(), ...]}.
-type space() :: global | pid().

-export_type([pattern/0, seq/0]).

-doc """
Mock `Mod`.

`passthrough` runs the real function for every function nothing expects.
Without it such a call raises `{not_mocked, Mod, Name, Arity}`. `private`
makes the calling process the owner of its own expectations for `Mod`, see
the module documentation. A module that does not exist is created, holding
only the functions expected on it. Other options, such as meck's
`non_strict` and `no_link`, are accepted and change nothing.

A module an earlier test left mocked globally, by crashing before
`unload/1`, is put back first.
""".
-spec new(module(), [atom()]) -> ok.
new(Mod, Opts) ->
    ok = stunt_owner:ensure(),
    Passthrough = lists:member(passthrough, Opts),
    case lists:member(private, Opts) of
        true -> stunt_owner:claim(Mod, self(), Passthrough);
        false -> global(Mod, Passthrough)
    end.

global(Mod, Passthrough) ->
    case owners(Mod) of
        [] ->
            ok = leftover(Mod),
            true = ets:insert(?TABLE, {{flag, global, Mod, passthrough}, Passthrough}),
            ok = shadow(Mod),
            true = ets:insert(?TABLE, {{mode, Mod}, global}),
            ok;
        [_ | _] ->
            erlang:error({private, Mod})
    end.

-doc """
Make `Mod:Name` with the arity of `Fun` call `Fun`.

`Fun` runs in the calling process and may call `passthrough/1`. A module that
is not mocked yet is mocked globally with `passthrough`. A function the
module does not export is added to it.
""".
-spec expect(module(), atom(), fun()) -> ok.
expect(Mod, Name, Fun) when is_function(Fun) ->
    Space = writable(Mod),
    {arity, Arity} = erlang:fun_info(Fun, arity),
    true = ets:insert(?TABLE, {{expect, Space, Mod, Name, Arity}, {call, Fun}}),
    true = ets:delete(?TABLE, {pattern, Space, Mod, Name, Arity}),
    rebuild(Mod).

-doc """
Make `Mod:Name/Arity` return `Value`, or the values of a `seq/1` one call
after the other.

`Arity` may instead be a list of arguments, with `'_'` as in `num_calls/3`:
calls that do not match it raise `function_clause`.
""".
-spec expect(module(), atom(), arity() | [term()], term()) -> ok.
expect(Mod, Name, Args, Value) when is_list(Args) ->
    Arity = length(Args),
    ok = expect(Mod, Name, Arity, Value),
    true = ets:insert(?TABLE, {{pattern, writable(Mod), Mod, Name, Arity}, Args}),
    ok;
expect(Mod, Name, Arity, Value) ->
    Space = writable(Mod),
    Answer =
        case Value of
            {?MODULE, seq, [_ | _] = Values} -> {seq, Values};
            _ -> {value, Value}
        end,
    true = ets:insert(?TABLE, {{expect, Space, Mod, Name, Arity}, Answer}),
    true = ets:delete(?TABLE, {pattern, Space, Mod, Name, Arity}),
    rebuild(Mod).

-doc """
Let `Allowed` use the expectations `Owner` holds for `Mod`, which `Owner`
mocked with `private`.

`Allowed` is a pid or a registered name, looked up at each call, so a
server can be allowed before it starts. Raises `{not_owner, Mod, Owner}` if
`Owner` does not own `Mod`, and `{already_allowed, Mod, Allowed, Other}` if
another owner allowed `Allowed` first.
""".
-spec allow(module(), pid(), pid() | atom()) -> ok.
allow(Mod, Owner, Allowed) when is_pid(Owner), is_pid(Allowed) orelse is_atom(Allowed) ->
    stunt_owner:allow(Mod, Owner, Allowed).

-doc """
Values for `expect/4` to return one per call, in order. The last one is
returned for every call after it.
""".
-spec seq([term(), ...]) -> seq().
seq([_ | _] = Values) ->
    {?MODULE, seq, Values}.

-doc """
Unload every globally mocked module and every module the calling process
mocked privately, as `unload/1` does, and return them.
""".
-spec unload() -> [module()].
unload() ->
    ok = stunt_owner:ensure(),
    Known = lists:usort([Mod || {{mode, Mod}, global} <- ets:tab2list(?TABLE)]),
    Mocked = [Mod || Mod <- Known, is_atom(Mod), is_mocked(Mod)],
    _ = [ok = forget(Mod) || Mod <- Known -- Mocked],
    ok = unload(Mocked),
    Owned = owned(self()),
    ok = unload(Owned),
    Mocked ++ Owned.

-doc """
Put back the real module, or remove one `new/2` created, and forget its
expectations and calls. A cover compiled module keeps its coverage from
before it was mocked.

For a private mock this drops the calling process's expectations; the real
module comes back when no owner is left. A process that does not own a
private mock cannot unload it: that raises `{not_owner, Mod, Pid}`.
""".
-spec unload(module() | [module()]) -> ok.
unload(Mods) when is_list(Mods) ->
    _ = [ok = unload(Mod) || Mod <- Mods],
    ok;
unload(Mod) ->
    ok = stunt_owner:ensure(),
    case {owner(Mod, self()), owners(Mod)} of
        {true, _} ->
            stunt_owner:release(Mod, self());
        {false, []} ->
            ok = restore(Mod),
            forget(Mod);
        {false, [_ | _]} ->
            erlang:error({not_owner, Mod, self()})
    end.

-doc "Forget the recorded calls to `Mod`, keeping its expectations.".
-spec reset(module() | [module()]) -> ok.
reset(Mods) when is_list(Mods) ->
    _ = [ok = reset(Mod) || Mod <- Mods],
    ok;
reset(Mod) ->
    ok = stunt_owner:ensure(),
    case space(Mod) of
        none -> ok;
        Space -> forget_history(Space, Mod)
    end.

-doc """
The calls to `Mod` in the order they were made: `{Pid, {Mod, Name, Args},
Result}`, or `{Pid, {Mod, Name, Args}, Class, Reason, Stacktrace}` for a call
that raised. For a private mock, only the calls answered from the caller's
owner.
""".
-spec history(module()) -> [dynamic()].
history(Mod) ->
    ok = stunt_owner:ensure(),
    case space(Mod) of
        none ->
            [];
        Space ->
            [
                Entry
             || {_, Entry} <- ets:match_object(?TABLE, {{history, Space, Mod, '_'}, '_'})
            ]
    end.

-doc """
How many calls to `Mod:Name` match `Pattern`, calls that raised included.

`Pattern` is `'_'` for any arguments, or a list with one element for each
argument. `'_'` matches anything at any depth inside it: in lists, tuples and
the values of maps.
""".
-spec num_calls(module(), atom(), pattern()) -> non_neg_integer().
num_calls(Mod, Name, Pattern) ->
    length(calls(Mod, Name, Pattern)).

-doc "Whether any call to `Mod:Name` matches `Pattern`, as in `num_calls/3`.".
-spec called(module(), atom(), pattern()) -> boolean().
called(Mod, Name, Pattern) ->
    num_calls(Mod, Name, Pattern) > 0.

-doc """
Argument `ArgNum` of a call to `Mod:Name` matching `Pattern`, as in
`num_calls/3`. `Occur` picks the call: `first`, `last` or the Nth. Raises
`not_found` if there is no such call.
""".
-spec capture(first | last | pos_integer(), module(), atom(), pattern(), pos_integer()) ->
    dynamic().
capture(Occur, Mod, Name, Pattern, ArgNum) ->
    case pick(Occur, calls(Mod, Name, Pattern)) of
        {ok, Args} when length(Args) >= ArgNum -> lists:nth(ArgNum, Args);
        _ -> erlang:error(not_found)
    end.

calls(Mod, Name, Pattern) ->
    [
        Args
     || Entry <- history(Mod),
        {_, Called, Args} <- [element(2, Entry)],
        Called =:= Name,
        matches(Pattern, Args)
    ].

pick(_, []) -> error;
pick(first, [Args | _]) -> {ok, Args};
pick(last, Calls) -> {ok, lists:last(Calls)};
pick(N, Calls) when is_integer(N), N =< length(Calls) -> {ok, lists:nth(N, Calls)};
pick(_, _) -> error.

-doc "Call the real function the running expectation stands in for.".
-spec passthrough([term()]) -> dynamic().
passthrough(Args) ->
    case get(stunt_current) of
        {Mod, Name} when is_atom(Mod), is_atom(Name) ->
            jhn_shadow:passthrough(Mod, Name, Args);
        undefined ->
            erlang:error(not_in_expectation)
    end.

-doc false.
-spec format_error(term(), erlang:stacktrace()) -> #{general => string()}.
format_error({unowned, {Mod, Name, Arity}, Pid}, _Stack) ->
    #{
        general => lists:flatten(
            io_lib:format(
                "~p:~p/~p is mocked privately and no owner was found for ~p; "
                "allow it with stunt:allow(~p, Owner, Pid)",
                [Mod, Name, Arity, Pid, Mod]
            )
        )
    };
format_error(_, _) ->
    #{}.

-doc false.
-spec hide(module(), atom(), [term()]) -> dynamic().
hide(Mod, Name, Args) ->
    case space(Mod) of
        none -> stray(Mod, Name, Args);
        Space -> answer(Space, Mod, Name, Args)
    end.

stray(Mod, Name, Args) ->
    case owners(Mod) of
        [] ->
            jhn_shadow:passthrough(Mod, Name, Args);
        [_ | _] ->
            Reason = {unowned, {Mod, Name, length(Args)}, self()},
            erlang:error(Reason, none, [{error_info, #{module => ?MODULE}}])
    end.

answer(Space, Mod, Name, Args) ->
    Call = {Mod, Name, Args},
    try run(Space, Mod, Name, Args) of
        Result ->
            record(Space, Mod, {self(), Call, Result}),
            Result
    catch
        Class:Reason:Stack ->
            record(Space, Mod, {self(), Call, Class, Reason, Stack}),
            erlang:raise(Class, Reason, Stack)
    end.

run(Space, Mod, Name, Args) ->
    Key = {expect, Space, Mod, Name, length(Args)},
    case ets:lookup(?TABLE, Key) of
        [{_, {value, Value}}] ->
            ok = matching(Space, Mod, Name, Args),
            Value;
        [{_, {seq, [Value]}}] ->
            ok = matching(Space, Mod, Name, Args),
            Value;
        [{_, {seq, [Value | Rest]}}] ->
            ok = matching(Space, Mod, Name, Args),
            true = ets:insert(?TABLE, {Key, {seq, Rest}}),
            Value;
        [{_, {call, Fun}}] when is_function(Fun) ->
            Previous = put(stunt_current, {Mod, Name}),
            try
                apply(Fun, Args)
            after
                put(stunt_current, Previous)
            end;
        [] ->
            case flag(Space, Mod, passthrough) of
                true -> jhn_shadow:passthrough(Mod, Name, Args);
                false -> erlang:error({not_mocked, Mod, Name, length(Args)})
            end
    end.

matching(Space, Mod, Name, Args) ->
    case ets:lookup(?TABLE, {pattern, Space, Mod, Name, length(Args)}) of
        [{_, Pattern}] ->
            case matches(Pattern, Args) of
                true -> ok;
                false -> erlang:error(function_clause)
            end;
        [] ->
            ok
    end.

record(Space, Mod, Entry) ->
    Key = {history, Space, Mod, erlang:unique_integer([monotonic])},
    true = ets:insert(?TABLE, {Key, Entry}).

matches('_', _Value) ->
    true;
matches([P | Ps], [V | Vs]) ->
    matches(P, V) andalso matches(Ps, Vs);
matches(Pattern, Value) when
    is_tuple(Pattern), is_tuple(Value), tuple_size(Pattern) =:= tuple_size(Value)
->
    matches(tuple_to_list(Pattern), tuple_to_list(Value));
matches(Pattern, Value) when
    is_map(Pattern), is_map(Value), map_size(Pattern) =:= map_size(Value)
->
    lists:all(
        fun({Key, P}) -> is_map_key(Key, Value) andalso matches(P, maps:get(Key, Value)) end,
        maps:to_list(Pattern)
    );
matches(Pattern, Value) ->
    Pattern =:= Value.

-spec space(module()) -> space() | none.
space(Mod) ->
    case ets:lookup(?TABLE, {mode, Mod}) of
        [{_, global}] -> global;
        [{_, private}] -> resolve(Mod);
        [] -> none
    end.

writable(Mod) ->
    ok = stunt_owner:ensure(),
    case space(Mod) of
        none ->
            ok = new(Mod, [passthrough]),
            global;
        Space ->
            Space
    end.

resolve(Mod) ->
    Self = self(),
    case found(Mod, Self) of
        none ->
            Named = [Name || {registered_name, Name} <- [process_info(Self, registered_name)]],
            first(Mod, Named ++ dictionary('$callers') ++ dictionary('$ancestors'), Self);
        Owner ->
            Owner
    end.

first(Mod, [Who | Rest], Self) ->
    case found(Mod, Who) of
        none -> first(Mod, Rest, Self);
        Owner -> Owner
    end;
first(Mod, [], Self) ->
    parents(Mod, parent(Self), 64).

parents(_Mod, undefined, _Depth) ->
    none;
parents(_Mod, _Pid, 0) ->
    none;
parents(Mod, Pid, Depth) ->
    case found(Mod, Pid) of
        none -> parents(Mod, parent(Pid), Depth - 1);
        Owner -> Owner
    end.

parent(Pid) ->
    case process_info(Pid, parent) of
        {parent, Parent} when is_pid(Parent) -> Parent;
        _ -> undefined
    end.

dictionary(Key) ->
    case get(Key) of
        Whos when is_list(Whos) -> [Who || Who <- Whos, is_pid(Who) orelse is_atom(Who)];
        _ -> []
    end.

found(Mod, Who) when is_pid(Who) ->
    case owner(Mod, Who) of
        true -> Who;
        false -> granted(Mod, Who)
    end;
found(Mod, Who) when is_atom(Who) ->
    case granted(Mod, Who) of
        none ->
            case whereis(Who) of
                Pid when is_pid(Pid) -> found(Mod, Pid);
                undefined -> none
            end;
        Owner ->
            Owner
    end;
found(_Mod, _Who) ->
    none.

granted(Mod, Who) ->
    case ets:lookup(?TABLE, {allow, Mod, Who}) of
        [{_, Owner}] when is_pid(Owner) -> Owner;
        [] -> none
    end.

owner(Mod, Pid) ->
    ets:member(?TABLE, {owner, Mod, Pid}).

owners(Mod) ->
    [Pid || {{owner, _, Pid}, _} <- ets:match_object(?TABLE, {{owner, Mod, '_'}, '_'})].

-doc false.
-spec owned(pid()) -> [module()].
owned(Pid) ->
    [
        Mod
     || {{owner, Mod, _}, _} <- ets:match_object(?TABLE, {{owner, '_', Pid}, '_'}),
        is_atom(Mod)
    ].

-doc false.
-spec claimed(module(), pid(), boolean()) -> ok.
claimed(Mod, Pid, Passthrough) ->
    case ets:lookup(?TABLE, {mode, Mod}) of
        [{_, private}] ->
            ok;
        _ ->
            ok = leftover(Mod),
            ok = shadow(Mod),
            true = ets:insert(?TABLE, {{mode, Mod}, private}),
            ok
    end,
    ok = forget_space(Pid, Mod),
    true = ets:insert(?TABLE, [
        {{owner, Mod, Pid}, true},
        {{flag, Pid, Mod, passthrough}, Passthrough}
    ]),
    ok.

-doc false.
-spec released(module(), pid()) -> ok.
released(Mod, Pid) ->
    true = ets:delete(?TABLE, {owner, Mod, Pid}),
    ok = forget_space(Pid, Mod),
    true = ets:match_delete(?TABLE, {{allow, Mod, '_'}, Pid}),
    case owners(Mod) of
        [] ->
            ok = restore(Mod),
            forget(Mod);
        [_ | _] ->
            ok
    end.

-doc false.
-spec allowed(module(), pid(), pid() | atom()) -> ok.
allowed(Mod, Owner, Allowed) ->
    case {owner(Mod, Owner), granted(Mod, Allowed)} of
        {false, _} ->
            erlang:error({not_owner, Mod, Owner});
        {true, Other} when Other =:= none; Other =:= Owner ->
            true = ets:insert(?TABLE, {{allow, Mod, Allowed}, Owner}),
            ok;
        {true, Other} ->
            erlang:error({already_allowed, Mod, Allowed, Other})
    end.

-doc false.
-spec rebuilt(module()) -> ok.
rebuilt(Mod) ->
    case flag(Mod, fake) of
        true -> build(Mod, []);
        false -> extend(Mod)
    end.

rebuild(Mod) ->
    case ets:lookup(?TABLE, {mode, Mod}) of
        [{_, private}] -> stunt_owner:rebuild(Mod);
        _ -> rebuilt(Mod)
    end.

shadow(Mod) ->
    case code:ensure_loaded(Mod) of
        {module, Mod} ->
            ok = keep_cover(Mod),
            ok = jhn_shadow:hide(Mod, ?MODULE, all),
            original(Mod);
        {error, _} ->
            true = ets:insert(?TABLE, {{module, Mod, fake}, true}),
            build(Mod, [])
    end.

leftover(Mod) ->
    case is_mocked(Mod) of
        true ->
            ok = restore(Mod),
            forget(Mod);
        false ->
            forget(Mod)
    end.

forget(Mod) ->
    true = ets:delete(?TABLE, {mode, Mod}),
    true = ets:match_delete(?TABLE, {{module, Mod, '_'}, '_'}),
    true = ets:match_delete(?TABLE, {{owner, Mod, '_'}, '_'}),
    true = ets:match_delete(?TABLE, {{allow, Mod, '_'}, '_'}),
    forget_space('_', Mod).

forget_space(Space, Mod) ->
    true = ets:match_delete(?TABLE, {{flag, Space, Mod, '_'}, '_'}),
    true = ets:match_delete(?TABLE, {{expect, Space, Mod, '_', '_'}, '_'}),
    true = ets:match_delete(?TABLE, {{pattern, Space, Mod, '_', '_'}, '_'}),
    forget_history(Space, Mod).

forget_history(Space, Mod) ->
    true = ets:match_delete(?TABLE, {{history, Space, Mod, '_'}, '_'}),
    ok.

is_mocked(Mod) ->
    case code:is_loaded(Mod) of
        {file, "jhn_shadow shadow module"} -> true;
        {file, "jhn_shadow loaded module"} -> true;
        _ -> false
    end.

restore(Mod) ->
    case {code:is_loaded(Mod), has_hidden(Mod)} of
        {{file, "jhn_shadow shadow module"}, _} ->
            ok = jhn_shadow:reveal(Mod),
            restore_cover(Mod);
        {{file, "jhn_shadow loaded module"}, true} ->
            {Mod, Binary, File} = code:get_object_code(Mod),
            {module, Mod} = code:load_binary(Mod, File, Binary),
            ok = jhn_shadow:unload_mod(hidden(Mod)),
            restore_cover(Mod);
        {{file, "jhn_shadow loaded module"}, false} ->
            ok = jhn_shadow:unload_mod(Mod)
    end.

has_hidden(Mod) ->
    try hidden(Mod) of
        Hidden -> code:is_loaded(Hidden) =/= false
    catch
        error:badarg -> false
    end.

extend(Mod) ->
    Missing = [
        Function
     || {Name, Arity} = Function <- expected(Mod),
        not erlang:function_exported(Mod, Name, Arity)
    ],
    case Missing of
        [] ->
            ok;
        [_ | _] ->
            build(Mod, exported(hidden(Mod)))
    end.

original(Mod) ->
    case code:get_object_code(Mod) of
        {Mod, Beam, _File} ->
            case cached(Mod, Beam) of
                {ok, Binary} ->
                    Hidden = hidden(Mod),
                    {module, Hidden} =
                        code:load_binary(Hidden, "jhn_shadow hidden module", Binary),
                    ok;
                error ->
                    ok
            end;
        error ->
            ok
    end.

cached(Mod, Beam) ->
    Key = {compiled, Mod, erlang:md5(Beam), ?MODULE:module_info(md5)},
    case ets:lookup(?TABLE, Key) of
        [{_, Cached}] ->
            Cached;
        [] ->
            Compiled = compile_hidden(Mod, Beam),
            true = ets:insert(?TABLE, {Key, Compiled}),
            Compiled
    end.

compile_hidden(Mod, Beam) ->
    Hidden = hidden(Mod),
    maybe
        {ok, {Mod, [{debug_info, {debug_info_v1, Backend, Data}}]}} ?=
            beam_lib:chunks(Beam, [debug_info]),
        {ok, Forms} ?= Backend:debug_info(erlang_v1, Mod, Data, []),
        {ok, Hidden, Binary} ?=
            compile:forms(renamed(Forms, Hidden, exported(Hidden)), [binary, return_errors]),
        {ok, Binary}
    else
        _ -> error
    end.

renamed([{attribute, Anno, module, _} | Forms], Hidden, Exports) ->
    [{attribute, Anno, module, Hidden}, {attribute, Anno, export, Exports} | Forms];
renamed([Form | Forms], Hidden, Exports) ->
    [Form | renamed(Forms, Hidden, Exports)];
renamed([], _Hidden, _Exports) ->
    [].

exported(Mod) ->
    [Function || {Name, _} = Function <- Mod:module_info(exports), Name =/= module_info].

flag(Mod, Key) ->
    ets:lookup(?TABLE, {module, Mod, Key}) =:= [{{module, Mod, Key}, true}].

flag(Space, Mod, Key) ->
    ets:lookup(?TABLE, {flag, Space, Mod, Key}) =:= [{{flag, Space, Mod, Key}, true}].

hidden(Mod) ->
    list_to_existing_atom("hidden_" ++ atom_to_list(Mod)).

expected(Mod) ->
    lists:usort([
        {Name, Arity}
     || {{_, _, _, Name, Arity}, _} <- ets:match_object(?TABLE, {{expect, '_', Mod, '_', '_'}, '_'}),
        is_atom(Name),
        is_integer(Arity)
    ]).

build(Mod, Originals) ->
    Functions = [
        lists:flatten(
            io_lib:format("~p(~ts) -> stunt:hide(~p, ~p, [~ts]).", [Name, Args, Mod, Name, Args])
        )
     || {Name, Arity} <- lists:usort(Originals ++ expected(Mod)),
        Args <- [lists:join(", ", [[$A | integer_to_list(N)] || N <- lists:seq(1, Arity)])]
    ],
    ok = jhn_shadow:load_mod(Mod, Functions).

keep_cover(Mod) ->
    case code:is_loaded(Mod) of
        {file, cover_compiled} ->
            File = cover_file(Mod),
            ok = filelib:ensure_dir(File),
            ok = cover:export(File, Mod),
            true = ets:insert(?TABLE, {{module, Mod, covered}, true}),
            ok;
        _ ->
            ok
    end.

restore_cover(Mod) ->
    case flag(Mod, covered) of
        true ->
            File = cover_file(Mod),
            {ok, Mod} = cover:compile_beam(Mod),
            ok = cover:import(File),
            ok = file:delete(File);
        false ->
            ok
    end.

cover_file(Mod) ->
    Name = lists:concat([Mod, ".", os:getpid(), ".coverdata"]),
    filename:join(filename:basedir(user_cache, "stunt"), Name).
