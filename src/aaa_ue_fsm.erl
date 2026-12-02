% UE FSM
% (C) 2023 by sysmocom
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

-module(aaa_ue_fsm).
-behaviour(gen_statem).
-define(NAME, aaa_ue_fsm).

-include_lib("diameter/include/diameter.hrl").
-include_lib("diameter_3gpp_ts29_229.hrl").
-include_lib("diameter_3gpp_ts29_273_s6b.hrl").
-include("conv.hrl").
-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").
-export([log/2]).
-endif.

-export([start/1, stop/1]).
-export([init/1,callback_mode/0, handle_event/4, format_status/1,terminate/3]).
-export([get_server_name_by_imsi/1, get_pid_by_imsi/1]).
-export([usable_mip6_agent_info/1]).
-export([ev_rx_access_auth_request/2, ev_rx_access_auth_complete/2,
         ev_rx_access_reauth_answer/2, ev_rx_access_auth_request_cmd/2,
         ev_rx_access_auth_failure/2, ev_rx_access_session_termination/3, ev_rx_access_abort_session_answer/3,
         ev_rx_swm_der_auth_req/2, ev_rx_swm_der_auth_compl/2,
         ev_rx_swm_reauth_answer/3, ev_rx_swm_auth_request/1,
         ev_rx_swm_str/2, ev_rx_swm_asa/2,
         ev_rx_swx_maa/2, ev_rx_swx_saa/2, ev_rx_swx_ppr/2, ev_rx_swx_rtr/1,
         ev_rx_s6b_aar/2, ev_rx_s6b_str/2, ev_rx_s6b_raa/2, ev_rx_s6b_asa/2]).
-export([state_new/3,
         state_wait_swx_maa/3,
         state_wait_swx_saa/3,
         state_authenticated/3,
         state_authenticated_wait_swx_saa/3,
         state_dereg_net_initiated_wait_s6b_asa/3,
         state_dereg_net_initiated_wait_swm_asa/3]).

-define(TIMEOUT_VAL_WAIT_S6b_ANSWER, 10000).
-define(TIMEOUT_VAL_WAIT_SWm_ANSWER, 10000).
-define(TIMEOUT_VAL_WAIT_S6b_AAR_AUTH, 30000).
%% A login whose UE does not answer the EAP challenge within this time is abandoned.
%% A failed deregistration is tried again after the same time.
-define(TIMEOUT_VAL_LOGIN_ABANDONED, 60000).
-define(DEREG_MAX_RETRIES, 3).
-define(EAP_CODE_RESPONSE, 2).
-define(EAP_TYPE_AKA, 23).
-define(EAP_TYPE_AKA_PRIME, 50).
-define(EAP_AKA_SUBTYPE_CHALLENGE, 1).

-record(ue_fsm_data, {
        imsi                       :: string(),
        nai                        :: string(),
        apn                        :: string(),
        access_if                  :: swm | sta | undefined,
        access_type                :: s2b | s2a | undefined,
        %% SWm: #{origin_host, origin_realm, peer} of the DER, see aaa_diameter_swm.
        access_gateway_host        :: string() | map() | undefined,
        access_session_id          :: string() | undefined,
	        access_auth_final = false  :: boolean(),
	        access_sess_active = false :: boolean(), %% STa only, see swm_sessions for SWm
	        %% Active SWm sessions (one per IKE SA / PDN connection, TS 29.273
	        %% 7.1.2.1.1), keyed by the SWm Session-Id: #{apn => APN,
	        %% nai => permanent NAI, epdg => access_gateway_host}.
	        swm_sessions = #{}         :: map(),
	        %% Access STR waiting for its SAR USER_DEREGISTRATION answer.
	        str_pending                :: {swm | sta, SessionId :: term()} | undefined,
	        %% SAR USER_DEREGISTRATION is due if the login in progress does not
	        %% succeed: the last session ended meanwhile, or the HSS registered
	        %% the user for a login that the AAA then rejected.
	        %% Also while a failed SAR USER_DEREGISTRATION waits to be sent again.
	        dereg_due = false          :: boolean(),
	        dereg_retries = 0          :: non_neg_integer(),
	        access_auth_identity        :: binary() | undefined,
	        access_auth_tuple          :: #epdg_auth_tuple{} | undefined,
	        access_auth_keying_material = #{} :: map(),
	        s6b_resp_pid               :: pid() | undefined,
	        %% Active S6b sessions (one per PDN connection, TS 29.273 9.1.2.3.1),
	        %% keyed by the S6b Session-Id: #{apn => APN, nai => NAI, agent_info => MIP6-Agent-Info}.
	        s6b_sessions = #{}         :: map(),
	        %% S6b AAR waiting for its SAR PGW_UPDATE answer: {SessionId, Session}.
	        s6b_pending                :: {term(), map()} | undefined,
	        s6b_authz = #{}            :: map()
	        }).

get_server_name_by_imsi(Imsi) ->
        ServerName = lists:concat([?NAME, "_", Imsi]),
        list_to_atom(ServerName).

get_pid_by_imsi(Imsi) ->
        ServerName = get_server_name_by_imsi(Imsi),
        whereis(ServerName).

start(Imsi) ->
        ServerName = get_server_name_by_imsi(Imsi),
        lager:info("ue_fsm start_link(~p)~n", [ServerName]),
        %% No {debug, [trace]}: it prints every event, with the keys in it.
        gen_statem:start({local, ServerName}, ?MODULE, Imsi, []).

stop(SrvRef) ->
        try
                gen_statem:stop(SrvRef)
        catch
        exit:Err ->
                {error, Err}
        end.

ev_rx_swm_der_auth_req(Pid, {PdpTypeNr, Apn, EAP}) ->
        lager:info("ue_fsm ev_rx_swm_der_auth_req~n", []),
        ev_rx_access_auth_request(Pid, {swm, s2b, undefined, undefined, undefined, Apn, PdpTypeNr, EAP, []}).

ev_rx_access_auth_request(Pid, {AccessIf, AccessType, GatewayHost, SessionId, NAI, Apn, PdpTypeNr, EAP, ExtraAVPs}) ->
        lager:info("ue_fsm ev_rx_access_auth_request access_if=~p access_type=~p~n", [AccessIf, AccessType]),
        try
                gen_statem:call(Pid, {rx_access_auth_request, AccessIf, AccessType, GatewayHost,
                                      SessionId, NAI, Apn, PdpTypeNr, EAP, ExtraAVPs})
        catch
        exit:Err ->
                {error, Err}
        end.
ev_rx_swm_reauth_answer(Pid, SessionId, Result) ->
        lager:info("ue_fsm ev_rx_swm_reauth_answer~n", []),
        ev_rx_access_reauth_answer(Pid, {swm, SessionId, Result}).

%% SessionId: of the RAR; undefined for STa.
ev_rx_access_reauth_answer(Pid, {AccessIf, SessionId, Result}) ->
        lager:info("ue_fsm ev_rx_access_reauth_answer access_if=~p~n", [AccessIf]),
        try
                gen_statem:call(Pid, {rx_access_reauth_answer, AccessIf, SessionId, Result})
        catch
        exit:Err ->
                {error, Err}
        end.

ev_rx_swm_auth_request(Pid) ->
        lager:info("ue_fsm ev_rx_swm_auth_request~n", []),
        ev_rx_access_auth_request_cmd(Pid, swm).

ev_rx_access_auth_request_cmd(Pid, AccessIf) ->
        lager:info("ue_fsm ev_rx_access_auth_request_cmd access_if=~p~n", [AccessIf]),
        try
                gen_statem:call(Pid, {rx_access_auth_request_cmd, AccessIf})
        catch
        exit:Err ->
                {error, Err}
        end.

ev_rx_swm_der_auth_compl(Pid, Apn) ->
        lager:info("ue_fsm ev_rx_swm_der_auth_compl~n", []),
        ev_rx_access_auth_complete(Pid, {swm, Apn, ok}).

ev_rx_access_auth_complete(Pid, {AccessIf, Apn, Result}) ->
        lager:info("ue_fsm ev_rx_access_auth_complete access_if=~p~n", [AccessIf]),
        try
                gen_statem:call(Pid, {rx_access_auth_complete, AccessIf, Apn, Result})
        catch
        exit:Err ->
                {error, Err}
        end.

%% The UE ended the EAP exchange of the access session SessionId.
ev_rx_access_auth_failure(Pid, SessionId) ->
        lager:info("ue_fsm ev_rx_access_auth_failure session_id=~p~n", [SessionId]),
        try
                gen_statem:call(Pid, {rx_access_auth_failure, SessionId})
        catch
        exit:Err ->
                {error, Err}
        end.

ev_rx_swm_str(Pid, SessionId) ->
        lager:info("ue_fsm ev_rx_swm_str~n", []),
        ev_rx_access_session_termination(Pid, swm, SessionId).

ev_rx_access_session_termination(Pid, AccessIf, SessionId) ->
        lager:info("ue_fsm ev_rx_access_session_termination access_if=~p session_id=~p~n", [AccessIf, SessionId]),
        try
                gen_statem:call(Pid, {rx_access_session_termination, AccessIf, SessionId})
        catch
        exit:Err ->
                {error, Err}
        end.

ev_rx_swm_asa(Pid, SessionId) ->
        lager:info("ue_fsm ev_rx_swm_asa~n", []),
        ev_rx_access_abort_session_answer(Pid, swm, SessionId).

%% SessionId: of the ASR; undefined for STa.
ev_rx_access_abort_session_answer(Pid, AccessIf, SessionId) ->
        lager:info("ue_fsm ev_rx_access_abort_session_answer access_if=~p session_id=~p~n", [AccessIf, SessionId]),
        try
                gen_statem:call(Pid, {rx_access_abort_session_answer, AccessIf, SessionId})
        catch
        exit:Err ->
                {error, Err}
        end.

ev_rx_swx_maa(Pid, Result) ->
        lager:info("ue_fsm ev_rx_swx_maa~n", []),
        try
                gen_statem:call(Pid, {rx_swx_maa, Result})
        catch
        exit:Err ->
                {error, Err}
        end.

ev_rx_swx_saa(Pid, Result) ->
        lager:info("ue_fsm ev_rx_swx_saa~n", []),
        try
                gen_statem:call(Pid, {rx_swx_saa, Result})
        catch
        exit:Err ->
                {error, Err}
        end.

%% N3UAopt: the PPR's Non-3GPP-User-Data ([] or [#'Non-3GPP-User-Data'{}]).
ev_rx_swx_ppr(Pid, N3UAopt) ->
        lager:info("ue_fsm ev_rx_swx_ppr~n", []),
        try
                gen_statem:call(Pid, {rx_swx_ppr, N3UAopt})
        catch
        exit:Err ->
                {error, Err}
        end.

ev_rx_swx_rtr(Pid) ->
        lager:info("ue_fsm ev_rx_swx_rtr~n", []),
        try
                gen_statem:call(Pid, rx_swx_rtr)
        catch
        exit:Err ->
                {error, Err}
        end.

%% Pgw: #{origin_host, origin_realm, peer} of the AAR, see aaa_diameter_s6b.
ev_rx_s6b_aar(Pid, {SessionId, NAI, Apn, AgentInfoOpt, VNIOpt, Mip6FeatureVectorOpt, Pgw}) ->
        lager:info("ue_fsm ev_rx_s6b_aar: ~p ~p ~p ~p ~p ~p ~p~n", [SessionId, NAI, Apn, AgentInfoOpt, VNIOpt, Mip6FeatureVectorOpt, Pgw]),
        try
                gen_statem:call(Pid, {rx_s6b_aar, SessionId, NAI, Apn, AgentInfoOpt, VNIOpt, Mip6FeatureVectorOpt, Pgw}, ?TIMEOUT_VAL_WAIT_S6b_AAR_AUTH)
        catch
        exit:Err ->
                {error, Err}
        end.

ev_rx_s6b_raa(Pid, Result) ->
        lager:info("ue_fsm ev_rx_s6b_raa: ~p~n", [aaa_log:safe(Result)]),
        try
                gen_statem:call(Pid, {rx_s6b_raa, Result})
        catch
        exit:Err ->
                {error, Err}
        end.

ev_rx_s6b_asa(Pid, {SessionId, Result}) ->
        lager:info("ue_fsm ev_rx_s6b_asa: ~p ~p~n", [SessionId, aaa_log:safe(Result)]),
        try
                gen_statem:call(Pid, {rx_s6b_asa, SessionId, Result})
        catch
        exit:Err ->
                {error, Err}
        end.

ev_rx_s6b_str(Pid, SessionId) ->
        lager:info("ue_fsm ev_rx_s6b_str: ~p~n", [SessionId]),
        try
                gen_statem:call(Pid, {rx_s6b_str, SessionId})
        catch
        exit:Err ->
                {error, Err}
        end.

%% ------------------------------------------------------------------
%% Internal helpers
%% ------------------------------------------------------------------

