-module(serve_child_ffi).
-export([sync_logger/0]).

%% Wait until the default logger handler has written what it was given.
sync_logger() ->
    _ = logger_std_h:filesync(default),
    nil.
