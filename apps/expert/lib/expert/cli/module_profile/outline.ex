defmodule Expert.CLI.ModuleProfile.Outline do
  @moduledoc """
  The functions written in a version of a source file: where each one is, and what the
  index doesn't record about its body.
  """

  # attributes that belong to the function they are written above
  @function_attributes [:doc, :spec, :impl, :decorate]
  @definitions [:def, :defp, :defmacro, :defmacrop, :defdelegate]

  @type function_source :: %{
          module: String.t(),
          name: String.t(),
          arities: [arity()],
          private?: boolean(),
          # {first line with its attributes, line of the clause, last line} per clause
          clauses: [{pos_integer(), pos_integer(), pos_integer()}],
          callback?: boolean(),
          # calls of Erlang modules, and of a variable named `repo`, which the index leaves out
          erlang_calls: [{String.t(), String.t()}],
          # whether it calls a module held in a variable or returned by a call
          dynamic?: boolean(),
          # the local function components its `~H` templates use
          component_tags: [String.t()]
        }

  @type t :: %{
          modules: %{String.t() => {pos_integer(), pos_integer()}},
          functions: [function_source()],
          # the lines of each `alias` and `import`
          directives: [{pos_integer(), pos_integer()}],
          # the lines of each `~H` template
          templates: [{pos_integer(), pos_integer()}]
        }

  @spec parse(binary()) :: {:ok, t()} | :error
  def parse(source) do
    case Code.string_to_quoted(source, token_metadata: true, emit_warnings: false) do
      {:ok, ast} ->
        {functions, modules} = walk(ast, nil, {[], %{}})
        functions = functions |> Enum.reverse() |> merge_clauses()

        {:ok,
         %{
           modules: modules,
           functions: functions,
           directives: directives(ast),
           templates: templates(ast)
         }}

      {:error, _} ->
        :error
    end
  rescue
    # old versions of a file need not even be UTF-8
    _ in [UnicodeConversionError, ArgumentError] -> :error
  end

  # the lines of each `alias` and `import`
  defp directives(ast) do
    {_ast, directives} =
      Macro.prewalk(ast, [], fn
        {directive, meta, [_ | _]} = node, directives when directive in [:alias, :import] ->
          {node, [{meta[:line], last_line(node)} | directives]}

        node, directives ->
          {node, directives}
      end)

    directives
  end

  # a heredoc's last line isn't in the metadata, so it is counted from its text
  defp templates(ast) do
    {_ast, lines} =
      Macro.prewalk(ast, [], fn
        {:sigil_H, meta, [{:<<>>, _, [template]}, _]} = node, lines when is_binary(template) ->
          last = meta[:line] + length(:binary.matches(template, "\n")) + 1
          {node, [{meta[:line], last} | lines]}

        node, lines ->
          {node, lines}
      end)

    lines
  end

  defp walk({:defmodule, meta, [name, [{:do, body} | _]]} = node, parent, acc),
    do: module(module_name(name, parent), {meta[:line], last_line(node)}, body, parent, acc)

  defp walk({:defprotocol, meta, [name, [{:do, body} | _]]} = node, parent, acc),
    do: module(module_name(name, parent), {meta[:line], last_line(node)}, body, parent, acc)

  defp walk({:defimpl, meta, [protocol | options]} = node, parent, acc) do
    options = Enum.concat(options)
    protocol = module_name(protocol, nil)

    target =
      case Keyword.get(options, :for) do
        nil -> parent
        target -> module_name(target, nil)
      end

    name = protocol && target && "#{protocol}.#{target}"
    module(name, {meta[:line], last_line(node)}, options[:do], parent, acc)
  end

  defp walk({:quote, _, _}, _module, acc), do: acc

  defp walk({:__block__, _, statements}, module, acc) do
    {acc, _attributes} =
      Enum.reduce(statements, {acc, []}, fn
        {:@, meta, [{name, _, [value]}]}, {acc, attributes} when name in @function_attributes ->
          {acc, [{name, meta[:line], value} | attributes]}

        {definition, _, [_ | _]} = node, {acc, attributes} when definition in @definitions ->
          {define(node, module, attributes, acc), []}

        node, {acc, _attributes} ->
          {walk(node, module, acc), []}
      end)

    acc
  end

  defp walk({definition, _, [_ | _]} = node, module, acc) when definition in @definitions,
    do: define(node, module, [], acc)

  # definitions can be wrapped, in an `if` or a `for` for instance
  defp walk({_form, _, arguments}, module, acc) when is_list(arguments),
    do: walk(arguments, module, acc)

  defp walk({left, right}, module, acc), do: walk(right, module, walk(left, module, acc))

  defp walk(list, module, acc) when is_list(list),
    do: Enum.reduce(list, acc, &walk(&1, module, &2))

  defp walk(_literal, _module, acc), do: acc

  defp module(nil, _lines, body, parent, acc), do: walk(body, parent, acc)

  defp module(name, lines, body, _parent, {functions, modules}),
    do: walk(body, name, {functions, Map.put(modules, name, lines)})

  defp module_name({:__aliases__, _, [{:__MODULE__, _, _} | rest]}, parent),
    do: parent && Enum.join([parent | rest], ".")

  defp module_name({:__aliases__, _, segments}, parent) do
    if Enum.all?(segments, &is_atom/1) do
      name = Enum.join(segments, ".")
      if parent, do: "#{parent}.#{name}", else: name
    end
  end

  defp module_name(_name, _parent), do: nil

  defp define(_node, nil, _attributes, acc), do: acc

  defp define({definition, meta, [head | _]} = node, module, attributes, {functions, modules}) do
    case signature(head) do
      {name, arguments} ->
        defaults = Enum.count(arguments, &match?({:\\, _, _}, &1))
        arity = length(arguments)
        line = meta[:line]
        first = Enum.reduce(attributes, line, fn {_, line, _}, first -> min(line, first) end)

        function = %{
          module: module,
          name: Atom.to_string(name),
          arities: Enum.to_list((arity - defaults)..arity),
          private?: definition in [:defp, :defmacrop],
          clauses: [{first, line, last_line(node)}],
          callback?: Enum.any?(attributes, &match?({:impl, _, value} when value != false, &1)),
          erlang_calls: [],
          dynamic?: false,
          component_tags: []
        }

        {[body_facts(node, function) | functions], modules}

      nil ->
        {functions, modules}
    end
  end

  defp signature({:when, _, [head, _guard]}), do: signature(head)
  defp signature({name, _, arguments}) when is_atom(name), do: {name, List.wrap(arguments)}
  # a name that a macro makes up
  defp signature(_head), do: nil

  defp body_facts(node, function) do
    {_node, function} =
      Macro.prewalk(node, function, fn
        {{:., _, [target, called]}, meta, _} = node, function when is_atom(called) ->
          {node, remote_call(function, target, called, meta)}

        {:sigil_H, _, [{:<<>>, _, [template]}, _]} = node, function when is_binary(template) ->
          tags = Regex.scan(~r/<\.([a-z_]\w*[?!]?)/, template, capture: :all_but_first)
          {node, %{function | component_tags: Enum.concat(tags) ++ function.component_tags}}

        node, function ->
          {node, function}
      end)

    function
  end

  defp remote_call(function, module, called, _meta) when is_atom(module) do
    call = {inspect(module), Atom.to_string(called)}
    %{function | erlang_calls: [call | function.erlang_calls]}
  end

  # kept with the Erlang calls, as it is the one variable whose calls are known
  defp remote_call(function, {:repo, _, context}, called, _meta) when is_atom(context) do
    call = {"repo", Atom.to_string(called)}
    %{function | dynamic?: true, erlang_calls: [call | function.erlang_calls]}
  end

  defp remote_call(function, {form, _, _}, _called, _meta)
       when form in [:__aliases__, :__MODULE__, :unquote],
       do: function

  # without parentheses, `user.name` reads a field
  defp remote_call(function, _expression, _called, meta),
    do: %{function | dynamic?: function.dynamic? or meta[:no_parens] != true}

  defp last_line(ast) do
    {_ast, last} =
      Macro.prewalk(ast, 0, fn
        {_, meta, _} = node, last when is_list(meta) -> {node, Enum.reduce(meta, last, &line/2)}
        node, last -> {node, last}
      end)

    last
  end

  defp line({:line, line}, last), do: max(line, last)

  defp line({key, position}, last) when key in [:end, :closing],
    do: max(Keyword.get(position, :line, 0), last)

  defp line(_other, last), do: last

  # the clauses of one function, and the arities its defaults define, are one entry
  defp merge_clauses(functions) do
    functions
    |> Enum.reduce(%{}, fn function, merged ->
      key = {function.module, function.name}
      {same, other} = merged |> Map.get(key, []) |> Enum.split_with(&overlap?(&1, function))
      Map.put(merged, key, other ++ [Enum.reduce(same, function, &merge(&2, &1))])
    end)
    |> Map.values()
    |> Enum.concat()
    |> Enum.sort_by(&hd(&1.clauses))
  end

  defp overlap?(left, right), do: Enum.any?(left.arities, &(&1 in right.arities))

  defp merge(later, earlier) do
    %{
      earlier
      | arities: Enum.sort(Enum.uniq(earlier.arities ++ later.arities)),
        clauses: earlier.clauses ++ later.clauses,
        callback?: earlier.callback? or later.callback?,
        erlang_calls: Enum.uniq(earlier.erlang_calls ++ later.erlang_calls),
        dynamic?: earlier.dynamic? or later.dynamic?,
        component_tags: Enum.uniq(earlier.component_tags ++ later.component_tags)
    }
  end
end
