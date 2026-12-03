%%% Custom EPMD discovery module (see ERTS "Alternative Node Discovery"
%%% guide), installed as `kernel, epmd_module` the first time a kubectl or
%%% Docker connection is made (see Beamdash.EpmdRoutes).
%%%
%%% Delegates everything to the real erl_epmd, except address_please/3 for
%%% the nodes Beamdash.EpmdRoutes has a route for. Those are nodes whose
%%% advertised host we can't use as it is: a pod IP that only a kubectl
%%% port-forward reaches (routed to 127.0.0.1 and the local end of the
%%% tunnel), or a Docker container whose node calls itself `app@127.0.0.1`
%%% or `app@some-name.only-the-docker-network.resolves` (routed to the
%%% container's own IP and the node's distribution port).
%%%
%%% A route is keyed by the node's name *and* host, not the name alone:
%%% three containers of one app are commonly all `pace_keeper@<something>`,
%%% and connecting to one must not redirect the others.
%%%
%%% Each route is its own persistent_term (rather than one map, process
%%% dictionary or application env): beamdash is a long-running node, several
%%% connections can be made at the same time (a batch connect), and separate
%%% keys mean two of them setting their routes can't overwrite each other.
-module(beamdash_epmd).

-export([start_link/0, names/1, register_node/3, port_please/2,
         address_please/3, listen_port_please/2]).

start_link() ->
    erl_epmd:start_link().

names(Host) ->
    erl_epmd:names(Host).

register_node(Name, Port, Family) ->
    erl_epmd:register_node(Name, Port, Family).

port_please(Name, Host) ->
    erl_epmd:port_please(Name, Host).

listen_port_please(Name, Host) ->
    erl_epmd:listen_port_please(Name, Host).

address_please(Name, Host, AddressFamily) ->
    case persistent_term:get({beamdash_epmd, route, Name, Host}, undefined) of
        {Address, Port} ->
            {ok, Address, Port, 6};
        undefined ->
            erl_epmd:address_please(Name, Host, AddressFamily)
    end.
