-module(stunt).
-moduledoc """
Test doubles over `jhn_shadow`, with the parts of meck's API tests use most.

`new/2` hides a module behind a stand-in. Expected functions answer from
`expect/3` or `expect/4`; with the `passthrough` option every other function
runs the real code. Every call to the module is recorded with the calling
process, and `history/1`, `num_calls/3` and `called/3` read the record.

The mocks are global to the node, as meck's are: tests that mock the same
module must not run at the same time.
""".
-behaviour(jhn_shadow).

-export([
    new/2,
    expect/3,
    expect/4,
    unload/0,
    unload/1,
    reset/1,
    history/1,
    num_calls/3,
    called/3,
    capture/5,
    passthrough/1,
    seq/1
]).
-export([hide/3]).

-define(TABLE, stunt).

-type pattern() :: '_' | [term()].
-opaque seq() :: {?MODULE, seq, [term(), ...]}.

-export_type([pattern/0, seq/0]).

-doc """
Mock `Mod`.

`passthrough` runs the real function for every function nothing expects.
Without it such a call raises `{not_mocked, Mod, Name, Arity}`. A module that
does not exist is created, holding only the functions expected on it.
Other options, such as meck's `non_strict` and `no_link`, are accepted and
change nothing.

A module an earlier test left mocked, by crashing before `unload/1`, is put
back first.
""".
-spec new(module(), [atom()]) -> ok.
new(Mod, Opts) ->
    ok = table(),
    ok = leftover(Mod),
    true = ets:insert(?TABLE, {{Mod, passthrough}, lists:member(passthrough, Opts)}),
    case code:ensure_loaded(Mod) of
        {module, Mod} ->
            ok = keep_cover(Mod),
            ok = jhn_shadow:hide(Mod, ?MODULE, all),
            original(Mod);
        {error, _} ->
            true = ets:insert(?TABLE, {{Mod, fake}, true}),
            build(Mod, [])
    end.

-doc """
Make `Mod:Name` with the arity of `Fun` call `Fun`.

`Fun` runs in the calling process and may call `passthrough/1`. A module that
is not mocked yet is mocked with `passthrough`. A function the module does not
export is added to it.
""".
-spec expect(module(), atom(), fun()) -> ok.
expect(Mod, Name, Fun) when is_function(Fun) ->
    ok = mocked(Mod),
    {arity, Arity} = erlang:fun_info(Fun, arity),
    true = ets:insert(?TABLE, {{Mod, Name, Arity}, {call, Fun}}),
    true = ets:delete(?TABLE, {pattern, Mod, Name, Arity}),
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
    true = ets:insert(?TABLE, {{pattern, Mod, Name, Arity}, Args}),
    ok;
expect(Mod, Name, Arity, Value) ->
    ok = mocked(Mod),
    Answer =
        case Value of
            {?MODULE, seq, [_ | _] = Values} -> {seq, Values};
            _ -> {value, Value}
        end,
    true = ets:insert(?TABLE, {{Mod, Name, Arity}, Answer}),
    true = ets:delete(?TABLE, {pattern, Mod, Name, Arity}),
    rebuild(Mod).

-doc """
Values for `expect/4` to return one per call, in order. The last one is
returned for every call after it.
""".
-spec seq([term(), ...]) -> seq().
seq([_ | _] = Values) ->
    {?MODULE, seq, Values}.

-doc """
Unload every mocked module, as `unload/1` does, and return them.
""".
-spec unload() -> [module()].
unload() ->
    ok = table(),
    Known = lists:usort([
        Mod
     || {{Mod, passthrough}, _} <- ets:match_object(?TABLE, {{'_', passthrough}, '_'})
    ]),
    Mocked = [Mod || Mod <- Known, is_atom(Mod), is_mocked(Mod)],
    _ = [ok = forget(Mod) || Mod <- Known -- Mocked],
    ok = unload(Mocked),
    Mocked.

-doc """
Put back the real module, or remove one `new/2` created, and forget its
expectations and calls. A cover compiled module keeps its coverage from
before it was mocked.
""".
-spec unload(module() | [module()]) -> ok.
unload(Mods) when is_list(Mods) ->
    _ = [ok = unload(Mod) || Mod <- Mods],
    ok;
unload(Mod) ->
    ok = table(),
    ok = restore(Mod),
    forget(Mod).

-doc "Forget the recorded calls to `Mod`, keeping its expectations.".
-spec reset(module() | [module()]) -> ok.
reset(Mods) when is_list(Mods) ->
    _ = [ok = reset(Mod) || Mod <- Mods],
    ok;
reset(Mod) ->
    ok = table(),
    true = ets:match_delete(?TABLE, {{history, Mod, '_'}, '_'}),
    ok.

