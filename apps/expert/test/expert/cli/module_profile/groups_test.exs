defmodule Expert.CLI.ModuleProfile.GroupsTest do
  use ExUnit.Case, async: true

  alias Expert.CLI.ModuleProfile.Groups

  defp id(name), do: {"T", name, 0}
  defp ids(names), do: Enum.map(names, &id/1)

  defp calls(calls),
    do: Map.new(calls, fn {caller, callees} -> {id(caller), ids(callees)} end)

  test "sets aside a helper that many public functions reach, and groups the rest" do
    public = ~w(a b c d e f g)

    calls =
      calls([
        {"a", ["pa", "audit"]},
        {"b", ["pa", "audit"]},
        {"c", ["d", "audit"]},
        {"e", ["audit"]},
        {"pa", []}
      ])

    assert %{shared: shared, groups: groups, ungrouped: 3, one_group: nil} =
             Groups.find(ids(public), calls)

    assert shared == [{id("audit"), 4}]
    assert Enum.map(groups, & &1.public) == [ids(~w(a b)), ids(~w(c d))]
    assert hd(groups).members == ids(~w(a b pa))
  end

  test "says there is no seam when one group holds most public functions" do
    calls = calls([{"a", ["b"]}, {"b", ["c"]}])

    assert %{groups: [], one_group: 3} = Groups.find(ids(~w(a b c d)), calls)
  end

  test "has no groups when nothing ties the public functions" do
    assert %{groups: [], one_group: nil, ungrouped: 2} = Groups.find(ids(~w(a b)), %{})
  end
end
