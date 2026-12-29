# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.6.1] - 2026-12-29

### Added

- `ignore.Checker.forget`: lets go of what was read of a directory and of every one below it, so that the next question there reads their ignore files again. For a caller that knows a directory was moved, removed or replaced.

### Fixed

- `ignore.Stack` takes a line or a given pattern of any length, as git does. What one compiled `Pattern` holds (8192 units) is no limit on a line, and a long one leaves the file's other lines as they are.

## [0.6.0] - 2026-12-29

### Breaking

- `Walk.Entry` (`walk.Walk.Entry`) has the fields `file_kind`, `link` and `depth`, none with a default: code that builds an entry gives them; code that reads one is unchanged.
- `Walk.Options.order` (`walk.Walk.Options.order`) is a `Walk.Order` (`walk.Walk.Order`), a tagged union: `.filesystem` and `.lexical` are written as before, a `switch` over it has a third case, `.siblings`.
- The fields of `Walk` (`walk.Walk`) and of its result `Paths` (`walk.Paths`) are private, and most of them moved. In `Walk.judge` are `Walk.gpa` (`walk.Walk.gpa`), `Walk.path` (`walk.Walk.path`), `Walk.asked` (`walk.Walk.asked`), `Walk.root` (`walk.Walk.root`), `Walk.matcher` (`walk.Walk.matcher`), `Walk.reader` (`walk.Walk.reader`), `Walk.options` (`walk.Walk.options`); in `Walk.descent` are `Walk.frames` (`walk.Walk.frames`), `Walk.pool` (`walk.Walk.pool`); in `Walk.collected` (`walk.Walk.collected`), which has a type of its own, are `Walk.complete` (`walk.Walk.complete`), `Walk.index` (`walk.Walk.index`). `Paths.add` and `Paths.sort` are for the walk alone. A program that opens a walk and calls it changes nothing.

### Added

- `Walk.Options.depth`: the least and the greatest depth returned. A directory at the greatest is not opened.
- `Walk.Options.guide`, a `Walk.Guide`: the caller decides which directories are entered (`enter`), and is told the path, the error and the action of every failure (`failed`, a `Walk.Failure`) and answers whether the call ends with it or the walk goes on (`Walk.OnFailure`). `expand` takes it too.
- `Walk.Entry.file_kind`, what the file system says an entry is, `Walk.Entry.link`, whether its name is a link, `Walk.Entry.depth`, and `Walk.Entry.name`.
- `Walk.Order.siblings` and `Walk.Order.by_name`: each directory's names sorted, by a function of the caller's or by their bytes, while the walk goes, with no more held than the directories it stands in.
- `Walk.Options.contents_first`: a directory is returned after everything below it, its handle closed.
- `Walk.Options.same_file_system`: no directory on another file system than the first is entered.
- `Walk.Options.hidden_attribute`: with `hidden = false`, what Windows marks hidden is left out too.
- `ignore.Stack.initRepository`: the stack git asks for a directory, with the rules of the repository it is in. It finds the work tree's top, and stacks `core.excludesFile` or its default, `info/exclude` and the ignore files above the directory, `core.ignoreCase` applied and `.git` excluded. What git takes from the environment is handed in as `ignore.User`; no program is started. A `Walk` or `Checker` of the directory asks it by the directory's own paths. Refusals are `ignore.RepositoryError`.
- `ParallelWalk` (`walk.Parallel`): a walk whose directories are read by several tasks of the caller's `std.Io`, with the entries of a `Walk` of the same options. A directory comes before what is below it (after it with `contents_first`) and the names of one directory keep the order asked; `.lexical` gives the depth-first walk's order. `Parallel.Options` bounds the tasks, the directories kept open and the bytes waiting. `deinit` cancels the tasks. Where the `Io` can start none, the caller's own task walks.

### Changed

- `ignore.Match` with `excluded` true and no `by` is a path at or below a `.git`, from a stack of `initRepository` alone.
- A directory that matches and cannot be opened is returned by the call after the one that fails, where it was lost.
- A directory that cannot be read to its end is left after the error, where every further call returned the same error. In a sorted order the names read before it are still walked.
- Pins aegis 0.7.0 and xenoglyph 0.8.0.

