-- Rebuff: watches the buffs you pick and shows the next one that is missing
-- or about to run out, on you or on someone in your party. One hotkey casts
-- it.
--
-- The button that casts is secure: what it casts, on whom, and the key that
-- presses it can only be set outside combat. In combat, and while dead or
-- mounted, the game itself hides the button and gives the key back (see
-- SAFETY). Nothing is ever restored from before: once out of combat the
-- buffs are looked at afresh.
--
-- A buff counts as missing only when the unit's buffs could be read and it
-- was not among them. Whatever cannot be told (combat, a battleground that
-- hides auras, an API that fails) raises no alert, so the hotkey is never
-- taken on a guess.

local _, ns = ...;

local QUESTION_MARK = 134400;
local PORTRAIT = "Interface\\Icons\\Spell_Holy_WordFortitude";
local MAX_BUFFS = 12;
local DEFAULT_KEY = "MOUSEWHEELDOWN";
local DEFAULT_WARN = 60;
local DEFAULT_SIZE = 40;
-- Seconds between looks while nothing happens. Two things come with no event:
-- a buff's time crossing the warning line, and a party member walking into
-- range.
local TICK = 1;
-- Seconds an event waits before the look it causes, so that a burst of them
-- costs one
local SETTLE = 0.1;
-- Seconds a cast that has just gone out waits behind the others that are due:
-- its buff takes a moment to show. One the game refused because of whom it is
-- for waits as long, or it would hold everyone else up.
local RETRY = 5;
local PRESS_GAP = 0.3;
-- Seconds after a press in which what the game says is taken to be about it
local OUTCOME = 1.5;
-- Presses of one cast in a row that the game answered with nothing, or with
-- nothing known here, before it steps aside like one refused
local STUBBORN = 3;
-- Seconds a buff is held back from someone the game refused it on while they
-- had nothing of its name: what outdid it is then not known, only that
-- something did
local OUTDONE_HOLD = 120;
local SOUND_GAP = 10;
-- The most buffs asked for on one unit
local AURA_LIMIT = 255;
-- The alarm clock's beep, for where the sound kit does not name it
local ALARM = 12867;

-- The single-target and the group version of one buff, by spell id of any
-- rank. Either one on a unit satisfies the other. Ids, so that the names come
-- out in the client's language.
local PAIRS = {
	{ 1243, 21562 },  -- Power Word: Fortitude, Prayer of Fortitude
	{ 14752, 27681 }, -- Divine Spirit, Prayer of Spirit
	{ 976, 27683 },   -- Shadow Protection, Prayer of Shadow Protection
	{ 1459, 23028 },  -- Arcane Intellect, Arcane Brilliance
	{ 1126, 21849 },  -- Mark of the Wild, Gift of the Wild
	{ 20217, 25898 }, -- Blessing of Kings and its Greater Blessing
	{ 19740, 25782 }, -- Blessing of Might
	{ 19742, 25894 }, -- Blessing of Wisdom
};

-- What the game says when a cast fails, by the names of the globals that hold
-- the text in the client's language, and by the names of the kinds of error
-- (LE_GAME_ERR_...). A name this client lacks is passed over; how many it has
-- shows in /rebuff status. The first lists are about you: the cast stays
-- where it is, to be pressed again. The second are about whom it is for: the
-- cast steps aside for a moment. Anything else is not understood (see
-- STUBBORN).
local OWN_ERRORS = {
	"ERR_SPELL_COOLDOWN", "ERR_ABILITY_COOLDOWN", "SPELL_FAILED_NOT_READY", "SPELL_FAILED_SPELL_IN_PROGRESS",
	"ERR_SPELL_FAILED_ANOTHER_IN_PROGRESS", "ERR_OUT_OF_MANA", "SPELL_FAILED_NO_POWER", "SPELL_FAILED_MOVING",
	"SPELL_FAILED_NOT_STANDING", "SPELL_FAILED_SILENCED", "SPELL_FAILED_STUNNED", "SPELL_FAILED_PACIFIED",
	"SPELL_FAILED_CONFUSED", "SPELL_FAILED_FLEEING", "SPELL_FAILED_NOT_SHAPESHIFT", "SPELL_FAILED_INTERRUPTED",
	"SPELL_FAILED_NOT_MOUNTED",
};
local OWN_KINDS = { "SPELL_COOLDOWN", "ABILITY_COOLDOWN", "SPELL_FAILED_ANOTHER_IN_PROGRESS", "OUT_OF_MANA" };
local UNIT_ERRORS = {
	"SPELL_FAILED_LINE_OF_SIGHT", "SPELL_FAILED_OUT_OF_RANGE", "ERR_OUT_OF_RANGE", "ERR_SPELL_OUT_OF_RANGE",
	"SPELL_FAILED_LOWLEVEL", "SPELL_FAILED_HIGHLEVEL", "SPELL_FAILED_BAD_TARGETS", "SPELL_FAILED_TARGETS_DEAD",
	"SPELL_FAILED_TARGET_AURASTATE", "SPELL_FAILED_IMMUNE", "SPELL_FAILED_NOT_HERE",
};
local UNIT_KINDS = { "OUT_OF_RANGE", "SPELL_OUT_OF_RANGE" };
-- "A more powerful spell is already active"
local OUTDONE_ERROR = "SPELL_FAILED_AURA_BOUNCED";

local SELF = { "player" };
local TARGET = { "target" };
local NOBODY = {};
-- The classes a party buff can be kept to
local CLASSES = { "WARRIOR", "PALADIN", "HUNTER", "ROGUE", "PRIEST", "SHAMAN", "MAGE", "WARLOCK", "DRUID" };
-- The roles a party buff can be kept to, as the game names them
local ROLES = { "TANK", "HEALER", "DAMAGER" };
local ROLE_NAMES = { TANK = "Tank", HEALER = "Healer", DAMAGER = "Damage" };

-- Newer clients moved these into namespaces
local GetSpellName = C_Spell and C_Spell.GetSpellName or function(spell) return (GetSpellInfo(spell)); end;
local GetSpellTexture = C_Spell and C_Spell.GetSpellTexture or GetSpellTexture;

-- The game hides the button and frees the key by itself: Lua may not in combat.
local SAFETY = [[
	if newstate == "blocked" then
		self:ClearBindings();
		self:Hide();
	end
]];
local SAFETY_STATES = "[combat][@player,dead][mounted] blocked; ready";

