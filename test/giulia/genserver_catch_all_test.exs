defmodule Giulia.GenServerCatchAllTest do
  @moduledoc """
  A GenServer that defines any `handle_info/2` clause loses the default
  catch-all `use GenServer` injects. These servers define their own: a
  stray message (a late task reply, a monitor of something they no longer
  track) is logged and ignored, and the server keeps its state.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  @servers [
    Giulia.Context.Freshness,
    Giulia.Context.Indexer,
    Giulia.Context.LiveReindex,
    Giulia.Core.ContextManager,
    Giulia.EtsKeeper,
    Giulia.Persistence.WarmRestore,
    Giulia.Persistence.Writer,
    Giulia.Storage.Arcade.Consolidator
  ]

  for server <- @servers do
    test "#{inspect(server)} survives an unexpected message" do
      pid = Process.whereis(unquote(server))
      assert is_pid(pid), "#{inspect(unquote(server))} is not running"
      ref = Process.monitor(pid)

      log =
        capture_log(fn ->
          send(pid, {:unexpected, make_ref()})
          # A synchronous call returns only after the message was handled.
          :sys.get_state(pid)
        end)

      assert log =~ "ignored unexpected message"
      refute_received {:DOWN, ^ref, :process, _, _}
      assert Process.whereis(unquote(server)) == pid
    end
  end

  test "Giulia.Core.ProjectContext survives an unexpected message" do
    path = Path.join(System.tmp_dir!(), "catch_all_#{System.unique_integer([:positive])}")
    File.mkdir_p!(path)
    on_exit(fn -> File.rm_rf!(path) end)

    # Started outside ContextManager and its supervisor; the scan it asks for
    # is refused (the empty folder has no project marker).
    {:ok, pid} = GenServer.start(Giulia.Core.ProjectContext, path: path)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    log =
      capture_log(fn ->
        send(pid, :unexpected)
        :sys.get_state(pid)
      end)

    assert log =~ "ignored unexpected message"
    assert Process.alive?(pid)
  end
end
