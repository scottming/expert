defmodule Expert.CLI.ModuleProfile.ReportTest do
  use ExUnit.Case, async: false

  alias Expert.CLI.ModuleProfile.Format
  alias Expert.CLI.ModuleProfile.Report
  alias Expert.CLI.ProjectIndex
  alias Expert.Search
  alias Expert.Search.Indexer.Source
  alias Expert.Search.Store.Backends.Sqlite
  alias Forge.Document

  @moduletag :tmp_dir

  @sources %{
    "lib/users.ex" => """
    defmodule T.Users do
      alias T.Repo

      @doc "One user."
      def get(id, preload \\\\ [])
      def get(nil, _), do: nil
      def get(id, preload), do: Repo.get(id, preload)

      def create(attrs) do
        multi = Ecto.Multi.new() |> Ecto.Multi.insert(:user, attrs)
        T.Notify.welcome(multi)
      end

      def query(id), do: Ecto.Query.where(T.User, id: ^id)

      def commit(multi), do: Repo.transaction(multi)

      def only_tested, do: :ok
      def only_here, do: :ok
      def run, do: only_here()
      def unused, do: File.read("x")

      def stamp do
        :telemetry.execute([:a], %{}, %{})
        secret()
      end

      defp secret, do: :crypto.strong_rand_bytes(8)

      def dispatch(adapter), do: adapter.call()
    end
    """,
    "lib/repo.ex" => """
    defmodule T.Repo do
      alias T.RepoBase

      defdelegate get(id, preload), to: RepoBase
      defdelegate all(queryable), to: RepoBase
    end
    """,
    "lib/repo_base.ex" => """
    defmodule T.RepoBase do
      def get(id, preload), do: {id, preload}
      def all(queryable), do: queryable
    end
    """,
    "lib/notify.ex" => """
    defmodule T.Notify do
      def welcome(multi) do
        Logger.info("welcome")
        Ecto.Multi.run(multi, :mail, fn repo, _ -> repo.all(T.User) end)
        T.Mailer.deliver(multi)
      end
    end
    """,
    "lib/web.ex" => """
    defmodule T.Web do
      alias T.Users

      def show(id), do: Users.get(id)
      def new(attrs), do: {Users.create(attrs), Users.run()}
    end
    """,
    "lib/router.ex" => """
    defmodule T.Router do
      def routes, do: [T.Users]
    end
    """,
    "test/users_test.exs" => """
    defmodule T.UsersTest do
      def a, do: T.Users.only_tested()
    end
    """,
    "lib/components.ex" => """
    defmodule T.Components do
      def button(assigns), do: ~H"<.icon />"
      def icon(assigns), do: ~H"<i />"
      def flash(assigns), do: ~H"<p />"
      def modal(assigns), do: ~H"<p />"
    end
    """,
    "lib/helpers.ex" => """
    defmodule T.Web.Helpers do
      def path_for(id), do: id
      def url_for(id), do: id
      def title(id), do: id
      def sitemap_url(id), do: id
      def show_modal(id), do: id
      def blank(value), do: value
      def count(value), do: value
    end
    """,
    "lib/page_live.ex" => """
    defmodule T.PageLive do
      def render(assigns) do
        ~H\"\"\"
        <a href={Helpers.path_for(@id)}>{"\#{Helpers.title(@id)}"}</a>
        \"\"\"
      end
    end
    """,
    "lib/page_controller.ex" => """
    defmodule T.PageController do
      def show(id), do: {T.Web.Helpers.title(id), Helpers.title(id)}
    end
    """,
    "lib/sitemap.ex" => """
    defmodule T.Sitemap do
      require EEx

      template = "<loc><%= T.Web.Helpers.sitemap_url(id) %></loc>"

      EEx.function_from_string(:def, :render, template, [:id])
    end
    """,
    "lib/modal_live.ex" => """
    defmodule T.ModalLive do
      def render(assigns) do
        ~H\"\"\"
        <div>
          <a phx-click={show_modal(@id)}>open</a>
        </div>
        \"\"\"
      end

      def clean(values), do: Enum.map(values, &blank/1)
      def query, do: from(u in T.User, select: count(u.id))
    end
    """,
    "lib/web/json.ex" => """
    defmodule T.Web.JSON do
      def decode(text), do: text
    end
    """,
    "lib/json_page.ex" => """
    defmodule T.JSONPage do
      def render(assigns), do: ~H"{JSON.decode(@text)}"
    end
    """,
    "lib/views/page_view.ex" => """
    defmodule T.PageView do
      def heading(page), do: page
      def footer(page), do: page
    end
    """,
    "lib/views/profile_view.ex" => """
    defmodule T.ProfileView do
      import T.PageView, only: [footer: 1]
    end
    """,
    "lib/templates/profile/index.html.heex" => """
    <p>{footer(@page)}</p>
    """,
    "lib/templates/other/index.html.heex" => """
    <p>{footer(@page)}</p>
    """,
    "lib/templates/page/show.html.heex" => """
    <h1>{heading(@page)}</h1>
    """,
    "lib/prose.ex" => """
    defmodule T.Prose do
      @moduledoc "Call Helpers.url_for(id) for a URL."

      # Helpers.url_for(id)
      def text(assigns), do: {"Helpers.url_for(id)", assigns}
    end
    """,
    "lib/page.heex" => """
    <.button>Save</.button>
    """
  }

  @repo_exports [{"__adapter__", 0}, {"get_dynamic_repo", 0}, {"transaction", 1}]

  setup %{tmp_dir: tmp_dir} do
    project = tmp_dir |> Document.Path.to_uri() |> Forge.Project.new()
    start_supervised!({Sqlite, [project, runtime_versions: %{erlang: "test", elixir: "test"}]})
    start_supervised!({Search.Store, [project, Sqlite]})
    :ok = Search.Store.enable(project)

    root = Forge.Project.root_path(project)

    paths =
      Map.new(@sources, fn {relative, source} ->
        path = Forge.Path.native(Path.join(root, relative))
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, source)
        {relative, path}
      end)

    entries =
      for {relative, path} <- paths, Path.extname(relative) in [".ex", ".exs"], reduce: [] do
        entries ->
          {:ok, indexed} = Source.index(path, @sources[relative])
          indexed ++ entries
      end

    :ok = Search.Store.replace(project, entries)

    # the beam of a view says which templates it was compiled from
    view_beam = Path.join(root, "Elixir.T.PageView.beam")
    write_beam(view_beam, T.PageView, "lib/templates/page/show.html.heex")
    profile_beam = Path.join(root, "Elixir.T.ProfileView.beam")
    write_beam(profile_beam, T.ProfileView, "lib/templates/profile/index.html.heex")

    compiled =
      for {module, exports} <- [
            {"Elixir.T.RepoBase", @repo_exports},
            {"Elixir.T.Mailer", [{"deliver", 1}, {"deliver_many", 1}]},
            # as `Tesla` does
            {"Elixir.T.Client", [{"__adapter__", 0}]},
            {"Elixir.T.PageView", []},
            {"Elixir.T.ProfileView", []}
          ] do
        {Path.join(root, module <> ".beam"), module, :t, %{functions: exports, macros: []}}
      end

    :ok = Search.Store.replace_modules(project, compiled)

    index = %ProjectIndex{project: project, files: Map.values(paths)}

    {:ok, index: index, root: root, paths: paths}
  end

  defp write_beam(path, module, resource) do
    {:ok, ^module, binary} =
      :compile.forms(
        [{:attribute, 1, :module, module}, {:attribute, 2, :external_resource, [resource]}],
        []
      )

    File.write!(path, binary)
  end

  defp report(context, module) do
    {:ok, entries} = Report.entries(context.index.project, context.index.files, module)
    Report.build(entries, context.index, context.root, module)
  end

  defp function(report, name), do: Enum.find(report.functions, &(&1.name == name))

  test "merges the arities that defaults define, with the lines of every clause", context do
    assert %{arities: [1, 2], lines: {5, 7}} = context |> report("T.Users") |> function("get")
  end

  test "tells who calls each function", context do
    report = report(context, "T.Users")

    assert %{modules: ["T.Web"], tests: 0} = function(report, "get").callers
    assert %{modules: [], tests: 1, inside?: false} = function(report, "only_tested").callers
    assert %{modules: [], tests: 0, inside?: true} = function(report, "only_here").callers
    assert %{modules: [], tests: 0, inside?: false} = function(report, "unused").callers
    assert report.named_in == [context.paths["lib/router.ex"]]
  end

  test "finds effects here and by way of other modules", context do
    report = report(context, "T.Users")
    effects = &function(report, &1).reach.effects

    # a wrapper that delegates to a repo is one
    assert effects.("get") == [{"db", :here}]
    # the wrapper's transaction is nowhere in its source, as a macro would define it
    assert effects.("commit") == [{"db", :here}]
    assert effects.("unused") == [{"files", :here}]
    assert effects.("stamp") == [{"random", :here}, {"log", :here}]

    assert effects.("create") == [
             {"db", :elsewhere},
             {"mail", :elsewhere},
             {"log", :elsewhere}
           ]

    # building a query is no effect
    assert effects.("query") == []
    assert %{dynamic?: true} = function(report, "dispatch").reach
    assert %{private: 1} = function(report, "stamp").reach
  end

  test "lists the project modules it depends on", context do
    assert report(context, "T.Users").depends_on == ["T.Notify", "T.Repo"]
  end

  test "counts component tags as calls and templates as possible ones", context do
    report = report(context, "T.Components")

    assert %{templates: 1, modules: []} = function(report, "button").callers
    assert %{inside?: true} = function(report, "icon").callers
    assert report.groups.groups == [%{public: ["button", "icon"], members: ["button", "icon"]}]
  end

  test "counts calls that the index can't resolve as unconfirmed", context do
    report = report(context, "T.Web.Helpers")
    callers = &function(report, &1).callers

    # by a short name in `~H`, as a `use` would alias it
    assert %{modules: [], templates: 1} = callers.("path_for")
    # a file that is known to call it isn't counted again
    assert %{modules: ["T.PageController"], templates: 1} = callers.("title")
    # comments, docs and strings are no calls
    assert %{modules: [], templates: 0} = callers.("url_for")
    # in a template that `EEx.function_from_string` compiles
    assert %{modules: [], templates: 1} = callers.("sitemap_url")
    # without its module: in `~H`, and captured, but not what a query macro takes
    assert %{modules: [], templates: 1} = callers.("show_modal")
    assert %{modules: [], templates: 1} = callers.("blank")
    assert %{modules: [], templates: 0} = callers.("count")

    text = Format.text(report, context.root, %{state: :fresh, build: :ok, changed: [], notes: []})
    assert text =~ "path_for/1 2 | +1 unconfirmed | none seen\n"
    assert text =~ "url_for/1 3 | no caller seen | none seen\n"
  end

  test "takes a short name that is a module of its own for that module", context do
    # `JSON` is in the standard library
    report = report(context, "T.Web.JSON")

    assert %{templates: 0} = function(report, "decode").callers
  end

  test "knows the templates that a module is compiled from", context do
    report = report(context, "T.PageView")

    assert %{modules: [], templates: 0, inside?: true} = function(report, "heading").callers
  end

  test "follows an import into the templates of the module that imports", context do
    report = report(context, "T.PageView")

    # the template of a module that doesn't import it means another function
    assert %{modules: [], templates: 1, inside?: false} = function(report, "footer").callers
  end

  test "writes text that explains itself", context do
    report = report(context, "T.Users")
    info = %{state: :fresh, build: :ok, changed: [], notes: []}
    text = Format.text(report, context.root, info)

    assert text =~ "T.Users  lib/users.ex:1-31"
    assert text =~ "get/1,2 5-7 | Web | db\n"
    assert text =~ "only_tested/0 18 | only tests | none seen\n"
    assert text =~ "only_here/0 19 | only this module | none seen\n"
    assert text =~ "unused/0 21 | no caller seen | files\n"
    assert text =~ "create/1 9-12 | Web | db* mail* log*\n"
    assert text =~ "G1 (2): only_here, run\n  in no group: 8 public functions\n"
    assert text =~ "CO-CHANGE: skipped"
    refute text =~ "pure"
  end

  test "says which files changed since they were indexed", context do
    index = %{context.index | changed: [context.paths["lib/users.ex"]]}
    report = report(%{context | index: index}, "T.Users")

    assert [note] = report.notes
    assert note =~ "lib/users.ex changed since it was indexed"
    assert function(report, "get").reach.effects == [{"db", :here}]
  end

  test "suggests close names for a module the project doesn't define", context do
    {:ok, entries} = Report.entries(context.index.project, context.index.files, "T.User")

    refute Report.defines?(entries, "T.User")
    assert "T.Users" in Report.suggestions(entries, "T.User")
  end
end
