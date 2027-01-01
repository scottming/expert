defmodule Expert.CLI.FunctionNameTest do
  use ExUnit.Case, async: true

  alias Expert.CLI.FunctionName

  test "parses a function with an arity" do
    assert {:ok, query} = FunctionName.parse("MyApp.Users.get/1")
    assert %FunctionName{module: MyApp.Users, function: "get", arity: 1} = query
    assert FunctionName.name(query) == "MyApp.Users.get/1"
  end

  test "parses a function without an arity as all arities" do
    assert {:ok, %FunctionName{module: MyApp.Users, function: "get", arity: nil} = query} =
             FunctionName.parse("MyApp.Users.get")

    assert FunctionName.name(query) == "MyApp.Users.get"
    assert FunctionName.prefix(query) == "MyApp.Users.get/"
  end

  test "parses predicate, bang, operator and Erlang names" do
    assert {:ok, %FunctionName{function: "valid?", arity: 1}} =
             FunctionName.parse("MyApp.valid?/1")

    assert {:ok, %FunctionName{function: "get!"}} = FunctionName.parse("MyApp.Repo.get!")

    assert {:ok, %FunctionName{module: Kernel, function: "+", arity: 2}} =
             FunctionName.parse("Kernel.+/2")

    assert {:ok, %FunctionName{module: :lists, function: "map", arity: 2} = query} =
             FunctionName.parse(":lists.map/2")

    assert FunctionName.name(query) == ":lists.map/2"
  end

  test "accepts the Elixir prefix" do
    assert {:ok, %FunctionName{module: MyApp.Users}} =
             FunctionName.parse("Elixir.MyApp.Users.get/1")
  end

  test "knows the names a module can be written as" do
    {:ok, query} = FunctionName.parse("MyApp.Accounts.Users.get/1")
    assert FunctionName.short_names(query) == ["Accounts.Users", "Users"]

    {:ok, top} = FunctionName.parse("Users.get/1")
    assert FunctionName.short_names(top) == []
  end

  test "rejects what doesn't name a function, with an example" do
    for input <- ["MyApp.Users", "get/1", "MyApp.Users.get/x", "", "MyApp.Users.get(1)", "a.b/1"] do
      assert {:error, message} = FunctionName.parse(input), "accepted #{inspect(input)}"
      assert message =~ "MyApp.Users.get/1"
    end
  end
end
