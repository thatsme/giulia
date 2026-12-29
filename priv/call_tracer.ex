defmodule GiuliaCallTracer do
  @moduledoc """
  Compile tracer that writes what the compiler resolved, one file per source
  file compiled, into the folder named by `GIULIA_TRACE_DIR`.

  It runs inside the `mix compile` of the analysed project, loaded with
  `elixir -r`, and is not part of the daemon's own code. An event is
  `{kind, module, name, arity, caller_module, caller_function, line}`;
  `caller_function` is `nil` in a module body, `name` and `arity` are `nil`
  for a reference to a module.

  `line` is a line of the file being compiled, or `nil`. The compiler also
  gives lines of other files, for functions that a macro brings in: with their
  file (`quote location: :keep`, a template under `@file`), or without it (a
  template compiled into a quote), and 0. So a line is given only when it holds:

    * in a function that the file defines with a plain `def`, a line of the
      file, unless it is before the function and does not name the reference;
    * in a function that a macro call defines (`use`, `embed_templates`, a
      route), a line that names the reference or begins a clause, else the line
      of the call, which the compiler keeps with the definition; always the
      latter when one of the function's lines is after the end of the file;
    * never one that brings nothing in: the start of a module
      (`@before_compile`) or a comment, also when it has the name; a function
      head with only variables; a definition for its `@on_definition` hook; a
      lone `end`;
    * never one of another file.

  Beside the events it writes the files a module is made of: its
  `@external_resource` files and the templates whose lines the compiler gives,
  with the references in those templates.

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
    Process.put(@key, %{
      file: env.file,
      lines: lines(env.file),
      definitions: %{},
      resources: [],
      events: []
    })

    write_paths()
  end

  def trace(:stop, _env) do
    case Process.delete(@key) do
      nil -> :ok
      state -> write(state)
    end
  end

  def trace({:on_module, _bytecode, _options}, env) do
    case Process.get(@key) do
      nil ->
        :ok

      state ->
        definitions =
          for definition <- Module.definitions_in(env.module),
              {:v1, _kind, meta, clauses} <- [Module.get_definition(env.module, definition)],
              into: state.definitions,
              do: {{env.module, definition}, clause_lines(meta, clauses)}

        resources = List.wrap(Module.get_attribute(env.module, :external_resource))
        resources = Enum.map(resources, &Path.expand/1) ++ state.resources
        Process.put(@key, %{state | definitions: definitions, resources: resources})
        :ok
    end
  end

  def trace({_kind, _meta, module, _name, _arity}, _env) when module in @skipped, do: :ok

  def trace({kind, meta, module, name, arity}, env) when kind in @remote,
    do: add({kind, module, name, arity}, meta, env)

  def trace({kind, meta, name, arity}, env) when kind in @local,
    do: add({kind, env.module, name, arity}, meta, env)

  def trace({:alias_reference, meta, module}, env),
    do: add({:alias_reference, module, nil, nil}, meta, env)

  def trace({:struct_expansion, meta, module, _keys}, env),
    do: add({:struct_expansion, module, nil, nil}, meta, env)

  def trace({:alias, meta, module, _as, _opts}, env),
    do: add({:alias, module, nil, nil}, meta, env)

  def trace({kind, meta, module, _opts}, env) when kind in [:import, :require],
    do: add({kind, module, nil, nil}, meta, env)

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

  defp add({kind, module, name, arity}, meta, env) do
    case Process.get(@key) do
      nil ->
        in_type(kind, module, meta, env)

      state ->
        line = Keyword.get(meta, :line, env.line)
        event = {kind, module, name, arity, env.module, env.function, line}
        Process.put(@key, %{state | events: [{event, env.file} | state.events]})
        :ok
    end
  end

  # The compiler expands types in a process of its own, where the file's state
  # is not. Such a reference is a trace by itself, for the same file.
  defp in_type(kind, module, meta, env) when kind in [:alias_reference, :struct_expansion] do
    if env.module && Module.open?(env.module) do
      line = Keyword.get(meta, :line, env.line)
      text = text(line, %{lines: lines(env.file)})
      type? = text =~ ~r/^\s*(use|@(type|typep|opaque|spec|callback|macrocallback))\b/
      line = if type? or names?(text, module, nil), do: line
      event = {kind, module, nil, nil, env.module, env.function, line}
      write_trace(env.file, %{events: [event], templates: [], resources: []})
    end

    :ok
  end

  defp in_type(_kind, _module, _meta, _env), do: :ok

  defp clause_lines(meta, []), do: [meta[:line]]

  defp clause_lines(_meta, clauses),
    do: clauses |> Enum.map(fn {meta, _, _, _} -> meta[:line] end) |> Enum.uniq()

  defp events(state) do
    longer =
      for {{_, _, _, _, caller, function, line}, file} <- state.events,
          file == state.file and line > tuple_size(state.lines),
          into: MapSet.new(),
          do: {caller, function}

    for {event, file} <- state.events do
      {_, module, name, _, caller, function, line} = event
      begins = Map.get(state.definitions, {caller, function}, [])
      own? = file == state.file and {caller, function} not in longer
      line = if own?, do: line, else: 0
      names? = &names?(text(&1, state), module, name)
      put_elem(event, 6, line(line, name, begins, names?, state))
    end
  end

  defp line(_line, :__on_definition__, _begins, _names?, _state), do: nil

  defp line(line, _name, begins, names?, state) do
    cond do
      line > 0 and names?.(line) -> line
      begins == [] or Enum.any?(begins, &plain?(&1, state)) -> own_line(line, begins, state)
      line in begins -> own_line(line, begins, state)
      true -> call_line(line, begins, state)
    end
  end

  # Before the function only a `use` counts: it can define one that the file
  # then defines again.
  defp own_line(line, begins, state) do
    text = text(line, state)
    before? = begins != [] and line < Enum.min(begins) and not (text =~ ~r/^\s*use\b/)
    if before? or text =~ ~r/^\s*defimpl\b/ or nothing_there?(text), do: nil, else: line
  end

  # The start of a module, the head of a function with only variables, a
  # comment, or a line without a word but `end`.
  defp nothing_there?(text) do
    module_or_comment?(text) or
      text =~ ~r/^\s*def(p|macrop?)?\s+\w+[?!]?(\([\w\s,]*\))?(\s+do)?\s*$/ or
      text =~ ~r/^\W*(end\b\W*)*$/
  end

  defp module_or_comment?(text), do: text =~ ~r/^\s*(def(module|protocol)\b.*\bdo\s*(#.*)?$|#)/

  defp call_line(line, begins, state) do
    before = Enum.filter(begins, &(&1 <= line and line <= tuple_size(state.lines)))

    case {begins, before} do
      {[only], _} -> own_line(only, [], state)
      {_, [_ | _]} -> own_line(Enum.max(before), [], state)
      _ -> nil
    end
  end

  # A function of the file itself, not one that a macro call there defines.
  defp plain?(line, state), do: text(line, state) =~ ~r/^\s*def(p|macrop?)?\b/

  defp text(line, %{lines: lines}) when line in 1..tuple_size(lines)//1, do: elem(lines, line - 1)
  defp text(_line, _state), do: ""

  # The line has the name as a whole word (`Router` is not in `Routers`), and not
  # as the name of what the line defines.
  defp names?(text, module, nil),
    do: word?(text, module |> inspect() |> String.split(".") |> List.last())

  defp names?(text, _module, name), do: word?(text, to_string(name))

  defp word?(text, name) do
    before = if name =~ ~r/^\w/, do: "(?<!\\w)", else: ""
    behind = if name =~ ~r/\w$/, do: "(?![\\w?!])", else: ""
    text = Regex.replace(~r/^(\s*def(p|macrop?)?\s+)\w+[?!]?/, text, "\\1")

    not module_or_comment?(text) and
      text =~ Regex.compile!(before <> Regex.escape(name) <> behind)
  end

  # The references in files that are not Elixir modules: templates.
  defp in_templates(state) do
    places =
      for {{_, module, _, _, caller, _, line}, file} <- state.events,
          file != state.file and template?(file),
          uniq: true,
          do: {module, caller, file, line}

    texts = for {_, _, file, _} <- places, uniq: true, into: %{}, do: {file, lines(file)}
    Enum.filter(places, fn {_, _, file, line} -> text(line, %{lines: texts[file]}) =~ ~r/\S/ end)
  end

  defp lines(file) do
    case File.read(file) do
      {:ok, text} -> text |> String.split("\n") |> List.to_tuple()
      {:error, _reason} -> {}
    end
  end

  defp template?(file),
    do: Path.type(file) == :absolute and Path.extname(file) not in [".ex", ".exs"]

  defp write(state) do
    templates = in_templates(state)
    others = for {_event, file} <- state.events, template?(file), do: file
    resources = Enum.uniq(state.resources ++ others)

    write_trace(state.file, %{
      events: Enum.uniq(events(state)),
      templates: templates,
      resources: resources
    })
  end

  defp write_trace(file, trace) do
    name = "#{System.os_time()}-#{System.unique_integer([:positive])}.trace"

    "GIULIA_TRACE_DIR"
    |> System.fetch_env!()
    |> Path.join(name)
    |> File.write!(:erlang.term_to_binary({file, trace}, compressed: 1))
  end
end
