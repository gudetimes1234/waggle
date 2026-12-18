-module(docs_test_ffi).
-export([read_file/1, guides/0, sample_modules/1]).

%% The file's text, or Error(Nil).
read_file(Path) ->
    case file:read_file(Path) of
        {ok, Bin} -> {ok, Bin};
        {error, _} -> {error, nil}
    end.

%% README.md and every guide under docs/, sorted.
guides() ->
    [unicode:characters_to_binary(P)
     || P <- ["README.md" | lists:sort(filelib:wildcard("docs/*.md"))]].

%% test/docs/Name.gleam and any test/docs/Name_*.gleam, sorted.
sample_modules(Name) ->
    N = unicode:characters_to_list(Name),
    [unicode:characters_to_binary(P)
     || P <- lists:sort(filelib:wildcard("test/docs/" ++ N ++ ".gleam")
                        ++ filelib:wildcard("test/docs/" ++ N ++ "_*.gleam"))].
