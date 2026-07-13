#!/bin/bash
# This script is meant to considerably speed up builds in case of Kconfig value-only changes.
# It skips CMake reconfiguration and recompile of all TUs which don't depend on the value changed for value-only changes.
# E.g. if CONFIG_FOO=1 is changed to CONFIG_FOO=2, only TUs that use CONFIG_FOO will be recompiled.
#
# How it works:
# A prj.conf / Kconfig change is costly - CMake regenerates autoconf.h, so
# Ninja recompiles all TUs.(see e.g. compile_commands.json to see that every TU depends on autoconf.h)
# It results in a very slow build.
# This script instead patches autoconf.h,
# .config and generated configs.c in place preserving inode+mtime (Ninja sees
# nothing dirty), then rebuilds only the objects that actually consume the
# changed symbols — found via Ninja's compile-deps database, so consumers
# anywhere in the workspace (Zephyr tree, modules) are covered, including
# indirect use through headers.
#
# USAGE
#   Edit prj.conf (or any CONF_FILE fragment) as usual, then:
#     fast_kconfig_rebuild.sh BUILD_DIR
#
# Only int/hex/string value changes are eligible. Bool/tristate flips,
# new/disabled symbols and symbols without C consumers fall back to a
# normal 'west build' automatically.
#
# A FULL REBUILD ('west build -p') IS STILL REQUIRED FOR:
#   * Kconfig-derived symbols — other symbols whose default/range expressions
#     reference the changed one are not recomputed here.
#   * Symbols consumed outside C compilation — generated linker scripts,
#     devicetree and codegen scripts that read .config directly.
#   * Lines removed from prj.conf — the symbol keeps its old value here
#     instead of reverting to its Kconfig default.
# Day-to-day flash-and-test cycles are fine on fast rebuilds; run a pristine
# build when one of the cases above applies, and always before releasing.

# Note: Linux's Kbuild solved this in fixdep.c - https://github.com/torvalds/linux/blob/master/scripts/basic/fixdep.c
# They don't use single autoconf.h, instead one file per config.
# Zephyr lost it when migrating to CMake. And decided not to fix it: https://github.com/zephyrproject-rtos/zephyr/issues/4951
# This script is an attempt to provide user-level solution to the problem.

set -e

usage() {
    echo "Usage: $0 BUILD_DIR"
    echo "Edit prj.conf (or any CONF_FILE fragment) first; changes are auto-detected."
    exit 1
}

