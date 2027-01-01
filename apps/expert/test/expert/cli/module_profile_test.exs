defmodule Expert.CLI.ModuleProfileTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Expert.CLI.ModuleProfile

  @moduletag :tmp_dir

  defp run(args) do
    {{code, stdout}, stderr} =
      with_io(:stderr, fn -> with_io(fn -> ModuleProfile.run(args) end) end)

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
    for args <- [[], ["users"], [":lists"], ["A.b/1"], ["A", "B"], ["--nope", "A"]] do
      assert {2, "", stderr} = run(args), "accepted #{inspect(args)}"
      assert stderr =~ "expert module"
    end
  end

  test "doesn't build an index when told not to", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "mix.exs"), """
    defmodule ModuleTest.MixProject do
      use Mix.Project
      def project, do: [app: :module_test, version: "0.1.0"]
    end
    """)

    assert {2, "", stderr} = run(["A", "--no-refresh", "--project", tmp_dir])
    assert stderr =~ "`expert module` without --no-refresh"
    refute File.exists?(Path.join(tmp_dir, ".expert"))
  end
end
