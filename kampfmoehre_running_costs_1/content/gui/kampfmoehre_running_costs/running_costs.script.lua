-- Running Cost Breakdown for Transport Fever 3: the GUI side.
--
-- The game charges a vehicle's running costs at different rates depending on
-- its state (measured 2026-10-20: driving and waiting en route 100 %, at a
-- terminal 40 %, in a depot 5 %) and adds a surcharge for poor condition, but
-- shows only one "Running Costs" bar. This script shows:
--  * in the vehicle window (VehiclePlugin, order 18) a live line "Costs now
--    X/min · <state> · condition +y %", expandable to a table of the last
--    default game year by state;
--  * in the line window the same table under the income graph of the
--    "Balance" card: content_card.ContentCard is wrapped and, for the card
--    with localKey "lineBalance", its permanent recipe is replaced by one that
--    renders the original graph plus our table (BalanceWithCosts);
--  * in the window of a depot or maintenance building (MaintenanceFeePlugin,
--    order 35, 0.3.0) a card with the building's "Maintenance Vehicles" fee of
--    the last default year, the share charged for vehicles that were already
--    in very good condition, and a table of the vehicles in its pool.
-- The history comes from the game script in content/running_costs/
-- (running_costs.script.lua), read through the GAME_SCRIPT component of its
-- entity; the live line is computed here from the vehicle component.
-- Pure helpers: cost_classes.lua (classes, factors), cost_rows.lua (rows,
-- live values) and fee_rows.lua (maintenance card), all unit-tested with luajit.

