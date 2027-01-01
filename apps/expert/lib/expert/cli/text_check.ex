defmodule Expert.CLI.TextCheck do
  @moduledoc """
  Finds the places where the text of a file may call a function.

  The index can't see a mention in a string or a comment, a function component's
  tag, or anything in a template file, so the text says where else to look.

  Every file is searched for `Module.function`, with the module's last segment or
  a longer suffix, and for the `<.function>` tag of a component. Template files
  are also searched for unqualified calls.
  """

  alias Expert.CLI.FunctionName
  alias Forge.Document.Range

  @type match :: %{
          path: Path.t(),
          line: pos_integer(),
          column: pos_integer(),
          text: String.t(),
          context: :comment | :doc | :component | :unqualified | :use | nil
        }

  @doc_attributes [:moduledoc, :doc, :typedoc]
  @template_extensions [".eex", ".heex", ".leex"]
  @component_extensions [".ex", ".exs" | @template_extensions]

  @doc """
  Whether the text of a file, as a tuple of its lines, has the call that the index has
  at `range`.

  An index made from another text, such as an editor's unsaved one, has calls where
  the file has none.
  """
  @spec written?(String.t(), tuple() | nil, Range.t()) :: boolean()
  # the text has `~p` and `use` for these
  def written?("sigil_" <> _, _lines, _range), do: true
  def written?("__" <> _, _lines, _range), do: true
  def written?(_function, nil, _range), do: false

  def written?(function, lines, %Range{} = range) do
    Enum.any?(range.start.line..range.end.line, fn number ->
      number <= tuple_size(lines) and String.contains?(elem(lines, number - 1), function)
    end)
  end

  @spec matches(Path.t(), String.t(), FunctionName.t()) :: [match()]
  def matches(path, content, %FunctionName{} = query),
    do: path |> find(content, query) |> classify(content)

  @doc "Finds the matches of a file, without telling comments and docs from code."
  @spec find(Path.t(), String.t(), FunctionName.t()) :: [match()]
  def find(path, content, %FunctionName{} = query) do
    # most files don't mention the function at all
    if identifier?(query.function) and String.contains?(content, mention(query)) do
      for {line, column, text, form} <- scan(content, patterns(path, query), query),
          do: %{path: path, line: line, column: column, text: text, context: form}
    else
      []
    end
  end

  @doc "Tells which of one file's matches are in comments or docs. This parses the file."
  @spec classify([match()], String.t()) :: [match()]
  def classify([], _content), do: []

  def classify([%{path: path} | _] = matches, content) do
    contexts = contexts(path, content)

    for match <- matches,
        do: %{match | context: context(contexts, match.line, match.column) || match.context}
  end

  # `use Module` is how `__using__` is called
  defp mention(%FunctionName{function: "__using__"}), do: "use"
  defp mention(%FunctionName{function: function}), do: function

  defp identifier?(function), do: function =~ ~r/\A[\p{Ll}_][\p{L}\p{N}_]*[?!]?\z/u

  # Each pattern captures what has to be checked: the qualifier or the written arity
  defp patterns(path, %FunctionName{} = query) do
    extension = Path.extname(path)
    function = Regex.escape(query.function)

    components =
      if extension in @component_extensions and query.arity in [nil, 1],
        do: [{:component, Regex.compile!("<()\\.#{function}(?![\\w?!\\-.])", "u")}],
        else: []

    unqualified =
      if extension in @template_extensions and
           not match?(%FunctionName{module_name: ":" <> _}, query),
         do: [
           {:unqualified, Regex.compile!("(?<![\\w.:@<\\-])()#{function}(?=\\()", "u")},
           {:unqualified, Regex.compile!("&()#{function}(?=/\\d)", "u")}
         ],
         else: []

    [{nil, qualified(query)}] ++ components ++ unqualified ++ uses(query)
  end

  defp uses(%FunctionName{function: "__using__", arity: arity, module_name: name})
       when arity in [nil, 1] do
    last = name |> String.split(".") |> List.last()

    [
      {:use,
       Regex.compile!(
         "(?<![\\w.:])use[\\s(]+((?:\\p{Lu}\\w*\\.)*)#{Regex.escape(last)}(?![\\w.])",
         "u"
       )}
    ]
  end

  defp uses(_query), do: []

  defp qualified(%FunctionName{module_name: ":" <> _} = query) do
    Regex.compile!(
      "(?<![\\w:])()#{Regex.escape(query.module_name)}\\.#{Regex.escape(query.function)}" <>
        "(?![\\w?!])",
      "u"
    )
  end

  defp qualified(%FunctionName{} = query) do
    last = query.module_name |> String.split(".") |> List.last()

    Regex.compile!(
      "(?<![\\w.:@?!])((?:\\p{Lu}\\w*\\.)*)#{Regex.escape(last)}\\.#{Regex.escape(query.function)}" <>
        "(?![\\w?!])",
      "u"
    )
  end

  defp scan(content, patterns, %FunctionName{} = query) do
    content
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {line, number} ->
      for {form, pattern} <- patterns,
          [{start, length}, qualifier] <- Regex.scan(pattern, line, return: :index),
          form not in [nil, :use] or names_module?(query, part(line, qualifier)),
          arity_allowed?(query, part(line, {start + length, byte_size(line) - start - length})) do
        column = String.length(binary_part(line, 0, start)) + 1
        {number, column, String.trim(line), form}
      end
    end)
    |> Enum.uniq_by(fn {line, column, _text, _form} -> {line, column} end)
    |> Enum.sort()
  end

  defp part(line, {start, length}), do: binary_part(line, start, length)

  defp names_module?(%FunctionName{module_name: ":" <> _}, _qualifier), do: true

  # what is written has to be the end of the module's name
  defp names_module?(%FunctionName{} = query, qualifier) do
    last = query.module_name |> String.split(".") |> List.last()
    written = String.replace_prefix(qualifier <> last, "Elixir.", "")

    written == query.module_name or String.ends_with?(query.module_name, "." <> written)
  end

  defp arity_allowed?(%FunctionName{arity: nil}, _rest), do: true

  defp arity_allowed?(%FunctionName{arity: arity}, rest) do
    case Regex.run(~r/\A\/(\d+)/, rest) do
      [_, written] -> String.to_integer(written) == arity
      nil -> true
    end
  end

  # Only Elixir code that parses can tell its comments and docs from its code.
  defp contexts(path, content) do
    with true <- Path.extname(path) in [".ex", ".exs"],
         {:ok, ast, comments} <-
           Code.string_to_quoted_with_comments(content,
             columns: true,
             token_metadata: true,
             literal_encoder: &{:ok, {:__block__, &2, [&1]}},
             emit_warnings: false
           ) do
      %{comments: Map.new(comments, &{&1.line, &1.column}), docs: docs(ast)}
    else
      _ -> nil
    end
  end

  defp docs(ast) do
    {_ast, docs} =
      Macro.prewalk(ast, [], fn
        {:@, _, [{attribute, _, [value]}]} = node, docs when attribute in @doc_attributes ->
          {node, doc_range(value) ++ docs}

        node, docs ->
          {node, docs}
      end)

    docs
  end

  # where the text of a doc is: its lines and, on a single line, its columns
  defp doc_range({:__block__, meta, [text]}) when is_binary(text), do: doc_range(meta, text)

  defp doc_range({sigil, meta, [{:<<>>, _, [text]}, _]})
       when sigil in [:sigil_s, :sigil_S] and is_binary(text),
       do: doc_range(meta, text)

  defp doc_range(_value), do: []

  defp doc_range(meta, text) do
    line = meta[:line]

    if meta[:delimiter] in [~s("""), ~s(''')] do
      last = line + length(:binary.matches(text, "\n"))
      [%{lines: {line + 1, last}, columns: nil}]
    else
      [%{lines: {line, line}, columns: {meta[:column], meta[:column] + String.length(text) + 1}}]
    end
  end

  defp context(nil, _line, _column), do: nil

  defp context(%{comments: comments, docs: docs}, line, column) do
    cond do
      match?(%{^line => start} when column >= start, comments) -> :comment
      Enum.any?(docs, &in_doc?(&1, line, column)) -> :doc
      true -> nil
    end
  end

  defp in_doc?(%{lines: {first, last}, columns: columns}, line, column) do
    line >= first and line <= last and
      (is_nil(columns) or (column >= elem(columns, 0) and column <= elem(columns, 1)))
  end
end
