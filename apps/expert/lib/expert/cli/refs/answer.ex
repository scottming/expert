defmodule Expert.CLI.Refs.Answer do
  @moduledoc """
  What `expert refs` found out about one function.
  """

  alias Expert.CLI.Refs.Query
  alias Expert.CLI.Refs.TextCheck
  alias Expert.Search.Indexer.Extractors.FunctionReference
  alias Expert.Search.Store
  alias Forge.Document.Position
  alias Forge.Project
  alias Forge.Search.Indexer.Entry

  defmodule StoreError do
    defexception [:reason]

    @impl Exception
    def message(%__MODULE__{reason: reason}), do: "could not read the index: #{inspect(reason)}"
  end

  # the standard library modules that the command's own VM may not have
  @unbundled_namespaces ~w(Mix ExUnit IEx EEx Logger)
  @standard_apps [:elixir, :stdlib, :kernel, :logger, :eex, :iex]

  @function_definitions [
    {:function, :public},
    {:function, :private},
    {:function, :delegate},
    {:macro, :public},
    {:macro, :private}
  ]
  @reference_kinds %{{:function, :usage} => :call, {:function, :import} => :import}
  @max_suggestions 5

  defstruct [
    :query,
    found?: false,
    stdlib?: false,
    # why calls of the function are missing from the index, if they are
    unrecorded: nil,
    definitions: [],
    references: [],
    possible: [],
    other_arities: [],
    shared_arities: [],
    suggestions: []
  ]

  @type definition :: %{
          path: Path.t(),
          line: pos_integer(),
          column: pos_integer(),
          arity: arity(),
          kind: String.t()
        }

  @type reference_site :: %{
          path: Path.t(),
          line: pos_integer(),
          column: pos_integer(),
          arity: arity(),
          kind: :call | :import,
          caller: String.t() | nil,
          text: String.t()
        }

  @type possible :: %{
          path: Path.t(),
          line: pos_integer(),
          column: pos_integer(),
          text: String.t(),
          reason: :unresolved | :text,
          context: :comment | :doc | :component | :unqualified | nil
        }

  @type t :: %__MODULE__{
          query: Query.t(),
          found?: boolean(),
          stdlib?: boolean(),
          unrecorded: nil | :unqualified | :erlang | :use,
          definitions: [definition()],
          references: [reference_site()],
          possible: [possible()],
          other_arities: [%{arity: arity(), references: pos_integer()}],
          shared_arities: [arity()],
          suggestions: [String.t()]
        }

  @doc """
  Answers `query` from the project's index and the text of its files.

  ## Options

    * `:files` - the project's own source and template files
    * `:changed` - the files that changed since they were indexed, whose index entries
      are left out

  Also returns the files whose index entries no longer match their text.
  """
  @spec build(Project.t(), Query.t(), keyword()) :: {t(), [Path.t()]}
  def build(%Project{} = project, %Query{} = query, opts) do
    files = Keyword.fetch!(opts, :files)
    changed = MapSet.new(Keyword.get(opts, :changed, []))

    prefix = Query.prefix(query)
    entries = function_entries(project, prefix, :_)
    lines = read_lines(files ++ Enum.map(entries, & &1.path))

    out_of_sync =
      entries
      |> Enum.reject(&(MapSet.member?(changed, &1.path) or matches_text?(&1, lines, query)))
      |> Enum.map(& &1.path)
      |> Enum.uniq()
      |> Enum.sort()

    ignored = MapSet.union(changed, MapSet.new(out_of_sync))
    definitions = definitions(entries, prefix, ignored)

    references =
      entries
      |> Enum.reject(&MapSet.member?(ignored, &1.path))
      |> references(prefix, lines)

    {wanted, others} = Enum.split_with(references, &wanted_arity?(query, &1.arity))
    wanted_definitions = Enum.filter(definitions, &wanted_arity?(query, &1.arity))
    modules = stored_modules(project)
    stdlib? = standard_library?(query)
    found? = wanted_definitions != [] or stdlib? or compiled?(modules, query)

    answer = %__MODULE__{
      query: query,
      found?: found?,
      stdlib?: stdlib?,
      unrecorded: unrecorded(query),
      definitions: wanted_definitions,
      references: wanted,
      other_arities: count_arities(others),
      shared_arities: shared_arities(query, definitions),
      possible:
        project
        |> possible(
          query,
          files,
          lines,
          ignored,
          modules,
          arities(query, definitions, references)
        )
        |> Enum.sort_by(&{&1.path, &1.line}),
      suggestions: if(found?, do: [], else: suggestions(project, query, definitions))
    }

    {answer, out_of_sync}
  end

  defp function_entries(project, prefix, subtype) do
    project
    |> Store.prefix(prefix, type: :_, subtype: subtype)
    |> fetch!()
    |> Enum.filter(
      &(match?({kind, _} when kind in [:function, :macro], &1.type) and arity(&1, prefix))
    )
  end

  defp fetch!({:ok, entries}), do: entries
  defp fetch!({:error, reason}), do: raise(StoreError, reason: reason)
  defp fetch!(other), do: raise(StoreError, reason: other)

  defp arity(%Entry{subject: subject}, prefix) do
    case Integer.parse(String.replace_prefix(subject, prefix, "")) do
      {arity, ""} -> arity
      _ -> nil
    end
  end

  defp wanted_arity?(%Query{arity: nil}, _arity), do: true
  defp wanted_arity?(%Query{arity: wanted}, arity), do: wanted == arity

  defp read_lines(paths) do
    paths
    |> Enum.uniq()
    |> Map.new(fn path ->
      case File.read(path) do
        {:ok, content} -> {path, content |> String.split("\n") |> List.to_tuple()}
        {:error, _} -> {path, nil}
      end
    end)
  end

  defp line(lines, path, number) do
    case Map.get(lines, path) do
      file when is_tuple(file) and number <= tuple_size(file) -> elem(file, number - 1)
      _ -> nil
    end
  end

  # An index made from another text, such as an editor's unsaved one, has calls where
  # the file has none. Definitions can be generated by macros, so only references tell.
  defp matches_text?(%Entry{subtype: :reference, type: type} = entry, lines, %Query{} = query)
       when is_map_key(@reference_kinds, type) do
    case query.function do
      # the text has `~p` and `use` for these
      "sigil_" <> _ ->
        true

      "__" <> _ ->
        true

      function ->
        Enum.any?(
          entry.range.start.line..entry.range.end.line,
          &mentions?(lines, entry.path, &1, function)
        )
    end
  end

  defp matches_text?(_entry, _lines, _query), do: true

  defp mentions?(lines, path, number, function) do
    case line(lines, path, number) do
      nil -> false
      text -> String.contains?(text, function)
    end
  end

  defp definitions(entries, prefix, ignored) do
    entries
    |> Enum.filter(&(&1.subtype == :definition and &1.type in @function_definitions))
    |> Enum.map(fn %Entry{} = entry ->
      %{
        path: entry.path,
        line: entry.range.start.line,
        column: entry.range.start.character,
        arity: arity(entry, prefix),
        kind: kind_name(entry.type),
        stale: MapSet.member?(ignored, entry.path)
      }
    end)
    |> Enum.uniq_by(&{&1.path, &1.line, &1.arity})
  end

  defp kind_name({:function, :public}), do: "def"
  defp kind_name({:function, :private}), do: "defp"
  defp kind_name({:function, :delegate}), do: "defdelegate"
  defp kind_name({:macro, :public}), do: "defmacro"
  defp kind_name({:macro, :private}), do: "defmacrop"

  defp references(entries, prefix, lines) do
    entries
    |> Enum.filter(&(&1.subtype == :reference and is_map_key(@reference_kinds, &1.type)))
    |> Enum.map(fn %Entry{} = entry ->
      number = entry.range.start.line

      %{
        path: entry.path,
        line: number,
        column: entry.range.start.character,
        arity: arity(entry, prefix),
        kind: Map.fetch!(@reference_kinds, entry.type),
        caller: caller(entry),
        text: String.trim(line(lines, entry.path, number) || "")
      }
    end)
    |> Enum.uniq_by(&{&1.path, &1.line, &1.column, &1.arity})
  end

  # calls outside any function have the file as their caller
  defp caller(%Entry{caller: caller, path: path}) when caller == path, do: nil
  defp caller(%Entry{caller: caller}), do: caller

  defp count_arities(references) do
    references
    |> Enum.frequencies_by(& &1.arity)
    |> Enum.sort()
    |> Enum.map(fn {arity, count} -> %{arity: arity, references: count} end)
  end

  # the arities that a definition of the asked one also defines, through default arguments
  defp shared_arities(%Query{arity: nil}, _definitions), do: []

  defp shared_arities(%Query{arity: arity}, definitions) do
    places =
      for %{arity: ^arity} = d <- definitions, into: MapSet.new(), do: {d.path, d.line, d.column}

    definitions
    |> Enum.filter(&MapSet.member?(places, {&1.path, &1.line, &1.column}))
    |> Enum.map(& &1.arity)
    |> Enum.uniq()
    |> Enum.sort()
    |> case do
      [_, _ | _] = arities -> arities
      _ -> []
    end
  end

  # the arities to look for calls of that the index couldn't resolve
  defp arities(%Query{arity: nil}, definitions, references),
    do: Enum.uniq(Enum.map(definitions ++ references, & &1.arity))

  defp arities(%Query{arity: arity}, _definitions, _references), do: [arity]

  # What the index couldn't resolve to a module, then what only the text shows
  defp possible(project, query, files, lines, ignored, modules, arities) do
    unresolved =
      unresolved(project, query, lines, ignored, modules) ++
        unresolved_unqualified(project, query, lines, ignored, arities)

    text = text_matches(project, query, files, lines, ignored)

    unresolved ++ text
  end

  # An unqualified call that no import explains is taken to call its own module. When
  # that module has no such function, some macro imported it: in a `~H` template, say,
  # whose imports the compiler traces without columns.
  defp unresolved_unqualified(project, query, lines, ignored, arities) do
    for arity <- arities,
        name = "#{query.function}/#{arity}",
        %Entry{type: {:function, :usage}} = entry <-
          fetch!(Store.exact(project, {:name, name}, type: :_, subtype: :reference)),
        module = String.replace_suffix(entry.subject, "." <> name, ""),
        module != query.module_name,
        module == caller_module(entry.caller),
        not MapSet.member?(ignored, entry.path),
        Project.owns_path?(project, entry.path),
        not defined?(project, entry.subject),
        uniq: true do
      possible_entry(entry, lines)
    end
  end

  defp caller_module(nil), do: nil
  defp caller_module(caller), do: String.replace(caller, ~r/\.[^.]+\/\d+\z/, "")

  defp defined?(project, subject),
    do: fetch!(Store.exact(project, subject, type: :_, subtype: :definition)) != []

  defp possible_entry(%Entry{} = entry, lines) do
    number = entry.range.start.line
    text = line(lines, entry.path, number) || read_line(entry.path, number)

    %{
      path: entry.path,
      line: number,
      column: entry.range.start.character,
      reason: :unresolved,
      context: nil,
      text: String.trim(text || "")
    }
  end

  defp unresolved(project, query, lines, ignored, modules) do
    for name <- Query.short_names(query),
        not module_exists?(project, modules, name),
        prefix = "#{name}.#{query.function}/",
        %Entry{subtype: :reference} = entry <- function_entries(project, prefix, :reference),
        wanted_arity?(query, arity(entry, prefix)),
        not MapSet.member?(ignored, entry.path),
        Project.owns_path?(project, entry.path),
        uniq: true do
      possible_entry(entry, lines)
    end
  end

  defp read_line(path, number), do: line(read_lines([path]), path, number)

  # the modules of the project and its dependencies that the indexer has seen compiled
  defp stored_modules(project) do
    case Store.modules(project) do
      rows when is_list(rows) ->
        Map.new(rows, fn {_path, module, _application, exports} -> {module, exports} end)

      {:error, reason} ->
        raise StoreError, reason: reason
    end
  end

  # a function can be generated by a macro, with no definition in the source
  defp compiled?(modules, %Query{} = query) do
    case Map.fetch(modules, Atom.to_string(query.module)) do
      {:ok, %{functions: functions, macros: macros}} ->
        Enum.any?(functions ++ macros, fn {name, arity} ->
          name == query.function and wanted_arity?(query, arity)
        end)

      :error ->
        false
    end
  end

  defp unrecorded(%Query{module_name: ":" <> _}), do: :erlang
  defp unrecorded(%Query{function: "__using__"}), do: :use

  defp unrecorded(%Query{function: function}) do
    if FunctionReference.excluded?(String.to_atom(function)), do: :unqualified
  end

  defp module_exists?(project, modules, name) do
    [namespace | _] = String.split(name, ".")

    namespace in @unbundled_namespaces or
      Code.ensure_loaded?(Module.concat([name])) or
      Map.has_key?(modules, "Elixir." <> name) or
      fetch!(Store.exact(project, name, type: :module, subtype: :definition)) != []
  end

  defp text_matches(project, query, files, lines, ignored) do
    matches =
      Enum.flat_map(files, fn path ->
        case Map.get(lines, path) do
          nil -> []
          file -> TextCheck.find(path, content(file), query)
        end
      end)

    covered = covered(project, query, matches, ignored)
    shadowing = shadowing_files(project, query, matches, lines)

    matches
    |> Enum.reject(
      &(covered?(covered, &1) or
          (&1.context == :component and MapSet.member?(shadowing, &1.path)))
    )
    |> Enum.group_by(& &1.path)
    |> Enum.flat_map(fn {path, matches} ->
      TextCheck.classify(matches, content(Map.fetch!(lines, path)))
    end)
    |> Enum.map(&Map.put(&1, :reason, :text))
  end

  defp content(lines), do: lines |> Tuple.to_list() |> Enum.join("\n")

  # A file with its own function of that name, other than the asked one, means its
  # own by `<.name>`
  defp shadowing_files(project, query, matches, lines) do
    defining =
      for %{subtype: :definition, path: path} <-
            function_entries(project, Query.prefix(query), :definition),
          into: MapSet.new(),
          do: path

    own = Regex.compile!("^\\s*defp?\\s+#{Regex.escape(query.function)}(?![\\w?!])", "um")

    for %{context: :component, path: path} <- matches,
        not MapSet.member?(defining, path),
        file = Map.get(lines, path),
        file |> Tuple.to_list() |> Enum.any?(&Regex.match?(own, &1)),
        into: MapSet.new(),
        do: path
  end

  # the ranges of the calls of that name the index has, whichever module they call
  defp covered(_project, _query, [], _ignored), do: %{}

  defp covered(project, query, matches, ignored) do
    paths =
      matches |> Enum.map(& &1.path) |> Enum.uniq() |> Enum.reject(&MapSet.member?(ignored, &1))

    name = "." <> query.function

    project
    |> Store.all(paths: paths, subtype: :reference)
    |> fetch!()
    |> Enum.filter(fn %Entry{type: type, subject: subject} ->
      is_map_key(@reference_kinds, type) and
        subject |> String.replace(~r/\/\d+\z/, "") |> String.ends_with?(name)
    end)
    |> Enum.group_by(& &1.path, & &1.range)
  end

  defp covered?(covered, match) do
    position = {match.line, match.column}

    covered
    |> Map.get(match.path, [])
    |> Enum.any?(&(position >= point(&1.start) and position <= point(&1.end)))
  end

  defp point(%Position{line: line, character: character}), do: {line, character}

  # Erlang's applications are many, so any of them that this VM has will do
  defp standard_library?(%Query{module: module, module_name: ":" <> _} = query),
    do: exported?(module, query)

  defp standard_library?(%Query{module: module} = query),
    do: standard_module?(module) and exported?(module, query)

  defp standard_module?(module) do
    case :code.which(module) do
      :preloaded ->
        true

      path when is_list(path) ->
        Enum.any?(@standard_apps, fn app ->
          case :code.lib_dir(app) do
            {:error, _} -> false
            dir -> List.starts_with?(path, dir ++ ~c"/")
          end
        end)

      _ ->
        false
    end
  end

  defp exported?(module, %Query{} = query) do
    Code.ensure_loaded?(module) and
      Enum.any?(module.module_info(:exports), fn {name, arity} ->
        case Atom.to_string(name) do
          "MACRO-" <> macro -> macro == query.function and wanted_arity?(query, arity - 1)
          name -> name == query.function and wanted_arity?(query, arity)
        end
      end)
  end

  # Other arities, close names in the module, and modules with a name like it
  defp suggestions(project, query, definitions) do
    arities = Enum.map(definitions, &"#{query.module_name}.#{query.function}/#{&1.arity}")

    suggestions =
      arities ++ similar_in_module(project, query) ++ similar_modules(project, query)

    suggestions |> Enum.uniq() |> Enum.take(@max_suggestions)
  end

  defp similar_in_module(project, query) do
    project
    |> module_functions(query.module_name)
    |> Enum.flat_map(fn {function, arity} ->
      case difference(function, query.function) do
        nil -> []
        difference -> [{difference, function, arity}]
      end
    end)
    |> Enum.sort()
    |> Enum.map(fn {_difference, function, arity} ->
      "#{query.module_name}.#{function}/#{arity}"
    end)
  end

  # How many typos, swapped letters included, are between two names,
  # or `nil` when there are too many for one to be a misspelling of the other
  defp difference(name, other) do
    distance = distance(String.graphemes(name), String.graphemes(other))

    if distance <= max(1, div(String.length(other), 4)), do: distance
  end

  # Damerau-Levenshtein distance, row by row
  defp distance(from, to) do
    first_row = Enum.to_list(0..length(to))

    {_two_above, last_row, _letter} =
      Enum.reduce(from, {first_row, first_row, nil}, fn letter, {two_above, above, previous} ->
        row =
          to
          |> Enum.with_index(1)
          |> Enum.reduce([hd(above) + 1], fn {other, column}, [left | _] = row ->
            changed = if letter == other, do: 0, else: 1

            cost =
              Enum.min([
                left + 1,
                Enum.at(above, column) + 1,
                Enum.at(above, column - 1) + changed
              ])

            if column > 1 and letter == Enum.at(to, column - 2) and previous == other,
              do: [min(cost, Enum.at(two_above, column - 2) + 1) | row],
              else: [cost | row]
          end)
          |> Enum.reverse()

        {above, row, letter}
      end)

    List.last(last_row)
  end

  defp similar_modules(project, query) do
    last = query.module_name |> String.split(".") |> List.last()

    defined =
      project
      |> Store.all(type: :module, subtype: :definition)
      |> fetch!()
      |> Enum.map(&("Elixir." <> subject_name(&1.subject)))

    project
    |> stored_modules()
    |> Map.keys()
    |> Enum.concat(defined)
    |> Enum.uniq()
    |> Enum.map(fn
      "Elixir." <> name -> name
      name -> name
    end)
    |> Enum.reject(&(&1 == query.module_name))
    |> Enum.flat_map(fn name ->
      # a module is often asked for by the name an alias gives it
      if name |> String.split(".") |> List.last() == last do
        [{0, name}]
      else
        case difference(name, query.module_name) do
          nil -> []
          difference -> [{difference, name}]
        end
      end
    end)
    |> Enum.sort()
    |> Enum.take(@max_suggestions)
    |> Enum.flat_map(fn {_difference, name} ->
      for {function, arity} <- module_functions(project, name),
          function == query.function,
          do: "#{name}.#{function}/#{arity}"
    end)
  end

  defp subject_name(subject) when is_atom(subject), do: inspect(subject)
  defp subject_name(subject), do: subject

  defp module_functions(project, module_name) do
    prefix = module_name <> "."

    project
    |> Store.prefix(prefix, type: :_, subtype: :definition)
    |> fetch!()
    |> Enum.flat_map(fn %Entry{type: type, subject: subject} ->
      with true <- type in @function_definitions,
           rest = String.replace_prefix(subject, prefix, ""),
           [_, function, arity] <- Regex.run(~r/\A([^.]+)\/(\d+)\z/, rest) do
        [{function, String.to_integer(arity)}]
      else
        _ -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end
end
