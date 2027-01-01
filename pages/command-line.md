# Command line

## `expert refs`

Lists where a function is referenced, by name, without an editor:

```sh
expert refs MyApp.Users.get/1        # one arity
expert refs MyApp.Users.get          # every arity
expert refs MyApp.Users.get --json   # one JSON object
```

It uses the index that the language server keeps in the project's `.expert`
directory, and can run while an editor has the project open.

- If no file changed since the index was built, it answers from it at once.
- Otherwise it first compiles and indexes the project, which prints progress on
  stderr. With `--no-refresh` it answers from the old index and lists the files
  that are not covered.

The answer has two parts. References are calls that the index resolved to the
function. "Possible" lines are places that may call it but that the index can't
confirm: unresolved calls, component tags, template files, comments and docs.

Some calls can't be seen at all: `apply/3` with runtime values, calls on a
module held in a variable or module attribute, and calls that macros generate.
Calls of Erlang modules are only found in the text of the project's files.

See `expert refs --help` for the options and exit status.
