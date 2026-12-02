%%
%% Make terms safe to log: key material is replaced by 'REDACTED'.
%%

-module(aaa_log).

-include_lib("diameter/include/diameter.hrl").
-include("conv.hrl").

-export([safe/1]).

%% Map keys whose value is key material, or an EAP payload that carries it.
-define(SECRET_KEYS, [eap_msk, eap_emsk, msk, emsk, ck, ik, k_aut, k_encr, res, xres,
		      rand, autn, authorization]).

%% AVPs with key material, or with an EAP payload that carries it.
-define(SECRET_AVPS, ['EAP-Payload', 'EAP-Reissued-Payload', 'EAP-Master-Session-Key',
		      'SIP-Auth-Data-Item', 'SIP-Authenticate', 'SIP-Authorization',
		      'Confidentiality-Key', 'Integrity-Key', 'SIP-Digest-Authenticate']).
-define(SECRET_AVP_CODES, [462, 463, 464, 612, 609, 610, 625, 626, 635]).

%% Same term and same structure, without the key material.
safe(#epdg_auth_tuple{}) ->
	{epdg_auth_tuple, 'REDACTED'};
%% The raw message and its raw AVPs are left out, the decoded message is kept.
safe(#diameter_packet{} = Packet) ->
	Packet#diameter_packet{avps = 'REDACTED', bin = 'REDACTED', transport_data = 'REDACTED',
			       msg = safe(Packet#diameter_packet.msg),
			       errors = safe(Packet#diameter_packet.errors)};
safe(#diameter_avp{code = Code, name = Name, data = Data, value = Value} = Avp) ->
	case lists:member(Code, ?SECRET_AVP_CODES) orelse lists:member(Name, ?SECRET_AVPS) of
	true -> Avp#diameter_avp{data = redact(Data), value = redact(Value)};
	false -> Avp#diameter_avp{data = safe(Data), value = safe(Value)}
	end;
safe(Record) when element(1, Record) =:= 'DER'; element(1, Record) =:= 'DEA';
		  element(1, Record) =:= 'SIP-Auth-Data-Item' ->
	safe_record(Record);
%% SWx MAR with RAND and AUTS
safe({mar, {Imsi, Rat, NumItems, Scheme, PdpType, Authorization, Context}}) ->
	{mar, {Imsi, Rat, NumItems, Scheme, PdpType, redact(Authorization), Context}};
safe(Map) when is_map(Map) ->
	maps:map(fun(Key, Value) ->
			case lists:member(Key, ?SECRET_KEYS) of
			true -> 'REDACTED';
			false -> safe(Value)
			end
		 end, Map);
safe(Tuple) when is_tuple(Tuple) ->
	list_to_tuple([safe(Element) || Element <- tuple_to_list(Tuple)]);
safe([Head | Tail]) ->
	[safe(Head) | safe(Tail)];
safe(Term) ->
	Term.

%% DER and DEA are defined by both the SWm and the STa dictionary.
safe_record(Record) ->
	Name = element(1, Record),
	Fields = [F || Dict <- [diameter_3gpp_ts29_273_swm, diameter_3gpp_ts29_273_sta],
		       F <- [Dict:'#info-'(Name, fields)],
		       length(F) =:= tuple_size(Record) - 1],
	case Fields of
	[FieldNames | _] ->
		Values = tl(tuple_to_list(Record)),
		list_to_tuple([Name | [case lists:member(Field, ?SECRET_AVPS) of
				       true -> redact(Value);
				       false -> safe(Value)
				       end || {Field, Value} <- lists:zip(FieldNames, Values)]]);
	[] ->
		{Name, 'REDACTED'}
	end.

%% Shows whether a value is present, and its size.
redact([]) -> [];
redact(undefined) -> undefined;
redact(Value) when is_binary(Value) -> {redacted, byte_size(Value)};
redact([Value]) when not is_integer(Value) -> [redact(Value)];
redact(Value) when is_list(Value) -> {redacted, length(Value)};
redact(_) -> 'REDACTED'.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

safe_hides_key_material_test() ->
	Secret = <<"0123456789abcdef">>,
	Tuple = #epdg_auth_tuple{rand = Secret, autn = Secret, res = Secret, ik = Secret, ck = Secret},
	Term = {event, [{ok, [Tuple]}, #{eap_msk => Secret, eap_emsk => Secret, other => #{authorization => Secret}}
			| {improper, Tuple}]},
	?assertEqual(nomatch, binary:match(term_to_binary(safe(Term)), Secret)).

safe_keeps_everything_else_test() ->
	Term = {a, "string", <<"binary">>, 1.5, self(), [], #{apn => "ims", list => [1 | 2]}, {}},
	?assertEqual(Term, safe(Term)).

%% Diameter messages. The key is checked as a binary and as a byte list.
has(Secret, Term) ->
	Text = re:replace(io_lib:format("~p ~w", [Term, Term]), "\\s+", "", [global, {return, binary}]),
	Bytes = iolist_to_binary(lists:join(",", [integer_to_list(B) || <<B>> <= Secret])),
	binary:match(Text, [Secret, Bytes]) =/= nomatch.

record(Dict, Name, Fields) ->
	Dict:'#new-'(Name, Fields).

safe_diameter_messages_test() ->
	Secret = <<"SECRET-KEY-BYTES">>,
	List = binary_to_list(Secret),
	Swm = diameter_3gpp_ts29_273_swm,
	Sta = diameter_3gpp_ts29_273_sta,
	Swx = diameter_3gpp_ts29_273_swx,
	Messages =
		[record(Dict, 'DER', [{'Session-Id', "keep-me"}, {'EAP-Payload', V}]) || Dict <- [Swm, Sta], V <- [Secret, List]] ++
		[record(Dict, 'DEA', [{'Session-Id', "keep-me"}, {'EAP-Payload', P}, {'EAP-Master-Session-Key', Secret}])
		 || Dict <- [Swm, Sta], P <- [Secret, [Secret]]] ++
		[record(Swx, 'MAA', [{'Session-Id', "keep-me"},
				     {'SIP-Auth-Data-Item',
				      [record(Swx, 'SIP-Auth-Data-Item', [{Field, [V]}])]}])
		 || Field <- ['SIP-Authenticate', 'SIP-Authorization', 'Confidentiality-Key', 'Integrity-Key'],
		    V <- [Secret, List]] ++
		[record(Swx, 'MAR', [{'Session-Id', "keep-me"},
				     {'SIP-Auth-Data-Item',
				      record(Swx, 'SIP-Auth-Data-Item', [{'SIP-Authorization', [Secret]}])}])],
	[begin
		?assertEqual(true, has(Secret, Msg)),
		Packet = #diameter_packet{msg = Msg, bin = Secret,
					  avps = [#diameter_avp{code = 462, data = Secret}],
					  errors = [{5004, #diameter_avp{code = 464, data = Secret, value = Secret}},
						    {5004, #diameter_avp{name = 'EAP-Payload', value = List}}]},
		[begin
			?assertEqual(false, has(Secret, safe(Term))),
			?assertEqual(true, has(<<"keep-me">>, safe(Term)))
		 end || Term <- [Msg, Packet, [{wrapped, Msg}]]]
	 end || Msg <- Messages].

safe_mar_call_test() ->
	Secret = <<"SECRET-KEY-BYTES">>,
	?assertEqual(false, has(Secret, safe({noproc, {gen_server, call,
		[aaa_diameter_swx, {mar, {"1", 1, 1, "EAP-AKA", 33, Secret, []}}]}}))).

safe_shows_presence_and_size_test() ->
	Swm = diameter_3gpp_ts29_273_swm,
	DEA = safe(record(Swm, 'DEA', [{'EAP-Payload', <<1, 2, 3, 4>>}])),
	?assertEqual({redacted, 4}, Swm:'#get-'('EAP-Payload', DEA)),
	?assertEqual([], Swm:'#get-'('EAP-Master-Session-Key', DEA)).

safe_keeps_other_avps_test() ->
	Avp = #diameter_avp{code = 1, name = 'User-Name', data = <<"user">>, value = "user"},
	?assertEqual(Avp, safe(Avp)).

%% No logging call of the modules that see Diameter messages prints a raw one.
%% Looks at the code itself: the arguments of every logging call.
source_logs_no_raw_messages_test() ->
	Mods = [aaa_diameter_swm, aaa_diameter_swm_cb, aaa_diameter_sta, aaa_diameter_sta_cb,
		aaa_diameter_swx, aaa_diameter_swx_cb],
	Found = [{Mod, raw_log_args(Mod)} || Mod <- Mods],
	?assertEqual([], [F || {_, {_, Raw}} = F <- Found, Raw =/= []]),
	%% every module was really searched
	?assertEqual([], [Mod || {Mod, {Count, _}} <- Found, Count < 2]).

raw_log_args(Mod) ->
	{ok, Forms} = epp:parse_file(proplists:get_value(source, Mod:module_info(compile)),
				     [{includes, ["include"]}]),
	Args = log_args(Forms),
	Names = ['Req', 'Resp', 'Msg', 'Errors', 'Request', 'Packet', 'MAR', 'Info', 'Err',
		 'Authenticate', 'Authorization'],
	{length(Args), [Name || Arg <- Args, Name <- raw_vars(Arg), lists:member(Name, Names)]}.

log_args({call, _, {remote, _, {atom, _, Logger}, _}, Args}) when Logger =:= lager; Logger =:= error_logger ->
	[lists:last(Args)];
log_args(Tuple) when is_tuple(Tuple) -> log_args(tuple_to_list(Tuple));
log_args([Head | Tail]) -> log_args(Head) ++ log_args(Tail);
log_args(_) -> [].

%% Variables printed as they are; what a function returns is not looked at.
raw_vars({var, _, Name}) -> [Name];
raw_vars({call, _, _, _}) -> [];
raw_vars(Tuple) when is_tuple(Tuple) -> raw_vars(tuple_to_list(Tuple));
raw_vars([Head | Tail]) -> raw_vars(Head) ++ raw_vars(Tail);
raw_vars(_) -> [].

-endif.
