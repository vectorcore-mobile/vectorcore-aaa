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


-module(aaa_diameter_swx_cb).

-include_lib("diameter/include/diameter.hrl").
-include_lib("diameter_3gpp_ts29_273_swx.hrl").
-include("conv.hrl").

%% diameter callbacks
-export([peer_up/3, peer_down/3, pick_peer/4, pick_peer/5, prepare_request/3, prepare_request/4,
         prepare_retransmit/3,  prepare_retransmit/4,
         handle_request/3,
         handle_answer/4, handle_answer/5, handle_error/4, handle_error/5]).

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
pick_peer([Peer | _], _, _SvcName, _State, _ExtraPars) ->
    {ok, Peer}.

%% prepare_request/3
prepare_request(Packet, SvcName, Peer) ->
    aaa_log:guard(fun() -> do_prepare_request(Packet, SvcName, Peer) end).

do_prepare_request(#diameter_packet{msg = [ T | Avps ]}, _, {_, Caps})
  when is_list(Avps) ->
    #diameter_caps{origin_host = {OH, DH}, origin_realm = {OR, DR}} = Caps,
    {send,
     [T,
      {'Origin-Host', OH},
      {'Origin-Realm', OR},
      {'Destination-Host', [DH]},
      {'Destination-Realm', DR}
      | Avps]}.
% TODO: is there a simple way to capture all the following requests?
prepare_request(Packet, SvcName, Peer, Extra) ->
    aaa_log:guard(fun() -> do_prepare_request(Packet, SvcName, Peer, Extra) end).

do_prepare_request(#diameter_packet{msg = Req}, _, {_, Caps}, _ExtraPars)
		when is_record(Req, 'MAR') ->
    #diameter_caps{origin_host = {OH, DH}, origin_realm = {OR, DR}} = Caps,
	Msg = Req#'MAR'{'Origin-Host' = OH,
               'Origin-Realm' = OR,
               'Destination-Host' = [DH],
               'Destination-Realm' = DR},
	{send, Msg};
%% prepare_request/4
do_prepare_request(#diameter_packet{msg = Req}, _, {_, Caps}, _ExtraPars)
		when is_record(Req, 'SAR') ->
    #diameter_caps{origin_host = {OH, DH}, origin_realm = {OR, DR}} = Caps,
	Msg = Req#'SAR'{'Origin-Host' = OH,
               'Origin-Realm' = OR,
               'Destination-Host' = [DH],
               'Destination-Realm' = DR},
    lager:debug("SWx prepare_request: ~p~n", [aaa_log:safe(Msg)]),
	{send, Msg}.

%% prepare_retransmit/3
prepare_retransmit(Packet, SvcName, Peer) ->
    prepare_request(Packet, SvcName, Peer).

%% prepare_retransmit/4
prepare_retransmit(Packet, SvcName, Peer, ExtraPars) ->
    prepare_request(Packet, SvcName, Peer, ExtraPars).

%% handle_request/3

%% 3GPP TS 29.273 8.2.2.2 HSS Initiated Update of User Profile Procedure
handle_request(Packet, SvcName, Peer) ->
    aaa_log:guard(fun() -> do_handle_request(Packet, SvcName, Peer) end).

do_handle_request(#diameter_packet{msg = Req, errors = []}, _SvcName, {_, Caps}) when is_record(Req, 'PPR') ->
    lager:info("SWx Rx PPR from ~p: ~p~n", [Caps, aaa_log:safe(Req)]),
    #diameter_caps{origin_host = {OH,_}, origin_realm = {OR,_}} = Caps,
    #'PPR'{'Session-Id' = SessionId,
           'Vendor-Specific-Application-Id' = VendorAppId,
           'Auth-Session-State' = AuthSessState,
           'User-Name' = Imsi,
           'Non-3GPP-User-Data' = N3UAopt} = Req,
    case aaa_ue_fsm:get_pid_by_imsi(Imsi) of
        Pid when is_pid(Pid) ->
            aaa_ue_fsm:ev_rx_swx_ppr(Pid, N3UAopt),
            Res = 2001, %% Success
            ERes = [];
        undefined ->
            Res = [],
            %% TS 29.229 6.2.2.1 DIAMETER_ERROR_USER_UNKNOWN
            ERes = #'Experimental-Result'{'Vendor-Id' = ?VENDOR_ID_3GPP,
                                          'Experimental-Result-Code' = 5001}
    end,
    Resp = #'PPA'{'Session-Id' = SessionId,
                  'Vendor-Specific-Application-Id' = VendorAppId,
                  'Result-Code' = Res,
                  'Experimental-Result' = ERes,
                  'Auth-Session-State' = AuthSessState,
                  'Origin-Host' = OH,
                  'Origin-Realm' = OR},
    lager:info("SWx Tx to ~p: ~p~n", [Caps, aaa_log:safe(Resp)]),
    {reply, Resp};

