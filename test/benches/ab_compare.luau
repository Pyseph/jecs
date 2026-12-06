--!optimize 2
--!native

-- Granular head-to-head A/B benchmark suite (no geomean).
-- Compares any baseline commit (test/benches/jecs_base.luau) against src/jecs.luau.
-- Every mutation (add, set-overwrite, set-new, remove, bulk_insert, bulk_remove, DF ops)
-- is timed in isolation via separate reset/run phases so wins and regressions never cancel out.
--
-- Usage:
--   git show main:src/jecs.luau > test/benches/jecs_base.luau
--   luau -O2 --codegen test/benches/ab_compare.luau
--   luau -O2 test/benches/ab_compare.luau
--   rm test/benches/jecs_base.luau

local ok_base, base_jecs = pcall(require, "./jecs_base")
if not ok_base then
	error(
		"Missing test/benches/jecs_base.luau.\n"
			.. "Create it from any baseline commit first, e.g.:\n"
			.. "  git show main:src/jecs.luau > test/benches/jecs_base.luau\n"
			.. "  luau -O2 --codegen test/benches/ab_compare.luau"
	)
end
local curr_jecs = require("../../src/jecs")

local ROUNDS = 13

-- Optional category filter via env/flag file or leave nil for all categories.
local ok_f, FILTER = pcall(require, "./bench_filter")
if not ok_f or type(FILTER) ~= "string" then
	FILTER = nil
end

local function fmt_time(sec: number): string
	if sec < 1e-6 then
		return string.format("%6.1f ns", sec * 1e9)
	elseif sec < 1e-3 then
		return string.format("%6.1f us", sec * 1e6)
	else
		return string.format("%6.2f ms", sec * 1e3)
	end
end

