%% SPDX-License-Identifier: Apache-2.0
%% Only OTP's cryptographic and base64 primitives live here. Handshake policy
%% and frame parsing stay in Pooka (RFC 6455 sections 4.2.2 and 11.3.1).
-module(whiplash_websocket_crypto).
-export([accept/1, valid_key/1, inflate/4, deflate/3]).

accept(Key) ->
    base64:encode(crypto:hash(sha,
        <<Key/binary, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11">>)).

valid_key(Key) ->
    try base64:decode(Key) of
        Bytes when byte_size(Bytes) =:= 16 -> base64:encode(Bytes) =:= Key;
        _ -> false
    catch error:_ -> false
    end.


%% Each call closes its zlib handle, including errors. Carrying the bounded
%% dictionary as bytes keeps the Pooka state independent of mutable resources.
%% safeInflate limits allocation per step; test the budget before retaining it.
%% https://www.erlang.org/doc/apps/erts/zlib.html#safeInflate/2
inflate(Data, Dictionary, Window, Limit) when Window >= 8, Window =< 15, Limit >= 0 ->
    inflate_message(<<Data/binary, 0, 0, 255, 255>>, Dictionary, Window, Limit, 128, []);
inflate(_, _, _, _) -> {error, 1002}.

%% BFINAL may end a DEFLATE stream inside one WebSocket message. OTP's
%% automatic reset clears its dictionary. Keep it explicitly instead: the
%% common sync-flush path needs one inflate, and the uncommon final-stream
%% path finds the exact byte boundary with bounded probes. This needs no
%% private zlib state or new NIF, and preserves takeover across BFINAL.
%% RFC 7692 7.2.1 permits mixed BFINAL values; 7.2.2 retains the LZ77 window.
inflate_message(_Wire, _Dictionary, _Window, _Limit, 0, _Acc) -> {error, 1008};
inflate_message(Wire, Dictionary, Window, Limit, Remaining, Acc) ->
    case inflate_flush(Wire, Dictionary, Window, Limit) of
        {ok, Plain} ->
            {ok, {iolist_to_binary(lists:reverse([Plain | Acc])),
                  history(Dictionary, Plain, Window)}};
        {error, 1009} -> {error, 1009};
        {error, _} ->
            case find_end(Wire, Dictionary, Window, Limit, 1, byte_size(Wire)) of
                {ok, Size, Plain} when Size < byte_size(Wire) ->
                    <<_:Size/binary, Rest/binary>> = Wire,
                    inflate_message(Rest, history(Dictionary, Plain, Window), Window,
                        Limit - byte_size(Plain), Remaining - 1, [Plain | Acc]);
                {error, 1009} -> {error, 1009};
                _ -> {error, 1002}
            end
    end.

inflate_flush(Wire, Dictionary, Window, Limit) when byte_size(Wire) >= 5 ->
    Size = byte_size(Wire) - 4,
    case Wire of
        <<Data:Size/binary, 0, 0, 255, 255>> ->
            Z = zlib:open(),
            try
                init_inflate(Z, Dictionary, Window),
                case inflate_chunks(Z, Data, Limit, 0, []) of
                    {ok, Plain} ->
                        %% Trailer octets belong to an empty block, not data.
                        {ok, <<>>} = inflate_chunks(Z, <<0, 0, 255, 255>>, 0, 0, []),
                        {ok, <<>>} = inflate_chunks(Z, <<1, 0, 0, 255, 255>>, 0, 0, []),
                        ok = zlib:inflateEnd(Z),
                        {ok, Plain};
                    Error -> Error
                end
            catch error:_ -> {error, 1002}
            after zlib:close(Z)
            end;
        _ -> {error, 1002}
    end;
inflate_flush(_, _, _, _) -> {error, 1002}.

init_inflate(Z, Dictionary, Window) ->
    ok = zlib:inflateInit(Z, -Window, error),
    case Dictionary of <<>> -> ok; _ -> ok = zlib:inflateSetDictionary(Z, Dictionary) end.

%% An exact final stream makes inflateEnd succeed. Before its boundary the
%% input is incomplete; after it the error EOS policy sees trailing bytes.
%% Binary search bounds repeated decompression, and every probe is capped.
find_end(_Wire, _Dictionary, _Window, _Limit, Low, High) when Low > High -> {error, 1002};
find_end(Wire, Dictionary, Window, Limit, Low, High) ->
    Size = (Low + High) div 2,
    <<Prefix:Size/binary, _/binary>> = Wire,
    case probe_end(Prefix, Dictionary, Window, Limit) of
        {ok, Plain} -> {ok, Size, Plain};
        incomplete -> find_end(Wire, Dictionary, Window, Limit, Size + 1, High);
        trailing -> find_end(Wire, Dictionary, Window, Limit, Low, Size - 1);
        Error -> Error
    end.

probe_end(Data, Dictionary, Window, Limit) ->
    Z = zlib:open(),
    try
        init_inflate(Z, Dictionary, Window),
        case inflate_chunks(Z, Data, Limit, 0, []) of
            {ok, Plain} ->
                try zlib:inflateEnd(Z) of
                    ok -> {ok, Plain}
                catch error:_ -> incomplete
                end;
            Error -> Error
        end
    catch error:_ -> trailing
    after zlib:close(Z)
    end.

history(Dictionary, <<>>, _Window) -> Dictionary;
history(Dictionary, Data, Window) ->
    Bytes = <<Dictionary/binary, Data/binary>>,
    Keep = min(byte_size(Bytes), 1 bsl Window),
    binary:copy(binary:part(Bytes, byte_size(Bytes) - Keep, Keep)).

inflate_chunks(Z, Data, Limit, Size, Acc) ->
    case zlib:safeInflate(Z, Data) of
        {State, Output} when State =:= continue; State =:= finished ->
            Next = Size + iolist_size(Output),
            case Next > Limit of
                true -> {error, 1009};
                false when State =:= finished -> {ok, iolist_to_binary(lists:reverse([Output | Acc]))};
                false -> inflate_chunks(Z, <<>>, Limit, Next, [Output | Acc])
            end;
        _ -> {error, 1002}
    end.

deflate(Data, Dictionary, Window) when Window >= 9, Window =< 15 ->
    Z = zlib:open(),
    try
        ok = zlib:deflateInit(Z, default, deflated, -Window, 8, default),
        case Dictionary of <<>> -> ok; _ -> zlib:deflateSetDictionary(Z, Dictionary) end,
        Bytes = iolist_to_binary(zlib:deflate(Z, Data, sync)),
        Size = byte_size(Bytes) - 4,
        <<Payload:Size/binary, 0, 0, 255, 255>> = Bytes,
        {ok, {Payload, history(Dictionary, Data, Window)}}
    catch error:_ -> {error, 1002}
    after zlib:close(Z)
    end;
deflate(_, _, _) -> {error, 1002}.