-doc """
The calls to `Mod` in the order they were made: `{Pid, {Mod, Name, Args},
Result}`, or `{Pid, {Mod, Name, Args}, Class, Reason, Stacktrace}` for a call
that raised.
""".
-spec history(module()) -> [dynamic()].
history(Mod) ->
    ok = table(),
    [Entry || {_, Entry} <- ets:match_object(?TABLE, {{history, Mod, '_'}, '_'})].

-doc """
How many calls to `Mod:Name` match `Pattern`, calls that raised included.

`Pattern` is `'_'` for any arguments, or a list with one element for each
argument. `'_'` matches anything at any depth inside it: in lists, tuples and
the values of maps.
""".
-spec num_calls(module(), atom(), pattern()) -> non_neg_integer().
num_calls(Mod, Name, Pattern) ->
    length([
        Args
     || Entry <- history(Mod),
        {_, Called, Args} <- [element(2, Entry)],
        Called =:= Name,
        matches(Pattern, Args)
    ]).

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
    Calls = [
        Args
     || Entry <- history(Mod),
        {_, Called, Args} <- [element(2, Entry)],
        Called =:= Name,
        matches(Pattern, Args)
    ],
    case pick(Occur, Calls) of
        {ok, Args} when length(Args) >= ArgNum -> lists:nth(ArgNum, Args);
        _ -> erlang:error(not_found)
    end.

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
-spec hide(module(), atom(), [term()]) -> dynamic().
hide(Mod, Name, Args) ->
    Call = {Mod, Name, Args},
    try run(Mod, Name, Args) of
        Result ->
            record(Mod, {self(), Call, Result}),
            Result
    catch
        Class:Reason:Stack ->
            record(Mod, {self(), Call, Class, Reason, Stack}),
            erlang:raise(Class, Reason, Stack)
    end.

run(Mod, Name, Args) ->
    Key = {Mod, Name, length(Args)},
    case ets:lookup(?TABLE, Key) of
        [{_, {value, Value}}] ->
            ok = allowed(Mod, Name, Args),
            Value;
        [{_, {seq, [Value]}}] ->
            ok = allowed(Mod, Name, Args),
            Value;
        [{_, {seq, [Value | Rest]}}] ->
            ok = allowed(Mod, Name, Args),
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
            case flag(Mod, passthrough) of
                true -> jhn_shadow:passthrough(Mod, Name, Args);
                false -> erlang:error({not_mocked, Mod, Name, length(Args)})
            end
    end.

allowed(Mod, Name, Args) ->
    case ets:lookup(?TABLE, {pattern, Mod, Name, length(Args)}) of
        [{_, Pattern}] ->
            case matches(Pattern, Args) of
                true -> ok;
                false -> erlang:error(function_clause)
            end;
        [] ->
            ok
    end.

record(Mod, Entry) ->
    true = ets:insert(?TABLE, {{history, Mod, erlang:unique_integer([monotonic])}, Entry}).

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

leftover(Mod) ->
    case is_mocked(Mod) of
        true -> unload(Mod);
        false -> forget(Mod)
    end.

forget(Mod) ->
    true = ets:match_delete(?TABLE, {{Mod, '_'}, '_'}),
    true = ets:match_delete(?TABLE, {{Mod, '_', '_'}, '_'}),
    true = ets:match_delete(?TABLE, {{history, Mod, '_'}, '_'}),
    true = ets:match_delete(?TABLE, {{pattern, Mod, '_', '_'}, '_'}),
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

rebuild(Mod) ->
    case flag(Mod, fake) of
        true -> build(Mod, []);
        false -> extend(Mod)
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

mocked(Mod) ->
    ok = table(),
    case is_mocked(Mod) of
        true -> ok;
        false -> new(Mod, [passthrough])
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
    ets:lookup(?TABLE, {Mod, Key}) =:= [{{Mod, Key}, true}].

hidden(Mod) ->
    list_to_existing_atom("hidden_" ++ atom_to_list(Mod)).

expected(Mod) ->
    [
        {Name, Arity}
     || {{_, Name, Arity}, _} <- ets:match_object(?TABLE, {{Mod, '_', '_'}, '_'}),
        is_atom(Name),
        is_integer(Arity)
    ].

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
            true = ets:insert(?TABLE, {{Mod, covered}, true}),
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

table() ->
    case ets:whereis(?TABLE) of
        undefined ->
            Self = self(),
            Ref = make_ref(),
            _ = spawn(fun() -> own(Self, Ref) end),
            receive
                {Ref, ready} -> ok
            end;
        _ ->
            ok
    end.

own(Parent, Ref) ->
    try ets:new(?TABLE, [named_table, public, ordered_set]) of
        _ ->
            Parent ! {Ref, ready},
            receive
                stop -> ok
            end
    catch
        error:badarg ->
            Parent ! {Ref, ready}
    end.
