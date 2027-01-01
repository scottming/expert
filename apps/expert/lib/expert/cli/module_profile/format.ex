defmodule Expert.CLI.ModuleProfile.Format do
  @moduledoc """
  Writes a report of `expert module` as text, which has to explain itself to a reader
  who has never seen it, or as JSON.
  """

  alias Expert.CLI.ModuleProfile.Report
  alias Expert.CLI.ProjectIndex.Session

  @schema_version 1
  @named_callers 2
  @listed_shared 12

  @spec text(Report.t(), Path.t(), Session.info()) :: String.t()
  def text(report, root, info) do
    short = shortener(report.module)

    lines =
      Session.note_lines(root, info) ++
        header(report, root) ++
        functions(report, short) ++
        dependencies(report, root, short) ++
        groups(report.groups) ++
        co_change(report.co_change, root)

    lines |> Enum.map(&[&1, ?\n]) |> IO.iodata_to_binary()
  end

  @spec not_found_text(String.t(), [String.t()], [String.t()]) :: String.t()
  def not_found_text(module, suggestions, notes) do
    close =
      if suggestions == [],
        do: [],
        else: ["close matches:" | Enum.map(suggestions, &("  " <> &1))]

    lines = notes ++ ["#{module}: not a module that the project defines"] ++ close

    Enum.map_join(lines, &(&1 <> "\n"))
  end

  # the project's own modules go without the namespace they share with the module
  defp shortener(module) do
    case String.split(module, ".", parts: 2) do
      [namespace, _] -> &String.replace_prefix(&1, namespace <> ".", "")
      [_] -> & &1
    end
  end

  defp header(report, root) do
    files =
      Enum.map_join(report.files, ", ", fn
        %{path: path, lines: {first, last}} -> "#{Path.relative_to(path, root)}:#{first}-#{last}"
        %{path: path} -> Path.relative_to(path, root)
      end)

    [namespace | rest] = String.split(report.module, ".")
    omitted = if rest == [], do: "", else: " Module names below omit \"#{namespace}.\"."

    generated =
      if report.generated == 0,
        do: "",
        else: " (and #{report.generated} that macros generate and nothing calls, not listed)"

    [
      "#{report.module}  #{files}",
      "#{length(report.functions)} public, #{report.private} private functions#{generated}.#{omitted}"
    ]
  end

  defp functions(%{functions: []}, _short), do: []

  defp functions(report, short) do
    unseen? =
      Enum.any?(report.functions, &match?(%{modules: [], templates: 0, tests: 0}, &1.callers))

    legend = [
      "",
      "PUBLIC FUNCTIONS: name/arities lines | called by | effects reached | private functions used",
      "  called by: production modules and scripts outside this one (named if 1 or 2); +N unconfirmed: " <>
        "more files that may call it (template text, or a call the index can't resolve)",
      "  effects: through resolved calls, also indirect. *: only by way of another module. " <>
        "dyn: also calls a module held in a variable. \"none seen\" is not proof of none."
    ]

    unseen =
      if unseen?,
        do: [
          "  \"no caller seen\" is not dead code: routes, behaviours, apply and templates can call it."
        ],
        else: []

    multi =
      if Enum.any?(report.functions, &List.keymember?(&1.reach.effects, "db", 0)),
        do: [
          "  db includes queries in Ecto.Multi.run callbacks, which run only with the transaction."
        ],
        else: []

    legend ++ multi ++ unseen ++ Enum.map(report.functions, &row(&1, short))
  end

  defp row(function, short) do
    {first, last} = function.lines
    lines = if first == last, do: "#{first}", else: "#{first}-#{last}"

    private =
      case function.reach.private do
        0 -> []
        count -> ["#{count} priv"]
      end

    Enum.join(
      [
        "#{function.name}/#{Enum.join(function.arities, ",")} #{lines}",
        called_by(function, short),
        if(function.generated?, do: "generated, body unseen", else: effects(function.reach))
      ] ++ private,
      " | "
    )
  end

  defp called_by(%{callers: callers, callback?: callback?}, short) do
    production =
      case callers.modules do
        [] -> nil
        modules when length(modules) <= @named_callers -> Enum.map_join(modules, ", ", short)
        modules -> "#{length(modules)} modules"
      end

    unconfirmed = if callers.templates > 0, do: "+#{callers.templates} unconfirmed"
    callback = if callback?, do: " (callback)", else: ""

    case Enum.reject([production, unconfirmed], &is_nil/1) do
      [] -> without_production_callers(callers) <> callback
      seen -> Enum.join(seen, " ")
    end
  end

  defp without_production_callers(%{inside?: true, tests: 0}), do: "only this module"
  defp without_production_callers(%{inside?: true}), do: "only this module and tests"
  defp without_production_callers(%{tests: 0}), do: "no caller seen"
  defp without_production_callers(%{}), do: "only tests"

  defp effects(%{effects: effects, dynamic?: dynamic?}) do
    seen =
      Enum.map(effects, fn
        {kind, :here} -> kind
        {kind, :elsewhere} -> kind <> "*"
      end)

    seen = if seen == [], do: ["none seen"], else: seen
    Enum.join(seen ++ if(dynamic?, do: ["dyn"], else: []), " ")
  end

  defp dependencies(report, root, short) do
    depends =
      case report.depends_on do
        [] -> "none seen"
        modules -> Enum.map_join(modules, ", ", short)
      end

    named =
      case report.named_in do
        [] ->
          []

        paths ->
          [
            "NAMED BUT NOT CALLED IN: " <>
              Enum.map_join(paths, ", ", &Path.relative_to(&1, root))
          ]
      end

    ["", "DEPENDS ON (project modules it calls or names): " <> depends] ++ named
  end

  defp groups(groups) do
    title =
      "GROUPS: public functions tied by calls within this module, after setting aside " <>
        "helpers that #{groups.shared_from}+ public functions reach"

    found =
      cond do
        groups.one_group ->
          ["  no clear seam: #{groups.one_group} public functions are tied into one group"]

        groups.groups == [] ->
          ["  no groups: no two public functions are tied"]

        true ->
          listed =
            groups.groups
            |> Enum.with_index(1)
            |> Enum.map(fn {group, number} ->
              "  G#{number} (#{length(group.public)}): #{Enum.join(group.public, ", ")}"
            end)

          listed ++ ["  in no group: #{groups.ungrouped} public functions"]
      end

    shared =
      case Enum.split(groups.shared, @listed_shared) do
        {[], _} ->
          []

        {listed, rest} ->
          more = if rest == [], do: "", else: " and #{length(rest)} more"
          names = Enum.map_join(listed, ", ", fn {name, count} -> "#{name} (#{count})" end)

          ["  set aside (public functions reaching each): " <> names <> more]
      end

    ["", title] ++ found ++ shared
  end

  defp co_change({:skip, reason}, _root), do: ["", "CO-CHANGE: skipped, #{reason}"]

  defp co_change({:ok, history}, root) do
    latest = if history.capped?, do: "the latest ", else: ""

    ignored =
      if history.sweeping == 0,
        do: "",
        else: ", #{history.sweeping} ignored for changing over #{history.sweeping_files} files"

    uncommitted = if history.uncommitted?, do: "; uncommitted changes not counted", else: ""

    title =
      "CO-CHANGE (git): #{latest}#{history.commits} commits changed this file#{ignored}#{uncommitted}"

    files =
      case history.files do
        [] ->
          []

        files ->
          ["  files changed in the same commits, out of #{history.files_of}:"] ++
            Enum.map(files, fn {path, count} -> "    #{count} #{Path.relative_to(path, root)}" end)
      end

    ["", title] ++ files ++ function_changes(history)
  end

  defp function_changes(history) do
    %{creation: creation, bulk: bulk, unparsed: unparsed} = history.not_counted

    excluded =
      [
        creation > 0 && "the one creating the file",
        bulk > 0 && "#{bulk} changing over #{history.sweeping_functions} functions",
        unparsed > 0 && "#{unparsed} with a version that doesn't parse"
      ]
      |> Enum.filter(& &1)

    excluded = if excluded == [], do: "", else: " (not counted: #{Enum.join(excluded, ", ")})"

    title = "  functions: commits that changed a current one: #{history.functions_of}#{excluded}"

    pairs =
      case history.pairs do
        [] ->
          [
            "    no two changed together more than once in those #{history.functions_of}" <>
              left_out(history)
          ]

        pairs ->
          [
            "    changed together, in N commits (first changed in, second changed in):",
            "    " <>
              Enum.map_join(pairs, "; ", fn {left, right, both, in_left, in_right} ->
                "#{left} + #{right} #{both} (#{in_left}, #{in_right})"
              end)
          ]
      end

    [title] ++ pairs ++ group_changes(history)
  end

  # the commits that aren't counted may well have changed some together
  defp left_out(%{sweeping: 0, not_counted: %{bulk: 0, unparsed: 0}}), do: ""

  defp left_out(%{sweeping: sweeping, not_counted: %{bulk: bulk, unparsed: unparsed}}),
    do: "; the #{sweeping + bulk + unparsed} commits left out may have"

  defp group_changes(%{groups: []}), do: []

  defp group_changes(history) do
    each =
      history.groups
      |> Enum.with_index(1)
      |> Enum.map_join("; ", fn {group, number} ->
        "G#{number} #{group.commits} (#{group.several})"
      end)

    together = Enum.filter(history.between_groups, &(&1.both > 0))

    between =
      cond do
        history.between_groups == [] ->
          []

        together == [] ->
          ["    no commit changed functions of two groups"]

        true ->
          [
            "    two groups in one commit, of the commits touching either (other pairs: 0): " <>
              Enum.map_join(together, "; ", fn %{groups: {i, j}, both: both, either: either} ->
                "G#{i}&G#{j} #{both}/#{either}"
              end)
          ]
      end

    [
      "    commits touching each group, its private helpers included (2+ of its functions): " <>
        each
    ] ++
      between
  end

  @spec json(Report.t(), Path.t(), Session.info()) :: String.t()
  def json(report, root, info) do
    relative = &Path.relative_to(&1, root)

    Jason.encode!(%{
      schema_version: @schema_version,
      project: root,
      module: report.module,
      found: true,
      files:
        Enum.map(report.files, &%{path: relative.(&1.path), lines: &1.lines && range(&1.lines)}),
      functions: Enum.map(report.functions, &function_json(&1, relative)),
      private_functions: report.private,
      generated_functions: report.generated,
      depends_on: report.depends_on,
      named_in: Enum.map(report.named_in, relative),
      groups: groups_json(report.groups),
      co_change: co_change_json(report.co_change, relative),
      index: Session.json(root, info)
    })
  end

  @spec not_found_json(String.t(), [String.t()], Path.t(), Session.info()) :: String.t()
  def not_found_json(module, suggestions, root, info) do
    Jason.encode!(%{
      schema_version: @schema_version,
      project: root,
      module: module,
      found: false,
      suggestions: suggestions,
      index: Session.json(root, info)
    })
  end

  defp range({first, last}), do: [first, last]

  defp function_json(function, relative) do
    %{
      name: function.name,
      arities: function.arities,
      path: relative.(function.path),
      lines: range(function.lines),
      callback: function.callback?,
      generated: function.generated?,
      callers: %{
        modules: function.callers.modules,
        test_modules: function.callers.tests,
        this_module: function.callers.inside?,
        templates_unconfirmed: function.callers.templates
      },
      effects:
        Enum.map(function.reach.effects, fn {kind, level} -> %{kind: kind, reached: level} end),
      dynamic_calls: function.reach.dynamic?,
      private_functions: function.reach.private
    }
  end

  defp groups_json(groups) do
    %{
      shared_from: groups.shared_from,
      shared: Enum.map(groups.shared, fn {name, count} -> %{name: name, reached_by: count} end),
      groups: Enum.map(groups.groups, & &1.public),
      ungrouped: groups.ungrouped,
      one_group: groups.one_group
    }
  end

  defp co_change_json({:skip, reason}, _relative), do: %{skipped: reason}

  defp co_change_json({:ok, history}, relative) do
    %{
      history
      | files:
          Enum.map(history.files, fn {path, count} -> %{path: relative.(path), commits: count} end),
        pairs:
          Enum.map(history.pairs, fn {left, right, both, in_left, in_right} ->
            %{functions: [left, right], both: both, each: [in_left, in_right]}
          end),
        between_groups:
          Enum.map(history.between_groups, fn %{groups: {i, j}} = pair ->
            %{pair | groups: [i, j]}
          end)
    }
  end
end
