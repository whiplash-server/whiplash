%% SPDX-License-Identifier: Apache-2.0
%% Bounded filesystem primitives only. Pooka owns streaming, socket writes,
%% backpressure and response framing. These handles belong to their producer.
%% https://www.erlang.org/doc/apps/kernel/file.html#read/2
-module(whiplash_file).
-include_lib("kernel/include/file.hrl").
-export([size/1, open/1, read/1, close/1, read_all/1]).

%% The server remembers what it learnt about a file for one second, like
%% nginx's open_file_cache: its size and modification time, and the bytes of a
%% file up to 128 KiB (so at most 32 MiB in all). Contents are only reused while the remembered size and
%% time are current, so a changed file is seen within a second. One public ETS
%% table serves every connection and stream worker; it holds at most 256 files
%% and is emptied when full. Binaries over 64 bytes are shared, not copied.
-define(VALID_MS, 1000).
-define(SMALL, 131072).
-define(ENTRIES, 256).
-define(TABLE, whiplash_files).

size(Path) ->
    case info(Path) of
        {ok, {Size, _}} -> {ok, Size};
        {error, Reason} -> {error, Reason}
    end.

info(Path) ->
    Now = erlang:monotonic_time(millisecond),
    case lookup(Path) of
        {Until, Size, Mtime, _} when Until > Now -> {ok, {Size, Mtime}};
        _ ->
            %% raw: ask the operating system directly. Without it every call
            %% queues behind OTP's single file server process.
            case file:read_file_info(Path, [raw, {time, posix}]) of
                {ok, #file_info{type = regular, size = Size, mtime = Mtime}} ->
                    remember(Path, {Now + ?VALID_MS, Size, Mtime, none}),
                    {ok, {Size, Mtime}};
                {ok, _} -> {error, <<"not a regular file">>};
                {error, Reason} -> {error, atom_to_binary(Reason)}
            end
    end.

lookup(Path) ->
    try ets:lookup(?TABLE, Path) of
        [{_, Entry}] -> Entry;
        [] -> none
    catch error:badarg -> table(), none
    end.

remember(Path, Entry) ->
    try
        case ets:info(?TABLE, size) >= ?ENTRIES of
            true -> ets:delete_all_objects(?TABLE);
            false -> ok
        end,
        ets:insert(?TABLE, {Path, Entry})
    catch error:badarg -> table()
    end,
    ok.

%% The table belongs to a process that lives as long as the VM, so no
%% connection's exit can take it away. Two first callers may race; the
%% loser's creation fails harmlessly.
table() ->
    case ets:whereis(?TABLE) of
        undefined ->
            Self = self(),
            Owner = spawn(fun() ->
                try ets:new(?TABLE, [named_table, public, set, {read_concurrency, true}]) of
                    _ -> Self ! {?TABLE, ready}, receive stop -> ok end
                catch error:badarg -> Self ! {?TABLE, ready}
                end
            end),
            receive {?TABLE, ready} -> ok after 1000 -> exit(Owner, kill), ok end;
        _ -> ok
    end.

open(Path) ->
    case file:open(Path, [read, raw, binary, {read_ahead, 65536}]) of
        {ok, File} -> {ok, File};
        {error, Reason} -> {error, atom_to_binary(Reason)}
    end.
read(File) ->
    case file:read(File, 65536) of
        {ok, Bytes} -> {ok, {some, Bytes}};
        eof -> {ok, none};
        {error, Reason} -> {error, atom_to_binary(Reason)}
    end.
close(File) -> file:close(File), nil.
read_all(Path) ->
    Now = erlang:monotonic_time(millisecond),
    case lookup(Path) of
        {Until, Size, _, Bytes} when Until > Now, is_binary(Bytes), byte_size(Bytes) =:= Size ->
            {ok, Bytes};
        {Until, Size, Mtime, _} when Until > Now ->
            case file:read_file(Path, [raw]) of
                {ok, Bytes} when byte_size(Bytes) =:= Size, Size =< ?SMALL ->
                    remember(Path, {Until, Size, Mtime, Bytes}),
                    {ok, Bytes};
                {ok, Bytes} -> {ok, Bytes};
                {error, Reason} -> {error, atom_to_binary(Reason)}
            end;
        _ ->
            case file:read_file(Path, [raw]) of
                {ok, Bytes} -> {ok, Bytes};
                {error, Reason} -> {error, atom_to_binary(Reason)}
            end
    end.
