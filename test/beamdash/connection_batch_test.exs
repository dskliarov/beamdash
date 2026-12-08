defmodule Beamdash.ConnectionBatchTest do
  use ExUnit.Case, async: false
  alias Beamdash.Target
  alias BeamdashWeb.Connection
  alias Beamdash.Test.Fixture

  setup do
    previous = Application.get_env(:beamdash, :last_connection_file)
    dir = Path.join(System.tmp_dir!(), "batch_#{System.unique_integer([:positive])}")
    Application.put_env(:beamdash, :last_connection_file, Path.join(dir, "last.json"))

    on_exit(fn ->
      Application.put_env(:beamdash, :last_connection_file, previous)
      File.rm_rf(dir)
    end)

    :ok
  end

  defp socket do
    Fixture.with_conn(%Phoenix.LiveView.Socket{})
    |> Phoenix.Component.assign(:conn, %{
      server: Target,
      selected_node: nil,
      kube_clusters: [],
      status: :disconnected,
      node: nil,
      info: nil,
      error: nil,
      connecting: nil,
      kube_pod: nil,
      kube_restore_ref: nil,
      kube_pods_checked: []
    })
  end

  defp ok_pod(pod) do
    ctx = %{
      cluster: "/tmp/kube.yaml",
      namespace: "ns",
      pod: pod,
      container: "app",
      binary: "/app/bin/app",
      server: Target
    }

    info = %{
      node: :"app@#{pod}.svc",
      identity: {:kubectl, "registry/app"},
      process_count: 1,
      schedulers: 1,
      otp_release: "29",
      erts_version: "17.1",
      memory_total: 1,
      uptime_ms: 1,
      agent_version: 22
    }

    {ctx, {:ok, info}}
  end

  test "a batch in which several pods connect redirects once and does not raise" do
    results = [ok_pod("pod-0"), ok_pod("pod-1"), ok_pod("pod-2")]

    {:halt, result} = Connection.handle_info({:beamdash_kube_batch, results}, socket())

    assert {:redirect, %{to: to}} = result.redirected
    assert to =~ "/connections/select?node=app%40pod-0.svc"
    assert result.assigns.conn.connecting == nil
    assert result.assigns.conn.error == nil
  end

  test "a batch with some failures names the failed pods and still redirects once" do
    failed =
      {%{
         pod: "pod-1",
         server: Target,
         cluster: nil,
         namespace: "ns",
         container: "app",
         binary: "b"
       }, {:error, :connect_failed}}

    results = [ok_pod("pod-0"), failed, ok_pod("pod-2")]

    {:halt, result} = Connection.handle_info({:beamdash_kube_batch, results}, socket())

    assert {:redirect, _} = result.redirected
    assert result.assigns.conn.error =~ "Could not connect 1 of 3 pods"
    assert result.assigns.conn.error =~ "pod-1:"
  end

  test "a pod whose node is already connected, but not listed, is reported and does not redirect" do
    {ctx, _} = ok_pod("pod-9")
    gone = {ctx, {:error, {:already_connected, :"nowhere@nowhere.svc"}}}

    {:halt, result} = Connection.handle_info({:beamdash_kube_batch, [gone]}, socket())

    assert result.redirected == nil
    assert result.assigns.conn.error == "nowhere@nowhere.svc is already connected."
  end
end
