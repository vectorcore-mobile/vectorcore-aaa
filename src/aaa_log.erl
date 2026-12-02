%%
%% Make terms safe to log: key material is replaced by 'REDACTED'.
%%

-module(aaa_log).

-include("conv.hrl").

-export([safe/1]).

%% Map keys whose value is key material, or an EAP payload that carries it.
-define(SECRET_KEYS, [eap_msk, eap_emsk, msk, emsk, ck, ik, k_aut, k_encr, res, xres,
		      rand, autn, authorization]).

%% Same term and same structure, without the key material.
safe(#epdg_auth_tuple{}) ->
	{epdg_auth_tuple, 'REDACTED'};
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

-endif.
