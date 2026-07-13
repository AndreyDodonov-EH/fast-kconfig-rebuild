# How `fast_kconfig_rebuild.sh` works

Changing one Kconfig *value* (a buffer count, a stack size, a timeout) in a
Zephyr project normally triggers a full rebuild — ~40 s on a typical
real-world application build of ~560 translation units. This script does the
same change in ~4 s by patching the generated config files in place and
rebuilding only the objects that actually use the changed symbols.

Measured on real builds:

| Change | Full rebuild | This script |
|---|---|---|
| `CONFIG_NET_PKT_RX_COUNT` (real-world app, 560 TUs, ARM cross-build) | ~40 s | 3.6 s (3 objects) |
| `CONFIG_MAIN_STACK_SIZE` (same build; symbol used via kernel headers) | ~40 s | 13.7 s (44 objects) |
| `CONFIG_NET_PKT_TX_COUNT` (`samples/net/sockets/echo_server`, native_sim, 254 TUs) | ~15 s | 1.0 s (3 objects) |

## Why a one-line Kconfig change causes a full rebuild

Zephyr's [Kconfig system](https://docs.zephyrproject.org/latest/build/kconfig/index.html)
merges your `prj.conf` (plus board/extra fragments) into `build/zephyr/.config`
at CMake configure time and generates `autoconf.h` from it. That header is
force-included into **every** translation unit via GCC's
[`-imacros`](https://gcc.gnu.org/onlinedocs/gcc/Preprocessor-Options.html#index-imacros)
option — you can see it on any command in `compile_commands.json`:

```
gcc ... -imacros .../build/zephyr/include/generated/zephyr/autoconf.h ...
```

So an edit to `prj.conf` costs you twice:

1. **CMake reconfiguration.** CMake-generated `build.ninja` contains a
   `RERUN_CMAKE` edge whose inputs include every conf and Kconfig file
   (via [`CMAKE_CONFIGURE_DEPENDS`](https://cmake.org/cmake/help/latest/prop_dir/CMAKE_CONFIGURE_DEPENDS.html)).
   A newer `prj.conf` re-runs the whole configure step (~15 s here).
2. **Mass recompilation.** The configure step rewrites `autoconf.h`; since
   every `.obj` depends on it, Ninja recompiles all of them — even though a
   value-only change affects a handful.

The Linux kernel solved exactly this in 2002: kbuild replaces the dependency
on `autoconf.h` with per-symbol empty files under `include/config/`, and
[`scripts/basic/fixdep.c`](https://github.com/torvalds/linux/blob/master/scripts/basic/fixdep.c)
rewrites each TU's dependency list to reference only the symbols it actually
uses (its header comment is the best description of the problem). Zephyr lost
this ability in the Kbuild→CMake migration — see
[zephyrproject-rtos/zephyr#4951](https://github.com/zephyrproject-rtos/zephyr/issues/4951),
closed in 2020 as "can't-fix". This script is a userspace approximation of
fixdep, using data the build has already produced.

## The pipeline

### 1. Detect what changed

The ordered fragment list is assembled the way Zephyr merges it
(`cmake/modules/kconfig.cmake`): the `CONF_FILE` fragments (`prj.conf` plus
automatic `boards/<board>.conf`), then `EXTRA_CONF_FILE` overlays — snippet
confs are routed through the same variable — then the file generated from
`-DCONFIG_*` command-line options and any `*.conf` dropped in the build root.
The lists are read from `build_info.yml` (`user-files` / `extra-user-files`;
the `files` key is unreliable — after a reconfigure with unchanged fragments
it records just `.config`), falling back to `CMakeCache.txt` on older Zephyr.
Board defconfig/revision layers below `CONF_FILE` are omitted safely — user
fragments always override them. `SHIELD` and `FORCED_CONF_FILE` fragments sit
in between and are *not* parsed, so if either is set and a change is
detected, the script falls back rather than patch a value that layer may own.

The merged view (last-wins — same rule Zephyr applies) is diffed against
`.config`, which records what the last real configure produced (including
`# CONFIG_X is not set` lines, parsed as `n`).

Each difference is classified:

* **int / hex / string value change** → eligible for the fast path.
* **bool/tristate flip** (`y`/`n`/`m` on either side) → structural: it can
  add/remove whole files from the build. Falls back to a normal `west build`.
* **symbol absent from `.config` entirely** → its Kconfig dependencies are
  unmet; the symbol is inert and there is nothing to rebuild. Skipped.

### 2. Map changed symbols to the objects that consume them

When Ninja runs GCC it collects header dependencies from the compiler itself
([`-MD`](https://gcc.gnu.org/onlinedocs/gcc/Preprocessor-Options.html#index-MD)
depfiles, ingested via
[`deps = gcc`](https://ninja-build.org/manual.html#ref_headers)) into a binary
deps log, `.ninja_deps`. The
[`ninja -t deps` tool](https://ninja-build.org/manual.html#_extra_tools) dumps
it: every object file, with the exact list of sources and headers its last
compilation read. That is ground truth for "which TU could possibly see this
symbol" — workspace-wide (Zephyr tree, all west modules), with header
indirection already resolved by the compiler.

The script greps every file appearing in that dump for the changed symbols
(word-bounded, so `CONFIG_FOO` does not match `CONFIG_FOO_BAR`) and marks an
object for rebuild if **any file it depends on** mentions a symbol. Two
exclusions keep this sound:

* Files inside the build directory are excluded from matching —
  `autoconf.h` and `.config` contain *every* symbol and would match all 560
  objects, defeating the purpose.
* The generated `zephyr/misc/generated/configs.c` also embeds every symbol
  (as `GEN_ABSOLUTE_SYM_KCONFIG(CONFIG_X, value)` absolute-symbol entries, so
  config values are visible in the ELF symbol table). It is patched and its
  object unconditionally rebuilt instead of participating in matching.

**Guard:** a changed symbol with *zero* matching files means its consumers
are not C code — Kconfig `default`/`range` expressions, generated linker
scripts, codegen reading `.config`. The fast path cannot handle those, so the
script falls back to a normal `west build` before touching anything.

### 3. Patch the generated files without waking Ninja

`autoconf.h`, `.config` and `configs.c` are rewritten in place with new
values, then restored to their exact prior identity:

```sh
tmp=$(mktemp)
mtime=$(stat -c %y "$file")     # full-precision timestamp
sed "$expr" "$file" > "$tmp"
cat "$tmp" > "$file"            # overwrite contents; same inode
touch -d "$mtime" "$file"       # restore mtime
```

Only the restored **mtime** matters to Ninja: it stats files by path and
considers an output dirty only when an input is *strictly newer*, so with the
old timestamp back
([`touch -d`](https://www.gnu.org/software/coreutils/manual/html_node/touch-invocation.html)),
nothing that depends on `autoconf.h` looks out of date. Writing through
`cat >` (not `mv`) additionally keeps the **inode** — not for Ninja, but so
the file retains its original permissions (`mktemp` creates `0600` files)
and tools that track files by inode (IDE indexers, clangd, inotify watchers)
see an edit rather than a delete-and-replace.

### 4. Invalidate exactly the affected objects

The marked `.obj` files are simply deleted. A missing output is
unconditionally dirty to Ninja, so those TUs recompile — against the patched
`autoconf.h` — and the change propagates naturally: rebuilt `.obj` → newer
static library → relink of `zephyr.elf`/`.bin`/`.hex`.

### 5. Freeze the conf files' mtimes

The user *did* edit `prj.conf`, which is an input of the `RERUN_CMAKE` edge.
Left alone, the next Ninja run would re-run the full CMake configure — the
40 s we are avoiding. So every fragment from `CONF_FILE` gets
`touch -r build.ninja`, setting its mtime equal to (not newer than)
`build.ninja`'s, which Ninja treats as clean.

Consequence: a later non-pristine `west build` will **not** re-merge the conf
files. That is consistent — the generated files already carry the new
values — and `west build -p` (pristine) resynchronizes everything from
scratch.

### 6. Run Ninja

Plain `ninja -C BUILD_DIR` finishes the job: recompile the deleted objects,
relink. Typical total: a few seconds.

## When you still need a real rebuild

The fast path is *value-propagation*, not a Kconfig evaluation. Three cases
are out of scope by construction (the script's header repeats them):

* **Kconfig-derived symbols.** If another symbol's `default` or `range`
  expression references the one you changed, its recomputed value would only
  come from a real Kconfig pass.
* **Consumers outside C compilation.** Generated linker scripts are
  preprocessed with config macros, and some codegen scripts read `.config`
  directly. The zero-consumer guard catches symbols consumed *only* this way,
  but not symbols with both C and non-C consumers.
* **Deleted conf lines.** Removing `CONFIG_X=…` from `prj.conf` should revert
  the symbol to its Kconfig default; the diff cannot see a removal. (If the
  removal is your *only* change, it self-heals: no fast path triggers, the
  conf file stays newer than `build.ninja`, and the next Ninja run does the
  normal CMake re-run.)

Rule of thumb: fast rebuilds for the edit-flash-test loop; `west build -p`
when one of the cases above applies, and always before a release.

**A note on ccache.** If your toolchain wraps GCC with
[ccache](https://ccache.dev/manual/latest.html), the mtime games do not fool
it: ccache decides by *content hashes* (in
[direct mode](https://ccache.dev/manual/latest.html#_the_direct_mode) it
re-hashes each include file listed in the manifest, and its
[inode cache](https://ccache.dev/manual/latest.html#config_inode_cache)
keys on ctime, which `touch` cannot restore — a rewrite always re-hashes).
The recompiled objects therefore see the patched `autoconf.h`. Verified here
without ccache; if your setup uses it, sanity-check one value end-to-end
(`nm zephyr.elf | grep CONFIG_YOUR_SYMBOL` — the `configs.c` absolute
symbols make the current value directly visible).

## Tools and options used

| Tool / option | Role | Docs |
|---|---|---|
| `ninja -t deps` | dump per-object header dependencies from `.ninja_deps` | [Ninja manual — extra tools](https://ninja-build.org/manual.html#_extra_tools) |
| `deps = gcc` / gcc `-MD` | how those dependencies got recorded | [Ninja manual — C/C++ header deps](https://ninja-build.org/manual.html#ref_headers), [GCC preprocessor options](https://gcc.gnu.org/onlinedocs/gcc/Preprocessor-Options.html) |
| gcc `-imacros autoconf.h` | why every TU depends on the config header | [GCC preprocessor options](https://gcc.gnu.org/onlinedocs/gcc/Preprocessor-Options.html#index-imacros) |
| `CMakeCache.txt` (`CONF_FILE`, `APPLICATION_SOURCE_DIR`) | authoritative fragment list & app dir of the build | [Zephyr application development](https://docs.zephyrproject.org/latest/develop/application/index.html) |
| `CMAKE_CONFIGURE_DEPENDS` → `RERUN_CMAKE` edge | why an edited `prj.conf` normally re-runs CMake | [CMake docs](https://cmake.org/cmake/help/latest/prop_dir/CMAKE_CONFIGURE_DEPENDS.html) |
| `touch -r` / `touch -d`, `stat -c %y` | freeze/restore mtimes Ninja compares | [GNU coreutils — touch](https://www.gnu.org/software/coreutils/manual/html_node/touch-invocation.html) |
| kbuild `fixdep` | prior art: per-symbol dependencies done soundly | [fixdep.c header comment](https://github.com/torvalds/linux/blob/master/scripts/basic/fixdep.c) |
| Kconfiglib `sync_deps()` | the never-integrated Zephyr-side half of the kbuild scheme | [Kconfiglib](https://github.com/ulfalizer/Kconfiglib) |
