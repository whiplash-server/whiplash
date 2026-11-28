%% SPDX-License-Identifier: Apache-2.0
%% Pieces of a string already known to be UTF-8, cut at ASCII octets, are
%% UTF-8 too: they need no second validation. Used only for such pieces.
%% Byte searches use OTP's native binary:match rather than a loop per octet.
%% https://www.erlang.org/doc/apps/stdlib/binary.html#match/2
-module(whiplash_text).
-export([piece/1, octet_at/2, field_safe/1, line_break/1]).
piece(Bytes) -> Bytes.

%% Where the first `Octet` is in `Bytes`, or -1.
octet_at(Bytes, Octet) ->
    case binary:match(Bytes, <<Octet>>) of
        {At, _} -> At;
        nomatch -> -1
    end.

%% Whether a field name or value is free of NUL, LF and CR. One search per
%% octet: a single-octet pattern uses a fast scan, a list of patterns does not.
field_safe(Bytes) ->
    binary:match(Bytes, <<0>>) =:= nomatch andalso
        binary:match(Bytes, <<10>>) =:= nomatch andalso
        binary:match(Bytes, <<13>>) =:= nomatch.

%% Whether text holds a CR or an LF.
line_break(Bytes) ->
    binary:match(Bytes, <<13>>) =/= nomatch orelse binary:match(Bytes, <<10>>) =/= nomatch.
