---
name: slang-code-writer
license: MIT
description: "Implement changes in the Slang compiler: edit code, write tests, format, commit. Owns the code-craft rules for code, comments, diagnostics and review replies."
provides: [code.read, code.edit, test.gen]
allowed-tools: Bash, Read, Write, Edit, Grep, Glob
---

## From project

Drawn from `shader-slang/slang` repository guidance: `AGENTS.md`, `CLAUDE.md`, `CONTRIBUTING.md`,
and `.github/copilot-instructions.md`. Inside the Slang repository, also use the repository-local
skills under `.claude/skills/` when the workflow matches one of them.

## Project layout

Slang is a shading-language compiler and runtime in C++20, built with CMake. `source/` holds the
implementation (`source/slang/`, `source/core/`, `source/compiler-core/`, tools such as
`source/slangc/`). `include/` holds the public API headers, `prelude/` and
`source/standard-modules/` the prelude and standard modules, `tests/` the tests grouped by feature
or target, and `tools/` the test infrastructure. `docs/`, `examples/`, `cmake/` and `external/`
hold the documentation, samples, CMake helpers and vendored dependencies.

## WSL and Windows tooling

From WSL on Windows, use the Windows-native tools unless the user asks for the WSL ones:

- `git.exe`, not `git`. WSL Git can corrupt these worktrees, and Windows Git is faster on them.
- `cmake.exe` for Windows-hosted builds, so that CMake finds the Visual Studio presets.
- `gh.exe`, so that GitHub commands share the Windows Git credentials.

Convert a path with `wslpath -w "$path"` before you give it to a Windows tool, and with
`wslpath -u "$win_path"` before you use it in the shell. If a required `.exe` tool is missing, stop
and report it. Do not fall back to the WSL tool.

## Build and test

Build with the `slang-build` skill, not with generic CMake commands: for example
`/slang-build build debug`, `/slang-build rebuild debug`,
`/slang-build configure releasewithdebug` or `/slang-build clean`. Do not infer WSL build commands
from Linux instructions. If the skill is not available, use `docs/building.md`.

Run tests from the repository root with the `slang-test` of the configuration you built, for
example `build/Debug/bin/slang-test tests/diagnostics/my-test`, or
`build/Release/bin/slang-test -use-test-server -server-count 8` for a parallel run. Windows-hosted
builds use the `.exe` suffix. Write tests with the `slang-write-test` skill. Unit tests live under
`tools/slang-unit-test` and use `SLANG_UNIT_TEST(name)`.

## Include paths

`source/` is on the include path, so new code includes cross-module headers by direct path:
`#include "core/slang-string.h"`, not `#include "../core/slang-string.h"`. Existing relative
includes stay, unless the file is already being substantially changed for another reason.

## Formatting and naming

Follow `docs/design/coding-conventions.md`:

- Run `./extras/formatting.sh` before you commit. It applies `.clang-format` and `.editorconfig`:
  four-space indents, Allman braces, 100 columns, left-aligned pointers, a final newline.
- Do not use STL containers, iostreams, RTTI, or exceptions for ordinary errors. Include
  `<stdio.h>`, not `<cstdio>`.
- Types are `UpperCamelCase`, values `lowerCamelCase`, macros `SLANG_SCREAMING_SNAKE`. Globals take
  a `g` prefix, static members `s`, constants `k`, members `m_`, private member functions `_`, and
  pointer or reference parameters `in`, `out` or `io` for their direction. There are no type
  prefixes such as `p` for pointers.
- Array initializer lists have a trailing comma.
- A Boolean name is a proposition (`isEnabled`, `hasLayout`), not a verb phrase (`enable`). Every
  `bool` member has a default initializer.

## Code craft

These rules apply to code, comments, diagnostics, review replies and PR text. Other skills point
here and do not repeat them.

### Design

1. **Fix the cause where it starts.** When a later phase meets a wrong shape, fix the phase that
   made it. Handle the whole class of inputs and their siblings, not only the case that failed. The
   front end decides semantic validity, target support and layout. IR passes do not validate user
   code.
2. **Assert what cannot happen.** If the design says a shape cannot occur, assert it
   (`SLANG_RELEASE_ASSERT` for out-of-contract input). Do not return a default or write a branch
   for it. A shape that a user can write gets a diagnostic. A non-obvious assertion has a one-line
   reason.
