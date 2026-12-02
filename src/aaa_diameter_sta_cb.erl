%%
%% STa Diameter application callback, AAA side.
%%

-module(aaa_diameter_sta_cb).

-include_lib("diameter/include/diameter.hrl").
-include_lib("diameter_3gpp_ts29_273_sta.hrl").
-include_lib("diameter/include/diameter_gen_base_rfc6733.hrl").
-include("conv.hrl").
-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").
-endif.

-export([peer_up/3, peer_down/3, pick_peer/4, prepare_request/3, prepare_retransmit/3,
	 handle_answer/4, handle_error/4, handle_request/3]).

-define(DIAMETER_SUCCESS, 2001).
-define(DIAMETER_REDIRECT_INDICATION, 3006).
-define(DIAMETER_MISSING_AVP, 5005).
-define(DIAMETER_UNABLE_TO_COMPLY, 5012).
-define(DIAMETER_ERROR_USER_UNKNOWN, 5001).
-define(DIAMETER_UNKNOWN_SESSION_ID, 5002).
-define(DIAMETER_AUTHORIZATION_REJECTED, 5003).
-define(DIAMETER_APP_ID_STa, diameter_3gpp_ts29_273_sta:id()).
-define(PENDING_TIMEOUT_MS, 30000).
-define(EAP_CODE_REQUEST, 1).
-define(EAP_CODE_SUCCESS, 3).
-define(EAP_CODE_FAILURE, 4).
-define(EAP_TYPE_AKA, 23).

peer_up(_SvcName, Peer, State) ->
	lager:info("STa peer up: ~p~n", [Peer]),
	State.

peer_down(_SvcName, Peer, State) ->
	lager:info("STa peer down: ~p~n", [Peer]),
	State.

pick_peer([Peer | _], _, _SvcName, _State) ->
	{ok, Peer}.

prepare_request(Packet, SvcName, Peer) ->
	aaa_log:guard(fun() -> do_prepare_request(Packet, SvcName, Peer) end).

do_prepare_request(#diameter_packet{msg = Req}, _, {_, Caps}) when is_record(Req, 'RAR') ->
	#diameter_caps{origin_host = {OH, DH}, origin_realm = {OR, DR}} = Caps,
	Msg = Req#'RAR'{'Origin-Host' = OH,
			'Origin-Realm' = OR,
			'Destination-Realm' = DR,
			'Destination-Host' = DH},
	lager:debug("STa prepare RAR: ~p~n", [aaa_log:safe(Msg)]),
	{send, Msg};
do_prepare_request(#diameter_packet{msg = Req}, _, {_, Caps}) when is_record(Req, 'ASR') ->
	#diameter_caps{origin_host = {OH, DH}, origin_realm = {OR, DR}} = Caps,
	Msg = Req#'ASR'{'Origin-Host' = OH,
			'Origin-Realm' = OR,
			'Destination-Realm' = DR,
			'Destination-Host' = DH},
	lager:debug("STa prepare ASR: ~p~n", [aaa_log:safe(Msg)]),
	{send, Msg}.

prepare_retransmit(Packet, SvcName, Peer) ->
	prepare_request(Packet, SvcName, Peer).

handle_error(Reason, Request, SvcName, Peer) ->
	aaa_log:guard(fun() -> do_handle_error(Reason, Request, SvcName, Peer) end).

do_handle_error(Reason, Request, _SvcName, _Peer) ->
	lager:error("STa request error ~p for ~p~n", [aaa_log:safe(Reason), aaa_log:safe(Request)]),
	{answer_message, ?DIAMETER_UNABLE_TO_COMPLY}.

handle_request(Packet, SvcName, Peer) ->
	aaa_log:guard(fun() -> do_handle_request(Packet, SvcName, Peer) end).

do_handle_request(#diameter_packet{msg = Req, errors = Errors}, _SvcName, {_, Caps})
		when is_record(Req, 'DER'), Errors =/= [] ->
	lager:error("STa malformed DER from ~p errors ~p: ~p~n", [Caps, aaa_log:safe(Errors), aaa_log:safe(Req)]),
	#diameter_caps{origin_host = {OH, _}, origin_realm = {OR, _}} = Caps,
	#'DER'{'Session-Id' = SessionId,
	       'Auth-Application-Id' = AuthAppId,
	       'Auth-Request-Type' = AuthReqType,
	       'User-Name' = UserNameOpt} = Req,
	NAI = user_name(UserNameOpt),
	Resp = dea_response(SessionId, AuthAppId, AuthReqType, OH, OR, NAI, {error, malformed_der_result(Errors)}),
	lager:info("STa DEA error Tx to ~p: ~p~n", [Caps, aaa_log:safe(Resp)]),
	{reply, Resp};