### Fixed

- A walk with `follow_symlinks` passes over a link whose target is a name longer than the file system's names may be, as over any that leads nowhere. It ended with an error.
- On FreeBSD and NetBSD a cancel that lands while a walk or an ignore stack looks at a link it was refused is returned as `error.Canceled`. The refusal was returned and the cancel lost.

## [0.5.0] - 2026-12-25

### Breaking

- `Walk.sorted`, the field of a walk in lexical order that held its matches once all were read, is gone (`walk.Walk.sorted`): `Walk.collected` holds those read so far, sorted once `Walk.complete` is true.

### Changed

- Pins aegis 0.6.0 and xenoglyph 0.7.0.
- `Set.Builder.add`, `Set.Builder.build`, `Pattern.compile` and `Pattern.captureCache` ask for the memory a pattern needs: under `Case.unicode` each `[` took 13.6 KB, escaped or inside a bracket too, so a megabyte of them asked for 14 GB, and under `numeric_ranges` each `{` and `(` took 8 KB of nodes whether or not it opened an interval.

### Fixed

- A bracket under `Case.unicode` compiles however many letters its ranges fold to, where a few dozen ranges over capitals whose small letters stand elsewhere were `error.PatternTooLong`.
- A `Set` tells apart any number of distinct scalars: its unit classes are counted in 32 bits, where a reading with more than 65,535 of them could not be built. The literals divide the scalars in one pass, so building a UTF-8 set no longer takes time proportional to the square of its non-ASCII literals.
- A `Set.ancestors` pass that finishes on the NFA answers alike whatever else is asked of its cache between two steps: such a query makes the next step read the subject from its start again, as it does for a pass on the cache's states.
- With `normalization = .nfc` an escaped backslash in a bracket is a member of it, alone or as a range's end (`[\\]`, `[+-\\]`), as it is without.
- With `normalization = .nfc` and `case = .ascii_git` an escape keeps the case of its own letter alone: `\#README` matches `#readme`, and `a\B` matches nothing, as without `.nfc`.
- Under `globstar_slash`, and so in the editorconfig preset, a `**/` that starts the pattern also matches zero directories: `**/a.c` and `/**/a.c` match `a.c`, as EditorConfig applies such a section to a file beside its own.
- A compiled `Pattern` reads an `alternate_separator` as the separator with byte units too: `src/*.c` matches `src\main.c` and `*.c` does not match `dir\main.c`, as `match` and a `Set` answer. A pattern's leading separator (`root_slash`), the one after a `**` (`globstar_slash`), one in a bracket (`bracket_separator_literal`) and an escaped one in `base()` count in either spelling.
- A walk of a pattern with `normalization = .nfc` finds a leading directory stored in the other form and returns its path as the directory spells it: it reads the directories there are rather than opening the pattern's own spelling.
- A walk of a pattern whose base holds `.` or `..` (`./src/*.c`, `../lib/*.c`) returns its matches with `follow_symlinks` on, with `hidden` off and below an ignore stack that excludes dot files: neither name is an entry, so none is hidden, ignored or a cycle. A pattern that folds case or composes walks from the `.` and `..` it starts with too, where a folding one found nothing.
- A walk steps through a component written `.` or `..` wherever it stands, as a shell's glob does: after a wildcard (`*/./*.c`, `src/*/../*.h`), after a name in a pattern that folds case or composes, at a pattern's end, and in a `Set`, whose walk found nothing through either. The path keeps them, and no wildcard finds one.
- A walk below an ignore stack asks it about the path a `.` or `..` leads to: `./src/a.c` is ignored by `/src/a.c`, and the ignore file of `src` decides nothing about `src/../lib`.
- An ignore file decides about nothing reached through a `..` of its directory where the walk cannot name what is above it: the `.gitignore` of a walk's root leaves the matches of `../lib/*.c` alone, and that of a followed link's directory what `link/../` leads to. `ignore.Stack.match` and `ignore.Stack.matchPath` answer so for any path that starts with a `..` below a directory's `base`.
- A walk with `follow_symlinks` skips a link whose target runs through a regular file (`link -> README/x`) on Linux as on the other systems, where it failed with `error.NotDir`.
- `ignore.Stack.addFile` adds nothing for a path below a name that is itself a file, such as `.git/info/exclude` in a linked worktree, where it failed with `error.NotDir` or listed the file as skipped.
- `ignore.Checker` reads no ignore file through a link: `link/sub/x.c` was decided by the `.gitignore` of `sub` in the link's target, outside the tree, and on macOS and FreeBSD any path below a link failed with `error.SymLinkLoop`.
- `ignore.Stack.addDirectory` refuses an ignore file that is a link on Windows as elsewhere, with `error.LinkRefused` or in `skipped`, where it read the link itself as a file.
- `ignore.Checker` reads the ignore files of a directory that was not there when a path below it was first asked about, where it took them for absent from then on.
- `ignore.Checker.match` answers for a path that starts with `/`, by the root's files alone, where it never returned.
- With `normalization = .nfc` a lenient bracket that never closes is a literal `[` whatever follows it: `[q̃.txt` matches itself, where it was refused for a member that stays several scalars. Under strict brackets it is refused as `unclosed_bracket`.
- With `normalization = .nfc` a bracket that `bracket_separator_literal` takes literally composes as other literal text: `[é/x]` matches either spelling of its text, however the pattern spells it.
- `escape` writes a separator before the text where `Syntax.root_slash` takes a leading one away, and so in the editorconfig preset: `/a.c` matched `a.c` and not itself, and with `Syntax.basename` `a.c` matched `x/a.c` too.
- `escape` with extglobs on and escapes off leaves a `!` as it is, where it wrote `[!]`, the start of a negated bracket: the pattern matches exactly the text.
- `ignore.Stack.addDirectory` adds nothing when one of the directory's files fails, neither the levels nor the skipped files of those read before it, so a `Checker` asked again after an error holds each level once.
- Under `bracket_separator_literal`, and so in the editorconfig preset, an escaped `[` or `]` opens and closes no bracket for the basename rule: `\[draft/notes.md` holds a separator and is anchored.
- With extglobs on, the last star of a run before a `(` opens the group: `a**(b)` is a star and then `*(b)`, and matches `abb`.
- A `**` that ends an extglob alternative, or stands before a group, is a globstar where the group written out makes it a whole component, as inside braces: `@(src/**|lib)` matches `src/a/b`.
- With `normalization = .nfc` a numeric interval is one without `braces` as well: under `numeric_ranges` alone `x{1..3}` matches `x2`.
- Building a `Set` that runs out of memory while it hashes suffixes of several components (`**/a/b`) frees every table it built.
- `Set.ancestors` takes what leads further from the hashes of its one pass, where each step hashed the path again from its start.
- A `Walk` in lexical order that returned an error and is asked again returns every match it had read before the error, in order with those after it.
- Reading a pattern of lenient brackets that never close takes time proportional to its length: a `[` read as far as one before it that ran off the pattern's end is a literal at once.
- A walk with a `Set` of no entries returns nothing, where it failed with `error.InvalidSeparator`.

