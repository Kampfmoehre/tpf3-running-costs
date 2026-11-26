# Summary out of the sampler state Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The sampler stops computing and storing `summary[vehicle]`; the GUI computes the same summary from
`v[vehicle]` for the vehicles it shows.

**Architecture:** One pure helper in `cost_history.lua` turns a history into the summary shape the GUI already
consumes. The sampler drops its per-vehicle window and keeps a tiny `hold` set; the GUI's `summaryOf(gs, v)`
keeps its signature and builds the summary from the native state paths `{"v", v}`, `{"tSample"}`, `{"hold", v}`.

**Tech Stack:** Lua 5.1 / LuaJIT (game Lua), luajit unit tests in `test/`, TF3 game-script state API.

**Spec:** `docs/superpowers/specs/2026-11-26-summary-out-of-state-design.md`

## Global Constraints

- STATE_VERSION stays 7; a state without `summary` must stay valid (no rebuild, the players' histories survive).
- `VERSION = "0.6.2"` in all three scripts (already set); CHANGELOG entry under `## 0.6.2 (unreleased)`.
- No `rawget`/`rawset`/`table.maxn` in GUI code; never `_` as a loop variable in GUI code (use `__`).
- No new files under `content/` (a new `.lua` needs a game restart; the helper goes into `cost_history.lua`).
- The user commits, pushes and uploads himself: no commit steps; finish each task with `luajit -bl` + tests, sync
  only when the user says the game is in the main menu.
- Log lines start with `[kampfmoehre_running_costs] ` (the existing `log`/`LOG_PREFIX`).

## Review Focus

1. A save written by 0.6.1 (with `summary`) loads without a state rebuild: tables still show a full year's coverage
   right after load — Task 2 step 1 pins the validity check.
2. A vehicle window opened before the first sample after load (no `tSample`, no `v[vehicle]`) shows the empty/"no
   data yet" state, no Lua error — Task 1 test `summary of a missing history`, Task 3 nil handling.
3. An aircraft that leaves the holding pattern, or is sold, loses the holding flag in the live row — Task 2 step 3
   (cleared on every non-holding sample and in the gone loop).
4. The window is taken at `tSample`, not the GUI's `now`: coverage and costs equal the sampler's old summary — Task 1
   test `summary equals the old window + deflate/inflate path`.
5. GUI cost of a 40-vehicle line window stays well below 1 ms per refresh — Task 3 step 4 debug timing line.

---

### Task 1: `cost_history.summaryOf` helper

**Files:**
- Modify: `kampfmoehre_running_costs_1/content/running_costs/cost_history.lua` (next to `window`, ~line 240)
- Test: `test/cost_history_test.lua`

**Interfaces:**
- Produces: `M.summaryOf(h, atMs, yearMs, factorOf, keys) -> Summary` where Summary = `window()`'s table
  (`cov, t, c, s, total, g`) plus `first = h.first`; `h == nil` or without `b` → `window()`'s empty table with
  `first = nil`.

- [ ] **Step 1: Write the failing tests** (append after the existing window tests)

```lua
local hs = M.new(1000)
M.add(hs, 4000, 3000, "driving", 1461000, 14610, 1.0, Y)
M.add(hs, 7000, 3000, "terminal", 1461000, 0, 0.4, Y)
M.addCount(hs, 7000, "g", 2)
local keys = { "driving", "terminal", "depot" }
local old = M.inflateSummary(M.deflateSummary(M.window(hs, 7000, Y, F, Y, keys)))
local new = M.summaryOf(hs, 7000, Y, F, Y, keys)
near("summary equals the old window + deflate/inflate path: total", new.total, old.total, 1e-9)
near("... driving cost", new.c.driving, old.c.driving, 1e-9)
near("... terminal seconds", new.t.terminal, old.t.terminal, 1e-9)
near("... coverage", new.cov, old.cov, 1e-9)
near("... go-arounds", new.g, 2, 1e-9)
check("summary carries first", new.first == 1000)
local empty = M.summaryOf(nil, 7000, Y, F, Y, keys)
check("summary of a missing history", empty.cov == 0 and empty.total == 0 and empty.first == nil)
```

- [ ] **Step 2: Run** `luajit test/cost_history_test.lua` — expected: error `attempt to call field 'summaryOf'`.
- [ ] **Step 3: Implement** `M.summaryOf` as `window()` + `out.first = h and h.first or nil`.
- [ ] **Step 4: Run** `luajit test/cost_history_test.lua` — expected `all ok`.

### Task 2: Sampler without summaries

**Files:**
- Modify: `kampfmoehre_running_costs_1/content/running_costs/running_costs.script.lua` (vehicle loop ~313-339, gone
  loop ~341-351, `stateSizes` ~417, validity check and fresh state ~449-451, header comment lines 15-27)

**Interfaces:**
- Produces (state, read by Task 3): `s.hold = { [vehicle] = 1 }` for vehicles whose class this sample is
  `"holding"`; `s.tSample` (unchanged: the game time of the last sample); `s.v[vehicle]` (unchanged history);
  no `s.summary`.

- [ ] **Step 1: Validity check:** remove `type(s.summary) ~= "table"` from the rebuild condition in `step()`; the
  fresh state gets `hold = {}` instead of `summary = {}`. At the start of `sample()`: `s.summary = nil`,
  `s.hold = s.hold or {}`.
- [ ] **Step 2: Vehicle loop:** delete the `history.window(...)` call, the `w.*` assignments and
  `s.summary[v] = history.deflateSummary(w)`; `stg.lua` now times `history.add` + the go-around block only.
- [ ] **Step 3: Holding flag:** after `classes.classify(...)`: `s.hold[v] = (key == "holding") and 1 or nil`; in the
  gone loop replace `s.summary[v] = nil` with `s.hold[v] = nil`.
- [ ] **Step 4: Perf line / docs in code:** `stateSizes` lists `"hold"` instead of `"summary"`; `CLASS_KEYS` stays
  (used nowhere else in the sampler → delete it if unused); header comment: `summary` line replaced by
  `hold = { [vehicle] = 1 } while holding (0.6.2; the GUI computes summaries from v)`.
- [ ] **Step 5: Verify** `luajit -bl kampfmoehre_running_costs_1/content/running_costs/running_costs.script.lua` and
  `grep -n summary` on that file shows only the `s.summary = nil` cleanup and comments.

### Task 3: GUI summaries from the history

**Files:**
- Modify: `kampfmoehre_running_costs_1/content/gui/kampfmoehre_running_costs/running_costs.script.lua`
  (`nativeSummary` / `copiedSummaries` / `summaryOf` ~290-348, comment ~130-134)

**Interfaces:**
- Consumes: `cost_history.summaryOf(h, atMs, yearMs, factorOf, keys)` (Task 1); state paths from Task 2.
- Produces: `summaryOf(gs, v) -> Summary | nil` unchanged for its callers (`tableData`, `incomeEntries`,
  `liveData`, fee card); Summary as in Task 1 plus `key = "holding"` when `hold[v]` is set.

- [ ] **Step 1: Native reads:** replace `nativeSummary(gs, v)` by `nativePath(gs, path)` returning the raw
  `findPath` result converted with `:asTable()` when it is a table value, the number for number values, `false`
  for no entry, `"nostate"`, or `nil` when the API threw (same contract as today otherwise).
- [ ] **Step 2: `summaryOf(gs, v)`:** `h = nativePath(gs, {"v", v})`; `nil`/`false` history → return nil (as
  today: vehicle not sampled yet); `at = nativePath(gs, {"tSample"})` read once per `SAMPLE_S` (module cache
  `{ time, at }`), fall back to `gameTime()` when not a number; build
  `cost_history.summaryOf(h, at, yearMs(), classes.factor, CLASS_KEYS)` with
  `CLASS_KEYS` = the `classes.CLASSES` keys (built once like the sampler's); `nativePath(gs, {"hold", v}) == 1`
  → `w.key = "holding"`. Keep the `logReadPath` / `nativeWorks` logic.
- [ ] **Step 3: Copy fallback:** `copiedSummaries()` becomes a copy of `{ v = st.v, tSample = st.tSample, hold =
  st.hold }` every `SAMPLE_S`; `summaryOf` uses `copy.v[v] or copy.v[tostring(v)]` and the same helper.
- [ ] **Step 4: Debug timing:** in `tableData`, time the summary loop with `api.type.Clock` and log
  `"[kampfmoehre_running_costs] summaries: %d vehicles in %.2f ms"` for the first 5 refreshes per GUI session
  (`SUMMARY_TIMING_LOGS = 5`).
- [ ] **Step 5: Verify** `luajit -bl` on the GUI script; all `test/*_test.lua` print `all ok`.

### Task 4: Docs and in-game check

**Files:**
- Modify: `CHANGELOG.md` (0.6.2 entry), `README.md` (cost paragraph ~302-317)

- [ ] **Step 1: Before switching** (user, current staging build): screenshot of one big line window's cost table
  and one vehicle window table, note the line, keep for comparison.
- [ ] **Step 2: CHANGELOG:** bullet "Sampler no longer stores a per-vehicle summary (8.2k of 32k state elements, the
  history window per vehicle per sample, 6-7 ms of 21 ms at 510 vehicles); the GUI computes it from the history
  for the shown vehicles at the last sample time; a small `hold` set carries the holding flag. Existing saves keep
  their histories."
- [ ] **Step 3: Sync** after the user reports the main menu; user reloads the save, plays ≥ 10 min with the same
  windows open.
- [ ] **Step 4: Compare:** the same line/vehicle tables match the screenshots (same seconds, costs within the
  game-time difference); perf lines: mean and slowest sample, `history` stage, state sizes without `summary`;
  GUI `summaries:` timing lines; no `error` lines of the mod in `stdout.txt`.
- [ ] **Step 5: README:** replace the 0.3.1 cost paragraph's numbers with the measured 0.6.2 figures (sampler per
  sample with stage split, income per batch, state elements), dated, on the 510-vehicle save.