local db;
local button;
-- Spell name -> name of the other version of the same buff (see PAIRS)
local partner = {};
-- What the button offers now, and in words why it offers that or nothing
local current, reason = nil, "not looked yet";
-- The key the button holds now
local bound;
-- "Spell:unit" -> when its cast last went out, or was refused for the unit
local tried = {};
-- The press the game has yet to answer: { entry = what was offered, at = when }
local pressed;
-- The cast pressed last that got no answer known here, and how often in a row
local silent = { count = 0 };
-- "Spell:guid" -> { state, till }: a buff the game refused on someone as
-- outdone, the state it was offered in, and until when that is believed
local outdone = {};
-- Error text or kind of error -> "own", "unit" or "outdone" (see OWN_ERRORS),
-- and how many of each this client has
local verdict, verdicts = {}, { own = 0, unit = 0, outdone = 0 };
-- Spell name -> the strength of the buff as you cast it, as far as seen
local power = {};
-- In words, what came of the last press
local heard = "nothing pressed yet";
local lastPress, lastSound = 0, -SOUND_GAP;
local wasCastable = false;
local dirty, sinceLook = true, 0;
local buttonFailed, lookFailed, presentFailed, bindFailed = false, false, false, false;
local Refresh;

local function Print(text)
	print("|cffffd100Rebuff:|r " .. text);
end

-- Whether a value is one the game hands out but forbids looking at.
local function Secret(value)
	return issecretvalue ~= nil and issecretvalue(value) == true;
end

local function Clock(seconds)
	seconds = math.max(0, math.floor(seconds + 0.5));
	if seconds >= 60 then
		return ("%d:%02d"):format(math.floor(seconds / 60), seconds % 60);
	end
	return seconds .. "s";
end

-- A key the way the action bars write it: s-Q, WhD.
local function ShortKey(key)
	return (key:gsub("MOUSEWHEELDOWN", "WhD"):gsub("MOUSEWHEELUP", "WhU"):gsub("BUTTON", "M")
		:gsub("NUMPAD", "N"):gsub("SHIFT%-", "s-"):gsub("CTRL%-", "c-"):gsub("ALT%-", "a-"));
end

-- A key in full, as the key bindings window names it.
local function KeyText(key)
	if not key then
		return "Not set";
	end
	local ok, text = pcall(GetBindingText, key);
	return ok and type(text) == "string" and text ~= "" and text or key;
end

local function UnitLabel(unit)
	if unit == "player" then
		return "you";
	end
	local name = UnitName(unit);
	return not Secret(name) and name or unit;
end

-- The look -----------------------------------------------------------------

-- Seconds an aura has left and its full length; math.huge for one that does
-- not run out, or whose time cannot be told.
local function TimeLeft(aura, now)
	local duration, expires = aura.duration, aura.expirationTime;
	if Secret(duration) or Secret(expires) or type(duration) ~= "number" or type(expires) ~= "number"
		or duration <= 0 or expires <= 0 then
		return math.huge, math.huge;
	end
	return expires - now, duration;
end

-- How strong an aura is, and whether it is your own cast. The strength is the
-- first of its values: for a stat buff, the points it gives. Nil when the
-- client does not say.
local function Strength(aura)
	local points, source, own = aura.points, aura.sourceUnit, aura.isFromPlayerOrPlayerPet;
	local strength = not Secret(points) and type(points) == "table" and points[1] or nil;
	if Secret(strength) or type(strength) ~= "number" then
		strength = nil;
	end
	return strength, (not Secret(source) and source == "player") or (not Secret(own) and own == true);
end

-- A unit's buffs: the time left, the full length and the strength of each, by
-- name and by spell id. Nil when they cannot be read.
local function ReadAuras(unit, now)
	local api = C_UnitAuras;
	if not api then
		return nil;
	end
	if C_Secrets and C_Secrets.ShouldAurasBeSecret then
		local ok, hidden = pcall(C_Secrets.ShouldAurasBeSecret);
		if not ok or Secret(hidden) or hidden then
			return nil;
		end
	end

	local list;
	if api.GetUnitAuras then
		local ok, result = pcall(api.GetUnitAuras, unit, "HELPFUL", AURA_LIMIT);
		if ok and not Secret(result) and type(result) == "table" then
			if #result >= AURA_LIMIT then
				-- As many as were asked for: there may be more, unseen
				return nil;
			end
			list = result;
		end
	end
	if not list and api.GetAuraDataByIndex then
		list = {};
		for index = 1, AURA_LIMIT do
			local ok, aura = pcall(api.GetAuraDataByIndex, unit, index, "HELPFUL");
			if not ok or Secret(aura) then
				return nil;
			end
			if not aura then
				break;
			end
			list[index] = aura;
		end
	end
	if not list then
		return nil;
	end

	local found = { left = {}, total = {}, strength = {}, own = {} };
	local function Note(key, left, total, strength, own)
		if not found.left[key] or left > found.left[key] then
			found.left[key], found.total[key] = left, total;
			found.strength[key], found.own[key] = strength, own;
		end
	end
	for _, aura in ipairs(list) do
		if Secret(aura) or type(aura) ~= "table" then
			return nil;
		end
		local name, id = aura.name, aura.spellId;
		if Secret(name) or type(name) ~= "string" then
			-- One buff that cannot be named could be the one looked for
			return nil;
		end
		local left, total = TimeLeft(aura, now);
		local strength, own = Strength(aura);
		Note(name, left, total, strength, own);
		if not Secret(id) and type(id) == "number" then
			Note(id, left, total, strength, own);
		end
	end
	return found;
end

-- "missing", or "expiring" and the seconds left, or nothing when the buff is
-- up. `found` is what ReadAuras gave for the unit. A buff about to run out
-- that is stronger than your own is not due: the game would refuse yours until
-- it is gone. Then the third value says so in words.
local function Due(buff, found)
	local left, total, strength;
	for _, key in ipairs({ buff.name, partner[buff.name] or false, buff.id }) do
		local has = found.left[key];
		if has and (not left or has > left) then
			left, total, strength = has, found.total[key], found.strength[key];
		end
	end
	-- What your own cast of this spell gives, from wherever it is seen
	local mine = found.own[buff.name] and found.strength[buff.name];
	if mine and mine > (power[buff.name] or 0) then
		power[buff.name] = mine;
	end
	if not left then
		return "missing";
	end
	-- Never more than half its length, or a short buff would always be due
	if left <= math.min(db.warn, total / 2) then
		mine = power[buff.name];
		if strength and mine and strength > mine then
			return nil, nil, ("a stronger one is up: %s against your %s"):format(strength, mine);
		end
		return "expiring", left;
	end
end

local function Guid(unit)
	local ok, guid = pcall(UnitGUID, unit);
	return ok and not Secret(guid) and type(guid) == "string" and guid or nil;
end

-- Whether the game refused this buff on this unit as outdone, and that still
-- holds: the buff stands as it did then. Anything else lifts it.
local function Refused(buff, unit, state, now)
	if next(outdone) == nil then
		return false;
	end
	local guid = Guid(unit);
	local key = guid and buff.name .. ":" .. guid;
	local mark = key and outdone[key];
	if not mark then
		return false;
	elseif state == mark.state and now < mark.till then
		return true;
	end
	outdone[key] = nil;
	return false;
end