do_handle_request(#diameter_packet{msg = Req, errors = []}, _SvcName, {_, Caps}) when is_record(Req, 'DER') ->
	lager:info("STa DER Rx from ~p: ~p~n", [Caps, aaa_log:safe(Req)]),
	#diameter_caps{origin_host = {OH, PeerOH}, origin_realm = {OR, _}} = Caps,
	#'DER'{'Session-Id' = SessionId,
	       'Auth-Application-Id' = AuthAppId,
	       'Auth-Request-Type' = AuthReqType,
	       'User-Name' = UserNameOpt,
	       'EAP-Payload' = EapPayload} = Req,
	NAI = user_name(UserNameOpt),
	Imsi = conv:login_imsi(NAI),
	Apn = service_selection(Req),
	EAP = decode_eap_payload(EapPayload),
	PdpTypeNr = maps:get(pdp_type_nr, EAP, 33),
	case aaa_eap_aka:terminal_failure(maps:get(authorization, EAP, undefined)) of
	true ->
		log_eap_notification_response(EAP),
		auth_failure(Imsi, SessionId),
		Resp = dea_response(SessionId, AuthAppId, AuthReqType, OH, OR, NAI,
				    with_eap_context({error, ?DIAMETER_AUTHORIZATION_REJECTED}, EAP, NAI));
	false when Imsi =:= undefined ->
		% e.g. a temporary name: this AAA does not assign any
		lager:error("STa login rejected: no IMSI in user_name=~p session_id=~p~n", [NAI, SessionId]),
		Resp = dea_response(SessionId, AuthAppId, AuthReqType, OH, OR, NAI,
				    with_eap_context({error, ?DIAMETER_AUTHORIZATION_REJECTED}, EAP, NAI));
	false ->
		case aka_identity_request(EAP) of
		{ok, IdentityReq} ->
			Resp = dea_response(SessionId, AuthAppId, AuthReqType, OH, OR, NAI,
					    {eap_payload, ?DIAMETER_SUCCESS, IdentityReq});
		false ->
			Pid = get_or_start_fsm(Imsi),
			case maps:get(sta_auth_complete, EAP, false) of
			true ->
				Result = run_pending(Imsi, dea_auth_compl_resp,
						     fun() -> aaa_ue_fsm:ev_rx_access_auth_complete(Pid, {sta, Apn, ok}) end),
				Resp = dea_response(SessionId, AuthAppId, AuthReqType, OH, OR, NAI, with_eap_context(Result, EAP, NAI));
			false ->
				Result = run_pending(Imsi, dea_auth_resp,
						     fun() -> aaa_ue_fsm:ev_rx_access_auth_request(Pid,
								     {sta, s2a, PeerOH, SessionId, NAI, Apn, PdpTypeNr, EAP, []})
						     end),
				Resp = dea_response(SessionId, AuthAppId, AuthReqType, OH, OR, NAI, with_eap_context(Result, EAP, NAI))
			end
		end
	end,
	lager:info("STa DEA Tx to ~p: ~p~n", [Caps, aaa_log:safe(Resp)]),
	{reply, Resp};

do_handle_request(#diameter_packet{msg = Req, errors = []}, _SvcName, {_, Caps}) when is_record(Req, 'AAR') ->
	lager:info("STa AAR Rx from ~p: ~p~n", [Caps, aaa_log:safe(Req)]),
	#diameter_caps{origin_host = {OH, _}, origin_realm = {OR, _}} = Caps,
	#'AAR'{'Session-Id' = SessionId,
	       'Auth-Application-Id' = AuthAppId,
	       'Auth-Request-Type' = AuthReqType,
	       'User-Name' = UserNameOpt} = Req,
	NAI = user_name(UserNameOpt),
	Imsi = conv:imsi(NAI),
	ResultCode = case aaa_ue_fsm:get_pid_by_imsi(Imsi) of
		Pid when is_pid(Pid) ->
			case aaa_ue_fsm:ev_rx_access_auth_request_cmd(Pid, sta) of
			ok -> ?DIAMETER_SUCCESS;
			_ -> ?DIAMETER_UNABLE_TO_COMPLY
			end;
		undefined ->
			?DIAMETER_ERROR_USER_UNKNOWN
	end,
	Resp = #'AAA'{'Session-Id' = SessionId,
		      'Auth-Application-Id' = AuthAppId,
		      'Auth-Request-Type' = AuthReqType,
		      'Result-Code' = ResultCode,
		      'Origin-Host' = OH,
		      'Origin-Realm' = OR,
		      'User-Name' = [NAI]},
	lager:info("STa AAA Tx to ~p: ~p~n", [Caps, aaa_log:safe(Resp)]),
	{reply, Resp};

