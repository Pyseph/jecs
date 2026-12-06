--!optimize 2
--!native

local jecs = require("../src/jecs")
local pair = jecs.pair
local Wildcard = jecs.Wildcard
local DontFragment = jecs.DontFragment
local IsA = jecs.IsA
local Exclusive = jecs.Exclusive
local OnDelete = jecs.OnDelete
local OnDeleteTarget = jecs.OnDeleteTarget
local Delete = jecs.Delete
local OnAdd = jecs.OnAdd
local OnChange = jecs.OnChange
local OnRemove = jecs.OnRemove

local passed = 0
local failed = 0

local function check(cond: boolean, msg: string)
	if not cond then
		error("ASSERT FAILED: " .. msg, 2)
	end
end

local function test(name: string, fn: () -> ())
	local ok, err = pcall(fn)
	if ok then
		passed += 1
	else
		failed += 1
		print("FAIL:", name, err)
	end
end

local function collect_query(q)
	local out = {}
	for e, a, b, c, d, e5, e6, e7, e8, e9, e10 in q do
		out[e] = { a, b, c, d, e5, e6, e7, e8, e9, e10 }
	end
	return out
end

local function count_map(m)
	local n = 0
	for _ in m do n += 1 end
	return n
end

-- 1. DontFragment basic CRUD, hooks, >32 DF components, recycling
test("DF basic CRUD + >64 DF components + sweep + recycling", function()
	local w = jecs.world()
	local dfs = {}
	for i = 1, 80 do
		local c = w:component()
		w:add(c, DontFragment)
		dfs[i] = c
	end
	local Tag = w:entity()
	w:add(Tag, DontFragment)

	local e1 = w:entity()
	local e2 = w:entity()
	w:set(e1, dfs[1], 101)
	w:set(e1, dfs[32], 132)
	w:set(e1, dfs[33], 133)
	w:set(e1, dfs[80], 180)
	w:add(e1, Tag)
	w:set(e2, dfs[1], 201)
	w:set(e2, dfs[80], 280)

	check(w:get(e1, dfs[1]) == 101, "get df 1")
	check(w:get(e1, dfs[32]) == 132, "get df 32")
	check(w:get(e1, dfs[33]) == 133, "get df 33")
	check(w:get(e1, dfs[80]) == 180, "get df 80")
	check(w:has(e1, Tag), "has df tag")
	check(w:has(e1, dfs[1], dfs[32], dfs[33], dfs[80]), "has 4 dfs")

	w:set(e1, dfs[1], 999)
	check(w:get(e1, dfs[1]) == 999, "update df 1")

	w:remove(e1, dfs[32])
	check(not w:has(e1, dfs[32]), "removed df 32")
	check(w:get(e1, dfs[32]) == nil, "get removed df 32")
	check(w:has(e1, dfs[33]), "still has df 33")

	-- delete e1, recycle id, ensure new entity doesn't see stale df values
	w:delete(e1)
	check(not w:contains(e1), "e1 deleted")
	check(w:get(e2, dfs[1]) == 201, "e2 intact after e1 delete")
	check(w:get(e2, dfs[80]) == 280, "e2 df 80 intact")

	local e3 = w:entity()
	check(jecs.ECS_ID(e3) == jecs.ECS_ID(e1), "recycled same index")
	check(not w:has(e3, dfs[1]), "recycled no stale df 1")
	check(not w:has(e3, dfs[33]), "recycled no stale df 33")
	check(not w:has(e3, dfs[80]), "recycled no stale df 80")
	check(not w:has(e3, Tag), "recycled no stale tag")

	-- clear e2
	w:clear(e2)
	check(not w:has(e2, dfs[1]), "cleared df 1")
	check(not w:has(e2, dfs[80]), "cleared df 80")
end)

