defmodule Expert.CLI.ModuleProfile.CoChange do
  @moduledoc """
  What a file's history says changes together: other files, and functions of the module.

  Each commit's versions of the file are parsed to tell which functions it changed.
  Functions are matched over time by name.
  """

  alias Expert.CLI.ModuleProfile.History
  alias Expert.CLI.ModuleProfile.Outline

  # a commit over more files than this says nothing about what belongs together
  @sweeping_files 50
  # nor does one over more functions of the module than this
  @sweeping_functions 10
  @min_commits 3
  @listed_files 5
  @listed_pairs 8

  @type t :: %{
          commits: non_neg_integer(),
          capped?: boolean(),
          uncommitted?: boolean(),
          sweeping: non_neg_integer(),
          sweeping_files: pos_integer(),
          sweeping_functions: pos_integer(),
          # of the commits that are not sweeping
          files: [{Path.t(), pos_integer()}],
          files_of: non_neg_integer(),
          # of the commits that changed a function that still exists
          functions_of: non_neg_integer(),
          not_counted: %{creation: integer(), bulk: integer(), unparsed: integer()},
          # the names, how often both changed, and how often each did
          pairs: [{String.t(), String.t(), pos_integer(), pos_integer(), pos_integer()}],
          # per group, the commits that touch it, and those that touch two of its members
          groups: [%{commits: non_neg_integer(), several: non_neg_integer()}],
          between_groups: [
            %{groups: {pos_integer(), pos_integer()}, both: integer(), either: integer()}
          ]
        }

  @doc """
  Analyzes the history of the file that defines `module`.

  `names` are the module's current functions, and `groups` the names in each group of
  them. `exists?` tells whether a file that changed along still exists.
  """
  @spec analyze(History.t(), String.t(), MapSet.t(String.t()), [[String.t()]], (Path.t() ->
                                                                                  boolean())) ::
          {:ok, t()} | {:skip, String.t()}
  def analyze(history, module, names, groups, exists?) do
    {sweeping, commits} =
      Enum.split_with(history.commits, &(length(&1.files) > @sweeping_files))

    if length(commits) < @min_commits do
      {:skip, too_little(history, sweeping, commits)}
    else
      outlines = outlines(commits)

      changes =
        Enum.map(commits, fn commit ->
          classify(commit, outlines, module, names)
        end)

      counted = for {:ok, changed} <- changes, MapSet.size(changed) > 0, do: changed
      skipped = Enum.frequencies(for reason when is_atom(reason) <- changes, do: reason)
      groups = Enum.map(groups, &MapSet.new/1)

      {:ok,
       %{
         commits: length(history.commits),
         capped?: history.capped?,
         uncommitted?: history.uncommitted?,
         sweeping: length(sweeping),
         sweeping_files: @sweeping_files,
         sweeping_functions: @sweeping_functions,
         files: files(commits, history.paths, exists?),
         files_of: length(commits),
         functions_of: length(counted),
         not_counted: Map.merge(%{creation: 0, bulk: 0, unparsed: 0}, skipped),
         pairs: pairs(counted),
         groups: Enum.map(groups, &group(&1, counted)),
         between_groups: between(groups, counted)
       }}
    end
  end

  defp too_little(history, sweeping, commits) do
    ignored =
      if sweeping == [],
        do: "",
        else: ", besides #{length(sweeping)} that change over #{@sweeping_files} files"

    uncommitted = if history.uncommitted?, do: " (it has uncommitted changes)", else: ""

    "too little history, #{length(commits)} commits changed this file#{ignored}#{uncommitted}"
  end

  defp files(commits, own, exists?) do
    commits
    |> Enum.flat_map(& &1.files)
    |> Enum.reject(&MapSet.member?(own, &1))
    |> Enum.frequencies()
    |> Enum.sort_by(fn {path, count} -> {-count, path} end)
    |> Stream.filter(fn {path, _} -> exists?.(path) end)
    |> Enum.take(@listed_files)
  end

  # many versions are shared, as one commit's old file is another's new one
  defp outlines(commits) do
    commits
    |> Enum.flat_map(fn
      %{change: %{old: old, new: new}} -> [old, new]
      _ -> []
    end)
    |> Enum.uniq()
    |> Task.async_stream(&{&1, Outline.parse(&1)}, timeout: :infinity, ordered: false)
    |> Map.new(fn {:ok, result} -> result end)
  end

  defp classify(%{change: nil}, _outlines, _module, _names), do: {:ok, MapSet.new()}
  defp classify(%{created?: true}, _outlines, _module, _names), do: :creation

  defp classify(%{change: change}, outlines, module, names) do
    with {:ok, old} <- Map.fetch!(outlines, change.old),
         {:ok, new} <- Map.fetch!(outlines, change.new) do
      changed =
        (touched(old, module, change.removed) ++ touched(new, module, change.added))
        |> MapSet.new()
        |> MapSet.intersection(names)

      if MapSet.size(changed) > @sweeping_functions, do: :bulk, else: {:ok, changed}
    else
      :error -> :unparsed
    end
  end

  defp touched(outline, module, lines) do
    for function <- functions_of(outline, module),
        Enum.any?(function.clauses, fn {first, _, last} ->
          Enum.any?(lines, &(&1 >= first and &1 <= last))
        end),
        do: function.name
  end

  # a module may have been renamed since
  defp functions_of(%{functions: functions, modules: modules}, module) do
    name =
      cond do
        is_map_key(modules, module) -> module
        map_size(modules) == 1 -> modules |> Map.keys() |> hd()
        true -> Enum.find(Map.keys(modules), &(last_segment(&1) == last_segment(module)))
      end

    Enum.filter(functions, &(&1.module == name))
  end

  defp last_segment(module), do: module |> String.split(".") |> List.last()

  defp pairs(changes) do
    each = changes |> Enum.flat_map(& &1) |> Enum.frequencies()

    changes
    |> Enum.flat_map(fn changed ->
      names = Enum.sort(changed)
      for left <- names, right <- names, left < right, do: {left, right}
    end)
    |> Enum.frequencies()
    |> Enum.filter(fn {_, both} -> both > 1 end)
    # the most often first, and of those the ones that rarely change apart
    |> Enum.sort_by(fn {{left, right}, both} ->
      {-both, each[left] + each[right], left, right}
    end)
    |> Enum.take(@listed_pairs)
    |> Enum.map(fn {{left, right}, both} -> {left, right, both, each[left], each[right]} end)
  end

  defp group(members, changes) do
    sizes = Enum.map(changes, &(&1 |> MapSet.intersection(members) |> MapSet.size()))

    %{commits: Enum.count(sizes, &(&1 > 0)), several: Enum.count(sizes, &(&1 > 1))}
  end

  defp between(groups, changes) do
    numbered = Enum.with_index(groups, 1)

    for {left, i} <- numbered, {right, j} <- numbered, i < j do
      touched =
        Enum.map(changes, &{not MapSet.disjoint?(&1, left), not MapSet.disjoint?(&1, right)})

      %{
        groups: {i, j},
        both: Enum.count(touched, &match?({true, true}, &1)),
        either: Enum.count(touched, fn {left, right} -> left or right end)
      }
    end
  end
end
