%% SPDX-License-Identifier: Apache-2.0
%% The operating-system boundary, not an HTTP server in disguise. In passive
%% mode an accepted socket belongs to its acceptor until controlling_process/2
%% gives it to the connection worker. Closing an owner's process closes its ports.
%% https://www.erlang.org/doc/apps/kernel/gen_tcp.html#controlling_process/2
-module(whiplash_tcp).
-export([listen/2, accept/1, connect/1, recv/2, idle/4, doze/2, roused/3, woke/4, send_parts/3, send/3, transfer/2, close/1,
         port/1, unique/0, now/0, arm/1, events/6,
         listen_tls/4, connect_tls/3, negotiated/1, passive/1, send_file/4, credit/1, date/0]).

%% The address is text from the application ("127.0.0.1", "::"); inet
%% parses both families, and IPv6 needs the inet6 option beside it.
%% https://www.erlang.org/doc/apps/kernel/inet.html#parse_address/1
bind(Address) ->
    case inet:parse_address(binary_to_list(Address)) of
        {ok, Ip} when tuple_size(Ip) =:= 8 -> {ok, [inet6, {ip, Ip}]};
        {ok, Ip} -> {ok, [inet, {ip, Ip}]};
        {error, _} -> {error, <<"invalid address">>}
    end.

%% Reads fill a 32 KiB buffer, so a request with a body of several KiB arrives
%% in one read; a read that fills it is drained further (drain/2). OTP keeps
%% the buffer for the socket's life, so it stays this size: 256 KiB would cost
%% each idle connection a quarter of a MiB, and OTP's 9 KiB default is about a
%% tenth slower on bodies.
listen(Address, Port) ->
    case bind(Address) of
        {ok, Bind} -> result(gen_tcp:listen(Port, Bind ++ [binary, {packet, raw}, {active, false},
        {reuseaddr, true}, {nodelay, true}, {backlog, 1024}, {buffer, 32768},
        {send_timeout, 5000}, {send_timeout_close, true}]));
        Error -> Error
    end.
%% A failed TLS handshake is one bad client, not a failed acceptor. Return
%% a distinguished transient error; the Pooka accept loop keeps listening.
accept({ssl, Listener}) ->
    case ssl:transport_accept(Listener, 1000) of
        {ok, Client} ->
            case ssl:handshake(Client, 5000) of
                {ok, Secure} -> {ok, {ssl, Secure}};
                {error, _} -> ssl:close(Client), {error, <<"handshake">>}
            end;
        Error -> result(Error)
    end;
accept(Listener) -> result(gen_tcp:accept(Listener, 1000)).
connect(Port) -> result(gen_tcp:connect({127,0,0,1}, Port,
    [binary, {packet, raw}, {active, false}, {nodelay, true}], 2000)).
recv({ssl, Socket}, Timeout) -> result(ssl:recv(Socket, 0, Timeout));
recv(Socket, Timeout) ->
    case gen_tcp:recv(Socket, 0, Timeout) of
        {ok, Bytes} -> result(compact({ok, drain(Socket, Bytes)}));
        %% A drain that met the peer's close leaves the socket closed: the next
        %% read says enotconn, and means the same.
        {error, enotconn} -> {error, <<"closed">>};
        Other -> result(Other)
    end.

%% A read that filled the whole 32 KiB buffer means more is waiting: take it
%% now, up to 256 KiB, so one round of parsing and one write serve all of it.
%% The buffer itself stays small, because OTP keeps it for the socket's life.
drain(Socket, Bytes) when byte_size(Bytes) >= 32768, byte_size(Bytes) < 262144 ->
    case gen_tcp:recv(Socket, 0, 0) of
        {ok, More} -> drain(Socket, <<Bytes/binary, More/binary>>);
        _ -> Bytes
    end;
drain(_, Bytes) -> Bytes.

