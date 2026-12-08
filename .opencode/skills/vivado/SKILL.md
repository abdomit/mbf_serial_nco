---
name: vivado
description: >-
  Run Xilinx Vivado 2024.2 headlessly (batch) in this self-contained,
  non-root ESRF environment: locate the binary, bootstrap the X11 libs
  (LD_LIBRARY_PATH) without sudo, set the license, name the FPGA part correctly, and
  gate on timing. Use for synthesis, implementation, timing, or FPGA programming here.
---

# Running Vivado 2024.2 headlessly

Playbook to launch Vivado and complete a build on this machine. It is **not** about any
particular board or design — part, top module, and pin constraints are per-project.

## Quick start

```bash
VIVADO_BIN=/cae/soft/viv242/Vivado/2024.2/bin/vivado
export LM_LICENSE_FILE=1717@licsrv-el XILINXD_LICENSE_FILE=2100@licsrv-el
export LD_LIBRARY_PATH="$PWD/.vivado-deps/usr/lib/x86_64-linux-gnu:${LD_LIBRARY_PATH:-}"
"$VIVADO_BIN" -mode batch -source scripts/build.tcl
```

Three rules that bite most:
1. **Batch needs `LD_LIBRARY_PATH`; `-version` doesn't** — debugging with `-version`
   hides missing libs.
2. **No underscore in the part**: `<device><package>-<speed>`, e.g. `xc7a15tcpg236-1`,
   never `xc7a15t_cpg236-1`.
3. **Run `STATUS` is `"... Complete!"`** — match with a glob, not `= "Complete"`.

