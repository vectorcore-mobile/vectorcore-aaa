% SWx: AAA side test
%
% TS 29.273
%
% (C) 2025 by sysmocom - s.f.m.c. GmbH <info@sysmocom.de>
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


-module(aaa_diameter_swx_tests).
-author('Alexander Couzens <lynxis@fe80.eu>').

-include_lib("diameter_3gpp_ts29_273_swx.hrl").
-include("conv.hrl").
-include_lib("diameter/include/diameter_gen_base_rfc6733.hrl").
-include_lib("diameter/include/diameter.hrl").

-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/logger.hrl").

% "har.localdomain","localdomain","localdomain", % origin host, origin realm, dest realm
encode_mar_test() ->
    % copied from ttcn3 tests
    SessionId = ["epdg.localdomain",";","1818836830",";","1",";","nonode@nohost"],
    Vendor = #'Vendor-Specific-Application-Id'{'Vendor-Id' = 10415,
                                             'Auth-Application-Id' = [16777265]},
    AMar = #'MAR'{'Session-Id' = SessionId,
                  'Origin-Host' = "origin",
                  'Origin-Realm' = "foo",
                  'Destination-Host' = ["hss.localdomain"],
                  'Destination-Realm' = "localdomain",
                  'Auth-Session-State' = 1,
                  'User-Name' = "262426399104394",
                  'Vendor-Specific-Application-Id' = Vendor,
                  'SIP-Auth-Data-Item' = #'SIP-Auth-Data-Item'{
                      'SIP-Authentication-Scheme' = ["EAP-AKA"],
                      'Framed-IP-Address' = [<<255,255,255,254>>]},
                  'SIP-Number-Auth-Items' = 1,
                  'RAT-Type' = 1},

    Hdr = #diameter_header{version = 1,
                           end_to_end_id = 23,
                           hop_by_hop_id = 42},
    Encoded = diameter_codec:encode(
        diameter_3gpp_ts29_273_swx,
        #{ordered_encode => true},
        #diameter_packet{header = Hdr,
                         msg = AMar}),
    ?LOG_DEBUG("Diameter encoded as: ~p", [Encoded]),

    <<1,0,1,32,192,0,1,47,1,0,0,49,0,0,0,42,0,0,0,23,0,0,
    1,7,64,0,0,51,101,112,100,103,46,108,111,99,97,108,
    100,111,109,97,105,110,59,49,56,49,56,56,51,54,56,
    51,48,59,49,59,110,111,110,111,100,101,64,110,111,
    104,111,115,116,0,0,0,1,21,64,0,0,12,0,0,0,1,0,0,1,
    8,64,0,0,14,111,114,105,103,105,110,0,0,0,0,1,40,64,
    0,0,11,102,111,111,0,0,0,1,27,64,0,0,19,108,111,99,
    97,108,100,111,109,97,105,110,0,0,0,0,1,64,0,0,23,
    50,54,50,52,50,54,51,57,57,49,48,52,51,57,52,0,0,0,
    1,4,64,0,0,32,0,0,1,10,64,0,0,12,0,0,40,175,0,0,1,2,
    64,0,0,12,1,0,0,49,0,0,2,100,192,0,0,44,0,0,40,175,
    0,0,2,96,192,0,0,19,0,0,40,175,69,65,80,45,65,75,65,
    0,0,0,0,8,64,0,0,12,255,255,255,254,0,0,2,95,192,0,
    0,16,0,0,40,175,0,0,0,1,0,0,1,37,64,0,0,23,104,115,
    115,46,108,111,99,97,108,100,111,109,97,105,110,0,0,
    0,4,8,128,0,0,16,0,0,40,175,0,0,0,1>> = Encoded#diameter_packet.bin.

