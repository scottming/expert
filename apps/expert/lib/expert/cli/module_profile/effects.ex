defmodule Expert.CLI.ModuleProfile.Effects do
  @moduledoc """
  The side effects a function can reach through the calls that are known.

  A call is an effect when it calls an Ecto repo or a mailer, which are recognised by
  what they export, or a function in the table below. Other project functions are
  followed. Building a value, such as an `Ecto.Query` or an `Ecto.Multi`, is no effect.

  Nothing here can show that a function has no effect, as dynamic calls are not seen.
  """

  alias Expert.CLI.ModuleProfile.CallGraph

  # in the order they are listed
  @kinds ~w(db mail http files process jobs os clock random config log)

  # {kind, modules, functions}, of the standard libraries and well-known dependencies
  @table [
    {"db", ~w(Ecto.Adapters.SQL Postgrex MyXQL Redix), :all},
    {"mail", ~w(Swoosh.Mailer Bamboo.Mailer), :all},
    {"http", ~w(HTTPoison Tesla Mint.HTTP :httpc :hackney), :all},
    {"http", ~w(Req),
     ~w(get get! post post! put put! patch patch! delete delete! head head! request request! run run!)},
    {"http", ~w(Finch), ~w(request request! stream stream_while async_request)},
    {"http", ~w(ExAws), ~w(request request! stream!)},
    {"http", ~w(:gen_tcp :gen_udp :ssl), :all},
    {"files", ~w(File :file), :all},
    {"files", ~w(Path), ~w(wildcard)},
    {"process",
     ~w(GenServer Agent Task Task.Supervisor Process Supervisor DynamicSupervisor Registry) ++
       ~w(Phoenix.PubSub Node :ets :persistent_term :gen_server :timer), :all},
    {"process", ~w(Kernel), ~w(send spawn spawn_link spawn_monitor)},
    {"jobs", ~w(Oban),
     ~w(insert insert! insert_all cancel_job cancel_all_jobs retry_job retry_all_jobs)},
    {"os", ~w(System), ~w(cmd shell)},
    {"os", ~w(Port), ~w(open command close)},
    {"os", ~w(:os), ~w(cmd)},
    {"clock", ~w(DateTime NaiveDateTime), ~w(utc_now now now! local_now)},
    {"clock", ~w(Date Time), ~w(utc_today utc_now)},
    {"clock", ~w(System :erlang), ~w(system_time monotonic_time os_time)},
    {"clock", ~w(:os), ~w(system_time timestamp)},
    {"random", ~w(:rand), :all},
    {"random", ~w(:crypto), ~w(strong_rand_bytes)},
    {"random", ~w(Enum), ~w(random shuffle take_random)},
    {"random", ~w(Ecto.UUID), ~w(generate bingenerate)},
    {"random", ~w(System), ~w(unique_integer)},
    {"config", ~w(Application),
     ~w(get_env fetch_env fetch_env! get_all_env put_env put_all_env delete_env)},
    {"config", ~w(System), ~w(get_env fetch_env fetch_env! put_env delete_env)},
    {"log", ~w(Logger :logger Sentry), :all},
    {"log", ~w(IO), ~w(puts write inspect warn)},
    {"log", ~w(:telemetry), ~w(execute span)}
  ]

  @rules (for {kind, modules, functions} <- @table, module <- modules, reduce: %{} do
            rules -> Map.update(rules, module, [{kind, functions}], &(&1 ++ [{kind, functions}]))
          end)

  # what a repo does with the database, in `Ecto.Repo`
  @repo_functions ~w(aggregate all all_by checkout delete delete! delete_all exists? get get!
                     get_by get_by! in_transaction? insert insert! insert_all insert_or_update
                     insert_or_update! one one! preload query query! query_many query_many!
                     reload reload! rollback stream transact transaction update update!
                     update_all)

  @type evidence :: %{
          repos: MapSet.t(String.t()),
          # modules that delegate to a repo
          wrappers: MapSet.t(String.t()),
          mailers: MapSet.t(String.t())
        }

  @type source_facts :: %{
          CallGraph.id() => %{erlang_calls: [{String.t(), String.t()}], dynamic?: boolean()}
        }

  @type reach :: %{
          effects: [{String.t(), :here | :elsewhere}],
          dynamic?: boolean(),
          private: non_neg_integer()
        }

  @doc """
  Finds the repos and mailers among the compiled modules of `rows`, and the modules
  that wrap a repo.
  """
  @spec evidence(CallGraph.t(), [{term(), String.t(), term(), map()}]) :: evidence()
  def evidence(%CallGraph{} = graph, rows) do
    exports =
      Map.new(rows, fn {_path, module, _application, %{functions: functions}} ->
        {String.replace_prefix(module, "Elixir.", ""), MapSet.new(functions)}
      end)

    # `Tesla` has an `__adapter__/0` too
    repos = exporting(exports, [{"__adapter__", 0}, {"get_dynamic_repo", 0}])

    # a module that forwards several of the repo's functions under their own names
    forwarded =
      for {{_, name, _} = id, %{delegate?: true, module: module}} <- graph.functions,
          name in @repo_functions,
          Enum.any?(Map.get(graph.calls, id, []), &match?({_, ^name, _}, &1)),
          Enum.any?(Map.get(graph.calls, id, []), &MapSet.member?(repos, elem(&1, 0))),
          uniq: true,
          do: {module, name}

    wrappers =
      for {module, count} <- Enum.frequencies_by(forwarded, &elem(&1, 0)),
          count > 1,
          into: MapSet.new(),
          do: module

    mailers =
      MapSet.union(
        exporting(exports, [{"deliver", 1}, {"deliver_many", 1}]),
        exporting(exports, [{"deliver_now", 1}, {"deliver_later", 1}])
      )

    %{repos: repos, wrappers: wrappers, mailers: mailers}
  end

  defp exporting(exports, required) do
    for {module, functions} <- exports,
        Enum.all?(required, &MapSet.member?(functions, &1)),
        into: MapSet.new(),
        do: module
  end

  @doc "The kind of effect that calling `callee` is, if it is one."
  @spec kind(CallGraph.t(), evidence(), source_facts(), CallGraph.mfa_key()) :: String.t() | nil
  def kind(%CallGraph{} = graph, evidence, facts, {module, function, _arity} = callee) do
    cond do
      repo?(evidence, module) and repo_call?(graph, facts, callee) -> "db"
      MapSet.member?(evidence.mailers, module) and delivery?(function) -> "mail"
      true -> listed(module, function)
    end
  end

  defp repo?(evidence, module),
    do: MapSet.member?(evidence.repos, module) or MapSet.member?(evidence.wrappers, module)

  # what a macro generated, such as a write that a wrapper guards, is not in the source
  # to be followed, whether or not the index has its definition
  defp repo_call?(graph, facts, {_module, function, _arity} = callee) do
    function in @repo_functions or
      (not is_map_key(facts, graph.ids[callee]) and function != "config" and
         not String.starts_with?(function, "__"))
  end

  defp delivery?(function), do: String.starts_with?(function, "deliver")

  # the repo that `Ecto.Multi.run` passes to its callback is a variable
  defp listed("repo", function), do: if(function in @repo_functions, do: "db")

  defp listed(module, function) do
    Enum.find_value(Map.get(@rules, module, []), fn {kind, functions} ->
      if functions == :all or function in functions, do: kind
    end)
  end

  @doc """
  What `id` reaches. An effect is `:here` when a function of the same module makes the
  call, and `:elsewhere` when it takes a function of another module to get to it.
  """
  @spec reach(CallGraph.t(), evidence(), source_facts(), CallGraph.id()) :: reach()
  def reach(%CallGraph{} = graph, evidence, facts, {module, _, _} = id) do
    context = %{graph: graph, evidence: evidence, facts: facts}
    {own, here, outside} = walk(context, [id], &match?({^module, _, _}, &1), %{})
    {_, elsewhere, _} = walk(context, outside, fn _ -> true end, own)

    effects =
      Enum.flat_map(@kinds, fn kind ->
        cond do
          is_map_key(here, kind) -> [{kind, :here}]
          is_map_key(elsewhere, kind) -> [{kind, :elsewhere}]
          true -> []
        end
      end)

    own = Map.keys(own)

    %{
      effects: effects,
      dynamic?: Enum.any?(own, &match?(%{dynamic?: true}, facts[&1])),
      private: Enum.count(own, &(&1 != id and private?(graph, &1)))
    }
  end

  defp private?(graph, id), do: graph.functions[id].private?

  # Follows the calls of the functions that `follow?` accepts, and returns those it
  # visited, the effects they make, and the functions it left for later
  # `seen` and `effects` are maps as sets
  defp walk(context, ids, follow?, seen, effects \\ %{}, left \\ [])

  defp walk(_context, [], _follow?, seen, effects, left), do: {seen, effects, left}

  defp walk(context, [id | rest], follow?, seen, effects, left) do
    if is_map_key(seen, id) do
      walk(context, rest, follow?, seen, effects, left)
    else
      %{graph: graph, evidence: evidence, facts: facts} = context

      erlang =
        for {module, function} <- Map.get(facts[id] || %{}, :erlang_calls, []),
            kind = listed(module, function),
            do: kind

      {kinds, next} =
        Enum.reduce(Map.get(graph.calls, id, []), {erlang, []}, fn callee, {kinds, next} ->
          cond do
            kind = kind(graph, evidence, facts, callee) -> {[kind | kinds], next}
            target = graph.ids[callee] -> {kinds, [target | next]}
            true -> {kinds, next}
          end
        end)

      {followed, later} = Enum.split_with(next, follow?)
      effects = Enum.reduce(kinds, effects, &Map.put(&2, &1, true))
      seen = Map.put(seen, id, true)

      walk(context, followed ++ rest, follow?, seen, effects, later ++ left)
    end
  end
end
