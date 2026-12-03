-module(conv).

-include("conv.hrl").

-export([dia_rc_success/1, login_imsi/1, imsi/1, permanent_nai/2, session_id/1, same_apn/2, apn_network_identifier/1]).

dia_rc_success(#epdg_dia_rc{result_code = 2001}) -> ok;
dia_rc_success(#epdg_dia_rc{result_code = 2002}) -> ok;
dia_rc_success(_) -> invalid_result_code.

%% IMSI (string) of a user name, undefined if the name does not have one.
%% TS 23.003 clause 19.3: [<home realm>!]<user>[@<realm>], where <user> is
%% - 0<IMSI> (EAP-AKA) or 6<IMSI> (EAP-AKA') when it is used to log in (TS 29.273:
%%   DER), <IMSI> everywhere else,
%% - a temporary name: 2 or 7 (pseudonym), 4 or 8 (fast re-authentication) and
%%   then anything, also only digits. They are not the IMSI.
%% An IMSI can also start with any of these digits. Which one it is follows from
%% the MCC and MNC in the realm, if there are any: the IMSI starts with them.

%% User name of a login: may be a temporary name.
login_imsi(Name) ->
    {User, Realm} = split_name(Name),
    case {plmn_match(User, Realm), plmn_prefixes(Realm)} of
    {undefined, [_ | _]} ->
        case User of
        <<C, _/binary>> when C =:= $2; C =:= $4; C =:= $7; C =:= $8 -> undefined;
        _ -> imsi_by_length(User)
        end;
    {undefined, []} -> imsi_by_length(User);
    {Imsi, _} -> Imsi
    end.

%% User name of any other request: the permanent identity. The realm may be the
%% one of the visited network. The leading digit of a login name is accepted.
imsi(Name) ->
    {User, Realm} = split_name(Name),
    case plmn_match(User, Realm) of
    undefined -> imsi_by_length(User);
    Imsi -> Imsi
    end.

%% Permanent identity: the IMSI with the (home) realm of the user name.
permanent_nai(Imsi, Name) ->
    case split_name(Name) of
    {_User, <<>>} -> Imsi;
    {_User, Realm} -> lists:concat([Imsi, "@", binary_to_list(Realm)])
    end.

split_name(Name) when is_binary(Name) ->
    [Local | Rest] = binary:split(Name, <<"@">>),
    case lists:reverse(binary:split(Local, <<"!">>, [global])) of
    [User, HomeRealm | _] -> {User, HomeRealm};
    [User] -> {User, iolist_to_binary(Rest)}
    end;
split_name(Name) when is_list(Name) ->
    split_name(unicode:characters_to_binary(Name));
split_name(_) ->
    {<<>>, <<>>}.

plmn_match(User, Realm) ->
    Prefixes = plmn_prefixes(Realm),
    Matching = [Imsi || Imsi <- [User | without_login_digit(User)], is_imsi(Imsi),
                        Prefix <- Prefixes, binary:longest_common_prefix([Imsi, Prefix]) =:= byte_size(Prefix)],
    case Matching of
    [Imsi | _] -> binary_to_list(Imsi);
    [] -> undefined
    end.

%% First digits of the IMSIs of the PLMN. A two digit MNC has a leading 0 in the realm.
plmn_prefixes(Realm) ->
    case re:run(Realm, "(?:^|\\.)mnc([0-9]{3})\\.mcc([0-9]{3})\\.", [caseless, {capture, [1, 2], binary}]) of
    {match, [<<"0", Mnc2/binary>> = Mnc, Mcc]} -> [<<Mcc/binary, Mnc/binary>>, <<Mcc/binary, Mnc2/binary>>];
    {match, [Mnc, Mcc]} -> [<<Mcc/binary, Mnc/binary>>];
    nomatch -> []
    end.

without_login_digit(<<C, Imsi/binary>>) when C =:= $0; C =:= $6 -> [Imsi];
without_login_digit(_) -> [].

%% Without a realm that tells: a leading digit only if it is too long for an IMSI.
imsi_by_length(User) ->
    case [Imsi || Imsi <- [User | without_login_digit(User)], is_imsi(Imsi)] of
    [Imsi | _] -> binary_to_list(Imsi);
    [] -> undefined
    end.

is_imsi(Bin) ->
    re:run(Bin, "^[0-9]{6,15}\\z", [{capture, none}]) =:= match.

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

plmn_realm() -> "@nai.epc.mnc435.mcc311.3gppnetwork.org".

imsi_of_permanent_and_login_names_test() ->
    Imsi = "311435300070580",
    [begin
        ?assertEqual(Imsi, F(Name ++ Realm)),
        ?assertEqual(Imsi, F(list_to_binary(Name ++ Realm)))
     end || F <- [fun login_imsi/1, fun imsi/1],
            Name <- [Imsi, "0" ++ Imsi, "6" ++ Imsi],
            Realm <- ["", plmn_realm(), "@wlan.mnc435.mcc311.3gppnetwork.org", "@sos.nai.epc.mnc435.mcc311.3gppnetwork.org",
                      "@example.org", "@NAI.EPC.MNC435.MCC311.3GPPNETWORK.ORG", "@nai.epc.mnc071.mcc610.3gppnetwork.org"]].

short_imsi_test() ->
    Imsi = "31143530007058", %% 14 digits: with the leading digit as long as an IMSI
    [?assertEqual(Imsi, F(Name ++ plmn_realm()))
     || F <- [fun login_imsi/1, fun imsi/1], Name <- [Imsi, "0" ++ Imsi, "6" ++ Imsi]],
    ?assertEqual(Imsi, imsi(Imsi)).

two_digit_mnc_test() ->
    Realm = "@nai.epc.mnc015.mcc234.3gppnetwork.org",
    [?assertEqual("23415099999999", login_imsi(Digit ++ "23415099999999" ++ Realm)) || Digit <- ["", "0", "6"]],
    ?assertEqual("234150999999999", login_imsi("6234150999999999" ++ Realm)).

imsi_starting_with_0_or_6_is_kept_test() ->
    ?assertEqual("001010123456789", login_imsi("001010123456789@nai.epc.mnc001.mcc001.3gppnetwork.org")),
    ?assertEqual("001010123456789", login_imsi("0001010123456789@nai.epc.mnc001.mcc001.3gppnetwork.org")),
    ?assertEqual("01001123456789", login_imsi("001001123456789@nai.epc.mnc001.mcc010.3gppnetwork.org")),
    ?assertEqual("655010123456789", imsi("655010123456789@nai.epc.mnc001.mcc655.3gppnetwork.org")),
    [?assertEqual(Imsi, F(Imsi)) || F <- [fun login_imsi/1, fun imsi/1],
                                    Imsi <- ["001010123456789", "655010123456789"]].

temporary_name_is_not_an_imsi_test() ->
    [?assertEqual(undefined, login_imsi(Name ++ Realm))
     || Name <- ["258405627015", "758405627015", "4358405627015", "8358405627015", "2abcDEF", "7x"],
        Realm <- [plmn_realm(), "@aaa1.nai.epc.mnc015.mcc234.3gppnetwork.org"]],
    [?assertEqual(undefined, F(Name)) || F <- [fun login_imsi/1, fun imsi/1],
                                         Name <- ["2311435300070580", "4311435300070580", "7311435300070580@x",
                                                  "8311435300070580" ++ plmn_realm(), "2abcDEF@x", "", <<>>, undefined,
                                                  "311435300070580x", "imei219551288888888@sos.invalid", "0", "12345",
                                                  "00311435300070580", "311435300070580\n", "@x", "!"]],
    %% an IMSI that starts with the digit of a temporary name
    ?assertEqual("234150999999999", login_imsi("234150999999999@nai.epc.mnc015.mcc234.3gppnetwork.org")),
    ?assertEqual("234150999999999", imsi("234150999999999@nai.epc.mnc071.mcc610.3gppnetwork.org")).

decorated_name_test() ->
    Name = "nai.epc.mnc015.mcc234.3gppnetwork.org!0234150999999999@nai.epc.mnc071.mcc610.3gppnetwork.org",
    ?assertEqual("234150999999999", login_imsi(Name)),
    ?assertEqual("234150999999999@nai.epc.mnc015.mcc234.3gppnetwork.org", permanent_nai("234150999999999", Name)),
    ?assertEqual("234150999999999", login_imsi("visited.org!" ++ Name)).

-endif.