## [0.4.5] - 2026-12-22

### Changed

- A walk with `Options.ignore` asks the ignore stack only about the entries its pattern or set would return or enter.
- `ignore.Stack.matchPath`, and so an `ignore.Checker`, asks only the levels at and above a path's directory, whatever the number of directories read.
- A walk with `Options.ignore` allocates less for each ignore file it meets: one a set scans, at most 32 plain patterns, is held as the entries the walk asks one by one, with no hash tables, automaton or DFA cache beside them.
- A `Set` query hashes only the bytes its hash tables are looked up by: none when every entry is the automaton's, and the last component alone when the tables hold base names and extensions.
- Development on shakedown 0.8.2.

### Fixed

- An ignore file that begins with a UTF-8 byte order mark keeps its first pattern, as in git: the mark was read as part of it, so that line matched nothing.

## [0.4.4] - 2026-12-20

### Changed

- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package
  is in a release's `site.json`.
- Development on preflight 0.21.1, the workflow generated for it. ci/workflow.json gives the Linux release legs' measured seconds (`legs_seconds`, from the latest nightly) in place of `release_legs`, which preflight 0.21 refuses; each tier folds the legs into the fewest jobs they fit.
- Pins aegis 0.5.1 and xenoglyph 0.6.3.

## [0.4.3] - 2026-12-19

