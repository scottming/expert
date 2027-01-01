defmodule Expert.CLI.ModuleProfile.Report do
  @moduledoc """
  Puts together what is known about one module: from the entries of the index, the
  text of the files and their git history.
  """

  alias Expert.CLI.FunctionName
  alias Expert.CLI.KnownModules
  alias Expert.CLI.ModuleProfile.CallGraph
  alias Expert.CLI.ModuleProfile.CoChange
  alias Expert.CLI.ModuleProfile.Effects
  alias Expert.CLI.ModuleProfile.Groups
  alias Expert.CLI.ModuleProfile.History
  alias Expert.CLI.ModuleProfile.Outline
  alias Expert.CLI.ProjectIndex
  alias Expert.CLI.TextCheck
  alias Expert.Search.Store
  alias Forge.Project
  alias Forge.Search.Indexer.Entry

  @template_extensions [".eex", ".heex", ".leex"]
  @listed_naming 4
  @listed_suggestions 5

  @typedoc "What the index holds of the project's own files."
  @type entries :: %{
          definitions: [Entry.t()],
          calls: [Entry.t()],
          mentions: [Entry.t()],
          compiled: [tuple()],
          # the names that an alias can give the module, and no module has
          short_names: [String.t()]
        }

  @type callers :: %{
          modules: [String.t()],
          tests: non_neg_integer(),
          inside?: boolean(),
          # files that may call it: by a template's text, or a name the index can't resolve
          templates: non_neg_integer()
        }

  @type function_row :: %{
          name: String.t(),
          arities: [arity()],
          lines: {pos_integer(), pos_integer()},
          path: Path.t(),
          callback?: boolean(),
          # defined by a macro, so there is no body to read
          generated?: boolean(),
          callers: callers(),
          reach: Effects.reach()
        }

  @type t :: %{
          module: String.t(),
          files: [%{path: Path.t(), lines: {pos_integer(), pos_integer()} | nil}],
          functions: [function_row()],
          private: non_neg_integer(),
          # functions that macros define and nothing calls, which are left out
          generated: non_neg_integer(),
          depends_on: [String.t()],
          named_in: [Path.t()],
          groups: Groups.t(),
          co_change: {:ok, CoChange.t()} | {:skip, String.t()},
          notes: [String.t()],
          # the files whose index entries don't match their text
          out_of_sync: [Path.t()]
        }

  @doc "Reads from the store what a report of `module` is built from."
  @spec entries(Project.t(), [Path.t()], String.t()) :: {:ok, entries()} | {:error, term()}
  def entries(%Project{} = project, files, module) do
    with {:ok, definitions} <- Store.all(project, paths: files, subtype: :definition),
         {:ok, calls} <-
           Store.all(project, paths: files, type: {:function, :usage}, subtype: :reference),
         {:ok, mentions} <- mentions(project, own_paths(definitions, module), module),
         compiled when is_list(compiled) <- Store.modules(project),
         {:ok, short_names} <- short_names(project, compiled, module) do
      {:ok,
       %{
         definitions: definitions,
         calls: calls,
         mentions: mentions,
         compiled: compiled,
         short_names: short_names
       }}
    end
  end

  defp short_names(project, compiled, module) do
    by_name = Map.new(compiled, fn {_path, name, _application, _exports} -> {name, true} end)

    %FunctionName{module_name: module}
    |> FunctionName.short_names()
    |> Enum.reduce_while({:ok, []}, fn name, {:ok, names} ->
      case KnownModules.exists?(project, by_name, name) do
        {:ok, true} -> {:cont, {:ok, names}}
        {:ok, false} -> {:cont, {:ok, [name | names]}}
        error -> {:halt, error}
      end
    end)
  end

  # the names of modules written in the module's own files, and of the module anywhere
  defp mentions(_project, [], _module), do: {:ok, []}

  defp mentions(project, own, module) do
    constraints = [type: :module, subtype: :reference]

    with {:ok, written} <- Store.all(project, [paths: own] ++ constraints),
         {:ok, named} <- Store.exact(project, module, constraints) do
      {:ok, written ++ named}
    end
  end

  @doc "Whether the project's own files define the module."
  @spec defines?(entries(), String.t()) :: boolean()
  def defines?(entries, module), do: own_paths(entries.definitions, module) != []

  defp own_paths(definitions, module),
    do: for(entry <- definitions, module_of(entry) == module, uniq: true, do: entry.path)

  @doc "The modules of the project whose name is close to `module`."
  @spec suggestions(entries(), String.t()) :: [String.t()]
  def suggestions(entries, module) do
    wanted = module |> last_segment() |> String.downcase()

    entries
    |> project_modules()
    |> Enum.filter(&String.contains?(String.downcase(last_segment(&1)), wanted))
    |> Enum.sort_by(&{String.downcase(last_segment(&1)) != wanted, &1})
    |> Enum.take(@listed_suggestions)
  end

  @spec build(entries(), ProjectIndex.t(), Path.t(), String.t()) :: t()
  def build(entries, %ProjectIndex{} = index, root, module) do
    own = own_paths(entries.definitions, module)

    # the module's own entries are kept, as there is nothing to say without them
    left_out = MapSet.new((index.changed ++ index.unindexed) -- own)
    calls = Enum.reject(entries.calls, &MapSet.member?(left_out, &1.path))
    defined = defined(entries.definitions, module)
    out_of_sync = out_of_sync(calls, defined, index.changed)
    calls = Enum.reject(calls, &(&1.path in out_of_sync and &1.path not in own))

    graph = CallGraph.build(entries.definitions, calls)
    outlines = outlines(own)
    sources = source_functions(outlines, graph)
    defining = for {id, %{module: ^module}} <- graph.functions, do: id
    {written, generated} = Enum.split_with(defining, &written?(&1, graph, sources, outlines))
    # what a macro generates is only of interest when something calls it
    {called, uncalled} = Enum.split_with(generated, &called?(graph, &1))
    ids = written ++ called
    graph = add_component_calls(graph, sources, ids)
    sources = Map.merge(sources, reached_sources(graph, ids, own))
    ids = Enum.sort_by(ids, &{graph.functions[&1].path, first_line(graph, sources, &1), &1})

    {private, public} = Enum.split_with(ids, &graph.functions[&1].private?)

    groups = Groups.find(public, Map.new(ids, &{&1, own_callees(graph, &1)}))
    evidence = Effects.evidence(graph, entries.compiled)
    templates = templates(entries, index, root, module)
    unresolved = unresolved(entries, calls, graph, module, ids, root)

    functions =
      Enum.map(public, fn id ->
        function = graph.functions[id]
        source = sources[id]

        %{
          id: id,
          name: function.name,
          arities: function.arities,
          path: function.path,
          lines: lines(function, source),
          callback?: match?(%{callback?: true}, source),
          generated?: id in called,
          callers: callers(graph, id, own, root, templates, unresolved),
          reach: Effects.reach(graph, evidence, sources, id)
        }
      end)

    %{
      module: module,
      files: files(own, outlines, module),
      functions: functions,
      private: length(private),
      generated: length(uncalled),
      depends_on: depends_on(entries, graph, module, ids, own, outlines),
      named_in: named_in(entries, calls, defined, module, own, index.files, root),
      groups: name_groups(groups, graph),
      co_change: co_change(graph, ids, groups, own, module),
      notes: notes(root, index, own, outlines),
      out_of_sync: out_of_sync
    }
  end

  # the module that an entry defines or defines a function of
  defp module_of(%Entry{type: :module, subject: subject}), do: subject_name(subject)

  defp module_of(%Entry{subject: subject}) when is_binary(subject) do
    case CallGraph.split(subject) do
      {module, _, _} -> module
      nil -> nil
    end
  end

  defp module_of(_entry), do: nil

  defp subject_name(subject) when is_atom(subject),
    do: subject |> Atom.to_string() |> String.replace_prefix("Elixir.", "")

  defp subject_name(subject), do: subject

  defp project_modules(entries),
    do: entries.definitions |> Enum.map(&module_of/1) |> Enum.reject(&is_nil/1) |> Enum.uniq()

  defp last_segment(module), do: module |> String.split(".") |> List.last()

  # the module's functions as their callers' subjects name them
  defp defined(definitions, module) do
    for %Entry{type: type, subject: subject} <- definitions,
        type != :module and is_binary(subject),
        match?({^module, _, _}, CallGraph.split(subject)),
        into: %{},
        do: {subject, elem(CallGraph.split(subject), 1)}
  end

  # as `expert refs` does: calls of the module's functions that the text doesn't have
  defp out_of_sync(calls, defined, changed) do
    calls
    |> Enum.filter(&(&1.type == {:function, :usage} and is_map_key(defined, &1.subject)))
    |> Enum.reject(&(&1.path in changed))
    |> Enum.group_by(& &1.path)
    |> Enum.reject(fn {path, calls} ->
      lines = path |> read() |> String.split("\n") |> List.to_tuple()
      Enum.all?(calls, &TextCheck.written?(defined[&1.subject], lines, &1.range))
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp read(path) do
    case File.read(path) do
      {:ok, content} -> content
      {:error, _} -> ""
    end
  end

  defp outlines(paths) do
    paths
    |> Task.async_stream(&{&1, Outline.parse(read(&1))}, timeout: :infinity)
    |> Map.new(fn {:ok, result} -> result end)
  end

  # the outline's functions by their id in the graph
  defp source_functions(outlines, graph) do
    for {_path, {:ok, outline}} <- outlines,
        function <- outline.functions,
        id = Enum.find_value(function.arities, &graph.ids[{function.module, function.name, &1}]),
        id != nil,
        into: %{},
        do: {id, function}
  end

  # what the index leaves out of the functions of other files that the module gets to
  defp reached_sources(graph, ids, own) do
    graph
    |> CallGraph.reachable(ids)
    |> Enum.map(&graph.functions[&1].path)
    |> Enum.uniq()
    |> Kernel.--(own)
    |> outlines()
    |> source_functions(graph)
  end

  # a function that a macro generates has no clause in a source that parses
  defp written?(id, graph, sources, outlines),
    do: is_map_key(sources, id) or outlines[graph.functions[id].path] == :error

  defp called?(graph, {module, name, _} = id) do
    not String.starts_with?(name, "__") and
      Enum.any?(Map.get(graph.callers, id, []), fn
        {{:body, caller}, _} -> caller != module
        {{caller, _, _}, _} -> caller != module
      end)
  end

  # `<.name>` in a `~H` template calls a function of the module that the index misses
  defp add_component_calls(graph, sources, ids) do
    Enum.reduce(ids, graph, fn {module, _, _} = id, graph ->
      tags = Map.get(sources[id] || %{}, :component_tags, [])

      Enum.reduce(tags, graph, fn tag, graph ->
        callee = {module, tag, 1}

        case graph.ids[callee] do
          nil ->
            graph

          target ->
            %{
              graph
              | calls: Map.update(graph.calls, id, MapSet.new([callee]), &MapSet.put(&1, callee)),
                callers:
                  Map.update(
                    graph.callers,
                    target,
                    [{id, graph.functions[id].path}],
                    &[{id, graph.functions[id].path} | &1]
                  )
            }
        end
      end)
    end)
  end

  defp own_callees(graph, {module, _, _} = id) do
    graph |> CallGraph.callees(id) |> Enum.filter(&match?({^module, _, _}, &1))
  end

  defp first_line(graph, sources, id), do: graph.functions[id] |> lines(sources[id]) |> elem(0)

  # where the source doesn't parse, only the index knows where a function starts
  defp lines(function, nil), do: {function.line, function.line}

  defp lines(_function, %{clauses: clauses}) do
    {Enum.min(Enum.map(clauses, &elem(&1, 1))), Enum.max(Enum.map(clauses, &elem(&1, 2)))}
  end

  defp files(own, outlines, module) do
    for path <- Enum.sort(own) do
      lines =
        case outlines[path] do
          {:ok, %{modules: modules}} -> modules[module]
          :error -> nil
        end

      %{path: path, lines: lines}
    end
  end

  # the templates the module is compiled from, as its beam records them
  defp compiled_templates(compiled, module) do
    with {beam, _, _, _} <- Enum.find(compiled, &(elem(&1, 1) == "Elixir." <> module)),
         {:ok, {_, [attributes: attributes]}} <-
           :beam_lib.chunks(String.to_charlist(beam), [:attributes]) do
      for {:external_resource, paths} <- attributes,
          path <- paths,
          is_binary(path) and Path.extname(path) in @template_extensions,
          do: path
    else
      _ -> []
    end
  end

  defp templates(entries, index, root, module) do
    {templates, sources} =
      index.files
      |> Enum.reject(&ProjectIndex.test?(Path.relative_to(&1, root)))
      |> Enum.split_with(&(Path.extname(&1) in @template_extensions))

    sources = Enum.filter(sources, &(Path.extname(&1) == ".ex"))

    %{
      templates: Map.new(templates, &{&1, read(&1)}),
      # the sources that hold templates
      sources:
        sources
        |> Enum.map(&{&1, read(&1)})
        |> Enum.filter(&(elem(&1, 1) =~ ~r/~H|EEx\.function_from_string/))
        |> Map.new(),
      compiled: compiled_templates(entries.compiled, module),
      importing: importing_templates(entries, module)
    }
  end

  # the templates compiled into the modules that import the module
  defp importing_templates(entries, module) do
    mentions =
      Enum.filter(
        entries.mentions,
        &(&1.type == :module and subject_name(&1.subject) == module and
            imported_by?(&1, read(&1.path)))
      )

    outlines = mentions |> Enum.map(& &1.path) |> Enum.uniq() |> outlines()

    for %Entry{path: path, range: range} <- mentions,
        {:ok, %{modules: modules}} <- [outlines[path]],
        {importer, {first, last}} <- modules,
        range.start.line in first..last,
        template <- compiled_templates(entries.compiled, importer),
        uniq: true,
        do: template
  end

  defp imported_by?(%Entry{range: range}, content) do
    line = content |> String.split("\n") |> Enum.at(range.start.line - 1, "")
    line =~ ~r/^\s*import\s/
  end

  # The calls in production code that the index couldn't resolve and that may be of the
  # module's functions, by name and arity: those by a short name of the module, and those
  # without a module that the caller has no such function for, which `~H` and captures
  # leave when the function is imported
  defp unresolved(entries, calls, graph, module, ids, root) do
    wanted =
      for id <- ids,
          function = graph.functions[id],
          arity <- function.arities,
          into: MapSet.new(),
          do: {function.name, arity}

    candidates =
      for %Entry{type: {:function, :usage}} = call <- calls,
          {written, name, arity} <- [CallGraph.split(call.subject)],
          MapSet.member?(wanted, {name, arity}),
          kind = unresolved_kind(call, written, graph, module, entries.short_names),
          not ProjectIndex.test?(Path.relative_to(call.path, root)),
          do: {kind, {name, arity}, call}

    outlines =
      for({:unqualified, _, call} <- candidates, uniq: true, do: call.path) |> outlines()

    candidates
    |> Enum.filter(fn
      {:short, _, _} -> true
      {:unqualified, {name, _}, call} -> imported?(call, name, outlines[call.path])
    end)
    |> Enum.group_by(&elem(&1, 1), &elem(&1, 2).path)
  end

  defp unresolved_kind(call, written, graph, module, short_names) do
    cond do
      written in short_names -> :short
      written != module and unqualified?(call, written, graph) -> :unqualified
      true -> nil
    end
  end

  # an unqualified call that nothing explains is recorded as the caller's own
  defp unqualified?(%Entry{subject: subject, caller: caller}, written, graph) do
    match?({^written, _, _}, CallGraph.split(caller)) and
      not is_map_key(graph.ids, CallGraph.split(subject))
  end

  # other such calls are mostly what macros take, as `count()` in a query
  defp imported?(%Entry{range: range, path: path}, name, outline) do
    line = range.start.line

    case outline do
      {:ok, %{templates: templates}} ->
        Enum.any?(templates, fn {first, last} -> line in first..last end) or
          path |> read() |> String.split("\n") |> Enum.at(line - 1, "") =~ "&#{name}/"

      :error ->
        false
    end
  end

  defp callers(graph, {module, _, _} = id, own, root, templates, unresolved) do
    function = graph.functions[id]

    {inside, outside} =
      graph.callers
      |> Map.get(id, [])
      |> Enum.split_with(fn
        {{:body, caller}, _} -> caller == module
        {{caller, _, _}, _} -> caller == module
      end)

    {tests, production} =
      Enum.split_with(outside, fn {_, path} ->
        ProjectIndex.test?(Path.relative_to(path, root))
      end)

    modules = production |> Enum.map(&caller_name(&1, root)) |> Enum.uniq() |> Enum.sort()
    {own_templates, other_templates} = mentions(function, templates)

    {own_unresolved, other_unresolved} =
      function.arities
      |> Enum.flat_map(&Map.get(unresolved, {function.name, &1}, []))
      |> Enum.split_with(&(&1 in own))

    calling = MapSet.new(production, &elem(&1, 1))

    %{
      modules: modules,
      tests: tests |> Enum.map(&caller_name(&1, root)) |> Enum.uniq() |> length(),
      inside?:
        own_templates != [] or own_unresolved != [] or
          Enum.any?(inside, fn {caller, _} -> caller != id end),
      templates:
        (other_templates ++ other_unresolved)
        |> Enum.uniq()
        |> Enum.count(&(not MapSet.member?(calling, &1)))
    }
  end

  # the module that calls, or the script that does it outside any module
  defp caller_name({{:body, nil}, path}, root), do: Path.relative_to(path, root)
  defp caller_name({{:body, module}, _}, _root), do: module
  defp caller_name({{module, _, _}, _}, _root), do: module

  # the files whose template text may call the function: the module's own templates,
  # and the others
  defp mentions(function, templates) do
    arity = if 1 not in function.arities, do: hd(function.arities)

    query = %FunctionName{
      input: "#{function.module}.#{function.name}",
      module: Module.concat([function.module]),
      module_name: function.module,
      function: function.name,
      arity: arity
    }

    own? = &own_template?(&1, function.path, templates.compiled)
    imports? = &compiled_from?(templates.importing, &1)

    in_templates =
      for {path, content} <- templates.templates,
          matches = TextCheck.find(path, content, query),
          # an unqualified call is only the module's in the module's own template, or in
          # one of a module that imports it
          Enum.any?(matches, &(&1.context != :unqualified or own?.(path) or imports?.(path))),
          do: path

    in_sources =
      for {path, content} <- templates.sources,
          path != function.path,
          matches = TextCheck.find(path, content, query),
          Enum.any?(matches, &in_template?(&1, content, function.name)),
          do: path

    {own, other} = Enum.split_with(in_templates, own?)
    {own, other ++ in_sources}
  end

  defp own_template?(template, source, compiled) do
    base = Path.rootname(source)

    String.starts_with?(template, base <> ".") or Path.dirname(template) == base or
      compiled_from?(compiled, template)
  end

  # a beam records the paths as they were at compile time, often relative ones
  defp compiled_from?(recorded, template),
    do: Enum.any?(recorded, &String.ends_with?(template, "/" <> Path.relative(&1)))

  # what the index doesn't read in a source: a component's tag, and the EEx of a
  # template compiled from a string
  defp in_template?(match, content, name) do
    before =
      content
      |> String.split("\n")
      |> Enum.at(match.line - 1)
      |> String.slice(0, match.column - 1)

    case match.context do
      # a file with its own component of that name means its own
      :component -> not defines_function?(content, name)
      nil -> String.ends_with?(before, "<") or in_eex_tag?(before, content)
      _ -> false
    end
  end

  defp in_eex_tag?(before, content) do
    content =~ "EEx.function_from_string" and before =~ ~r/<%(?![#!])(?:(?!%>).)*\z/
  end

  defp defines_function?(content, name),
    do:
      Regex.match?(
        Regex.compile!("^\\s*defp?\\s+#{Regex.escape(name)}(?![\\w?!])", "um"),
        content
      )

  # the project modules that the module calls, or names as in `%User{}`
  defp depends_on(entries, graph, module, ids, own, outlines) do
    project = MapSet.new(project_modules(entries))

    called =
      for caller <- [{:body, module} | ids],
          {target, _, _} <- Map.get(graph.calls, caller, []),
          do: target

    named =
      for %Entry{type: :module} = mention <- entries.mentions,
          mention.path in own,
          within?(mention, outlines[mention.path], module),
          do: subject_name(mention.subject)

    (called ++ named)
    |> Enum.uniq()
    |> Enum.filter(&(&1 != module and MapSet.member?(project, &1)))
    |> Enum.sort()
  end

  defp within?(%Entry{range: range}, {:ok, %{modules: modules}}, module) do
    case modules[module] do
      {first, last} -> range.start.line >= first and range.start.line <= last
      nil -> true
    end
  end

  defp within?(_mention, :error, _module), do: true

  # where the module is named but never called, such as a router or a supervisor
  defp named_in(entries, calls, defined, module, own, files, root) do
    calling =
      for call <- calls, is_map_key(defined, call.subject), into: MapSet.new(own), do: call.path

    mentions =
      Enum.filter(
        entries.mentions,
        &(&1.type == :module and subject_name(&1.subject) == module and &1.path in files and
            not MapSet.member?(calling, &1.path) and
            not ProjectIndex.test?(Path.relative_to(&1.path, root)))
      )

    outlines = mentions |> Enum.map(& &1.path) |> Enum.uniq() |> outlines()

    mentions
    |> Enum.reject(&directive?(&1, outlines[&1.path]))
    |> Enum.map(& &1.path)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.take(@listed_naming)
  end

  # an alias or an import alone is not a use of the module
  defp directive?(%Entry{range: range}, {:ok, %{directives: directives}}),
    do: Enum.any?(directives, fn {first, last} -> range.start.line in first..last end)

  defp directive?(_mention, :error), do: false

  defp name_groups(groups, graph) do
    named =
      Enum.frequencies_by(Map.keys(graph.functions), fn {module, name, _} -> {module, name} end)

    name = &label(graph, named, &1)

    %{
      groups
      | shared: Enum.map(groups.shared, fn {id, count} -> {name.(id), count} end),
        groups:
          Enum.map(groups.groups, fn group ->
            %{public: Enum.map(group.public, name), members: Enum.map(group.members, name)}
          end)
    }
  end

  # a name is enough, unless the module has two functions of that name
  defp label(graph, named, {module, name, _} = id) do
    if named[{module, name}] > 1,
      do: "#{name}/#{Enum.join(graph.functions[id].arities, ",")}",
      else: name
  end

  defp co_change(_graph, _ids, _groups, [], _module), do: {:skip, "the module has no file"}

  defp co_change(graph, ids, groups, own, module) do
    path = main_file(graph, ids, own)

    with {:ok, history} <- History.read(path) do
      names = MapSet.new(ids, &elem(&1, 1))
      grouped = Enum.map(groups.groups, fn group -> Enum.map(group.members, &elem(&1, 1)) end)

      CoChange.analyze(history, module, names, grouped, &File.exists?/1)
    end
  end

  # the file with most of the module's functions
  defp main_file(graph, ids, own) do
    counts = Enum.frequencies_by(ids, &graph.functions[&1].path)
    Enum.max_by(Enum.sort(own), &Map.get(counts, &1, 0))
  end

  defp notes(root, index, own, outlines) do
    relative = &Path.relative_to(&1, root)

    [
      for path <- own, path in index.changed do
        "#{relative.(path)} changed since it was indexed, so its functions and calls " <>
          "are as they were then"
      end,
      for {path, :error} <- outlines do
        "#{relative.(path)} doesn't parse, so line ranges are only where functions start"
      end,
      for path <- own, path != List.first(Enum.sort(own)) do
        "the module is also defined in #{relative.(path)}"
      end
    ]
    |> Enum.concat()
  end
end
