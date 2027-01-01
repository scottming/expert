defmodule Expert.CLI.Refs.FormatTest do
  use ExUnit.Case, async: true

  alias Expert.CLI.FunctionName
  alias Expert.CLI.Refs.Answer
  alias Expert.CLI.Refs.Format

  @root "/p"

  defp answer(overrides \\ []) do
    {:ok, query} = FunctionName.parse(Keyword.get(overrides, :input, "T.Users.get/1"))

    struct!(
      %Answer{
        query: query,
        found?: true,
        definitions: [%{path: "/p/lib/users.ex", line: 2, column: 7, arity: 1, kind: "def"}],
        references: [
          %{
            path: "/p/lib/via_use.ex",
            line: 3,
            column: 17,
            arity: 1,
            kind: :call,
            caller: "T.ViaUse.a/1",
            text: "def a(x), do: Users.get(x)"
          },
          %{
            path: "/p/lib/direct.ex",
            line: 3,
            column: 17,
            arity: 1,
            kind: :call,
            caller: "T.Direct.a/1",
            text: "def a(x), do: Users.get(x)"
          }
        ],
        possible: [
          %{
            path: "/p/lib/page.ex",
            line: 12,
            column: 5,
            reason: :text,
            context: nil,
            text: "<%= Users.get(@id) %>"
          }
        ]
      },
      Keyword.delete(overrides, :input)
    )
  end

  defp index(overrides \\ %{}),
    do: Map.merge(%{state: :fresh, build: :unknown, changed: [], notes: []}, overrides)

  test "prints a compact answer with paths relative to the project" do
    assert Format.text(answer(), @root, index()) == """
           T.Users.get/1: 2 references in 2 files
           defined at lib/users.ex:2

           lib/direct.ex
             3  T.Direct.a/1  def a(x), do: Users.get(x)
           lib/via_use.ex
             3  T.ViaUse.a/1  def a(x), do: Users.get(x)

           possible, not confirmed: 1
           lib/page.ex
             12  (text) <%= Users.get(@id) %>
           """
  end

  test "marks tests, imports, arities of an all-arity query and the context of text" do
    text =
      [
        input: "T.Users.get",
        references: [
          %{
            path: "/p/test/users_test.exs",
            line: 4,
            column: 5,
            arity: 2,
            kind: :import,
            caller: nil,
            text: "import T.Users, only: [get: 2]"
          }
        ],
        possible: [
          %{
            path: "/p/lib/a.ex",
            line: 1,
            column: 3,
            reason: :text,
            context: :comment,
            text: "# Users.get"
          }
        ]
      ]
      |> answer()
      |> Format.text(@root, index())

    assert text =~ "T.Users.get (all arities): 1 reference in 1 file\n"

    assert text =~
             "test/users_test.exs (test)\n  4  /2  [import]  import T.Users, only: [get: 2]\n"

    assert text =~ "  1  (text, comment) # Users.get\n"
  end

  test "lists clauses, shared definitions and other arities" do
    definitions = [
      %{path: "/p/lib/users.ex", line: 6, column: 7, arity: 1, kind: "def"},
      %{path: "/p/lib/users.ex", line: 8, column: 7, arity: 2, kind: "def"}
    ]

    text =
      [
        definitions: definitions,
        shared_arities: [1, 2],
        other_arities: [%{arity: 2, references: 12}]
      ]
      |> answer()
      |> Format.text(@root, index())

    assert text =~ "defined at lib/users.ex:6, 8\n"
    assert text =~ "get/1 and get/2 are one definition (default arguments)\n"
    assert text =~ "other arities with references: get/2 (12)\n"
  end

  test "lists the project's files before its dependencies'" do
    site = fn path ->
      %{path: path, line: 1, column: 1, arity: 1, kind: :call, caller: nil, text: "x()"}
    end

    answer = answer(references: [site.("/p/deps/a/lib/a.ex"), site.("/p/lib/b.ex")])
    text = Format.text(answer, @root, index())

    assert text =~ "2 references in 2 files, 1 in dependencies\n"
    assert text =~ "lib/b.ex\n  1  x()\ndeps/a/lib/a.ex\n"

    assert [%{"path" => "lib/b.ex", "dependency" => false}, %{"dependency" => true}] =
             answer |> Format.json(@root, index()) |> Jason.decode!() |> Map.fetch!("references")
  end

  test "says what the answer may miss" do
    text =
      Format.text(
        answer(),
        @root,
        index(%{state: :stale, changed: ["/p/lib/a.ex"], notes: ["the build failed"]})
      )

    assert text =~ "note: the build failed\n"
    assert text =~ "note: 1 file changed since the index was built and is not covered: lib/a.ex\n"
  end

  test "doesn't let an unrecorded operator look unused" do
    text =
      [input: "Kernel.+/2", references: [], possible: [], unrecorded: :unqualified, stdlib?: true]
      |> answer()
      |> Format.text(@root, index())

    assert text =~ "note: calls of `+` written without its module are not indexed"
  end

  test "doesn't count the references of what is never indexed" do
    text =
      [
        input: ":lists.map/2",
        references: [],
        definitions: [],
        possible: [],
        unrecorded: :erlang,
        stdlib?: true
      ]
      |> answer()
      |> Format.text(@root, index())

    assert text =~ ":lists.map/2: references are not indexed\n"
    assert text =~ "note: calls of Erlang modules are not indexed"
    refute text =~ "0 references"
  end

  test "explains a function that isn't found" do
    text =
      [
        found?: false,
        definitions: [],
        references: [],
        possible: [],
        suggestions: ["T.Users.get/2"]
      ]
      |> answer()
      |> Format.text(@root, index())

    assert text == """
           T.Users.get/1: not found in the project or its dependencies
           close matches:
             T.Users.get/2
           """
  end

  test "prints one JSON object with the same facts" do
    decoded =
      [other_arities: [%{arity: 2, references: 1}]]
      |> answer()
      |> Format.json(@root, index(%{state: :stale, changed: ["/p/lib/a.ex"]}))
      |> Jason.decode!()

    assert %{
             "schema_version" => 1,
             "found" => true,
             "project" => "/p",
             "query" => %{"module" => "T.Users", "function" => "get", "arity" => 1},
             "definitions" => [%{"path" => "lib/users.ex", "line" => 2, "kind" => "def"}],
             "references" => [
               %{"path" => "lib/direct.ex", "line" => 3, "column" => 17, "test" => false},
               %{"caller" => "T.ViaUse.a/1", "kind" => "call"}
             ],
             "possible" => [%{"reason" => "text", "path" => "lib/page.ex"}],
             "other_arities" => [%{"arity" => 2, "references" => 1}],
             "index" => %{"state" => "stale", "changed_files" => 1, "changed" => ["lib/a.ex"]}
           } = decoded
  end
end
