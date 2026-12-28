---
--- Tests whether a trigger's prerequisites have activated, or will activate in the round that is trying its activations.
--- In one round, each trigger in a chain of prerequisites needs a different event.
--- A metric depends on no single event, so its trigger meets a prerequisite for every event.
---

local ConditionKinds = VFS.Include("luarules/mission_api/condition_kinds.lua")
local scheduler = GG["MissionAPI"].Modules.Scheduler

local MAX_TESTED_EVENT_SETS = 1000

local triggers ---@type table<string, table>
local conditionKinds ---@type table<string, string>
local isTriggerActiveInStage ---@type fun(trigger: table): boolean
local isMetricSatisfied ---@type fun(condition: table, value: number): boolean
local isOccurrenceRetried ---@type fun(condition: table, occurrence: table): boolean
local canEventsMeetPrerequisites ---@type fun(trigger: table, matching: EventMatching): boolean

local function init(dependencies)
	triggers = dependencies.triggers
	conditionKinds = dependencies.conditionKinds
	isTriggerActiveInStage = dependencies.isTriggerActiveInStage
	isMetricSatisfied = dependencies.isMetricSatisfied
	isOccurrenceRetried = dependencies.isOccurrenceRetried
end

local function isMetric(trigger)
	return conditionKinds[trigger.condition.type] == ConditionKinds.Metric
end

