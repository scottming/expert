defmodule Forge.Ast.Analysis.ExpansionEnv do
  @moduledoc """
  The `Macro.Env` expansion API that `Spitfire.Env` expands code with.

  Spitfire ignores directives over several modules, such as `alias Foo.{Bar, Baz}`, so
  the code that macros expand to is rewritten to one directive per module.
  """

  alias Future.Macro.Env

  defdelegate define_alias(env, meta, module, opts), to: Env
  defdelegate define_import(env, meta, module, opts), to: Env
  defdelegate define_require(env, meta, module, opts), to: Env
  defdelegate expand_alias(env, meta, aliases, opts), to: Env

  def expand_import(env, meta, name, arity, opts) do
    env |> Env.expand_import(meta, name, arity, opts) |> split_expansion()
  end

  def expand_require(env, meta, module, name, arity, opts) do
    env |> Env.expand_require(meta, module, name, arity, opts) |> split_expansion()
  end

  @doc """
  Rewrites each `alias`, `import` and `require` of several modules into one per module.
  """
  @spec split_directives(Macro.t()) :: Macro.t()
  def split_directives(ast) do
    Macro.prewalk(ast, fn
      {directive, meta, [{{:., _, [base, :{}]}, _, [_ | _] = suffixes} | options]} = node
      when directive in [:alias, :import, :require] ->
        if Enum.all?(suffixes, &match?({:__aliases__, _, _}, &1)) do
          directives =
            for {:__aliases__, _, segments} <- suffixes do
              {directive, meta, [join(base, segments) | options]}
            end

          {:__block__, [], directives}
        else
          node
        end

      node ->
        node
    end)
  end

  defp split_expansion({:macro, module, callback}) do
    {:macro, module, fn meta, args -> meta |> callback.(args) |> split_directives() end}
  end

  defp split_expansion(other), do: other

  # a quote keeps the module its own aliases gave the base in the `:alias` metadata
  defp join({:__aliases__, meta, base}, segments) do
    case Keyword.get(meta, :alias, false) do
      false -> {:__aliases__, meta, base ++ segments}
      aliased -> Module.concat([aliased | segments])
    end
  end

  defp join(base, segments) when is_atom(base), do: Module.concat([base | segments])
  defp join(base, segments), do: {:__aliases__, [], [base | segments]}
end
