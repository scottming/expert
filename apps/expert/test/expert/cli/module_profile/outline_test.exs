defmodule Expert.CLI.ModuleProfile.OutlineTest do
  use ExUnit.Case, async: true

  alias Expert.CLI.ModuleProfile.Outline

  test "finds each function with its attributes, clauses and arities" do
    {:ok, %{functions: [get, init, nested]}} =
      Outline.parse("""
      defmodule T do
        @doc "One."
        def get(id, preload \\\\ [])
        def get(nil, _), do: nil

        def get(id, preload) when is_binary(id) do
          {id, preload}
        end

        @impl true
        defp init(state), do: state

        defmodule Nested do
          if true do
            defmacro one, do: 1
          end

          quote do
            def generated, do: :ok
          end
        end
      end
      """)

    assert %{module: "T", name: "get", arities: [1, 2], private?: false, callback?: false} = get
    assert get.clauses == [{2, 3, 3}, {4, 4, 4}, {6, 6, 8}]
    assert %{name: "init", private?: true, callback?: true, clauses: [{10, 11, 11}]} = init
    assert %{module: "T.Nested", name: "one", arities: [0]} = nested
  end

  test "records what the index doesn't" do
    {:ok, %{functions: [function, other]}} =
      Outline.parse("""
      defmodule T do
        def a(assigns, repo) do
          :rand.uniform()
          repo.insert(assigns.user.name)
          ~H"<.icon /><Buttons.button />"
        end

        def b(x), do: x.name
      end
      """)

    assert Enum.sort(function.erlang_calls) == [{":rand", "uniform"}, {"repo", "insert"}]
    assert function.dynamic?
    assert function.component_tags == ["icon"]
    refute other.dynamic?
  end

  test "gives up on a source that doesn't parse" do
    assert Outline.parse("defmodule T do") == :error
    assert Outline.parse(<<?", 0xFF, ?">>) == :error
  end
end
