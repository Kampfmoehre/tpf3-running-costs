# Changelog

## 0.6.3 (2026-12-01)

State diet, suggested by x4dzior (his 261-vehicle save: 72 % of a sample was the state copy); 510-vehicle save,
mean of 100 samples: 12.2 → 10.9-11.2 ms per sample (state get 4.95 → 4.2-4.4, set 4.0 → 3.6), 478-495 of ~850
pool entries packed:

- Maintenance pools: the entry of a vehicle that left a pool (not seen for 10 s) is stored as one string
  (`t0,t1,s,fee,gfee,ffee,c0,c1`, `cost_history.packPool` in the sampler's 60 s sweep) instead of a table of 8
  fields; `addPool` unpacks it when the vehicle returns, `windowPool` / `prunePool` read both forms. The perf line
  counts the packed entries.
- The static-rate recheck no longer stores a check time per vehicle (`statT` dropped): a vehicle is due when its
  phase mark lies between the previous sample and this one (`phasedDue(now - dt, now, …)`).

## 0.6.2 (2026-11-26)

Performance follow-ups from a player's report (TF3 Perf Monitor on a 130-mod save, mod.io mail 2026-11):

- Income collector: the queue in its state holds one packed string per batch
  (`<at>|<rk>,<key>,<t>,<n>,<base>,<ok>,<q>|…`) instead of one table of 8 string-keyed fields per record; the game
  copies the state per element on every batch's get/set, ~36 elements per batch become 1. Record tables of 0.6.1
  saves are still read. The sampler's `incSeen` remembers one id per batch instead of one per record.
- Income perf line: the state set is now measured (carried to the thread's next batch); before, the line said
  "state get/set incl." but stopped the clock before the set. It prints get + work and set separately.
- Sampler: the periodic re-read of a vehicle's consist (static rate, `TRANSPORT_VEHICLE` copy every 60 s) is
  phased per vehicle id (`cost_history.phasedDue`); vehicles first seen in the same sample, i.e. all of them
  after loading, used to be re-read together in one sample every 60 s.
- Sampler perf line: means per stage (vehicle lists, static rate with the number of re-reads, holding/station
  reads, history, other per-vehicle work, pools, sweep, income queue, state get/set) and the stages of the
  slowest complete sample since the last line. The state-size count (a walk over the whole state, ~5.5 ms at
  510 vehicles, its own spike every 5 min) runs once per hour of game time and prints its time. The perf line no
  longer writes the state a second time to reset its sums.
- Sampler no longer stores a per-vehicle summary (8.2k of 32k state elements, the history window per vehicle per
  sample, 6-7 ms of 21 ms at 510 vehicles); the GUI computes it from the history for the shown vehicles at the
  last sample time (`cost_history.summaryOf`, read via `state_native:findPath({"v", vehicle})`); a small `hold`
  set carries the holding flag for the live row. Existing saves keep their histories (the summary is dropped on
  the first sample, no state rebuild).
- Income collector: the record id prefix per Lua state is built from the address of a table kept for the session
  instead of `math.random` (the sim threads' Lua states may share an unseeded generator; two threads with the same
  prefix would overwrite or skip each other's batches).

## 0.6.1 (2026-11-18)

- Sampler: only the update whose game time crosses a 3 s mark (`GAME_TIME.gameTime0` → `gameTime`) reads the
  state; before, every simulation update copied the whole state just to compare the last sample time (≈ 6 ms
  per copy at 510 vehicles, ~30 ms per second of play, three quarters of the mod's cost; seen with a locally
  patched TF3 Game Performance Monitor, the mod's own perf line only timed the samples). Falls back to the old
  check if `gameTime0` is unusable; the perf line names the mode (`gate boundary` / `gate state`).
- Finance tab: the player check runs only for the finance window (after the tab-list check), the km cells
  reuse the amount cell (a tracks/roads amount below 0.50 € now shows "–" like the other cells), comment on
  the key-recording assumption of the tab wrappers. Review follow-ups of 0.6.0, no visible change otherwise.

## 0.6.0 (2026-11-14)

- Town windows get a card "Infrastructure upkeep" below the game's "Statistics" card: the player's yearly
  infrastructure upkeep inside that town's area by category (stations, depots, maintenance buildings,
  warehouses, other buildings, tracks, roads, signals), total on top, zero rows hidden. Stations and depots
  expand by carrier (roadside stops, road terminals, rail stations, harbours, airports, heliports; road /
  rail / ship depots, hangars, helicopter hangars), tracks and roads carry their length in km and expand
  by track / road type; electrification variants fold into the base type (catenary has no extra upkeep).
  Bridges and tunnels stay inside the track / road amounts, their length and surcharge show in the row
  tooltip. The mod presents the figures only, no recommendations.
- The area is the game's own: every construction and every edge belongs to the town whose area it lies in
  (`streetConnectorSystem.getTownClosestConstructions`, `api.engine.util.town.getClosestTown` on the edge's
  midpoint). Formulas as the game's windows use them: constructions `round(maintenanceCost ×
  infrastructureMaintenanceScale × yearMultiplier) + round(Σ accumulatedCost)` (the multiplier only for
  constructions with `costsYearProgression`); edges `Hermite length × street template maintenanceCost`
  (already scaled) plus the bridge / tunnel type rate; edge objects (signals, roadside stops) like
  constructions. Summed over all towns the figures match the finance table's "Upkeep" rows within ~1 %
  (`docs/probes/area_probe/README.md`).
- Computed on the GUI thread from live data, no saved state: one scan over all towns (`area_scan.lua` over
  `area_env.lua`, pure parts `area_upkeep.lua`, both tested) runs in 4 ms slices per frame (≈ 100 ms in
  total on a 13k-edge save), is started when a town window opens and repeated at most every 30 s while one
  is open. "calculating …" until the first scan is done.
- The finance window gets a sixth tab "Infrastructure" after "Delivery Time": one row per town with the
  total and the eight categories, sorted by total, a sum row (equals the finance table's "Upkeep …" rows
  summed over the carriers), the town name opens the town window, tracks/roads cells carry the km in their
  tooltip, and a line with the next price step for buildings ("next price step 1980 (+25 %)", from the
  game's `treeCostYearMultipliers`). The tab list of the finance window is a literal without an extension
  point, so the mod wraps `builtin.TabWidgetChild` (records each child's `localKey`) and `builtin.TabWidget`
  (appends the tab when the list contains the game's `cargolifetime_tab`); the wrapper mirrors the selected
  tab through the wrapped `onValueChange`, so the scan runs only while the tab is shown, and skips the
  injection without a player (map editor). Mod parameter "Finance window tab" (default On) switches the
  wrappers off for players whose other mods change that window.
- Stylesheet: the money / number / flat-button rules lost their recipe scope, the padding rule gained the
  town card's table, and the finance tab got three rules of its own (content block, scroll area filling the
  tab, looser cell padding): 23 rules, was 21.
- Ukrainian: the new keys are English placeholders until translated.

## 0.5.1 (2026-11-08)

- Ukrainian translation (`strings.json` `uk`, all 63 keys) contributed by Altmano61 (PR #1). The game picks it
  up when the Ukrainian language mod (mod.io `ukrainian-language`) is installed.
- `strings.json` back to 4-space indentation with plain apostrophes after the merge; the short holding label
  in Ukrainian distinguishes a holding pattern ("очікування посадки") from generic waiting ("очікування").

## 0.5.0 (2026-11-02)

- Airport windows (station groups with an airport) show "Missed approaches: N in the last 24 min": the aborted
  landing approaches of all aircraft heading for that airport, so the bottleneck airport can be told from the
  lines that suffer (mod.io request). The go-around already detected by `holding.step` is counted a second
  time for the station group of the aircraft's current line stop (two component reads per go-around, nothing
  per sample; `airport_counts.lua`, tested). One bucket ring per airport in the state under `airG`, created on
  the first go-around and pruned when the airport is gone or its window is empty. "–" until the sampler has run.
- A red ↑ / green ↓ behind the count when the last third of the window (8 min) saw clearly more / fewer
  missed approaches than the third before (difference ≥ 2 and ≥ half the smaller count; `airport_counts.trend`).

## 0.4.1 (2026-11-01)

- Fix: cargo handed over between lines (warehouses, transfer chains) was credited entirely to the vehicle
  of the last leg; the earlier legs showed "no income yet" next to a booked amount, and on a vehicle
  with a second cargo delivered directly that cargo absorbed the booked money (mod.io report). The game
  raises one `OnCalcTicketPrice` event per item at the final delivery with the whole journey's base
  price; the collector now splits it over the vehicles of all legs from `SIM_CARGO.pickupPoints`,
  proportional to the straight-line leg lengths (`income_legs.lua`, tested). Each leg counts the item once.
- The income perf line counts the items split over legs.
- Fix: the capacity column of the income table followed the load configuration currently on the
  wagons (`config.capacities`), so a multi-cargo wagon showed "–" for the cargo it was not carrying
  at that moment; it now uses `config.allCaps`, the capacity over all load configurations.

## 0.4.0 (unreleased)

- New cost class "holding pattern" for aircraft circling for a free runway or hovering in the landing
  queue and for ships waiting for a berth (mod.io request by x4dzior): detected from the engine's flight
  state falling back (Landing/Approach → Flight), hovering below 5 m/s in flight, or ships below 1 m/s in
  the harbour approach zone; charged at 100 % like driving. The row label counts the aborted approaches
  in the window ("holding pattern (3 go-arounds)"); the live line shows "holding".
- New cost class "waiting at station" for road, tram and rail vehicles standing in the approach of a
  station because no terminal or platform is free (the lorry queue before a loading bay); standing at
  signals or in traffic stays "waiting en route". Detected from `MOVE_PATH.dyn.approachingStation`
  (measured in `docs/probes/station_probe/`, one 1-3 µs read per standing vehicle).
- The maintenance-fee card's headline share is now the fee charged for vehicles at exactly 100 %
  condition (nothing left to repair); the game's "very good" band (80 % and better) read 100 % on almost
  every building of a well-covered network and moved to the tooltip. "Also covered elsewhere" is a share
  of the 100 % part.
- `holding.lua` (pure, luajit-tested) holds the rules; the sampler reads `MOVE_PATH_AIRCRAFT` /
  `AIRCRAFT` only for aircraft and ships en route (carrier cached per vehicle); state tables `statC`,
  `airF`, `airH`, `airS`, bucket field `g`; STATE_VERSION unchanged.

## 0.3.1 (2026-10-31)

- Smaller saved state, same display: each closed time bucket of the per-vehicle cost and income
  histories is stored as one packed string instead of a table of fields, and the per-vehicle summaries
  as flat fields. The game copies the whole sampler state in and out on every sample and pays per
  element (measured with a probe, `docs/probes/state_probe/`), so the copy time halves: on a save with
  ~380 vehicles the sampler takes about 15 ms instead of 20 ms per 3 s of game time on one simulation
  thread, with the state at ~25 000 elements instead of ~54 000.
- The perf log line now prints the mean over the samples since the previous line (and the share spent
  in the history code), not one sample.
- The saved history is rebuilt once on the first load with 0.3.1.

## 0.3.0 (2026-10-31)

- Depot and maintenance building windows get a "Maintenance fee" card: the "Maintenance Vehicles"
  fee the building charged in the last default game year, how much of it went to vehicles that were
  already in very good condition (80 % and better), and how much of that to vehicles another building
  also maintained in the window. Expand it for the vehicles, sorted by fee: minutes in the pool, fee
  share, condition at entry and exit of the latest visit, and the other buildings (tooltip). A click on
  the name opens the vehicle window; its tooltip shows the full name and the line.
- The fee rule, measured in game: every depot or maintenance building charges 25 % of the running costs
  of each vehicle inside its area that holds one of its slots, per second it stays, also at 100 %
  condition. The card does not change it; it shows which buildings mostly pay for healthy vehicles.
- The "in depot" bar of the cost table uses a readable blue instead of a dark grey.
- The sampler costs about 2 ms more per 3 s of game time on a save with 379 vehicles and 48 depots
  (18 → 20 ms on one simulation thread), see the README.
- The saved cost history is rebuilt once on the first load with 0.3.0 (new state format).

## 0.2.0 (2026-10-22)

- Income per cargo type under the cost table, for lines and vehicles: items, income, income per item,
  on-time share and the consist's capacity for the cargo; passengers as one row; a Result line
  (income minus running costs of the window).
- Income is scaled to what the game booked on the line's or vehicle's account in the same window;
  the footnote says which. Without a readable account base prices are shown and the Result is "–".
- A second game script collects the paid items (a few seconds behind the game); it changes no prices.
- The saved cost history is rebuilt once on the first load with 0.2.0 (new state format).

## 0.1.1 (2026-10-21)

- "1 vehicle with less data" in the singular.
- The oldest part of the window is weighted against the data that actually exists there, so a history that
  started mid-bucket no longer under-counts for its first minutes with a full window.
- A vehicle that lags a few seconds behind the others between two reads no longer flickers into "less data".
- Less work per refresh in the windows; a state that keeps failing is rebuilt after ten attempts.

## 0.1.0 (2026-10-21)

- First release: live "Now €X/min" line in the vehicle window with the current rate, state and condition
  surcharge; expandable table of the last default game year (24 min of game time) by state: driving,
  waiting en route, at terminal (40 %), in depot (5 %), condition surcharge, sum.
- The same table for all vehicles of a line under the income graph of the line window's "Balance" card,
  with the amount booked by the game for comparison.
- The history is sampled every 3 s of game time and saved with the game.