test("DF hooks + OnDelete Remove & Delete", function()
	local w = jecs.world()
	local A = w:component(); w:add(A, DontFragment)
	local B = w:component(); w:add(B, DontFragment); w:add(B, pair(OnDelete, Delete))
	local log = {}
	w:set(A, OnAdd, function(e, id, v) table.insert(log, "add:" .. tostring(v)) end)
	w:set(A, OnChange, function(e, id, v) table.insert(log, "chg:" .. tostring(v)) end)
	w:set(A, OnRemove, function(e, id, del) table.insert(log, "rem:" .. tostring(del == true)) end)

	local e1 = w:entity()
	local e2 = w:entity()
	w:set(e1, A, 10)
	w:set(e1, A, 20)
	w:set(e2, A, 30)
	w:set(e2, B, 40)
	w:remove(e1, A)
	check(table.concat(log, ",") == "add:10,chg:20,add:30,rem:false", "hook log: " .. table.concat(log, ","))

	w:delete(A)
	check(not w:has(e2, A), "A deleted from e2")
	check(w:contains(e2), "e2 alive after A delete")
	check(log[#log] == "rem:false", "OnRemove fired on component delete")

	w:delete(B)
	check(not w:contains(e2), "e2 deleted via OnDelete=Delete on DF component")
end)

test("DF relationships: exclusive, non-exclusive, target, delete rel/target", function()
	local w = jecs.world()
	local Likes = w:component(); w:add(Likes, DontFragment)
	local Target = w:component(); w:add(Target, DontFragment); w:add(Target, Exclusive)
	local OwnedBy = w:component(); w:add(OwnedBy, DontFragment); w:add(OwnedBy, pair(OnDeleteTarget, Delete))

	local a, b, c = w:entity(), w:entity(), w:entity()
	local e1, e2 = w:entity(), w:entity()

	w:set(e1, pair(Likes, a), 1)
	w:set(e1, pair(Likes, b), 2)
	w:set(e1, pair(Target, a), 10)
	check(w:target(e1, Target, 0) == a, "exclusive df target a")
	w:set(e1, pair(Target, b), 20)
	check(w:target(e1, Target, 0) == b, "exclusive df target replaced with b")
	check(not w:has(e1, pair(Target, a)), "old exclusive target removed")
	check(w:get(e1, pair(Target, b)) == 20, "new exclusive target val")

	local t0 = w:target(e1, Likes, 0)
	local t1 = w:target(e1, Likes, 1)
	local t2 = w:target(e1, Likes, 2)
	check((t0 == a and t1 == b) or (t0 == b and t1 == a), "non-exclusive df targets a & b")
	check(t2 == nil, "no 3rd Likes target")

	w:add(e2, pair(OwnedBy, c))
	w:delete(c)
	check(not w:contains(e2), "OnDeleteTarget=Delete cascaded on DF pair")

	w:delete(a)
	check(not w:has(e1, pair(Likes, a)), "target a removed from e1 Likes")
	check(w:has(e1, pair(Likes, b)), "target b kept on e1 Likes")

	w:delete(Likes)
	check(not w:has(e1, pair(Likes, b)), "Likes relation deleted")
	check(w:has(e1, pair(Target, b)), "Target unaffected")
end)

test("DF queries: all combinations (df_only, mixed, rare/common, 1..10 terms, with/without, cached, sort, union)", function()
	local w = jecs.world()
	local F1, F2, F3, F4, F5 = w:component(), w:component(), w:component(), w:component(), w:component()
	local D1, D2, D3, D4, D5 = w:component(), w:component(), w:component(), w:component(), w:component()
	for _, d in { D1, D2, D3, D4, D5 } do w:add(d, DontFragment) end
	local ExclF = w:component()
	local ExclD = w:component(); w:add(ExclD, DontFragment)
	local RelF = w:component()
	local RelD = w:component(); w:add(RelD, DontFragment)
	local Tgt = w:entity()

	local ents = {}
	for i = 1, 200 do
		local e = w:entity()
		ents[i] = e
		if i <= 180 then w:set(e, F1, i * 10 + 1) end
		if i <= 100 then w:set(e, F2, i * 10 + 2) end
		if i <= 60 then w:set(e, F3, i * 10 + 3) end
		if i <= 40 then w:set(e, F4, i * 10 + 4) end
		if i <= 30 then w:set(e, F5, i * 10 + 5) end
		if i <= 150 then w:set(e, D1, i * 100 + 1) end
		if i <= 80 then w:set(e, D2, i * 100 + 2) end
		if i <= 50 then w:set(e, D3, i * 100 + 3) end
		if i <= 20 then w:set(e, D4, i * 100 + 4) end
		if i <= 10 then w:set(e, D5, i * 100 + 5) end
		if i % 4 == 0 then w:add(e, ExclF) end
		if i % 5 == 0 then w:add(e, ExclD) end
		if i >= 1 and i <= 25 then w:set(e, pair(RelF, Tgt), i) end
		if i >= 15 and i <= 40 then w:set(e, pair(RelD, Tgt), i * 10) end
	end

	-- Verify Frag-first vs DF-first return identical sets & values
	local function assert_same_set(m1, m2, ncols, label)
		check(count_map(m1) == count_map(m2), label .. " count mismatch: " .. count_map(m1) .. " vs " .. count_map(m2))
		for e, row1 in m1 do
			local row2 = m2[e]
			check(row2 ~= nil, label .. " missing entity " .. tostring(e))
			for k = 1, ncols do
				check(row1[k] == row2[k], label .. " col " .. k .. " mismatch")
			end
		end
	end

	-- 2-term rare DF / common Frag
	local r1 = collect_query(w:query(F1, D5))
	check(count_map(r1) == 10, "F1,D5 count=10")
	for e, v in r1 do
		check(v[1] == w:get(e, F1) and v[2] == w:get(e, D5), "F1,D5 vals")
	end

	-- 2-term common DF / rare Frag
	local r2 = collect_query(w:query(D1, F5))
	check(count_map(r2) == 30, "D1,F5 count=30")
	for e, v in r2 do
		check(v[1] == w:get(e, D1) and v[2] == w:get(e, F5), "D1,F5 vals")
	end

	-- 3-term & 4-term mixed in different orders
	local m3a = collect_query(w:query(F1, D2, F3))
	local m3b = collect_query(w:query(D2, F1, F3))
	check(count_map(m3a) == 60 and count_map(m3b) == 60, "3-term mixed count")
	for e, v in m3a do
		check(v[1] == m3b[e][2] and v[2] == m3b[e][1] and v[3] == m3b[e][3], "3-term mixed vals")
	end

	local m4a = collect_query(w:query(F1, D1, F2, D4))
	local m4b = collect_query(w:query(D4, F1, D1, F2))
	check(count_map(m4a) == 20 and count_map(m4b) == 20, "4-term mixed count")
	for e, v in m4a do
		check(v[1] == m4b[e][2] and v[2] == m4b[e][3] and v[3] == m4b[e][4] and v[4] == m4b[e][1], "4-term mixed vals")
	end

	-- 10-term mixed (>8 unpack path!)
	local m10 = collect_query(w:query(F1, D1, F2, D2, F3, D3, F4, D4, F5, D5))
	check(count_map(m10) == 10, "10-term mixed count=10")
	for e, v in m10 do
		check(v[1] == w:get(e, F1) and v[2] == w:get(e, D1) and v[9] == w:get(e, F5) and v[10] == w:get(e, D5), "10-term mixed vals")
	end

	local m10df = collect_query(w:query(D1, F1, D2, F2, D3, F3, D4, F4, D5, F5))
	check(count_map(m10df) == 10, "10-term df-first count=10")
	for e, v in m10df do
		check(v[1] == w:get(e, D1) and v[10] == w:get(e, F5), "10-term df-first vals")
	end

	-- with / without combinations
	local wo1 = collect_query(w:query(D1):without(ExclF))
	check(count_map(wo1) == 150 - 37, "D1 without ExclF count=" .. count_map(wo1))
	local wo2 = collect_query(w:query(D1):without(ExclD))
	check(count_map(wo2) == 150 - 30, "D1 without ExclD count=" .. count_map(wo2))
	local wo3 = collect_query(w:query(F1, D2):with(F3):without(ExclF, ExclD))
	local exp3 = 0
	for i = 1, 60 do
		if i % 4 ~= 0 and i % 5 ~= 0 then exp3 += 1 end
	end
	check(count_map(wo3) == exp3, "F1,D2 with F3 without ExclF,ExclD: " .. count_map(wo3) .. " vs " .. exp3)

	-- Union query (*, Tgt) with overlap (1..25 in RelF, 15..40 in RelD -> 40 unique!)
	local u1 = collect_query(w:query(pair(Wildcard, Tgt)))
	check(count_map(u1) == 40, "union (*, Tgt) deduped count=40, got " .. count_map(u1))
	local u2 = collect_query(w:query(F1, pair(Wildcard, Tgt)):without(ExclD))
	check(count_map(u2) == 40 - 8, "union w/ F1 without ExclD count=32, got " .. count_map(u2))

	-- Cached DF query
	local cq = w:query(F1, D5):cached()
	check(count_map(collect_query(cq)) == 10, "cached DF query count=10")
	check(cq:has(ents[5]), "cached DF query has ents[5]")
	check(not cq:has(ents[15]), "cached DF query not has ents[15]")
	local e_new = w:entity()
	w:set(e_new, F1, 777)
	w:set(e_new, D5, 888)
	w:add(e_new, e_new) -- brand new archetype
	check(count_map(collect_query(cq)) == 11, "cached DF sees new archetype")
	check(cq:has(e_new), "cached DF has new entity")
	cq:fini()
end)

test("IsA inheritance + overrides + queries + delete base", function()
	local w = jecs.world()
	local Damage = w:component()
	local FireDamage = w:component()
	local BurnDamage = w:component()
	w:add(FireDamage, pair(IsA, Damage))
	w:add(BurnDamage, pair(IsA, FireDamage))

	local e1 = w:entity()
	w:set(e1, FireDamage, 25)
	local e2 = w:entity()
	w:set(e2, BurnDamage, 5)

	check(w:has(e1, Damage) and w:get(e1, Damage) == 25, "e1 inherits Damage")
	check(w:has(e2, Damage) and w:get(e2, Damage) == 5, "e2 transitively inherits Damage")

	local q = w:query(Damage):cached()
	local res = collect_query(q)
	check(count_map(res) == 2 and res[e1][1] == 25 and res[e2][1] == 5, "cached query on IsA base")

	-- Override
	w:set(e1, Damage, 40)
	check(w:get(e1, Damage) == 40 and w:get(e1, FireDamage) == 25, "override Damage")
	w:remove(e1, Damage)
	check(w:has(e1, Damage) and w:get(e1, Damage) == 25, "remove override restores inherited")
	q:fini()
end)

test("Mass delete transfers: component, target (1 & multi), relation, with & without hooks", function()
	-- 1. Component delete (no hook)
	do
		local w = jecs.world()
		local A, B, C = w:component(), w:component(), w:component()
		local ents = {}
		for i = 1, 500 do
			local e = w:entity()
			ents[i] = e
			w:set(e, A, i)
			w:set(e, B, i * 2)
			if i <= 250 then w:set(e, C, i * 3) end
		end
		w:delete(C)
		for i = 1, 500 do
			check(w:get(ents[i], A) == i, "A preserved after C delete")
			check(w:get(ents[i], B) == i * 2, "B preserved after C delete")
			check(not w:has(ents[i], C), "C removed")
		end
		-- Delete A (leaves only B)
		w:delete(A)
		for i = 1, 500 do
			check(w:get(ents[i], B) == i * 2, "B preserved after A delete")
			check(not w:has(ents[i], A), "A removed")
		end
		-- Delete B (moves all to ROOT_ARCHETYPE!)
		w:delete(B)
		for i = 1, 500 do
			check(w:contains(ents[i]), "entity still alive in ROOT")
			check(not w:has(ents[i], B), "B removed")
			check(jecs.record(w, ents[i]).archetype == w.ROOT_ARCHETYPE, "in ROOT")
			check(jecs.record(w, ents[i]).row == 0, "row is 0 in ROOT")
		end
	end

	-- 2. Target delete (1 pair and multi pair, with & without hooks)
	do
		local w = jecs.world()
		local A = w:component()
		local R1, R2 = w:component(), w:component()
		local T = w:entity()
		local hook_count = 0
		w:set(R1, OnRemove, function() hook_count += 1 end)

		local ents1, ents2 = {}, {}
		for i = 1, 200 do
			local e = w:entity()
			w:set(e, A, i)
			w:set(e, pair(R1, T), i * 10)
			ents1[i] = e
		end
		for i = 1, 200 do
			local e = w:entity()
			w:set(e, A, i + 1000)
			w:set(e, pair(R1, T), i)
			w:set(e, pair(R2, T), i * 2)
			ents2[i] = e
		end
		w:delete(T)
		check(hook_count == 400, "R1 OnRemove fired 400 times, got " .. hook_count)
		for i = 1, 200 do
			check(w:get(ents1[i], A) == i, "ents1 A preserved")
			check(w:get(ents2[i], A) == i + 1000, "ents2 A preserved")
			check(not w:has(ents1[i], pair(R1, T)), "ents1 R1 removed")
			check(not w:has(ents2[i], pair(R2, T)), "ents2 R2 removed")
		end
	end

	-- 3. Relation delete
	do
		local w = jecs.world()
		local A = w:component()
		local Rel = w:component()
		local T1, T2 = w:entity(), w:entity()
		local ents = {}
		for i = 1, 300 do
			local e = w:entity()
			w:set(e, A, i)
			w:set(e, pair(Rel, T1), i)
			w:set(e, pair(Rel, T2), i * 2)
			ents[i] = e
		end
		w:delete(Rel)
		for i = 1, 300 do
			check(w:get(ents[i], A) == i, "A preserved after Rel delete")
			check(w:target(ents[i], Rel, 0) == nil, "no Rel target")
		end
	end
end)

test("Archetype churn + cleanup + cached query sort & deletion", function()
	local w = jecs.world()
	local A, B = w:component(), w:component()
	local Rel = w:component()
	local q = w:query(A, B):cached()

	for i = 1, 200 do
		local e = w:entity()
		local t = w:entity()
		w:set(e, A, i)
		w:set(e, B, i * 2)
		w:add(e, pair(Rel, t))
		w:delete(t)
		w:delete(e)
	end

	local live = {}
	for i = 1, 50 do
		local e = w:entity()
		w:set(e, A, i)
		w:set(e, B, i * 3)
		w:add(e, e)
		live[e] = i
	end

	local got = collect_query(q)
	check(count_map(got) == 50, "cached query has 50 live after churn, got " .. count_map(got))
	for e, i in live do
		check(got[e] and got[e][1] == i and got[e][2] == i * 3, "vals match")
	end

	w:cleanup()
	local got2 = collect_query(q)
	check(count_map(got2) == 50, "cached query still has 50 after cleanup")

	-- Sort cached query
	q:sort(function(a, b) return a.id > b.id end)
	local prev_id = math.huge
	for _, arch in q:archetypes() do
		check(arch.id < prev_id, "sorted descending")
		prev_id = arch.id
	end
	local got3 = collect_query(q)
	check(count_map(got3) == 50, "sorted cached query yields all 50")
	q:fini()
end)

test("bulk_insert and bulk_remove edge cases (DF, hooks, tags, pairs, exclusive, root)", function()
	local w = jecs.world()
	local A, B, C = w:component(), w:component(), w:component()
	local T1, T2 = w:entity(), w:entity()
	local DF = w:component(); w:add(DF, DontFragment)
	local ExRel = w:component(); w:add(ExRel, Exclusive)
	local p1, p2 = w:entity(), w:entity()

	local e = w:entity()
	jecs.bulk_insert(w, e, { C, A, T1, pair(ExRel, p1), B, T2 }, { 3, 1, nil, 10, 2, nil })
	check(w:get(e, A) == 1 and w:get(e, B) == 2 and w:get(e, C) == 3, "bulk_insert vals")
	check(w:has(e, T1, T2), "bulk_insert tags")
	check(w:target(e, ExRel, 0) == p1, "bulk_insert exclusive")

	w:set(e, DF, 99)
	jecs.bulk_insert(w, e, { pair(ExRel, p2) }, { 20 })
	check(w:target(e, ExRel, 0) == p2 and not w:has(e, pair(ExRel, p1)), "bulk_insert replaces exclusive")

	jecs.bulk_remove(w, e, { B, DF, T1 })
	check(not w:has(e, B) and not w:has(e, DF) and not w:has(e, T1), "bulk_remove partial + DF")
	check(w:get(e, A) == 1 and w:get(e, C) == 3 and w:has(e, T2), "bulk_remove kept others")

	jecs.bulk_remove(w, e, { A, C, T2, pair(ExRel, p2) })
	check(jecs.record(w, e).archetype == w.ROOT_ARCHETYPE, "bulk_remove to ROOT")
	check(jecs.record(w, e).row == 0, "bulk_remove row=0 in ROOT")
end)

test("Cached query one-shot wake, lazy eviction, mid-iter delete, sort, and transfer stealing", function()
	-- Unsorted: bounce 0<->1, evict, re-wake, delete all mid-iteration
	do
		local w = jecs.world()
		local A, B, C = w:component(), w:component(), w:component()
		local q = w:query(A, B):cached()

		local ents = {}
		for i = 1, 20 do
			local e = w:entity()
			w:set(e, A, i)
			w:set(e, B, i * 10)
			if i % 2 == 0 then w:set(e, C, i) end
			w:add(e, e) -- unique archetypes
			ents[i] = e
		end
		check(count_map(collect_query(q)) == 20, "initial 20")

		-- Remove B from first 10 (10 archetypes become empty), bounce one 5 times
		for i = 1, 10 do w:remove(ents[i], B) end
		for k = 1, 5 do w:set(ents[1], B, k); w:remove(ents[1], B) end
		check(count_map(collect_query(q)) == 10, "after 10 emptied = 10")
		-- Second iter hits compacted live_archs (eviction happened)
		check(count_map(collect_query(q)) == 10, "after eviction = 10")

		-- Re-populate evicted archetypes (tests one-shot wake!)
		for i = 1, 5 do w:set(ents[i], B, i * 100) end
		local res = collect_query(q)
		check(count_map(res) == 15, "after re-wake = 15, got " .. count_map(res))
		check(res[ents[1]][2] == 100, "re-woken value matches")

		-- Delete ALL matching entities mid-iteration!
		local visited = 0
		for e in q do
			visited += 1
			w:delete(e)
		end
		check(visited == 15, "mid-iter delete visited all 15, got " .. visited)
		check(count_map(collect_query(q)) == 0, "empty after deleting all")
		q:fini()
	end

	-- Sorted: empty -> evict -> re-wake must preserve exact sorted order
	do
		local w = jecs.world()
		local A = w:component()
		local T1, T2, T3 = w:entity(), w:entity(), w:entity()
		local e1, e2, e3 = w:entity(), w:entity(), w:entity()
		w:set(e1, A, 1); w:add(e1, T1)
		w:set(e2, A, 2); w:add(e2, T2)
		w:set(e3, A, 3); w:add(e3, T3)

		local q = w:query(A):cached():sort(function(a, b) return a.id > b.id end)
		local function order()
			local out = {}
			for _, v in q do table.insert(out, v) end
			return table.concat(out, ",")
		end
		check(order() == "3,2,1", "sorted initial: " .. order())
		w:remove(e2, A)
		check(order() == "3,1", "sorted after removing middle: " .. order())
		check(order() == "3,1", "sorted after compact: " .. order())
		w:set(e2, A, 2)
		check(order() == "3,2,1", "sorted after re-wake middle: " .. order())
		q:fini()
	end

	-- Transfer via table.move into a previously-empty archetype preserves table references
	do
		local w = jecs.world()
		local A, Temp = w:component(), w:component()
		local q = w:query(A):cached()
		local e_tmp = w:entity()
		w:set(e_tmp, A, 999) -- arch(A) created
		local arch_A = (w :: any).entity_index.sparse_array[e_tmp % 2^24].archetype
		local entities_ref = arch_A.entities
		local col_ref = arch_A.columns[1]
		w:delete(e_tmp)      -- arch(A) now empty

		local e1 = w:entity()
		w:set(e1, A, 42)
		w:set(e1, Temp, 1) -- in arch(A, Temp)
		w:delete(Temp)     -- transfers from arch(A, Temp) into empty arch(A) via table.move

		check(arch_A.entities == entities_ref, "to.entities table reference preserved")
		check(arch_A.columns[1] == col_ref, "to.columns[1] table reference preserved")
		check(col_ref[1] == 42, "transferred value visible through held column ref")
		local res = collect_query(q)
		check(count_map(res) == 1 and res[e1] and res[e1][1] == 42, "cached query sees transferred entity")
		q:fini()
	end
end)

test("Per-archetype hook_flags: pre/post registration, signals, relations, isolation", function()
	local w = jecs.world()
	local A = w:component()
	local B = w:component()
	local Rel = w:component()
	w:add(Rel, Exclusive)
	local T1, T2 = w:entity(), w:entity()
	local log: { string } = {}

	-- Register hooks on B before any archetype uses B
	w:set(B, OnAdd, function() table.insert(log, "B:add") end)
	w:set(B, OnChange, function() table.insert(log, "B:chg") end)
	w:set(B, OnRemove, function() table.insert(log, "B:rem") end)

	local eA = w:entity()
	w:set(eA, A, 1)
	local eB = w:entity()
	w:set(eB, B, 1)

	local archA = (w :: any).entity_index.sparse_array[eA % 2^24].archetype
	local archB = (w :: any).entity_index.sparse_array[eB % 2^24].archetype
	check(archA.hook_flags == 0, "unrelated archetype stays hook_flags == 0")
	check(archB.hook_flags == 7, "hooked archetype has add|change|remove flags")

	w:set(eB, B, 2)
	w:remove(eB, B)
	check(table.concat(log, ",") == "B:add,B:chg,B:rem", "pre-registered hooks fired: " .. table.concat(log, ","))

	-- Retroactive signal registration on already-existing archetype archA
	table.clear(log)
	local u1 = w:added(A, function() table.insert(log, "A:add") end)
	local u2 = w:changed(A, function() table.insert(log, "A:chg") end)
	local u3 = w:removed(A, function() table.insert(log, "A:rem") end)
	check(archA.hook_flags == 7, "signals updated existing archA hook_flags")

	w:set(eA, A, 2)
	local eA2 = w:entity()
	w:set(eA2, A, 3)
	w:delete(eA2)
	check(table.concat(log, ",") == "A:chg,A:add,A:rem", "retroactive signals fired: " .. table.concat(log, ","))
	u1(); u2(); u3()

	-- Retroactive relation signal on warm exclusive switch
	table.clear(log)
	local eR = w:entity()
	w:add(eR, pair(Rel, T1))
	w:add(eR, pair(Rel, T2)) -- warm edge T1->T2 and T2->T1
	w:add(eR, pair(Rel, T1))
	local ur = w:removed(Rel, function(_, id) table.insert(log, "R:rem:" .. tostring(id)) end)
	w:add(eR, pair(Rel, T2)) -- warm edge switch must fire OnRemove for (Rel, T1)
	check(#log == 1 and log[1] == "R:rem:" .. tostring(pair(Rel, T1)), "warm exclusive switch fired OnRemove")
	ur()
end)

test("DF planner edge cases: duplicate id, with(RareDF), multi frag without, wildcard (R,*)", function()
	local w = jecs.world()
	local A = w:component(); w:add(A, DontFragment)
	local Rare = w:component(); w:add(Rare, DontFragment)
	local F1, F2 = w:component(), w:component()
	local Rel = w:component(); w:add(Rel, DontFragment)
	local T = w:entity()

	for i = 1, 50 do
		local e = w:entity()
		w:set(e, A, i)
		if i <= 10 then w:set(e, Rare, i * 10) end
		if i % 2 == 0 then w:set(e, F1, i) end
		if i % 3 == 0 then w:set(e, F2, i) end
		if i <= 5 then w:set(e, pair(Rel, T), i * 100) end
	end

	-- Duplicate DF term
	local dup = collect_query(w:query(A, A))
	check(count_map(dup) == 50, "dup DF count=50")
	for e, v in dup do check(v[1] == v[2] and v[1] == w:get(e, A), "dup DF vals") end

	-- DF-only driving from :with(Rare)
	local wr = collect_query(w:query(A):with(Rare))
	check(count_map(wr) == 10, "A with Rare count=10")

	-- DF-only with 2 frag withouts
	local fw2 = collect_query(w:query(A):without(F1, F2))
	local exp = 0
	for i = 1, 50 do if i % 2 ~= 0 and i % 3 ~= 0 then exp += 1 end end
	check(count_map(fw2) == exp, "A without F1,F2 count=" .. count_map(fw2) .. " vs " .. exp)

	-- Wildcard DF pair (Rel, *)
	local wc = collect_query(w:query(A, pair(Rel, Wildcard)))
	check(count_map(wc) == 5, "A + (Rel,*) count=5")
	for e, v in wc do check(v[2] == v[1] * 100, "(Rel,*) val matches") end
end)

print(string.format("Extra tests: %d passed, %d failed", passed, failed))
if failed > 0 then
	error("Extra tests failed!")
end
