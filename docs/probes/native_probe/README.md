# Native state probe (2026-11-26)

Temporary game script that tried to write parts of a game script's state instead of copying the whole table
(`state:get()` / `state:set()` cost 4.8 + 4.1 ms of the sampler's 12 ms per sample at 510 vehicles, 0.6.2).
Build 40444, Linux, big save, synthetic state of ~29k elements (510 cost rings with 6 packed bucket strings and
a head table, 510 income rings, 58 pools of 15 entries, flat per-vehicle tables). To run it again copy the folder
into `kampfmoehre_running_costs_1/content/`, restart the game (new file), load a save, read `stdout.txt` ("native
probe:" lines); remove it from the main menu before any upload.

Result:

- **`state:get_native()` is unusable in `update`:** it throws `std::exception` after an engine assertion
  (`train_fever/src/Game/scripting/gamescript_util.cpp:385: operator(): Assertion 'false' failed`), and each
  assertion stalls the sim thread for up to a second. `NativeLuaTable:insert` was therefore never reached.
  `set_native` / `insert` / `insert_native` exist in the tealdefs (`scripts/gamescript.d.tl`,
  `api/type.d.tl`) but there is no partial write path for a game script's state. Reading through
  `GAME_SCRIPT.state_native:findPath(...)` in the GUI works (the GUI has used it since 0.1).
- Synthetic state, best of 3 runs: `get` 1.94 ms, `set` 2.6-3.3 ms for ~29k elements. That is less than the
  sampler's own means (get 4.8 / set 4.1 ms for a similar element count) measured cold, once per sample,
  amid the simulation's work, so the probe's warm best-of-3 figures are a lower bound.

Consequence: the only remaining lever on the state copy is the element count, e.g. packing the maintenance-pool
entries (~7.8k elements, one table of 9 fields per vehicle and building) into one string each, and merging
`statR/statT/statC` into one value per vehicle.