encode_mar_with_sip_authentication_context_test() ->
    Vendor = #'Vendor-Specific-Application-Id'{'Vendor-Id' = 10415,
                                             'Auth-Application-Id' = [16777265]},
    AuthContext = <<"wlan.mnc435.mcc311.3gppnetwork.org">>,
    AMar = #'MAR'{'Session-Id' = "session",
                  'Origin-Host' = "origin",
                  'Origin-Realm' = "foo",
                  'Destination-Realm' = "localdomain",
                  'Auth-Session-State' = 1,
                  'User-Name' = "311435000070571",
                  'Vendor-Specific-Application-Id' = Vendor,
                  'SIP-Auth-Data-Item' = #'SIP-Auth-Data-Item'{
                      'SIP-Authentication-Scheme' = ["EAP-AKA'"],
                      'SIP-Authorization' = [<<2,139,0,4>>],
                      'SIP-Authentication-Context' = [AuthContext]},
                  'SIP-Number-Auth-Items' = 1,
                  'RAT-Type' = 1},

    Hdr = #diameter_header{version = 1,
                           end_to_end_id = 23,
                           hop_by_hop_id = 42},
    Encoded = diameter_codec:encode(
        diameter_3gpp_ts29_273_swx,
        #{ordered_encode => true},
        #diameter_packet{header = Hdr,
                         msg = AMar}),

    ?assertMatch({_, _}, binary:match(Encoded#diameter_packet.bin, AuthContext)).

%% handle_error/5: a MAR/SAR without answer must be reported to the UE FSM
%% that sent it, otherwise the FSM stays in its wait state forever.


%% Stand-in for the UE FSM: answers one gen_statem call with ok and
%% forwards the call message to the test process.
fake_fsm(Parent) ->
    spawn_link(fun() ->
        receive
        {'$gen_call', From, Msg} ->
            gen_statem:reply(From, ok),
            Parent ! {fsm_call, Msg}
        after 1000 ->
            Parent ! fsm_no_call
        end
    end).

expect_fsm_call() ->
    receive
    {fsm_call, Msg} -> Msg;
    fsm_no_call -> no_call
    after 2000 -> no_call
    end.

sar(Type) ->
    #'SAR'{'Session-Id' = "session",
           'User-Name' = "311435300070580",
           'Auth-Session-State' = 1,
           'Server-Assignment-Type' = Type}.

mar() ->
    #'MAR'{'Session-Id' = "session",
           'User-Name' = "311435300070580",
           'Auth-Session-State' = 1,
           'SIP-Number-Auth-Items' = 1}.

