-module(stunt_fixture).

-export([name/0, self_call/0, value/0, add/2, crash/1]).

name() -> ?MODULE.

self_call() -> ?MODULE:value().

value() -> original.

add(A, B) -> A + B.

crash(Reason) -> erlang:error(Reason).
