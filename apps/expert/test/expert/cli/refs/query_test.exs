defmodule Expert.CLI.Refs.QueryTest do
  use ExUnit.Case, async: true

  alias Expert.CLI.Refs.Query

  test "parses a function with an arity" do
    assert {:ok, query} = Query.parse("MyApp.Users.get/1")
    assert %Query{module: MyApp.Users, function: "get", arity: 1} = query
    assert Query.name(query) == "MyApp.Users.get/1"
  end

  test "parses a function without an arity as all arities" do
    assert {:ok, %Query{module: MyApp.Users, function: "get", arity: nil} = query} =
             Query.parse("MyApp.Users.get")

    assert Query.name(query) == "MyApp.Users.get"
    assert Query.prefix(query) == "MyApp.Users.get/"
  end

  test "parses predicate, bang, operator and Erlang names" do
    assert {:ok, %Query{function: "valid?", arity: 1}} = Query.parse("MyApp.valid?/1")
    assert {:ok, %Query{function: "get!"}} = Query.parse("MyApp.Repo.get!")
    assert {:ok, %Query{module: Kernel, function: "+", arity: 2}} = Query.parse("Kernel.+/2")

    assert {:ok, %Query{module: :lists, function: "map", arity: 2} = query} =
             Query.parse(":lists.map/2")

    assert Query.name(query) == ":lists.map/2"
  end

  test "accepts the Elixir prefix" do
    assert {:ok, %Query{module: MyApp.Users}} = Query.parse("Elixir.MyApp.Users.get/1")
  end

  test "knows the names a module can be written as" do
    {:ok, query} = Query.parse("MyApp.Accounts.Users.get/1")
    assert Query.short_names(query) == ["Accounts.Users", "Users"]

    {:ok, top} = Query.parse("Users.get/1")
    assert Query.short_names(top) == []
  end

  test "rejects what doesn't name a function, with an example" do
    for input <- ["MyApp.Users", "get/1", "MyApp.Users.get/x", "", "MyApp.Users.get(1)", "a.b/1"] do
      assert {:error, message} = Query.parse(input), "accepted #{inspect(input)}"
      assert message =~ "MyApp.Users.get/1"
    end
  end
end
