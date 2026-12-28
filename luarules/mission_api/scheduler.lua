---
--- Defers the activations of triggers, which is deferred coupling, and runs them in rounds in a fixed order.
---
--- Calls are deferred while an event is handled, and from `StartDeferring` to `Flush`. Otherwise they are made
--- immediately. A round tries every activation deferred to it before it makes any call.
--- What a round's calls defer waits for the next round, which is an iterative cycle policy.
--- A round's calls with the same group key are made back to back. A group key is the condition of the trigger that runs,
--- or a name.
---
--- Every round runs its triggers before its other groups of calls.
--- The first round runs its groups in the order of their names, whatever order the events arrive in.
--- Later rounds run them in the order of the outermost events that deferred their calls, and in the order of their
--- names for one outermost event. A call deferred outside of `HandleEvent` is made between the calls of the outermost
--- events before and after it.
---
--- An outermost `HandleEvent` handles one event, and a call deferred outside of one is for a separate event. Everything
--- that `HandleKeyedEvent` handles with the same key is one event. Each flush starts the numbers of events from 1 again.
---

local MAX_CASCADE_ROUNDS = 100
local MAX_CASCADE_CALLS = 300000
local MAX_CASCADE_OUTER_EVENT_COUNT = 100000
local EMPTY = {}

local isWaitingForFlush = false
local isFlushing = false
local eventCount = 0
local eventsByKey = {} ---@type table<string, integer?>
local currentEvent ---@type integer?
local outerEventCount = 0
local triedCallGroups = EMPTY
local roundCache = {}
local firstCalls = {} ---@type { func: function, argument: any }[]
local lastCalls = {} ---@type { func: function, argument: any }[]
local deferredCount = 0
local deferredActivations = {} ---@type table<integer, function?>
local deferredFunctions = {} ---@type table<integer, function?>
local deferredGroupKeys = {} ---@type table<integer, table|string?>
local deferringEvents = {} ---@type integer[]
local deferredOuterEvents = {} ---@type integer[]
local deferredOccurrences = {} ---@type table<integer, table?>
local deferredFirstArguments, deferredSecondArguments, deferredThirdArguments = {}, {}, {}
local isDeferredOncePerRound = {}
local oncePerRoundCallCount = 0
local maxCountedCallCount, maxOuterEventCount = 0, 0
local onCallFailed ---@type fun(message: string)?
local onRoundStarted ---@type fun()?

local function logFailure(message)
	Spring.Log("scheduler.lua", LOG.ERROR, "[Mission API] " .. tostring(message))
	if onCallFailed then
		onCallFailed(message)
	end
end

local function clearDeferredOncePerRound()
	for condition in pairs(isDeferredOncePerRound) do
		isDeferredOncePerRound[condition] = nil
	end
end

local function clearDeferredCall(i)
	deferredActivations[i], deferredFunctions[i], deferredGroupKeys[i] = nil, nil, nil
	deferredFirstArguments[i], deferredSecondArguments[i], deferredThirdArguments[i] = nil, nil, nil
end

