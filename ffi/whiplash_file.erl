%% SPDX-License-Identifier: Apache-2.0
%% Cache file sizes and small bodies for one second. Pooka supplies the
%% stdlib's raw metadata and whole-file readers on misses. The streaming
%% producer still reads through its own bounded device.
%% https://www.erlang.org/doc/apps/kernel/file.html#read/2
-module(whiplash_file).
-export([size/2, open/1, read/1, close/1, read_all/2]).

-define(VALID_MS, 1000).
-define(SMALL, 131072).
-define(ENTRIES, 256).
-define(TABLE, whiplash_files).

size(Path, Inspect) ->
    Now = erlang:monotonic_time(millisecond),
    case lookup(Path) of
        {Until, Size, _} when Until > Now ->
            {ok, Size};
        _ ->
            case Inspect(Path) of
                {ok, Size} ->
                    remember(Path, {Now + ?VALID_MS, Size, none}),
                    {ok, Size};
                Error -> Error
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
read_all(Path, Load) ->
    Now = erlang:monotonic_time(millisecond),
    case lookup(Path) of
        {Until, Size, Bytes} when Until > Now, is_binary(Bytes), byte_size(Bytes) =:= Size ->
            {ok, Bytes};
        {Until, Size, _} when Until > Now, Size =< ?SMALL ->
            case Load(Path) of
                {ok, Bytes} when byte_size(Bytes) =:= Size ->
                    remember(Path, {Until, Size, Bytes}),
                    {ok, Bytes};
                Result -> Result
            end;
        _ ->
            Load(Path)
    end.
