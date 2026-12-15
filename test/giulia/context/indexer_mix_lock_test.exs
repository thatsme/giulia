defmodule Giulia.Context.IndexerMixLockTest do
  @moduledoc """
  The xref compile of an analysed project leaves its `mix.lock` as it found
  it, and worker and monitor take turns compiling the same project.

  The fixture's `mix.exs` stands in for `mix deps.get` rewriting the lock:
  its `project/0` runs in every Mix invocation, writes the lock when the
  task is `deps.get`, and records the lock the compile sees.
  """
  use ExUnit.Case, async: false

  alias Giulia.Context.Indexer

  setup do
    project = Path.join(System.tmp_dir!(), "giulia_lock_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(project, "lib"))
    File.write!(Path.join(project, "lib/a.ex"), "defmodule MixLockFixture.A do\nend\n")

    on_exit(fn ->
      File.rm_rf!(project)
      File.rm_rf!(Indexer.giulia_build_path(project))
      File.rm_rf!(Indexer.giulia_deps_path(project))
      File.rm_rf(Indexer.compile_lock_path(project))
    end)

    %{project: project, lock: Path.join(project, "mix.lock"), seen: Path.join(project, "seen")}
  end

  # deps.get writes `deps_get_writes` to the lock; compile writes
  # `compile_writes` (unless nil) and records the lock it found in `seen`.
  defp write_mix_exs(project, deps_get_writes, compile_writes \\ nil) do
    lock = Path.join(project, "mix.lock")
    seen = Path.join(project, "seen")

    File.write!(Path.join(project, "mix.exs"), """
    defmodule MixLockFixture.MixProject do
      use Mix.Project

      def project do
        if "deps.get" in System.argv() do
          File.write!(#{inspect(lock)}, #{inspect(deps_get_writes)})
        else
          File.write!(#{inspect(seen)}, File.read(#{inspect(lock)}) |> inspect())
          if #{inspect(compile_writes)}, do: File.write!(#{inspect(lock)}, #{inspect(compile_writes)})
        end

        [app: :mix_lock_fixture, version: "0.1.0"]
      end
    end
    """)
  end

  defp compile(project) do
    :ok = Indexer.scan(project, force: true)
    wait_for_compile(project, "ok")
  end

  # Protects: the daemon never leaves its deps.get's rewrite of an analysed
  # project's mix.lock behind; the compile itself still saw the rewrite.
  test "a lock rewritten by deps.get is put back after the compile", ctx do
    File.write!(ctx.lock, "%{original: true}\n")
    write_mix_exs(ctx.project, "%{rewritten: true}\n")

    compile(ctx.project)

    assert File.read!(ctx.seen) == inspect({:ok, "%{rewritten: true}\n"})
    assert File.read!(ctx.lock) == "%{original: true}\n"
  end

  # Protects: a project without a lock does not get one from the daemon.
  test "a lock created by deps.get is removed after the compile", ctx do
    write_mix_exs(ctx.project, "%{created: true}\n")

    compile(ctx.project)

    assert File.read!(ctx.seen) == inspect({:ok, "%{created: true}\n"})
    refute File.exists?(ctx.lock)
  end

  # Protects: a lock changed during the compile by something other than
  # its deps.get (a deps.get on the host) is never overwritten.
  test "a lock changed by something else during the compile is left alone", ctx do
    File.write!(ctx.lock, "%{original: true}\n")
    write_mix_exs(ctx.project, "%{rewritten: true}\n", "%{host_edit: true}\n")

    compile(ctx.project)

    assert File.read!(ctx.lock) == "%{host_edit: true}\n"
  end

  test "a lock deps.get leaves unchanged stays unchanged", ctx do
    File.write!(ctx.lock, "%{same: true}\n")
    write_mix_exs(ctx.project, "%{same: true}\n")

    compile(ctx.project)

    assert File.read!(ctx.lock) == "%{same: true}\n"
  end

  # Protects: while another node holds the project's compile lock, this
  # node neither fetches nor compiles; it does once the lock is released.
  test "the compile waits for another node's compile of the same project", ctx do
    write_mix_exs(ctx.project, "%{rewritten: true}\n")
    lock_dir = Indexer.compile_lock_path(ctx.project)
    File.mkdir_p!(lock_dir)

    :ok = Indexer.scan(ctx.project, force: true)
    Process.sleep(2_000)

    refute File.exists?(ctx.seen)
    refute File.exists?(ctx.lock)
    refute Indexer.status(ctx.project).compile.status == "ok"

    File.rmdir!(lock_dir)
    wait_for_compile(ctx.project, "ok")
    refute File.exists?(ctx.lock)
    refute File.exists?(lock_dir)
  end

  # Protects: a container restarted mid-compile leaves its lock behind; the
  # restarted node recognises its own earlier run and takes it over at once
  # instead of waiting for the stale threshold.
  test "a lock left by an earlier run of this node is taken over at once", ctx do
    write_mix_exs(ctx.project, "%{rewritten: true}\n")
    lock_dir = Indexer.compile_lock_path(ctx.project)
    File.mkdir_p!(lock_dir)
    File.write!(Path.join(lock_dir, "owner"), "#{node()} an-earlier-boot")

    compile(ctx.project)

    refute File.exists?(lock_dir)
  end

  test "a lock held by another node is waited for", ctx do
    write_mix_exs(ctx.project, "%{rewritten: true}\n")
    lock_dir = Indexer.compile_lock_path(ctx.project)
    File.mkdir_p!(lock_dir)
    File.write!(Path.join(lock_dir, "owner"), "other@node some-boot")

    :ok = Indexer.scan(ctx.project, force: true)
    Process.sleep(1_500)
    refute File.exists?(ctx.seen)

    File.rm_rf!(lock_dir)
    wait_for_compile(ctx.project, "ok")
  end

  # Protects: a lock left by a node that died holding it does not block
  # compiles forever.
  test "an abandoned compile lock is taken over", ctx do
    write_mix_exs(ctx.project, "%{rewritten: true}\n")
    lock_dir = Indexer.compile_lock_path(ctx.project)
    File.mkdir_p!(lock_dir)
    File.touch!(lock_dir, System.os_time(:second) - 2 * 3600)

    compile(ctx.project)

    refute File.exists?(lock_dir)
  end

  defp wait_for_compile(project, wanted, attempts \\ 300) do
    compile = Indexer.status(project).compile

    cond do
      compile.status == wanted ->
        compile

      attempts > 0 ->
        Process.sleep(200)
        wait_for_compile(project, wanted, attempts - 1)

      true ->
        flunk("expected compile status #{inspect(wanted)}, still #{inspect(compile)}")
    end
  end
end