mar_without_answer_fails_maa_in_fsm_test() ->
    Fsm = fake_fsm(self()),
    ?assertEqual({error, timeout},
                 aaa_diameter_swx_cb:handle_error(timeout, mar(), svc, peer, Fsm)),
    ?assertEqual({rx_swx_maa, {error, #epdg_dia_rc{result_code = 5012}}},
                 expect_fsm_call()).

sar_without_answer_fails_saa_in_fsm_test() ->
    Fsm = fake_fsm(self()),
    ?assertEqual({error, timeout},
                 aaa_diameter_swx_cb:handle_error(timeout, sar(13), svc, peer, Fsm)),
    ?assertEqual({rx_swx_saa, {error, 13, #epdg_dia_rc{result_code = 5012}}},
                 expect_fsm_call()).

sar_in_diameter_packet_without_answer_fails_saa_in_fsm_test() ->
    Fsm = fake_fsm(self()),
    Packet = #diameter_packet{msg = sar(5)},
    ?assertEqual({error, failover},
                 aaa_diameter_swx_cb:handle_error(failover, Packet, svc, peer, Fsm)),
    ?assertEqual({rx_swx_saa, {error, 5, #epdg_dia_rc{result_code = 5012}}},
                 expect_fsm_call()).

other_request_without_answer_does_not_call_fsm_test() ->
    Fsm = fake_fsm(self()),
    ?assertEqual({error, timeout},
                 aaa_diameter_swx_cb:handle_error(timeout, ['PPA'], svc, peer, Fsm)),
    ?assertEqual(no_call, expect_fsm_call()).

gone_fsm_does_not_crash_handle_error_test() ->
    Dead = spawn(fun() -> ok end),
    MRef = monitor(process, Dead),
    receive {'DOWN', MRef, process, Dead, _} -> ok end,
    ?assertEqual({error, timeout},
                 aaa_diameter_swx_cb:handle_error(timeout, sar(13), svc, peer, Dead)).

%% MAA/SAA DIAMETER_ERROR_IDENTITY_ALREADY_REGISTERED: the AAA on record
%% (3GPP-AAA-Server-Name) is passed to the UE FSM for the redirect.

already_registered() ->
    [#'Experimental-Result'{'Vendor-Id' = 10415, 'Experimental-Result-Code' = 5005}].

maa_already_registered_passes_aaa_on_record_to_fsm_test() ->
    Fsm = fake_fsm(self()),
    MAA = #'MAA'{'Session-Id' = "session", 'User-Name' = "311435300070580",
                 'Auth-Session-State' = 1,
                 'Experimental-Result' = already_registered(),
                 '3GPP-AAA-Server-Name' = [<<"aaa2.localdomain">>]},
    aaa_diameter_swx_cb:handle_answer(#diameter_packet{msg = MAA, errors = []}, mar(), svc, peer, Fsm),
    ?assertEqual({rx_swx_maa, {error, #epdg_dia_rc{vendor_id = 10415, result_code = 5005,
                                                   aaa_server_name = <<"aaa2.localdomain">>}}},
                 expect_fsm_call()).

saa_already_registered_passes_aaa_on_record_to_fsm_test() ->
    Fsm = fake_fsm(self()),
    SAA = #'SAA'{'Session-Id' = "session", 'User-Name' = "311435300070580",
                 'Auth-Session-State' = 1,
                 'Experimental-Result' = already_registered(),
                 '3GPP-AAA-Server-Name' = [<<"aaa2.localdomain">>]},
    aaa_diameter_swx_cb:handle_answer(#diameter_packet{msg = SAA, errors = []}, sar(1), svc, peer, Fsm),
    ?assertEqual({rx_swx_saa, {error, 1, #epdg_dia_rc{vendor_id = 10415, result_code = 5005,
                                                      aaa_server_name = <<"aaa2.localdomain">>}}},
                 expect_fsm_call()).

maa_failure_without_aaa_server_name_has_no_aaa_on_record_test() ->
    Fsm = fake_fsm(self()),
    MAA = #'MAA'{'Session-Id' = "session", 'User-Name' = "311435300070580",
                 'Auth-Session-State' = 1, 'Result-Code' = [5012]},
    aaa_diameter_swx_cb:handle_answer(#diameter_packet{msg = MAA, errors = []}, mar(), svc, peer, Fsm),
    ?assertEqual({rx_swx_maa, {error, #epdg_dia_rc{result_code = 5012}}}, expect_fsm_call()).

%% SAR PGW_UPDATE with Visited-Network-Identifier and Context-Identifier
%% (TS 29.273 8.1.2.2.2.1 Table /1) encodes and decodes.
encode_sar_pgw_update_with_vni_and_context_identifier_test() ->
    Vendor = #'Vendor-Specific-Application-Id'{'Vendor-Id' = 10415,
                                               'Auth-Application-Id' = [16777265]},
    SAR = #'SAR'{'Session-Id' = "session",
                 'Origin-Host' = "aaa.localdomain",
                 'Origin-Realm' = "localdomain",
                 'Destination-Realm' = "localdomain",
                 'Vendor-Specific-Application-Id' = Vendor,
                 'Auth-Session-State' = 1,
                 'User-Name' = "311435300070580",
                 'Server-Assignment-Type' = 13,
                 'Service-Selection' = ["internet"],
                 'MIP6-Agent-Info' = [#'MIP6-Agent-Info'{'MIP-Home-Agent-Address' = [{10,0,0,1}]}],
                 'Visited-Network-Identifier' = [<<"mnc435.mcc311.3gppnetwork.org">>],
                 'Context-Identifier' = [2]},
    Hdr = #diameter_header{version = 1, end_to_end_id = 23, hop_by_hop_id = 42},
    #diameter_packet{bin = Bin} =
        diameter_codec:encode(diameter_3gpp_ts29_273_swx, #diameter_packet{header = Hdr, msg = SAR}),
    #diameter_packet{msg = Decoded, errors = []} = diameter_codec:decode(diameter_3gpp_ts29_273_swx, Bin),
    [VNI] = Decoded#'SAR'.'Visited-Network-Identifier',
    ?assertEqual(<<"mnc435.mcc311.3gppnetwork.org">>, iolist_to_binary(VNI)),
    ?assertEqual([2], Decoded#'SAR'.'Context-Identifier').

%% Service-Selection (and the other PGW_UPDATE AVPs) only in SAR PGW_UPDATE.
build_sar_pgw_update_carries_apn_and_pgw_identity_test() ->
    AgentInfo = [#'MIP6-Agent-Info'{'MIP-Home-Agent-Address' = [{10,0,0,1}]}],
    SAR = aaa_diameter_swx:build_sar("session", "311435300070580", 13, "ims", AgentInfo,
                                     #{visited_network_identifier => [<<"vni">>],
                                       context_identifier => [1]}),
    ?assertMatch(#'SAR'{'Server-Assignment-Type' = 13,
                        'Service-Selection' = ["ims"],
                        'MIP6-Agent-Info' = AgentInfo,
                        'Visited-Network-Identifier' = [<<"vni">>],
                        'Context-Identifier' = [1]}, SAR).

build_sar_other_types_carry_no_service_selection_test() ->
    lists:foreach(
      fun(Type) ->
              SAR = aaa_diameter_swx:build_sar("session", "311435300070580", Type, "ims", [], #{}),
              ?assertMatch(#'SAR'{'Server-Assignment-Type' = Type,
                                  'Service-Selection' = [],
                                  'MIP6-Agent-Info' = [],
                                  'Visited-Network-Identifier' = [],
                                  'Context-Identifier' = []}, SAR)
      end,
      [1, 5, 8, 12]),
    %% an access APN that is not known yet is not sent either
    ?assertMatch(#'SAR'{'Service-Selection' = []},
                 aaa_diameter_swx:build_sar("session", "311435300070580", 1, undefined, [], #{})).

%% SAA success passes the user data as received; no separate PGW address list.
saa_success_passes_user_data_only_test() ->
    Fsm = fake_fsm(self()),
    Host = #'MIP-Home-Agent-Host'{'Destination-Realm' = "epc.mnc435.mcc311.3gppnetwork.org",
                                  'Destination-Host' = "pgw.epc.mnc435.mcc311.3gppnetwork.org"},
    N3UA = [#'Non-3GPP-User-Data'{'APN-Configuration' = [
               #'APN-Configuration'{'Context-Identifier' = 1, 'PDN-Type' = 0,
                                    'Service-Selection' = "ims",
                                    'MIP6-Agent-Info' = [#'MIP6-Agent-Info'{'MIP-Home-Agent-Host' = [Host]}]}]}],
    SAA = #'SAA'{'Session-Id' = "session", 'User-Name' = "311435300070580",
                 'Auth-Session-State' = 1, 'Result-Code' = [2001],
                 'Non-3GPP-User-Data' = N3UA},
    aaa_diameter_swx_cb:handle_answer(#diameter_packet{msg = SAA, errors = []}, sar(1), svc, peer, Fsm),
    ?assertEqual({rx_swx_saa, {ok, 1, #{non_3gpp_user_data => N3UA}}}, expect_fsm_call()).
