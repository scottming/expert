defmodule Expert.Test.TracedBuild do
  @moduledoc """
  Compiles files in a Mix project with the Engine's tracer, the way a project build does.

  The caller has to start `Engine.Compilation.Tracer`, patch `Engine.broadcast/1` and start
  the project's `ModuleRegistry`.
  """

  alias Expert.Search.Indexer.Beams
  alias Forge.Project

  @doc """
  Writes the sources, compiles them and registers their beams.

  Returns the path of each source by its relative path.
  """
  def build(%Project{} = project, sources) do
    root = Project.root_path(project)
    app = :"traced_build_#{System.unique_integer([:positive])}"

    paths =
      Map.new(sources, fn {relative_path, source} ->
        path = Forge.Path.native(Path.join(root, relative_path))
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, source)
        {relative_path, path}
      end)

    File.write!(Path.join(root, "mix.exs"), """
    defmodule #{Macro.camelize(Atom.to_string(app))}.MixProject do
      use Mix.Project
      def project, do: [app: #{inspect(app)}, version: "0.1.0"]
    end
    """)

    ebin = compile(root, app, Map.values(paths))

    ebin
    |> Path.join("*.beam")
    |> Path.wildcard()
    |> Beams.stream(project: project)
    |> Stream.run()

    paths
  end

  defp compile(root, app, paths) do
    compiler_options = Code.compiler_options()

    Code.compiler_options(
      tracers: [Engine.Compilation.Tracer],
      parser_options: [columns: true],
      debug_info: true
    )

    try do
      Mix.Project.in_project(app, root, [build_path: Path.join(root, "_build")], fn _ ->
        compile_path = Mix.Project.compile_path()
        File.mkdir_p!(compile_path)

        {:ok, _modules, _diagnostics} =
          Kernel.ParallelCompiler.compile_to_path(paths, compile_path, return_diagnostics: true)

        compile_path
      end)
    after
      Code.compiler_options(compiler_options)
    end
  end
end
