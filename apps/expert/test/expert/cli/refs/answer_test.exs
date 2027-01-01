defmodule Expert.CLI.Refs.AnswerTest do
  use ExUnit.Case, async: false

  alias Expert.CLI.FunctionName
  alias Expert.CLI.Refs.Answer
  alias Expert.Search
  alias Expert.Search.Indexer.Source
  alias Expert.Search.Store.Backends.Sqlite
  alias Forge.Document

  @moduletag :tmp_dir

  @sources %{
    "lib/users.ex" => """
    defmodule T.Users do
      def get(id, preload \\\\ []), do: {id, preload}
      def all(ids), do: Enum.map(ids, &get/1)
      def unused, do: :ok
    end
    """,
    "lib/direct.ex" => """
    defmodule T.Direct do
      alias T.Users

      # Users.get is the way in
      def a(x), do: Users.get(x)
      def b(x), do: x |> Users.get([:a])
    end
    """,
    "lib/unresolved.ex" => """
    defmodule T.Unresolved do
      def a(x), do: Users.get(x)
    end
    """,
    "lib/web/json.ex" => """
    defmodule T.Web.JSON do
      def decode(text), do: text
      def run(text), do: JSON.decode(text)
    end
    """,
    "lib/page.heex" => """
    <%= Users.get(@id) %>
    """,
    "test/users_test.exs" => """
    defmodule T.UsersTest do
      import T.Users, only: [get: 1]
      def a, do: get(1)
    end
    """
  }

  setup %{tmp_dir: tmp_dir} do
    project = tmp_dir |> Document.Path.to_uri() |> Forge.Project.new()
    start_supervised!({Sqlite, [project, runtime_versions: %{erlang: "test", elixir: "test"}]})
    start_supervised!({Search.Store, [project, Sqlite]})
    :ok = Search.Store.enable(project)

    paths =
      Map.new(@sources, fn {relative, source} ->
        path = Forge.Path.native(Path.join(Forge.Project.root_path(project), relative))
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, source)
        {relative, path}
      end)

    entries =
      for {relative, path} <- paths, Path.extname(relative) in [".ex", ".exs"], reduce: [] do
        entries ->
          {:ok, indexed} = Source.index(path, @sources[relative])
          indexed ++ entries
      end

    :ok = Search.Store.replace(project, entries)

    {:ok, project: project, paths: paths}
  end

  defp build(context, input, opts \\ []) do
    {:ok, query} = FunctionName.parse(input)
    files = Map.values(context.paths)

    {answer, out_of_sync} =
      Answer.build(context.project, query, Keyword.merge([files: files], opts))

    {answer, out_of_sync}
  end

  defp answer(context, input, opts \\ []), do: context |> build(input, opts) |> elem(0)

  defp places(context, sites) do
    relative = Map.new(context.paths, fn {relative, path} -> {path, relative} end)

    sites
    |> Enum.map(&{Map.fetch!(relative, &1.path), &1.line})
    |> Enum.sort()
  end

  test "returns one arity with its definition, and names the others", context do
    answer = answer(context, "T.Users.get/1")

    assert %Answer{found?: true, stdlib?: false} = answer
    assert places(context, answer.definitions) == [{"lib/users.ex", 2}]
    assert answer.shared_arities == [1, 2]

    assert places(context, answer.references) == [
             {"lib/direct.ex", 5},
             {"lib/users.ex", 3},
             {"test/users_test.exs", 2},
             {"test/users_test.exs", 3}
           ]

    assert answer.other_arities == [%{arity: 2, references: 1}]

    call = Enum.find(answer.references, &(&1.path == context.paths["lib/direct.ex"]))
    assert %{caller: "T.Direct.a/1", text: "def a(x), do: Users.get(x)", kind: :call} = call

    import = Enum.find(answer.references, &(&1.line == 2 and &1.kind == :import))
    assert import.path == context.paths["test/users_test.exs"]
  end

  test "returns every arity when none is asked for", context do
    answer = answer(context, "T.Users.get")

    assert {"lib/direct.ex", 6} in places(context, answer.references)
    assert Enum.sort(Enum.uniq(Enum.map(answer.references, & &1.arity))) == [1, 2]
    assert answer.other_arities == []
  end

  test "lists what it can't confirm once, with the reason", context do
    answer = answer(context, "T.Users.get/1")

    possible =
      for item <- answer.possible do
        [place] = places(context, [item])
        {place, item.reason, item.context}
      end

    assert Enum.sort(possible) == [
             {{"lib/direct.ex", 4}, :text, :comment},
             {{"lib/page.heex", 1}, :text, nil},
             {{"lib/unresolved.ex", 2}, :unresolved, nil}
           ]
  end

  test "never takes another real module for the short name", context do
    answer = answer(context, "T.Web.JSON.decode/1")

    assert answer.found?
    assert answer.references == []
    assert answer.possible == []
  end

  test "knows a function with no references", context do
    assert %Answer{found?: true, references: [], possible: []} =
             answer(context, "T.Users.unused/0")
  end

  test "knows the standard library", context do
    answer = answer(context, "Enum.map/2")

    assert %Answer{found?: true, stdlib?: true} = answer
    assert places(context, answer.references) == [{"lib/users.ex", 3}]

    refute answer(context, "Enum.mapp/2").found?
  end

  test "lists component tags and template calls that no index entry can cover", context do
    root = Forge.Project.root_path(context.project)

    sources = %{
      "lib/buttons.ex" => """
      defmodule T.Buttons do
        def button(assigns), do: assigns
        def preview(assigns), do: ~H"<.button />"
      end
      """,
      "lib/other.ex" => """
      defmodule T.Other do
        def button(assigns), do: assigns
        def page(assigns), do: ~H"<.button />"
      end
      """,
      "lib/menu.heex" => "<.button />\n<%= button(@x) %>\n"
    }

    paths =
      Map.new(sources, fn {relative, source} ->
        path = Forge.Path.native(Path.join(root, relative))
        File.write!(path, source)
        {relative, path}
      end)

    entries =
      Enum.flat_map(["lib/buttons.ex", "lib/other.ex"], fn relative ->
        {:ok, entries} = Source.index(paths[relative], sources[relative])
        entries
      end)

    :ok = Search.Store.replace(context.project, entries)
    context = %{context | paths: paths}

    answer = answer(context, "T.Buttons.button/1")

    possible =
      for item <- answer.possible do
        [place] = places(context, [item])
        {place, item.context}
      end

    assert Enum.sort(possible) == [
             {{"lib/buttons.ex", 3}, :component},
             {{"lib/menu.heex", 1}, :component},
             {{"lib/menu.heex", 2}, :unqualified}
           ]
  end

  test "lists unqualified calls that the index gave to a module without the function", context do
    source = """
    defmodule T.Page do
      def a(x), do: get(x)
    end

    defmodule T.Own do
      def get(x), do: x
      def b(x), do: get(x)
    end
    """

    path =
      Forge.Path.native(Path.join(Forge.Project.root_path(context.project), "lib/page.ex"))

    File.write!(path, source)
    {:ok, entries} = Source.index(path, source)
    :ok = Search.Store.insert(context.project, entries)
    context = %{context | paths: Map.put(context.paths, "lib/page.ex", path)}

    unresolved =
      answer(context, "T.Users.get/1").possible
      |> Enum.filter(&(&1.path == path))

    assert [%{line: 2, reason: :unresolved, text: "def a(x), do: get(x)"}] = unresolved
  end

  test "knows what is only reachable through the text", context do
    root = Forge.Project.root_path(context.project)
    path = Forge.Path.native(Path.join(root, "lib/uses.ex"))

    File.write!(path, """
    defmodule T.Uses do
      use T.Users
      def a, do: :crypto.strong_rand_bytes(8)
    end
    """)

    context = %{context | paths: Map.put(context.paths, "lib/uses.ex", path)}

    erlang = answer(context, ":crypto.strong_rand_bytes/1")
    assert %Answer{found?: true, unrecorded: :erlang, references: []} = erlang
    assert [%{line: 3, reason: :text}] = erlang.possible

    using = answer(context, "T.Users.__using__/1")
    assert using.unrecorded == :use
    assert [%{line: 2, context: :use}] = using.possible
  end

  test "says which calls the index never records", context do
    assert answer(context, "Kernel.+/2").unrecorded == :unqualified
    assert answer(context, "Kernel.raise/1").unrecorded == :unqualified
    refute answer(context, "T.Users.get/1").unrecorded
  end

  test "knows a function that only the compiled module has", context do
    exports = %{functions: [{"generated", 1}], macros: []}
    row = {"/p/x.beam", "Elixir.T.Macroed", :t, exports}
    :ok = Search.Store.replace_modules(context.project, [row])

    assert %Answer{found?: true, definitions: []} = answer(context, "T.Macroed.generated/1")
    refute answer(context, "T.Macroed.generated/2").found?
  end

  test "suggests what a misspelled or missing function could be", context do
    assert %Answer{found?: false, suggestions: suggestions} = answer(context, "T.Users.gte/1")
    assert "T.Users.get/1" in suggestions

    assert "T.Users.get/2" in answer(context, "T.Users.get/5").suggestions
    assert "T.Users.get/1" in answer(context, "Users.get/1").suggestions
    assert "T.Users.unused/0" in answer(context, "T.User.unused/0").suggestions
  end

  test "leaves out the index of files that changed, and says where they mention it", context do
    path = context.paths["lib/direct.ex"]
    answer = answer(context, "T.Users.get/1", changed: [path])

    refute path in Enum.map(answer.references, & &1.path)

    assert [{"lib/direct.ex", 4}, {"lib/direct.ex", 5}, {"lib/direct.ex", 6}] =
             context
             |> places(Enum.filter(answer.possible, &(&1.path == path)))
  end

  test "distrusts a file whose indexed lines no longer hold the call", context do
    path = context.paths["lib/direct.ex"]
    File.write!(path, "# moved\n\n\n\n\n" <> @sources["lib/direct.ex"])

    {answer, out_of_sync} = build(context, "T.Users.get/1")

    assert out_of_sync == [path]
    refute path in Enum.map(answer.references, & &1.path)
    assert Enum.any?(answer.possible, &(&1.path == path and &1.line == 10))
  end
end
