# Summary out of the sampler state (0.6.2) — short design

## Why

A player's TF3 Perf Monitor report (mod.io mail, 2026-11) put Running Cost Breakdown among the top five script CPU
consumers of a 130-mod save. After the first 0.6.2 round (packed income queue, phased static rechecks, stage
timings) the income collector dropped from ≈ 3.1 to ≈ 1.0-1.5 ms per second of game time, the sampler stayed at
≈ 21 ms per 3 s sample on the 510-vehicle save:

    state get 6.0 · history 6.1-6.9 · other work ≈ 3 · state set 5.2 ms
    slowest samples 25-27 ms, history 8-12.5 ms in each of them

The history stage is almost entirely `history.window()` + `deflateSummary()` per vehicle per sample, done only to
store `summary[vehicle]` in the state, and that summary is 8.2k of the state's 32k elements (the state copy costs
per element, `docs/probes/state_probe/`). Nobody reads it except open GUI windows.

## Goal / non-goals

- Goal: the sampler stops computing and storing per-vehicle summaries; the GUI computes them from the history
  for the vehicles it shows. Same numbers in every table as before.
- Goal: measurable: sampler mean and slowest sample from the perf line, GUI cost of a big line window.
- Non-goal: partial state writes (`get_native`/`insert`), that is the next, separate probe.
- Anti-goal: losing the players' collected histories (no STATE_VERSION bump, no rebuild).

## What the GUI reads from `summary` today

| Field | User | Replacement |
|---|---|---|
| `cov`, `t`, `c`, `s`, `total`, `g` | cost table (vehicle / line window, balance card) | `cost_history.window(h, tSample, year, classes.factor, year, CLASS_KEYS)` on `v[vehicle]` |
| `first` | income table (window start per vehicle) | `h.first` |
| `key == "holding"` | live row of the vehicle window | new small set `hold[vehicle] = 1` |
| `line` | maintenance-fee card name tooltip | existing fallback: `TRANSPORT_VEHICLE.line` |
| `rc`, `static` | nobody | dropped |

## Approaches

- **A (picked): GUI computes the window from `v[vehicle]`.** Removes both the per-sample window Lua and the
  summary elements; the GUI does the work only for shown vehicles, every 2 s.
- B: keep the summary, refresh it for 1/k of the vehicles per sample. Saves Lua time, not a single state element.
- C: a slimmer summary (total and coverage only). Loses the per-class table, which is the mod's point.

## Design

Sampler (`running_costs.script.lua`):
- no `history.window` / `deflateSummary` in the vehicle loop; `history.add` / `addCount` stay.
- `s.hold = { [vehicle] = 1 }` while the vehicle's class is `holding`, removed otherwise and when the vehicle is gone.
- an existing `s.summary` is dropped (`s.summary = nil`) on the next sample; the validity check no longer requires
  it (it would rebuild the state). STATE_VERSION stays 7. Fresh states no longer create it.
- `stateSizes` lists `hold` instead of `summary`. The `history` stage of the perf line then only covers `add`.

GUI (`gui/.../running_costs.script.lua`):
- `summaryOf(gs, v)` keeps its signature and return shape (an inflated summary: `t`, `c`, `cov`, `s`, `total`,
  `g`, `first`, plus `key = "holding"` when in `hold`), so `tableData`, `incomeEntries`, `liveData` and the fee card
  do not change.
- native path: `findPath({"v", v}):asTable()` → history, `findPath({"tSample"})` once per refresh (the window is
  taken at the last sample, like the sampler did), `findPath({"hold", v})` for the flag.
- copy fallback (no usable `findPath`): the existing whole-state copy every SAMPLE_S, reading `st.v`, `st.tSample`,
  `st.hold`.
- `cost_history` runs in the GUI Lua state with its own decode cache; closed buckets are immutable strings, so after
  the first read of a window nearly every decode is a cache hit.
- GUI timing: a debug-level log line with the time of one `tableData` refresh for a line window (first N refreshes),
  to confirm the estimate (< 1 ms per 2 s for ~40 vehicles).

## Expected effect (to verify)

Sampler ≈ 21 → ≈ 12 ms per sample on the 510-vehicle save (history ≈ 6.5 → ≈ 1 ms, get + set ≈ −25 %), no history
spikes at bucket changes. Numbers in the GUI identical to 0.6.1 (compare one line window before/after).

## Left to the builder

Test placement (a GUI-side helper that turns a history into a summary can live in `cost_history.lua` and be
luajit-tested), the exact debug line, how the `hold` set is cleaned in the existing gone-vehicle loop.
