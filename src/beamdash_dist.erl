%%% This module is the distribution carrier beamdash runs with when it is
%%% started through `make run`, which passes `-proto_dist beamdash` to the VM
%%% (Erlang turns that into this module's name by appending `_dist`). See the
%%% ERTS user's guide, "How to Implement an Alternative Carrier for the Erlang
%%% Distribution", for how carriers are plugged in.
%%%
%%% Why it exists: a VM runs either short or long node names, and the stock
%%% carrier, inet_tcp_dist, checks every target against that one VM-wide mode
%%% before dialling it. A short-named VM refuses `pace_keeper@pod.ns.svc...`
%%% and a long-named one refuses `gateway@pod`. Without this module the only
%%% way to reach a target of the other kind is to restart distribution in the
%%% other mode, which drops every node beamdash is already connected to. Our
%%% users routinely want a gateway pod (short name) and a pace-keeper pod
%%% (long name) open side by side, so that is not good enough.
%%%
%%% So this module is inet_tcp_dist with one difference: when dialling, it
%%% hands inet_tcp_dist the mode the *target's* name needs (long if its host
%%% part has a dot, short otherwise) instead of the VM's own mode. Everything
%%% else, the handshake, the cookie and node name checks included, still runs
%%% in OTP's own code, untouched. beamdash itself runs long-named
%%% (beamdash_N@127.0.0.1, see Beamdash.Target), and short-named nodes accept
%%% a connection from it fine; it is only the dialling side that checks.
%%%
%%% Erlang reads -proto_dist when distribution starts, which beamdash does on
%%% the first connect, after Mix has put this module on the code path. That
%%% is also why it can't be combined with `--sname`/`--name`: those start
%%% distribution at boot, before the module can be found.
-module(beamdash_dist).

-export([listen/1, listen/2, accept/1, accept_connection/5, setup/5, close/1,
         select/1, address/0, is_node_name/1, setopts/2, getopts/2]).

%% The one changed callback: net_kernel passes the VM's own name mode as the
%% fourth argument, and we replace it with the one the target needs.
setup(Node, Type, MyNode, _VmNameMode, SetupTime) ->
    inet_tcp_dist:setup(Node, Type, MyNode, name_mode(Node), SetupTime).

%% net_kernel asks every carrier whether it can reach a node before dialling
%% it. inet_tcp_dist answers by checking the name against the VM's mode, so we
%% answer for ourselves: any name with a host part will do.
select(Node) ->
    case string:split(atom_to_list(Node), "@") of
        [_, [_ | _]] -> true;
        _ -> false
    end.

name_mode(Node) ->
    [_, Host] = string:split(atom_to_list(Node), "@"),
    case lists:member($., Host) of
        true -> longnames;
        false -> shortnames
    end.

%% Everything below is inet_tcp_dist unchanged.
listen(Name) -> inet_tcp_dist:listen(Name).
listen(Name, Host) -> inet_tcp_dist:listen(Name, Host).
accept(Listen) -> inet_tcp_dist:accept(Listen).
accept_connection(AcceptPid, Socket, MyNode, Allowed, SetupTime) ->
    inet_tcp_dist:accept_connection(AcceptPid, Socket, MyNode, Allowed, SetupTime).
close(Listen) -> inet_tcp_dist:close(Listen).
address() -> inet_tcp_dist:address().
is_node_name(Node) -> inet_tcp_dist:is_node_name(Node).
setopts(Socket, Opts) -> inet_tcp_dist:setopts(Socket, Opts).
getopts(Socket, Opts) -> inet_tcp_dist:getopts(Socket, Opts).
