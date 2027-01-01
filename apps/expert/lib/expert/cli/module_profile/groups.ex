defmodule Expert.CLI.ModuleProfile.Groups do
  @moduledoc """
  The public functions of a module that belong together by the calls between its own
  functions.

  A helper that many public functions reach ties them all together, so it is set aside
  first. What stays connected is a group. There is no seam when one group holds most of
  the public functions.
  """

  alias Expert.CLI.ModuleProfile.CallGraph

  # a function that this many public functions reach is shared
  @shared_from 4

  @type t :: %{
          shared_from: pos_integer(),
          shared: [{CallGraph.id(), pos_integer()}],
          # the public functions of each group, and all the functions that tie them
          groups: [%{public: [CallGraph.id()], members: [CallGraph.id()]}],
          ungrouped: non_neg_integer(),
          # the size of the group that holds more than half of the public functions
          one_group: pos_integer() | nil
        }

  @doc """
  Groups `public`, given in the order groups and their members are listed, by `calls`,
  the functions of the module that each function of the module calls.
  """
  @spec find([CallGraph.id()], %{CallGraph.id() => [CallGraph.id()]}) :: t()
  def find(public, calls) do
    reached_by =
      public
      |> Enum.flat_map(&(calls |> reach([&1], %{}) |> Map.delete(&1) |> Map.keys()))
      |> Enum.frequencies()

    shared = for {id, count} <- reached_by, count >= @shared_from, into: %{}, do: {id, count}
    ties = ties(calls, shared)

    components =
      public
      |> Enum.reject(&Map.has_key?(shared, &1))
      |> components(ties, %{})

    {groups, alone} = Enum.split_with(components, &match?(%{public: [_, _ | _]}, &1))
    groups = Enum.sort_by(groups, &(-length(&1.public)))
    largest = groups |> Enum.map(&length(&1.public)) |> Enum.max(fn -> 0 end)
    one_group = if 2 * largest > length(public), do: largest

    %{
      shared_from: @shared_from,
      shared: Enum.sort_by(shared, fn {id, count} -> {-count, id} end),
      groups: if(one_group, do: [], else: groups),
      ungrouped: if(one_group, do: 0, else: length(alone)),
      one_group: one_group
    }
  end

  # what can be reached, as a map used as a set
  defp reach(_calls, [], seen), do: seen

  defp reach(calls, [id | rest], seen) do
    if is_map_key(seen, id),
      do: reach(calls, rest, seen),
      else: reach(calls, Map.get(calls, id, []) ++ rest, Map.put(seen, id, true))
  end

  # the calls in both directions, between the functions that are not shared
  defp ties(calls, shared) do
    for {caller, callees} <- calls,
        callee <- callees,
        not Map.has_key?(shared, caller) and not Map.has_key?(shared, callee),
        {from, to} <- [{caller, callee}, {callee, caller}],
        reduce: %{} do
      ties -> Map.update(ties, from, [to], &[to | &1])
    end
  end

  # each connected part, with its public functions
  defp components([], _ties, _seen), do: []

  defp components([id | rest] = public, ties, seen) do
    if is_map_key(seen, id) do
      components(rest, ties, seen)
    else
      component = reach(ties, [id], %{})

      group = %{
        public: Enum.filter(public, &is_map_key(component, &1)),
        members: component |> Map.keys() |> Enum.sort()
      }

      [group | components(rest, ties, Map.merge(seen, component))]
    end
  end
end
