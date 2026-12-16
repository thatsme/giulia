defmodule Giulia.MonitorWeb.Remote do
  @moduledoc """
  Calls from the monitor pages to the node that holds the index: the
  worker the monitor connects to (`Giulia.Runtime.AutoConnect`), or this
  node when the daemon runs standalone.
  """

  require Logger

  @timeout 60_000

  @doc "The node the pages read from."
  @spec worker() :: node()
  def worker, do: Giulia.Runtime.AutoConnect.target_node() || node()

  @doc """
  `module.fun(args...)` on `worker`, waiting up to `timeout` ms (default
  60 s: right after a rebuild the worker may still be computing the
  metrics a panel reads). A worker that cannot be reached, or does not
  answer in time, answers `{:error, {:worker_unreachable, reason}}`; an
  exception raised by the function itself is raised here too.
  """
  @spec call(node(), module(), atom(), list(), timeout()) :: term()
  def call(worker, module, fun, args, timeout \\ @timeout) do
    :erpc.call(worker, module, fun, args, timeout)
  catch
    :error, {:erpc, reason} ->
      Logger.warning("[MonitorWeb] #{inspect(module)}.#{fun} on #{worker}: #{inspect(reason)}")
      {:error, {:worker_unreachable, reason}}
  end

  @doc "A comma-separated list typed in a form, trimmed, blanks dropped."
  @spec split_list(String.t()) :: [String.t()]
  def split_list(text) do
    text
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end
end