A clean (exit 0) run means timing was met (the script's WNS guard enforces it).

## 1. Environment facts

- **Binary**: `/cae/soft/viv242/Vivado/2024.2/bin/vivado` (not on `PATH`). Never edit
  `~/.bashrc` / `~/.profile`.
- **License**: `LM_LICENSE_FILE=1717@licsrv-el`, `XILINXD_LICENSE_FILE=2100@licsrv-el`.
- **X11 libs** (the #1 trap): even batch mode loads X11. A fresh checkout has no
  `.vivado-deps` and no system `make`; build them without `sudo` via `apt-get download`
  + `dpkg-deb -x`. Required closure for Ubuntu 24.04 (noble) amd64:
  `libx11-6 libxcb1 libxext6 libxrender1 libbsd0 libxau6 libxdmcp6 libmd0`.

```bash
DEB=$PWD/deb; mkdir -p "$DEB" lists/partial sources
printf '%s\n' \
  'deb http://archive.ubuntu.com/ubuntu/ noble main universe multiverse' \
  'deb http://archive.ubuntu.com/ubuntu/ noble-updates main universe multiverse' > sources/list
A=(-o Dir::Etc::sourcelist="$PWD/sources/list" -o Dir::Etc::sourceparts=- \
   -o Dir::State::lists="$PWD/lists" -o APT::Get::List-Cleanup=0)
apt-get "${A[@]}" update >/dev/null
( cd "$DEB" && apt-get "${A[@]}" download \
    libx11-6 libxcb1 libxext6 libxrender1 libbsd0 libxau6 libxdmcp6 libmd0 >/dev/null )
for f in "$DEB"/*.deb; do dpkg-deb -x "$f" "$PWD/.vivado-deps"; done

export LD_LIBRARY_PATH="$PWD/.vivado-deps/usr/lib/x86_64-linux-gnu:${LD_LIBRARY_PATH:-}"
```

- A fresh `couldn't open libXXX.so.N` is another transitive dep: add it and rerun. `ldd`
  on each extracted `.so` shows what's missing; this check is built into
  `scripts/setup-deps.sh`.

## 2. Part + clock naming

- Format (Xilinx-wide): `<device><package>-<speed>`, **no underscore** between device
  and package. Examples across boards: `xc7a15tcpg236-1` (Cmod A7-15T),
  `xc7a50tcsg325-1` (Arty), `xc7a100tcsg324-1` (Nexys 4).
- If `create_project` reports `No parts matched '...'` the string is wrong — it fails
  before any source is read. Enumerate with wildcards (needs only the X11 libs):
  `foreach p [lsort [get_parts *a7*cpg236*]] { puts $p }` — use other wildcards
  (`*a35t*`, `*csg324*`) or `get_parts` for the whole catalog.
- The clock is board-specific too. E.g. the Cmod A7-15T uses a **12 MHz** clock on
  **L17** (period 83.33 ns) — *not* the 100 MHz/E3 that Arty/Nexys use. Add a matching
  `create_clock` to your `.xdc`.

## 3. Headless build + skeleton

Run with `vivado -mode batch -source <script.tcl>`, never the GUI (no display), and gate
on timing (WNS). Below is a generic template — the top section is per-project.

```tcl
# Per-project values.
set project_name <project>
set part <fpga_part>
set top <top_module>
set proj_dir ./<project>_project
set run_dir ./run
if {[file exists $proj_dir]} { file delete -force $proj_dir }
file mkdir $run_dir
create_project $project_name $proj_dir -part $part -force
add_files -norecurse ./src/<top_module>.v
add_files -norecurse -fileset constrs_1 ./constrs/<board>.xdc
set_property top $top [current_fileset]

launch_runs synth_1 -jobs 8
wait_on_run synth_1
set s [get_property STATUS [get_runs synth_1]]
puts "SYNTH: $s"
if {![string match "*Complete*" $s]} { puts "ERROR: synth failed"; exit 1 }

launch_runs impl_1 -to_step write_bitstream -jobs 8
wait_on_run impl_1
set s [get_property STATUS [get_runs impl_1]]
puts "IMPL: $s"
if {![string match "*Complete*" $s]} { puts "ERROR: impl failed"; exit 1 }

open_run impl_1
report_timing_summary -file $run_dir/timing_summary_routed.rpt -delay_type max
set wns [get_property SLACK [get_timing_paths -setup -max_paths 1]]
if {$wns < 0.0} { puts "ERROR: timing not met"; exit 1 }
puts "BITSTREAM: $proj_dir/$project_name.runs/impl_1/$project_name.bit"
```

### Tcl gotchas

| Gotcha | Right way |
| --- | --- |
| Inline `#` comment after a command, e.g. `set part <x>  # note`. Tcl only treats `#` as a comment at the start of a command; mid-line it errors. | Put comments on their own line. |
| Reporting timing before the run finishes. | `wait_on_run`, then `open_run impl_1` before reporting. |
| Forgetting `-force` / a stale project dir. | `file delete -force $proj_dir` then `create_project ... -force`. |

## 4. Orchestration

There's **no system `make`**. Use a vendored one (`.tools/make/usr/bin/make`) or call
`./scripts/run.sh` directly: it injects `LD_LIBRARY_PATH`, exports the license vars,
auto-runs `scripts/setup-deps.sh` (the §1 recipe) when `.vivado-deps` is missing, and
runs `vivado -mode batch -source scripts/build.tcl`. `build.tcl` uses **relative paths**,
so `run.sh` must `cd` to the project root first. These scripts are project-owned —
create them from the recipes here.

## 5. Common failures

| Symptom | Fix |
| --- | --- |
| `Couldn't open 'libX11.so.6'` (or `libxcb`/`libXau`/...), usually followed by `[Common 17-217] Failed to load feature 'base'` | `LD_LIBRARY_PATH` missing a lib — run the §1 recipe / `setup-deps.sh`, verify with `ldd`. |
| `No parts matched '<part>'` | Wrong part string — no-underscore form (§2) or `get_parts`. |
| `synth Complete!` but a `!= "Complete"` check fires | Bad status check — use a glob. |
| `command not found: vivado` | Use the full path / set `VIVADO_BIN`. |
| License errors (`[Common 17-69]`) | Set both license vars. |
| `cannot open display` | Use `-mode batch`, never the GUI. |
| No `.bit`, or a late nonzero exit | Check the run `.log`; a failed `impl` sets exit 1. |

## 6. Verification checklist

- `exit 0` in the log, `"... Complete!"` for both runs, and `WNS >= 0`.
- `<proj_dir>/<proj_name>.runs/impl_1/<proj_name>.bit`, `<run_dir>/timing_summary_routed.rpt`,
  and `<proj_dir>/<proj_name>.xpr` all exist.
