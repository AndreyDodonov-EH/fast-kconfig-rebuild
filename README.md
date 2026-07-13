# fast-kconfig-rebuild

Skip the full rebuild Zephyr does when you change a Kconfig **value**.

Changing one value in `prj.conf` — a buffer count, a stack size, a timeout —
normally re-runs CMake and recompiles every translation unit, because every TU
depends on the generated `autoconf.h`. This script patches the generated
config files in place and rebuilds only the objects that actually use the
changed symbols: a ~40 s rebuild becomes ~4 s on a 560-TU application build.

Details in [how it works](how-it-works.md).

## Usage

Edit any conf fragment of the build — `prj.conf`, `boards/<board>.conf`,
an `EXTRA_CONF_FILE` overlay, a snippet conf — then instead of `west build`:

```sh
fast_kconfig_rebuild.sh <build-dir>
```

Only int/hex/string value changes take the fast path. Bool/tristate flips,
newly added symbols, symbols without C consumers, and builds using `SHIELD`
fall back to a normal `west build` automatically.

## As a west command

Add to your `west.yml`:

```yaml
    - name: fast-kconfig-rebuild
      url: https://github.com/AndreyDodonov-EH/fast-kconfig-rebuild
      revision: main
      west-commands: west-commands.yml
```

then after `west update`:

```sh
west fast-rebuild [build-dir]   # build-dir defaults to "build"
```

## Try it on a Zephyr sample

```sh
west build -b native_sim/native/64 --build-dir demo zephyr/samples/net/sockets/echo_server
# bump CONFIG_NET_PKT_TX_COUNT in zephyr/samples/net/sockets/echo_server/prj.conf
west fast-rebuild demo          # ~1 s instead of ~15 s
```

## When you still need `west build -p`

The fast path propagates values; it does not re-evaluate Kconfig. Do a
pristine build for:

* symbols whose `default`/`range` expressions derive from the one you changed
* symbols also consumed outside C compilation (linker scripts, codegen)
* lines *removed* from a conf file
* releases — always

## Requirements

bash, coreutils, sed, grep, ninja, python3 — all already present in any
environment that can run `west build`.
