defmodule Expert.Search.Indexer.Source.Reducer do
  @moduledoc """
  A module and struct that can reduce over elixir AST via Macro.prewalk/3

  The reducer keeps track of blocks and parent / child relationships so extractors don't have to concern themselves
  with the AST's overall structure, and can focus on extracting content from it.
  """

  alias Expert.Search.Indexer.Analyzer
  alias Expert.Search.Indexer.Extractors
  alias Expert.Search.Indexer.Metadata
  alias Expert.Search.Indexer.ModuleRegistry
  alias Forge.Ast.Analysis
  alias Forge.Ast.Analysis.Scope
  alias Forge.Document
  alias Forge.Document.Position
  alias Forge.Search.Indexer.Entry
  alias Forge.Search.Indexer.Source.Block

  defstruct [
    :analysis,
    :entries,
    :position,
    :blocks,
    :block_hierarchy,
    :project,
    :imported_calls,
    :alias_expansions,
    :alias_names,
    extractors: []
  ]

  @extractors [
    Extractors.Module,
    Extractors.FunctionSpec,
    Extractors.ModuleAttribute,
    Extractors.FunctionDefinition,
    Extractors.FunctionImport,
    Extractors.FunctionReference,
    Extractors.StructDefinition,
    Extractors.StructReference,
    Extractors.EctoSchema,
    Extractors.Heex
  ]

  def new(%Analysis{} = analysis, extractors \\ nil) do
    new_reducer(analysis, extractors, nil, %{})
  end

  def new(%Analysis{} = analysis, extractors, project) do
    new_reducer(analysis, extractors, project, built_traces(analysis, project))
  end

  # what was traced from editor text comes with the text
  def new(%Analysis{} = analysis, extractors, project, compiler_traces) do
    new_reducer(analysis, extractors, project, compiler_traces)
  end

  # a build's trace holds the positions of the file its module was compiled from
  def built_traces(%Analysis{} = analysis, project),
    do: built_traces(analysis, project, defined_modules(analysis))

  def built_traces(_analysis, nil, _modules), do: %{}

  def built_traces(%Analysis{} = analysis, project, modules) do
    for module <- modules,
        trace = ModuleRegistry.compiler_trace(project, module, analysis.document.path),
        into: %{},
        do: {module, trace}
  end

  # whether the traces hold the positions of the document's current text
  def current_traces?(compiler_traces, %Document{} = document),
    do: match?({_current, []}, split_by_text(compiler_traces, document))

  # a trace without a hash was made from the document itself
  defp split_by_text(compiler_traces, %Document{} = document) do
    hash = :erlang.md5(Document.to_string(document))

    Enum.split_with(compiler_traces, fn {_module, trace} ->
      Map.get(trace, :source_hash, hash) == hash
    end)
  end

  def defined_modules(%Analysis{} = analysis) do
    for %Scope{module: [_ | _] = segments} <- analysis.scopes,
        Enum.all?(segments, &is_atom/1),
        uniq: true,
        do: Module.concat(segments)
  end

  defp new_reducer(%Analysis{} = analysis, extractors, project, compiler_traces) do
    {current, stale} = split_by_text(compiler_traces, analysis.document)

    %__MODULE__{
      analysis: analysis,
      block_hierarchy: %{root: %{}},
      # Top-level calls belong to the source file.
      blocks: [%{Block.root() | caller: analysis.document.path}],
      entries: [],
      extractors: extractors || @extractors,
      imported_calls:
        Map.new(compiler_traces, fn {module, trace} -> {module, trace.imported_calls} end),
      alias_expansions: alias_expansions(current),
      alias_names: alias_names(stale),
      position: {0, 0},
      project: project
    }
  end

  # A position names one token of the file, whichever module the compiler was in.
  # Code that a macro compiles twice can expand the same token in two ways, and then
  # neither expansion is used.
  defp alias_expansions(compiler_traces) do
    for {_module, trace} <- compiler_traces,
        {line, column, as, target} <- trace.alias_expansions,
        reduce: %{} do
      expansions -> put_unambiguous(expansions, {line, column}, {as, target})
    end
  end

  # the positions of another text mean nothing here, but what a module meant by a
  # name is likely still true
  defp alias_names(compiler_traces) do
    Map.new(compiler_traces, fn {module, trace} ->
      names =
        for {_line, _column, as, target} <- trace.alias_expansions, reduce: %{} do
          names -> put_unambiguous(names, as, target)
        end

      {module, names}
    end)
  end

  defp put_unambiguous(map, key, value) do
    Map.update(map, key, value, fn
      ^value -> value
      _other -> :ambiguous
    end)
  end

  @doc """
  Expands the alias whose `__aliases__` node has the given metadata.

  The compiler knows the aliases that macros inject. Its answer is used when it has one
  for that name at that position in the document's text. For a module that was only
  compiled from another text, what it expanded the name to is used when that is a single
  module and the text doesn't declare the alias itself. Otherwise the alias is expanded
  statically.
  """
  def expand_alias(%__MODULE__{} = reducer, [head | rest] = segments, alias_meta, position)
      when is_atom(head) do
    as = "Elixir." <> Atom.to_string(head)

    with true <- Enum.all?(rest, &is_atom/1),
         {line, column} <- Metadata.position(alias_meta) do
      case Map.fetch(reducer.alias_expansions, {line, column}) do
        {:ok, {^as, target}} -> {:ok, traced_module(target, rest)}
        _ -> expand_by_name(reducer, segments, as, position)
      end
    else
      # there is no alias in the text for the compiler to have expanded
      _ -> Analyzer.expand_alias(segments, reducer.analysis, position)
    end
  end

  def expand_alias(%__MODULE__{} = reducer, segments, _alias_meta, position),
    do: Analyzer.expand_alias(segments, reducer.analysis, position)

  defp expand_by_name(%__MODULE__{} = reducer, [head | rest] = segments, as, position) do
    static = Analyzer.expand_alias(segments, reducer.analysis, position)

    with false <- reducer.alias_names == %{},
         true <- static == {:ok, Module.concat([head | rest])},
         {:ok, module} <- Analyzer.current_module(reducer.analysis, position),
         %{^module => %{^as => target}} when is_binary(target) <- reducer.alias_names do
      {:ok, traced_module(target, rest)}
    else
      _ -> static
    end
  end

  # the project's own build names these modules, so their number is bounded
  defp traced_module(target, []), do: String.to_atom(target)
  defp traced_module(target, rest), do: Module.concat([String.to_atom(target) | rest])

  def human_location(%__MODULE__{} = reducer) do
    {line, column} = reducer.position
    path = reducer.analysis.document.path
    "#{path} #{line}:#{column}"
  end

  def entries(%__MODULE__{} = reducer) do
    [hierarchy(reducer) | Enum.reverse(reducer.entries)]
  end

  def application(%__MODULE__{project: project}, module),
    do: ModuleRegistry.application(project, module)

  def available_module?(%__MODULE__{project: project}, module),
    do: ModuleRegistry.available_module?(project, module)

  def resolve_local_call(
        %__MODULE__{analysis: analysis, project: nil},
        position,
        name,
        arity
      ),
      do: Analyzer.resolve_local_call(analysis, position, name, arity)

  def resolve_local_call(%__MODULE__{analysis: analysis} = reducer, position, name, arity) do
    with {:ok, {module, function, ^arity}} <- imported_call(reducer, position),
         true <- function == Atom.to_string(name) do
      # a module the manager never loaded has no atom yet; the project's own build
      # names these modules, so their number is bounded
      {String.to_atom(module), name, arity}
    else
      _ ->
        Analyzer.resolve_local_call(analysis, position, name, arity, &module_exports(reducer, &1))
    end
  end

  def imports_at(%__MODULE__{analysis: analysis, project: nil}, position),
    do: Analyzer.imports_at(analysis, position)

  def imports_at(%__MODULE__{analysis: analysis} = reducer, position),
    do: Analyzer.imports_at(analysis, position, &module_exports(reducer, &1))

  def exunit_module?(%__MODULE__{project: project}, module),
    do: ModuleRegistry.exunit_module?(project, module)

  defp imported_call(%__MODULE__{analysis: analysis} = reducer, %Position{} = position) do
    with {:ok, module} <- Analyzer.current_module(analysis, position),
         {:ok, calls} <- Map.fetch(reducer.imported_calls, module) do
      Map.fetch(calls, {position.line, position.character})
    end
  end

  defp module_exports(%__MODULE__{project: project}, module),
    do: ModuleRegistry.module_exports(project, module)

  def skip(meta) do
    Keyword.put(meta, :__skipped__, true)
  end

  def skip?({_, meta, _}) do
    Keyword.get(meta, :__skipped__, false)
  end

  def skip?(_), do: false

  def reduce(%__MODULE__{} = reducer, element) do
    if skip?(element) do
      {reducer, element}
    else
      do_reduce(reducer, element)
    end
  end

  def position(%__MODULE__{} = reducer) do
    {line, column} = reducer.position
    Position.new(reducer.analysis.document, line, column)
  end

  defp hierarchy(%__MODULE__{} = reducer) do
    Entry.block_structure(reducer.analysis.document.path, reducer.block_hierarchy)
  end

  defp do_reduce(%__MODULE__{} = reducer, element) do
    case Metadata.location(element) do
      {:block, position, block_start, block_end} ->
        block = Block.new(block_start, block_end)

        reducer
        |> update_position(position)
        |> maybe_pop_block()
        |> push_block(block)
        |> apply_extractors(element)

      {:expression, position} ->
        reducer
        |> update_position(position)
        |> maybe_pop_block()
        |> apply_extractors(element)
    end
  end

  defp apply_extractors(%__MODULE__{} = reducer, element) do
    Enum.reduce(reducer.extractors, {reducer, element}, fn detector_module, {reducer, element} ->
      case detector_module.extract(element, reducer) do
        {:ok, entry} ->
          reducer = push_entry(reducer, entry)
          {reducer, element}

        {:ok, entry, elem} ->
          reducer = push_entry(reducer, entry)

          {reducer, elem}

        :ignored ->
          {reducer, element}
      end
    end)
  end

  defp update_position(%__MODULE__{} = reducer, nil) do
    reducer
  end

  defp update_position(%__MODULE__{} = reducer, position) do
    Map.put(reducer, :position, position)
  end

  def current_block(%__MODULE__{} = reducer) do
    List.first(reducer.blocks)
  end

  defp push_block(%__MODULE__{} = reducer, %Block{} = block) do
    parent = current_block(reducer)
    block = %Block{block | parent_id: parent.id, caller: parent.caller}
    id_path = Enum.reduce(reducer.blocks, [], fn block, acc -> [block.id | acc] end)

    hierarchy =
      update_in(reducer.block_hierarchy, id_path, fn current ->
        Map.put(current, block.id, %{})
      end)

    %__MODULE__{reducer | blocks: [block | reducer.blocks], block_hierarchy: hierarchy}
  end

  # you never pop the root block in a document
  defp pop_block(%__MODULE__{blocks: [%Block{id: :root}]} = reducer), do: reducer

  defp pop_block(%__MODULE__{} = reducer) do
    [_ | rest] = reducer.blocks
    %__MODULE__{reducer | blocks: rest}
  end

  # The root block in the document goes on forever
  defp block_ended?(%__MODULE__{blocks: [%Block{id: :root}]}), do: false

  defp block_ended?(%__MODULE__{} = reducer) do
    %Block{} = block = current_block(reducer)

    {ends_at_line, ends_at_column} = block.ends_at

    {current_line, current_column} = reducer.position

    cond do
      current_line == ends_at_line and current_column > ends_at_column ->
        true

      current_line > ends_at_line ->
        true

      true ->
        false
    end
  end

  defp push_entry(%__MODULE__{} = reducer, entries) when is_list(entries) do
    Enum.reduce(entries, reducer, &push_entry(&2, &1))
  end

  defp push_entry(%__MODULE__{} = reducer, %Entry{} = entry) do
    reducer =
      case entry do
        %Entry{subtype: :definition, type: {kind, visibility}}
        when kind in [:function, :macro] and visibility in [:public, :private] ->
          put_caller(reducer, entry.subject)

        %Entry{subtype: :definition, type: type}
        when type in [:module, {:protocol, :definition}, {:protocol, :implementation}] ->
          put_caller(reducer, Forge.Formats.module(entry.subject))

        _ ->
          reducer
      end

    entry =
      case entry do
        %Entry{subtype: :reference, type: {:function, :usage}, caller: nil} ->
          %{entry | caller: current_block(reducer).caller}

        _ ->
          entry
      end

    %__MODULE__{reducer | entries: [entry | reducer.entries]}
  end

  defp push_entry(%__MODULE__{} = reducer, _), do: reducer

  defp put_caller(%__MODULE__{blocks: [block | rest]} = reducer, caller) do
    %{reducer | blocks: [%{block | caller: caller} | rest]}
  end

  defp maybe_pop_block(%__MODULE__{} = reducer) do
    if block_ended?(reducer) do
      reducer
      |> pop_block()
      |> maybe_pop_block()
    else
      reducer
    end
  end
end
