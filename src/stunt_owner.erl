-module(stunt_owner).
-moduledoc false.
-behaviour(gen_server).

-export([ensure/0, claim/3, release/2, allow/3, rebuild/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-type request() ::
    {claim, module(), pid(), boolean()}
    | {release, module(), pid()}
    | {allow, module(), pid(), pid() | atom()}
    | {rebuild, module()}.

-spec ensure() -> ok.
ensure() ->
    case whereis(?MODULE) of
        undefined ->
            case gen_server:start({local, ?MODULE}, ?MODULE, [], []) of
                {ok, _} -> ok;
                {error, {already_started, _}} -> ok
            end;
        _ ->
            ok
    end.

-spec claim(module(), pid(), boolean()) -> ok.
claim(Mod, Pid, Passthrough) ->
    request({claim, Mod, Pid, Passthrough}).

-spec release(module(), pid()) -> ok.
release(Mod, Pid) ->
    request({release, Mod, Pid}).

-spec allow(module(), pid(), pid() | atom()) -> ok.
allow(Mod, Owner, Allowed) ->
    request({allow, Mod, Owner, Allowed}).

-spec rebuild(module()) -> ok.
rebuild(Mod) ->
    request({rebuild, Mod}).

request(Request) ->
    ok = ensure(),
    case gen_server:call(?MODULE, Request, infinity) of
        ok -> ok;
        {raise, Class, Reason, Stack} -> erlang:raise(Class, Reason, Stack)
    end.

-spec init([]) -> {ok, #{pid() => reference()}}.
init([]) ->
    Init = whereis(init),
    true = is_pid(Init) andalso group_leader(Init, self()),
    _ = ets:new(stunt, [named_table, public, ordered_set, {read_concurrency, true}]),
    {ok, #{}}.

-spec handle_call(request(), gen_server:from(), #{pid() => reference()}) ->
    {reply, ok | {raise, error | exit | throw, term(), list()}, #{pid() => reference()}}.
handle_call({claim, Mod, Pid, Passthrough}, _From, Monitors) ->
    case run(fun() -> stunt:claimed(Mod, Pid, Passthrough) end) of
        ok -> {reply, ok, watch(Pid, Monitors)};
        Raise -> {reply, Raise, Monitors}
    end;
handle_call({release, Mod, Pid}, _From, Monitors) ->
    Reply = run(fun() -> stunt:released(Mod, Pid) end),
    {reply, Reply, unwatch(Pid, Monitors)};
handle_call({allow, Mod, Owner, Allowed}, _From, Monitors) ->
    {reply, run(fun() -> stunt:allowed(Mod, Owner, Allowed) end), Monitors};
handle_call({rebuild, Mod}, _From, Monitors) ->
    {reply, run(fun() -> stunt:rebuilt(Mod) end), Monitors}.

-spec handle_cast(term(), #{pid() => reference()}) -> {noreply, #{pid() => reference()}}.
handle_cast(_, Monitors) ->
    {noreply, Monitors}.

-spec handle_info(term(), #{pid() => reference()}) -> {noreply, #{pid() => reference()}}.
handle_info({'DOWN', _, process, Pid, _}, Monitors) when is_pid(Pid) ->
    _ = [run(fun() -> stunt:released(Mod, Pid) end) || Mod <- stunt:owned(Pid)],
    {noreply, maps:remove(Pid, Monitors)};
handle_info(_, Monitors) ->
    {noreply, Monitors}.

run(Fun) ->
    try Fun() of
        ok -> ok
    catch
        Class:Reason:Stack -> {raise, Class, Reason, Stack}
    end.

watch(Pid, Monitors) when is_map_key(Pid, Monitors) ->
    Monitors;
watch(Pid, Monitors) ->
    Monitors#{Pid => monitor(process, Pid)}.

unwatch(Pid, Monitors) ->
    case {stunt:owned(Pid), Monitors} of
        {[], #{Pid := Ref}} ->
            true = demonitor(Ref, [flush]),
            maps:remove(Pid, Monitors);
        _ ->
            Monitors
    end.
