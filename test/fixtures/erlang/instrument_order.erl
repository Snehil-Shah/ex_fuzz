%% A compare function whose arguments both have side effects.
-module(instrument_order).
-export([lookup/1]).

lookup(K) -> 'Elixir.Map':get(#{<<"ab">> => self() ! value}, self() ! K).
