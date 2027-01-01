defmodule Expert.CLI.ModuleProfile.CoChangeTest do
  use ExUnit.Case, async: true

  alias Expert.CLI.ModuleProfile.CoChange
  alias Expert.CLI.ModuleProfile.History

  @moduletag :tmp_dir

  defp git(root, args) do
    settings = [
      "-c",
      "user.name=test",
      "-c",
      "user.email=test@example.com",
      "-c",
      "commit.gpgsign=false",
      "-c",
      "core.hooksPath=/dev/null"
    ]

    {output, 0} = System.cmd("git", ["-C", root] ++ settings ++ args, stderr_to_stdout: true)
    output
  end

  defp commit(root, files) do
    for {relative, content} <- files, do: File.write!(Path.join(root, relative), content)

    git(root, ["add", "-A"])
    git(root, ["commit", "-q", "-m", "change"])
  end

  # a function of several lines each, as a rename is only followed between similar files
  defp source(values) do
    functions =
      for {name, value} <- values do
        """
          def #{name} do
            value = #{value}
            value
          end

        """
      end

    "defmodule T do\n#{functions}end\n"
  end

  defp analyze(root, path, groups \\ []) do
    {:ok, history} = History.read(Path.join(root, path))

    CoChange.analyze(history, "T", MapSet.new(~w(a b c d)), groups, &File.exists?/1)
  end

  setup %{tmp_dir: tmp_dir} do
    root = Expert.CLI.ProjectIndex.realpath(tmp_dir)
    git(root, ["init", "-q"])
    {:ok, root: root}
  end

  test "counts what changes together, across a rename", %{root: root} do
    commit(root, [{"old.ex", source(a: 1, b: 1, c: 1, d: 1)}])
    commit(root, [{"old.ex", source(a: 2, b: 2, c: 1, d: 1)}, {"other.ex", "1"}])

    git(root, ["mv", "old.ex", "new.ex"])
    commit(root, [{"new.ex", source(a: 3, b: 3, c: 1, d: 1)}, {"other.ex", "2"}])
    commit(root, [{"new.ex", source(a: 3, b: 3, c: 2, d: 2)}])

    # a version that doesn't parse spoils the commit that makes it and the one after
    commit(root, [{"new.ex", "defmodule T do\n  def a( do\nend\n"}])
    commit(root, [{"new.ex", source(a: 4, b: 3, c: 2, d: 2)}])

    # a sweep over many files
    sweep = for n <- 1..51, do: {"f#{n}.ex", "x"}
    commit(root, [{"new.ex", source(a: 5, b: 3, c: 3, d: 2)} | sweep])

    File.write!(Path.join(root, "new.ex"), "uncommitted (")

    assert {:ok, result} = analyze(root, "new.ex", [["a", "b"], ["c", "d"]])

    assert %{commits: 7, sweeping: 1, functions_of: 3, uncommitted?: true} = result
    assert result.not_counted == %{creation: 1, bulk: 0, unparsed: 2}
    assert result.pairs == [{"a", "b", 2, 2, 2}]
    assert result.files == [{Path.join(root, "other.ex"), 2}]
    assert result.files_of == 6
    assert result.groups == [%{commits: 2, several: 2}, %{commits: 1, several: 1}]
    assert result.between_groups == [%{groups: {1, 2}, both: 0, either: 3}]
  end

  test "is skipped for too little history", %{root: root} do
    commit(root, [{"one.ex", source(a: 1)}])

    assert {:skip, reason} = analyze(root, "one.ex")
    assert reason =~ "1 commits"
  end

  test "is skipped for a repository without commits", %{root: root} do
    File.write!(Path.join(root, "one.ex"), source(a: 1))

    assert {:skip, _reason} = History.read(Path.join(root, "one.ex"))
  end

  test "is skipped for a shallow clone", %{root: root} do
    commit(root, [{"one.ex", source(a: 1)}])
    commit(root, [{"one.ex", source(a: 2)}])

    clone = root <> "_clone"
    on_exit(fn -> File.rm_rf!(clone) end)
    git(root, ["clone", "-q", "--depth", "1", "file://" <> root, clone])

    assert History.read(Path.join(clone, "one.ex")) ==
             {:skip, "the repository is a shallow clone"}
  end

  test "is skipped outside a repository" do
    # the test directories are inside this repository
    directory = Path.join(System.tmp_dir!(), "no_repo_#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)

    assert History.read(Path.join(directory, "one.ex")) == {:skip, "not in a git repository"}
  end
end