%% 3GPP TS 29.273 8.2.2.4 Network Initiated De-Registration by HSS Procedure
do_handle_request(#diameter_packet{msg = Req, errors = []}, _SvcName, {_, Caps}) when is_record(Req, 'RTR') ->
    lager:info("SWx Rx RTR from ~p: ~p~n", [Caps, aaa_log:safe(Req)]),
    #diameter_caps{origin_host = {OH,_}, origin_realm = {OR,_}} = Caps,
    #'RTR'{'Session-Id' = SessionId,
           'Vendor-Specific-Application-Id' = VendorAppId,
           'Auth-Session-State' = AuthSessState,
           'User-Name' = Imsi,
           'Deregistration-Reason' = DeregReason} = Req,
    case aaa_ue_fsm:get_pid_by_imsi(Imsi) of
        Pid when is_pid(Pid) ->
            case DeregReason of
                #'Deregistration-Reason'{'Reason-Code' = ?'REASON-CODE_PERMANENT_TERMINATION'} ->
                    case aaa_ue_fsm:ev_rx_swx_rtr(Pid) of
                        {error, dereg_in_progress} ->
                            Res = [],
                            %% TS 29.229 6.2.2.1 DIAMETER_ERROR_USER_UNKNOWN
                            ERes = #'Experimental-Result'{'Vendor-Id' = ?VENDOR_ID_3GPP,
                                                        'Experimental-Result-Code' = 5001};
                        {error, _} ->
                            aaa_ue_fsm:stop(Pid), % unknown error, make sure we tear down.
                            Res = [],
                            %% TS 29.229 6.2.2.1 DIAMETER_ERROR_USER_UNKNOWN
                            ERes = #'Experimental-Result'{'Vendor-Id' = ?VENDOR_ID_3GPP,
                                                        'Experimental-Result-Code' = 5001};
                        _ ->
                            Res = 2001, %% Success
                            ERes = []
                    end;
                _ ->
                    aaa_ue_fsm:stop(Pid),
                    Res = 2001, %% Success
                    ERes = []
            end;
        undefined ->
            Res = [],
            %% TS 29.229 6.2.2.1 DIAMETER_ERROR_USER_UNKNOWN
            ERes = #'Experimental-Result'{'Vendor-Id' = ?VENDOR_ID_3GPP,
                                          'Experimental-Result-Code' = 5001}
    end,
    Resp = #'RTA'{'Session-Id' = SessionId,
                  'Vendor-Specific-Application-Id' = VendorAppId,
                  'Result-Code' = Res,
                  'Experimental-Result' = ERes,
                  'Auth-Session-State' = AuthSessState,
                  'Origin-Host' = OH,
                  'Origin-Realm' = OR},
    lager:info("SWx Tx to ~p: ~p~n", [Caps, aaa_log:safe(Resp)]),
    {reply, Resp};

do_handle_request(Msg, _SvcName, Peer) ->
    lager:error("SWx Rx unexpected msg from ~p: ~p~n", [Peer, aaa_log:safe(Msg)]),
    erlang:error({unexpected, ?MODULE, ?LINE}).

%% handle_answer/4
handle_answer(Packet, Request, SvcName, Peer, ReqPid) ->
    aaa_log:guard(fun() -> do_handle_answer(Packet, Request, SvcName, Peer, ReqPid) end).