tx_access_auth_response(#ue_fsm_data{access_if = swm, imsi = Imsi}, Result) ->
        aaa_diameter_swm:tx_dea_auth_response(Imsi, Result);
tx_access_auth_response(#ue_fsm_data{access_if = sta, imsi = Imsi}, Result) ->
        aaa_diameter_sta:tx_dea_auth_response(Imsi, Result);
tx_access_auth_response(Data, Result) ->
        lager:error("No access auth response sender for access_if=~p result=~p~n",
                    [Data#ue_fsm_data.access_if, aaa_log:safe(Result)]),
        {error, unsupported_access_if}.

access_auth_response_result(#ue_fsm_data{access_auth_final = true}, {ok, _AuthTuples}) ->
        ok;
access_auth_response_result(Data, {error, #epdg_dia_rc{} = SwxDiaRC}) ->
        DiaRC = dia_rc_from_swx_error(SwxDiaRC),
        log_swx_rejection(Data, "MAR", SwxDiaRC, DiaRC),
        {error, DiaRC};
access_auth_response_result(_Data, Result) ->
        Result.

finalize_access_auth(#ue_fsm_data{access_auth_final = true} = Data, {ok, _AuthTuples}) ->
	        (sta_access_authenticated(Data))#ue_fsm_data{access_auth_final = false};
finalize_access_auth(Data, _Result) ->
	        Data.

%% A SWm session only becomes active with its SAA, see login_succeeded/1.
sta_access_authenticated(#ue_fsm_data{access_if = swm} = Data) ->
        Data;
sta_access_authenticated(Data) ->
        Data#ue_fsm_data{access_sess_active = true}.

%% The access is authenticated and authorized: the login succeeded.
login_succeeded(Data) ->
        add_access_session(Data#ue_fsm_data{dereg_due = false, dereg_retries = 0}).

same_session(_SessionId, undefined) ->
        false;
same_session(SessionIdA, SessionIdB) ->
        conv:session_id(SessionIdA) =:= conv:session_id(SessionIdB).

%% A login is in progress from its EAP challenge to its result.
login_in_progress(#ue_fsm_data{access_auth_tuple = Tuple}) ->
        Tuple =/= undefined.

%% The login failed or was abandoned: go on with the sessions that are still
%% active. If the last one ended meanwhile, deregister now.
login_failed(Data, Actions) ->
        Data1 = Data#ue_fsm_data{access_auth_tuple = undefined,
                                  access_auth_identity = undefined,
                                  access_auth_keying_material = #{}},
        case {any_sess_active(Data1), Data1#ue_fsm_data.dereg_due} of
        {true, _} ->
                {next_state, state_authenticated, Data1#ue_fsm_data{dereg_due = false}, Actions};
        {false, true} ->
                lager:info("ue_fsm imsi=~p no login in progress and no session left, deregistering~n",
                           [Data1#ue_fsm_data.imsi]),
                case tx_deregistration(Data1) of
                ok ->   {next_state, state_authenticated_wait_swx_saa,
                         Data1#ue_fsm_data{dereg_due = false}, Actions};
                {error, _Err} ->
                        Data2 = retry_deregistration(Data1),
                        %% state_new may already be the current state: its enter
                        %% call, which starts the timer, is not made then
                        Timer = [{state_timeout, ?TIMEOUT_VAL_LOGIN_ABANDONED, login_abandoned}
                                 || Data2#ue_fsm_data.dereg_due],
                        {next_state, state_new, Data2, Actions ++ Timer}
                end;
        {false, false} ->
                {next_state, state_new, Data1, Actions}
        end.

tx_deregistration(#ue_fsm_data{imsi = Imsi, apn = Apn}) ->
        case aaa_diameter_swx:server_assignment_request(Imsi,
                                                        ?'DIAMETER_CX_SERVER-ASSIGNMENT-TYPE_USER_DEREGISTRATION',
                                                        Apn, []) of
        ok ->   ok;
        {error, Err} -> %% e.g. no connection to the HSS
                lager:error("ue_fsm imsi=~p SAR USER_DEREGISTRATION not sent: ~p~n", [Imsi, aaa_log:safe(Err)]),
                {error, Err}
        end.

%% The SAR USER_DEREGISTRATION could not be sent or failed for now. state_new
%% tries again later, unless a new login succeeds before.
retry_deregistration(#ue_fsm_data{dereg_retries = Retries} = Data) when Retries < ?DEREG_MAX_RETRIES ->
        Data#ue_fsm_data{dereg_due = true, dereg_retries = Retries + 1};
retry_deregistration(Data) ->
        lager:error("ue_fsm imsi=~p deregistration failed, giving up: the HSS still has the user registered~n",
                    [Data#ue_fsm_data.imsi]),
        Data#ue_fsm_data{dereg_due = false, dereg_retries = 0}.

%% Result of the SAR USER_DEREGISTRATION.
deregistration_result({error, _SAType, SwxDiaRC}, Data) ->
        case temporary_swx_error(SwxDiaRC) of
        true ->
                retry_deregistration(Data);
        false ->
                log_swx_rejection(Data, "SAR USER_DEREGISTRATION", SwxDiaRC, SwxDiaRC),
                Data#ue_fsm_data{dereg_due = false, dereg_retries = 0}
        end;
deregistration_result({ok, _SAType, _ResInfo}, Data) ->
        Data#ue_fsm_data{dereg_due = false, dereg_retries = 0}.

%% No answer (reported as UNABLE_TO_COMPLY), UNABLE_TO_COMPLY,
%% UNABLE_TO_DELIVER, TOO_BUSY and all transient failures (4xxx).
temporary_swx_error(#epdg_dia_rc{vendor_id = undefined, result_code = RC})
                when RC =:= 5012; RC =:= 3002; RC =:= 3004 ->
        true;
temporary_swx_error(#epdg_dia_rc{result_code = RC}) ->
        RC >= 4000 andalso RC < 5000.

%% A session ended during a login. If it was the last one, the deregistration
%% waits for the result of the login: the HSS would remove this AAA from the
%% user and reject the SAR REGISTRATION of the login.
session_ended_during_login(Data) ->
        Data#ue_fsm_data{dereg_due = not any_sess_active(Data)}.

add_access_session(#ue_fsm_data{access_if = swm, access_session_id = undefined} = Data) ->
        Data;
add_access_session(#ue_fsm_data{access_if = swm, access_session_id = SessionId,
                                swm_sessions = Sessions} = Data) ->
        Session = #{apn => Data#ue_fsm_data.apn,
                    nai => permanent_nai(Data),
                    epdg => Data#ue_fsm_data.access_gateway_host},
        Data#ue_fsm_data{swm_sessions = maps:put(conv:session_id(SessionId), Session, Sessions)};
add_access_session(Data) ->
        Data#ue_fsm_data{access_sess_active = true}.

%% The permanent identity with the realm of the login name.
permanent_nai(#ue_fsm_data{imsi = Imsi, nai = NAI}) ->
        case binary:split(identity_binary(NAI), <<"@">>) of
        [_User, Realm] -> lists:concat([Imsi, "@", binary_to_list(Realm)]);
        _ -> Imsi
        end.

access_sess_active(#ue_fsm_data{access_sess_active = StaActive, swm_sessions = SwmSessions}) ->
        StaActive orelse map_size(SwmSessions) > 0.

%% Remove the session named by an access STR. An SWm STR must name an active
%% session of the user (TS 29.273 7.1.2.3.2).
take_access_session(swm, SessionId, #ue_fsm_data{swm_sessions = Sessions} = Data) ->
        case maps:take(conv:session_id(SessionId), Sessions) of
        {_Session, Rest} -> {ok, Data#ue_fsm_data{swm_sessions = Rest}};
        error -> error
        end;
take_access_session(sta, _SessionId, #ue_fsm_data{access_sess_active = true} = Data) ->
        {ok, Data#ue_fsm_data{access_sess_active = false}};
take_access_session(_AccessIf, _SessionId, _Data) ->
        error.

remember_access_auth_tuple(Data, {ok, [#epdg_auth_tuple{} = Tuple | _]}) ->
	        Data#ue_fsm_data{access_auth_tuple = Tuple};
remember_access_auth_tuple(Data, _) ->
	        Data#ue_fsm_data{access_auth_tuple = undefined,
	                          access_auth_identity = undefined}.

access_auth_finalized(#ue_fsm_data{access_auth_final = true}, {ok, _AuthTuples}) ->
	        true;
access_auth_finalized(_Data, _Result) ->
	        false.

tx_access_auth_complete_response(#ue_fsm_data{access_if = swm, imsi = Imsi}, Result) ->
        aaa_diameter_swm:tx_dea_auth_compl_response(Imsi, Result);
tx_access_auth_complete_response(#ue_fsm_data{access_if = sta, imsi = Imsi}, Result) ->
        aaa_diameter_sta:tx_dea_auth_compl_response(Imsi, Result);
tx_access_auth_complete_response(Data, Result) ->
        lager:error("No access auth complete response sender for access_if=~p result=~p~n",
                    [Data#ue_fsm_data.access_if, aaa_log:safe(Result)]),
        {error, unsupported_access_if}.

%% Answer the request waiting for the SAR REGISTRATION of a rejected login.
tx_access_login_rejected(#ue_fsm_data{access_if = swm, access_auth_keying_material = #{eap_msk := _}} = Data, Error) ->
        tx_access_auth_response(Data, Error);
tx_access_login_rejected(Data, Error) ->
        tx_access_auth_complete_response(Data, Error).

%% One RAR per SWm session whose APN changed. The STa session is one per user.
tx_access_reauth_requests(ChangedApns, #ue_fsm_data{imsi = Imsi, swm_sessions = SwmSessions} = Data) ->
        [aaa_diameter_swm:tx_reauth_request(SessionId, maps:get(nai, Session, Imsi), maps:get(epdg, Session, undefined))
         || {SessionId, #{apn := Apn} = Session} <- maps:to_list(SwmSessions), lists:member(Apn, ChangedApns)],
        [aaa_diameter_sta:tx_reauth_request(Imsi) || Data#ue_fsm_data.access_sess_active],
        ok.

%% Answer the side that sent the STR: access_if is the side of the latest login.
tx_access_session_termination_answer(#ue_fsm_data{str_pending = {swm, SessionId}, imsi = Imsi}, DiaRC) ->
        aaa_diameter_swm:tx_session_termination_answer(Imsi, SessionId, DiaRC);
tx_access_session_termination_answer(#ue_fsm_data{str_pending = {sta, _SessionId}, imsi = Imsi}, DiaRC) ->
        aaa_diameter_sta:tx_session_termination_answer(Imsi, DiaRC);
tx_access_session_termination_answer(#ue_fsm_data{str_pending = undefined, imsi = Imsi}, DiaRC) ->
        lager:info("ue_fsm imsi=~p deregistration after a login that did not succeed, result=~p~n", [Imsi, aaa_log:safe(DiaRC)]),
        ok;
tx_access_session_termination_answer(Data, DiaRC) ->
        lager:error("No access termination answer sender for str_pending=~p dia_rc=~p~n",
                    [Data#ue_fsm_data.str_pending, aaa_log:safe(DiaRC)]),
        {error, unsupported_access_if}.

%% One ASR per access session.
tx_access_abort_session_requests(#ue_fsm_data{imsi = Imsi, swm_sessions = SwmSessions} = Data) ->
        [aaa_diameter_swm:tx_as_request(SessionId, maps:get(nai, Session, Imsi), maps:get(epdg, Session, undefined))
         || {SessionId, Session} <- maps:to_list(SwmSessions)],
        [aaa_diameter_sta:tx_as_request(Imsi) || Data#ue_fsm_data.access_sess_active],
        ok.

s6b_authz_for_aaa(Data, Mip6FeatureVectorOpt) ->
        Authz0 = Data#ue_fsm_data.s6b_authz,
        Authz1 = case Mip6FeatureVectorOpt of
        [] -> Authz0;
        _ -> maps:put(aar_mip6_feature_vector, Mip6FeatureVectorOpt, Authz0)
        end,
        case Data#ue_fsm_data.access_if of
        sta -> maps:put(an_trusted, [?'AN-TRUSTED_TRUSTED'], Authz1);
        _ -> Authz1
        end.

merge_s6b_authz(BaseAuthz, HssAuthz) ->
        maps:fold(fun merge_s6b_authz_field/3, BaseAuthz, HssAuthz).

merge_s6b_authz_field(non_3gpp_user_data, [], Acc) ->
        Acc;
merge_s6b_authz_field(Key, Value, Acc) ->
        maps:put(Key, Value, Acc).

%% A MIP6-Agent-Info identifies the PGW only if it carries an address or a host.
usable_mip6_agent_info([#'MIP6-Agent-Info'{'MIP-Home-Agent-Address' = Addr,
                                           'MIP-Home-Agent-Host' = Host}]) ->
        Addr =/= [] orelse Host =/= [];
usable_mip6_agent_info(_) ->
        false.

pgw_sess_active(#ue_fsm_data{s6b_sessions = Sessions}) ->
        map_size(Sessions) > 0.

any_sess_active(Data) ->
        access_sess_active(Data) orelse pgw_sess_active(Data).

%% The HSS ends the user while a login is in progress. Sessions that are already
%% active are torn down as in state_authenticated (and the login is rejected);
%% without any there is nobody to inform.
handle_swx_rtr_during_login(From, Data, RejectLogin) ->
        case any_sess_active(Data) of
        true ->
                RejectLogin(),
                {next_state, state_dereg_net_initiated_wait_s6b_asa, Data, [{reply,From,ok}]};
        false ->
                {stop_and_reply, normal, [{reply,From,ok}], Data}
        end.

handle_swx_ppr_state_new(N3UAopt, Data) ->
        Data1 = store_ppr_user_data(N3UAopt, Data),
        case any_sess_active(Data) of
        true -> handle_swx_ppr_authenticated(Data, Data1);
        false -> ok
        end,
        Data1.

%% An access STR ended a session: Data1 is without it.
release_access_session(From, AccessIf, SessionId, Data1) ->
        case any_sess_active(Data1) of
        true -> %% Other sessions are still active, no need to send SAR Type=USER_DEREGISTRATION
                lager:info("ue_fsm state_authenticated event=rx_access_session_termination session_id=~p: "
                           "other SWm sessions=~p sta_active=~p S6b sessions=~p, skip updating the HSS~n",
                           [SessionId, map_size(Data1#ue_fsm_data.swm_sessions),
                            Data1#ue_fsm_data.access_sess_active, map_size(Data1#ue_fsm_data.s6b_sessions)]),
                {keep_state, Data1, [{reply,From,{ok, 2001}}]};
        false -> %% All sessions will now be gone, trigger SAR Type=USER_DEREGISTRATION
                case tx_deregistration(Data1) of
                ok ->   Data2 = Data1#ue_fsm_data{str_pending = {AccessIf, SessionId}},
                        {next_state, state_authenticated_wait_swx_saa, Data2, [{reply,From,ok}]};
                {error, _Err} -> %% SAR not sent: the session has ended all the same
                        DiaRC = 5012, %% UNABLE_TO_COMPLY
                        {next_state, state_new, retry_deregistration(Data1), [{reply,From,{error, DiaRC}}]}
                end
        end.

%% Each PDN connection over non-3GPP access is its own S6b session
%% (TS 29.273 9.1.2.3.1) and PGW identities are stored per APN in the HSS
%% (8.1.2.2.2.2), so S6b state is kept per S6b Session-Id.
handle_s6b_aar({Pid, _Tag} = From, SessionId, NAI, Apn, AgentInfoOpt, VNIOpt, Mip6FeatureVectorOpt, Pgw, Data) ->
        case {maps:is_key(SessionId, Data#ue_fsm_data.s6b_sessions),
              usable_mip6_agent_info(AgentInfoOpt)} of
        {false, false} ->
                %% TS 29.273 9.1.2.2.1: the PGW shall send MIP6-Agent-Info on the
                %% first AAR for an APN. Without it the HSS has no PGW identity to
                %% store, so no SAR PGW_UPDATE is sent; the session is authorized
                %% with the stored profile. The PGW identity is not derived from
                %% the S6b peer: its Diameter identity is not necessarily the
                %% S5/S8 FQDN the MME needs.
                lager:warning("S6b AAR for a new session without usable MIP6-Agent-Info: no SAR PGW_UPDATE, "
                              "PGW identity not stored on the HSS, check the PGW configuration "
                              "imsi=~p session_id=~p apn=~p agent_info=~p~n",
                              [Data#ue_fsm_data.imsi, SessionId, Apn, AgentInfoOpt]),
                Session = #{apn => Apn, nai => NAI, agent_info => AgentInfoOpt, vni => VNIOpt, pgw => Pgw},
                S6bAuthz = s6b_authz_for_aaa(Data, Mip6FeatureVectorOpt),
                aaa_diameter_s6b:tx_aa_answer(Pid, #epdg_dia_rc{result_code = 2001, s6b_authz = S6bAuthz}),
                Data1 = Data#ue_fsm_data{s6b_sessions = maps:put(SessionId, Session, Data#ue_fsm_data.s6b_sessions)},
                {keep_state, Data1, [{reply,From,ok}]};
        {_, true} ->
                %% TS 29.273 9.1.2.2.3: update the PGW identity on the HSS for
                %% every successful authorization, also on an S6b session that is
                %% already authorized (the HSS absorbs unchanged identities). If
                %% the update fails for an existing session, the session keeps its
                %% previous PGW identity and the PGW gets the failure.
                %% Visited-Network-Identifier as received (required with a
                %% non-FQDN PGW identity, 9.1.2.2.1 / 8.1.2.2.2.1); the
                %% Context-Identifier of the APN when the profile has one.
                Extra = #{visited_network_identifier => VNIOpt,
                          context_identifier => context_identifier_for(Apn, stored_user_data(Data))},
                case aaa_diameter_swx:server_assignment_request(Data#ue_fsm_data.imsi,
                                                                ?'DIAMETER_CX_SERVER-ASSIGNMENT-TYPE_PGW_UPDATE',
                                                                Apn, AgentInfoOpt, Extra) of
                ok ->   Session = #{apn => Apn, nai => NAI, agent_info => AgentInfoOpt, vni => VNIOpt, pgw => Pgw},
                        Data1 = Data#ue_fsm_data{s6b_resp_pid = Pid,
                                                  s6b_pending = {SessionId, Session},
                                                  s6b_authz = s6b_authz_for_aaa(Data, Mip6FeatureVectorOpt)},
                        {next_state, state_authenticated_wait_swx_saa, Data1, [{reply,From,ok}]};
                {error, Err} -> {keep_state, Data, [{reply,From,{error, Err}}]}
                end;
        {true, false} ->
                %% Later AARs on a session may omit MIP6-Agent-Info: nothing to update.
                aaa_diameter_s6b:tx_aa_answer(Pid, #epdg_dia_rc{result_code = 2001,
                                                                 s6b_authz = s6b_authz_for_aaa(Data, Mip6FeatureVectorOpt)}),
                {keep_state, Data, [{reply,From,ok}]}
        end.

is_eap_aka_challenge_response(<< ?EAP_CODE_RESPONSE, _EapId, Len:16/integer-big,
                                  ?EAP_TYPE_AKA, ?EAP_AKA_SUBTYPE_CHALLENGE,
                                  _Reserved:16/integer-big, _Attrs/binary >> = Payload)
        when Len =< byte_size(Payload) ->
        true;
is_eap_aka_challenge_response(<< ?EAP_CODE_RESPONSE, _EapId, Len:16/integer-big,
                                  ?EAP_TYPE_AKA_PRIME, ?EAP_AKA_SUBTYPE_CHALLENGE,
                                  _Reserved:16/integer-big, _Attrs/binary >> = Payload)
        when Len =< byte_size(Payload) ->
        true;
is_eap_aka_challenge_response(_) ->
	        false.

access_auth_method(sta) ->
        {aka_prime, aka_prime_network_name()};
access_auth_method(_) ->
        aka.

swx_auth_scheme(sta) ->
        "EAP-AKA'";
swx_auth_scheme(_) ->
        "EAP-AKA".

%% SIP-Authorization in the SWx MAR (TS 29.273 clause 8.2.2.1, TS 29.229
%% clause 6.3.15): absent for a normal authentication; for a re-synchronisation
%% it is RAND || AUTS, where RAND is the one sent in the challenge the UE
%% rejected and AUTS comes from the EAP-AKA(') Synchronization-Failure.
swx_sip_authorization(Authorization, #ue_fsm_data{access_auth_tuple = Tuple, imsi = Imsi}) ->
        case aaa_eap_aka:synchronization_failure_auts(Authorization) of
        {ok, Auts} ->
                case Tuple of
                #epdg_auth_tuple{rand = Rand} when byte_size(Rand) =:= 16 ->
                        lager:info("ue_fsm imsi=~p EAP-AKA Synchronization-Failure, "
                                   "sending SWx MAR with RAND+AUTS for re-synchronisation~n", [Imsi]),
                        {ok, <<Rand/binary, Auts/binary>>};
                _ ->
                        {error, no_auth_tuple}
                end;
        false ->
                {ok, []}
        end.

swx_auth_context(sta) ->
        [aka_prime_network_name()];
swx_auth_context(_) ->
        [].

aka_prime_network_name() ->
        aaa_eap_aka:aka_prime_network_name().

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

access_auth_identity(Identity, _EAP, _NAI) when is_binary(Identity) ->
	Identity;
access_auth_identity(_Identity, EAP, NAI) ->
	eap_identity(EAP, NAI).

log_eap_aka_challenge_response_validation(#ue_fsm_data{imsi = Imsi}, AccessIf, Validation) ->
	FinalDecision = case maps:get(valid, Validation, false) of
	true -> authenticated;
	false -> rejected
	end,
	lager:info("eap_aka_prime: challenge response validation imsi=~p access_if=~p eap_identifier=~p "
	           "subscriber_imsi=~p eap_identity=~p "
	           "auth_scheme=~p eap_code=~p eap_type=~p eap_subtype=~p eap_packet_len=~p "
	           "has_at_res=~p at_res_len=~p expected_xres_len=~p res_match=~p "
	           "has_at_mac=~p at_mac_len=~p mac_match=~p "
	           "k_aut_len=~p ck_len=~p ik_len=~p key_derivation=~p kdf_input=~p "
	           "identity_for_key_derivation=~p mac_input_len=~p "
	           "final_decision=~p failure_reason=~p~n",
	           [Imsi, AccessIf,
	            maps:get(eap_identifier, Validation, undefined),
	            Imsi,
	            maps:get(identity_for_key_derivation, Validation, undefined),
	            maps:get(auth_scheme, Validation, undefined),
	            maps:get(eap_code, Validation, undefined),
	            maps:get(eap_type, Validation, undefined),
	            maps:get(eap_subtype, Validation, undefined),
	            maps:get(eap_packet_len, Validation, undefined),
	            maps:get(has_at_res, Validation, false),
	            maps:get(at_res_len, Validation, undefined),
	            maps:get(expected_xres_len, Validation, undefined),
	            maps:get(res_match, Validation, false),
	            maps:get(has_at_mac, Validation, false),
	            maps:get(at_mac_len, Validation, undefined),
	            maps:get(mac_match, Validation, false),
	            binary_len(maps:get(k_aut, Validation, undefined)),
	            binary_len(maps:get(ck, Validation, undefined)),
	            binary_len(maps:get(ik, Validation, undefined)),
	            maps:get(key_derivation, Validation, undefined),
	            maps:get(kdf_input, Validation, undefined),
	            maps:get(identity_for_key_derivation, Validation, undefined),
	            maps:get(mac_input_len, Validation, undefined),
	            FinalDecision,
	            maps:get(failure_reason, Validation, undefined)]).

log_eap_keying_material_available(#ue_fsm_data{imsi = Imsi}, Validation) ->
	lager:info("eap_aka_prime: authentication keying material available imsi=~p "
	           "msk_len=~p emsk_len=~p~n",
	           [Imsi,
	            binary_len(maps:get(msk, Validation, undefined)),
	            binary_len(maps:get(emsk, Validation, undefined))]).

log_subscriber_profile_received(#ue_fsm_data{imsi = Imsi}, ResInfo) ->
	N3UA = maps:get(non_3gpp_user_data, ResInfo, []),
	lager:info("AAA subscriber profile received imsi=~p non_3gpp_user_data_present=~p apn_count=~p~n",
	           [Imsi, N3UA =/= [], length(apn_configurations(N3UA))]).

log_apn_profile_selected(#ue_fsm_data{imsi = Imsi, apn = Apn}, ApnConfig, {Ul, Dl}) ->
	#'APN-Configuration'{'Service-Selection' = ServiceSelection} = ApnConfig,
	lager:info("AAA APN profile selected imsi=~p requested_apn=~p service_selection=~p "
	           "ambr_present=true ambr_ul=~p ambr_dl=~p source='HSS/SWx'~n",
	           [Imsi, Apn, ServiceSelection, Ul, Dl]).

log_swm_authz_failure(#ue_fsm_data{imsi = Imsi, apn = Apn}, Reason) ->
	case Reason of
	missing_apn_profile ->
		lager:error("SWm authorization failed: requested APN not authorized or APN profile missing "
		            "IMSI=~p APN=~p reason=missing_apn_profile~n", [Imsi, Apn]);
	missing_apn_ambr ->
		lager:error("SWm authorization failed: APN AMBR missing "
		            "IMSI=~p APN=~p reason=missing_apn_ambr~n", [Imsi, Apn]);
	_ ->
		lager:error("SWm authorization failed IMSI=~p APN=~p reason=~p~n", [Imsi, Apn, aaa_log:safe(Reason)])
	end,
	lager:error("SWm DEA success blocked reason=~p~n", [aaa_log:safe(Reason)]).

swm_success_with_authz(Data, ResInfo) ->
	log_subscriber_profile_received(Data, ResInfo),
	case select_apn_profile(Data#ue_fsm_data.apn, maps:get(non_3gpp_user_data, ResInfo, [])) of
	{ok, ApnConfig, {Ul, Dl}} ->
		log_apn_profile_selected(Data, ApnConfig, {Ul, Dl}),
		KeyingMaterial = Data#ue_fsm_data.access_auth_keying_material,
		lager:info("SWm DEA success includes APN authorization profile imsi=~p apn=~p "
		           "eap_success=true msk_len=~p non_3gpp_user_data_present=true "
		           "apn_profile_present=true ambr_present=true ambr_ul=~p ambr_dl=~p~n",
		           [Data#ue_fsm_data.imsi, Data#ue_fsm_data.apn,
		            binary_len(maps:get(eap_msk, KeyingMaterial, undefined)), Ul, Dl]),
		{ok, maps:merge(KeyingMaterial, #{apn_configuration => [ApnConfig],
		                                  non_3gpp_user_data => maps:get(non_3gpp_user_data, ResInfo, [])})};
	{error, Reason} ->
		log_swm_authz_failure(Data, Reason),
		{error, 5003}
	end.

select_apn_profile(Apn, N3UA) ->
	ApnConfigs = apn_configurations(N3UA),
	case [Config || #'APN-Configuration'{'Service-Selection' = ServiceSelection} = Config <- ApnConfigs,
	                same_apn(ServiceSelection, Apn)] of
	[ApnConfig | _] ->
		case apn_ambr(ApnConfig) of
		{ok, Ambr} -> {ok, ApnConfig, Ambr};
		error -> {error, missing_apn_ambr}
		end;
	[] ->
		{error, missing_apn_profile}
	end.

apn_configurations([#'Non-3GPP-User-Data'{'APN-Configuration' = ApnConfigs} | _]) ->
	ApnConfigs;
apn_configurations(_) ->
	[].

apn_ambr(#'APN-Configuration'{'AMBR' = AMBR}) ->
	case first(AMBR) of
	#'AMBR'{'Max-Requested-Bandwidth-UL' = Ul0,
	        'Max-Requested-Bandwidth-DL' = Dl0} ->
		case {bandwidth_value(Ul0), bandwidth_value(Dl0)} of
		{Ul, Dl} when is_integer(Ul), is_integer(Dl) -> {ok, {Ul, Dl}};
		_ -> error
		end;
	_ ->
		error
	end.

first([Value | _]) -> Value;
first(Value) -> Value.

bandwidth_value([Value | _]) when is_integer(Value) -> Value;
bandwidth_value(Value) when is_integer(Value) -> Value;
bandwidth_value(_) -> undefined.

%% One APN matching rule everywhere (also the S6b AAA): not case sensitive,
%% Operator Identifier ignored (TS 23.003 clause 9).
same_apn(ApnA, ApnB) ->
	conv:same_apn(ApnA, ApnB).

binary_len(Bin) when is_binary(Bin) ->
	byte_size(Bin);
binary_len(_) ->
	undefined.

handle_eap_aka_challenge_response({_Pid, _Tag} = From, AccessIf, AccessType, GatewayHost,
	                           SessionId, NAI, Apn, EAP,
	                           #ue_fsm_data{access_auth_tuple = Tuple,
	                                        access_auth_identity = AuthIdentity} = Data)
		when Tuple =/= undefined ->
	Authorization = maps:get(authorization, EAP),
	Identity = access_auth_identity(AuthIdentity, EAP, NAI),
	Method = access_auth_method(AccessIf),
	Validation = aaa_eap_aka:verify_challenge_response_details(Method, Authorization, Identity, Tuple),
	log_eap_aka_challenge_response_validation(Data, AccessIf, Validation),
	case maps:get(valid, Validation, false) of
	true ->
		log_eap_keying_material_available(Data, Validation),
		KeyingMaterial = #{eap_msk => maps:get(msk, Validation),
		                   eap_emsk => maps:get(emsk, Validation)},
		Data1 = Data#ue_fsm_data{nai = NAI,
		                          apn = Apn,
		                          access_if = AccessIf,
		                          access_type = AccessType,
		                          access_gateway_host = GatewayHost,
		                          access_session_id = SessionId,
		                          access_auth_tuple = undefined,
		                          access_auth_identity = undefined,
		                          access_auth_keying_material = KeyingMaterial},
		case AccessIf of
		swm ->
			case aaa_diameter_swx:server_assignment_request(Data1#ue_fsm_data.imsi, 1,
			                                                Data1#ue_fsm_data.apn, []) of
			ok -> {next_state, state_wait_swx_saa, Data1, [{reply,From,ok}]};
			{error, Err} -> login_failed(Data1, [{reply,From,{error, Err}}])
			end;
		_ ->
			tx_access_auth_response(Data1, {ok, KeyingMaterial}),
			case aaa_diameter_swx:server_assignment_request(Data1#ue_fsm_data.imsi, 1,
			                                                Data1#ue_fsm_data.apn, []) of
			ok -> {next_state, state_wait_swx_saa, Data1, [{reply,From,ok}]};
			{error, Err} -> login_failed(Data1, [{reply,From,{error, Err}}])
			end
		end;
	false ->
		tx_access_auth_response(Data, {error, 5003}),
		login_failed(Data, [{reply,From,ok}])
	end;
handle_eap_aka_challenge_response(From, _AccessIf, _AccessType, _GatewayHost,
	                           _SessionId, _NAI, _Apn, _EAP, Data) ->
	lager:info("eap_aka_prime: challenge response validation imsi=~p res_match=false mac_match=false final_decision=rejected failure_reason=missing_auth_tuple~n",
	           [Data#ue_fsm_data.imsi]),
	tx_access_auth_response(Data, {error, 5003}),
	login_failed(Data, [{reply,From,ok}]).

%% ------------------------------------------------------------------
%% gen_statem Function Definitions
%% ------------------------------------------------------------------

init(Imsi) ->
        lager:info("ue_fsm init(~p)~n", [Imsi]),
        %% No messages in crash reports: they carry key material.
        process_flag(sensitive, true),
        Data = #ue_fsm_data{imsi = Imsi},
        {ok, state_new, Data}.

callback_mode() ->
        [handle_event_function, state_enter].

%% Calls the function of the current state. A crash report prints the exception
%% with the arguments of the failed function: no key material there.
handle_event(EventType, Event, State, Data) ->
        aaa_log:guard(fun() -> ?MODULE:State(EventType, Event, Data) end).

%% Crash reports and sys:get_status/1.
format_status(Status) ->
        aaa_log:format_status(Status).

terminate(Reason, State, Data) ->
        lager:info("terminating ~p with reason ~p state=~p, ~p~n", [?MODULE, aaa_log:crash_safe(Reason), State, aaa_log:safe(Data)]),
        ok.

%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%
%% state_new:
%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%

%% With sessions still active (or a deregistration due) a login is in progress.
state_new(enter, _OldState, Data) ->
        case any_sess_active(Data) orelse Data#ue_fsm_data.dereg_due of
        true -> {keep_state, Data, {state_timeout, ?TIMEOUT_VAL_LOGIN_ABANDONED, login_abandoned}};
        false -> {keep_state, Data}
        end;

state_new(state_timeout, login_abandoned, Data) ->
        lager:info("ue_fsm state_new imsi=~p login abandoned or deregistration to be sent again~n",
                   [Data#ue_fsm_data.imsi]),
        login_failed(Data, []);

state_new({call, From}, {rx_access_auth_request, AccessIf, AccessType, GatewayHost,
	                         SessionId, NAI, Apn, PdpTypeNr, EAP, _ExtraAVPs}, Data) ->
	        lager:info("ue_fsm state_new event=rx_access_auth_request access_if=~p access_type=~p apn=~p, ~p~n",
	                   [AccessIf, AccessType, Apn, aaa_log:safe(Data)]),
	        case maps:find(authorization, EAP) of
	        {ok, Authorization} when is_binary(Authorization) -> Authorization;
	        error -> Authorization = []
	        end,
	        case is_eap_aka_challenge_response(Authorization) of
	        true ->
	                handle_eap_aka_challenge_response(From, AccessIf, AccessType, GatewayHost,
	                                                  SessionId, NAI, Apn, EAP, Data);
	        false ->
	        AuthIdentity = eap_identity(EAP, NAI),
	        Data1 = Data#ue_fsm_data{nai = NAI,
	                                  apn = Apn,
	                                  access_if = AccessIf,
	                                  access_type = AccessType,
	                                  access_gateway_host = GatewayHost,
                                  access_session_id = SessionId,
	                                  access_auth_identity = AuthIdentity,
	                                  access_auth_final = is_eap_aka_challenge_response(Authorization)},
	        case swx_sip_authorization(Authorization, Data) of
	        {ok, SipAuthorization} ->
	                case aaa_diameter_swx:multimedia_auth_request(Data#ue_fsm_data.imsi, 1, 1,
	                                                              swx_auth_scheme(AccessIf),
	                                                              PdpTypeNr, SipAuthorization,
	                                                              swx_auth_context(AccessIf)) of
	                ok -> {next_state, state_wait_swx_maa, Data1, [{reply,From,ok}]};
	                {error, Err} -> login_failed(Data1, [{reply,From,{error, Err}}])
	                end;
	        {error, no_auth_tuple} ->
	                lager:error("ue_fsm state_new: EAP-AKA Synchronization-Failure imsi=~p without a "
	                            "previous challenge, cannot build RAND+AUTS for SWx re-synchronisation~n",
	                            [Data#ue_fsm_data.imsi]),
                login_failed(Data1, [{reply,From,{error, 5003}}]) %% DIAMETER_AUTHORIZATION_REJECTED
	        end
	        end;

state_new({call, From}, {rx_access_auth_failure, SessionId}, Data) ->
        lager:info("ue_fsm state_new event=rx_access_auth_failure session_id=~p~n", [SessionId]),
        OtherLogin = login_in_progress(Data) andalso not same_session(SessionId, Data#ue_fsm_data.access_session_id),
        case {OtherLogin, any_sess_active(Data) orelse Data#ue_fsm_data.dereg_due} of
        {true, _} -> %% not the login in progress
                {keep_state, Data, [{reply,From,ok}]};
        {false, true} ->
                login_failed(Data, [{reply,From,ok}]);
        {false, false} -> %% Nothing left, tear down FSM:
                {stop_and_reply, normal, [{reply,From,ok}], Data}
        end;

state_new({call, From}, {rx_access_auth_complete, AccessIf, Apn, _Result}, Data) ->
        lager:info("ue_fsm state_new event=rx_access_auth_complete access_if=~p apn=~p, ~p~n",
                   [AccessIf, Apn, aaa_log:safe(Data)]),
        Data1 = Data#ue_fsm_data{access_if = AccessIf, apn = Apn},
        case aaa_diameter_swx:server_assignment_request(Data#ue_fsm_data.imsi, 1, Apn, []) of
        ok -> {next_state, state_wait_swx_saa, Data1, [{reply,From,ok}]};
        {error, Err} -> login_failed(Data1, [{reply,From,{error, Err}}])
        end;

state_new({call, From}, {rx_s6b_aar, _SessionId, _NAI, _Apn, _AgentInfoOpt, _VNIOpt, _Mip6FeatureVectorOpt, _Pgw}, #ue_fsm_data{access_if = undefined} = Data) ->
        lager:info("ue_fsm state_new event=rx_s6b_aar without active access auth, ~p~n", [aaa_log:safe(Data)]),
        DiaRC = #epdg_dia_rc{result_code = 5002}, %% UNKNOWN_SESSION_ID
        {keep_state, Data, [{reply,From,{error, DiaRC}}]};

state_new({call, _From}, {rx_s6b_aar, SessionId, NAI, Apn, AgentInfoOpt, _VNIOpt, Mip6FeatureVectorOpt, _Pgw},
          #ue_fsm_data{access_sess_active = false, swm_sessions = SwmSessions} = Data)
                when map_size(SwmSessions) =:= 0 ->
        lager:info("ue_fsm state_new event=rx_s6b_aar postponed until access auth completes SessionId=~p NAI=~p Apn=~p AgentInfo=~p Mip6FeatureVector=~p, ~p~n",
                   [SessionId, NAI, Apn, AgentInfoOpt, Mip6FeatureVectorOpt, aaa_log:safe(Data)]),
        {keep_state, Data, [postpone]};

state_new({call, From}, {rx_s6b_aar, SessionId, NAI, Apn, AgentInfoOpt, VNIOpt, Mip6FeatureVectorOpt, Pgw}, Data) ->
        lager:info("ue_fsm state_new event=rx_s6b_aar after access auth completed SessionId=~p NAI=~p Apn=~p AgentInfo=~p Mip6FeatureVector=~p, ~p~n",
                   [SessionId, NAI, Apn, AgentInfoOpt, Mip6FeatureVectorOpt, aaa_log:safe(Data)]),
        handle_s6b_aar(From, SessionId, NAI, Apn, AgentInfoOpt, VNIOpt, Mip6FeatureVectorOpt, Pgw, Data);

%% S6b sessions can still exist here while the access is re-authenticated
%% (state_authenticated hands a new access auth request to state_new).
state_new({call, From}, {rx_s6b_str, SessionId}, Data) ->
        case maps:take(SessionId, Data#ue_fsm_data.s6b_sessions) of
        {Session, Rest} ->
                lager:info("ue_fsm state_new event=rx_s6b_str SessionId=~p apn=~p: S6b session released, ~p~n",
                           [SessionId, maps:get(apn, Session), aaa_log:safe(Data)]),
                {keep_state, session_ended_during_login(Data#ue_fsm_data{s6b_sessions = Rest}),
                 [{reply,From,{ok, #epdg_dia_rc{result_code = 2001}}}]};
        error ->
                lager:info("ue_fsm state_new event=rx_s6b_str SessionId=~p without active S6b session, ~p~n",
                           [SessionId, aaa_log:safe(Data)]),
                DiaRC = #epdg_dia_rc{result_code = 5002}, %% UNKNOWN_SESSION_ID
                {keep_state, Data, [{reply,From,{error, DiaRC}}]}
        end;

%% SWm sessions can still exist here while a new login is in progress.
state_new({call, From}, {rx_access_session_termination, swm, SessionId}, Data) ->
        case take_access_session(swm, SessionId, Data) of
        {ok, Data1} ->
                lager:info("ue_fsm state_new event=rx_access_session_termination access_if=swm session_id=~p: "
                           "SWm session released~n", [SessionId]),
                {keep_state, session_ended_during_login(Data1), [{reply,From,{ok, 2001}}]};
        error ->
                lager:info("ue_fsm state_new event=rx_access_session_termination access_if=swm session_id=~p "
                           "without active SWm session, ~p~n", [SessionId, aaa_log:safe(Data)]),
                {keep_state, Data, [{reply,From,{error, 5002}}]} %% UNKNOWN_SESSION_ID
        end;

%% Reached when an access STR was postponed while waiting for an SWx answer
%% and the user ended up unregistered (failed authentication or completed
%% deregistration): there is no access session left to terminate.
state_new({call, From}, {rx_access_session_termination, AccessIf, _SessionId}, Data) ->
        lager:info("ue_fsm state_new event=rx_access_session_termination access_if=~p without active access session, ~p~n",
                   [AccessIf, aaa_log:safe(Data)]),
        {keep_state, Data, [{reply,From,{error, 5002}}]}; %% UNKNOWN_SESSION_ID

%% Sessions can still be active here while a new login is in progress: they are
%% re-authorized as in state_authenticated. With no session (e.g. between MAR
%% and SAR, or after a deregistration) there is nothing to re-authorize; the
%% profile is downloaded again by the SAR at the next registration.
state_new({call, From}, {rx_swx_ppr, N3UAopt}, Data) ->
        lager:info("ue_fsm state_new event=rx_swx_ppr active sessions=~p~n", [any_sess_active(Data)]),
        {keep_state, handle_swx_ppr_state_new(N3UAopt, Data), [{reply,From,ok}]};
state_new(internal, {rx_swx_ppr, N3UAopt}, Data) ->
        lager:info("ue_fsm state_new event=rx_swx_ppr (deferred) active sessions=~p~n", [any_sess_active(Data)]),
        {keep_state, handle_swx_ppr_state_new(N3UAopt, Data)};

%% Answers to re-authorizations of active sessions, as in state_authenticated.
state_new({call, From}, {rx_access_reauth_answer, AccessIf, SessionId, Result}, Data) ->
        lager:info("ue_fsm state_new event=rx_access_reauth_answer access_if=~p session_id=~p result=~p~n", [AccessIf, SessionId, aaa_log:safe(Result)]),
        {keep_state, Data, [{reply,From,ok}]};
state_new({call, From}, {rx_s6b_raa, Result}, Data) ->
        lager:info("ue_fsm state_new event=rx_s6b_raa ~p~n", [aaa_log:safe(Result)]),
        {keep_state, Data, [{reply,From,ok}]};
state_new({call, From}, {rx_access_auth_request_cmd, AccessIf}, Data) ->
        lager:info("ue_fsm state_new event=rx_access_auth_request_cmd access_if=~p~n", [AccessIf]),
        Reply = case access_sess_active(Data) of
                true -> ok;
                false -> {error, no_access_session}
                end,
        {keep_state, Data, [{reply,From,Reply}]};

state_new({call, From}, rx_swx_rtr, Data) ->
        lager:info("ue_fsm state_new event=rx_swx_rtr ~p~n", [aaa_log:safe(Data)]),
        handle_swx_rtr_during_login(From, Data, fun() -> ok end).

%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%
%% state_wait_swx_maa:
%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%

state_wait_swx_maa(enter, _OldState, Data) ->
        {keep_state, Data};

state_wait_swx_maa({call, From}, {rx_swx_maa, Result}, Data) ->
        lager:info("ue_fsm state_wait_swx_maa event=rx_swx_maa, ~p~n", [aaa_log:safe(Data)]),
	        AccessResult = access_auth_response_result(Data, Result),
	        tx_access_auth_response(Data, AccessResult),
	        Data1 = remember_access_auth_tuple(finalize_access_auth(Data, Result), Result),
	        case access_auth_finalized(Data, Result) of
        true ->
                case aaa_diameter_swx:server_assignment_request(Data1#ue_fsm_data.imsi, 1,
                                                                Data1#ue_fsm_data.apn, []) of
                ok -> {next_state, state_wait_swx_saa, Data1, [{reply,From,ok}]};
                {error, Err} -> login_failed(Data1, [{reply,From,{error, Err}}])
                end;
        false ->
                case login_in_progress(Data1) of
                true -> {next_state, state_new, Data1, [{reply,From,ok}]};
                false -> login_failed(Data1, [{reply,From,ok}])
                end
        end;

state_wait_swx_maa({call, _From}, {rx_s6b_aar, _SessionId, NAI, Apn, AgentInfoOpt, _VNIOpt, Mip6FeatureVectorOpt, _Pgw}, Data) ->
        lager:info("ue_fsm state_wait_swx_maa event=rx_s6b_aar postponed until access auth completes NAI=~p Apn=~p AgentInfo=~p Mip6FeatureVector=~p, ~p~n",
                   [NAI, Apn, AgentInfoOpt, Mip6FeatureVectorOpt, aaa_log:safe(Data)]),
        {keep_state, Data, [postpone]};

state_wait_swx_maa({call, From}, rx_swx_rtr, Data) ->
        lager:info("ue_fsm state_wait_swx_maa event=rx_swx_rtr ~p~n", [aaa_log:safe(Data)]),
        handle_swx_rtr_during_login(From, Data, fun() -> tx_access_auth_response(Data, {error, 5003}) end);

state_wait_swx_maa({call, From}, Ev, Data) ->
        handle_event_while_waiting_for_swx(state_wait_swx_maa, From, Ev, Data);
state_wait_swx_maa(internal, {rx_swx_ppr, _}, _Data) ->
        {keep_state_and_data, [postpone]}.

%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%
%% state_wait_swx_saa:
%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%

state_wait_swx_saa(enter, _OldState, Data) ->
        {keep_state, Data};

state_wait_swx_saa({call, From}, {rx_swx_saa, Result}, Data) ->
        lager:info("ue_fsm state_wait_swx_saa event=rx_swx_saa ~p, ~p~n", [aaa_log:safe(Result), aaa_log:safe(Data)]),
        case Result of
        {error, _SAType, SwxDiaRC} ->
                %% e.g. DIAMETER_ERROR_USER_NO_NON_3GPP_SUBSCRIPTION (5450):
                %% the access authorization is rejected.
                DiaRC = dia_rc_from_swx_error(SwxDiaRC),
                log_swx_rejection(Data, "SAR REGISTRATION", SwxDiaRC, DiaRC),
                tx_access_login_rejected(Data, {error, DiaRC}),
                login_failed(Data, [{reply,From,ok}]);
        {ok, _SAType, ResInfo} ->
                case {Data#ue_fsm_data.access_if, maps:is_key(eap_msk, Data#ue_fsm_data.access_auth_keying_material)} of
                {swm, true} ->
                        case swm_success_with_authz(Data, ResInfo) of
                        {ok, AuthzResult} ->
                                tx_access_auth_response(Data, {ok, AuthzResult}),
                                Data0 = login_succeeded(Data),
                                Data1 = Data0#ue_fsm_data{s6b_authz = ResInfo,
                                                          access_auth_keying_material = #{}},
                                {next_state, state_authenticated, Data1, [{reply,From,ok}]};
                        {error, DiaRC} ->
                                tx_access_auth_response(Data, {error, DiaRC}),
                                %% The HSS has registered the user for this login.
                                login_failed(Data#ue_fsm_data{dereg_due = true}, [{reply,From,ok}])
                        end;
                _ ->
                        tx_access_auth_complete_response(Data, {ok, ResInfo}),
                        Data0 = login_succeeded(Data),
                        Data1 = Data0#ue_fsm_data{s6b_authz = ResInfo},
                        {next_state, state_authenticated, Data1, [{reply,From,ok}]}
                end
        end;

state_wait_swx_saa({call, _From}, {rx_s6b_aar, _SessionId, NAI, Apn, AgentInfoOpt, _VNIOpt, Mip6FeatureVectorOpt, _Pgw}, Data) ->
        lager:info("ue_fsm state_wait_swx_saa event=rx_s6b_aar postponed until access auth completes NAI=~p Apn=~p AgentInfo=~p Mip6FeatureVector=~p, ~p~n",
                   [NAI, Apn, AgentInfoOpt, Mip6FeatureVectorOpt, aaa_log:safe(Data)]),
        {keep_state, Data, [postpone]};

state_wait_swx_saa({call, From}, rx_swx_rtr, Data) ->
        lager:info("ue_fsm state_wait_swx_saa event=rx_swx_rtr ~p~n", [aaa_log:safe(Data)]),
        handle_swx_rtr_during_login(From, Data, fun() -> tx_access_login_rejected(Data, {error, 5003}) end);

state_wait_swx_saa({call, From}, Ev, Data) ->
        handle_event_while_waiting_for_swx(state_wait_swx_saa, From, Ev, Data);
state_wait_swx_saa(internal, {rx_swx_ppr, _}, _Data) ->
        {keep_state_and_data, [postpone]}.

%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%
%% state_authenticated:
%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%

state_authenticated(enter, _OldState, Data) ->
        %% Also entered after a SAR PGW_UPDATE, possibly without any access
        %% session: access sessions are added where the login completes.
        {keep_state, Data};

state_authenticated({call, {_Pid, _Tag} = From}, {rx_s6b_aar, SessionId, NAI, Apn, AgentInfoOpt, VNIOpt, Mip6FeatureVectorOpt, Pgw}, Data) ->
        lager:info("ue_fsm state_authenticated event=rx_s6b_aar SessionId=~p NAI=~p Apn=~p AgentInfo=~p Mip6FeatureVector=~p, ~p~n",
                   [SessionId, NAI, Apn, AgentInfoOpt, Mip6FeatureVectorOpt, aaa_log:safe(Data)]),
        handle_s6b_aar(From, SessionId, NAI, Apn, AgentInfoOpt, VNIOpt, Mip6FeatureVectorOpt, Pgw, Data);


state_authenticated({call, From}, {rx_access_session_termination, AccessIf, SessionId}, Data) ->
        lager:info("ue_fsm state_authenticated event=rx_access_session_termination access_if=~p session_id=~p, ~p~n",
                   [AccessIf, SessionId, aaa_log:safe(Data)]),
        case take_access_session(AccessIf, SessionId, Data) of
        error -> %% The access session is not active...
                DiaRC = 5002, %% UNKNOWN_SESSION_ID
                {keep_state, Data, [{reply,From,{error, DiaRC}}]};
        {ok, Data1} ->
                release_access_session(From, AccessIf, SessionId, Data1)
        end;

%% TS 29.273 9.1.2.3.3: release only the S6b session named by the STR.
state_authenticated({call, {Pid, _Tag} = From}, {rx_s6b_str, SessionId}, Data) ->
        lager:info("ue_fsm state_authenticated event=rx_s6b_str SessionId=~p, ~p~n", [SessionId, aaa_log:safe(Data)]),
        case maps:take(SessionId, Data#ue_fsm_data.s6b_sessions) of
        error -> %% The S6b session is not active...
                DiaRC = #epdg_dia_rc{result_code = 5002}, %% UNKNOWN_SESSION_ID
                {keep_state, Data, [{reply,From,{error, DiaRC}}]};
        {Session, Rest} ->
                Data1 = Data#ue_fsm_data{s6b_sessions = Rest},
                case map_size(Rest) > 0 orelse access_sess_active(Data) of
                true -> %% Other sessions are still active, no need to send SAR Type=USER_DEREGISTRATION
                        lager:info("ue_fsm state_authenticated event=rx_s6b_str SessionId=~p apn=~p: "
                                   "other S6b sessions=~p access_sess_active=~p, skip updating the HSS~n",
                                   [SessionId, maps:get(apn, Session), map_size(Rest),
                                    access_sess_active(Data)]),
                        DiaRC = #epdg_dia_rc{result_code = 2001}, %% SUCCESS
                        {keep_state, Data1, [{reply,From,{ok, DiaRC}}]};
                false -> %% All sessions will now be gone, trigger SAR Type=USER_DEREGISTRATION
                        case tx_deregistration(Data1) of
                        ok ->   Data2 = Data1#ue_fsm_data{s6b_resp_pid = Pid},
                                {next_state, state_authenticated_wait_swx_saa, Data2, [{reply,From,ok}]};
                        {error, _Err} -> %% SAR not sent: the session has ended all the same
                                DiaRC = 5012, %% UNABLE_TO_COMPLY
                                {next_state, state_new, retry_deregistration(Data1), [{reply,From,{error, DiaRC}}]}
                        end
                end
        end;

state_authenticated({call, _From}, {rx_access_auth_request, AccessIf, AccessType, _GatewayHost,
                                    _SessionId, _NAI, Apn, _PdpTypeNr, _EAP, _ExtraAVPs}, Data) ->
        lager:info("ue_fsm state_authenticated event=rx_access_auth_request access_if=~p access_type=~p apn=~p, ~p~n",
                   [AccessIf, AccessType, Apn, aaa_log:safe(Data)]),
        {next_state, state_new, Data, [postpone]};

state_authenticated({call, From}, {rx_swx_ppr, N3UAopt}, Data) ->
        Data1 = store_ppr_user_data(N3UAopt, Data),
        handle_swx_ppr_authenticated(Data, Data1),
        {keep_state, Data1, [{reply,From,ok}]};

%% PPR received while an SWx answer was pending (already answered then).
state_authenticated(internal, {rx_swx_ppr, N3UAopt}, Data) ->
        lager:info("ue_fsm state_authenticated event=rx_swx_ppr (deferred), ~p~n", [aaa_log:safe(Data)]),
        Data1 = store_ppr_user_data(N3UAopt, Data),
        handle_swx_ppr_authenticated(Data, Data1),
        {keep_state, Data1};

state_authenticated({call, From}, {rx_access_reauth_answer, AccessIf, SessionId, Result}, Data) ->
        lager:info("ue_fsm state_authenticated event=rx_access_reauth_answer access_if=~p session_id=~p result=~p, ~p~n",
                   [AccessIf, SessionId, aaa_log:safe(Result), aaa_log:safe(Data)]),
        %% SWx PPA was already answered immediately when PPR was received, nothing to do here.
        {keep_state, Data, [{reply,From,ok}]};

state_authenticated({call, From}, {rx_access_auth_request_cmd, AccessIf}, Data) ->
        lager:info("ue_fsm state_authenticated event=rx_access_auth_request_cmd access_if=~p, ~p~n",
                   [AccessIf, aaa_log:safe(Data)]),
        %% answer is trnamsitted when returning ok:
        {keep_state, Data, [{reply,From,ok}]};

state_authenticated({call, From}, {rx_s6b_raa, Result}, Data) ->
        lager:info("ue_fsm state_authenticated event=rx_s6b_raa ~p, ~p~n", [aaa_log:safe(Result), aaa_log:safe(Data)]),
        %% SWx PPA was already answered immediately when PPR was received, nothing to do here.
        {keep_state, Data, [{reply,From,ok}]};

%% No login in progress: nothing to end.
state_authenticated({call, From}, {rx_access_auth_failure, SessionId}, Data) ->
        lager:info("ue_fsm state_authenticated event=rx_access_auth_failure session_id=~p ignored~n", [SessionId]),
        {keep_state, Data, [{reply,From,ok}]};

state_authenticated({call, From}, rx_swx_rtr, Data) ->
        lager:info("ue_fsm state_authenticated event=rx_swx_rtr ~p~n", [aaa_log:safe(Data)]),
        {next_state, state_dereg_net_initiated_wait_s6b_asa, Data, [{reply,From,ok}]};

state_authenticated({call, From}, Ev, Data) ->
        lager:info("ue_fsm state_authenticated: Unexpected call event ~p, ~p~n", [aaa_log:safe(Ev), aaa_log:safe(Data)]),
        {keep_state, Data, [{reply,From,ok}]}.

%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%
%% state_authenticated_wait_swx_saa:
%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%

state_authenticated_wait_swx_saa(enter, _OldState, Data) ->
        {keep_state, Data};

state_authenticated_wait_swx_saa({call, From}, {rx_swx_saa, Result}, Data) ->
        case Result of
        {error, SAType, SwxDiaRC} ->
                %% Only used for USER_DEREGISTRATION below (PGW_UPDATE maps its
                %% own result): a session termination is not redirected.
                DiaRC = dia_rc_from_swx_error(SwxDiaRC#epdg_dia_rc{aaa_server_name = undefined});
        {ok, SAType, ResInfo} -> DiaRC = #epdg_dia_rc{result_code = 2001, s6b_authz = ResInfo}
        end,
        lager:info("ue_fsm state_authenticated_wait_swx_saa event=rx_swx_saa SAType=~p ResulCode=~p, ~p~n", [SAType, aaa_log:safe(DiaRC), aaa_log:safe(Data)]),
        case SAType of
        ?'DIAMETER_CX_SERVER-ASSIGNMENT-TYPE_PGW_UPDATE' ->
                %% back to state_new if the S6b AAR came during a login
                NextState = case login_in_progress(Data) of
                            true -> state_new;
                            false -> state_authenticated
                            end,
                {next_state, NextState, handle_pgw_update_saa(Result, Data), [{reply,From,ok}]};
        ?'DIAMETER_CX_SERVER-ASSIGNMENT-TYPE_USER_DEREGISTRATION' ->
                Data0 = deregistration_result(Result, Data),
                case Data#ue_fsm_data.s6b_resp_pid of
                undefined -> %% SWm or STa initiated
                        tx_access_session_termination_answer(Data, DiaRC),
                        Data1 = Data0#ue_fsm_data{str_pending = undefined},
                        {next_state, state_new, Data1, [{reply,From,ok}]};
                _ -> %% S6b initiated
                        aaa_diameter_s6b:tx_st_answer(Data#ue_fsm_data.s6b_resp_pid, DiaRC),
                        Data1 = Data0#ue_fsm_data{s6b_resp_pid = undefined},
                        {next_state, state_new, Data1, [{reply,From,ok}]}
                end
        end;

state_authenticated_wait_swx_saa({call, From}, rx_swx_rtr, Data) ->
    lager:info("ue_fsm state_authenticated_wait_swx_saa event=rx_swx_rtr ~p~n", [aaa_log:safe(Data)]),
    %% We are already tearing down in an ordered manner, accept and do nothing.
    {keep_state, Data, [{reply,From,{error,dereg_in_progress}}]};

state_authenticated_wait_swx_saa({call, From}, Ev, Data) ->
        handle_event_while_waiting_for_swx(state_authenticated_wait_swx_saa, From, Ev, Data);
state_authenticated_wait_swx_saa(internal, {rx_swx_ppr, _}, _Data) ->
        {keep_state_and_data, [postpone]}.

%% SAA for the SAR PGW_UPDATE sent on an S6b AAR: answer the waiting S6b AAR.
%% Only a successful update authorizes the PGW session and merges the profile
%% returned by the HSS; on failure the PGW session stays inactive and the
%% stored profile is kept.
handle_pgw_update_saa({ok, _SAType, ResInfo}, #ue_fsm_data{s6b_pending = {SessionId, Session}} = Data) ->
        S6bAuthz = merge_s6b_authz(Data#ue_fsm_data.s6b_authz, ResInfo),
        aaa_diameter_s6b:tx_aa_answer(Data#ue_fsm_data.s6b_resp_pid,
                                       #epdg_dia_rc{result_code = 2001, s6b_authz = S6bAuthz}),
        Data#ue_fsm_data{s6b_sessions = maps:put(SessionId, Session, Data#ue_fsm_data.s6b_sessions),
                         s6b_pending = undefined,
                         s6b_resp_pid = undefined,
                         s6b_authz = S6bAuthz};
handle_pgw_update_saa({error, _SAType, SwxDiaRC}, #ue_fsm_data{s6b_pending = {SessionId, Session}} = Data) ->
        S6bDiaRC = dia_rc_from_swx_error(SwxDiaRC),
        lager:error("S6b authorization failed: SWx SAR PGW_UPDATE rejected imsi=~p session_id=~p apn=~p "
                    "swx_vendor_id=~p swx_result_code=~p s6b_result_code=~p~n",
                    [Data#ue_fsm_data.imsi, SessionId, maps:get(apn, Session),
                     SwxDiaRC#epdg_dia_rc.vendor_id, SwxDiaRC#epdg_dia_rc.result_code,
                     S6bDiaRC#epdg_dia_rc.result_code]),
        aaa_diameter_s6b:tx_aa_answer(Data#ue_fsm_data.s6b_resp_pid, S6bDiaRC),
        Data#ue_fsm_data{s6b_pending = undefined,
                         s6b_resp_pid = undefined}.

%% The S6b AAA and the SWm/STa DEA and STA carry only a base Result-Code
%% (a DEA/STA with an Experimental-Result code as Result-Code would read e.g.
%% USER_UNKNOWN 5001 as AVP_UNSUPPORTED). A base Result-Code from the HSS
%% (e.g. DIAMETER_UNABLE_TO_COMPLY, also used when the HSS does not answer) is
%% already a base Diameter code and is passed on. A 3GPP Experimental-Result
%% (IDENTITY_NOT_REGISTERED, USER_UNKNOWN, ...) has no meaning as a base code
%% and becomes DIAMETER_AUTHORIZATION_REJECTED. When another AAA server is
%% registered for the user (IDENTITY_ALREADY_REGISTERED with
%% 3GPP-AAA-Server-Name), the PGW is redirected to it with
%% DIAMETER_REDIRECT_INDICATION (TS 29.273 9.1.2.2.3 S6b, 7.1.2.1.1 SWm,
%% 5.1.2.1.1 STa).
log_swx_rejection(Data, Procedure, #epdg_dia_rc{vendor_id = VendorId, result_code = SwxRC},
                  #epdg_dia_rc{result_code = RC}) ->
        lager:error("SWx ~s rejected by the HSS imsi=~p apn=~p swx_vendor_id=~p swx_result_code=~p (~s), "
                    "answered with result_code=~p~n",
                    [Procedure, Data#ue_fsm_data.imsi, Data#ue_fsm_data.apn, VendorId, SwxRC,
                     swx_error_text(VendorId, SwxRC), RC]).

swx_error_text(10415, 5001) -> "DIAMETER_ERROR_USER_UNKNOWN";
swx_error_text(10415, 5003) -> "DIAMETER_ERROR_IDENTITY_NOT_REGISTERED";
swx_error_text(10415, 5005) -> "DIAMETER_ERROR_IDENTITY_ALREADY_REGISTERED";
swx_error_text(10415, 5450) -> "DIAMETER_ERROR_USER_NO_NON_3GPP_SUBSCRIPTION: no non-3GPP subscription";
swx_error_text(undefined, 5012) -> "DIAMETER_UNABLE_TO_COMPLY";
swx_error_text(_, _) -> "".

dia_rc_from_swx_error(#epdg_dia_rc{aaa_server_name = Name}) when Name =/= undefined ->
        #epdg_dia_rc{result_code = 3006, aaa_server_name = Name}; %% DIAMETER_REDIRECT_INDICATION
dia_rc_from_swx_error(#epdg_dia_rc{vendor_id = undefined, result_code = RC}) ->
        #epdg_dia_rc{result_code = RC};
dia_rc_from_swx_error(#epdg_dia_rc{}) ->
        #epdg_dia_rc{result_code = 5003}. %% DIAMETER_AUTHORIZATION_REJECTED

%% TS 29.273 8.1.2.3.3: a PPR whose Non-3GPP-User-Data contains APN
%% configuration overwrites the stored user profile entirely (the profile used
%% for the S6b answers, as downloaded by the SAR). A PPR without it (no
%% Non-3GPP-User-Data, or one without APN-Configuration) leaves the stored
%% profile unchanged.
store_ppr_user_data([#'Non-3GPP-User-Data'{'APN-Configuration' = [_ | _] = ApnConfigs}] = N3UA, Data) ->
        lager:info("ue_fsm imsi=~p: SWx PPR user profile stored, apns=~p~n",
                   [Data#ue_fsm_data.imsi,
                    [Apn || #'APN-Configuration'{'Service-Selection' = Apn} <- ApnConfigs]]),
        Data#ue_fsm_data{s6b_authz = maps:put(non_3gpp_user_data, N3UA, Data#ue_fsm_data.s6b_authz)};
store_ppr_user_data(N3UAopt, Data) ->
        lager:info("ue_fsm imsi=~p: SWx PPR without APN configuration, stored user profile kept, "
                   "non_3gpp_user_data=~p~n", [Data#ue_fsm_data.imsi, N3UAopt]),
        Data.

%% TS 29.273 8.1.2.3.3, after the profile from a PPR has been stored:
%% - the access network is re-authorized (7.2.2.4) only for sessions whose
%%   APN configuration changed (e.g. a new or removed MIP6-Agent-Info);
%% - the PDN GWs with an active authorization session are re-authorized only
%%   to forward changed trace data.
handle_swx_ppr_authenticated(OldData, NewData) ->
        OldN3UA = stored_user_data(OldData),
        NewN3UA = stored_user_data(NewData),
        ChangedApns = [Apn || Apn <- active_apns(NewData),
                              apn_config_for(Apn, OldN3UA) =/= apn_config_for(Apn, NewN3UA)],
        case {access_sess_active(NewData), ChangedApns} of
        {true, [_ | _]} ->
                lager:info("ue_fsm imsi=~p: SWx PPR changed the APN configuration of active APNs ~p, "
                           "re-authorizing the access session~n", [NewData#ue_fsm_data.imsi, ChangedApns]),
                tx_access_reauth_requests(ChangedApns, NewData);
        _ ->
                lager:info("ue_fsm imsi=~p: SWx PPR did not change the APN configuration of an active "
                           "access session, no access re-authorization~n", [NewData#ue_fsm_data.imsi])
        end,
        case {pgw_sess_active(NewData), trace_info(OldN3UA) =/= trace_info(NewN3UA)} of
        {true, true} ->
                lager:info("ue_fsm imsi=~p: SWx PPR changed the trace data, re-authorizing the PGW sessions~n",
                           [NewData#ue_fsm_data.imsi]),
                [aaa_diameter_s6b:tx_reauth_request(SessionId, maps:get(nai, Session, NewData#ue_fsm_data.nai),
                                                    maps:get(pgw, Session, undefined))
                 || {SessionId, Session} <- maps:to_list(NewData#ue_fsm_data.s6b_sessions)];
        _ ->
                ok
        end,
        ok.

stored_user_data(#ue_fsm_data{s6b_authz = Authz}) ->
        maps:get(non_3gpp_user_data, Authz, []).

%% APNs in use: the STa access APN while that session is up, and the APN of
%% every SWm session and every S6b session (PDN connection).
active_apns(#ue_fsm_data{apn = AccessApn, access_sess_active = AccessActive,
                         swm_sessions = SwmSessions, s6b_sessions = Sessions}) ->
        Access = [AccessApn || AccessActive, AccessApn =/= undefined],
        lists:usort(Access ++ [maps:get(apn, Session)
                               || Session <- maps:values(SwmSessions) ++ maps:values(Sessions)]).

%% The APN-Configuration that applies to Apn: its own, else the wildcard one.
apn_config_for(Apn, N3UA) ->
        ApnConfigs = apn_configurations(N3UA),
        case [C || #'APN-Configuration'{'Service-Selection' = S} = C <- ApnConfigs, same_apn(S, Apn)] of
        [Config | _] ->
                Config;
        [] ->
                case [C || #'APN-Configuration'{'Service-Selection' = S} = C <- ApnConfigs, same_apn(S, "*")] of
                [Wildcard | _] -> Wildcard;
                [] -> none
                end
        end.

%% Context-Identifier of the APN's own APN-Configuration; none for an APN only
%% covered by the wildcard APN (its context does not identify this APN).
context_identifier_for(Apn, N3UA) ->
        case [Id || #'APN-Configuration'{'Service-Selection' = S, 'Context-Identifier' = Id}
                        <- apn_configurations(N3UA), same_apn(S, Apn)] of
        [Id | _] -> [Id];
        [] -> []
        end.

trace_info([#'Non-3GPP-User-Data'{'Trace-Info' = TraceInfo} | _]) -> TraceInfo;
trace_info(_) -> [].

%% Events received while an SWx request (MAR/SAR) is outstanding. The FSM
%% handles one SWx transaction at a time, so requests that would change the
%% user's state are postponed until the answer has been processed; they are
%% then handled by whatever state the answer led to. Answers to requests the
%% AAA sent earlier need no further action and are acknowledged directly, as
%% state_authenticated does. An SWx PPR is answered at once (the PPA must not
%% wait for an unrelated SWx answer) and re-queued as an internal event, which
%% the wait state postpones. Anything else is refused instead of crashing the
%% FSM with a function_clause.
handle_event_while_waiting_for_swx(State, From, Ev, Data) ->
        case swx_wait_action(event_name(Ev)) of
        postpone ->
                lager:info("ue_fsm ~p event=~p postponed until the SWx answer is processed~n",
                           [State, event_name(Ev)]),
                {keep_state, Data, [postpone]};
        ack ->
                lager:info("ue_fsm ~p event=~p acknowledged while waiting for SWx answer~n",
                           [State, event_name(Ev)]),
                {keep_state, Data, [{reply,From,ok}]};
        defer ->
                lager:info("ue_fsm ~p event=~p answered, processing deferred until the SWx answer is processed~n",
                           [State, event_name(Ev)]),
                {keep_state, Data, [{reply,From,ok}, {next_event, internal, Ev}]};
        refuse ->
                lager:notice("ue_fsm ~p: Unexpected call event ~p while waiting for SWx answer, ~p~n",
                             [State, aaa_log:safe(Ev), aaa_log:safe(Data)]),
                {keep_state, Data, [{reply,From,{error, unexpected_event}}]}
        end.

event_name(Ev) when is_tuple(Ev) -> element(1, Ev);
event_name(Ev) -> Ev.

swx_wait_action(rx_s6b_aar) -> postpone;
swx_wait_action(rx_s6b_str) -> postpone;
swx_wait_action(rx_access_auth_request) -> postpone;
swx_wait_action(rx_access_session_termination) -> postpone;
%% It belongs to an earlier challenge than the one being prepared or answered.
swx_wait_action(rx_access_auth_failure) -> ack;
swx_wait_action(rx_access_reauth_answer) -> ack;
swx_wait_action(rx_access_auth_request_cmd) -> ack;
swx_wait_action(rx_s6b_raa) -> ack;
swx_wait_action(rx_swx_ppr) -> defer;
swx_wait_action(_) -> refuse.

%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%
%% state_dereg_net_initiated_wait_s6b_asa:
%% HSS asked us to do deregistration towards the user.
%% Transmit an S6b ASR for every S6b session (PDN connection) and wait for
%% their ASAs, or the timeout; without S6b session go on at once.
%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%

state_dereg_net_initiated_wait_s6b_asa(enter, _OldState, Data) ->
        case maps:to_list(Data#ue_fsm_data.s6b_sessions) of
        [] ->
                {keep_state, Data, {state_timeout, 0, s6b_asa_timeout}};
        Sessions ->
                [aaa_diameter_s6b:tx_as_request(SessionId, maps:get(nai, Session, Data#ue_fsm_data.nai), maps:get(pgw, Session, undefined))
                 || {SessionId, Session} <- Sessions],
                {keep_state, Data, {state_timeout,?TIMEOUT_VAL_WAIT_S6b_ANSWER,s6b_asa_timeout}}
        end;

state_dereg_net_initiated_wait_s6b_asa({call, From}, {rx_s6b_asa, SessionId, Result}, Data) ->
        lager:info("ue_fsm state_dereg_net_initiated_wait_s6b_asa event=rx_s6b_asa SessionId=~p result=~p~n",
                   [SessionId, aaa_log:safe(Result)]),
        Data1 = Data#ue_fsm_data{s6b_sessions = maps:remove(SessionId, Data#ue_fsm_data.s6b_sessions)},
        dereg_wait_s6b_asa_next(Data1, {reply,From,ok});

state_dereg_net_initiated_wait_s6b_asa({call, From}, Ev, Data) ->
        {Reply, Data1} = handle_event_during_net_dereg(Ev, Data),
        dereg_wait_s6b_asa_next(Data1, {reply,From,Reply});

state_dereg_net_initiated_wait_s6b_asa(state_timeout, s6b_asa_timeout, Data) ->
        {next_state, state_dereg_net_initiated_wait_swm_asa, Data}.

dereg_wait_s6b_asa_next(Data, Reply) ->
        case pgw_sess_active(Data) of
        false -> {next_state, state_dereg_net_initiated_wait_swm_asa, Data, [Reply]};
        true -> {keep_state, Data, [Reply]}
        end.

%% The HSS ended the user: sessions that end meanwhile are only removed, without
%% SAR USER_DEREGISTRATION (the HSS has already removed the registration). Nothing
%% new is authorized. Returns the reply: every request gets its answer.
handle_event_during_net_dereg({rx_access_session_termination, AccessIf, SessionId}, Data) ->
        case take_access_session(AccessIf, SessionId, Data) of
        {ok, Data1} -> {{ok, 2001}, Data1};
        error -> {{error, 5002}, Data} %% UNKNOWN_SESSION_ID
        end;
handle_event_during_net_dereg({rx_s6b_str, SessionId}, #ue_fsm_data{s6b_sessions = Sessions} = Data) ->
        case maps:take(SessionId, Sessions) of
        {_Session, Rest} -> {{ok, #epdg_dia_rc{result_code = 2001}}, Data#ue_fsm_data{s6b_sessions = Rest}};
        error -> {{error, 5002}, Data} %% UNKNOWN_SESSION_ID
        end;
handle_event_during_net_dereg(rx_swx_rtr, Data) ->
        %% We are already tearing down in an ordered manner, accept and do nothing.
        {{error, dereg_in_progress}, Data};
handle_event_during_net_dereg(Ev, Data) ->
        lager:notice("ue_fsm network initiated deregistration: event ~p~n", [aaa_log:safe(Ev)]),
        case event_name(Ev) of
        Name when Name =:= rx_access_auth_request; Name =:= rx_access_auth_complete;
                  Name =:= rx_access_auth_request_cmd ->
                {{error, 5012}, Data}; %% UNABLE_TO_COMPLY
        rx_s6b_aar ->
                {{error, dereg_in_progress}, Data};
        _ ->
                {ok, Data}
        end.

%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%
%% state_dereg_net_initiated_wait_swm_asa:
%% HSS asked us to do deregistration towards the user.
%% S6b (PGW) was already torn down. Now transmit an ASR for every access session
%% (SWm towards its ePDG, STa) and wait for their ASAs, or the timeout: the
%% access network may not answer.
%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%

state_dereg_net_initiated_wait_swm_asa(enter, _OldState, Data) ->
        case access_sess_active(Data) of
        false ->
                {keep_state, Data, {state_timeout, 0, swm_asa_timeout}};
        true ->
                tx_access_abort_session_requests(Data),
                {keep_state, Data, {state_timeout,?TIMEOUT_VAL_WAIT_SWm_ANSWER,swm_asa_timeout}}
        end;

%% Whatever the result is, there is no session left to wait for.
state_dereg_net_initiated_wait_swm_asa({call, From}, {rx_access_abort_session_answer, AccessIf, SessionId}, Data) ->
        case take_access_session(AccessIf, SessionId, Data) of
        {ok, Data1} -> dereg_wait_swm_asa_next(Data1, {reply,From,ok});
        error -> {keep_state, Data, [{reply,From,ok}]}
        end;

state_dereg_net_initiated_wait_swm_asa({call, From}, Ev, Data) ->
        {Reply, Data1} = handle_event_during_net_dereg(Ev, Data),
        dereg_wait_swm_asa_next(Data1, {reply,From,Reply});

state_dereg_net_initiated_wait_swm_asa(state_timeout, swm_asa_timeout, _Data) ->
        {stop, normal}.

dereg_wait_swm_asa_next(Data, Reply) ->
        case access_sess_active(Data) of
        false -> {stop_and_reply, normal, [Reply], Data};
        true -> {keep_state, Data, [Reply]}
        end.

-ifdef(TEST).

eap_response_identity_payload() ->
        <<?EAP_CODE_RESPONSE, 1, 20:16/integer-big, 1, "311435300070580">>.

eap_aka_challenge_response_payload() ->
        <<?EAP_CODE_RESPONSE, 7, 12:16/integer-big,
          ?EAP_TYPE_AKA, ?EAP_AKA_SUBTYPE_CHALLENGE, 0:16,
          3, 1, 0:16/integer-big>>.

eap_aka_sync_failure_payload(Auts) ->
        <<?EAP_CODE_RESPONSE, 9, 24:16/integer-big,
          ?EAP_TYPE_AKA, 4, 0:16,
          4, 4, Auts/binary>>.

swx_sip_authorization_empty_for_new_authentication_test() ->
        Data = #ue_fsm_data{imsi = "311435300070580", access_auth_tuple = auth_tuple()},
        ?assertEqual({ok, []}, swx_sip_authorization(eap_response_identity_payload(), Data)),
        ?assertEqual({ok, []}, swx_sip_authorization([], #ue_fsm_data{imsi = "311435300070580"})).

swx_sip_authorization_is_rand_and_auts_on_sync_failure_test() ->
        Auts = <<16#A1A2A3A4A5A6A7A8A9AAABACADAE:112>>,
        Data = #ue_fsm_data{imsi = "311435300070580", access_auth_tuple = auth_tuple()},
        {ok, SipAuthorization} = swx_sip_authorization(eap_aka_sync_failure_payload(Auts), Data),
        ?assertEqual(30, byte_size(SipAuthorization)),
        ?assertEqual(<<1:128, Auts/binary>>, SipAuthorization).

swx_sip_authorization_rejects_sync_failure_without_challenge_test() ->
        Auts = <<0:112>>,
        Data = #ue_fsm_data{imsi = "311435300070580"},
        ?assertEqual({error, no_auth_tuple},
                     swx_sip_authorization(eap_aka_sync_failure_payload(Auts), Data)).

auth_tuple() ->
        #epdg_auth_tuple{rand = <<1:128>>,
                         autn = <<2:128>>,
                         res = <<3:64>>,
                         ik = <<4:128>>,
                         ck = <<5:128>>}.

non_3gpp_user_data() ->
        [#'Non-3GPP-User-Data'{'Non-3GPP-IP-Access' = [0],
                                'APN-Configuration' = [
                                    #'APN-Configuration'{'Context-Identifier' = 1,
                                                         'PDN-Type' = 0,
                                                         'Service-Selection' = "internet",
                                                         'AMBR' = [
                                                             #'AMBR'{'Max-Requested-Bandwidth-UL' = 50000000,
                                                                     'Max-Requested-Bandwidth-DL' = 200000000}
                                                         ]}]}].

initial_eap_identity_is_not_final_auth_test() ->
        ?assertEqual(false, is_eap_aka_challenge_response(eap_response_identity_payload())),
        Data = #ue_fsm_data{access_auth_final = false},
        ?assertMatch({ok, [#epdg_auth_tuple{}]},
                     access_auth_response_result(Data, {ok, [auth_tuple()]})),
        Data1 = finalize_access_auth(Data, {ok, [auth_tuple()]}),
        ?assertEqual(false, Data1#ue_fsm_data.access_sess_active).

aka_challenge_response_success_finalizes_access_auth_test() ->
        ?assertEqual(true, is_eap_aka_challenge_response(eap_aka_challenge_response_payload())),
        Data = #ue_fsm_data{access_auth_final = true,
                            access_sess_active = false},
        ?assertEqual(ok, access_auth_response_result(Data, {ok, [auth_tuple()]})),
        ?assertEqual(true, access_auth_finalized(Data, {ok, [auth_tuple()]})),
        Data1 = finalize_access_auth(Data, {ok, [auth_tuple()]}),
        ?assertEqual(false, Data1#ue_fsm_data.access_auth_final),
        ?assertEqual(true, Data1#ue_fsm_data.access_sess_active).

sta_uses_aka_prime_towards_swx_test() ->
        application:set_env(vectorcore_aaa, eap_aka_prime_network_name,
                            "wlan.mnc435.mcc311.3gppnetwork.org"),
        ?assertEqual("EAP-AKA'", swx_auth_scheme(sta)),
        ?assertEqual({aka_prime, <<"wlan.mnc435.mcc311.3gppnetwork.org">>},
                     access_auth_method(sta)),
        application:unset_env(vectorcore_aaa, eap_aka_prime_network_name).

sta_sends_aka_prime_network_name_towards_swx_test() ->
        application:set_env(vectorcore_aaa, eap_aka_prime_network_name,
                            "wlan.mnc435.mcc311.3gppnetwork.org"),
        ?assertEqual([<<"wlan.mnc435.mcc311.3gppnetwork.org">>],
                     swx_auth_context(sta)),
        application:unset_env(vectorcore_aaa, eap_aka_prime_network_name).

swm_uses_aka_towards_swx_test() ->
        ?assertEqual("EAP-AKA", swx_auth_scheme(swm)),
        ?assertEqual(aka, access_auth_method(swm)),
        ?assertEqual([], swx_auth_context(swm)).

failed_final_maa_does_not_activate_access_session_test() ->
        Data = #ue_fsm_data{access_auth_final = true,
                            access_sess_active = false},
        DiaRC = #epdg_dia_rc{result_code = 5003},
        ?assertEqual(false, access_auth_finalized(Data, {error, DiaRC})),
        Data1 = finalize_access_auth(Data, {error, DiaRC}),
        ?assertEqual(true, Data1#ue_fsm_data.access_auth_final),
        ?assertEqual(false, Data1#ue_fsm_data.access_sess_active).

s6b_aar_before_eap_success_is_postponed_test() ->
        Data = #ue_fsm_data{imsi = "311435300070580",
                            access_if = sta,
                            access_sess_active = false},
        Event = {rx_s6b_aar, "s6b;1", "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org",
                 "internet", [], [], [], undefined},
        ?assertMatch({keep_state, Data, [postpone]},
                     state_new({call, {self(), make_ref()}}, Event, Data)).

s6b_aar_after_eap_success_is_processed_when_pgw_session_exists_test() ->
        Data = #ue_fsm_data{imsi = "311435300070580",
                            access_if = sta,
                            access_sess_active = true,
                            s6b_sessions = #{"s6b;1" => #{apn => "internet", nai => s6b_nai(), agent_info => []}},
                            s6b_authz = #{non_3gpp_user_data => []}},
        Event = {rx_s6b_aar, "s6b;1", "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org",
                 "internet", [], [], [], undefined},
        From = {self(), make_ref()},
        ?assertMatch({keep_state, Data, [{reply, From, ok}]},
                     state_new({call, From}, Event, Data)),
        receive
        {aaa, #epdg_dia_rc{result_code = 2001}} ->
                ok
        after 1000 ->
                ?assert(false)
        end.

pgw_update_merge_keeps_existing_profile_when_hss_returns_empty_user_data_test() ->
        BaseAuthz = #{aar_mip6_feature_vector => [70368744177664],
                      an_trusted => [0],
                      non_3gpp_user_data => non_3gpp_user_data()},
        HssAuthz = #{non_3gpp_user_data => []},
        Merged = merge_s6b_authz(BaseAuthz, HssAuthz),
        ?assertEqual(non_3gpp_user_data(), maps:get(non_3gpp_user_data, Merged)),
        ?assertEqual([70368744177664], maps:get(aar_mip6_feature_vector, Merged)),
        ?assertEqual([0], maps:get(an_trusted, Merged)).

s6b_aar_event() ->
        {rx_s6b_aar, "s6b;2", "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org",
         "internet", [], [], [], undefined}.

access_auth_request_event() ->
        {rx_access_auth_request, swm, s2b, "epdg.localdomain", "sess;1",
         "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org", "internet",
         1, #{}, []}.

authenticated_data() ->
        #ue_fsm_data{imsi = "311435300070580",
                     access_if = swm,
                     swm_sessions = #{<<"epdg;1">> => swm_session("ims")},
                     s6b_sessions = #{"s6b;1" => #{apn => "ims", agent_info => []}}}.

swm_session(Apn) ->
        #{apn => Apn, nai => "311435300070580@nai.epc.example", epdg => epdg()}.

epdg() ->
        #{origin_host => "epdg.localdomain", origin_realm => "localdomain", peer => "dra.localdomain"}.

state_changing_events_are_postponed_while_sar_outstanding_test() ->
        Data = authenticated_data(),
        From = {self(), make_ref()},
        lists:foreach(
          fun(Ev) ->
                  ?assertEqual({keep_state, Data, [postpone]},
                               state_authenticated_wait_swx_saa({call, From}, Ev, Data))
          end,
          [s6b_aar_event(), {rx_s6b_str, "s6b;1"}, {rx_access_session_termination, swm, "epdg;1"},
           access_auth_request_event()]).

answers_are_acknowledged_while_sar_outstanding_test() ->
        Data = authenticated_data(),
        From = {self(), make_ref()},
        lists:foreach(
          fun(Ev) ->
                  ?assertEqual({keep_state, Data, [{reply, From, ok}]},
                               state_authenticated_wait_swx_saa({call, From}, Ev, Data))
          end,
          [{rx_s6b_raa, ok}, {rx_access_reauth_answer, swm, <<"epdg;1">>, ok},
           {rx_access_auth_request_cmd, swm}]).

unexpected_event_while_sar_outstanding_is_refused_test() ->
        Data = authenticated_data(),
        From = {self(), make_ref()},
        ?assertEqual({keep_state, Data, [{reply, From, {error, unexpected_event}}]},
                     state_authenticated_wait_swx_saa({call, From}, {rx_unknown, x}, Data)),
        ?assertEqual({keep_state, Data, [{reply, From, {error, unexpected_event}}]},
                     state_authenticated_wait_swx_saa({call, From}, rx_unknown, Data)).

access_str_is_postponed_while_registration_sar_outstanding_test() ->
        Data = #ue_fsm_data{imsi = "311435300070580", access_if = swm},
        From = {self(), make_ref()},
        ?assertEqual({keep_state, Data, [postpone]},
                     state_wait_swx_saa({call, From}, {rx_access_session_termination, swm, "epdg;1"}, Data)),
        ?assertEqual({keep_state, Data, [postpone]},
                     state_wait_swx_saa({call, From}, access_auth_request_event(), Data)),
        %% S6b STR too: it is answered by the state the SAA leads to, which
        %% knows whether the S6b session exists.
        ?assertEqual({keep_state, Data, [postpone]},
                     state_wait_swx_saa({call, From}, {rx_s6b_str, "s6b;1"}, Data)).

access_str_is_postponed_while_mar_outstanding_test() ->
        Data = #ue_fsm_data{imsi = "311435300070580", access_if = swm},
        From = {self(), make_ref()},
        ?assertEqual({keep_state, Data, [postpone]},
                     state_wait_swx_maa({call, From}, {rx_access_session_termination, swm, "epdg;1"}, Data)),
        ?assertEqual({keep_state, Data, [{reply, From, {error, unexpected_event}}]},
                     state_wait_swx_maa({call, From}, {rx_unknown, x}, Data)).

ppr_event() ->
        {rx_swx_ppr, []}.

ppr_while_swx_answer_pending_is_answered_and_deferred_test() ->
        From = {self(), make_ref()},
        Ev = ppr_event(),
        lists:foreach(
          fun({StateFun, Data}) ->
                  ?assertEqual({keep_state, Data, [{reply, From, ok}, {next_event, internal, Ev}]},
                               StateFun({call, From}, Ev, Data)),
                  ?assertEqual({keep_state_and_data, [postpone]},
                               StateFun(internal, Ev, Data))
          end,
          [{fun state_wait_swx_maa/3, #ue_fsm_data{imsi = "311435300070580", access_if = swm}},
           {fun state_wait_swx_saa/3, #ue_fsm_data{imsi = "311435300070580", access_if = swm}},
           {fun state_authenticated_wait_swx_saa/3, authenticated_data()}]).

ppr_without_authenticated_session_is_acknowledged_test() ->
        Data = #ue_fsm_data{imsi = "311435300070580"},
        From = {self(), make_ref()},
        ?assertEqual({keep_state, Data, [{reply, From, ok}]},
                     state_new({call, From}, ppr_event(), Data)),
        ?assertEqual({keep_state, Data},
                     state_new(internal, ppr_event(), Data)).

pgw_update_pending_data() ->
        #ue_fsm_data{imsi = "311435300070580",
                     apn = "ims",
                     access_if = swm,
                     swm_sessions = #{<<"epdg;1">> => swm_session("ims")},
                     s6b_resp_pid = self(),
                     s6b_pending = {"s6b;1", #{apn => "ims", agent_info => []}},
                     s6b_authz = #{non_3gpp_user_data => non_3gpp_user_data()}}.

expect_s6b_aaa() ->
        receive
        {aaa, DiaRC} -> DiaRC
        after 1000 -> no_aaa
        end.

pgw_update_success_activates_pgw_session_test() ->
        Data = pgw_update_pending_data(),
        From = {self(), make_ref()},
        Result = {ok, 13, #{non_3gpp_user_data => []}},
        {next_state, state_authenticated, Data1, [{reply, From, ok}]} =
                state_authenticated_wait_swx_saa({call, From}, {rx_swx_saa, Result}, Data),
        ?assertEqual(#{"s6b;1" => #{apn => "ims", agent_info => []}}, Data1#ue_fsm_data.s6b_sessions),
        ?assertEqual(undefined, Data1#ue_fsm_data.s6b_pending),
        ?assertEqual(undefined, Data1#ue_fsm_data.s6b_resp_pid),
        #epdg_dia_rc{result_code = RC, s6b_authz = Authz} = expect_s6b_aaa(),
        ?assertEqual(2001, RC),
        %% empty user data from the HSS keeps the stored profile
        ?assertEqual(non_3gpp_user_data(), maps:get(non_3gpp_user_data, Authz)).

pgw_update_failure_does_not_activate_pgw_session_test() ->
        Data = pgw_update_pending_data(),
        From = {self(), make_ref()},
        %% DIAMETER_ERROR_IDENTITY_NOT_REGISTERED (Experimental-Result)
        SwxDiaRC = #epdg_dia_rc{vendor_id = 10415, result_code = 5003},
        {next_state, state_authenticated, Data1, [{reply, From, ok}]} =
                state_authenticated_wait_swx_saa({call, From}, {rx_swx_saa, {error, 13, SwxDiaRC}}, Data),
        ?assertEqual(#{}, Data1#ue_fsm_data.s6b_sessions),
        ?assertEqual(undefined, Data1#ue_fsm_data.s6b_pending),
        ?assertEqual(undefined, Data1#ue_fsm_data.s6b_resp_pid),
        ?assertEqual(Data#ue_fsm_data.s6b_authz, Data1#ue_fsm_data.s6b_authz),
        ?assertMatch(#epdg_dia_rc{vendor_id = undefined, result_code = 5003}, expect_s6b_aaa()).

pgw_update_failure_maps_swx_code_to_s6b_result_code_test() ->
        %% Experimental-Result -> DIAMETER_AUTHORIZATION_REJECTED
        lists:foreach(
          fun(ERC) ->
                  ?assertEqual(#epdg_dia_rc{result_code = 5003},
                               dia_rc_from_swx_error(#epdg_dia_rc{vendor_id = 10415,
                                                                      result_code = ERC}))
          end,
          [5001, 5003, 5005, 5450]),
        %% IDENTITY_ALREADY_REGISTERED with the AAA on record -> redirect
        ?assertEqual(#epdg_dia_rc{result_code = 3006, aaa_server_name = <<"aaa2.localdomain">>},
                     dia_rc_from_swx_error(#epdg_dia_rc{vendor_id = 10415, result_code = 5005,
                                                            aaa_server_name = <<"aaa2.localdomain">>})),
        %% base Result-Code is passed on (UNABLE_TO_COMPLY, also used for no answer)
        ?assertEqual(#epdg_dia_rc{result_code = 5012},
                     dia_rc_from_swx_error(#epdg_dia_rc{vendor_id = undefined,
                                                            result_code = 5012})).

%% Stand-in for a registered gen_server (aaa_diameter_swx, aaa_diameter_swm):
%% answers every call with ok and forwards the request to the test process
%% tagged with Tag.
with_fake_server(Name, Tag, Fun) ->
        Parent = self(),
        Fake = spawn(fun Loop() ->
                             receive
                             {'$gen_call', From, Req} ->
                                     gen_server:reply(From, ok),
                                     Parent ! {Tag, Req},
                                     Loop();
                             stop -> ok
                             end
                     end),
        true = register(Name, Fake),
        try Fun()
        after
                unregister(Name),
                Fake ! stop
        end.

with_fake_swx(Fun) ->
        with_fake_server(aaa_diameter_swx, swx_call, Fun).

with_fake_swm(Fun) ->
        with_fake_server(aaa_diameter_swm, swm_call, Fun).

expect_swm_call() ->
        receive
        {swm_call, Req} -> Req
        after 200 -> no_swm_call
        end.

expect_swx_call() ->
        receive
        {swx_call, Req} -> Req
        after 200 -> no_swx_call
        end.

s6b_nai() -> "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org".

ims_session() -> #{apn => "ims", agent_info => [], vni => [], pgw => undefined}.
pgw_agent_info() ->
        [#'MIP6-Agent-Info'{'MIP-Home-Agent-Address' = [{10,0,0,1}]}].

internet_session() -> #{apn => "internet", nai => s6b_nai(), agent_info => pgw_agent_info(), vni => [], pgw => undefined}.

aar_for_second_pdn_connection_sends_pgw_update_test() ->
        with_fake_swx(fun() ->
                Data = authenticated_data(),
                From = {self(), make_ref()},
                Ev = {rx_s6b_aar, "s6b;2", "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org",
                      "internet", pgw_agent_info(), [], [], undefined},
                {next_state, state_authenticated_wait_swx_saa, Data1, [{reply, From, ok}]} =
                        state_authenticated({call, From}, Ev, Data),
                ?assertEqual({sar, {"311435300070580", 13, "internet", pgw_agent_info(),
                                    #{visited_network_identifier => [], context_identifier => []}}},
                             expect_swx_call()),
                ?assertEqual({"s6b;2", internet_session()}, Data1#ue_fsm_data.s6b_pending),
                ?assertEqual(Data#ue_fsm_data.s6b_sessions, Data1#ue_fsm_data.s6b_sessions),
                %% the access APN is not overwritten by the S6b APN
                ?assertEqual(Data#ue_fsm_data.apn, Data1#ue_fsm_data.apn)
        end).

pgw_update_success_adds_second_s6b_session_test() ->
        Data = (pgw_update_pending_data())#ue_fsm_data{s6b_sessions = #{"s6b;1" => ims_session()},
                                                       s6b_pending = {"s6b;2", internet_session()}},
        From = {self(), make_ref()},
        {next_state, state_authenticated, Data1, _} =
                state_authenticated_wait_swx_saa({call, From},
                                                 {rx_swx_saa, {ok, 13, #{non_3gpp_user_data => []}}}, Data),
        ?assertEqual(#{"s6b;1" => ims_session(), "s6b;2" => internet_session()},
                     Data1#ue_fsm_data.s6b_sessions),
        ?assertMatch(#epdg_dia_rc{result_code = 2001}, expect_s6b_aaa()).

two_s6b_sessions_data() ->
        (authenticated_data())#ue_fsm_data{swm_sessions = #{},
                                           s6b_sessions = #{"s6b;1" => ims_session(),
                                                            "s6b;2" => internet_session()}}.

s6b_str_releases_only_its_own_session_test() ->
        with_fake_swx(fun() ->
                Data = two_s6b_sessions_data(),
                From = {self(), make_ref()},
                {keep_state, Data1, [{reply, From, {ok, #epdg_dia_rc{result_code = 2001}}}]} =
                        state_authenticated({call, From}, {rx_s6b_str, "s6b;1"}, Data),
                ?assertEqual(#{"s6b;2" => internet_session()}, Data1#ue_fsm_data.s6b_sessions),
                ?assertEqual(no_swx_call, expect_swx_call())
        end).

last_s6b_str_without_access_session_deregisters_test() ->
        with_fake_swx(fun() ->
                Data = (two_s6b_sessions_data())#ue_fsm_data{s6b_sessions = #{"s6b;2" => internet_session()}},
                From = {self(), make_ref()},
                {next_state, state_authenticated_wait_swx_saa, Data1, [{reply, From, ok}]} =
                        state_authenticated({call, From}, {rx_s6b_str, "s6b;2"}, Data),
                ?assertMatch({sar, {"311435300070580", 5, _, [], #{}}}, expect_swx_call()),
                ?assertEqual(#{}, Data1#ue_fsm_data.s6b_sessions),
                ?assertEqual(self(), Data1#ue_fsm_data.s6b_resp_pid)
        end).

s6b_str_with_access_session_active_does_not_signal_hss_test() ->
        with_fake_swx(fun() ->
                Data = authenticated_data(),
                From = {self(), make_ref()},
                {keep_state, Data1, [{reply, From, {ok, #epdg_dia_rc{result_code = 2001}}}]} =
                        state_authenticated({call, From}, {rx_s6b_str, "s6b;1"}, Data),
                ?assertEqual(#{}, Data1#ue_fsm_data.s6b_sessions),
                ?assertEqual(no_swx_call, expect_swx_call())
        end).

aar_without_mip6_agent_info_is_authorized_without_pgw_update_test() ->
        with_fake_swx(fun() ->
                Data = authenticated_data(),
                lists:foreach(
                  fun(AgentInfo) ->
                          From = {self(), make_ref()},
                          Ev = {rx_s6b_aar, "s6b;2", "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org",
                                "internet", AgentInfo, [], [], undefined},
                          {keep_state, Data1, [{reply, From, ok}]} =
                                  state_authenticated({call, From}, Ev, Data),
                          ?assertEqual(no_swx_call, expect_swx_call()),
                          ?assertMatch(#epdg_dia_rc{result_code = 2001}, expect_s6b_aaa()),
                          ?assertEqual(#{apn => "internet", nai => s6b_nai(), agent_info => AgentInfo, vni => [], pgw => undefined},
                                       maps:get("s6b;2", Data1#ue_fsm_data.s6b_sessions)),
                          ?assertEqual(undefined, Data1#ue_fsm_data.s6b_pending)
                  end,
                  [[], [#'MIP6-Agent-Info'{}]])
        end).

usable_mip6_agent_info_test() ->
        ?assertEqual(false, usable_mip6_agent_info([])),
        ?assertEqual(false, usable_mip6_agent_info([#'MIP6-Agent-Info'{}])),
        ?assertEqual(true, usable_mip6_agent_info(pgw_agent_info())),
        Host = #'MIP-Home-Agent-Host'{'Destination-Realm' = "epc.mnc435.mcc311.3gppnetwork.org",
                                      'Destination-Host' = "pgw.epc.mnc435.mcc311.3gppnetwork.org"},
        ?assertEqual(true, usable_mip6_agent_info([#'MIP6-Agent-Info'{'MIP-Home-Agent-Host' = [Host]}])).

aar_on_existing_session_sends_pgw_update_test() ->
        with_fake_swx(fun() ->
                Data = (authenticated_data())#ue_fsm_data{s6b_sessions = #{"s6b;2" => internet_session()}},
                From = {self(), make_ref()},
                NewAgentInfo = [#'MIP6-Agent-Info'{'MIP-Home-Agent-Address' = [{10,0,0,2}]}],
                Ev = {rx_s6b_aar, "s6b;2", "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org",
                      "internet", NewAgentInfo, [], [], undefined},
                {next_state, state_authenticated_wait_swx_saa, Data1, [{reply, From, ok}]} =
                        state_authenticated({call, From}, Ev, Data),
                ?assertEqual({sar, {"311435300070580", 13, "internet", NewAgentInfo,
                                    #{visited_network_identifier => [], context_identifier => []}}},
                             expect_swx_call()),
                ?assertEqual({"s6b;2", #{apn => "internet", nai => s6b_nai(), agent_info => NewAgentInfo, vni => [], pgw => undefined}},
                             Data1#ue_fsm_data.s6b_pending)
        end).

pgw_update_success_on_existing_session_replaces_pgw_identity_test() ->
        NewSession = #{apn => "internet",
                       agent_info => [#'MIP6-Agent-Info'{'MIP-Home-Agent-Address' = [{10,0,0,2}]}]},
        Data = (pgw_update_pending_data())#ue_fsm_data{s6b_sessions = #{"s6b;2" => internet_session()},
                                                       s6b_pending = {"s6b;2", NewSession}},
        From = {self(), make_ref()},
        {next_state, state_authenticated, Data1, _} =
                state_authenticated_wait_swx_saa({call, From},
                                                 {rx_swx_saa, {ok, 13, #{non_3gpp_user_data => []}}}, Data),
        ?assertEqual(#{"s6b;2" => NewSession}, Data1#ue_fsm_data.s6b_sessions),
        ?assertMatch(#epdg_dia_rc{result_code = 2001}, expect_s6b_aaa()).

pgw_update_failure_on_existing_session_keeps_session_test() ->
        NewSession = #{apn => "internet",
                       agent_info => [#'MIP6-Agent-Info'{'MIP-Home-Agent-Address' = [{10,0,0,2}]}]},
        Data = (pgw_update_pending_data())#ue_fsm_data{s6b_sessions = #{"s6b;2" => internet_session()},
                                                       s6b_pending = {"s6b;2", NewSession}},
        From = {self(), make_ref()},
        SwxDiaRC = #epdg_dia_rc{vendor_id = undefined, result_code = 5012},
        {next_state, state_authenticated, Data1, _} =
                state_authenticated_wait_swx_saa({call, From}, {rx_swx_saa, {error, 13, SwxDiaRC}}, Data),
        ?assertEqual(#{"s6b;2" => internet_session()}, Data1#ue_fsm_data.s6b_sessions),
        ?assertEqual(undefined, Data1#ue_fsm_data.s6b_pending),
        ?assertMatch(#epdg_dia_rc{result_code = 5012}, expect_s6b_aaa()).

aar_forwards_vni_and_context_identifier_in_pgw_update_test() ->
        with_fake_swx(fun() ->
                Data = (authenticated_data())#ue_fsm_data{
                         s6b_authz = #{non_3gpp_user_data => n3ua([ims_config([]), internet_config([])])}},
                From = {self(), make_ref()},
                AgentInfo = [#'MIP6-Agent-Info'{'MIP-Home-Agent-Address' = [{10,0,0,1}]}],
                Ev = {rx_s6b_aar, "s6b;2", "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org",
                      "internet", AgentInfo, [<<"mnc435.mcc311.3gppnetwork.org">>], [], undefined},
                {next_state, state_authenticated_wait_swx_saa, Data1, _} =
                        state_authenticated({call, From}, Ev, Data),
                ?assertEqual({sar, {"311435300070580", 13, "internet", AgentInfo,
                                    #{visited_network_identifier => [<<"mnc435.mcc311.3gppnetwork.org">>],
                                      context_identifier => [2]}}},
                             expect_swx_call()),
                {"s6b;2", Session} = Data1#ue_fsm_data.s6b_pending,
                ?assertEqual([<<"mnc435.mcc311.3gppnetwork.org">>], maps:get(vni, Session))
        end).

context_identifier_only_for_the_apns_own_configuration_test() ->
        Wildcard = (ims_config([]))#'APN-Configuration'{'Service-Selection' = "*", 'Context-Identifier' = 9},
        N3UA = n3ua([ims_config([]), Wildcard]),
        ?assertEqual([1], context_identifier_for("ims", N3UA)),
        ?assertEqual([], context_identifier_for("internet", N3UA)),
        ?assertEqual([], context_identifier_for("ims", [])).

s6b_str_for_unknown_session_is_rejected_test() ->
        Data = authenticated_data(),
        From = {self(), make_ref()},
        ?assertEqual({keep_state, Data, [{reply, From, {error, #epdg_dia_rc{result_code = 5002}}}]},
                     state_authenticated({call, From}, {rx_s6b_str, "s6b;unknown"}, Data)).

s6b_str_in_state_new_releases_known_session_test() ->
        Data = two_s6b_sessions_data(),
        From = {self(), make_ref()},
        {keep_state, Data1, [{reply, From, {ok, #epdg_dia_rc{result_code = 2001}}}]} =
                state_new({call, From}, {rx_s6b_str, "s6b;1"}, Data),
        ?assertEqual(#{"s6b;2" => internet_session()}, Data1#ue_fsm_data.s6b_sessions),
        ?assertEqual({keep_state, Data1, [{reply, From, {error, #epdg_dia_rc{result_code = 5002}}}]},
                     state_new({call, From}, {rx_s6b_str, "s6b;1"}, Data1)).

pgw_update_already_registered_redirects_pgw_test() ->
        Data = pgw_update_pending_data(),
        From = {self(), make_ref()},
        SwxDiaRC = #epdg_dia_rc{vendor_id = 10415, result_code = 5005,
                                aaa_server_name = <<"aaa2.localdomain">>},
        {next_state, state_authenticated, Data1, _} =
                state_authenticated_wait_swx_saa({call, From}, {rx_swx_saa, {error, 13, SwxDiaRC}}, Data),
        ?assertEqual(#{}, Data1#ue_fsm_data.s6b_sessions),
        ?assertMatch(#epdg_dia_rc{result_code = 3006, aaa_server_name = <<"aaa2.localdomain">>},
                     expect_s6b_aaa()).

maa_failure_is_answered_with_base_result_code_test() ->
        Data = #ue_fsm_data{imsi = "311435300070580", access_if = swm},
        %% DIAMETER_ERROR_USER_UNKNOWN must not reach the DEA as 5001 (AVP_UNSUPPORTED)
        ?assertEqual({error, #epdg_dia_rc{result_code = 5003}},
                     access_auth_response_result(Data, {error, #epdg_dia_rc{vendor_id = 10415,
                                                                            result_code = 5001}})),
        ?assertEqual({error, #epdg_dia_rc{result_code = 5012}},
                     access_auth_response_result(Data, {error, #epdg_dia_rc{result_code = 5012}})),
        ?assertEqual({error, #epdg_dia_rc{result_code = 3006, aaa_server_name = <<"aaa2.localdomain">>}},
                     access_auth_response_result(Data, {error, #epdg_dia_rc{vendor_id = 10415,
                                                                            result_code = 5005,
                                                                            aaa_server_name = <<"aaa2.localdomain">>}})).

saa_no_non_3gpp_subscription_rejects_access_authorization_test() ->
        with_fake_swm(fun() ->
                Data = #ue_fsm_data{imsi = "311435300070580", apn = "ims", access_if = swm,
                                    access_auth_keying_material = #{eap_msk => <<1:512>>}},
                From = {self(), make_ref()},
                SwxDiaRC = #epdg_dia_rc{vendor_id = 10415, result_code = 5450},
                {next_state, state_new, Data1, [{reply, From, ok}]} =
                        state_wait_swx_saa({call, From}, {rx_swx_saa, {error, 1, SwxDiaRC}}, Data),
                ?assertEqual({dea_auth_resp, "311435300070580", {error, #epdg_dia_rc{result_code = 5003}}},
                             expect_swm_call()),
                ?assertEqual(#{}, Data1#ue_fsm_data.access_auth_keying_material)
        end).

failed_deregistration_sta_carries_base_result_code_test() ->
        with_fake_swm(fun() ->
                Data = (authenticated_data())#ue_fsm_data{s6b_sessions = #{}, swm_sessions = #{},
                                                          str_pending = {swm, "epdg;1"}},
                From = {self(), make_ref()},
                %% even with the AAA on record: a session termination is not redirected
                SwxDiaRC = #epdg_dia_rc{vendor_id = 10415, result_code = 5005,
                                        aaa_server_name = <<"aaa2.localdomain">>},
                {next_state, state_new, _, _} =
                        state_authenticated_wait_swx_saa({call, From}, {rx_swx_saa, {error, 5, SwxDiaRC}}, Data),
                ?assertEqual({sta, "311435300070580", "epdg;1", #epdg_dia_rc{result_code = 5003}}, expect_swm_call())
        end).

failed_deregistration_s6b_sta_carries_base_result_code_test() ->
        Data = (authenticated_data())#ue_fsm_data{s6b_sessions = #{}, swm_sessions = #{},
                                                  s6b_resp_pid = self()},
        From = {self(), make_ref()},
        SwxDiaRC = #epdg_dia_rc{vendor_id = 10415, result_code = 5003},
        {next_state, state_new, _, _} =
                state_authenticated_wait_swx_saa({call, From}, {rx_swx_saa, {error, 5, SwxDiaRC}}, Data),
        receive
        {sta, DiaRC} -> ?assertEqual(#epdg_dia_rc{result_code = 5003}, DiaRC)
        after 1000 -> ?assert(false)
        end.

ppr_user_data() ->
        [#'Non-3GPP-User-Data'{'APN-Configuration' = [
             #'APN-Configuration'{'Context-Identifier' = 1,
                                  'PDN-Type' = 0,
                                  'Service-Selection' = "ims",
                                  'MIP6-Agent-Info' = pgw_agent_info()}]}].

ppr_with_apn_configuration_replaces_stored_profile_test() ->
        Data = #ue_fsm_data{imsi = "311435300070580",
                            s6b_authz = #{non_3gpp_user_data => non_3gpp_user_data(),
                                          an_trusted => [0]}},
        From = {self(), make_ref()},
        {keep_state, Data1, [{reply, From, ok}]} =
                state_new({call, From}, {rx_swx_ppr, ppr_user_data()}, Data),
        ?assertEqual(ppr_user_data(), maps:get(non_3gpp_user_data, Data1#ue_fsm_data.s6b_authz)),
        %% other authorization data is not part of the HSS profile
        ?assertEqual([0], maps:get(an_trusted, Data1#ue_fsm_data.s6b_authz)),
        {keep_state, Data2} = state_new(internal, {rx_swx_ppr, ppr_user_data()}, Data),
        ?assertEqual(ppr_user_data(), maps:get(non_3gpp_user_data, Data2#ue_fsm_data.s6b_authz)).

ppr_without_apn_configuration_keeps_stored_profile_test() ->
        Data = #ue_fsm_data{imsi = "311435300070580",
                            s6b_authz = #{non_3gpp_user_data => non_3gpp_user_data()}},
        lists:foreach(
          fun(N3UAopt) ->
                  ?assertEqual(Data, store_ppr_user_data(N3UAopt, Data))
          end,
          [[], [#'Non-3GPP-User-Data'{}], [#'Non-3GPP-User-Data'{'Session-Timeout' = [3600]}]]).

%% PPR re-authorization: SWm RAR via aaa_diameter_swm, S6b RAR via aaa_diameter_s6b.
with_fake_reauth_servers(Fun) ->
        with_fake_swm(fun() -> with_fake_server(aaa_diameter_s6b, s6b_call, Fun) end).

expect_s6b_call() ->
        receive
        {s6b_call, Req} -> Req
        after 200 -> no_s6b_call
        end.

ppr_data(N3UA) ->
        (authenticated_data())#ue_fsm_data{apn = "ims",
                                           nai = "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org",
                                           s6b_authz = #{non_3gpp_user_data => N3UA}}.

ims_config(AgentInfo) ->
        #'APN-Configuration'{'Context-Identifier' = 1, 'PDN-Type' = 0,
                             'Service-Selection' = "ims", 'MIP6-Agent-Info' = AgentInfo}.

internet_config(Ambr) ->
        #'APN-Configuration'{'Context-Identifier' = 2, 'PDN-Type' = 0,
                             'Service-Selection' = "internet", 'AMBR' = Ambr}.

n3ua(ApnConfigs) -> n3ua(ApnConfigs, []).
n3ua(ApnConfigs, TraceInfo) ->
        [#'Non-3GPP-User-Data'{'APN-Configuration' = ApnConfigs, 'Trace-Info' = TraceInfo}].

ppr_reauth(OldN3UA, PprN3UA) ->
        ppr_reauth(ppr_data(OldN3UA), OldN3UA, PprN3UA).
ppr_reauth(Data, _OldN3UA, PprN3UA) ->
        with_fake_reauth_servers(fun() ->
                From = {self(), make_ref()},
                {keep_state, _, [{reply, From, ok}]} =
                        state_authenticated({call, From}, {rx_swx_ppr, PprN3UA}, Data),
                {expect_swm_call(), expect_s6b_call()}
        end).

ppr_changing_active_apn_reauthorizes_access_only_test() ->
        %% e.g. the HSS learnt the ims PGW from an S6a NOR
        ?assertEqual({{rar, <<"epdg;1">>, "311435300070580@nai.epc.example", epdg()}, no_s6b_call},
                     ppr_reauth(n3ua([ims_config([])]), n3ua([ims_config(pgw_agent_info())]))),
        %% e.g. the PGW identity was deleted on the HSS (OAM)
        ?assertEqual({{rar, <<"epdg;1">>, "311435300070580@nai.epc.example", epdg()}, no_s6b_call},
                     ppr_reauth(n3ua([ims_config(pgw_agent_info())]), n3ua([ims_config([])]))).

ppr_with_unchanged_profile_does_not_reauthorize_test() ->
        N3UA = n3ua([ims_config(pgw_agent_info())]),
        ?assertEqual({no_swm_call, no_s6b_call}, ppr_reauth(N3UA, N3UA)).

ppr_changing_inactive_apn_does_not_reauthorize_test() ->
        Old = n3ua([ims_config([]), internet_config([])]),
        New = n3ua([ims_config([]), internet_config([#'AMBR'{'Max-Requested-Bandwidth-UL' = 1,
                                                            'Max-Requested-Bandwidth-DL' = 2}])]),
        ?assertEqual({no_swm_call, no_s6b_call}, ppr_reauth(Old, New)).

ppr_changing_s6b_session_apn_reauthorizes_no_other_session_test() ->
        %% internet is used by an S6b session, not as the access APN
        Old = n3ua([ims_config([]), internet_config([])]),
        New = n3ua([ims_config([]), internet_config([#'AMBR'{'Max-Requested-Bandwidth-UL' = 1,
                                                            'Max-Requested-Bandwidth-DL' = 2}])]),
        Data = (ppr_data(Old))#ue_fsm_data{s6b_sessions = #{"s6b;2" => internet_session()}},
        %% no access session of that APN
        ?assertEqual({no_swm_call, no_s6b_call}, ppr_reauth(Data, Old, New)).

ppr_changing_trace_data_reauthorizes_pgw_sessions_test() ->
        Old = n3ua([ims_config([])]),
        New = n3ua([ims_config([])], [trace_info]),
        ?assertEqual({no_swm_call, {rar, "s6b;1", "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org", undefined}},
                     ppr_reauth(Old, New)).

ppr_changing_wildcard_apn_config_reauthorizes_access_test() ->
        Wildcard = fun(AgentInfo) -> (ims_config(AgentInfo))#'APN-Configuration'{'Service-Selection' = "*"} end,
        ?assertEqual({{rar, <<"epdg;1">>, "311435300070580@nai.epc.example", epdg()}, no_s6b_call},
                     ppr_reauth(n3ua([Wildcard([])]), n3ua([Wildcard(pgw_agent_info())]))).

%% AAA-7: the APN-Configuration from the HSS reaches the DEA unchanged, with
%% the PGW identity (MIP6-Agent-Info) and PDN-GW-Allocation-Type.
hss_ims_config_with_pgw() ->
        Host = #'MIP-Home-Agent-Host'{'Destination-Realm' = "epc.mnc435.mcc311.3gppnetwork.org",
                                      'Destination-Host' = "pgw1.epc.mnc435.mcc311.3gppnetwork.org"},
        #'APN-Configuration'{'Context-Identifier' = 1,
                             'PDN-Type' = 0,
                             'Service-Selection' = "ims",
                             'PDN-GW-Allocation-Type' = [1], %% DYNAMIC
                             'MIP6-Agent-Info' = [#'MIP6-Agent-Info'{'MIP-Home-Agent-Address' = [{10,0,0,1}],
                                                                     'MIP-Home-Agent-Host' = [Host]}],
                             'AMBR' = [#'AMBR'{'Max-Requested-Bandwidth-UL' = 1000000,
                                               'Max-Requested-Bandwidth-DL' = 2000000}]}.

dea_authorization_carries_hss_mip6_agent_info_test() ->
        Data = #ue_fsm_data{imsi = "311435300070580", apn = "ims", access_if = swm,
                            access_auth_keying_material = #{eap_msk => <<1:512>>}},
        Config = hss_ims_config_with_pgw(),
        Internet = #'APN-Configuration'{'Context-Identifier' = 2, 'PDN-Type' = 0,
                                        'Service-Selection' = "internet"},
        N3UA = [#'Non-3GPP-User-Data'{'APN-Configuration' = [Internet, Config]}],
        {ok, Authz} = swm_success_with_authz(Data, #{non_3gpp_user_data => N3UA}),
        ?assertEqual([Config], maps:get(apn_configuration, Authz)).

ppr_trace_change_sends_one_rar_per_s6b_session_test() ->
        Old = n3ua([ims_config([])]),
        New = n3ua([ims_config([])], [trace_info]),
        Data = (ppr_data(Old))#ue_fsm_data{s6b_sessions = #{"s6b;1" => ims_session(),
                                                            "s6b;2" => internet_session()}},
        with_fake_reauth_servers(fun() ->
                From = {self(), make_ref()},
                {keep_state, _, _} = state_authenticated({call, From}, {rx_swx_ppr, New}, Data),
                Rars = lists:sort([expect_s6b_call(), expect_s6b_call()]),
                NAI = "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org",
                ?assertEqual([{rar, "s6b;1", NAI, undefined}, {rar, "s6b;2", NAI, undefined}], Rars),
                ?assertEqual(no_s6b_call, expect_s6b_call())
        end).

network_dereg_sends_one_asr_per_s6b_session_and_waits_for_all_asas_test() ->
        with_fake_server(aaa_diameter_s6b, s6b_call, fun() ->
                NAI = "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org",
                Data = (authenticated_data())#ue_fsm_data{nai = NAI,
                                                          s6b_sessions = #{"s6b;1" => ims_session(),
                                                                           "s6b;2" => internet_session()}},
                {keep_state, Data, {state_timeout, ?TIMEOUT_VAL_WAIT_S6b_ANSWER, s6b_asa_timeout}} =
                        state_dereg_net_initiated_wait_s6b_asa(enter, state_authenticated, Data),
                ?assertEqual([{asr, "s6b;1", NAI, undefined}, {asr, "s6b;2", NAI, undefined}],
                             lists:sort([expect_s6b_call(), expect_s6b_call()])),
                From = {self(), make_ref()},
                {keep_state, Data1, [{reply, From, ok}]} =
                        state_dereg_net_initiated_wait_s6b_asa({call, From}, {rx_s6b_asa, "s6b;1", ok}, Data),
                ?assertEqual(#{"s6b;2" => internet_session()}, Data1#ue_fsm_data.s6b_sessions),
                {next_state, state_dereg_net_initiated_wait_swm_asa, Data2, [{reply, From, ok}]} =
                        state_dereg_net_initiated_wait_s6b_asa({call, From}, {rx_s6b_asa, "s6b;2", ok}, Data1),
                ?assertEqual(#{}, Data2#ue_fsm_data.s6b_sessions)
        end).

s6b_session_keeps_its_pgw_for_rar_and_asr_test() ->
        NAI = "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org",
        Pgw = #{origin_host => <<"pgw1.epc">>, origin_realm => <<"epc">>, peer => <<"dra.epc">>},
        %% AAR without MIP6-Agent-Info: the session is authorized locally, keeping the PGW
        Data0 = (ppr_data(n3ua([ims_config([])])))#ue_fsm_data{s6b_sessions = #{}, nai = NAI},
        From = {self(), make_ref()},
        {keep_state, Data1, _} =
                state_authenticated({call, From}, {rx_s6b_aar, "s6b;7", NAI, "ims", [], [], [], Pgw}, Data0),
        ?assertMatch(#{pgw := Pgw}, maps:get("s6b;7", Data1#ue_fsm_data.s6b_sessions)),
        receive {aaa, _} -> ok after 1000 -> ?assert(false) end,
        with_fake_reauth_servers(fun() ->
                {keep_state, _, _} = state_authenticated({call, From},
                                                         {rx_swx_ppr, n3ua([ims_config([])], [trace_info])}, Data1),
                ?assertEqual({rar, "s6b;7", NAI, Pgw}, expect_s6b_call())
        end),
        with_fake_server(aaa_diameter_s6b, s6b_call, fun() ->
                {keep_state, _, _} = state_dereg_net_initiated_wait_s6b_asa(enter, state_authenticated, Data1),
                ?assertEqual({asr, "s6b;7", NAI, Pgw}, expect_s6b_call())
        end).

network_dereg_without_s6b_session_goes_on_at_once_test() ->
        with_fake_server(aaa_diameter_s6b, s6b_call, fun() ->
                Data = (authenticated_data())#ue_fsm_data{s6b_sessions = #{}},
                ?assertEqual({keep_state, Data, {state_timeout, 0, s6b_asa_timeout}},
                             state_dereg_net_initiated_wait_s6b_asa(enter, state_authenticated, Data)),
                ?assertEqual(no_s6b_call, expect_s6b_call())
        end).

%% APN matching is the same as in the S6b AAA (conv:same_apn/2).
dea_apn_profile_matches_apn_without_case_test() ->
        {ok, Config, _} = select_apn_profile("IMS", n3ua([internet_config([#'AMBR'{'Max-Requested-Bandwidth-UL' = 1,
                                                                                   'Max-Requested-Bandwidth-DL' = 2}]),
                                                         hss_ims_config_with_pgw()])),
        ?assertEqual(hss_ims_config_with_pgw(), Config).

context_identifier_matches_apn_with_operator_identifier_test() ->
        ?assertEqual([1], context_identifier_for("ims.mnc435.mcc311.gprs", n3ua([ims_config([])]))).

ppr_change_detection_matches_session_apn_without_case_test() ->
        %% the S6b session was set up for "IMS", the profile says "ims"
        Data = (ppr_data(n3ua([ims_config([])])))#ue_fsm_data{
                 apn = "other", s6b_sessions = #{"s6b;1" => #{apn => "IMS", agent_info => [], vni => []}}},
        ?assertEqual({{rar, <<"epdg;1">>, "311435300070580@nai.epc.example", epdg()}, no_s6b_call},
                     ppr_reauth(Data, n3ua([ims_config([])]), n3ua([ims_config(pgw_agent_info())]))).

postponed_access_str_without_access_session_is_unknown_session_test() ->
        Data = #ue_fsm_data{imsi = "311435300070580", access_if = swm},
        From = {self(), make_ref()},
        ?assertEqual({keep_state, Data, [{reply, From, {error, 5002}}]},
                     state_new({call, From}, {rx_access_session_termination, swm, "epdg;1"}, Data)).

%% SWm sessions (TS 29.273 7.1.2.3.2): an STR ends only the session it names.
swm_data(Sessions) ->
        (authenticated_data())#ue_fsm_data{s6b_sessions = #{}, swm_sessions = Sessions}.

swm_str(SessionId, Data) ->
        From = {self(), make_ref()},
        {From, state_authenticated({call, From}, {rx_access_session_termination, swm, SessionId}, Data)}.

swm_str_last_session_deregisters_once_test() ->
        with_fake_swx(fun() -> with_fake_swm(fun() ->
                Data = swm_data(#{<<"epdg;1">> => swm_session("ims")}),
                {From, {next_state, state_authenticated_wait_swx_saa, Data1, [{reply, From, ok}]}} =
                        swm_str("epdg;1", Data),
                ?assertMatch({sar, {"311435300070580", 5, _, [], #{}}}, expect_swx_call()),
                {next_state, state_new, Data2, _} =
                        state_authenticated_wait_swx_saa({call, From}, {rx_swx_saa, {ok, 5, #{}}}, Data1),
                ?assertMatch({sta, "311435300070580", "epdg;1", #epdg_dia_rc{result_code = 2001}},
                             expect_swm_call()),
                ?assertEqual(undefined, Data2#ue_fsm_data.str_pending),
                ?assertEqual(false, access_sess_active(Data2)),
                ?assertEqual(no_swx_call, expect_swx_call())
        end) end).

swm_str_unknown_session_changes_nothing_test() ->
        with_fake_swx(fun() ->
                Data = swm_data(#{<<"epdg;1">> => swm_session("ims")}),
                {From, Result} = swm_str("epdg;9", Data),
                ?assertEqual({keep_state, Data, [{reply, From, {error, 5002}}]}, Result),
                ?assertEqual({keep_state, Data, [{reply, From, {error, 5002}}]},
                             state_new({call, From}, {rx_access_session_termination, swm, "epdg;9"}, Data)),
                ?assertEqual(no_swx_call, expect_swx_call())
        end).

swm_str_of_old_session_keeps_new_session_same_apn_test() ->
        with_fake_swx(fun() ->
                Data = swm_data(#{<<"epdg;1">> => swm_session("ims"), <<"epdg;2">> => swm_session("ims")}),
                {From, {keep_state, Data1, [{reply, From, {ok, 2001}}]}} = swm_str("epdg;1", Data),
                ?assertEqual(#{<<"epdg;2">> => swm_session("ims")}, Data1#ue_fsm_data.swm_sessions),
                ?assertEqual(no_swx_call, expect_swx_call())
        end).

swm_str_two_apns_deregisters_after_the_last_test() ->
        with_fake_swx(fun() ->
                Data = swm_data(#{<<"epdg;1">> => swm_session("ims"), <<"epdg;2">> => swm_session("internet")}),
                %% Session-Id as a binary this time
                {From, {keep_state, Data1, [{reply, From, {ok, 2001}}]}} = swm_str(<<"epdg;2">>, Data),
                ?assertEqual(["ims"], active_apns(Data1)),
                ?assertEqual(no_swx_call, expect_swx_call()),
                {_, {next_state, state_authenticated_wait_swx_saa, _, _}} = swm_str("epdg;1", Data1),
                ?assertMatch({sar, {_, 5, _, _, _}}, expect_swx_call()),
                ?assertEqual(no_swx_call, expect_swx_call())
        end).

s6b_str_then_swm_str_deregisters_once_test() ->
        with_fake_swx(fun() ->
                From = {self(), make_ref()},
                {keep_state, Data1, _} =
                        state_authenticated({call, From}, {rx_s6b_str, "s6b;1"}, authenticated_data()),
                ?assertEqual(no_swx_call, expect_swx_call()),
                {_, {next_state, state_authenticated_wait_swx_saa, _, _}} = swm_str("epdg;1", Data1),
                ?assertMatch({sar, {_, 5, _, _, _}}, expect_swx_call())
        end).

swm_str_then_s6b_str_deregisters_once_test() ->
        with_fake_swx(fun() ->
                {From, {keep_state, Data1, [{reply, From, {ok, 2001}}]}} = swm_str("epdg;1", authenticated_data()),
                ?assertEqual(no_swx_call, expect_swx_call()),
                {next_state, state_authenticated_wait_swx_saa, _, _} =
                        state_authenticated({call, From}, {rx_s6b_str, "s6b;1"}, Data1),
                ?assertMatch({sar, {_, 5, _, _, _}}, expect_swx_call())
        end).

ended_swm_session_stays_ended_after_pgw_update_test() ->
        From = {self(), make_ref()},
        Data = (pgw_update_pending_data())#ue_fsm_data{swm_sessions = #{}},
        {next_state, state_authenticated, Data1, _} =
                state_authenticated_wait_swx_saa({call, From},
                                                 {rx_swx_saa, {ok, 13, #{non_3gpp_user_data => []}}}, Data),
        {keep_state, Data2} = state_authenticated(enter, state_authenticated_wait_swx_saa, Data1),
        ?assertEqual(false, access_sess_active(Data2)),
        #epdg_dia_rc{result_code = 2001} = expect_s6b_aaa().

%% An STR during a new login ends the old session, without a deregistration
%% that would make the HSS reject the login.
swm_str_during_new_login_test() ->
        with_fake_swx(fun() ->
                From = {self(), make_ref()},
                Data = swm_data(#{<<"epdg;1">> => swm_session("ims")}),
                {keep_state, Data1, [{reply, From, {ok, 2001}}]} =
                        state_new({call, From}, {rx_access_session_termination, swm, "epdg;1"}, Data),
                ?assertEqual(#{}, Data1#ue_fsm_data.swm_sessions),
                ?assertEqual(true, Data1#ue_fsm_data.dereg_due),
                ?assertEqual(no_swx_call, expect_swx_call()),
                %% another session is still active
                {keep_state, Data2, _} =
                        state_new({call, From}, {rx_access_session_termination, swm, "epdg;1"},
                                  authenticated_data()),
                ?assertEqual(false, Data2#ue_fsm_data.dereg_due),
                %% the S6b session goes last
                {keep_state, Data3, _} = state_new({call, From}, {rx_s6b_str, "s6b;1"}, Data2),
                ?assertEqual(true, Data3#ue_fsm_data.dereg_due),
                ?assertEqual(no_swx_call, expect_swx_call())
        end).

swm_login_data() ->
        (swm_data(#{<<"epdg;1">> => swm_session("ims")}))#ue_fsm_data{
          apn = "internet", access_session_id = "epdg;2", access_gateway_host = "epdg2.localdomain",
          access_auth_keying_material = #{eap_msk => <<1:512>>}}.

swm_login_adds_session_when_authorized_test() ->
        with_fake_swm(fun() ->
                From = {self(), make_ref()},
                {next_state, state_authenticated, Data1, _} =
                        state_wait_swx_saa({call, From},
                                           {rx_swx_saa, {ok, 1, #{non_3gpp_user_data => non_3gpp_user_data()}}},
                                           swm_login_data()),
                ?assertEqual(#{<<"epdg;1">> => swm_session("ims"),
                               <<"epdg;2">> => #{apn => "internet", nai => "311435300070580", epdg => "epdg2.localdomain"}},
                             Data1#ue_fsm_data.swm_sessions),
                ?assertMatch({dea_auth_resp, _, {ok, _}}, expect_swm_call())
        end).

failed_swm_login_keeps_other_session_and_adds_none_test() ->
        with_fake_swm(fun() ->
                From = {self(), make_ref()},
                Data = swm_login_data(),
                [begin
                        {next_state, state_authenticated, Data1, _} =
                                state_wait_swx_saa({call, From}, {rx_swx_saa, Result}, Data),
                        ?assertEqual(Data#ue_fsm_data.swm_sessions, Data1#ue_fsm_data.swm_sessions),
                        ?assertMatch({dea_auth_resp, _, {error, _}}, expect_swm_call())
                 end || Result <- [{error, 1, #epdg_dia_rc{vendor_id = 10415, result_code = 5450}},
                                   {ok, 1, #{non_3gpp_user_data => []}}]] %% APN not authorized
        end).

%% A login that has not completed does not touch the sessions.
swm_login_start_does_not_add_session_test() ->
        with_fake_swx(fun() ->
                From = {self(), make_ref()},
                Data = swm_data(#{<<"epdg;1">> => swm_session("ims")}),
                {next_state, state_wait_swx_maa, Data1, _} =
                        state_new({call, From}, access_auth_request_event(), Data),
                ?assertEqual(Data#ue_fsm_data.swm_sessions, Data1#ue_fsm_data.swm_sessions),
                ?assertMatch({mar, _}, expect_swx_call())
        end).

%% The STR is answered on its own side, whatever the latest login used.
str_answer_goes_to_the_side_of_the_str_test() ->
        From = {self(), make_ref()},
        with_fake_swx(fun() -> with_fake_swm(fun() ->
                Data = (swm_data(#{<<"epdg;1">> => swm_session("ims")}))#ue_fsm_data{access_if = sta},
                {_, {next_state, _, Data1, _}} = swm_str("epdg;1", Data),
                _ = state_authenticated_wait_swx_saa({call, From}, {rx_swx_saa, {ok, 5, #{}}}, Data1),
                ?assertMatch({sta, _, "epdg;1", #epdg_dia_rc{result_code = 2001}}, expect_swm_call()),
                ?assertMatch({sar, {_, 5, _, _, _}}, expect_swx_call())
        end) end).

sta_login_and_str_test() ->
        From = {self(), make_ref()},
        with_fake_swx(fun() -> with_fake_server(aaa_diameter_sta, sta_call, fun() ->
                Login = #ue_fsm_data{imsi = "311435300070580", access_if = sta, apn = "internet",
                                     access_session_id = "twag;1",
                                     access_auth_keying_material = #{eap_msk => <<1:512>>}},
                {next_state, state_authenticated, Data, _} =
                        state_wait_swx_saa({call, From}, {rx_swx_saa, {ok, 1, #{}}}, Login),
                receive {sta_call, {dea_auth_compl_resp, _, _}} -> ok after 1000 -> ?assert(false) end,
                ?assertEqual(true, access_sess_active(Data)),
                ?assertEqual(#{}, Data#ue_fsm_data.swm_sessions),
                %% the STa session is not ended by an SWm STR
                {From1, {keep_state, Data, [{reply, From1, {error, 5002}}]}} = swm_str("twag;1", Data),
                {next_state, state_authenticated_wait_swx_saa, Data1, [{reply, From, ok}]} =
                        state_authenticated({call, From}, {rx_access_session_termination, sta, "twag;1"}, Data),
                ?assertMatch({sar, {_, 5, _, _, _}}, expect_swx_call()),
                {next_state, state_new, Data2, _} =
                        state_authenticated_wait_swx_saa({call, From}, {rx_swx_saa, {ok, 5, #{}}}, Data1),
                ?assertEqual(false, access_sess_active(Data2)),
                receive {sta_call, {sta, "311435300070580", _}} -> ok after 1000 -> ?assert(false) end
        end) end).

%% HSS requests during a new login, with sessions that are already active.
rtr_during_login_tears_down_active_sessions_test() ->
        From = {self(), make_ref()},
        Active = [authenticated_data(),
                  swm_data(#{<<"epdg;1">> => swm_session("ims")}),    %% SWm only
                  two_s6b_sessions_data()],                           %% S6b only
        with_fake_swm(fun() ->
                [begin
                        ?assertEqual({next_state, state_dereg_net_initiated_wait_s6b_asa, Data, [{reply, From, ok}]},
                                     StateFun({call, From}, rx_swx_rtr, Data)),
                        ?assertEqual(Answer, expect_swm_call())
                 end || Data <- Active,
                        {StateFun, Answer} <-
                                [{fun state_new/3, no_swm_call},
                                 {fun state_wait_swx_maa/3, {dea_auth_resp, "311435300070580", {error, 5003}}},
                                 {fun state_wait_swx_saa/3, {dea_auth_compl_resp, "311435300070580", {error, 5003}}}]],
                %% the SWm login with EAP keys waits for dea_auth_resp
                Data1 = swm_login_data(),
                {next_state, state_dereg_net_initiated_wait_s6b_asa, _, _} =
                        state_wait_swx_saa({call, From}, rx_swx_rtr, Data1),
                ?assertEqual({dea_auth_resp, "311435300070580", {error, 5003}}, expect_swm_call())
        end).

rtr_during_login_without_active_session_stops_test() ->
        From = {self(), make_ref()},
        Data = #ue_fsm_data{imsi = "311435300070580", access_if = swm},
        [?assertEqual({stop_and_reply, normal, [{reply, From, ok}], Data},
                      StateFun({call, From}, rx_swx_rtr, Data))
         || StateFun <- [fun state_new/3, fun state_wait_swx_maa/3, fun state_wait_swx_saa/3]].

ppr_during_login_reauthorizes_active_sessions_test() ->
        From = {self(), make_ref()},
        Old = n3ua([ims_config([])]),
        Data = (ppr_data(Old))#ue_fsm_data{apn = "internet"}, %% APN of the new login
        with_fake_reauth_servers(fun() ->
                New = n3ua([ims_config(pgw_agent_info())], [trace_info]),
                {keep_state, Data1, [{reply, From, ok}]} = state_new({call, From}, {rx_swx_ppr, New}, Data),
                ?assertEqual(New, stored_user_data(Data1)),
                ?assertEqual({rar, <<"epdg;1">>, "311435300070580@nai.epc.example", epdg()}, expect_swm_call()),
                ?assertMatch({rar, "s6b;1", _, _}, expect_s6b_call()),
                %% deferred while the MAA was pending
                {keep_state, Data1} = state_new(internal, {rx_swx_ppr, New}, Data),
                ?assertEqual({rar, <<"epdg;1">>, "311435300070580@nai.epc.example", epdg()}, expect_swm_call()),
                ?assertMatch({rar, "s6b;1", _, _}, expect_s6b_call()),
                %% no active session: stored only
                Data2 = Data#ue_fsm_data{swm_sessions = #{}, s6b_sessions = #{}},
                {keep_state, Data3, [{reply, From, ok}]} = state_new({call, From}, {rx_swx_ppr, New}, Data2),
                ?assertEqual(New, stored_user_data(Data3)),
                ?assertEqual(no_swm_call, expect_swm_call()),
                ?assertEqual(no_s6b_call, expect_s6b_call())
        end).

reauth_answers_during_login_are_acknowledged_test() ->
        From = {self(), make_ref()},
        Data = authenticated_data(),
        [?assertEqual({keep_state, Data, [{reply, From, ok}]}, state_new({call, From}, Ev, Data))
         || Ev <- [{rx_access_reauth_answer, swm, <<"epdg;1">>, 2001}, {rx_s6b_raa, ok}, {rx_access_auth_request_cmd, swm}]],
        Data1 = #ue_fsm_data{imsi = "311435300070580"},
        ?assertEqual({keep_state, Data1, [{reply, From, {error, no_access_session}}]},
                     state_new({call, From}, {rx_access_auth_request_cmd, swm}, Data1)).

%% Deregistration when the last session ends during a login. Runs the real FSM:
%% one active SWm session, then a new login up to its EAP challenge.
login_fsm_test_() ->
        {foreach, fun() -> ok end, fun(_) -> ok end,
         [fun last_str_then_login_succeeds/0,
          fun last_str_then_challenge_rejected/0,
          fun last_str_then_login_abandoned/0,
          fun last_str_then_second_maa_fails/0,
          fun pgw_update_during_login_then_last_str/0,
          fun failed_login_keeps_live_session/0]}.

with_login_fsm(Fun) ->
        with_fake_swx(fun() -> with_fake_swm(fun() ->
                {ok, Pid} = gen_statem:start(?MODULE, "311435300070580", []),
                try
                        Session = swm_data(#{<<"epdg;1">> => swm_session("ims")}),
                        sys:replace_state(Pid, fun(_) -> {state_authenticated, Session} end),
                        ok = login_challenge(Pid),
                        {state_new, _} = sys:get_state(Pid),
                        Fun(Pid)
                after
                        exit(Pid, kill)
                end
        end) end).

login_challenge(Pid) ->
        ok = gen_statem:call(Pid, access_auth_request_event()),
        {mar, _} = expect_swx_call(),
        ok = ev_rx_swx_maa(Pid, {ok, [auth_tuple()]}),
        {dea_auth_resp, _, {ok, _}} = expect_swm_call(),
        ok.

challenge_response(Pid) ->
        gen_statem:call(Pid, {rx_access_auth_request, swm, s2b, "epdg.localdomain", "epdg;2",
                              "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org", "internet",
                              1, #{authorization => eap_aka_challenge_response_payload()}, []}).

last_str(Pid) ->
        ?assertEqual({ok, 2001}, ev_rx_access_session_termination(Pid, swm, "epdg;1")),
        ?assertEqual(no_swx_call, expect_swx_call()).

expect_one_dereg(Pid) ->
        ?assertMatch({sar, {"311435300070580", 5, _, [], #{}}}, expect_swx_call()),
        ?assertEqual(no_swx_call, expect_swx_call()),
        ok = ev_rx_swx_saa(Pid, {ok, 5, #{}}),
        {state_new, Data} = sys:get_state(Pid),
        ?assertEqual(false, Data#ue_fsm_data.dereg_due),
        ?assertEqual(no_swm_call, expect_swm_call()), %% nobody waits for an answer
        %% a new login works
        ok = login_challenge(Pid).

last_str_then_login_succeeds() ->
        with_login_fsm(fun(Pid) ->
                last_str(Pid),
                %% the challenge was answered correctly: waiting for the SAA
                sys:replace_state(Pid, fun({_, D}) ->
                        {state_wait_swx_saa, D#ue_fsm_data{access_session_id = "epdg;2", access_auth_tuple = undefined,
                                                            access_auth_keying_material = #{eap_msk => <<1:512>>}}}
                end),
                ok = ev_rx_swx_saa(Pid, {ok, 1, #{non_3gpp_user_data => non_3gpp_user_data()}}),
                {state_authenticated, Data} = sys:get_state(Pid),
                ?assertEqual([<<"epdg;2">>], maps:keys(Data#ue_fsm_data.swm_sessions)),
                ?assertEqual(false, Data#ue_fsm_data.dereg_due),
                ?assertMatch({dea_auth_resp, _, {ok, _}}, expect_swm_call()),
                ?assertEqual(no_swx_call, expect_swx_call()),
                %% and its own STR deregisters
                ok = ev_rx_access_session_termination(Pid, swm, "epdg;2"),
                ?assertMatch({sar, {_, 5, _, _, _}}, expect_swx_call())
        end).

last_str_then_challenge_rejected() ->
        with_login_fsm(fun(Pid) ->
                last_str(Pid),
                ok = challenge_response(Pid),
                ?assertMatch({dea_auth_resp, _, {error, 5003}}, expect_swm_call()),
                expect_one_dereg(Pid)
        end).

last_str_then_login_abandoned() ->
        with_login_fsm(fun(Pid) ->
                last_str(Pid),
                {state_new, Data} = sys:get_state(Pid),
                ?assertMatch({keep_state, _, {state_timeout, ?TIMEOUT_VAL_LOGIN_ABANDONED, login_abandoned}},
                             state_new(enter, state_wait_swx_maa, Data)),
                ?assertMatch({next_state, state_authenticated_wait_swx_saa, #ue_fsm_data{dereg_due = false}, []},
                             state_new(state_timeout, login_abandoned, Data)),
                ?assertMatch({sar, {_, 5, _, _, _}}, expect_swx_call())
        end).

last_str_then_second_maa_fails() ->
        with_login_fsm(fun(Pid) ->
                last_str(Pid),
                ok = gen_statem:call(Pid, access_auth_request_event()),
                {mar, _} = expect_swx_call(),
                ok = ev_rx_swx_maa(Pid, {error, #epdg_dia_rc{result_code = 5012}}),
                ?assertMatch({dea_auth_resp, _, {error, _}}, expect_swm_call()),
                expect_one_dereg(Pid)
        end).

%% An S6b AAR during the login must not make the login forgotten.
pgw_update_during_login_then_last_str() ->
        with_login_fsm(fun(Pid) ->
                ok = gen_statem:call(Pid, {rx_s6b_aar, "s6b;1", "311435300070580", "ims", pgw_agent_info(),
                                           [], [], undefined}),
                ?assertMatch({sar, {_, 13, _, _, _}}, expect_swx_call()),
                ok = ev_rx_swx_saa(Pid, {ok, 13, #{}}),
                #epdg_dia_rc{result_code = 2001} = expect_s6b_aaa(),
                {state_new, _} = sys:get_state(Pid),
                {ok, _} = ev_rx_s6b_str(Pid, "s6b;1"),
                last_str(Pid)
        end).

failed_login_keeps_live_session() ->
        with_login_fsm(fun(Pid) ->
                ok = challenge_response(Pid),
                ?assertMatch({dea_auth_resp, _, {error, 5003}}, expect_swm_call()),
                {state_authenticated, Data} = sys:get_state(Pid),
                ?assertEqual([<<"epdg;1">>], maps:keys(Data#ue_fsm_data.swm_sessions)),
                ?assertEqual(no_swx_call, expect_swx_call())
        end).

no_login_timer_without_session_test() ->
        Data = #ue_fsm_data{imsi = "311435300070580"},
        ?assertEqual({keep_state, Data}, state_new(enter, state_wait_swx_maa, Data)).

failed_sta_login_leaves_no_session_test() ->
        From = {self(), make_ref()},
        with_fake_server(aaa_diameter_sta, sta_call, fun() ->
                Data = #ue_fsm_data{imsi = "311435300070580", access_if = sta, apn = "internet"},
                {next_state, state_new, Data1, _} =
                        state_wait_swx_saa({call, From},
                                           {rx_swx_saa, {error, 1, #epdg_dia_rc{result_code = 5012}}}, Data),
                ?assertEqual(false, any_sess_active(Data1)),
                receive {sta_call, _} -> ok after 1000 -> ?assert(false) end
        end).

%% The UE ends the EAP exchange (Authentication-Reject, Client-Error).
auth_failure_keeps_live_session_test() ->
        with_login_fsm(fun(Pid) ->
                ok = ev_rx_access_auth_failure(Pid, "sess;1"),
                {state_authenticated, Data} = sys:get_state(Pid),
                ?assertEqual([<<"epdg;1">>], maps:keys(Data#ue_fsm_data.swm_sessions)),
                ?assertEqual(false, login_in_progress(Data)),
                ?assertEqual(no_swx_call, expect_swx_call()),
                %% again, with no login in progress
                ok = ev_rx_access_auth_failure(Pid, <<"sess;1">>),
                ?assertEqual({state_authenticated, Data}, sys:get_state(Pid))
        end).

auth_failure_of_another_session_keeps_login_test() ->
        with_login_fsm(fun(Pid) ->
                State = sys:get_state(Pid),
                ok = ev_rx_access_auth_failure(Pid, "other;1"),
                ?assertEqual(State, sys:get_state(Pid))
        end).

auth_failure_after_last_str_deregisters_test() ->
        with_login_fsm(fun(Pid) ->
                last_str(Pid),
                ok = ev_rx_access_auth_failure(Pid, <<"sess;1">>),
                expect_one_dereg(Pid)
        end).

auth_failure_without_session_stops_test() ->
        {ok, Pid} = gen_statem:start(?MODULE, "311435300070580", []),
        Ref = monitor(process, Pid),
        ok = ev_rx_access_auth_failure(Pid, "sess;1"),
        receive {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual(normal, Reason)
        after 1000 -> ?assert(false)
        end.

auth_failure_while_waiting_for_swx_is_ignored_test() ->
        From = {self(), make_ref()},
        Data = authenticated_data(),
        [?assertEqual({keep_state, Data, [{reply, From, ok}]},
                      StateFun({call, From}, {rx_access_auth_failure, "sess;1"}, Data))
         || StateFun <- [fun state_wait_swx_maa/3, fun state_wait_swx_saa/3,
                         fun state_authenticated_wait_swx_saa/3]].

%% The HSS accepted the login (SAA success) but its APN is not authorized.
rejected_after_registration(Data) ->
        From = {self(), make_ref()},
        Result = state_wait_swx_saa({call, From}, {rx_swx_saa, {ok, 1, #{non_3gpp_user_data => []}}}, Data),
        ?assertEqual({dea_auth_resp, "311435300070580", {error, 5003}}, expect_swm_call()),
        Result.

apn_rejected_after_registration_deregisters_test() ->
        with_fake_swx(fun() -> with_fake_swm(fun() ->
                Data = (swm_login_data())#ue_fsm_data{swm_sessions = #{}},
                {next_state, state_authenticated_wait_swx_saa, Data1, _} = rejected_after_registration(Data),
                ?assertMatch({sar, {"311435300070580", 5, _, [], #{}}}, expect_swx_call()),
                ?assertEqual(false, Data1#ue_fsm_data.dereg_due),
                From = {self(), make_ref()},
                {next_state, state_new, Data2, _} =
                        state_authenticated_wait_swx_saa({call, From}, {rx_swx_saa, {ok, 5, #{}}}, Data1),
                ?assertEqual(false, any_sess_active(Data2)),
                ?assertEqual(no_swm_call, expect_swm_call()),
                ?assertEqual(no_swx_call, expect_swx_call())
        end) end).

apn_rejected_after_registration_with_live_session_test() ->
        with_fake_swx(fun() -> with_fake_swm(fun() ->
                %% SWm session live, S6b session live
                [begin
                        {next_state, state_authenticated, Data1, _} = rejected_after_registration(Data),
                        ?assertEqual(false, Data1#ue_fsm_data.dereg_due),
                        ?assertEqual(no_swx_call, expect_swx_call())
                 end || Data <- [swm_login_data(),
                                 (swm_login_data())#ue_fsm_data{swm_sessions = #{},
                                                                s6b_sessions = #{"s6b;1" => ims_session()}}]]
        end) end).

%% The HSS itself rejected the login: nothing to deregister.
login_rejected_by_hss_does_not_deregister_test() ->
        with_fake_swx(fun() -> with_fake_swm(fun() ->
                From = {self(), make_ref()},
                Data = (swm_login_data())#ue_fsm_data{swm_sessions = #{}},
                {next_state, state_new, _, _} =
                        state_wait_swx_saa({call, From},
                                           {rx_swx_saa, {error, 1, #epdg_dia_rc{vendor_id = 10415, result_code = 5450}}},
                                           Data),
                ?assertMatch({dea_auth_resp, _, {error, _}}, expect_swm_call()),
                ?assertEqual(no_swx_call, expect_swx_call())
        end) end).

%% Failed deregistrations.
dereg_saa(Result, Data) ->
        From = {self(), make_ref()},
        {next_state, state_new, Data1, [{reply, From, ok}]} =
                state_authenticated_wait_swx_saa({call, From}, {rx_swx_saa, Result}, Data),
        Data1.

dereg_error(VendorId, RC) ->
        {error, 5, #epdg_dia_rc{vendor_id = VendorId, result_code = RC}}.

temporary_dereg_failure_is_retried_then_given_up_test() ->
        with_fake_swx(fun() -> with_fake_swm(fun() ->
                {_, {next_state, state_authenticated_wait_swx_saa, Data0, _}} =
                        swm_str("epdg;1", swm_data(#{<<"epdg;1">> => swm_session("ims")})),
                ?assertMatch({sar, {_, 5, _, _, _}}, expect_swx_call()),
                Data1 = dereg_saa(dereg_error(undefined, 5012), Data0),
                ?assertMatch({sta, _, "epdg;1", #epdg_dia_rc{result_code = 5012}}, expect_swm_call()),
                Last = lists:foldl(
                  fun(_, Data) ->
                        ?assertEqual(true, Data#ue_fsm_data.dereg_due),
                        ?assertMatch({keep_state, _, {state_timeout, _, login_abandoned}},
                                     state_new(enter, state_authenticated_wait_swx_saa, Data)),
                        {next_state, state_authenticated_wait_swx_saa, Sent, []} =
                                state_new(state_timeout, login_abandoned, Data),
                        ?assertMatch({sar, {_, 5, _, _, _}}, expect_swx_call()),
                        dereg_saa(dereg_error(undefined, 5012), Sent)
                  end, Data1, lists:seq(1, ?DEREG_MAX_RETRIES)),
                ?assertEqual(false, Last#ue_fsm_data.dereg_due),
                ?assertEqual({keep_state, Last}, state_new(enter, state_authenticated_wait_swx_saa, Last)),
                ?assertEqual(no_swm_call, expect_swm_call()) %% the STR was answered once
        end) end).

dereg_retry_success_test() ->
        Data = (swm_data(#{}))#ue_fsm_data{dereg_retries = 2},
        Data1 = dereg_saa({ok, 5, #{}}, Data),
        ?assertMatch(#ue_fsm_data{dereg_due = false, dereg_retries = 0}, Data1).

final_dereg_refusal_is_not_retried_test() ->
        [?assertMatch(#ue_fsm_data{dereg_due = false, dereg_retries = 0},
                      dereg_saa(dereg_error(Vendor, RC), swm_data(#{})))
         || {Vendor, RC} <- [{10415, 5005}, {10415, 5001}, {10415, 5012}, {undefined, 5003}]].

temporary_dereg_errors_test() ->
        [?assertMatch(#ue_fsm_data{dereg_due = true},
                      dereg_saa(dereg_error(Vendor, RC), swm_data(#{})))
         || {Vendor, RC} <- [{undefined, 5012}, {undefined, 3002}, {undefined, 3004},
                             {undefined, 4001}, {10415, 4181}]].

failed_dereg_of_s6b_str_is_retried_test() ->
        Data = (swm_data(#{}))#ue_fsm_data{s6b_resp_pid = self()},
        ?assertMatch(#ue_fsm_data{dereg_due = true, s6b_resp_pid = undefined},
                     dereg_saa(dereg_error(undefined, 5012), Data)),
        receive {sta, #epdg_dia_rc{result_code = 5012}} -> ok after 1000 -> ?assert(false) end.

%% No connection to the HSS: the SAR cannot be sent.
with_unconnected_swx(Fun) ->
        Fake = spawn(fun Loop() ->
                receive {'$gen_call', From, _} -> gen_server:reply(From, {error, no_connection}), Loop();
                        stop -> ok
                end
        end),
        true = register(aaa_diameter_swx, Fake),
        try Fun() after unregister(aaa_diameter_swx), Fake ! stop end.

dereg_not_sent_is_retried_test() ->
        with_unconnected_swx(fun() ->
                {From, Result} = swm_str("epdg;1", swm_data(#{<<"epdg;1">> => swm_session("ims")})),
                ?assertMatch({next_state, state_new, #ue_fsm_data{dereg_due = true, swm_sessions = S},
                              [{reply, From, {error, 5012}}]} when S =:= #{}, Result),
                S6bData = (two_s6b_sessions_data())#ue_fsm_data{s6b_sessions = #{"s6b;1" => ims_session()}},
                ?assertMatch({next_state, state_new, #ue_fsm_data{dereg_due = true, s6b_sessions = S},
                              [{reply, From, {error, 5012}}]} when S =:= #{},
                             state_authenticated({call, From}, {rx_s6b_str, "s6b;1"}, S6bData)),
                %% not sent at a retry either: the timer runs again, until given up
                Retry = (swm_data(#{}))#ue_fsm_data{dereg_due = true, dereg_retries = 1},
                ?assertMatch({next_state, state_new, #ue_fsm_data{dereg_due = true, dereg_retries = 2},
                              [{state_timeout, _, login_abandoned}]},
                             state_new(state_timeout, login_abandoned, Retry)),
                ?assertMatch({next_state, state_new, #ue_fsm_data{dereg_due = false}, []},
                             state_new(state_timeout, login_abandoned,
                                       Retry#ue_fsm_data{dereg_retries = ?DEREG_MAX_RETRIES}))
        end).

%% The real FSM: a login during the retries stops them if it succeeds.
login_stops_dereg_retries_test() ->
        with_login_fsm(fun(Pid) ->
                last_str(Pid),
                ok = challenge_response(Pid), %% rejected: deregistration
                ?assertMatch({dea_auth_resp, _, {error, 5003}}, expect_swm_call()),
                ?assertMatch({sar, {_, 5, _, _, _}}, expect_swx_call()),
                ok = ev_rx_swx_saa(Pid, dereg_error(undefined, 5012)),
                {state_new, #ue_fsm_data{dereg_due = true}} = sys:get_state(Pid),
                ok = login_challenge(Pid),
                {state_new, #ue_fsm_data{dereg_due = true}} = sys:get_state(Pid),
                sys:replace_state(Pid, fun({_, D}) ->
                        {state_wait_swx_saa, D#ue_fsm_data{access_session_id = "epdg;2", access_auth_tuple = undefined,
                                                            access_auth_keying_material = #{eap_msk => <<1:512>>}}}
                end),
                ok = ev_rx_swx_saa(Pid, {ok, 1, #{non_3gpp_user_data => non_3gpp_user_data()}}),
                ?assertMatch({dea_auth_resp, _, {ok, _}}, expect_swm_call()),
                {state_authenticated, #ue_fsm_data{dereg_due = false, dereg_retries = 0}} = sys:get_state(Pid),
                ?assertEqual(no_swx_call, expect_swx_call())
        end).

%% No key material in logs and crash reports.
secret() -> <<"SECRET-KEY-BYTES">>.

secret_data() ->
        Tuple = #epdg_auth_tuple{rand = secret(), autn = secret(), res = secret(), ik = secret(), ck = secret()},
        (authenticated_data())#ue_fsm_data{access_auth_tuple = Tuple,
                                            access_auth_keying_material = #{eap_msk => secret(), eap_emsk => secret()}}.

has_secret(Text) ->
        Bin = iolist_to_binary(Text),
        %% as text and as a list of bytes, however the lines are broken
        Bytes = lists:join(",", [integer_to_list(B) || <<B>> <= secret()]),
        binary:match(Bin, secret()) =/= nomatch orelse
                binary:match(re:replace(Bin, "\\s+", "", [global, {return, binary}]),
                             iolist_to_binary(Bytes)) =/= nomatch.

%% Formatted logger events during Fun.
captured_log(Fun) ->
        Test = self(),
        ok = logger:add_handler(?MODULE, ?MODULE, #{level => all, config => #{pid => Test}}),
        try Fun() after logger:remove_handler(?MODULE) end,
        Collect = fun Loop(Acc) ->
                receive {captured_log, Text} -> Loop([Text | Acc])
                after 200 -> Acc
                end
        end,
        iolist_to_binary(Collect([])).

log(Event, #{config := #{pid := Pid}}) ->
        Pid ! {captured_log, unicode:characters_to_binary(
                                logger_formatter:format(Event, #{single_line => false}))}.

crash(Event) ->
        captured_log(fun() ->
                {ok, Pid} = gen_statem:start(?MODULE, "311435300070580", []),
                sys:replace_state(Pid, fun(_) -> {state_new, secret_data()} end),
                Ref = monitor(process, Pid),
                %% more messages in the mailbox, with keys
                erlang:suspend_process(Pid),
                spawn(fun() -> catch gen_statem:call(Pid, Event) end),
                timer:sleep(50),
                Pid ! {unread, secret()},
                erlang:resume_process(Pid),
                receive {'DOWN', Ref, process, Pid, Reason} ->
                        ?assertEqual(false, has_secret(io_lib:format("~p", [Reason])))
                after 2000 -> ?assert(false)
                end
        end).

has_secret_finds_it_test() ->
        ?assertEqual(true, has_secret(io_lib:format("~p", [secret_data()]))),
        ?assertEqual(true, has_secret(io_lib:format("~w", [secret_data()]))).

crash_report_has_no_keys_test() ->
        %% no clause for this event: the arguments of state_new are in the report
        Log = crash({rx_swx_maa, {ok, [(secret_data())#ue_fsm_data.access_auth_tuple]}}),
        ?assertMatch({_, _}, binary:match(Log, <<"function_clause">>)),
        ?assertEqual(false, has_secret(Log)).

%% Keys that nothing marks as such.
crash_report_has_no_raw_bytes_test() ->
        Log = crash({rx_unknown, secret(), binary_to_list(secret())}),
        ?assertMatch({_, _}, binary:match(Log, <<"function_clause">>)),
        ?assertEqual(false, has_secret(Log)).

status_has_no_keys_test() ->
        {ok, Pid} = gen_statem:start(?MODULE, "311435300070580", []),
        sys:replace_state(Pid, fun(_) -> {state_new, secret_data()} end),
        Status = io_lib:format("~p", [sys:get_status(Pid)]),
        exit(Pid, kill),
        ?assertEqual(false, has_secret(Status)).

%% Every logging call that prints one of these has to go through aaa_log:safe/1.
source_logs_no_raw_terms_test() ->
        {ok, Src} = file:read_file(proplists:get_value(source, ?MODULE:module_info(compile))),
        [Code | _] = binary:split(Src, <<"-ifdef(TEST).\n\neap_response">>),
        {match, Calls} = re:run(Code, "lager:\\w+\\(.*?~n\",\\s*\\[(.*?)\\]\\)[,;.]?\\s*\n",
                                [global, dotall, {capture, [1], binary}]),
        ?assert(length(Calls) > 50),
        Raw = [C || [C] <- Calls,
                    re:run(C, "(?:^|[,\\s])(Data|Data1|Ev|Result|Reason|DiaRC)\\s*(?:,|$)") =/= nomatch],
        ?assertEqual([], Raw).

%% RAR and ASR of the SWm sessions, network initiated deregistration.
two_swm_sessions() ->
        Other = #{apn => "internet", nai => "311435300070580@other.example", epdg => undefined},
        swm_data(#{<<"epdg;1">> => swm_session("ims"), <<"epdg;2">> => Other}).

swm_calls() ->
        case expect_swm_call() of
        no_swm_call -> [];
        Call -> [Call | swm_calls()]
        end.

rar_only_for_the_session_whose_apn_changed_test() ->
        Old = n3ua([ims_config([])]),
        Data = (two_swm_sessions())#ue_fsm_data{s6b_authz = #{non_3gpp_user_data => Old}},
        with_fake_swm(fun() ->
                {keep_state, _, _} = state_authenticated({call, {self(), make_ref()}},
                                                         {rx_swx_ppr, n3ua([ims_config(pgw_agent_info())])}, Data),
                ?assertEqual([{rar, <<"epdg;1">>, "311435300070580@nai.epc.example", epdg()}], swm_calls())
        end).

rar_for_sta_session_test() ->
        Old = n3ua([ims_config([])]),
        %% access_if is the side of the latest login, not of the session
        Data = (swm_data(#{}))#ue_fsm_data{access_sess_active = true, apn = "ims",
                                           s6b_authz = #{non_3gpp_user_data => Old}},
        with_fake_swm(fun() -> with_fake_server(aaa_diameter_sta, sta_call, fun() ->
                {keep_state, _, _} = state_authenticated({call, {self(), make_ref()}},
                                                         {rx_swx_ppr, n3ua([ims_config(pgw_agent_info())])}, Data),
                ?assertEqual({rar, "311435300070580"}, receive {sta_call, Req} -> Req after 200 -> none end),
                ?assertEqual([], swm_calls())
        end) end).

session_keeps_the_login_identity_test() ->
        Login = fun(NAI) ->
                Data = #ue_fsm_data{imsi = "311435300070580", nai = NAI, apn = "ims", access_if = swm,
                                    access_session_id = "epdg;9", access_gateway_host = epdg()},
                maps:get(<<"epdg;9">>, (login_succeeded(Data))#ue_fsm_data.swm_sessions)
        end,
        ?assertEqual(#{apn => "ims", nai => "311435300070580@nai.epc.example", epdg => epdg()},
                     Login("0311435300070580@nai.epc.example")),
        ?assertMatch(#{nai := "311435300070580@nai.epc.example"}, Login(<<"0311435300070580@nai.epc.example">>)),
        ?assertMatch(#{nai := "311435300070580"}, Login("311435300070580")),
        ?assertMatch(#{nai := "311435300070580"}, Login(undefined)).

s6b_aar_keeps_the_login_nai_test() ->
        with_fake_swx(fun() ->
                Data = (authenticated_data())#ue_fsm_data{nai = "login@nai"},
                {next_state, _, Data1, _} =
                        state_authenticated({call, {self(), make_ref()}},
                                            {rx_s6b_aar, "s6b;2", s6b_nai(), "internet", pgw_agent_info(), [], [], undefined},
                                            Data),
                ?assertMatch({sar, _}, expect_swx_call()),
                ?assertEqual("login@nai", Data1#ue_fsm_data.nai),
                ?assertMatch({"s6b;2", #{nai := "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org"}},
                             Data1#ue_fsm_data.s6b_pending)
        end).

%% A process in the network initiated deregistration.
with_dereg_fsm(Data, Fun) ->
        with_fake_swx(fun() -> with_fake_swm(fun() ->
        with_fake_server(aaa_diameter_sta, sta_call, fun() -> with_fake_server(aaa_diameter_s6b, s6b_call, fun() ->
                {ok, Pid} = gen_statem:start(?MODULE, "311435300070580", []),
                Ref = monitor(process, Pid),
                try
                        sys:replace_state(Pid, fun(_) -> {state_authenticated, Data} end),
                        ok = ev_rx_swx_rtr(Pid),
                        Fun(Pid),
                        ?assertEqual(no_swx_call, expect_swx_call())
                after
                        exit(Pid, kill),
                        receive {'DOWN', Ref, process, Pid, _} -> ok end
                end
        end) end) end) end).

stopped(Pid) ->
        Ref = monitor(process, Pid),
        receive {'DOWN', Ref, process, Pid, _} -> true
        after 1000 -> demonitor(Ref, [flush]), false
        end.

net_dereg_waits_for_every_asa_test() ->
        with_dereg_fsm(two_swm_sessions(), fun(Pid) ->
                ?assertEqual([{asr, <<"epdg;1">>, "311435300070580@nai.epc.example", epdg()},
                              {asr, <<"epdg;2">>, "311435300070580@other.example", undefined}],
                             lists:sort(swm_calls())),
                ok = ev_rx_access_abort_session_answer(Pid, swm, <<"epdg;unknown">>),
                ok = ev_rx_access_abort_session_answer(Pid, swm, "epdg;2"),
                ok = ev_rx_access_abort_session_answer(Pid, swm, "epdg;2"),
                ?assertEqual(true, is_process_alive(Pid)),
                ok = ev_rx_access_abort_session_answer(Pid, swm, <<"epdg;1">>),
                ?assertEqual(true, stopped(Pid))
        end).

net_dereg_ends_without_asa_test() ->
        {keep_state, Data, {state_timeout, 10000, swm_asa_timeout}} =
                with_fake_swm(fun() ->
                        R = state_dereg_net_initiated_wait_swm_asa(enter, x, swm_data(#{<<"epdg;1">> => swm_session("ims")})),
                        [_] = swm_calls(),
                        R
                end),
        ?assertEqual({stop, normal}, state_dereg_net_initiated_wait_swm_asa(state_timeout, swm_asa_timeout, Data)).

net_dereg_of_sta_session_test() ->
        with_dereg_fsm((swm_data(#{}))#ue_fsm_data{access_sess_active = true}, fun(Pid) ->
                ?assertEqual({asr, "311435300070580"}, receive {sta_call, Req} -> Req after 500 -> none end),
                ?assertEqual([], swm_calls()),
                ok = ev_rx_access_abort_session_answer(Pid, sta, undefined),
                ?assertEqual(true, stopped(Pid))
        end).

net_dereg_without_access_session_test() ->
        Data = (two_s6b_sessions_data())#ue_fsm_data{swm_sessions = #{}, s6b_sessions = #{"s6b;1" => ims_session()}},
        with_dereg_fsm(Data, fun(Pid) ->
                ?assertMatch({asr, "s6b;1", _, _}, expect_s6b_call()),
                ok = ev_rx_s6b_asa(Pid, {"s6b;1", ok}),
                ?assertEqual(true, stopped(Pid)),
                ?assertEqual([], swm_calls())
        end).

net_dereg_answers_requests_test() ->
        Data = (two_swm_sessions())#ue_fsm_data{s6b_sessions = #{"s6b;1" => ims_session(), "s6b;2" => internet_session()}},
        with_dereg_fsm(Data, fun(Pid) ->
                %% waiting for the S6b ASAs
                ?assertEqual({error, 5002}, ev_rx_access_session_termination(Pid, swm, "epdg;unknown")),
                ?assertEqual({ok, 2001}, ev_rx_access_session_termination(Pid, swm, "epdg;2")),
                ?assertEqual({error, 5002}, ev_rx_access_session_termination(Pid, swm, "epdg;2")),
                ?assertEqual({error, 5002}, ev_rx_s6b_str(Pid, "s6b;unknown")),
                ?assertMatch({ok, #epdg_dia_rc{result_code = 2001}}, ev_rx_s6b_str(Pid, "s6b;1")),
                ?assertEqual({error, 5012}, gen_statem:call(Pid, access_auth_request_event())),
                ?assertEqual({error, dereg_in_progress}, gen_statem:call(Pid, s6b_aar_event())),
                ?assertEqual({error, dereg_in_progress}, ev_rx_swx_rtr(Pid)),
                ?assertEqual(ok, gen_statem:call(Pid, {rx_swx_ppr, []})),
                %% the last S6b session: on to the access sessions that are left
                ?assertMatch({ok, #epdg_dia_rc{result_code = 2001}}, ev_rx_s6b_str(Pid, "s6b;2")),
                ?assertMatch([{asr, <<"epdg;1">>, _, _}], swm_calls()),
                ?assertEqual({error, 5012}, gen_statem:call(Pid, access_auth_request_event())),
                ?assertEqual({error, 5002}, ev_rx_s6b_str(Pid, "s6b;2")),
                %% the STR of the last session ends the wait
                ?assertEqual({ok, 2001}, ev_rx_access_session_termination(Pid, swm, "epdg;1")),
                ?assertEqual(true, stopped(Pid))
        end).

-endif.
