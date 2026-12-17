# uvcs-glibc-fts-fix

A small user-level `LD_PRELOAD` workaround restores Unity Version Control (UVCS / Plastic SCM) on Linux systems with `glibc 2.44`.
It fixes both the standalone clients (`cm`, `plasticgui`, and `gluon`) and the Unity Editor's built-in Version Control window.
Everything installs inside your home directory without root access, container wrappers, or `glibc` downgrades.

## What this workaround fixes

On Linux distributions with `glibc 2.44`, UVCS fails to detect local workspace files and reports `.` as `Removed locally`.
The same failure affects the Unity Editor's built-in Version Control package (`com.unity.collab-proxy`, which runs `unityplastic.dll` in-process).
This repository builds a small shared library (`libuvcs_fts_fix.so`) and wrapper scripts that restore normal workspace detection until upstream ships a fix.

## Requirements

- You need `x86_64` Linux running `glibc 2.44` (or another `glibc` release carrying the `fts_children` regression).
- You need `gcc` and `make` installed so the installer can compile `libuvcs_fts_fix.so`.
- Your shell `PATH` must list `~/.local/bin` before `/usr/bin` so the wrappers shadow the system binaries.

## Install the workaround

1. Clone this repository to a local folder.

   ```bash
   git clone https://github.com/CmdrShepardsPie/uvcs-glibc-fts-fix.git
   ```

2. Open the cloned repository directory.

   ```bash
   cd uvcs-glibc-fts-fix
   ```

3. For standalone UVCS only, run `bash install.sh`. To include Unity Hub and ALCOM, run `bash install.sh --with-unity-launchers`.

   ```bash
   # Standalone UVCS (cm, plasticgui, gluon):
   bash install.sh

   # Standalone UVCS plus Unity Hub and ALCOM launchers:
   bash install.sh --with-unity-launchers
   ```

4. Confirm that your shell resolves `cm` from `~/.local/bin/cm`.

   ```bash
   which cm
   ```

5. Run `cm status` inside a UVCS workspace to confirm normal file detection.

The default install creates three UVCS wrappers (`cm`, `plasticgui`, `gluon`) and three desktop entries (`unityvcs`, `plasticx`, `gluonx`).
Adding `--with-unity-launchers` also installs wrappers and desktop entries for `/usr/bin/unityhub` and `/usr/bin/alcom` when present.
If a user desktop file already exists for any of those five entries, the installer copies it once to `<file>.pre-uvcs-fts-fix`.

## Run Unity Editor with the shim directly

If you start the Unity Editor binary directly without Unity Hub or ALCOM, pass `libuvcs_fts_fix.so` through `LD_PRELOAD`.

```bash
LD_PRELOAD="$HOME/.local/lib/libuvcs_fts_fix.so" /path/to/Unity -projectPath /path/to/project
```

The library stays active inside the Unity Editor process and removes itself from `LD_PRELOAD` for child processes.

## Remove the workaround

Once your distribution ships a fixed `glibc` or Unity ships an updated client, remove the workaround cleanly.

1. Run `uninstall.sh` from the repository directory.

   ```bash
   bash uninstall.sh
   ```

2. Confirm that `which cm` resolves to `/usr/bin/cm` again.

The uninstaller removes `~/.local/lib/libuvcs_fts_fix.so` by its project-specific filename.
For the five wrappers and five desktop files, it removes only regular files carrying this project's marker comment.
When it removes a marked desktop file, it restores any matching `.pre-uvcs-fts-fix` backup.

## Why UVCS fails on glibc 2.44

In `glibc 2.44`, commit `99303f387179` (*"io: Use gnulib fts implementation (BZ 22944, BZ 20331)"*) replaced the legacy BSD `fts` code.
In `io/fts-common.c`, `fts_build()` defers `lstat()` and `stat()` whenever `sp->fts_compar == NULL`, even for `fts_children(ftsp, 0)`.
UVCS and `unityplastic.dll` open directories with `fts_open(paths, FTS_PHYSICAL, NULL)`, read the root, and call `fts_children(ftsp, 0)`.
Because `stat()` was deferred, every child returns `fts_info = FTS_NSOK` (`11`) and `st_size = 2` instead of valid file metadata.
UVCS skips those entries, so every workspace file appears deleted locally.

## How the shim works

- `libuvcs_fts_fix.so` intercepts `fts_open`, `fts64_open`, and `dlsym` lookups against `libc.so.6` (used by .NET and Mono P/Invoke).
- When `compar == NULL` and neither `FTS_NOSTAT` nor `FTS_DEFER_STAT` is set, it passes a no-op comparator returning `0`.
- That disables `glibc 2.44`'s deferred-stat branch and restores normal `lstat()` and `stat()` results while preserving explicit flags and comparators.
- For `RTLD_NEXT` lookups inside `dlsym`, the shim uses a guaranteed tail call (`musttail`) so other preloaded libraries keep working.
- At startup, the constructor removes `libuvcs_fts_fix.so` from `LD_PRELOAD` so child processes do not inherit it.
- When `UVCS_FTS_FIX_KEEP_FOR` lists a launcher's process name (such as `alcom` or `unityhub:unity`), that launcher passes `LD_PRELOAD` to Unity Editor.
- When Unity Editor starts, its process name does not match `UVCS_FTS_FIX_KEEP_FOR`, so it activates the shim and strips it for grandchildren.

## Known limits

- This project is a temporary workaround until upstream `glibc` or Unity ships an official fix.
- Passing a non-NULL comparator triggers `glibc 2.44`'s own `FTS_NAMEONLY` quirk when `FTS_NOCHDIR` is unset (UVCS calls `fts_children(ftsp, 0)`).
- Only processes started through the wrappers or with `LD_PRELOAD` receive the fix.

## Run the test suite

1. Run `make test` to verify all 15 acceptance criteria.

   ```bash
   make test
   ```

2. Run `shellcheck` on every shell script in the repository.

   ```bash
   shellcheck --norc -o all install.sh uninstall.sh wrappers/* tests/run_tests.sh
   ```

## License

This project uses the MIT License. See [LICENSE](LICENSE) for the full text.
