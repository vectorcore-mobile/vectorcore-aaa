-module(conv).

-include("conv.hrl").

-export([dia_rc_success/1, nai_to_imsi/1, session_id/1, same_apn/2, apn_network_identifier/1]).

dia_rc_success(#epdg_dia_rc{result_code = 2001}) -> ok;
dia_rc_success(#epdg_dia_rc{result_code = 2002}) -> ok;
dia_rc_success(_) -> invalid_result_code.

%% 3GPP TS 23.003 clause 19
%% Input: "<IMSI>@nai.epc.mnc<MNC>.mcc<MCC>.3gppnetwork.org"
nai_to_imsi(NAI) ->
    case string:find(NAI, "@") of
    nomatch -> NAI;
    _ ->
        NAIRev = string:reverse(NAI),
        ImsiRev = string:find(NAIRev, "@", trailing),
        ImsiRev2 = string:trim(ImsiRev, leading, "@"),
        string:reverse(ImsiRev2)
    end.

%% A Diameter Session-Id in one form (binary), to be used as a key.
session_id(SessionId) when is_binary(SessionId) -> SessionId;
session_id(SessionId) -> unicode:characters_to_binary(SessionId).

%% APN comparison (TS 23.003 clause 9): the APN Network Identifier is not case
%% sensitive, and an APN given with its Operator Identifier
%% ("<NI>.mnc<MNC>.mcc<MCC>.gprs") names the same APN as its NI alone.
same_apn(ApnA, ApnB) ->
    apn_network_identifier(ApnA) =:= apn_network_identifier(ApnB).

%% Lower-case Network Identifier of an APN (binary or string), without an
%% Operator Identifier suffix; <<>> for undefined.
apn_network_identifier(undefined) ->
    <<>>;
apn_network_identifier(Apn) when is_list(Apn); is_binary(Apn) ->
    Lower = string:lowercase(unicode:characters_to_binary(Apn)),
    case re:run(Lower, "^(.+)\\.mnc[0-9]{3}\\.mcc[0-9]{3}\\.gprs$", [{capture, [1], binary}]) of
    {match, [NI]} -> NI;
    nomatch -> Lower
    end.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

same_apn_ignores_case_test() ->
    ?assert(same_apn("IMS", "ims")),
    ?assert(same_apn(<<"Internet">>, "internet")),
    ?assertNot(same_apn("ims", "internet")).

same_apn_ignores_operator_identifier_test() ->
    ?assert(same_apn("ims.mnc435.mcc311.gprs", "ims")),
    ?assert(same_apn(<<"IMS.MNC435.MCC311.GPRS">>, <<"ims">>)),
    %% only a complete Operator Identifier is removed
    ?assertNot(same_apn("ims.mnc435", "ims")).

same_apn_undefined_test() ->
    ?assertNot(same_apn(undefined, "ims")),
    ?assertEqual(<<>>, apn_network_identifier(undefined)).

-endif.
