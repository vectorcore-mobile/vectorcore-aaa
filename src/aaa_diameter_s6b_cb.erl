%%
%% The diameter application callback module configured by client.erl.
%%

% (C) 2023 by sysmocom - s.f.m.c. GmbH <info@sysmocom.de>
% Author: Pau Espin Pedrol <pespin@sysmocom.de>
%
% All Rights Reserved
%
% This program is free software; you can redistribute it and/or modify
% it under the terms of the GNU Affero General Public License as
% published by the Free Software Foundation; either version 3 of the
% License, or (at your option) any later version.
%
% This program is distributed in the hope that it will be useful,
% but WITHOUT ANY WARRANTY; without even the implied warranty of
% MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
% GNU General Public License for more details.
%
% You should have received a copy of the GNU Affero General Public License
% along with this program.  If not, see <https://www.gnu.org/licenses/>.
%
% Additional Permission under GNU AGPL version 3 section 7:
%
% If you modify this Program, or any covered work, by linking or
% combining it with runtime libraries of Erlang/OTP as released by
% Ericsson on https://www.erlang.org (or a modified version of these
% libraries), containing parts covered by the terms of the Erlang Public
% License (https://www.erlang.org/EPLICENSE), the licensors of this
% Program grant you additional permission to convey the resulting work
% without the need to license the runtime libraries of Erlang/OTP under
% the GNU Affero General Public License. Corresponding Source for a
% non-source form of such a combination shall include the source code
% for the parts of the runtime libraries of Erlang/OTP used as well as
% that of the covered work.


-module(aaa_diameter_s6b_cb).

-include_lib("diameter/include/diameter.hrl").
-include_lib("diameter_3gpp_ts29_273_s6b.hrl").
-include_lib("diameter/include/diameter_gen_base_rfc6733.hrl").

-include("conv.hrl").

%% diameter callbacks
-export([peer_up/3, peer_down/3, pick_peer/4, prepare_request/3, prepare_retransmit/3,
         handle_answer/4, handle_error/4, handle_request/3]).

-define(UNEXPECTED, erlang:error({unexpected, ?MODULE, ?LINE})).
-define(DIAMETER_SUCCESS, 2001).
-define(DIAMETER_REDIRECT_INDICATION, 3006).
-define(DIAMETER_AUTHORIZATION_REJECTED, 5003).
-define(DIAMETER_USER_UNKNOWN, 5030).
-define(DIAMETER_UNABLE_TO_COMPLY, 5012).

%% peer_up/3
peer_up(_SvcName, Peer, State) ->
    lager:info("Peer up: ~p~n", [Peer]),
    State.

%% peer_down/3
peer_down(_SvcName, Peer, State) ->
    lager:info("Peer down: ~p~n", [Peer]),
    State.

%% pick_peer/4
pick_peer([Peer | _], _, _SvcName, _State) ->
    {ok, Peer}.

%% prepare_request/3
prepare_request(#diameter_packet{msg = [ T | Avps ]}, _, {_, Caps})
  when is_list(Avps) ->
    #diameter_caps{origin_host = {OH, DH}, origin_realm = {OR, DR}} = Caps,
    {send,
     [T,
      {'Origin-Host', OH},
      {'Origin-Realm', OR},
      {'Destination-Host', [DH]},
      {'Destination-Realm', DR}
      | Avps]};
% TODO: is there a simple way to capture all the following requests?
%% RAR/ASR: Destination-Host/-Realm name the PGW when known (set by
%% aaa_diameter_s6b from the session's AAR; the peer may be a relay/DRA),
%% otherwise the picked peer.
prepare_request(#diameter_packet{msg = Req}, _, {_, Caps})
		when is_record(Req, 'RAR') ->
    #diameter_caps{origin_host = {OH, DH}, origin_realm = {OR, DR}} = Caps,
	Msg = Req#'RAR'{'Origin-Host' = OH,
                    'Origin-Realm' = OR,
                    'Destination-Realm' = default(Req#'RAR'.'Destination-Realm', DR),
                    'Destination-Host' = default(Req#'RAR'.'Destination-Host', DH)},
    lager:debug("S6b prepare_request: ~p~n", [Msg]),
	{send, Msg};
prepare_request(#diameter_packet{msg = Req}, _, {_, Caps})
		when is_record(Req, 'ASR') ->
    #diameter_caps{origin_host = {OH, DH}, origin_realm = {OR, DR}} = Caps,
	Msg = Req#'ASR'{'Origin-Host' = OH,
                    'Origin-Realm' = OR,
                    'Destination-Realm' = default(Req#'ASR'.'Destination-Realm', DR),
                    'Destination-Host' = default(Req#'ASR'.'Destination-Host', DH)},
    lager:debug("S6b prepare_request: ~p~n", [Msg]),
	{send, Msg}.

default(undefined, Default) -> Default;
default(Value, _Default) -> Value.

%% prepare_retransmit/3
prepare_retransmit(Packet, SvcName, Peer) ->
    prepare_request(Packet, SvcName, Peer).

%% handle_error/4
handle_error(Reason, Request, _SvcName, _Peer) when is_list(Request) ->
    lager:error("Request error: ~p~n", [Reason]),
    ?UNEXPECTED.

% 3GPP TS 29.273 9.1.2.2
handle_request(#diameter_packet{msg = Req, errors = Errors}, _SvcName, {_, Caps})
        when is_record(Req, 'AAR') ->
    lager:info("S6b Rx from ~p: ~p errors ~p~n", [Caps, Req, Errors]),
	% extract relevant fields from DIAMETER AAR
	#diameter_caps{origin_host = {OH,PeerOH}, origin_realm = {OR,_}} = Caps,
	#'AAR'{'Session-Id' = SessionId,
           'Origin-Host' = PgwOH,
           'Origin-Realm' = PgwOR,
           'Auth-Application-Id' = AuthAppId,
           'Auth-Request-Type' = AuthReqType,
           'User-Name' = [NAI],
           'Service-Selection' = [Apn],
           'MIP6-Agent-Info' = AgentInfoOpt,
           'Visited-Network-Identifier' = VNIOpt,
           'MIP6-Feature-Vector' = Mip6FeatureVectorOpt } = Req,
    case aaa_ue_fsm:usable_mip6_agent_info(AgentInfoOpt) of
    true -> ok;
    false ->
        %% Required only on the first AAR for an APN (TS 29.273 9.1.2.2.1);
        %% the UE FSM knows whether the session is new and warns if so.
        %% Logged here because only this module knows the PGW peer.
        lager:info("S6b AAR from PGW ~p without usable MIP6-Agent-Info session_id=~p nai=~p apn=~p~n",
                   [PeerOH, SessionId, NAI, Apn])
    end,
    DiaRC = case acceptable_request_errors(Errors) of
    true ->
        Imsi = conv:imsi(NAI),
        case aaa_ue_fsm:get_pid_by_imsi(Imsi) of
        Pid when is_pid(Pid) ->
            case aaa_ue_fsm:ev_rx_s6b_aar(Pid, {SessionId, NAI, Apn, AgentInfoOpt, VNIOpt, Mip6FeatureVectorOpt,
                                            #{origin_host => PgwOH, origin_realm => PgwOR, peer => PeerOH}}) of
            ok ->
                lager:debug("Waiting for S6b AAA~n", []),
                receive
                    {aaa, PendingDiaRC} ->
                        lager:debug("Rx AAA with DiaRC=~p~n", [PendingDiaRC]),
                        PendingDiaRC
                after 30000 ->
                        #epdg_dia_rc{result_code = ?DIAMETER_UNABLE_TO_COMPLY}
                end;
            {error, Reason} ->
                lager:error("S6b AAR rejected by UE FSM for IMSI=~p reason=~p~n", [Imsi, Reason]),
                s6b_aar_error_result(Reason);
            Other ->
                lager:error("S6b AAR unexpected UE FSM result for IMSI=~p result=~p~n", [Imsi, Other]),
                #epdg_dia_rc{result_code = ?DIAMETER_UNABLE_TO_COMPLY}
            end;
        undefined ->
            lager:error("Error looking up FSM for IMSI=~p~n", [Imsi]),
            #epdg_dia_rc{result_code = ?DIAMETER_USER_UNKNOWN}
        end;
    false ->
        lager:error("S6b AAR has non-ignorable Diameter validation errors: ~p~n", [Errors]),
        #epdg_dia_rc{result_code = ?DIAMETER_UNABLE_TO_COMPLY}
    end,
    Resp = s6b_aaa_response(SessionId, AuthAppId, AuthReqType, OH, OR, NAI, Apn, DiaRC),
    lager:info("S6b Tx to ~p: ~p~n", [Caps, Resp]),
    {reply, Resp};

% 3GPP TS 29.273 9.2.2.3.1 Session-Termination-Request (STR) Command:
handle_request(#diameter_packet{msg = Req, errors = Errors}, _SvcName, {_, Caps})
        when is_record(Req, 'STR') ->
    lager:info("S6b Rx from ~p: ~p errors ~p~n", [Caps, Req, Errors]),
    % extract relevant fields from DIAMETER STR:
    #diameter_caps{origin_host = {OH,_}, origin_realm = {OR,_}} = Caps,
    #'STR'{'Session-Id' = SessionId,
           'Auth-Application-Id' = _AuthAppId,
           'Termination-Cause' = _TermCause,
           'User-Name' = [UserName]} = Req,
    Imsi = conv:imsi(UserName),
    PidRes = aaa_ue_fsm:get_pid_by_imsi(Imsi),
    case {acceptable_request_errors(Errors), PidRes} of
    {true, PidRes} when is_pid(PidRes) ->
        case aaa_ue_fsm:ev_rx_s6b_str(PidRes, SessionId) of
        ok ->
            lager:debug("Waiting for S6b STA~n", []),
            receive
                {sta, DiaRC} ->
                    ResultCode = DiaRC#epdg_dia_rc.result_code,
                    lager:debug("Rx STA with ResultCode=~p~n", [ResultCode])
            after 30000 ->
                    ResultCode = ?DIAMETER_UNABLE_TO_COMPLY
            end;
        {ok, DiaRC} ->
            ResultCode = DiaRC#epdg_dia_rc.result_code;
        {error, Err} when is_integer(Err) ->
            ResultCode = Err;
        {error, _} ->
            ResultCode = ?DIAMETER_AUTHORIZATION_REJECTED
        end;
    {true, undefined} ->
        lager:error("Error looking up FSM for IMSI=~p~n", [Imsi]),
        ResultCode = ?DIAMETER_USER_UNKNOWN;
    {false, _} ->
        lager:error("S6b STR has non-ignorable Diameter validation errors: ~p~n", [Errors]),
        ResultCode = ?DIAMETER_UNABLE_TO_COMPLY
    end,
    % 3GPP TS 29.273 9.2.2.3.2 Session-Termination-Answer (STA) Command:
    Resp = #'STA'{'Session-Id' = SessionId,
                  'Result-Code' = ResultCode,
                  'Origin-Host' = OH,
                  'Origin-Realm' = OR},
    lager:info("S6b Tx to ~p: ~p~n", [Caps, Resp]),
    {reply, Resp};

handle_request(Packet, _SvcName, Peer) ->
    lager:error("S6b Rx unexpected msg from ~p: ~p~n", [Peer, Packet]),
    erlang:error({unexpected, ?MODULE, ?LINE}).

%% handle_answer/4
handle_answer(#diameter_packet{msg = Msg, errors = Errors}, Request, _SvcName, Peer) when is_record(Msg, 'RAA')  ->
    lager:info("S6b Rx RAA ~p: ~p/ Errors ~p ~n", [Peer, Msg, Errors]),
    % Obtain Imsi from originating Request:
    #'RAR'{'User-Name' = [NAI]} = Request,
    Imsi = conv:imsi(NAI),
    PidRes = aaa_ue_fsm:get_pid_by_imsi(Imsi),
    #'RAA'{'Result-Code' = ResultCode} = Msg,
    DiaRC = #epdg_dia_rc{result_code = ResultCode},
    case conv:dia_rc_success(DiaRC) of
    ok ->
        aaa_ue_fsm:ev_rx_s6b_raa(PidRes, ok);
    _ ->
        aaa_ue_fsm:ev_rx_s6b_raa(PidRes, {error, DiaRC})
    end,
    {ok, Msg};

handle_answer(#diameter_packet{msg = Msg, errors = Errors}, Request, _SvcName, Peer) when is_record(Msg, 'ASA')  ->
    lager:info("S6b Rx ASA ~p: ~p/ Errors ~p ~n", [Peer, Msg, Errors]),
    % Obtain Imsi from originating Request:
    #'ASR'{'User-Name' = [NAI], 'Session-Id' = SessionId} = Request,
    Imsi = conv:imsi(NAI),
    PidRes = aaa_ue_fsm:get_pid_by_imsi(Imsi),
    #'ASA'{'Result-Code' = ResultCode} = Msg,
    DiaRC = #epdg_dia_rc{result_code = ResultCode},
    case conv:dia_rc_success(DiaRC) of
    ok ->
        aaa_ue_fsm:ev_rx_s6b_asa(PidRes, {SessionId, ok});
    _ ->
        aaa_ue_fsm:ev_rx_s6b_asa(PidRes, {SessionId, {error, DiaRC}})
    end,
    {ok, Msg};

handle_answer(#diameter_packet{msg = Msg, errors = []}, _Request, _SvcName, Peer) ->
    lager:notice("S6b Rx unexpected ~p: ~p~n", [Peer, Msg]),
    {ok, Msg}.

%% ------------------------------------------------------------------
%% Internal helpers
%% ------------------------------------------------------------------

s6b_aaa_response(SessionId, _AuthAppId, _AuthReqType, OH, OR, NAI, _Apn,
                 #epdg_dia_rc{aaa_server_name = AAAServerName})
  when AAAServerName =/= undefined ->
    s6b_redirect(SessionId, OH, OR, NAI, AAAServerName);
s6b_aaa_response(SessionId, AuthAppId, AuthReqType, OH, OR, _NAI, Apn, DiaRC) ->
    AuthzFields = s6b_aaa_authz_fields(DiaRC, Apn),
    Resp0 = #'AAA'{'Session-Id'= SessionId,
                  'Auth-Application-Id' = AuthAppId,
                  'Auth-Request-Type' = AuthReqType,
                  'Result-Code' = DiaRC#epdg_dia_rc.result_code,
                  'Origin-Host' = OH,
                  'Origin-Realm' = OR},
    apply_s6b_aaa_authz_fields(Resp0, AuthzFields).

%% Another AAA server is registered for the user in the HSS: redirect the PGW
%% to it (TS 29.273 9.1.2.2.3): DIAMETER_REDIRECT_INDICATION with Redirect-Host
%% set to the AAA named in the SWx 3GPP-AAA-Server-Name. A 3xxx answer sets the
%% E-bit and then follows the answer-message format, not the AAA one
%% (RFC 6733 7.1.3, 7.2); Redirect-Host goes in its * [ AVP ] (6.1.7).
%% diameter encodes this record with the base dictionary and sets the E-bit.
s6b_redirect(SessionId, OH, OR, NAI, AAAServerName) ->
    lager:error("S6b AAA redirect nai=~p: another AAA server is registered for the user in the HSS, "
                "redirect_host=~p~n", [NAI, AAAServerName]),
    #'diameter_base_answer-message'{'Session-Id' = [SessionId],
                                    'Origin-Host' = OH,
                                    'Origin-Realm' = OR,
                                    'Result-Code' = ?DIAMETER_REDIRECT_INDICATION,
                                    'AVP' = [#diameter_avp{name = 'Redirect-Host',
                                                           value = redirect_host_uri(AAAServerName)}]}.

%% Redirect-Host is a DiameterURI, 3GPP-AAA-Server-Name a DiameterIdentity.
redirect_host_uri(AAAServerName) ->
    iolist_to_binary(["aaa://", AAAServerName]).

acceptable_request_errors(Errors) ->
    lists:all(fun acceptable_request_error/1, Errors).

acceptable_request_error({5001, #diameter_avp{name = 'Origin-State-Id'}}) ->
    true;
acceptable_request_error(_) ->
    false.

s6b_aar_error_result({timeout, _}) ->
    #epdg_dia_rc{result_code = ?DIAMETER_UNABLE_TO_COMPLY};
s6b_aar_error_result(timeout) ->
    #epdg_dia_rc{result_code = ?DIAMETER_UNABLE_TO_COMPLY};
s6b_aar_error_result(_) ->
    #epdg_dia_rc{result_code = ?DIAMETER_AUTHORIZATION_REJECTED}.

s6b_aaa_authz_fields(#epdg_dia_rc{result_code = ?DIAMETER_SUCCESS,
                                  s6b_authz = Authz}, Apn) when is_map(Authz) ->
    Fields0 = case maps:find(non_3gpp_user_data, Authz) of
    {ok, N3UA} -> s6b_aaa_authz_fields_from_n3ua(N3UA, Apn);
    error -> #{}
    end,
    Fields1 = maybe_put_if_absent('MIP6-Feature-Vector',
                                  maps:get(aar_mip6_feature_vector, Authz, []),
                                  Fields0),
    maybe_put('AN-Trusted', maps:get(an_trusted, Authz, []), Fields1);
s6b_aaa_authz_fields(_, _Apn) ->
    #{}.

s6b_aaa_authz_fields_from_n3ua([N3UA], Apn) ->
    #'Non-3GPP-User-Data'{'MIP6-Feature-Vector' = Mip6FeatureVector,
                           'Session-Timeout' = SessionTimeout,
                           'APN-Configuration' = ApnConfigs,
                           'Trace-Info' = TraceInfo} = N3UA,
    maybe_put('Trace-Info', TraceInfo,
    maybe_put('APN-Configuration', select_apn_config(ApnConfigs, Apn),
    maybe_put('Session-Timeout', SessionTimeout,
    maybe_put('MIP6-Feature-Vector', Mip6FeatureVector, #{}))));
s6b_aaa_authz_fields_from_n3ua(_, _Apn) ->
    #{}.

%% The APN-Configuration for the AAR's APN: its own (APN compared without
%% case and Operator Identifier), else the wildcard APN's, else none. Never
%% another APN's configuration.
select_apn_config(ApnConfigs, Apn) ->
    case [Config || #'APN-Configuration'{'Service-Selection' = ServiceSelection} = Config <- ApnConfigs,
                    conv:same_apn(ServiceSelection, Apn)] of
    [Match | _] ->
        [Match];
    [] ->
        case [Config || #'APN-Configuration'{'Service-Selection' = "*"} = Config <- ApnConfigs] ++
             [Config || #'APN-Configuration'{'Service-Selection' = <<"*">>} = Config <- ApnConfigs] of
        [Wildcard | _] ->
            [Wildcard];
        [] ->
            lager:notice("S6b AAA: no APN-Configuration for APN ~p in the user profile~n", [Apn]),
            []
        end
    end.

maybe_put(_Key, [], Acc) ->
    Acc;
maybe_put(Key, Value, Acc) ->
    maps:put(Key, Value, Acc).

maybe_put_if_absent(_Key, [], Acc) ->
    Acc;
maybe_put_if_absent(Key, Value, Acc) ->
    case maps:is_key(Key, Acc) of
    true -> Acc;
    false -> maps:put(Key, Value, Acc)
    end.

apply_s6b_aaa_authz_fields(Resp, Fields) ->
    Resp#'AAA'{'MIP6-Feature-Vector' = maps:get('MIP6-Feature-Vector', Fields, []),
               'Session-Timeout' = maps:get('Session-Timeout', Fields, []),
               'APN-Configuration' = maps:get('APN-Configuration', Fields, []),
               'AN-Trusted' = maps:get('AN-Trusted', Fields, []),
               'Trace-Info' = maps:get('Trace-Info', Fields, [])}.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

s6b_aaa_redirects_to_aaa_on_record_test() ->
    DiaRC = #epdg_dia_rc{result_code = ?DIAMETER_REDIRECT_INDICATION,
                         aaa_server_name = <<"aaa2.localdomain">>},
    ?assertMatch(#'diameter_base_answer-message'{'Session-Id' = [<<"s6b;1">>],
                                                 'Result-Code' = ?DIAMETER_REDIRECT_INDICATION,
                                                 'AVP' = [#diameter_avp{name = 'Redirect-Host',
                                                                        value = <<"aaa://aaa2.localdomain">>}]},
                 s6b_aaa_response(<<"s6b;1">>, 16777999, 2, <<"aaa.local">>, <<"local">>,
                                  "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org", "ims", DiaRC)).

s6b_aaa_redirect_encodes_as_answer_message_with_e_bit_test() ->
    DiaRC = #epdg_dia_rc{result_code = ?DIAMETER_REDIRECT_INDICATION,
                         aaa_server_name = <<"aaa2.localdomain">>},
    Ans = s6b_aaa_response(<<"s6b;1">>, 16777999, 2, <<"aaa.local">>, <<"local">>,
                           "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org", "ims", DiaRC),
    AppId = diameter_3gpp_ts29_273_s6b:id(),
    Hdr = #diameter_header{version = 1, cmd_code = 265, application_id = AppId,
                           hop_by_hop_id = 1, end_to_end_id = 2,
                           is_request = false, is_proxiable = true},
    #diameter_packet{bin = <<1, _Len:24, Flags, 265:24, _/binary>> = Bin} =
        diameter_codec:encode(diameter_gen_base_rfc6733, #{rfc => 6733, ordered_encode => false},
                              #diameter_packet{header = Hdr, msg = Ans}),
    ?assertEqual(16#20, Flags band 16#20),
    #diameter_packet{msg = Decoded, errors = []} =
        diameter_codec:decode({diameter_gen_base_rfc6733, diameter_3gpp_ts29_273_s6b},
                              #{decode_format => record, string_decode => false,
                                strict_mbit => false, rfc => 6733}, Bin),
    #'diameter_base_answer-message'{'Result-Code' = ResultCode, 'AVP' = Avps} = Decoded,
    ?assertEqual(?DIAMETER_REDIRECT_INDICATION, ResultCode),
    ?assertEqual([<<"aaa://aaa2.localdomain">>],
                 [Data || #diameter_avp{code = 292, data = Data} <- Avps]).

apn_config(Apn, ContextId) ->
    #'APN-Configuration'{'Context-Identifier' = ContextId, 'PDN-Type' = 0, 'Service-Selection' = Apn}.

select_apn_config_matches_apn_without_case_and_operator_identifier_test() ->
    Configs = [apn_config("internet", 1), apn_config("ims", 2)],
    ?assertEqual([apn_config("ims", 2)], select_apn_config(Configs, "ims")),
    ?assertEqual([apn_config("ims", 2)], select_apn_config(Configs, "IMS")),
    ?assertEqual([apn_config("ims", 2)], select_apn_config(Configs, <<"ims.mnc435.mcc311.gprs">>)).

select_apn_config_does_not_fall_back_to_another_apn_test() ->
    Configs = [apn_config("internet", 1), apn_config("ims", 2)],
    ?assertEqual([], select_apn_config(Configs, "mms")),
    ?assertEqual([], select_apn_config([], "ims")).

select_apn_config_uses_wildcard_apn_test() ->
    Configs = [apn_config("ims", 2), apn_config("*", 3)],
    ?assertEqual([apn_config("*", 3)], select_apn_config(Configs, "mms")),
    ?assertEqual([apn_config("ims", 2)], select_apn_config(Configs, "ims")).

s6b_aaa_for_unknown_apn_carries_no_apn_configuration_test() ->
    N3UA = [#'Non-3GPP-User-Data'{'APN-Configuration' = [apn_config("internet", 1)]}],
    DiaRC = #epdg_dia_rc{result_code = ?DIAMETER_SUCCESS, s6b_authz = #{non_3gpp_user_data => N3UA}},
    ?assertMatch(#'AAA'{'Result-Code' = ?DIAMETER_SUCCESS, 'APN-Configuration' = []},
                 s6b_aaa_response(<<"s6b;1">>, 16777999, 2, <<"aaa.local">>, <<"local">>,
                                  "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org", "ims", DiaRC)).

prepare_request_keeps_the_pgw_as_destination_test() ->
    Caps = #diameter_caps{origin_host = {<<"aaa.local">>, <<"dra.local">>},
                          origin_realm = {<<"local">>, <<"dra-realm">>}},
    ToPgw = #'RAR'{'Session-Id' = <<"s">>, 'Destination-Host' = <<"pgw1">>, 'Destination-Realm' = <<"epc">>},
    {send, #'RAR'{'Destination-Host' = <<"pgw1">>, 'Destination-Realm' = <<"epc">>,
                  'Origin-Host' = <<"aaa.local">>}} =
        prepare_request(#diameter_packet{msg = ToPgw}, svc, {peer, Caps}),
    {send, #'ASR'{'Destination-Host' = <<"pgw1">>, 'Destination-Realm' = <<"epc">>}} =
        prepare_request(#diameter_packet{msg = #'ASR'{'Session-Id' = <<"s">>,
                                                      'Destination-Host' = <<"pgw1">>,
                                                      'Destination-Realm' = <<"epc">>}},
                        svc, {peer, Caps}),
    %% PGW not known: the picked peer
    {send, #'RAR'{'Destination-Host' = <<"dra.local">>, 'Destination-Realm' = <<"dra-realm">>}} =
        prepare_request(#diameter_packet{msg = #'RAR'{'Session-Id' = <<"s">>}}, svc, {peer, Caps}).

s6b_aaa_failure_without_aaa_on_record_is_an_aaa_test() ->
    ?assertMatch(#'AAA'{'Result-Code' = 5003},
                 s6b_aaa_response(<<"s6b;1">>, 16777999, 2, <<"aaa.local">>, <<"local">>,
                                  "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org", "ims",
                                  #epdg_dia_rc{result_code = 5003})).

%% RAA and ASA of a PGW that uses the login name reach the UE FSM.
answers_with_login_name_reach_the_fsm_test() ->
    Imsi = "311435300070594",
    Test = self(),
    Fsm = spawn(fun Loop() ->
        receive {'$gen_call', From, Req} ->
            gen_statem:reply(From, ok),
            Test ! {fsm_call, Req},
            Loop()
        end
    end),
    register(aaa_ue_fsm:get_server_name_by_imsi(Imsi), Fsm),
    Answer = fun(Msg, Req) ->
        {ok, Msg} = handle_answer(#diameter_packet{msg = Msg, errors = []}, Req, svc, peer),
        receive {fsm_call, Call} -> Call after 500 -> none end
    end,
    try
        [begin
            NAI = Digit ++ Imsi ++ "@nai.epc.mnc435.mcc311.3gppnetwork.org",
            ?assertEqual({rx_s6b_asa, "s6b;1", ok},
                         Answer(#'ASA'{'Result-Code' = 2001}, #'ASR'{'Session-Id' = "s6b;1", 'User-Name' = [NAI]})),
            ?assertEqual({rx_s6b_raa, ok},
                         Answer(#'RAA'{'Result-Code' = 2001}, #'RAR'{'Session-Id' = "s6b;1", 'User-Name' = [NAI]}))
         end || Digit <- ["", "0", "6"]]
    after
        exit(Fsm, kill)
    end.

-endif.
