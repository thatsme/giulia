defmodule GiuliaCallTracer do
  @moduledoc """
  Compile tracer that writes what the compiler resolved, one file per source
  file compiled, into the folder named by `GIULIA_TRACE_DIR`.

  It runs inside the `mix compile` of the analysed project, loaded with
  `elixir -r`, and is not part of the daemon's own code. An event is
  `{kind, module, name, arity, caller_module, caller_function, line}`;
  `caller_function` is `nil` in a module body, `name` and `arity` are `nil`
  for a reference to a module. `line` is a line of the file being compiled.

  It also writes the folder and the `elixirc_paths` of each application whose
  files are compiled, as its `mix.exs` gives them for the present `MIX_ENV`.
  """

  @remote [:remote_function, :remote_macro, :imported_function, :imported_macro]
  @local [:local_function, :local_macro]
  @key :giulia_call_tracer
  # Called by almost every expression, never a project module.
  @skipped [
    Kernel,
    Kernel.LexicalTracker,
    Kernel.Utils,
    Module,
    :erlang,
    :elixir_def,
    :elixir_module
  ]

  @spec trace(tuple() | atom(), Macro.Env.t()) :: :ok
  def trace(:start, env) do
    Process.put(@key, {env.file, []})
    write_paths()
  end

  def trace(:stop, _env) do
    case Process.delete(@key) do
      nil -> :ok
      {file, events} -> write(file, events)
    end
  end

  def trace({_kind, _meta, module, _name, _arity}, _env) when module in @skipped, do: :ok

  def trace({kind, meta, module, name, arity}, env) when kind in @remote,
    do: add({kind, module, name, arity, env.module, env.function, line(meta, env)})

  def trace({kind, meta, name, arity}, env) when kind in @local,
    do: add({kind, env.module, name, arity, env.module, env.function, line(meta, env)})

  def trace({:alias_reference, meta, module}, env),
    do: add({:alias_reference, module, nil, nil, env.module, env.function, line(meta, env)})

  def trace({:struct_expansion, meta, module, _keys}, env),
    do: add({:struct_expansion, module, nil, nil, env.module, env.function, line(meta, env)})

  def trace({:alias, meta, module, _as, _opts}, env),
    do: add({:alias, module, nil, nil, env.module, env.function, line(meta, env)})

  def trace({kind, meta, module, _opts}, env) when kind in [:import, :require],
    do: add({kind, module, nil, nil, env.module, env.function, line(meta, env)})

  def trace(_event, _env), do: :ok

  # The application being compiled is the current Mix project, and its folder
  # the current one.
  defp write_paths do
    folder = File.cwd!()
    name = :sha256 |> :crypto.hash(folder) |> Base.encode16()
    file = "GIULIA_TRACE_DIR" |> System.fetch_env!() |> Path.join(name <> ".paths")

    unless File.exists?(file) do
      paths = Enum.map(Mix.Project.config()[:elixirc_paths], &Path.expand(&1, folder))
      File.write!(file, :erlang.term_to_binary({folder, paths}))
    end

    :ok
  end

  # In code from another file (`quote location: :keep`, `@file`) the metadata has
  # the lines of that file, and `env.line` the line that brings the code in.
  defp line(meta, env) do
    case Process.get(@key) do
      {file, _events} when file != env.file -> env.line
      _ -> Keyword.get(meta, :line) || env.line
    end
  end

  defp add(event) do
    case Process.get(@key) do
      nil -> :ok
      {file, events} -> Process.put(@key, {file, [event | events]})
    end

    :ok
  end

  defp write(file, events) do
    name = "#{System.os_time()}-#{System.unique_integer([:positive])}.trace"

    "GIULIA_TRACE_DIR"
    |> System.fetch_env!()
    |> Path.join(name)
    |> File.write!(:erlang.term_to_binary({file, Enum.uniq(events)}, compressed: 1))
  end
end