-- You and your party. In a raid: you and the others of your own raid group.
local function Units()
	local units = { "player" };
	if IsInRaid and IsInRaid() then
		local mine;
		local groups = {};
		for index = 1, MAX_RAID_MEMBERS or 40 do
			local unit = "raid" .. index;
			if UnitExists(unit) then
				local _, _, group = GetRaidRosterInfo(index);
				if UnitIsUnit(unit, "player") then
					mine = group;
				else
					groups[unit] = group;
				end
			end
		end
		for index = 1, MAX_RAID_MEMBERS or 40 do
			local unit = "raid" .. index;
			if mine and groups[unit] == mine then
				units[#units + 1] = unit;
			end
		end
	else
		for index = 1, 4 do
			if UnitExists("party" .. index) then
				units[#units + 1] = "party" .. index;
			end
		end
	end
	return units;
end

-- Whether someone else is there to be buffed at all. The dead and the
-- offline are passed over until they are back.
local function Around(unit)
	return UnitExists(unit) and UnitIsConnected(unit) and not UnitIsDeadOrGhost(unit)
		and UnitCanAssist("player", unit) and true or false;
end

-- A unit's role: TANK, HEALER or DAMAGER, or nil when it has none. A raid's
-- main tank is a tank whatever role they picked: the raid leader said so.
-- Otherwise the role picked in the group (the group finder's, or Set Role).
local function Role(unit)
	if GetPartyAssignment then
		local ok, tank = pcall(GetPartyAssignment, "MAINTANK", unit);
		if ok and not Secret(tank) and tank then
			return "TANK";
		end
	end
	if UnitGroupRolesAssigned then
		local ok, role = pcall(UnitGroupRolesAssigned, unit);
		if ok and not Secret(role) and ROLE_NAMES[role] then
			return role;
		end
	end
end

-- Whether you are on your own: no party and no raid.
local function Alone()
	if IsInRaid and IsInRaid() then
		return false;
	end
	for index = 1, 4 do
		if UnitExists("party" .. index) then
			return false;
		end
	end
	return true;
end

-- Whether a unit is of a class and a role the buff is kept on. Without a
-- choice of classes or roles everyone is; one that cannot be told is not.
-- On your own the game gives you no role, and you fill them all: the roles
-- then hold you in.
local function Wanted(buff, unit)
	if buff.who ~= "party" then
		return true;
	end
	if buff.classes then
		local _, class = UnitClass(unit);
		if Secret(class) or buff.classes[class] ~= true then
			return false;
		end
	end
	if buff.roles then
		if unit == "player" and Alone() then
			return true;
		end
		local role = Role(unit);
		return role ~= nil and buff.roles[role] == true;
	end
	return true;
end

local function SpellRange(spell, unit)
	local ok, result = false, nil;
	if C_Spell and C_Spell.IsSpellInRange then
		ok, result = pcall(C_Spell.IsSpellInRange, spell, unit);
	elseif IsSpellInRange then
		ok, result = pcall(IsSpellInRange, spell, unit);
	end
	if not ok or Secret(result) then
		return nil;
	end
	if result == true or result == 1 then
		return true;
	elseif result == false or result == 0 then
		return false;
	end
end

-- True, false, or nil when the game will not say. Only true is cast on.
local function InRange(buff, unit)
	if UnitIsVisible and not UnitIsVisible(unit) then
		return false;
	end
	local near = SpellRange(buff.name, unit);
	if near == nil then
		near = SpellRange(buff.id, unit);
	end
	if near == nil and UnitInRange then
		local ok, inRange, checked = pcall(UnitInRange, unit);
		if ok and not Secret(inRange) and not Secret(checked) and checked then
			near = inRange and true or false;
		end
	end
	return near;
end

-- Whether the spell can be cast at all. Errs towards yes: a spell wrongly
-- taken for unknown would go unwatched without a word.
local function Known(buff)
	local ok, known = false, nil;
	if C_SpellBook and C_SpellBook.IsSpellKnown then
		ok, known = pcall(C_SpellBook.IsSpellKnown, buff.id);
	elseif IsPlayerSpell then
		ok, known = pcall(IsPlayerSpell, buff.id);
	elseif IsSpellKnown then
		ok, known = pcall(IsSpellKnown, buff.id);
	end
	if not ok or Secret(known) or known == nil or known then
		return true;
	end
	-- The id is one rank; a name only resolves for spells in the spellbook
	local named, name = pcall(GetSpellName, buff.name);
	return named and name ~= nil;
end

-- Whether the target is a player to offer party buffs to: the option is on,
-- and it is someone other than you and the party, who are looked at anyway.
local function Stranger(units)
	if not db.target or not UnitExists("target") or not UnitIsPlayer("target") or not Around("target") then
		return false;
	end
	for _, unit in ipairs(units) do
		if UnitIsUnit("target", unit) then
			return false;
		end
	end
	return true;
end

-- What one look shares between the buffs it checks. `target` is a list like
-- `units`: the target alone, or no one.
local function NewScan()
	local units = Units();
	local ok, stranger = pcall(Stranger, units);
	return { now = GetTime(), auras = {}, held = {}, units = units, target = ok and stranger and TARGET or NOBODY };
end

-- Everyone a buff is due on, in unit order: a list of { buff, unit, state,
-- left, far, key }. Also how many units could not be read, how many could, and
-- on how many the buff is held back because something stronger outdoes it;
-- why is noted in the scan. `units` is whom to look at; left out, it is whom
-- the buff is kept on.
local function Survey(buff, scan, units)
	local due, unread, read, held = {}, 0, 0, 0;
	for _, unit in ipairs(units or (buff.who == "party" and scan.units or SELF)) do
		if (unit == "player" or Around(unit)) and Wanted(buff, unit) then
			local found = scan.auras[unit];
			if found == nil then
				found = ReadAuras(unit, scan.now) or false;
				scan.auras[unit] = found;
			end
			if not found then
				unread = unread + 1;
			else
				read = read + 1;
				local key = buff.name .. ":" .. unit;
				local state, left, stronger = Due(buff, found);
				if not stronger and Refused(buff, unit, state, scan.now) then
					stronger = "the game refused it: a more powerful spell is on them";
				end
				if stronger then
					held = held + 1;
					scan.held[key] = stronger;
				elseif state then
					due[#due + 1] = {
						buff = buff, unit = unit, state = state, left = left,
						far = unit ~= "player" and InRange(buff, unit) ~= true,
						key = key,
					};
				end
			end
		end
	end
	return due, unread, read, held;
end

-- The best cast among the buffs: the first that is due and in reach, in the
-- order of the list, except that one that went out or was refused a moment
-- ago goes behind the rest. Second, the first that is due but out of range. With `onTarget` the
-- party buffs are looked at on the target instead of on whom they are kept.
local function Pick(scan, onTarget)
	local best, bestTried, far;
	for _, buff in ipairs(db.buffs) do
		if (not onTarget or buff.who == "party") and Known(buff) then
			for _, entry in ipairs((Survey(buff, scan, onTarget and scan.target or nil))) do
				if entry.far then
					far = far or entry;
				else
					local at = tried[entry.key];
					if at and scan.now - at > RETRY then
						at, tried[entry.key] = nil, nil;
					end
					at = at or 0;
					if not best or at < bestTried then
						best, bestTried = entry, at;
					end
				end
			end
		end
	end
	return best, far, bestTried;
end

-- The cast to offer. Someone targeted goes first: targeting them says who is
-- meant. Once their cast went out or was refused they queue with the rest, or
-- one that keeps failing would hold everyone else up. With nothing in reach, one that is due
-- out of range, to be shown only.
local function Next()
	local scan = NewScan();
	local onTarget, targetFar, targetTried = Pick(scan, true);
	if onTarget and targetTried == 0 then
		return onTarget;
	end
	local best, far, bestTried = Pick(scan, false);
	if onTarget and (not best or targetTried < bestTried) then
		return onTarget;
	end
	return best or targetFar or far;
end

local function Describe(entry)
	local text;
	if entry.state == "missing" then
		text = ("%s is missing on %s"):format(entry.buff.name, UnitLabel(entry.unit));
	else
		text = ("%s runs out on %s in %s"):format(entry.buff.name, UnitLabel(entry.unit), Clock(entry.left));
	end
	return entry.far and text .. ", out of range" or text;
end

-- The cast to offer and why, or nothing and why not.
local function Decide()
	if button:GetAttribute("state-safety") == "blocked" or UnitIsDeadOrGhost("player")
		or (IsMounted and IsMounted()) or (UnitOnTaxi and UnitOnTaxi("player")) then
		return nil, "paused while dead or mounted";
	end
	if #db.buffs == 0 then
		return nil, "no buffs are watched";
	end
	local action = Next();
	if not action then
		return nil, "nothing is due";
	end
	return action, Describe(action);
end

-- Decide, with anything that goes wrong in it taken as nothing to offer: the
-- game may hand out values that cannot be looked at, and looking is an error.
local function Look()
	local ok, action, why = pcall(Decide);
	if not ok then
		if not lookFailed then
			lookFailed = true;
			Print("could not check your buffs: " .. tostring(action));
		end
		return nil, "the check failed: " .. tostring(action);
	end
	return action, why;
end

-- The press -----------------------------------------------------------------
-- A press does not say whether the cast went out; what the game says next
-- does. A cast that went out goes behind the rest until its buff shows. One
-- that failed for a reason of your own (not ready, no mana, moving) stays
-- where it is. One that failed because of whom it is for steps aside, and one
-- the game calls outdone is held back until what outdid it is gone.

local function LearnErrors()
	local function Learn(kind, names, prefix, sort)
		for _, name in ipairs(names) do
			local value = _G[prefix .. name];
			if type(value) == sort and value ~= "" then
				if not verdict[value] then
					verdicts[kind] = verdicts[kind] + 1;
				end
				verdict[value] = kind;
			end
		end
	end
	Learn("own", OWN_ERRORS, "", "string");
	Learn("own", OWN_KINDS, "LE_GAME_ERR_", "number");
	Learn("unit", UNIT_ERRORS, "", "string");
	Learn("unit", UNIT_KINDS, "LE_GAME_ERR_", "number");
	Learn("outdone", { OUTDONE_ERROR }, "", "string");
end

local function Pressed(entry)
	return ("%s on %s"):format(entry.buff.name, UnitLabel(entry.unit));
end

local function StepAside(entry, now)
	tried[entry.key] = now;
	silent.key, silent.count = nil, 0;
	dirty = true;
end

-- The press the game answered with nothing that is known here. A few of
-- those in a row and the cast steps aside: whatever is wrong, pressing does
-- not mend it, and the rest should not wait for it.
local function Unanswered(now)
	local entry = pressed.entry;
	pressed = nil;
	if silent.key ~= entry.key then
		silent.key, silent.count = entry.key, 0;
	end
	silent.count = silent.count + 1;
	if silent.count >= STUBBORN then
		heard = ("%s: pressed %d times to no end, it steps aside"):format(Pressed(entry), STUBBORN);
		StepAside(entry, now);
	end
end

local function Press(entry, now)
	if pressed then
		Unanswered(now);
	end
	pressed = { entry = entry, at = now };
	heard = Pressed(entry) .. ": pressed, no word from the game";
end

-- The game says a spell of yours is being cast (`began`) or was cast.
local function CastSeen(spell, began)
	local entry = pressed and pressed.entry;
	if not entry or Secret(spell) then
		return;
	end
	local ok, name = pcall(GetSpellName, spell);
	if not ok or Secret(name) or name ~= entry.buff.name then
		return;
	end
	pressed = nil;
	if began then
		heard = Pressed(entry) .. ": being cast";
		silent.key, silent.count = nil, 0;
	else
		heard = Pressed(entry) .. ": cast";
		StepAside(entry, GetTime());
	end
end

-- Stops offering a buff on someone the game refused it on, for as long as
-- they stand as they did.
local function HoldBack(entry, now)
	for key, mark in pairs(outdone) do
		if now >= mark.till then
			outdone[key] = nil;
		end
	end
	local guid = Guid(entry.unit);
	if not guid then
		StepAside(entry, now);
		return;
	end
	outdone[entry.buff.name .. ":" .. guid] = {
		state = entry.state,
		till = now + (entry.state == "expiring" and entry.left or OUTDONE_HOLD),
	};
	silent.key, silent.count = nil, 0;
	dirty = true;
end

-- The game put an error on the screen: the kind of error, and its text.
local function ErrorSeen(sort, message)
	local entry = pressed and pressed.entry;
	if not entry or Secret(message) or type(message) ~= "string" then
		return;
	end
	local kind = verdict[message] or (not Secret(sort) and type(sort) == "number" and verdict[sort]) or nil;
	if kind == "own" then
		pressed = nil;
		heard = ("%s: \"%s\", it stays"):format(Pressed(entry), message);
	elseif kind == "unit" then
		pressed = nil;
		heard = ("%s: \"%s\", it steps aside"):format(Pressed(entry), message);
		StepAside(entry, GetTime());
	elseif kind == "outdone" then
		pressed = nil;
		heard = ("%s: \"%s\", it is held back"):format(Pressed(entry), message);
		HoldBack(entry, GetTime());
	else
		-- It may not even be about the cast
		heard = ("%s: \"%s\", which Rebuff does not know"):format(Pressed(entry), message);
	end
end

-- The button ---------------------------------------------------------------

-- The plain look: a square icon on black. It stays only where there is no
-- action button to copy the bar look from (see Style).
local function Skin(frame)
	frame.background = frame:CreateTexture(nil, "BACKGROUND");
	frame.background:SetAllPoints();
	frame.background:SetColorTexture(0, 0, 0, 0.85);

	frame.icon = frame:CreateTexture(nil, "ARTWORK");
	frame.icon:SetPoint("TOPLEFT", 1, -1);
	frame.icon:SetPoint("BOTTOMRIGHT", -1, 1);
	frame.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93);

	frame.plainHighlight = frame:CreateTexture(nil, "HIGHLIGHT");
	frame.plainHighlight:SetAllPoints(frame.icon);
	frame.plainHighlight:SetColorTexture(1, 1, 1, 0.25);
	frame.plainHighlight:SetBlendMode("ADD");
end

-- The bar look is copied at run time from a Blizzard action button, piece by
-- piece, instead of naming the art here: that follows whatever this client's
-- bars look like. `source` is that action button, `scale` our size over its.

local function CopyArt(to, from)
	local atlas = from:GetAtlas();
	if atlas then
		to:SetAtlas(atlas);
	else
		to:SetTexture(from:GetTexture());
		to:SetTexCoord(from:GetTexCoord());
	end
end

-- Size and anchors. What was anchored to the source's icon goes on ours,
-- anything else on the frame.
local function CopyPlacement(to, from, source, frame, scale)
	local width, height = from:GetSize();
	local points = from:GetNumPoints();
	to:ClearAllPoints();
	to:SetSize(width * scale, height * scale);
	for i = 1, points do
		local point, relativeTo, relativePoint, x, y = from:GetPoint(i);
		to:SetPoint(point, relativeTo == source.icon and frame.icon or frame, relativePoint, x * scale, y * scale);
	end
	if points == 0 then
		to:SetAllPoints(frame);
	end
end

-- state: "Normal" (the border), "Pushed" or "Highlight"
local function CopyStateTexture(frame, source, state, scale)
	local from = source["Get" .. state .. "Texture"](source);
	local atlas = from and from:GetAtlas();
	local file = from and from:GetTexture();
	if atlas then
		frame["Set" .. state .. "Atlas"](frame, atlas);
	elseif file then
		frame["Set" .. state .. "Texture"](frame, file);
	else
		return;
	end
	local to = frame["Get" .. state .. "Texture"](frame);
	if not atlas then
		to:SetTexCoord(from:GetTexCoord());
	end
	to:SetBlendMode(from:GetBlendMode());
	CopyPlacement(to, from, source, frame, scale);
end

local function Style(frame, source, scale)
	local icon, mask, slot = source.icon, source.IconMask, source.SlotBackground;
	frame.plainHighlight:Hide();
	if icon then
		CopyPlacement(frame.icon, icon, source, frame, scale);
		frame.icon:SetTexCoord(icon:GetTexCoord());
		-- The background goes one sublevel under the icon, whatever layer that
		-- is: within one sublevel the draw order is not ours to choose.
		local layer, sublevel = icon:GetDrawLayer();
		sublevel = math.max(sublevel or 0, -7);
		frame.icon:SetDrawLayer(layer, sublevel);
		frame.background:SetDrawLayer(layer, sublevel - 1);
	end
	if mask then
		if not frame.mask then
			frame.mask = frame:CreateMaskTexture();
			frame.icon:AddMaskTexture(frame.mask);
		end
		CopyArt(frame.mask, mask);
		CopyPlacement(frame.mask, mask, source, frame, scale);
	end
	if slot then
		CopyArt(frame.background, slot);
		CopyPlacement(frame.background, slot, source, frame, scale);
	end
	CopyStateTexture(frame, source, "Normal", scale);
	CopyStateTexture(frame, source, "Pushed", scale);
	CopyStateTexture(frame, source, "Highlight", scale);
end

local styleFailed = false;

-- Gives a frame of ours, `size` wide, the look of the stock action buttons,
-- unless it already has it. A failure is reported once and leaves the frame
-- usable, if not pretty.
local function StyleAsSlot(frame, size)
	local source = _G.MultiBarBottomLeftButton1 or _G.ActionButton1;
	if not source then
		return;
	end
	local border = source:GetNormalTexture();
	-- The border art, which the client can swap after login
	local look = border and (border:GetAtlas() or border:GetTexture());
	local scale = size / source:GetWidth();
	if frame.styleSource == source and frame.styleScale == scale and frame.styleLook == look then
		return;
	end
	frame.styleSource, frame.styleScale, frame.styleLook = source, scale, look;
	local ok, problem = pcall(Style, frame, source, scale);
	if not ok and not styleFailed then
		styleFailed = true;
		Print("could not copy the action bar look: " .. tostring(problem));
	end
end

local function ShowButtonTooltip(self)
	local action = self.action;
	GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
	if action then
		GameTooltip:AddLine(action.buff.name);
		if action.state == "missing" then
			GameTooltip:AddLine("Missing on " .. UnitLabel(action.unit) .. ".", 1, 1, 1);
		else
			GameTooltip:AddLine(("Runs out on %s in %s."):format(UnitLabel(action.unit), Clock(action.left)), 1, 1, 1);
		end
		if action.far then
			GameTooltip:AddLine("Out of range.", 1, 0.3, 0.3);
		elseif db.key then
			GameTooltip:AddLine(KeyText(db.key) .. " or a click casts it.", 1, 1, 1);
		else
			GameTooltip:AddLine("A click casts it.", 1, 1, 1);
		end
		GameTooltip:AddLine("Alt-drag to move. Right-click for options.", 0.5, 0.5, 0.5);
	else
		GameTooltip:AddLine("Rebuff");
		GameTooltip:AddLine("The next buff to cast shows here.", 1, 1, 1);
		GameTooltip:AddLine("Drag to move.", 0.5, 0.5, 0.5);
	end
	GameTooltip:Show();
end

local function PlaceButton()
	button:ClearAllPoints();
	button:SetPoint(db.point, UIParent, db.relativePoint, db.x, db.y);
end

local function CreateButton()
	local frame = CreateFrame("Button", "RebuffButton", UIParent, "SecureActionButtonTemplate,SecureHandlerStateTemplate");
	frame:Hide();
	frame:SetFrameStrata("MEDIUM");
	frame:SetClampedToScreen(true);
	frame:SetMovable(true);
	frame:RegisterForDrag("LeftButton");
	-- Both edges: which one casts is the game's choice, by the next attribute
	frame:RegisterForClicks("AnyDown", "AnyUp");
	frame:SetAttribute("useOnKeyDown", true);
	-- The unit named is the unit cast on, whatever the self-cast key or the
	-- mouse is over
	frame:SetAttribute("checkselfcast", false);
	frame:SetAttribute("checkfocuscast", false);
	frame:SetAttribute("checkmouseovercast", false);

	Skin(frame);
	frame.time = frame:CreateFontString(nil, "OVERLAY", "NumberFontNormal");
	frame.time:SetPoint("BOTTOMRIGHT", -3, 3);
	frame.hotkey = frame:CreateFontString(nil, "OVERLAY", "NumberFontNormalSmallGray");
	frame.hotkey:SetPoint("TOPRIGHT", -3, -4);
	frame.who = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall");
	frame.who:SetPoint("TOP", frame, "BOTTOM", 0, -3);

	frame:SetScript("OnDragStart", function(self)
		-- The stand-in shown while the options are open casts nothing, so it
		-- needs no Alt to tell a drag from a press
		if (self.placeholder or IsAltKeyDown()) and not InCombatLockdown() then
			self:StartMoving();
		end
	end);
	frame:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing();
		if not InCombatLockdown() then
			db.point, _, db.relativePoint, db.x, db.y = self:GetPoint();
			PlaceButton();
		end
	end);
	frame:SetScript("OnEnter", ShowButtonTooltip);
	frame:SetScript("OnLeave", GameTooltip_Hide);
	-- Before the click, not after: the game may say what it thinks of the cast
	-- while the click is still being handled
	frame:SetScript("PreClick", function(self, mouseButton)
		-- A press arrives as two clicks, down and up: count it once
		local action, now = current, GetTime();
		if mouseButton ~= "RightButton" and action and not action.far and now - lastPress > PRESS_GAP then
			lastPress = now;
			Press(action, now);
		end
	end);
	frame:SetScript("PostClick", function(self, mouseButton, down)
		if mouseButton == "RightButton" and not down and ns.ToggleWindow then
			ns.ToggleWindow();
		end
	end);
	frame:HookScript("OnAttributeChanged", function(_, name, value)
		if name ~= "state-safety" then
			return;
		end
		if value == "blocked" then
			-- The game has hidden the button and cleared the key
			bound, current, wasCastable = nil, nil, false;
		end
		dirty = true;
	end);

	frame:SetAttribute("_onstate-safety", SAFETY);
	RegisterStateDriver(frame, "safety", SAFETY_STATES);
	button = frame;
	PlaceButton();
end

local function SetAttribute(name, value)
	if button:GetAttribute(name) ~= value then
		button:SetAttribute(name, value);
	end
end

-- Gives the button the key, or with nil takes it away again. The key is held
-- only while there is something to cast: the rest of the time it does what
-- it always did.
local function Bind(key)
	if bound == key then
		return;
	end
	ClearOverrideBindings(button);
	bound = nil;
	if key then
		local ok, problem = pcall(SetOverrideBindingClick, button, true, key, "RebuffButton", "LeftButton");
		if ok then
			bound = key;
		elseif not bindFailed then
			bindFailed = true;
			Print(("could not take the key %s: %s"):format(key, tostring(problem)));
		end
	end
end

-- Brings the button in line with the cast to offer. Not in combat.
local function Present(action, why)
	local castable = action ~= nil and not action.far;
	local placeholder = action == nil and ns.WindowShown ~= nil and ns.WindowShown();
	if castable then
		-- By name: the highest rank known
		SetAttribute("spell", action.buff.name);
		SetAttribute("unit", action.unit);
		-- With the wildcard the press also counts with Shift, Ctrl or Alt
		-- held, which a key such as SHIFT-Q always has
		SetAttribute("*type1", "spell");
	else
		SetAttribute("*type1", nil);
		SetAttribute("spell", nil);
		SetAttribute("unit", nil);
	end
	Bind(castable and db.key or nil);

	button.action, button.placeholder = action, placeholder;
	if action or placeholder then
		local icon = action and (GetSpellTexture(action.buff.id) or GetSpellTexture(action.buff.name));
		button:SetSize(db.size, db.size);
		StyleAsSlot(button, db.size);
		button.icon:SetTexture(placeholder and PORTRAIT or icon or QUESTION_MARK);
		button.icon:SetDesaturated(not castable);
		button.time:SetText(action and action.left and Clock(action.left) or "");
		button.hotkey:SetText(castable and bound and ShortKey(bound) or "");
		if placeholder then
			button.who:SetText("Rebuff");
		else
			button.who:SetText(action.unit ~= "player" and UnitLabel(action.unit) or "");
		end
		if castable then
			button.who:SetTextColor(1, 1, 1);
		else
			button.who:SetTextColor(0.6, 0.6, 0.6);
		end
		button:Show();
	else
		button:Hide();
	end

	if castable and not wasCastable and db.sound and GetTime() - lastSound >= SOUND_GAP then
		PlaySound(SOUNDKIT and SOUNDKIT.ALARM_CLOCK_WARNING_3 or ALARM);
		lastSound = GetTime();
	end
	wasCastable = castable;
	current, reason = action, why;
end

-- Looks at the buffs and updates the button. In combat it only notes that
-- nothing can be told.
Refresh = function()
	dirty, sinceLook = false, 0;
	if not db then
		return;
	end
	if InCombatLockdown() then
		current, reason, wasCastable = nil, "in combat", false;
	else
		if not button and not buttonFailed then
			local ok, problem = pcall(CreateButton);
			if not ok then
				buttonFailed, button = true, nil;
				Print("could not make the cast button: " .. tostring(problem));
			end
		end
		if button then
			local ok, problem = pcall(Present, Look());
			if not ok then
				current, reason = nil, "the button could not be updated: " .. tostring(problem);
				if not presentFailed then
					presentFailed = true;
					Print(reason);
				end
			end
		else
			current, reason = nil, "the cast button could not be made";
		end
	end
	if ns.UpdateWindow then
		ns.UpdateWindow();
	end
end

-- Saved data and events ----------------------------------------------------

local function Load()
	local fresh = RebuffDB == nil;
	RebuffDB = RebuffDB or {};
	db = RebuffDB;
	db.buffs = db.buffs or {};
	-- A key that was cleared is kept as false, so that it stays cleared
	if db.key == nil then
		db.key = DEFAULT_KEY;
	end
	if db.sound == nil then
		db.sound = true;
	end
	db.target = db.target or false;
	db.warn = db.warn or DEFAULT_WARN;
	db.size = db.size or DEFAULT_SIZE;
	if not (db.point and db.relativePoint and db.x and db.y) then
		db.point, db.relativePoint, db.x, db.y = "CENTER", "CENTER", 0, -120;
	end

	for _, pair in ipairs(PAIRS) do
		local single, group = GetSpellName(pair[1]), GetSpellName(pair[2]);
		if single and group then
			partner[single], partner[group] = group, single;
		end
	end

	LearnErrors();

	if fresh then
		Print("type /rebuff and drop the buffs you want kept up onto the window.");
	end
	Refresh();
end

local WATCHED = { "^player$", "^party%d+$", "^raid%d+$" };

local EVENTS = {
	"UNIT_AURA", "GROUP_ROSTER_UPDATE", "PLAYER_ENTERING_WORLD", "PLAYER_REGEN_DISABLED",
	"PLAYER_REGEN_ENABLED", "PLAYER_DEAD", "PLAYER_ALIVE", "PLAYER_UNGHOST",
	"PLAYER_MOUNT_DISPLAY_CHANGED", "SPELLS_CHANGED", "UNIT_CONNECTION", "PLAYER_TARGET_CHANGED",
	"UNIT_SPELLCAST_START", "UNIT_SPELLCAST_SUCCEEDED", "UI_ERROR_MESSAGE", "CHARACTER_POINTS_CHANGED",
	"PLAYER_ROLES_ASSIGNED", "ROLE_CHANGED_INFORM",
};

local events = CreateFrame("Frame");
events:RegisterEvent("PLAYER_LOGIN");
events:SetScript("OnEvent", function(self, event, unit, second, third)
	if event == "PLAYER_LOGIN" then
		Load();
		for _, name in ipairs(EVENTS) do
			-- One this client does not have is no reason to lose the rest
			pcall(self.RegisterEvent, self, name);
		end
	elseif event == "UNIT_AURA" then
		if not Secret(unit) and type(unit) == "string" then
			for _, pattern in ipairs(WATCHED) do
				if unit:find(pattern) then
					dirty = true;
				end
			end
		end
	elseif event == "PLAYER_REGEN_DISABLED" or event == "PLAYER_REGEN_ENABLED" then
		Refresh();
	elseif event == "PLAYER_TARGET_CHANGED" then
		-- What was pressed on the last target says nothing about this one
		for key in pairs(tried) do
			if key:find(":target$") then
				tried[key] = nil;
			end
		end
		if pressed and pressed.entry.unit == "target" then
			pressed = nil;
		end
		if silent.key and silent.key:find(":target$") then
			silent.key, silent.count = nil, 0;
		end
		dirty = true;
	elseif event == "UNIT_SPELLCAST_START" or event == "UNIT_SPELLCAST_SUCCEEDED" then
		-- unit, cast, spell id
		if not Secret(unit) and unit == "player" then
			CastSeen(third, event == "UNIT_SPELLCAST_START");
		end
	elseif event == "UI_ERROR_MESSAGE" then
		-- kind of error, text
		ErrorSeen(unit, second);
	elseif event == "CHARACTER_POINTS_CHANGED" then
		-- A talent may have changed what your buffs give: learn it again
		power = {};
		dirty = true;
	else
		dirty = true;
	end
end);
events:SetScript("OnUpdate", function(_, elapsed)
	if pressed and GetTime() - pressed.at > OUTCOME then
		Unanswered(GetTime());
	end
	sinceLook = sinceLook + elapsed;
	if db and ((dirty and sinceLook >= SETTLE) or sinceLook >= TICK) then
		Refresh();
	end
end);

-- Settings -----------------------------------------------------------------
-- The changes the slash command and the options window make. They are plain
-- saved data, so they are taken in combat too; the button follows after it.

local function FindBuff(name)
	for index, buff in ipairs(db.buffs) do
		if buff.name == name then
			return buff, index;
		end
	end
end

local function IndexOf(wanted)
	for index, buff in ipairs(db.buffs) do
		if buff == wanted then
			return index;
		end
	end
end

-- Whether a spell is cast on others. A guess to start from; the options
-- window has the choice.
local function GuessWho(id, name)
	local ok, helpful = false, nil;
	if C_Spell and C_Spell.IsSpellHelpful then
		ok, helpful = pcall(C_Spell.IsSpellHelpful, id);
	elseif IsHelpfulSpell then
		ok, helpful = pcall(IsHelpfulSpell, name);
	end
	return ok and not Secret(helpful) and helpful and "party" or "self";
end

-- Starts watching the spell on the cursor, before the buff at `position` or
-- at the end. Returns the buff: the new one, or the one it already was. A
-- spell cast on others can be watched twice, such as Thorns on you and on the
-- party's tank: the second goes on whom the first does not.
function ns.AddFromCursor(position)
	local kind, _, _, spellID = GetCursorInfo();
	if kind ~= "spell" or not spellID then
		if kind then
			Print("only spells from your spellbook can be watched.");
		end
		return;
	end
	local name = GetSpellName(spellID);
	if not name then
		return;
	end
	local who = GuessWho(spellID, name);
	local buff = FindBuff(name);
	if buff and who == "party" then
		who = buff.who == "party" and "self" or "party";
		buff = nil;
	end
	if not buff then
		if #db.buffs >= MAX_BUFFS then
			Print(("that is the most buffs Rebuff watches (%d)."):format(MAX_BUFFS));
			return;
		end
		buff = { id = spellID, name = name, who = who };
		table.insert(db.buffs, math.min(position or #db.buffs + 1, #db.buffs + 1), buff);
	end
	ClearCursor();
	Refresh();
	return buff;
end

function ns.Remove(buff)
	local index = IndexOf(buff);
	if index then
		table.remove(db.buffs, index);
		Refresh();
		return true;
	end
end

function ns.SetWho(buff, who)
	if who == "self" or who == "party" then
		buff.who = who;
		Refresh();
		return true;
	end
end

function ns.ClassAllowed(buff, class)
	return not buff.classes or buff.classes[class] == true;
end

function ns.RoleAllowed(buff, role)
	return not buff.roles or buff.roles[role] == true;
end

-- A click on a class or a role in the options. With the buff on everyone it
-- picks that one alone; after that it adds it or leaves it out. Leaving out
-- the last one, or picking them all, puts the buff back on everyone.
local function Toggle(buff, field, all, value)
	local chosen, count = {}, 0;
	for _, token in ipairs(all) do
		local on = token == value;
		if buff[field] then
			on = (buff[field][token] == true) ~= on;
		end
		if on then
			chosen[token] = true;
			count = count + 1;
		end
	end
	buff[field] = count > 0 and count < #all and chosen or nil;
	Refresh();
end

function ns.ToggleClass(buff, class)
	Toggle(buff, "classes", CLASSES, class);
end

function ns.ToggleRole(buff, role)
	Toggle(buff, "roles", ROLES, role);
end

local function ClassName(class)
	return LOCALIZED_CLASS_NAMES_MALE and LOCALIZED_CLASS_NAMES_MALE[class]
		or class:sub(1, 1) .. strlower(class:sub(2));
end

-- "party", or "party, only Paladin and Priest", or "party, only Druid, only Tank"
local function WhoText(buff)
	if buff.who ~= "party" then
		return "self";
	end
	local text = "party";
	for _, limit in ipairs({ { buff.classes, CLASSES, ClassName }, { buff.roles, ROLES, function(role) return ROLE_NAMES[role]; end } }) do
		local chosen, all, Name = limit[1], limit[2], limit[3];
		if chosen then
			local names = {};
			for _, token in ipairs(all) do
				if chosen[token] then
					names[#names + 1] = Name(token);
				end
			end
			text = text .. ", only " .. table.concat(names, " and ");
		end
	end
	return text;
end

function ns.SetWarn(seconds)
	db.warn = math.min(math.max(seconds, 0), 600);
	Refresh();
end

-- A key as the bindings name it, such as MOUSEWHEELDOWN or SHIFT-Q; nil for none.
function ns.SetKey(key)
	db.key = key and key ~= "" and strupper(key) or false;
	bindFailed = false;
	Refresh();
end

function ns.SetSound(on)
	db.sound = on and true or false;
end

-- Whether party buffs are also offered to a player you target.
function ns.SetTarget(on)
	db.target = on and true or false;
	Refresh();
end

local function SetSize(size)
	db.size = math.min(math.max(size, 20), 80);
	Refresh();
end

local function ResetPosition()
	if InCombatLockdown() then
		Print("the button cannot be moved in combat.");
		return;
	end
	db.point, db.relativePoint, db.x, db.y = "CENTER", "CENTER", 0, -120;
	if button then
		PlaceButton();
	end
end

-- For the options window: where one buff stands, in a few words.
function ns.Status(buff)
	if InCombatLockdown() then
		return "In combat";
	elseif not Known(buff) then
		return "Not learned";
	end
	local ok, due, unread, read, held = pcall(Survey, buff, NewScan());
	if not ok then
		return "Cannot be checked";
	elseif #due == 0 then
		if read == 0 then
			return unread > 0 and "Cannot be read" or "No one to keep it on";
		end
		return held > 0 and "A stronger one is up" or "Up";
	end
	local first = due[1];
	local text = first.state == "missing" and "Missing" or Clock(first.left) .. " left";
	if first.unit ~= "player" then
		text = text .. " on " .. UnitLabel(first.unit);
	end
	if #due > 1 then
		text = ("%s +%d"):format(text, #due - 1);
	end
	return text;
end

-- What Rebuff sees and does right now, for when it does not do what it should.
local function PrintStatus()
	Print("status");
	print(("  now: %s"):format(reason or "nothing"));
	print(("  last press: %s"):format(heard));
	print(("  errors known on this client: %d of your own, %d about whom it is for; \"a more powerful spell\" is %s"):format(
		verdicts.own, verdicts.unit, verdicts.outdone > 0 and "known" or "NOT known"));
	print(("  hotkey: %s, %s"):format(KeyText(db.key or nil),
		bound and "held by Rebuff now" or "not held now, it does what it always does"));
	if button then
		print(("  button: %s, casts %s on %s"):format(button:IsShown() and "shown" or "hidden",
			tostring(button:GetAttribute("spell")), tostring(button:GetAttribute("unit"))));
	end
	if InCombatLockdown() then
		return;
	end
	local scan = NewScan();
	for _, buff in ipairs(db.buffs) do
		local line;
		if not Known(buff) then
			line = "not learned";
		else
			local ok, due, unread, read = pcall(Survey, buff, scan);
			if not ok then
				line = "check failed: " .. tostring(due);
			else
				local parts = {};
				for _, entry in ipairs(due) do
					parts[#parts + 1] = ("%s on %s%s"):format(
						entry.state == "missing" and "missing" or Clock(entry.left) .. " left",
						UnitLabel(entry.unit), entry.far and " (out of range)" or "");
				end
				line = #parts > 0 and table.concat(parts, ", ") or "up";
				line = ("%s; %d read, %d unreadable"):format(line, read, unread);
				if power[buff.name] then
					line = ("%s; yours gives %s"):format(line, power[buff.name]);
				end
			end
		end
		print(("  %s (%s): %s"):format(buff.name, WhoText(buff), line));
	end
	if not db.target then
		print("  target: not looked at, the option is off");
	elseif #scan.target == 0 then
		print("  target: none, or not a player outside your party who can be buffed");
	else
		local parts = {};
		for _, buff in ipairs(db.buffs) do
			local ok, due = pcall(Survey, buff, scan, scan.target);
			if buff.who == "party" and ok then
				for _, entry in ipairs(due) do
					parts[#parts + 1] = entry.buff.name .. (entry.far and " (out of range)" or "");
				end
			end
		end
		print(("  target %s: %s"):format(UnitLabel("target"), #parts > 0 and "due " .. table.concat(parts, ", ") or "nothing due"));
	end
	local roles = false;
	for _, buff in ipairs(db.buffs) do
		roles = roles or (buff.who == "party" and buff.roles ~= nil);
	end
	if roles then
		local parts = {};
		for _, unit in ipairs(scan.units) do
			local role = Role(unit);
			parts[#parts + 1] = ("%s %s"):format(UnitLabel(unit), role and ROLE_NAMES[role] or "none");
		end
		print("  roles: " .. table.concat(parts, ", "));
	end
	for key, why in pairs(scan.held) do
		local name, unit = key:match("^(.*):([^:]+)$");
		print(("  held back: %s on %s, %s"):format(name, UnitLabel(unit), why));
	end
end

local function PrintHelp()
	Print("/rebuff opens the options. As commands:");
	print("  /rebuff status - what Rebuff sees right now");
	print("  /rebuff key <key> - the hotkey, such as MOUSEWHEELDOWN or SHIFT-Q; none for no key. Now " .. KeyText(db.key or nil));
	print("  /rebuff warn <seconds> - how long before a buff runs out it shows; 0 for only once it is gone. Now " .. db.warn);
	print("  /rebuff sound on|off - a sound when a buff comes due, now " .. (db.sound and "on" or "off"));
	print("  /rebuff target on|off - also offer party buffs to a player you target, now " .. (db.target and "on" or "off"));
	print("  /rebuff size <20-80> - size of the button, now " .. db.size);
	print("  /rebuff reset - put the button back in the middle of the screen");
end

SLASH_REBUFF1 = "/rebuff";
SLASH_REBUFF2 = "/rb";
SlashCmdList.REBUFF = function(message)
	local command, argument = strlower(message or ""):match("^%s*(%S*)%s*(.-)%s*$");
	local number = tonumber(argument);
	if command == "" and ns.ToggleWindow then
		ns.ToggleWindow();
	elseif command == "status" then
		PrintStatus();
	elseif command == "key" and argument ~= "" then
		ns.SetKey(argument ~= "none" and argument or nil);
		Print("the hotkey is now " .. KeyText(db.key or nil) .. ".");
	elseif command == "warn" and number then
		ns.SetWarn(number);
	elseif command == "sound" and (argument == "on" or argument == "off") then
		ns.SetSound(argument == "on");
	elseif command == "target" and (argument == "on" or argument == "off") then
		ns.SetTarget(argument == "on");
	elseif command == "size" and number then
		SetSize(number);
	elseif command == "reset" then
		ResetPosition();
	else
		PrintHelp();
	end
end

-- For the options window
ns.MAX_BUFFS = MAX_BUFFS;
ns.CLASSES = CLASSES;
ns.ROLES = ROLES;
ns.ROLE_NAMES = ROLE_NAMES;
ns.ClassName = ClassName;
ns.WhoText = WhoText;
ns.PORTRAIT = PORTRAIT;
ns.QUESTION_MARK = QUESTION_MARK;
ns.Print = Print;
ns.PrintHelp = PrintHelp;
ns.Skin = Skin;
ns.StyleAsSlot = StyleAsSlot;
ns.KeyText = KeyText;
ns.Refresh = function()
	Refresh();
end

function ns.Buffs()
	return db.buffs;
end

function ns.Settings()
	return db;
end

function ns.BuffIcon(buff)
	return GetSpellTexture(buff.id) or GetSpellTexture(buff.name) or QUESTION_MARK;
end
