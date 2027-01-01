defmodule Engine.CLIModuleTest do
  use ExUnit.Case, async: false
  use Patch

  import ExUnit.CaptureIO

  alias Expert.CLI.ModuleProfile

  @moduletag :tmp_dir

  @sources %{
    "mix.exs" => """
    defmodule ModuleProject.MixProject do
      use Mix.Project
      def project, do: [app: :module_project, version: "0.1.0"]
    end
    """,
    "lib/repo_base.ex" => """
    defmodule ModuleProject.RepoBase do
      def __adapter__, do: nil
      def get_dynamic_repo, do: __MODULE__
      def get(id), do: id
      def all(queryable), do: queryable
    end
    """,
    "lib/guard.ex" => """
    defmodule ModuleProject.Guard do
      defmacro defwrite(name) do
        quote do
          def unquote(name)(value), do: value
        end
      end
    end
    """,
    "lib/repo.ex" => """
    defmodule ModuleProject.Repo do
      import ModuleProject.Guard
      alias ModuleProject.RepoBase

      defdelegate get(id), to: RepoBase
      defdelegate all(queryable), to: RepoBase

      defwrite(:transaction)
    end
    """,
    "lib/users.ex" => """
    defmodule ModuleProject.Users do
      alias ModuleProject.Repo

      def get(id, opts \\\\ []), do: {Repo.get(id), opts}
      def save(user), do: Repo.transaction(user)
    end
    """,
    "lib/web.ex" => """
    defmodule ModuleProject.Web do
      defmacro __using__(_), do: quote(do: alias(ModuleProject.Users))
    end
    """,
    "lib/via_use.ex" => """
    defmodule ModuleProject.ViaUse do
      use ModuleProject.Web

      def a(x), do: Users.get(x)
      def b(x), do: Users.save(x)
    end
    """
  }

  setup %{tmp_dir: tmp_dir} do
    for {relative_path, source} <- @sources do
      path = Path.join(tmp_dir, relative_path)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, source)
    end

    # tests keep one database per project instance, and each run makes its own
    patch(Forge.Project, :entropy, 4712)

    {:ok, root: Expert.CLI.ProjectIndex.realpath(tmp_dir)}
  end

  defp run(root, args) do
    {{code, stdout}, stderr} =
      with_io(:stderr, fn ->
        with_io(fn -> ModuleProfile.run(args ++ ["--project", root]) end)
      end)

    {code, stdout, stderr}
  end

  defp git(root, args) do
    settings = [
      "-c",
      "user.name=t",
      "-c",
      "user.email=t@example.com",
      "-c",
      "commit.gpgsign=false"
    ]

    {_, 0} = System.cmd("git", ["-C", root] ++ settings ++ args, stderr_to_stdout: true)
  end

  test "builds the index and summarizes a module", %{root: root} do
    git(root, ["init", "-q"])
    git(root, ["add", "lib", "mix.exs"])
    git(root, ["commit", "-q", "-m", "first"])

    assert {0, stdout, stderr} = run(root, ["ModuleProject.Users", "--json"])
    assert stderr =~ "no index yet"
    profile = Jason.decode!(stdout)

    assert %{"found" => true, "index" => %{"state" => "refreshed", "build" => "ok"}} = profile
    assert profile["depends_on"] == ["ModuleProject.Repo"]
    assert %{"skipped" => "too little history, 1 commits" <> _} = profile["co_change"]

    assert [
             %{
               "name" => "get",
               "arities" => [1, 2],
               "lines" => [4, 4],
               "callers" => %{"modules" => ["ModuleProject.ViaUse"]},
               "effects" => [%{"kind" => "db", "reached" => "here"}]
             },
             %{"name" => "save", "effects" => [%{"kind" => "db", "reached" => "here"}]}
           ] = profile["functions"]

    assert {0, stdout, ""} = run(root, ["ModuleProject.Users"])
    assert stdout =~ "get/1,2 4 | ViaUse | db\n"

    # the wrapper's macro-generated function is listed because it is called
    assert {0, stdout, ""} = run(root, ["ModuleProject.Repo"])
    assert stdout =~ ~r"transaction/1 \d+ \| Users \| generated, body unseen\n"

    assert {1, stdout, ""} = run(root, ["ModuleProject.User"])
    assert stdout =~ "not a module that the project defines"
    assert stdout =~ "ModuleProject.Users"

    assert {1, stdout, ""} = run(root, ["ModuleProject.User", "--json"])
    assert %{"found" => false, "suggestions" => ["ModuleProject.Users"]} = Jason.decode!(stdout)
  end
end