local function groupCalls(first, last)
	local callGroups, groupOf = {}, {}
	for i = first, last do
		local groupKey = deferredGroupKeys[i]
		local callGroup = groupOf[groupKey]
		if not callGroup then
			local isTrigger = type(groupKey) == "table"
			callGroup = { isTrigger = isTrigger, name = isTrigger and tostring(groupKey.triggerID) or groupKey }
			callGroups[#callGroups + 1] = callGroup
			groupOf[groupKey] = callGroup
		end
		callGroup[#callGroup + 1] = i
	end
	return callGroups, groupOf
end

local function sortCallGroups(callGroups, areOuterEventsOrdered)
	table.sort(callGroups, function(a, b)
		if a.isTrigger ~= b.isTrigger then
			return a.isTrigger
		end
		local outerEventA, outerEventB = deferredOuterEvents[a[1]], deferredOuterEvents[b[1]]
		if areOuterEventsOrdered and outerEventA ~= outerEventB then
			return outerEventA < outerEventB
		end
		return a.name < b.name
	end)
end

local function tryDeferredActivations(callGroup)
	for _, i in ipairs(callGroup) do
		local tryActivate = deferredActivations[i]
		if tryActivate then
			deferredActivations[i] = nil
			local success, result =
				pcall(tryActivate, deferredFirstArguments[i], deferredSecondArguments[i], deferredThirdArguments[i])
			if not success then
				logFailure(result)
			end
			if not success or not result then
				clearDeferredCall(i)
			end
		end
	end
end

local function callProtected(func, ...)
	local success, message = pcall(func, ...)
	if not success then
		logFailure(message)
	end
end

local function makeDeferredCall(i)
	local func = deferredFunctions[i]
	-- PERF: This is faster and lighter than variadic args. We have no fourth argument to pass.
	local a, b, c = deferredFirstArguments[i], deferredSecondArguments[i], deferredThirdArguments[i]
	clearDeferredCall(i)
	callProtected(func, a, b, c)
end

-- A round has at most one once-per-round call for each condition, so those cannot grow.
local function getCountedCallCount()
	return deferredCount - oncePerRoundCallCount
end

local function isCascadeTooLarge()
	return getCountedCallCount() > maxCountedCallCount or outerEventCount > maxOuterEventCount
end

local function makeCallsInGroup(callGroup)
	for _, i in ipairs(callGroup) do
		if isCascadeTooLarge() then
			clearDeferredCall(i)
		elseif deferredFunctions[i] then
			makeDeferredCall(i)
		end
	end
end

local function runRounds()
	local first, rounds = 1, 0
	maxCountedCallCount = getCountedCallCount() + MAX_CASCADE_CALLS
	maxOuterEventCount = outerEventCount + MAX_CASCADE_OUTER_EVENT_COUNT
	while first <= deferredCount do
		rounds = rounds + 1
		if rounds > MAX_CASCADE_ROUNDS or isCascadeTooLarge() then
			Spring.Log(
				"scheduler.lua",
				LOG.ERROR,
				("[Mission API] Triggers activated each other for %d rounds and %d calls, so the scheduler dropped the remaining calls"):format(
					rounds - 1,
					deferredCount
				)
			)
			clearDeferredOncePerRound()
			break
		end
		if onRoundStarted then
			callProtected(onRoundStarted)
		end

		-- Anything deferred by the calls in this round waits for the next round.
		local last = deferredCount
		local callGroups, groupOf = groupCalls(first, last)
		sortCallGroups(callGroups, rounds > 1)
		triedCallGroups = groupOf
		for _, callGroup in ipairs(callGroups) do
			tryDeferredActivations(callGroup)
		end
		triedCallGroups = EMPTY
		if next(roundCache) then
			roundCache = {}
		end
		for _, callGroup in ipairs(callGroups) do
			makeCallsInGroup(callGroup)
		end
		first = last + 1
	end
	for i = first, deferredCount do
		clearDeferredCall(i)
	end
	deferredCount, oncePerRoundCallCount = 0, 0
	if next(deferredOccurrences) then
		deferredOccurrences = {}
	end
end

local function makeCalls(calls)
	for _, deferred in ipairs(calls) do
		callProtected(deferred.func, deferred.argument)
	end
	for i = #calls, 1, -1 do
		calls[i] = nil
	end
end

local function makeAllDeferredCalls()
	isFlushing = true
	makeCalls(firstCalls)
	runRounds()
	while lastCalls[1] do
		makeCalls(lastCalls)
		runRounds()
	end
	isFlushing = false
	eventCount, outerEventCount = 0, 0
	if next(eventsByKey) then
		eventsByKey = {}
	end
end

local function getNextEvent()
	eventCount = eventCount + 1
	return eventCount
end

local function isDeferring()
	return currentEvent ~= nil or isWaitingForFlush or isFlushing
end

local function handleNumberedEvent(event, func, ...)
	local enclosingEvent = currentEvent
	currentEvent = event
	-- Conditions that receive one callin can each handle separate events, in the order of the conditions.
	local outerEventIncrement = enclosingEvent and 0 or 1
	outerEventCount = outerEventCount + outerEventIncrement
	callProtected(func, ...)
	outerEventCount = outerEventCount + outerEventIncrement
	currentEvent = enclosingEvent
	if not isDeferring() then
		makeAllDeferredCalls()
	end
end

---Calls `func(...)` for a new event, or for the event that is being handled.
---The calls that it defers are made before `HandleEvent` returns, except in another event, in a round, or from
---`StartDeferring` to `Flush`.
local function handleEvent(func, ...)
	handleNumberedEvent(currentEvent or getNextEvent(), func, ...)
end

---As `HandleEvent`, but every call with the same key is for one event until the flush, also inside another event.
---@param key string
local function handleKeyedEvent(key, func, ...)
	eventsByKey[key] = eventsByKey[key] or getNextEvent()
	handleNumberedEvent(eventsByKey[key], func, ...)
end

---Defers the calls of every event until `Flush`.
local function startDeferring()
	isWaitingForFlush = true
end

---Makes every call deferred since `StartDeferring`. While an event is handled, this waits until its handling ends.
local function flush()
	isWaitingForFlush = false
	if not isDeferring() then
		makeAllDeferredCalls()
	end
end

---Calls `func(a, b, c)` in the next round, or immediately when calls are not being deferred.
---@param groupKey table|string
local function defer(groupKey, func, a, b, c)
	if not groupKey then
		error("A deferred call needs a group key", 2)
	end
	if not isDeferring() then
		handleEvent(func, a, b, c)
		return
	end
	deferredCount = deferredCount + 1
	deferredFunctions[deferredCount], deferredGroupKeys[deferredCount] = func, groupKey
	deferredFirstArguments[deferredCount], deferredSecondArguments[deferredCount] = a, b
	deferredThirdArguments[deferredCount] = c
	deferringEvents[deferredCount] = currentEvent or getNextEvent()
	deferredOuterEvents[deferredCount] = outerEventCount
end

---As `Defer`, but calls `run(condition, b, c)` only when `tryActivate(condition, b, c)` returns true.
local function deferActivation(tryActivate, run, condition, b, c)
	if not isDeferring() then
		handleEvent(deferActivation, tryActivate, run, condition, b, c)
		return
	end
	defer(condition, run, condition, b, c)
	deferredActivations[deferredCount] = tryActivate
end

---As `DeferActivation`, for an occurrence that several events can report, such as a construction with several builders.
---@param occurrence table
local function deferForOccurrence(tryActivate, run, condition, occurrence)
	if not isDeferring() then
		handleEvent(deferForOccurrence, tryActivate, run, condition, occurrence)
		return
	end
	deferActivation(tryActivate, run, condition, occurrence)
	deferredOccurrences[deferredCount] = occurrence
end

local function tryActivationOncePerRound(condition, tryActivate)
	isDeferredOncePerRound[condition] = nil
	return tryActivate(condition)
end

---As `DeferActivation`, but tries each condition once in a round, so it reads the condition's net value.
local function deferActivationOncePerRound(tryActivate, run, condition)
	if not isDeferredOncePerRound[condition] then
		isDeferredOncePerRound[condition] = true
		oncePerRoundCallCount = oncePerRoundCallCount + 1
		deferActivation(tryActivationOncePerRound, run, condition, tryActivate)
	end
end

---Returns the event that deferred each call of the group key in the round, and the calls' occurrences.
---Both are empty unless the round is trying its activations.
---@return integer[] events
---@return table<integer, table?> occurrences
local function getRoundEvents(groupKey)
	local callGroup = triedCallGroups[groupKey]
	if not callGroup then
		return EMPTY, EMPTY
	end
	if not callGroup.events then
		callGroup.events, callGroup.occurrences = {}, {}
		for index, i in ipairs(callGroup) do
			callGroup.events[index] = deferringEvents[i]
			callGroup.occurrences[index] = deferredOccurrences[i]
		end
	end
	return callGroup.events, callGroup.occurrences
end

---Returns the table with the name, which lasts while the round tries its activations.
---Returns nil at any other time.
---@param name string
---@return table?
local function getRoundCache(name)
	if triedCallGroups ~= EMPTY then
		return table.ensureTable(roundCache, name)
	end
end

---Calls `func(argument)` before the first round, or immediately in a round or when calls are not being deferred.
local function deferFirst(func, argument)
	if isFlushing or not isDeferring() then
		func(argument)
		return
	end
	firstCalls[#firstCalls + 1] = { func = func, argument = argument }
end

---Calls `func(argument)` when no deferred call is left, and then makes the calls that it defers.
local function deferLast(func, argument)
	if not isDeferring() then
		handleEvent(func, argument)
		return
	end
	lastCalls[#lastCalls + 1] = { func = func, argument = argument }
end

---Calls `onFailed(message)` for each call that fails with an error.
local function reportFailedCalls(onFailed)
	onCallFailed = onFailed
end

---Calls `callback()` as each round starts, and the calls that it defers are made in that round.
local function roundStarted(callback)
	onRoundStarted = callback
end

return {
	HandleEvent = handleEvent,
	HandleKeyedEvent = handleKeyedEvent,
	StartDeferring = startDeferring,
	Flush = flush,
	Defer = defer,
	DeferActivation = deferActivation,
	DeferForOccurrence = deferForOccurrence,
	DeferActivationOncePerRound = deferActivationOncePerRound,
	GetRoundEvents = getRoundEvents,
	GetRoundCache = getRoundCache,
	DeferFirst = deferFirst,
	DeferLast = deferLast,
	ReportFailedCalls = reportFailedCalls,
	RoundStarted = roundStarted,
}
