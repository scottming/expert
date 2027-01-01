defmodule Expert.CodeMod.RenameInjectedAliasTest do
  use ExUnit.Case, async: false
  use Patch

  import Forge.Test.CursorSupport

  alias Engine.CodeMod.Rename
  alias Expert.CodeIntelligence.References
  alias Expert.EngineApi
  alias Expert.Search
  alias Expert.Search.Indexer
  alias Expert.Search.Indexer.ModuleRegistry
  alias Expert.Search.Indexer.Source
  alias Expert.Search.Store.Backends.Sqlite
  alias Expert.Test.TracedBuild
  alias Forge.Document

  @moduletag :tmp_dir

  @sources %{
    "lib/users.ex" => """
    defmodule RenameInjected.Users do
      def get(id), do: id
    end

    defmodule RenameInjected.Other.Users do
      def get(id), do: id
    end
    """,
    "lib/web.ex" => """
    defmodule RenameInjected.Web do
      def controller do
        quote do
          alias RenameInjected.Users
        end
      end

      defmacro __using__(which), do: apply(__MODULE__, which, [])
    end
    """,
    "lib/via_use.ex" => """
    defmodule RenameInjected.ViaUse do
      use RenameInjected.Web, :controller

      def remote(x), do: Users.get(x)
      def piped(x), do: x |> Users.get()
      def capture, do: &Users.get/1
      def applied(x), do: apply(Users, :get, [x])
    end
    """,
    "lib/shadow.ex" => """
    defmodule RenameInjected.Shadow do
      use RenameInjected.Web, :controller

      def injected(x), do: Users.get(x)

      alias RenameInjected.Other.Users

      def local(x), do: Users.get(x)
    end
    """,
    "lib/direct.ex" => """
    defmodule RenameInjected.Direct do
      alias RenameInjected.Users

      def run(x), do: Users.get(x)
    end
    """
  }

  setup %{tmp_dir: tmp_dir} do
    project = tmp_dir |> Document.Path.to_uri() |> Forge.Project.new()
    Engine.set_project(project)

    start_supervised!({Document.Store, derive: [analysis: &Forge.Ast.analyze/1]})
    start_supervised!(Engine.Dispatch)
    start_supervised!(Engine.ApplicationCache)
    start_supervised!(Engine.ModuleMappings)
    start_supervised!({Engine.Compilation.Tracer, nil})
    start_supervised!({Expert.Project.Store, []})
    Expert.Project.Store.set_projects([project])
    patch(Expert.Project.EngineRuntime, :available?, fn _project -> true end)
    start_supervised!({Sqlite, [project, runtime_versions: %{erlang: "test", elixir: "test"}]})
    start_supervised!({Search.Store, [project, Sqlite]})
    start_supervised!({ModuleRegistry, project})

    patch(Engine, :broadcast, :ok)

    patch(EngineApi, :analyze, fn ^project, document, opts ->
      Forge.Ast.analyze(document, opts)
    end)

    patch(EngineApi, :application, fn ^project, _module -> :example end)
    patch(EngineApi, :available_module?, fn ^project, _module -> false end)
    patch(EngineApi, :module_exports, fn ^project, module -> Engine.Modules.exports(module) end)

    patch(Engine.ManagerApi, :search_store_exact, fn ^project, subject, constraints ->
      Search.Store.exact(project, subject, constraints)
    end)

    patch(Engine.ManagerApi, :search_store_exact_many, fn ^project, subjects, constraints ->
      Search.Store.exact_many(project, subjects, constraints)
    end)

    patch(Engine.ManagerApi, :search_store_prefix, fn ^project, prefix, constraints ->
      Search.Store.prefix(project, prefix, constraints)
    end)

    Expert.Project.Store.transition(project, :ready)
    paths = TracedBuild.build(project, @sources)

    entries =
      Enum.flat_map(paths, fn {_relative_path, path} ->
        {:ok, entries} = Source.index(path, File.read!(path), nil, project)
        entries
      end)

    :ok = Search.Store.replace(project, entries)

    {:ok, project: project, paths: paths}
  end

  @renamed %{
    "lib/users.ex" =>
      {"def get(id), do: id\nend\n\ndefmodule", "def fetch(id), do: id\nend\n\ndefmodule"},
    "lib/via_use.ex" => [
      {"def remote(x), do: Users.get(x)", "def remote(x), do: Users.fetch(x)"},
      {"x |> Users.get()", "x |> Users.fetch()"},
      {"&Users.get/1", "&Users.fetch/1"},
      {"apply(Users, :get, [x])", "apply(Users, :fetch, [x])"}
    ],
    "lib/shadow.ex" =>
      {"def injected(x), do: Users.get(x)", "def injected(x), do: Users.fetch(x)"},
    "lib/direct.ex" => {"Users.get(x)", "Users.fetch(x)"}
  }

  describe "renaming a function called through an injected alias" do
    test "from its definition edits every call", context do
      assert rename(context, "lib/users.ex", "def g|et(id)", "fetch") == expected(@renamed)
    end

    for {name, cursor} <- [
          {"a remote call", "def remote(x), do: Users.g|et(x)"},
          {"a piped call", "x |> Users.g|et()"},
          {"a capture", "&Users.g|et/1"}
        ] do
      test "from #{name} edits every call", context do
        assert rename(context, "lib/via_use.ex", unquote(cursor), "fetch") == expected(@renamed)
      end
    end

    test "from its definition edits the calls of a file that no longer compiles", context do
      path = context.paths["lib/via_use.ex"]

      broken =
        String.replace(
          @sources["lib/via_use.ex"],
          "  def remote(x)",
          "  def broken, do: missing()\n\n  def remote(x)"
        )

      index_on_type(context, path, broken)
      :ok = Document.Store.open(Document.Path.to_uri(path), broken, 2)

      renamed = rename(context, "lib/users.ex", "def g|et(id)", "fetch")

      assert renamed["lib/via_use.ex"] =~ "def remote(x), do: Users.fetch(x)"
      assert renamed["lib/via_use.ex"] =~ "x |> Users.fetch()"
      assert renamed["lib/via_use.ex"] =~ "def broken, do: missing()"
    end

    test "prepares the rename from the call", context do
      {document, analysis, position} =
        open(context, "lib/via_use.ex", "def remote(x), do: Users.g|et(x)")

      compiled_call = References.compiled_call(context.project, analysis, position)
      assert compiled_call == {RenameInjected.Users, :get, 1}

      assert {:ok, "get", range} = Rename.prepare(analysis, position, compiled_call)
      assert Document.fragment(document, range.start, range.end) == "get"
    end

    test "renames the function of the file's own alias where that one is in effect", context do
      results = rename(context, "lib/shadow.ex", "def local(x), do: Users.g|et(x)", "fetch")

      assert Enum.sort(Map.keys(results)) == ["lib/shadow.ex", "lib/users.ex"]
      assert results["lib/shadow.ex"] =~ "def injected(x), do: Users.get(x)"
      assert results["lib/shadow.ex"] =~ "def local(x), do: Users.fetch(x)"
      assert results["lib/users.ex"] =~ "RenameInjected.Users do\n  def get(id)"
      assert results["lib/users.ex"] =~ "RenameInjected.Other.Users do\n  def fetch(id)"
    end

    test "is refused for a document with unsaved changes", context do
      {_document, analysis, position} =
        open(context, "lib/via_use.ex", "def remote(x), do: Users.g|et(x)", &(&1 <> "# edit\n"))

      assert References.compiled_call(context.project, analysis, position) == nil
      assert {:ok, nil} = Rename.prepare(analysis, position, nil)
      assert {:error, :not_renamable} = Rename.rename(analysis, position, "fetch", nil)
    end

    test "is refused when the file changed after the build", context do
      path = context.paths["lib/via_use.ex"]
      File.write!(path, File.read!(path) <> "# saved, not built\n")

      {_document, analysis, position} =
        open(context, "lib/via_use.ex", "def remote(x), do: Users.g|et(x)")

      assert References.compiled_call(context.project, analysis, position) == nil
    end
  end

  # what the Engine and the manager do with unsaved text
  defp index_on_type(context, path, text) do
    document = Document.new(path, text, 2)

    {_result, traces} =
      Engine.Compilation.Tracer.document_compile(fn ->
        Engine.Build.Document.compile(document)
      end)

    assert traces == []
    assert {:ok, indexed_path, entries} = Indexer.document(context.project, document, traces)
    assert :ok = Search.Store.apply_index_update(context.project, entries, [indexed_path])
  end

  # Returns the new text of each edited file
  defp rename(context, relative_path, cursor, new_name) do
    {_document, analysis, position} = open(context, relative_path, cursor)
    compiled_call = References.compiled_call(context.project, analysis, position)

    assert {:ok, changes} = Rename.rename(analysis, position, new_name, compiled_call)

    relative_paths = Map.new(context.paths, fn {relative, path} -> {path, relative} end)

    Map.new(changes, fn %Document.Changes{document: document, edits: edits} ->
      {:ok, edited} = Document.apply_content_changes(document, document.version + 1, edits)
      {Map.fetch!(relative_paths, document.path), Document.to_string(edited)}
    end)
  end

  defp expected(replacements) do
    Map.new(replacements, fn {relative_path, replacements} ->
      source =
        replacements
        |> List.wrap()
        |> Enum.reduce(@sources[relative_path], fn {old, new}, source ->
          assert source =~ old
          String.replace(source, old, new)
        end)

      {relative_path, source}
    end)
  end

  # Opens the file with the cursor where `cursor`, a fragment of it, has its `|`
  defp open(context, relative_path, cursor, edit \\ &Function.identity/1) do
    path = context.paths[relative_path]
    fragment = strip_cursor(cursor)
    text = path |> File.read!() |> edit.() |> String.replace(fragment, cursor, global: false)
    {position, text} = pop_cursor(text)

    uri = Document.Path.to_uri(path)
    :ok = Document.Store.open(uri, text, 1)
    {:ok, document, analysis} = Document.Store.fetch(uri, :analysis)

    {document, analysis, position}
  end
end
