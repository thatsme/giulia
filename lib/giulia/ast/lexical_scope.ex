defmodule Giulia.AST.LexicalScope do
  @moduledoc """
  The name-resolution scope in effect at a point of an Elixir source file:
  the enclosing module, aliases, imports and `use` directives.

  Mirrors the compiler's lexical rules. A directive applies from where it
  appears to the end of the enclosing block, which for a module-level
  directive includes modules nested after it. Callers walk the AST and
  thread the scope through sibling statements with `apply_directive/2`;
  a scope derived for a nested construct is discarded when the construct
  ends.

  `alias A.B` and `require A.B, as: C` register a short name; `as:` wins
  over the last segment. `__MODULE__` expands to the enclosing module.
  Imports keep their `only:`/`except:` selectors in the form produced by
  `Giulia.AST.Extraction.directive_info/1`.
  """

  alias Giulia.AST.Extraction

  @type import_spec :: %{
          module: String.t(),
          only: [String.t()] | String.t() | nil,
          except: [String.t()] | String.t() | nil
        }

  @type t :: %{
          module: String.t() | nil,
          aliases: %{String.t() => String.t()},
          imports: [import_spec()],
          uses: [String.t()]
        }

  @directives [:alias, :import, :use, :require]

  @doc "An empty scope outside any module."
  @spec new() :: t()
  def new, do: %{module: nil, aliases: %{}, imports: [], uses: []}

  @doc "Whether `node` is an `alias`/`import`/`use`/`require` directive."
  @spec directive?(Macro.t()) :: boolean()
  def directive?({directive, _, args}) when directive in @directives and is_list(args),
    do: true

  def directive?(_), do: false

  @doc """
  The scope after `node`, when `node` is a directive; otherwise `scope`.
  Directives that cannot be resolved statically (a non-literal `as:`)
  leave the scope unchanged.
  """
  @spec apply_directive(Macro.t(), t()) :: t()
  def apply_directive(node, scope) do
    case Extraction.directive_info(node) do
      {:ok, info} -> add_directive(scope, info)
      {:ok_multi, infos} -> Enum.reduce(infos, scope, &add_directive(&2, &1))
      :skip -> scope
    end
  end

  @doc """
  `scope` extended with every directive found anywhere in `body`. An
  approximation of lexical order for callers that do not walk the body
  statement by statement.
  """
  @spec with_body_directives(t(), Macro.t()) :: t()
  def with_body_directives(scope, body) do
    {_body, scope} =
      Macro.prewalk(body, scope, fn node, acc ->
        if directive?(node), do: {node, apply_directive(node, acc)}, else: {node, acc}
      end)

    scope
  end

  @doc """
  The scope after `node`, when `node` is a `defmodule` nested in the scope's
  module; otherwise `scope`. `defmodule Inner` in `Outer` makes `Inner` an
  alias of `Outer.Inner` (the first segment, for a dotted name).
  """
  @spec alias_nested_module(Macro.t(), t()) :: t()
  def alias_nested_module({:defmodule, _, [{:__aliases__, _, [first | _]} | _]}, scope)
      when is_atom(first) and is_binary(scope.module) do
    short = Atom.to_string(first)
    put_in(scope, [:aliases, short], "#{scope.module}.#{short}")
  end

  def alias_nested_module(_node, scope), do: scope

  @doc """
  Full module name for `name` as written in `scope`: `__MODULE__`-relative
  names expand against the enclosing module, and the first segment is
  resolved through the scope's aliases.
  """
  @spec expand(String.t(), t()) :: String.t()
  def expand(name, scope) do
    case String.split(name, ".", parts: 2) do
      ["__MODULE__"] -> scope.module || name
      ["__MODULE__", rest] -> if scope.module, do: "#{scope.module}.#{rest}", else: name
      _ -> resolve_alias_prefix(name, scope.aliases)
    end
  end

  @doc """
  Resolve the first segment of a dotted module name through an alias map
  (`%{short => full}`): `Ingestion.Request` with `Ingestion` aliased to
  `MyApp.Ingestion` becomes `MyApp.Ingestion.Request`.
  """
  @spec resolve_alias_prefix(String.t(), %{String.t() => String.t()}) :: String.t()
  def resolve_alias_prefix(raw_mod, alias_map) do
    case String.split(raw_mod, ".", parts: 2) do
      [first] ->
        Map.get(alias_map, first, raw_mod)

      [first, rest] ->
        case Map.get(alias_map, first) do
          nil -> raw_mod
          full -> "#{full}.#{rest}"
        end
    end
  end

  @doc """
  Whether an import admits `name/arity`. Kind selectors (`"functions"`,
  `"macros"`) and non-literal options admit every name; `"sigils"` admits
  `sigil_*` names only.
  """
  @spec import_admits?(import_spec(), atom() | String.t(), non_neg_integer()) :: boolean()
  def import_admits?(spec, name, arity) do
    signature = "#{name}/#{arity}"

    only_ok =
      case spec.only do
        list when is_list(list) -> signature in list
        "sigils" -> String.starts_with?(to_string(name), "sigil_")
        _ -> true
      end

    except_ok =
      case spec.except do
        list when is_list(list) -> signature not in list
        _ -> true
      end

    only_ok and except_ok
  end

  defp add_directive(scope, %{type: type, module: module} = info)
       when type in [:alias, :require] do
    full = expand(module, scope)

    case Map.get(info, :as) do
      "unresolved" -> scope
      nil when type == :require -> scope
      nil -> put_in(scope, [:aliases, full |> String.split(".") |> List.last()], full)
      short -> put_in(scope, [:aliases, short], full)
    end
  end

  defp add_directive(scope, %{type: :import, module: module} = info) do
    spec = %{
      module: expand(module, scope),
      only: Map.get(info, :only),
      except: Map.get(info, :except)
    }

    %{scope | imports: scope.imports ++ [spec]}
  end

  defp add_directive(scope, %{type: :use, module: module}),
    do: %{scope | uses: scope.uses ++ [expand(module, scope)]}

  defp add_directive(scope, _info), do: scope
end
