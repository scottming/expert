defmodule Expert.Search.Indexer.SourceTest do
  use ExUnit.Case
  use Patch

  alias Expert.EngineApi
  alias Expert.Search
  alias Expert.Search.Indexer
  alias Expert.Search.Indexer.Beams
  alias Expert.Search.Indexer.ModuleRegistry
  alias Expert.Search.Indexer.Source
  alias Expert.Search.Store.Backends.Sqlite
  alias Expert.Test.TracedBuild
  alias Forge.Ast
  alias Forge.Document

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    project = tmp_dir |> Forge.Document.Path.to_uri() |> Forge.Project.new()
    start_supervised!({Expert.Project.Store, []})
    Expert.Project.Store.set_projects([project])
    patch(Expert.Project.EngineRuntime, :available?, fn _project -> true end)
    start_supervised!({Sqlite, [project, runtime_versions: %{erlang: "test", elixir: "test"}]})
    start_supervised!({Search.Store, [project, Sqlite]})
    start_supervised!({ModuleRegistry, project})
    patch(EngineApi, :analyze, fn ^project, document, opts -> Ast.analyze(document, opts) end)
    {:ok, project: project}
  end

  @tag :tmp_dir
  test "resolves imported calls a build traced, without compiling again", %{
    project: project,
    tmp_dir: tmp_dir
  } do
    patch(EngineApi, :analyze, fn ^project, document, _opts -> Ast.analyze(document) end)
    patch(EngineApi, :application, fn ^project, _module -> :example end)
    patch(EngineApi, :available_module?, fn ^project, _module -> false end)
    patch(EngineApi, :module_exports, fn ^project, module -> Engine.Modules.exports(module) end)
    patch(Engine, :broadcast, :ok)
    start_supervised!({Engine.Compilation.Tracer, nil})

    source = """
    defmodule SourceTest.Helpers do
      def helper(value), do: value
      defmacro helper_macro(value), do: value
    end

    defmodule SourceTest.Using do
      defmacro __using__(_), do: quote(do: import(SourceTest.Helpers))
    end

    defmodule SourceTest.User do
      use SourceTest.Using

      def run(value) do
        helper(value)
        helper_macro(value)
      end
    end
    """

    source_path = Path.join(tmp_dir, "lib/user.ex")
    File.mkdir_p!(Path.dirname(source_path))
    File.write!(source_path, source)

    File.write!(Path.join(tmp_dir, "mix.exs"), """
    defmodule SourceTest.MixProject do
      use Mix.Project
      def project, do: [app: :source_test, version: "0.1.0"]
    end
    """)

    compiler_options = Code.compiler_options()
    on_exit(fn -> Code.compiler_options(compiler_options) end)

    Code.compiler_options(
      tracers: [Engine.Compilation.Tracer],
      parser_options: [columns: true],
      debug_info: true
    )

    build_path = Path.join(tmp_dir, "_build")

    ebin =
      Mix.Project.in_project(:source_test, tmp_dir, [build_path: build_path], fn _ ->
        compile_path = Mix.Project.compile_path()
        File.mkdir_p!(compile_path)

        {:ok, _modules, _diagnostics} =
          Kernel.ParallelCompiler.compile_to_path([source_path], compile_path,
            return_diagnostics: true
          )

        compile_path
      end)

    register_beams = fn ->
      ebin
      |> Path.join("*.beam")
      |> Path.wildcard()
      |> Beams.stream(project: project)
      |> Stream.run()
    end

    references = fn ->
      assert {:ok, entries} = Source.index(source_path, source, nil, project)

      for entry <- entries,
          entry.subtype == :reference,
          do: {entry.range.start.line, entry.subject}
    end

    register_beams.()
    assert {14, Forge.Formats.mfa(SourceTest.Helpers, :helper, 1)} in references.()
    assert {15, Forge.Formats.mfa(SourceTest.Helpers, :helper_macro, 1)} in references.()

    assert :ok = ModuleRegistry.clear(project)
    register_beams.()
    assert {14, Forge.Formats.mfa(SourceTest.Helpers, :helper, 1)} in references.()
  end

  @tag :tmp_dir
  test "uses a build's imported calls only for the file they were traced from", %{
    project: project,
    tmp_dir: tmp_dir
  } do
    patch_engine_lookups(project)
    document = caller_document(tmp_dir, "lib/caller.ex")
    register_traced_caller(project, tmp_dir, document.path)

    assert {:ok, entries} = Source.index_document(document, nil, project)
    assert {3, Forge.Formats.mfa(SourceTest.Helpers, :helper, 1)} in references(entries)

    other = caller_document(tmp_dir, "lib/other.ex")
    assert {:ok, entries} = Source.index_document(other, nil, project)
    assert {3, Forge.Formats.mfa(SourceTest.Caller, :helper, 1)} in references(entries)
  end

  @tag :tmp_dir
  test "expands uses only in files the build never traced", %{
    project: project,
    tmp_dir: tmp_dir
  } do
    test_pid = self()
    patch_engine_lookups(project)

    patch(EngineApi, :analyze, fn ^project, document, _opts ->
      send(test_pid, {:expanded, document.path})
      Ast.analyze(document)
    end)

    document = caller_document(tmp_dir, "lib/caller.ex")
    register_traced_caller(project, tmp_dir, document.path)
    path = document.path

    assert {:ok, _entries} = Source.index_document(document, nil, project)
    refute_received {:expanded, ^path}

    script = caller_document(tmp_dir, "test/caller_test.exs")
    script_path = script.path
    assert {:ok, _entries} = Source.index_document(script, nil, project)
    assert_received {:expanded, ^script_path}
  end

  @tag :tmp_dir
  test "indexes a document with the imported calls that came with it, never the beam's", %{
    project: project,
    tmp_dir: tmp_dir
  } do
    patch_engine_lookups(project)
    document = caller_document(tmp_dir, "lib/caller.ex")
    register_traced_caller(project, tmp_dir, document.path)
    path = document.path

    assert {:ok, ^path, entries} = Indexer.document(project, document, [])
    assert {3, Forge.Formats.mfa(SourceTest.Caller, :helper, 1)} in references(entries)

    traced = [compiler_trace(SourceTest.Caller, [{3, 5, "Elixir.SourceTest.Other", "helper", 1}])]
    assert {:ok, ^path, entries} = Indexer.document(project, document, traced)
    assert {3, Forge.Formats.mfa(SourceTest.Other, :helper, 1)} in references(entries)
  end

  test "resolves calls in HEEx templates that a build traced as imported", %{
    project: project,
    tmp_dir: tmp_dir
  } do
    patch_engine_lookups(project)

    source = ~S'''
    defmodule SourceTest.Page do
      def render(assigns) do
        ~H"""
        <p>{format(@value)}</p>
        """
      end
    end
    '''

    document = Document.new(Path.join(tmp_dir, "lib/page.ex"), source, 1)
    path = document.path

    assert {:ok, ^path, entries} = Indexer.document(project, document, [])
    assert {4, Forge.Formats.mfa(SourceTest.Page, :format, 1)} in references(entries)

    traced = [compiler_trace(SourceTest.Page, [{4, 9, "Elixir.SourceTest.Helpers", "format", 1}])]
    assert {:ok, ^path, entries} = Indexer.document(project, document, traced)
    assert {4, Forge.Formats.mfa(SourceTest.Helpers, :format, 1)} in references(entries)
  end

  describe "aliases injected by macros" do
    setup %{project: project} do
      patch_engine_lookups(project)
      patch(Engine, :broadcast, :ok)
      start_supervised!({Engine.Compilation.Tracer, nil})
      :ok
    end

    @users """
    defmodule Injected.Users do
      defstruct [:id]
      def get(id), do: id
    end

    defmodule Injected.Users.Nested do
      def run, do: :ok
    end

    defmodule Injected.Other.Users do
      defstruct [:id]
      def get(id), do: id
    end
    """

    # `apply/3` in `__using__` is beyond static expansion
    @web """
    defmodule Injected.Web do
      def controller do
        quote do
          alias Injected.Users
        end
      end

      defmacro __using__(which), do: apply(__MODULE__, which, [])
    end
    """

    @via_use """
    defmodule Injected.ViaUse do
      use Injected.Web, :controller

      def remote(x), do: Users.get(x)
      def piped(x), do: x |> Users.get()
      def capture, do: &Users.get/1
      def build, do: %Users{}
      def nested, do: Users.Nested.run()
      def applied(x), do: apply(Users, :get, [x])
      def kernel_applied(x), do: Kernel.apply(Users, :get, [x])
      def built, do: struct(Users, id: 1)
      defdelegate get(x), to: Users
    end
    """

    @shadow """
    defmodule Injected.Shadow do
      use Injected.Web, :controller

      def injected(x), do: Users.get(x)
      def injected_struct, do: %Users{}

      alias Injected.Other.Users

      def local(x), do: Users.get(x)
      def local_struct, do: %Users{}
    end
    """

    @sources %{
      "lib/users.ex" => @users,
      "lib/web.ex" => @web,
      "lib/via_use.ex" => @via_use,
      "lib/shadow.ex" => @shadow
    }

    test "are resolved from a really compiled project", %{project: project} do
      paths = TracedBuild.build(project, @sources)
      entries = index(project, paths["lib/via_use.ex"])

      get = Forge.Formats.mfa(Injected.Users, :get, 1)

      for line <- [4, 5, 6, 9, 10, 12] do
        assert {line, get} in references(entries), "no reference on line #{line}"
      end

      assert {8, Forge.Formats.mfa(Injected.Users.Nested, :run, 0)} in references(entries)
      assert {7, Injected.Users} in struct_references(entries)
      assert {11, Injected.Users} in struct_references(entries)
      assert {8, Injected.Users.Nested} in module_references(entries)
      assert {4, Injected.Users} in module_references(entries)
      assert {6, Injected.Users} in module_references(entries)

      refute Enum.any?(references(entries), fn {_line, subject} ->
               subject in [Forge.Formats.mfa(Users, :get, 1), Users]
             end)
    end

    test "keep the ranges of the source", %{project: project} do
      paths = TracedBuild.build(project, @sources)
      entries = index(project, paths["lib/via_use.ex"])

      ranges =
        for %{subtype: :reference, type: {:function, :usage}, range: range} = entry <- entries,
            entry.subject == Forge.Formats.mfa(Injected.Users, :get, 1),
            range.start.line in [4, 6],
            do: {range.start.line, range.start.character, range.end.character}

      assert Enum.sort(ranges) == [{4, 22, 34}, {6, 21, 32}]
    end

    test "follow the alias the compiler used at each position", %{project: project} do
      paths = TracedBuild.build(project, @sources)
      entries = index(project, paths["lib/shadow.ex"])

      assert {4, Forge.Formats.mfa(Injected.Users, :get, 1)} in references(entries)
      assert {5, Injected.Users} in struct_references(entries)
      assert {9, Forge.Formats.mfa(Injected.Other.Users, :get, 1)} in references(entries)
      assert {10, Injected.Other.Users} in struct_references(entries)
    end

    test "leave a file the build never traced as it was", %{project: project} do
      path = Path.join(Forge.Project.root_path(project), "lib/via_use.ex")
      File.mkdir_p!(Path.dirname(path))
      # other tests load `Injected.Web`, which the static expansion of the use would find
      File.write!(path, String.replace(@via_use, "Injected.Web", "Injected.NeverLoaded"))

      entries = index(project, path)

      assert {4, Forge.Formats.mfa(Users, :get, 1)} in references(entries)
      assert {7, Users} in struct_references(entries)
    end

    test "are kept by name for edited text, whose positions the build doesn't know", %{
      project: project
    } do
      paths = TracedBuild.build(project, @sources)
      path = paths["lib/via_use.ex"]

      edited = "# moves every position\n\n" <> @via_use
      assert {:ok, entries} = Source.index(path, edited, nil, project)

      get = Forge.Formats.mfa(Injected.Users, :get, 1)

      for line <- [6, 7, 8, 11, 12, 14] do
        assert {line, get} in references(entries), "no reference on line #{line}"
      end

      assert {10, Forge.Formats.mfa(Injected.Users.Nested, :run, 0)} in references(entries)
    end

    test "of edited text never override the alias the text declares", %{project: project} do
      paths = TracedBuild.build(project, @sources)
      path = paths["lib/via_use.ex"]

      edited =
        String.replace(
          @via_use,
          "use Injected.Web, :controller\n",
          "use Injected.Web, :controller\n  alias Injected.Newer.Users\n"
        )

      assert {:ok, entries} = Source.index(path, edited, nil, project)
      assert {5, Forge.Formats.mfa(Injected.Newer.Users, :get, 1)} in references(entries)
    end

    test "are not guessed when the build gave the name two meanings", %{project: project} do
      paths = TracedBuild.build(project, @sources)
      path = paths["lib/shadow.ex"]

      assert {:ok, entries} = Source.index(path, @shadow <> "# edited\n", nil, project)

      assert {4, Forge.Formats.mfa(Users, :get, 1)} in references(entries)
      # the alias the text declares needs no build
      assert {9, Forge.Formats.mfa(Injected.Other.Users, :get, 1)} in references(entries)
    end

    test "stand in by name for a module a document compile failed to trace", %{
      project: project
    } do
      paths = TracedBuild.build(project, @sources)

      broken =
        String.replace(
          @via_use,
          "  def remote(x)",
          "  def broken, do: missing()\n\n  def remote(x)"
        )

      document = Document.new(paths["lib/via_use.ex"], broken, 2)

      assert {:ok, _path, entries} = Indexer.document(project, document, [])
      assert {6, Forge.Formats.mfa(Injected.Users, :get, 1)} in references(entries)
      assert {9, Injected.Users} in struct_references(entries)
    end

    test "of the last build are left out for a module the document compile traced", %{
      project: project
    } do
      paths = TracedBuild.build(project, @sources)
      document = Document.new(paths["lib/via_use.ex"], @via_use, 2)
      traces = [{Injected.ViaUse, %{imported_calls: [], alias_expansions: []}}]

      assert {:ok, _path, entries} = Indexer.document(project, document, traces)
      assert {4, Forge.Formats.mfa(Users, :get, 1)} in references(entries)
    end

    test "never rename a module definition", %{project: project} do
      paths = TracedBuild.build(project, @sources)

      edited =
        String.replace(
          @via_use,
          "  def remote(x)",
          "  defmodule Users do\n  end\n\n  def remote(x)"
        )

      assert {:ok, entries} = Source.index(paths["lib/via_use.ex"], edited, nil, project)

      definitions =
        for %{subtype: :definition, type: :module} = entry <- entries,
            do: to_module(entry.subject)

      assert Injected.ViaUse.Users in definitions
      refute Injected.Users in definitions
    end

    test "leave nothing to index in a document that doesn't parse", %{project: project} do
      path = Path.join(Forge.Project.root_path(project), "lib/via_use.ex")
      document = Document.new(path, "defmodule Injected.ViaUse do\n  def a(\nend\n", 1)

      assert Indexer.document(project, document, []) == :unparsable
    end

    test "are used for the aliases that came with a document", %{project: project} do
      path = Path.join(Forge.Project.root_path(project), "lib/via_use.ex")
      document = Document.new(path, @via_use, 1)

      traces = [
        {Injected.ViaUse,
         %{
           imported_calls: [],
           alias_expansions: [{4, 22, "Elixir.Users", "Elixir.Injected.Users"}]
         }}
      ]

      assert {:ok, _path, entries} = Indexer.document(project, document, traces)
      assert {4, Forge.Formats.mfa(Injected.Users, :get, 1)} in references(entries)
      # line 5 has no expansion
      assert {5, Forge.Formats.mfa(Users, :get, 1)} in references(entries)
    end

    test "ignore an expansion of another name at the same position", %{project: project} do
      path = Path.join(Forge.Project.root_path(project), "lib/via_use.ex")
      document = Document.new(path, @via_use, 1)

      traces = [
        {Injected.ViaUse,
         %{
           imported_calls: [],
           alias_expansions: [{4, 22, "Elixir.Accounts", "Elixir.Injected.Accounts"}]
         }}
      ]

      assert {:ok, _path, entries} = Indexer.document(project, document, traces)
      assert {4, Forge.Formats.mfa(Users, :get, 1)} in references(entries)
    end

    test "resolve a traced module the manager has no atom for", %{project: project} do
      source = """
      defmodule Injected.Caller do
        def imported(x), do: get(x)
        def aliased(x), do: Users.get(x)
      end
      """

      path = Path.join(Forge.Project.root_path(project), "lib/caller.ex")
      document = Document.new(path, source, 1)
      imported = "Injected.Unimported#{System.unique_integer([:positive])}"
      aliased = "Injected.Unaliased#{System.unique_integer([:positive])}"

      traces = [
        {Injected.Caller,
         %{
           imported_calls: [{2, 24, "Elixir." <> imported, "get", 1}],
           alias_expansions: [{3, 23, "Elixir.Users", "Elixir." <> aliased}]
         }}
      ]

      assert {:ok, _path, entries} = Indexer.document(project, document, traces)
      assert {2, "#{imported}.get/1"} in references(entries)
      assert {3, "#{aliased}.get/1"} in references(entries)
    end
  end

  describe "aliases injected into a script" do
    setup %{project: project} do
      patch_engine_lookups(project)

      Code.compile_string("""
      defmodule Injected.ScriptCase do
        defmacro __using__(_) do
          quote do
            alias Injected.Script.Users
          end
        end
      end
      """)

      :ok
    end

    test "are resolved by expanding its uses, until the script aliases the name itself", %{
      project: project
    } do
      source = """
      defmodule Injected.ScriptTest do
        use Injected.ScriptCase

        def injected(x), do: Users.get(x)
        def build, do: %Users{}

        alias Injected.Script.Own.Users

        def own(x), do: Users.get(x)
      end
      """

      path = Path.join(Forge.Project.root_path(project), "test/injected_test.exs")
      assert {:ok, entries} = Source.index(path, source, nil, project)

      assert {4, Forge.Formats.mfa(Injected.Script.Users, :get, 1)} in references(entries)
      assert {5, Injected.Script.Users} in struct_references(entries)
      assert {9, Forge.Formats.mfa(Injected.Script.Own.Users, :get, 1)} in references(entries)
    end
  end

  defp index(project, path) do
    assert {:ok, entries} = Source.index(path, File.read!(path), nil, project)
    entries
  end

  defp struct_references(entries), do: typed_references(entries, :struct)
  defp module_references(entries), do: typed_references(entries, :module)

  defp typed_references(entries, type) do
    for %{subtype: :reference, type: ^type} = entry <- entries,
        do: {entry.range.start.line, to_module(entry.subject)}
  end

  defp to_module(subject) when is_atom(subject), do: subject
  defp to_module(subject), do: Module.concat([subject])

  defp patch_engine_lookups(project) do
    patch(EngineApi, :application, fn ^project, _module -> :example end)
    patch(EngineApi, :available_module?, fn ^project, _module -> false end)
    patch(EngineApi, :module_exports, fn ^project, module -> Engine.Modules.exports(module) end)
  end

  defp compiler_trace(module, imported_calls),
    do: {module, %{imported_calls: imported_calls, alias_expansions: []}}

  defp caller_document(tmp_dir, relative_path) do
    source = """
    defmodule SourceTest.Caller do
      def run(value) do
        helper(value)
      end
    end
    """

    Document.new(Path.join(tmp_dir, relative_path), source, 1)
  end

  # a build of the caller that resolved its line 3 call through an import
  defp register_traced_caller(project, tmp_dir, path) do
    calls = [{3, 5, "Elixir.SourceTest.Helpers", "helper", 1}]

    File.write!(
      Path.join(tmp_dir, "Elixir.SourceTest.Caller.expert_info"),
      :erlang.term_to_binary(%{Forge.Path.normalize(path) => %{calls: calls, environments: []}})
    )

    beam_path = Path.join(tmp_dir, "Elixir.SourceTest.Caller.beam")
    ModuleRegistry.put(project, "Elixir.SourceTest.Caller", beam_path, :example, [{"run", 1}])
  end

  defp references(entries) do
    for entry <- entries, entry.subtype == :reference, do: {entry.range.start.line, entry.subject}
  end

  test "caches Engine lookups in the module registry", %{project: project} do
    test_pid = self()

    patch(EngineApi, :application, fn ^project, module ->
      send(test_pid, {:application, module})
      :example
    end)

    patch(EngineApi, :available_module?, fn ^project, _module -> false end)

    source = """
    defmodule Example do
      Example
    end
    """

    assert {:ok, entries} = Source.index("example.ex", source, nil, project)
    assert Enum.any?(entries, &(&1.application == :example))

    assert_received {:application, Example}
    refute_received {:application, Example}
  end

  test "resolves imported calls with registered Engine exports", %{project: project} do
    test_pid = self()

    patch(EngineApi, :module_exports, fn ^project, module ->
      send(test_pid, {:module_exports, module})

      case module do
        Imported -> {:ok, %{functions: [{"called", 0}], macros: []}}
        module -> Engine.Modules.exports(module)
      end
    end)

    patch(EngineApi, :application, fn ^project, _module -> :example end)
    patch(EngineApi, :available_module?, fn ^project, _module -> false end)

    source = """
    defmodule Example do
      import Imported

      def run do
        called()
        called()
      end
    end
    """

    assert {:ok, entries} = Source.index("example.ex", source, nil, project)

    subject = Forge.Formats.mfa(Imported, :called, 0)
    assert 2 = Enum.count(entries, &(&1.subject == subject and &1.subtype == :reference))
    assert_received {:module_exports, Imported}
    refute_received {:module_exports, Imported}
  end

  test "does not cache transient module export errors", %{project: project} do
    {:ok, response} = Agent.start_link(fn -> :error end)

    patch(EngineApi, :module_exports, fn ^project, module ->
      case module do
        Imported ->
          case Agent.get(response, & &1) do
            :error -> :error
            :ok -> {:ok, %{functions: [{"other", 0}], macros: []}}
          end

        module ->
          Engine.Modules.exports(module)
      end
    end)

    patch(EngineApi, :application, fn ^project, _module -> :example end)
    patch(EngineApi, :available_module?, fn ^project, _module -> false end)

    source = """
    defmodule Example do
      import Imported

      def run, do: missing()
    end
    """

    assert {:ok, first_entries} = Source.index("example.ex", source, nil, project)
    assert Enum.any?(first_entries, &(&1.subject == Forge.Formats.mfa(Imported, :missing, 0)))

    Agent.update(response, fn :error -> :ok end)

    assert {:ok, second_entries} = Source.index("example.ex", source, nil, project)
    refute Enum.any?(second_entries, &(&1.subject == Forge.Formats.mfa(Imported, :missing, 0)))
    assert Enum.any?(second_entries, &(&1.subject == Forge.Formats.mfa(Example, :missing, 0)))
  end
end
