defmodule Giulia.Advisories.Database do
  @moduledoc """
  Keeps the OSV dump of the Hex ecosystem on disk and in memory.

  This process only refreshes the dump: every six hours it asks the server for
  a newer one, and after a failure sooner. Readers take the index from
  `:persistent_term` (`current/1`) and never wait for it. No project data is
  sent.

  Two files in the `advisories` folder of the data folder (`GIULIA_HOME`):

    * `hex.zip`: the dump. A download is written beside it, read in full, and
      only then renamed into place.
    * `hex.json`: its ETag, its date and the time of the last successful check,
      so that a restart neither forgets how old the data is nor downloads it
      again.

  A check succeeds when the server sent a dump that was accepted or said that
  the dump has not changed (304). A dump with far fewer records than the
  present one is refused: the present one stays, and the reason is in
  `failure`. If the loss is genuine, deleting `hex.zip` and restarting accepts
  the smaller dump.
  """
  use GenServer

  require Logger

  alias Giulia.Advisories.Dump

  @interval_ms :timer.hours(6)
  @retry_ms :timer.minutes(5)
  @max_retry_ms :timer.hours(1)
  @stale_after_s 48 * 3600
  # A dump is refused below this share of the present number of records.
  @min_share 0.8
  @timeout_ms :timer.minutes(1)

  @type failure :: %{at: DateTime.t(), reason: String.t()}
  @type current :: %{
          index: Dump.index(),
          records: pos_integer(),
          checked_at: DateTime.t() | nil,
          dump_date: String.t() | nil,
          failure: failure() | nil
        }

  # ---------------------------------------------------------------------------
  # API
  # ---------------------------------------------------------------------------

  @doc "True when this node keeps the database: every node but the monitor."
  @spec enabled?() :: boolean()
  def enabled?, do: config(:enabled) and not Giulia.Role.monitor?()

  @doc """
  Start the process. Options, all with a default: `:name`, `:folder`, `:url`
  and `:interval_ms`. Without a data folder it does not start.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The database in use, or why there is none (the last failure, if any)."
  @spec current(atom()) :: {:ok, current()} | {:error, failure() | nil}
  def current(name \\ __MODULE__) do
    status =
      :persistent_term.get({name, :status}, %{checked_at: nil, dump_date: nil, failure: nil})

    case :persistent_term.get({name, :dump}, nil) do
      nil -> {:error, status.failure}
      dump -> {:ok, Map.merge(dump, status)}
    end
  end

  @doc """
  True when the last successful check is more than 48 hours before `now`. The
  date of the dump does not count: without new advisories it does not change.
  """
  @spec stale?(current(), DateTime.t()) :: boolean()
  def stale?(current, now \\ DateTime.utc_now())
  def stale?(%{checked_at: nil}, _now), do: true

  def stale?(%{checked_at: checked_at}, now),
    do: DateTime.diff(now, checked_at) > @stale_after_s

  # ---------------------------------------------------------------------------
  # Server
  # ---------------------------------------------------------------------------

  @impl true
  def init(opts) do
    case Keyword.get_lazy(opts, :folder, &default_folder/0) do
      nil ->
        Logger.warning(
          "Advisories: no data folder (GIULIA_HOME), vulnerabilities are not checked"
        )

        :ignore

      folder ->
        state = %{
          name: Keyword.get(opts, :name, __MODULE__),
          folder: folder,
          url: Keyword.get_lazy(opts, :url, fn -> config(:url) end),
          interval_ms: Keyword.get(opts, :interval_ms, @interval_ms),
          records: nil,
          etag: nil,
          checked_at: nil,
          dump_date: nil,
          failure: nil,
          failures: 0
        }

        {:ok, state, {:continue, :load}}
    end
  end

  @impl true
  def handle_continue(:load, state) do
    state = load(state)
    publish_status(state)
    schedule(first_wait(state))
    {:noreply, state}
  end

  @impl true
  def handle_info(:refresh, state) do
    state =
      case refresh(state) do
        {:ok, state} -> %{state | failure: nil, failures: 0}
        {:error, reason} -> failed(state, reason)
      end

    publish_status(state)
    schedule(if(state.failures == 0, do: state.interval_ms, else: retry_wait(state)))
    {:noreply, state}
  end

  # ---------------------------------------------------------------------------
  # Files
  # ---------------------------------------------------------------------------

  defp load(state) do
    with {:ok, binary} <- File.read(zip_file(state)),
         {:ok, dump} <- Dump.parse(binary) do
      publish_dump(state, dump)
      Map.merge(%{state | records: dump.records}, read_check(state))
    else
      {:error, :enoent} ->
        :persistent_term.erase({state.name, :dump})
        state

      {:error, reason} ->
        :persistent_term.erase({state.name, :dump})
        failed(state, "the stored dump cannot be used: #{format(reason)}")
    end
  end

  defp read_check(state) do
    with {:ok, text} <- File.read(check_file(state)),
         {:ok, %{"checked_at" => checked_at} = check} <- Jason.decode(text),
         {:ok, checked_at, _offset} <- DateTime.from_iso8601(checked_at) do
      %{checked_at: checked_at, etag: check["etag"], dump_date: check["dump_date"]}
    else
      {:error, :enoent} ->
        %{}

      _unreadable ->
        Logger.warning(
          "Advisories: #{check_file(state)} is not readable, the dump is checked again"
        )

        %{}
    end
  end

  defp write_check(state) do
    check = Map.take(state, [:etag, :checked_at, :dump_date])
    replace(check_file(state), Jason.encode!(check, pretty: true))
  end

  defp replace(file, content) do
    temporary = file <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- File.write(temporary, content),
         do: File.rename(temporary, file)
  end

  defp zip_file(state), do: Path.join(state.folder, "hex.zip")
  defp check_file(state), do: Path.join(state.folder, "hex.json")

  defp default_folder do
    case System.get_env("GIULIA_HOME") do
      home when home in [nil, ""] -> nil
      home -> Path.join(home, "advisories")
    end
  end

  # ---------------------------------------------------------------------------
  # Refresh
  # ---------------------------------------------------------------------------

  defp refresh(state) do
    case request(state) do
      {:ok, %{status: 304}} -> checked(state)
      {:ok, %{status: 200} = response} -> accept(state, response)
      {:ok, %{status: status}} -> {:error, "the server answered #{status}"}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  # The body is kept as sent: Req would unpack the zip file.
  defp request(state) do
    headers = if state.etag && state.records, do: [{"if-none-match", state.etag}], else: []
    Req.get(state.url, headers: headers, raw: true, retry: false, receive_timeout: @timeout_ms)
  end

  # The dump is replaced before its ETag is written: stopped in between, the
  # old ETag only makes the next check download it once more.
  defp accept(state, response) do
    with {:ok, dump} <- Dump.parse(response.body),
         :ok <- enough(dump.records, state.records),
         :ok <- replace(zip_file(state), response.body) do
      publish_dump(state, dump)

      checked(%{
        state
        | records: dump.records,
          etag: header(response, "etag"),
          dump_date: header(response, "last-modified")
      })
    else
      {:error, reason} -> {:error, "the new dump was refused: #{format(reason)}"}
    end
  end

  defp checked(state) do
    state = %{state | checked_at: DateTime.utc_now()}

    case write_check(state) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Advisories: cannot write #{check_file(state)}: #{format(reason)}")
    end

    {:ok, state}
  end

  defp enough(_records, nil), do: :ok

  defp enough(records, present) do
    if records >= present * @min_share,
      do: :ok,
      else: {:error, "it has #{records} records, the present one #{present}"}
  end

  defp header(response, name), do: response |> Req.Response.get_header(name) |> List.first()

  defp failed(state, reason) do
    Logger.warning("Advisories: #{reason}")
    %{state | failure: %{at: DateTime.utc_now(), reason: reason}, failures: state.failures + 1}
  end

  defp format(reason) when is_binary(reason), do: reason
  defp format(reason), do: to_string(:file.format_error(reason))

  # ---------------------------------------------------------------------------
  # Schedule and publication
  # ---------------------------------------------------------------------------

  # A check made shortly before a restart still counts.
  defp first_wait(%{checked_at: nil}), do: 0

  defp first_wait(state) do
    since = DateTime.diff(DateTime.utc_now(), state.checked_at, :millisecond)
    (state.interval_ms - since) |> max(0) |> min(state.interval_ms)
  end

  defp retry_wait(state) do
    doubled = @retry_ms * Integer.pow(2, min(state.failures - 1, 10))
    doubled |> min(@max_retry_ms) |> min(state.interval_ms)
  end

  defp schedule(wait), do: Process.send_after(self(), :refresh, wait)

  # Apart, so that a check that finds nothing new does not replace the index.
  defp publish_dump(state, dump), do: :persistent_term.put({state.name, :dump}, dump)

  defp publish_status(state) do
    status = Map.take(state, [:checked_at, :dump_date, :failure])
    :persistent_term.put({state.name, :status}, status)
  end

  defp config(key), do: :giulia |> Application.fetch_env!(:advisories) |> Keyword.fetch!(key)
end
