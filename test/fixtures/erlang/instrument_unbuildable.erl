%% Constant binaries that can't be built.
-module(instrument_unbuildable).
-export([surrogate/1, compare/1, huge/1]).

surrogate(<<16#D800/utf8>>) -> a;
surrogate(_) -> b.

compare(X) -> X == <<16#D800/utf8, "abc">>.

huge(<<X:4611686018427387904>>) when X == 1 -> a;
huge(_) -> b.
