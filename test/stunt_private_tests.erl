-module(stunt_private_tests).

-include_lib("eunit/include/eunit.hrl").

-define(MOD, stunt_fixture).

private_test_() ->
    {foreach, fun setup/0, fun(_) -> cleanup() end, [
        {"two owners at once see only their own expectations", fun two_owners/0},
        {"each owner keeps its own history", fun own_history/0},
        {"each owner keeps its own passthrough", fun own_passthrough/0},
        {"a spawned process uses its parent's expectations", fun child/0},
        {"a proc_lib process uses its ancestors' expectations", fun proc_lib_child/0},
        {"$callers points a process at its owner", fun callers/0},
        {"an unowned process gets a clear error", fun unowned/0},
        {"allow lets a process outside the tree in", fun allow_pid/0},
        {"allow by name works before the name exists", fun allow_name/0},
        {"only an owner can allow", fun allow_not_owner/0},
        {"a process is allowed by one owner only", fun allow_twice/0},
        {"the module comes back when the last owner exits", fun last_owner_exits/0},
        {"unload releases only the caller", fun unload_releases/0},
        {"unload/0 releases what the caller owns", fun unload_all/0},
        {"a non-owner cannot unload a private mock", fun unload_not_owner/0},
        {"a global new is refused while owners hold the module", fun global_refused/0},
        {"a private new replaces a global mock", fun private_replaces_global/0},
        {"an added function keeps every owner's expectations", fun extra_functions/0},
        {"a private fake module goes with its last owner", fun fake/0}
    ]}.

parallel_test_() ->
    {setup, fun setup/0, fun(_) -> cleanup() end,
        {inparallel, [{integer_to_list(N), fun() -> parallel(N) end} || N <- lists:seq(1, 8)]}}.

parallel(N) ->
    ok = stunt:new(?MOD, [private, passthrough]),
    ok = stunt:expect(?MOD, value, 0, N),
    Seen = [seen(N) || _ <- lists:seq(1, 200)],
    ?assertEqual(lists:duplicate(200, N), Seen),
    ?assertEqual(200, stunt:num_calls(?MOD, value, [])),
    ?assertEqual(N + 1, ?MOD:add(N, 1)).

seen(N) ->
    erlang:yield(),
    case N rem 2 of
        0 -> ?MOD:value();
        1 -> run(fun ?MOD:value/0)
    end.

two_owners() ->
    Owners = [spawn_owner(Tag) || Tag <- [a, b, c, d]],
    _ = [Pid ! go || {Pid, _} <- Owners],
    ?assertEqual(
        [{a, [a, a]}, {b, [b, b]}, {c, [c, c]}, {d, [d, d]}],
        [result(Owner) || Owner <- Owners]
    ).

spawn_owner(Tag) ->
    Self = self(),
    {Pid, Ref} = spawn_monitor(fun() ->
        ok = stunt:new(?MOD, [private]),
        ok = stunt:expect(?MOD, value, 0, Tag),
        Self ! {ready, self()},
        receive
            go -> ok
        end,
        First = ?MOD:value(),
        Child = run(fun ?MOD:value/0),
        exit({done, {Tag, [First, Child]}})
    end),
    receive
        {ready, Pid} -> {Pid, Ref}
    end.

result({Pid, Ref}) ->
    receive
        {'DOWN', Ref, process, Pid, {done, Result}} -> Result
    end.

own_history() ->
    ok = stunt:new(?MOD, [private, passthrough]),
    3 = ?MOD:add(1, 2),
    Other = owned(fun() ->
        ok = stunt:new(?MOD, [private, passthrough]),
        7 = ?MOD:add(3, 4),
        stunt:history(?MOD)
    end),
    Self = self(),
    ?assertMatch([{_, {?MOD, add, [3, 4]}, 7}], Other),
    ?assertMatch([{Self, {?MOD, add, [1, 2]}, 3}], stunt:history(?MOD)),
    ok = stunt:reset(?MOD),
    ?assertEqual([], stunt:history(?MOD)).

