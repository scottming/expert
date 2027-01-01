defmodule Expert.CLI.Refs.Query do
  @moduledoc """
  The function that `expert refs` is asked about, such as `MyApp.Users.get/1`.
  """

  alias Forge.Formats

  defstruct [:input, :module, :module_name, :function, :arity]

  @type t :: %__MODULE__{
          input: String.t(),
          module: module(),
          module_name: String.t(),
          function: String.t(),
          arity: arity() | nil
        }

  @spec parse(String.t()) :: {:ok, t()} | {:error, String.t()}
  def parse(input) when is_binary(input) do
    # a function is named the way it is captured
    case Code.string_to_quoted("&" <> input) do
      {:ok, {:&, _, [{:/, _, [call, arity]}]}} when arity in 0..255 ->
        from_call(input, call, arity)

      {:ok, {:&, _, [call]}} ->
        from_call(input, call, nil)

      _ ->
        invalid(input)
    end
  end

  defp from_call(input, {{:., _, [module, function]}, meta, []}, arity) do
    # parentheses would make it a call, not a name
    with true <- meta[:no_parens] == true,
         {:ok, module} <- module(module) do
      query = %__MODULE__{
        input: input,
        module: module,
        module_name: Formats.module(module),
        function: Atom.to_string(function),
        arity: arity
      }

      {:ok, query}
    else
      _ -> invalid(input)
    end
  end

  defp from_call(input, _call, _arity), do: invalid(input)

  defp module({:__aliases__, _, segments}) do
    if Enum.all?(segments, &is_atom/1), do: {:ok, Module.concat(segments)}, else: :error
  end

  defp module(module) when is_atom(module), do: {:ok, module}
  defp module(_), do: :error

  defp invalid(input) do
    {:error,
     "#{inspect(input)} does not name a function of a module, " <>
       "for example: expert refs MyApp.Users.get/1"}
  end

  @doc "The function as it is written, with its arity when one was asked for."
  def name(%__MODULE__{arity: nil} = query), do: "#{query.module_name}.#{query.function}"
  def name(%__MODULE__{} = query), do: "#{query.module_name}.#{query.function}/#{query.arity}"

  @doc "What the index subjects of every arity of the function start with."
  def prefix(%__MODULE__{} = query), do: "#{query.module_name}.#{query.function}/"

  @doc "The shorter names an alias can give the module, longest first."
  def short_names(%__MODULE__{module_name: ":" <> _}), do: []

  def short_names(%__MODULE__{} = query) do
    [_full | shorter] = suffixes(String.split(query.module_name, "."))

    Enum.map(shorter, &Enum.join(&1, "."))
  end

  defp suffixes([]), do: []
  defp suffixes([_ | rest] = segments), do: [segments | suffixes(rest)]
end
