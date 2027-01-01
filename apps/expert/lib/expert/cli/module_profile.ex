defmodule Expert.CLI.ModuleProfile do
  @moduledoc """
  The `expert module` command: what one needs to know about a whole module to review
  its design.
  """

  alias Expert.CLI.ModuleProfile.Format
  alias Expert.CLI.ModuleProfile.Report
  alias Expert.CLI.ProjectIndex
  alias Expert.CLI.ProjectIndex.Session
  alias Forge.Project

  @command "module"
  @found 0
  @not_found 1
  @error 2

  @usage "usage: expert module Mod [--json] [--no-refresh] [--project PATH]"

  @help """
  Summarizes one module of a project, from Expert's index and git.

  #{@usage}

    expert module MyApp.Users

  Options:

    --json          Print one JSON object instead of text
    --no-refresh    Answer from the existing index at once, even if files changed
    --project PATH  The project to search (default: the current directory)
    -h, --help      Show this help

  It lists each public function with its lines, who calls it, and the side effects it
  reaches; the project modules the module depends on; the groups of public functions
  tied by calls inside the module; and what git says changes together.

  When files changed since they were indexed, or there is no index yet, the project
  is compiled and indexed first, as an editor would.

  Never seen: apply/3 with runtime values, calls on a module held in a variable or
  module attribute, and calls that macros generate. Routes and behaviours call
  functions without a call in the source.

  Exit status: 0 the project defines the module, 1 it doesn't, 2 usage error or no
  usable index.
  """

  @spec run([String.t()]) :: non_neg_integer()
  def run(args) do
    case parse(args) do
      :help ->
        IO.write(@help)
        @found

      {:ok, module, opts} ->
        answer(module, opts)

      {:error, message} ->
        fail("#{message}\n#{@usage}\nRun `expert module --help` for more.")
    end
  rescue
    exception ->
      fail("expert module failed: " <> Exception.format(:error, exception, __STACKTRACE__))
  after
    _ = Session.close(@command)
  end

  defp parse(args) do
    {opts, positional, invalid} =
      OptionParser.parse(args,
        strict: [help: :boolean, json: :boolean, no_refresh: :boolean, project: :string],
        aliases: [h: :help]
      )

    case {opts[:help], invalid, positional} do
      {true, _, _} ->
        :help

      {_, [{option, _} | _], _} ->
        {:error, "unknown or incomplete option #{option}"}

      {_, [], [input]} ->
        with {:ok, module} <- module_name(input), do: {:ok, module, opts}

      _ ->
        {:error, "expert module takes one module, for example: expert module MyApp.Users"}
    end
  end

  defp module_name(input) do
    with {:ok, {:__aliases__, _, segments}} <- Code.string_to_quoted(input),
         true <- Enum.all?(segments, &is_atom/1) do
      {:ok, segments |> Enum.join(".") |> String.replace_prefix("Elixir.", "")}
    else
      _ ->
        {:error,
         "#{inspect(input)} does not name an Elixir module, " <>
           "for example: expert module MyApp.Users"}
    end
  end

  defp answer(module, opts) do
    case Session.open(@command, opts) do
      {:ok, index, status} -> report(module, index, status, opts)
      {:error, message} -> fail(message)
    end
  end

  defp report(module, %ProjectIndex{} = index, status, opts) do
    root = Project.root_path(index.project)
    entries = read(index, module)

    if Report.defines?(entries, module) do
      found(module, entries, index, status, opts)
    else
      not_found(module, entries, root, Session.info(root, index, status, []), opts)
    end
  end

  defp found(module, entries, index, status, opts) do
    root = Project.root_path(index.project)
    report = Report.build(entries, index, root, module)
    info = Session.info(root, index, status, report.out_of_sync)
    info = %{info | notes: info.notes ++ report.notes}

    if opts[:json] do
      Enum.each(Session.note_lines(root, info), &Session.progress/1)
      IO.puts(Format.json(report, root, info))
    else
      IO.write(Format.text(report, root, info))
    end

    @found
  end

  defp not_found(module, entries, root, info, opts) do
    suggestions = Report.suggestions(entries, module)
    notes = Session.note_lines(root, info)

    if opts[:json] do
      Enum.each(notes, &Session.progress/1)
      IO.puts(Format.not_found_json(module, suggestions, root, info))
    else
      IO.write(Format.not_found_text(module, suggestions, notes))
    end

    @not_found
  end

  defp read(%ProjectIndex{} = index, module) do
    case Session.read(index, &Report.entries(&1, index.files, module)) do
      {:ok, entries} -> entries
      {:error, reason} -> raise "could not read the index: #{inspect(reason)}"
    end
  end

  defp fail(message) do
    IO.puts(:stderr, message)
    @error
  end
end
