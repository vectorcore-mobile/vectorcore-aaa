% S6b: AAA side
%
% 3GPP TS 29.273 section 9
%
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


-module(aaa_diameter_s6b).
-author('Pau Espin Pedrol <pespin@sysmocom.de>').

-behaviour(gen_server).

-include_lib("diameter/include/diameter_gen_base_rfc6733.hrl").
-include_lib("diameter_3gpp_ts29_273_s6b.hrl").

%% API Function Exports
-export([start_link/0]).
-export([start/0, stop/0, terminate/2]).
%% gen_server Function Exports
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, peer_down/3]).
-export([code_change/3]).
-export([tx_reauth_request/3, tx_as_request/3]).

-export([tx_aa_answer/2, tx_st_answer/2]).

%% Diameter Application Definitions
-define(SERVER, ?MODULE).
-define(SVC_NAME, vectorcore_aaa_diameter).
-define(APP_ALIAS, ?MODULE).
-define(CALLBACK_MOD, aaa_diameter_s6b_cb).
-define(DIAMETER_DICT_S6b, diameter_3gpp_ts29_273_s6b).
-define(ENV_APP_NAME, vectorcore_aaa).
-define(ENV_DEFAULT_SESSION_ID, "aaa@localdomain").
-define(ENV_DEFAULT_ORIG_REALM, "localdomain").
-define(ENV_DEFAULT_ORIG_HOST, "aaa.localdomain").
-define(ENV_DEFAULT_VENDOR_ID, 0).
-define(ENV_DEFAULT_DIAMETER_PROTO, sctp).
-define(ENV_DEFAULT_DIAMETER_REMOTE_IP, "127.0.0.10").
-define(ENV_DEFAULT_DIAMETER_REMOTE_PORT, 3868).
-define(ENV_DEFAULT_DIAMETER_CONNECT_TIMER_MS, 30000).
-define(ENV_DEFAULT_DIAMETER_WATCHDOG_TIMER_MS, 30000).
-define(ENV_DEFAULT_DIAMETER_WATCHDOG_CFG, [{okay, 3}, {suspect, 1}]).
-define(ENV_DEFAULT_DIAMETER_TRANSMIT_TIMER_MS, 10000).

-define(VENDOR_ID_3GPP, 10415).
-define(VENDOR_ID_3GPP2, 5535).
-define(VENDOR_ID_ETSI, 13019).
-define(DIAMETER_APP_ID_S6b, ?DIAMETER_DICT_S6b:id()).
%% The service configuration. As in the server example, a client
%% supporting multiple Diameter applications may or may not want to
%% configure a common callback module on all applications.
-define(SERVICE,
        [{'Origin-Host', application:get_env(?ENV_APP_NAME, dia_s6b_origin_host, ?ENV_DEFAULT_ORIG_HOST)},
         {'Origin-Realm', application:get_env(?ENV_APP_NAME, dia_s6b_origin_realm, ?ENV_DEFAULT_ORIG_REALM)},
         {'Vendor-Id', application:get_env(?ENV_APP_NAME, dia_s6b_vendor_id, ?ENV_DEFAULT_VENDOR_ID)},
         {'Vendor-Specific-Application-Id',
                [#'diameter_base_Vendor-Specific-Application-Id'{
                 'Vendor-Id'           = ?VENDOR_ID_3GPP,
                 'Auth-Application-Id' = [?DIAMETER_APP_ID_S6b]}]},
         {'Product-Name', "VectorCore AAA"},
         % TODO: check which we should annouce here as Supported-Vendor-Id
         {'Supported-Vendor-Id', [?VENDOR_ID_3GPP, ?VENDOR_ID_ETSI, ?VENDOR_ID_3GPP2]},
         { application,
          [{alias, ?APP_ALIAS},
           {dictionary, ?DIAMETER_DICT_S6b},
           {module, ?CALLBACK_MOD},
           {answer_errors, callback}]}]).

