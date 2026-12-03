%%
%% Make terms safe to log: key material is replaced by 'REDACTED'.
%%

-module(aaa_log).

-include_lib("diameter/include/diameter.hrl").
-include("conv.hrl").

-export([safe/1, crash_safe/1, guard/1, format_status/1]).
-ifdef(TEST).
-export([log/2, use_key/1]).
-endif.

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

%% For crash reports, which print any term the code was working on: as safe/1, and
%% also without binaries and byte strings, as nothing tells if they are keys.
%% Digits (IMSI, MCC, MNC) are kept.
crash_safe(Term) -> hide_bytes(safe(Term)).

hide_bytes(Bin) when is_bitstring(Bin) ->
	case is_binary(Bin) andalso is_digits(binary_to_list(Bin)) of
	true -> Bin;
	false -> {redacted, byte_size(Bin)}
	end;
hide_bytes(Map) when is_map(Map) ->
	maps:from_list([{hide_bytes(Key), hide_bytes(Value)} || {Key, Value} <- maps:to_list(Map)]);
hide_bytes(Tuple) when is_tuple(Tuple) ->
	list_to_tuple([hide_bytes(Element) || Element <- tuple_to_list(Tuple)]);
hide_bytes([_ | _] = List) ->
	case is_digits(List) of
	true -> List;
	false ->
		case is_bytes(List) of
		true -> {redacted, length(List)};
		false -> hide_list(List)
		end
	end;
hide_bytes(Fun) when is_function(Fun) -> 'REDACTED';
hide_bytes(Term) -> Term.

hide_list([Head | Tail]) -> [hide_bytes(Head) | hide_list(Tail)];
hide_list([]) -> [];
hide_list(Tail) -> hide_bytes(Tail).

is_digits(List) -> is_list_of(List, $0, $9).
is_bytes(List) -> is_list_of(List, 0, 255).

is_list_of([C | Tail], Min, Max) when is_integer(C), C >= Min, C =< Max -> is_list_of(Tail, Min, Max);
is_list_of(Tail, _, _) -> Tail =:= [].

%% Runs Fun. An exception is passed on, without key material in it.
guard(Fun) ->
	try
		Fun()
	catch
	Class:Reason:Stacktrace ->
		erlang:raise(Class, crash_safe(Reason), safe_stacktrace(Stacktrace))
	end.

%% The number of arguments in place of the arguments.
safe_stacktrace(Stacktrace) ->
	[case Entry of
	 {M, F, Args, Location} when is_list(Args) -> {M, F, length(Args), safe_location(Location)};
	 {M, F, Arity, Location} -> {M, F, Arity, safe_location(Location)};
	 {Fun, Args, Location} when is_list(Args) -> {Fun, length(Args), safe_location(Location)};
	 _ -> Entry
	 end || Entry <- Stacktrace].

safe_location(Location) ->
	[Info || {Key, _} = Info <- Location, Key =:= file orelse Key =:= line].

%% format_status/1 of the servers: crash reports and sys:get_status/1.
%% The state is kept, except for the key material in it.
format_status(Status) ->
	maps:map(fun(Key, Value) when Key =:= state; Key =:= data -> safe(Value);
		    (reason, {Reason, [{_, _, _, _} | _] = Stacktrace}) ->
			{crash_safe(Reason), safe_stacktrace(Stacktrace)};
		    (_Key, Value) -> crash_safe(Value)
		 end, Status).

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

%% Crashes of the processes that handle keys.
key() -> <<"SECRET-KEY-BYTES">>.

