defmodule Expert.CLI.Refs do
  @moduledoc """
  The `expert refs` command: lists where a function is referenced, by its name.
  """

  alias Expert.CLI.Refs.Answer
  alias Expert.CLI.Refs.Format
  alias Expert.CLI.Refs.Index
  alias Expert.CLI.Refs.Query
  alias Expert.CLI.Refs.Refresh
  alias Expert.Configuration
  alias Expert.Search
  alias Expert.Search.Store.Backends.Sqlite
  alias Forge.Document
  alias Forge.Project

  @found 0
  @not_found 1
  @error 2

  @log_handler :expert_refs_log
  # a writer holds the database for a moment at a time, or for its whole reindex
  @read_attempts 90
  @read_retry :timer.seconds(1)
  @listed_out_of_sync 3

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
    _ = :logger.remove_handler(@log_handler)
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
        with {:ok, query} <- Query.parse(input), do: {:ok, query, opts}

      _ ->
        {:error, "expert refs takes one function, for example: expert refs MyApp.Users.get/1"}
    end
  end

  defp answer(query, opts) do
    with {:ok, project} <- project(Keyword.get(opts, :project, File.cwd!())),
         {:ok, index} <- inspect_index(project),
         {:ok, index, status} <- bring_up_to_date(index, opts) do
      report(query, index, status, opts)
    else
      {:error, message} -> fail(message)
    end
  end

  defp project(path) do
    with true <- File.exists?(path) || {:error, "#{path} does not exist"},
         {:ok, root} <- Index.project_root(path) do
      Configuration.new() |> Configuration.set()
      [root] |> Expert.Workspace.new() |> Expert.Workspace.set_workspace()

      {:ok, root |> Document.Path.to_uri() |> Project.new()}
    else
      :error -> {:error, "no Mix project found in #{Index.realpath(path)} or above it"}
      {:error, _} = error -> error
    end
  end

  defp inspect_index(project) do
    case Index.inspect(project) do
      {:ok, index} -> {:ok, index}
      {:error, reason} -> {:error, "could not read the project: #{describe(reason)}"}
    end
  end

  defp describe({:mix_configuration, status, output}) do
    "the project's Elixir exited with status #{status}, is its version installed?" <>
      case String.trim(output) do
        "" -> ""
        output -> "\n" <> output
      end
  end

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)

  # Returns the index to answer from, with what is known about its state
  defp bring_up_to_date(%Index{} = index, opts) do
    cond do
      index.schema == :newer ->
        {:error,
         "no usable index: a newer Expert wrote it, and this one would overwrite it. " <>
           "Use the same version as your editor."}

      opts[:no_refresh] && index.schema != :current ->
        {:error,
         "no usable index for #{Project.root_path(index.project)}: run " <>
           "`expert refs` without --no-refresh to build one"}

      opts[:no_refresh] || fresh?(index) ->
        state = if index.changed == [], do: :fresh, else: :stale
        state = if index.complete?, do: state, else: :unknown

        {:ok, index, %{state: state, build: index.build, errors: []}}

      true ->
        refresh(index)
    end
  end

  defp fresh?(%Index{} = index),
    do: index.schema == :current and index.complete? and index.changed == []

  defp refresh(%Index{project: project} = index) do
    progress(reason_to_refresh(index))
    attach_log(project)

    case Refresh.run(project, index.versions, &progress/1) do
      {:ok, result} ->
        with {:ok, refreshed} <- inspect_index(project),
             _ = Index.record_build(project, result.build, refreshed.changed),
             {:ok, index} <- inspect_index(project) do
          {:ok, index, %{state: :refreshed, build: result.build, errors: result.errors}}
        end

      {:error, message} when index.schema == :current ->
        status = %{state: :stale, build: index.build, errors: [], failure: message}
        {:ok, index, status}

      {:error, message} ->
        {:error, "no usable index: #{message}"}
    end
  end

  defp reason_to_refresh(%Index{schema: :missing}), do: "no index yet, building it"
  defp reason_to_refresh(%Index{schema: :outdated}), do: "the index is outdated, rebuilding it"

  defp reason_to_refresh(%Index{changed: [_ | _] = changed}) do
    noun = if length(changed) == 1, do: "file", else: "files"
    "#{length(changed)} #{noun} changed since the index was built, refreshing it"
  end

  defp reason_to_refresh(%Index{}), do: "the index is incomplete, refreshing it"

  # the project's .expert directory keeps what happened for when something fails
  defp attach_log(project) do
    with :ok <- Project.ensure_workspace(project) do
      file = project |> Project.workspace_path("refs.log") |> String.to_charlist()

      :logger.add_handler(@log_handler, :logger_std_h, %{
        config: %{file: file, max_no_bytes: 1_048_576, max_no_files: 1},
        formatter: Logger.Formatter.new(),
        level: :warning
      })
    end
  end

  defp report(query, %Index{} = index, status, opts) do
    root = Project.root_path(index.project)
    {answer, out_of_sync} = read(query, index)
    info = index_info(root, index, status, out_of_sync)

    if opts[:json] do
      Enum.each(Format.notes(answer, root, info), &progress/1)
      IO.puts(Format.json(answer, root, info))
    else
      IO.write(Format.text(answer, root, info))
    end

    if answer.found?, do: @found, else: @not_found
  end

  defp index_info(root, index, status, out_of_sync) do
    uncompiled = if status.build == :unknown, do: Index.uncompiled(index), else: []

    notes =
      [
        status[:failure] && "the index could not be refreshed: #{status.failure}",
        status.build == :failed &&
          "the project does not compile, so the answer may be incomplete" <>
            Enum.map_join(status.errors, &"\n  #{&1}"),
        status.state == :unknown && status.build != :failed &&
          "the index may be incomplete: no finished build with the engine produced it, " <>
            "or the dependencies changed since",
        index.unindexed != [] &&
          "#{listed(index.unindexed, root)} can't be parsed, so it is not covered",
        uncompiled != [] &&
          "#{length(uncompiled)} files define modules that have no compiled code, " <>
            "does the project compile? " <> listed(uncompiled, root),
        out_of_sync != [] &&
          "the index doesn't match the text of #{listed(out_of_sync, root)} " <>
            "(unsaved changes in an editor?), so #{if length(out_of_sync) == 1, do: "it is", else: "they are"} not covered"
      ]
      |> Enum.filter(& &1)

    %{state: status.state, build: status.build, changed: index.changed, notes: notes}
  end

  defp listed(paths, root) do
    {listed, rest} = Enum.split(paths, @listed_out_of_sync)
    more = if rest == [], do: "", else: " and #{length(rest)} more"

    Enum.map_join(listed, ", ", &Path.relative_to(&1, root)) <> more
  end

  # Reads the index without changing it, waiting while another Expert writes it
  defp read(query, %Index{} = index, attempt \\ 1) do
    case read_once(query, index) do
      {:ok, result} ->
        result

      {:error, _reason} when attempt < @read_attempts ->
        if attempt == 2, do: progress("the index is being written, waiting")
        Process.sleep(@read_retry)
        read(query, index, attempt + 1)

      {:error, reason} ->
        raise Answer.StoreError, reason: reason
    end
  end

  defp read_once(query, %Index{project: project} = index) do
    backend_options = [project, runtime_versions: index.versions, read_only: true]

    children = [
      {Sqlite, backend_options},
      {Search.Store, [project, Sqlite]}
    ]

    {:ok, supervisor} = Supervisor.start_link(children, strategy: :one_for_one)

    try do
      with :ok <- Search.Store.enable(project) do
        left_out = index.changed ++ index.unindexed
        {:ok, Answer.build(project, query, files: index.files, changed: left_out)}
      end
    rescue
      error in Answer.StoreError -> {:error, error.reason}
    after
      Supervisor.stop(supervisor)
    end
  end

  defp progress(message), do: IO.puts(:stderr, message)

  defp fail(message) do
    IO.puts(:stderr, message)
    @error
  end
end
