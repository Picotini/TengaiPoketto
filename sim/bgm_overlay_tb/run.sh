#!/usr/bin/env bash
# Build + run the bgm_overlay Verilator testbench, then check the dumped frames.
#   scenario 0: full lifecycle of one title (slide-in, 4 s rest, slide-out, margins)
#   scenario 1: track change, same-track re-arm, ignored non-music command
#   scenario 2: Samurai Aces two-line title
#   scenario 3: Battle K-Road (horizontal game) two-line title
set -euo pipefail
cd "$(dirname "$0")"
RTL=../../src/fpga/pocket_rtl
OBJ=obj_dir
OUT=$(mktemp -d)
verilator --binary --timing -Wno-fatal -Wno-lint -Wno-style --top-module tb_bgm_overlay \
	-Mdir "$OBJ" $RTL/bgm_overlay.sv $RTL/bgm_data.sv tb_bgm_overlay.sv >/dev/null
for sc in 0 1 2 3; do
	rm -f "$OUT"/*.bin
	"./$OBJ/Vtb_bgm_overlay" +OUT="$OUT" +SCEN=$sc | grep -E "DONE"
	python3 check.py "$OUT" --scen $sc ${PNG:+--png "$PNG"}
done
python3 ../../tools/bgm/gen_bgm_data.py --check