[[ $# -eq 1 ]] || usage
BUILD_DIR=$(realpath -m "$1") # relative paths resolve against $PWD

AUTOCONF_H="$BUILD_DIR/zephyr/include/generated/zephyr/autoconf.h"
DOTCONFIG="$BUILD_DIR/zephyr/.config"
CONFIGS_C="$BUILD_DIR/zephyr/misc/generated/configs.c"
CMAKE_CACHE="$BUILD_DIR/CMakeCache.txt"

cache_var() {
    [[ -f "$CMAKE_CACHE" ]] || return 0
    grep "^$1:" "$CMAKE_CACHE" | head -1 | cut -d= -f2-
}

APP_SOURCE_DIR=$(cache_var APPLICATION_SOURCE_DIR)
[[ -n "$APP_SOURCE_DIR" ]] || APP_SOURCE_DIR=$(dirname "$BUILD_DIR")
PRJ_CONF="$APP_SOURCE_DIR/prj.conf"

fallback_west_build() {
    echo "Falling back to normal 'west build'..."
    cd "$APP_SOURCE_DIR"
    exec west build --build-dir "$BUILD_DIR"
}

if [[ ! -f "$AUTOCONF_H" || ! -f "$DOTCONFIG" ]]; then
    echo "Build directory not configured (missing autoconf.h or .config)."
    fallback_west_build
fi

# Rewrite $1 with sed expression $2, preserving inode and mtime so Ninja does
# not consider dependents dirty.
patch_in_place() {
    local file="$1" expr="$2" tmp mtime
    tmp=$(mktemp)
    mtime=$(stat -c %y "$file")
    sed "$expr" "$file" >"$tmp"
    cmp -s "$file" "$tmp" || cat "$tmp" >"$file"
    rm -f "$tmp"
    touch -d "$mtime" "$file"
}

is_bool_val() { [[ "$1" == y || "$1" == n || "$1" == m ]]; }

run_ninja() {
    local start rc=0
    start=$(date +%s%N)
    ninja -C "$BUILD_DIR" || rc=$?
    local ms=$((($(date +%s%N) - start) / 1000000))
    if [[ $rc -ne 0 ]]; then
        echo "ERROR: ninja failed with exit code $rc"
        exit $rc
    fi
    echo ""
    echo "=== Fast rebuild completed in $((ms / 1000)).$((ms % 1000 / 100))s ==="
}

# --- Detect changes: diff merged conf files vs .config ---

# Zephyr's merge order (cmake/modules/kconfig.cmake): board defconfig /
# revision / extension confs < CONF_FILE < shield confs < EXTRA_CONF_FILE
# (incl. snippet confs) < -DCONFIG_* options file < build-root *.conf glob.
# We diff the user-editable layers, in that order. The board layers below
# CONF_FILE can be omitted safely — user files always override them. SHIELD /
# FORCED_CONF_FILE layers are not parsed; a guard below falls back if they
# are in play.
#
# build_info.yml records the expanded CONF_FILE / EXTRA_CONF_FILE lists
# (user-files / extra-user-files); CMakeCache is the fallback. Note the
# build_info 'files' key is NOT usable: on a reconfigure with unchanged
# fragments it records just .config.
BUILD_INFO="$BUILD_DIR/build_info.yml"

yaml_kconfig_list() {
    [[ -f "$BUILD_INFO" ]] || return 0
    sed -n '/^  kconfig:/,/^  [a-z]/p' "$BUILD_INFO" |
        sed -n "/^    $1:/,/^    [a-z]/p" |
        sed -n "s/^ *- '\(.*\)'\$/\1/p"
}

split_cache_list() { # ;- or space-separated; relative paths are app-relative
    local entry
    for entry in $(tr ';' ' ' <<<"$1"); do
        [[ "$entry" = /* ]] || entry="$APP_SOURCE_DIR/$entry"
        echo "$entry"
    done
}

CONF_FILES=()
mapfile -t CONF_FILES < <(yaml_kconfig_list user-files)
[[ ${#CONF_FILES[@]} -gt 0 ]] ||
    mapfile -t CONF_FILES < <(split_cache_list "$(cache_var CONF_FILE)")
if [[ ${#CONF_FILES[@]} -eq 0 ]]; then
    [[ -f "$PRJ_CONF" ]] || {
        echo "ERROR: no conf file list in build_info.yml/CMakeCache and no $PRJ_CONF."
        exit 1
    }
    CONF_FILES=("$PRJ_CONF")
fi

EXTRA_FILES=()
mapfile -t EXTRA_FILES < <(yaml_kconfig_list extra-user-files)
[[ ${#EXTRA_FILES[@]} -gt 0 ]] ||
    mapfile -t EXTRA_FILES < <(split_cache_list "$(cache_var EXTRA_CONF_FILE)")
CONF_FILES+=("${EXTRA_FILES[@]}")

# Layers merged after EXTRA_CONF_FILE: -DCONFIG_* command-line options and
# stray *.conf files dropped into the build root.
EXTRA_OPTS_CONF="$BUILD_DIR/zephyr/misc/generated/extra_kconfig_options.conf"
[[ -f "$EXTRA_OPTS_CONF" ]] && CONF_FILES+=("$EXTRA_OPTS_CONF")
while IFS= read -r f; do CONF_FILES+=("$f"); done \
    < <(find "$BUILD_DIR" -maxdepth 1 -name '*.conf' | sort)

echo "Comparing merged conf files vs .config:"
declare -A PRJ_VALUES
for cf in "${CONF_FILES[@]}"; do
    [[ -f "$cf" ]] || { echo "ERROR: conf file not found: $cf"; exit 1; }
    echo "  $cf"
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        PRJ_VALUES["${line%%=*}"]="${line#*=}"
    done <"$cf"
done

declare -A DOT_VALUES
while IFS= read -r line; do
    if [[ "$line" =~ ^#\ (CONFIG_[A-Za-z0-9_]+)\ is\ not\ set$ ]]; then
        DOT_VALUES["${BASH_REMATCH[1]}"]="n"
    elif [[ ! "$line" =~ ^[[:space:]]*(#|$) ]]; then
        DOT_VALUES["${line%%=*}"]="${line#*=}"
    fi
done <"$DOTCONFIG"

declare -A CHANGES
UNSAFE=()
for KEY in "${!PRJ_VALUES[@]}"; do
    NEW="${PRJ_VALUES[$KEY]}"
    OLD="${DOT_VALUES[$KEY]:-}"
    [[ "$NEW" == "$OLD" ]] && continue
    # Absent from .config entirely (not even "is not set"): dependencies
    # unmet, the symbol is inert — nothing to rebuild.
    [[ -z "$OLD" ]] && continue
    if is_bool_val "$NEW" || is_bool_val "$OLD"; then
        UNSAFE+=("$KEY: $OLD -> $NEW")
    else
        CHANGES["$KEY"]="$NEW"
    fi
done

# Shield / forced-conf fragments merge between CONF_FILE and EXTRA_CONF_FILE
# and are not parsed here; a detected diff could be theirs, so don't touch it.
if [[ $((${#CHANGES[@]} + ${#UNSAFE[@]})) -gt 0 ]]; then
    for var in SHIELD FORCED_CONF_FILE; do
        if [[ -n "$(cache_var $var)" ]]; then
            echo "$var is set for this build; its fragments are not modeled here."
            fallback_west_build
        fi
    done
fi

if [[ ${#UNSAFE[@]} -gt 0 ]]; then
    echo ""
    echo "Bool/tristate changes require CMake reconfiguration:"
    printf '  %s\n' "${UNSAFE[@]}"
    fallback_west_build
fi

if [[ ${#CHANGES[@]} -eq 0 ]]; then
    echo "No Kconfig value changes detected; running plain ninja..."
    run_ninja
    exit 0
fi

echo ""
echo "Safe value changes:"
for KEY in "${!CHANGES[@]}"; do
    echo "  $KEY: ${DOT_VALUES[$KEY]} -> ${CHANGES[$KEY]}"
done

ALL_KEYS=("${!CHANGES[@]}")

echo ""
echo "=== Fast Kconfig Rebuild ==="
echo "Build dir: $BUILD_DIR"

# --- Map changed symbols to consuming objects (before mutating anything) ---
# Ninja's deps database records every TU's source and headers. Any file
# outside the build dir that mentions a changed symbol marks its dependent
# objects for rebuild. Build-dir files are excluded from matching (autoconf.h
# and configs.c contain *every* symbol); configs.c is instead always rebuilt.
MAP_OUT=$(python3 - "$BUILD_DIR" "${ALL_KEYS[@]}" <<'PY'
import os, re, subprocess, sys

build_dir, keys = sys.argv[1], sys.argv[2:]
build_prefix = os.path.abspath(build_dir) + os.sep

deps = {}  # obj path (build-dir-relative) -> set of dep file paths
obj = None
out = subprocess.run(["ninja", "-C", build_dir, "-t", "deps"],
                     capture_output=True, text=True, check=True).stdout
for line in out.splitlines():
    if line.startswith("    "):
        if obj is not None:
            deps[obj].add(line.strip())
    elif ": #deps" in line:
        obj = line.split(":", 1)[0]
        deps[obj] = set()
    else:
        obj = None

candidates = {f for ds in deps.values() for f in ds
              if not f.startswith(build_prefix)}

pats = {k: re.compile(r"\b%s\b" % re.escape(k)) for k in keys}
matched = set()
unmatched = set(keys)
for f in candidates:
    try:
        with open(f, errors="ignore") as fh:
            text = fh.read()
    except OSError:
        continue
    for k, p in pats.items():
        if p.search(text):
            matched.add(f)
            unmatched.discard(k)

for k in sorted(unmatched):
    print("NOMATCH", k)
for o in sorted(deps):
    if deps[o] & matched or any(f.endswith("/misc/generated/configs.c")
                                for f in deps[o]):
        print("OBJ", o)
PY
) || { echo "ERROR: compile-deps scan failed"; exit 1; }

mapfile -t NOMATCH < <(sed -n 's/^NOMATCH //p' <<<"$MAP_OUT")
mapfile -t AFFECTED_OBJS < <(sed -n 's/^OBJ //p' <<<"$MAP_OUT")

if [[ ${#NOMATCH[@]} -gt 0 ]]; then
    echo ""
    echo "No C consumers found for: ${NOMATCH[*]}"
    echo "Likely consumed by Kconfig defaults, linker scripts or codegen — needs a real rebuild."
    fallback_west_build
fi

for KEY in "${ALL_KEYS[@]}"; do
    grep -q "^#define ${KEY} " "$AUTOCONF_H" || {
        echo "$KEY missing from autoconf.h — cannot patch safely."
        fallback_west_build
    }
done

# --- Patch autoconf.h, .config and configs.c ---

echo ""
echo "Patching generated config files:"
for KEY in "${ALL_KEYS[@]}"; do
    VALUE="${CHANGES[$KEY]}"
    # String symbols are stored quoted; keep them quoted even if the conf
    # file wrote the value bare.
    if [[ "$VALUE" != \"* ]] && grep -q "^${KEY}=\"" "$DOTCONFIG"; then
        VALUE="\"${VALUE}\""
    fi
    REPL=$(printf '%s' "$VALUE" | sed 's/[\\&|]/\\&/g')
    patch_in_place "$AUTOCONF_H" "s|^#define ${KEY} .*|#define ${KEY} ${REPL}|"
    patch_in_place "$DOTCONFIG" "s|^${KEY}=.*|${KEY}=${REPL}|"
    [[ -f "$CONFIGS_C" ]] &&
        patch_in_place "$CONFIGS_C" "s|(${KEY}, .*|(${KEY}, ${REPL});|"
    echo "  $KEY = $VALUE"
done

# --- Invalidate affected objects ---

echo ""
echo "Rebuilding ${#AFFECTED_OBJS[@]} affected objects:"
for obj in "${AFFECTED_OBJS[@]}"; do
    rm -f "$BUILD_DIR/$obj"
    echo "  $obj"
done
rm -f "$BUILD_DIR"/zephyr/zephyr.{elf,bin,hex}

# --- Freeze mtime of CMake-watched conf files ---
# Ninja re-runs CMake if a conf file is newer than build.ninja; reset mtimes
# so the (already applied) edit does not trigger reconfiguration. A later
# non-pristine 'west build' will therefore NOT re-merge these files — that is
# fine because autoconf.h/.config already carry the new values; 'west build -p'
# resyncs everything.
BUILD_NINJA="$BUILD_DIR/build.ninja"
if [[ -f "$BUILD_NINJA" ]]; then
    for cf in "${CONF_FILES[@]}"; do
        # Only touch files that would actually trigger the re-run; leaves
        # untouched fragments (board/sample tree files) alone.
        [[ -f "$cf" && "$cf" -nt "$BUILD_NINJA" ]] && touch -r "$BUILD_NINJA" "$cf"
    done
fi

# --- Rebuild ---

echo ""
run_ninja
echo ""
echo "NOTE: in some cases a full rebuild ('west build -p') is still needed —"
echo "derived Kconfig symbols, linker/codegen consumers, removed prj.conf lines"
echo "(see header) — and always before a release."