%% Formatted logger events during Fun.
captured_log(Fun) ->
	Test = self(),
	ok = logger:add_handler(?MODULE, ?MODULE, #{level => all, config => #{pid => Test}}),
	try
		Fun(),
		timer:sleep(200) %% the emulator's reports come from another process
	after
		logger:remove_handler(?MODULE)
	end,
	(fun Loop(Acc) ->
		receive {captured_log, Text} -> Loop([Text | Acc])
		after 0 -> iolist_to_binary(Acc)
		end
	 end)([]).

log(Event, #{config := #{pid := Pid}}) ->
	Pid ! {captured_log, unicode:characters_to_binary(logger_formatter:format(Event, #{}))}.

has_key(Log) ->
	Text = re:replace(Log, "\\s+", "", [global, {return, binary}]),
	Bytes = iolist_to_binary(lists:join(",", [integer_to_list(B) || <<B>> <= key()])),
	binary:match(Text, [key(), Bytes]) =/= nomatch.

crash_process(Fun) ->
	Log = captured_log(fun() ->
		{Pid, Ref} = spawn_monitor(Fun),
		receive {'DOWN', Ref, process, Pid, Reason} ->
			?assertNotEqual(normal, Reason),
			?assertEqual(false, has(key(), Reason))
		after 2000 -> error(no_crash)
		end
	end),
	?assertMatch({_, _}, binary:match(Log, <<"Error in process">>)),
	Log.

use_key(none) -> ok.

has_key_finds_it_test() ->
	?assertEqual(true, has_key(crash_process_raw(fun() -> ?MODULE:use_key(key()) end))),
	?assertEqual(true, has_key(crash_process_raw(fun() -> ?MODULE:use_key(binary_to_list(key())) end))).

crash_process_raw(Fun) ->
	captured_log(fun() ->
		{Pid, Ref} = spawn_monitor(Fun),
		receive {'DOWN', Ref, process, Pid, _} -> ok end
	end).

guard_test() ->
	Key = key(),
	?assertEqual({ok, Key}, guard(fun() -> {ok, Key} end)),
	[begin
		Log = crash_process(fun() -> guard(Fun) end),
		?assertEqual(false, has_key(Log)),
		?assertMatch({_, _}, binary:match(Log, <<"aaa_log.erl">>))
	 end || Fun <- [fun() -> ?MODULE:use_key(Key) end,
			fun() -> ?MODULE:use_key(binary_to_list(Key)) end,
			fun() -> {error, _} = id({ok, Key}) end,
			fun() -> case id([Key | x]) of none -> ok end end,
			fun() -> binary_to_atom(id(#{Key => 1})) end,
			fun() -> error({bad, #{Key => [{Key, binary_to_list(Key)}]}}) end,
			fun() -> throw({thrown, Key}) end]].

id(Term) -> Term.

crash_safe_keeps_what_helps_test() ->
	Term = {badmatch, {error, "311435300070580", <<"311435">>, 5012, undefined, []}},
	?assertEqual(Term, crash_safe(Term)).

callback_crash_has_no_keys_test() ->
	Swx = diameter_3gpp_ts29_273_swx,
	Item = record(Swx, 'SIP-Auth-Data-Item', [{'SIP-Authenticate', [binary_to_list(key())]},
						  {'Confidentiality-Key', [key()]}]),
	MAA = #diameter_packet{msg = record(Swx, 'MAA', [{'SIP-Auth-Data-Item', [Item]}]), errors = []},
	MAR = record(Swx, 'MAR', [{'SIP-Auth-Data-Item', Item}]),
	[begin
		DER = record(Dict, 'DER', [{'EAP-Payload', key()}]),
		[?assertEqual(false, has_key(crash_process(Fun)))
		 || Fun <- [fun() -> Mod:handle_request(#diameter_packet{msg = DER, errors = []}, svc, {peer, bad_caps}) end,
			    fun() -> Mod:handle_answer(DER, DER, svc, peer) end,
			    fun() -> Mod:prepare_request(#diameter_packet{msg = DER}, svc, bad_peer) end]]
	 end || {Mod, Dict} <- [{aaa_diameter_swm_cb, diameter_3gpp_ts29_273_swm},
				{aaa_diameter_sta_cb, diameter_3gpp_ts29_273_sta}]],
	Mod = aaa_diameter_swx_cb,
	[?assertEqual(false, has_key(crash_process(Fun)))
	 || Fun <- [fun() -> Mod:handle_request(MAA, svc, peer) end,
		    fun() -> Mod:handle_answer(MAA, [MAR], svc, peer, not_a_pid) end,
		    fun() -> Mod:handle_answer({MAA, MAR}, MAR, svc, peer) end,
		    fun() -> Mod:prepare_request(#diameter_packet{msg = MAR}, svc, bad_peer, self()) end,
		    fun() -> Mod:prepare_request(#diameter_packet{msg = MAR}, svc, bad_peer) end]].

server_crash_has_no_keys_test_() ->
	[{timeout, 20, {atom_to_list(Mod), fun() -> server_crash(Mod, Call) end}}
	 || {Mod, Call} <- [{aaa_diameter_swm, {dea_auth_resp, "1", {ok, key(), binary_to_list(key())}}},
			    {aaa_diameter_sta, {dea_auth_resp, "1", {ok, key(), binary_to_list(key())}}},
			    {aaa_diameter_swx, {mar, {"1", 1, 1, "EAP-AKA", 33, [key()], []}}},
			    {aaa_diameter_swx, {unknown, key()}}]].

server_crash(Mod, Call) ->
	%% terminate/2 of the servers needs it: without it, its crash hides the first one
	{ok, Started} = application:ensure_all_started(diameter),
	try
		server_crash_log(Mod, Call)
	after
		[application:stop(App) || App <- lists:reverse(Started)]
	end.

server_crash_log(Mod, Call) ->
	Log = captured_log(fun() ->
		{ok, Pid} = gen_server:start(Mod, [], []),
		%% the server fails on this state
		sys:replace_state(Pid, fun(_) -> {broken, #{msk => key()}} end),
		?assertEqual(false, has(key(), sys:get_status(Pid))),
		Ref = monitor(process, Pid),
		erlang:suspend_process(Pid),
		{Caller, CallerRef} = spawn_monitor(fun() -> catch gen_server:call(Pid, Call) end),
		timer:sleep(50),
		Pid ! {unread, key()},
		erlang:resume_process(Pid),
		receive {'DOWN', Ref, process, Pid, Reason} ->
			?assertEqual(false, has(key(), Reason))
		after 5000 -> error(no_crash)
		end,
		receive {'DOWN', CallerRef, process, Caller, _} -> ok after 5000 -> error(caller) end
	end),
	?assertMatch({_, _}, binary:match(Log, <<"crasher">>)),
	?assertEqual(false, has_key(Log)).

-endif.
