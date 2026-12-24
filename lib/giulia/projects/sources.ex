defmodule Giulia.Projects.Sources do
  @moduledoc """
  The projects Giulia clones from GitHub itself, keeps up to date and scans.

  Off unless `GIULIA_MANAGED_PROJECTS=true`, and never on the monitor. When
  off this process is not started, no Git command runs, and every function
  answers `{:error, {:disabled, message}}`. The REST API
  (`Giulia.Daemon.Routers.Projects`) and the monitor's projects page call the
  same functions.

  The process owns the list (`Giulia.Projects.SourceFile`) and the schedule.
  Git work runs in tasks linked to it, at most two at a time and one per
  project. Every project is updated every five minutes; each failure in a row
  doubles the wait, up to an hour. The state of a source is held in memory and
  read again from its clone after a restart.

  Only the folders of listed sources are touched, and of those only clones
  made here (`Giulia.Projects.Git.ownership/2`).
  """
  use GenServer

  require Logger

  alias Giulia.Context.Indexer
  alias Giulia.Projects.{Git, SourceFile, SourceRules}

  @interval_ms :timer.minutes(5)
  @max_interval_ms :timer.hours(1)
  # Wait before trying again when a scan of the project was running.
  @busy_ms :timer.seconds(10)
  @max_tasks 2
  @call_timeout_ms :timer.minutes(2)

  @type reason ::
          {:invalid, String.t()}
          | {:not_found, String.t()}
          | {:conflict, String.t()}
          | {:io, String.t()}
          | {:disabled, String.t()}
  @type view :: map()

  # ---------------------------------------------------------------------------
  # API
  # ---------------------------------------------------------------------------

  @doc "True when this node manages project sources."
  @spec enabled?() :: boolean()
  def enabled? do
    System.get_env("GIULIA_MANAGED_PROJECTS") == "true" and not Giulia.Role.monitor?()
  end

  @doc """
  Start the process. Options, all with a default: `:root` (projects root),
  `:file` (the list), `:remote_base` (what stands in for
  `https://github.com/`), `:interval_ms`, `:busy_ms` and `:time_limit_s` (of
  one Git command).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Every source with its state, sorted by name."
  @spec list() :: {:ok, [view()]} | {:error, reason()}
  def list do
    with {:ok, views} <- request(:list),
         do: {:ok, Enum.map(views, &with_scan/1)}
  end

  @doc """
  Add the source `name`, or replace its address and branch. The clone or
  update follows in the background; the same source again changes nothing.
  """
  @spec put(term(), term()) :: {:ok, view()} | {:error, reason()}
  def put(name, fields) do
    with :ok <- managed(),
         {:ok, source} <- SourceRules.parse(name, fields),
         do: request({:put, source})
  end

  @doc "Update the source `name` now."
  @spec update(String.t()) :: {:ok, view()} | {:error, reason()}
  def update(name), do: request({:update, name})

  @doc """
  Take the source `name` off the list. With `delete_files?` its clone, the
  cache inside it and its index in memory go too.
  """
  @spec remove(String.t(), boolean()) :: :ok | {:error, reason()}
  def remove(name, delete_files?), do: request({:remove, name, delete_files?})

  defp request(message),
    do: with(:ok <- managed(), do: GenServer.call(__MODULE__, message, @call_timeout_ms))

  defp managed do
    if enabled?(),
      do: :ok,
      else:
        {:error,
         {:disabled,
          "project sources are off on this node; GIULIA_MANAGED_PROJECTS=true turns them on"}}
  end

  # ---------------------------------------------------------------------------
  # Server
  # ---------------------------------------------------------------------------

  @impl true
  def init(opts) do
    # Git tasks are linked, so none outlives this process; a task that
    # crashes is reported by its monitor and must not end it.
    Process.flag(:trap_exit, true)

    state = %{
      git: %{
        root: Keyword.get_lazy(opts, :root, &Giulia.Core.PathMapper.projects_root/0),
        remote_base: Keyword.get(opts, :remote_base, SourceRules.host()),
        time_limit_s: Keyword.get(opts, :time_limit_s, 600)
      },
      file: Keyword.get_lazy(opts, :file, &SourceFile.default_path/0),
      interval_ms: Keyword.get(opts, :interval_ms, @interval_ms),
      busy_ms: Keyword.get(opts, :busy_ms, @busy_ms),
      entries: %{},
      timer: nil,
      file_error: nil
    }

    {:ok, state, {:continue, :load}}
  end

  @impl true
  def handle_continue(:load, state) do
    case SourceFile.read(state.file) do
      {:ok, sources} ->
        entries = Map.new(sources, &{&1.name, restored_entry(&1, state)})
        {:noreply, start_due(%{state | entries: entries})}

      # Nothing is written over a list that cannot be read.
      {:error, message} ->
        Logger.error("Project sources: #{message}")
        {:noreply, %{state | file_error: message}}
    end
  end

  @impl true
  def handle_call(_request, _from, %{file_error: message} = state) when message != nil,
    do: {:reply, {:error, {:io, message}}, state}

  def handle_call(:list, _from, state) do
    views = state.entries |> Enum.sort() |> Enum.map(fn {_, entry} -> view(entry, state) end)
    {:reply, {:ok, views}, state}
  end

  def handle_call({:put, source}, _from, state) do
    entry = state.entries[source.name]

    with :ok <- may_put(entry, source, state),
         {:ok, state} <- store(source, entry, state) do
      state = start_due(state)
      {:reply, {:ok, view(state.entries[source.name], state)}, state}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:update, name}, _from, state) do
    case state.entries do
      %{^name => entry} ->
        state = start_due(put_entry(state, due_now(entry)))
        {:reply, {:ok, view(state.entries[name], state)}, state}

      _ ->
        {:reply, unknown(name), state}
    end
  end

  def handle_call({:remove, name, delete_files?}, _from, state) do
    with %{^name => entry} <- state.entries,
         :ok <- no_task(entry),
         :ok <- if(delete_files?, do: delete_clone(entry.source, state), else: :ok),
         entries = Map.delete(state.entries, name),
         :ok <- write(state, entries) do
      {:reply, :ok, start_due(%{state | entries: entries})}
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, unknown(name), state}
    end
  end

  @impl true
  def handle_info(:work, state), do: {:noreply, start_due(state)}

  def handle_info({ref, result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(state, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    Logger.error("Project sources: a task crashed: #{inspect(reason)}")
    {:noreply, finish(state, ref, {:error, "internal error, see the daemon's log"})}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  # ---------------------------------------------------------------------------
  # List
  # ---------------------------------------------------------------------------

  defp may_put(nil, source, state) do
    wanted = String.downcase(source.name)

    with {:ok, folders} <- list_root(state) do
      if Enum.any?(folders ++ Map.keys(state.entries), &(String.downcase(&1) == wanted)),
        do: conflict("a project or folder named #{source.name} already exists"),
        else: :ok
    end
  end

  defp may_put(entry, source, state) do
    cond do
      SourceRules.same_repository?(entry.source.url, source.url) ->
        :ok

      entry.task != nil or Git.ownership(state.git, entry.source) == :own ->
        conflict("#{source.name} is another repository; remove it with its files first")

      true ->
        :ok
    end
  end

  defp list_root(state) do
    with {:error, reason} <- File.ls(state.git.root),
         do: {:error, {:io, "cannot read #{state.git.root}: #{:file.format_error(reason)}"}}
  end

  defp store(source, %{source: source}, state), do: {:ok, state}

  defp store(source, entry, state) do
    entry = due_now(%{(entry || new_entry(source)) | source: source})
    changed = put_entry(state, entry)
    with :ok <- write(state, changed.entries), do: {:ok, changed}
  end

  defp write(state, entries) do
    sources = entries |> Enum.sort() |> Enum.map(fn {_, entry} -> entry.source end)
    with {:error, message} <- SourceFile.write(state.file, sources), do: {:error, {:io, message}}
  end

  defp no_task(%{task: nil}), do: :ok
  defp no_task(entry), do: conflict("#{entry.source.name} is being updated; try again later")

  # The index is dropped first: a later write of it would create the folder
  # again.
  defp delete_clone(source, state) do
    path = Git.folder(state.git, source.name)
    File.rm_rf(Git.temporary_folder(state.git, source.name))

    case Git.ownership(state.git, source) do
      :absent ->
        :ok

      :foreign ->
        conflict("#{path} is not a clone made by Giulia; its files are left alone")

      :own ->
        with :ok <- forget(path), {:ok, _} <- File.rm_rf(path) do
          :ok
        else
          :in_progress ->
            conflict("#{source.name} is being scanned; try again later")

          {:error, reason, file} ->
            {:error, {:io, "cannot delete #{file}: #{:file.format_error(reason)}"}}
        end
    end
  end

  defp forget(path) do
    with :ok <- Indexer.forget(path) do
      Giulia.Context.Store.forget(path)
      Giulia.Knowledge.Store.forget(path)
      Giulia.Persistence.Store.close(path)
    end
  end

  defp unknown(name), do: {:error, {:not_found, "no project source named #{name}"}}
  defp conflict(message), do: {:error, {:conflict, message}}

  # ---------------------------------------------------------------------------
  # Schedule
  # ---------------------------------------------------------------------------

  # due: monotonic milliseconds of the next Git task. scan?: the files are
  # newer than the index, so a scan is owed even if the commit does not
  # change. again?: asked for while a task was running.
  defp new_entry(source) do
    %{
      source: source,
      commit: nil,
      last_update: nil,
      error: nil,
      analysable: nil,
      failures: 0,
      due: now(),
      task: nil,
      scan?: true,
      again?: false
    }
  end

  defp restored_entry(source, state) do
    path = Git.folder(state.git, source.name)
    own? = Git.ownership(state.git, source) == :own

    # A cached index is brought up to date by the warm restore.
    %{
      new_entry(source)
      | commit: if(own?, do: Git.head(state.git, path)),
        scan?: not Giulia.Persistence.Store.cached?(path)
    }
  end

  defp due_now(entry), do: %{entry | due: now(), failures: 0, again?: entry.task != nil}

  defp start_due(state) do
    running = Enum.count(state.entries, fn {_, entry} -> entry.task != nil end)

    {due, later} =
      state.entries
      |> Map.values()
      |> Enum.filter(&(&1.task == nil))
      |> Enum.sort_by(&{&1.due, &1.source.name})
      |> Enum.split_with(&(&1.due <= now()))

    due
    |> Enum.take(@max_tasks - running)
    |> Enum.reduce(state, &put_entry(&2, start_task(&1, &2)))
    |> schedule(later)
  end

  # Every change of an entry ends here, so the notice goes out here too.
  # Sources due but waiting for a free task start when one ends.
  defp schedule(state, later) do
    Giulia.Monitor.Notices.sources_changed()
    if state.timer, do: Process.cancel_timer(state.timer)

    timer =
      case later do
        [] -> nil
        [next | _] -> Process.send_after(self(), :work, max(next.due - now(), 0))
      end

    %{state | timer: timer}
  end

  defp start_task(entry, state) do
    %{source: source, scan?: scan?} = entry
    git = state.git

    task =
      Task.Supervisor.async(Giulia.TaskSupervisor, fn -> bring_up_to_date(git, source, scan?) end)

    %{entry | task: task.ref, again?: false}
  end

  defp finish(state, ref, result) do
    case Enum.find(state.entries, fn {_, entry} -> entry.task == ref end) do
      nil ->
        state

      {_name, entry} ->
        entry = finished(%{entry | task: nil}, result, state)
        entry = if entry.again?, do: %{due_now(entry) | again?: false}, else: entry
        start_due(put_entry(state, entry))
    end
  end

  defp finished(entry, {:ok, result}, state) do
    wait = if result.scan?, do: state.busy_ms, else: state.interval_ms

    Map.merge(%{entry | error: nil, failures: 0, due: now() + wait}, %{
      commit: result.commit,
      analysable: result.analysable,
      scan?: result.scan?,
      last_update: DateTime.utc_now()
    })
  end

  defp finished(entry, :busy, state), do: %{entry | due: now() + state.busy_ms}

  defp finished(entry, {:error, message}, state) do
    failures = entry.failures + 1
    wait = min(state.interval_ms * Integer.pow(2, min(failures, 20)), @max_interval_ms)
    Logger.warning("Project source #{entry.source.name}: #{message}")
    %{entry | error: message, failures: failures, due: now() + wait}
  end

  defp put_entry(state, entry), do: put_in(state.entries[entry.source.name], entry)

  defp now, do: System.monotonic_time(:millisecond)

  # ---------------------------------------------------------------------------
  # The work of one task
  # ---------------------------------------------------------------------------

  defp bring_up_to_date(git, source, scan?) do
    path = Git.folder(git, source.name)

    with {:ok, {change, commit}} <- fetch(git, source, path) do
      analysable = Indexer.valid_project_root?(path)
      owed? = analysable and (scan? or change != :unchanged)
      {:ok, %{commit: commit, analysable: analysable, scan?: owed? and not scan(path, change)}}
    end
  end

  defp fetch(git, source, path) do
    case Git.ownership(git, source) do
      :absent -> Git.clone(git, source)
      :own -> Git.update(git, source, fn -> scanning?(path) end)
      :foreign -> {:error, "#{path} is not a clone made by Giulia; it is left alone"}
    end
  end

  # A new clone is scanned in full: the index of an earlier clone of the same
  # name may still be in memory. False when a running scan hid the request.
  defp scan(path, change),
    do: Indexer.request_scan(path, force: change == :cloned) != :in_progress

  defp scanning?(path) do
    status = Indexer.status(path)
    status.status in [:scanning, :building] or status[:refreshing] != nil
  end

  # ---------------------------------------------------------------------------
  # View
  # ---------------------------------------------------------------------------

  defp view(entry, state) do
    view = %{
      name: entry.source.name,
      url: entry.source.url,
      branch: entry.source.branch,
      path: Git.folder(state.git, entry.source.name),
      state: state_of(entry),
      commit: entry.commit,
      analysable: entry.analysable,
      last_update: entry.last_update,
      next_update: DateTime.add(DateTime.utc_now(), max(entry.due - now(), 0), :millisecond),
      error: entry.error
    }

    if entry.analysable == false,
      do: Map.put(view, :accepted_markers, Indexer.project_markers()),
      else: view
  end

  defp state_of(%{task: nil, error: nil, last_update: nil}), do: "waiting"
  defp state_of(%{task: nil, error: nil}), do: "up_to_date"
  defp state_of(%{task: nil}), do: "failed"
  defp state_of(%{commit: nil}), do: "cloning"
  defp state_of(_entry), do: "updating"

  # Asked outside the process, which the Indexer must never hold up.
  defp with_scan(%{state: "up_to_date"} = view),
    do: if(scanning?(view.path), do: %{view | state: "scanning"}, else: view)

  defp with_scan(view), do: view
end
