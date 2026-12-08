# wdog — cross-clock watchdog core

Three clocks, one job: while the **reference** clock is healthy, the
**monitored** (MCU) clock must keep ticking. If the reference pauses, say
nothing about the MCU; if the MCU goes quiet for four complete reference
windows, report it.

| file | contents |
|---|---|
| `rtl/wdog.sv` | synthesizable core (SystemVerilog, plain always blocks) |
| `tb/tb_wdog.sv` | behavioural regression (Icarus Verilog) |
| `scripts/run.sh` | compile, simulate, synthesise, latch check |
| `docs/NOTES.md` | behaviour table, wave expectations, integration notes |

## Quick start

```sh
./scripts/run.sh
```

Requires `iverilog` (with `-g2012`) and `yosys`.

## Blocks

- **Edge detectors** — one toggle flop per source clock domain, two-flop
  synchroniser into `mclk`. The synchronized toggle changing is an edge.
- **Reference window FSM** — a *complete* window is edge-to-edge on
  `ref_clk`. A timeout (configurable, in `mclk` cycles) discards the partial
  window and marks the reference invalid, so a reference pause can never be
  charged to the monitored side. Counts restart from activity after recovery.
- **Idle-window counter** — consecutive complete windows with no monitored
  edge. At `WIN_LIMIT` (default **4**) it raises `alert` and pushes one event;
  the streak restarts, so a long outage keeps reporting and the FIFO can
  overflow (which is how overflow becomes visible).
- **Event FIFO** — depth 4, 16-bit events `{reason, payload}`, no stall:
  a push into a full FIFO is dropped and `evt_overflow` latches. Push/pop in
  the same cycle are handled without losing an event.
- **Management port** — config writes, status reads (`cfg_oe` qualified),
  event pop (port or register), and the `0x0C` one-shot CLEAR register.

## Integration notes

- `mclk` is free-running and is the only clock that touches config/reports.
- Reset is asynchronous-assert, synchronous-release in each domain. Tie
  unused reset inputs high.
- Treat `ref_clk`/`mcu_clk` as slower than `mclk/2`; the toggle-sampler can
  alias a source faster than that. See `docs/NOTES.md`.
- No latches inferred: `scripts/run.sh` runs `yosys check -assert` and greps
  the netlist for latch cells.