own_passthrough() ->
    ok = stunt:new(?MOD, [private, passthrough]),
    Strict = owned(fun() ->
        ok = stunt:new(?MOD, [private]),
        caught(?MOD, add, [1, 2])
    end),
    ?assertMatch({error, {not_mocked, ?MOD, add, 2}, _}, Strict),
    ?assertEqual(3, ?MOD:add(1, 2)).

child() ->
    ok = stunt:new(?MOD, [private]),
    ok = stunt:expect(?MOD, value, 0, mine),
    ?assertEqual(mine, run(fun() -> run(fun ?MOD:value/0) end)),
    Self = self(),
    ?assertMatch([{Pid, _, mine}] when Pid =/= Self, stunt:history(?MOD)).

proc_lib_child() ->
    ok = stunt:new(?MOD, [private]),
    ok = stunt:expect(?MOD, value, 0, mine),
    Self = self(),
    Pid = proc_lib:spawn(fun() -> Self ! {value, ?MOD:value()} end),
    ?assert(is_pid(Pid)),
    ?assertEqual(
        mine,
        receive
            {value, V} -> V
        end
    ).

callers() ->
    Owner = spawn_holder(fun() -> ok = stunt:expect(?MOD, value, 0, mine) end),
    ?assertEqual(
        mine,
        run(fun() ->
            put('$callers', [Owner]),
            ?MOD:value()
        end)
    ).