### Changed

- Requires Zig 0.17.1 (`minimum_zig_version`), the family's Zig.
- The walk's directory handles are owned by aegis's `own.Dir`, the family's one owner of an open directory, where
  sweep declared an owner of its own over them. Nothing sweep exports changed.
- Development on preflight 0.20.1 and shakedown 0.8.0, and the workflow generated for its ci, release and nightly tiers (its Linux release legs in pairs and its Windows links in one job).

### Fixed

- Under `leading_dot = .explicit` with `.` as the separator, a `.` is the separator and never a leading dot: a
  separator begins no component. sweep hid it from a globstar, so `**.` did not match `.`, nor `**.a` match `.a`,
  where `**/` matches `/` and `**/a` matches `/a`. An alternate separator `.` was already read as the separator.

## [0.4.2] - 2026-11-30

### Changed

- Pins aegis 0.5.0 and xenoglyph 0.6.2.
- Development on shakedown 53158a4. The syntax corpus test runs through `shakedown.corpus.rows`, each row with a leak-counting allocator that takes no stack trace per allocation: in Debug the testing allocator's trace per allocation made the test take 22.7 s, close enough to the test runner's 120 s bound that a loaded machine ran it out, and it now takes 2.6 s.

### Fixed

- `ignore.Stack.addFile`, and so `addDirectory` and a `Checker`'s reads, frees an ignore file's text once when its level runs out of memory, where it freed it a second time after `addLevel` had: an allocation failure while a file's lines compiled was a double free.

## [0.4.1] - 2026-11-21

### Changed

- Pins aegis 0.4.0 and xenoglyph 0.6.1.

## [0.4.0] - 2026-11-21

### Breaking

