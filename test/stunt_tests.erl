-module(stunt_tests).

-include_lib("eunit/include/eunit.hrl").

-export([fresh/0, from_disk/0, remove/1]).

-define(MOD, stunt_fixture).

stunt_test_() ->
    {foreach, fun setup/0, fun(_) -> cleanup() end, [
        {"a value expectation answers", fun value/0},
        {"an unexpected call raises without passthrough", fun strict/0},
        {"passthrough runs the real function", fun passthrough_option/0},
        {"a fun expectation can call the real function", fun passthrough_call/0},
        {"passthrough outside an expectation raises", fun passthrough_outside/0},
        {"history records results and raises", fun history/0},
        {"patterns match '_' at any depth", fun patterns/0},
        {"calls from other processes are recorded", fun other_process/0},
        {"reset forgets calls and keeps expectations", fun reset/0},
        {"unload puts back the real module", fun unload/0},
        {"lists of modules reset and unload", fun lists_of_modules/0},
        {"expect mocks a module nothing called new for", fun implicit/0},
        {"a missing module is created and removed", fun fake/0},
        {"a function the module lacks can be expected", fun extra_function/0},
        {"?MODULE in the real code is still the module", fun module_name/0},
        {"a cover compiled module keeps its coverage", fun cover/0},
        {"new puts back a module left mocked", fun leftover/0},
        {"new removes a created module left behind", fun leftover_fake/0},
        {"unload works after the table is gone", fun lost_table/0},
        {"expect/3 mocks a module nothing called new for", fun implicit_fun/0},
        {"passthrough after a nested mocked call", fun nested_passthrough/0},
        {"new forgets a module reloaded behind its back", fun reloaded/0},
        {"seq returns its values in turn, then the last", fun seq/0},
        {"capture picks an argument of a matching call", fun capture/0},
        {"unload/0 unloads every mocked module", fun unload_all/0},
        {"expect/4 with an argument pattern", fun args_pattern/0}
    ]}.

value() ->
    ok = stunt:new(?MOD, []),
    ok = stunt:expect(?MOD, value, 0, mocked),
    ?assertEqual(mocked, ?MOD:value()).

strict() ->
    ok = stunt:new(?MOD, []),
    ?assertError({not_mocked, ?MOD, add, 2}, ?MOD:add(1, 2)).

passthrough_option() ->
    ok = stunt:new(?MOD, [passthrough]),
    ok = stunt:expect(?MOD, value, 0, mocked),
    ?assertEqual(mocked, ?MOD:value()),
    ?assertEqual(3, ?MOD:add(1, 2)).

passthrough_call() ->
    ok = stunt:new(?MOD, []),
    ok = stunt:expect(?MOD, add, fun(A, B) -> stunt:passthrough([A, B]) * 10 end),
    ?assertEqual(30, ?MOD:add(1, 2)).

passthrough_outside() ->
    ?assertError(not_in_expectation, stunt:passthrough([])).

history() ->
    ok = stunt:new(?MOD, [passthrough]),
    3 = ?MOD:add(1, 2),
    ?assertError(boom, ?MOD:crash(boom)),
    Self = self(),
    ?assertMatch(
        [
            {Self, {?MOD, add, [1, 2]}, 3},
            {Self, {?MOD, crash, [boom]}, error, boom, [_ | _]}
        ],
        stunt:history(?MOD)
    ),
    ?assertEqual(1, stunt:num_calls(?MOD, crash, '_')).

