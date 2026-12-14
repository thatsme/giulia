defmodule Giulia.Knowledge.UndefinedCalls.Using do
  @moduledoc """
  What a `use` (or `@before_compile`) brings into a module, for
  undefined-call checking from source.

  A *contribution* is what a quoted body injects: function definitions,
  directives (`import`, `alias`, `require`, nested `use`) with their module
  names already resolved, `@before_compile` hooks, and gaps where the body
  cannot be read statically.

  Two sources:

    * **Project modules** — the union of the `quote` bodies of
      `defmacro __using__` (or `__before_compile__`, or the `using` blocks of
      an `ExUnit.CaseTemplate`). Aliases inside a quote resolve where the
      quote is written, as the compiler's alias hygiene does; `__MODULE__`
      stays relative to the module that uses it, and
      `unquote(__MODULE__)` names the defining module. A statement-level
      `unquote` is a gap, as is a `__using__` without any `quote`.
    * **Elixir and OTP modules** — `X."MACRO-__using__"/2` is called in this
      VM with a stub environment. Only modules whose `.beam` is under the
      Elixir or OTP install root are trusted; the module atom is created
      only after that check. A dependency of the analysed project is never
      expanded here: its code in this VM would be the daemon's, not the
      project's. Its source is read instead
      (`Giulia.Knowledge.UndefinedCalls.Dependencies`).

  Expansions and export lists come from the daemon's Elixir and OTP
  versions, which may differ from the analysed project's.
  """

  alias Giulia.AST.Extraction
  alias Giulia.AST.LexicalScope

  @type contribution :: %{
          defs: [map()],
          directives: [map()],
          before_compile: [String.t()],
          gaps: [%{cause: String.t(), subject: String.t()}]
        }

  @expansion_timeout 5_000
  @stub_module :"Elixir.Giulia.Knowledge.UndefinedCalls.Using.Stub"

  @doc "An empty contribution."
  @spec empty() :: contribution()
  def empty, do: %{defs: [], directives: [], before_compile: [], gaps: []}

  @doc "Concatenate contributions."
  @spec merge([contribution()]) :: contribution()
  def merge(contributions) do
    Enum.reduce(contributions, empty(), fn c, acc ->
      %{
        defs: acc.defs ++ c.defs,
        directives: acc.directives ++ c.directives,
        before_compile: acc.before_compile ++ c.before_compile,
        gaps: Enum.uniq(acc.gaps ++ c.gaps)
      }
    end)
  end

  @doc """
  Contribution of one quoted body. `scope` is the lexical scope where the
  quote is written; `origin` names the module whose macro returns it.
  """
  @spec from_quote(Macro.t(), LexicalScope.t(), String.t()) :: contribution()
  def from_quote(body, scope, origin) do
    stmts = statements(body)
    {defs, def_gaps} = Extraction.extract_definitions(body)

    Enum.reduce(
      stmts,
      %{empty() | defs: defs, gaps: Enum.map(def_gaps, &gap(&1.kind, origin))},
      fn
        {unquote_kind, _, _}, acc when unquote_kind in [:unquote, :unquote_splicing] ->
          %{acc | gaps: Enum.uniq([gap("unquote_in_using", origin) | acc.gaps])}

        {:@, _, [{:before_compile, _, [target]}]}, acc ->
          %{acc | before_compile: acc.before_compile ++ [quoted_module(target, scope, origin)]}

        stmt, acc ->
          case directive(stmt, scope, origin) do
            {:ok, infos} -> %{acc | directives: acc.directives ++ infos}
            :skip -> acc
          end
      end
    )
  end

  @doc """
  The module atom for a module name, when its `.beam` is under the Elixir
  or OTP install root.
  """
  @spec trusted_module(String.t()) :: {:ok, module()} | :not_trusted
  def trusted_module(""), do: :not_trusted

  def trusted_module(name) when is_binary(name) do
    beam_name = if erlang_name?(name), do: name, else: "Elixir." <> name

    # The atom is read from the .beam header, and only for a file under the
    # install roots: no atom is created from the analysed source.
    with path when is_list(path) <- :code.where_is_file(String.to_charlist(beam_name <> ".beam")),
         true <- under_install_root?(List.to_string(path)),
         info when is_list(info) <- :beam_lib.info(path),
         module when is_atom(module) <- Keyword.get(info, :module),
         true <- Code.ensure_loaded?(module) do
      {:ok, module}
    else
      _ -> :not_trusted
    end
  end

  @doc """
  Exported `{name, arity}` (functions and macros) of a trusted module.
  """
  @spec exports(String.t()) :: {:ok, MapSet.t({atom(), non_neg_integer()})} | :not_trusted
  def exports(name) do
    case trusted_module(name) do
      {:ok, module} ->
        if function_exported?(module, :__info__, 1) do
          {:ok, MapSet.new(module.__info__(:functions) ++ module.__info__(:macros))}
        else
          {:ok, MapSet.new(module.module_info(:exports))}
        end

      :not_trusted ->
        :not_trusted
    end
  end

  @doc """
  Expand `use name, opts` for a trusted module. `opts_source` is the
  option expression as source text (`nil` for none). Runs under a
  supervised task with a timeout; any raise, throw, exit or timeout is an
  error naming its kind.
  """
  @spec expand_stdlib(String.t(), String.t() | nil, pos_integer() | 0) ::
          {:ok, contribution()} | {:error, String.t()} | :not_trusted
  def expand_stdlib(name, opts_source, timeout \\ @expansion_timeout) do
    with {:ok, module} <- trusted_module(name),
         true <- macro_exported?(module, :__using__, 1) do
      expand_module(module, parse_opts(opts_source), name, timeout)
    else
      :not_trusted -> :not_trusted
      false -> {:ok, empty()}
    end
  end

  @doc """
  Call `module."MACRO-__using__"/2` with quoted `opts` and a stub
  environment, under `Giulia.TaskSupervisor` with `timeout` ms. The caller
  is responsible for having established that `module` is trusted.
  """
  @spec expand_module(module(), Macro.t(), String.t(), non_neg_integer()) ::
          {:ok, contribution()} | {:error, String.t()}
  def expand_module(module, opts, name, timeout) do
    task =
      Task.Supervisor.async_nolink(Giulia.TaskSupervisor, fn ->
        try do
          {:ok, apply(module, :"MACRO-__using__", [stub_env(), opts])}
        rescue
          e -> {:error, "raised #{inspect(e.__struct__)}"}
        catch
          kind, _ -> {:error, "#{kind}"}
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, ast}} -> {:ok, from_quote(ast, LexicalScope.new(), name)}
      {:ok, {:error, reason}} -> {:error, reason}
      {:exit, reason} -> {:error, "exited: #{inspect(reason)}"}
      nil -> {:error, "timed out after #{timeout} ms"}
    end
  end

  defp stub_env do
    %{Macro.Env.prune_compile_info(__ENV__) | module: @stub_module, function: nil, line: 1}
  end

  defp parse_opts(nil), do: []

  defp parse_opts(source) do
    case Code.string_to_quoted(source) do
      {:ok, quoted} -> quoted
      _ -> []
    end
  end

  # Flatten the statements of a quoted body, including nested blocks
  # (expansions are often `opts = ...; (stmt; stmt)`).
  defp statements({:__block__, _, stmts}) when is_list(stmts),
    do: Enum.flat_map(stmts, &statements/1)

  defp statements(stmt), do: [stmt]

  defp directive({kind, meta, [{:unquote, _, [{:__MODULE__, _, _}]} | rest]}, _scope, origin)
       when kind in [:import, :alias, :use, :require] do
    case Extraction.directive_info({kind, meta, [{:__aliases__, [], [:Placeholder]} | rest]}) do
      {:ok, info} -> {:ok, [%{info | module: origin}]}
      _ -> :skip
    end
  end

  defp directive(stmt, scope, _origin) do
    if LexicalScope.directive?(stmt) do
      case Extraction.directive_info(stmt) do
        {:ok, info} -> {:ok, [resolve_info(info, scope)]}
        {:ok_multi, infos} -> {:ok, Enum.map(infos, &resolve_info(&1, scope))}
        :skip -> :skip
      end
    else
      :skip
    end
  end

  # Alias hygiene: names resolve where the quote is written; `__MODULE__`
  # is the caller's and stays relative.
  defp resolve_info(%{module: module} = info, scope) do
    module = String.replace_prefix(module, "Elixir.", "")

    resolved =
      if String.starts_with?(module, "__MODULE__"),
        do: module,
        else: LexicalScope.resolve_alias_prefix(module, scope.aliases)

    %{info | module: resolved}
  end

  defp quoted_module({:unquote, _, [{:__MODULE__, _, _}]}, _scope, origin), do: origin

  defp quoted_module({:__aliases__, _, parts} = ast, scope, _origin) when is_list(parts) do
    case Extraction.directive_info({:import, [], [ast]}) do
      {:ok, info} -> resolve_info(info, scope).module
      _ -> "unresolved"
    end
  end

  defp quoted_module(atom, _scope, _origin) when is_atom(atom),
    do: String.replace_prefix(Atom.to_string(atom), "Elixir.", "")

  defp quoted_module(_ast, _scope, _origin), do: "unresolved"

  defp gap(kind, subject), do: %{cause: to_string(kind), subject: subject}

  defp erlang_name?(name), do: String.downcase(String.first(name)) == String.first(name)

  defp under_install_root?(path) do
    path = Path.expand(path)
    roots = [Path.dirname(to_string(:code.lib_dir(:elixir))), to_string(:code.root_dir())]
    Enum.any?(roots, &String.starts_with?(path, Path.expand(&1) <> "/"))
  end
end
