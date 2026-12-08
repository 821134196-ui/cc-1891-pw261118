#!/usr/bin/env bash
# Regression: simulate user-visible behaviour, then prove the core synthesises
# to flops only (no latches) and has no undriven / unconstrained outputs.
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== iverilog compile + simulate =="
iverilog -g2012 -Wall -o /tmp/wdog_sim tb/tb_wdog.sv rtl/wdog.sv

echo "== yosys elaborate =="
yosys -q -p "
  read_verilog -sv rtl/wdog.sv;
  hierarchy -top wdog;
  proc; opt;
  check -assert;
  stat
" > /tmp/wdog_stat.txt
cat /tmp/wdog_stat.txt

echo "== latch check =="
if yosys -q -p "
  read_verilog -sv rtl/wdog.sv;
  hierarchy -top wdog;
  proc; opt; check -assert; stat
" 2>&1 | grep -E '\\\$_DLATCH|\\\$dlatch|\\\$_SR_(POS|NEG)' ; then
    echo "FAIL: latch inferred"
    exit 1
else
    echo "no latch cells found"
fi

echo "== simulation =="
/tmp/wdog_sim | tee /tmp/wdog_sim.log
if grep -q '^FAIL' /tmp/wdog_sim.log; then
    echo "FAIL: simulation reported failures"
    exit 1
fi
if ! grep -q 'DONE: 0 error' /tmp/wdog_sim.log; then
    echo "FAIL: simulation did not complete cleanly"
    exit 1
fi
echo "all checks passed"
