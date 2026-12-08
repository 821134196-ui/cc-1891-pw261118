# WDOG behavioural notes and wave expectations

Testbench: `tb/tb_wdog.sv` drives 100 MHz `mclk`, 25 MHz `mcu_clk`, 2.5 MHz
`ref_clk` (400 ns per reference window) with `REF_TIMEOUT_CYCLES=200` and
`WIN_LIMIT=4`.

| case | stimulus | expected |
|---|---|---|
| T1 | reference held still 8 us (> timeout), mcu running | `ref_valid` drops then recovers; no alert, no event |
| T2 | reference held still 1 us (< timeout) | no alert; `ref_lost` stays 0 |
| T2b | reference + mcu both stop, reference returns, windows observed, mcu returns | no alert while reference is down; recovery blanking before counting |
| T3 | mcu stops; count completed windows | no alert after 3 idle windows; alert at the 4th; exactly one event |
| T4 | mcu stopped long enough for > 4 events, nobody consuming | FIFO holds 4, `evt_overflow` set, exactly 4 retained; clearing FIFO keeps overflow until its own acknowledge |
| T5 | management reads/writes | `REF_TIMEOUT`, `WIN_LIMIT`, `VERSION`, `STATUS` readback; `WIN_LIMIT=1` reports on the first idle window |

## Edge-detection behaviour

- `ref_clk`/`mcu_clk` edges are counted by a toggle flop per domain and
  synchronized into `mclk` (2-flop). An edge is visible as a change of the
  synchronized toggle; the design never samples the raw level as a qualifier.
- Treat clocks strictly slower than `mclk/2` as the supported input space for
  the window/edge detector. Faster sources alias in the toggle chain; a
  reference faster than `mclk/2` is not a supported configuration (document
  this at integration).

## Deliberate design choices

- A reference outage throws away the partial window. `miss_cnt` is cleared,
  so a reference pause cannot manufacture a monitored-side event. That is the
  core requirement: the pause must not be misreported.
- While the monitored clock is idle, an event is raised every `WIN_LIMIT`
  completed windows. A long outage therefore fills the 4-entry FIFO and sets
  `evt_overflow`; the overflow bit is what distinguishes "4 stored" from
  "4 stored, more lost".
- Push and pop can happen in the same cycle; the push takes the slot the pop
  frees, and occupancy is computed from the paired strobes, so it neither
  overflows early nor drops a retainable event.
- Status and alert are sticky; the `0x0C` CLEAR register separates one-shot
  clears from stored config so a clear write cannot clobber enable.
- Remove the `evt_mem` memory array note in yosys (`Replacing memory with list
  of registers`) — it is intentional; the 4x16 array is small and maps to
  flops in every target without a RAM macro.