- `Composed.init` (`glob.Composed.init`) takes the text alone: the parser's escape flag, which a caller had to pass as `false`, stays the parser's. `Composed` is its own type (`normal.Composed`, over the parser's `normal.Iterator`), with `init`, `next` and `at` as before and the iterator's working state no longer in its fields: `Composed.raw`, `Composed.ordered`, `Composed.starter` and `Composed.last_class` (`glob.Composed.raw`, `glob.Composed.ordered`, `glob.Composed.starter`, `glob.Composed.last_class`) are gone, and a `glob.Composed` literal no longer requires `raw` (it requires `inner`; `Composed.init` builds one).
- `walk.Matcher` has a third case, `everything`, a walk that only an ignore stack narrows: a switch over a matcher names it.
- `Walk.open`, `Walk.next`, `Walk.OpenError` and `Walk.NextError` (`walk.Walk.open`, `walk.Walk.next`, `walk.Walk.OpenError`, `walk.Walk.NextError`), and `expand` (`walk.expand`), fail with `ignore.FileError` too, as the entry below says.
- `Set.Cache.parts` (`glob.Set.Cache.parts`) is a slice of the public `Set.Cache.PartCache`, and `Set.parts` of the public `set.Part`, where both types were private; `normal.Iterator.raw` is of the public `normal.Raw`.
- `ignore.Checker.root` is an `aegis.own.Unowned(std.Io.Dir)`, the caller's directory it never closes; `ignore.Checker.init` still takes the `std.Io.Dir`.
- `Walk.OpenError` (and so `NextError`) holds `ignore.FileError`: a walk with `Options.ignore` reads each directory's ignore files and fails with what reading one did. `Matcher` gains `everything`, so an exhaustive switch over it needs that arm.

### Added

- Properties for the README's promises over generated patterns: a walk returns exactly the paths of the tree that match, each once; every match starts with its pattern's literal prefix and its base; captures say what `matches` says, change nothing on a nonmatch and lie in the subject. Each fails on a planted fault.
- `ignore`: ignore files stacked as git stacks them (`dir.c`), proven against git 2.56.0's t0008 and t3001 and fuzzed against git's own list walk.
  - `ignore.Stack` holds levels in three `Group`s, ranked lowest first: files (`core.excludesFile`, then `info/exclude`), each directory's files, and a command line's patterns. Within a group the later level wins, and within a level the last matching line.
  - Levels are added by `addText` (line grammar), `addPatterns` (as given, `clean -e`), `addFile`, and `addDirectory` (`Options.file_names`, read with no follow).
  - `match` decides a path alone, and `matchPath` decides it with its parents, an excluded parent deciding. Both return `Match` with the deciding `Origin` (source, line, text, negated), check-ignore -v's line.
  - Files are read through aegis with a stated limit (`Options.max_file`, git's 100 MiB). An in-tree file is opened without following a link, so a link is refused by the open itself.
  - `Options.unreadable = .skip` is git's warn-and-go-on. Each file skipped is listed in `Stack.skipped` with its reason (`FileTooLarge`, `LinkRefused`, or the error).
  - `ignore.Checker` asks one path at a time outside a walk. It reads each directory's files the first time a path below it is asked about, and nothing inside an excluded directory. `Checker.toStack` hands the stack back with every level read, for a caller that lent its own.
- `Walk.Options.ignore`: a walk reads each directory's ignore files through the handle it holds, pushes them as it enters and pops them as it leaves, and neither returns nor enters an excluded entry. `Matcher.everything` walks every path the stack lets through.

### Changed

- sweep's own development holds it to the family's policy: `"policy": "family"` in ci/preflight.json, beside the hardened profile ci/workflow.json already declares; the hardened and hardened-tsan legs pass.
- The package a project fetches holds no test data: the UCD's NormalizationTest.txt and CaseFolding.txt, the pattern corpora (`syntax.tsv`, `captures.tsv`) and the Unicode licence that covers them move from `src/` to `testdata/`, outside `build.zig.zon`'s paths, and the tests read them through the development build's `testdata` module. A fetch is 144 KB compressed and 0.6 MiB unpacked, where it was 644 KB and 3.5 MiB.
- The Unicode data is xenoglyph's: sweep depends on xenoglyph (94cb967, on the same aegis f52eabe), and its own generated NFC and case-folding tables (`src/composition.zig`, `src/fold.zig`) and their generators (`tools/`) are gone. Composition keeps original offsets and malformed bytes as before, and a folded bracket range closes orbit by orbit through `xenoglyph.case.nextFolding`. `foldCase` and `Composed` are unchanged; the UCD's conformance files still test both.
- Under `.case = .unicode` a compiled pattern's bracket no longer matches a code that folds with no member: `[Ɖ-ɓ]` (U+0189–U+0253) matched `ƈ` (U+0188). The automaton's unit classes are looked up by a subject code's fold, but a class starting at a code that folds elsewhere was judged by that fold: here Ƀ brings ƀ (U+0180) in, a class starts at Ɓ (U+0181), which folds to ɓ in the range, and every code up to U+0188 matched with it. A class now starts at, and is judged by, its first code that folds to itself. The bracket-range property found it; its three shrunk cases are kept as regressions.
- On FreeBSD and NetBSD a symbolic link refused by a no-follow open (`Links.refuse`, `follow_symlinks = false`) is `error.LinkRefused` or skipped as on Linux and macOS, where it was `error.Unexpected`: those kernels refuse `O_NOFOLLOW` on a link with EMLINK and EFTYPE, which std does not name, so there the name is looked at, unfollowed, and only a link counts as refused. Development on preflight's ci-standard 158c176.
- Pins aegis f52eabe, still 0.2.4 (its addition: `id.raws`), the one aegis the family builds on; development on preflight's ci-standard f991816 and shakedown 327bc61. Nothing this package calls changed.
- Development on preflight's ci-standard 9c18016 and shakedown b99b768. The property that `leadsTo` equals brute force also tries `é`'s two bytes alone: read by bytes, `[é]` is a bracket of either byte and matches a one-byte name, which `leadsTo` saw and the brute force did not try. The fuzzer's case is kept as a regression, with a test of the bracket by itself.
- Pins aegis dc3ed602, still 0.2.4; development on preflight's ci-standard 0990716 and glint 0.8, and shakedown ed5a873. The ignore files are read in one input seam (`src/input.zig`); the lazy automaton's tables are placed in its one allocation by aegis's `parts.Block`, each on a cache line, with no conversion of its own; std's asserts are aegis contracts, kept in every build.
- Pins aegis c8982a8, still 0.2.4: six additive commits after 3c0b13e (the role declarations a linter reads, `lint_rules`), the aegis the development build's preflight selects. Nothing sweep calls changed.
- aegis 0.3, which has one way to lend: `ignore.Checker` holds the caller's root as the `std.Io.Dir` itself, lent by value, which it never closes. Pins aegis breaking-0.3 (7bdb587) and shakedown on it.
- Pins aegis 0.3.0 and xenoglyph 0.6.0.

## [0.3.0] - 2026-10-27

### Breaking

- `Walk.frames`, private, holds pointers to frames that live in the walk's own pool, each frame's directory with one owner (aegis's `own.OwnedIo`), where it held the frames by value and their handles bare. A walk is used as before.

### Changed

- Under the aegis pack on aegis 0.2.1: the lazy automaton's arrays are placed in its line-aligned memory through one checked conversion (the memory's declared alignment at compile time, each part's offset asserted); a pattern's in-place capacities are read from `match.Storage`'s type, not from storage still undefined; `normal.Ordered` and `Set.Prefixes`, which public functions take, are public types. Escapes that named no reason the pack knows, or suppressed nothing, are gone.

## [0.2.5] - 2026-10-24

### Changed

- Development: the lint gates the aegis pack, glint's A001-A005.
- Development: the suite runs under the release tier's hardened profile (`bay hardened`, `bay hardened-fuzz`, `bay hardened-tsan`).
- Pins aegis 0.1.17.

## [0.2.4] - 2026-10-15

### Added

- `gitignore.parsePattern`: one pattern as given, git's `parse_path_pattern`, with none of an ignore file's line grammar (no comment, trailing spaces or CR); `parseLine` is that after the line's own steps. What `git clean -e` and `git ls-files -x` add.

## [0.2.3] - 2026-10-14

### Changed

- Pins aegis 0.1.8.

## [0.2.2] - 2026-10-13

### Changed

- The tests take shakedown as bay gives it, with no `.aegis = .consumer` or `useAegis` binding: bay gives a graph one aegis, so shakedown's is this package's.

## [0.2.1] - 2026-10-12

### Changed

- Pins preflight 0.3.4 and shakedown 0.2.5.

## [0.2.0] - 2026-10-11

### Breaking

- sweep is developed with [bay](https://github.com/pedronaugusto/bay): preflight and shakedown are dev dependencies, and the tests, example, checks and benchmarks are the development build's (`bay test`, `bay bench`). A project that depends on sweep fetches only aegis, as before.
- `Set.Builder.add`, `Set.first`, `Set.last` and `Set.Ancestors.Step.last`
  return `Set.Index` instead of raw `u32`; `Set.all` appends to
  `std.ArrayList(Set.Index)`. Use `index.raw()` at caller array boundaries.
- `Set.len` returns `Set.Count`, and `Set.Cache.Options.capacity` takes
  `Set.Bytes`; construct byte capacity with `Set.Bytes.fromRaw`.
- `Set.Builder.build` returns named `Set.BuildError`, including
  `PatternTooLong` when combined construction arithmetic or the emitted
  program exceeds its limit.
- Runtime dependencies now include the std-only aegis safety library.
- `sweep.glob` and `sweep.walk` are no longer build modules: the package
  exposes the one module `sweep`, and both are namespaces in it. Code that
  imports `sweep` is unchanged (`sweep.glob.Pattern`, `sweep.Walk` and every
  other path stay); code that did `b.dependency("sweep", ...).module("sweep.glob")`
  or `@import("sweep.walk")` imports `sweep` and uses `sweep.glob` or
  `sweep.walk`.

### Added

- `sweep.glob` (pure computation) and `sweep.walk` (filesystem expansion) are
  namespaces of the `sweep` module, and `sweep` reexports their names. A
  program that only matches never analyses the walk.
- Distinct program positions, source-byte offsets and allocation element counts;
  ranged accept encoding and all-mode checked construction/capture arithmetic.
- Check individual, combined and tagged construction arithmetic in every mode;
  report combined-program exhaustion as `PatternTooLong` and preserve entry
  issuance after a failed add.
- Optional NFC scalar matching, parsed literal and class normalization, and the
  allocation-free `Composed` iterator using Unicode 18 data.
- Refuse normalized class members that remain several scalars.
- An alternate separator spelling for native path syntax.

### Changed

- The Smith fuzz tests are shakedown `check` properties.
- A `Set` of at most 32 entries per reading that literal strategies and the direct reader decide answers `any`, `first`, `last` and `all` by asking the entries one at a time, stopping where the mode has its answer; the hashed tables and the lazy DFA serve larger sets, `ancestors` and `leadsTo`. Twelve attribute-style entries cost 76 ns a path in `all` where they cost 215, and 7 in `any` where they cost 155; thirty ignore-style entries cost 135 where they cost 196.
- `**/lit/**` and `**/*` (a lone `*` at any depth) are decided by a literal comparison, as `**/lit` and `lit/**` are; the first searches a block of the subject at a time.
- `Set.Cache.Options.capacity` is the most a reading's cache takes, no longer at least 64 KiB: a reading takes 8 KiB and 2 KiB an entry at most, and one with no automaton takes nothing, all in one allocation. Making a cache for a small set cost 1.7 to 8 microseconds, mostly a mapping of memory it never used, and costs 30 nanoseconds.
- Building a `Set` takes a quarter to a third less time from thirty entries up, as the unit classes of a program are split once for each literal it holds, and 0.3 microseconds more (1.06 to 1.37) for three entries, the price of the list a scan keeps.
- Ordinary epsilon closure skips extglob cycle tracking, and NFA steps fold a unit once across all active threads.
- DFA construction reuses canonical unit representatives; ordinary parsing skips disabled numeric, extglob and capture work.
- Direct matching consumes standalone component stars before general execution and scans each remaining component's star segments with one local bound.
- Plain compiled byte patterns reuse validated direct execution; fixed-width star tails and basename prefixes avoid DFA construction.
- Small compilations use stack construction, and Sets hash component prefixes, including patterns longer than `Pattern.max_units`.
- One-shot literal rejection skips dialect setup when the first byte decides the result.
- CI gates glint's A004 (raw aegis scalar operations) and Z026 (a discarded error) through the `glint` object of `ci/preflight.json`, over source, tests, benchmarks, examples and CI programs; the retired exception files are gone.

- `foldCase` exposes the Unicode 18 default simple scalar mapping used by
  `Case.unicode`, so filesystem consumers share one case-folding owner.

- `Walk` and `expand`: Pattern/Set filesystem expansion with invariant-base traversal, pruning, hidden-entry and symlink policies, cycle checks and global lexical ordering.
- `Syntax.editorconfig`, signed 64-bit numeric intervals, regular extglobs and Unicode 18.0.0 simple folding with `Case.unicode`.
- `Pattern.captureCache` and `Pattern.captures`: optional capture execution with reusable per-thread scratch and byte offsets.

- `match(pattern, subject, options)`: whether a glob matches a whole subject, with no allocation, in time linear in the subject.
- `Syntax` with the presets `git`, `git_text`, `glob` and `posix`, and the fields `separator`, `globstar` (`off`, `component`, `anywhere`), `escape`, `brackets`, `braces`, `unit` and `leading_dot`; `Case` with `sensitive`, `ascii` and git's `ascii_git`; `Options.anywhere`; `Diagnostics` for a refused pattern.
- `Pattern`: compiled once, up to `Pattern.max_units` units, with `matches`, `ancestor`, `leadsTo` and `base`; queries share nothing between threads.
- `Set`: many patterns in one pass, with `any`, `first`, `last`, `all`, `ancestors` and `leadsTo`, directory-only entries, and a per-thread `Set.Cache` whose `stats` count states, clears and fallbacks.
- `gitignore.parseLine`: one line of an ignore file, read as git reads it.
- `isSpecial`, `literalPrefix` and `escape`.
- Pins aegis 0.1.0.

[Unreleased]: https://github.com/pedronaugusto/sweep/commits/main
