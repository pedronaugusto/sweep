# Architecture

sweep owns glob syntax and matching. Its runtime closure is sweep → aegis and
xenoglyph (Unicode data, the family's one owner of it) → std: foundational
leaves only, so a tool may build on sweep.
Matching,
captures and Unicode transforms are pure computation; filesystem expansion is
an optional layer above them that accepts the caller's `std.Io` per call.
git's ignore-file precedence is sweep's (`ignore`, an optional layer
reading files through the caller's `std.Io`); filesystem identity, root case
policy and locale rules belong to callers. Callers choose equivalence options; sweep applies them after
parsing syntax, because rewriting glob text can change its language.

This describes the implementation in this repository. Change it with the code
when an owner, invariant or decision changes. The public cut and family-wide
validation remain work in progress; this document does not declare a release
or a performance target met.

## Layers and owners

[ci/layers.zig](../ci/layers.zig) checks the production import graph. Layers
below are ordered from lowest to highest; imports stay within a layer or go
downward. Paths are under `src/`. Tests have their own dependency graph;
shakedown and preflight are development dependencies, outside what a consumer
fetches. The package is one build module, `sweep`, with the namespaces
`sweep.glob`, `sweep.walk` and `sweep.ignore`. A second module would buy
something only if a part had dependencies other users should not fetch or must
not link something, and no part does: aegis is the package's, and the walk and
the ignore stacks add only `std.Io`, which Zig analyses where a program names
it. A program that only matches therefore never compiles either, and `zig build
check-freestanding` proves the matching calls build for wasm32-freestanding. The
layering below is enforced at file level by [ci/layers.zig](../ci/layers.zig),
not by module boundaries.

| Layer | Files and responsibility |
|---|---|
| Units and syntax | `syntax.zig` owns dialects, options and diagnostics; `unit.zig` decodes bytes/scalars and distinguishes malformed bytes; `unicode.zig` owns simple case folding over xenoglyph's table. |
| Normalization | `normal.zig` owns allocation-free canonical composition and original byte boundaries. |
| Classes | `class.zig` owns bracket membership and folded ranges. |
| Automaton | `program.zig` owns Thompson instructions, construction scratch, contexts and the shared subject reader. |
| Parser, execution and literals | `parse.zig` owns grammar and emits instructions; `integer.zig` compiles decimal intervals; `nfa.zig` simulates the program; `direct.zig` reads eligible byte patterns; `strategy.zig` recognizes literal strategies; `helpers.zig` owns syntax helpers. |
| One-shot, DFA states, hashed and scanned literals | `match.zig` owns one-shot stack scratch; `capture.zig` owns tagged execution; `dfa.zig` builds unit partitions and states; `tables.zig` owns literal indexes; `scan.zig` owns the entry list a small reading is asked one by one. |
| Compiled patterns and lazy DFAs | `pattern.zig` owns a compiled Pattern; `lazy.zig` owns set automata and their mutable DFA caches; `relative.zig` reads a walk's paths that hold `.` or `..`. |
| Sets | `set.zig` owns entry order, immutable partitions and query aggregation. |
| Line grammar | `gitignore.zig` parses a borrowed line. |
| Input | `input.zig` is the one reader of the caller's files: an ignore file held to a stated limit, opened through a link or refusing one. |
| System | `system.zig` asks what `std.Io` has no call for: the file system a directory is on, and Windows' hidden attribute. |
| git's configuration | `gitconfig.zig` reads the three settings of a git configuration file that say which ignore rules hold. |
| Repositories | `repository.zig` finds the repository a directory is in, its common directory, and what its configuration says of ignore files. |
| Ignore stacks | `ignore.zig` stacks files as git's `dir.c` does: one `Set` and cache per level, ranked by group (files, directories, command line) and then by the order added, an excluded parent deciding. It reads its files through `input.zig`, an in-tree file with no follow. |
| Glob facade | `glob.zig` exposes pure computation as the namespace `sweep.glob`. |
| Walk's terms | `walk/options.zig` holds what a walk is asked and what it answers: matcher, options, guide, entry, failure. `walk/Listing.zig` reads one directory's names in the order asked. |
| Walk's decisions | `walk/Judge.zig` decides about each name: what it is, whether it is returned, whether it is entered, and where a directory's walk stands. It reads patterns and sets through `glob.zig`, asks an ignore stack, tells a refused link by `input.zig` and decides paths with `.` or `..` by `relative.zig`. `walk/Paths.zig` owns collected results. |
| Depth first | `walk/Descent.zig` owns the directories a depth-first walk stands in; `walk/Collected.zig` the entries of one in lexical order. |
| Walk on tasks | `walk/Parallel.zig` owns the tasks, the directories waiting and the entries waiting. |
| Walking | `walk.zig` owns the depth-first walk and `expand`, and is the namespace `sweep.walk`. |
| Public facade | `sweep.zig` is the module root: it exposes `glob`, `walk` and `ignore` and reexports the common names of the first two at the root, without becoming their state owner. |

`Pattern` owns its compiled program and copied source. Its ordinary queries use
local scratch, so threads share no mutable matching state. `Set` owns immutable
strategies and programs, partitioned by subject reading (units, normalization,
case, separators and leading-dot policy). Entries share primary and alternate separators;
an incompatible boundary grammar returns `SeparatorMismatch`. Each concurrent query
owns a separate `Set.Cache`, which must not outlive its Set. Insertion order
sets entry indices: `first` takes the lowest, `last` the highest, and `all`
returns ascending indices. Proper ancestors count as directories; `dir_only`
entries do not match files. Negation and include/exclude policy stay with callers
because different users require different precedence rules.

`Walk` borrows its root and matcher (including a dedicated Set cache), owns
traversal buffers and directories, and accepts Io per call. A returned path is
borrowed until the next call or teardown; `expand` returns owned paths instead.
Walking starts at a pattern's literal base, or at the `.` and `..` it starts with
where the pattern folds case or composes and so matches other spellings of the
rest. It prunes with `leadsTo`, supports filesystem or lexical order, and checks
resolved ancestor paths for directory-symlink cycles when following links. I/O failures propagate except explicitly skipped missing
entries and links that lead nowhere. With `Options.ignore` a walk reads each directory's
ignore files through the handle it holds, pushes them as it enters and pops them
as it leaves, and neither returns nor enters an excluded entry; a pattern's
invariant base still has its ancestors' files read, and an excluded base yields
nothing.

A directory's `.` and `..` are no entries, so a walk tries both itself in each
directory, when some component of the matcher is written so (`relative.writes`,
decided once; no other walk pays for it). As in zsh, and bash since 5.2, only
the literal finds one, and `*/../*.c` alone, never `**/*.c` beside it in a set, matches what
is found through it. `Pattern.matches` compares text, where `*` matches the name
`..`, so paths that hold one are decided by `relative.Reader`: the same program
simulated with its wildcards closed for that component, and in a set over the
entries that write one alone. Each step spends a literal of the pattern, which
ends the walk; a repeated group could spend one again, so a path holds at most
as many as the pattern has dots. A step is no link, so a cycle is looked for
among the directories entered since the last one. The ignore stack is asked
about the path with `.` and `..` resolved: a directory's file decides for what
is below it and for nothing reached through its `..`. A `..` that leaves the
walk's root, or a directory that was reached by a link, stays in that path,
since its name is not known; a level of group `directory` is asked about no
path that starts with a `..` below its base.

## Where a walk goes, and what it says

One struct decides for every walk, `walk/Judge.zig`: it takes a name a
directory lists and answers whether it is returned and whether it is entered.
The depth-first walk and the one on tasks differ only in who reads which
directory when, so they return the same entries by construction.

**The entry says what was already read.** `Entry.kind` is what patterns and
ignore rules ask, a directory or not; `Entry.file_kind` is the file system's own
answer (a link, a socket, a device), which the listing gives for nothing.
`Entry.link` says that the name is a link, which `file_kind` cannot once the
link is followed. `Entry.depth` counts the names in the path, so 1 is a name in
the directory given; `Options.depth` bounds it at both ends. A directory at the
greatest depth is not opened.

**The caller decides through one guide.** `Options.guide` is a pointer and a
table of two functions, either of which may be absent. `enter` is asked about
each directory before it is opened, whether or not the directory matches; a loop
over entries could not prune one that does not. `failed` is told the path, the
error and what was being done, and answers whether the walk ends the call with
the error or goes on. It serves `next`, `expand` and the walk on tasks alike,
where a `skip` call between two `next` calls would serve only the first. With no
guide everything is entered and every failure is returned, as before.
`OutOfMemory` and `Canceled` are about no path: they are always returned.

After a failure the walk goes on past it. A directory that could not be read to
its end is left with what was read of it, and one that could not be opened is
still an entry, returned after its failure. Asking again used to read the same
failing directory without end, and lost the entry.

**Order.** `Order.siblings` sorts one directory at a time by the caller's
function, `Order.by_name` by name. It holds the names of the directories the
walk stands in and nothing else, where `lexical` holds every match. It is a member
of the order, not an option beside it, because a walk has one order.
`contents_first` returns a directory after everything below it, its handle
closed, so the caller may remove it. In lexical order a directory then sorts as
the end of what is below it.

**One file system.** `same_file_system` compares each directory opened with the
one the walk was given. A mount point is returned and not entered, as `find
-xdev` does. The number comes from the open handle (`system.zig`), so nothing can
be mounted between the question and the walk. std's `Stat` has no such number.

**Windows' hidden attribute** is an option of its own, `hidden_attribute`,
because std's listing drops it: each entry that would be returned or entered costs
a query, and `hidden = false` alone keeps meaning a leading dot everywhere.

## A walk on several tasks

`walk.Parallel` is a walk whose directories are read by tasks of the caller's
`std.Io`, started with `Group.concurrent`. The caller takes entries from it one at a time with
`next`, as from a `Walk`, so its code runs on one task; only a guide is called
from several. aegis supplies the guarded state and the conditions; it has no group
of tasks, and std's `Io.Group` is one: nothing is added to it.

A directory waiting to be read is a node: its own name and a link to the node
above. A task takes the newest node, opens it, reads it to the end, and hands over what it found: a
batch of entries for the caller, and the directories found as new nodes. Both change hands in one
step under one lock, the entries first. That is the order promised: a
directory comes before anything below it, or with `contents_first` after all of it, counted by
what is unfinished below each node; names of one directory keep the order asked among
themselves, but for a directory that waits for its contents; and nothing else is ordered.
`Order.lexical` reads everything, then sorts, and equals the depth-first walk's.

Bounds, each the caller's:

- `max_open` directories stay open for the ones waiting below them. Past it, a
  directory is closed when read, and what waits below is opened name by name from
  the nearest one still open, no component through a link unless links are
  followed. Beside those each task has at most three open.
- `waiting_entries`: past it tasks stop reading until the caller takes some. It
  is looked at after each batch, so each task may put one more on top.
- `waiting_directories`: past it a task reads what it finds itself, depth first,
  before it goes on, as a `Walk` does, with one open directory a level. A
  tree that wide and that deep costs handles instead of memory; no entry is
  lost, and no walk fails for being large.

A stack of ignore files is asked by one task at a time. So each task has a stack of its own whose levels
borrow the compiled sets, which are immutable, and hold a cache each. A node owns
the levels of its own directory's files, read once by whoever opens it. A task that takes a node
drops the levels of the directories it left and borrows those it came to: for a
sibling, one level.

`deinit` cancels the group and waits for it, then frees what was waiting. Where
the `Io` can start no task (`ConcurrencyUnavailable`), `next` reads the directories itself.
Memory running out is reported once by `next` and costs the directory being read,
as the error of a depth-first walk does; the others go on.

## Ignore stacks

`sweep.ignore` is git 2.56.0's `dir.c` precedence, one engine for relic,
lookout, hold and any walker. A `Stack` holds levels in the order added, one
per file or pattern list, each a compiled `Set` with its own cache. A level
belongs to a `Group`: `file` (`core.excludesFile`, then `info/exclude`),
`directory` or `command_line`. A higher group wins whatever the order added;
within a group the later level wins, so a deeper directory overrides a
shallower one; within a level the last matching line wins.

`match(path, kind)` decides a path alone, its parents left to a walk.
`matchPath` finds the levels of each directory above the path by their base and
advances each once over the path (`Set.ancestors`): an excluded parent decides,
and a `dir/*` parent is not excluded. Both return a
`Match` whose `Origin` (source, one-based line, the line as `check-ignore -v`
prints it, `negated`) names the line that decided. `mark` and `popTo` drop a
directory's levels as a walk leaves it. `Checker` answers one path at a time
outside a walk (a watcher, a checkout): it reads each directory's files the
first time a path below it is asked about, shallowest first, never inside an
excluded directory nor through a link, and counts a directory read only once
its files were read or found absent, so a question that failed, or came before
the directory did, asks again. `forget` lets go of a directory that changed and
of all below it, whose levels would otherwise have come before its own when it is
read again; the levels the stack came with stay.

- One `Set` per level, not one for the stack: a walk pushes and pops levels,
  and a single set would be rebuilt at every directory.
- A walk asks `match` alone while its levels stand, so a level it adds holds no
  tables, automaton or DFA cache where the scan answers (`set.buildWhole`);
  `matchPath` asks such a level about each prefix as a path of its own. Every
  other level is built for both.
- Each level owns its cache, and one thread asks a stack at a time; another
  thread builds its own. A shared, locked stack would serialize every question.
- Paths are `/`-separated and relative to the stack's root; a level's patterns
  are relative to its `base`. Nothing resolves `..`: a directory's level says
  nothing about a path that starts with one below its base, and the other
  groups' lines hold wherever a path leads.
- The stack reads its files through the caller's `Io`, at most
  `Options.max_file` (git's 100 MiB). A directory's files are opened without
  following a link (`Links.refuse`), as git refuses an in-tree link; the global
  files follow theirs. A file that cannot be read fails, or under
  `Unreadable.skip` counts as absent and is listed in `Stack.skipped` with its
  reason, as git warns and goes on. Nothing is dropped silently.
- A UTF-8 byte order mark at the start of a file's text is passed over, as git's
  `skip_utf8_bom` does; one anywhere else, or in a pattern a caller gives, is
  part of the pattern.
- A line sweep refuses as `InvalidPattern` is left out of its level: git's
  wildmatch aborts on it, so it never matches there either.
- A line is of any length, as git takes it: the level's `Set` holds it, and what
  one compiled `Pattern` keeps on the stack (8192 units) is no limit here.
- A plain stack knows no repository: a caller adds the files above its root as
  levels, or makes the stack with `initRepository`.

### A repository's rules

`Stack.initRepository` makes the stack git uses for a directory. The order is
gitignore(5)'s, lowest first, and `dir.c`'s `setup_standard_excludes`:
`core.excludesFile`, `$GIT_DIR/info/exclude`, then the `.gitignore` of every
directory from the top of the work tree down. A command line's patterns, added by the
caller, win over all.

- The repository is the nearest directory at or above the one given that holds a
  valid `.git`: a directory, or a file that names one (`gitdir:`), as in a linked
  work tree or a submodule. `info/exclude` and the configuration come from the
  common directory (`commondir`), as gitrepository-layout(5) has it.
- Levels are relative to the top, so the stack holds `tree`, the place of the
  directory given below it. A `Walk` or `Checker` of that directory puts it before
  every path it asks about. A `..` at the walk's root has a name then, and
  leads to a directory whose rules are known.
- Files inside an excluded directory are not read. A walk that starts in one
  returns nothing: git lists nothing there.
- `.git` itself, at any depth, is excluded with no line to name: `dir.c` passes
  over it before it asks any rule.
- Which global file: git's configuration says (`core.excludesFile`; a path after
  `:(optional)` only where something is there), else
  `$XDG_CONFIG_HOME/git/ignore`, else `$HOME/.config/git/ignore`.
  Read are, in git-config(1)'s order, the system file the caller names, `git/config` of the
  configuration home, `~/.gitconfig`, the repository's `config` and, where
  `extensions.worktreeConfig` is set, `config.worktree`; `include.path` is followed. From them come
  `core.excludesFile`, `core.ignoreCase` and that extension, nothing else.
- The caller hands in the home directory, the configuration home and the system
  file: a library reads no environment, and git's system file is where its build put
  it. No program is started. `includeIf` is not followed, since its conditions ask
  about branches and remotes, nor are `GIT_CONFIG_*` variables: a caller who has git's own answer hands in
  `excludes_file`.
- The search goes up to the root, across mounts; git stops at one unless
  `GIT_DISCOVERY_ACROSS_FILESYSTEM` is set. A repository inside the tree is walked as any
  directory, by the outer rules.

Tests transcribe git 2.56.0's t0008 and t3001 matching cases, `check-ignore -v`
origins included; a fuzz target holds a stack to git's walk over its lists and
any bytes to a decision or a named refusal; every allocation is failed once.
`bench/` walks a generated tree with an ignore file in every directory.

## Matching and bounds

Plain byte patterns can run directly from their text. An early subject mismatch
still validates unread syntax, so a malformed pattern cannot become valid
because the subject differs. The direct reader retains component bounds while
scanning star segments to avoid repeated separator searches. Its bounded
component/globstar retries do not introduce recursive or exponential search.

Other patterns compile to a Thompson NFA. Braces are alternation, not expansion
into strings. Ordinary epsilon edges point forward and close in index order.
Regular extglob repetition emits backward edges, marked on the program; only
these programs need visited-context tracking and closure rewinds. Contexts
retain separator and globstar-boundary meaning across alternatives. Each
`(node, context)` closes at most once per input position, giving an asserted
O((n + 1) * m) bound for n subject units and m states, with a fixed context
factor. Parser groups use an explicit stack; matching and parsing do not recurse.

Subject units fold once per NFA step, across all active threads. Raw units stay
available for separator and leading-dot checks: a folding alias cannot become
a separator. DFA partition refinement similarly computes each representative's
canonical unit once. The parser omits optional numeric/extglob/capture checks
when those features are disabled, using the same grammar with compile-time
selection rather than a second parser.

Compiled Patterns use literal strategies, fixed-width star tails or validated
direct execution where eligible. General patterns use an eager DFA capped at
64 states and a bounded transition table, then NFA fallback. Sets hash eligible
exact paths, basenames, extensions, prefixes and suffixes, and run the rest as
one lazy DFA per reading. A single eligible remaining entry can run directly;
its program remains available for ancestor and pruning queries.

A reading of at most 32 entries, each decided by a literal strategy or the
direct reader, is scanned instead: `any`, `first`, `last` and `all` ask its
entries one at a time in insertion order and stop where the mode has its
answer (`last` asks from the end). That costs the entries, a few nanoseconds
each, where the hashes and the DFA cost a step per subject byte, about the
price of asking forty to fifty entries on a path of thirty or forty bytes;
past 32 the tables win. The tables and the
automaton remain for `ancestors` and `leadsTo`, which follow a prefix at a
time. Both executors answer from the same compiled entries, and the tests
compare them with each other and with one compiled pattern per entry.

A Set cache allocates once, at initialization, one block per reading that has an
automaton and nothing for one that has none. A reading takes only what its
entries can use, 8 KiB and 2 KiB an entry (several times the states the measured
sets reach), at most the capacity named, so a small set costs a small cache
whatever the caller allows; however little is named, a few of the largest states
fit, and the scratch that builds them stands beside. Exhaustion clears DFA
states; more than three clears in a query with excessive state construction
switches that query to NFA simulation. Capacity changes speed, never answers or
the bound. Statistics record states, clears and fallbacks. The engine allocates
nothing after scratch setup; `Set.all` can grow the caller's output list.
One-shot scratch is bounded (1024 units, 64 classes and further range/group
limits); `Pattern` accepts up to 8192 units. Exhausted construction scratch
returns `PatternTooLong`; larger patterns use an allocated Set rather than
unbounded stack storage.

## Dialects and exact defaults

Orthogonal Syntax fields specify separator, globstar, escape, brackets, braces,
units and leading-dot behavior, with additional editorconfig/extglob options.
Presets name combinations without adding hidden matching rules. `globstar` is an
enum (`off`, `component`, `anywhere`) because component and unrestricted
cross-directory stars are different languages. `Options.anywhere` is another
thing: gitignore's basename rule for separator-free patterns. `a/**` matches
`a/`, never `a`. Paths retain their spelling: dot components and duplicate
separators are not collapsed. An optional `alternate_separator` is recognized by
the parser and subject reader; callers need not rewrite syntax to supply native
separators.

Default options use `Syntax.git`, byte units, sensitive case and exact
normalization. `Syntax.git_text` removes the separator restriction.
`Case.ascii_git` preserves git's case-fold quirks: escaped letters and bracket
members compare unfolded against folded subjects, while ranges retry with
upper-case subjects. `Case.ascii` folds consistently throughout syntax instead.
Where git aborts on malformed syntax and returns no match, sweep returns
`InvalidPattern` with optional byte-offset diagnostics. Callers can map that
error to no match. Optional Unicode behavior never changes git defaults.

Regular extglobs support `?()`, `*()`, `+()` and `@()`, with nesting and empty
alternatives; complement `!()` is refused. The editorconfig preset adds root
and basename anchoring, literal singleton braces and signed 64-bit intervals.
Intervals compile into decimal digit blocks instead of enumerating values,
keeping construction independent of the size of the numeric interval.

## Unicode composition and case ownership

The Unicode 18.0.0 data for canonical composition and default simple case
folding is xenoglyph's, the family's one owner of Unicode data: combining
classes, canonical decompositions and primary composites (`xenoglyph.normalize`),
and the C/S folding with each scalar's orbit (`xenoglyph.case`). sweep keeps what
a glob needs of its own: composition that keeps original byte offsets and
malformed bytes, and bracket ranges closed under folding orbit by orbit
(`nextFolding`). The UCD's `NormalizationTest.txt` and `CaseFolding.txt` remain
sweep's tests of both. `Composed` exposes the same
composition iterator; `foldCase` exposes the same single-scalar mapping as
`Case.unicode`. Simple folding implies UTF-8 units, without expanding characters
or applying Turkic/locale mappings. Folding alone does not normalize.

`Options.normalization = .nfc` canonically composes pattern and name alike and
implies scalar reading. The parser composes literal runs and bracket members
after recognizing grammar, retaining wildcard, group and separator boundaries.
A bracket taken literally for the separator it holds is part of those runs.
Escapes quote syntax and participate in their literal run's composition.
`[é]` and `[e` followed by U+0301 `]` each match either spelling of é and never
plain e. `?` consumes one composed scalar, not one byte or one grapheme.
Ranges use composed endpoints and negation tests composed class membership.
A member that remains multiple scalars after NFC is rejected at pattern compile
with `InvalidPattern` and diagnostic `multi_scalar_member`; silently treating
its decomposition as alternative class members would accept different names. That
is decided once its bracket is known to close: a lenient one that never does is
literal text.
Composition precedes optional case folding in the shared reading path.

Canonical decomposition is complete, with stable canonical ordering, composition
blocking/exclusions and algorithmic Hangul decomposition and composition.
Malformed UTF-8 bytes remain distinct non-scalar units and segment barriers.
Compatibility decomposition and full case-fold expansion are outside this API.
The iterator retains original byte offsets; outputs reordered within one segment
share that segment's original end, so captures never split a composition.

A fixed 256-class bitset and at most 255 stable scans order each combining
segment. Scratch is constant and work linear in input length with a bounded
Unicode-class factor, even for arbitrarily long combining runs. No truncation,
stream-safe insertion or combining-length limit changes accepted names.
Automata retain their stated bound. NFC disables byte-literal strategies that
could split a scalar; entirely ASCII NFC can use exact hot loops after an ASCII
check. The exact reader remains the default.

Filesystem callers choose equivalence from measured root policy and keep
canonical kernel spelling and identity. Unicode default folding alone does not
establish filesystem identity. This boundary keeps one owner for Unicode data
and one owner for glob grammar without moving filesystem policy into sweep.

## Captures

Captures build a separate tagged program on demand; ordinary matches carry no
capture histories. The caller owns reusable scratch per concurrent query and
keeps its Pattern alive. Ordered Pike execution chooses the first successful
alternative and greedy repetitions. Results are original subject byte offsets;
unselected captures are null, participating empty captures have equal endpoints,
and repeated items retain their last participating iteration. Scratch is
O(states * captures); history copying adds O(captures) per visited state.

## Validation contract

Committed vectors and independent dialect oracles compare matching engines;
git differential cases protect exact defaults. The complete committed Unicode
18 normalization corpus checks canonical equivalence, including exclusions,
Hangul and combining-order cases. Syntax-aware NFC cases check classes, ranges,
negation, escapes, wildcard boundaries, malformed bytes, folding, mixed-policy
Sets, ancestor/capture offsets and long combining runs. Shakedown supplies
seeded generators, allocation-failure checks and I/O faults. Deterministic tests
protect matching bounds, scratch ownership, cleanup and query allocations.
Benchmarks live separately in `bench/`; CI compiles them and never uses elapsed
time as a correctness threshold.

## Safety boundaries

Aegis supplies distinct program positions and original source-byte offsets for
parser frames. Set entry identities (`Set.Index`), entry counts (`Set.Count`) and
cache byte capacity (`Set.Bytes`) are separate domains; typed results cross the
public boundary, while validated dense indices stay raw inside query kernels.
An index belongs to its Set: the tag distinguishes domains, not Set instances
or lifetimes. Caches still borrow their Set and require caller synchronization.

Construction bounds (`parse.bounds`) count Nodes, Classes, Ranges and Frames
separately, from what a pattern's text opens: brackets that can close, groups,
and numeric intervals by their decimal width, an escaped opener opening nothing.
Arithmetic is checked in all build modes before allocation. What the ranges of a
folded class bring in cannot be told from the text, so their list alone grows
(`parse.parseGrowing`), and the bracket that ran out is read again; one-shot
scratch stays fixed. Estimates may exceed the packed instruction address space;
accepted patterns retain their meaning. Emission enforces the actual node
limit, and `PatternTooLong` rejects an exhausted combined program.
Combined-bound failure leaves the
previous bound unchanged. A failed Set build still follows its documented entry
consumption contract. Capture-history sizing uses checked multiplication before
allocating its state-by-capture matrices. Accept indices use a ranged integer
before packing the directory bit into the instruction operand.

Raw scalars remain in three classes of sites:

- Measured boundary: parser/builder slice cursors, NFA/DFA/cache states, private
  set/table query indices and capture histories operate on validated programs,
  slices and dense entry order. Inner loops preserve the packed scalar form.
- Safe type internals: a four-byte instruction operand changes meaning with its
  Op; construction validates every domain before the executor reads it. Aegis
  scalar factories accept ABI integer widths, so a 28-bit enum would not fit
  this packed representation. Widening every instruction would change its cost.
- Design or no danger: signed interval endpoints are checked by `parseInt`,
  descending ranges are refused, and decimal magnitude steps remain within the
  signed endpoint magnitude. Capture ordinals are privately issued by the
  bounded compiler. Interned decimal classes and single-entry strategies never
  cross numeric domains. Diagnostics/capture endpoints report only original
  source/subject bytes. Unicode scalars, combining classes and source cursors
  are separate fields bounded by their tables or borrowed slice.

There are no secrets, locks beside shared data, or foreign numeric identities in
the pure matcher. A line of an ignore file carries aegis's input marker until
`ignore.zig` has parsed it, the directories a walk opens are aegis's `own.Dir`,
and a DFA cache is one `parts.Block`. A pattern's text is validated by the
parser itself.

The lint reads the sources, tests, benchmarks, examples, CI drivers and build
script. Beside the rules preflight gates by default,
[ci/preflight.json](../ci/preflight.json) names four that must fail the check
whatever those defaults are: a function in `src` over the length limit (P003), a
reach into the state of one of aegis's types (A001), such a type's bare value in
arithmetic (A004) and, outside tests, a discarded error (Z026).
[glint.json](../glint.json) names the one input seam and the std declaration
sweep never calls, `Io.async`: the caller owns asynchronous work.
Compile-failure checks hold the public domain distinctions.
