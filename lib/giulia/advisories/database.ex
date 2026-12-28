defmodule Giulia.Advisories.Database do
  @moduledoc """
  Keeps the OSV dump of the Hex ecosystem on disk and in memory.

  This process only refreshes the dump: every six hours it asks the server for
  a newer one, and after a failure sooner. Readers take the index from
  `:persistent_term` (`current/1`) and never wait for it. No project data is
  sent.

  The files in the `advisories` folder of the data folder (`GIULIA_HOME`):

    * `hex.zip`: the dump. A download is written beside it, read in full, and
      only then renamed into place.
    * `hex.json`: its ETag, its date, the time of the last successful check and
      the last failure, so that a restart neither forgets how old the data is
      nor downloads it again.
    * `hex.refused.zip`: a dump refused for its number of records, until it is
      accepted or a good one follows.

  A check succeeds when the server sent a dump that was accepted or said that
  the dump has not changed (304). A failure, a refused dump included, leaves
  the ETag and the time of the last successful check as they were, so the data
  goes stale in the end.

  A dump with far fewer records than the present one is refused. If the loss is
  genuine, `accept/2` puts the saved file of that one dump in use, named by its
  ETag; the limit stays. `accepted` says so for as long as that dump is in use.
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

  @call_timeout_ms :timer.minutes(2)

  @typedoc "`refused` is the dump waiting to be accepted; a later failure keeps it."
  @type failure :: %{at: DateTime.t(), reason: String.t(), refused: refused() | nil}
  @type refused :: %{
          at: DateTime.t() | nil,
          etag: String.t() | nil,
          dump_date: String.t() | nil,
          records: pos_integer(),
          present_records: pos_integer(),
          sha256: String.t()
        }
  @typedoc "The dump in use was accepted by hand in place of one with `previous_records`."
  @type accepted :: %{
          at: DateTime.t() | nil,
          records: pos_integer(),
          previous_records: pos_integer()
        }
  @type current :: %{
          index: Dump.index(),
          records: pos_integer(),
          checked_at: DateTime.t() | nil,
          dump_date: String.t() | nil,
          accepted: accepted() | nil,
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
    empty = %{checked_at: nil, dump_date: nil, accepted: nil, failure: nil}
    status = :persistent_term.get({name, :status}, empty)

    case :persistent_term.get({name, :dump}, nil) do
      nil -> {:error, status.failure}
      dump -> {:ok, Map.merge(dump, status)}
    end
  end

  @doc """
  Put the dump that was refused for its number of records in use. `etag` names
  it, as in `failure.refused`. The file saved when it was refused is used;
  nothing is downloaded. Only the limit on lost records is skipped: the file has
  to be the one that was refused, and it is read and checked in full again. The
  time of the last successful check becomes the time that dump was downloaded.
  """
  @spec accept(atom(), String.t()) :: {:ok, current()} | {:error, {:conflict | :io, String.t()}}
  def accept(name \\ __MODULE__, etag) do
    if GenServer.whereis(name),
      do: GenServer.call(name, {:accept, etag}, @call_timeout_ms),
      else: {:error, {:conflict, "this node keeps no advisory database"}}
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
          accepted: nil,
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
    state = refresh(state)
    schedule(if(state.failures == 0, do: state.interval_ms, else: retry_wait(state)))
    {:noreply, state}
  end

  @impl true
  def handle_call({:accept, etag}, _from, %{failure: %{refused: %{etag: etag}}} = state)
      when is_binary(etag) do
    case use_refused(state, state.failure.refused) do
      {:ok, state} -> {:reply, current(state.name), state}
      {:error, reason} -> {:reply, {:error, {:io, reason}}, state}
    end
  end

  def handle_call({:accept, _etag}, _from, state),
    do: {:reply, {:error, {:conflict, "no dump with this ETag is waiting to be accepted"}}, state}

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
      %{
        checked_at: checked_at,
        etag: check["etag"],
        dump_date: check["dump_date"],
        accepted: read_accepted(check["accepted"]),
        failure: read_failure(check["failure"])
      }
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

  defp read_failure(%{"at" => at, "reason" => reason} = failure),
    do: %{at: read_time(at), reason: reason, refused: read_refused(failure["refused"])}

  defp read_failure(_), do: nil

  defp read_refused(%{"at" => at, "sha256" => sha256} = refused) do
    %{
      at: read_time(at),
      etag: refused["etag"],
      dump_date: refused["dump_date"],
      records: refused["records"],
      present_records: refused["present_records"],
      sha256: sha256
    }
  end

  defp read_refused(_), do: nil

  defp read_accepted(%{"at" => at, "records" => records, "previous_records" => previous}),
    do: %{at: read_time(at), records: records, previous_records: previous}

  defp read_accepted(_), do: nil

  defp read_time(text) do
    case DateTime.from_iso8601(text) do
      {:ok, time, _offset} -> time
      {:error, _} -> nil
    end
  end

  # Belongs to the stored dump: without one there is nothing to say about it.
  defp write_check(%{records: nil}), do: :ok

  defp write_check(state) do
    check = Map.take(state, [:etag, :checked_at, :dump_date, :accepted, :failure])

    with {:error, reason} <- replace(check_file(state), Jason.encode!(check, pretty: true)),
         do: Logger.warning("Advisories: cannot write #{check_file(state)}: #{format(reason)}")
  end

  defp replace(file, content) do
    temporary = file <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- File.write(temporary, content),
         do: File.rename(temporary, file)
  end

  defp zip_file(state), do: Path.join(state.folder, "hex.zip")
  defp refused_file(state), do: Path.join(state.folder, "hex.refused.zip")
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
    case fetch(state) do
      {:ok, state} -> succeeded(state, DateTime.utc_now())
      {:refused, refused} -> failed(state, refusal(refused), refused)
      {:error, reason} -> failed(state, reason)
    end
    |> keep()
  end

  defp succeeded(state, checked_at) do
    _ = File.rm(refused_file(state))
    %{state | checked_at: checked_at, failure: nil, failures: 0}
  end

  defp keep(state) do
    write_check(state)
    publish_status(state)
    state
  end

  defp fetch(state) do
    case request(state) do
      {:ok, %{status: 304}} -> {:ok, state}
      {:ok, %{status: 200} = response} -> take(state, response)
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
  defp take(state, response) do
    etag = header(response, "etag")
    date = header(response, "last-modified")

    with {:ok, dump} <- Dump.parse(response.body),
         {true, _records} <- {enough?(dump.records, state.records), dump.records},
         :ok <- replace(zip_file(state), response.body) do
      publish_dump(state, dump)
      {:ok, %{state | records: dump.records, etag: etag, dump_date: date, accepted: nil}}
    else
      {false, records} -> save_refused(state, response.body, records, etag, date)
      {:error, reason} -> {:error, "the new dump cannot be used: #{format(reason)}"}
    end
  end

  defp enough?(_records, nil), do: true
  defp enough?(records, present), do: records >= present * @min_share

  defp save_refused(state, body, records, etag, date) do
    refused = %{
      at: DateTime.utc_now(),
      etag: etag,
      dump_date: date,
      records: records,
      present_records: state.records,
      sha256: sha256(body)
    }

    case replace(refused_file(state), body) do
      :ok -> {:refused, refused}
      {:error, reason} -> {:error, "#{refusal(refused)}; it was not saved: #{format(reason)}"}
    end
  end

  # The hash makes sure that the file is the dump with that ETag: file and ETag
  # are not written at the same moment.
  defp use_refused(state, refused) do
    with {:ok, binary} <- File.read(refused_file(state)),
         true <- sha256(binary) == refused.sha256,
         {:ok, dump} <- Dump.parse(binary),
         :ok <- File.rename(refused_file(state), zip_file(state)) do
      publish_dump(state, dump)

      Logger.warning(
        "Advisories: the refused dump #{refused.etag} was accepted by hand: " <>
          "#{dump.records} records instead of #{state.records}"
      )

      accepted = %{
        at: DateTime.utc_now(),
        records: dump.records,
        previous_records: state.records
      }

      %{state | records: dump.records, etag: refused.etag, dump_date: refused.dump_date}
      |> Map.put(:accepted, accepted)
      |> succeeded(refused.at)
      |> keep()
      |> then(&{:ok, &1})
    else
      false -> {:error, "the saved file is not the dump that was refused"}
      {:error, reason} -> {:error, "the refused dump cannot be used: #{format(reason)}"}
    end
  end

  defp sha256(binary), do: :sha256 |> :crypto.hash(binary) |> Base.encode16(case: :lower)

  defp refusal(refused) do
    "the new dump was refused: it has #{refused.records} records, " <>
      "the present one #{refused.present_records}"
  end

  defp header(response, name), do: response |> Req.Response.get_header(name) |> List.first()

  defp failed(state, reason, refused \\ nil) do
    Logger.warning("Advisories: #{reason}")
    refused = refused || (state.failure && state.failure.refused)
    failure = %{at: DateTime.utc_now(), reason: reason, refused: refused}
    %{state | failure: failure, failures: state.failures + 1}
  end

  defp format(reason) when is_binary(reason), do: reason
  defp format(reason), do: to_string(:file.format_error(reason))

  # ---------------------------------------------------------------------------
  # Schedule and publication
  # ---------------------------------------------------------------------------

  # A check made shortly before a restart still counts, unless a later one failed.
  defp first_wait(%{checked_at: nil}), do: 0
  defp first_wait(%{failure: failure}) when failure != nil, do: 0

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
    status = Map.take(state, [:checked_at, :dump_date, :accepted, :failure])
    :persistent_term.put({state.name, :status}, status)
  end

  defp config(key), do: :giulia |> Application.fetch_env!(:advisories) |> Keyword.fetch!(key)
end
