defmodule Expert.CLI.RefsTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Expert.CLI.Refs

  @moduletag :tmp_dir

  defp run(args) do
    {{code, stdout}, stderr} =
      with_io(:stderr, fn -> with_io(fn -> Refs.run(args) end) end)

    {code, stdout, stderr}
  end

  test "documents its options and exit codes, and what it never sees" do
    assert {0, help, ""} = run(["--help"])

    for expected <- ~w(--json --no-refresh --project apply/3 macros) do
      assert help =~ expected
    end

    assert help =~ "Exit status"
    assert {0, ^help, ""} = run(["-h"])
  end

  test "rejects usage errors on stderr, with an example" do
    for args <- [[], ["MyApp.Users"], ["a.b/1", "--json"], ["A.b/1", "C.d/2"], ["--nope", "A.b"]] do
      assert {2, "", stderr} = run(args), "accepted #{inspect(args)}"
      assert stderr =~ "expert refs"
    end
  end

  test "needs a mix project", %{tmp_dir: tmp_dir} do
    assert {2, "", stderr} = run(["A.b/1", "--project", "/"])
    assert stderr =~ "no Mix project"

    assert {2, "", stderr} = run(["A.b/1", "--project", Path.join(tmp_dir, "nowhere")])
    assert stderr =~ "does not exist"
  end

  test "doesn't build an index when told not to", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "mix.exs"), """
    defmodule RefsTest.MixProject do
      use Mix.Project
      def project, do: [app: :refs_test, version: "0.1.0"]
    end
    """)

    assert {2, "", stderr} = run(["A.b/1", "--no-refresh", "--project", tmp_dir])
    assert stderr =~ "no usable index"
    assert stderr =~ "without --no-refresh"
    refute File.exists?(Path.join(tmp_dir, ".expert"))
  end
end