do_handle_answer(#diameter_packet{msg = Msg, errors = Errors}, _Request, _SvcName, Peer, ReqPid) when is_record(Msg, 'MAA')  ->
    lager:info("SWx Rx MAA ~p: ~p/ Errors ~p ~n", [Peer, aaa_log:safe(Msg), aaa_log:safe(Errors)]),
    #'MAA'{'Result-Code' = ResultCodeOpt,
           'Experimental-Result' = ExperimentalResultOpt,
           'User-Name' = UserName,
           '3GPP-AAA-Server-Name' = AAAServerNameOpt} = Msg,
    DiaRC = with_aaa_server_name('MAA', UserName,
                                 parse_epdg_dia_rc(ResultCodeOpt, ExperimentalResultOpt),
                                 AAAServerNameOpt),
    case conv:dia_rc_success(DiaRC) of
    ok ->
        #'MAA'{'SIP-Auth-Data-Item' = SipAuthTuples} = Msg,
        AuthTuples = lists:map(fun dia_sip2epdg_auth_tuple/1, SipAuthTuples),
        aaa_ue_fsm:ev_rx_swx_maa(ReqPid, {ok, AuthTuples});
    _ ->
        aaa_ue_fsm:ev_rx_swx_maa(ReqPid, {error, DiaRC})
    end,
    {ok, Msg};

