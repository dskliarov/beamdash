deps:
	@mix setup

# -proto_dist beamdash makes the VM use src/beamdash_dist.erl to connect to
# nodes, so beamdash can be connected to short-named nodes (a gateway pod) and
# long-named ones (a pace-keeper pod) at the same time. Plain `mix phx.server`
# works too, but then it can only hold one kind at a time.
run: deps
	@ELIXIR_ERL_OPTIONS="$$ELIXIR_ERL_OPTIONS -proto_dist beamdash" mix phx.server

# make nx-train NX_ARGS="--per-class 200 --iterations 300 --seed 3"
NX_ARGS ?=

nx-train:
	@mix beamdash.nx_train $(NX_ARGS)

.PHONY: deps run nx-train
