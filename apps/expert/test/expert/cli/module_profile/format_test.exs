defmodule Expert.CLI.ModuleProfile.FormatTest do
  use ExUnit.Case, async: true

  alias Expert.CLI.ModuleProfile.Format

  defp text(history) do
    history =
      Map.merge(
        %{
          commits: 9,
          capped?: false,
          uncommitted?: false,
          sweeping: 0,
          sweeping_files: 50,
          sweeping_functions: 10,
          files: [],
          files_of: 9,
          functions_of: 7,
          not_counted: %{creation: 0, bulk: 0, unparsed: 0},
          pairs: [],
          groups: [],
          between_groups: []
        },
        history
      )

    report = %{
      module: "A.B",
      files: [],
      functions: [],
      private: 0,
      generated: 0,
      depends_on: [],
      named_in: [],
      groups: %{shared_from: 4, shared: [], groups: [], ungrouped: 0, one_group: nil},
      co_change: {:ok, history}
    }

    Format.text(report, "/root", %{state: :fresh, build: :ok, changed: [], notes: []})
  end

  test "says that no functions changed together only of the commits that count" do
    assert text(%{}) =~ "no two changed together more than once in those 7\n"

    assert text(%{sweeping: 6, not_counted: %{creation: 0, bulk: 1, unparsed: 0}}) =~
             "no two changed together more than once in those 7; the 7 commits left out may have\n"
  end
end
