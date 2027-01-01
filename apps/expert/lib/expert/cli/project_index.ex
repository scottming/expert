defmodule Expert.CLI.ProjectIndex do
  @moduledoc """
  Finds the project of a command and how far its index can be trusted, without
  starting an engine and without changing anything.
  """

  alias Expert.Document.Lookup
  alias Expert.Integrations
  alias Expert.Project.MixProject
  alias Expert.Search.Indexer.Manifest
  alias Expert.Search.Indexer.ManifestStore
  alias Expert.Search.Indexer.Paths
  alias Expert.Search.Store.Backends.Sqlite
  alias Forge.Document
  alias Forge.Project

  defstruct [
    :project,
    :versions,
    # :current, :outdated (to be rebuilt), :newer (of another Expert) or :missing
    :schema,
    # whether a finished build with the engine produced the manifest
    complete?: false,
    build: :unknown,
    files: [],
    changed: [],
    # sources that a refresh can't index, as they don't parse
    unindexed: []
  ]

  @type t :: %__MODULE__{}

  @template_extensions [".eex", ".heex", ".leex"]
  @skipped_directories ["deps", "_build", "node_modules"]
  # named after the first command that wrote it, and kept so that it is still read
  @state_file "refs_state.etf"
  @max_links 40

  @doc "The root of the Mix project that `path` belongs to, as the server would find it."
  @spec project_root(Path.t()) :: {:ok, Path.t()} | :error
  def project_root(path) do
    uri = path |> realpath() |> Document.Path.to_uri()

    case Lookup.find_project_root_uri(uri) do
      nil -> :error
      root_uri -> {:ok, root_uri |> Document.Path.from_uri() |> realpath()}
    end
  end

  @doc "Whether a path, relative to the project, is a test's."
  @spec test?(Path.t()) :: boolean()
  def test?(relative_path), do: relative_path =~ ~r{(\A|/)test/}

  @doc """
  Resolves the symbolic links of a path.

  The compiler records real paths, so nothing is found for a project under another name.
  """
  @spec realpath(Path.t()) :: Path.t()
  def realpath(path) do
    [root | segments] = path |> Path.expand() |> Path.split()

    resolve(segments, root, 0)
  end

  defp resolve([], resolved, _links), do: resolved

  defp resolve([segment | rest], resolved, links) do
    path = Path.join(resolved, segment)

    case File.read_link(path) do
      {:ok, target} when links < @max_links ->
        [root | segments] = target |> Path.expand(resolved) |> Path.split()
        resolve(segments ++ rest, root, links + 1)

      _ ->
        resolve(rest, path, links)
    end
  end

  @spec inspect(Project.t()) :: {:ok, t()} | {:error, term()}
  def inspect(%Project{} = project) do
    # both run the project's Elixir, so run them at once
    configuration = Task.async(fn -> Paths.from_disk(project) end)
    versions = MixProject.runtime_versions(project)
    %Paths{} = paths = Task.await(configuration, :infinity)

    with {:ok, versions} <- versions do
      index = %__MODULE__{
        project: project,
        versions: versions,
        schema: schema(project, versions),
        files: paths.source_paths ++ templates(Project.root_path(project), paths.deps_path)
      }

      {:ok, check_manifest(index, paths.source_paths)}
    end
  end

  defp schema(project, versions) do
    current = Sqlite.schema_version()

    project
    |> Sqlite.database_path(versions)
    |> Sqlite.stored_schema_version()
    |> case do
      {:ok, ^current} -> :current
      {:ok, version} when is_integer(version) and version > current -> :newer
      {:ok, _version} -> :outdated
      :missing -> :missing
      {:error, _reason} -> :missing
    end
  end

  defp check_manifest(%__MODULE__{schema: :current} = index, sources) do
    case ManifestStore.read(index.project) do
      {:ok, manifest, digest} ->
        state = read_state(index.project, digest)
        {complete?, build} = completeness(index.project, state)
        {changed, unindexed} = split_unindexed(changed(manifest, sources), state, sources)

        %{
          index
          | changed: changed,
            unindexed: unindexed,
            complete?: complete?,
            build: build
        }

      _ ->
        index
    end
  end

  defp check_manifest(index, _sources), do: index

  # A full index records the integrations it used. One made before the engine started,
  # or without compilation, doesn't, and neither does one of a project that fails to
  # compile, which we remember ourselves.
  defp completeness(project, state) do
    case state do
      %{build: build, dependencies: dependencies} ->
        {dependencies == dependencies(project), build}

      nil ->
        recorded = ManifestStore.recorded_integrations(project)
        {recorded == Integrations.indexer_module_names(), :unknown}
    end
  end

  # The indexer has no entry for a file that doesn't parse, which would make it look
  # changed forever. It only has to be indexed again once it changes.
  defp split_unindexed(changed, state, sources) do
    known = Map.get(state || %{}, :unindexed, %{})
    {unindexed, changed} = Enum.split_with(changed, &(known[&1] && known[&1] == stamp(&1)))
    removed = Map.keys(known) -- sources

    {Enum.sort(changed ++ removed), unindexed}
  end

  defp stamp(path) do
    case File.stat(path) do
      {:ok, %File.Stat{mtime: mtime, size: size}} -> {mtime, size}
      {:error, _} -> nil
    end
  end

  # Only sources are compared: the build writes the beams from them.
  defp changed(%Manifest{} = manifest, sources) do
    indexed =
      for %Manifest.Entry{kind: :source} = entry <- Manifest.entries(manifest),
          into: %{},
          do: {entry.input_path, entry}

    current = MapSet.new(sources)

    modified_or_new =
      Enum.filter(sources, fn path ->
        case indexed do
          %{^path => entry} -> not Manifest.Entry.matches_file?(entry)
          # the indexer leaves empty files out
          _ -> match?({:ok, %File.Stat{size: size}} when size > 0, File.stat(path))
        end
      end)

    removed = for {path, _} <- indexed, not MapSet.member?(current, path), do: path

    Enum.sort(modified_or_new ++ removed)
  end

  @doc """
  Remembers how the build that produced the current manifest went, and which of the
  sources left out of it don't parse.
  """
  @spec record_build(Project.t(), :ok | :failed, [Path.t()]) :: :ok | {:error, term()}
  def record_build(%Project{} = project, build, left_out) when build in [:ok, :failed] do
    case ManifestStore.read(project) do
      {:ok, _manifest, digest} ->
        state = %{
          manifest: digest,
          build: build,
          dependencies: dependencies(project),
          unindexed: for(path <- left_out, not parses?(path), into: %{}, do: {path, stamp(path)})
        }

        File.write(state_path(project), :erlang.term_to_binary(state))

      _ ->
        {:error, :no_manifest}
    end
  end

  defp parses?(path) do
    case File.read(path) do
      {:ok, source} -> match?({:ok, _}, Code.string_to_quoted(source, emit_warnings: false))
      {:error, _} -> true
    end
  end

  # what we remembered about this very manifest
  defp read_state(project, digest) do
    with {:ok, binary} <- File.read(state_path(project)),
         %{manifest: ^digest} = state <- :erlang.binary_to_term(binary, [:safe]) do
      state
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp state_path(project),
    do: Project.workspace_path(project, ["indexes", "manifest", @state_file])

  # what changes when a build may go differently though no source did
  defp dependencies(project) do
    root = Project.root_path(project)

    Enum.map(["mix.lock", "deps"], fn name ->
      case File.stat(Path.join(root, name)) do
        {:ok, %File.Stat{mtime: mtime, size: size}} -> {mtime, size}
        {:error, reason} -> reason
      end
    end)
  end

  @doc """
  The library sources that define modules and have no compiled module.

  That is how a failed build looks, when we didn't see it fail.
  """
  @spec uncompiled(t()) :: [Path.t()]
  def uncompiled(%__MODULE__{} = index) do
    case ManifestStore.read(index.project) do
      {:ok, manifest, _digest} ->
        compiled =
          for %Manifest.Entry{kind: :beam, output_path: path} <- Manifest.entries(manifest),
              into: MapSet.new(),
              do: path

        left_out = index.changed ++ index.unindexed

        index.files
        |> Enum.filter(&(Path.extname(&1) == ".ex" and "lib" in Path.split(&1)))
        |> Enum.reject(&(MapSet.member?(compiled, &1) or &1 in left_out))
        # a module that is only defined when a dependency is there is indented
        |> Enum.filter(&defines_module?/1)

      _ ->
        []
    end
  end

  defp defines_module?(path) do
    case File.read(path) do
      {:ok, source} -> source =~ ~r/^(defmodule|defprotocol|defimpl) /m
      {:error, _} -> false
    end
  end

  # The indexer reads no templates, so we look for them ourselves.
  defp templates(directory, deps_path) do
    case File.ls(directory) do
      {:ok, names} ->
        Enum.flat_map(names, &templates_at(Path.join(directory, &1), deps_path))

      {:error, _} ->
        []
    end
  end

  defp templates_at(path, deps_path) do
    name = Path.basename(path)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        if skipped?(name, path, deps_path), do: [], else: templates(path, deps_path)

      {:ok, _file} ->
        if Path.extname(name) in @template_extensions, do: [path], else: []

      {:error, _} ->
        []
    end
  end

  defp skipped?("." <> _, _path, _deps_path), do: true
  defp skipped?(name, path, deps_path), do: name in @skipped_directories or path == deps_path
end