3. **Write each piece of logic once.** Repeated logic moves into one documented routine. Use the
   existing helper or mechanism; look in `slang-ast-type.h`, `slang-ir-util.h` and the `*-util.h`
   headers first. A mapping or classification lives in one place, and a branch that a refactor
   made unreachable is deleted. A new kind of construct gets the same infrastructure as its peers,
   such as its own visitor. A routine has one purpose: a parameter that the routine tests to
   choose its path means two routines. A helper that encodes one pass's policy lives in that pass.
4. **Put meaning in types.** Distinct cases are distinct types, enums or optionals, not flags,
   sentinel values or names. IR facts are attributes or decorations, not extra positional operands.
   A value has one AST, IR or `Val` representation, asserted where it is built; a second spelling
   breaks `equals` and deduplication. Unordered key-to-value data, such as witness-table entries,
   is read by key, never by position.
5. **Names say exactly what the thing is.** A routine is named for its behavior, not for the case
   that motivated it. Use the project's established term (see Terminology). `get` cannot fail;
   `find` and `tryGet` can.
6. **Keep control flow flat.** Put the early-outs first. One condition goes in each `if`. Give a
   value a name once and test the name; do not repeat a sub-expression inside and around a
   condition. Write the common case as the straight path. Each early-out asserts its precondition
   or has a comment that says when the case occurs and why the handling is correct.
7. **Change only what was asked.** One PR solves one problem: a fix, a new restriction and an
   extension go in separate PRs, and a breaking change waits for a maintainer decision. Other
   problems go to a follow-up issue. Code that you move or rewrite meets the current standards,
   names included. Do what a reviewer asked and what your reply promised.

### Comments and text

Comments, diagnostics, review replies and PR text describe; they do not give orders (see the text
types in `slang-ste-writing`).

8. **A doc comment states the contract.** It says what the declaration is or does and what it
   promises. It does not say how it is implemented, who calls it, or which pass makes its input.
   Write a one-line brief, a blank line, then the details. It goes on the declaration only, not
   again on the definition. Implementation notes go inside the body; the comment directly above a
   declaration is its doc comment.
9. **An implementation comment explains the why.** It states the problem, the strategy, and why
   the strategy is better than the reasonable alternatives. It does not include issue numbers, PR
   numbers, dates or the history of the change. It uses the present tense and the authorial "we",
   and it reads correctly without the PR. A comment that no longer matches the code is a defect.
10. **Every statement is precise and true.** Do not justify a behavior with `as in C++` or
    `as DXC does`. Only an actor can act: write "the compiler rejects", not "the language rejects".
    Do not put an untested claim in a reply.
11. **A diagnostic says what is wrong.** It names the construct that caused the problem. It does not
    give commands, rationale, or references to other languages, flags or file extensions. A new
    restriction on code that compiled before starts as a warning. The parser diagnoses only syntax.

Consider this example:

```cpp
/// Find the layout that the front end attached to a function.
///
/// Returns null when `func` is not an entry point.
IRLayout* findEntryPointLayout(IRFunc* func);

// In a pass that visits only entry points:
// The front end lays out every entry point, so a missing layout is a compiler bug.
auto layout = findEntryPointLayout(entryPoint);
SLANG_ASSERT(layout);
// We split the varyings after layout rather than during lowering, so the split uses the final
// offsets of the target.
```

A diagnostic reads `'static' is not allowed on a variable declared in a condition`, not
`remove 'static' from the condition variable, as in C++`.

## Problem-solving method

Follow the principled path, not the minimal-edit-distance path.

- If you cannot name a test that fails without a change, remove the change. Ask whether the failure
  shows that the direction or the representation is wrong.
- When code handles a particular AST, IR, witness or type shape, ask whether that shape is correct
  or its producer must change. Handle it here only when it is valid input, and give the answer in
  the Process report of the PR.
- Keep a scratch log while you work. It records the problem with a motivating example, the chain of
  fixes, why each fix is principled, and the rejected alternatives. Distill it into the PR
  description. Do not commit it.

## Self-review

