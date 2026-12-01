%% A literal in a catch clause's pattern.
-module(instrument_catch).
-export([catches/1]).

catches(X) ->
    try throw(X)
    catch
        throw:<<"stop">> -> stopped;
        throw:Other -> Other
    end.
