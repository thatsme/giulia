defmodule Giulia.MCP.Dispatch.Discovery do
  @moduledoc """
  MCP dispatch handlers for the `discovery_*` tool family.

  These tools introspect the registered routers and surface skill metadata
  back to clients — the same data MCP itself consumes for `tools/list`.
  """

  # Reached only by name: MCP.Server maps a tool name to a function here
  # via String.to_existing_atom + apply/3, which static analysis cannot follow.
  Module.register_attribute(__MODULE__, :dead_code_ignore, persist: true)
  @dead_code_ignore true

  import Giulia.MCP.Dispatch.Helpers

  alias Giulia.Intelligence.BundledDocs
  alias Giulia.MCP.Dispatch.Intelligence
  alias Giulia.MCP.ToolSchema

  @spec skills(map()) :: {:ok, map()}
  def skills(args) do
    skills =
      ToolSchema.routers()
      |> Enum.flat_map(& &1.__skills__())

    filtered =
      case args["category"] do
        nil -> skills
        cat -> Enum.filter(skills, &(&1.category == cat))
      end

    {:ok, %{skills: filtered, count: length(filtered)}}
  end

  @spec categories(map()) :: {:ok, map()}
  def categories(_args) do
    categories =
      ToolSchema.routers()
      |> Enum.flat_map(& &1.__skills__())
      |> Enum.group_by(& &1.category)
      |> Enum.map(fn {cat, skills} -> %{category: cat, count: length(skills)} end)
      |> Enum.sort_by(& &1.category)

    {:ok, %{categories: categories, total: length(categories)}}
  end

  @spec search(map()) :: {:ok, map()} | {:error, String.t()}
  def search(args) do
    with {:ok, q} <- require_param(args, "q") do
      q_lower = String.downcase(q)

      matches =
        ToolSchema.routers()
        |> Enum.flat_map(& &1.__skills__())
        |> Enum.filter(fn skill -> String.contains?(String.downcase(skill.intent), q_lower) end)

      {:ok, %{skills: matches, count: length(matches), query: q}}
    end
  end

  @spec docs(map()) :: {:ok, map()} | {:error, String.t()}
  def docs(args) do
    case args["name"] do
      name when name in [nil, ""] ->
        {:ok, %{docs: BundledDocs.list(), build: Giulia.Version.build()}}

      name ->
        case BundledDocs.fetch(name, args["sha256"]) do
          {:ok, doc} ->
            {:ok, doc}

          {:error, :unknown_doc} ->
            {:error,
             "unknown document: #{name} (available: #{Enum.join(BundledDocs.names(), ", ")})"}
        end
    end
  end

  @spec report_rules(map()) :: {:ok, map()}
  def report_rules(args), do: Intelligence.report_rules(args)
end
