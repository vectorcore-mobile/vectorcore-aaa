% SWx: AAA side
%
% TS 29.273
%
% (C) 2023 by sysmocom - s.f.m.c. GmbH <info@sysmocom.de>
% Author: Alexander Couzens <lynxis@fe80.eu>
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


-module(aaa_diameter_swx).
-author('Alexander Couzens <lynxis@fe80.eu>').

-behaviour(gen_server).

-include_lib("diameter_3gpp_ts29_273_swx.hrl").
-include_lib("diameter/include/diameter_gen_base_rfc6733.hrl").
-include("gtp_utils.hrl").

%% API Function Exports
-export([start_link/0]).
-export([start/0, stop/0, terminate/2]).
%% gen_server Function Exports
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-export([code_change/3, format_status/1]).
-export([multimedia_auth_request/6, multimedia_auth_request/7]).
-export([server_assignment_request/4, server_assignment_request/5]).
-export([test/0, test/1]).
-ifdef(TEST).
-export([build_sar/6]).
-endif.

%% Diameter Application Definitions
-define(SERVER, ?MODULE).
-define(SVC_NAME, vectorcore_aaa_diameter).
-define(APP_ALIAS, ?MODULE).
-define(CALLBACK_MOD, aaa_diameter_swx_cb).
-define(DIAMETER_DICT_SWX, diameter_3gpp_ts29_273_swx).
-define(ENV_APP_NAME, vectorcore_aaa).
-define(ENV_DEFAULT_SESSION_ID, "epdg@localdomain").
-define(ENV_DEFAULT_ORIG_REALM, "localdomain").
-define(ENV_DEFAULT_ORIG_HOST, "epdg.localdomain").
-define(ENV_DEFAULT_VENDOR_ID, 0).
-define(ENV_DEFAULT_DIAMETER_PROTO, sctp).
-define(ENV_DEFAULT_DIAMETER_REMOTE_IP, "127.0.0.1").
-define(ENV_DEFAULT_DIAMETER_REMOTE_PORT, 3868).
-define(ENV_DEFAULT_DIAMETER_CONNECT_TIMER_MS, 30000).
-define(ENV_DEFAULT_DIAMETER_WATCHDOG_TIMER_MS, 30000).
-define(ENV_DEFAULT_DIAMETER_WATCHDOG_CFG, [{okay, 3}, {suspect, 1}]).
-define(ENV_DEFAULT_DIAMETER_TRANSMIT_TIMER_MS, 10000).

-define(VENDOR_ID_3GPP, 10415).
-define(VENDOR_ID_3GPP2, 5535).
-define(VENDOR_ID_ETSI, 13019).
-define(DIAMETER_APP_ID_SWX, ?DIAMETER_DICT_SWX:id()).
%% The service configuration. As in the server example, a client
%% supporting multiple Diameter applications may or may not want to
%% configure a common callback module on all applications.
-define(SERVICE,
        [{'Origin-Host', application:get_env(?ENV_APP_NAME, dia_swx_origin_host, ?ENV_DEFAULT_ORIG_HOST)},
         {'Origin-Realm', application:get_env(?ENV_APP_NAME, dia_swx_origin_realm, ?ENV_DEFAULT_ORIG_REALM)},
         {'Vendor-Id', application:get_env(?ENV_APP_NAME, dia_swx_vendor_id, ?ENV_DEFAULT_VENDOR_ID)},
         {'Vendor-Specific-Application-Id',
                [#'diameter_base_Vendor-Specific-Application-Id'{
                 'Vendor-Id'           = ?VENDOR_ID_3GPP,
                 'Auth-Application-Id' = [?DIAMETER_APP_ID_SWX]}]},
         {'Product-Name', "VectorCore AAA"},
         % TODO: check which we should annouce here as Supported-Vendor-Id
         {'Supported-Vendor-Id', [?VENDOR_ID_3GPP, ?VENDOR_ID_ETSI, ?VENDOR_ID_3GPP2]},
         { application,
          [{alias, ?APP_ALIAS},
           {dictionary, ?DIAMETER_DICT_SWX},
           {module, ?CALLBACK_MOD},
           {answer_errors, callback}]}]).

-record(swx_state, {
        tx_timeout :: non_neg_integer(),
        handlers,
        peers = #{}
}).

%% @doc starts gen_server implementation process
-spec start() -> ok | {error, term()}.
start() ->
    application:ensure_all_started(?MODULE),
    start_link().