local function getUnmetPrerequisites(trigger)
	local unmetPrerequisites = {}
	for _, prerequisiteTriggerID in pairs(trigger.settings.prerequisites) do
		local prerequisite = triggers[prerequisiteTriggerID]
		if not prerequisite.triggered then
			unmetPrerequisites[#unmetPrerequisites + 1] = prerequisite
		end
	end
	return unmetPrerequisites
end

local function getRequiredTriggers(trigger)
	local required = { trigger }
	local unmetPrerequisites = { [trigger] = getUnmetPrerequisites(trigger) }
	for _, requiredTrigger in ipairs(required) do
		for _, prerequisite in ipairs(unmetPrerequisites[requiredTrigger]) do
			if not unmetPrerequisites[prerequisite] then
				unmetPrerequisites[prerequisite] = getUnmetPrerequisites(prerequisite)
				required[#required + 1] = prerequisite
			end
		end
	end
	return required, unmetPrerequisites
end

local function getEvents(required)
	local events = {}
	for _, requiredTrigger in ipairs(required) do
		if not isMetric(requiredTrigger) then
			local condition = requiredTrigger.condition
			local eventNumbers, occurrences = scheduler.GetRoundEvents(condition)
			for index, eventNumber in ipairs(eventNumbers) do
				local event = events[eventNumber]
				if not event then
					event = { attempts = {} }
					events[eventNumber] = event
				end
				local attempt = table.ensureTable(event.attempts, requiredTrigger)
				attempt.count = (attempt.count or 0) + 1
				local occurrence = occurrences[index]
				if occurrence then
					event.occurrence = occurrence
					attempt.isRetried = isOccurrenceRetried(condition, occurrence)
				end
			end
		end
	end
	return events
end

local function getSignature(event, required)
	local parts = {}
	for index, requiredTrigger in ipairs(required) do
		local attempt = event.attempts[requiredTrigger]
		parts[index] = attempt and attempt.count .. (attempt.isRetried and "r" or "") or "0"
	end
	return table.concat(parts, ",")
end

local function getEventCountsByOccurrence(events)
	local eventCounts = {}
	for _, event in pairs(events) do
		local occurrence = event.occurrence
		if occurrence then
			eventCounts[occurrence] = (eventCounts[occurrence] or 0) + 1
		end
	end
	return eventCounts
end

local function getEventClasses(required)
	local events = getEvents(required)
	local eventCountsByOccurrence = getEventCountsByOccurrence(events)

	local classes, unsharedClasses, classesByOccurrence = {}, {}, {}
	for _, event in pairs(events) do
		local isShared = event.occurrence and eventCountsByOccurrence[event.occurrence] > 1
		local classBySignature = isShared and table.ensureTable(classesByOccurrence, event.occurrence)
			or unsharedClasses
		local signature = getSignature(event, required)
		local class = classBySignature[signature]
		if not class then
			class = { attempts = event.attempts, eventCount = 0, sharedOccurrence = isShared and event.occurrence }
			classBySignature[signature] = class
			classes[#classes + 1] = class
		end
		class.eventCount = class.eventCount + 1
	end
	return classes
end

local function getOccurrenceCount(trigger, classes, eventCounts, isRetryCounted)
	local occurrenceCount, isSharedCounted = 0, {}
	for index, class in ipairs(classes) do
		local attempt = class.attempts[trigger]
		if attempt and eventCounts[index] > 0 and (isRetryCounted or not attempt.isRetried) then
			if not class.sharedOccurrence then
				occurrenceCount = occurrenceCount + attempt.count * eventCounts[index]
			elseif not isSharedCounted[class.sharedOccurrence] then
				isSharedCounted[class.sharedOccurrence] = true
				occurrenceCount = occurrenceCount + 1
			end
		end
	end
	return occurrenceCount
end

local function couldPrerequisitesActivate(trigger, unmetPrerequisites, reachable)
	for _, prerequisite in ipairs(unmetPrerequisites[trigger]) do
		if reachable[prerequisite] == nil then
			local condition = prerequisite.condition
			-- Triggers that are prerequisites of each other never activate.
			reachable[prerequisite] = false
			reachable[prerequisite] = #scheduler.GetRoundEvents(condition) > 0
				and isTriggerActiveInStage(prerequisite)
				and (not isMetric(prerequisite) or isMetricSatisfied(condition, condition.lastValue))
				and (not condition.count or condition.occurrenceCount >= condition.count)
				and couldPrerequisitesActivate(prerequisite, unmetPrerequisites, reachable)
		end
		if not reachable[prerequisite] then
			return false
		end
	end
	return true
end

local function getMatching(required, unmetPrerequisites)
	local classes, unmatchedEventCounts = getEventClasses(required), {}
	for index, class in ipairs(classes) do
		unmatchedEventCounts[index] = class.eventCount
	end
	local newOccurrenceCounts = {}
	for _, requiredTrigger in ipairs(required) do
		newOccurrenceCounts[requiredTrigger] = getOccurrenceCount(requiredTrigger, classes, unmatchedEventCounts, false)
	end

	---@class EventMatching
	---@field unmetPrerequisites table<table, table[]> by trigger
	---@field classes table[] groups of events that are interchangeable for every trigger
	---@field unmatchedEventCounts integer[] by class
	---@field newOccurrenceCounts table<table, integer> by trigger, for all of the round's events
	---@field results table<table, table<string, boolean>> by trigger and unmatchedEventCounts
	---@field testedSetCount integer
	local matching = {
		unmetPrerequisites = unmetPrerequisites,
		classes = classes,
		unmatchedEventCounts = unmatchedEventCounts,
		newOccurrenceCounts = newOccurrenceCounts,
		results = {},
		testedSetCount = 0,
	}
	return matching
end

local function isCountReached(trigger, matching)
	local condition = trigger.condition
	if not condition.count or condition.count <= 1 then
		return true
	end
	local matchedOccurrenceCount = matching.newOccurrenceCounts[trigger]
		- getOccurrenceCount(trigger, matching.classes, matching.unmatchedEventCounts, false)
	return condition.occurrenceCount - matchedOccurrenceCount >= condition.count
end

local function canEventsMeetPrerequisitesWithout(classIndex, trigger, matching)
	local unmatchedEventCounts = matching.unmatchedEventCounts
	unmatchedEventCounts[classIndex] = unmatchedEventCounts[classIndex] - 1
	local met = canEventsMeetPrerequisites(trigger, matching)
	unmatchedEventCounts[classIndex] = unmatchedEventCounts[classIndex] + 1
	return met
end

local function findActivatingClass(trigger, matching, activatedOccurrences)
	for index, class in ipairs(matching.classes) do
		local attempt = class.attempts[trigger]
		if
			attempt
			and matching.unmatchedEventCounts[index] > 0
			and not (activatedOccurrences and activatedOccurrences[class.sharedOccurrence])
			and canEventsMeetPrerequisitesWithout(index, trigger, matching)
		then
			return index
		end
	end
end

local function willTriggerActivate(trigger, matching)
	if isMetric(trigger) then
		return canEventsMeetPrerequisites(trigger, matching)
	end

	-- PERF: Without the results, a chain of prerequisites tests every combination of the round's events.
	local results = table.ensureTable(matching.results, trigger)
	local resultKey = table.concat(matching.unmatchedEventCounts, ",")
	if results[resultKey] == nil then
		results[resultKey] = isCountReached(trigger, matching) and findActivatingClass(trigger, matching) ~= nil
	end
	return results[resultKey]
end

local function findBlockingPrerequisite(trigger, matching)
	for _, prerequisite in ipairs(matching.unmetPrerequisites[trigger]) do
		if not willTriggerActivate(prerequisite, matching) then
			return prerequisite
		end
	end
end

canEventsMeetPrerequisites = function(trigger, matching)
	return findBlockingPrerequisite(trigger, matching) == nil
end

local function doesClassConcernTrigger(class, trigger, matching)
	if class.attempts[trigger] then
		return true
	end
	for _, prerequisite in ipairs(matching.unmetPrerequisites[trigger]) do
		if doesClassConcernTrigger(class, prerequisite, matching) then
			return true
		end
	end
	return false
end

local function canActivateForOccurrences(occurrenceCount, activatingEventCounts, trigger, matching)
	matching.testedSetCount = matching.testedSetCount + 1
	local blockingPrerequisite = findBlockingPrerequisite(trigger, matching)
	if not blockingPrerequisite then
		return true
	end
	local unmatchedEventCounts = matching.unmatchedEventCounts
	for index, class in ipairs(matching.classes) do
		if matching.testedSetCount >= MAX_TESTED_EVENT_SETS then
			return false
		end
		if activatingEventCounts[index] > 0 and doesClassConcernTrigger(class, blockingPrerequisite, matching) then
			activatingEventCounts[index] = activatingEventCounts[index] - 1
			unmatchedEventCounts[index] = unmatchedEventCounts[index] + 1
			local canActivate = getOccurrenceCount(trigger, matching.classes, activatingEventCounts, true)
					>= occurrenceCount
				and canActivateForOccurrences(occurrenceCount, activatingEventCounts, trigger, matching)
			activatingEventCounts[index] = activatingEventCounts[index] + 1
			unmatchedEventCounts[index] = unmatchedEventCounts[index] - 1
			if canActivate then
				return true
			end
		end
	end
	return false
end

local function getMaxRepeatingActivationCount(minActivationCount, trigger, matching)
	local activatingEventCounts = {}
	for index, class in ipairs(matching.classes) do
		activatingEventCounts[index] = class.attempts[trigger] and class.eventCount or 0
		matching.unmatchedEventCounts[index] = class.eventCount - activatingEventCounts[index]
	end
	local totalOccurrenceCount = getOccurrenceCount(trigger, matching.classes, activatingEventCounts, true)
	for occurrenceCount = totalOccurrenceCount, minActivationCount + 1, -1 do
		if canActivateForOccurrences(occurrenceCount, activatingEventCounts, trigger, matching) then
			return occurrenceCount
		end
	end
	return minActivationCount
end

local function getMaxActivationCount(trigger)
	local required, unmetPrerequisites = getRequiredTriggers(trigger)
	if not couldPrerequisitesActivate(trigger, unmetPrerequisites, {}) then
		return 0
	end
	local matching = getMatching(required, unmetPrerequisites)
	if isMetric(trigger) then
		return canEventsMeetPrerequisites(trigger, matching) and 1 or 0
	end

	-- An event that activates the trigger cannot meet its prerequisites for another event.
	local activationCount, activatedOccurrences = 0, {}
	local classIndex = findActivatingClass(trigger, matching)
	while classIndex do
		local class = matching.classes[classIndex]
		activationCount = activationCount + class.attempts[trigger].count
		if class.sharedOccurrence then
			activatedOccurrences[class.sharedOccurrence] = true
		end
		matching.unmatchedEventCounts[classIndex] = matching.unmatchedEventCounts[classIndex] - 1
		classIndex = trigger.settings.repeating and findActivatingClass(trigger, matching, activatedOccurrences)
	end
	if trigger.settings.repeating and activationCount > 0 then
		return getMaxRepeatingActivationCount(activationCount, trigger, matching)
	end
	return activationCount
end

local function havePrerequisitesActivated(trigger)
	for _, prerequisiteTriggerID in pairs(trigger.settings.prerequisites) do
		if not triggers[prerequisiteTriggerID].triggered then
			return false
		end
	end
	return true
end

---Returns whether the trigger's prerequisites let it activate once more.
---Between rounds, only prerequisites that have activated are met.
local function arePrerequisitesMet(trigger)
	if havePrerequisitesActivated(trigger) then
		return true
	end
	local maxRepeatCounts = scheduler.GetRoundCache("prerequisites")
	if not maxRepeatCounts then
		return false
	end
	if not maxRepeatCounts[trigger] then
		maxRepeatCounts[trigger] = trigger.repeatCount + getMaxActivationCount(trigger)
	end
	return trigger.repeatCount < maxRepeatCounts[trigger]
end

return {
	Init = init,
	ArePrerequisitesMet = arePrerequisitesMet,
}
