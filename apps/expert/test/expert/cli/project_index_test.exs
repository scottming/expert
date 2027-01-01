defmodule Expert.CLI.ProjectIndexTest do
  use ExUnit.Case, async: false

  alias Expert.CLI.ProjectIndex
  alias Expert.Integrations
  alias Expert.Search
  alias Expert.Search.Indexer.Manifest
  alias Expert.Search.Indexer.ManifestStore
  alias Expert.Search.Indexer.Source
  alias Expert.Search.Store.Backends.Sqlite
  alias Forge.Document
  alias Forge.Project

  @moduletag :tmp_dir

  @versions %{erlang: Forge.VM.Versions.current().erlang, elixir: System.version()}

  setup %{tmp_dir: tmp_dir} do
    root = ProjectIndex.realpath(tmp_dir)

    write(root, "mix.exs", """
    defmodule IndexTest.MixProject do
      use Mix.Project
      def project, do: [app: :index_test, version: "0.1.0"]
    end
    """)

    write(root, "lib/a.ex", "defmodule IndexTest.A do\n  def a, do: :ok\nend\n")
    write(root, "lib/page.heex", "<p></p>\n")
    write(root, "deps/dep/lib/dep.ex", "defmodule Dep do\nend\n")
    write(root, "deps/dep/lib/dep.heex", "\n")
    write(root, "assets/node_modules/x/y.eex", "\n")

    project = root |> Document.Path.to_uri() |> Project.new()

    {:ok, project: project, root: root}
  end

  defp write(root, relative, content) do
    path = Path.join(root, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    path
  end

  # what a finished full index leaves behind
  defp index(project, root, opts \\ []) do
    start_supervised!({Sqlite, [project, runtime_versions: @versions]})
    start_supervised!({Search.Store, [project, Sqlite]})
    :ok = Search.Store.enable(project)

    paths = Enum.map(["mix.exs", "lib/a.ex"], &Path.join(root, &1))

    entries =
      Enum.flat_map(paths, fn path ->
        {:ok, entries} = Source.index(path, File.read!(path))
        entries
      end)

    :ok = Search.Store.replace(project, entries)
    manifest = Manifest.new(Enum.map(paths, &elem(Manifest.Entry.source(&1), 1)))
    :ok = ManifestStore.commit(project, manifest)

    case Keyword.get(opts, :integrations, Integrations.indexer_module_names()) do
      nil -> :ok
      names -> :ok = ManifestStore.record_integrations(project, names)
    end

    stop_supervised!({Search.Store, Project.unique_name(project)})
    stop_supervised!({Sqlite, Project.unique_name(project)})
  end

  defp relative(paths, root), do: paths |> Enum.map(&Path.relative_to(&1, root)) |> Enum.sort()

  describe "finding the project" do
    test "is the nearest mix project, from a directory or a file in it", %{root: root} do
      assert ProjectIndex.project_root(root) == {:ok, root}
      assert ProjectIndex.project_root(Path.join(root, "lib")) == {:ok, root}
      assert ProjectIndex.project_root(Path.join(root, "lib/a.ex")) == {:ok, root}
      assert ProjectIndex.project_root(Path.join(root, "deps/dep")) == {:ok, root}
    end

    test "is the umbrella for one of its apps", %{root: root} do
      write(root, "umbrella/mix.exs", """
      defmodule U.MixProject do
        use Mix.Project
        def project, do: [apps_path: "apps"]
      end
      """)

      write(root, "umbrella/apps/one/mix.exs", "")

      assert ProjectIndex.project_root(Path.join(root, "umbrella/apps/one")) ==
               {:ok, Path.join(root, "umbrella")}
    end

    test "is not there without a mix.exs" do
      assert ProjectIndex.project_root("/") == :error
    end

    test "resolves symbolic links", %{root: root} do
      link = Path.join(root, "link")
      File.ln_s!("lib", link)

      assert ProjectIndex.realpath(Path.join(link, "a.ex")) == Path.join(root, "lib/a.ex")
      assert ProjectIndex.project_root(link) == {:ok, root}
    end
  end

  test "reports a missing index", %{project: project, root: root} do
    assert {:ok, %ProjectIndex{schema: :missing, changed: [], complete?: false} = index} =
             ProjectIndex.inspect(project)

    assert relative(index.files, root) == ["lib/a.ex", "lib/page.heex", "mix.exs"]
  end

  test "is fresh when the sources are the ones indexed", %{project: project, root: root} do
    index(project, root)

    assert {:ok, %ProjectIndex{schema: :current, complete?: true, changed: [], build: :unknown}} =
             ProjectIndex.inspect(project)
  end

  test "lists the sources that changed, appeared or disappeared", %{
    project: project,
    root: root
  } do
    index(project, root)

    write(root, "lib/a.ex", "defmodule IndexTest.A do\n  def a, do: :changed\nend\n")
    write(root, "lib/b.ex", "defmodule IndexTest.B do\nend\n")
    File.rm!(Path.join(root, "mix.exs"))
    write(root, "mix.exs", File.read!(Path.join(root, "lib/a.ex")))
    write(root, "lib/page.heex", "changed templates are read anew\n")

    assert {:ok, index} = ProjectIndex.inspect(project)
    assert relative(index.changed, root) == ["lib/a.ex", "lib/b.ex", "mix.exs"]

    File.rm!(Path.join(root, "lib/a.ex"))
    assert {:ok, index} = ProjectIndex.inspect(project)
    assert "lib/a.ex" in relative(index.changed, root)
  end

  test "doesn't trust an index made without the engine", %{project: project, root: root} do
    index(project, root, integrations: nil)
    assert {:ok, %ProjectIndex{complete?: false}} = ProjectIndex.inspect(project)
  end

  test "remembers that the build failed, until the sources or dependencies change", %{
    project: project,
    root: root
  } do
    index(project, root, integrations: nil)
    :ok = ProjectIndex.record_build(project, :failed, [])

    assert {:ok, %ProjectIndex{complete?: true, build: :failed}} = ProjectIndex.inspect(project)

    write(root, "mix.lock", "%{}\n")
    assert {:ok, %ProjectIndex{complete?: false}} = ProjectIndex.inspect(project)
  end

  test "distrusts a good index once the dependencies change", %{project: project, root: root} do
    index(project, root)
    :ok = ProjectIndex.record_build(project, :ok, [])
    assert {:ok, %ProjectIndex{complete?: true, build: :ok}} = ProjectIndex.inspect(project)

    write(root, "mix.lock", "%{}\n")
    assert {:ok, %ProjectIndex{complete?: false}} = ProjectIndex.inspect(project)
  end

  test "doesn't keep refreshing for a file that doesn't parse", %{project: project, root: root} do
    index(project, root)
    broken = write(root, "lib/broken.ex", "defmodule Broken do\n  def a, do: (\nend\n")
    edited = write(root, "lib/a.ex", "defmodule IndexTest.A do\nend\n")

    :ok = ProjectIndex.record_build(project, :failed, [broken, edited])

    # only what can't be indexed is set aside
    assert {:ok, %ProjectIndex{changed: [^edited], unindexed: [^broken]}} =
             ProjectIndex.inspect(project)

    File.rm!(broken)
    assert {:ok, %ProjectIndex{changed: changed, unindexed: []}} = ProjectIndex.inspect(project)
    assert changed == [edited, broken]
  end

  describe "reading an index" do
    test "changes nothing in it", %{project: project, root: root} do
      index(project, root)
      database = Sqlite.database_path(project, @versions)
      before = {File.read!(database), File.ls!(Path.dirname(database))}

      start_supervised!({Sqlite, [project, runtime_versions: @versions, read_only: true]})
      start_supervised!({Search.Store, [project, Sqlite]})
      assert :ok = Search.Store.enable(project)

      assert {:ok, [_ | _]} = Search.Store.prefix(project, "IndexTest.A.a/", type: :_)
      assert {:error, _} = Search.Store.replace(project, [])

      stop_supervised!({Search.Store, Project.unique_name(project)})
      stop_supervised!({Sqlite, Project.unique_name(project)})

      assert {File.read!(database), File.ls!(Path.dirname(database))} == before
    end

    test "refuses another schema and leaves it alone", %{project: project, root: root} do
      index(project, root)
      database = Sqlite.database_path(project, @versions)

      {:ok, db} = Exqlite.Sqlite3.open(database)
      :ok = Exqlite.Sqlite3.execute(db, "UPDATE schema SET version = 9999")
      :ok = Exqlite.Sqlite3.close(db)
      before = File.read!(database)

      assert {:ok, %ProjectIndex{schema: :newer}} = ProjectIndex.inspect(project)

      backend =
        start_supervised!({Sqlite, [project, runtime_versions: @versions, read_only: true]})

      assert {:error, {:schema_version, 9999}} = Sqlite.prepare(backend)
      assert File.read!(database) == before
    end
  end
end