%% @doc stops gen_server implementation process
-spec stop() -> ok.
stop() ->
    gen_server:cast(?SERVER, stop).

start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

init([]) ->
    %% No messages in crash reports: they carry key material.
    process_flag(sensitive, true),
    TxTimer = application:get_env(?ENV_APP_NAME, dia_swx_transmit_timer, ?ENV_DEFAULT_DIAMETER_TRANSMIT_TIMER_MS),
    {ok, #swx_state{tx_timeout = TxTimer}}.

test() ->
    test("001011234567890").

test(IMSI) ->
    multimedia_auth_request(IMSI, 1, 3, "EAP-AKA", 33, []).

multimedia_auth_request(IMSI, RAT, NumAuthItems, AuthScheme, PdpTypeNr, AuthorizationOpt) ->
    multimedia_auth_request(IMSI, RAT, NumAuthItems, AuthScheme, PdpTypeNr, AuthorizationOpt, []).

multimedia_auth_request(IMSI, RAT, NumAuthItems, AuthScheme, PdpTypeNr, AuthorizationOpt, AuthContextOpt) ->
    gen_server:call(?SERVER,
                          {mar, {IMSI, RAT, NumAuthItems, AuthScheme, PdpTypeNr, AuthorizationOpt,
                                 AuthContextOpt}}).
% APN is optional and should be []
server_assignment_request(IMSI, Type, APN, AgentInfoOpt) ->
    server_assignment_request(IMSI, Type, APN, AgentInfoOpt, #{}).

% Extra: optional AVPs for SAR PGW_UPDATE (TS 29.273 8.1.2.2.2.1):
%   visited_network_identifier => [VNI], context_identifier => [Id]
server_assignment_request(IMSI, Type, APN, AgentInfoOpt, Extra) ->
    gen_server:call(?SERVER,
                          {sar, {IMSI, Type, APN, AgentInfoOpt, Extra}}).

% AuthorizationOpt becomes SIP-Authorization: [] for a normal authentication,
% RAND || AUTS (30 bytes) for a re-synchronisation (TS 29.273 clause 8.2.2.1);
% see aaa_ue_fsm:swx_sip_authorization/2.

handle_call(Request, From, State) ->
    aaa_log:guard(fun() -> do_handle_call(Request, From, State) end).

do_handle_call({mar, {IMSI, RAT, NumAuthItems, AuthScheme, PdpTypeNr, AuthorizationOpt, AuthContextOpt}}, {Pid, _Tag} = _From, State) ->
    SessionId = diameter:session_id(application:get_env(?ENV_APP_NAME, origin_host, ?ENV_DEFAULT_ORIG_HOST)),
    % RFC 4005 6.11.1 Framed-IP-Address AVP:
    % "0xFFFFFFFE indicates that the NAS should select an address for the user
    % (e.g., assigned from a pool of addresses kept by the NAS)."
    Ipv4Dyn = <<16#FFFFFFFE:32>>,
    % 3GPP TS 29.229 6.3.54, RFC4005 6.11.6 2.3, RFC3162 2.3 allow empty prefix.
    % Set only the Reserved=0 byte and Prefix-Length=0
    IPv6Dyn = <<16#00:8,16#00:8>>,
    case PdpTypeNr of
    ?GTP_PDP_ADDR_TYPE_NR_IPv4 ->
        IPv4Opt = Ipv4Dyn,
        IPv6Opt = [];
    ?GTP_PDP_ADDR_TYPE_NR_IPv6 ->
        IPv4Opt = [],
        IPv6Opt = IPv6Dyn;
    ?GTP_PDP_ADDR_TYPE_NR_IPv4v6 ->
        IPv4Opt = Ipv4Dyn,
        IPv6Opt = IPv6Dyn;
    _ ->
        IPv4Opt = [],
        IPv6Opt = []
    end,
    lager:debug("Swx MAR: IMSI=~p AuthScheme=~p AuthContextOpt=~p IPv4Opt=~p IPv6Opt=~p~n",
                [IMSI, AuthScheme, AuthContextOpt, IPv4Opt, IPv6Opt]),
    MAR = #'MAR'{'Vendor-Specific-Application-Id' = #'Vendor-Specific-Application-Id'{
                    'Vendor-Id'           = ?VENDOR_ID_3GPP,
                    'Auth-Application-Id' = [?DIAMETER_APP_ID_SWX]},
                 'Session-Id' = SessionId,
                 'User-Name' = IMSI,
                 'Auth-Session-State' = 1,
                 'SIP-Auth-Data-Item' = #'SIP-Auth-Data-Item'{
                    'SIP-Authentication-Scheme' = [AuthScheme],
                    'SIP-Authorization' = AuthorizationOpt,
                    'SIP-Authentication-Context' = AuthContextOpt,
                    'Framed-IP-Address' = IPv4Opt,
                    'Framed-IPv6-Prefix' = IPv6Opt
                 },
                 'SIP-Number-Auth-Items' = NumAuthItems,
                 'RAT-Type' = RAT
                },
    lager:debug("Swx Tx MAR: ~p~n", [aaa_log:safe(MAR)]),
    Ret = diameter_call(MAR, Pid, State),
    case Ret of
        ok ->
            {reply, ok, State};
        {error, Err} ->
            lager:error("Error: ~w~n", [aaa_log:safe(Err)]),
            {reply, {error, Err}, State}
    end;