function data()
	local VERSION = "0.6.2"
	local SAMPLE_S = 2     -- seconds between reads of the sampler state / table refreshes
	local LOG_PREFIX = "[kampfmoehre_running_costs] "
	local GS_NAME = "kampfmoehre_running_costs_1::/running_costs/running_costs.gs"
	local CARD_KEY = "kampfmoehreRunningCosts"
	local DEFAULT_YEAR_MS = 1461000
	local BOOKING_LUMP_MS = 60000   -- the game books running costs every 60 s of game time

	local react = ug_require "::/gui/main/react.lua"
	local builtin = ug_require "::/gui/main/builtin.lua"
	local content_card = ug_require "::/gui/main/content_card.tl"
	local lang_util = ug_require "::/scripts/lang_util.tl"
	local classes = ug_require "kampfmoehre_running_costs_1::/running_costs/cost_classes.lua"
	local cost_rows = ug_require "kampfmoehre_running_costs_1::/gui/kampfmoehre_running_costs/cost_rows.lua"
	local cost_history = ug_require "kampfmoehre_running_costs_1::/running_costs/cost_history.lua"
	local fee_rows = ug_require "kampfmoehre_running_costs_1::/gui/kampfmoehre_running_costs/fee_rows.lua"
	local airports = ug_require "kampfmoehre_running_costs_1::/running_costs/airport_counts.lua"
	local area_upkeep = ug_require "kampfmoehre_running_costs_1::/running_costs/area_upkeep.lua"
	local area_scan = ug_require "kampfmoehre_running_costs_1::/running_costs/area_scan.lua"
	local area_env = ug_require "kampfmoehre_running_costs_1::/gui/kampfmoehre_running_costs/area_env.lua"

	local function round(x) return math.floor(x + 0.5) end
	local function money(x) return api.util.formatMoney(round(x or 0)) end
	local function fmt(key, values) return lang_util.format(_(key), values or {}) end

	local function yearMs()
		local ok, y = pcall(api.util.getDefaultYearDuration)
		return (ok and type(y) == "number" and y > 0) and y or DEFAULT_YEAR_MS
	end

	local function gameTime()
		local ok, gt = pcall(api.engine.getComponent, api.engine.util.getWorld(), api.type.ComponentType.GAME_TIME)
		return (ok and gt and gt.gameTime) or 0
	end

	-- TransportVehicleState value -> enum name (cost_classes.classify input)
	local STATE_NAMES = { "IN_DEPOT", "EN_ROUTE", "AT_TERMINAL", "GOING_TO_DEPOT" }
	local stateNameOf = nil
	local function stateName(value)
		if stateNameOf == nil then
			stateNameOf = {}
			local enum = api.type["enum"] and api.type["enum"].TransportVehicleState
			if enum then
				for __, name in ipairs(STATE_NAMES) do
					if enum[name] ~= nil then stateNameOf[enum[name]] = name end
				end
			end
		end
		return stateNameOf[value] or tostring(value)
	end

	-- static (healthy) running cost per year of a consist, cached per model id
	local modelStatic = {}
	local function staticPerYear(tv)
		local sum = 0
		local cfg = tv and tv.transportVehicleConfig
		local parts = cfg and cfg.vehicles
		if type(parts) ~= "table" then return 0 end
		for __, part in ipairs(parts) do
			local id = part.part and part.part.modelId
			if id ~= nil then
				local v = modelStatic[id]
				if v == nil then
					v = 0
					local ok, model = pcall(api.res.modelRep.get, id)
					local maint = ok and model and model.metadata and model.metadata.maintenance
					if maint and type(maint.runningCosts) == "number" and maint.runningCosts > 0 then
						v = maint.runningCosts
					end
					modelStatic[id] = v
				end
				sum = sum + v
			end
		end
		return sum
	end

	-- Reading the sampler's state --------------------------------------------

	-- game-script entities, cached once found: { [gsName] = entity }
	local gsEntities = {}
	local function resolveEntity(gsName, substring)
		if gsEntities[gsName] ~= nil then return gsEntities[gsName] end
		local ok, e = pcall(api.engine.system.gameScriptSystem.getEntityForGameScript, gsName)
		if ok and type(e) == "number" and e >= 0 then
			gsEntities[gsName] = e
			return e
		end
		-- the resource name may differ: look for ours by substring
		local okAll, all = pcall(api.res.gameScriptRep.getAll, true)
		if okAll and type(all) == "table" then
			for __, name in pairs(all) do
				if tostring(name):find(substring, 1, true) then
					local ok2, e2 = pcall(api.engine.system.gameScriptSystem.getEntityForGameScript, name)
					if ok2 and type(e2) == "number" and e2 >= 0 then
						gsEntities[gsName] = e2
						return e2
					end
				end
			end
		end
		return nil
	end
	local function resolveGsEntity() return resolveEntity(GS_NAME, "running_costs.gs") end

	-- Histories are read per vehicle through the native state
	-- (state_native:findPath({"v", v}):asTable()), so a window with a few
	-- vehicles does not copy the whole state; if that API is not available
	-- the whole state is copied once per SAMPLE_S and shared by all windows.
	local readPathLogged = false
	local function logReadPath(text)
		if not readPathLogged then
			readPathLogged = true
			log.message(LOG_PREFIX .. "summaries read via " .. text)
		end
	end

	local function gsComponent()
		local e = resolveGsEntity()
		if not e then return nil end
		local ok, gs = pcall(api.engine.getComponent, e, api.type.ComponentType.GAME_SCRIPT)
		return (ok and gs) or nil
	end

	-- Income (0.2.0): one ring per vehicle (or "L<line>") in the sampler's state
	-- under `inc`, read like the summaries ----------------------------------------

	local incomeCopy = { time = nil, v = nil }
	local incomeNativeFailed = false
	local function incomeRingOf(gs, rk)
		if not gs then return nil end
		if not incomeNativeFailed then
			local ok, r = pcall(function()
				local native = gs.state_native
				if native == nil then return "nostate" end
				local nv = native:findPath({ "inc", rk })
				if nv == nil then return false end
				return nv:asTable()
			end)
			if ok then
				if type(r) == "table" then return r end
				return nil   -- no ring for this key yet, or no state yet
			end
			incomeNativeFailed = true
			log.message(LOG_PREFIX .. "income rings read via a copy of the whole state (findPath/asTable unavailable)")
		end
		local now = gameTime()
		if incomeCopy.time == nil or now - incomeCopy.time >= SAMPLE_S * 1000 or now < incomeCopy.time then
			local okS, st = pcall(function() return gs.state end)
			incomeCopy.time, incomeCopy.v = now, (okS and type(st) == "table" and type(st.inc) == "table") and st.inc or nil
		end
		if not incomeCopy.v then return nil end
		return incomeCopy.v[rk] or incomeCopy.v[tostring(rk)]
	end

	-- income booked on an account over [t0, t1]: the game's own "last year"
	-- figure of the entity (calculateBalance(..., true) = income − running
	-- costs, see line_react_util.LineBalance) minus the two maintenance types
	-- a vehicle/line account carries (VEHICLE = running costs,
	-- VEHICLE_MAINTENANCE = maintenance station). Measured: the income entries
	-- of such an account answer to the type OTHER, so OTHER (and INFRASTRUCTURE)
	-- must not be subtracted. Every term only changes when the game books, so
	-- the result is stable between bookings. nil when unreadable.
	local INCOME_DEBUG = 0   -- log the first N computations with all four types (0 = off)
	local function typed(account, t0, t1, name)
		local t = api.type.JournalEntry.Maintenance[name]
		if t == nil then return 0 end
		local ok, v = pcall(api.engine.util.finance.calculateBalance, { account }, t0, t1, true, t)
		return (ok and type(v) == "number") and v or 0
	end
	local function bookedIncome(account, t0, t1)
		if account == nil or t1 - t0 < 2 * BOOKING_LUMP_MS then return nil end
		local ok, net = pcall(api.engine.util.finance.calculateBalance, { account }, t0, t1, true)
		if not ok or type(net) ~= "number" then return nil end
		local vehicle = typed(account, t0, t1, "VEHICLE")
		local station = typed(account, t0, t1, "VEHICLE_MAINTENANCE")
		local income = net - vehicle - station
		if INCOME_DEBUG > 0 then
			INCOME_DEBUG = INCOME_DEBUG - 1
			log.message(LOG_PREFIX .. string.format("debug income: account=%s net=%s VEHICLE=%s VEHICLE_MAINTENANCE=%s INFRASTRUCTURE=%s OTHER=%s -> income=%s",
				tostring(account), tostring(net), tostring(vehicle), tostring(station),
				tostring(typed(account, t0, t1, "INFRASTRUCTURE")), tostring(typed(account, t0, t1, "OTHER")), tostring(income)))
		end
		return math.max(0, income)
	end

	-- one TRANSPORT_VEHICLE read per vehicle: the income the game has not booked
	-- yet (booked at departure; the events arrive per item while unloading)
	-- and the capacity per cargo type: config.allCaps[cargoTypeId + 1] is the
	-- capacity over all load configurations (what the base GUI's isAbleToLoadCargo
	-- reads); config.capacities only holds the configuration currently loaded, so
	-- a wagon carrying plastics showed "–" for the clothing it takes back (0.4.1)
	local function vehicleFacts(vehicles)
		local pending, caps = 0, {}
		for __, v in ipairs(vehicles or {}) do
			local okT, tv = pcall(api.engine.getComponent, v, api.type.ComponentType.TRANSPORT_VEHICLE)
			if okT and tv then
				local pi = tv.unloadPendingIncome
				if pi and type(pi.amount) == "number" and pi.amount > 0 then pending = pending + pi.amount end
				local c = tv.config and tv.config.allCaps
				if type(c) ~= "table" or next(c) == nil then c = tv.config and tv.config.capacities end
				if type(c) == "table" then
					for i, cap in ipairs(c) do
						if type(cap) == "number" and cap > 0 then caps[i - 1] = (caps[i - 1] or 0) + cap end
					end
				end
			end
		end
		return pending, caps
	end

	local cargoInfo = {}   -- key -> { name, icon }
	local function cargoNameAndIcon(key)
		local c = cargoInfo[key]
		if c then return c.name, c.icon end
		c = { name = tostring(key), icon = nil }
		local ok, ct = pcall(api.res.cargoTypeRep.get, key)
		if ok and ct then
			if type(ct.name) == "string" and ct.name ~= "" then
				local okN, translated = pcall(_, ct.name)
				c.name = (okN and type(translated) == "string" and translated ~= "") and translated or ct.name
			end
			if type(ct.icon) == "string" and ct.icon ~= "" then c.icon = ct.icon end
		end
		cargoInfo[key] = c
		return c.name, c.icon
	end

	-- entries of the vehicles' income rings over the cost window; summaries give first
	local debugRings = 0   -- log the first N ring reads (0 = off)
	-- line: items the collector could not attribute to a vehicle live under "L<line>"
	local function incomeEntries(gs, vehicles, summaries, now, windowMs, line)
		local list = {}
		if line ~= nil then
			local firstMin = nil
			for i in ipairs(vehicles) do
				local w = summaries[i]
				if w and w.first and (firstMin == nil or w.first < firstMin) then firstMin = w.first end
			end
			list[#list + 1] = cost_history.windowIncome(incomeRingOf(gs, "L" .. line), now, windowMs, firstMin)
		end
		for i, v in ipairs(vehicles) do
			local w = summaries[i]
			if w then
				local ring = incomeRingOf(gs, v)
				local entries = cost_history.windowIncome(ring, now, windowMs, w.first)
				if debugRings > 0 then
					debugRings = debugRings - 1
					local nb, keys = 0, {}
					if type(ring) == "table" and type(ring.b) == "table" then
						for __, b in pairs(ring.b) do
							nb = nb + 1
							for k in pairs(cost_history.decode(b) or {}) do keys[#keys + 1] = tostring(k) end
						end
					end
					log.message(LOG_PREFIX .. string.format("debug ring v=%s gsI=%s ring=%s buckets=%d keys=%s first=%s now=%d",
						tostring(v), tostring(gsI ~= nil), type(ring), nb, table.concat(keys, ","), tostring(w.first), now))
				end
				list[#list + 1] = entries
			end
		end
		return cost_rows.mergeIncome(list)
	end

	-- Summaries (0.6.2): the sampler no longer stores them; they are computed
	-- here from the vehicle's history (state v[vehicle]) at the sampler's last
	-- sample time (state tSample), exactly as the sampler did before
	-- (cost_history.summaryOf). hold[vehicle] = 1 (the holding class) is read by isHolding only.
	local CLASS_KEYS = {}
	for i, cl in ipairs(classes.CLASSES) do CLASS_KEYS[i] = cl.key end

	-- nil = untested, true/false after the first attempt that reached a state
	local nativeWorks = nil
	-- one native path -> table (asTable) or plain value, false (no entry),
	-- "nostate" (the script has no state yet), nil (findPath/asTable failed)
	local function nativePath(gs, path)
		local ok, r = pcall(function()
			local native = gs.state_native
			if native == nil then return "nostate" end
			local nv = native:findPath(path)
			if nv == nil then return false end
			local t = type(nv)
			if t == "number" or t == "boolean" or t == "string" then return nv end
			return nv:asTable()
		end)
		if not ok then return nil end
		return r
	end

	-- the sampler's last sample time, read once per game time (all vehicles of
	-- one refresh share it); the GUI's game time when unknown
	local atCache = { time = nil, at = nil }
	local function nativeSampleTime(gs)
		local now = gameTime()
		if atCache.time ~= now then
			local at = nativePath(gs, { "tSample" })
			atCache.time, atCache.at = now, (type(at) == "number") and at or now
		end
		return atCache.at
	end

	-- fallback without a usable findPath: the parts of a whole-state copy, once per SAMPLE_S
	local copy = { time = nil, v = nil, at = nil, hold = nil }
	local function copiedState()
		local now = gameTime()
		if copy.time ~= nil and now - copy.time < SAMPLE_S * 1000 and now >= copy.time then
			return copy
		end
		copy.time, copy.v, copy.at, copy.hold = now, nil, nil, nil
		local gs = gsComponent()
		if gs then
			local okS, st = pcall(function() return gs.state end)
			if okS and type(st) == "table" then
				copy.v = type(st.v) == "table" and st.v or nil
				copy.at = type(st.tSample) == "number" and st.tSample or nil
				copy.hold = type(st.hold) == "table" and st.hold or nil
			end
		end
		return copy
	end

	local function buildSummary(h, at)
		return cost_history.summaryOf(h, at, yearMs(), classes.factor, CLASS_KEYS)
	end

	-- Summary of one vehicle or nil (not sampled yet); gs = the GAME_SCRIPT
	-- component (fetched once per table refresh by the caller, may be nil)
	local function summaryOf(gs, v)
		if nativeWorks ~= false then
			if gs then
				local h = nativePath(gs, { "v", v })
				if type(h) == "table" then
					if nativeWorks == nil then logReadPath("state_native:findPath per vehicle") end
					nativeWorks = true
					return buildSummary(h, nativeSampleTime(gs))
				elseif h == false then
					-- the state exists but has no history for this vehicle (yet)
					if nativeWorks == nil then logReadPath("state_native:findPath per vehicle") end
					nativeWorks = true
					return nil
				elseif h == "nostate" then
					return nil   -- nothing sampled yet; decide later
				end
				-- findPath/asTable threw: this build has no usable native path
				nativeWorks = false
				logReadPath("a copy of the whole state (findPath/asTable unavailable)")
			end
		end
		local c = copiedState()
		if not c.v then return nil end
		local h = c.v[v] or c.v[tostring(v)]
		if type(h) ~= "table" then return nil end
		return buildSummary(h, c.at or gameTime())
	end

	-- the sampler's holding flag only (live row), without building a summary
	local function isHolding(gs, v)
		if nativeWorks ~= false and gs then
			local r = nativePath(gs, { "hold", v })
			if r ~= nil then return r == 1 end
		end
		if nativeWorks == false then
			local c = copiedState()
			return c.hold ~= nil and (c.hold[v] or c.hold[tostring(v)]) == 1
		end
		return false
	end

	local function lineVehicles(line)
		local ok, vs = pcall(api.engine.system.transportVehicleSystem.getLineVehicles, line)
		return (ok and type(vs) == "table") and vs or {}
	end

	local function entityName(e)
		local ok, n = pcall(api.engine.util.getEntityName, e)
		return (ok and n) or tostring(e)
	end

	-- The table -----------------------------------------------------------------

	local summaryTimingLogs = 5   -- log the time of the summaries of the first N refreshes with >= 10 vehicles (0.6.2)

	-- p = { vehicles = {entity}? , line = entity? }
	local function tableData(p)
		local vehicles = p.line and lineVehicles(p.line) or (p.vehicles or {})
		local list, names, byIndex = {}, {}, {}
		local gs = gsComponent()
		local clock = (summaryTimingLogs > 0 and #vehicles >= 10) and api.type.Clock.new() or nil
		for i, v in ipairs(vehicles) do
			local w = summaryOf(gs, v)
			if w then
				list[#list + 1] = w
				names[#names + 1] = { v = v, cov = w.cov or 0 }
				byIndex[i] = w
			end
		end
		if clock then
			summaryTimingLogs = summaryTimingLogs - 1
			log.message(LOG_PREFIX .. string.format("summaries: %d vehicles in %.2f ms", #vehicles, clock:getTime() / 1000))
		end
		local T = cost_rows.build(list, classes)
		T.booked = nil
		T.lessTooltip = nil
		if not T.empty then
			if T.lessData > 0 then
				local lines = { _("running_costs_less_data_tooltip") }
				for __, n in ipairs(names) do
					if n.cov < T.coverageMs - cost_rows.COVERAGE_TOLERANCE_MS then
						lines[#lines + 1] = entityName(n.v) .. ": " .. cost_rows.minutes(n.cov) .. " min"
					end
				end
				T.lessTooltip = table.concat(lines, "\n")
			end
			-- the game books in 60 s lumps: compare only once the window holds two
			local account = p.line or vehicles[1]
			if account and T.coverageMs >= 2 * BOOKING_LUMP_MS then
				local now = gameTime()
				local ok, b = pcall(api.engine.util.finance.calculateBalance, { account }, now - T.coverageMs, now, true,
					api.type.JournalEntry.Maintenance.VEHICLE)
				if ok and type(b) == "number" then T.booked = -b end
			end
		end
		-- income of the same window (0.2.0)
		T.income, T.result = nil, nil
		if not T.empty then
			local now = gameTime()
			local win = yearMs()
			local entries = incomeEntries(gs, vehicles, byIndex, now, win, p.line)
			local pending, caps = vehicleFacts(vehicles)
			local account = p.line or vehicles[1]
			local booked = bookedIncome(account, now - T.coverageMs, now)
			if booked ~= nil then booked = booked + pending end
			local factor = cost_rows.scaleFactor(entries, booked)
			local mode = factor and "own" or "raw"
			if factor == nil and p.line == nil and vehicles[1] then
				-- no usable vehicle account: the line's factor (the company-level multiplier is uniform)
				local okT, tv = pcall(api.engine.getComponent, vehicles[1], api.type.ComponentType.TRANSPORT_VEHICLE)
				local line = okT and tv and tv.line
				if type(line) == "number" and line >= 0 then
					local lv = lineVehicles(line)
					local ls = {}
					for i, v in ipairs(lv) do ls[i] = summaryOf(gs, v) end
					local lineEntries = incomeEntries(gs, lv, ls, now, win, line)
					local lineBooked = bookedIncome(line, now - T.coverageMs, now)
					if lineBooked ~= nil then lineBooked = lineBooked + (vehicleFacts(lv)) end
					local lf = cost_rows.scaleFactor(lineEntries, lineBooked)
					if lf then factor, mode = lf, "line" end
				end
			end
			-- an account that is readable but has no income in the window still counts as "scaled"
			local bookedKnown = (booked ~= nil) or mode == "line"
			local TI = cost_rows.buildIncome(entries, factor, function(k) return (cargoNameAndIcon(k)) end, bookedKnown)
			TI.mode = mode
			TI.booked = (mode == "own") and booked or nil
			TI.pending = (mode == "own") and pending or 0
			TI.capacity = {}
			for __, r in ipairs(TI.rows) do TI.capacity[r.key] = caps[r.key] end
			T.income = TI
			T.result = cost_rows.result(TI, T)
		end
		-- signature for cheap change detection
		local sig = { tostring(T.empty), tostring(T.coverageMs), tostring(T.lessData), tostring(round(T.sum)), tostring(T.booked and round(T.booked) or "") }
		for __, r in ipairs(T.rows) do sig[#sig + 1] = r.key .. ":" .. round(r.amount) .. ":" .. round(r.share * 1000) .. ":" .. tostring(r.count or "") end
		if T.surcharge then sig[#sig + 1] = "s:" .. round(T.surcharge.amount) end
		if T.income then
			sig[#sig + 1] = "i:" .. T.income.mode .. ":" .. round(T.income.sum.income) .. ":" .. #T.income.rows .. ":" .. tostring(T.result and round(T.result) or "") .. ":" .. round(T.income.pending or 0)
			for __, r in ipairs(T.income.rows) do sig[#sig + 1] = tostring(r.key) .. "=" .. r.n .. ":" .. round(r.income) .. ":" .. tostring(T.income.capacity[r.key]) end
		end
		T.sig = table.concat(sig, "|")
		return T
	end

	local function colourClass(colour)
		if colour == "ok" then return ", kampfmoehre-rc-ok" end
		if colour == "warn" then return ", kampfmoehre-rc-warn" end
		if colour == "off" then return ", kampfmoehre-rc-off" end
		return ""
	end

	local function classLabel(r)
		if r.key == "holding" then   -- 0.4.0: the label carries the aborted approaches
			return fmt(cost_rows.holdingLabelKey(r.count), { n = tostring(r.count or 0) })
		end
		return fmt(r.labelKey, { factor = tostring(round(r.factor * 100)) })
	end
	local CLASS_TOOLTIPS = { holding = "running_costs_class_holding_tooltip", station = "running_costs_class_station_tooltip" }
	local function classCell(r, cell)
		local tooltipKey = CLASS_TOOLTIPS[r.key]
		if tooltipKey then
			return builtin.TextView{ meta = { class = "font-scale-body", tooltip = _(tooltipKey) }, text = classLabel(r) }
		end
		return cell(classLabel(r))
	end

	local CostTable = react.RegisterRecipe("KampfmoehreRunningCostsTable", function(p)
		local state = react.useStateLazy(function() return tableData(p) end)
		react.onStepTimer(function()
			local now = tableData(p)
			if now.sig ~= state:old().sig then state:set(now) end
		end, SAMPLE_S)
		local T = state:old()
		local function cell(text, class)
			return builtin.TextView{ meta = { class = class or "font-scale-body" }, text = text }
		end
		if T.empty then
			return builtin.BoxLayout{ children = { cell(_("running_costs_no_data")) } }
		end
		local children = {}
		-- a Component's layout must be a layout, not a TextView
		children[#children + 1] = builtin.Component{
			meta = { tooltip = _("running_costs_header_tooltip") },
			layout = builtin.BoxLayout{ children = { cell(fmt("running_costs_header", { minutes = tostring(cost_rows.minutes(T.coverageMs)) })) } },
		}
		if T.lessData > 0 then
			children[#children + 1] = builtin.Component{
				meta = { tooltip = T.lessTooltip or "" },
				layout = builtin.BoxLayout{ children = { cell(fmt(cost_rows.lessDataKey(T.lessData), { n = tostring(T.lessData) }), "font-scale-annotation") } },
			}
		end
		local rows = { builtin.Row{ cells = {
			cell(_("running_costs_col_state"), "font-scale-annotation"),
			cell(_("running_costs_col_time"), "font-scale-annotation"),
			cell(_("running_costs_col_cost"), "font-scale-annotation, kampfmoehre-rc-money"),
		} } }
		for __, r in ipairs(T.rows) do
			rows[#rows + 1] = builtin.Row{ cells = {
				classCell(r, cell),
				builtin.Component{
					meta = { class = "kampfmoehre-rc-barcell" },
					layout = builtin.BoxLayout{
						orientation = builtin.type.Orientation.Horizontal,
						children = {
							builtin.ProgressBar{
								meta = { class = "font-scale-annotation, kampfmoehre-rc-bar" .. colourClass(r.colour) },
								value = r.share,
								label = string.format("%d %%", round(r.share * 100)),
							},
						},
					},
				},
				cell(money(r.amount), "font-scale-body, negative, kampfmoehre-rc-money"),
			} }
		end
		if T.surcharge then
			rows[#rows + 1] = builtin.Row{ cells = {
				cell(fmt("running_costs_class_surcharge", { pct = tostring(T.surcharge.pct and round(T.surcharge.pct) or 0) })),
				cell(""),
				cell(money(T.surcharge.amount), "font-scale-body, negative, kampfmoehre-rc-money"),
			} }
		end
		rows[#rows + 1] = builtin.Row{ cells = {
			cell(_("running_costs_sum"), "font-scale-body, bold"),
			cell(""),
			cell(money(T.sum), "font-scale-body, bold, negative, kampfmoehre-rc-money"),
		} }
		children[#children + 1] = builtin.TableLayout{ rows = rows, columnWeights = { -1, 10, -1 } }
		if T.booked then
			children[#children + 1] = cell(fmt("running_costs_booked", { amount = money(T.booked) }), "font-scale-annotation")
		end
		-- income table (0.2.0)
		local TI = T.income
		if TI then
			children[#children + 1] = builtin.Component{
				meta = { tooltip = _("running_costs_header_tooltip") },
				layout = builtin.BoxLayout{ children = { cell(fmt("running_costs_income_header", { minutes = tostring(cost_rows.minutes(T.coverageMs)) })) } },
			}
			if TI.empty then
				children[#children + 1] = cell(_("running_costs_no_income"))
				if TI.mode == "own" and TI.booked and TI.booked > 0 then
					children[#children + 1] = cell(fmt("running_costs_income_booked", { amount = money(TI.booked) }), "font-scale-annotation")
				end
			else
				local irows = { builtin.Row{ cells = {
					cell(_("running_costs_col_cargo"), "font-scale-annotation"),
					cell(_("running_costs_col_items"), "font-scale-annotation, kampfmoehre-rc-num"),
					cell(_("running_costs_col_income"), "font-scale-annotation, kampfmoehre-rc-money"),
					cell(_("running_costs_col_per_item"), "font-scale-annotation, kampfmoehre-rc-money"),
					cell(_("running_costs_col_on_time"), "font-scale-annotation, kampfmoehre-rc-num"),
					cell(_("running_costs_col_capacity"), "font-scale-annotation, kampfmoehre-rc-num"),
				} } }
				for __, r in ipairs(TI.rows) do
					local name, icon = cargoNameAndIcon(r.key)
					local cargoCell
					if icon then
						cargoCell = builtin.Component{
							meta = { tooltip = name },
							layout = builtin.BoxLayout{ children = {
								builtin.ImageView{ meta = { class = "kampfmoehre-rc-cargo" }, path = icon, scaling = builtin.type.ImageViewScaling.AutoFit },
							} },
						}
					else
						cargoCell = cell(name)
					end
					local cap = TI.capacity[r.key]
					irows[#irows + 1] = builtin.Row{ cells = {
						cargoCell,
						cell(tostring(r.n), "font-scale-body, kampfmoehre-rc-num"),
						cell(money(r.income), "font-scale-body, positive, kampfmoehre-rc-money"),
						cell(r.perItem and money(r.perItem) or "–", "font-scale-body, kampfmoehre-rc-money"),
						cell(r.onTimeShare and string.format("%d %%", round(r.onTimeShare * 100)) or "–", "font-scale-body, kampfmoehre-rc-num"),
						cell(cap and tostring(cap) or "–", "font-scale-body, kampfmoehre-rc-num"),
					} }
				end
				irows[#irows + 1] = builtin.Row{ cells = {
					cell(_("running_costs_sum"), "font-scale-body, bold"),
					cell(tostring(TI.sum.n), "font-scale-body, bold, kampfmoehre-rc-num"),
					cell(money(TI.sum.income), "font-scale-body, bold, positive, kampfmoehre-rc-money"),
					cell(""), cell(""), cell(""),
				} }
				children[#children + 1] = builtin.TableLayout{ rows = irows, columnWeights = { -1, -1, -1, -1, -1, -1 } }
				if TI.mode == "own" and TI.booked then
					if (TI.pending or 0) > 0 then
						children[#children + 1] = cell(fmt("running_costs_income_booked_pending", { amount = money(TI.booked), pending = money(TI.pending) }), "font-scale-annotation")
					else
						children[#children + 1] = cell(fmt("running_costs_income_booked", { amount = money(TI.booked) }), "font-scale-annotation")
					end
				elseif TI.mode == "line" then
					children[#children + 1] = cell(_("running_costs_income_line_factor"), "font-scale-annotation")
				else
					children[#children + 1] = cell(_("running_costs_income_raw"), "font-scale-annotation")
				end
			end
			-- result line
			if T.result ~= nil then
				children[#children + 1] = builtin.Component{
					meta = { tooltip = _("running_costs_result_tooltip") },
					layout = builtin.BoxLayout{ children = {
						cell(fmt("running_costs_result", { amount = money(T.result) }), "font-scale-body, bold, " .. (T.result >= 0 and "positive" or "negative")),
					} },
				}
			else
				children[#children + 1] = builtin.Component{
					meta = { tooltip = _("running_costs_income_raw") },
					layout = builtin.BoxLayout{ children = { cell(fmt("running_costs_result", { amount = "–" }), "font-scale-body, bold") } },
				}
			end
		end
		return builtin.BoxLayout{ orientation = builtin.type.Orientation.Vertical, children = children }
	end)

	-- Vehicle window: live line + collapsible table -------------------------------

	local function liveData(v)
		local okT, tv = pcall(api.engine.getComponent, v, api.type.ComponentType.TRANSPORT_VEHICLE)
		if not okT or not tv then return nil end
		local okR, rc = pcall(api.engine.util.vehicle.getRunningCost, v)
		local okS, speed = pcall(api.engine.util.vehicle.getSpeed, v)
		local key = classes.classify(stateName(tv.state), (okS and speed) or 0)
		if key == "waiting" then
			-- standing in the approach of a station (0.4.0): one cheap component read
			local okM, mp = pcall(api.engine.getComponent, v, api.type.ComponentType.MOVE_PATH)
			if okM and mp and mp.dyn and mp.dyn.approachingStation == true then key = "station" end
		elseif key == "driving" then
			-- holding (0.4.0) is decided by the sampler (episode memory); its
			-- summary is at most one sample old
			if isHolding(gsComponent(), v) then key = "holding" end
		end
		local L = cost_rows.live((okR and rc) or 0, staticPerYear(tv), key, classes)
		L.key = key
		return L
	end

	local function sameLive(a, b)
		if not a or not b then return (a or nil) == (b or nil) end
		return a.key == b.key and round(a.perMin) == round(b.perMin) and a.surchargePct == b.surchargePct
	end

	local function liveText(L)
		if not L then return _("running_costs_no_data"), "" end
		local cl = classes.byKey[L.key]
		local text = fmt("running_costs_now", { rate = money(L.perMin) })
			.. " · " .. fmt(cl and cl.shortKey or "running_costs_short_driving", { factor = tostring(round(L.factor * 100)) })
		if L.surchargePct > 0 then
			text = text .. " · " .. fmt("running_costs_condition", { pct = tostring(L.surchargePct) })
		end
		local class = ""
		if L.colour == "ok" or L.colour == "off" then class = ", success"
		elseif L.colour == "warn" then class = ", kampfmoehre-rc-warn" end
		return text, class
	end

	local M = {}

	M.VehiclePlugin = react.RegisterPluginRecipe(
		{ id = "::VehicleEowExtensionPoint" }, "KampfmoehreRunningCostsVehicle",
		function(params)
			-- false instead of nil: a react state must hold a value
			local state = react.useStateLazy(function() return liveData(params.entityId) or false end)
			react.onStepTimer(function()
				local now = liveData(params.entityId) or false
				if not sameLive(now, state:old()) then state:set(now) end
			end, 1)
			local text, class = liveText(state:old())
			local canCollapse = type(params.getCollapsibleExpanded) == "function" and type(params.setCollapsibleExpanded) == "function"
			local tooltip = fmt("running_costs_vehicle_tooltip", { minutes = tostring(cost_rows.minutes(yearMs())) })
			return builtin.BoxLayout{
				meta = { class = "box-plugin-vertical-space" },
				orientation = builtin.type.Orientation.Vertical,
				children = {
					content_card.ContentCard{
						initialCalloutTextPermanent = "",
						extraChildrenPermanent = {
							builtin.Component{
								meta = { tooltip = tooltip },
								layout = builtin.BoxLayout{
									orientation = builtin.type.Orientation.Horizontal,
									children = {
										builtin.ImageView{
											path = "::/gui/entity_window/icons/symbol_dollar_gear.tga",
											scaling = builtin.type.ImageViewScaling.AutoFit,
										},
										builtin.TextView{
											meta = { class = "font-scale-body" .. class },
											text = "  " .. text,
										},
									},
								},
							},
						},
						initialCalloutTextCollapsible = canCollapse and "" or nil,
						recipeAndParamCollapsible = canCollapse and content_card.makeRecipeAndParam(CostTable, { vehicles = { params.entityId } }) or nil,
						setCollapsibleExpanded = canCollapse and function(v) params.setCollapsibleExpanded(CARD_KEY, v) end or nil,
						collapsibleExpanded = canCollapse and params.getCollapsibleExpanded(CARD_KEY) or nil,
						gameCtx = params.gameCtx,
						showOnRightSide = params.showCalloutOnRightSide,
					},
				},
			}
		end)

	-- Line window: the table inside the "Balance" card -------------------------

	-- renders the game's balance graph recipe plus our table for the line
	local BalanceWithCosts = react.RegisterRecipe("KampfmoehreRunningCostsBalance", function(p)
		return builtin.BoxLayout{
			orientation = builtin.type.Orientation.Vertical,
			children = {
				p.inner.recipe(p.inner.param),
				CostTable{ line = p.line },
			},
		}
	end)

	-- Wrap content_card.ContentCard (the module table is shared with the base
	-- scripts, so line_eow's call reaches this function). Only the card with
	-- localKey "lineBalance" is touched; forward all arguments.
	local AirportLine   -- 0.5.0, defined below (an upvalue here, not a global)
	local origContentCard = content_card.ContentCard
	content_card.ContentCard = function(...)
		local n = select('#', ...)
		local params = select(n, ...)
		local key = type(params) == "table" and type(params.meta) == "table" and params.meta.localKey or nil
		local inner = key and params.recipeAndParamPermanent or nil
		if key == "lineBalance" and type(inner) == "table" and inner.recipe ~= BalanceWithCosts then
			local line = type(inner.param) == "table" and inner.param.entityId or nil
			if line ~= nil then
				params.recipeAndParamPermanent = content_card.makeRecipeAndParam(BalanceWithCosts, { inner = inner, line = line })
			end
		elseif key == "stationGroupStatistics" and type(inner) == "table" and AirportLine ~= nil and params.extraChildrenPermanent == nil then
			-- airport window (0.5.0): the missed-approach line below the statistics
			-- chart, behind the card's own separator line (the window's plugin
			-- slot is above the waiting hall, where the number read as passengers)
			local sg = type(inner.param) == "table" and inner.param.entityId or nil
			if sg ~= nil then
				params.extraChildrenPermanent = { AirportLine{ entityId = sg } }
			end
		end
		return origContentCard(...)
	end

	-- Depot / maintenance building window: the maintenance fee card (0.3.0) ------
	--
	-- The game books "Maintenance Vehicles" as a pool fee: 25 % of the running
	-- cost of every vehicle a building lists in its pool, per second listed,
	-- also at 100 % condition (measured 2026-10-30). The sampler keeps one ring
	-- per building under `pool` and the buildings per vehicle under
	-- `maintainedBy`; both are read by path like the summaries.

	local FEE_CARD_KEY = "kampfmoehreRunningCostsFee"
	local poolNativeFailed = false
	local poolCopy = { time = nil, st = nil }
	-- state[key][sub] of the sampler (state[key] when sub is nil), or nil
	local function stateEntry(gs, key, sub)
		if not gs then return nil end
		if not poolNativeFailed then
			local ok, r = pcall(function()
				local native = gs.state_native
				if native == nil then return "nostate" end
				local nv = native:findPath(sub ~= nil and { key, sub } or { key })
				if nv == nil then return false end
				return nv:asTable()
			end)
			if ok then
				if type(r) == "table" then return r end
				return nil   -- no entry (yet) or no state yet
			end
			poolNativeFailed = true
			log.message(LOG_PREFIX .. "pool rings read via a copy of the whole state (findPath/asTable unavailable)")
		end
		local now = gameTime()
		if poolCopy.time == nil or now - poolCopy.time >= SAMPLE_S * 1000 or now < poolCopy.time then
			local okS, st = pcall(function() return gs.state end)
			poolCopy.time, poolCopy.st = now, (okS and type(st) == "table") and st or nil
		end
		local t = poolCopy.st and poolCopy.st[key]
		if type(t) ~= "table" then return nil end
		if sub == nil then return t end
		return t[sub] or t[tostring(sub)]
	end

	-- the account the fee is booked on: the building's construction
	local function depotAccount(d)
		local ok, c = pcall(api.engine.system.streetConnectorSystem.getConstructionEntityForDepot, d)
		if ok and type(c) == "number" and c >= 0 then return c end
		return d
	end

	local function buildingName(b)
		local ok, n = pcall(api.engine.util.getEntityName, b)
		if ok and type(n) == "string" and n ~= "" then return n end
		local okC, c = pcall(api.engine.util.getEntityName, depotAccount(b))
		if okC and type(c) == "string" and c ~= "" then return c end
		return tostring(b)
	end

	-- "Maintenance Vehicles" booked on the account over [t0, t1] (positive), nil when unreadable
	local function bookedMaintenance(account, t0, t1)
		if account == nil or t1 - t0 < 2 * BOOKING_LUMP_MS then return nil end
		local t = api.type.JournalEntry.Maintenance.VEHICLE_MAINTENANCE
		if t == nil then return nil end
		local ok, v = pcall(api.engine.util.finance.calculateBalance, { account }, t0, t1, true, t)
		if not ok or type(v) ~= "number" then return nil end
		return -v
	end

	-- one computation per building and SAMPLE_S: the collapsed line and the
	-- expanded table share it
	local feeCache = {}
	local feeDataNow
	local function feeData(d)
		local now = gameTime()
		local c = feeCache[d]
		if c and c.time <= now and now - c.time < SAMPLE_S * 1000 then return c.T end
		local T = feeDataNow(d)
		feeCache[d] = { time = now, T = T }
		return T
	end

	feeDataNow = function(d)
		local gs = gsComponent()
		local now = gameTime()
		local win = yearMs()
		local entries, cov = cost_history.windowPool(stateEntry(gs, "pool", d), now, win)
		-- sold vehicles and demolished buildings (the sweep lags up to 60 s)
		local mb, gone = {}, {}
		local function exists(e)
			if gone[e] ~= nil then return not gone[e] end
			local ok, ex = pcall(api.engine.entityExists, e)
			gone[e] = (ok and ex == false) or false
			return not gone[e]
		end
		local flatMb = stateEntry(gs, "mb")   -- one flat table for all vehicles
		for v in pairs(entries) do
			exists(v)
			local set = fee_rows.buildingsOf(flatMb, v)
			for b in pairs(set) do exists(b) end
			mb[v] = set
		end
		local T = fee_rows.build(entries, d, mb, gone)
		T.coverageMs = cov
		T.names, T.lines = {}, {}
		for __, r in ipairs(T.rows) do
			-- the vehicle's line for the name tooltip (the game numbers vehicles company-wide);
			-- 0.6.2: straight from the component (summaries no longer carry the line)
			local okT, tv = pcall(api.engine.getComponent, r.v, api.type.ComponentType.TRANSPORT_VEHICLE)
			local line = okT and tv and tv.line or nil
			if type(line) == "number" and line >= 0 then T.lines[r.v] = entityName(line) end
			for __, b in ipairs(r.elsewhere) do
				if T.names[b] == nil then T.names[b] = buildingName(b) end
			end
		end
		local account = depotAccount(d)
		T.booked = nil
		if not T.empty and T.coverageMs >= 2 * BOOKING_LUMP_MS then
			T.booked = bookedMaintenance(account, now - T.coverageMs, now)
		end
		T.year = bookedMaintenance(account, now - win, now)
		local function pct(x) return x and tostring(round(x * 1000)) or "" end
		local sig = { tostring(T.empty), tostring(round(T.fee)), tostring(fee_rows.minutes(T.coverageMs)), tostring(T.sold) .. ":" .. round(T.soldFee),
			tostring(T.booked and round(T.booked) or ""), tostring(T.year and round(T.year) or ""),
			pct(T.goodShare), pct(T.fullShare), pct(T.elsewhereShare) }
		for __, r in ipairs(T.rows) do
			sig[#sig + 1] = tostring(r.v) .. ":" .. round(r.fee) .. ":" .. round(r.seconds) .. ":"
				.. tostring(r.c0 and round(r.c0 * 100) or "") .. ":" .. tostring(r.c1 and round(r.c1 * 100) or "") .. ":" .. #r.elsewhere .. ":" .. tostring(T.lines[r.v])
		end
		T.sig = table.concat(sig, "|")
		return T
	end

	-- long (user-chosen) vehicle names would widen the name column past the
	-- card: cut to NAME_CHARS code points + "…", full name in the tooltip
	local NAME_CHARS = 18
	local function shorten(name)
		local chars = {}
		for ch in tostring(name):gmatch("[%z\1-\127\194-\244][\128-\191]*") do chars[#chars + 1] = ch end
		if #chars <= NAME_CHARS then return name, false end
		return table.concat(chars, "", 1, NAME_CHARS - 1) .. "…", true
	end

	-- condition as whole percent, at entry → when last seen in the pool: "53 → 100"
	-- (a vehicle that left wears down again; "now" would blame the building)
	local function conditionText(c0, c1)
		local a = c0 and tostring(round(c0 * 100)) or "–"
		local b = c1 and tostring(round(c1 * 100)) or "–"
		return a .. " → " .. b
	end

	-- collapsed card: first line (fee, good share), second line (elsewhere) or nil
	local function feeLines(T)
		if T.empty then return _("running_costs_fee_none"), nil end
		local fee = money(T.fee)
		if T.fullShare == nil then return fmt("running_costs_fee_line_raw", { fee = fee }), nil end
		local first = fmt("running_costs_fee_line", { fee = fee, pct = tostring(round(T.fullShare * 100)) })
		if T.elsewhereShare == nil then return first, nil end
		return first, fmt("running_costs_fee_elsewhere_line", { elsewhere = tostring(round(T.elsewhereShare * 100)) })
	end

	local FeeTable = react.RegisterRecipe("KampfmoehreRunningCostsFeeTable", function(p)
		local state = react.useStateLazy(function() return feeData(p.building) end)
		react.onStepTimer(function()
			local now = feeData(p.building)
			if now.sig ~= state:old().sig then state:set(now) end
		end, SAMPLE_S)
		local T = state:old()
		local function cell(text, class)
			return builtin.TextView{ meta = { class = class or "font-scale-body" }, text = text }
		end
		if T.empty then
			return builtin.BoxLayout{ children = { cell(_("running_costs_fee_none")) } }
		end
		local children = {}
		children[#children + 1] = builtin.Component{
			meta = { tooltip = _("running_costs_header_tooltip") },
			layout = builtin.BoxLayout{ children = { cell(fmt("running_costs_fee_header", { minutes = tostring(fee_rows.minutes(T.coverageMs)) })) } },
		}
		-- a TextView takes a tooltip directly (base: line_manager_panel.tl); a
		-- Component wrapper would lose the text's right gravity in the cell
		local function header(key, tipKey, numeric)
			return builtin.TextView{
				meta = { class = "font-scale-annotation" .. (numeric and ", kampfmoehre-rc-num" or ""), tooltip = _(tipKey) },
				text = _(key),
			}
		end
		-- rows carry a stable identity: when a vehicle row is appended, the
		-- engine otherwise reuses the former sum row's nodes for it and shows
		-- half-updated cells for a moment (fee in the minutes column)
		local rows = { builtin.Row{ meta = { localKey = "head" }, cells = {
			cell(_("running_costs_fee_col_vehicle"), "font-scale-annotation"),
			header("running_costs_fee_col_minutes", "running_costs_fee_col_minutes_tooltip", true),
			cell(_("running_costs_fee_col_fee"), "font-scale-annotation, kampfmoehre-rc-money"),
			header("running_costs_fee_col_condition", "running_costs_fee_col_condition_tooltip", false),
			header("running_costs_fee_col_elsewhere", "running_costs_fee_col_elsewhere_tooltip", true),
		} } }
		for __, r in ipairs(T.rows) do
			local elsewhereCell
			if #r.elsewhere > 0 then
				local lines = { _("running_costs_fee_elsewhere_tooltip") }
				for __, b in ipairs(r.elsewhere) do lines[#lines + 1] = T.names[b] or tostring(b) end
				elsewhereCell = builtin.TextView{
					meta = { class = "font-scale-body, kampfmoehre-rc-num", tooltip = table.concat(lines, "\n") },
					text = tostring(#r.elsewhere),
				}
			else
				elsewhereCell = cell("", "font-scale-body, kampfmoehre-rc-num")
			end
			-- the name opens the vehicle window like the game's own vehicle list
			-- (entity_window_util.VehicleCell); full name and line in the tooltip
			local fullName = entityName(r.v)
			local shortName = shorten(fullName)
			local tip = T.lines[r.v] and (fullName .. "\n" .. T.lines[r.v]) or fullName
			local vehicle = r.v
			local nameCell = builtin.Button{
				meta = { class = "kampfmoehre-rc-namebutton", tooltip = tip },
				content = builtin.BoxLayout{ children = { cell(shortName) } },
				onClick = function()
					react.fireEvent(nil, "selectEntity", { entity = vehicle, stack = true })
				end,
			}
			rows[#rows + 1] = builtin.Row{ meta = { localKey = "v" .. tostring(r.v) }, cells = {
				nameCell,
				cell(tostring(fee_rows.minutes(r.seconds * 1000)), "font-scale-body, kampfmoehre-rc-num"),
				cell(money(r.fee), "font-scale-body, negative, kampfmoehre-rc-money"),
				cell(conditionText(r.c0, r.c1)),
				elsewhereCell,
			} }
		end
		if T.sold > 0 then
			rows[#rows + 1] = builtin.Row{ meta = { localKey = "sold" }, cells = {
				cell(fmt("running_costs_fee_sold", { n = tostring(T.sold) })),
				cell(""),
				cell(money(T.soldFee), "font-scale-body, negative, kampfmoehre-rc-money"),
				cell(""), cell(""),
			} }
		end
		rows[#rows + 1] = builtin.Row{ meta = { localKey = "sum" }, cells = {
			cell(_("running_costs_sum"), "font-scale-body, bold"),
			cell(""),
			cell(money(T.fee), "font-scale-body, bold, negative, kampfmoehre-rc-money"),
			cell(""), cell(""),
		} }
		-- the name column takes what the number columns leave
		children[#children + 1] = builtin.TableLayout{ rows = rows, columnWeights = { 10, -1, -1, -1, -1 } }
		if T.booked then
			children[#children + 1] = cell(fmt("running_costs_booked", { amount = money(T.booked) }), "font-scale-annotation")
		end
		return builtin.BoxLayout{ orientation = builtin.type.Orientation.Vertical, children = children }
	end)

	local function sameFeeLine(a, b)
		return a.line == b.line and a.second == b.second and a.tooltip == b.tooltip
	end
	local function feeLineData(d)
		local T = feeData(d)
		local line, second = feeLines(T)
		return {
			line = line,
			second = second or false,
			tooltip = fmt("running_costs_fee_tooltip", {
				good = tostring(T.goodShare and round(T.goodShare * 100) or 0),
				year = T.year and money(T.year) or "–",
			}),
		}
	end

	M.MaintenanceFeePlugin = react.RegisterPluginRecipe(
		{ id = "::MaintenanceStationEowExtensionPoint" }, "KampfmoehreRunningCostsMaintenance",
		function(params)
			if params.ownershipState ~= "Player" then
				return builtin.BoxLayout{ children = {} }
			end
			local state = react.useStateLazy(function() return feeLineData(params.entityId) end)
			react.onStepTimer(function()
				local now = feeLineData(params.entityId)
				if not sameFeeLine(now, state:old()) then state:set(now) end
			end, SAMPLE_S)
			local L = state:old()
			local canCollapse = type(params.getCollapsibleExpanded) == "function" and type(params.setCollapsibleExpanded) == "function"
			-- two short lines: a long text next to the icon wraps at the full
			-- width and overflows the card by the icon's width
			local lines = {
				builtin.BoxLayout{
					orientation = builtin.type.Orientation.Horizontal,
					children = {
						builtin.ImageView{
							path = "::/gui/entity_window/icons/symbol_dollar_gear.tga",
							scaling = builtin.type.ImageViewScaling.AutoFit,
						},
						builtin.TextView{ meta = { class = "font-scale-body" }, text = "  " .. L.line },
					},
				},
			}
			if L.second then
				lines[#lines + 1] = builtin.TextView{ meta = { class = "font-scale-annotation" }, text = L.second }
			end
			return builtin.BoxLayout{
				meta = { class = "box-plugin-vertical-space" },
				orientation = builtin.type.Orientation.Vertical,
				children = {
					content_card.ContentCard{
						initialCalloutTextPermanent = "",
						extraChildrenPermanent = {
							builtin.Component{
								meta = { tooltip = L.tooltip },
								layout = builtin.BoxLayout{ orientation = builtin.type.Orientation.Vertical, children = lines },
							},
						},
						initialCalloutTextCollapsible = canCollapse and "" or nil,
						recipeAndParamCollapsible = canCollapse and content_card.makeRecipeAndParam(FeeTable, { building = params.entityId }) or nil,
						setCollapsibleExpanded = canCollapse and function(v) params.setCollapsibleExpanded(FEE_CARD_KEY, v) end or nil,
						collapsibleExpanded = canCollapse and params.getCollapsibleExpanded(FEE_CARD_KEY) or nil,
						gameCtx = params.gameCtx,
						showOnRightSide = params.showCalloutOnRightSide,
					},
				},
			}
		end)

	-- Missed approaches per airport (0.5.0): one line below the chart of the
	-- "Statistics" card of an airport's station group window, from the
	-- sampler's `airG` ring of that station group. The window's own plugin
	-- slot sits above the waiting hall and terminals, where the line read as
	-- a passenger figure, so the ContentCard wrapper above adds the line as an
	-- extra child of the statistics card (localKey "stationGroupStatistics");
	-- the recipe draws the card's separator line in front of it.

	-- a station group is an airport when one of its stations' constructions
	-- comes from the game's "station/air/" folder (or is named like one); a
	-- station group with recorded approaches shows the line in any case
	local airportCache = {}
	local function isAirport(sg)
		local c = airportCache[sg]
		if c ~= nil then return c end
		local found = false
		pcall(function()
			local g = api.engine.getComponent(sg, api.type.ComponentType.STATION_GROUP)
			for __, st in ipairs(g and g.stations or {}) do
				local con = api.engine.system.streetConnectorSystem.getConstructionEntityForStation(st)
				if type(con) == "number" and con >= 0 then
					local cc = api.engine.getComponent(con, api.type.ComponentType.CONSTRUCTION)
					local fn = cc and tostring(cc.fileName):lower() or ""
					if fn:find("/air/", 1, true) or fn:find("airport", 1, true) or fn:find("airfield", 1, true) then found = true end
				end
			end
		end)
		airportCache[sg] = found
		return found
	end

	-- { show, n = count or nil ("–") }; nil until the sampler has a state
	local function airportLineData(sg)
		local gs = gsComponent()
		local sampled = false
		pcall(function() sampled = gs ~= nil and gs.state_native ~= nil end)
		local ring = sampled and stateEntry(gs, "airG", sg) or nil
		local n = sampled and airports.count(ring, gameTime(), yearMs(), cost_history) or nil
		local trend = sampled and airports.trend(ring, gameTime(), yearMs(), cost_history) or 0
		return { show = ring ~= nil or isAirport(sg), n = n, trend = trend }
	end

	AirportLine = react.RegisterRecipe("KampfmoehreRunningCostsAirportLine", function(p)
		local state = react.useStateLazy(function() return airportLineData(p.entityId) end)
		react.onStepTimer(function()
			local now = airportLineData(p.entityId)
			local old = state:old()
			if now.show ~= old.show or now.n ~= old.n or now.trend ~= old.trend then state:set(now) end
		end, SAMPLE_S)
		local L = state:old()
		if not L.show then
			return builtin.BoxLayout{ children = {} }
		end
		local minutes = tostring(fee_rows.minutes(yearMs()))
		local third = tostring(math.max(1, round(fee_rows.minutes(yearMs()) / 3)))
		local rowChildren = {
			builtin.ImageView{
				path = "::/gui/line_vehicle_mgmt/icons/vehicle_airplane_18.tga",
				scaling = builtin.type.ImageViewScaling.AutoFit,
			},
			builtin.TextView{
				meta = { class = "font-scale-body" },
				text = "  " .. fmt("running_costs_airport_line", { n = L.n ~= nil and tostring(L.n) or "–", min = minutes }),
			},
		}
		-- clearly rising (red) or falling (green) against the third of the window before
		if L.trend ~= 0 then
			rowChildren[#rowChildren + 1] = builtin.TextView{
				meta = { class = "font-scale-body, " .. (L.trend > 0 and "negative" or "success") },
				text = L.trend > 0 and " ↑" or " ↓",
			}
		end
		return builtin.BoxLayout{
			orientation = builtin.type.Orientation.Vertical,
			children = {
				builtin.Component{ meta = { class = "kampfmoehre-rc-sep" } },   -- the card's separator line with more room (running_costs.css.lua)
				builtin.Component{
					meta = { tooltip = fmt("running_costs_airport_tooltip", { min = minutes, third = third }) },
					layout = builtin.BoxLayout{ orientation = builtin.type.Orientation.Horizontal, children = rowChildren },
				},
			},
		}
	end)

	-- Infrastructure upkeep per town area (0.6.0) -----------------------------
	-- One scan over all towns (area_scan.lua over area_env.lua) computes the
	-- player's yearly infrastructure upkeep per town area by category; the
	-- entry plugin feeds it a few ms per frame, a finished scan fires AREA_EVENT
	-- and the mounted cards re-read it. Cards re-trigger a scan only while one
	-- is open and the result is older than AREA_TTL_US.
	local AREA_EVENT = "kampfmoehreRunningCostsAreaUpkeep"
	local AREA_CARD_KEY = "kampfmoehreRunningCostsAreaUpkeep"
	local AREA_TTL_US = 30 * 1000000
	local AREA_BUDGET_US = 4000
	local AREA_MAX_FAILURES = 3
	local areaScanner = nil          -- created on first use (area_env.new needs the engine)
	local areaScannerFailed = false  -- env could not be built, or AREA_MAX_FAILURES steps raised: cards show "–"
	local areaFailures = 0
	local areaCards = 0              -- mounted card instances

	local function areaScannerGet()
		if areaScanner ~= nil or areaScannerFailed then return areaScanner end
		local ok, env = pcall(area_env.new, area_upkeep)
		if ok and env then
			areaScanner = area_scan.new(env, area_upkeep)
		else
			areaScannerFailed = true
			log.message(LOG_PREFIX .. "area scan unavailable: " .. tostring(env))
		end
		return areaScanner
	end

	-- start a scan if there is none or the result is older than the TTL
	local function areaWant()
		local S = areaScannerGet()
		if S == nil or areaScannerFailed or S.running() then return end
		local age = S.age()   -- by the scanner's own clock
		if age == nil or age >= AREA_TTL_US then S.start() end
	end

	-- one slice per frame while a scan runs (entry plugin's onStep)
	local function areaStep()
		local S = areaScanner
		if S == nil or not S.running() then return end
		local ok, finished = pcall(S.step, AREA_BUDGET_US)
		if not ok then
			-- drop the scan instead of retrying the failing slice every frame;
			-- after a few failed scans the feature switches itself off ("–")
			S.abort()
			areaFailures = areaFailures + 1
			if areaFailures >= AREA_MAX_FAILURES then areaScannerFailed = true end
			log.message(LOG_PREFIX .. "area scan step failed (" .. areaFailures .. "): " .. tostring(finished))
			api.gui.fireReactEvent(AREA_EVENT, {})
			return
		end
		if finished then
			local st = S.stats() or {}
			log.message(string.format(LOG_PREFIX .. "area scan: %d towns, %d constructions, %d edges, %d objects in %d steps, %.0f ms; all towns %s/year",
				st.towns or 0, st.constructions or 0, st.edges or 0, st.objects or 0, st.steps or 0, (st.durationUs or 0) / 1000, money(S.grandTotal() or 0)))
			api.gui.fireReactEvent(AREA_EVENT, {})
		end
	end

	local function km(meters)
		return string.format("%.1f", (meters or 0) / 1000)
	end
	-- "{amount}/Year" like the station windows (both are base-game keys)
	local function yearly(x)
		return fmt("{maintenanceCost}/{maintenancePeriod}", { maintenanceCost = money(x), maintenancePeriod = _("Year") })
	end

	local AreaTable = react.RegisterRecipe("KampfmoehreRunningCostsAreaTable", function(p)
		react.onMount(function()
			areaCards = areaCards + 1
			areaWant()
		end)
		react.onUnmount(function() areaCards = areaCards - 1 end)
		local version = react.useState(0)
		react.onEvent(AREA_EVENT, function() version:set(version:old() + 1) end)
		react.onStepTimer(function()
			if areaCards > 0 then areaWant() end
		end, 1)
		local expanded = react.useState({})
		local function cell(text, class)
			return builtin.TextView{ meta = { class = class or "font-scale-body" }, text = text }
		end
		local S = areaScanner
		local R = S and S.rows(p.town)
		if R == nil then
			-- no result yet; "–" once the scanner gave up (see areaStep)
			local text = areaScannerFailed and "–" or _("running_costs_area_calculating")
			return builtin.BoxLayout{ children = { cell(text, "font-scale-annotation") } }
		end
		local function toggle(key)
			return function()
				local copy = {}
				for k, v in pairs(expanded:old()) do copy[k] = v end
				copy[key] = not copy[key]
				expanded:set(copy)
			end
		end
		local function label(r)
			local text = _("running_costs_area_" .. r.key)
			if r.meters ~= nil then text = fmt("running_costs_area_km", { label = text, km = km(r.meters) }) end
			return text
		end
		local function edgeTooltip(r)
			local lines = {}
			if r.bridges then lines[#lines + 1] = fmt("running_costs_area_bridges", { km = km(r.bridges.meters), amount = money(r.bridges.extra) }) end
			if r.tunnels then lines[#lines + 1] = fmt("running_costs_area_tunnels", { km = km(r.tunnels.meters), amount = money(r.tunnels.extra) }) end
			lines[#lines + 1] = _("running_costs_area_inside_note")
			return table.concat(lines, "\n")
		end
		local rows = { builtin.Row{ meta = { localKey = "total" }, cells = {
			builtin.TextView{ meta = { class = "font-scale-body, bold", tooltip = _("running_costs_area_total_tooltip") }, text = _("running_costs_area_total") },
			-- a town without any of the player's infrastructure: plain white 0
			cell(yearly(R.total), "font-scale-body, bold, " .. (R.total >= 0.5 and "negative, " or "") .. "kampfmoehre-rc-money"),
		} } }
		for __, r in ipairs(R.rows) do
			local isOpen = r.children ~= nil and expanded:old()[r.key] == true
			local labelChildren = {}
			if r.children ~= nil then
				labelChildren[#labelChildren + 1] = builtin.Button{
					meta = { class = "kampfmoehre-rc-namebutton" },
					content = builtin.BoxLayout{ children = {
						builtin.ImageView{ path = isOpen and "::/gui/builtin/combobox/arrow_down.tga" or "::/gui/builtin/combobox/arrow_right.tga" },
					} },
					onClick = toggle(r.key),
				}
			end
			if r.meters ~= nil then
				labelChildren[#labelChildren + 1] = builtin.TextView{ meta = { class = "font-scale-body", tooltip = edgeTooltip(r) }, text = label(r) }
			else
				labelChildren[#labelChildren + 1] = cell(label(r))
			end
			-- a TableLayout cell must not be a layout itself: wrap the toggle +
			-- label row in a Component (like the bar cells of CostTable)
			rows[#rows + 1] = builtin.Row{ meta = { localKey = r.key }, cells = {
				builtin.Component{ layout = builtin.BoxLayout{ orientation = builtin.type.Orientation.Horizontal, children = labelChildren } },
				cell(yearly(r.amount), "font-scale-body, negative, kampfmoehre-rc-money"),
			} }
			if isOpen then
				for ___, c in ipairs(r.children) do
					local text = c.key and _("running_costs_area_" .. c.key) or c.label
					if c.meters ~= nil then text = fmt("running_costs_area_km", { label = text, km = km(c.meters) }) end
					rows[#rows + 1] = builtin.Row{ meta = { localKey = r.key .. ":" .. tostring(c.key or c.group) }, cells = {
						cell("    " .. text, "font-scale-annotation"),
						cell(yearly(c.amount), "font-scale-annotation, negative, kampfmoehre-rc-money"),
					} }
				end
			end
		end
		return builtin.BoxLayout{
			orientation = builtin.type.Orientation.Vertical,
			children = { builtin.TableLayout{ rows = rows, columnWeights = { 10, -1 } } },
		}
	end)

	-- Finance window tab (0.6.0 part 2) ---------------------------------------
	-- The finance window (game_mechanics/finance/account.tl, recipe FinanceAccount)
	-- builds its tab list as a literal; there is no extension point. We wrap
	-- builtin.TabWidgetChild (records each child's localKey) and builtin.TabWidget
	-- (appends our tab when the list contains the game's "cargolifetime_tab").
	-- The wrappers run inside recipes we do not control: no react hooks, every
	-- step in pcall, all arguments forwarded. The selected tab is mirrored via
	-- the wrapped onValueChange so the overview scans only while it is shown.
	local AREA_TAB_VALUE = "KampfmoehreRunningCostsArea"
	local AREA_TAB_MARKER = "cargolifetime_tab"
	local areaTabCurrent = nil       -- the finance window's selected tab value, as far as we know
	local areaTabInstalled = false

	local function financeTabEnabled()
		local ok, all = pcall(api.engine.config.getModParams)
		local mine = ok and type(all) == "table" and all["kampfmoehre_running_costs_1"] or nil
		local on = true
		if type(mine) == "table" and mine.finance_tab ~= nil then on = (mine.finance_tab == 2) end
		log.message(LOG_PREFIX .. "finance tab: " .. (on and "on" or "off") .. " (mod param)")
		return on
	end

	local function playerPresent()
		local ok, p = pcall(api.engine.util.getPlayer)
		return ok and type(p) == "number" and p >= 0
	end

	local function lastArg(...)
		return select(select('#', ...), ...)
	end

	-- current calendar year and the normalised price steps (pcall; nil on failure)
	local function priceStepInfo()
		local steps, year = nil, nil
		pcall(function()
			steps = area_upkeep.normaliseSteps(api.res.getBaseConfig().treeCostYearMultipliers)
			local gt = api.engine.getComponent(api.engine.util.getWorld(), api.type.ComponentType.GAME_TIME)
			year = api.engine.util.getCalendarDate(gt.gameTime).year
		end)
		if steps == nil or #steps == 0 or type(year) ~= "number" then return nil end
		return area_upkeep.nextPriceStep(steps, year), true
	end

	-- p = { selected = boolean }: the table of all towns inside the tab
	local AreaOverview = react.RegisterRecipe("KampfmoehreRunningCostsAreaOverview", function(p)
		local selected = p.selected == true
		react.onMount(function()
			areaCards = areaCards + 1
			if selected then areaWant() end
		end)
		react.onUnmount(function()
			areaCards = areaCards - 1
			-- the finance window is destroyed on close and rebuilt with its initial tab on
			-- reopen; without this reset a window closed on our tab would reopen on
			-- "Overview" with selected = true and keep scanning
			areaTabCurrent = nil
		end)
		local version = react.useState(0)
		react.onEvent(AREA_EVENT, function() version:set(version:old() + 1) end)
		react.onStepTimer(function()
			if selected then areaWant() end
		end, 1)
		local function cell(text, class)
			return builtin.TextView{ meta = { class = class or "font-scale-body" }, text = text }
		end
		local function amountCell(amount, bold, tooltip)
			local base = bold and "font-scale-body, bold, " or "font-scale-body, "
			local shown = (amount or 0) >= 0.5
			local class = base .. (shown and "negative, " or "") .. "kampfmoehre-rc-money"
			return builtin.TextView{ meta = { class = class, tooltip = tooltip }, text = shown and money(amount) or "–" }
		end
		local children = { content_card.ContentCard{ title = _("running_costs_area_overview_title") } }
		local S = areaScanner
		local towns = S and S.towns()
		if towns == nil then
			local text = areaScannerFailed and "–" or _("running_costs_area_calculating")
			children[#children + 1] = cell(text, "font-scale-annotation")
		else
			local O = area_upkeep.overview(S.result().acc, towns, tostring)
			-- total column last, like the base finance table (sum row below, total in the corner)
			local head = { cell(_("running_costs_area_col_town"), "font-scale-annotation") }
			for __, cat in ipairs(area_upkeep.CATEGORY_ORDER) do
				head[#head + 1] = cell(_("running_costs_area_" .. cat), "font-scale-annotation, kampfmoehre-rc-money")
			end
			head[#head + 1] = cell(_("running_costs_area_total"), "font-scale-annotation, kampfmoehre-rc-money")
			local rows = { builtin.Row{ meta = { localKey = "head" }, cells = head } }
			for __, r in ipairs(O.rows) do
				local town = r.town
				local fullName = entityName(town)
				local cells = {
					builtin.Button{
						meta = { class = "kampfmoehre-rc-namebutton", tooltip = fullName },
						content = builtin.BoxLayout{ children = { cell((shorten(fullName))) } },
						onClick = function()
							react.fireEvent(nil, "selectEntity", { entity = town, stack = true })
						end,
					},
				}
				for ___, cat in ipairs(area_upkeep.CATEGORY_ORDER) do
					local m = r.meters[cat]
					local tooltip = (m ~= nil and m > 0)
						and fmt("running_costs_area_km", { label = _("running_costs_area_" .. cat), km = km(m) }) or nil
					cells[#cells + 1] = amountCell(r.cats[cat], false, tooltip)
				end
				cells[#cells + 1] = amountCell(r.total, false)
				rows[#rows + 1] = builtin.Row{ meta = { localKey = "t" .. tostring(town) }, cells = cells }
			end
			local sum = { cell(_("running_costs_sum"), "font-scale-body, bold") }
			for __, cat in ipairs(area_upkeep.CATEGORY_ORDER) do sum[#sum + 1] = amountCell(O.sum.cats[cat], true) end
			sum[#sum + 1] = amountCell(O.sum.total, true)
			rows[#rows + 1] = builtin.Row{ meta = { localKey = "sum" }, cells = sum }
			local weights = { 10 }
			for i = 1, #area_upkeep.CATEGORY_ORDER + 1 do weights[#weights + 1] = -1 end
			children[#children + 1] = builtin.ScrollArea{
				content = builtin.Component{ layout = builtin.TableLayout{ rows = rows, columnWeights = weights } },
				-- like the base FinancesTable: no horizontal scrolling, so the content
				-- takes the full width and the weighted name column gets the rest
				horizontalPolicy = builtin.type.ScrollBarPolicy.AlwaysOff,
				verticalPolicy = builtin.type.ScrollBarPolicy.AsNeeded,
			}
		end
		local step, known = priceStepInfo()
		if known then
			local text = step and fmt("running_costs_area_next_step", { year = tostring(step.year), percent = tostring(step.percent) })
				or _("running_costs_area_no_step")
			children[#children + 1] = builtin.TextView{
				meta = { class = "font-scale-annotation", tooltip = _("running_costs_area_next_step_tooltip") },
				text = text,
			}
		end
		children[#children + 1] = cell(_("running_costs_area_overview_hint"), "font-scale-annotation")
		return builtin.BoxLayout{
			meta = { class = "content-layout" },
			orientation = builtin.type.Orientation.Vertical,
			children = children,
		}
	end)

	local function installFinanceTab()
		if areaTabInstalled then return end
		areaTabInstalled = true
		local origChild = builtin.TabWidgetChild
		local origWidget = builtin.TabWidget
		-- node -> localKey of the TabWidgetChild calls since the last TabWidget call. Reset after every
		-- TabWidget: assumes no TabWidget is built inline inside a sibling child's `item` before the
		-- outer call (true for account.tl, whose items are recipe nodes; a nested one would wipe the
		-- keys of earlier siblings and we would simply not inject).
		local keyOf = {}
		local logged = false
		local function logOnce(err)
			if not logged then
				logged = true
				log.message(LOG_PREFIX .. "finance tab wrapper failed, passing through: " .. tostring(err))
			end
		end
		builtin.TabWidgetChild = function(...)
			local node = origChild(...)
			pcall(function(params)
				if type(params) == "table" and type(params.localKey) == "string" then keyOf[node] = params.localKey end
			end, lastArg(...))
			return node
		end
		builtin.TabWidget = function(...)
			local n = select('#', ...)
			local params = lastArg(...)
			local ok, copy = pcall(function()
				if type(params) ~= "table" or type(params.tabs) ~= "table" then return nil end
				local keys = {}
				for i, node in ipairs(params.tabs) do keys[i] = keyOf[node] end
				if area_upkeep.tabInjectionIndex(keys, AREA_TAB_MARKER, #params.tabs) == nil then return nil end
				-- engine call only for the finance window, not for every TabWidget in the game
				if not playerPresent() then return nil end
				if areaTabCurrent == nil then areaTabCurrent = params.initialValue end
				local c = {}
				for k, v in pairs(params) do c[k] = v end
				local tabs = {}
				for i, node in ipairs(params.tabs) do tabs[i] = node end
				tabs[#tabs + 1] = origChild{
					localKey = "kampfmoehre_rc_area_tab",
					value = AREA_TAB_VALUE,
					indicator = builtin.TextView{ meta = { class = "font-scale-tab-widget-indicator" }, text = _("running_costs_area_tab") },
					item = AreaOverview{ meta = { tag = "menu.finances.kampfmoehre-area" }, selected = (areaTabCurrent == AREA_TAB_VALUE) },
				}
				c.tabs = tabs
				local origOnChange = params.onValueChange
				c.onValueChange = function(v, ...)
					areaTabCurrent = v
					if origOnChange then return origOnChange(v, ...) end
				end
				return c
			end)
			keyOf = {}
			if not ok then logOnce(copy) end
			if not ok or copy == nil then return origWidget(...) end
			-- replace only the last argument (a ref may precede it)
			local args = { n = n, ... }
			args[n] = copy
			return origWidget((table.unpack or unpack)(args, 1, n))
		end
	end

	-- not in the map editor (no player there), like the base charts plugin
	-- (town_eow.script conditionTownCharts)
	M.TownCondition = function(params)
		return not (params and params.state and params.state.isMapEditor)
	end

	-- the card below the game's "Statistics" card (town.res.lua, order 70);
	-- the statistics card in town.tl is the template. ContentCard has no title
	-- tooltip, so the explanation sits on the Total row.
	M.TownPlugin = react.RegisterPluginRecipe({ id = "::TownEowExtensionPoint" }, "KampfmoehreRunningCostsTown",
		function(params)
			return builtin.BoxLayout{
				meta = { class = "box-plugin-vertical-space" },
				orientation = builtin.type.Orientation.Vertical,
				children = {
					content_card.ContentCard{
						meta = { localKey = AREA_CARD_KEY },
						title = _("running_costs_area_title"),
						initialCalloutTextPermanent = "",
						recipeAndParamPermanent = content_card.makeRecipeAndParam(AreaTable, { town = params.entityId }),
						gameCtx = params.gameCtx,
						showOnRightSide = params.showCalloutOnRightSide,
					},
				},
			}
		end)

	-- UI root plugin (0.5.0): only here so this script, and with it the
	-- ContentCard wrapper, is loaded when the game starts instead of with the
	-- first vehicle / line / depot window (the airport card lives in a window
	-- without a plugin of ours). 0.6.0: also drives the area scan one slice
	-- per frame while it runs (one boolean check per frame otherwise).
	M.EntryPlugin = react.RegisterPluginRecipe({ id = "::ModEntryPointExtension" }, "KampfmoehreRunningCostsEntry",
		function()
			react.onStep(areaStep)
			react.onMount(function()
				if financeTabEnabled() then installFinanceTab() end
			end)
			return builtin.BoxLayout{ children = {} }
		end)

	log.message(LOG_PREFIX .. "v" .. VERSION .. " GUI loaded (vehicle row, balance card table, maintenance fee card, airport line, town area card, finance tab)")

	return M
end
