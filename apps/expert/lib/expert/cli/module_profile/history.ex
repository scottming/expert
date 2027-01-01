defmodule Expert.CLI.ModuleProfile.History do
  @moduledoc """
  Reads from git the commits that changed a file, following its renames.
  """

  @max_commits 300
  # more than any file has, so that a commit's diff holds both versions of it whole
  @whole_file "-U1000000"
  # a line that says nothing about which function changed, as a diff can move it
  @closers ["", "end", "end)", "end,", ")", "}", "]"]

  @type version_change :: %{
          old: binary(),
          new: binary(),
          removed: [pos_integer()],
          added: [pos_integer()]
        }

  @type commit :: %{
          sha: String.t(),
          # every file of the commit
          files: [Path.t()],
          # how the file itself changed, unless the commit only moved it
          change: version_change() | nil,
          created?: boolean()
        }

  @type t :: %{
          # the latest first
          commits: [commit()],
          capped?: boolean(),
          # the names the file has had
          paths: MapSet.t(Path.t()),
          uncommitted?: boolean()
        }

  @doc "The latest commits that changed `path`, or why there is no history to read."
  @spec read(Path.t()) :: {:ok, t()} | {:skip, String.t()}
  def read(path) do
    directory = Path.dirname(path)

    with git when is_binary(git) <- System.find_executable("git") || {:skip, "git was not found"},
         {:ok, top} <- top_level(git, directory),
         :ok <- complete(git, top),
         relative = Path.relative_to(path, top),
         {:ok, log} <- log(git, top, relative),
         {:ok, files} <- files(git, top, Enum.map(log, & &1.sha)) do
      absolute = &Path.join(top, &1)

      commits =
        Enum.map(log, fn commit ->
          %{
            sha: commit.sha,
            files: files |> Map.get(commit.sha, []) |> Enum.map(absolute),
            change: commit.change,
            created?: commit.created?
          }
        end)

      previous = for %{renamed_from: from} <- log, from != nil, do: from

      {:ok,
       %{
         commits: commits,
         capped?: length(commits) == @max_commits,
         paths: MapSet.new([relative | previous], absolute),
         uncommitted?: uncommitted?(git, top, relative)
       }}
    end
  end

  defp top_level(git, directory) do
    case System.cmd(git, ["-C", directory, "rev-parse", "--show-toplevel"],
           stderr_to_stdout: true
         ) do
      {top, 0} -> {:ok, String.trim_trailing(top, "\n")}
      _ -> {:skip, "not in a git repository"}
    end
  end

  defp complete(git, top) do
    # git would complain on stderr about a log without commits
    arguments = ["-C", top, "rev-parse", "--verify", "--quiet", "HEAD"]

    case System.cmd(git, arguments) do
      {_, 0} -> shallow(git, top)
      _ -> {:skip, "the repository has no commits"}
    end
  end

  defp shallow(git, top) do
    case run(git, top, ["rev-parse", "--is-shallow-repository"]) do
      {:ok, "true" <> _} -> {:skip, "the repository is a shallow clone"}
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp log(git, top, relative) do
    arguments =
      ~w(log --follow --no-merges -p --no-color --no-ext-diff --no-textconv --find-renames) ++
        ~w(--src-prefix=a/ --dst-prefix=b/ --format=%x01%H) ++
        ["-n", Integer.to_string(@max_commits), @whole_file, "--", relative]

    with {:ok, output} <- run(git, top, arguments), do: {:ok, parse_log(output)}
  end

  defp files(_git, _top, []), do: {:ok, %{}}

  defp files(git, top, shas) do
    arguments = ~w(log --no-walk --no-color --name-only --format=%x01%H) ++ shas

    with {:ok, output} <- run(git, top, arguments) do
      files =
        for commit <- commits_of(output), into: %{} do
          [sha | files] = String.split(commit, "\n", trim: true)
          {sha, files}
        end

      {:ok, files}
    end
  end

  defp uncommitted?(git, top, relative),
    do: match?({:ok, <<_, _::binary>>}, run(git, top, ["status", "--porcelain", "--", relative]))

  defp run(git, top, arguments) do
    settings = ["-c", "core.quotepath=off", "-c", "log.showSignature=false"]

    case System.cmd(git, ["-C", top] ++ settings ++ arguments) do
      {output, 0} -> {:ok, output}
      {_, status} -> {:skip, "git #{hd(arguments)} exited with status #{status}"}
    end
  end

  # content lines start with a space or a sign, so only the format starts a line so
  defp commits_of(""), do: []
  defp commits_of(<<1, output::binary>>), do: :binary.split(output, "\n\x01", [:global])

  @doc false
  def parse_log(output) do
    for commit <- commits_of(output) do
      [sha | lines] = :binary.split(commit, "\n", [:global])
      {header, hunks} = Enum.split_while(lines, &(not String.starts_with?(&1, "@@ ")))

      %{
        sha: sha,
        change: change(hunks),
        created?: Enum.any?(header, &String.starts_with?(&1, "new file mode")),
        renamed_from:
          Enum.find_value(header, fn
            "rename from " <> from -> from
            _ -> nil
          end)
      }
    end
  end

  defp change([]), do: nil

  defp change(hunks) do
    initial = %{old: [], new: [], removed: [], added: [], old_line: 1, new_line: 1}
    change = Enum.reduce(hunks, initial, &diff_line/2)

    %{
      old: change.old |> Enum.reverse() |> Enum.join("\n"),
      new: change.new |> Enum.reverse() |> Enum.join("\n"),
      removed: Enum.reverse(change.removed),
      added: Enum.reverse(change.added)
    }
  end

  defp diff_line(" " <> text, change) do
    %{
      change
      | old: [text | change.old],
        new: [text | change.new],
        old_line: change.old_line + 1,
        new_line: change.new_line + 1
    }
  end

  defp diff_line("-" <> text, change) do
    removed = changed(change.removed, change.old_line, text)
    %{change | old: [text | change.old], removed: removed, old_line: change.old_line + 1}
  end

  defp diff_line("+" <> text, change) do
    added = changed(change.added, change.new_line, text)
    %{change | new: [text | change.new], added: added, new_line: change.new_line + 1}
  end

  # hunk headers, the "no newline" marker and the blank line that ends a commit
  defp diff_line(_line, change), do: change

  defp changed(lines, number, text),
    do: if(String.trim(text) in @closers, do: lines, else: [number | lines])
end
