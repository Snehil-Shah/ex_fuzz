%% A module whose on_load succeeds only once, as a NIF library refuses to load twice.
-module(instrument_on_load).
-on_load(init/0).

init() ->
    case persistent_term:get({?MODULE, loaded}, false) of
        false -> persistent_term:put({?MODULE, loaded}, true), ok;
        true -> {error, already_loaded}
    end.
