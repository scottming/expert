defmodule Expert.CLI.ProjectIndex.Refresh do
  @moduledoc """
  Brings a project's index up to date without a client, the way the server does: starts
  the project's engine, compiles, and indexes what changed.
  """

  import Forge.EngineApi.Messages

  alias Expert.EngineApi
  alias Expert.EngineNode
  alias Expert.Port
  alias Expert.Project.Store, as: ProjectStore
  alias Expert.Search
  alias Expert.Search.Indexer.ModuleRegistry
  alias Forge.Diagnostic
  alias Forge.Project

  @compile_timeout :timer.minutes(30)
  @diagnostics_timeout :timer.seconds(5)
  # an editor's Expert indexing the same project holds the database while it writes
  @busy_timeout :timer.minutes(3)
  @busy_retry :timer.seconds(2)
  @reported_errors 3

  @type result :: %{build: :ok | :failed, errors: [String.t()]}

  @doc """
  Refreshes the index of `project`.

  `progress` is called with a line about each step.
  """
  @spec run(Project.t(), map(), (String.t() -> any())) ::
          {:ok, result()} | {:error, String.t()}
  def run(%Project{} = project, versions, progress) do
    with :ok <- check_executables(project) do
      Expert.Application.ensure_epmd_module!()
      {:ok, supervisor} = start_services(project, versions)

      try do
        refresh(project, progress)
      catch
        :exit, reason ->
          {:error, "the engine stopped: #{Exception.format_exit(reason)}"}
      after
        stop_engine(project)
        Supervisor.stop(supervisor)
      end
    end
  end

  defp check_executables(project) do
    Enum.reduce_while(["elixir", "erl"], :ok, fn name, :ok ->
      case Port.project_executable(project, name) do
        {:ok, _executable, _env} -> {:cont, :ok}
        {:error, _name, message} -> {:halt, {:error, message}}
      end
    end)
  end

  defp start_services(project, versions) do
    {:ok, supervisor} = Supervisor.start_link([], strategy: :one_for_one)

    children = [
      {Forge.NodePortMapper, []},
      Expert.Application.document_store_child_spec(),
      {DynamicSupervisor, Expert.EngineBuild.DynamicSupervisor.options()},
      {ProjectStore, []},
      {Expert.Progress, []},
      {Expert.EngineBuilds, []},
      {Search.Store.backend(), [project, runtime_versions: versions]},
      {Search.Store, [project]},
      {ModuleRegistry, project},
      {Expert.Integrations.Cache, project},
      {Expert.EngineSupervisor, project}
    ]

    Enum.each(children, &({:ok, _} = Supervisor.start_child(supervisor, &1)))
    ProjectStore.set_projects([project])

    {:ok, supervisor}
  end

  defp refresh(project, progress) do
    progress.("starting the engine (its first build for an Elixir version takes a minute)")

    with {:ok, node} <- start_engine(project),
         :ok <- enable_store(project, progress),
         {:ok, result} <- compile(project, node, progress),
         progress.("indexing"),
         :ok <- index(project, result.build, progress) do
      {:ok, result}
    end
  end

  defp start_engine(project) do
    case EngineNode.start(project) do
      {:ok, node, _pid} ->
        Node.monitor(node, true)

        :ok =
          EngineApi.register_listener(project, self(), [
            project_compiled(),
            project_diagnostics()
          ])

        ProjectStore.transition(project, :ready)
        {:ok, node}

      {:error, reason} ->
        {:error, "could not start the engine: #{inspect(reason)}"}
    end
  end

  defp compile(project, node, progress) do
    progress.("compiling #{Project.name(project)}")
    EngineApi.schedule_compile(project, false)

    receive do
      project_compiled(status: :error) ->
        {:ok, %{build: :failed, errors: errors()}}

      project_compiled() ->
        {:ok, %{build: :ok, errors: []}}

      {:nodedown, ^node} ->
        {:error, "the engine stopped while compiling, see .expert/project.log"}
    after
      @compile_timeout -> {:error, "compiling timed out"}
    end
  end

  # the diagnostics of a build follow its result
  defp errors do
    receive do
      project_diagnostics(diagnostics: diagnostics) ->
        diagnostics
        |> Enum.filter(&match?(%Diagnostic{severity: :error}, &1))
        |> Enum.take(@reported_errors)
        |> Enum.map(&describe/1)
    after
      @diagnostics_timeout -> []
    end
  end

  defp describe(%Diagnostic{} = diagnostic) do
    line =
      case diagnostic.position do
        {line, _column} -> line
        line when is_integer(line) -> line
        _ -> nil
      end

    [message | _] = String.split(diagnostic.message, "\n")

    case diagnostic.uri do
      nil ->
        message

      uri ->
        path = Forge.Document.Path.ensure_path(uri)
        "#{Path.relative_to(path, File.cwd!())}#{if line, do: ":#{line}"}: #{message}"
    end
  end

  defp enable_store(project, progress) do
    retry_while_busy(progress, fn -> Search.Store.enable(project) end)
  end

  # What the server's indexer does after a compile
  defp index(project, build, progress) do
    compiled? = build == :ok

    result =
      retry_while_busy(progress, fn ->
        case Search.Store.load_status(project) do
          :empty -> Search.Indexer.create_index(project)
          _ -> Search.Indexer.update_index(project, compiled?: compiled?)
        end
      end)

    case result do
      :ok ->
        if compiled?, do: Search.Indexer.record_integrations(project), else: :ok

      {:error, reason} ->
        {:error, "could not index: #{inspect(reason)}"}
    end
  end

  defp retry_while_busy(progress, fun, waited \\ 0) do
    case fun.() do
      {:error, reason} = error ->
        if busy?(reason) and waited < @busy_timeout do
          if waited == 0,
            do: progress.("the index is in use (is an editor indexing this project?), waiting")

          Process.sleep(@busy_retry)
          retry_while_busy(progress, fun, waited + @busy_retry)
        else
          error
        end

      result ->
        result
    end
  end

  defp busy?(reason), do: inspect(reason) =~ ~r/busy|locked/i

  defp stop_engine(project) do
    if Process.whereis(EngineNode.name(project)), do: EngineNode.stop(project)
  catch
    :exit, _ -> :ok
  end
end