-record(s6b_state, {
    tx_timeout :: non_neg_integer()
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

peer_down(_API, SvcName, {_PeerRef, _} = Peer) ->
    gen_server:cast(?SERVER, {peer_down, SvcName, Peer}),
    ok.

init([]) ->
    TxTimer = application:get_env(?ENV_APP_NAME, dia_s6b_transmit_timer, ?ENV_DEFAULT_DIAMETER_TRANSMIT_TIMER_MS),
    {ok, #s6b_state{tx_timeout = TxTimer}}.

tx_aa_answer(Pid, DiaRC) ->
    % handle_request(AAR) was spawned into its own process, and it's blocked waiting for AAA:
    Pid ! {aaa, DiaRC}.

tx_st_answer(Pid, DiaRC) ->
    % handle_request(STR) was spawned into its own process, and it's blocked waiting for STA:
    Pid ! {sta, DiaRC}.

%% RAR and ASR act on an existing S6b session: they carry that session's
%% Session-Id, as set by the PGW in its AAR (RFC 6733 8.3, 8.5; TS 29.273
%% 9.1.2.4, 9.1.2.5). One request per S6b session.
%% Pgw: the session's PGW as seen in its AAR, #{origin_host, origin_realm,
%% peer} (peer: the Diameter connection the AAR came in on, the PGW itself or
%% a relay/DRA), or undefined if not known.
tx_reauth_request(SessionId, NAI, Pgw) ->
    gen_server:call(?SERVER, {rar, SessionId, NAI, Pgw}).

tx_as_request(SessionId, NAI, Pgw) ->
    gen_server:call(?SERVER, {asr, SessionId, NAI, Pgw}).

handle_call({rar, SessionId, NAI, Pgw}, _From, State) ->
    lager:debug("S6b Tx RAR SessionId=~p NAI=~p Pgw=~p~n", [SessionId, NAI, Pgw]),
    RAR = build_rar(SessionId, NAI, Pgw),
    lager:debug("S6b Tx RAR: ~p~n", [RAR]),
    Ret = diameter_call(RAR, call_filter(Pgw), State),
    case Ret of
        ok ->
            {reply, ok, State};
        {error, Err} ->
            lager:error("Error: ~w~n", [Err]),
            {reply, {error, Err}, State}
    end;

handle_call({asr, SessionId, NAI, Pgw}, _From, State) ->
    lager:debug("S6b Tx ASR SessionId=~p NAI=~p Pgw=~p~n", [SessionId, NAI, Pgw]),
    ASR = build_asr(SessionId, NAI, Pgw),
    lager:debug("S6b Tx ASR: ~p~n", [ASR]),
    Ret = diameter_call(ASR, call_filter(Pgw), State),
    case Ret of
        ok ->
            {reply, ok, State};
        {error, Err} ->
            lager:error("Error: ~w~n", [Err]),
            {reply, {error, Err}, State}
    end;

handle_call(Info, _From, State) ->
    error_logger:error_report(["unknown handle_call", {module, ?MODULE}, {info, Info}, {state, State}]).

%% Destination-Host/-Realm: the PGW (the AAR's Origin-Host/-Realm). Left
%% undefined when not known; prepare_request then uses the picked peer.
build_rar(SessionId, NAI, Pgw) ->
    #'RAR'{'Session-Id' = SessionId,
           'Destination-Host' = pgw_field(origin_host, Pgw),
           'Destination-Realm' = pgw_field(origin_realm, Pgw),
           'Auth-Application-Id' = ?DIAMETER_APP_ID_S6b,
           'Re-Auth-Request-Type' = ?'RE-AUTH-REQUEST-TYPE_AUTHORIZE_ONLY',
           'User-Name' = [NAI]}.

build_asr(SessionId, NAI, Pgw) ->
    #'ASR'{'Session-Id' = SessionId,
           'Destination-Host' = pgw_field(origin_host, Pgw),
           'Destination-Realm' = pgw_field(origin_realm, Pgw),
           'Auth-Application-Id' = ?DIAMETER_APP_ID_S6b,
           'User-Name' = [NAI],
           'Auth-Session-State' = [?'AUTH-SESSION-STATE_NO_STATE_MAINTAINED']}.

pgw_field(Key, #{} = Pgw) -> maps:get(Key, Pgw, undefined);
pgw_field(_Key, _) -> undefined.

%% Send over the connection the session's AAR came in on.
call_filter(#{peer := Peer}) when Peer =/= undefined -> [{filter, {host, Peer}}];
call_filter(_) -> [].

%% @callback gen_server
handle_cast(stop, State) ->
    {stop, normal, State};
handle_cast(_Req, State) ->
    {noreply, State}.

%% @callback gen_server
handle_info(_Info, State) ->
    {noreply, State}.

%% @callback gen_server
code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%% @callback gen_server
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

diameter_call(Msg, Opts, State) ->
    diameter:call(?SVC_NAME, ?APP_ALIAS, Msg, Opts ++ [{timeout, State#s6b_state.tx_timeout},
                                                       detach]).

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

pgw() ->
    #{origin_host => <<"pgw1.epc.mnc435.mcc311.3gppnetwork.org">>,
      origin_realm => <<"epc.mnc435.mcc311.3gppnetwork.org">>,
      peer => <<"dra.epc.mnc435.mcc311.3gppnetwork.org">>}.

rar_and_asr_use_the_s6b_session_id_test() ->
    NAI = "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org",
    RAR = build_rar(<<"pgw;123;1">>, NAI, undefined),
    ?assertEqual(<<"pgw;123;1">>, RAR#'RAR'.'Session-Id'),
    ?assertEqual([NAI], RAR#'RAR'.'User-Name'),
    ASR = build_asr(<<"pgw;123;1">>, NAI, undefined),
    ?assertEqual(<<"pgw;123;1">>, ASR#'ASR'.'Session-Id'),
    ?assertEqual([NAI], ASR#'ASR'.'User-Name').

rar_and_asr_are_addressed_to_the_pgw_test() ->
    NAI = "0311435300070580@nai.epc.mnc435.mcc311.3gppnetwork.org",
    RAR = build_rar(<<"pgw;123;1">>, NAI, pgw()),
    ?assertEqual(<<"pgw1.epc.mnc435.mcc311.3gppnetwork.org">>, RAR#'RAR'.'Destination-Host'),
    ?assertEqual(<<"epc.mnc435.mcc311.3gppnetwork.org">>, RAR#'RAR'.'Destination-Realm'),
    ASR = build_asr(<<"pgw;123;1">>, NAI, pgw()),
    ?assertEqual(<<"pgw1.epc.mnc435.mcc311.3gppnetwork.org">>, ASR#'ASR'.'Destination-Host'),
    ?assertEqual(<<"epc.mnc435.mcc311.3gppnetwork.org">>, ASR#'ASR'.'Destination-Realm'),
    %% unknown PGW: left to prepare_request (the picked peer)
    ?assertEqual(undefined, (build_rar(<<"s">>, NAI, undefined))#'RAR'.'Destination-Host').

rar_and_asr_go_over_the_aar_connection_test() ->
    ?assertEqual([{filter, {host, <<"dra.epc.mnc435.mcc311.3gppnetwork.org">>}}], call_filter(pgw())),
    ?assertEqual([], call_filter(undefined)),
    ?assertEqual([], call_filter(#{peer => undefined})).

-endif.
