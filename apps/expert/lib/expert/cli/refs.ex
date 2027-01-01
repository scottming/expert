defmodule Expert.CLI.Refs do
  @moduledoc """
  The `expert refs` command: lists where a function is referenced, by its name.
  """

  alias Expert.CLI.FunctionName
  alias Expert.CLI.ProjectIndex
  alias Expert.CLI.ProjectIndex.Session
  alias Expert.CLI.Refs.Answer
  alias Expert.CLI.Refs.Format
  alias Forge.Project

  @found 0
  @not_found 1
  @error 2

  @command "refs"

  @usage "usage: expert refs Mod.fun[/arity] [--json] [--no-refresh] [--project PATH]"

  @help """
  Lists where a function is referenced, from Expert's index of the project.

  #{@usage}

    expert refs MyApp.Users.get/1   one arity
    expert refs MyApp.Users.get     every arity
    expert refs :lists.map/2        an Erlang function

  Options:

    --json          Print one JSON object instead of text
    --no-refresh    Answer from the existing index at once, even if files changed
    --project PATH  The project to search (default: the current directory)
    -h, --help      Show this help

  When files changed since they were indexed, or there is no index yet, the project
  is compiled and indexed first, as an editor would.

  "possible" lists mentions that may be the function but that the index can't confirm,
  such as text in templates, strings and comments.

  Never seen: apply/3 with runtime values, calls on a module held in a variable or
  module attribute, and calls that macros generate.

  Exit status: 0 the function is known (even with no references), 1 it is not defined
  in the project or its dependencies, 2 usage error or no usable index.
  """

  @spec run([String.t()]) :: non_neg_integer()
  def run(args) do
    case parse(args) do
      :help ->
        IO.write(@help)
        @found

      {:ok, query, opts} ->
        answer(query, opts)

      {:error, message} ->
        fail("#{message}\n#{@usage}\nRun `expert refs --help` for more.")
    end
  rescue
    exception ->
      fail("expert refs failed: " <> Exception.format(:error, exception, __STACKTRACE__))
  after
    _ = Session.close(@command)
  end

  defp parse(args) do
    {opts, positional, invalid} =
      OptionParser.parse(args,
        strict: [help: :boolean, json: :boolean, no_refresh: :boolean, project: :string],
        aliases: [h: :help]
      )

    case {opts[:help], invalid, positional} do
      {true, _, _} ->
        :help

      {_, [{option, _} | _], _} ->
        {:error, "unknown or incomplete option #{option}"}

      {_, [], [input]} ->
        with {:ok, query} <- FunctionName.parse(input), do: {:ok, query, opts}

      _ ->
        {:error, "expert refs takes one function, for example: expert refs MyApp.Users.get/1"}
    end
  end

  defp answer(query, opts) do
    case Session.open(@command, opts) do
      {:ok, index, status} -> report(query, index, status, opts)
      {:error, message} -> fail(message)
    end
  end

  defp report(query, %ProjectIndex{} = index, status, opts) do
    root = Project.root_path(index.project)
    {answer, out_of_sync} = read(query, index)
    info = Session.info(root, index, status, out_of_sync)

    if opts[:json] do
      Enum.each(Format.notes(answer, root, info), &Session.progress/1)
      IO.puts(Format.json(answer, root, info))
    else
      IO.write(Format.text(answer, root, info))
    end

    if answer.found?, do: @found, else: @not_found
  end

  defp read(query, %ProjectIndex{} = index) do
    case Session.read(index, &build(&1, query, index)) do
      {:ok, result} -> result
      {:error, reason} -> raise Answer.StoreError, reason: reason
    end
  end

  defp build(project, query, index) do
    left_out = index.changed ++ index.unindexed
    {:ok, Answer.build(project, query, files: index.files, changed: left_out)}
  rescue
    error in Answer.StoreError -> {:error, error.reason}
  end

  defp fail(message) do
    IO.puts(:stderr, message)
    @error
  end
end