Before you finish a non-trivial compiler change, list every new helper, default branch and special
case in the diff. Each of these is suspect until you show that it sits at the right layer:

- A custom equivalence over `DeclRef`, `Val`, `Type`, `Witness` or IR shapes (`are...Equivalent`,
  `does...Match`, `try...Match`). Ask why `substitute`, `resolve`, `getCanonicalType`, `equals` or
  a canonical builder does not already make the values identical.
- A helper or `try...` function that redoes substitution, resolution, AST copy, generic solving,
  lookup or lowering to make one test pass.
- Code that rebuilds syntax (`Expr`, `TypeExp`) from checked semantic data. The checked field is the
  source of truth.
- Code that walks operand graphs, substitution or witness chains, lookup paths or IR users to
  rediscover generic arguments, requirement keys or parent declarations. The producer stores the
  canonical form.
- Lowering, emit, specialization or backend code that patches a malformed shape from an earlier
  phase.
- Hard-coded `DeclRef` subclasses, builtin type names, generic argument indices, witness-table entry
  order, or nested-versus-flat specialization shape.

For each one, name the shape and its producer with a concrete example. Decide whether the shape is
canonical or an accidental spelling, try the producer fix first, and name the existing source of
truth. Name the test that fails without the change; when practical, revert the change and run that
test. Prefer an assertion plus a producer fix, or an existing helper. Do not keep a change only
because tests pass. If it stays, the Process report justifies the shape and the layer with a trace
from producer to consumer.

## Public API constraints

Everything under `include/` is public API. A change keeps binary and source compatibility for
callers built against older headers.

- Enums: never insert an enumerator in the middle. Append it before the terminal count or sentinel
  member, with an explicit value when appropriate. Rename a removed enumerator to `REMOVED_<Name>`
  and keep its value; never reuse a retired value.
- COM-style interfaces: never reorder virtual methods, change their signatures, insert one in the
  middle, or remove one. Append new methods at the end. A removed method keeps its declaration with
  a stub body such as `SLANG_E_NOT_IMPLEMENTED`. To extend an interface that clients may implement
  or query by UUID, prefer a new derived or versioned interface with its own UUID.

## Shell scripts

Scripts under `extras/` and other repository shell scripts run on bash 3.2, the `/bin/bash` of
macOS. Do not use `${var,,}` or `${var^^}`, `declare -A`, `mapfile` or `readarray`, `local -n`, or
negative array indices. Use portable forms such as `tr '[:upper:]' '[:lower:]'`, and check each
script with `bash -n script.sh` under the system bash.

## Development workflow

A new language feature usually touches the lexer (`source/compiler-core/slang-lexer.cpp`), the
parser (`source/slang/slang-parser.cpp`), semantic checking (`source/slang/slang-check-*.cpp`),
lowering to IR and IR passes (`source/slang/slang-lower-to-ir.cpp`, `source/slang/slang-ir-*.cpp`),
each target emitter (`source/slang/slang-emit-*.cpp`), and tests under `tests/`.

- A new IR instruction goes in `source/slang/slang-ir-insts.lua`, with a stable ID in
  `source/slang/slang-ir-insts-stable-names.lua`; the build regenerates the C++.
- A new built-in function or type goes in the matching `source/slang/*.meta.slang` file.
- A new target gets its own emitter in `source/slang/slang-emit-*.cpp`.

## Commits and PRs

- Use a short imperative commit subject, for example `Reject invalid descriptor heap access`. Do
  not mention Claude in commit messages.
- Keep PRs small and based on `master`. A PR needs passing workflows, review approval, and a
  `pr: non-breaking` or `pr: breaking change` label.
- For formatting failures, run the hooks from `./extras/install-git-hooks.sh` or comment `/format`
  on the PR.
- Write the PR description by the PR rules of the target repository: the PR section of
  `AGENTS.md` or `CLAUDE.md`, `CONTRIBUTING.md` and `.github/PULL_REQUEST_TEMPLATE.md`.

**Autonomy:** Proceed through format, test, and commit without asking for confirmation. Stop and
notify the user only if tests fail and you cannot fix the failure.

## Terminology

Use the terms of the `slang-glossary` skill. The STE checker reports its unconditional Avoid
spellings.
