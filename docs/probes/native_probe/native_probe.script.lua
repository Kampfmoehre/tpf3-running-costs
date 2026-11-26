-- TEMPORARY probe (2026-11-26): can the sampler write parts of its state
-- instead of copying the whole table in and out (state:get()/set() cost
-- 4.8 + 4.1 ms of 12 ms per sample at 510 vehicles, 0.6.2)?
--
-- Questions:
--   1. Does state:get_native() copy? (time vs state:get(); asTable/clone/set_native timings)
--   2. Does native:insert(k, v) change the state without set()? Visible to a
--      state:get() in the same update, in a later update (another thread)?
--   3. Does an insert into a nested table (native:findPath({...}):insert) write through?
--   4. What do 510 nested inserts (one bucket string per vehicle) cost?
--   5. Do inserted values survive save + load? (after-load check, once per Lua state)
--
-- One step per 4 s of game time (the update whose gameTime0 -> gameTime crosses
-- a multiple of STEP_MS), so every step may run on a different sim thread.
-- The synthetic state mimics the sampler's (510 cost rings with 6 packed
-- bucket strings + a head table, 510 income rings, 58 pools, flat per-vehicle
-- tables): about 30k elements.
function data()
	local gameLog = log
	local function log(msg)
		local text = "[kampfmoehre_running_costs] native probe: " .. tostring(msg)
		if type(gameLog) == "table" and gameLog.message then gameLog.message(text) else print(text) end
	end
	local PROBE_VERSION = 1
	local STEP_MS = 4000
	local N_VEH = 510
	local REPS = 3
	local afterLoadLogged = false

	local function packed(i, j)
		return string.format("t0=%d;n=243.5;t_driving=%g;t_terminal=%g;t_waiting=%g;r=%g;s=%g",
			j * 243500, 200.1 + i, 30.2, 5.5, 123456.7 + i, 12.3)
	end

	local function build()
		local s = { version = PROBE_VERSION, step = 1, v = {}, inc = {}, pool = {}, statR = {}, statT = {}, statC = {}, mb = {} }
		for i = 1, N_VEH do
			local v = 100000 + i * 13
			local b = {}
			for j = 1, 6 do b[j] = packed(i, j) end
			b[7] = { t0 = 7 * 243500, n = 100, t_driving = 80, t_terminal = 15, t_waiting = 5, r = 123456.7, s = 1.2 }
			s.v[v] = { start = 0, head = 7, first = 0, b = b }
			local ib = {}
			for j = 1, 6 do ib[j] = string.format("t0=%d;28=%d;29=%g;30=%d;31=%d", j * 243500, i, 1000.5 * i, i, i) end
			ib[7] = { t0 = 7 * 243500, [28] = 3, [29] = 3001.5, [30] = 3, [31] = 3 }
			s.inc[v] = { start = 0, head = 7, b = ib }
			s.statR[v], s.statT[v], s.statC[v] = 123456.7, 1000 * i, 0
		end
		for d = 1, 58 do
			local pv = {}
			for k = 1, 15 do pv[100000 + (d * 15 + k) * 13] = { t0 = 0, t1 = 1000, s = 500, fee = 12.5, gfee = 10, ffee = 8, c0 = 0.9, c1 = 1 } end
			s.pool[900000 + d] = { first = 0, v = pv }
		end
		for k = 1, 850 do s.mb[tostring(100000 + k * 13) .. ":" .. (900000 + k % 58)] = 1000 end
		return s
	end

	local function ms(clock) return clock:getTime() / 1000 end

	-- minimum over REPS runs of fn(), in ms
	local function best(fn)
		local m = nil
		for __ = 1, REPS do
			local c = api.type.Clock.new()
			fn()
			local t = ms(c)
			if m == nil or t < m then m = t end
		end
		return m
	end

	local function try(label, fn)
		local ok, err = pcall(fn)
		if not ok then log(label .. " FAILED: " .. tostring(err)) end
		return ok
	end

	local FIRST_V = 100000 + 13

	local function step1(state)
		local tGet = best(function() return state:get() end)
		log(string.format("1: state:get() %.2f ms (best of %d)", tGet, REPS))
		try("1: get_native", function()
			local native
			local tNat = best(function() native = state:get_native() end)
			log(string.format("1: state:get_native() %.3f ms, type %s, size %s", tNat, type(native),
				tostring(native and native:size())))
			local tFind = best(function() return native:findPath({ "v", FIRST_V, "b", 1 }) end)
			local val = native:findPath({ "v", FIRST_V, "b", 1 })
			log(string.format("1: findPath v/%d/b/1 %.3f ms -> %s %s", FIRST_V, tFind, type(val), tostring(val)))
			local tAs = best(function() return native:asTable() end)
			log(string.format("1: native:asTable() %.2f ms", tAs))
			local tClone = best(function() return native:clone() end)
			log(string.format("1: native:clone() %.2f ms", tClone))
			local tSetN = best(function() state:set_native(native) end)
			log(string.format("1: state:set_native(same handle) %.3f ms", tSetN))
		end)
		local s = state:get()
		s.step = 2
		local c = api.type.Clock.new()
		state:set(s)
		log(string.format("1: state:set() %.2f ms", ms(c)))
	end

	local function step2(state)
		local native = state:get_native()
		try("2: top-level insert", function()
			local c = api.type.Clock.new()
			native:insert("probeTop", 42)
			log(string.format("2: insert probeTop=42 %.3f ms", ms(c)))
		end)
		try("2: nested insert", function()
			local nv = native:findPath({ "v", FIRST_V })
			log("2: findPath v/" .. FIRST_V .. " -> " .. type(nv))
			nv:insert("probeNested", 7)
			log("2: nested insert probeNested=7 done")
		end)
		try("2: 510 nested bucket inserts", function()
			local keys = {}
			for i = 1, N_VEH do keys[i] = 100000 + i * 13 end
			local c = api.type.Clock.new()
			for __, v in ipairs(keys) do
				local b = native:findPath({ "v", v, "b" })
				b:insert(1, "probeBucket;" .. v)
			end
			log(string.format("2: %d x findPath + insert of a bucket string %.2f ms", N_VEH, ms(c)))
			local c2 = api.type.Clock.new()
			for __, v in ipairs(keys) do
				local h = native:findPath({ "v", v, "b", 7 })
				h:insert("n", 101)
			end
			log(string.format("2: %d x findPath + insert of one head-bucket field %.2f ms", N_VEH, ms(c2)))
			local c3 = api.type.Clock.new()
			local vt = native:findPath({ "v" })
			for __, v in ipairs(keys) do
				vt:insert(v, { start = 0, head = 7, first = 0, b = { packed(v, 1), packed(v, 2), packed(v, 3), packed(v, 4), packed(v, 5), packed(v, 6),
					{ t0 = 7 * 243500, n = 102, t_driving = 80, t_terminal = 15, t_waiting = 5, r = 123456.7, s = 1.2 } } })
			end
			log(string.format("2: %d x insert of a whole cost ring (Lua table) into v %.2f ms", N_VEH, ms(c3)))
		end)
		-- the same update: does a fresh get() see the inserts?
		local s = state:get()
		local h = s.v and s.v[FIRST_V]
		log(string.format("2: same-update get(): probeTop=%s, nested=%s, b[1]=%s, head n=%s, step=%s",
			tostring(s.probeTop), tostring(h and h.probeNested), tostring(h and h.b and h.b[1]),
			tostring(h and h.b and type(h.b[7]) == "table" and h.b[7].n), tostring(s.step)))
		-- advance through insert, so step 3 also tells whether a later update sees it
		try("2: insert step=3", function() native:insert("step", 3) end)
		local s2 = state:get()
		if s2.step ~= 3 then
			log("2: insert of step not visible -> falling back to set()")
			s2.step = 3
			state:set(s2)
		end
	end

	local function step3(state)
		local s = state:get()
		local h = s.v and s.v[FIRST_V]
		log(string.format("3: later update get(): probeTop=%s, nested=%s, b[1]=%s, head n=%s",
			tostring(s.probeTop), tostring(h and h.probeNested), tostring(h and h.b and h.b[1]),
			tostring(h and h.b and type(h.b[7]) == "table" and h.b[7].n)))
		-- a modified handle written back with set_native
		try("3: set_native after insert", function()
			local native = state:get_native()
			native:insert("probeSetNative", 5)
			local c = api.type.Clock.new()
			state:set_native(native)
			log(string.format("3: set_native after insert %.3f ms -> get().probeSetNative=%s", ms(c), tostring(state:get().probeSetNative)))
		end)
		local s2 = state:get()
		s2.step = 4
		s2.done = true
		state:set(s2)
		log("3: done; save the game now and reload it for the after-load check")
	end

	local function crosses(gt)
		local ok, now, prev = pcall(function() return gt.gameTime, gt.gameTime0 end)
		if not ok or type(now) ~= "number" or type(prev) ~= "number" or prev >= now then return false end
		return math.floor(now / STEP_MS) ~= math.floor(prev / STEP_MS)
	end

	local function update(userParams, state, dt)
		if dt == 0 then return end
		local ok, err = pcall(function()
			local gt = api.engine.getComponent(api.engine.util.getWorld(), api.type.ComponentType.GAME_TIME)
			if not gt or not crosses(gt) then return end
			if afterLoadLogged then return end
			local s = state:get()
			if type(s) ~= "table" or s.version ~= PROBE_VERSION then
				local fresh = build()
				local c = api.type.Clock.new()
				state:set(fresh)
				log(string.format("0: synthetic state built and set in %.2f ms", ms(c)))
				return
			end
			if s.step == 1 then step1(state)
			elseif s.step == 2 then step2(state)
			elseif s.step == 3 then step3(state)
			else
				afterLoadLogged = true
				local h = s.v and s.v[FIRST_V]
				log(string.format("after-load check (this Lua state's first look): probeTop=%s, nested=%s, b[1]=%s, probeSetNative=%s",
					tostring(s.probeTop), tostring(h and h.probeNested), tostring(h and h.b and h.b[1]), tostring(s.probeSetNative)))
			end
		end)
		if not ok then log("error: " .. tostring(err)) end
	end

	return { update = update }
end