%% A short read arrives in a binary sized for the whole 32 KiB read buffer,
%% and any slice a connection keeps holds all of it. Short reads are copied
%% into a binary of their own size instead; copying a few hundred bytes is
%% cheaper than holding 32 KiB per idle connection.
compact({ok, Bytes}) when byte_size(Bytes) < 2048 -> {ok, binary:copy(Bytes)};
compact(Other) -> Other.
%% Wait for bytes like recv/2; once `Wait` milliseconds pass with nothing,
%% the process hibernates (its heap shrinks to what it needs) until bytes, a
%% close, or the deadline arrive, and `Continue` is called with what came.
%% Hibernation discards the call stack: callers must call this last.
%% https://www.erlang.org/doc/apps/erts/erlang.html#hibernate/3
idle(Socket, Wait, Left, Continue) when Left =< Wait ->
    Continue(recv(Socket, Left));
idle(Socket, Wait, Left, Continue) ->
    case recv(Socket, Wait) of
        {error, <<"timeout">>} ->
            %% An idle connection holds no large read buffer; woke/4 restores it.
                    case arm(Socket) of
                {ok, nil} ->
                    Timer = erlang:start_timer(Left - Wait, self(), whiplash_idle),
                    erlang:hibernate(?MODULE, woke, [Socket, Timer, Continue, nil]);
                Error -> Continue(Error)
            end;
        Other -> Continue(Other)
    end.

%% Hibernate until any message arrives or `Left` milliseconds pass, then call
%% `Continue` with whether time ran out. For processes whose events all come
%% through the mailbox, like an HTTP/2 connection. Callers must call this last.
doze(Left, Continue) ->
    Timer = erlang:start_timer(Left, self(), whiplash_doze),
    erlang:hibernate(?MODULE, roused, [Timer, Continue, nil]).

roused(Timer, Continue, nil) ->
    TimedOut = case erlang:cancel_timer(Timer) of
        false -> receive {timeout, Timer, whiplash_doze} -> true after 0 -> true end;
        _ -> false
    end,
    Continue(TimedOut).

woke(Socket, Timer, Continue, nil) ->
    Handle = case Socket of {ssl, Secure} -> Secure; _ -> Socket end,
    Result = receive
        {tcp, Handle, Bytes} -> {ok, Bytes};
        {ssl, Handle, Bytes} -> {ok, Bytes};
        {tcp_closed, Handle} -> {error, <<"closed">>};
        {ssl_closed, Handle} -> {error, <<"closed">>};
        {tcp_error, Handle, Reason} -> {error, reason_text(Reason)};
        {ssl_error, Handle, Reason} -> {error, reason_text(Reason)};
        {timeout, Timer, whiplash_idle} -> {error, <<"timeout">>}
    end,
    erlang:cancel_timer(Timer),
    receive {timeout, Timer, whiplash_idle} -> ok after 0 -> ok end,
    passive(Socket),
    Continue(Result).
%% gen_tcp accepts an iolist: no full response concatenation is needed.
%% https://www.erlang.org/doc/apps/kernel/gen_tcp.html#send/2
send({ssl, Socket}, Head, Body) -> result(ssl:send(Socket, [Head, Body]));
send(Socket, Head, Body) -> result(gen_tcp:send(Socket, [Head, Body])).
%% A head and a list of parts in one write: a Pooka list of binaries is an
%% iolist, so the parts are not joined first.
send_parts({ssl, Socket}, Head, Parts) -> result(ssl:send(Socket, [Head | Parts]));
send_parts(Socket, Head, Parts) -> result(gen_tcp:send(Socket, [Head | Parts])).
%% The kernel copies a regular file to a cleartext socket after the head.
%% TLS must encrypt in user space, so it reports unsupported and the caller
%% streams instead. A short copy (the file shrank) is an error.
send_file({ssl, _}, _Head, _Path, _Size) -> {error, <<"unsupported">>};
send_file(Socket, Head, Path, Size) ->
    case gen_tcp:send(Socket, Head) of
        ok ->
            case file:sendfile(Path, Socket) of
                {ok, Size} -> {ok, nil};
                {ok, _} -> {error, <<"file changed while sending">>};
                {error, Reason} -> {error, reason_text(Reason)}
            end;
        {error, Reason} -> {error, reason_text(Reason)}
    end.