do_handle_answer(#diameter_packet{msg = Msg, errors = Errors}, Request, _SvcName, Peer, ReqPid) when is_record(Msg, 'SAA')  ->
    lager:info("SWx Rx SAA ~p: ~p/ Errors ~p ~n", [Peer, aaa_log:safe(Msg), aaa_log:safe(Errors)]),
    % Recover fields from originating request:
    #'SAR'{'Server-Assignment-Type' = SAType} = Request,
    % Retrieve fields from answer:
    #'SAA'{'Result-Code' = ResultCodeOpt,
           'Experimental-Result' = ExperimentalResultOpt,
           'User-Name' = UserName,
           '3GPP-AAA-Server-Name' = AAAServerNameOpt} = Msg,
    DiaRC = with_aaa_server_name('SAA', UserName,
                                 parse_epdg_dia_rc(ResultCodeOpt, ExperimentalResultOpt),
                                 AAAServerNameOpt),
    case conv:dia_rc_success(DiaRC) of
    ok ->
        %% The PGW identities are in the APN-Configurations of the user data
        %% (per APN, MIP-Home-Agent-Address and/or -Host).
        #'SAA'{'Non-3GPP-User-Data' = N3UA} = Msg,
        aaa_ue_fsm:ev_rx_swx_saa(ReqPid, {ok, SAType, #{non_3gpp_user_data => N3UA}});
    _ ->
        aaa_ue_fsm:ev_rx_swx_saa(ReqPid, {error, SAType, DiaRC})
    end,
    {ok, Msg}.

handle_answer(Packet, Request, SvcName, Peer) ->
    aaa_log:guard(fun() -> do_handle_answer(Packet, Request, SvcName, Peer) end).

do_handle_answer(#diameter_packet{msg = Msg, errors = []}, _Request, _SvcName, Peer) ->
    lager:info("SWx Rx ~p: ~p~n", [Peer, aaa_log:safe(Msg)]),
    {ok, Msg};

do_handle_answer(#diameter_packet{msg = Msg, errors = Errors}, _Request, _SvcName, Peer) ->
    lager:info("SWx Rx ~p: ~p / Errors ~p ~n", [Peer, aaa_log:safe(Msg), aaa_log:safe(Errors)]),
    {error, Errors}.

%% handle_error/4
handle_error(Reason, Request, SvcName, Peer) ->
    aaa_log:guard(fun() -> do_handle_error(Reason, Request, SvcName, Peer) end).

do_handle_error(Reason, Request, _SvcName, _Peer) when is_list(Request) ->
    lager:error("SWx error: ~p~n", [aaa_log:safe(Reason)]),
    {error, Reason};
do_handle_error(Reason, _Request, _SvcName, _Peer) ->
    lager:error("SWx error: ~p~n", [aaa_log:safe(Reason)]),
    {error, Reason}.
%% handle_error/5
%% Called instead of handle_answer/5 when a MAR/SAR sent with diameter:call
%% (detach) gets no answer (timeout, failover, peer gone). The UE FSM that sent
%% it is waiting for the answer, so hand it a failure; otherwise it would wait
%% forever, with every request postponed behind it.
handle_error(Reason, Request, SvcName, Peer, ReqPid) ->
    aaa_log:guard(fun() -> do_handle_error(Reason, Request, SvcName, Peer, ReqPid) end).

do_handle_error(Reason, Request, _SvcName, _Peer, ReqPid) ->
    lager:error("SWx error: ~p, request ~p, ReqPid: ~p~n", [aaa_log:safe(Reason), request_name(Request), ReqPid]),
    notify_fsm_no_answer(request_msg(Request), ReqPid),
    {error, Reason}.

%% ------------------------------------------------------------------
%% Internal Function Definitions
%% ------------------------------------------------------------------

request_msg(#diameter_packet{msg = Msg}) -> Msg;
request_msg(Msg) -> Msg.

request_name(Request) ->
    case request_msg(Request) of
    Msg when is_tuple(Msg) -> element(1, Msg);
    Msg -> Msg
    end.

%% DIAMETER_UNABLE_TO_COMPLY: the HSS could not be reached, nothing more specific is known.
no_answer_dia_rc() ->
    #epdg_dia_rc{vendor_id = undefined, result_code = 5012}.

notify_fsm_no_answer(#'MAR'{}, ReqPid) when is_pid(ReqPid) ->
    aaa_ue_fsm:ev_rx_swx_maa(ReqPid, {error, no_answer_dia_rc()});
notify_fsm_no_answer(#'SAR'{'Server-Assignment-Type' = SAType}, ReqPid) when is_pid(ReqPid) ->
    aaa_ue_fsm:ev_rx_swx_saa(ReqPid, {error, SAType, no_answer_dia_rc()});
notify_fsm_no_answer(_Msg, _ReqPid) ->
    ok.

%% TS 29.273 8.1.2.1.2 / 8.1.2.2.2.2: when another AAA server is registered
%% for the user, the HSS answers DIAMETER_ERROR_IDENTITY_ALREADY_REGISTERED
%% with that AAA in 3GPP-AAA-Server-Name. Keep it so the access request can be
%% redirected there (7.1.2.1.1 SWm, 5.1.2.1.1 STa, 9.1.2.2.3 S6b).
with_aaa_server_name(_Cmd, _UserName, DiaRC, []) ->
    DiaRC;
with_aaa_server_name(Cmd, UserName, #epdg_dia_rc{result_code = RC} = DiaRC, [Name]) ->
    case conv:dia_rc_success(DiaRC) of
    ok ->
        DiaRC;
    _ ->
        lager:error("SWx ~p: HSS rejected user=~p result_code=~p: another AAA server is "
                    "registered for the user aaa_server_name=~p~n", [Cmd, UserName, RC, Name]),
        DiaRC#epdg_dia_rc{aaa_server_name = Name}
    end.

parse_epdg_dia_rc([], []) ->
    #epdg_dia_rc{vendor_id = undefined, result_code = 2001 };
parse_epdg_dia_rc([ResultCode], []) ->
    #epdg_dia_rc{vendor_id = undefined, result_code = ResultCode };
parse_epdg_dia_rc([], [ExpResultCode]) ->
    #'Experimental-Result'{'Vendor-Id' = VendorId, 'Experimental-Result-Code' = ERC} = ExpResultCode,
    #epdg_dia_rc{vendor_id = VendorId, result_code = ERC };
parse_epdg_dia_rc([ResultCode], [_ExpResultCode]) ->
    parse_epdg_dia_rc([ResultCode], []).

dia_sip2epdg_auth_tuple(#'SIP-Auth-Data-Item'{'SIP-Authenticate' = [Authenticate],
                                              'SIP-Authorization' = [Authorization],
                                              'Confidentiality-Key' = [CKey],
                                              'Integrity-Key' = [IKey]}) ->
    #epdg_auth_tuple{
        rand = list_to_binary(lists:sublist(Authenticate, 1, 16)),
        autn = list_to_binary(lists:sublist(Authenticate, 17, 16)),
        res = list_to_binary(Authorization),
        ik = list_to_binary(IKey),
        ck =list_to_binary(CKey)
    }.

