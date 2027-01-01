defmodule Expert.CLI.Refs.Format do
  @moduledoc """
  Writes an answer of `expert refs` as text or as JSON.

  `index` says how far the index the answer comes from can be trusted.
  """

  alias Expert.CLI.Refs.Answer
  alias Expert.CLI.Refs.Query

  @schema_version 1
  @listed_changes 5
  @json_changes 20
  @line_limit 200

  @type index :: %{
          state: :fresh | :refreshed | :stale | :unknown,
          build: :ok | :failed | :unknown,
          changed: [Path.t()],
          notes: [String.t()]
        }

  @spec text(Answer.t(), Path.t(), index()) :: String.t()
  def text(%Answer{} = answer, root, index) do
    lines =
      notes(answer, root, index) ++
        if(answer.found? or answer.references != [] or answer.possible != [],
          do: found(answer, root),
          else: not_found(answer)
        )

    lines |> Enum.map(&[&1, ?\n]) |> IO.iodata_to_binary()
  end

  @spec json(Answer.t(), Path.t(), index()) :: String.t()
  def json(%Answer{} = answer, root, index) do
    %{query: query} = answer

    Jason.encode!(%{
      schema_version: @schema_version,
      query: %{
        input: query.input,
        module: query.module_name,
        function: query.function,
        arity: query.arity
      },
      project: root,
      found: answer.found?,
      standard_library: answer.stdlib?,
      definitions: Enum.map(sorted(answer.definitions), &relative(&1, root)),
      references: sites(answer.references, root),
      possible: sites(answer.possible, root),
      other_arities: answer.other_arities,
      suggestions: answer.suggestions,
      index: %{
        state: index.state,
        build: index.build,
        changed_files: length(index.changed),
        changed: index.changed |> Enum.take(@json_changes) |> Enum.map(&relative_path(&1, root)),
        notes: index.notes ++ caveats(answer)
      }
    })
  end

  @doc "What keeps the answer from being complete, one line each."
  def notes(%Answer{} = answer, root, index) do
    changed =
      case index.changed do
        [] ->
          []

        changed ->
          {listed, rest} = Enum.split(changed, @listed_changes)
          more = if rest == [], do: "", else: " and #{length(rest)} more"

          [
            "note: #{count(length(changed), "file")} changed since the index was built and " <>
              "#{if length(changed) == 1, do: "is", else: "are"} not covered: " <>
              Enum.map_join(listed, ", ", &relative_path(&1, root)) <> more
          ]
      end

    Enum.map(index.notes ++ caveats(answer), &("note: " <> &1)) ++ changed
  end

  defp caveats(%Answer{unrecorded: nil}), do: []

  defp caveats(%Answer{unrecorded: :unqualified, query: query}) do
    [
      "calls of `#{query.function}` written without its module are not indexed, " <>
        "so references may be missing"
    ]
  end

  defp caveats(%Answer{unrecorded: :erlang}),
    do: ["calls of Erlang modules are not indexed, only the text of the files was searched"]

  defp caveats(%Answer{unrecorded: :use}),
    do: ["`use` is not indexed as a call of __using__, only the text of the files was searched"]

  defp found(%Answer{} = answer, root) do
    %{query: query, references: references} = answer
    files = references |> Enum.uniq_by(& &1.path) |> length()

    scope = if query.arity, do: "", else: " (all arities)"

    dependencies = Enum.count(references, &dependency?(relative_path(&1.path, root)))

    counted =
      cond do
        references != [] -> "#{count(length(references), "reference")} in #{count(files, "file")}"
        answer.unrecorded in [:erlang, :use] -> "references are not indexed"
        true -> "0 references"
      end

    header =
      "#{Query.name(query)}#{scope}: #{counted}" <>
        if(dependencies == 0, do: "", else: ", #{dependencies} in dependencies")

    [header] ++
      defined(answer, root) ++
      arities(answer) ++
      group(references, root, &reference_line(&1, query)) ++
      possible(answer, root) ++
      suggestions(answer)
  end

  defp not_found(%Answer{} = answer) do
    ["#{Query.name(answer.query)}: not found in the project or its dependencies"] ++
      suggestions(answer)
  end

  defp suggestions(%Answer{suggestions: []}), do: []

  defp suggestions(%Answer{suggestions: suggestions}),
    do: ["close matches:"] ++ Enum.map(suggestions, &("  " <> &1))

  defp defined(%Answer{definitions: [], stdlib?: true}, _root),
    do: ["defined in the Elixir or Erlang standard library"]

  defp defined(%Answer{definitions: []}, _root), do: ["no definition found"]

  defp defined(%Answer{definitions: definitions}, root) do
    places =
      definitions
      |> sorted()
      |> Enum.group_by(&{&1.path, &1.kind, Map.get(&1, :stale, false)})
      |> Enum.sort()
      |> Enum.map_join("; ", fn {{path, kind, stale?}, definitions} ->
        lines = definitions |> Enum.map(& &1.line) |> Enum.uniq() |> Enum.join(", ")
        kind = if kind == "def", do: "", else: " (#{kind})"
        stale = if stale?, do: " (changed since indexed)", else: ""

        "#{relative_path(path, root)}:#{lines}#{kind}#{stale}"
      end)

    ["defined at " <> places]
  end

  defp arities(%Answer{query: query} = answer) do
    shared =
      case answer.shared_arities do
        [_, _ | _] = arities ->
          names = Enum.map(arities, &"#{query.function}/#{&1}")
          {init, [last]} = Enum.split(names, -1)

          ["#{Enum.join(init, ", ")} and #{last} are one definition (default arguments)"]

        _ ->
          []
      end

    other =
      case answer.other_arities do
        [] ->
          []

        arities ->
          listed =
            Enum.map_join(arities, ", ", &"#{query.function}/#{&1.arity} (#{&1.references})")

          ["other arities with references: " <> listed]
      end

    shared ++ other
  end

  defp possible(%Answer{possible: []}, _root), do: []

  defp possible(%Answer{possible: possible}, root) do
    ["", "possible, not confirmed: #{length(possible)}"] ++
      tl(group(possible, root, &possible_line/1))
  end

  # a blank line, then each file followed by its lines
  defp group([], _root, _line), do: []

  defp group(sites, root, line) do
    [""] ++
      (sites
       |> project_first(root)
       |> Enum.chunk_by(& &1.path)
       |> Enum.flat_map(fn [%{path: path} | _] = sites ->
         relative = relative_path(path, root)
         marker = if test?(relative), do: " (test)", else: ""

         [relative <> marker | Enum.map(sites, line)]
       end))
  end

  defp reference_line(reference, %Query{} = query) do
    parts = [
      Integer.to_string(reference.line),
      if(is_nil(query.arity), do: "/#{reference.arity}"),
      if(reference.kind == :import, do: "[import]"),
      reference.caller,
      shorten(reference.text)
    ]

    "  " <> (parts |> Enum.reject(&is_nil/1) |> Enum.join("  "))
  end

  defp possible_line(possible) do
    reason =
      case possible do
        %{reason: :unresolved} -> "unresolved"
        %{context: nil} -> "text"
        %{context: :component} -> "text, component tag"
        %{context: :use} -> "text, use"
        %{context: context} -> "text, #{context}"
      end

    "  #{possible.line}  (#{reason}) #{shorten(possible.text)}"
  end

  defp shorten(text) do
    if String.length(text) > @line_limit,
      do: String.slice(text, 0, @line_limit) <> "…",
      else: text
  end

  defp sites(sites, root) do
    for site <- project_first(sites, root) do
      site = relative(site, root)
      Map.merge(site, %{test: test?(site.path), dependency: dependency?(site.path)})
    end
  end

  defp relative(%{path: path} = site, root), do: %{site | path: relative_path(path, root)}

  defp relative_path(path, root), do: Path.relative_to(path, root)

  defp test?(relative_path), do: relative_path =~ ~r{(\A|/)test/}

  defp dependency?(relative_path), do: String.starts_with?(relative_path, "deps/")

  defp sorted(sites), do: Enum.sort_by(sites, &{&1.path, &1.line, &1.column})

  defp project_first(sites, root) do
    Enum.sort_by(sites, &{dependency?(relative_path(&1.path, root)), &1.path, &1.line, &1.column})
  end

  defp count(1, noun), do: "1 #{noun}"
  defp count(count, noun), do: "#{count} #{noun}s"
end