transfer({ssl, Socket}, Owner) -> result(ssl:controlling_process(Socket, Owner));
transfer(Socket, Owner) -> result(gen_tcp:controlling_process(Socket, Owner)).
close({ssl, Socket}) -> ssl:close(Socket), nil;
close(Socket) -> gen_tcp:close(Socket), nil.
port({ssl, Socket}) -> socket_port(ssl:sockname(Socket));
port(Socket) -> socket_port(inet:sockname(Socket)).
socket_port(Address) ->
    case Address of
        {ok, {_, Port}} -> {ok, Port};
        {error, Reason} -> {error, atom_to_binary(Reason)}
    end.
unique() -> erlang:unique_integer([positive, monotonic]).
now() -> erlang:monotonic_time(millisecond).
result(ok) -> {ok, nil};
result({ok, Value}) -> {ok, Value};
result({error, Reason}) -> {error, reason_text(Reason)}.
%% Every stream worker's exit passes here; ordinary ones must not format terms.
reason_text(normal) -> <<"normal">>;
reason_text(killed) -> <<"killed">>;
reason_text(Reason) when is_atom(Reason) -> atom_to_binary(Reason);
reason_text(Reason) -> iolist_to_binary(io_lib:format("~tp", [Reason])).


%% Active-once bounds incoming deliveries without a polling reader process.
%% The fresh tag keeps typed application replies separate from arbitrary mail.
%% Linked exits are intentionally exposed: Pooka owns worker/parent lifecycle.
%% https://www.erlang.org/doc/apps/erts/erlang.html#process_flag/2
%% https://www.erlang.org/doc/apps/kernel/inet.html#setopts/2
arm({ssl, Socket}) -> result(ssl:setopts(Socket, [{active, once}]));
arm(Socket) -> result(inet:setopts(Socket, [{active, once}])).
events(Socket, Data, Closed, Exited, Create, Timer) ->
    Owner = self(),
    Handle = case Socket of {ssl, Secure} -> Secure; _ -> Socket end,
    Tag = make_ref(),
    Post = fun(Message) -> Owner ! {Tag, Message}, nil end,
    Read = fun(Timeout) ->
        case self() =:= Owner of
            true -> read_event(Handle, Tag, max(0, Timeout), Data, Closed, Exited);
            false -> erlang:error(whiplash_not_owner)
        end
    end,
    Create(Post, Read,
        fun() -> {some, Message} = Read(infinity), Message end,
        fun() ->
            case is_process_alive(Owner) of
                true -> {some, Owner};
                false -> none
            end
        end,
        fun(Delay, Message) ->
            Ref = erlang:send_after(max(0, Delay), Owner, {Tag, Message}),
            Timer(fun() -> erlang:cancel_timer(Ref) =/= false end,
                fun() ->
                    case erlang:read_timer(Ref) of
                        false -> none;
                        Left -> {some, Left}
                    end
                end)
        end,
        fun(_Pid, Message) -> Post(Message) end).

read_event(Socket, Tag, Timeout, Data, Closed, Exited) ->
    receive
        {Tag, Message} -> {some, Message};
        {tcp, Socket, Bytes} -> {some, Data(drain(Socket, Bytes))};
        {tcp_closed, Socket} -> {some, Closed(<<"closed">>)};
        {tcp_error, Socket, Reason} -> {some, Closed(atom_to_binary(Reason))};
        {ssl, Socket, Bytes} -> {some, Data(Bytes)};
        {ssl_closed, Socket} -> {some, Closed(<<"closed">>)};
        {ssl_error, Socket, Reason} -> {some, Closed(reason_text(Reason))};
        {'EXIT', Pid, Reason} -> {some, Exited(Pid, reason_text(Reason))}
    after Timeout -> none
    end.


%% TLS versions and certificate verification use OTP's maintained primitives.
%% Protocol and application policy remain in the Pooka connection process.
%% https://www.erlang.org/doc/apps/ssl/ssl.html#listen/2
listen_tls(Address, Port, Certificate, Key) ->
    case {bind(Address), application:ensure_all_started(ssl)} of
        {{error, _} = Error, _} -> Error;
        {{ok, Bind}, {ok, _}} -> wrap_ssl(ssl:listen(Port, Bind ++ [binary, {packet, raw}, {active, false},
            {reuseaddr, true}, {nodelay, true}, {backlog, 1024}, {buffer, 32768},
            {send_timeout, 5000}, {send_timeout_close, true},
            {certfile, binary_to_list(Certificate)}, {keyfile, binary_to_list(Key)},
            {versions, ['tlsv1.3', 'tlsv1.2']},
            {alpn_preferred_protocols, [<<"h2">>, <<"http/1.1">>]}]));
        {_, Error} -> result(Error)
    end.