patterns() ->
    ok = stunt:new(?MOD, []),
    ok = stunt:expect(?MOD, add, fun(_, _) -> ok end),
    ok = ?MOD:add({tag, [1, 2]}, #{key => value, other => 1}),
    ?assert(stunt:called(?MOD, add, '_')),
    ?assert(stunt:called(?MOD, add, [{tag, '_'}, '_'])),
    ?assert(stunt:called(?MOD, add, [{'_', [1, '_']}, #{key => '_', other => 1}])),
    ?assertNot(stunt:called(?MOD, add, [{tag, [2, '_']}, '_'])),
    ?assertNot(stunt:called(?MOD, add, ['_', #{key => '_'}])),
    ?assertNot(stunt:called(?MOD, add, ['_', #{other => '_', missing => '_'}])),
    ?assertNot(stunt:called(?MOD, add, ['_'])),
    ?assertNot(stunt:called(?MOD, value, '_')).

other_process() ->
    ok = stunt:new(?MOD, [passthrough]),
    {Pid, Ref} = spawn_monitor(fun() -> ?MOD:add(1, 2) end),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    end,
    ?assertMatch([{Pid, {?MOD, add, [1, 2]}, 3}], stunt:history(?MOD)).

reset() ->
    ok = stunt:new(?MOD, []),
    ok = stunt:expect(?MOD, value, 0, mocked),
    mocked = ?MOD:value(),
    ok = stunt:reset(?MOD),
    ?assertEqual([], stunt:history(?MOD)),
    ?assertEqual(mocked, ?MOD:value()).

unload() ->
    ok = stunt:new(?MOD, []),
    ok = stunt:expect(?MOD, value, 0, mocked),
    mocked = ?MOD:value(),
    ok = stunt:unload(?MOD),
    ?assertEqual(original, ?MOD:value()),
    ?assertEqual([], stunt:history(?MOD)),
    ?assertNot(code:is_loaded(hidden_stunt_fixture) =/= false).

lists_of_modules() ->
    ok = stunt:new(?MOD, [passthrough]),
    ok = stunt:new(stunt_missing, []),
    ok = stunt:expect(stunt_missing, f, 0, ok),
    original = ?MOD:value(),
    ok = stunt_missing:f(),
    ok = stunt:reset([?MOD, stunt_missing]),
    ?assertEqual([], stunt:history(?MOD) ++ stunt:history(stunt_missing)),
    ok = stunt:unload([?MOD, stunt_missing]),
    ?assertEqual(false, code:is_loaded(stunt_missing)).

implicit() ->
    ok = stunt:expect(?MOD, value, 0, mocked),
    ?assertEqual(mocked, ?MOD:value()),
    ?assertEqual(3, ?MOD:add(1, 2)).

fake() ->
    ok = stunt:new(stunt_missing, [non_strict]),
    ?assertMatch({file, _}, code:is_loaded(stunt_missing)),
    ok = stunt:expect(stunt_missing, double, fun(X) -> X * 2 end),
    ok = stunt:expect(stunt_missing, zero, 0, 0),
    ?assertEqual(4, stunt_missing:double(2)),
    ?assertEqual(0, stunt_missing:zero()),
    ?assert(stunt:called(stunt_missing, double, [2])),
    ok = stunt:unload(stunt_missing),
    ?assertEqual(false, code:is_loaded(stunt_missing)).

extra_function() ->
    ok = stunt:new(?MOD, [passthrough]),
    ?assertNot(erlang:function_exported(?MOD, extra, 1)),
    ok = stunt:expect(?MOD, extra, fun(X) -> {extra, X} end),
    ?assert(erlang:function_exported(?MOD, extra, 1)),
    ?assertEqual({extra, 1}, ?MOD:extra(1)),
    ?assertEqual(3, ?MOD:add(1, 2)),
    ok = stunt:unload(?MOD),
    ?assertEqual(false, code:is_loaded(hidden_stunt_fixture)),
    ?assertNot(erlang:function_exported(?MOD, extra, 1)),
    ?assertEqual(3, ?MOD:add(1, 2)).

module_name() ->
    ok = stunt:new(?MOD, [passthrough]),
    ok = stunt:expect(?MOD, value, 0, mocked),
    ?assertEqual(?MOD, ?MOD:name()),
    ?assertEqual(mocked, ?MOD:self_call()).

cover() ->
    Started =
        case cover:start() of
            {ok, _} -> true;
            {error, {already_started, _}} -> false
        end,
    try
        {ok, ?MOD} = cover:compile_beam(?MOD),
        3 = ?MOD:add(1, 2),
        ok = stunt:new(?MOD, []),
        ok = stunt:expect(?MOD, add, 2, mocked),
        mocked = ?MOD:add(1, 2),
        ok = stunt:unload(?MOD),
        ?assertEqual({file, cover_compiled}, code:is_loaded(?MOD)),
        3 = ?MOD:add(1, 2),
        {ok, [_ | _] = Calls} = cover:analyse(?MOD, calls, function),
        ?assertEqual({{?MOD, add, 2}, 2}, lists:keyfind({?MOD, add, 2}, 1, Calls))
    after
        case Started of
            true -> cover:stop();
            false -> ok
        end
    end.

leftover() ->
    ok = stunt:new(?MOD, []),
    ok = stunt:expect(?MOD, value, 0, mocked),
    mocked = ?MOD:value(),
    ok = stunt:new(?MOD, [passthrough]),
    ?assertEqual([], stunt:history(?MOD)),
    ?assertEqual(original, ?MOD:value()).

implicit_fun() ->
    ok = stunt:expect(?MOD, value, fun() -> mocked end),
    ?assertEqual(mocked, ?MOD:value()),
    ?assertEqual(3, ?MOD:add(1, 2)).

nested_passthrough() ->
    ok = stunt:new(?MOD, []),
    ok = stunt:expect(?MOD, value, fun() -> stunt:passthrough([]) end),
    ok = stunt:expect(?MOD, add, fun(A, B) ->
        original = ?MOD:value(),
        stunt:passthrough([A, B])
    end),
    ?assertEqual(3, ?MOD:add(1, 2)).

reloaded() ->
    ok = stunt:new(?MOD, []),
    ok = stunt:expect(?MOD, value, 0, mocked),
    ok = from_disk(),
    ok = stunt:new(?MOD, [passthrough]),
    ?assertEqual(original, ?MOD:value()).

seq() ->
    ok = stunt:new(?MOD, []),
    ok = stunt:expect(?MOD, value, 0, stunt:seq([a, b])),
    ?assertEqual([a, b, b], [?MOD:value() || _ <- [1, 2, 3]]),
    ok = stunt:expect(?MOD, add, 2, {stunt, other, [x]}),
    ?assertEqual({stunt, other, [x]}, ?MOD:add(1, 2)).

capture() ->
    ok = stunt:new(?MOD, []),
    ok = stunt:expect(?MOD, add, fun(_, _) -> ok end),
    ok = ?MOD:add(a, 1),
    ok = ?MOD:add(b, 2),
    ok = ?MOD:add(c, 3),
    ?assertEqual(1, stunt:capture(first, ?MOD, add, '_', 2)),
    ?assertEqual(c, stunt:capture(last, ?MOD, add, '_', 1)),
    ?assertEqual(b, stunt:capture(2, ?MOD, add, '_', 1)),
    ?assertEqual(3, stunt:capture(first, ?MOD, add, [c, '_'], 2)),
    ?assertError(not_found, stunt:capture(4, ?MOD, add, '_', 1)),
    ?assertError(not_found, stunt:capture(first, ?MOD, add, [d, '_'], 1)),
    ?assertError(not_found, stunt:capture(first, ?MOD, add, '_', 3)).

args_pattern() ->
    ok = stunt:new(?MOD, []),
    ok = stunt:expect(?MOD, add, [1, '_'], one),
    ?assertEqual(one, ?MOD:add(1, 2)),
    ?assertError(function_clause, ?MOD:add(2, 2)),
    ok = stunt:expect(?MOD, add, ['_', '_'], stunt:seq([a, b])),
    ?assertEqual([a, b], [?MOD:add(2, 2), ?MOD:add(3, 3)]),
    ok = stunt:expect(?MOD, add, 2, any),
    ?assertEqual(any, ?MOD:add(9, 9)),
    ok = stunt:expect(?MOD, add, [1, 1], one),
    ok = stunt:expect(?MOD, add, fun(_, _) -> called end),
    ?assertEqual(called, ?MOD:add(9, 9)).

unload_all() ->
    ok = stunt:new(?MOD, []),
    ok = stunt:new(stunt_missing, []),
    ok = stunt:expect(stunt_missing, f, 0, ok),
    ?assertEqual([stunt_fixture, stunt_missing], lists:sort(stunt:unload())),
    ?assertEqual(original, ?MOD:value()),
    ?assertEqual(false, code:is_loaded(stunt_missing)),
    ?assertEqual([], stunt:unload()).

lost_table() ->
    ok = stunt:new(?MOD, []),
    ok = stunt:expect(?MOD, extra, 0, ok),
    ok = stunt:new(stunt_missing, []),
    ok = stunt:expect(stunt_missing, f, 0, ok),
    ok = fresh(),
    ok = stunt:unload([?MOD, stunt_missing]),
    ?assertEqual(original, ?MOD:value()),
    ?assertNot(erlang:function_exported(?MOD, extra, 0)),
    ?assertEqual(false, code:is_loaded(stunt_missing)).

leftover_fake() ->
    ok = stunt:new(stunt_missing, []),
    ok = stunt:expect(stunt_missing, f, 0, ok),
    ok = stunt:new(stunt_missing, []),
    ?assertNot(erlang:function_exported(stunt_missing, f, 0)).

setup() ->
    ok = fresh(),
    from_disk().

fresh() ->
    case ets:whereis(stunt) of
        undefined ->
            ok;
        _ ->
            Owner = ets:info(stunt, owner),
            Ref = monitor(process, Owner),
            exit(Owner, kill),
            receive
                {'DOWN', Ref, process, Owner, _} -> ok
            end
    end.

from_disk() ->
    _ = [remove(Mod) || Mod <- [hidden_stunt_fixture, stunt_missing]],
    _ = code:purge(?MOD),
    {module, ?MOD} = code:load_file(?MOD),
    ok.

remove(Mod) ->
    _ = code:purge(Mod),
    _ = code:delete(Mod),
    _ = code:purge(Mod),
    ok.

cleanup() ->
    _ = [unload(Mod) || Mod <- [?MOD, stunt_missing]],
    ok.

unload(Mod) ->
    try
        stunt:unload(Mod)
    catch
        error:_ -> ok
    end.