do_handle_request(#diameter_packet{msg = Req, errors = []}, _SvcName, {_, Caps}) when is_record(Req, 'STR') ->
	lager:info("STa STR Rx from ~p: ~p~n", [Caps, aaa_log:safe(Req)]),
	#diameter_caps{origin_host = {OH, _}, origin_realm = {OR, _}} = Caps,
	#'STR'{'Session-Id' = SessionId,
	       'User-Name' = UserNameOpt} = Req,
	NAI = user_name(UserNameOpt),
	Imsi = conv:imsi(NAI),
	Result = case aaa_ue_fsm:get_pid_by_imsi(Imsi) of
		Pid when is_pid(Pid) ->
			run_pending(Imsi, sta, fun() -> aaa_ue_fsm:ev_rx_access_session_termination(Pid, sta, SessionId) end);
		undefined ->
			{error, ?DIAMETER_UNKNOWN_SESSION_ID}
	end,
	Resp = #'STA'{'Session-Id' = SessionId,
		      'Result-Code' = result_code(Result),
		      'Origin-Host' = OH,
		      'Origin-Realm' = OR},
	lager:info("STa STA Tx to ~p: ~p~n", [Caps, aaa_log:safe(Resp)]),
	{reply, Resp};

do_handle_request(#diameter_packet{msg = Req, errors = Errors}, _SvcName, Peer)
		when is_record(Req, 'AAR'); is_record(Req, 'STR') ->
	lager:error("STa malformed request from ~p errors ~p: ~p~n", [Peer, aaa_log:safe(Errors), aaa_log:safe(Req)]),
	{answer_message, ?DIAMETER_UNABLE_TO_COMPLY};

do_handle_request(Packet, _SvcName, Peer) ->
	lager:error("STa unexpected request from ~p: ~p~n", [Peer, aaa_log:safe(Packet)]),
	{answer_message, ?DIAMETER_UNABLE_TO_COMPLY}.

handle_answer(Packet, Request, SvcName, Peer) ->
	aaa_log:guard(fun() -> do_handle_answer(Packet, Request, SvcName, Peer) end).

do_handle_answer(#diameter_packet{msg = Msg, errors = Errors}, Request, _SvcName, Peer) when is_record(Msg, 'RAA') ->
	lager:info("STa RAA Rx ~p: ~p errors ~p~n", [Peer, aaa_log:safe(Msg), aaa_log:safe(Errors)]),
	#'RAR'{'User-Name' = [NAI]} = Request,
	Imsi = conv:imsi(NAI),
	case aaa_ue_fsm:get_pid_by_imsi(Imsi) of
	Pid when is_pid(Pid) ->
		#'RAA'{'Result-Code' = ResultCode} = Msg,
		aaa_ue_fsm:ev_rx_access_reauth_answer(Pid, {sta, undefined, ResultCode});
	undefined ->
		ok
	end,
	{ok, Msg};

do_handle_answer(#diameter_packet{msg = Msg, errors = Errors}, Request, _SvcName, Peer) when is_record(Msg, 'ASA') ->
	lager:info("STa ASA Rx ~p: ~p errors ~p~n", [Peer, aaa_log:safe(Msg), aaa_log:safe(Errors)]),
	#'ASR'{'User-Name' = [NAI]} = Request,
	Imsi = conv:imsi(NAI),
	case aaa_ue_fsm:get_pid_by_imsi(Imsi) of
	Pid when is_pid(Pid) ->
		aaa_ue_fsm:ev_rx_access_abort_session_answer(Pid, sta, undefined);
	undefined ->
		ok
	end,
	{ok, Msg};

do_handle_answer(#diameter_packet{msg = Msg}, _Request, _SvcName, Peer) ->
	lager:notice("STa unexpected answer from ~p: ~p~n", [Peer, aaa_log:safe(Msg)]),
	{ok, Msg}.

get_or_start_fsm(Imsi) ->
	case aaa_ue_fsm:get_pid_by_imsi(Imsi) of
	undefined ->
		{ok, Pid} = aaa_ue_fsm:start(Imsi),
		Pid;
	Pid ->
		Pid
	end.

%% The UE ended the EAP exchange of this session.
auth_failure(Imsi, SessionId) ->
	case aaa_ue_fsm:get_pid_by_imsi(Imsi) of
	Pid when is_pid(Pid) ->
		aaa_ue_fsm:ev_rx_access_auth_failure(Pid, SessionId);
	undefined ->
		ok
	end.

run_pending(Imsi, Kind, Fun) ->
	ok = aaa_diameter_sta:register_pending(Imsi, Kind, self()),
	try Fun() of
	ok ->
		wait_pending(Kind);
	{ok, DiaRC} ->
		DiaRC;
	{error, DiaRC} ->
		{error, DiaRC};
	Other ->
		Other
	after
		%% A left-over entry would take the answer meant for a later request.
		ok = aaa_diameter_sta:cancel_pending(Imsi, Kind, self())
	end.

wait_pending(dea_auth_resp) ->
	receive
	{dea_auth_resp, Result} -> Result
	after ?PENDING_TIMEOUT_MS ->
		{error, ?DIAMETER_UNABLE_TO_COMPLY}
	end;
wait_pending(dea_auth_compl_resp) ->
	receive
	{dea_auth_compl_resp, Result} -> Result
	after ?PENDING_TIMEOUT_MS ->
		{error, ?DIAMETER_UNABLE_TO_COMPLY}
	end;
wait_pending(sta) ->
	receive
	{sta, Result} -> Result
	after ?PENDING_TIMEOUT_MS ->
		{error, ?DIAMETER_UNABLE_TO_COMPLY}
	end.

dea_response(SessionId, AuthAppId, AuthReqType, OH, OR, NAI, Result) ->
	case aaa_server_name(Result) of
	undefined ->
		dea_response_local(SessionId, AuthAppId, AuthReqType, OH, OR, NAI, Result);
	AAAServerName ->
		dea_redirect(SessionId, AuthAppId, AuthReqType, OH, OR, NAI, AAAServerName)
	end.

%% Another AAA server is registered for the user in the HSS: redirect the
%% access request to it (TS 29.273 5.1.2.1.1): DIAMETER_REDIRECT_INDICATION with
%% Redirect-Host set to the AAA named in the SWx 3GPP-AAA-Server-Name.
%% A 3xxx answer sets the E-bit and then follows the answer-message format,
%% not the DEA one (RFC 6733 7.1.3, 7.2); Redirect-Host goes in its * [ AVP ]
%% (6.1.7). diameter encodes this record with the base dictionary and sets the
%% E-bit itself.
dea_redirect(SessionId, _AuthAppId, _AuthReqType, OH, OR, NAI, AAAServerName) ->
	lager:error("STa DEA redirect imsi=~p: another AAA server is registered for the user in the HSS, "
		    "redirect_host=~p~n", [conv:imsi(NAI), AAAServerName]),
	#'diameter_base_answer-message'{'Session-Id' = [SessionId],
					'Origin-Host' = OH,
					'Origin-Realm' = OR,
					'Result-Code' = ?DIAMETER_REDIRECT_INDICATION,
					'AVP' = [#diameter_avp{name = 'Redirect-Host',
							       value = redirect_host_uri(AAAServerName)}]}.

%% Redirect-Host is a DiameterURI, 3GPP-AAA-Server-Name a DiameterIdentity.
redirect_host_uri(AAAServerName) ->
	iolist_to_binary(["aaa://", AAAServerName]).

aaa_server_name({eap_context, Result, _EapId, _Identity}) -> aaa_server_name(Result);
aaa_server_name({error, #epdg_dia_rc{aaa_server_name = Name}}) -> Name;
aaa_server_name(#epdg_dia_rc{aaa_server_name = Name}) -> Name;
aaa_server_name(_) -> undefined.

dea_response_local(SessionId, AuthAppId, AuthReqType, OH, OR, NAI, Result) ->
	EapMsk = eap_master_session_key(Result),
	log_eap_master_session_key(NAI, EapMsk),
	#'DEA'{'Session-Id' = SessionId,
	       'Auth-Application-Id' = AuthAppId,
	       'Auth-Request-Type' = AuthReqType,
	       'Result-Code' = result_code(Result),
	       'Origin-Host' = OH,
	       'Origin-Realm' = OR,
	       'User-Name' = [NAI],
	       'EAP-Payload' = encode_result_payload(Result),
	       'EAP-Master-Session-Key' = EapMsk}.

result_code({eap_context, Result, _EapId, _Identity}) -> result_code(Result);
result_code({eap_payload, ResultCode, _Payload}) -> ResultCode;
result_code({ok, _}) -> ?DIAMETER_SUCCESS;
result_code(ok) -> ?DIAMETER_SUCCESS;
result_code({error, #epdg_dia_rc{result_code = ResultCode}}) -> ResultCode;
result_code(#epdg_dia_rc{result_code = ResultCode}) -> ResultCode;
result_code({error, ResultCode}) when is_integer(ResultCode) -> ResultCode;
result_code(ResultCode) when is_integer(ResultCode) -> ResultCode;
result_code(_) -> ?DIAMETER_AUTHORIZATION_REJECTED.

malformed_der_result(Errors) ->
	case lists:any(fun is_missing_avp_error/1, Errors) of
	true -> ?DIAMETER_MISSING_AVP;
	false -> ?DIAMETER_UNABLE_TO_COMPLY
	end.

is_missing_avp_error(?DIAMETER_MISSING_AVP) -> true;
is_missing_avp_error({?DIAMETER_MISSING_AVP, _}) -> true;
is_missing_avp_error(_) -> false.

with_eap_context(Result, EAP, NAI) ->
	{eap_context, Result, maps:get(eap_identifier, EAP, 1), eap_identity(EAP, NAI)}.

eap_master_session_key({eap_context, Result, _EapId, _Identity}) ->
	eap_master_session_key(Result);
eap_master_session_key({ok, #{eap_msk := MSK}}) when is_binary(MSK), byte_size(MSK) =:= 64 ->
	MSK;
eap_master_session_key(_) ->
	[].

log_eap_master_session_key(_NAI, []) ->
	ok;
log_eap_master_session_key(NAI, MSK) ->
	lager:info("STa DEA success includes EAP keying material imsi=~p "
		   "eap_payload=eap_success msk_len=~p key_avp='EAP-Master-Session-Key'~n",
		   [conv:imsi(NAI), byte_size(MSK)]).

encode_result_payload({eap_context, Result, EapId, Identity}) ->
	encode_result_payload(Result, EapId, Identity);
encode_result_payload({eap_payload, _ResultCode, Payload}) ->
	Payload;
encode_result_payload(Result) ->
	encode_result_payload(Result, 1, undefined).

encode_result_payload({ok, [#epdg_auth_tuple{} = Tuple | _]}, EapId, Identity) ->
	Method = aka_prime_method(),
	log_aka_prime_challenge(Identity, Method),
	aaa_eap_aka:challenge(Method, next_eap_id(EapId), Identity, Tuple);
encode_result_payload({ok, _}, EapId, _Identity) ->
	encode_eap_success(EapId);
encode_result_payload(ok, EapId, _Identity) ->
	encode_eap_success(EapId);
encode_result_payload({error, _}, EapId, _Identity) ->
	encode_eap_failure(EapId);
encode_result_payload(_, EapId, _Identity) ->
	encode_eap_failure(EapId).

encode_eap_success(EapId) ->
	<<?EAP_CODE_SUCCESS, (eap_id(EapId)), 4:16/integer-big>>.

encode_eap_failure(EapId) ->
	<<?EAP_CODE_FAILURE, (eap_id(EapId)), 4:16/integer-big>>.

eap_id(EapId) when is_integer(EapId), EapId >= 0, EapId =< 255 ->
	EapId;
eap_id(_) ->
	1.

next_eap_id(EapId) when is_integer(EapId), EapId >= 0, EapId =< 255 ->
	(EapId + 1) band 16#FF;
next_eap_id(_) ->
	1.

eap_identity(EAP, NAI) ->
	case maps:find(authorization, EAP) of
	{ok, Authorization} when is_binary(Authorization) ->
		case aaa_eap_aka:response_identity(Authorization) of
		undefined -> identity_binary(NAI);
		Identity -> Identity
		end;
	_ ->
		identity_binary(NAI)
	end.

identity_binary(Identity) when is_binary(Identity) ->
	Identity;
identity_binary(Identity) when is_list(Identity) ->
	list_to_binary(Identity);
identity_binary(_) ->
	<<>>.

decode_eap_payload(Payload) ->
	Bin = octets_to_binary(Payload),
	try binary_to_term(Bin, [safe]) of
	Map when is_map(Map) -> Map;
	_ when is_binary(Bin) -> decode_standard_eap_payload(Bin);
	_ -> #{}
	catch
	_:_ when is_binary(Bin) -> decode_standard_eap_payload(Bin);
	_:_ -> #{}
	end.

octets_to_binary(Payload) when is_binary(Payload) ->
	Payload;
octets_to_binary(Payload) when is_list(Payload) ->
	try list_to_binary(Payload)
	catch
	_:_ -> undefined
	end;
octets_to_binary(_) ->
	undefined.

decode_standard_eap_payload(<<_Code, EapId, Len:16/integer-big, _/binary>> = Payload)
		when Len =< byte_size(Payload) ->
	#{eap_identifier => EapId, authorization => Payload};
decode_standard_eap_payload(Payload) when is_binary(Payload) ->
	#{authorization => Payload};
decode_standard_eap_payload(_) ->
	#{}.

aka_identity_request(#{authorization := <<2, EapId, Len:16/integer-big, 1, _/binary>> = Payload})
		when Len =< byte_size(Payload) ->
	{ok, aaa_eap_aka:identity_request(aka_prime, next_eap_id(EapId))};
aka_identity_request(_) ->
	false.

aka_prime_method() ->
	{aka_prime, aaa_eap_aka:aka_prime_network_name()}.

log_aka_prime_challenge(Identity, {aka_prime, NetworkName}) ->
	lager:info("eap_aka_prime: building challenge imsi=~p access_if=sta kdf_input=~p auth_scheme=\"EAP-AKA'\"~n",
		   [Identity, NetworkName]),
	case NetworkName of
	<<"WLAN">> ->
		lager:warning("eap_aka_prime: AT_KDF_INPUT is legacy WLAN; check eap_aka_prime_network_name config~n");
	_ ->
		ok
	end.

log_eap_notification_response(EAP) ->
	Details = aaa_eap_aka:notification_response_details(maps:get(authorization, EAP, undefined)),
	case maps:get(valid, Details, false) of
	true ->
		lager:info("eap_aka_prime: notification response eap_id=~p notification_value=~p "
			   "notification_meaning=~p raw_payload_hex=~p~n",
			   [maps:get(eap_identifier, Details, undefined),
			    maps:get(notification_value, Details, undefined),
			    maps:get(notification_meaning, Details, undefined),
			    maps:get(raw_payload_hex, Details, undefined)]);
	false ->
		ok
	end.

user_name([NAI | _]) -> NAI;
user_name([]) -> "".

first_or_undefined([Value | _]) -> Value;
first_or_undefined([]) -> undefined.

service_selection(#'DER'{'Service-Selection' = [Value | _]}) ->
	Value;
service_selection(#'DER'{'AVP' = Avps}) ->
	first_or_undefined([Value || #diameter_avp{code = 493, vendor_id = 10415, data = Value} <- Avps]);
service_selection(_) ->
	undefined.

-ifdef(TEST).

dea_success_includes_eap_master_session_key_test() ->
	MSK = <<1:512>>,
	DEA = dea_response(<<"session">>, ?DIAMETER_APP_ID_STa, 1,
			   <<"aaa.localdomain">>, <<"localdomain">>,
			   <<"311435000070571">>, {ok, #{eap_msk => MSK}}),
	?assertEqual(?DIAMETER_SUCCESS, DEA#'DEA'.'Result-Code'),
	?assertEqual(MSK, DEA#'DEA'.'EAP-Master-Session-Key'),
	?assertEqual(64, byte_size(DEA#'DEA'.'EAP-Master-Session-Key')),
	?assertMatch(<<?EAP_CODE_SUCCESS, 1, 4:16/integer-big>>, DEA#'DEA'.'EAP-Payload').

sta_redirect_result() ->
	%% DIAMETER_ERROR_IDENTITY_ALREADY_REGISTERED from the HSS, with the AAA on record
	{eap_context, {error, #epdg_dia_rc{vendor_id = 10415, result_code = 5005,
	                                    aaa_server_name = <<"aaa2.localdomain">>}}, 1, undefined}.

sta_dea_redirects_to_aaa_on_record_test() ->
	Ans = dea_response("session", ?DIAMETER_APP_ID_STa, 1, <<"aaa.local">>, <<"local">>,
			   <<"0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org">>,
			   sta_redirect_result()),
	?assertMatch(#'diameter_base_answer-message'{'Session-Id' = ["session"],
						      'Result-Code' = ?DIAMETER_REDIRECT_INDICATION,
						      'AVP' = [#diameter_avp{name = 'Redirect-Host',
									     value = <<"aaa://aaa2.localdomain">>}]},
		     Ans).

sta_dea_redirect_encodes_as_answer_message_with_e_bit_test() ->
	Ans = dea_response(<<"session">>, ?DIAMETER_APP_ID_STa, 1, <<"aaa.local">>, <<"local">>,
			   <<"0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org">>,
			   sta_redirect_result()),
	%% As diameter encodes a reply: the request's command code and application id,
	%% rfc => 6733 (the service default), so Redirect-Host takes the RFC 6733
	%% defaults for port and transport.
	Hdr = #diameter_header{version = 1, cmd_code = 268, application_id = ?DIAMETER_APP_ID_STa,
				hop_by_hop_id = 1, end_to_end_id = 2,
				is_request = false, is_proxiable = true},
	#diameter_packet{bin = <<1, _Len:24, Flags, 268:24, _/binary>> = Bin} =
		diameter_codec:encode(diameter_gen_base_rfc6733, #{rfc => 6733, ordered_encode => false},
				      #diameter_packet{header = Hdr, msg = Ans}),
	?assertEqual(16#20, Flags band 16#20),
	%% strict_mbit off: Redirect-Host is only allowed through * [ AVP ].
	#diameter_packet{msg = Decoded, errors = []} =
		diameter_codec:decode({diameter_gen_base_rfc6733, diameter_3gpp_ts29_273_sta},
				      #{decode_format => record, string_decode => false,
					strict_mbit => false, rfc => 6733}, Bin),
	#'diameter_base_answer-message'{'Result-Code' = ResultCode, 'AVP' = Avps} = Decoded,
	?assertEqual(?DIAMETER_REDIRECT_INDICATION, ResultCode),
	?assertEqual([<<"aaa://aaa2.localdomain">>],
		     [Data || #diameter_avp{code = 292, data = Data} <- Avps]).

sta_dea_failure_without_aaa_on_record_is_not_redirected_test() ->
	DEA = dea_response("session", ?DIAMETER_APP_ID_STa, 1, <<"aaa.local">>, <<"local">>,
			   <<"0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org">>,
			   {error, #epdg_dia_rc{result_code = 5012}}),
	?assertMatch(#'DEA'{'Result-Code' = 5012}, DEA).

dea_failure_does_not_include_eap_master_session_key_test() ->
	DEA = dea_response(<<"session">>, ?DIAMETER_APP_ID_STa, 1,
			   <<"aaa.localdomain">>, <<"localdomain">>,
			   <<"311435000070571">>, {error, ?DIAMETER_AUTHORIZATION_REJECTED}),
	?assertEqual([], DEA#'DEA'.'EAP-Master-Session-Key').

%% Pending requests: an entry is removed once its request is answered, however
%% it is answered, so that a later answer reaches the request waiting for it.
pending_test_() ->
	{foreach, fun start_pending_server/0, fun stop_pending_server/1,
	 [fun pending_direct_answer_leaves_no_entry/0,
	  fun pending_exception_leaves_no_entry/0,
	  {timeout, 10, fun pending_delayed_answer_after_direct_answer/0},
	  fun pending_two_requests_get_their_own_answer/0,
	  fun pending_cancel_keeps_other_request/0]}.

start_pending_server() ->
	{ok, Pid} = aaa_diameter_sta:start_link(),
	unlink(Pid),
	Pid.

stop_pending_server(Pid) ->
	Ref = monitor(process, Pid),
	exit(Pid, kill),
	receive {'DOWN', Ref, process, Pid, _} -> ok end.

pending_direct_answer_leaves_no_entry() ->
	[begin
		?assertEqual(Expected, run_pending("1", Kind, fun() -> Reply end)),
		?assertEqual([], ets:tab2list(sta_auth_req))
	 end || Kind <- [dea_auth_resp, dea_auth_compl_resp, sta],
		{Reply, Expected} <- [{{ok, 2001}, 2001},
				      {{error, 5002}, {error, 5002}},
				      {other, other}]].

pending_exception_leaves_no_entry() ->
	?assertError(failed, run_pending("1", sta, fun() -> error(failed) end)),
	?assertEqual([], ets:tab2list(sta_auth_req)).

pending_delayed_answer_after_direct_answer() ->
	[begin
		%% Every Diameter request is handled in its own process.
		{_, Ref} = spawn_monitor(fun() ->
			{error, 5002} = run_pending("1", Kind, fun() -> {error, 5002} end)
		end),
		receive {'DOWN', Ref, process, _, Reason} -> ?assertEqual(normal, Reason) end,
		?assertEqual(2001, run_pending("1", Kind,
					       fun() -> send_pending_answer(Kind, "1", 2001) end)),
		?assertEqual([], ets:tab2list(sta_auth_req))
	 end || Kind <- [dea_auth_resp, dea_auth_compl_resp, sta]].

send_pending_answer(dea_auth_resp, Imsi, Result) ->
	aaa_diameter_sta:tx_dea_auth_response(Imsi, Result);
send_pending_answer(dea_auth_compl_resp, Imsi, Result) ->
	aaa_diameter_sta:tx_dea_auth_compl_response(Imsi, Result);
send_pending_answer(sta, Imsi, Result) ->
	aaa_diameter_sta:tx_session_termination_answer(Imsi, Result).

pending_two_requests_get_their_own_answer() ->
	A = start_pending_request("1"),
	B = start_pending_request("1"),
	aaa_diameter_sta:tx_session_termination_answer("1", 2001),
	?assertEqual(2001, pending_result(A)),
	aaa_diameter_sta:tx_session_termination_answer("1", 5012),
	?assertEqual(5012, pending_result(B)),
	?assertEqual([], ets:tab2list(sta_auth_req)).

%% A request answered directly does not remove the entry of one still waiting.
pending_cancel_keeps_other_request() ->
	A = start_pending_request("1"),
	{error, 5002} = run_pending("1", sta, fun() -> {error, 5002} end),
	aaa_diameter_sta:tx_session_termination_answer("1", 2001),
	?assertEqual(2001, pending_result(A)).

%% Returns once the request is registered and waits for its answer.
start_pending_request(Imsi) ->
	Test = self(),
	Pid = spawn_link(fun() ->
		Result = run_pending(Imsi, sta, fun() -> Test ! {waiting, self()}, ok end),
		Test ! {result, self(), Result}
	end),
	receive {waiting, Pid} -> Pid after 1000 -> error(not_registered) end.

pending_result(Pid) ->
	receive {result, Pid, Result} -> Result after 1000 -> no_answer end.

% An EAP Authentication-Reject is passed to the UE FSM, which is not stopped.
ue_auth_reject_is_passed_to_fsm_test() ->
	Imsi = "311435300070598",
	Test = self(),
	Fsm = spawn(fun() ->
		receive {'$gen_call', From, Req} ->
			gen_statem:reply(From, ok),
			Test ! {fsm_call, Req}
		end
	end),
	true = register(aaa_ue_fsm:get_server_name_by_imsi(Imsi), Fsm),
	Reject = <<2, 1, 8:16, 50, 2, 0:16>>,
	Caps = #diameter_caps{origin_host = {"aaa", "dra"}, origin_realm = {"r", "r"}},
	Req = #'DER'{'Session-Id' = "gw;1", 'Auth-Application-Id' = 1, 'Origin-Host' = "gw",
		     'Origin-Realm' = "r", 'Destination-Realm' = "r", 'Auth-Request-Type' = 1,
		     'User-Name' = [Imsi], 'EAP-Payload' = Reject},
	{reply, #'DEA'{'Result-Code' = RC}} =
		handle_request(#diameter_packet{msg = Req, errors = []}, svc, {peer, Caps}),
	?assertEqual(?DIAMETER_AUTHORIZATION_REJECTED, RC),
	receive {fsm_call, Call} -> ?assertEqual({rx_access_auth_failure, "gw;1"}, Call)
	after 1000 -> ?assert(false)
	end.

% A login without an IMSI does not reach the UE FSM or the HSS.
login_without_imsi_is_rejected_test() ->
	Caps = #diameter_caps{origin_host = {"aaa", "dra"}, origin_realm = {"r", "r"}},
	Identity = <<"2abcdef@nai.epc.mnc435.mcc311.3gppnetwork.org">>,
	Payload = <<2, 7, (5 + byte_size(Identity)):16, 1, Identity/binary>>,
	[begin
		DER = #'DER'{'Session-Id' = "gw;1", 'Origin-Host' = "gw", 'Origin-Realm' = "r",
			     'Auth-Application-Id' = 1, 'Auth-Request-Type' = 3, 'User-Name' = UserName,
			     'EAP-Payload' = Payload},
		{reply, #'DEA'{'Result-Code' = 5003, 'EAP-Payload' = Eap}} =
			handle_request(#diameter_packet{msg = DER, errors = []}, svc, {peer, Caps}),
		?assertMatch(<<?EAP_CODE_FAILURE, _/binary>>, iolist_to_binary(Eap)),
		?assertEqual(undefined, aaa_ue_fsm:get_pid_by_imsi(undefined))
	 end || UserName <- [[], ["2abcdef@nai.epc.mnc435.mcc311.3gppnetwork.org"], ["258405627015@nai.epc.mnc435.mcc311.3gppnetwork.org"]]].

% Login (DER) and STR find the same user, whatever the form of the name is.
login_and_str_find_the_same_user_test_() ->
	{timeout, 30, fun() ->
		Imsi = "31143530007052",
		Test = self(),
		Fsm = spawn(fun Loop() ->
			receive {'$gen_call', From, Req} ->
				gen_statem:reply(From, {error, 5012}),
				Test ! {fsm_call, element(1, Req)},
				Loop()
			end
		end),
		register(aaa_ue_fsm:get_server_name_by_imsi(Imsi), Fsm),
		{ok, Server} = aaa_diameter_sta:start_link(),
		unlink(Server),
		Caps = #diameter_caps{origin_host = {"aaa", "dra"}, origin_realm = {"r", "r"}},
		try
			[begin
				DER = #'DER'{'Session-Id' = "gw;1", 'Origin-Host' = "gw", 'Origin-Realm' = "r",
					     'Auth-Application-Id' = 1, 'Auth-Request-Type' = 3, 'User-Name' = [Name],
					     'EAP-Payload' = term_to_binary(#{})},
				{reply, #'DEA'{'User-Name' = [Name]}} =
					handle_request(#diameter_packet{msg = DER, errors = []}, svc, {peer, Caps}),
				?assertEqual(rx_access_auth_request, receive {fsm_call, A} -> A after 500 -> none end),
				STR = #'STR'{'Session-Id' = "gw;1", 'Termination-Cause' = 1, 'User-Name' = [Name]},
				{reply, #'STA'{'Result-Code' = 5012}} =
					handle_request(#diameter_packet{msg = STR, errors = []}, svc, {peer, Caps}),
				?assertEqual(rx_access_session_termination, receive {fsm_call, B} -> B after 500 -> none end)
			 end || Digit <- ["", "0", "6"], Realm <- ["", "@nai.epc.mnc435.mcc311.3gppnetwork.org"],
				Name <- [Digit ++ Imsi ++ Realm], length(Digit ++ Imsi) < 15 orelse Realm =/= ""]
		after
			[begin
				Ref = monitor(process, Pid),
				exit(Pid, kill),
				receive {'DOWN', Ref, process, Pid, _} -> ok end
			 end || Pid <- [Fsm, Server]]
		end
	end}.

-endif.
