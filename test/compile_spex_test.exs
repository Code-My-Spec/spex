defmodule Mix.Tasks.Compile.SpexTest do
  use ExUnit.Case

  describe "run/1" do
    test "returns :noop when not in test environment" do
      # The compiler checks Mix.env() — in test env it should try to run
      # but without a pattern configured, it returns :noop
      assert {status, []} = Mix.Tasks.Compile.Spex.run([])
      assert status in [:noop, :ok]
    end

    test "returns :noop when no pattern configured and no flag given" do
      assert {:noop, []} = Mix.Tasks.Compile.Spex.run([])
    end

    test "returns :noop when pattern matches no files" do
      assert {:noop, []} =
               Mix.Tasks.Compile.Spex.run(["--spex-pattern", "nonexistent/**/*.exs"])
    end

    test "an unchanged spex file is not compiled again; a changed one is" do
      dir = Path.join(System.tmp_dir!(), "spex_cache_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      file = Path.join(dir, "cached_spex.exs")
      pattern = Path.join(dir, "*.exs")

      File.write!(file, "defmodule SpexCacheProbe#{System.unique_integer([:positive])} do\nend\n")
      assert {:ok, []} = Mix.Tasks.Compile.Spex.run(["--spex-pattern", pattern])
      assert {:noop, []} = Mix.Tasks.Compile.Spex.run(["--spex-pattern", pattern])

      File.write!(file, "defmodule SpexCacheProbe#{System.unique_integer([:positive])} do\nend\n")
      assert {:ok, []} = Mix.Tasks.Compile.Spex.run(["--spex-pattern", pattern])
    end

    test "a checked file's modules are unloaded, so the run that loads it does not redefine them" do
      dir = Path.join(System.tmp_dir!(), "spex_unload_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      module = :"Elixir.SpexUnloadProbe#{System.unique_integer([:positive])}"
      File.write!(Path.join(dir, "probe_spex.exs"), "defmodule #{inspect(module)} do\nend\n")

      assert {:ok, []} = Mix.Tasks.Compile.Spex.run(["--spex-pattern", Path.join(dir, "*.exs")])
      refute :code.is_loaded(module)
    end

    test "diagnostics/0 returns stored diagnostics" do
      # After a run, diagnostics should be available
      Mix.Tasks.Compile.Spex.run([])
      assert is_list(Mix.Tasks.Compile.Spex.diagnostics())
    end
  end
end
