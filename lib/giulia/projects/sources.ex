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

  A paused source stays on the list without files, index or updates until it
  is resumed.

  Only the folders of listed sources are touched, and of those only clones
  made here (`Giulia.Projects.Git.ownership/2`).

  It also owns the changes of the token file (`Giulia.Projects.Credentials`),
  since a token in use must not be deleted. It holds token names only, never a
  token: the task that needs one reads it from the file.
  """
  use GenServer

  require Logger

  alias Giulia.Context.Indexer
  alias Giulia.Projects.{Credentials, Git, SourceFile, SourceRules, Token}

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
  @type load_report :: %{
          added: [String.t()],
          skipped: [String.t()],
          refused: [%{name: String.t() | nil, error: String.t()}],
          missing_tokens: [String.t()]
        }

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
  `:file` (the list), `:credentials` (the token file), `:remote_base` (what stands in for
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

  @doc """
  What a saved list holds of the sources in `views` (`list/0`): name, address,
  branch, token name and whether it is paused. Never a token.
  """
  @spec saved([view()]) :: %{sources: [map()]}
  def saved(views),
    do: %{sources: Enum.map(views, &SourceRules.entry/1)}

  @doc """
  Add the sources of a saved list, decoded from JSON. A listed name is
  skipped, never changed, and an entry that cannot be added does not stop the
  others. A source whose token is not stored is added, and waits for it. With
  `dry_run?` the report is the same and nothing is added.
  """
  @spec load(term(), boolean()) :: {:ok, load_report()} | {:error, reason()}
  def load(%{"sources" => entries}, dry_run?) when is_list(entries) do
    with :ok <- managed(),
         do: request({:load, Enum.map(entries, &parse_entry/1), dry_run?})
  end

  def load(_saved, _dry_run?) do
    with :ok <- managed(),
         do: {:error, {:invalid, "a saved list is a JSON object with a list named sources"}}
  end

  defp parse_entry(entry) do
    with {:error, {:invalid, message}} <- SourceRules.parse_entry(entry),
         do: {:refused, name_of(entry), message}
  end

  defp name_of(%{"name" => name}) when is_binary(name), do: name
  defp name_of(_entry), do: nil

  @doc "Update the source `name` now."
  @spec update(String.t()) :: {:ok, view()} | {:error, reason()}
  def update(name), do: request({:update, name})

  @doc """
  Keep the source `name` on the list, but delete its clone, its index and its
  compiled files, and update it no more until `resume/1`.
  """
  @spec pause(String.t()) :: {:ok, view()} | {:error, reason()}
  def pause(name), do: request({:pause, name})

  @doc "Clone and scan the paused source `name` again."
  @spec resume(String.t()) :: {:ok, view()} | {:error, reason()}
  def resume(name), do: request({:resume, name})

  @doc """
  Take the source `name` off the list. With `delete_files?` its clone, the
  cache inside it, its index in memory and its compiled files go too.
  """
  @spec remove(String.t(), boolean()) :: :ok | {:error, reason()}
  def remove(name, delete_files?), do: request({:remove, name, delete_files?})

  @doc """
  The stored tokens by name, never their value: the projects using each and
  the result of its last use since the daemon started (`ok` or `refused`).
  """
  @spec credentials() :: {:ok, [map()]} | {:error, reason()}
  def credentials, do: request(:credentials)

  @doc "Store `token` as `name`, or replace it; the projects using it are updated now."
  @spec put_credential(term(), Token.t()) :: :ok | {:error, reason()}
  def put_credential(name, %Token{} = token) do
    with :ok <- managed(),
         :ok <- Credentials.check_name(name),
         do: request({:put_credential, name, token})
  end

  @doc "Delete the token `name`, unless a project uses it."
  @spec delete_credential(String.t()) :: :ok | {:error, reason()}
  def delete_credential(name), do: request({:delete_credential, name})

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
        time_limit_s: Keyword.get(opts, :time_limit_s, 600),
        credentials: Keyword.get_lazy(opts, :credentials, &Credentials.default_path/0)
      },
      file: Keyword.get_lazy(opts, :file, &SourceFile.default_path/0),
      interval_ms: Keyword.get(opts, :interval_ms, @interval_ms),
      busy_ms: Keyword.get(opts, :busy_ms, @busy_ms),
      entries: %{},
      # The last use of each token: %{name => %{at: time, result: "ok" | "refused"}}.
      uses: %{},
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
    source = %{source | paused: entry != nil and entry.source.paused}

    with :ok <- known_credential(source.credential, state),
         :ok <- may_put(entry, source, state),
         {:ok, state} <- store(source, entry, state) do
      state = start_due(state)
      {:reply, {:ok, view(state.entries[source.name], state)}, state}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:load, parsed, dry_run?}, _from, state) do
    with {:ok, names} <- credential_names(state),
         {:ok, folders} <- list_root(state),
         {entries, report} = load_all(parsed, names, folders, state),
         :ok <- if(dry_run? or report.added == [], do: :ok, else: write(state, entries)) do
      state = if dry_run?, do: state, else: start_due(%{state | entries: entries})
      {:reply, {:ok, report}, state}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:update, name}, _from, state) do
    case state.entries do
      %{^name => %{source: %{paused: true}}} ->
        {:reply, conflict("#{name} is paused; resume it first"), state}

      %{^name => entry} ->
        state = start_due(put_entry(state, due_now(entry)))
        {:reply, {:ok, view(state.entries[name], state)}, state}

      _ ->
        {:reply, unknown(name), state}
    end
  end

  def handle_call({:pause, name}, _from, state) do
    with %{^name => %{source: source} = entry} <- state.entries,
         :ok <- no_task(entry),
         :ok <- delete_clone(source, state),
         {:ok, state} <- set_paused(source, true, state) do
      {:reply, {:ok, view(state.entries[name], state)}, state}
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, unknown(name), state}
    end
  end

  def handle_call({:resume, name}, _from, state) do
    with %{^name => %{source: source}} <- state.entries,
         {:ok, state} <-
           if(source.paused, do: set_paused(source, false, state), else: {:ok, state}) do
      {:reply, {:ok, view(state.entries[name], state)}, state}
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, unknown(name), state}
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

  def handle_call(:credentials, _from, state) do
    case credential_names(state) do
      {:ok, names} -> {:reply, {:ok, Enum.map(names, &credential_view(&1, state))}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:put_credential, name, token}, _from, state) do
    case Credentials.put(state.git.credentials, name, token) do
      :ok ->
        state = %{state | uses: Map.delete(state.uses, name)}

        state =
          name
          |> users(state)
          |> Enum.reduce(state, &put_entry(&2, due_now(&2.entries[&1])))
          |> start_due()

        {:reply, :ok, state}

      {:error, message} ->
        {:reply, {:error, {:io, message}}, state}
    end
  end

  def handle_call({:delete_credential, name}, _from, state) do
    with {:ok, names} <- credential_names(state),
         {:stored, true} <- {:stored, name in names},
         {:users, []} <- {:users, users(name, state)},
         :ok <- Credentials.delete(state.git.credentials, name) do
      {:reply, :ok, start_due(%{state | uses: Map.delete(state.uses, name)})}
    else
      {:stored, false} ->
        {:reply, {:error, {:not_found, "no token named #{name}"}}, state}

      {:users, users} ->
        {:reply, conflict("the token #{name} is used by #{Enum.join(users, ", ")}"), state}

      {:error, message} when is_binary(message) ->
        {:reply, {:error, {:io, message}}, state}

      {:error, _} = error ->
        {:reply, error, state}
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
  # Tokens
  # ---------------------------------------------------------------------------

  defp credential_names(state) do
    with {:error, message} <- Credentials.names(state.git.credentials),
         do: {:error, {:io, message}}
  end

  defp known_credential(nil, _state), do: :ok

  defp known_credential(name, state) do
    with {:ok, names} <- credential_names(state) do
      if name in names, do: :ok, else: {:error, {:invalid, "no token named #{name} is stored"}}
    end
  end

  defp users(credential, state) do
    for {name, %{source: %{credential: ^credential}}} <- Enum.sort(state.entries), do: name
  end

  defp credential_view(name, state),
    do: %{name: name, projects: users(name, state), last_use: state.uses[name]}

  defp record_use(state, %{using: name}, {:error, {:refused, _}}) when name != nil,
    do: put_in(state.uses[name], %{at: DateTime.utc_now(), result: "refused"})

  defp record_use(state, %{using: name}, {:ok, _}) when name != nil,
    do: put_in(state.uses[name], %{at: DateTime.utc_now(), result: "ok"})

  defp record_use(state, _entry, _result), do: state

  # ---------------------------------------------------------------------------
  # List
  # ---------------------------------------------------------------------------

  defp may_put(nil, source, state) do
    with {:ok, folders} <- list_root(state) do
      if named?(folders ++ Map.keys(state.entries), source.name),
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

  defp load_all(parsed, names, folders, state) do
    report = %{added: [], skipped: [], refused: [], missing_tokens: []}

    {entries, report} =
      Enum.reduce(parsed, {state.entries, report}, &load_one(&1, folders, &2))

    wanted = for name <- report.added, token = entries[name].source.credential, do: token
    missing = wanted |> Enum.reject(&(&1 in names)) |> Enum.uniq() |> Enum.sort()

    {entries,
     %{
       report
       | added: Enum.reverse(report.added),
         skipped: Enum.reverse(report.skipped),
         refused: Enum.reverse(report.refused),
         missing_tokens: missing
     }}
  end

  defp load_one({:refused, name, message}, _folders, {entries, report}),
    do: {entries, refuse(report, name, message)}

  defp load_one({:ok, %{name: name} = source}, folders, {entries, report}) do
    cond do
      named?(Map.keys(entries), name) ->
        {entries, %{report | skipped: [name | report.skipped]}}

      named?(folders, name) ->
        {entries, refuse(report, name, "a folder named #{name} already exists")}

      true ->
        {Map.put(entries, name, new_entry(source)), %{report | added: [name | report.added]}}
    end
  end

  defp refuse(report, name, message),
    do: %{report | refused: [%{name: name, error: message} | report.refused]}

  defp named?(names, name) do
    wanted = String.downcase(name)
    Enum.any?(names, &(String.downcase(&1) == wanted))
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

  # Nothing known of the clone holds any longer, so the entry starts anew.
  defp set_paused(source, paused?, state) do
    changed = put_entry(state, new_entry(%{source | paused: paused?}))
    with :ok <- write(state, changed.entries), do: {:ok, start_due(changed)}
  end

  defp write(state, entries) do
    sources = entries |> Enum.sort() |> Enum.map(fn {_, entry} -> entry.source end)
    with {:error, message} <- SourceFile.write(state.file, sources), do: {:error, {:io, message}}
  end

  defp no_task(%{task: nil}), do: :ok
  defp no_task(entry), do: conflict("#{entry.source.name} is being updated; try again later")

  # Everything held for the source on disk and in memory; nothing when a part
  # of it is in use. The index is dropped first: a later write of it would
  # create the folder again.
  defp delete_clone(source, state) do
    path = Git.folder(state.git, source.name)
    File.rm_rf(Git.temporary_folder(state.git, source.name))

    case Git.ownership(state.git, source) do
      :foreign ->
        conflict("#{path} is not a clone made by Giulia; its files are left alone")

      _absent_or_own ->
        result =
          Indexer.unless_compiling(path, fn ->
            with :ok <- forget(path), do: delete_folders([path | Indexer.compiled_folders(path)])
          end)

        if result == :in_progress,
          do: conflict("#{source.name} is being scanned; try again later"),
          else: result
    end
  end

  defp delete_folders(folders) do
    Enum.reduce_while(folders, :ok, fn folder, :ok ->
      case File.rm_rf(folder) do
        {:ok, _} ->
          {:cont, :ok}

        {:error, reason, file} ->
          {:halt, {:error, {:io, "cannot delete #{file}: #{:file.format_error(reason)}"}}}
      end
    end)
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
  # change. again?: asked for while a task was running. using: the token the
  # last task was started with.
  defp new_entry(source) do
    %{
      source: source,
      commit: nil,
      default_branch: nil,
      last_update: nil,
      error: nil,
      refused?: false,
      using: nil,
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
        default_branch: if(own?, do: Git.default_branch(state.git, path)),
        scan?: not Giulia.Persistence.Store.cached?(path)
    }
  end

  defp due_now(entry), do: %{entry | due: now(), failures: 0, again?: entry.task != nil}

  defp start_due(state) do
    running = Enum.count(state.entries, fn {_, entry} -> entry.task != nil end)

    {due, later} =
      state.entries
      |> Map.values()
      |> Enum.filter(&(&1.task == nil and not &1.source.paused))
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

    %{entry | task: task.ref, using: source.credential, again?: false}
  end

  defp finish(state, ref, result) do
    case Enum.find(state.entries, fn {_, entry} -> entry.task == ref end) do
      nil ->
        state

      {_name, entry} ->
        entry = finished(%{entry | task: nil}, result, state)
        entry = if entry.again?, do: %{due_now(entry) | again?: false}, else: entry
        start_due(put_entry(record_use(state, entry, result), entry))
    end
  end

  defp finished(entry, {:ok, result}, state) do
    wait = if result.scan?, do: state.busy_ms, else: state.interval_ms

    Map.merge(%{entry | error: nil, refused?: false, failures: 0, due: now() + wait}, %{
      commit: result.commit,
      default_branch: result.default_branch,
      analysable: result.analysable,
      scan?: result.scan?,
      last_update: DateTime.utc_now()
    })
  end

  defp finished(entry, :busy, state), do: %{entry | due: now() + state.busy_ms}

  defp finished(entry, {:error, {:refused, message}}, state),
    do: %{finished(entry, {:error, message}, state) | refused?: true}

  defp finished(entry, {:error, message}, state) do
    failures = entry.failures + 1
    wait = min(state.interval_ms * Integer.pow(2, min(failures, 20)), @max_interval_ms)
    Logger.warning("Project source #{entry.source.name}: #{message}")
    %{entry | error: message, refused?: false, failures: failures, due: now() + wait}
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

      {:ok,
       %{
         commit: commit,
         default_branch: Git.default_branch(git, path),
         analysable: analysable,
         scan?: owed? and not scan(path, change)
       }}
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
      followed_branch: entry.source.branch || entry.default_branch,
      credential: entry.source.credential,
      paused: entry.source.paused,
      path: Git.folder(state.git, entry.source.name),
      state: state_of(entry),
      commit: entry.commit,
      analysable: entry.analysable,
      last_update: entry.last_update,
      next_update: next_update(entry),
      error: entry.error
    }

    if entry.analysable == false,
      do: Map.put(view, :accepted_markers, Indexer.project_markers()),
      else: view
  end

  defp next_update(%{source: %{paused: true}}), do: nil

  defp next_update(entry),
    do: DateTime.add(DateTime.utc_now(), max(entry.due - now(), 0), :millisecond)

  defp state_of(%{source: %{paused: true}}), do: "paused"
  defp state_of(%{task: nil, error: nil, last_update: nil}), do: "waiting"
  defp state_of(%{task: nil, error: nil}), do: "up_to_date"
  defp state_of(%{task: nil, refused?: true}), do: "access_refused"
  defp state_of(%{task: nil}), do: "failed"
  defp state_of(%{commit: nil}), do: "cloning"
  defp state_of(_entry), do: "updating"

  # Asked outside the process, which the Indexer must never hold up.
  defp with_scan(%{state: "up_to_date"} = view),
    do: if(scanning?(view.path), do: %{view | state: "scanning"}, else: view)

  defp with_scan(view), do: view
end
