defmodule Expert.CLI.KnownModules do
  @moduledoc """
  Whether a name is a module's.

  The index records a call by the name it couldn't expand, such as `Users.get/1`. Such
  a name can only stand for a longer one when no module has it.
  """

  alias Expert.Search.Store
  alias Forge.Project

  # the standard library modules that the command's own VM may not have
  @unbundled_namespaces ~w(Mix ExUnit IEx EEx Logger)

  @doc "Whether `name` is a module's, `compiled` being the stored modules by their name."
  @spec exists?(Project.t(), %{String.t() => term()}, String.t()) ::
          {:ok, boolean()} | {:error, term()}
  def exists?(%Project{} = project, compiled, name) do
    [namespace | _] = String.split(name, ".")

    if namespace in @unbundled_namespaces or Code.ensure_loaded?(Module.concat([name])) or
         Map.has_key?(compiled, "Elixir." <> name) do
      {:ok, true}
    else
      with {:ok, definitions} <- Store.exact(project, name, type: :module, subtype: :definition),
           do: {:ok, definitions != []}
    end
  end
end
