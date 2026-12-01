%% Comprehension filters that are guard tests, where an error skips the element.
-module(instrument_filters).
-export([records/1, heads/1, bins/1]).

-record(r, {a, b}).

records(L) -> [R || R <- L, R#r.a == 1].
heads(L) -> [X || X <- L, hd(X) > 1].
bins(L) -> << <<X>> || X <- L, X + 1 > 2 >>.
