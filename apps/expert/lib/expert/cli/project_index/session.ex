defmodule Expert.CLI.ProjectIndex.Session do
  @moduledoc """
  What the commands that answer from a project's index share: they find the project,
  bring its index up to date, read it without changing it, and say how far the answer
  can be trusted.

  `command` is the name the user typed after `expert`.
  """

  alias Expert.CLI.ProjectIndex
  alias Expert.CLI.ProjectIndex.Refresh
  alias Expert.Configuration
  alias Expert.Search
  alias Expert.Search.Store.Backends.Sqlite
  alias Forge.Document
  alias Forge.Project

  # a writer holds the database for a moment at a time, or for its whole reindex
  @read_attempts 90
  @read_retry :timer.seconds(1)
  @listed_paths 3
  @listed_changes 5
  @json_changes 20

  @type status :: %{
          required(:state) => :fresh | :refreshed | :stale | :unknown,
          required(:build) => :ok | :failed | :unknown,
          required(:errors) => [String.t()],
          optional(:failure) => String.t()
        }

  @type info :: %{
          state: :fresh | :refreshed | :stale | :unknown,
          build: :ok | :failed | :unknown,
          changed: [Path.t()],
          notes: [String.t()]
        }

  @doc """
  Finds the project of `opts[:project]` and brings its index up to date, unless
  `opts[:no_refresh]`.
  """
  @spec open(String.t(), keyword()) :: {:ok, ProjectIndex.t(), status()} | {:error, String.t()}
  def open(command, opts) do
    with {:ok, project} <- project(Keyword.get(opts, :project, File.cwd!())),
         {:ok, index} <- inspect_index(project) do
      bring_up_to_date(index, command, opts)
    end
  end

  @doc "Detaches the log that `open/2` may have attached."
  def close(command), do: :logger.remove_handler(log_handler(command))

  defp log_handler(command), do: :"expert_#{command}_log"

  defp project(path) do
    with true <- File.exists?(path) || {:error, "#{path} does not exist"},
         {:ok, root} <- ProjectIndex.project_root(path) do
      Configuration.new() |> Configuration.set()
      [root] |> Expert.Workspace.new() |> Expert.Workspace.set_workspace()

      {:ok, root |> Document.Path.to_uri() |> Project.new()}
    else
      :error -> {:error, "no Mix project found in #{ProjectIndex.realpath(path)} or above it"}
      {:error, _} = error -> error
    end
  end

  defp inspect_index(project) do
    case ProjectIndex.inspect(project) do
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
  defp bring_up_to_date(%ProjectIndex{} = index, command, opts) do
    cond do
      index.schema == :newer ->
        {:error,
         "no usable index: a newer Expert wrote it, and this one would overwrite it. " <>
           "Use the same version as your editor."}

      opts[:no_refresh] && index.schema != :current ->
        {:error,
         "no usable index for #{Project.root_path(index.project)}: run " <>
           "`expert #{command}` without --no-refresh to build one"}

      opts[:no_refresh] || fresh?(index) ->
        state = if index.changed == [], do: :fresh, else: :stale
        state = if index.complete?, do: state, else: :unknown

        {:ok, index, %{state: state, build: index.build, errors: []}}

      true ->
        refresh(index, command)
    end
  end

  defp fresh?(%ProjectIndex{} = index),
    do: index.schema == :current and index.complete? and index.changed == []

  defp refresh(%ProjectIndex{project: project} = index, command) do
    progress(reason_to_refresh(index))
    attach_log(project, command)

    case Refresh.run(project, index.versions, &progress/1) do
      {:ok, result} ->
        with {:ok, refreshed} <- inspect_index(project),
             _ = ProjectIndex.record_build(project, result.build, refreshed.changed),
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

  defp reason_to_refresh(%ProjectIndex{schema: :missing}), do: "no index yet, building it"

  defp reason_to_refresh(%ProjectIndex{schema: :outdated}),
    do: "the index is outdated, rebuilding it"

  defp reason_to_refresh(%ProjectIndex{changed: [_ | _] = changed}) do
    noun = if length(changed) == 1, do: "file", else: "files"
    "#{length(changed)} #{noun} changed since the index was built, refreshing it"
  end

  defp reason_to_refresh(%ProjectIndex{}), do: "the index is incomplete, refreshing it"

  # the project's .expert directory keeps what happened for when something fails
  defp attach_log(project, command) do
    with :ok <- Project.ensure_workspace(project) do
      file = project |> Project.workspace_path("#{command}.log") |> String.to_charlist()

      :logger.add_handler(log_handler(command), :logger_std_h, %{
        config: %{file: file, max_no_bytes: 1_048_576, max_no_files: 1},
        formatter: Logger.Formatter.new(),
        level: :warning
      })
    end
  end

  @doc """
  Calls `fun` with the index's store open read-only, and again while another Expert
  writes it.
  """
  @spec read(ProjectIndex.t(), (Project.t() -> {:ok, result} | {:error, term()})) ::
          {:ok, result} | {:error, term()}
        when result: term()
  def read(%ProjectIndex{} = index, fun), do: read(index, fun, 1)

  defp read(index, fun, attempt) do
    case read_once(index, fun) do
      {:ok, result} ->
        {:ok, result}

      {:error, _reason} when attempt < @read_attempts ->
        if attempt == 2, do: progress("the index is being written, waiting")
        Process.sleep(@read_retry)
        read(index, fun, attempt + 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_once(%ProjectIndex{project: project} = index, fun) do
    backend_options = [project, runtime_versions: index.versions, read_only: true]

    children = [
      {Sqlite, backend_options},
      {Search.Store, [project, Sqlite]}
    ]

    {:ok, supervisor} = Supervisor.start_link(children, strategy: :one_for_one)

    try do
      with :ok <- Search.Store.enable(project), do: fun.(project)
    after
      Supervisor.stop(supervisor)
    end
  end

  @doc """
  What keeps an answer from `index` from being complete.

  `out_of_sync` are the files whose index entries don't match their text.
  """
  @spec info(Path.t(), ProjectIndex.t(), status(), [Path.t()]) :: info()
  def info(root, %ProjectIndex{} = index, status, out_of_sync) do
    uncompiled = if status.build == :unknown, do: ProjectIndex.uncompiled(index), else: []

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
    {listed, rest} = Enum.split(paths, @listed_paths)
    more = if rest == [], do: "", else: " and #{length(rest)} more"

    Enum.map_join(listed, ", ", &Path.relative_to(&1, root)) <> more
  end

  @doc "The notes of a text answer, one per line, `caveats` of the command's own included."
  @spec note_lines(Path.t(), info(), [String.t()]) :: [String.t()]
  def note_lines(root, info, caveats \\ []) do
    changed =
      case info.changed do
        [] ->
          []

        changed ->
          {listed, rest} = Enum.split(changed, @listed_changes)
          more = if rest == [], do: "", else: " and #{length(rest)} more"
          count = length(changed)

          [
            "note: #{count} #{if count == 1, do: "file", else: "files"} changed since the " <>
              "index was built and #{if count == 1, do: "is", else: "are"} not covered: " <>
              Enum.map_join(listed, ", ", &Path.relative_to(&1, root)) <> more
          ]
      end

    Enum.map(info.notes ++ caveats, &("note: " <> &1)) ++ changed
  end

  @doc "The state of the index in a JSON answer."
  @spec json(Path.t(), info(), [String.t()]) :: map()
  def json(root, info, caveats \\ []) do
    %{
      state: info.state,
      build: info.build,
      changed_files: length(info.changed),
      changed: info.changed |> Enum.take(@json_changes) |> Enum.map(&Path.relative_to(&1, root)),
      notes: info.notes ++ caveats
    }
  end

  @doc "Tells the user what is going on, beside the answer."
  def progress(message), do: IO.puts(:stderr, message)
end
