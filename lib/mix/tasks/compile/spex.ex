defmodule Mix.Tasks.Compile.Spex do
  use Mix.Task.Compiler

  @moduledoc """
  Compiles `.exs` spex files and enforces boundary constraints.

  This compiler ensures that spex (executable specification) files respect
  module boundaries defined in the host application. When combined with
  the `boundary` library, it prevents spex tests from "reaching in" to
  application internals — enforcing true outside-in, black-box testing.

  ## Why This Exists

  Normally, `.exs` files are not checked by Boundary because they aren't
  part of the standard compilation pipeline. This compiler:

  1. Compiles spex files through `Kernel.ParallelCompiler`
  2. Re-attaches Boundary's tracer so cross-module references are tracked
  3. Runs Boundary's validation against those references
  4. Reports violations as compiler diagnostics

  The result: if a spex file tries to call an internal module directly
  (instead of going through the approved public interface like ScenicMCP),
  you get a clear compiler warning.

  ## Setup

  Add both `:boundary` and `:spex` to your project's compilers list.
  The `:boundary` compiler must come before `:elixir` so its tracer
  captures module references, and `:spex` must come after `:app`:

      def project do
        [
          compilers: [:boundary] ++ Mix.compilers() ++ [:spex],
          ...
        ]
      end

  Configure the glob pattern and boundary under the `:spex` key:

      def project do
        [
          spex: [
            pattern: "test/spex/**/*_spex.exs",
            boundary: MyApp.Spex
          ],
          ...
        ]
      end

  The `:boundary` option forces all spex modules into a specific boundary,
  regardless of their module name. This is the key mechanism for black-box
  enforcement — define a boundary that can only depend on your testing
  interface (e.g., ScenicMcp) and all spex modules will be confined to it.

  ## Example Boundary Setup

  In your application, define the spex boundary:

      # lib/my_app/spex.ex
      defmodule MyApp.Spex do
        use Boundary, deps: [ScenicMcp], exports: []
      end

  Any spex file that tries to call `MyApp.SomeInternalModule` directly
  will produce a boundary violation warning at compile time.

  ## Flags

    * `--spex-pattern` (`-p`) — glob pattern for .exs files to compile
  """

  @opts [
    strict: [spex_pattern: :string],
    aliases: [p: :spex_pattern]
  ]

  @impl true
  def run(argv) do
    if Mix.env() != :test do
      {:noop, []}
    else
      do_run(argv)
    end
  end

  defp do_run(argv) do
    {args, _, _} = OptionParser.parse(argv, @opts)
    [first | rest] = targets(Keyword.get(Mix.Project.config(), :spex, []))

    first =
      first
      |> Keyword.put(:pattern, Keyword.get(args, :spex_pattern, first[:pattern]))
      |> Keyword.put(:manifest, "compile.spex")

    rest = Enum.map(rest, &Keyword.put(&1, :manifest, "compile.spex.#{inspect(&1[:boundary])}"))

    results =
      for target <- [first | rest] do
        if is_nil(target[:pattern]), do: {:noop, []}, else: compile_exs_files(target)
      end

    status =
      cond do
        Enum.any?(results, &(elem(&1, 0) == :error)) -> :error
        Enum.any?(results, &(elem(&1, 0) == :ok)) -> :ok
        true -> :noop
      end

    diags = Enum.flat_map(results, &elem(&1, 1))
    :persistent_term.put({__MODULE__, :diagnostics}, diags)
    {status, diags}
  end

  # `spex:` is one target (`[pattern: ..., boundary: ...]`) or a list of them.
  # A target's `strict: true` makes its boundary breaches errors, not warnings.
  defp targets([first | _] = list) when is_list(first), do: list
  defp targets(config), do: [config]

  @impl true
  def diagnostics do
    :persistent_term.get({__MODULE__, :diagnostics}, [])
  end

  # Each run used to compile every spex file, ~28s on a project with 1,700 of
  # them, on every test-env invocation. A file's findings depend on its own
  # source and on the boundary view, so the manifest keeps each file's content
  # hash and findings beside a key for the view: an unchanged file under an
  # unchanged view is not compiled again. Any change to a boundary's deps or
  # exports, or to which boundary a module belongs, recompiles everything.
  #
  # What this gives up: a compile warning that a library change causes in an
  # unchanged spex (a call to a function since removed) is not reported until
  # that spex changes or the view does. Running it still fails.
  defp compile_exs_files(target) do
    boundary_override = target[:boundary]
    strict? = Keyword.get(target, :strict, false)
    manifest = Path.join(Mix.Project.manifest_path(), target[:manifest])
    files = Path.wildcard(target[:pattern])

    if Enum.empty?(files) do
      {:noop, []}
    else
      Mix.Task.run("loadpaths")
      ensure_boundary_state_initialized()

      hashes = Map.new(files, &{&1, file_hash(&1)})
      view_key = view_key(boundary_override)
      cached = cached_files(read_manifest(manifest), view_key)
      stale = Enum.reject(files, &fresh?(cached, &1, hashes))

      # Findings for files not compiled this run are printed as a compile would
      # have printed them, so a warning does not disappear once it is cached.
      files
      |> Enum.reject(&(&1 in stale))
      |> Enum.flat_map(&elem(cached[&1], 1))
      |> print_diagnostics()

      if stale == [] do
        {:noop, Enum.flat_map(files, &elem(cached[&1], 1))}
      else
        case compile_and_check(stale, boundary_override, strict?) do
          {:ok, diags} ->
            by_file = Enum.group_by(diags, &diag_file/1)

            entries =
              files
              |> Enum.reject(&(&1 in stale))
              |> Map.new(&{&1, cached[&1]})
              |> Map.merge(Map.new(stale, &{&1, {hashes[&1], Map.get(by_file, &1, [])}}))

            write_manifest(manifest, view_key, entries)
            {:ok, Enum.flat_map(files, &elem(entries[&1], 1))}

          {:error, diags} ->
            {:error, diags}
        end
      end
    end
  end

  defp compile_and_check(files, boundary_override, strict?) do
    loaded = MapSet.new(:code.all_loaded(), &elem(&1, 0))
    result = do_compile_and_check(files, boundary_override)

    # Compiled only to be checked: unload them, so the run that loads the same
    # files (`mix test`, `mix spex`) does not warn that it redefines them.
    for {module, ~c""} <- :code.all_loaded(), not MapSet.member?(loaded, module) do
      :code.purge(module)
      :code.delete(module)
    end

    case result do
      {:ok, diags} when strict? ->
        if Enum.any?(diags, &(&1.compiler_name == "boundary")),
          do: {:error, Enum.map(diags, &%{&1 | severity: :error})},
          else: {:ok, diags}

      other ->
        other
    end
  end

  defp do_compile_and_check(files, boundary_override) do
    # Boundary (and similar tracers) unregister themselves after :elixir finishes.
    # We temporarily re-add them so spex files get boundary-checked too.
    original_tracers = Code.get_compiler_option(:tracers)
    tracers = add_known_tracers(original_tracers)
    Code.put_compiler_option(:tracers, tracers)

    result =
      case Kernel.ParallelCompiler.compile(files,
             return_diagnostics: true,
             tracers: tracers
           ) do
        {:ok, modules, %{compile_warnings: warnings}} ->
          compile_diags = normalize_diagnostics(warnings)
          boundary_diags = run_boundary_check(modules, boundary_override)
          {:ok, compile_diags ++ boundary_diags}

        {:error, errors, %{compile_warnings: warnings}} ->
          {:error, normalize_diagnostics(errors ++ warnings)}
      end

    Code.put_compiler_option(:tracers, original_tracers)
    result
  end

  @manifest_version 1

  defp read_manifest(path) do
    with {:ok, binary} <- File.read(path),
         %{version: @manifest_version} = manifest <- safe_binary_to_term(binary) do
      manifest
    else
      _ -> nil
    end
  end

  defp safe_binary_to_term(binary) do
    :erlang.binary_to_term(binary)
  rescue
    ArgumentError -> nil
  end

  defp write_manifest(path, view_key, entries) do
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      :erlang.term_to_binary(%{version: @manifest_version, view: view_key, files: entries})
    )
  end

  # A view nobody could build has no key, and nothing is trusted against it.
  defp cached_files(%{view: key, files: files}, key) when not is_nil(key), do: files
  defp cached_files(_manifest, _key), do: %{}

  defp fresh?(cached, file, hashes) do
    case Map.fetch(cached, file) do
      {:ok, {hash, _diags}} -> hash == hashes[file]
      :error -> false
    end
  end

  defp file_hash(file), do: :crypto.hash(:sha256, File.read!(file))

  defp diag_file(%{file: file}) when is_binary(file), do: Path.relative_to_cwd(file)
  defp diag_file(_diag), do: nil

  # The boundary definitions (without positions) and which boundary each module
  # belongs to: everything a spex file's boundary findings are judged against.
  defp view_key(boundary_override) do
    if Code.ensure_loaded?(Boundary.Mix.View) do
      apply(Boundary.Mix, :load_app, [])
      view = apply(Boundary.Mix.View, :build, [])

      boundaries =
        Map.new(view.classifier.boundaries, fn {name, boundary} ->
          {name, Map.drop(boundary, [:file, :line, :errors])}
        end)

      :erlang.phash2({boundary_override, boundaries, view.classifier.modules})
    end
  rescue
    _ -> nil
  end

  defp ensure_boundary_state_initialized do
    state_mod = Boundary.Mix.CompilerState

    if Code.ensure_loaded?(state_mod) and function_exported?(state_mod, :start_link, 1) do
      state_mod.start_link([])
    end
  rescue
    _ -> :ok
  end

  # ---------------------------------------------------------------------------
  # Boundary integration
  #
  # After compiling spex files, we check them against the project's boundary
  # definitions. Spex modules are classified into a configured boundary
  # (or auto-classified by module name prefix), then Boundary.errors/2
  # checks for any forbidden cross-boundary references.
  # ---------------------------------------------------------------------------

  @boundary_tracer Mix.Tasks.Compile.Boundary

  defp run_boundary_check(compiled_modules, boundary_override) do
    boundary_mod = Boundary
    view_mod = Boundary.Mix.View
    state_mod = Boundary.Mix.CompilerState

    with true <- Code.ensure_loaded?(boundary_mod),
         true <- Code.ensure_loaded?(view_mod),
         true <- Code.ensure_loaded?(state_mod),
         true <- function_exported?(boundary_mod, :errors, 2),
         true <- function_exported?(view_mod, :build, 0),
         true <- function_exported?(state_mod, :references, 0) do
      spex_module_set = MapSet.new(compiled_modules)

      spex_refs =
        state_mod.references()
        |> Enum.filter(&MapSet.member?(spex_module_set, &1.from))

      if Enum.empty?(spex_refs) do
        []
      else
        apply(Boundary.Mix, :load_app, [])
        view = view_mod.build()

        if boundary_override && not Map.has_key?(view.classifier.boundaries, boundary_override),
          do: throw({:missing_boundary, boundary_override})

        view = classify_spex_modules(view, compiled_modules, boundary_override)

        boundary_mod.errors(view, spex_refs)
        |> Enum.filter(fn
          {:invalid_reference, _} -> true
          _ -> false
        end)
        |> Enum.map(&boundary_error_to_diagnostic/1)
        |> Enum.sort_by(&{&1.file, &1.position})
        |> tap(&print_diagnostics/1)
      end
    else
      _ -> []
    end
  rescue
    _ -> []
  catch
    # Filing the files by module name instead would pass what the boundary refuses.
    {:missing_boundary, boundary} ->
      [
        %Mix.Task.Compiler.Diagnostic{
          compiler_name: "boundary",
          file: "mix.exs",
          position: nil,
          severity: :warning,
          message: "the spex boundary #{inspect(boundary)} is not among the app's boundaries",
          details: nil
        }
      ]
  end

  defp classify_spex_modules(view, spex_modules, boundary_override) do
    boundaries = view.classifier.boundaries
    main_app = view.main_app

    new_module_mappings =
      if boundary_override do
        # Force all spex modules into the configured boundary.
        # This is the key mechanism for black-box enforcement — spex modules
        # can only reference what this boundary's deps allow.
        for module <- spex_modules, into: %{}, do: {module, boundary_override}
      else
        # Fall back to auto-classification by module name prefix
        for module <- spex_modules,
            boundary_name = find_boundary_for_module(module, boundaries),
            boundary_name != nil,
            into: %{},
            do: {module, boundary_name}
      end

    new_module_to_app =
      for module <- spex_modules, into: %{}, do: {module, main_app}

    view
    |> update_in([:classifier, :modules], &Map.merge(&1, new_module_mappings))
    |> update_in([:module_to_app], &Map.merge(&1, new_module_to_app))
  end

  defp find_boundary_for_module(module, boundaries) do
    parts = Module.split(module)

    Enum.reduce_while(length(parts)..1//-1, nil, fn len, _acc ->
      candidate = parts |> Enum.take(len) |> Module.concat()

      if Map.has_key?(boundaries, candidate) do
        {:halt, candidate}
      else
        {:cont, nil}
      end
    end)
  end

  defp boundary_error_to_diagnostic({:invalid_reference, error}) do
    reason =
      case error.type do
        :normal ->
          "(references from #{inspect(error.from_boundary)} to #{inspect(error.to_boundary)} are not allowed)"

        :runtime ->
          "(runtime references from #{inspect(error.from_boundary)} to #{inspect(error.to_boundary)} are not allowed)"

        :not_exported ->
          "(module #{inspect(error.reference.to)} is not exported by its owner boundary #{inspect(error.to_boundary)})"

        :invalid_external_dep_call ->
          "(references from #{inspect(error.from_boundary)} to #{inspect(error.to_boundary)} are not allowed)"
      end

    %Mix.Task.Compiler.Diagnostic{
      compiler_name: "boundary",
      file: Path.relative_to_cwd(error.reference.file),
      message: "forbidden reference to #{inspect(error.reference.to)}\n  #{reason}",
      position: error.reference.line,
      severity: :warning,
      details: nil
    }
  end

  defp print_diagnostics([]), do: :ok

  defp print_diagnostics(diagnostics) do
    Mix.shell().info("")

    Enum.each(diagnostics, fn diag ->
      color = if diag.severity == :error, do: :red, else: :yellow
      pos = if is_integer(diag.position), do: ":#{diag.position}", else: ""
      location = if diag.file, do: "\n  #{diag.file}#{pos}\n", else: "\n"
      Mix.shell().info([:bright, color, "#{diag.severity}: ", :reset, diag.message, location])
    end)
  end

  defp add_known_tracers(existing) do
    if Code.ensure_loaded?(@boundary_tracer) and @boundary_tracer not in existing do
      [@boundary_tracer | existing]
    else
      existing
    end
  end

  defp normalize_diagnostics(diagnostics) do
    Enum.map(diagnostics, fn diag ->
      %Mix.Task.Compiler.Diagnostic{
        file: diag.file,
        position: diag.position,
        message: diag.message,
        severity: diag.severity,
        compiler_name: Map.get(diag, :compiler_name, "Spex"),
        details: Map.get(diag, :stacktrace)
      }
    end)
  end
end