do_handle_call({sar, {IMSI, Type, APN, AgentInfoOpt, Extra}}, {Pid, _Tag} = _From, State) ->
    lager:debug("SWx Tx SAR Imsi=~p Type=~p APN=~p AgentInfoOpt=~p Extra=~p~n", [IMSI, Type, APN, AgentInfoOpt, Extra]),
    SessionId = diameter:session_id(application:get_env(?ENV_APP_NAME, origin_host, ?ENV_DEFAULT_ORIG_HOST)),
    SAR = build_sar(SessionId, IMSI, Type, APN, AgentInfoOpt, Extra),
    Ret = diameter_call(SAR, Pid, State),
    case Ret of
        ok ->
            {reply, ok, State};
        {error, Err} ->
            lager:error("Error: ~w~n", [aaa_log:safe(Err)]),
            {reply, {error, Err}, State}
    end.

%% @callback gen_server
handle_cast(Request, State) ->
    aaa_log:guard(fun() -> do_handle_cast(Request, State) end).

do_handle_cast(stop, State) ->
    {stop, normal, State};
do_handle_cast(_Req, State) ->
    {noreply, State}.

%% @callback gen_server
handle_info(Info, State) ->
    aaa_log:guard(fun() -> do_handle_info(Info, State) end).

do_handle_info(_Info, State) ->
    {noreply, State}.

%% @callback gen_server
code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%% @callback gen_server
%% Crash reports and sys:get_status/1.
format_status(Status) ->
    aaa_log:format_status(Status).

terminate(normal, _State) ->
    diameter:stop_service(?SVC_NAME),
    ok;
terminate(shutdown, _State) ->
    ok;
terminate({shutdown, _Reason}, _State) ->
    ok;
terminate(_Reason, _State) ->
    ok.

%% ------------------------------------------------------------------
%% Internal Function Definitions
%% ------------------------------------------------------------------

%% Service-Selection, MIP6-Agent-Info, Visited-Network-Identifier and
%% Context-Identifier are defined for SAR PGW_UPDATE only
%% (TS 29.273 8.1.2.2.2.1 Table /1); other types carry none of them.
build_sar(SessionId, IMSI, Type, APN, AgentInfoOpt, Extra) ->
    SAR = #'SAR'{'Vendor-Specific-Application-Id' = #'Vendor-Specific-Application-Id'{
                    'Vendor-Id'           = ?VENDOR_ID_3GPP,
                    'Auth-Application-Id' = [?DIAMETER_APP_ID_SWX]},
                 'Session-Id' = SessionId,
                 'User-Name' = IMSI,
                 'Auth-Session-State' = 1,
                 'Server-Assignment-Type' = Type},
    case Type of
    ?'SERVER-ASSIGNMENT-TYPE_PGW_UPDATE' ->
        SAR#'SAR'{'Service-Selection' = [APN],
                  'MIP6-Agent-Info' = AgentInfoOpt,
                  'Visited-Network-Identifier' = maps:get(visited_network_identifier, Extra, []),
                  'Context-Identifier' = maps:get(context_identifier, Extra, [])};
    _ ->
        SAR
    end.

diameter_call(Msg, Pid, State) ->
    diameter:call(?SVC_NAME, ?APP_ALIAS, Msg, [{extra, [Pid]},
                                               {timeout, State#swx_state.tx_timeout},
                                                detach]).