connect_tls(Port, Certificate, Protocols) ->
    Alpn = case Protocols of [] -> []; _ -> [{alpn_advertised_protocols, Protocols}] end,
    case application:ensure_all_started(ssl) of
        {ok, _} -> wrap_ssl(ssl:connect("localhost", Port, [binary, {packet, raw},
            {active, false}, {nodelay, true}, {verify, verify_peer},
            {cacertfile, binary_to_list(Certificate)},
            {server_name_indication, "localhost"},
            {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}
            | Alpn], 3000));
        Error -> result(Error)
    end.

wrap_ssl({ok, Socket}) -> {ok, {ssl, Socket}};
wrap_ssl(Error) -> result(Error).

negotiated({ssl, Socket}) ->
    case ssl:negotiated_protocol(Socket) of
        {ok, Protocol} -> {some, Protocol};
        {error, protocol_not_negotiated} -> {some, <<"http/1.1">>};
        {error, _} -> {some, <<"closed">>}
    end;
negotiated(_) -> none.


%% Switching modes must not lose a delivery already in the owner's mailbox.
%% Match only this socket's transport messages; typed replies and EXITs stay put.
passive({ssl, Socket}) ->
    case ssl:setopts(Socket, [{active, false}]) of
        ok -> passive_data(Socket, []);
        Error -> result(Error)
    end;
passive(Socket) ->
    case inet:setopts(Socket, [{active, false}]) of
        ok -> passive_data(Socket, []);
        Error -> result(Error)
    end.
passive_data(Socket, Acc) ->
    receive
        {tcp, Socket, Data} -> passive_data(Socket, [Data | Acc]);
        {ssl, Socket, Data} -> passive_data(Socket, [Data | Acc]);
        {tcp_closed, Socket} -> {error, <<"closed">>};
        {ssl_closed, Socket} -> {error, <<"closed">>};
        {tcp_error, Socket, Reason} -> {error, reason_text(Reason)};
        {ssl_error, Socket, Reason} -> {error, reason_text(Reason)}
    after 0 -> {ok, iolist_to_binary(lists:reverse(Acc))}
    end.

%% A producer's count of unacknowledged chunks, kept in its own process
%% dictionary: process-local and free, unlike a global persistent term.
credit(Delta) ->
    Value = case get(whiplash_credit) of undefined -> 0; Old -> Old end + Delta,
    put(whiplash_credit, Value),
    Value.

%% The current time as an RFC 9110 IMF-fixdate, formatted at most once a second
%% per process: the connection keeps the text in its process dictionary.
%% https://www.rfc-editor.org/rfc/rfc9110#section-5.6.7
date() ->
    Now = erlang:system_time(second),
    case get(whiplash_date) of
        {Now, Text} -> Text;
        _ ->
            Text = imf_fixdate(Now),
            put(whiplash_date, {Now, Text}),
            Text
    end.

imf_fixdate(Seconds) ->
    {{Y, Mo, D}, {H, Mi, S}} = calendar:system_time_to_universal_time(Seconds, second),
    Day = element(calendar:day_of_the_week(Y, Mo, D),
        {<<"Mon">>, <<"Tue">>, <<"Wed">>, <<"Thu">>, <<"Fri">>, <<"Sat">>, <<"Sun">>}),
    Month = element(Mo, {<<"Jan">>, <<"Feb">>, <<"Mar">>, <<"Apr">>, <<"May">>, <<"Jun">>,
        <<"Jul">>, <<"Aug">>, <<"Sep">>, <<"Oct">>, <<"Nov">>, <<"Dec">>}),
    iolist_to_binary([Day, <<", ">>, two(D), <<" ">>, Month, <<" ">>, integer_to_binary(Y),
        <<" ">>, two(H), <<":">>, two(Mi), <<":">>, two(S), <<" GMT">>]).

two(N) when N < 10 -> <<$0, (N + $0)>>;
two(N) -> integer_to_binary(N).
