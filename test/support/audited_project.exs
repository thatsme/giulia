Code.require_file("osv_dump.exs", __DIR__)

defmodule Giulia.Test.AuditedProject do
  @moduledoc """
  A project whose dependency audit has a given status and coverage, and the
  advisory database it is audited with. `leaky` 1.0.0 is the vulnerable package.
  """

  import Giulia.Test.OsvDump

  alias Giulia.Advisories.Database

  @hex %{
    "vulnerable" => ~s|"leaky": {:hex, :leaky, "1.0.0", "aa", [:mix], [], "hexpm", "bb"}|,
    "clean" => ~s|"leaky": {:hex, :leaky, "2.0.0", "aa", [:mix], [], "hexpm", "bb"}|
  }
  @git ~s|"forked": {:git, "https://example.com/forked.git", "abc", []}|

  @doc "Write `mix.lock` and `mix.exs` for locked packages (`vulnerable` or `clean`) and coverage."
  @spec write(String.t(), String.t(), String.t()) :: :ok
  def write(dir, packages, coverage) do
    entries = if coverage == "partial", do: [@hex[packages], @git], else: [@hex[packages]]
    write_lock(dir, "%{\n" <> Enum.join(entries, ",\n") <> "\n}\n")
    write_mix(dir, ~s|[{:leaky, "~> 1.0"}]|)
  end

  @spec write_lock(String.t(), String.t()) :: :ok
  def write_lock(dir, text), do: File.write!(Path.join(dir, "mix.lock"), text)

  @doc "Write the `mix.exs` in `dir`, with the expression `deps` as its dependencies."
  @spec write_mix(String.t(), String.t(), String.t()) :: :ok
  def write_mix(dir, deps, project \\ "") do
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Audited.MixProject do
      use Mix.Project

      def project do
        [app: :audited, version: "0.1.0", #{project}deps: deps()]
      end

      defp deps do
        #{deps}
      end
    end
    """)
  end

  @spec records() :: [map()]
  def records do
    events = [%{"introduced" => "0"}, %{"fixed" => "1.5.0"}]
    vector = "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H"
    [record("EEF-1", "leaky", events, %{"severity" => [%{"score" => vector}]})]
  end

  @doc """
  Options of a database whose last successful check was `hours` ago. Its server
  does not answer, so nothing changes that time.
  """
  @spec database(String.t(), number()) :: keyword()
  def database(dir, hours) do
    folder = Path.join(dir, "advisories")
    File.mkdir_p!(folder)
    checked_at = DateTime.add(DateTime.utc_now(), -round(hours * 3600))
    File.write!(Path.join(folder, "hex.zip"), zip(records()))
    File.write!(Path.join(folder, "hex.json"), Jason.encode!(%{checked_at: checked_at}))
    [name: Database, folder: folder, url: "http://localhost:1"]
  end

  @doc "Forget the database published under its usual name."
  @spec forget_database() :: term()
  def forget_database,
    do: Enum.each([:dump, :status], &:persistent_term.erase({Database, &1}))
end
