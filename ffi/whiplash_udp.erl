%% SPDX-License-Identifier: Apache-2.0
%% UDP primitives for HTTP/3: a socket, passive reads with a deadline, and
%% writes from any process. Routing, QUIC and HTTP/3 stay in Pooka. OTP's
%% socket module sends through a NIF: no port, no address lookup and no
%% option encoding per datagram, which gen_udp spends on each.
%% Addresses stay {Ip, Port} tuples.
%% https://www.erlang.org/doc/apps/kernel/socket.html
-module(whiplash_udp).
-export([open/2, recv/2, send/3, close/1, now/0, inbox/3, token/4, check_token/4,
         address_token/3, check_address_token/4]).

open(Address, Port) ->
    case inet:parse_address(binary_to_list(Address)) of
        {ok, Ip} ->
            Family = case tuple_size(Ip) of 8 -> inet6; _ -> inet end,
            case socket:open(Family, dgram, udp) of
                {ok, Socket} ->
                    ok = socket:setopt(Socket, {socket, reuseaddr}, true),
                    _ = socket:setopt(Socket, {socket, rcvbuf}, 4194304),
                    _ = socket:setopt(Socket, {socket, sndbuf}, 4194304),
                    case socket:bind(Socket, #{family => Family, addr => Ip, port => Port}) of
                        ok -> {ok, Socket};
                        {error, Reason} -> socket:close(Socket), {error, reason(Reason)}
                    end;
                {error, Reason} -> {error, reason(Reason)}
            end;
        {error, _} -> {error, <<"invalid address">>}
    end.

recv(Socket, Timeout) ->
    case socket:recvfrom(Socket, 0, Timeout) of
        {ok, {#{addr := Ip, port := Port}, Data}} -> {ok, {{Ip, Port}, Data}};
        {error, timeout} -> {error, <<"timeout">>};
        {error, Reason} -> {error, reason(Reason)}
    end.

send(Socket, {Ip, Port}, Data) ->
    Family = case tuple_size(Ip) of 8 -> inet6; _ -> inet end,
    case socket:sendto(Socket, Data, #{family => Family, addr => Ip, port => Port}) of
        ok -> {ok, nil};
        {error, Reason} -> {error, reason(Reason)}
    end.

close(Socket) -> socket:close(Socket), nil.

reason(Reason) when is_atom(Reason) -> atom_to_binary(Reason);
reason(Reason) -> iolist_to_binary(io_lib:format("~p", [Reason])).

now() -> erlang:monotonic_time(millisecond).

%% A typed mailbox for an HTTP/3 connection process: application messages and
%% linked-process exits, as for a TCP connection but with no socket. The
%% reference stands for a socket no message will ever name.
inbox(Exited, Create, Timer) ->
    Never = fun(_) -> erlang:error(whiplash_no_socket) end,
    whiplash_tcp:events(make_ref(), Never, Never, Exited, Create, Timer).

%% A Retry token (RFC 9000 section 8.1.2): kind 0, when it was made, the
%% client's original destination connection ID, and an HMAC over all of them
%% and the client's address (IP and port) under the listener's secret, so only
%% that address can use it.
token(Secret, Address, Original, Now) ->
    Body = <<0, Now:64/signed, (byte_size(Original)), Original/binary>>,
    <<Body/binary, (mac(Secret, Address, Body))/binary>>.

%% The original destination ID of a Retry token made for this address in the
%% last ten seconds.
check_token(Secret, Address, Token, Now) ->
    case Token of
        <<0, Made:64/signed, Size, Original:Size/binary, Mac:16/binary>>
          when Made =< Now, Now - Made =< 10000 ->
            Body = <<0, Made:64/signed, Size, Original/binary>>,
            case crypto:hash_equals(Mac, mac(Secret, Address, Body)) of
                true -> {ok, Original};
                false -> {error, nil}
            end;
        _ -> {error, nil}
    end.

%% A NEW_TOKEN token (RFC 9000 section 8.1.3): kind 1, when it was made, and
%% an HMAC with the client's IP only, since a later connection comes from
%% another port. It lets that IP skip Retry for a day.
address_token({Ip, _Port}, Secret, Now) ->
    Body = <<1, Now:64/signed>>,
    <<Body/binary, (mac(Secret, Ip, Body))/binary>>.

check_address_token(Secret, {Ip, _Port}, Token, Now) ->
    case Token of
        <<1, Made:64/signed, Mac:16/binary>> when Made =< Now, Now - Made =< 86400000 ->
            crypto:hash_equals(Mac, mac(Secret, Ip, <<1, Made:64/signed>>));
        _ -> false
    end.

mac(Secret, Address, Body) ->
    <<Mac:16/binary, _/binary>> = crypto:mac(hmac, sha256, Secret,
                                             [term_to_binary(Address), Body]),
    Mac.
