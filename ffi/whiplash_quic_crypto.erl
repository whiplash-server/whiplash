%% SPDX-License-Identifier: Apache-2.0
%% QUIC calls OTP's maintained HMAC, AES, ChaCha20, and AEAD primitives.
%% HKDF labels, nonce construction, packet numbers, and header protection
%% layout stay in Pooka. Authentication failures are ordinary errors.
%% https://www.erlang.org/doc/apps/crypto/crypto.html#crypto_one_time_aead/7
-module(whiplash_quic_crypto).
-export([hmac/3, mask/3, seal/5, open/5, xor_prefix/2, sha256/1, random/1, x25519/1, x25519_shared/2,
         chain/1, signing_key/1, scheme/1, sign/3, verify/4,
         tickets/0, claim/3]).

hmac(256, Key, Data) -> crypto:mac(hmac, sha256, Key, Data);
hmac(384, Key, Data) -> crypto:mac(hmac, sha384, Key, Data).

mask(0, Key, Sample) -> first_five(crypto:crypto_one_time(aes_128_ecb, Key, Sample, true));
mask(1, Key, Sample) -> first_five(crypto:crypto_one_time(aes_256_ecb, Key, Sample, true));
%% RFC 9001 5.4.4: Sample already contains the little-endian block counter
%% followed by the 96-bit nonce, in the IV layout expected by OTP ChaCha20.
mask(2, Key, Sample) -> crypto:crypto_one_time(chacha20, Key, Sample, <<0:40>>, true).
first_five(<<Mask:5/binary, _/binary>>) -> Mask.

%% Bytes XORed with as many leading bytes of a mask (header protection).
xor_prefix(Bytes, Mask) -> crypto:exor(Bytes, binary:part(Mask, 0, byte_size(Bytes))).

cipher(0) -> aes_128_gcm;
cipher(1) -> aes_256_gcm;
cipher(2) -> chacha20_poly1305.

seal(Kind, Key, IV, Payload, Header) ->
    try crypto:crypto_one_time_aead(cipher(Kind), Key, IV, Payload, Header, 16, true) of
        {Encrypted, Tag} -> {ok, <<Encrypted/binary, Tag/binary>>}
    catch error:_ -> {error, nil}
    end.

open(Kind, Key, IV, Payload, Header) when byte_size(Payload) >= 16 ->
    Size = byte_size(Payload) - 16,
    <<Encrypted:Size/binary, Tag:16/binary>> = Payload,
    try crypto:crypto_one_time_aead(cipher(Kind), Key, IV, Encrypted, Header, Tag, false) of
        error -> {error, nil};
        Plain -> {ok, Plain}
    catch error:_ -> {error, nil}
    end;
open(_, _, _, _, _) -> {error, nil}.

%% --- TLS 1.3 primitives ---------------------------------------------------------
%% Pooka owns the handshake: messages, transcript and key schedule. These are
%% the cryptographic operations it needs from OTP.

sha256(Data) -> crypto:hash(sha256, Data).

random(Size) -> crypto:strong_rand_bytes(Size).

%% An x25519 key pair as {Public, Private}; an empty private key draws one.
x25519(<<>>) -> crypto:generate_key(ecdh, x25519);
x25519(Private) -> crypto:generate_key(ecdh, x25519, Private).

x25519_shared(Peer, Private) when byte_size(Peer) =:= 32 ->
    try {ok, crypto:compute_key(ecdh, Peer, Private, x25519)}
    catch error:_ -> {error, nil}
    end;
x25519_shared(_, _) -> {error, nil}.

%% The DER certificates of a PEM file, leaf first.
chain(Path) ->
    case file:read_file(Path, [raw]) of
        {ok, Pem} ->
            case [Der || {'Certificate', Der, not_encrypted} <- public_key:pem_decode(Pem)] of
                [] -> {error, <<"no certificate in file">>};
                Ders -> {ok, Ders}
            end;
        {error, Reason} -> {error, atom_to_binary(Reason)}
    end.

%% The first private key of a PEM file.
signing_key(Path) ->
    case file:read_file(Path, [raw]) of
        {ok, Pem} ->
            Keys = [E || {Type, _, not_encrypted} = E <- public_key:pem_decode(Pem),
                         lists:member(Type, ['RSAPrivateKey', 'ECPrivateKey', 'PrivateKeyInfo'])],
            case Keys of
                [Entry | _] -> {ok, public_key:pem_entry_decode(Entry)};
                [] -> {error, <<"no private key in file">>}
            end;
        {error, Reason} -> {error, atom_to_binary(Reason)}
    end.

%% The TLS 1.3 SignatureScheme for a key: rsa_pss_rsae_sha256 or
%% ecdsa_secp256r1_sha256; 0 when the key is neither.
scheme({'RSAPrivateKey', _, _, _, _, _, _, _, _, _, _}) -> 16#0804;
scheme({'ECPrivateKey', _, _, {namedCurve, {1, 2, 840, 10045, 3, 1, 7}}, _, _}) -> 16#0403;
scheme(_) -> 0.

sign(16#0804, Key, Data) ->
    {ok, public_key:sign(Data, sha256, Key, [{rsa_padding, rsa_pkcs1_pss_padding}, {rsa_pss_saltlen, -1}])};
sign(16#0403, Key, Data) -> {ok, public_key:sign(Data, sha256, Key)};
sign(_, _, _) -> {error, nil}.

%% Check a CertificateVerify signature against a certificate's public key.
verify(Scheme, Der, Data, Signature) ->
    try
        {_, Tbs, _, _} = public_key:pkix_decode_cert(Der, otp),
        {_, _, Public} = element(8, Tbs),
        case Scheme of
            16#0804 -> public_key:verify(Data, sha256, Signature, Public,
                [{rsa_padding, rsa_pkcs1_pss_padding}, {rsa_pss_saltlen, 32}, {rsa_mgf1_md, sha256}]);
            16#0403 -> public_key:verify(Data, sha256, Signature, Public);
            _ -> false
        end
    catch _:_ -> false
    end.

%% --- 0-RTT anti-replay -----------------------------------------------------------
%% A session ticket opens 0-RTT once: the first connection to present it claims
%% it in a table owned by the long-lived HTTP/3 listener, which `tickets/0`
%% creates. Without the table nothing can be claimed and 0-RTT is refused.

tickets() ->
    case ets:whereis(whiplash_tickets) of
        undefined ->
            try ets:new(whiplash_tickets, [named_table, public, set, {write_concurrency, true}]), nil
            catch error:badarg -> nil
            end;
        _ -> nil
    end.

claim(Id, Expires, Now) ->
    try
        case ets:info(whiplash_tickets, size) > 100000 of
            true -> ets:select_delete(whiplash_tickets, [{{'_', '$1'}, [{'<', '$1', Now}], [true]}]);
            false -> ok
        end,
        ets:insert_new(whiplash_tickets, {Id, Expires})
    catch error:badarg -> false
    end.
