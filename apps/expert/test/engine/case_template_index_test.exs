defmodule Engine.CaseTemplateIndexTest do
  use ExUnit.Case, async: false

  import Forge.EngineApi.Messages

  alias Expert.EngineApi
  alias Expert.EngineNode
  alias Expert.EngineSupervisor
  alias Expert.Integrations.Cache
  alias Expert.Search
  alias Expert.Search.Indexer.ModuleRegistry
  alias Expert.Search.Store.Backends.Sqlite
  alias Forge.Document
  alias Forge.Project

  @moduletag :tmp_dir

  @sources %{
    "mix.exs" => """
    defmodule TemplateProject.MixProject do
      use Mix.Project
      def project, do: [app: :template_project, version: "0.1.0", elixirc_paths: paths(Mix.env())]

      defp paths(:test), do: ["lib", "test/support"]
      defp paths(_), do: ["lib"]
    end
    """,
    "lib/repo.ex" => """
    defmodule TemplateProject.Repo do
      def get(id), do: id
    end

    defmodule TemplateProject.Fake do
      def name, do: "name"
    end
    """,
    "lib/factory.ex" => """
    defmodule TemplateProject.Factory do
      def insert(name), do: name
    end

    defmodule TemplateProject.Helpers do
      def help, do: :ok
    end
    """,
    "test/support/data_case.ex" => """
    defmodule TemplateProject.DataCase do
      use ExUnit.CaseTemplate

      using do
        quote do
          import TemplateProject.{Factory, Helpers}
          alias TemplateProject.{Fake, Repo}
        end
      end
    end
    """,
    "test/repo_test.exs" => """
    defmodule TemplateProject.RepoTest do
      use TemplateProject.DataCase, async: true

      test "gets" do
        Repo.get(insert(:user))
        Fake.name()
        help()
      end
    end
    """
  }

  test "indexes what a case template injects into a test file", %{tmp_dir: tmp_dir} do
    for {relative_path, source} <- @sources do
      path = Path.join(tmp_dir, relative_path)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, source)
    end

    project = tmp_dir |> Document.Path.to_uri() |> Project.new()
    start_engine(project)

    EngineApi.schedule_compile(project, true)
    assert_receive project_compiled(status: :success), 60_000
    assert :ok = Search.Indexer.create_index(project)

    assert reference_lines(project, "TemplateProject.Repo.get/1") == [5]
    assert reference_lines(project, "TemplateProject.Fake.name/0") == [6]
    assert reference_lines(project, "TemplateProject.Factory.insert/1") == [5]
    assert reference_lines(project, "TemplateProject.Helpers.help/0") == [7]
    assert reference_lines(project, "Repo.get/1") == []
  end

  defp start_engine(project) do
    start_supervised!({DynamicSupervisor, Expert.EngineBuild.DynamicSupervisor.options()})
    start_supervised!(Expert.EngineBuilds)
    start_supervised!(Forge.NodePortMapper)
    start_supervised!({EngineSupervisor, project})
    {:ok, _, _} = EngineNode.start(project)
    EngineApi.register_listener(project, self(), [:all])

    start_supervised!({Expert.Project.Store, []})
    Expert.Project.Store.set_projects([project])
    Expert.Project.Store.transition(project, :ready)
    start_supervised!({Sqlite, [project, runtime_versions: %{erlang: "test", elixir: "test"}]})
    start_supervised!({Search.Store, [project, Sqlite]})
    start_supervised!({ModuleRegistry, project})
    start_supervised!({Cache, project})
  end

  defp reference_lines(project, subject) do
    {:ok, entries} = Search.Store.exact(project, subject, type: :_, subtype: :reference)

    for entry <- entries, String.ends_with?(entry.path, "repo_test.exs"), uniq: true do
      entry.range.start.line
    end
  end
end
