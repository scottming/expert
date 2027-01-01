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

## `expert module`

Summarizes one module, for reviewing its design without reading all of it and
asking about each function:

```sh
expert module MyApp.Users          # text
expert module MyApp.Users --json   # one JSON object
```

It finds the project, treats the index and takes options as `expert refs` does. It
lists:

- each public function, its lines, who calls it, and the side effects it reaches;
- the project modules the module depends on;
- groups of public functions that are tied by calls inside the module;
- the files and functions that git says change together.

Effects are recognised from calls of Ecto repos, mailers and a table of standard
library and dependency modules, followed through the project's functions. The
analysis is static: "none seen" does not mean there is none, and a function that
only builds an `Ecto.Multi` with a `Multi.run` callback counts as reaching what
the callback does.

Commits that change more than 50 files are left out of co-change, and commits that
change more than 10 of the module's functions out of function co-change. The
history of a function is followed by its name.

See `expert module --help` for the options and exit status.
