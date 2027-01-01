defmodule Expert.CLI.TextCheckTest do
  use ExUnit.Case, async: true

  alias Expert.CLI.FunctionName
  alias Expert.CLI.TextCheck

  defp matches(source, input \\ "MyApp.Accounts.Users.get", path \\ "/p/lib/a.ex") do
    {:ok, query} = FunctionName.parse(input)
    for match <- TextCheck.matches(path, source, query), do: {match.line, match.column}
  end

  test "finds the function behind the last segment or a longer suffix of the module" do
    source = """
    Users.get(1)
    Accounts.Users.get(1)
    MyApp.Accounts.Users.get(1)
    &Users.get/1
    <Users.get />
    """

    assert matches(source) == [{1, 1}, {2, 1}, {3, 1}, {4, 2}, {5, 2}]
  end

  test "respects word boundaries and other qualifiers" do
    source = """
    MyUsers.get(1)
    Users.get_by(1)
    Users.get?(1)
    Other.Users.get(1)
    conn.Users.get(1)
    get(1)
    Users.getter
    """

    assert matches(source) == []
  end

  test "finds Erlang calls" do
    assert matches(":lists.map(f, x)\nfoo:lists.map", ":lists.map/2") == [{1, 1}]
  end

  test "skips a written arity that isn't the one asked for" do
    assert matches("see Users.get/2 and Users.get/1", "MyApp.Accounts.Users.get/1") ==
             [{1, 21}]
  end

  test "tells comments and docs apart in Elixir code" do
    source = ~S'''
    defmodule A do
      @moduledoc """
      Calls Users.get/1.
      """
      # Users.get is old
      @doc "uses Users.get"
      def a, do: "Users.get"
      def b, do: Users.get(1) # Users.get
    end
    '''

    {:ok, query} = FunctionName.parse("MyApp.Users.get")

    assert for(
             match <- TextCheck.matches("/p/lib/a.ex", source, query),
             do: {match.line, match.context}
           ) ==
             [{3, :doc}, {5, :comment}, {6, :doc}, {7, nil}, {8, nil}, {8, :comment}]
  end

  test "claims no context in templates or in code that doesn't parse" do
    {:ok, query} = FunctionName.parse("MyApp.Users.get")

    assert [%{context: nil}] = TextCheck.matches("/p/a.heex", "<%# Users.get %>", query)
    assert [%{context: nil}] = TextCheck.matches("/p/a.ex", "# Users.get\ndefmodule (", query)
  end

  test "finds function components by their tag, which takes one argument" do
    source = """
    ~H\"\"\"
    <.button>Save</.button>
    <.button_link />
    \"\"\"
    """

    assert matches(source, "MyApp.Buttons.button/1") == [{2, 1}]
    assert matches(source, "MyApp.Buttons.button/2") == []

    {:ok, query} = FunctionName.parse("MyApp.Buttons.button")
    assert [%{context: :component}] = TextCheck.matches("/p/a.heex", "<.button />", query)
  end

  test "finds unqualified calls in template files only, which nothing else reads" do
    {:ok, query} = FunctionName.parse("MyApp.Helpers.icon/2")
    source = "<%= icon(:a, 1) %>\n<%= Enum.map(@x, &icon/2) %>\n<%= @icon(1) %> micon(2) &icon/3"

    assert for(
             match <- TextCheck.matches("/p/a.eex", source, query),
             do: {match.line, match.context}
           ) ==
             [{1, :unqualified}, {2, :unqualified}]

    assert TextCheck.matches("/p/a.ex", "icon(:a, 1)", query) == []
  end

  test "has no text form for operators" do
    assert matches("Kernel.+(1, 2)", "Kernel.+/2") == []
  end
end