local function stats(t: { number }): (number, number)
	table.sort(t)
	local p10 = t[math.max(1, math.floor(#t * 0.15) + 1)]
	local med = t[(#t + 1) // 2]
	return p10, med
end

local current_section = ""
local n_total, n_faster, n_slower = 0, 0, 0
local slow_list: { string } = {}

local function section(title: string)
	current_section = title
	if FILTER and not string.find(string.lower(title), string.lower(FILTER), 1, true) then
		return
	end
	print("")
	print(string.format("=== %s ===", title))
	print(string.format("%-44s | %9s | %9s | %7s | %s", "Benchmark", "Base(med)", "Curr(med)", "Speedup", "p10 ratio"))
	print(string.rep("-", 92))
end

local function should_run(name: string): boolean
	if not FILTER then
		return true
	end
	local fl = string.lower(FILTER)
	return string.find(string.lower(current_section), fl, 1, true) ~= nil
		or string.find(string.lower(name), fl, 1, true) ~= nil
end

local function report(name: string, bt: { number }, ct: { number })
	local bp, bm = stats(bt)
	local cp, cm = stats(ct)
	local mratio = if cm > 0 then bm / cm else 1
	local pratio = if cp > 0 then bp / cp else 1
	local pct = (mratio - 1) * 100
	local sign = if pct >= 0 then "+" else ""
	local flag = ""
	n_total += 1
	if mratio >= 1.04 and pratio >= 1.02 then
		n_faster += 1
		if mratio >= 2.0 then
			flag = " [2x+]"
		end
	elseif mratio <= 0.96 and pratio <= 0.97 then
		n_slower += 1
		flag = " [SLOWER]"
		table.insert(slow_list, string.format("%s (med %.2fx, p10 %.2fx)", name, mratio, pratio))
	end
	print(string.format(
		"%-44s | %s | %s | %6.2fx | %5.2fx (%s%.1f%%)%s",
		name, fmt_time(bm), fmt_time(cm), mratio, pratio, sign, pct, flag
	))
end

-- Stateless / idempotent loop benchmark
local function bench(name: string, setup: (any) -> () -> (), rounds: number?)
	if not should_run(name) then return end
	local r = rounds or ROUNDS
	local fb = setup(base_jecs)
	local fc = setup(curr_jecs)
	fb(); fc(); fb(); fc()
	local bt, ct = table.create(r), table.create(r)
	for i = 1, r do
		if i % 2 == 1 then
			collectgarbage("collect")
			local t0 = os.clock(); fb(); bt[i] = os.clock() - t0
			collectgarbage("collect")
			local t1 = os.clock(); fc(); ct[i] = os.clock() - t1
		else
			collectgarbage("collect")
			local t1 = os.clock(); fc(); ct[i] = os.clock() - t1
			collectgarbage("collect")
			local t0 = os.clock(); fb(); bt[i] = os.clock() - t0
		end
	end
	report(name, bt, ct)
end

-- Two-phase benchmark: reset() runs outside timing before each run().
-- Allocates two balanced world pairs (base-first and curr-first) to cancel
-- out slab/cache-set aliasing bias on large multi-column archetypes.
local function bench_phase(name: string, setup: (any) -> (() -> (), () -> ()), rounds: number?)
	if not should_run(name) then return end
	local r = rounds or ROUNDS
	local half = r // 2
	local bt, ct = table.create(r), table.create(r)
	local idx = 0
	for order = 0, 1 do
		local count = if order == 0 then half else (r - half)
		local rb, fb, rc, fc
		if order == 0 then
			rb, fb = setup(base_jecs)
			rc, fc = setup(curr_jecs)
		else
			rc, fc = setup(curr_jecs)
			rb, fb = setup(base_jecs)
		end
		rb(); fb(); rc(); fc()
		for i = 1, count do
			idx += 1
			if idx % 2 == 1 then
				rb(); collectgarbage("collect")
				local t0 = os.clock(); fb(); bt[idx] = os.clock() - t0
				rc(); collectgarbage("collect")
				local t1 = os.clock(); fc(); ct[idx] = os.clock() - t1
			else
				rc(); collectgarbage("collect")
				local t1 = os.clock(); fc(); ct[idx] = os.clock() - t1
				rb(); collectgarbage("collect")
				local t0 = os.clock(); fb(); bt[idx] = os.clock() - t0
			end
		end
	end
	report(name, bt, ct)
end

-- Fresh-world benchmark for destructive ops (delete / cleanup)
local function bench_fresh(name: string, make: (any) -> () -> (), rounds: number?)
	if not should_run(name) then return end
	local r = rounds or math.min(ROUNDS, 9)
	do local f = make(base_jecs); f() end
	do local f = make(curr_jecs); f() end
	local bt, ct = table.create(r), table.create(r)
	for i = 1, r do
		if i % 2 == 1 then
			local fb = make(base_jecs); collectgarbage("collect")
			local t0 = os.clock(); fb(); bt[i] = os.clock() - t0
			local fc = make(curr_jecs); collectgarbage("collect")
			local t1 = os.clock(); fc(); ct[i] = os.clock() - t1
		else
			local fc = make(curr_jecs); collectgarbage("collect")
			local t1 = os.clock(); fc(); ct[i] = os.clock() - t1
			local fb = make(base_jecs); collectgarbage("collect")
			local t0 = os.clock(); fb(); bt[i] = os.clock() - t0
		end
	end
	report(name, bt, ct)
end

-- =========================================================================
-- 1. READS (per-frame)
-- =========================================================================
section("1. Reads (per-frame)")

bench("get: 1 comp (200k)", function(jecs)
	local w = jecs.world()
	local A = w:component()
	local ents = table.create(10000)
	for i = 1, 10000 do local e = w:entity(); ents[i] = e; w:set(e, A, i) end
	return function()
		local s = 0
		for _ = 1, 20 do for i = 1, 10000 do s += w:get(ents[i], A) end end
	end
end)

bench("get: 4 comps (200k)", function(jecs)
	local w = jecs.world()
	local A, B, C, D = w:component(), w:component(), w:component(), w:component()
	local ents = table.create(10000)
	for i = 1, 10000 do
		local e = w:entity(); ents[i] = e
		w:set(e, A, i); w:set(e, B, i); w:set(e, C, i); w:set(e, D, i)
	end
	return function()
		local s = 0
		for _ = 1, 20 do
			for i = 1, 10000 do local a, b, c, d = w:get(ents[i], A, B, C, D); s += a + b + c + d end
		end
	end
end)

bench("get: DF comp (200k)", function(jecs)
	local w = jecs.world()
	local A = w:component(); w:add(A, jecs.DontFragment)
	local ents = table.create(10000)
	for i = 1, 10000 do local e = w:entity(); ents[i] = e; w:set(e, A, i) end
	return function()
		local s = 0
		for _ = 1, 20 do for i = 1, 10000 do s += w:get(ents[i], A) end end
	end
end)

bench("has: 1 comp hit (200k)", function(jecs)
	local w = jecs.world()
	local A = w:component()
	local ents = table.create(10000)
	for i = 1, 10000 do local e = w:entity(); ents[i] = e; w:set(e, A, i) end
	return function()
		local c = 0
		for _ = 1, 20 do for i = 1, 10000 do if w:has(ents[i], A) then c += 1 end end end
	end
end)

bench("has: 4 comps hit (200k)", function(jecs)
	local w = jecs.world()
	local A, B, C, D = w:component(), w:component(), w:component(), w:component()
	local ents = table.create(10000)
	for i = 1, 10000 do
		local e = w:entity(); ents[i] = e
		w:set(e, A, i); w:set(e, B, i); w:set(e, C, i); w:set(e, D, i)
	end
	return function()
		local c = 0
		for _ = 1, 20 do for i = 1, 10000 do if w:has(ents[i], A, B, C, D) then c += 1 end end end
	end
end)

bench("has: 1 comp miss (200k)", function(jecs)
	local w = jecs.world()
	local A, B = w:component(), w:component()
	local ents = table.create(10000)
	for i = 1, 10000 do local e = w:entity(); ents[i] = e; w:set(e, A, i) end
	return function()
		local c = 0
		for _ = 1, 20 do for i = 1, 10000 do if w:has(ents[i], B) then c += 1 end end end
	end
end)

bench("has: DF comp hit (200k)", function(jecs)
	local w = jecs.world()
	local A = w:component(); w:add(A, jecs.DontFragment)
	local ents = table.create(10000)
	for i = 1, 10000 do local e = w:entity(); ents[i] = e; w:set(e, A, i) end
	return function()
		local c = 0
		for _ = 1, 20 do for i = 1, 10000 do if w:has(ents[i], A) then c += 1 end end end
	end
end)

bench("contains (200k)", function(jecs)
	local w = jecs.world()
	local ents = table.create(10000)
	for i = 1, 10000 do ents[i] = w:entity() end
	return function()
		local c = 0
		for _ = 1, 20 do for i = 1, 10000 do if w:contains(ents[i]) then c += 1 end end end
	end
end)

bench("target: 1st target (200k)", function(jecs)
	local w = jecs.world()
	local Rel = w:component()
	local T1, T2 = w:entity(), w:entity()
	local p1, p2 = jecs.pair(Rel, T1), jecs.pair(Rel, T2)
	local ents = table.create(10000)
	for i = 1, 10000 do local e = w:entity(); w:add(e, p1); w:add(e, p2); ents[i] = e end
	return function()
		local s = 0
		for _ = 1, 20 do for i = 1, 10000 do s += w:target(ents[i], Rel, 0) end end
	end
end)

bench("parent: ChildOf (200k)", function(jecs)
	local w = jecs.world()
	local P = w:entity()
	local rel = jecs.pair(jecs.ChildOf, P)
	local ents = table.create(10000)
	for i = 1, 10000 do local e = w:entity(); w:add(e, rel); ents[i] = e end
	return function()
		local s = 0
		for _ = 1, 20 do for i = 1, 10000 do s += w:parent(ents[i]) end end
	end
end)

-- =========================================================================
-- 2. MUTATIONS (granular, isolated per op)
-- =========================================================================
section("2. Mutations (granular)")

bench("set: overwrite existing comp (200k)", function(jecs)
	local w = jecs.world()
	local A = w:component()
	local ents = table.create(10000)
	for i = 1, 10000 do local e = w:entity(); ents[i] = e; w:set(e, A, i) end
	return function()
		for k = 1, 20 do for i = 1, 10000 do w:set(ents[i], A, k) end end
	end
end)

bench("set: overwrite w/ unrelated hook (200k)", function(jecs)
	local w = jecs.world()
	local A, Other = w:component(), w:component()
	w:set(Other, jecs.OnChange, function() end)
	local dummy = w:entity()
	w:set(dummy, Other, 1)
	local ents = table.create(10000)
	for i = 1, 10000 do local e = w:entity(); ents[i] = e; w:set(e, A, i) end
	return function()
		for k = 1, 20 do for i = 1, 10000 do w:set(ents[i], A, k) end end
	end
end)

bench("set: overwrite after hooked comp deleted (200k)", function(jecs)
	local w = jecs.world()
	local A, Other = w:component(), w:component()
	w:set(Other, jecs.OnChange, function() end)
	local dummy = w:entity()
	w:set(dummy, Other, 1)
	w:delete(Other)
	local ents = table.create(10000)
	for i = 1, 10000 do local e = w:entity(); ents[i] = e; w:set(e, A, i) end
	return function()
		for k = 1, 20 do for i = 1, 10000 do w:set(ents[i], A, k) end end
	end
end)

bench_phase("set: new comp on 4-comp ent (10k)", function(jecs)
	local w = jecs.world()
	local A, B, C, D, E = w:component(), w:component(), w:component(), w:component(), w:component()
	local ents = table.create(10000)
	for i = 1, 10000 do
		local e = w:entity(); ents[i] = e
		w:set(e, A, i); w:set(e, B, i); w:set(e, C, i); w:set(e, D, i)
	end
	w:set(ents[1], E, 1); w:remove(ents[1], E)
	local function reset() for i = 1, 10000 do w:remove(ents[i], E) end end
	local function run() for i = 1, 10000 do w:set(ents[i], E, i) end end
	return reset, run
end)

bench_phase("remove: comp from 5-comp ent (10k)", function(jecs)
	local w = jecs.world()
	local A, B, C, D, E = w:component(), w:component(), w:component(), w:component(), w:component()
	local ents = table.create(10000)
	for i = 1, 10000 do
		local e = w:entity(); ents[i] = e
		w:set(e, A, i); w:set(e, B, i); w:set(e, C, i); w:set(e, D, i)
	end
	local function reset() for i = 1, 10000 do w:set(ents[i], E, i) end end
	local function run() for i = 1, 10000 do w:remove(ents[i], E) end end
	return reset, run
end)

bench_phase("add: tag on 20-comp ent (8k)", function(jecs)
	local w = jecs.world()
	local comps = {}
	for j = 1, 20 do comps[j] = w:component() end
	local Tag = w:entity()
	local ents = table.create(8000)
	for i = 1, 8000 do
		local e = w:entity(); ents[i] = e
		for j = 1, 20 do w:set(e, comps[j], i) end
	end
	w:add(ents[1], Tag); w:remove(ents[1], Tag)
	local function reset() for i = 1, 8000 do w:remove(ents[i], Tag) end end
	local function run() for i = 1, 8000 do w:add(ents[i], Tag) end end
	return reset, run
end)

bench_phase("remove: tag from 20-comp ent (8k)", function(jecs)
	local w = jecs.world()
	local comps = {}
	for j = 1, 20 do comps[j] = w:component() end
	local Tag = w:entity()
	local ents = table.create(8000)
	for i = 1, 8000 do
		local e = w:entity(); ents[i] = e
		for j = 1, 20 do w:set(e, comps[j], i) end
	end
	local function reset() for i = 1, 8000 do w:add(ents[i], Tag) end end
	local function run() for i = 1, 8000 do w:remove(ents[i], Tag) end end
	return reset, run
end)

bench_phase("set: new comp on 20-comp ent (8k)", function(jecs)
	local w = jecs.world()
	local comps = {}
	for j = 1, 20 do comps[j] = w:component() end
	local Extra = w:component()
	local ents = table.create(8000)
	for i = 1, 8000 do
		local e = w:entity(); ents[i] = e
		for j = 1, 20 do w:set(e, comps[j], i) end
	end
	w:set(ents[1], Extra, 1); w:remove(ents[1], Extra)
	local function reset() for i = 1, 8000 do w:remove(ents[i], Extra) end end
	local function run() for i = 1, 8000 do w:set(ents[i], Extra, i) end end
	return reset, run
end)

bench_phase("remove: last comp to root (20k)", function(jecs)
	local w = jecs.world()
	local A = w:component()
	local ents = table.create(20000)
	for i = 1, 20000 do ents[i] = w:entity() end
	local function reset() for i = 1, 20000 do w:set(ents[i], A, i) end end
	local function run() for i = 1, 20000 do w:remove(ents[i], A) end end
	return reset, run
end)

bench_phase("add: pair on 4-comp ent (10k)", function(jecs)
	local w = jecs.world()
	local A, B, C, D = w:component(), w:component(), w:component(), w:component()
	local Rel, T = w:component(), w:entity()
	local p = jecs.pair(Rel, T)
	local ents = table.create(10000)
	for i = 1, 10000 do
		local e = w:entity(); ents[i] = e
		w:set(e, A, i); w:set(e, B, i); w:set(e, C, i); w:set(e, D, i)
	end
	w:add(ents[1], p); w:remove(ents[1], p)
	local function reset() for i = 1, 10000 do w:remove(ents[i], p) end end
	local function run() for i = 1, 10000 do w:add(ents[i], p) end end
	return reset, run
end)

bench_phase("add: exclusive ChildOf switch (10k)", function(jecs)
	local w = jecs.world()
	local A, B = w:component(), w:component()
	local p1, p2 = w:entity(), w:entity()
	local r1, r2 = jecs.pair(jecs.ChildOf, p1), jecs.pair(jecs.ChildOf, p2)
	local ents = table.create(10000)
	for i = 1, 10000 do
		local e = w:entity(); ents[i] = e
		w:set(e, A, i); w:set(e, B, i); w:add(e, r1)
	end
	w:add(ents[1], r2); w:add(ents[1], r1)
	local function reset() for i = 1, 10000 do w:add(ents[i], r1) end end
	local function run() for i = 1, 10000 do w:add(ents[i], r2) end end
	return reset, run
end)

bench_phase("DF: add tag (30k)", function(jecs)
	local w = jecs.world()
	local DF = w:entity(); w:add(DF, jecs.DontFragment)
	local ents = table.create(30000)
	for i = 1, 30000 do ents[i] = w:entity() end
	w:add(ents[30000], DF); w:remove(ents[30000], DF)
	local function reset() for i = 1, 30000 do w:remove(ents[i], DF) end end
	local function run() for i = 1, 30000 do w:add(ents[i], DF) end end
	return reset, run
end)

bench_phase("DF: remove tag (30k)", function(jecs)
	local w = jecs.world()
	local DF = w:entity(); w:add(DF, jecs.DontFragment)
	local ents = table.create(30000)
	for i = 1, 30000 do ents[i] = w:entity() end
	local function reset() for i = 1, 30000 do w:add(ents[i], DF) end end
	local function run() for i = 1, 30000 do w:remove(ents[i], DF) end end
	return reset, run
end)

bench("DF: set overwrite comp (60k)", function(jecs)
	local w = jecs.world()
	local DF = w:component(); w:add(DF, jecs.DontFragment)
	local ents = table.create(30000)
	for i = 1, 30000 do local e = w:entity(); ents[i] = e; w:set(e, DF, i) end
	return function()
		for k = 1, 2 do for i = 1, 30000 do w:set(ents[i], DF, k) end end
	end
end)

bench_phase("DF: set new comp (30k)", function(jecs)
	local w = jecs.world()
	local DF = w:component(); w:add(DF, jecs.DontFragment)
	local ents = table.create(30000)
	for i = 1, 30000 do ents[i] = w:entity() end
	w:set(ents[30000], DF, 1); w:remove(ents[30000], DF)
	local function reset() for i = 1, 30000 do w:remove(ents[i], DF) end end
	local function run() for i = 1, 30000 do w:set(ents[i], DF, i) end end
	return reset, run
end)

bench_phase("bulk_insert: 6 comps (10k)", function(jecs)
	local w = jecs.world()
	local ids = {}
	for j = 1, 6 do ids[j] = w:component() end
	local vals = { 1, 2, 3, 4, 5, 6 }
	local ents = table.create(10000)
	for i = 1, 10000 do ents[i] = w:entity() end
	jecs.bulk_insert(w, ents[1], ids, vals); jecs.bulk_remove(w, ents[1], ids)
	local function reset() for i = 1, 10000 do jecs.bulk_remove(w, ents[i], ids) end end
	local function run() for i = 1, 10000 do jecs.bulk_insert(w, ents[i], ids, vals) end end
	return reset, run
end)

bench_phase("bulk_remove: 6 comps (10k)", function(jecs)
	local w = jecs.world()
	local ids = {}
	for j = 1, 6 do ids[j] = w:component() end
	local vals = { 1, 2, 3, 4, 5, 6 }
	local ents = table.create(10000)
	for i = 1, 10000 do ents[i] = w:entity() end
	local function reset() for i = 1, 10000 do jecs.bulk_insert(w, ents[i], ids, vals) end end
	local function run() for i = 1, 10000 do jecs.bulk_remove(w, ents[i], ids) end end
	return reset, run
end)

-- =========================================================================
-- 3. UNCACHED QUERIES (per-frame)
-- =========================================================================
section("3. Uncached Queries (per-frame)")

bench("query: 1c tiny 16 ents (x5000)", function(jecs)
	local w = jecs.world()
	local A = w:component()
	for i = 1, 16 do local e = w:entity(); w:set(e, A, i) end
	return function()
		local s = 0
		for _ = 1, 5000 do for e, a in w:query(A) do s += a end end
	end
end)

bench("query: 4c tiny 16 ents (x5000)", function(jecs)
	local w = jecs.world()
	local A, B, C, D = w:component(), w:component(), w:component(), w:component()
	for i = 1, 16 do
		local e = w:entity()
		w:set(e, A, i); w:set(e, B, i); w:set(e, C, i); w:set(e, D, i)
	end
	return function()
		local s = 0
		for _ = 1, 5000 do for e, a, b, c, d in w:query(A, B, C, D) do s += a + d end end
	end
end)

bench("query: 1c dense 32k (x20)", function(jecs)
	local w = jecs.world()
	local A = w:component()
	for i = 1, 32768 do local e = w:entity(); w:set(e, A, i) end
	return function()
		local s = 0
		for _ = 1, 20 do for e, a in w:query(A) do s += a end end
	end
end)

bench("query: 4c dense 32k (x20)", function(jecs)
	local w = jecs.world()
	local A, B, C, D = w:component(), w:component(), w:component(), w:component()
	for i = 1, 32768 do
		local e = w:entity()
		w:set(e, A, i); w:set(e, B, i); w:set(e, C, i); w:set(e, D, i)
	end
	return function()
		local s = 0
		for _ = 1, 20 do for e, a, b, c, d in w:query(A, B, C, D) do s += a + b + c + d end end
	end
end)

bench("query: 6c dense 16k (x20)", function(jecs)
	local w = jecs.world()
	local cs = {}
	for j = 1, 6 do cs[j] = w:component() end
	for i = 1, 16384 do
		local e = w:entity()
		for j = 1, 6 do w:set(e, cs[j], i) end
	end
	local c1, c2, c3, c4, c5, c6 = cs[1], cs[2], cs[3], cs[4], cs[5], cs[6]
	return function()
		local s = 0
		for _ = 1, 20 do for e, a, b, c, d, f, g in w:query(c1, c2, c3, c4, c5, c6) do s += a + g end end
	end
end)

bench("query: 8c dense 16k (x20)", function(jecs)
	local w = jecs.world()
	local cs = {}
	for j = 1, 8 do cs[j] = w:component() end
	for i = 1, 16384 do
		local e = w:entity()
		for j = 1, 8 do w:set(e, cs[j], i) end
	end
	local c1, c2, c3, c4, c5, c6, c7, c8 = cs[1], cs[2], cs[3], cs[4], cs[5], cs[6], cs[7], cs[8]
	return function()
		local s = 0
		for _ = 1, 20 do for e, a, b, c, d, f, g, h, k in w:query(c1, c2, c3, c4, c5, c6, c7, c8) do s += a + k end end
	end
end)

bench("query: 4c frag 2048 archs (x20)", function(jecs)
	local w = jecs.world()
	local A, B, C, D = w:component(), w:component(), w:component(), w:component()
	local tags = {}
	for j = 1, 11 do tags[j] = w:entity() end
	for i = 0, 2047 do
		local e = w:entity()
		w:set(e, A, i); w:set(e, B, i); w:set(e, C, i); w:set(e, D, i)
		for b = 0, 10 do
			if bit32.btest(i, bit32.lshift(1, b)) then w:add(e, tags[b + 1]) end
		end
	end
	return function()
		local s = 0
		for _ = 1, 20 do for e, a, b, c, d in w:query(A, B, C, D) do s += a + b + c + d end end
	end
end)

bench("query: 4c rare-last D,C,B,A (x20)", function(jecs)
	local w = jecs.world()
	local A, B, C, D = w:component(), w:component(), w:component(), w:component()
	for i = 1, 1000 do
		local e = w:entity(); local t = w:entity()
		w:set(e, D, i); w:add(e, t)
		if i <= 500 then w:set(e, C, i) end
		if i <= 100 then w:set(e, B, i) end
		if i <= 10 then w:set(e, A, i) end
	end
	return function()
		local s = 0
		for _ = 1, 20 do for e, d, c, b, a in w:query(D, C, B, A) do s += a + d end end
	end
end)

bench("each: 1c frag 2048 archs (x20)", function(jecs)
	local w = jecs.world()
	local A = w:component()
	for i = 1, 2048 do local e = w:entity(); w:set(e, A, i); w:add(e, e) end
	return function()
		local c = 0
		for _ = 1, 20 do for _ in w:each(A) do c += 1 end end
	end
end)

-- =========================================================================
-- 4. CACHED QUERIES (per-frame)
-- =========================================================================
section("4. Cached Queries (per-frame)")

bench("cached: 4c dense 32k (x20)", function(jecs)
	local w = jecs.world()
	local A, B, C, D = w:component(), w:component(), w:component(), w:component()
	for i = 1, 32768 do
		local e = w:entity()
		w:set(e, A, i); w:set(e, B, i); w:set(e, C, i); w:set(e, D, i)
	end
	local q = w:query(A, B, C, D):cached()
	return function()
		local s = 0
		for _ = 1, 20 do for e, a, b, c, d in q do s += a + b + c + d end end
	end
end)

bench("cached: 6c dense 16k (x20)", function(jecs)
	local w = jecs.world()
	local cs = {}
	for j = 1, 6 do cs[j] = w:component() end
	for i = 1, 16384 do
		local e = w:entity()
		for j = 1, 6 do w:set(e, cs[j], i) end
	end
	local q = w:query(cs[1], cs[2], cs[3], cs[4], cs[5], cs[6]):cached()
	return function()
		local s = 0
		for _ = 1, 20 do for e, a, b, c, d, f, g in q do s += a + g end end
	end
end)

bench("cached: 4c frag 2048 archs (x20)", function(jecs)
	local w = jecs.world()
	local A, B, C, D = w:component(), w:component(), w:component(), w:component()
	local tags = {}
	for j = 1, 11 do tags[j] = w:entity() end
	for i = 0, 2047 do
		local e = w:entity()
		w:set(e, A, i); w:set(e, B, i); w:set(e, C, i); w:set(e, D, i)
		for b = 0, 10 do
			if bit32.btest(i, bit32.lshift(1, b)) then w:add(e, tags[b + 1]) end
		end
	end
	local q = w:query(A, B, C, D):cached()
	return function()
		local s = 0
		for _ = 1, 20 do for e, a, b, c, d in q do s += a + b + c + d end end
	end
end)

-- =========================================================================
-- 5. DONTFRAGMENT QUERIES (per-frame)
-- =========================================================================
section("5. DontFragment Queries (per-frame)")

bench("DF q: 1 term 32k (x10)", function(jecs)
	local w = jecs.world()
	local A = w:component(); w:add(A, jecs.DontFragment)
	for i = 1, 32768 do local e = w:entity(); w:set(e, A, i) end
	return function()
		local s = 0
		for _ = 1, 10 do for e, a in w:query(A) do s += a end end
	end
end)

bench("DF q: 2 terms A(32k), B(16k) (x10)", function(jecs)
	local w = jecs.world()
	local A = w:component(); w:add(A, jecs.DontFragment)
	local B = w:component(); w:add(B, jecs.DontFragment)
	for i = 1, 32768 do
		local e = w:entity(); w:set(e, A, i)
		if i <= 16384 then w:set(e, B, i) end
	end
	return function()
		local s = 0
		for _ = 1, 10 do for e, a, b in w:query(A, B) do s += a + b end end
	end
end)

bench("DF q: 3 terms A,B,C (x10)", function(jecs)
	local w = jecs.world()
	local A = w:component(); w:add(A, jecs.DontFragment)
	local B = w:component(); w:add(B, jecs.DontFragment)
	local C = w:component(); w:add(C, jecs.DontFragment)
	for i = 1, 32768 do
		local e = w:entity(); w:set(e, A, i)
		if i <= 16384 then w:set(e, B, i) end
		if i <= 8192 then w:set(e, C, i) end
	end
	return function()
		local s = 0
		for _ = 1, 10 do for e, a, b, c in w:query(A, B, C) do s += a + b + c end end
	end
end)

bench("DF q: 4 terms A,B,C,D (x10)", function(jecs)
	local w = jecs.world()
	local A = w:component(); w:add(A, jecs.DontFragment)
	local B = w:component(); w:add(B, jecs.DontFragment)
	local C = w:component(); w:add(C, jecs.DontFragment)
	local D = w:component(); w:add(D, jecs.DontFragment)
	for i = 1, 32768 do
		local e = w:entity(); w:set(e, A, i)
		if i <= 16384 then w:set(e, B, i) end
		if i <= 8192 then w:set(e, C, i) end
		if i <= 4096 then w:set(e, D, i) end
	end
	return function()
		local s = 0
		for _ = 1, 10 do for e, a, b, c, d in w:query(A, B, C, D) do s += a + d end end
	end
end)

bench("DF q: 1 term without(frag) 32k (x10)", function(jecs)
	local w = jecs.world()
	local Base, Eighth = w:component(), w:component()
	local A = w:component(); w:add(A, jecs.DontFragment)
	for i = 1, 32768 do
		local e = w:entity(); w:set(e, Base, i); w:set(e, A, i)
		if i <= 4096 then w:set(e, Eighth, i) end
	end
	return function()
		local s = 0
		for _ = 1, 10 do for e, a in w:query(A):without(Eighth) do s += a end end
	end
end)

bench("DF q: 1 term without(DF) 32k (x10)", function(jecs)
	local w = jecs.world()
	local A = w:component(); w:add(A, jecs.DontFragment)
	local B = w:component(); w:add(B, jecs.DontFragment)
	for i = 1, 32768 do
		local e = w:entity(); w:set(e, A, i)
		if i <= 16384 then w:set(e, B, i) end
	end
	return function()
		local s = 0
		for _ = 1, 10 do for e, a in w:query(A):without(B) do s += a end end
	end
end)

bench("DF q: Frag(32k) without DF(16k) (x10)", function(jecs)
	local w = jecs.world()
	local Base = w:component()
	local A = w:component(); w:add(A, jecs.DontFragment)
	for i = 1, 32768 do
		local e = w:entity(); w:set(e, Base, i)
		if i <= 16384 then w:set(e, A, i) end
	end
	return function()
		local s = 0
		for _ = 1, 10 do for e, v in w:query(Base):without(A) do s += v end end
	end
end)

bench("DF q: Frag(32k), CommonDF(32k) (x10)", function(jecs)
	local w = jecs.world()
	local Frag = w:component()
	local A = w:component(); w:add(A, jecs.DontFragment)
	for i = 1, 32768 do local e = w:entity(); w:set(e, Frag, i); w:set(e, A, i) end
	return function()
		local s = 0
		for _ = 1, 10 do for e, f, a in w:query(Frag, A) do s += f + a end end
	end
end)

bench("DF q: CommonDF(32k), Frag(32k) (x10)", function(jecs)
	local w = jecs.world()
	local Frag = w:component()
	local A = w:component(); w:add(A, jecs.DontFragment)
	for i = 1, 32768 do local e = w:entity(); w:set(e, Frag, i); w:set(e, A, i) end
	return function()
		local s = 0
		for _ = 1, 10 do for e, a, f in w:query(A, Frag) do s += a + f end end
	end
end)

bench("DF q: Frag(32k), RareDF(256) (x30)", function(jecs)
	local w = jecs.world()
	local Frag = w:component()
	local Rare = w:component(); w:add(Rare, jecs.DontFragment)
	for i = 1, 32768 do
		local e = w:entity(); w:set(e, Frag, i)
		if i <= 256 then w:set(e, Rare, i) end
	end
	return function()
		local s = 0
		for _ = 1, 30 do for e, f, r in w:query(Frag, Rare) do s += f + r end end
	end
end)

bench("DF q: CommonDF(32k), RareFrag(256) (x30)", function(jecs)
	local w = jecs.world()
	local Common = w:component(); w:add(Common, jecs.DontFragment)
	local Rare = w:component()
	for i = 1, 32768 do
		local e = w:entity(); w:set(e, Common, i)
		if i <= 256 then w:set(e, Rare, i) end
	end
	return function()
		local s = 0
		for _ = 1, 30 do for e, c, r in w:query(Common, Rare) do s += c + r end end
	end
end)

bench("DF q: mixed 3-term A,F1,F2 (x10)", function(jecs)
	local w = jecs.world()
	local F1, F2 = w:component(), w:component()
	local A = w:component(); w:add(A, jecs.DontFragment)
	for i = 1, 32768 do
		local e = w:entity(); w:set(e, F1, i); w:set(e, F2, i)
		if i <= 16384 then w:set(e, A, i) end
	end
	return function()
		local s = 0
		for _ = 1, 10 do for e, a, f1, f2 in w:query(A, F1, F2) do s += a + f1 + f2 end end
	end
end)

bench("DF q: mixed 3-term F1,A,B (x10)", function(jecs)
	local w = jecs.world()
	local F1 = w:component()
	local A = w:component(); w:add(A, jecs.DontFragment)
	local B = w:component(); w:add(B, jecs.DontFragment)
	for i = 1, 32768 do
		local e = w:entity(); w:set(e, F1, i); w:set(e, A, i)
		if i <= 16384 then w:set(e, B, i) end
	end
	return function()
		local s = 0
		for _ = 1, 10 do for e, f1, a, b in w:query(F1, A, B) do s += f1 + a + b end end
	end
end)

bench("DF q: mixed 4-term F1,A,B,C (x10)", function(jecs)
	local w = jecs.world()
	local F1 = w:component()
	local A = w:component(); w:add(A, jecs.DontFragment)
	local B = w:component(); w:add(B, jecs.DontFragment)
	local C = w:component(); w:add(C, jecs.DontFragment)
	for i = 1, 32768 do
		local e = w:entity(); w:set(e, F1, i); w:set(e, A, i)
		if i <= 16384 then w:set(e, B, i) end
		if i <= 8192 then w:set(e, C, i) end
	end
	return function()
		local s = 0
		for _ = 1, 10 do for e, f1, a, b, c in w:query(F1, A, B, C) do s += f1 + c end end
	end
end)

bench("DF q: mixed 5-term A,F1,F2,B,C (x10)", function(jecs)
	local w = jecs.world()
	local F1, F2 = w:component(), w:component()
	local A = w:component(); w:add(A, jecs.DontFragment)
	local B = w:component(); w:add(B, jecs.DontFragment)
	local C = w:component(); w:add(C, jecs.DontFragment)
	for i = 1, 32768 do
		local e = w:entity(); w:set(e, F1, i); w:set(e, F2, i); w:set(e, A, i)
		if i <= 16384 then w:set(e, B, i) end
		if i <= 8192 then w:set(e, C, i) end
	end
	return function()
		local s = 0
		for _ = 1, 10 do for e, a, f1, f2, b, c in w:query(A, F1, F2, B, C) do s += a + c end end
	end
end)

bench("DF q: mixed 3-term + without(DF) (x10)", function(jecs)
	local w = jecs.world()
	local F1, F2 = w:component(), w:component()
	local A = w:component(); w:add(A, jecs.DontFragment)
	local B = w:component(); w:add(B, jecs.DontFragment)
	for i = 1, 32768 do
		local e = w:entity(); w:set(e, F1, i); w:set(e, F2, i); w:set(e, A, i)
		if i <= 16384 then w:set(e, B, i) end
	end
	return function()
		local s = 0
		for _ = 1, 10 do for e, a, f1, f2 in w:query(A, F1, F2):without(B) do s += a + f1 + f2 end end
	end
end)

bench("DF q: union (*, Target) 16k (x10)", function(jecs)
	local w = jecs.world()
	local FragRel = w:component()
	local DfRel = w:component(); w:add(DfRel, jecs.DontFragment)
	local T = w:entity()
	local pf, pd = jecs.pair(FragRel, T), jecs.pair(DfRel, T)
	for i = 1, 16384 do
		local e = w:entity()
		if i <= 10000 then w:set(e, pf, i) end
		if i > 6000 then w:set(e, pd, i) end
	end
	local wc = jecs.pair(jecs.Wildcard, T)
	return function()
		local s = 0
		for _ = 1, 10 do for e, v in w:query(wc) do s += v end end
	end
end)

-- =========================================================================
-- 6. LIFECYCLE & STRUCTURAL (less frequent / event-driven)
-- =========================================================================
section("6. Lifecycle & Structural (non-per-frame)")

bench("entity: spawn 50k fresh", function(jecs)
	return function()
		local w = jecs.world()
		for _ = 1, 50000 do w:entity() end
	end
end)

bench("entity: recycle 50k del+spawn", function(jecs)
	local w = jecs.world()
	local ents = table.create(50000)
	for i = 1, 50000 do ents[i] = w:entity() end
	return function()
		for i = 1, 50000 do w:delete(ents[i]) end
		for i = 1, 50000 do ents[i] = w:entity() end
	end
end)

bench_fresh("delete: 10k ents (6 comps)", function(jecs)
	local w = jecs.world()
	local cs = {}
	for j = 1, 6 do cs[j] = w:component() end
	local ents = table.create(10000)
	for i = 1, 10000 do
		local e = w:entity(); ents[i] = e
		for j = 1, 6 do w:set(e, cs[j], i) end
	end
	return function() for i = 1, 10000 do w:delete(ents[i]) end end
end)

bench_fresh("delete: 5k ents w/ 1 DF (50 world DFs)", function(jecs)
	local w = jecs.world()
	local dfs = {}
	for j = 1, 50 do
		local c = w:component(); w:add(c, jecs.DontFragment); dfs[j] = c
		local holder = w:entity(); w:set(holder, c, j)
	end
	local ents = table.create(5000)
	for i = 1, 5000 do
		local e = w:entity(); ents[i] = e
		w:set(e, dfs[(i % 50) + 1], i)
	end
	return function() for i = 1, 5000 do w:delete(ents[i]) end end
end)

bench_fresh("delete: 5k ents DF removed (50 world DFs)", function(jecs)
	local w = jecs.world()
	local dfs = {}
	for j = 1, 50 do
		local c = w:component(); w:add(c, jecs.DontFragment); dfs[j] = c
		local holder = w:entity(); w:set(holder, c, j)
	end
	local ents = table.create(5000)
	for i = 1, 5000 do
		local e = w:entity(); ents[i] = e
		local c = dfs[(i % 50) + 1]
		w:set(e, c, i); w:remove(e, c)
	end
	return function() for i = 1, 5000 do w:delete(ents[i]) end end
end)

bench_fresh("delete: target from 10k (Rel,T) ents", function(jecs)
	local w = jecs.world()
	local A, B, Rel = w:component(), w:component(), w:component()
	local T = w:entity()
	local p = jecs.pair(Rel, T)
	for i = 1, 10000 do
		local e = w:entity()
		w:set(e, A, i); w:set(e, B, i); w:add(e, p)
	end
	return function() w:delete(T) end
end)

bench_fresh("delete: component from 10k 6-comp ents", function(jecs)
	local w = jecs.world()
	local cs = {}
	for j = 1, 6 do cs[j] = w:component() end
	for i = 1, 10000 do
		local e = w:entity()
		for j = 1, 6 do w:set(e, cs[j], i) end
	end
	return function() w:delete(cs[6]) end
end)

bench_fresh("delete: parent cascading 5k ChildOf kids", function(jecs)
	local w = jecs.world()
	local A = w:component()
	local P = w:entity()
	local rel = jecs.pair(jecs.ChildOf, P)
	for i = 1, 5000 do
		local e = w:entity(); w:set(e, A, i); w:add(e, rel)
	end
	return function() w:delete(P) end
end)

print("")
print(string.format("Summary (no geomean): %d benchmarks | faster (>=1.04x): %d | slower (<=0.96x): %d", n_total, n_faster, n_slower))
if #slow_list > 0 then
	print("Regressions:")
	for _, s in slow_list do print("  - " .. s) end
end
