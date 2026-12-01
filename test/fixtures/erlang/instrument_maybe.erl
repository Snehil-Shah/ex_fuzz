%% A pattern in a `maybe` match.
-module(instrument_maybe).
-export([maybes/1]).

maybes(X) ->
    maybe
        {ok, <<"GO", _/binary>> = Bin} ?= X,
        Bin
    else
        _ -> no
    end.
