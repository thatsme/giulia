defmodule Giulia.Compiled.CallbackCheck do
  @moduledoc """
  Checks callback edges against what the loaded modules say of themselves.

  The records read behaviours and callbacks out of compiled files. This asks
  the runtime instead, so that an edge is not checked by the reading it came
  from: a separate `elixir` process loads the modules of the build and answers
  from `module_info/1` and `behaviour_info/1`. Nothing is loaded into the
  daemon and no application is started.

  Temporary, as `Giulia.Compiled.Comparison` is.
  """

  @type callback :: {String.t(), String.t(), String.t(), [non_neg_integer()]}
  @type failure :: %{behaviour: String.t(), function: String.t(), reason: String.t()}

  @script ~S"""
  [file] = System.argv()
  {paths, callbacks} = file |> File.read!() |> :erlang.binary_to_term()
  :code.add_pathsa(Enum.map(paths, &String.to_charlist/1))

  module = fn
    ":" <> name -> String.to_atom(name)
    name -> Module.concat([name])
  end

  plain = fn {name, arity} ->
    case to_string(name) do
      "MACRO-" <> macro -> {macro, arity - 1}
      name -> {name, arity}
    end
  end

  check = fn behaviour, implementer, name, arities ->
    attributes = implementer.module_info(:attributes)
    declared = attributes |> Keyword.take([:behaviour, :behavior]) |> Keyword.values() |> Enum.concat()
    wanted = MapSet.new(arities, &{name, &1})
    callbacks = MapSet.new(behaviour.behaviour_info(:callbacks), plain)
    exports = MapSet.new(implementer.module_info(:exports), plain)
    named = MapSet.intersection(wanted, callbacks)

    cond do
      behaviour not in declared -> "behaviour not declared"
      MapSet.size(named) == 0 -> "no such callback"
      MapSet.disjoint?(named, exports) -> "not defined"
      true -> :ok
    end
  end

  results =
    for {behaviour, implementer, name, arities} = callback <- callbacks do
      try do
        {callback, check.(module.(behaviour), module.(implementer), name, arities)}
      rescue
        error -> {callback, "not loaded: " <> inspect(error.__struct__)}
      end
    end

  File.write!(file, :erlang.term_to_binary(results))
  """

  @doc """
  The callbacks among `callbacks`, `{behaviour, module, name, arities}`, that
  the modules compiled into `ebin_dirs` do not confirm. `arities` are those the
  function answers to, default arguments included.
  """
  @spec failures([callback()], [String.t()]) :: {:ok, [failure()]} | {:error, String.t()}
  def failures([], _ebin_dirs), do: {:ok, []}

  def failures(callbacks, ebin_dirs) do
    file = Path.join(System.tmp_dir!(), "giulia_callbacks_#{System.unique_integer([:positive])}")
    File.write!(file, :erlang.term_to_binary({ebin_dirs, callbacks}))

    try do
      case System.cmd("elixir", ["-e", @script, file], stderr_to_stdout: true) do
        {_output, 0} -> {:ok, file |> File.read!() |> :erlang.binary_to_term() |> failed()}
        {_output, exit_code} -> {:error, "the check exited with #{exit_code}"}
      end
    after
      File.rm(file)
    end
  end

  defp failed(results) do
    for {{behaviour, module, name, arities}, reason} when reason != :ok <- results do
      function = "#{module}.#{name}/#{Enum.max(arities)}"
      %{behaviour: behaviour, function: function, reason: reason}
    end
  end
end
