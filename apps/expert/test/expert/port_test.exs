defmodule Expert.PortTest do
  use ExUnit.Case, async: false

  import Forge.Test.Fixtures

  @moduletag :tmp_dir
  if Forge.OS.windows?(), do: @moduletag(:skip)

  # the shell's stderr is a file when it is redirected, which the fake shell can tell
  test "discards what the login shell's startup files write to stderr", %{tmp_dir: tmp_dir} do
    shell = Path.join(tmp_dir, "sh")
    result = Path.join(tmp_dir, "stderr")

    File.write!(shell, """
    #!/bin/sh
    if [ /dev/fd/2 -ef /dev/null ]; then echo discarded; else echo inherited; fi > "#{result}"
    for command; do :; done
    exec /bin/sh -c "$command"
    """)

    File.chmod!(shell, 0o755)
    shell_before = System.get_env("SHELL")
    on_exit(fn -> System.put_env(%{"SHELL" => shell_before}) end)
    System.put_env("SHELL", shell)

    assert {:ok, _elixir, _env} = Expert.Port.find_project_executable(project(), "elixir")
    assert File.read!(result) == "discarded\n"
  end
end
