defmodule Expert.CLI.ModuleProfile.CallGraph do
  @moduledoc """
  Which function calls which, built from the index's definitions and call references.

  A function is one definition: the arities that default arguments give it are the
  same function.
  """

  alias Forge.Search.Indexer.Entry

  @type mfa_key :: {String.t(), String.t(), arity()}
  # a function, named by its lowest arity
  @type id :: mfa_key()
  @type caller :: id() | {:body, String.t() | nil}

  @type function_definition :: %{
          id: id(),
          module: String.t(),
          name: String.t(),
          arities: [arity()],
          private?: boolean(),
          delegate?: boolean(),
          path: Path.t(),
          line: pos_integer()
        }

  defstruct functions: %{}, ids: %{}, calls: %{}, callers: %{}

  @type t :: %__MODULE__{
          functions: %{id() => function_definition()},
          ids: %{mfa_key() => id()},
          calls: %{caller() => MapSet.t(mfa_key())},
          # who calls a defined function, and from which file
          callers: %{id() => [{caller(), Path.t()}]}
        }

  @definition_types [
    {:function, :public},
    {:function, :private},
    {:function, :delegate},
    {:macro, :public},
    {:macro, :private}
  ]

  @spec build([Entry.t()], [Entry.t()]) :: t()
  def build(definitions, references) do
    functions = functions(definitions)

    ids =
      for {id, %{module: module, name: name, arities: arities}} <- functions,
          arity <- arities,
          into: %{},
          do: {{module, name, arity}, id}

    graph = %__MODULE__{functions: functions, ids: ids}

    Enum.reduce(references, graph, &add_call/2)
  end

  @doc "The parts of a subject such as `MyApp.Users.get/1`, or `nil` when it isn't one."
  # by hand, as it runs for every call of a project
  @spec split(String.t() | nil) :: mfa_key() | nil
  def split(nil), do: nil

  def split(subject) do
    with [_, _ | _] = parts <- :binary.split(subject, "/", [:global]),
         {name_parts, [last]} = Enum.split(parts, -1),
         {arity, ""} <- Integer.parse(last),
         {module, name} <- module_and_name(Enum.join(name_parts, "/")) do
      {module, name, arity}
    else
      _ -> nil
    end
  end

  defp module_and_name(":" <> rest) do
    case :binary.split(rest, ".") do
      [module, name] -> {":" <> module, name}
      _ -> nil
    end
  end

  defp module_and_name(subject), do: module_and_name(subject, [])

  # the segments that start with a capital are the module's
  defp module_and_name(rest, segments) do
    case :binary.split(rest, ".") do
      [<<first, _::binary>> = segment, name] when first in ?A..?Z and name != "" ->
        module_and_name(name, [segment | segments])

      _ when segments != [] ->
        {segments |> Enum.reverse() |> Enum.join("."), rest}

      _ ->
        nil
    end
  end

  @doc "The ids of the functions that `caller` calls, and that the project defines."
  @spec callees(t(), caller()) :: [id()]
  def callees(%__MODULE__{} = graph, caller) do
    graph.calls
    |> Map.get(caller, [])
    |> Enum.map(&Map.get(graph.ids, &1))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc "Every project function that the given ones call, directly or not, with themselves."
  @spec reachable(t(), [id()]) :: [id()]
  def reachable(%__MODULE__{} = graph, ids), do: reach(graph, ids, %{})

  # a map as a set, as Dialyzer objects to a `MapSet` that a recursion starts empty
  defp reach(_graph, [], seen), do: Map.keys(seen)

  defp reach(graph, [id | rest], seen) do
    if is_map_key(seen, id),
      do: reach(graph, rest, seen),
      else: reach(graph, callees(graph, id) ++ rest, Map.put(seen, id, true))
  end

  defp functions(definitions) do
    definitions
    |> Enum.filter(&(&1.type in @definition_types))
    |> Enum.group_by(fn %Entry{subject: subject} ->
      case split(subject) do
        {module, name, _arity} -> {module, name}
        nil -> nil
      end
    end)
    |> Map.delete(nil)
    |> Enum.flat_map(fn {{module, name}, entries} ->
      entries |> same_definitions() |> Enum.map(&function(module, name, &1))
    end)
    |> Map.new(&{&1.id, &1})
  end

  # the arities that one head defines, and the other clauses of any of them
  defp same_definitions(entries) do
    entries
    |> Enum.group_by(&{&1.path, &1.range.start.line, &1.range.start.character})
    |> Enum.sort()
    |> Enum.reduce([], fn {_head, entries}, definitions ->
      arities = MapSet.new(entries, &arity/1)

      {same, other} =
        Enum.split_with(definitions, fn {known, _} -> not MapSet.disjoint?(known, arities) end)

      merged =
        Enum.reduce(same, {arities, entries}, fn {known, clauses}, {arities, entries} ->
          {MapSet.union(arities, known), clauses ++ entries}
        end)

      other ++ [merged]
    end)
  end

  defp arity(%Entry{subject: subject}), do: subject |> split() |> elem(2)

  defp function(module, name, {arities, entries}) do
    arities = Enum.sort(arities)
    first = Enum.min_by(entries, &{&1.path, &1.range.start.line})

    %{
      id: {module, name, hd(arities)},
      module: module,
      name: name,
      arities: arities,
      private?: match?({_, :private}, first.type),
      delegate?: first.type == {:function, :delegate},
      path: first.path,
      line: first.range.start.line
    }
  end

  defp add_call(%Entry{type: {:function, :usage}} = reference, %__MODULE__{} = graph) do
    case split(reference.subject) do
      nil ->
        graph

      # `alias MyApp.{Users, Posts}` is indexed as a call
      {_, "{}", _} ->
        graph

      callee ->
        caller = caller(graph, reference)
        calls = Map.update(graph.calls, caller, MapSet.new([callee]), &MapSet.put(&1, callee))

        callers =
          case Map.fetch(graph.ids, callee) do
            {:ok, id} ->
              site = {caller, reference.path}
              Map.update(graph.callers, id, [site], &[site | &1])

            :error ->
              graph.callers
          end

        %{graph | calls: calls, callers: callers}
    end
  end

  defp add_call(_entry, graph), do: graph

  # calls outside any function are the module's, or the file's
  defp caller(graph, %Entry{caller: caller, path: path}) do
    case split(caller) do
      {module, _, _} = key -> Map.get(graph.ids, key, {:body, module})
      nil when caller in [nil, path] -> {:body, nil}
      nil -> {:body, caller}
    end
  end
end
