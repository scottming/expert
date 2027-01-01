defmodule Engine.CLIRefsTest do
  use ExUnit.Case, async: false
  use Patch

  import ExUnit.CaptureIO

  alias Expert.CLI.Refs

  @moduletag :tmp_dir

  @sources %{
    "mix.exs" => """
    defmodule RefsProject.MixProject do
      use Mix.Project
      def project, do: [app: :refs_project, version: "0.1.0"]
    end
    """,
    "lib/users.ex" => """
    defmodule RefsProject.Users do
      def get(id), do: id
    end
    """,
    "lib/web.ex" => """
    defmodule RefsProject.Web do
      defmacro __using__(_), do: quote(do: alias(RefsProject.Users))
    end
    """,
    "lib/via_use.ex" => """
    defmodule RefsProject.ViaUse do
      use RefsProject.Web

      def a(x), do: Users.get(x)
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
    patch(Forge.Project, :entropy, 4711)

    {:ok, root: Expert.CLI.ProjectIndex.realpath(tmp_dir)}
  end

  defp run(root, args) do
    {{code, stdout}, stderr} =
      with_io(:stderr, fn ->
        with_io(fn -> Refs.run(args ++ ["--project", root]) end)
      end)

    {code, stdout, stderr}
  end

  defp json(root, args) do
    {code, stdout, stderr} = run(root, args ++ ["--json"])
    {code, Jason.decode!(stdout), stderr}
  end

  test "builds and refreshes the index", %{root: root} do
    assert {0, answer, stderr} = json(root, ["RefsProject.Users.get/1"])
    assert stderr =~ "no index yet"
    assert %{"state" => "refreshed", "build" => "ok"} = answer["index"]

    assert [%{"path" => "lib/via_use.ex", "line" => 4, "caller" => "RefsProject.ViaUse.a/1"}] =
             answer["references"]

    assert {0, stdout, ""} = run(root, ["RefsProject.Users.get/1"])

    assert stdout == """
           RefsProject.Users.get/1: 1 reference in 1 file
           defined at lib/users.ex:2

           lib/via_use.ex
             4  RefsProject.ViaUse.a/1  def a(x), do: Users.get(x)
           """

    File.write!(Path.join(root, "lib/other.ex"), """
    defmodule RefsProject.Other do
      def b, do: RefsProject.Users.get(1)
    end
    """)

    assert {0, answer, stderr} = json(root, ["RefsProject.Users.get/1", "--no-refresh"])
    assert %{"state" => "stale", "changed" => ["lib/other.ex"]} = answer["index"]
    assert [_] = answer["references"]
    assert [%{"path" => "lib/other.ex", "reason" => "text"}] = answer["possible"]
    assert stderr =~ "lib/other.ex"

    assert {0, answer, stderr} = json(root, ["RefsProject.Users.get/1"])
    assert stderr =~ "1 file changed"
    assert answer["index"]["state"] == "refreshed"
    assert length(answer["references"]) == 2
    assert answer["possible"] == []

    assert {1, answer, _stderr} = json(root, ["RefsProject.Users.gte/1"])
    assert answer["found"] == false
    assert "RefsProject.Users.get/1" in answer["suggestions"]

    # a build that fails is reported, and not repeated while nothing changes
    File.write!(Path.join(root, "lib/broken.ex"), """
    defmodule RefsProject.Broken do
      def c, do: missing()
    end
    """)

    assert {0, answer, _stderr} = json(root, ["RefsProject.Users.get/1"])
    assert %{"state" => "refreshed", "build" => "failed"} = answer["index"]
    assert Enum.any?(answer["index"]["notes"], &(&1 =~ "does not compile"))
    assert length(answer["references"]) == 2

    assert {0, answer, stderr} = json(root, ["RefsProject.Users.get/1"])
    assert %{"state" => "fresh", "build" => "failed"} = answer["index"]
    refute stderr =~ "compiling"

    # a file that doesn't parse can't be indexed: it is reported, not retried
    File.write!(
      Path.join(root, "lib/broken.ex"),
      "defmodule RefsProject.Broken do\n  def c, do: (\n"
    )

    assert {0, answer, _stderr} = json(root, ["RefsProject.Users.get/1"])
    assert Enum.any?(answer["index"]["notes"], &(&1 =~ "lib/broken.ex"))

    assert {0, answer, stderr} = json(root, ["RefsProject.Users.get/1"])
    refute stderr =~ "compiling"
    assert Enum.any?(answer["index"]["notes"], &(&1 =~ "lib/broken.ex"))

    File.rm!(Path.join(root, "lib/broken.ex"))
    assert {0, answer, _stderr} = json(root, ["RefsProject.Users.get/1"])
    assert %{"state" => "refreshed", "build" => "ok", "notes" => []} = answer["index"]
  end
end
