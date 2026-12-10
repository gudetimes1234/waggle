-module(waggle_ffi).
-export([append_frame/2, read_frames/1]).

%% Each event is stored as a 4-byte length and its term_to_binary bytes.
%% The file is synced before the call returns, so an appended event survives
%% the whole machine stopping, not only the process.
append_frame(Path, Term) ->
    ok = filelib:ensure_dir(Path),
    Bin = term_to_binary(Term),
    {ok, F} = file:open(Path, [append, raw, binary]),
    try
        ok = file:write(F, [<<(byte_size(Bin)):32>>, Bin]),
        ok = file:datasync(F)
    after
        file:close(F)
    end,
    nil.

%% A missing file is an empty log. A frame cut short at the end (the machine
%% stopped mid-write) is ignored: that event was never acknowledged.
read_frames(Path) ->
    case file:read_file(Path) of
        {ok, Bin} -> frames(Bin, []);
        {error, enoent} -> []
    end.

frames(<<Size:32, Bin:Size/binary, Rest/binary>>, Acc) ->
    frames(Rest, [binary_to_term(Bin) | Acc]);
frames(_, Acc) ->
    lists:reverse(Acc).