unowned() ->
    _Owner = spawn_holder(fun() -> ok end),
    {error, Reason, Stack} = run(fun() -> caught(?MOD, value, []) end),
    ?assertMatch({unowned, {?MOD, value, 0}, Pid} when is_pid(Pid), Reason),
    [{_, _, _, Info} | _] = Stack,
    #{general := Message} = stunt:format_error(Reason, Stack),
    ?assertMatch(#{error_info := #{module := stunt}}, maps:from_list(Info)),
    ?assertNotEqual(nomatch, string:find(Message, "stunt:allow")).

allow_pid() ->
    Owner = spawn_holder(fun() -> ok = stunt:expect(?MOD, value, 0, theirs) end),
    Self = self(),
    Stranger = spawn(fun() ->
        receive
            call -> Self ! {value, ?MOD:value()}
        end
    end),
    ok = stunt:allow(?MOD, Owner, Stranger),
    Stranger ! call,
    ?assertEqual(
        theirs,
        receive
            {value, V} -> V
        end
    ).

allow_name() ->
    Owner = spawn_holder(fun() -> ok = stunt:expect(?MOD, value, 0, theirs) end),
    ok = stunt:allow(?MOD, Owner, stunt_private_server),
    ?assertEqual(
        theirs,
        run(fun() ->
            true = register(stunt_private_server, self()),
            ?MOD:value()
        end)
    ).

allow_not_owner() ->
    _Owner = spawn_holder(fun() -> ok end),
    Self = self(),
    ?assertError({not_owner, ?MOD, Self}, stunt:allow(?MOD, Self, self())).

allow_twice() ->
    One = spawn_holder(fun() -> ok end),
    Two = spawn_holder(fun() -> ok end),
    Self = self(),
    ok = stunt:allow(?MOD, One, Self),
    ok = stunt:allow(?MOD, One, Self),
    ?assertError({already_allowed, ?MOD, Self, One}, stunt:allow(?MOD, Two, Self)).

last_owner_exits() ->
    One = spawn_holder(fun() -> ok = stunt:expect(?MOD, value, 0, one) end),
    Two = spawn_holder(fun() -> ok = stunt:expect(?MOD, value, 0, two) end),
    ok = stop(One),
    ?assertEqual({file, "jhn_shadow shadow module"}, code:is_loaded(?MOD)),
    ok = stunt:allow(?MOD, Two, self()),
    ?assertEqual(two, ?MOD:value()),
    ok = stop(Two),
    ?assertNotEqual({file, "jhn_shadow shadow module"}, code:is_loaded(?MOD)),
    ?assertEqual(original, ?MOD:value()),
    ?assertEqual(false, code:is_loaded(hidden_stunt_fixture)).

unload_releases() ->
    Other = spawn_holder(fun() -> ok = stunt:expect(?MOD, value, 0, other) end),
    ok = stunt:new(?MOD, [private]),
    ok = stunt:expect(?MOD, value, 0, mine),
    ok = stunt:unload(?MOD),
    ?assertEqual({file, "jhn_shadow shadow module"}, code:is_loaded(?MOD)),
    ok = stunt:allow(?MOD, Other, self()),
    ?assertEqual(other, ?MOD:value()).

unload_all() ->
    ok = stunt:new(?MOD, [private]),
    ok = stunt:new(stunt_missing, [private]),
    ?assertEqual([?MOD, stunt_missing], lists:sort(stunt:unload())),
    ?assertEqual(original, ?MOD:value()),
    ?assertEqual(false, code:is_loaded(stunt_missing)).

unload_not_owner() ->
    _Owner = spawn_holder(fun() -> ok end),
    Self = self(),
    ?assertError({not_owner, ?MOD, Self}, stunt:unload(?MOD)).

global_refused() ->
    _Owner = spawn_holder(fun() -> ok end),
    ?assertError({private, ?MOD}, stunt:new(?MOD, [])),
    ?assertError({private, ?MOD}, stunt:expect(stunt_fixture, value, 0, x)).

private_replaces_global() ->
    ok = stunt:new(?MOD, []),
    ok = stunt:expect(?MOD, value, 0, global),
    ok = stunt:new(?MOD, [private]),
    ok = stunt:expect(?MOD, value, 0, private),
    ?assertEqual(private, ?MOD:value()),
    ok = stunt:unload(?MOD),
    ?assertEqual(original, ?MOD:value()).

extra_functions() ->
    One = spawn_holder(fun() -> ok = stunt:expect(?MOD, one, fun() -> 1 end) end),
    ok = stunt:new(?MOD, [private]),
    ok = stunt:expect(?MOD, two, fun() -> 2 end),
    ?assertEqual(2, ?MOD:two()),
    ?assertError({not_mocked, ?MOD, one, 0}, ?MOD:one()),
    ok = stunt:unload(?MOD),
    ok = stunt:allow(?MOD, One, self()),
    ?assertEqual(1, ?MOD:one()),
    ok = stop(One),
    ?assertNot(erlang:function_exported(?MOD, one, 0)).

fake() ->
    Owner = spawn_holder(fun() ->
        ok = stunt:new(stunt_missing, [private]),
        ok = stunt:expect(stunt_missing, f, 0, ok)
    end),
    ok = stunt:allow(stunt_missing, Owner, self()),
    ?assertEqual(ok, stunt_missing:f()),
    ok = stop(Owner),
    ?assertEqual(false, code:is_loaded(stunt_missing)).

spawn_holder(Fun) ->
    Self = self(),
    Pid = spawn(fun() ->
        ok = stunt:new(?MOD, [private]),
        ok = Fun(),
        Test = monitor(process, Self),
        Self ! {held, self()},
        receive
            stop -> ok;
            {'DOWN', Test, process, Self, _} -> ok
        end
    end),
    receive
        {held, Pid} -> Pid
    end.

stop(Pid) ->
    Ref = monitor(process, Pid),
    Pid ! stop,
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    end,
    released(Pid).

released(Pid) ->
    case sys:get_state(stunt_owner) of
        #{Pid := _} -> released(Pid);
        #{} -> ok
    end.

caught(Mod, Name, Args) ->
    try apply(Mod, Name, Args) of
        Result -> {ok, Result}
    catch
        Class:Reason:Stack -> {Class, Reason, Stack}
    end.

owned(Fun) ->
    run(Fun).

run(Fun) ->
    Self = self(),
    Ref = make_ref(),
    _ = spawn(fun() -> Self ! {Ref, Fun()} end),
    receive
        {Ref, Result} -> Result
    end.

setup() ->
    ok = stunt_tests:fresh(),
    stunt_tests:from_disk().

cleanup() ->
    ok = stunt_tests:fresh(),
    _ = [stunt_tests:remove(Mod) || Mod <- [hidden_stunt_fixture, stunt_missing]],
    _ = code:purge(?MOD),
    {module, ?MOD} = code:load_file(?MOD),
    ok.
