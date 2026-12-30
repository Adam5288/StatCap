--[[ StatCap.lua
     Engine + UI. Reads level/class/spec + combat ratings + talent hit LIVE and
     shows stat priority (with your current values) + cap coach in a movable window.
     Slash: /statcap or /stc   (reset = reset position; /statcoach still answers)
]]--

local ADDON, ns = ...
local D = ns.Data

------------------------------------------------------------------------
-- Combat rating constants (use the client's own globals, with fallback id)
------------------------------------------------------------------------
local CR_HIT_MELEE  = _G.CR_HIT_MELEE  or 6
local CR_HIT_RANGED = _G.CR_HIT_RANGED or 7
local CR_HIT_SPELL  = _G.CR_HIT_SPELL  or 8
local CR_EXPERTISE  = _G.CR_EXPERTISE  or 24
local CR_VERSATILITY = _G.CR_VERSATILITY_DAMAGE_DONE or 29

-- World of Warcraft: Forever is a Vanilla ruleset on the retail engine: level 60, weapon
-- skill and defense, no Mastery or Versatility. Its interface number (16xxx) says so.
-- It reported itself as Mainline (WOW_PROJECT_ID 1) until the beta build of 2 October
-- 2026 (1.60.1.70170) gave it a project id of its own, WOW_PROJECT_CAMELOT = 18, read
-- off the client with CoachProbe - and this panel turned into the Era one, which cannot
-- read weapon skill or talents on that engine. So the id alone is never trusted.
local FOREVER = ((select(4, GetBuildInfo()) or 0) >= 16000 and (select(4, GetBuildInfo()) or 0) < 20000)
  or (WOW_PROJECT_CAMELOT ~= nil and WOW_PROJECT_ID == WOW_PROJECT_CAMELOT)

-- Flavor: retail (Mainline) vs Classic. Retail has NO hit/expertise/defense caps;
-- it uses Crit/Haste/Mastery/Versatility (diminishing returns) + item level. The whole
-- Classic engine below stays untouched; retail routes to RefreshRetail() instead.
-- Forever counts as retail here: the same engine, namespaces and events, and the
-- FOREVER checks below take it off the retail path where the rules differ.
local RETAIL = (WOW_PROJECT_ID ~= nil and WOW_PROJECT_MAINLINE ~= nil
                and WOW_PROJECT_ID == WOW_PROJECT_MAINLINE) or FOREVER

-- Mists of Pandaria Classic (5.5.x) has a project id of its own, so RETAIL is false
-- there - but it is not TBC either: specializations like retail, hit and expertise
-- caps like TBC. The interface number is what tells it apart from the TBC client.
local MISTS = not RETAIL and (select(4, GetBuildInfo()) or 0) >= 50000
                         and (select(4, GetBuildInfo()) or 0) < 60000

-- Classic Era (1.15.x, also Season of Discovery and Hardcore) is neither of those:
-- Vanilla rules on the classic client - level 60, weapon skill, no ratings. A field,
-- not a local: this file sits at Lua's 200-local limit for one chunk.
ns.ERA = not RETAIL and (select(4, GetBuildInfo()) or 0) < 20000

-- One package serves every client, so every data file is loaded everywhere. Only this client's
-- own tables stay: the others cost memory, and code below asks "is there a table for this?".
-- Forever reads the Era lists too, and the retail ones.
if D then
  if not RETAIL then D.retail = nil end
  if not MISTS then D.mists = nil end
  if not (FOREVER or ns.ERA) then D.era = nil end
  if not FOREVER then D.forever = nil end
end

-- The item and spec functions live in namespaces now. The old globals are already
-- gone on the newest Mainline-family client, while C_Item and C_SpecializationInfo
-- exist on every client this file runs on. Namespace first, global as the fallback.
local GetItemInfo              = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local GetItemInfoInstant       = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
local GetItemIcon              = (C_Item and C_Item.GetItemIconByID) or GetItemIcon
local GetDetailedItemLevelInfo = (C_Item and C_Item.GetDetailedItemLevelInfo) or GetDetailedItemLevelInfo
local GetSpecialization        = (C_SpecializationInfo and C_SpecializationInfo.GetSpecialization) or GetSpecialization
local GetSpecializationInfo    = (C_SpecializationInfo and C_SpecializationInfo.GetSpecializationInfo) or GetSpecializationInfo

local function num(v) return v or 0 end
local function fmt(v) return string.format("%.1f", v or 0) end
local ceil = math.ceil

-- Call an API safely: returns nil if the function is missing or errors
local function safe(fn, ...)
  if type(fn) ~= "function" then return nil end
  return ns.okTail(pcall(fn, ...))
end
-- (the first four results; through a helper and not a table, because safe runs hundreds of
-- times for one tooltip and every table is garbage for the collector)
ns.okTail = function(ok, a, b, c, d)
  if ok then return a, b, c, d end
  return nil
end

-- What an item's own lines and numbers say stays the same for as long as its link does (the
-- link carries the enchant, the gems and the suffix), so an item is read once and remembered.
-- Without this the character's whole gear was read again for every tooltip and every bag slot:
-- about 35 tooltip scans per tooltip on TBC and 169 stat reads on Mists (measured in the stand-in
-- game, 24 Dec 2026). Only a reading that found something is kept - an item the client has not
-- loaded yet reads empty and is asked again. ns.Forget empties the store when what a tooltip
-- says can change with the reader (a new level, a talent, a new world) and when it grows large.
--
-- A reading can be whole and still not final: a link from chat right after login has its gem
-- lines a moment later than the item. So a reading is kept for good only once two readings a
-- moment apart (ns.SEEN_SOON) agree, by their print (how many things were read and what they
-- add up to); until then it is used for that moment only and read again. A tooltip that still
-- says the game is fetching the item is not a reading (ns.scanBusy).
ns.seen = { stats = {}, dps = {}, mists = {}, item = {}, fx = {} }
ns.seenWait = {}     -- [store] = { [link] = { v = reading, print = n, at = time } }
ns.seenN = 0
ns.SEEN_SOON = 1.5
ns.Forget = function()
  for _, t in pairs(ns.seen) do wipe(t) end
  ns.seenWait = {}
  ns.seenN = 0
  if ns.bagR then wipe(ns.bagR) end
  -- what an item's lines said to the readers goes too: the marks for an effect line nobody read
  -- (ns.DownSilent reads the item again when its mark is gone), a weapon's speed and proc, and
  -- what an item gives for a while
  if ns.fxUnread then wipe(ns.fxUnread) end
  if ns.wxSeen then wipe(ns.wxSeen) end
  if ns.whileSeen then wipe(ns.whileSeen) end
end
ns.printOf = function(t)
  local n = 0
  for _, v in pairs(t) do
    n = n + 1
    if type(v) == "number" and not (issecretvalue and issecretvalue(v)) then n = n + v end
  end
  return n
end
-- the remembered reading, or nil when the item is to be read (again)
ns.Recall = function(t, link)
  local v = t[link]
  if v ~= nil then return v end
  local w = ns.seenWait[t] and ns.seenWait[t][link]
  if w and ((type(GetTime) == "function" and GetTime() or 0) - w.at) < ns.SEEN_SOON then return w.v end
  return nil
end
ns.Remember = function(t, link, v, print)
  local wait = ns.seenWait[t]
  if not wait then wait = {}; ns.seenWait[t] = wait end
  local w, now = wait[link], type(GetTime) == "function" and GetTime() or 0
  if w and w.print == print then
    if now - w.at >= ns.SEEN_SOON then         -- the same twice, a moment apart: what the item says
      wait[link] = nil
      if ns.seenN >= 3000 then ns.Forget() end
      ns.seenN = ns.seenN + 1
      t[link] = v
    end
  else
    wait[link] = { v = v, print = print, at = now }
  end
  return v
end
-- A fault in our own code must not flood the player's error window: the hook under the tooltip
-- runs for every item the mouse passes, and a badge for every bag slot. The call is protected;
-- the first fault of each kind goes to the game's error handler (the error window and BugSack
-- show it once, with file and line), the rest are counted. /stc dump lists the counts.
-- Each different fault text is reported once (five texts per kind at the most), with the stack
-- of the place it happened - taken while that stack still stands, which is why the call goes
-- through xpcall and a fixed thunk (Lua 5.1's xpcall passes no arguments on; the arguments wait
-- in four fields and are read at once, so a guarded call inside a guarded call is safe).
-- ns.faulted tells the caller that the nil it got is a fault and not an answer.
ns.faults = {}
ns.faultSaid = {}
ns.guardErr = function(msg)
  ns.guardStack = (type(debugstack) == "function" and debugstack(2, 12, 0))
    or (type(debug) == "table" and debug.traceback and debug.traceback("", 2)) or ""
  return msg
end
ns.guardCall = function() return ns.gF(ns.gA, ns.gB, ns.gC, ns.gD) end
ns.guardTail = function(what, ok, a, b, c)
  if ok then return a, b, c end
  ns.faulted = true
  ns.faults[what] = (ns.faults[what] or 0) + 1
  local text = tostring(a)
  local said = ns.faultSaid[what]
  if not said then said = { n = 0 }; ns.faultSaid[what] = said end
  if not said[text] and said.n < 5 then
    said[text], said.n = true, said.n + 1
    ns.faults[what .. " said"] = text
    local h = type(geterrorhandler) == "function" and geterrorhandler()
    if type(h) == "function" then h("StatCap (" .. what .. "): " .. text .. "\n" .. tostring(ns.guardStack or "")) end
  end
  return nil
end
ns.Guard = function(what, fn, a, b, c, d)
  ns.faulted = false
  ns.gF, ns.gA, ns.gB, ns.gC, ns.gD = fn, a, b, c, d
  return ns.guardTail(what, xpcall(ns.guardCall, ns.guardErr))
end
-- "Not an upgrade" is a verdict, and it is only given on an item the engine could judge whole:
-- an item whose worth is a proc or a Use effect that no reader counts would get a confident grey
-- loss against a piece with plain stats. An effect line opens with Equip:, Use: or Chance on hit:
-- (the client's own words for them too). The readers that go by the tooltip's lines (TBC, Forever,
-- Classic Era) note per item whether such a line gave them nothing (ns.fxUnread); Mists and retail
-- read the game's stat table instead and cannot tell, so there an item with any effect line gets
-- no grey line (ns.fxAny). Upgrades are said as before.
ns.fxUnread = {}
ns.fxLine = function(low)
  if low:sub(1, 6) == "equip:" or low:sub(1, 4) == "use:" or low:sub(1, 14) == "chance on hit:" then return true end
  if not ns.fxWords then
    ns.fxWords = {}
    for _, g in ipairs({ "ITEM_SPELL_TRIGGER_ONEQUIP", "ITEM_SPELL_TRIGGER_ONUSE", "ITEM_SPELL_TRIGGER_ONPROC" }) do
      local w = rawget(_G, g)
      if type(w) == "string" and w ~= "" then ns.fxWords[#ns.fxWords + 1] = ns.lower(w) end
    end
  end
  for _, w in ipairs(ns.fxWords) do
    if low:sub(1, #w) == w then return true end
  end
  return false
end
ns.fxSum = function(t)
  local n = 0
  for _, v in pairs(t) do n = n + 1 + (type(v) == "number" and v or 0) end
  return n
end
-- a weapon's chance-on-hit line is read apart from its stats (ns.weaponExtras)
ns.fxProcRead = function(low)
  if not ns.fvProcDamage then return false end
  local w = rawget(_G, "ITEM_SPELL_TRIGGER_ONPROC")
  w = type(w) == "string" and w ~= "" and ns.lower(w) or nil
  local hit = low:match("^chance on hit:(.*)") or (w and low:sub(1, #w) == w and low:sub(#w + 1)) or nil
  if not hit then return false end
  -- damage read by the English reader is read; damage the language's word list gave counts in
  -- the number but leaves the line unread (ns.fvProcLoc)
  if (ns.fvProcDamage(hit) or 0) > 0 and not ns.fvProcLoc then return true end
  local buff, extra = ns.fvProcBuff(hit)
  return (type(buff) == "table" and next(buff) ~= nil) or (extra ~= nil and extra ~= false)
end
-- The game's own stat table for an item (GetItemStats), read once per link.
ns.itemStats = function(link)
  local t = ns.Recall(ns.seen.item, link)
  if t then return t end
  t = safe((C_Item and C_Item.GetItemStats) or GetItemStats, link)
  if type(t) == "table" and next(t) ~= nil then ns.Remember(ns.seen.item, link, t, ns.printOf(t)) end
  return t
end

-- string.lower only knows A-Z. Tooltip words and the game's own wordings meet in lower
-- case, so capitals outside ASCII must fold too: Latin-1 (deDE/frFR/esES/ptBR/itIT,
-- "É" -> "é") and Cyrillic (ruRU, "Р" -> "р", "Ё" -> "ё"). Korean and Chinese have no case.
-- (a field, not a local: this file sits at Lua's 200-local limit for one chunk)
ns.lower = function(s)
  s = s:lower()
  if not s:find("[\195\208]") then return s end
  return (s:gsub("\195([\128-\158])", function(c)
    local b = c:byte()
    if b == 151 then return nil end                       -- U+00D7 multiplication sign
    return "\195" .. string.char(b + 32)
  end):gsub("\208([\128-\175])", function(c)
    local b = c:byte()
    if b <= 143 then return "\209" .. string.char(b + 16)  -- U+0400-040F (Ё ...) -> U+0450-045F
    elseif b <= 159 then return "\208" .. string.char(b + 32)  -- А-П -> а-п
    else return "\209" .. string.char(b - 32) end          -- Р-Я -> р-я
  end))
end

-- Dual spec: the talent group in use (1 or 2). Every talent question names it, as Blizzard's own
-- talent windows do - asked without it, the answer can be the other spec's talents. Nil on a
-- client without groups, where the calls take their own default.
ns.TalentGroup = function()
  local g = safe((C_SpecializationInfo and C_SpecializationInfo.GetActiveSpecGroup) or GetActiveTalentGroup)
  return type(g) == "number" and not (issecretvalue and issecretvalue(g)) and g >= 1 and g or nil
end

-- Which spec you play on the clients with three talent trees (TBC, Classic Era, Forever), where
-- the game itself has no answer. pts = the points in each tree, tabSpec = the trees' specs.
--   * The tree with the most points. Where two trees stand within two points of each other the
--     hands decide (two weapons: Fury, a two-hander: Arms, a dagger: Assassination ...), and on
--     a dead heat the spec you had stays.
--   * How you fight comes before the points for a tank: a warrior with a shield who takes
--     Defensive Stance is Protection until the shield comes off or the talents change, a paladin is while the shield
--     and Righteous Fury are both on.
--   * A feral druid is the form last fought in, also back in caster or travel form.
-- In combat the answer stands still, so a stance or weapon swap in a fight changes no verdict.
-- The last answer is kept per character (StatCapDB.lastSpec), so a login remembers it too.
-- Returns the spec (nil before the first talent point) and, for /stc dump, what decided it.
ns.SpecHands = function(class)
  local function loc(slot)
    local link = GetInventoryItemLink and safe(GetInventoryItemLink, "player", slot)
    if not link or type(GetItemInfoInstant) ~= "function" then return nil end
    local ok, _, _, _, equipLoc, _, classID, subID = pcall(GetItemInfoInstant, link)
    if ok then return equipLoc, classID, subID end
  end
  local mh, mhClass, mhSub = loc(16)
  local oh = loc(17)
  local shield = oh == "INVTYPE_SHIELD"
  local two = mh == "INVTYPE_2HWEAPON"
  local dual = mh ~= nil and (oh == "INVTYPE_WEAPON" or oh == "INVTYPE_WEAPONOFFHAND")
  local tree
  if class == "WARRIOR" then tree = (shield and 3) or (dual and 2) or (two and 1) or nil
  elseif class == "PALADIN" then tree = two and 3 or nil
  elseif class == "ROGUE" and mhClass == 2 then tree = (mhSub == 15) and 1 or 2
  elseif class == "SHAMAN" then tree = (dual or (two and mhSub ~= 10)) and 2 or nil end   -- 10 = staff
  return tree, shield
end

ns.SpecTanking = function(class, shield, tanked)
  if not shield then return nil end
  if class == "WARRIOR" then
    local form = safe(GetShapeshiftForm)
    local _, _, _, spell = safe(GetShapeshiftFormInfo, form)
    if safe(GetShapeshiftFormID) == 18 or (form and form ~= 0 and spell == 71) then return "shield and Defensive Stance" end
    if tanked then return "shield, tanked last" end
  elseif class == "PALADIN" then
    local on = C_UnitAuras and safe(C_UnitAuras.GetPlayerAuraBySpellID, 25780)
    if not on and type(UnitBuff) == "function" then
      for i = 1, 40 do
        local ok, name, _, _, _, _, _, _, _, _, id = pcall(UnitBuff, "player", i)
        if not ok or not name then break end
        if not (issecretvalue and issecretvalue(id)) and id == 25780 then on = true; break end
      end
    end
    if on then return "shield and Righteous Fury" end
  end
end

ns.TreePick = function(class, pts, tabSpec)
  if not class or not tabSpec then return nil end
  local sum = pts[1] + pts[2] + pts[3]
  if sum <= 0 then return nil end
  local key = pts[1] .. "/" .. pts[2] .. "/" .. pts[3]
  local kept = ns.specKept
  if kept and kept.class == class and kept.key == key and safe(InCombatLockdown) then return kept.spec, kept.why end

  local who = tostring(safe(UnitName, "player") or "?") .. "-" .. tostring(safe(GetRealmName) or "?")
  local db = StatCapDB
  local mem = db and type(db.lastSpec) == "table" and db.lastSpec[who]
  if type(mem) ~= "table" then mem = {} end
  local last = mem.spec
  local hands, shield = ns.SpecHands(class)
  local best, bestScore, most
  for i = 1, 3 do
    if pts[i] > 0 then
      local same = last ~= nil and (tabSpec[i] == last or (tabSpec[i] == "Feral (Cat)" and last == "Feral (Bear)"))
      local score = pts[i] + (hands == i and 2.5 or 0) + (same and 0.25 or 0)
      if not best or score > bestScore then best, bestScore = i, score end
      if not most or pts[i] > pts[most] then most = i end
    end
  end
  local spec, why = tabSpec[best], best == most and "points" or "points close, weapons"
  if spec == "Feral (Cat)" then
    local form = safe(GetShapeshiftFormID)
    if form == 5 or form == 8 then spec, why = "Feral (Bear)", "bear form"
    elseif form ~= 1 and last == "Feral (Bear)" then spec, why = last, "bear form last" end
  else
    local tank = ns.SpecTanking(class, shield, last == "Protection" and mem.points == key)
    if tank and spec ~= "Protection" then spec, why = "Protection", tank end
  end
  -- before the login is through, the gear and the stance are not there to read: nothing is kept
  if type(IsLoggedIn) ~= "function" or safe(IsLoggedIn) then
    ns.specKept = { class = class, key = key, spec = spec, why = why }
    if db then
      if type(db.lastSpec) ~= "table" then db.lastSpec = {} end
      db.lastSpec[who] = { spec = spec, points = key }
    end
  end
  return spec, why
end

-- Retail spec name -> the English key D.retail.classes is written in.
-- GetSpecializationInfo answers in the client's language, so on a non-English
-- client every spec lookup missed and the panel showed no data. The id does not
-- change with locale. Falls back to the name for an id we do not know yet.
-- Retail and Mists both pick a specialization; each has its own roster file.
-- (a field, not a local: this file sits at Lua's 200-local limit for one chunk)
ns.SpecData = function() return (MISTS and D and D.mists) or (D and D.retail) end

local function RetailSpecKey(id, name)
  local sdat = ns.SpecData()
  local map = sdat and sdat.SPECID
  return (id and map and map[id]) or name
end

------------------------------------------------------------------------
-- Talents that grant hit. Addressed by POSITION, not by name: GetTalentInfo
-- returns the talent's name in the client's language, so the old name table
-- matched nothing outside an English client and the hit bar quietly read zero
-- talent hit. Coordinates verified against TWO independent sources that ship
-- in this client - LibClassicInspector's TBC talent tables (TacoTip) and
-- CharacterStatsTBC - which agree on every talent both of them cover.
--
-- Per class: { tab, index, tier, column, maxRank, <school> = % per rank }.
-- tier/column/maxRank are an identity check, not decoration: if a tree is ever
-- renumbered under us we want to read NOTHING rather than read some other
-- talent's rank and report a confidently wrong hit total.
--
-- Note the name collision the old table could not express: Elemental Precision
-- is 1%/rank for a mage and 2%/rank for a shaman. Keyed by name, shamans were
-- credited the mage value - wrong on English clients too, now fixed.
------------------------------------------------------------------------
local HIT_TALENTS = {
  WARRIOR = { { 2, 17, 7, 1, 3, melee = 1 } },                        -- Precision (Fury)
  PALADIN = { { 2,  3, 2, 1, 3, melee = 1 } },                        -- Precision (Protection)
  ROGUE   = { { 2,  6, 2, 3, 5, melee = 1 } },                        -- Precision (Combat)
  HUNTER  = { { 3, 12, 4, 2, 3, ranged = 1 } },                       -- Surefooted (Survival)
  SHAMAN  = { { 3,  6, 3, 1, 3, melee = 1, ranged = 1, spell = 1 },   -- Nature's Guidance (Restoration)
              { 1, 15, 6, 1, 3, spell = 2 } },                        -- Elemental Precision (Elemental)
  MAGE    = { { 1,  2, 1, 2, 5, spell = 2 },                          -- Arcane Focus (Arcane)
              { 3,  3, 1, 3, 3, spell = 1 } },                        -- Elemental Precision (Frost)
  PRIEST  = { { 3,  5, 2, 3, 5, spell = 2 } },                        -- Shadow Focus (Shadow)
  WARLOCK = { { 1,  1, 1, 2, 5, spell = 2 } },                        -- Suppression (Affliction)
  DRUID   = { { 1, 16, 6, 3, 2, spell = 2 } },                        -- Balance of Power (Balance)
}

local function ReadTalentHit()
  local m, r, sp = 0, 0, 0
  -- GetNumTalentTabs is the classic-only gate the old loop relied on. It is not
  -- needed for the lookup any more, but it still tells us we are on a client
  -- whose GetTalentInfo takes (tab, index) - keep it, or retail would call this
  -- with coordinates that mean nothing there.
  if type(GetNumTalentTabs) ~= "function" or type(GetTalentInfo) ~= "function" then
    return m, r, sp
  end
  local _, class = UnitClass("player")
  for _, t in ipairs(HIT_TALENTS[class or ""] or {}) do
    local _, _, tier, column, rank, maxRank = GetTalentInfo(t[1], t[2], false, false, ns.TalentGroup())
    if rank and rank > 0 and tier == t[3] and column == t[4] and maxRank == t[5] then
      if t.melee  then m  = m  + t.melee  * rank end
      if t.ranged then r  = r  + t.ranged * rank end
      if t.spell  then sp = sp + t.spell  * rank end
    end
  end
  return m, r, sp
end

------------------------------------------------------------------------
-- Read the player's current stats (hit totals include talent hit)
------------------------------------------------------------------------
-- Draenei party auras grant hit that gear/talent numbers miss. Scan live buffs:
-- Heroic Presence = +1% melee/ranged hit, Inspiring Presence = +1% spell hit.
-- Buff NAMES are localized, so match the spell id (UnitBuff's 10th return).
-- 28878 is verified against CharacterStatsTBC, which reads the same aura.
-- The English names stay as a second chance purely so that an id which turns
-- out to be wrong can never take away what English clients already read.
local HEROIC_PRESENCE, INSPIRING_PRESENCE = 6562, 28878
local function ReadAuraHit()
  local m, sp = 0, 0
  if type(UnitBuff) ~= "function" then return m, sp end
  for i = 1, 40 do
    local name, _, _, _, _, _, _, _, _, spellID = UnitBuff("player", i)
    if not name then break end
    if spellID == HEROIC_PRESENCE or name == "Heroic Presence" then m = m + 1
    elseif spellID == INSPIRING_PRESENCE or name == "Inspiring Presence" then sp = sp + 1 end
  end
  return m, sp
end

-- True when an actual weapon sits in the off-hand (not shield/held item)
local function IsDualWielding()
  local oh = GetInventoryItemLink and GetInventoryItemLink("player", 17)
  if not oh then return false end
  local equipLoc = select(4, GetItemInfoInstant(oh))
  return equipLoc == "INVTYPE_WEAPON" or equipLoc == "INVTYPE_WEAPONOFFHAND"
end

-- TBC weapon-skill racials: +5 skill vs a boss lowers the yellow miss 9->6, the DW
-- white miss 28->25, and boss dodge enough that expertise caps at 24 instead of 26.
-- Each hand rolls its own weapon skill, so the discount only applies when EVERY
-- weapon involved benefits - a sword+dagger human keeps the standard caps.
-- Weapon KIND by subclass id, not by the item's subtype text: that text arrives
-- translated ("Schwerter"), so matching it against "Sword" failed on every
-- non-English client and quietly handed those players the wrong caps - a worse
-- outcome than showing nothing, because the bar looked right. Both handed
-- variants must be listed; "Sword" used to catch one- and two-handers for free.
local WSC = Enum and Enum.ItemWeaponSubclass
local RACIAL_WEAPONS = WSC and {
  Human = { [WSC.Sword1H] = true, [WSC.Sword2H] = true, [WSC.Mace1H] = true, [WSC.Mace2H] = true },
  Orc   = { [WSC.Axe1H] = true, [WSC.Axe2H] = true },
  Dwarf = { [WSC.Guns] = true },
  Troll = { [WSC.Bows] = true },
} or {}
local function weaponBenefits(link, kinds)
  if not link then return false end
  local subclassID = select(7, GetItemInfoInstant(link))
  return subclassID ~= nil and kinds[subclassID] == true
end
local function HasWeaponSkillRacial(forRanged)
  local _, race = UnitRace("player")
  local kinds = RACIAL_WEAPONS[race or ""]
  if not kinds then return false end
  if forRanged then
    return weaponBenefits(GetInventoryItemLink("player", 18), kinds)
  end
  local mh = GetInventoryItemLink("player", 16)
  if not weaponBenefits(mh, kinds) then return false end
  local oh = GetInventoryItemLink("player", 17)
  if oh then
    local equipLoc = select(4, GetItemInfoInstant(oh))
    if equipLoc == "INVTYPE_WEAPON" or equipLoc == "INVTYPE_WEAPONOFFHAND" then
      if not weaponBenefits(oh, kinds) then return false end
    end
  end
  return true
end

local function ReadStats()
  local s = {}
  local rM = num(safe(GetCombatRatingBonus, CR_HIT_MELEE))
  local rR = num(safe(GetCombatRatingBonus, CR_HIT_RANGED))
  local rS = num(safe(GetCombatRatingBonus, CR_HIT_SPELL))
  local tM, tR, tS = ReadTalentHit()
  local aM, aS = ReadAuraHit()
  s.meleeHitTotal  = rM + tM + aM
  s.rangedHitTotal = rR + tR + aM
  s.spellHitTotal  = rS + tS + aS
  s.talentMelee, s.talentRanged, s.talentSpell = tM, tR, tS
  s.dualWield = IsDualWielding()

  -- Expertise skill: use GetExpertise if it exists, otherwise derive from rating
  local expSkill
  local ge = safe(GetExpertise)
  if type(ge) == "number" then expSkill = ge end
  if not expSkill then
    local expRating = num(safe(GetCombatRating, CR_EXPERTISE))
    expSkill = math.floor(expRating / D.RATING.expertise + 0.5)
  end
  s.expertiseSkill = expSkill or 0

  -- Total defense skill
  local base, mod = safe(UnitDefense, "player")
  s.defenseSkill = num(base) + num(mod)

  -- Tank avoidance (uncrushable math) + crit-taken reduction (feral uncrit)
  s.dodge = num(safe(GetDodgeChance))
  s.parry = num(safe(GetParryChance))
  s.block = num(safe(GetBlockChance))
  s.critTakenReduction = num(safe(GetCombatRatingBonus, CR_CRIT_TAKEN_MELEE))

  -- Racial-adjusted caps, computed ONCE here so the cap bars and the scoring
  -- engine's cap-gating can never disagree about where the cap sits.
  s.meleeRacial  = HasWeaponSkillRacial(false)
  s.rangedRacial = HasWeaponSkillRacial(true)
  s.capMeleeHit  = D.CAP.meleeSpecialHitPct - (s.meleeRacial and 3 or 0)
  s.capWhiteDW   = D.CAP.meleeWhiteDWHitPct - (s.meleeRacial and 3 or 0)
  s.capExpertise = D.CAP.expertiseSkill     - (s.meleeRacial and 2 or 0)
  s.capRangedHit = D.CAP.meleeSpecialHitPct - (s.rangedRacial and 3 or 0)
  return s
end

------------------------------------------------------------------------
-- Auto-detect class + spec
------------------------------------------------------------------------
local function DetectClass()
  local _, class = UnitClass("player")
  return class
end

local function DetectSpec(class)
  local cd = D.classes[class]
  if not cd then return nil end
  local points, group = { 0, 0, 0 }, ns.TalentGroup()
  for i = 1, 3 do
    if GetTalentTabInfo then
      local _, _, c, d2, e = GetTalentTabInfo(i, false, false, group)
      if type(c) == "number" then points[i] = c
      elseif type(e) == "number" then points[i] = e
      elseif type(d2) == "number" then points[i] = d2 end
    end
  end
  return (ns.TreePick(class, points, cd.tabSpec))
end

------------------------------------------------------------------------
-- Resolve: what we show right now (auto or manual override)
------------------------------------------------------------------------
local function Resolve()
  local db = StatCapDB
  local detClass = DetectClass()
  local detSpec  = DetectSpec(detClass)

  local class, spec
  if db.manual then
    class = db.manualClass or detClass or "WARRIOR"
    if not D.classes[class] then class = "WARRIOR" end
    local cd = D.classes[class]
    spec = db.manualSpec
    if not (cd.specs and cd.specs[spec]) then spec = cd.specOrder[1] end
  else
    class = detClass or "WARRIOR"
    if not D.classes[class] then class = "WARRIOR" end
    spec = detSpec or D.classes[class].specOrder[1]
  end

  local level = UnitLevel("player") or 1
  local cm = db.contextMode
  local context
  if cm == "leveling" or cm == "preraid" or cm == "endgame" then context = cm
  else context = (level >= 70) and "preraid" or "leveling" end

  return class, spec, context, level, detClass, detSpec
end

------------------------------------------------------------------------
-- Cap bars for a given role (endgame only). Hit uses live totals.
------------------------------------------------------------------------
local R = D.RATING
local function CapBarsFor(role, s)
  local bars = {}
  local function overPct(cur, cap)
    local over = cur - cap
    if over >= 0.5 then return "capped (+" .. fmt(over) .. "% over)" else return "capped" end
  end
  local function overSkill(cur, cap)
    local over = cur - cap
    if over >= 1 then return "capped (+" .. math.floor(over + 0.5) .. " over)" else return "capped" end
  end
  local function hitBar(label, cur, cap, ratingPer)
    local need = cap - cur
    local done = need <= 0
    bars[#bars+1] = {
      kind = "hit",
      label = label, cur = cur, target = cap, frac = math.min(cur/cap, 1), done = done,
      needText = done and overPct(cur, cap) or ("need ~" .. ceil(need * ratingPer) .. " rating"),
      unit = "%",
    }
  end
  local function exp()
    local cap, cur = s.capExpertise, s.expertiseSkill
    local need = cap - cur
    local done = need <= 0
    bars[#bars+1] = {
      kind = "expertise",
      label = "Expertise -> " .. cap .. (s.meleeRacial and " (racial)" or ""),
      cur = cur, target = cap, frac = math.min(cur/cap, 1), done = done,
      needText = done and overSkill(cur, cap) or ("need ~" .. ceil(need * R.expertise) .. " rating"),
      unit = "",
    }
  end
  local function defense()
    local cap, cur = D.CAP.tankDefenseSkill, s.defenseSkill
    local need = cap - cur
    local done = need <= 0
    bars[#bars+1] = {
      kind = "defense",
      label = "Defense -> " .. cap, cur = cur, target = cap, frac = math.min(cur/cap, 1), done = done,
      needText = done and "uncrittable" or ("need ~" .. ceil(need * R.defense) .. " rating"),
      unit = "",
    }
  end
  local function uncrushable()
    -- Passive avoidance only: Shield Block / Holy Shield uptime pushes you over
    -- in practice, but a cap bar must show what your GEAR delivers standing still.
    local cap = D.CAP.uncrushablePct
    local cur = D.CAP.baseMissPct + s.dodge + s.parry + s.block - D.CAP.bossAvoidPenalty
    if cur < 0 then cur = 0 end
    local need = cap - cur
    local done = need <= 0
    -- Label/needText kept SHORT: the row is label(left) + value(right) in one
    -- line, and a long value string buries the label (seen live on Prot).
    bars[#bars+1] = {
      kind = "avoid",
      label = "Uncrushable", cur = cur, target = cap,
      frac = math.min(cur/cap, 1), done = done,
      needText = done and "no crushing blows" or ("need " .. fmt(need) .. "% (passive)"),
      unit = "%",
    }
  end
  local function feralUncrit()
    -- Ferals get uncrittable via resilience + defense-above-350, not Defense 490.
    local cap = D.CAP.feralUncritPct
    local fromDef = math.max(s.defenseSkill - 350, 0) * 0.04
    local cur = fromDef + s.critTakenReduction
    local need = cap - cur
    local done = need <= 0
    bars[#bars+1] = {
      kind = "avoid",
      label = "Uncrit (resil+def)", cur = cur, target = cap,
      frac = math.min(cur/cap, 1), done = done,
      needText = done and "uncrittable" or ("need " .. fmt(need) .. "% more"),
      unit = "%",
    }
  end

  local meleeTag  = s.meleeRacial and " (racial)" or ""
  local rangedTag = s.rangedRacial and " (racial)" or ""
  if role == "melee" or role == "meleeDW" then
    hitBar("Melee Hit -> " .. s.capMeleeHit .. "%" .. meleeTag, s.meleeHitTotal, s.capMeleeHit, R.meleeHit)
    if s.dualWield then
      -- Auto-swings while dual-wielding miss until 28% (25% w/ racial) - a soft
      -- goal (specials cap at 9%)
      hitBar("Auto-attacks (DW)", s.meleeHitTotal, s.capWhiteDW, R.meleeHit)
    end
    exp()
  elseif role == "ranged" then
    hitBar("Ranged Hit -> " .. s.capRangedHit .. "%" .. rangedTag, s.rangedHitTotal, s.capRangedHit, R.meleeHit)
  elseif role == "caster" then
    hitBar("Spell Hit -> " .. D.CAP.spellHitPct .. "%", s.spellHitTotal, D.CAP.spellHitPct, R.spellHit)
  elseif role == "tank" then
    defense()
    uncrushable()
    hitBar("Melee Hit (threat) -> " .. s.capMeleeHit .. "%" .. meleeTag, s.meleeHitTotal, s.capMeleeHit, R.meleeHit)
    exp()
  elseif role == "tankDruid" then
    feralUncrit()
  end
  return bars
end

local function isDmgMelee(role) return role == "melee" or role == "meleeDW" or role == "ranged" end

-- Resolve the priority list for a context (endgame may be phase-split: preraid vs endgame)
local function resolveList(sd, context)
  if context == "leveling" then return sd.leveling or {} end
  local eg = sd.endgame or {}
  if eg[1] then return eg end                          -- flat list (phase-independent)
  return eg[context] or eg.endgame or eg.preraid or {} -- phase table
end

------------------------------------------------------------------------
-- Trade advisor: cap-aware live ordering + a plain-language "NOW" line
------------------------------------------------------------------------
-- Is this priority entry a capped stat, and is that cap already met?
local function capInfo(entry, role, s)
  if entry:find("Hit") then
    local cur, cap
    if role == "caster" then cur, cap = s.spellHitTotal, D.CAP.spellHitPct
    elseif role == "ranged" then cur, cap = s.rangedHitTotal, s.capRangedHit
    else cur, cap = s.meleeHitTotal, s.capMeleeHit end
    return true, cur >= cap
  elseif entry:find("Expertise") then
    return true, s.expertiseSkill >= s.capExpertise
  elseif entry:find("Defense") then
    return true, s.defenseSkill >= D.CAP.tankDefenseSkill
  end
  return false, false
end

-- Build the display list: on leveling keep static (+weapon); at 70 sink met caps
local function buildDisplay(context, role, base, s)
  local display = {}
  if context == "leveling" then
    if isDmgMelee(role) then display[#display+1] = { text = "Weapon DPS" } end
    for _, v in ipairs(base) do display[#display+1] = { text = v } end
    return display
  end
  local active, done = {}, {}
  for _, v in ipairs(base) do
    local isCap, ok = capInfo(v, role, s)
    if isCap and ok then done[#done+1] = { text = v, done = true }
    else active[#active+1] = { text = v } end
  end
  for _, x in ipairs(active) do display[#display+1] = x end
  for _, x in ipairs(done)   do display[#display+1] = x end
  return display
end

-- One-line "what to favor / trade toward right now"
local function nowAdvice(context, role, base, s)
  if context == "leveling" then
    if isDmgMelee(role) then return "Take weapon & primary-stat upgrades. Don't sweat trading small stats yet." end
    if role == "caster" then return "Take Spell Power & Intellect upgrades. Stat ratios barely matter until 70." end
    return nil
  end
  if role == "healer" then return "No hard cap - take throughput (healing/crit), keep mana sustainable." end
  if role == "tankDruid" then return "Stack stamina & armor; agility covers uncrit. No defense cap to chase." end
  if role == "tank" then
    if s.defenseSkill < D.CAP.tankDefenseSkill then return "Below defense cap - prioritise Defense until uncrittable (490)." end
    if s.meleeHitTotal < s.capMeleeHit then return "Uncrittable. Now favor Hit/Expertise for threat, then stamina/avoidance." end
    return "Uncrittable & threat is solid - stack stamina/avoidance now."
  end
  local hitCur, hitCap, hitName
  if role == "caster" then hitCur, hitCap, hitName = s.spellHitTotal, D.CAP.spellHitPct, "Spell Hit"
  elseif role == "ranged" then hitCur, hitCap, hitName = s.rangedHitTotal, s.capRangedHit, "Hit"
  else hitCur, hitCap, hitName = s.meleeHitTotal, s.capMeleeHit, "Hit" end
  local topStat
  for _, v in ipairs(base) do
    if not capInfo(v, role, s) then topStat = v; break end
  end
  local expApplies = (role == "melee" or role == "meleeDW")
  if hitCur < hitCap then
    return "Below " .. hitName .. " cap - favor " .. hitName .. ", even trading " .. (topStat or "other stats") .. " for it."
  elseif expApplies and s.expertiseSkill < s.capExpertise then
    return hitName .. " capped. Now favor Expertise; trading some hit for expertise is fine."
  elseif expApplies and s.dualWield and hitCur < s.capWhiteDW then
    return "Caps met - favor " .. (topStat or "your top stat") ..
      ". DW: surplus hit still feeds your white swings (to " .. s.capWhiteDW .. "%), so don't dump it for nothing."
  else
    return "Caps met - favor " .. (topStat or "your top stat") .. ". Trade surplus hit/expertise for it."
  end
end


------------------------------------------------------------------------
-- UI
------------------------------------------------------------------------
local UI = {}
local PRIO_MAX, BAR_MAX = 9, 6   -- nine stats on Mists (Protection Warrior, Blood DK); classic needs 4 (def + uncrush + hit + exp); Forever up to 6 (2 hit + 3 weapons + defense)
local PAD = 12

------------------------------------------------------------------------
-- Gear compare: score a hovered item vs what you have equipped (cap-aware).
-- This is what beats Pawn: a stat you've already capped is scored ~0.
------------------------------------------------------------------------
local Refresh          -- forward declaration (assigned below)
local curCtx = {}      -- current role + weights, set each Refresh
local bagCache = {}    -- itemLink -> upgrade pct (false = not an upgrade); wiped each Refresh

local KEYMAP = {
  ITEM_MOD_STRENGTH_SHORT = "strength", ITEM_MOD_AGILITY_SHORT = "agility",
  ITEM_MOD_STAMINA_SHORT = "stamina", ITEM_MOD_INTELLECT_SHORT = "intellect",
  ITEM_MOD_SPIRIT_SHORT = "spirit", ITEM_MOD_ATTACK_POWER_SHORT = "ap",
  ITEM_MOD_CRIT_RATING_SHORT = "crit", ITEM_MOD_HIT_RATING_SHORT = "hit",
  ITEM_MOD_HASTE_RATING_SHORT = "haste", ITEM_MOD_EXPERTISE_RATING_SHORT = "expertise",
  ITEM_MOD_HIT_SPELL_RATING_SHORT = "spellHit", ITEM_MOD_CRIT_SPELL_RATING_SHORT = "spellCrit",
  ITEM_MOD_HASTE_SPELL_RATING_SHORT = "spellHaste",
  ITEM_MOD_SPELL_POWER_SHORT = "spellPower", ITEM_MOD_SPELL_DAMAGE_DONE_SHORT = "spellPower",
  ITEM_MOD_SPELL_HEALING_DONE_SHORT = "healing",
  -- mp5 answers to two different keys: TBC uses POWER_REGEN0, later clients the
  -- MANA_REGENERATION name. Map both - StatCap ships to both.
  ITEM_MOD_MANA_REGENERATION_SHORT = "mp5", ITEM_MOD_POWER_REGEN0_SHORT = "mp5",
  ITEM_MOD_DEFENSE_SKILL_RATING_SHORT = "defense", ITEM_MOD_DODGE_RATING_SHORT = "dodge",
  ITEM_MOD_PARRY_RATING_SHORT = "parry", ITEM_MOD_BLOCK_VALUE_SHORT = "blockValue",
  ITEM_MOD_BLOCK_RATING_SHORT = "blockRating", ITEM_MOD_RESILIENCE_RATING_SHORT = "resilience",
  RESISTANCE0_NAME = "armor",
}

local SLOTMAP = {
  INVTYPE_HEAD = {1}, INVTYPE_NECK = {2}, INVTYPE_SHOULDER = {3}, INVTYPE_CHEST = {5},
  INVTYPE_ROBE = {5}, INVTYPE_WAIST = {6}, INVTYPE_LEGS = {7}, INVTYPE_FEET = {8},
  INVTYPE_WRIST = {9}, INVTYPE_HAND = {10}, INVTYPE_FINGER = {11, 12}, INVTYPE_TRINKET = {13, 14},
  INVTYPE_CLOAK = {15}, INVTYPE_WEAPON = {16, 17}, INVTYPE_2HWEAPON = {16},
  INVTYPE_WEAPONMAINHAND = {16}, INVTYPE_WEAPONOFFHAND = {17}, INVTYPE_HOLDABLE = {17},
  INVTYPE_SHIELD = {17}, INVTYPE_RANGED = {18}, INVTYPE_RANGEDRIGHT = {18}, INVTYPE_THROWN = {18},
}
-- Weapon DPS only counts for the slot the class actually ATTACKS with:
-- melee weapon for melee roles, ranged weapon for hunters. A warrior's bow/thrown
-- (or a hunter's melee weapon) is a stat-stick -> its DPS must NOT be weighted.
local MELEE_WEAPONS = {
  INVTYPE_WEAPON = true, INVTYPE_2HWEAPON = true, INVTYPE_WEAPONMAINHAND = true, INVTYPE_WEAPONOFFHAND = true,
}
local RANGED_WEAPONS = { INVTYPE_RANGED = true, INVTYPE_RANGEDRIGHT = true, INVTYPE_THROWN = true }

-- Armor proficiency: don't call a cloth/leather/mail piece an upgrade for a
-- plate class. Ranked by armor SUBCLASS ID - the subtype text is translated,
-- so a German client recognised no armor type at all and the check never fired.
local ASC = Enum and Enum.ItemArmorSubclass
-- The subclass IDs are stable in every flavor; the Enum is only a nicer name for
-- them. So fall back to the numbers, never to an EMPTY table - a client without
-- the Enum would silently turn the whole armor check off.
local ARMOR_RANK = {
  [(ASC and ASC.Cloth) or 1] = 1, [(ASC and ASC.Leather) or 2] = 2,
  [(ASC and ASC.Mail)  or 3] = 3, [(ASC and ASC.Plate)   or 4] = 4,
}
local ARMOR_CLASS_ID = (Enum and Enum.ItemClass and Enum.ItemClass.Armor) or 4
local CLASS_ARMOR = {   -- straight to the rank; no name in the middle
  WARRIOR = 4, PALADIN = 4, DEATHKNIGHT = 4,
  HUNTER = 3, SHAMAN = 3, EVOKER = 3,
  ROGUE = 2, DRUID = 2, MONK = 2, DEMONHUNTER = 2,
  PRIEST = 1, MAGE = 1, WARLOCK = 1,
}
local ARMOR_SLOTS = {  -- slots where armor type matters (cloak/neck/rings/etc excluded)
  INVTYPE_HEAD = true, INVTYPE_SHOULDER = true, INVTYPE_CHEST = true, INVTYPE_ROBE = true,
  INVTYPE_WAIST = true, INVTYPE_LEGS = true, INVTYPE_FEET = true, INVTYPE_WRIST = true, INVTYPE_HAND = true,
}

-- Shields are a proficiency, not a preference. Only classes that are CERTAIN to be
-- locked out are named here; anything not on the list is left alone, so a wrong
-- guess can never hide a real upgrade. (Hunters keep shields in TBC - left off on
-- purpose.)
local NO_SHIELD = {
  MAGE = true, PRIEST = true, WARLOCK = true, ROGUE = true, DRUID = true,
  DEATHKNIGHT = true, DEMONHUNTER = true, MONK = true, EVOKER = true,
}

-- Weapons, same idea, one level more detailed. Subclass ids again - stable in every
-- flavor, and the only thing here that is not translated. (WSC: the table from further up.)
local WEAPON_CLASS_ID = (Enum and Enum.ItemClass and Enum.ItemClass.Weapon) or 2
local W = {
  AXE1  = (WSC and WSC.Axe1H)   or 0,  AXE2   = (WSC and WSC.Axe2H)    or 1,
  BOW   = (WSC and WSC.Bows)    or 2,  GUN    = (WSC and WSC.Guns)     or 3,
  MACE1 = (WSC and WSC.Mace1H)  or 4,  MACE2  = (WSC and WSC.Mace2H)   or 5,
  POLE  = (WSC and WSC.Polearm) or 6,  SWORD1 = (WSC and WSC.Sword1H)  or 7,
  SWORD2= (WSC and WSC.Sword2H) or 8,  STAFF  = (WSC and WSC.Staff)    or 10,
  FIST  = (WSC and WSC.Unarmed) or 13, DAGGER = (WSC and WSC.Dagger)   or 15,
  THROWN= (WSC and WSC.Thrown)  or 16, XBOW   = (WSC and WSC.Crossbow) or 18,
  WAND  = (WSC and WSC.Wand)    or 19, GLAIVE = (WSC and WSC.Warglaive) or 9,
}
local function wset(...)
  local t = {}
  for _, v in ipairs({ ... }) do t[v] = true end
  return t
end

-- What each class can NEVER swing. Written as a BAN list on purpose: a class that
-- is missing, or a weapon type I forgot, behaves exactly as before rather than
-- vanishing. Baseline is Classic proficiency (incl. what a weapon master can
-- train - "not trained yet" is not the same as "never"), with the retail
-- differences applied below.
-- Warglaives exist on retail only and belong to demon hunters alone, so every
-- other class bans them; on a classic client the id simply never comes up.
-- MONK, DEMONHUNTER and EVOKER were absent until 15 Sep 2026 (a monk got
-- "UPGRADE" on a bow it can never draw). Their lists are the proficiencies
-- each class launched with and has kept since:
--   monk         fist, 1H axe, 1H mace, 1H sword, polearm, staff
--   demon hunter warglaive, fist, 1H axe, 1H sword
--   evoker       dagger, fist, 1H axe, 1H mace, 1H sword, staff
local NO_WEAPON = {
  WARRIOR     = wset(W.WAND, W.GLAIVE),
  PALADIN     = wset(W.DAGGER, W.STAFF, W.FIST, W.BOW, W.GUN, W.XBOW, W.THROWN, W.WAND, W.GLAIVE),
  HUNTER      = wset(W.MACE1, W.MACE2, W.WAND, W.GLAIVE),
  ROGUE       = wset(W.AXE1, W.AXE2, W.MACE2, W.SWORD2, W.POLE, W.STAFF, W.WAND, W.GLAIVE),
  PRIEST      = wset(W.AXE1, W.AXE2, W.MACE2, W.SWORD1, W.SWORD2, W.POLE, W.FIST,
                     W.BOW, W.GUN, W.XBOW, W.THROWN, W.GLAIVE),
  SHAMAN      = wset(W.SWORD1, W.SWORD2, W.POLE, W.BOW, W.GUN, W.XBOW, W.THROWN, W.WAND, W.GLAIVE),
  MAGE        = wset(W.AXE1, W.AXE2, W.MACE1, W.MACE2, W.SWORD2, W.POLE, W.FIST,
                     W.BOW, W.GUN, W.XBOW, W.THROWN, W.GLAIVE),
  WARLOCK     = wset(W.AXE1, W.AXE2, W.MACE1, W.MACE2, W.SWORD2, W.POLE, W.FIST,
                     W.BOW, W.GUN, W.XBOW, W.THROWN, W.GLAIVE),
  DRUID       = wset(W.AXE1, W.AXE2, W.SWORD1, W.SWORD2, W.BOW, W.GUN, W.XBOW,
                     W.THROWN, W.WAND, W.GLAIVE),
  DEATHKNIGHT = wset(W.DAGGER, W.STAFF, W.FIST, W.BOW, W.GUN, W.XBOW, W.THROWN, W.WAND, W.GLAIVE),
  MONK        = wset(W.DAGGER, W.AXE2, W.MACE2, W.SWORD2, W.BOW, W.GUN, W.XBOW, W.THROWN,
                     W.WAND, W.GLAIVE),
  DEMONHUNTER = wset(W.DAGGER, W.MACE1, W.MACE2, W.AXE2, W.SWORD2, W.POLE, W.STAFF,
                     W.BOW, W.GUN, W.XBOW, W.THROWN, W.WAND),
  EVOKER      = wset(W.AXE2, W.MACE2, W.SWORD2, W.POLE, W.BOW, W.GUN, W.XBOW, W.THROWN,
                     W.WAND, W.GLAIVE),
}
-- One-handed axes are a rogue weapon since Wrath: retail, and Mists Classic, which is not
-- RETAIL in this file. Forever lets its rogues use them too, Vanilla rules or not (its
-- SkillRaceClassInfo gives Axes to warriors and rogues, build 1.60.1.71619; Era's does not).
if RETAIL or MISTS then
  NO_WEAPON.ROGUE[W.AXE1] = nil
end

-- What the class can NEVER put on or pick up - a different question from off-type
-- armor further down. A warrior CAN wear a cloth belt; it is merely a bad idea, so
-- it is scored and (optionally) filtered. A mage will never wear mail or swing an
-- axe at all, so "upgrade" is not a wrong number there, it is a meaningless one.
-- Reported on CurseForge: mail read as BIG UPGRADE for a cloth-wearing mage,
-- because the old check only ever looked DOWNWARDS from the class's armor type.
local function cannotEquip(link)
  local _, playerClass = UnitClass("player")
  playerClass = playerClass or ""
  if type(GetItemInfoInstant) ~= "function" then return false end
  -- classID/subclassID, not itemType/subType: those two are translated.
  local _, _, _, equipLoc, _, classID, subclassID = GetItemInfoInstant(link)
  if classID == WEAPON_CLASS_ID then
    local banned = NO_WEAPON[playerClass]
    return (banned and banned[subclassID]) == true
  end
  if classID ~= ARMOR_CLASS_ID then return false end
  local pref = CLASS_ARMOR[playerClass]
  if not pref then return false end
  if equipLoc == "INVTYPE_SHIELD" then return NO_SHIELD[playerClass] == true end
  if not ARMOR_SLOTS[equipLoc] then return false end
  local itemRank = ARMOR_RANK[subclassID]
  if not itemRank then return false end
  -- Classic trains plate and mail at 40; until then the ceiling is one tier lower,
  -- which is why a level 30 hunter must not be sent after mail either. Forever runs the
  -- Vanilla rules on the retail engine: the same there.
  local ceiling = pref
  if (not RETAIL or FOREVER) and pref >= 3 and (UnitLevel("player") or 1) < 40 then ceiling = pref - 1 end
  return itemRank > ceiling
end

local scanTip = CreateFrame("GameTooltip", "StatCapScanTip", nil, "GameTooltipTemplate")
scanTip:SetOwner(UIParent, "ANCHOR_NONE")

-- Turn one of the game's own format strings into a Lua pattern. The game ships
-- these translated, so a pattern built from one matches in every language.
-- Placeholders become captures: %d and %s as usual, and %.1f-style floats too
-- (DPS_TEMPLATE is "(%.1f damage per second)").
local function fromGlobal(fmt)
  if type(fmt) ~= "string" then return nil end
  -- Park the format specifiers on sentinels FIRST so the escaping pass cannot
  -- mangle them, escape everything else, then put real captures in their place.
  local p = fmt:gsub("%%%d*%.?%d*f", "\1"):gsub("%%d", "\2"):gsub("%%s", "\3")
  p = p:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
  p = p:gsub("\1", "([%%d%%.,]+)"):gsub("\2", "(%%d+)"):gsub("\3", "(.-)")
  return p
end

-- DPS is the one number GetItemStats does not carry, so the weapon line still
-- has to be read off the tooltip. Built from DPS_TEMPLATE where the client has
-- it; the English wording stays as a last resort so nothing is lost if it does not.
local DPS_PATTERNS = {}
do
  local p = fromGlobal(rawget(_G, "DPS_TEMPLATE"))
  if p then DPS_PATTERNS[#DPS_PATTERNS + 1] = p end
  DPS_PATTERNS[#DPS_PATTERNS + 1] = "([%d%.]+) damage per second"
end

-- Does the scan tooltip still say that the game is fetching the item?
ns.scanBusy = function()
  local busy = rawget(_G, "RETRIEVING_ITEM_INFO")
  if type(busy) ~= "string" then return false end
  for i = 1, scanTip:NumLines() do
    local fs = _G["StatCapScanTipTextLeft" .. i]
    local text = fs and fs:GetText()
    if type(text) == "string" and not (issecretvalue and issecretvalue(text)) and text == busy then return true end
  end
  return false
end
local function getWeaponDPS(link, again)
  if not again and ns.seen and link then
    local v = ns.Recall(ns.seen.dps, link)
    if v == nil then
      v = getWeaponDPS(link, true)
      if v ~= nil and not ns.scanBusy() then ns.Remember(ns.seen.dps, link, v, v) end
    end
    return v
  end
  scanTip:SetOwner(UIParent, "ANCHOR_NONE")
  scanTip:ClearLines()
  if not pcall(scanTip.SetHyperlink, scanTip, link) then return nil end
  for i = 1, scanTip:NumLines() do
    local fs = _G["StatCapScanTipTextLeft" .. i]
    local text = fs and fs:GetText()
    if text then
      for _, pat in ipairs(DPS_PATTERNS) do
        local dps = text:match(pat)
        -- Some locales group thousands with a comma and use a comma decimal;
        -- normalise to something tonumber understands.
        if dps then
          dps = dps:gsub("(%d),(%d%d%d)", "%1%2"):gsub(",", ".")
          local n = tonumber(dps)
          if n then return n end
        end
      end
    end
  end
  return nil
end

-- A weapon's speed and its "Chance on hit:" line, for the engines that only knew its DPS (TBC
-- and Mists; Forever and Classic Era read both in ns.ForeverItemStats and count them the same
-- way). Returns the DPS with the speed counted in, what the proc adds as damage per second, and
-- the stats it gives for a while, averaged over the time ({ [stat] = amount }, ns.fvProcBuff).
--   n: how many strikes a minute the spec lands for the weapon's own damage beside its white
--      swings. A slower weapon of the same DPS hits harder with each of them, so the DPS counts
--      times (60 + n x speed) / (60 + n x usual speed). Never in the off hand.
--   usual: the speed the weights were set for - { two, one, dagger, ranged }; without it, the
--      speed the game normalizes that kind of weapon to (ns.fvUsualSpeed).
-- The proc is read by ns.fvProcDamage (damage only) and fires ns.fvProcRate times a minute.
-- The specs whose strikes ask for a dagger (Backstab, Mutilate, Ambush). For them a dagger is
-- measured against a dagger's usual speed; for every other spec a dagger is just a fast
-- one-hander and is measured against 2.4 like the rest - a Combat rogue's Sinister Strike hits
-- harder with a sword of the same DPS, and until 24 Dec 2026 the two counted the same.
ns.FV_DAGGER_SPECS = { ["ROGUE/Assassination"] = true, ["ROGUE/Subtlety"] = true }
ns.wxSeen = {}
ns.weaponExtras = function(link, dps, n, loc, ranged, offhand, usual, daggers)
  local x = ns.wxSeen[link]
  if not x then
    x = {}
    scanTip:SetOwner(UIParent, "ANCHOR_NONE")
    scanTip:ClearLines()
    if pcall(scanTip.SetHyperlink, scanTip, link) then
      local pr = ns.fvProc
      for i = 2, scanTip:NumLines() do
        local rf = not x.speed and _G["StatCapScanTipTextRight" .. i]
        local rt = rf and (not rf.IsShown or rf:IsShown()) and rf:GetText()
        if type(rt) == "string" and not (issecretvalue and issecretvalue(rt)) then
          local sp = rt:match("(%d+[%.,]%d%d)%s*$")
          sp = sp and tonumber((sp:gsub(",", ".")))
          if sp and sp >= 0.5 and sp <= 6 then x.speed = sp end
        end
        local fs = _G["StatCapScanTipTextLeft" .. i]
        local text = fs and fs:GetText()
        if type(text) == "string" and not (issecretvalue and issecretvalue(text)) and ns.fvProcDamage then
          local low = ns.lower(text)
          local hit = (pr and pr ~= "" and low:sub(1, #pr) == pr and low:sub(#pr + 1))
            or low:match("^chance on hit:(.*)")
          if hit then
            local d = ns.fvProcDamage(hit)
            if d > 0 then x.proc = (x.proc or 0) + d end
            local buff, extra = ns.fvProcBuff(hit)
            for name, v in pairs(buff or {}) do x.buff = x.buff or {}; x.buff[name] = (x.buff[name] or 0) + v end
            if extra then x.extra = (x.extra or 0) + extra end
          end
        end
      end
    end
    -- an extra attack is one more white swing: the weapon's DPS times its speed
    if x.extra and x.speed then x.proc = (x.proc or 0) + x.extra * dps * x.speed end
    if x.speed then ns.wxSeen[link] = x end     -- an item the client has not loaded yet is read again
  end
  if n and x.speed and not offhand then
    local u
    if usual then
      local _, _, _, _, _, classID, sub = GetItemInfoInstant(link)
      u = (ranged and usual.ranged) or (loc == "INVTYPE_2HWEAPON" and usual.two)
        or ((classID == 2 and sub == 15) and daggers and usual.dagger) or usual.one
    else
      u = ns.fvUsualSpeed(link, loc, ranged, daggers)
    end
    dps = dps * (60 + n * x.speed) / (60 + n * u)
  end
  return dps, (x.proc or 0) * (ns.fvProcRate and ns.fvProcRate(offhand) or 1) / 60, x.buff
end
-- TBC: the strikes a minute, by spec. An ESTIMATE from each strike's cooldown and what the rage,
-- energy or mana of a fight allows, as ns.FV_STRIKES is for Forever and Classic Era: Mortal
-- Strike and Whirlwind for Arms, Whirlwind for Fury (Bloodthirst hits off attack power), Crusader
-- Strike and the Seal of Command swings for Retribution, Sinister Strike, Mutilate, Backstab and
-- Hemorrhage for a rogue, Stormstrike and the Windfury swings for Enhancement, Multi-Shot for a
-- hunter (Steady Shot counts the bow's DPS, not its swing). A tank, a caster and a cat have none.
-- A stat an item gives only for a while, where its own line says how much, how long and how
-- often, so the average is arithmetic and no guess (English wordings):
--   * "Use: Increases attack power by 278 for 20 sec. (2 Min Cooldown)": 278 x 20 / 120, used
--     each time it is ready;
--   * Mists' "... a chance to grant you 3236 Agility for 20 sec. (15% chance, 55 sec cooldown)":
--     3236 x 20 / (55 + the wait for the next proc). The wait is an ESTIMATE: an attack that can
--     fire it every 0.6 sec (ns.FV_HIT_GAP), so 4 sec at 15%;
--   * "(Approximately 1.10 procs per minute)": 20 sec x 1.10 / 60 of the time.
-- Not counted: a line with no cooldown or chance on it (TBC's and Classic's "chance to" lines),
-- a bonus that wears off with use ("the bonus is reduced by 17"), anything done to the target,
-- and a percent other than attack speed. Returns { [stat] = average amount } or nil; the names
-- are this table's, and each engine maps them to its own (ns.TBC_PROC_STAT, Whole.MISTS_WHILE;
-- Forever and Classic Era price "Proc <name>" as <name>).
ns.FV_HIT_GAP = 0.6
ns.FV_WHILE = {   -- wording, stat, second stat; a longer wording before the one inside it
  { "damage and healing done by magical spells and effects", "Spell Damage", "Healing Power" },
  { "healing done by spells", "Healing Power" }, { "damage done by spells", "Spell Damage" },
  { "spell power", "Spell Damage", "Healing Power" }, { "spell damage", "Spell Damage" },
  { "melee and ranged attack power", "Attack Power" }, { "attack power", "Attack Power" },
  { "critical strike rating", "Crit Rating" }, { "critical strike", "Crit Rating" },
  { "haste rating", "Haste Rating" }, { "haste", "Haste Rating" },
  { "mastery rating", "Mastery Rating" }, { "mastery", "Mastery Rating" },
  { "dodge rating", "Dodge Rating" }, { "dodge", "Dodge Rating" },
  { "parry rating", "Parry Rating" }, { "parry", "Parry Rating" },
  { "block value of your shield", "Block Value" },
  { "strength", "Strength" }, { "agility", "Agility" }, { "intellect", "Intellect" }, { "spirit", "Spirit" },
}
ns.fvWhile = function(low)
  if ns.locLines == nil then ns.locSetup() end
  if ns.locLines then
    local got = ns.locWhile(low)
    if got then return got end
  end
  local use = low:sub(1, 4) == "use:"
  local share
  local dur = tonumber(low:match("for (%d+) sec")) or tonumber(low:match("lasts (%d+) sec"))
  if not dur then return nil end
  if use then
    -- "(2 Min Cooldown)", and the game's own "(%s Cooldown)" with a time of two units in it:
    -- "(1 Min 30 Sec Cooldown)", "(1 Min, 30 Sec Cooldown)"
    local inner = low:match("%(([^%(%)]-) cooldown%)")
    if not inner then return nil end
    local cd = 0
    for n, unit in inner:gmatch("(%d+) (%a+)") do
      cd = cd + tonumber(n) * ((unit:sub(1, 3) == "min" and 60) or (unit:sub(1, 4) == "hour" and 3600)
        or (unit:sub(1, 2) == "hr" and 3600) or (unit:sub(1, 3) == "sec" and 1) or (unit:sub(1, 3) == "day" and 86400) or 0)
    end
    if cd <= 0 then return nil end
    share = math.min(1, dur / cd)
  else
    local pct, cd = low:match("%((%d+)%% chance, (%d+) sec cooldown%)")
    local rppm = low:match("approximately ([%d%.]+) procs per minute")
    if pct and tonumber(pct) > 0 then
      share = math.min(1, dur / (tonumber(cd) + ns.FV_HIT_GAP * 100 / tonumber(pct)))
    elseif tonumber(rppm) then
      share = math.min(1, dur * tonumber(rppm) / 60)
    else
      return nil
    end
  end
  if not (low:find("increas", 1, true) or low:find("grant", 1, true) or low:find("gain", 1, true)) then return nil end
  if low:find("reduc", 1, true) or low:find("lower", 1, true) or low:find("enem", 1, true) or low:find("target", 1, true) then
    return nil
  end
  local out
  local speed = low:match("attack speed by (%d+)%%")
  if speed then out = { Haste = tonumber(speed) * share } end
  local rest = low:gsub("%%", " percent")        -- a percent is no amount of a stat
  for _, w in ipairs(ns.FV_WHILE) do
    local a, b, n = rest:find(w[1] .. " by up to (%d[%d,]*)")
    if not a then a, b, n = rest:find(w[1] .. " by (%d[%d,]*)") end
    if not a then a, b, n = rest:find("(%d[%d,]*) " .. w[1]) end
    if a and rest:sub(b + 1, b + 8) ~= " percent" then
      n = tonumber((n:gsub(",", "")))
      if n then
        out = out or {}
        out[w[2]] = (out[w[2]] or 0) + n * share
        if w[3] then out[w[3]] = (out[w[3]] or 0) + n * share end
      end
      rest = rest:sub(1, a - 1) .. " " .. rest:sub(b + 1)
    end
  end
  return out
end
-- The same lines in the client's own language. No wording is read here: Tools/gen_line_data.py
-- takes every item effect text the English readers above and ns.fvProcBuff read (Blizzard's own
-- spell texts per language, wago.tools), and files the same text in each language under a number
-- made of its letters (ns.locKey: the letters only, "#" for a number, "#~" for a number of
-- seconds), with one letter per number saying what it is:
--   d how long, p the chance in percent, c the proc's own cooldown, r procs a minute, e extra
--   attacks, x nothing, a capital the amount of a stat (D.LINES.stats, "A" the first); "!" in
--   front: one extra attack that the line names without a number.
-- So a line is read only when it is letter for letter a text the generator has judged against
-- English, and every other line stays unread, as before. The cooldown of a "Use:" line is not
-- in the text: the game adds it in its own words, and it is read with the game's own strings.
ns.locEsc = function(s) return (s:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")) end
-- "(%d |4hour:hours; cooldown)" -> the text with each of its forms
ns.locForms = function(s)
  local out = { s }
  for _ = 1, 4 do
    local nxt, changed = {}, false
    for _, v in ipairs(out) do
      local a, b, forms = v:find("|4([^;]*);")
      if a then
        changed = true
        for form in (forms .. ":"):gmatch("([^:]*):") do nxt[#nxt + 1] = v:sub(1, a - 1) .. form .. v:sub(b + 1) end
      else
        nxt[#nxt + 1] = v
      end
    end
    out = nxt
    if not changed then break end
  end
  return out
end
ns.locSetup = function()
  local L = ns.Data and ns.Data.LINES
  local loc = type(rawget(_G, "GetLocale")) == "function" and GetLocale() or ""
  ns.locLines, ns.locStats = (L and L[loc]) or false, L and L.stats
  if ns.Data then ns.Data.LINES = nil end       -- the other languages are not kept
  if not ns.locLines then return end
  local function G(k)
    local v = rawget(_G, k)
    return type(v) == "string" and ns.lower(v) or nil
  end
  ns.locUse, ns.locEquip = G("ITEM_SPELL_TRIGGER_ONUSE"), G("ITEM_SPELL_TRIGGER_ONEQUIP")
  -- a cooldown in one unit has a string of its own ("(%d Min Cooldown)") ...
  local forms, units = {}, {}
  for _, e in ipairs({ { "ITEM_COOLDOWN_TOTAL_SEC", 1 }, { "ITEM_COOLDOWN_TOTAL_MIN", 60 },
                       { "ITEM_COOLDOWN_TOTAL_HOURS", 3600 }, { "ITEM_COOLDOWN_TOTAL_DAYS", 86400 } }) do
    for _, v in ipairs(ns.locForms(G(e[1]) or "")) do
      if v:find("%d", 1, true) then
        forms[#forms + 1] = { "^(.*)" .. (ns.locEsc(v):gsub("%%%%d", "(%%d+)")) .. "%s*$", e[2] }
      end
    end
  end
  -- ... and one of several units goes into "(%s Cooldown)" as numbers with the game's short units
  for _, e in ipairs({ { "SECONDS_ABBR", 1 }, { "MINUTES_ABBR", 60 }, { "HOURS_ABBR", 3600 }, { "DAYS_ABBR", 86400 },
                       { "D_SECONDS", 1 }, { "D_MINUTES", 60 }, { "D_HOURS", 3600 }, { "D_DAYS", 86400 },
                       { "INT_SPELL_DURATION_SEC", 1 }, { "INT_SPELL_DURATION_MIN", 60 },
                       { "INT_SPELL_DURATION_HOURS", 3600 }, { "INT_SPELL_DURATION_DAYS", 86400 } }) do
    for _, v in ipairs(ns.locForms(G(e[1]) or "")) do
      local w = v:gsub("%%d", ""):gsub("%s", ""):gsub("[%.,]+$", "")
      if w ~= "" and units[w] == nil then units[w] = e[2] end
    end
  end
  local total = G("ITEM_COOLDOWN_TOTAL") or ""
  local a, b = total:find("%s", 1, true)
  ns.locCdAny = a and ("^(.*)" .. ns.locEsc(total:sub(1, a - 1)) .. "(.-)" .. ns.locEsc(total:sub(b + 1)) .. "%s*$") or nil
  ns.locCdForms, ns.locUnits = forms, units
  -- a number of seconds, as the game writes one in a spell text ("%d sek.", "%d s", "%d秒")
  local sec = G("INT_SPELL_DURATION_SEC") or ""
  a, b = sec:find("%d", 1, true)
  if a then
    local after = sec:sub(b + 1)
    local last = after:byte(#after)
    -- a unit that ends in a plain letter must end there: "20 s" is seconds, "20 soins" is not
    ns.locSecTail = last ~= nil and last >= 97 and last <= 122
    ns.locSec = ns.locEsc(sec:sub(1, a - 1)) .. "(%d+)" .. ns.locEsc(after) .. (ns.locSecTail and "([^%l\128-\255])" or "")
  end
end
-- the cooldown at the end of a "Use:" line, in seconds, and the line without it
ns.locCooldown = function(s)
  for _, f in ipairs(ns.locCdForms or {}) do
    local rest, n = s:match(f[1])
    if rest then return rest, tonumber(n) * f[2] end
  end
  local rest, inner = nil, nil
  if ns.locCdAny then rest, inner = s:match(ns.locCdAny) end
  if not rest then return s, nil end
  local cd = 0
  for n, word in inner:gmatch("(%d+)%s*([^%d%s]+)") do
    local mult = ns.locUnits[(word:gsub("[%.,]+$", ""))]
    if not mult then return s, nil end
    cd = cd + tonumber(n) * mult
  end
  if cd <= 0 then return s, nil end
  return rest, cd
end
-- a line's letters and its numbers, in order
ns.locKey = function(s)
  local nums = {}
  s = s:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("[#~]", "")
  s = s:gsub("(%d)\194\160(%d%d%d)", "%1%2"):gsub("(%d)\226\128\175(%d%d%d)", "%1%2")   -- "3 236"
  if ns.locSec then
    if ns.locSecTail then s = (s .. " "):gsub(ns.locSec, "%1~%2") else s = s:gsub(ns.locSec, "%1~") end
  end
  s = s:gsub("%d[%d%.,]*", function(m)
    nums[#nums + 1] = (m:gsub("[%.,]+$", ""))
    return "#"
  end)
  return (s:gsub("[^%l#~\128-\255]", "")), nums
end
ns.locHash = function(s)
  local h = 5381
  for i = 1, #s do h = (h * 33 + s:byte(i)) % 4294967296 end
  return h
end
-- kind: "u" a Use line, "e" an Equip line, "h" what follows "Chance on hit:"; cd: a Use line's
-- cooldown. Returns { [stat] = average amount } (or nil) and the extra attacks (or nil).
ns.locRead = function(kind, body, cd)
  local key, nums = ns.locKey(body)
  local roles = ns.locLines[ns.locHash(kind .. key)]
  if not roles then return nil end
  local extra
  if roles:sub(1, 1) == "!" then extra, roles = 1, roles:sub(2) end
  if #roles ~= #nums then return nil end
  local dur, pct, pcd, rppm
  for i = 1, #nums do
    local r = roles:sub(i, i)
    if r == "r" then rppm = tonumber((nums[i]:gsub(",", ".")))
    elseif r ~= "x" then
      local n = tonumber((nums[i]:gsub("[%.,]", "")))
      if not n then return nil end
      nums[i] = n
      if r == "d" then dur = dur or n elseif r == "p" then pct = n elseif r == "c" then pcd = n
      elseif r == "e" then extra = n end
    end
  end
  local share
  if dur then
    if kind == "u" then
      share = cd and cd > 0 and math.min(1, dur / cd) or nil
    elseif kind == "e" then
      if pct and pct > 0 and pcd then share = math.min(1, dur / (pcd + ns.FV_HIT_GAP * 100 / pct))
      elseif rppm then share = math.min(1, dur * rppm / 60) end
    else
      share = math.min(1, dur * (ns.FV_PROCS_PER_MIN or 1) / 60)
    end
  end
  local out
  for i = 1, #nums do
    local b = roles:byte(i)
    if b >= 65 and b <= 90 then
      if not share then return nil end
      for name in ((ns.locStats and ns.locStats[b - 64]) or ""):gmatch("[^+]+") do
        out = out or {}
        out[name] = (out[name] or 0) + nums[i] * share
      end
    end
  end
  return out, extra
end
ns.locWhile = function(low)
  local u, e = ns.locUse, ns.locEquip
  if u and u ~= "" and low:sub(1, #u) == u then
    local body, cd = ns.locCooldown(low:sub(#u + 1))
    if not cd then return nil end
    return (ns.locRead("u", body, cd))
  elseif e and e ~= "" and low:sub(1, #e) == e then
    return (ns.locRead("e", low:sub(#e + 1)))
  end
  return nil
end
-- The same for a whole item (Mists, whose stats come from the item-stats call and not from its
-- lines): what its tooltip's lines give for a while, or false. Remembered once the item has loaded.
ns.whileSeen = {}
ns.whileOf = function(link)
  local x = ns.whileSeen[link]
  if x ~= nil then return x end
  scanTip:SetOwner(UIParent, "ANCHOR_NONE")
  scanTip:ClearLines()
  if not pcall(scanTip.SetHyperlink, scanTip, link) then return false end
  local n = scanTip:NumLines()
  x = false
  for i = 2, n do
    local fs = _G["StatCapScanTipTextLeft" .. i]
    local text = fs and fs:GetText()
    if type(text) == "string" and not (issecretvalue and issecretvalue(text)) then
      for name, v in pairs(ns.fvWhile(ns.lower(text)) or {}) do
        x = x or {}
        x[name] = (x[name] or 0) + v
      end
    end
  end
  if n >= 2 then ns.whileSeen[link] = x end
  return x
end
ns.TBC_PROC_STAT = { Strength = "strength", Agility = "agility", Intellect = "intellect", Spirit = "spirit",
  ["Attack Power"] = "ap", ["Spell Damage"] = "spellPower", ["Healing Power"] = "healing", ["Haste Rating"] = "haste",
  ["Crit Rating"] = "crit", ["Dodge Rating"] = "dodge", ["Block Value"] = "blockValue" }
-- the rows of the reckoning under an upgrade line (ns.AddWhy), by the engine's stat keys
ns.TBC_ROW = { strength = "Strength", agility = "Agility", stamina = "Stamina", intellect = "Intellect", spirit = "Spirit",
  ap = "Attack Power", crit = "Crit", hit = "Hit", expertise = "Expertise", haste = "Haste", armor = "Armor",
  armorPen = "Armor Pen", defense = "Defense", dodge = "Dodge", parry = "Parry", block = "Block",
  blockValue = "Block Value", resilience = "Resilience", spellPower = "Spell Power", healing = "Healing",
  spellHit = "Spell Hit", spellCrit = "Spell Crit", spellHaste = "Spell Haste", mp5 = "MP5" }
ns.TBC_STRIKES = {
  ["WARRIOR/Arms"] = 12, ["WARRIOR/Fury"] = 5, ["PALADIN/Retribution"] = 14,
  ["ROGUE/Assassination"] = 10, ["ROGUE/Combat"] = 12, ["ROGUE/Subtlety"] = 9,
  ["SHAMAN/Enhancement"] = 8,
  ["HUNTER/Beast Mastery"] = 4, ["HUNTER/Marksmanship"] = 6, ["HUNTER/Survival"] = 6,
}

-- FALLBACK ONLY since 1.1.14. These patterns are English, which is exactly the
-- bug: on any other client not one of them matched, so every item scored as if
-- it had no stats at all and the whole gear compare was meaningless. The stats
-- now come from GetItemStats (below), which is keyed on ITEM_MOD_* names that
-- never change with language. This pass is kept for the one case that route
-- cannot serve: an item whose data the client has not cached yet, where
-- GetItemStats returns nothing and the tooltip may still have something.
-- Written with Pawn's "#" convention in mind - if these ever need to work in
-- other languages, they become a per-locale table rather than more code.
local PARSE = {
  { "improves hit rating by (%d+)",                    "hit" },
  { "increases hit rating by (%d+)",                   "hit" },
  { "%+(%d+) hit rating",                              "hit" },
  { "improves spell hit rating by (%d+)",              "spellHit" },
  { "%+(%d+) spell hit rating",                        "spellHit" },
  { "improves critical strike rating by (%d+)",        "crit" },
  { "increases critical strike rating by (%d+)",       "crit" },
  { "%+(%d+) critical strike rating",                  "crit" },
  { "improves spell critical strike rating by (%d+)",  "spellCrit" },
  { "increases attack power by (%d+)",                 "ap" },
  { "%+(%d+) attack power",                            "ap" },
  { "expertise rating by (%d+)",                       "expertise" },
  { "%+(%d+) expertise rating",                        "expertise" },
  { "improves haste rating by (%d+)",                  "haste" },
  { "%+(%d+) haste rating",                            "haste" },
  { "%+(%d+) strength",                                "strength" },
  { "%+(%d+) agility",                                 "agility" },
  { "%+(%d+) stamina",                                 "stamina" },
  { "%+(%d+) intellect",                               "intellect" },
  { "%+(%d+) spirit",                                  "spirit" },
  { "spells and effects by up to (%d+)",               "spellPower" },
  { "increases healing done by up to (%d+)",           "healing" },
  { "%+(%d+) healing",                                 "healing" },
  { "improves spell haste rating by (%d+)",            "spellHaste" },
  { "%+(%d+) spell haste rating",                      "spellHaste" },
  { "%+(%d+) spell critical strike rating",            "spellCrit" },
  { "(%d+) mana per 5 sec",                            "mp5" },
  { "increases defense rating by (%d+)",               "defense" },
  { "%+(%d+) defense rating",                          "defense" },
  { "%+(%d+) dodge rating",                            "dodge" },
  { "block value of your shield by (%d+)",             "blockValue" },
  { "%+(%d+) block value",                             "blockValue" },
}

-- The same lines, built from the CLIENT'S OWN wordings. The tooltip has to stay
-- the stat source here, so this is the only way it can speak another language.
-- The game uses two shapes, both harvested with /stc globals on 2.5.6:
--   "Improves hit rating by %s."  - the Equip: effect lines
--   "%c%d Agility"                - base stats and gems, i.e. "+22 Agility"
-- Gems and enchants also use the bare stat NAME ("+10 Hit Rating"), so the
-- _SHORT globals earn a pattern too - except for the five base stats, whose long
-- form already IS the "+N Name" shape and would otherwise count twice.
-- Two shapes from other clients, read off their GlobalStrings (wago.tools, 9 Dec 2026):
-- positional specifiers ("%1$c%2$d Beweglichkeit", deDE) and the sign in the middle of the
-- line ("민첩성 %c%d" = "민첩성 +3", koKR), where the sign is not part of the number.
local function statPattern(fmt)
  if type(fmt) ~= "string" then return nil end
  local p = ns.lower(fmt):gsub("%%%d+%$", "%%")
  p = p:gsub("%%c%%d", "\2"):gsub("%%d", "\1"):gsub("%%s", "\1")
  p = p:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
  return (p:gsub("\2", "[%%+%%-]?([%%d,]+)"):gsub("\1", "([%%d,]+)"))
end

-- Keeping each global's trailing period matters: it is what stops the plain
-- attack-power line from also swallowing "Increases attack power by 40 in Cat,
-- Bear, ... forms only", which the hand-written English patterns did count.
local STAT_GLOBALS = {
  { "hit",        { "ITEM_MOD_HIT_RATING", "ITEM_MOD_HIT_MELEE_RATING" }, { "ITEM_MOD_HIT_RATING_SHORT" } },
  { "spellHit",   { "ITEM_MOD_HIT_SPELL_RATING" },      { "ITEM_MOD_HIT_SPELL_RATING_SHORT" } },
  { "crit",       { "ITEM_MOD_CRIT_RATING", "ITEM_MOD_CRIT_MELEE_RATING" }, { "ITEM_MOD_CRIT_RATING_SHORT" } },
  { "spellCrit",  { "ITEM_MOD_CRIT_SPELL_RATING" },     { "ITEM_MOD_CRIT_SPELL_RATING_SHORT" } },
  { "ap",         { "ITEM_MOD_ATTACK_POWER" },          { "ITEM_MOD_ATTACK_POWER_SHORT" } },
  { "expertise",  { "ITEM_MOD_EXPERTISE_RATING" },      { "ITEM_MOD_EXPERTISE_RATING_SHORT" } },
  { "haste",      { "ITEM_MOD_HASTE_RATING", "ITEM_MOD_HASTE_MELEE_RATING" }, { "ITEM_MOD_HASTE_RATING_SHORT" } },
  { "spellHaste", { "ITEM_MOD_HASTE_SPELL_RATING" },    { "ITEM_MOD_HASTE_SPELL_RATING_SHORT" } },
  { "spellPower", { "ITEM_MOD_SPELL_DAMAGE_DONE", "ITEM_MOD_SPELL_POWER" },
                  { "ITEM_MOD_SPELL_DAMAGE_DONE_SHORT", "ITEM_MOD_SPELL_POWER_SHORT" } },
  { "healing",    { "ITEM_MOD_SPELL_HEALING_DONE" },    { "ITEM_MOD_SPELL_HEALING_DONE_SHORT" } },
  { "mp5",        { "ITEM_MOD_MANA_REGENERATION" },     { "ITEM_MOD_POWER_REGEN0_SHORT" } },
  { "defense",    { "ITEM_MOD_DEFENSE_SKILL_RATING" },  { "ITEM_MOD_DEFENSE_SKILL_RATING_SHORT" } },
  { "dodge",      { "ITEM_MOD_DODGE_RATING" },          { "ITEM_MOD_DODGE_RATING_SHORT" } },
  { "blockValue", { "ITEM_MOD_BLOCK_VALUE" },           { "ITEM_MOD_BLOCK_VALUE_SHORT" } },
  { "strength",   { "ITEM_MOD_STRENGTH" } },
  { "agility",    { "ITEM_MOD_AGILITY" } },
  { "stamina",    { "ITEM_MOD_STAMINA" } },
  { "intellect",  { "ITEM_MOD_INTELLECT" } },
  { "spirit",     { "ITEM_MOD_SPIRIT" } },
}

-- One tooltip line's stats, added to t. Where two wordings read the same words, the longer one
-- wins and the shorter one is not counted: Russian's own "%c%d к силе" (Strength) is the start of
-- "+2 к силе атаки" (Attack Power), which used to count as both. Wordings that do not overlap
-- ("+3 Hit Rating and +3 Agility") all count. A wording may carry a second stat for its second
-- number: the old "+10/10 STR/STA" names both stats in one run of text, which two wordings cannot.
ns.ReadStatLine = function(low, patterns, t)
  local hits = {}
  for i, p in ipairs(patterns) do
    local s, e, n, n2 = low:find(p[1])
    if s and n then hits[#hits + 1] = { s, e, n, p[2], i, p[3] and n2, p[3] } end
  end
  if #hits > 1 then
    table.sort(hits, function(a, b)
      if a[2] - a[1] ~= b[2] - b[1] then return a[2] - a[1] > b[2] - b[1] end
      return a[5] < b[5]
    end)
  end
  local taken = {}
  for _, h in ipairs(hits) do
    local free = true
    for _, k in ipairs(taken) do
      if h[1] <= k[2] and k[1] <= h[2] then free = false; break end
    end
    if free then
      taken[#taken + 1] = h
      -- stat "": a wording of something not counted (ranged attack power, ...) - it only keeps
      -- a shorter wording inside it from reading those words
      if h[4] ~= "" then t[h[4]] = (t[h[4]] or 0) + (tonumber((h[3]:gsub(",", ""))) or 0) end
      if h[6] then t[h[7]] = (t[h[7]] or 0) + (tonumber((h[6]:gsub(",", ""))) or 0) end
    end
  end
  return t
end

local PARSE_LOCALE, LINES = {}, {}
do
  local covered, seen = {}, {}
  -- One pattern once: two globals with the same wording in some language must not count
  -- the same line twice.
  local function add(p, stat, stat2)
    if seen[p] then return end
    seen[p] = true
    PARSE_LOCALE[#PARSE_LOCALE + 1] = { p, stat, stat2 }
    covered[stat] = true
    if stat2 then covered[stat2] = true end
  end
  for _, entry in ipairs(STAT_GLOBALS) do
    local stat = entry[1]
    for _, g in ipairs(entry[2] or {}) do
      local p = statPattern(rawget(_G, g))
      if p then add(p, stat) end
    end
    for _, g in ipairs(entry[3] or {}) do
      local name = rawget(_G, g)
      if type(name) == "string" and name ~= "" then
        add("%+([%d,]+) " .. ns.lower(name):gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"), stat)
      end
    end
  end
  -- Gems and enchants: their tooltip line is the enchantment's own name, which other
  -- languages do not build from the short stat names ("+30 au score de toucher", "적중도 +30").
  -- D.ENCHANT_LINES has them per language, read off Blizzard's enchantment names by
  -- Tools/gen_locale_data.py. A wording the patterns above already read is not added again.
  -- English has a list too: its short names ("Hit (Spell)", "Bonus Damage") are not the gem
  -- names' words ("+8 Spell Hit Rating", "+12 Spell Damage").
  local loc = rawget(_G, "GetLocale") and GetLocale()
  if loc == "enGB" then loc = "enUS" end
  for _, t in ipairs(D and D.ENCHANT_LINES and D.ENCHANT_LINES[loc or ""] or {}) do
    local sample = ns.lower(t[1]):gsub("#", "7")
    local read = ns.ReadStatLine(sample, PARSE_LOCALE, {})
    local stats = t[3] and 2 or 1
    for _ in pairs(read) do stats = stats - 1 end
    if not (stats == 0 and read[t[2]] == 7 and (not t[3] or read[t[3]] == 7)) then
      add((ns.lower(t[1]):gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"):gsub("#", "([%%d,]+)")), t[2], t[3])
    end
  end
  -- Any stat the client had no wording for keeps its English pattern rather than
  -- silently dropping out. Per stat, so nothing can be counted from both lists.
  for _, p in ipairs(PARSE) do
    if not covered[p[2]] then PARSE_LOCALE[#PARSE_LOCALE + 1] = p end
  end

  -- Line shapes that are not stat formats: the two conditional lines to skip,
  -- the empty-socket names, and the bare "1048 Armor" line.
  local function prefixOf(fmt, fallback)
    local head = type(fmt) == "string" and (fmt:match("^(.-)%%s") or fmt) or nil
    head = head and head:gsub("%s+$", "")
    if not head or head == "" then return fallback end
    return ns.lower(head):gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
  end
  LINES.socketBonus = "^" .. prefixOf(rawget(_G, "ITEM_SOCKET_BONUS"), "socket bonus")
  LINES.setBonus = "^%(%d+%)%s*" .. prefixOf(rawget(_G, "ITEM_SET_BONUS"), "set:")
  -- Keep the socket's COLOUR, not just the fact that there is a hole: the advice
  -- line below has to name a red gem for a red socket.
  LINES.sockets = {}
  for _, g in ipairs({ { "EMPTY_SOCKET_RED", "red" }, { "EMPTY_SOCKET_YELLOW", "yellow" },
                       { "EMPTY_SOCKET_BLUE", "blue" }, { "EMPTY_SOCKET_META", "meta" },
                       { "EMPTY_SOCKET_PRISMATIC", "prismatic" } }) do
    local v = rawget(_G, g[1])
    if type(v) == "string" then LINES.sockets[ns.lower(v)] = g[2] end
  end
  -- "1048 Armor" and "39 Block" from the client's own templates: other languages put the
  -- number last ("Armure : 1048", "Броня: 1048") or between words ("%s點護甲", "%d의 피해 방어").
  local function lineOf(fmt, fallback)
    if type(fmt) ~= "string" or not fmt:find("%%[ds]") then return fallback end
    local p = ns.lower(fmt):gsub("%%%d+%$", "%%"):gsub("%%[ds]", "\1")
    p = p:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
    return "^" .. p:gsub("\1", "([%%d,%%.]+)") .. "$"
  end
  local armor = rawget(_G, "RESISTANCE0_NAME") or rawget(_G, "ARMOR")
  LINES.armor = lineOf(rawget(_G, "ARMOR_TEMPLATE"),
    "^([%d,]+) " .. (type(armor) == "string" and ns.lower(armor) or "armor") .. "$")
  LINES.block = lineOf(rawget(_G, "SHIELD_BLOCK_TEMPLATE"), "^(%d+) block$")
end

local function statTableFromTooltip(link, patterns)
  local diag = patterns ~= nil     -- /stc stats reads with patterns of its own: it judges nothing
  patterns = patterns or PARSE_LOCALE
  local t = {}
  if type(link) ~= "string" then return t end
  scanTip:SetOwner(UIParent, "ANCHOR_NONE")
  scanTip:ClearLines()
  if not pcall(scanTip.SetHyperlink, scanTip, link) then return t end
  local english = (patterns == PARSE)
  if ns.fxUnread and link and not diag then ns.fxUnread[link] = false end
  for i = 2, scanTip:NumLines() do   -- skip line 1 (the item name)
    local fs = _G["StatCapScanTipTextLeft" .. i]
    local text = fs and fs:GetText()
    if text then
      local low = ns.lower(text)
      local fx = ns.fxLine and link and not diag and ns.fxLine(low)
      local was = fx and ns.fxSum(t)
      -- Skip CONDITIONAL lines - stats you don't actually have by equipping this item:
      --   "Socket Bonus: +6 Attack Power"  -> only pays out once the right gems are in
      --                                       (and the empty-socket credit below already
      --                                       accounts for the holes; counting both double-dips)
      --   "(2) Set: Increases attack power by 40." -> needs 2+ pieces of the set; a single
      --                                       tier piece would otherwise score the whole set
      local skip
      if english then
        skip = low:find("socket bonus", 1, true) ~= nil or low:match("^%(%d+%) set")
      else
        skip = low:match(LINES.socketBonus) ~= nil or low:match(LINES.setBonus) ~= nil
      end
      -- a line that gives a stat only for a while counts the average (ns.fvWhile), never the
      -- full amount as if it were the item's own
      local awhile = not skip and ns.fvWhile and ns.fvWhile(low)
      if awhile then
        for name, v in pairs(awhile) do
          local stat = ns.TBC_PROC_STAT[name]
          if stat then t[stat] = (t[stat] or 0) + v end
        end
      elseif not skip then ns.ReadStatLine(low, patterns, t) end
      -- EMPTY sockets show as "Blue Socket" / "Yellow Socket" / etc. (a filled socket
      -- shows the gem's stat line instead, which the patterns above already count).
      local socketColor
      if english then socketColor = low:match("^(%a+) socket$")
      else socketColor = LINES.sockets[low] end
      if socketColor then
        t.__sockets = (t.__sockets or 0) + 1
        t.__socketColors = t.__socketColors or {}
        t.__socketColors[socketColor] = (t.__socketColors[socketColor] or 0) + 1
      end
      -- Base lines: "1048 Armor" / "39 Block". Whole numbers, so any grouping mark goes
      -- ("1.048" or "1,048" alike).
      local armor = low:match(english and "^([%d,]+) armor$" or LINES.armor)
      if armor then t.armor = (t.armor or 0) + (tonumber((armor:gsub("[,%.]", ""))) or 0) end
      local block = low:match(english and "^(%d+) block$" or LINES.block)
      if block then t.blockValue = (t.blockValue or 0) + (tonumber((block:gsub("[,%.]", ""))) or 0) end
      if fx and ns.fxSum(t) == was and not ns.fxProcRead(low) then ns.fxUnread[link] = true end
    end
  end
  return t
end

-- LAST RESORT ONLY - see the measurement note on statTable below. GetItemStats
-- is keyed on ITEM_MOD_* names that never change with language, which is why it
-- looked like the answer to the whole localisation problem; on 2.5.6 it simply
-- does not carry enough of the item to score one.
-- Deliberately NOT reading EMPTY_SOCKET_* here: on 2.5.6 those keys count every
-- socket the item has, filled or not, so they cannot answer "how many sockets
-- are still empty" - which is the only thing the score wants to know.
-- TBC reports mp5 one short of what the item says (verified against
-- CharacterStatsTBC, which corrects the same stat the same way).
local MP5_KEYS = { ITEM_MOD_POWER_REGEN0_SHORT = true, ITEM_MOD_MANA_REGENERATION_SHORT = true }

local GetStats = (C_Item and C_Item.GetItemStats) or GetItemStats

local function statTableFromStats(link)
  local t, any = {}, false
  if type(link) ~= "string" or type(GetStats) ~= "function" then return t, false end
  local ok, stats = pcall(GetStats, link)
  if not ok or type(stats) ~= "table" then return t, false end
  for key, val in pairs(stats) do
    if type(val) == "number" then
      local mapped = KEYMAP[key]
      if mapped then
        if MP5_KEYS[key] then val = val + 1 end
        t[mapped] = (t[mapped] or 0) + val
        any = true
      end
    end
  end
  return t, any
end

-- MEASURED 2026-08-16 on 2.5.6, and it settles the question the code comment
-- above the parser was warning about all along: on this client GetItemStats
-- returns the item's BASE stats only. Across 17 equipped items, strength,
-- agility, stamina and armor matched the tooltip exactly - and:
--   * hit and crit rating came back 0 on every item that carries them as an
--     "Equip: Improves ... rating by N" effect (9 and 6 items respectively),
--   * attack power came back consistently ONE low (37 vs 38, 29 vs 30, ...),
--     the same off-by-one this client has on mp5,
--   * socketed gems contributed nothing,
--   * EMPTY_SOCKET_* counted ALL sockets, gems in them or not, so trusting it
--     would have paid the empty-socket bonus on fully gemmed gear.
-- So the tooltip stays the source of truth here and GetItemStats is only a
-- last resort for an item the tooltip had nothing for. Making it primary would
-- have quietly under-scored most raid gear on every client, English included.
local function statTable(link)
  local seen = ns.seen and ns.seen.stats
  local t = seen and link and ns.Recall(seen, link)
  if t then return t end
  t = statTableFromTooltip(link)
  if next(t) ~= nil then
    if seen and link and not (ns.scanBusy and ns.scanBusy()) then
      ns.Remember(seen, link, t, ns.printOf(t) + 1000 * scanTip:NumLines())
    end
    return t
  end
  return (statTableFromStats(link))
end

-- An empty socket is worth roughly one standard gem for your role. Without this,
-- a gemmed equipped item always beats a better item with empty sockets.
local SOCKET_GEM = {
  melee   = { stat = "strength",  amount = 8 },   -- Bold (+8 Str)
  meleeDW = { stat = "agility",   amount = 8 },   -- Delicate (+8 Agi)
  ranged  = { stat = "agility",   amount = 8 },
  caster  = { stat = "spellPower", amount = 12 }, -- Runed (+12 SpDmg)
  healer  = { stat = "healing",   amount = 22 },  -- Teardrop (+22 Heal)
  tank    = { stat = "stamina",   amount = 15 },  -- Solid (+15 Stam)
  tankDruid = { stat = "agility", amount = 8 },
}

local function effWeight(stat, w, role, s)
  if not w or w == 0 then return 0 end
  -- Cap-gating is based on your LIVE hit/expertise vs the +3-boss caps. This is correct
  -- at every level: below cap (leveling) hit counts full; at cap (raid) it's near-zero.
  if stat == "hit" then
    local cur = (role == "ranged") and s.rangedHitTotal or s.meleeHitTotal
    local cap = (role == "ranged") and s.capRangedHit or s.capMeleeHit
    if cur < cap then return w end
    -- Past the special cap: worthless for most, but a dual-wielder's auto-attacks
    -- keep missing until 28% (25% with a weapon-skill racial), so hit retains
    -- ~40% of its value there.
    if s.dualWield and role ~= "ranged" and cur < s.capWhiteDW then
      return 0.4 * w
    end
    return 0.05 * w
  elseif stat == "spellHit" then
    return (s.spellHitTotal >= D.CAP.spellHitPct) and (0.05 * w) or w
  elseif stat == "expertise" then
    return (s.expertiseSkill >= s.capExpertise) and (0.05 * w) or w
  elseif stat == "defense" then
    return (s.defenseSkill >= D.CAP.tankDefenseSkill) and (0.1 * w) or w
  end
  return w
end

-- "Classes: Paladin" is a hard lock the item API never shows: Veteran's Scaled
-- is plain plate to GetItemInfoInstant and paladin-only in reality. The line
-- exists only in the tooltip, and it is localized - so the pattern comes from
-- the client's own ITEM_CLASSES_ALLOWED global, and the player's class name
-- from UnitClass, which answers in the same language. Cached per item id.
local classLockTip = CreateFrame("GameTooltip", "StatCapClassLockTip", nil, "GameTooltipTemplate")
classLockTip:SetOwner(UIParent, "ANCHOR_NONE")
local classLockCache = {}
local function ClassLocked(link)
  local id = link and tonumber(link:match("item:(%d+)"))
  if not id then return false end
  local c = classLockCache[id]
  if c ~= nil then return c end
  local pat = fromGlobal(rawget(_G, "ITEM_CLASSES_ALLOWED"))
  if not pat then classLockCache[id] = false; return false end
  -- The class list sits at the END of its line, and fromGlobal's non-greedy
  -- capture would match the empty string there - anchor it or lock everyone out.
  pat = pat .. "$"
  classLockTip:ClearLines()
  classLockTip:SetHyperlink(link)
  -- An item the client has not cached yet renders a near-empty tooltip; caching
  -- "not locked" off that would freeze the wrong answer for the whole session.
  -- Answer false for now and ask again next hover, when the lines are there.
  if classLockTip:NumLines() < 2 then return false end
  local locked = false
  for i = 2, classLockTip:NumLines() do
    local fs = _G["StatCapClassLockTipTextLeft" .. i]
    local txt = fs and fs:GetText()
    local list = txt and txt:match(pat)
    if list then
      local me = UnitClass("player")   -- localized, same language as the line
      locked = not list:find(me, 1, true)
      break
    end
  end
  classLockCache[id] = locked
  return locked
end

-- Is this piece a LOWER armor class than what the player prefers (mail on plate, etc.)?
-- Below 40 nothing is off-type: plate/mail upgrades don't exist yet, you wear what drops.
local function offTypeArmor(link)
  local _, playerClass = UnitClass("player")
  local prefRank = CLASS_ARMOR[playerClass or ""]
  if not prefRank or (UnitLevel("player") or 1) < 40 then return false end
  -- classID/subclassID, not itemType/subType: those two are translated as well.
  local _, _, _, equipLoc, _, classID, subclassID = GetItemInfoInstant(link)
  if classID ~= ARMOR_CLASS_ID or not ARMOR_SLOTS[equipLoc] then return false end
  local itemRank = ARMOR_RANK[subclassID]
  return itemRank ~= nil and itemRank < prefRank
end

-- NOTE: the old 10% off-type haircut (armorMult) is GONE. Since 1.1.8 armor has an
-- explicit weight, so the armor loss of going off-type is already priced in - the
-- multiplier double-counted it, and (worse) penalized the EQUIPPED item as baseline,
-- making any same-armor-class candidate look ~10% better than it was. Found via a
-- real case: plate tank shoulders scored +2% over strictly better leather DPS
-- shoulders on a Fury. Users who never want off-type suggested have /stc armor.

-- gemmed = score the item as it WOULD be with a standard gem in every empty
-- socket. Off (the default) scores it as it is right now.
--
-- Empty sockets used to be credited at 70% of a gem in the one and only score,
-- and that was the wrong shape of answer, not the wrong number. Your equipped
-- item is scored with its REAL gems - they are printed in its tooltip - while a
-- candidate was credited for gems you do not own. The two sides were measured
-- differently and 70% just split the difference. It let a tank leg with three
-- empty sockets read as a 37% upgrade for a Fury warrior on the strength of
-- three rubies that were still in the auction house.
--
-- At a loot roll you cannot gem it first, so the honest question is "what
-- happens if I equip this now" and an empty socket is worth nothing yet. The
-- gemmed number is still computed - it is genuinely useful - but it is shown
-- beside the verdict instead of hidden inside it.
-- offhand: the item sits (or would sit) in the off hand, which strikes for half damage, so
-- its weapon DPS counts half there (talents that raise it are not read).
-- parts, sign: a table that takes each stat's points (times sign) under the name the reckoning
-- shows it by (ns.TBC_ROW), as ns.ForeverItemScore does - the new item with +1, the worn with -1.
local function scoreItem(link, role, weights, s, gemmed, offhand, parts, sign)
  local t = statTable(link)
  local score = 0
  local function part(row, pts)
    if parts and pts ~= 0 then parts[row] = (parts[row] or 0) + sign * pts end
  end
  if t then
    for stat, val in pairs(t) do
      -- Only real, numeric stats are scored. The __ keys are bookkeeping the
      -- socket scan leaves behind (__sockets is a count, __socketColors is a
      -- TABLE), and multiplying one of those by a weight is how the bag view
      -- of a Baganator user goes blank. Type-check rather than name-check, so
      -- the next piece of bookkeeping cannot repeat it.
      if type(val) == "number" and stat:sub(1, 2) ~= "__" then
        score = score + val * effWeight(stat, weights[stat], role, s)
        part(ns.TBC_ROW and ns.TBC_ROW[stat] or stat, val * effWeight(stat, weights[stat], role, s))
      end
    end
    -- 0.7, and it is not a fudge any more. The dishonest part was that the
    -- credit was ONE-SIDED - your gear scored with its real gems, a candidate
    -- credited for gems you do not own - and that nothing said the number
    -- assumed gems at all. Both are fixed above and in the verdict line.
    -- What is left for the discount to price is real: you do not own them yet,
    -- and SOCKET_GEM assumes the BEST gem in every hole, which nobody actually
    -- does - people gem for the socket bonus, or buy the cheaper cut. Full
    -- value read 58% on a leg that is worth about 37%, and 37% is the number
    -- that survives a look at the item.
    local g = gemmed and t.__sockets and SOCKET_GEM[role]
    if g then
      score = score + t.__sockets * g.amount * 0.7 * effWeight(g.stat, weights[g.stat], role, s)
      part("Gems", t.__sockets * g.amount * 0.7 * effWeight(g.stat, weights[g.stat], role, s))
    end
  end
  -- weapon DPS, only for the slot this role actually attacks with
  local equipLoc = select(4, GetItemInfoInstant(link))
  local dpsSlot
  if role == "ranged" then dpsSlot = RANGED_WEAPONS[equipLoc]
  else dpsSlot = MELEE_WEAPONS[equipLoc] end
  if dpsSlot and (weights.weaponDPS or 0) > 0 then
    local dps = getWeaponDPS(link)
    if dps then
      -- its speed, for the hand the spec's strikes are made with, and what its "Chance on hit:"
      -- deals (in either hand, for its full damage): counted as on Forever and Classic Era
      local add, buff = 0, nil
      if ns.weaponExtras then
        dps, add, buff = ns.weaponExtras(link, dps, curCtx.strikes, equipLoc, role == "ranged", offhand, nil, curCtx.daggers)
      end
      score = score + (dps * (offhand and 0.5 or 1) + add) * weights.weaponDPS
      part("Weapon damage", dps * (offhand and 0.5 or 1) * weights.weaponDPS)
      part("Chance on hit", add * weights.weaponDPS)
      for name, v in pairs(buff or {}) do      -- what its proc gives for a while, at the stat's weight
        local stat = ns.TBC_PROC_STAT[name]
        if stat then
          score = score + v * effWeight(stat, weights[stat], role, s)
          part(ns.TBC_ROW and ns.TBC_ROW[stat] or stat, v * effWeight(stat, weights[stat], role, s))
        end
      end
    end
  end
  return score
end

------------------------------------------------------------------------
-- RETAIL gear scoring. Item level dominates (as it should - primary stat and
-- stamina scale with it); secondaries are weighted by the spec's priority order.
-- Uses C_Item.GetItemStats (retail API) instead of tooltip parsing.
------------------------------------------------------------------------
local RETAIL_MOD = {
  ITEM_MOD_CRIT_RATING_SHORT    = "Crit",
  ITEM_MOD_HASTE_RATING_SHORT   = "Haste",
  ITEM_MOD_MASTERY_RATING_SHORT = "Mastery",
  ITEM_MOD_VERSATILITY          = "Versatility",
}

-- Current retail spec data, cached in curCtx (false = detected "no data")
local function retailSpecSD()
  if curCtx.retailSd ~= nil then return curCtx.retailSd or nil end
  local _, class = UnitClass("player")
  local rc = D.retail and D.retail.classes and D.retail.classes[class]
  local specName
  local idx = safe(GetSpecialization)
  if idx and type(GetSpecializationInfo) == "function" then
    local sid, name = safe(GetSpecializationInfo, idx)
    specName = RetailSpecKey(sid, name)
  end
  local sd = rc and specName and rc.specs and rc.specs[specName] or nil
  if ns.OwnOrder then sd = ns.OwnOrder(sd, class, specName) end
  curCtx.retailSd = sd or false
  return sd
end

-- The stats an item gives, in points: the primary at 1, the secondaries by the spec's
-- order, stamina a little. Item level is in here through the stats it buys - it used
-- to be scored on its own as well (ilvl x 10), which made every item weigh about the
-- same and is no measure of how much stronger it makes you. Returns the score and
-- the primary stat it carries, which the whole character needs to find its own base.
-- parts, sign: a table that takes each stat's points (times sign), for the reckoning the
-- tooltip shows - the new item with +1, the one it replaces with -1.
local function retailItemScore(link, sd, parts, sign)
  local score, prim = 0, 0
  local stats = ns.itemStats and ns.itemStats(link) or safe((C_Item and C_Item.GetItemStats) or GetItemStats, link)
  if type(stats) == "table" then
    if sd.primary == "Strength" then prim = stats.ITEM_MOD_STRENGTH_SHORT
    elseif sd.primary == "Agility" then prim = stats.ITEM_MOD_AGILITY_SHORT
    else prim = stats.ITEM_MOD_INTELLECT_SHORT end
    prim = tonumber(prim) or 0
    score = score + prim * 1.0
    if parts and prim ~= 0 then parts[sd.primary] = (parts[sd.primary] or 0) + sign * prim end
    -- Secondary weights by priority rank: #1 = 0.82, #2 = 0.64, #3 = 0.46, #4 = 0.28
    local w = {}
    for i, st in ipairs(sd.stats or {}) do w[st] = 1.0 - i * 0.18 end
    for key, statName in pairs(RETAIL_MOD) do
      local v = stats[key]
      if v and w[statName] then
        score = score + v * w[statName]
        if parts then parts[statName] = (parts[statName] or 0) + sign * v * w[statName] end
      end
    end
    score = score + num(stats.ITEM_MOD_STAMINA_SHORT) * 0.05
    if parts then parts.Stamina = (parts.Stamina or 0) + sign * num(stats.ITEM_MOD_STAMINA_SHORT) * 0.05 end
  end
  return score, prim
end

------------------------------------------------------------------------
-- THE WHOLE CHARACTER (every client from 1.3.0; Forever since 1.2.1).
-- An upgrade's percent is how much stronger the item makes YOU: its gain as a
-- share of everything you have - all you wear plus your own base stats - not of
-- the item it replaces. Measured against the old item, a weak slot inflated
-- everything: a low-level item read +100% and small slots shouted BIG while
-- moving the character a fraction of a percent. Rounded to a tenth here, once,
-- so the tooltip line, the badge and their steps all read the same number.
------------------------------------------------------------------------
local Whole = {}   -- one local for the lot: the main chunk is at Lua's 200-local limit
do
  local lastPrimaries
  -- The five primaries off the character sheet, Strength to Spirit. In combat the sheet
  -- can turn secret: keep the last one read, and before there is one say nothing - a
  -- hidden sheet counted as zero would shrink the character to its gear again.
  function Whole.sheet()
    local out = {}
    for i = 1, 5 do
      local ok, _, v = pcall(UnitStat, "player", i)
      if not ok or (issecretvalue and issecretvalue(v)) then v = nil end
      v = tonumber(v) or (lastPrimaries and lastPrimaries[i])
      if v == nil then return nil end
      out[i] = v
    end
    lastPrimaries = out
    return out
  end

  function Whole.share(delta, total)
    if not delta or not total or total <= 0 then return nil end
    return math.floor(delta / total * 1000 + 0.5) / 10
  end

  -- The worn item is never its own upgrade: hovered on the character panel, a ring
  -- read as an upgrade over its weaker twin in the other ring slot.
  function Whole.worn(link, slots)
    for _, slot in ipairs(slots) do
      if GetInventoryItemLink("player", slot) == link then return true end
    end
    return false
  end
end

Whole.RETAIL_PRIMARY = { Strength = 1, Agility = 2, Intellect = 4 }   -- UnitStat's order

-- TBC's reckoning: the same scoring once more, the new item added and the worn ones in `slots`
-- taken away, in the version the line's percent is of - with the sockets filled when the line
-- says "once gemmed" (the rule of shownPct). The rows then add up to that percent.
function Whole.tbcWhy(r, link, slots, offhand, total, score, role, weights, s)
  local gem = (r.pctGemmed and r.pct and r.pctGemmed > r.pct + 0.1) and true or false
  local parts, against = {}, {}
  score(link, role, weights, s, gem, offhand, parts, 1)
  for _, slot in ipairs(slots) do
    local eq = GetInventoryItemLink("player", slot)
    if eq then
      score(eq, role, weights, s, gem, slot == 17, parts, -1)
      against[#against + 1] = GetItemInfo(eq) or "?"
    end
  end
  r.why = Whole.whyRows(parts, total, against)
end

-- The rows of a reckoning (ns.AddWhy shows them): each stat's points as a percent of the whole
-- character, to the nearest tenth, the biggest first; what it was measured against by name.
function Whole.whyRows(parts, total, against)
  local why = { vs = #against > 0 and table.concat(against, " + ") or nil, rows = {} }
  for stat, pts in pairs(parts) do
    local pct = pts / total * 1000
    pct = (pct >= 0 and math.floor(pct + 0.5) or math.ceil(pct - 0.5)) / 10
    if pct ~= 0 then why.rows[#why.rows + 1] = { stat, pct } end
  end
  table.sort(why.rows, function(a, b)
    if math.abs(a[2]) ~= math.abs(b[2]) then return math.abs(a[2]) > math.abs(b[2]) end
    return a[1] < b[1]
  end)
  return why
end

-- Retail weapon damage. A Strength or Agility spec's strikes scale with attack power, and the
-- game adds the weapon to it: six attack power per point of weapon DPS, which is six points of
-- the main stat. With a weapon in each hand it is (main hand + half the off hand) x 2/3 x 6.
-- So the hands are valued together, as the pair they are: a new off-hand also changes what the
-- main hand gives. Until 24 Dec 2026 none of it was counted, and a weapon read at about a
-- quarter of what it is worth. An Intellect spec casts: its weapon is its stats.
Whole.RETAIL_WEAPON_AP = 6
function Whole.retailDps(link, sd)
  if not link or (sd.primary ~= "Strength" and sd.primary ~= "Agility") then return nil end
  local loc = select(4, GetItemInfoInstant(link))
  if not (MELEE_WEAPONS[loc] or RANGED_WEAPONS[loc]) then return nil end
  local stats = ns.itemStats and ns.itemStats(link) or safe((C_Item and C_Item.GetItemStats) or GetItemStats, link)
  local dps = type(stats) == "table" and stats.ITEM_MOD_DAMAGE_PER_SECOND_SHORT
  if issecretvalue and issecretvalue(dps) then dps = nil end
  return tonumber(dps) or getWeaponDPS(link)
end
function Whole.retailWeapon(mh, oh)
  if oh then return ((mh or 0) + oh / 2) * (2 / 3) * Whole.RETAIL_WEAPON_AP end
  return (mh or 0) * Whole.RETAIL_WEAPON_AP
end
-- Retail: the worn gear scored as above, plus the primary stat the character has
-- without it. Counted again only when a worn item, the sheet or the spec changes.
function Whole.retail(sd)
  local eff = Whole.sheet()
  if not eff then return nil end
  local idx = Whole.RETAIL_PRIMARY[sd.primary] or 4
  local key = { tostring(sd), eff[idx] }
  for slot = 1, 18 do key[#key + 1] = GetInventoryItemLink("player", slot) or "" end
  key = table.concat(key, ";")
  local c = curCtx.wholeRetail
  if c and c.key == key then return c.total end
  local gear, wornPrim = 0, 0
  for slot = 1, 18 do
    local l = slot ~= 4 and GetInventoryItemLink("player", slot)   -- not the shirt
    if l then
      local sc, prim = retailItemScore(l, sd)
      gear, wornPrim = gear + sc, wornPrim + prim
    end
  end
  local total = gear + math.max(0, eff[idx] - wornPrim)
    + Whole.retailWeapon(Whole.retailDps(GetInventoryItemLink("player", 16), sd),
                         Whole.retailDps(GetInventoryItemLink("player", 17), sd))
  curCtx.wholeRetail = { key = key, total = total }
  return total
end

-- Retail has had no ranged slot since Warlords: bows, guns and crossbows are
-- two-handers that sit in the main hand, wands are one-handers there. Slot 18
-- is always empty on a modern client, so the old map sent a level-4 vendor gun
-- to "BIG UPGRADE (empty slot)" on a rogue wearing two 259 daggers (Shhz,
-- 15 Sep 2026). A two-hander must beat main-hand + off-hand COMBINED - the rule
-- the classic path already has - with one retail twist: a Titan's Grip warrior
-- already holding two of them is comparing for ONE slot, like a one-hander.
-- Returns the slots to look at and whether their scores are summed.
local function retailTwoHander(link)
  local _, _, _, loc, _, classID, subclassID = GetItemInfoInstant(link)
  if loc == "INVTYPE_2HWEAPON" then return true end
  if not RANGED_WEAPONS[loc] then return false end
  return not (classID == WEAPON_CLASS_ID and subclassID == W.WAND)
end
local function retailSlots(link, equipLoc)
  if RANGED_WEAPONS[equipLoc] and not retailTwoHander(link) then
    equipLoc = "INVTYPE_WEAPONMAINHAND"      -- a wand is a main-hand one-hander here
  end
  local mh = GetInventoryItemLink("player", 16)
  local oh = GetInventoryItemLink("player", 17)
  local mhTwoHander = mh and retailTwoHander(mh)
  if equipLoc == "INVTYPE_2HWEAPON" or RANGED_WEAPONS[equipLoc] then
    if oh and mhTwoHander then return { 16, 17 }, false end   -- Titan's Grip: replaces the weaker one
    return { 16, 17 }, true                                    -- takes both hands, must beat both
  end
  if mhTwoHander and not oh then
    -- The off-hand is not free: the two-hander is silently occupying it. An
    -- off-hand item means giving up the 2H entirely - a loadout decision, so
    -- stay silent rather than shout "BIG UPGRADE (empty slot)" at every shield
    -- a hunter or a staff caster hovers. A one-hander competes with the 2H
    -- itself, never with the "empty" slot.
    if equipLoc == "INVTYPE_SHIELD" or equipLoc == "INVTYPE_WEAPONOFFHAND"
       or equipLoc == "INVTYPE_HOLDABLE" then return nil end
    if equipLoc == "INVTYPE_WEAPON" or equipLoc == "INVTYPE_WEAPONMAINHAND" then return { 16 }, false end
  end
  return SLOTMAP[equipLoc], false
end

local function retailEvalItem(link)
  if type(GetItemInfoInstant) ~= "function" then return nil end
  local sd = retailSpecSD()
  if not sd then return nil end
  local equipLoc = select(4, GetItemInfoInstant(link))
  if not equipLoc then return nil end
  if not SLOTMAP[equipLoc] then return nil end
  if cannotEquip(link) or ClassLocked(link) then return nil end
  local slots, combined = retailSlots(link, equipLoc)
  if not slots or Whole.worn(link, slots) then return nil end
  local name = GetItemInfo(link) or (link:match("%[(.-)%]")) or "item"
  local itemScore = retailItemScore(link, sd)
  -- What it competes with: both hands together, or the weaker of two slots. Of two that
  -- score the same, an empty one wins. "Empty" means no item at all: a worn item that
  -- scores nothing for this spec is still worn, and replacing it is no empty slot.
  -- Weapon damage is the hands together, before and after (Whole.retailWeapon).
  local newDps = Whole.retailDps(link, sd)
  local mhDps = Whole.retailDps(GetInventoryItemLink("player", 16), sd)
  local ohDps = Whole.retailDps(GetInventoryItemLink("player", 17), sd)
  local before = Whole.retailWeapon(mhDps, ohDps)
  local delta, empty, best, weapon
  if combined then
    local eqScore = 0
    empty = true
    for _, slot in ipairs(slots) do
      local eqLink = GetInventoryItemLink("player", slot)
      if eqLink then eqScore, empty = eqScore + retailItemScore(eqLink, sd), false end
    end
    weapon = newDps and Whole.retailWeapon(newDps) - before or 0
    delta = itemScore - eqScore + weapon
  else
    for _, slot in ipairs(slots) do
      local eqLink = GetInventoryItemLink("player", slot)
      local sc = eqLink and retailItemScore(eqLink, sd) or 0   -- empty slot scores 0
      local after = before
      if slot == 16 and newDps then after = Whole.retailWeapon(newDps, ohDps)
      elseif slot == 17 then after = Whole.retailWeapon(mhDps, newDps) end
      local d = itemScore - sc + (after - before)
      if not delta or d > delta or (d == delta and not eqLink) then delta, empty, best, weapon = d, not eqLink, slot, after - before end
    end
  end
  local total = Whole.retail(sd)
  local share = Whole.share(delta, total)
  if not share then return nil end
  -- The reckoning: the same scoring once more, the new item added and the worn one taken
  -- away, and the two hands' weapon damage as the one row it is.
  local parts, against = {}, {}
  retailItemScore(link, sd, parts, 1)
  for _, slot in ipairs(combined and slots or { best }) do
    local eqLink = GetInventoryItemLink("player", slot)
    if eqLink then
      retailItemScore(eqLink, sd, parts, -1)
      against[#against + 1] = GetItemInfo(eqLink) or (eqLink:match("%[(.-)%]")) or "item"
    end
  end
  if weapon and weapon ~= 0 then parts["Weapon damage"] = weapon end
  return { name = name, delta = delta, share = share, pct = (not empty) and share or nil,
           why = Whole.whyRows(parts, total, against) }
end

-- The whole character on the classic engine (TBC): everything worn, scored with the
-- live cap-aware weights, plus the five primaries the character has without that gear
-- (the sheet minus what the worn items give). Counted again only when something it is
-- made of changes: a worn item, a stat on the sheet, the caps, the role or its weights.
-- (/stc calib still logs the share next to each verdict, for reading off later.)
Whole.CLASSIC_PRIMARY = { "strength", "agility", "stamina", "intellect", "spirit" }   -- UnitStat's order
local function CharTotalScore(role, weights, s)
  local eff = Whole.sheet()
  if not eff then return nil end
  local key = { role or "", tostring(weights), s.meleeHitTotal or 0, s.rangedHitTotal or 0,
    s.spellHitTotal or 0, s.expertiseSkill or 0, s.defenseSkill or 0, table.concat(eff, ",") }
  for slot = 1, 18 do key[#key + 1] = GetInventoryItemLink("player", slot) or "" end
  key = table.concat(key, ";")
  local c = curCtx.charTotal
  if c and c.key == key then return c.total end
  local gear, worn = 0, {}
  for slot = 1, 18 do
    local l = slot ~= 4 and GetInventoryItemLink("player", slot)   -- not the shirt
    if l then
      gear = gear + (scoreItem(l, role, weights, s, false, slot == 17) or 0)
      local t = statTable(l) or {}
      for _, stat in ipairs(Whole.CLASSIC_PRIMARY) do
        if type(t[stat]) == "number" then worn[stat] = (worn[stat] or 0) + t[stat] end
      end
    end
  end
  local own = 0
  for i, stat in ipairs(Whole.CLASSIC_PRIMARY) do
    own = own + math.max(0, eff[i] - (worn[stat] or 0)) * effWeight(stat, weights[stat], role, s)
  end
  curCtx.charTotal = { key = key, total = gear + own }
  return gear + own
end

local calibSeen = {}
local function CalibLog(link, equipLoc, r, role, weights, s)
  if not (StatCapDB and StatCapDB.calib) or not r then return end
  local log = StatCapDB.pctlog
  if not log then log = {}; StatCapDB.pctlog = log end
  if #log >= 500 or calibSeen[link] then return end   -- cap: SavedVariables is not a landfill
  calibSeen[link] = true
  local total = CharTotalScore(role, weights, s)
  local function r1(v) return v and math.floor(v * 10 + 0.5) / 10 or nil end
  log[#log + 1] = { n = r.name, loc = equipLoc, d = math.floor((r.delta or 0) + 0.5),
    ps = r1(r.pct), psg = r1(r.pctGemmed),
    pt = (total and total > 0) and r1((r.delta or 0) / total * 100) or nil,
    when = date("%m-%d %H:%M") }
end

local function evalItem(link)
  -- Forever and Era judge with the same engine (the FOREVER path): Vanilla item budgets on
  -- the spec's stat list. Era's refresh hands it Era's list in ns.fvSd (1.3.0).
  if FOREVER or ns.ERA then return ns.ForeverEvalItem and ns.ForeverEvalItem(link) or nil end
  if MISTS then return Whole.mistsEval(link) end   -- see the MISTS path (1.3.0)
  if RETAIL then return retailEvalItem(link) end
  if not curCtx.role or type(GetItemInfoInstant) ~= "function" then return nil end
  local equipLoc = select(4, GetItemInfoInstant(link))   -- instant: works even uncached
  if not equipLoc then return nil end
  local slots = SLOTMAP[equipLoc]
  if not slots then return nil end
  -- Armor you cannot equip at all is not an upgrade of any size: stay silent
  -- everywhere (no verdict, no badge, no number), not just in strict mode.
  if cannotEquip(link) or ClassLocked(link) then return nil end
  -- At max level the KIND of weapon is a build decision, and GearCoach's data
  -- names each spec's kinds. Three answers: YOUR kind -> judged on stats as
  -- always; ANOTHER spec's kind -> shown as that spec's business (its icon and
  -- the bare percent, none of our tier icons, no badge); NO spec's kind (a
  -- dagger, for a warrior) -> silence. Below max level nothing is gated, and
  -- without GearCoach nothing changes.
  local offspecIcon
  if type(_G.GearCoach_WeaponSpecInfo) == "function"
     and (UnitLevel("player") or 1) >= (GetMaxPlayerLevel and GetMaxPlayerLevel() or 70) then
    local classID, subclassID = select(6, GetItemInfoInstant(link))
    if classID == WEAPON_CLASS_ID then
      local kind, sicon = _G.GearCoach_WeaponSpecInfo(subclassID)
      if kind == nil then return nil end
      if kind == "other" then offspecIcon = sicon or "" end
    end
  end
  -- Strict armor filter (/stc armor): hide off-type armor entirely instead of the
  -- default soft penalty. Requested by users who never want cloth/leather suggested.
  if StatCapDB and StatCapDB.armorStrict and offTypeArmor(link) then return nil end
  local name = GetItemInfo(link) or (link and link:match("%[(.-)%]")) or "item"
  local role = curCtx.role
  local s = ReadStats()
  local weights = curCtx.weights or {}
  local itemScore = scoreItem(link, role, weights, s)
  -- Second pass with every empty socket filled, on BOTH sides of every
  -- comparison below, so "gemmed" compares two fully-gemmed items rather than
  -- your real gear against a candidate's wishful thinking.
  local itemGem = scoreItem(link, role, weights, s, true)
  -- The gain as a share of the whole character (CharTotalScore), not of the old item;
  -- nil over an empty slot, where the verdict says "empty slot" instead of a number.
  local total = CharTotalScore(role, weights, s)
  if not total or total <= 0 then return nil end
  local function pctOf(item, eq, empty)
    if empty then return nil end
    return Whole.share(item - eq, total)
  end

  -- A two-hander occupies BOTH weapon slots: equipping it means giving up whatever is in
  -- the off-hand (a second weapon for a dual-wielder, a shield for a tank, a held item for
  -- a caster). So it must beat main-hand + off-hand COMBINED, not just the main-hand. This
  -- is why a 2H is (correctly) NOT an upgrade for a dual-wielding Fury warrior/rogue/etc.
  if equipLoc == "INVTYPE_2HWEAPON" then
    if Whole.worn(link, { 16 }) then return nil end
    local eqScore, eqGem, vsNames = 0, 0, {}
    for _, slot in ipairs({16, 17}) do
      local eqLink = GetInventoryItemLink("player", slot)
      if eqLink then
        eqScore = eqScore + scoreItem(eqLink, role, weights, s, false, slot == 17)
        eqGem = eqGem + scoreItem(eqLink, role, weights, s, true, slot == 17)
        vsNames[#vsNames + 1] = GetItemInfo(eqLink) or "?"
      end
    end
    local bothEmpty = #vsNames == 0
    local r = { name = name, delta = itemScore - eqScore, share = Whole.share(itemScore - eqScore, total),
      pct = pctOf(itemScore, eqScore, bothEmpty), pctGemmed = pctOf(itemGem, eqGem, bothEmpty),
      vsName = (#vsNames > 0) and table.concat(vsNames, " + ") or "empty slot",
      offspec = offspecIcon }
    if Whole.tbcWhy then Whole.tbcWhy(r, link, { 16, 17 }, false, total, scoreItem, role, weights, s) end
    CalibLog(link, equipLoc, r, role, weights, s)
    return r
  end

  -- An EMPTY slot scores 0, so anything usable is (correctly) an upgrade for it.
  -- For two-slot types (rings/trinkets) we compare against the weakest of the two.
  -- Off-hand items while a TWO-HANDER is equipped: the "empty" off-hand is not
  -- actually free - equipping this means giving up the 2H entirely. That's a
  -- loadout decision, not a 1:1 comparison, so we stay silent instead of
  -- shouting "BIG UPGRADE (empty slot)" at every shield a 2H user hovers.
  if equipLoc == "INVTYPE_SHIELD" or equipLoc == "INVTYPE_WEAPONOFFHAND"
     or equipLoc == "INVTYPE_HOLDABLE" then
    local mh = GetInventoryItemLink("player", 16)
    if mh then
      local mhLoc = select(9, GetItemInfo(mh))
      if mhLoc == "INVTYPE_2HWEAPON" then return nil end
    end
  end

  -- A one-hander while a two-hander is equipped: the off-hand isn't free either
  -- (same reasoning as above), so compare against the 2H itself - never against
  -- the "empty" slot the 2H is silently occupying.
  if equipLoc == "INVTYPE_WEAPON" or equipLoc == "INVTYPE_WEAPONMAINHAND" then
    local mh = GetInventoryItemLink("player", 16)
    if mh and select(9, GetItemInfo(mh)) == "INVTYPE_2HWEAPON" then
      slots = { 16 }
    end
  end

  if Whole.worn(link, slots) then return nil end
  -- The slot where it gains most: for a ring the weaker ring, for a one-hander while dual
  -- wielding the main hand (its DPS in full) or the off hand (half). Of two equal gains an
  -- empty slot wins: the new ring goes there and nothing is given up.
  local best, vsLink
  for _, slot in ipairs(slots) do
    local eqLink = GetInventoryItemLink("player", slot)
    local off = slot == 17
    local mine = (off and scoreItem(link, role, weights, s, false, true)) or itemScore
    local d = mine - (eqLink and scoreItem(eqLink, role, weights, s, false, off) or 0)
    if not best or d > best.d or (d == best.d and not eqLink) then
      local mineGem = (off and scoreItem(link, role, weights, s, true, true)) or itemGem
      best = { d = d, item = mine, eq = mine - d, itemGem = mineGem, slot = slot,
               eqGem = eqLink and scoreItem(eqLink, role, weights, s, true, off) or 0 }
      vsLink = eqLink
    end
  end
  local r = { name = name, delta = best.d, share = Whole.share(best.d, total),
    pct = pctOf(best.item, best.eq, not vsLink), pctGemmed = pctOf(best.itemGem, best.eqGem, not vsLink),
    vsName = vsLink and (GetItemInfo(vsLink) or "?") or "empty slot",
    offspec = offspecIcon }
  if Whole.tbcWhy then Whole.tbcWhy(r, link, { best.slot }, best.slot == 17, total, scoreItem, role, weights, s) end
  CalibLog(link, equipLoc, r, role, weights, s)
  return r
end

-- THE number, for every surface. An item with empty sockets is judged on what
-- it becomes once they are filled. This lives in one place on purpose: the
-- badge on the item and the verdict in its tooltip must never name different
-- tiers for the same thing, and they would drift the moment each picked its own.
local function shownPct(r)
  if not r then return nil end
  -- a tenth of the whole character: the smallest step the line can show
  if r.pctGemmed and r.pct and r.pctGemmed > r.pct + 0.1 then return r.pctGemmed, true end
  return r.pct, false
end

-- The two steps of the upgrade ladder - BIG (the skull) and strong (amber) - and the
-- floors, in the units the percent is measured in: the whole character, on every client
-- since 1.3.0 (Forever since 1.2.1; before that the item in the slot, BIG from 25% and
-- strong from 10%). One item moves that number far less, and the steps are set for that
-- scale on purpose - worked out on Forever, checked on the other clients by dump:
--   BIG from 5%: the item alone adds a twentieth of everything the list values - about
--     what one average slot carries on a fully geared character. A staff with +3 Intellect
--     and +2 Stamina over a plain one is 5.6% for a level-8 mage.
--   strong from 2%: a clear step, still one of many. A robe with +2 Intellect and +1
--     Spirit over a plain one is 4.1% for that mage, a cloak with +1 Intellect 1.7%.
--   a line from above 0.5%: below it the gain is inside the scoring's own coarseness (two
--     stats one rank apart on the list), so it stays quiet - six armor on that mage is
--     0.05%, Black Wolf Bracers over Bandsaw Wristbands for a level-21 tank under 0.5%.
-- The worn gear in these examples is real (Oct and Nov 2026) and the numbers are the
-- engine's own; the steps are not taken from a log of play.
-- floors: the four choices of "Flag upgrades above", by the value the menu saves, so a
-- choice made on the old scale keeps its place on this one.
ns.FV = { big = 5, strong = 2, notice = 0.5, floors = { [1] = 0.5, [5] = 1, [10] = 2, [25] = 5 } }
function ns.UpgradeSteps()
  return ns.FV.big, ns.FV.strong
end

-- How small an upgrade is still worth mentioning. Presentation only: the score
-- is unchanged, this is just how low StatCap will open its mouth. Someone in
-- raid gear wants 10%+ and nothing else; someone levelling wants every scrap.
-- Same reason as shownPct for living in one place - the badge and the tooltip
-- must agree on what counts, or an item gets a badge and no verdict.
local function badgeFloor()
  local choice = (StatCapDB and StatCapDB.minUpgrade) or 1
  return ns.FV.floors[choice] or ns.FV.notice
end

-- Whether an upgrade of p clears the player's floor. A floor never hides a
-- skull: that percent is rounded to a tenth, so an item can land exactly on the BIG step,
-- and "big upgrades only" must still show it.
function ns.ClearsFloor(p)
  if p > badgeFloor() then return true end
  return p >= ns.FV.big
end

-- An empty slot: anything worth a line fills it, and BIG says so - one point of score, as
-- always. Also any gain that would get a line over a worn item, so an empty
-- slot never reads quieter than a junk one: a cloak with +1 Intellect is 1.7% of a level-8
-- mage, a fraction of one point. A ring with one Stamina (0.3%) still gets nothing.
function ns.EmptyWorthIt(r)
  if (r.delta or 0) > 1 then return true end
  return r.share ~= nil and r.share > ns.FV.notice
end

-- Upgrade % for a bag item vs equipped (nil if not an upgrade); cached per link
local function bagUpgradePct(link, list)
  -- list: asked by the panel's list of upgrades, which has its own switch (/stc bags) and is
  -- not turned off with the badges
  if not link or not (list or StatCapDB.bagBadge) then return nil end
  if not curCtx.role and not RETAIL and not ns.ERA and not MISTS then return nil end
  local c = bagCache[link]
  if c == nil then
    local r
    if ns.Guard then
      r = ns.Guard("badge", evalItem, link)
      if ns.faulted then return nil end      -- a fault is no answer: nothing is kept, the badge is asked again
    else
      r = evalItem(link)
    end
    local p = shownPct(r)
    -- pct == nil with a positive gain means the slot is EMPTY -> big upgrade
    -- our badges mark YOUR build's gear; another spec's weapon gets only its
    -- tooltip line, never a glowing icon in your bags
    local up = r and not r.offspec and ((p and ns.ClearsFloor(p)) or (p == nil and ns.EmptyWorthIt(r)))
    c = up and (p or 100) or false
    bagCache[link] = c
    if ns.bagR then ns.bagR[link] = r end   -- the list shows the same reading; it is not made twice
  end
  return c or nil
end

-- Verdict label + colours (hex for panel, r,g,b for tooltip)
-- Upgrades by their step; an item that is no upgrade a quiet grey line; non-comparable nothing (nil)
-- Colour scale: green arrow = solid upgrade, gold arrow = strong (2%+ overall),
-- PURPLE SKULL = BIG upgrade (5%+ overall, or an empty slot) - it kills your old
-- item. The steps live in ns.UpgradeSteps, shared with the badge.
local function verdictOf(r)
  -- Icon size is configurable (/stc icon N, default 14); the skull stays 2px bigger.
  local sz = (StatCapDB and StatCapDB.iconSize) or 14
  -- The badge on bags and quest rewards is a "+", so the tooltip says "+" too.
  -- It used to be a gold arrow texture in BOTH upgrade tiers, which meant the
  -- green tier drew a gold icon next to green text - the one place the two
  -- surfaces disagreed. A plain glyph also takes the line's colour, which an
  -- inline texture cannot: |T has no tint, so a green "+" was never possible
  -- as an image. The glow and the pulse stay behind on the badge; a tooltip
  -- line is static text and nothing can animate inside it.
  local UP_PLUS  = "+ "
  local UP_SKULL = "|TInterface\\TargetingFrame\\UI-TargetingFrame-Skull:" .. (sz + 2) .. ":" .. (sz + 2) .. ":0:2|t "
  if r.notUsable or r.noEquip then return nil end
  -- Another spec's weapon: the verdict reads exactly as always - same words,
  -- same tiers, same colours - but that spec's ICON opens the line (icon, never
  -- a spec name in text), and OUR tier icon steps to the END of it. Order on an
  -- offspec line: [spec-icon] WORDS (+%) [our icon]. On your own gear the line
  -- is untouched: [our icon] WORDS (+%).
  local specIc = ""
  if r.offspec and r.offspec ~= "" then
    specIc = "|T" .. r.offspec .. ":" .. sz .. ":" .. sz .. ":0:2|t "
  end
  -- Adams kald: our tier icon closes EVERY verdict line - own gear included.
  -- [spec-icon if offspec] WORDS (+%) [our icon].
  local function order(ownIc, body)
    return specIc .. body .. "  " .. ownIc
  end
  -- An item with empty sockets is judged on what it becomes once they are
  -- filled - that is the version you will actually wear, and nobody leaves
  -- sockets empty. So the headline number is the GEMMED comparison, at full
  -- gem value: the 70% discount that used to sit here was an attempt to be
  -- half-honest about an assumption that was never stated out loud.
  --
  -- Stating it costs one word and makes the discount unnecessary. Both sides
  -- of the comparison are scored fully gemmed, so it stays a fair fight rather
  -- than your real gear against a candidate's wishful thinking - which is what
  -- the old one-sided credit actually was.
  local p, assumesGems = shownPct(r)
  local gem = assumesGems and "   |cff8d8279(once gemmed)|r" or ""
  if p == nil then
    if ns.EmptyWorthIt(r) then
      return order(UP_SKULL, "BIG UPGRADE  (empty slot)"), "bf5aff", 0.75, 0.35, 1
    end
    return nil
  end
  -- Not an upgrade: an item the engine has judged and found no better than what you wear says
  -- so, quietly and in grey (Adam's pick, 24 Dec 2026: sheet N4, option 1), so "worse" can be
  -- told from "not judged". With the loss as a number, unless it rounds to nothing. Never for
  -- another spec's weapon, and never for what you wear (evalItem names no verdict there).
  -- /stc down turns the line off. The fourth return tells the callers it is no upgrade.
  if p <= 0 then
    if r.offspec or r.quietDown or (StatCapDB and StatCapDB.down == false) then return nil end
    if not r.share or math.abs(p) < 0.05 then return "Not an upgrade", "9d9d9d", 0.62, 0.62, 0.62, "down" end
    return string.format("Not an upgrade  (%.1f%% overall)", math.max(p, -999)), "9d9d9d", 0.62, 0.62, 0.62, "down"
  end
  -- The floor comes BEFORE the tiers, not after: a 15% item reaches the gold
  -- branch and returns from there, so a floor checked further down would never
  -- see it and "only tell me about 25%+" would silently do nothing.
  if not ns.ClearsFloor(p) then return nil end
  local big, strong = ns.UpgradeSteps()
  -- The percent is of the whole character, so the line says so, to a tenth:
  -- "+1.7% overall". (The fallback is the old slot percent, which nothing sets now.)
  local num = r.share and string.format("+%.1f%% overall", math.min(p, 999))
    or string.format("+%d%%", math.min(math.floor(p + 0.5), 999))
  if p >= big then
    return order(UP_SKULL, "BIG UPGRADE  (" .. num .. ")" .. gem), "bf5aff", 0.75, 0.35, 1
  end
  -- Amber, not Blizzard's own gold (ffd100): the strong tier must not wear the
  -- same colour as every highlighted line the client itself draws.
  if p >= strong then
    return order(UP_PLUS, "UPGRADE  (" .. num .. ")" .. gem), "ffb020", 1, 0.69, 0.13
  end
  -- No condition left to test: the floor above already sent everything smaller
  -- home, so anything still here is an upgrade worth naming.
  -- Mint, not equip-green (00ff00): the solid tier drowned between the
  -- client's own "Equip:" lines in exactly the colour we used to borrow.
  return order(UP_PLUS, "UPGRADE  (" .. num .. ")" .. gem), "40ff9a", 0.25, 1, 0.6
end

-- Add our verdict to any item tooltip so the player notices without opening the panel.
-- IMPORTANT: append the line SYNCHRONOUSLY (no C_Timer / no extra tt:Show). The tooltip
-- sizes itself once, right after this hook returns, so a line added here is part of that
-- first layout -> no resize, no flicker. A deferred AddLine + Show grows the tooltip a
-- frame later, which makes it "jump" (and fights comparison/shopping-tooltip addons).
-- We guard on link so a re-fire for the same item on the same tooltip won't double-add.
-- "(once gemmed)" promises a number without saying what to put in the holes.
-- This says it: the gem this ROLE wants for each empty socket, swapping the
-- yellow pick for the hit gem while you are still under the cap - the same
-- rule the GEMS window follows, applied to the item you are looking at.
local function BelowHitCap(role, s)
  if role == "caster" then return s.spellHitTotal < D.CAP.spellHitPct end
  if role == "ranged" then return s.rangedHitTotal < s.capRangedHit end
  if role == "melee" or role == "meleeDW" then return s.meleeHitTotal < s.capMeleeHit end
  return false
end

-- Which gem belongs in a socket of each colour, for the player's role right now.
local function GemPicks(link)
  if RETAIL or MISTS or ns.ERA then return nil end
  local role = curCtx and curCtx.role
  local list = role and D.GEMS and D.GEMS[role]
  if not list then return nil end
  local t = statTable(link)
  local cols = t and t.__socketColors
  if not cols then return nil end
  local below = BelowHitCap(role, ReadStats())
  -- Quality 4 = epic. Everything below it (and anything the client has not
  -- cached yet, which reports nil) is treated as gear on the way to something
  -- better, so it is pointed at the affordable stone.
  local quality = select(3, GetItemInfo(link))
  local epicItem = (quality or 0) >= 4
  local picks, any = {}, false
  for color in pairs(cols) do
    -- A prismatic socket takes any gem, so it gets the primary-stat pick.
    local want = (color == "prismatic") and "red" or color
    for _, e in ipairs(list) do
      -- e.label marks the alternative rows (the honor gem); the first plain
      -- entry of a colour is the recommendation.
      if e.color == want and not e.label then
        local nm, id = e.name, e.id
        if e.hitName and below then nm, id = e.hitName, e.hitId end
        -- The gem's tier follows the ITEM's tier, not the player's wallet:
        -- an epic piece is worth the epic stone, anything below it gets the
        -- rare cut of the same gem. Recommending a 500g Crimson Spinel for a
        -- blue you replace next week is advice nobody can afford to take.
        if not epicItem then
          local rareNm, rareId
          if e.hitName and below then rareNm, rareId = e.hitRare, e.hitRareId
          else rareNm, rareId = e.rare, e.rareId end
          if rareNm then nm, id = rareNm, (rareId or id) end
        end
        picks[color] = { name = nm, icon = id and GetItemIcon and GetItemIcon(id) or nil }
        any = true
        break
      end
    end
  end
  return any and picks or nil
end

-- Put the recommendation where the question is asked: on the socket's own line,
-- in the tooltip's empty right-hand column. No extra lines, no icons, no words
-- beyond the gem's name - the tooltip already says "Red Socket", we just answer
-- it. Applied on every fresh tooltip because the client rebuilds the lines.
-- Font strings are reused across every item the tooltip shows, so a line we
-- shrank for a gem name would keep the small font on the NEXT item's "Speed
-- 1.50". Remember what we changed and hand it back before touching anything.
local shrunk = {}
local function RestoreHintFonts()
  for fs, f in pairs(shrunk) do
    if f[1] then pcall(fs.SetFont, fs, f[1], f[2], f[3]) end
    shrunk[fs] = nil
  end
end

local function ApplyGemHints(tt, link, worthGemming)
  RestoreHintFonts()
  -- Own switch in the minimap menu, on unless turned off (nil = on, so nobody
  -- who never opens the menu misses the feature).
  if StatCapDB and StatCapDB.gemHints == false then return end
  -- Only where there is something to gem FOR. Naming a gem on every socketed
  -- item in the world - vendor junk, auction browsing, gear you will never
  -- wear - is noise, and the hint means "if you take this, fill it with X".
  if not worthGemming then return end
  local picks = GemPicks(link)
  if not picks then return end
  local base = tt.GetName and tt:GetName()
  if not base then return end
  local sz = (StatCapDB and StatCapDB.iconSize) or 14
  for i = 2, tt:NumLines() do
    local left = _G[base .. "TextLeft" .. i]
    local text = left and left:GetText()
    if text then
      local low = ns.lower(text)
      local color = low:match("^(%a+) socket$") or LINES.sockets[low]
      local pick = color and picks[color]
      if pick then
        local right = _G[base .. "TextRight" .. i]
        if right then
          -- The gem's own icon leads; its name follows in a smaller font so it
          -- reads as a caption rather than another line of tooltip text. A
          -- tooltip line has a fixed height, so the caption sits beside the
          -- icon - underneath it would overlap the socket line below.
          local font, fsize, flags = right:GetFont()
          if font then
            shrunk[right] = { font, fsize, flags }
            pcall(right.SetFont, right, font, math.max((fsize or 12) - 3, 8), flags)
          end
          local ic = pick.icon and ("|T" .. pick.icon .. ":" .. sz .. ":" .. sz .. ":0:0|t ") or ""
          right:SetText(ic .. pick.name)
          right:SetTextColor(0.4, 1, 0.72)   -- the Coach mint, quietly
          right:Show()
        end
      end
    end
  end
end

-- The reckoning under the upgrade line: what the item was measured against, and what each
-- stat adds or takes, in the same percent of the whole character. Shown while Shift is held
-- (the key that opens the comparison too), always, or never: /stc why steps through the three.
ns.AddWhy = function(tt, r, link, resize)
  local why = r and r.why
  if not why or #why.rows == 0 or tt.scWhy == link then return end
  local mode = StatCapDB and StatCapDB.why
  if mode == "off" or not (mode == "always" or (IsShiftKeyDown and IsShiftKeyDown())) then return end
  tt.scWhy = link
  tt:AddLine("against " .. (why.vs or "an empty slot"), 0.6, 0.6, 0.6)
  local other = 0
  for i, row in ipairs(why.rows) do
    if i <= 6 then
      local up = row[2] > 0
      tt:AddDoubleLine("  " .. row[1], string.format("%+.1f%%", row[2]), 0.8, 0.8, 0.8, up and 0.25 or 1, up and 1 or 0.35, up and 0.4 or 0.35)
    else other = other + row[2] end
  end
  if other ~= 0 then
    tt:AddDoubleLine("  the rest", string.format("%+.1f%%", other), 0.8, 0.8, 0.8, 0.8, 0.8, 0.8)
  end
  if resize then tt:Show() end
end

-- Does the item have an effect line at all? (Mists and retail: see ns.fxUnread.)
ns.fxAny = function(link)
  local seen = ns.seen.fx
  local kept = ns.Recall(seen, link)
  if kept ~= nil then return kept end
  scanTip:SetOwner(UIParent, "ANCHOR_NONE")
  scanTip:ClearLines()
  if not pcall(scanTip.SetHyperlink, scanTip, link) then return false end
  local n, any = scanTip:NumLines(), false
  for i = 2, n do
    local fs = _G["StatCapScanTipTextLeft" .. i]
    local text = fs and fs:GetText()
    if type(text) == "string" and not (issecretvalue and issecretvalue(text)) and ns.fxLine(ns.lower(text)) then
      any = true
      break
    end
  end
  -- an item the client has not loaded yet is asked again
  if n > 1 and not ns.scanBusy() then ns.Remember(seen, link, any, (any and 1 or 0) + 10 * n) end
  return any
end
ns.DownSilent = function(link)
  if type(link) ~= "string" then return false end
  -- (RETAIL is true on Forever too, which reads its lines itself like Classic Era)
  if MISTS or (RETAIL and not FOREVER) then return ns.fxAny(link) and true or false end
  -- no mark: the stores were emptied (ns.Forget) after the item was read, so its lines are read
  -- once more - a missing mark must never pass for "every line was read"
  if ns.fxUnread[link] == nil then
    if FOREVER or ns.ERA then
      if ns.ForeverItemStats then ns.ForeverItemStats(link) end
    else
      statTableFromTooltip(link)
    end
  end
  return ns.fxUnread[link] == true
end

-- The panel follows the item under the mouse (TBC names it on its compare line), and a hover is also
-- when a number that no event announces gets read again. Neither is done on the tooltip's own time:
-- the refresh is the debounced one, asked for when the item under the mouse is a new one - at once
-- with the panel open, and with it closed at most every five seconds. (Until 1.3.3 every call of the
-- hook redrew the whole panel, open or closed, and the game calls the hook again and again while a
-- tooltip is up: 10 ms and half a megabyte of garbage per call on TBC, measured in the stand-in game.)
ns.HoverRefresh = function()
  if not ns.ScheduleRefresh then return end
  local now = type(GetTime) == "function" and GetTime() or 0
  if (UI.frame and UI.frame:IsShown()) or now - (ns.refreshedAt or 0) > 5 then
    ns.refreshedAt = now
    ns.bagListDirty = true     -- the badges are judged again by this refresh; the list goes with them
    ns.ScheduleRefresh()
  end
end

local function AddVerdict(tt, link, resize, guarded)
  if not guarded and ns.Guard then return ns.Guard("tooltip", AddVerdict, tt, link, resize, true) end
  if not link then RestoreHintFonts(); return end
  if tt.scLink == link then return end   -- our line is on this tooltip already: nothing new to reckon
  local r = evalItem(link)
  if r and ns.DownSilent and ns.DownSilent(link) then r.quietDown = true end
  UI.hover = r
  if UI.hoverLink ~= link then
    UI.hoverLink = link
    if ns.HoverRefresh then ns.HoverRefresh() end
  end
  if not r then RestoreHintFonts(); return end
  tt.scLink = link
  -- The socket hint answers a different question than the verdict does, so it
  -- keeps its own switch and still appears with the verdict line turned off -
  -- but only on items the verdict would call an upgrade.
  local label, _, cr, cg, cb, kind = verdictOf(r)
  ApplyGemHints(tt, link, label ~= nil and kind ~= "down")
  if not (StatCapDB and StatCapDB.tooltip) then return end
  if not label then return end
  tt:AddLine(" ")   -- spacer: our block stands on its own at the bottom, Pawn-style
  -- The prefix speaks in the Coach series' mint - the one colour no Blizzard
  -- tooltip line uses, and the same voice TrinketCoach already answers in.
  tt:AddLine("|cff33ff99StatCap:|r " .. label, cr, cg, cb)
  tt.scR, tt.scWhy = r, nil
  ns.AddWhy(tt, r, link)
  -- The post-hooks below run AFTER the tooltip has sized itself, so they must
  -- re-Show to fit the new line. The OnTooltipSetItem path must NOT (no flicker).
  if resize then tt:Show() end
end

-- Retail removed the OnTooltipSetItem script (Dragonflight+); it uses the
-- TooltipDataProcessor pipeline instead. Classic keeps the classic hook.
-- Which one a client has is asked of the client itself, never of the flavor: the Forever
-- beta build of 2 Oct 2026 answered to neither test above and the classic hook raised
-- "bad argument #2 to '?'" at file scope, which stopped the file here - no panel, no
-- slash commands, nothing (Group Up's error trace, 2 Oct). HasScript says whether the
-- classic script exists; a client with neither path gets no tooltip line and the rest
-- of the addon. (In a do-block: the file's main chunk is at Lua's limit of 200 locals.)
do
  local function hasScript(frame, name)
    if not (frame and frame.HasScript) then return false end
    local ok, yes = pcall(frame.HasScript, frame, name)
    return ok and yes == true
  end
  local function hookTooltipItem()
    -- The data pipeline counts only when GameTooltip itself runs it. TBC Anniversary
    -- (2.5.6) loads TooltipDataProcessor but builds GameTooltip from the classic
    -- template, which never calls ProcessInfo, so a post-call there never fires and
    -- the verdict line silently disappeared (read in the 2.5.6 client's own code,
    -- 3 Nov 2026). Retail and Forever mix GameTooltipDataMixin into GameTooltip;
    -- Classic Era does not load the pipeline at all.
    if type(GameTooltip.ProcessInfo) == "function"
       and TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall and Enum and Enum.TooltipDataType then
      TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, function(tt)
        if tt ~= GameTooltip then return end
        local link
        if TooltipUtil and TooltipUtil.GetDisplayedItem then
          local _, l = TooltipUtil.GetDisplayedItem(tt)
          link = l
        elseif tt.GetItem then
          local _, l = tt:GetItem()
          link = l
        end
        AddVerdict(tt, link, false)
      end)
    elseif hasScript(GameTooltip, "OnTooltipSetItem") then
      GameTooltip:HookScript("OnTooltipSetItem", function(tt)
        local _, link = tt:GetItem()
        AddVerdict(tt, link, false)
      end)
    end
  end
  pcall(hookTooltipItem)
  -- Reset the guard whenever the tooltip is cleared/rebuilt. This fires on every rebuild
  -- (including in-place refreshes), so our line re-appears after a clear but never doubles
  -- up on a same-build double-fire of OnTooltipSetItem.
  if hasScript(GameTooltip, "OnTooltipCleared") then
    GameTooltip:HookScript("OnTooltipCleared", function(tt) tt.scLink = nil end)
  end
end

-- Quest log rewards, quest-giver rewards and dungeon loot rolls don't always expose
-- the item link through tt:GetItem(), so fetch it explicitly via post-hooks.
-- The scLink guard prevents a double line when GetItem() DID work.
if type(hooksecurefunc) == "function" then
  if GameTooltip.SetQuestLogItem and type(GetQuestLogItemLink) == "function" then
    hooksecurefunc(GameTooltip, "SetQuestLogItem", function(tt, itemType, index)
      AddVerdict(tt, GetQuestLogItemLink(itemType, index), true)
    end)
  end
  if GameTooltip.SetQuestItem and type(GetQuestItemLink) == "function" then
    hooksecurefunc(GameTooltip, "SetQuestItem", function(tt, itemType, index)
      AddVerdict(tt, GetQuestItemLink(itemType, index), true)
    end)
  end
  if GameTooltip.SetLootRollItem and type(GetLootRollItemLink) == "function" then
    hooksecurefunc(GameTooltip, "SetLootRollItem", function(tt, rollID)
      AddVerdict(tt, GetLootRollItemLink(rollID), true)
    end)
  end
end

local function MakeButton(parent, onClick)
  local b = CreateFrame("Button", nil, parent, "BackdropTemplate")
  b:SetHeight(20)
  b:SetBackdrop({
    bgFile = "Interface\\Buttons\\WHITE8x8",
    edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1,
  })
  -- gold on a dark gold ground: a label you can click is never grey (the panel's look, 24 Dec 2026)
  b:SetBackdropColor(0.11, 0.09, 0.04, 0.95)
  b:SetBackdropBorderColor(0.42, 0.35, 0.13, 1)
  local fs = b:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  fs:SetPoint("CENTER")
  fs:SetWordWrap(false)
  b.text = fs
  b:SetScript("OnEnter", function(self) self:SetBackdropColor(0.22, 0.18, 0.07, 1) end)
  b:SetScript("OnLeave", function(self) self:SetBackdropColor(0.11, 0.09, 0.04, 0.95) end)
  b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
  b:SetScript("OnClick", onClick)
  b.SetLabel = function(self, t)
    self.text:SetWidth(0)   -- reset any clamp from a previous layout pass
    self.text:SetText(t)
    self:SetWidth(self.text:GetStringWidth() + 16)
  end
  return b
end

------------------------------------------------------------------------
------------------------------------------------------------------------
-- Secondary-stat radar (retail). Four axes, Wowhead's layout: Crit top,
-- Mastery right, Versatility bottom, Haste left.
--
-- Plotted from the same PERCENTAGES the character sheet shows, so the shape can
-- always be checked against the bars above it and against Blizzard's own panel.
-- Ratings would arguably be the fairer currency - versatility costs the most
-- rating per percent, so a rating radar makes it the longest arm while the
-- character sheet calls it the second smallest stat - but a chart that
-- contradicts the game's own numbers reads as broken, whatever its merits.
--
-- Axes run to a FIXED maximum, not to your own biggest stat. Scaling to the
-- peak was wrong: your largest stat then always touches the rim, so stripping
-- every piece of gear left the shape almost unchanged - it could show balance
-- but never size. With a fixed axis the whole diamond shrinks as stats drop,
-- which is what anyone comparing two sets of gear expects to see.
-- The axis still grows if a stat passes the ceiling, so nothing ever clips.
-- A gentle curve keeps a 50% mastery from crushing three 12% stats out of view;
-- it preserves the order and still moves with every point.
------------------------------------------------------------------------
-- The key lives in the top-left corner, which is the one area no axis label
-- reaches, so nothing has to be squeezed around it.
local RADAR_R, RADAR_H, RADAR_CY = 46, 148, 0
local RADAR_FULL = 60   -- % that reaches the outer ring
local RADAR_AXES = {   -- order: top, right, bottom, left
  { "Crit",        0,  1 },
  { "Mastery",     1,  0 },
  { "Versatility", 0, -1 },
  { "Haste",      -1,  0 },
}

local function MakeRadar(parent)
  local c = CreateFrame("Frame", nil, parent)
  c:SetHeight(RADAR_H)
  if not c.CreateLine then return c end   -- no Line support: stays an empty gap

  local function line(thickness, r, g, b, a)
    local l = c:CreateLine()
    l:SetThickness(thickness)
    l:SetColorTexture(r, g, b, a)
    return l
  end

  -- Grid: two concentric diamonds at 50% and 100%, plus the four spokes.
  -- Grid sits well back: it is scaffolding, not data. If it competes with the
  -- two shapes the chart reads as a mess of lines.
  c.grid, c.spokes = {}, {}
  for i = 1, 8 do c.grid[i] = line(1, 0.34, 0.34, 0.40, 0.30) end
  for i = 1, 4 do c.spokes[i] = line(1, 0.34, 0.34, 0.40, 0.22) end
  -- Two shapes: your gear sits behind, dimmed; what the spec wants sits in front
  -- in gold. Created in that order because lines on the same layer draw in
  -- creation order, so the later one wins the overlap.
  c.edges = {}
  for i = 1, 4 do c.edges[i] = line(2, 0.42, 0.60, 0.85, 0.85) end
  c.wants = {}
  for i = 1, 4 do c.wants[i] = line(2, 1, 0.82, 0, 1) end

  -- Axis names are muted so the two shapes carry the eye. White labels at this
  -- size fight the data for attention.
  c.labels = {}
  for i, a in ipairs(RADAR_AXES) do
    local fs = c:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    fs:SetText(a[1])
    fs:SetTextColor(0.62, 0.62, 0.66)
    c.labels[i] = fs
  end

  -- No colour key on purpose. The blue shape plots the same percentages as the
  -- bars directly above it, so whichever stat has the longest bar has the
  -- longest arm - one glance connects them. A legend would only be needed if
  -- the two sections disagreed, which is exactly the bug that made an earlier
  -- rating-based version unreadable.
  return c
end

-- Anchor everything relative to the frame's own centre, so the radar follows
-- whatever width the panel happens to be.
-- Rank -> distance from centre for the "wanted" shape. The guides give an ORDER,
-- never numbers, so these steps encode position only: 1st leans furthest out,
-- 4th sits nearest the middle. Deliberately gentle - a steeper ramp would read
-- as "you need twice as much haste", which is a claim we cannot make.
local RANK_FRAC = { 1.0, 0.70, 0.46, 0.26 }

local function UpdateRadar(c, vals, order)
  if not c or not c.edges then return end
  local cx, cy = 0, RADAR_CY
  local R = RADAR_R

  local function pt(i, frac)
    local a = RADAR_AXES[i]
    return cx + a[2] * R * frac, cy + a[3] * R * frac
  end
  local function setLine(l, x1, y1, x2, y2)
    l:SetStartPoint("CENTER", c, x1, y1)
    l:SetEndPoint("CENTER", c, x2, y2)
  end

  for ring = 1, 2 do
    local frac = ring * 0.5
    for i = 1, 4 do
      local j = (i % 4) + 1
      local x1, y1 = pt(i, frac)
      local x2, y2 = pt(j, frac)
      setLine(c.grid[(ring - 1) * 4 + i], x1, y1, x2, y2)
    end
  end
  for i = 1, 4 do
    local x, y = pt(i, 1)
    setLine(c.spokes[i], cx, cy, x, y)
    local fs = c.labels[i]
    fs:ClearAllPoints()
    local a = RADAR_AXES[i]
    -- Wider clearance sideways than vertically: the side labels are long words
    -- sitting next to the widest part of the diamond.
    fs:SetPoint("CENTER", c, "CENTER", a[2] * (R + 32), cy + a[3] * (R + 17))
  end

  -- Largest rating defines the outer ring. A floor keeps a zeroed stat visible
  -- as a small nub instead of collapsing the polygon onto the centre point.
  local peak = RADAR_FULL
  for i = 1, 4 do
    local v = vals[RADAR_AXES[i][1]]
    if v and v > peak then peak = v end
  end

  local px, py = {}, {}
  for i = 1, 4 do
    local v = vals[RADAR_AXES[i][1]] or 0
    px[i], py[i] = pt(i, math.max((v / peak) ^ 0.6, 0.08))
  end
  for i = 1, 4 do
    local j = (i % 4) + 1
    setLine(c.edges[i], px[i], py[i], px[j], py[j])
  end

  -- The spec's shape. Rank comes from the priority list, so switching spec
  -- swings this diamond towards whatever that spec leans on.
  local rank = {}
  local n = 0
  for _, name in ipairs(order or {}) do
    if not rank[name] then n = n + 1; rank[name] = n end
  end
  local wx, wy = {}, {}
  for i = 1, 4 do
    local r = rank[RADAR_AXES[i][1]] or 4
    wx[i], wy[i] = pt(i, RANK_FRAC[r] or 0.4)
  end
  for i = 1, 4 do
    local j = (i % 4) + 1
    setLine(c.wants[i], wx[i], wy[i], wx[j], wy[j])
  end
end

local function MakeBar(parent)
  local c = CreateFrame("Frame", nil, parent)
  c:SetHeight(30)
  local val = c:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  val:SetPoint("TOPRIGHT", 0, 0)
  local label = c:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  -- Clamp the label against the value text so long labels truncate instead of overlapping
  label:SetPoint("TOPLEFT", 0, 0)
  label:SetPoint("TOPRIGHT", val, "TOPLEFT", -6, 0)
  label:SetJustifyH("LEFT")
  label:SetWordWrap(false)
  local bar = CreateFrame("StatusBar", nil, c, "BackdropTemplate")
  bar:SetPoint("TOPLEFT", 0, -15)
  bar:SetPoint("TOPRIGHT", 0, -15)
  bar:SetHeight(9)
  bar:SetStatusBarTexture("Interface\\Buttons\\WHITE8x8")
  bar:SetMinMaxValues(0, 1)
  bar:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8",
    edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
  bar:SetBackdropColor(0.05, 0.05, 0.06, 1)
  bar:SetBackdropBorderColor(0, 0, 0, 1)
  -- Optional target tick (retail guide rating targets). Positioned as a fraction
  -- of the bar width; the bar is anchored to both edges so its width only exists
  -- after layout - re-place on size change instead of guessing.
  local mark = bar:CreateTexture(nil, "OVERLAY")
  mark:SetColorTexture(1, 0.85, 0.3, 1)
  mark:SetSize(2, 13)      -- two whole pixels over and under the 9 px bar
  mark:Hide()
  bar.mark = mark
  bar:SetScript("OnSizeChanged", function(self, w)
    if self.markFrac and w and w > 0 then
      mark:ClearAllPoints()
      mark:SetPoint("LEFT", self, "LEFT", w * self.markFrac, 0)
    end
  end)
  c.label, c.val, c.bar = label, val, bar
  return c
end

-- Soft pulsing golden glow behind a close button so it's easy to spot
local function AddCloseGlow(closeBtn)
  local glow = closeBtn:CreateTexture(nil, "BACKGROUND")
  glow:SetTexture("Interface\\Buttons\\CheckButtonGlow")
  glow:SetBlendMode("ADD")
  glow:SetPoint("CENTER", 0, 0)
  glow:SetSize(40, 40)
  glow:SetVertexColor(1, 0.85, 0.3)
  local ag = glow:CreateAnimationGroup()
  ag:SetLooping("BOUNCE")
  local a = ag:CreateAnimation("Alpha")
  a:SetFromAlpha(0.12); a:SetToAlpha(0.6); a:SetDuration(1.1)
  ag:Play()
end

------------------------------------------------------------------------
-- Gem popup (separate little window, opened via the GEMS button)
------------------------------------------------------------------------
local COLOR_ICON = {
  meta   = "Interface\\Icons\\INV_Misc_Gem_Diamond_07",
  red    = "Interface\\Icons\\INV_Misc_Gem_Ruby_02",
  yellow = "Interface\\Icons\\INV_Misc_Gem_Topaz_02",
  blue   = "Interface\\Icons\\INV_Misc_Gem_Sapphire_02",
}
local COLOR_LABEL = { meta = "Meta", red = "Red", yellow = "Yellow", blue = "Blue" }
local COLOR_HEX   = { meta = "cccccc", red = "ff6060", yellow = "ffe040", blue = "6090ff" }

local function BuildGemPopup()
  if UI.gemPopup then return end
  local p = CreateFrame("Frame", "StatCapGemFrame", UIParent, "BackdropTemplate")
  p:SetSize(304, 239)
  p:SetPoint("TOPLEFT", UI.frame, "TOPRIGHT", 8, 0)
  p:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8",
    edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
  p:SetBackdropColor(0.06, 0.06, 0.08, 0.96)
  p:SetBackdropBorderColor(0.35, 0.30, 0.10, 1)
  p:SetMovable(true); p:EnableMouse(true); p:RegisterForDrag("LeftButton")
  p:SetScript("OnDragStart", p.StartMoving)
  p:SetScript("OnDragStop", p.StopMovingOrSizing)
  p:SetClampedToScreen(true)
  -- The three popups share an anchor, so two open at once used to interleave
  -- into one unreadable blend. The one you open - or merely touch - now takes
  -- the top: toplevel raises on click, OnShow raises on open.
  p:SetToplevel(true)
  p:SetScript("OnShow", function(self) self:Raise() end)

  local title = p:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  title:SetPoint("TOPLEFT", 12, -10)
  title:SetText("|cffffd100Gems|r")
  p.title = title
  local close = CreateFrame("Button", nil, p, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", 2, 2)
  close:SetScript("OnClick", function() p:Hide() end)
  AddCloseGlow(close)

  p.rows = {}
  for i = 1, 5 do
    local row = CreateFrame("Frame", nil, p)
    row:SetSize(280, 34)
    row:SetPoint("TOPLEFT", 12, -34 - (i - 1) * 39)
    local icon = row:CreateTexture(nil, "ARTWORK")
    icon:SetSize(28, 28); icon:SetPoint("LEFT")
    icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    local lbl = row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    lbl:SetPoint("TOPLEFT", icon, "TOPRIGHT", 8, -1)
    local nm = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    nm:SetPoint("BOTTOMLEFT", icon, "BOTTOMRIGHT", 8, 1)
    nm:SetWidth(244); nm:SetJustifyH("LEFT")
    row.icon, row.lbl, row.nm = icon, lbl, nm
    p.rows[i] = row
  end

  p:Hide()
  UI.gemPopup = p
  p:SetScale(StatCapDB.shownScale or StatCapDB.scale or 1)
end

local function RefreshGems(role, belowHitCap, spec, showCheap)
  local p = UI.gemPopup
  if not p then return end
  p.title:SetText("|cffffd100Gems|r  |cff888888" .. (spec or "") .. "|r")
  local list = D.GEMS[role]
  for i = 1, 5 do
    local row, e = p.rows[i], list and list[i]
    if e then
      local name, iconId, cheap
      if e.hitName and belowHitCap then
        name = e.hitName .. " (until hit-capped)"; iconId = e.hitId; cheap = e.hitCheap
      else
        name = e.name; iconId = e.id; cheap = e.cheap
      end
      if showCheap and cheap then name = name .. "  |cff888888/ " .. cheap .. "|r" end
      local tex = (iconId and GetItemIcon and GetItemIcon(iconId)) or COLOR_ICON[e.color]
      row.icon:SetTexture(tex or COLOR_ICON.red)
      -- a row may name its own label (the honor gem says "Honor gem", not "Red")
      row.lbl:SetText("|cff" .. (COLOR_HEX[e.color] or "ffffff") .. (e.label or COLOR_LABEL[e.color] or "") .. "|r")
      row.nm:SetText(name)
      row:Show()
    else row:Hide() end
  end
end

------------------------------------------------------------------------
-- Enchant popup (separate little window, opened via the ENCH button)
------------------------------------------------------------------------
local ENCH_ICON = "Interface\\Icons\\INV_Scroll_03"

-- Our own TomTom pins, max 2 at a time (FIFO). We only ever remove waypoints
-- WE created (by uid) - the player's own TomTom waypoints are never touched.
local scPins = {}
local function AddScPin(map, x, y, title)
  -- persistent=false: our pins die at logout, so they can never pile up across
  -- sessions (the queue only lives for the session; TomTom would otherwise save them)
  local ok, uid = pcall(TomTom.AddWaypoint, TomTom, map, x / 100, y / 100,
    { title = title, persistent = false })
  if not ok then return false end
  if uid then
    scPins[#scPins + 1] = uid
    if #scPins > 2 then
      pcall(TomTom.RemoveWaypoint, TomTom, scPins[1])
      table.remove(scPins, 1)
    end
    pcall(TomTom.SetCrazyArrow, TomTom, uid, 8, title)  -- arrow jumps to the new pin
  end
  return true
end

-- Can you actually BUY this one yet? Every vendor enchant in TBC sits behind a
-- reputation, and knowing where the quartermaster stands is useless if you are
-- not welcome there. Scans the pane rather than asking by id, because the pane
-- only lists factions you actually have - which is what settles Aldor vs
-- Scryers without having to ask which one you joined.
local ENCH_STANDING = { [6] = "Honored", [7] = "Revered", [8] = "Exalted" }

local function EnchantRepState(e)
  local rep = e and e.vendor and e.vendor.rep
  if not rep then return nil end
  local need = rep[1]
  for i = 1, (GetNumFactions and GetNumFactions() or 0) do
    local name, _, standing, _, _, _, _, _, _, _, _, _, _, factionID = GetFactionInfo(i)
    for j = 2, #rep do
      if factionID == rep[j] then
        return {
          ok = (standing or 0) >= need,
          need = need, have = standing, faction = name,
          needName = ENCH_STANDING[need] or ("standing " .. need),
          haveName = _G["FACTION_STANDING_LABEL" .. (standing or 4)] or "?",
        }
      end
    end
  end
  -- Faction not in the pane at all: for Aldor/Scryers that means you have not
  -- picked a side yet, which is a different answer from "not high enough".
  return { ok = false, need = need, unknown = true,
           needName = ENCH_STANDING[need] or ("standing " .. need) }
end

local function BuildEnchantPopup()
  if UI.enchPopup then return end
  local p = CreateFrame("Frame", "StatCapEnchantFrame", UIParent, "BackdropTemplate")
  p:SetSize(262, 322)
  p:SetPoint("TOPRIGHT", UI.frame, "TOPLEFT", -8, 0)
  p:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8",
    edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
  p:SetBackdropColor(0.06, 0.06, 0.08, 0.96)
  p:SetBackdropBorderColor(0.35, 0.30, 0.10, 1)
  p:SetMovable(true); p:EnableMouse(true); p:RegisterForDrag("LeftButton")
  p:SetScript("OnDragStart", p.StartMoving)
  p:SetScript("OnDragStop", p.StopMovingOrSizing)
  p:SetClampedToScreen(true)
  -- The three popups share an anchor, so two open at once used to interleave
  -- into one unreadable blend. The one you open - or merely touch - now takes
  -- the top: toplevel raises on click, OnShow raises on open.
  p:SetToplevel(true)
  p:SetScript("OnShow", function(self) self:Raise() end)

  local title = p:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  title:SetPoint("TOPLEFT", 12, -10)
  title:SetText("|cffffd100Enchants|r")
  p.title = title
  local close = CreateFrame("Button", nil, p, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", 2, 2)
  close:SetScript("OnClick", function() p:Hide() end)
  AddCloseGlow(close)

  p.rows = {}
  for i = 1, 12 do
    local row = CreateFrame("Button", nil, p)
    row:SetSize(238, 24)
    row:SetPoint("TOPLEFT", 12, -32 - (i - 1) * 24)
    row:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
    local icon = row:CreateTexture(nil, "ARTWORK")
    icon:SetSize(16, 16); icon:SetPoint("LEFT")
    icon:SetTexture(ENCH_ICON); icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    local slot = row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    slot:SetPoint("LEFT", icon, "RIGHT", 6, 0); slot:SetWidth(58); slot:SetJustifyH("LEFT")
    local ench = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    ench:SetPoint("LEFT", slot, "RIGHT", 4, 0); ench:SetWidth(150); ench:SetJustifyH("LEFT")
    row.icon, row.slot, row.ench = icon, slot, ench
    -- Click: TomTom pin to the vendor (GearCoach-style); degrades to chat coords
    row:SetScript("OnClick", function(self)
      local e = self.e
      if not e then return end
      if e.vendor then
        local v = e.vendor
        if TomTom and TomTom.AddWaypoint then
          local ok = AddScPin(v.map, v.x, v.y, "StatCap: " .. e.ench)
          if ok then
            print("|cffffd100StatCap:|r waypoint set - " .. (v.where or e.ench))
            return
          end
        end
        print("|cffffd100StatCap:|r " .. e.ench .. " - " .. (v.where or "") ..
          string.format("  (%.1f, %.1f)", v.x, v.y))
      else
        print("|cffffd100StatCap:|r " .. e.ench ..
          " - cast by an enchanter (ask in trade chat) or crafted.")
      end
    end)
    row:SetScript("OnEnter", function(self)
      if not self.e then return end
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      if self.e.vendor then
        GameTooltip:AddLine(self.e.vendor.where or "Vendor", 1, 1, 1, true)
        local r = EnchantRepState(self.e)
        if r then
          if r.ok then
            GameTooltip:AddLine("You can buy this now (" .. r.faction .. " - "
              .. r.haveName .. ")", 0.3, 1, 0.3, true)
          elseif r.unknown then
            GameTooltip:AddLine("Needs " .. r.needName
              .. " - you have not joined either faction yet", 0.85, 0.5, 0.3, true)
          else
            GameTooltip:AddLine("Needs " .. r.needName .. " with " .. r.faction
              .. " - you are " .. r.haveName, 0.85, 0.5, 0.3, true)
          end
        end
        GameTooltip:AddLine("|cff888888Click: map pin " ..
          (TomTom and "(via TomTom)" or "(coords in chat - install TomTom)") .. "|r")
      else
        GameTooltip:AddLine("|cff888888Cast by an enchanter or crafted - click for info|r")
      end
      GameTooltip:Show()
    end)
    row:SetScript("OnLeave", function() GameTooltip:Hide() end)
    p.rows[i] = row
  end
  p:Hide()
  UI.enchPopup = p
  p:SetScale(StatCapDB.shownScale or StatCapDB.scale or 1)
end

local function RefreshEnchants(role, spec)
  local p = UI.enchPopup
  if not p then return end
  p.title:SetText("|cffffd100Enchants|r  |cff888888" .. (spec or "") .. "|r")
  local list = D.ENCHANTS[role]
  for i = 1, 12 do
    local row, e = p.rows[i], list and list[i]
    if e then
      row.e = e
      -- Retail keeps spell textures under C_Spell since 12.0; the bare
      -- global is TBC's. Without the C_Spell branch every enchant row on
      -- retail wore the generic icon (9 Sep 2026 migration scan).
      local tex = (e.id and GetItemIcon and GetItemIcon(e.id))
        or (e.spell and C_Spell and C_Spell.GetSpellTexture and C_Spell.GetSpellTexture(e.spell))
        or (e.spell and GetSpellTexture and GetSpellTexture(e.spell))
        or ENCH_ICON
      row.icon:SetTexture(tex or ENCH_ICON)
      row.slot:SetText("|cffffd100" .. e.slot .. "|r")
      -- The name is left alone. Reputation state belongs in the tooltip: these
      -- names are already long enough to be cut off, and a marker in front of
      -- every row buys a glance at the cost of the thing people came to read.
      row.ench:SetText(e.ench)
      row:Show()
    else row.e = nil; row:Hide() end
  end
end

------------------------------------------------------------------------
-- Notes popup (opened by the info "i" button)
------------------------------------------------------------------------
local function BuildNotesPopup()
  if UI.notesPopup then return end
  local p = CreateFrame("Frame", "StatCapNotesFrame", UIParent, "BackdropTemplate")
  p:SetSize(284, 150)
  -- Sits ABOVE the window by default. Anchored by its BOTTOM edge on purpose:
  -- the popup is resized to fit its text, and anchoring the top would make it
  -- grow downwards across the panel it belongs to. Still draggable anywhere.
  p:SetPoint("BOTTOMLEFT", UI.frame, "TOPLEFT", 0, 8)
  p:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8",
    edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
  p:SetBackdropColor(0.06, 0.06, 0.08, 0.96)
  p:SetBackdropBorderColor(0.35, 0.30, 0.10, 1)
  p:SetMovable(true); p:EnableMouse(true); p:RegisterForDrag("LeftButton")
  p:SetScript("OnDragStart", p.StartMoving)
  p:SetScript("OnDragStop", p.StopMovingOrSizing)
  p:SetClampedToScreen(true)
  -- The three popups share an anchor, so two open at once used to interleave
  -- into one unreadable blend. The one you open - or merely touch - now takes
  -- the top: toplevel raises on click, OnShow raises on open.
  p:SetToplevel(true)
  p:SetScript("OnShow", function(self) self:Raise() end)

  local title = p:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  title:SetPoint("TOPLEFT", 12, -10)
  title:SetText("|cffffd100Notes|r")
  p.title = title
  local close = CreateFrame("Button", nil, p, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", 2, 2)
  close:SetScript("OnClick", function() p:Hide() end)
  AddCloseGlow(close)

  local body = p:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  body:SetPoint("TOPLEFT", 12, -34)
  body:SetWidth(284 - 24); body:SetJustifyH("LEFT"); body:SetJustifyV("TOP")
  p.body = body
  p:Hide()
  UI.notesPopup = p
  p:SetScale(StatCapDB.shownScale or StatCapDB.scale or 1)
end

local function RefreshNotes(spec)
  local p = UI.notesPopup
  if not p then return end
  p.title:SetText("|cffffd100Notes|r  |cff888888" .. (spec or "") .. "|r")
  local parts = UI.infoParts or {}
  local text = (#parts > 0) and table.concat(parts, "\n\n") or "No notes for this context."
  -- Coach-series line (flavor-matched: TBC promotes TBC, retail promotes retail).
  -- Forever, Mists and Era get none.
  local partner
  if not (FOREVER or MISTS or ns.ERA) then
    partner = RETAIL and "BiSCoach - best in slot and trinket tiers right on your tooltips."
      or "GearCoach - BiS checklists and where to get them."
  end
  if partner then text = text .. "\n\n|cff888888Goes hand in hand with " .. partner .. "|r" end
  p.body:SetText(text)
  p:SetHeight(p.body:GetStringHeight() + 48)
end

-- THE PANEL'S LOOK (Adam's pick, 24 Dec 2026: sheet K8, option 1 "tidied"). The same sections and
-- the same words as before, dressed in one place so all five clients' layouts get it: the logo
-- by the title, gold labels on the buttons, NOW in a tinted box with a gold edge, a hairline
-- rule after each heading, slimmer flat bars, and the stat list with its numbers in a straight
-- column at the right on faintly striped rows. The layouts still write a row as one text
-- ("3.  Strength  231"); the row itself parts the number from the name.
UI.DressRow = function(f, t, i)
  local val = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  val:SetJustifyH("RIGHT")
  val:SetPoint("RIGHT", t, "RIGHT", -4, 0)
  local bg
  if i % 2 == 1 then
    bg = f:CreateTexture(nil, "BACKGROUND")
    bg:SetColorTexture(1, 1, 1, 0.045)
    bg:SetPoint("TOPLEFT", t, "TOPLEFT", -4, 1)
    bg:SetPoint("BOTTOMRIGHT", t, "BOTTOMRIGHT", 4, -1)
    bg:Hide()
  end
  val:Hide()
  t.scVal, t.scBg = val, bg
  local setText, show, hide = t.SetText, t.Show, t.Hide
  t.SetText = function(self, text)
    text = text or ""
    self.scFull = text
    local name, v = text:match("^(.-)  |cffffffff(.-)|r$")
    if name then
      setText(self, name)
      val:SetText("|cffffffff" .. v .. "|r")
      return
    end
    -- two numbers on one grey row ("Crit  melee 5% / spell 3%"): the pair goes to the column together
    name, v = text:match("^(|cffaaaaaa[^|]-)  (%l+ |cff%x%x%x%x%x%x[^|]-|r / %l+ |cff%x%x%x%x%x%x[^|]-|r)|r$")
    if name then
      setText(self, name .. "|r")
      val:SetText("|cffaaaaaa" .. v .. "|r")
    else
      setText(self, text)
      val:SetText("")
    end
  end
  t.GetText = function(self) return self.scFull end     -- the whole row, as it was written
  t.Show = function(self) show(self); val:Show(); if bg then bg:Show() end end
  t.Hide = function(self) hide(self); val:Hide(); if bg then bg:Hide() end end
end
UI.DressNow = function(f, nowLine)
  local box = f:CreateTexture(nil, "BACKGROUND")
  box:SetColorTexture(0.42, 0.34, 0.08, 0.22)
  box:SetPoint("TOPLEFT", nowLine, "TOPLEFT", -7, 5)
  box:SetPoint("BOTTOMRIGHT", nowLine, "BOTTOMRIGHT", 7, -5)
  local edge = f:CreateTexture(nil, "BORDER")
  edge:SetColorTexture(1, 0.82, 0, 1)
  edge:SetPoint("TOPLEFT", box, "TOPLEFT", 0, 0)
  edge:SetPoint("BOTTOMLEFT", box, "BOTTOMLEFT", 0, 0)
  edge:SetWidth(2)
  box:Hide(); edge:Hide()
  UI.nowBox = box
  -- the layouts ask the line for its height and step that far down: the box's five pixels
  -- above and below are part of it (PlaceRow sets the line five lower)
  local height, show, hide = nowLine.GetStringHeight, nowLine.Show, nowLine.Hide
  nowLine.GetStringHeight = function(self) return (height(self) or 0) + 10 end
  nowLine.Show = function(self) show(self); box:Show(); edge:Show() end
  nowLine.Hide = function(self) hide(self); box:Hide(); edge:Hide() end
end
-- The hairline after a heading, from the end of its words to the panel's right edge. Not on a
-- heading that wraps onto a second line.
UI.Rule = function(key)
  local f, h = UI.frame, UI[key]
  if not (f and h) then return end
  UI.rules = UI.rules or {}
  local r = UI.rules[key]
  if not r then
    r = f:CreateTexture(nil, "ARTWORK")
    r:SetColorTexture(0.42, 0.36, 0.16, 0.8)
    r:SetHeight(1)
    UI.rules[key] = r
  end
  local w = h:IsShown() and (h:GetStringWidth() or 0) or 0
  local room = (f:GetWidth() or 268) - 2 * PAD - w - 8
  if w > 0 and room > 40 and (h:GetStringHeight() or 0) < 18 then      -- (a stub of a rule is worse than none)
    r:ClearAllPoints()
    r:SetPoint("LEFT", h, "LEFT", w + 8, -1)
    r:SetWidth(room)
    r:Show()
  else
    r:Hide()
  end
end
UI.Dress = function()
  UI.Rule("prioHeader"); UI.Rule("capHeader"); UI.Rule("compareHeader"); UI.Rule("fvHitHeader")
end

-- THE WINDOW'S SIZE. One door for the corner and the settings menu: the whole window scales, with
-- its popups and the "Why?" note, its top left corner stays where it is on the screen, and it never
-- grows taller than the screen.
ns.SCALE_MIN, ns.SCALE_MAX = 0.8, 2
ns.SCALES = { 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2 }          -- the settings menu's steps
-- StatCapDB.scale is the size that was asked for, StatCapDB.shownScale the one the window has: the same,
-- until the panel grows (two more upgrades in the bags) and would no longer fit the screen. It is
-- then shown as big as it fits, and grows back with the room.
-- left, top: where the corner is to stand on the screen, when it is not where it stands now.
ns.FitScale = function(toLeft, toTop)
  local f = UI.frame
  if not f or (UI.grip and UI.grip.from) then return end      -- not under a drag
  local old, screen, high = f:GetScale() or 1, UIParent:GetHeight(), f:GetHeight()
  local s = StatCapDB.scale or 1
  if screen and screen > 0 and high and high > 0 and high * s > screen then
    s = math.max(0.5, math.floor(screen / high * 100) / 100)
  end
  if math.abs(s - old) < 0.002 and not toLeft then return end
  local left, top = f:GetLeft(), f:GetTop()
  StatCapDB.shownScale = s
  f:SetScale(s)
  if left and top and screen then
    -- a frame's offsets are counted in its own scale
    local x, y = (toLeft or left * old) / s, ((toTop or top * old) - screen) / s
    f:ClearAllPoints()
    f:SetPoint("TOPLEFT", UIParent, "TOPLEFT", x, y)
    StatCapDB.point, StatCapDB.x, StatCapDB.y = "TOPLEFT", x, y
  end
  for _, p in ipairs({ UI.gemPopup or false, UI.enchPopup or false, UI.notesPopup or false }) do
    if p then p:SetScale(s) end
  end
end
ns.SetScale = function(s, toLeft, toTop)
  StatCapDB.scale = math.floor(math.max(ns.SCALE_MIN, math.min(ns.SCALE_MAX, s)) * 100 + 0.5) / 100
  ns.FitScale(toLeft, toTop)
end
-- The corner at the bottom right: drag it to make the window bigger or smaller, right-click it
-- for the size it came with.
UI.BuildGrip = function(f)
  local g = CreateFrame("Button", nil, f)
  g:SetSize(14, 14)
  g:SetPoint("BOTTOMRIGHT", -2, 2)
  g:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
  g:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
  g:SetPushedTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Down")
  g:RegisterForClicks("RightButtonUp")
  local function cursor()
    local x, y = GetCursorPosition()
    local e = UIParent:GetEffectiveScale()
    return x / e, y / e
  end
  -- A gold outline follows the cursor and the window takes its size when the button is let go
  -- (the pick after trying the others, 27 Dec 2026). The window cannot follow by itself: the game
  -- draws letters in whole sizes, so each text jumped on its own, and with SetSmoothScaling the
  -- small text stood with its letters cut. The size in percent stands in the header meanwhile.
  local o = CreateFrame("Frame", nil, UIParent, "BackdropTemplate")
  o:SetFrameStrata("TOOLTIP")
  o:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 2 })
  o:SetBackdropColor(1, 0.82, 0, 0.06)
  o:SetBackdropBorderColor(1, 0.82, 0, 0.9)
  o:Hide()
  UI.gripOutline = o
  local pct = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  pct:SetPoint("TOP", f, "TOP", 0, -10)
  pct:Hide()
  UI.gripPct = pct
  local function percent(s) return math.floor(s * 100 + 0.5) end
  -- where a window of scale s stands: the top left corner holds still, and moves only as far as it
  -- must for the window to stay whole on the screen
  local function corner(s)
    local d = g.from
    return math.max(0, math.min(d.left, d.sw - d.wide * s)), math.min(d.sh, math.max(d.top, d.high * s))
  end
  local function aim()
    local d = g.from
    local x, y = cursor()
    -- how far the cursor is from the top left corner now, against when it took hold
    local want = d.scale * ((x - d.left) / d.w + (d.top - y) / d.h) / 2
    want = math.min(want, ns.SCALE_MAX, d.sh / math.max(d.high, 1), d.sw / math.max(d.wide, 1))
    d.goal = math.max(ns.SCALE_MIN, want)
    local left, top = corner(d.goal)
    o:ClearAllPoints()
    o:SetPoint("TOPLEFT", UIParent, "TOPLEFT", left, top - d.sh)
    o:SetSize(d.wide * d.goal, d.high * d.goal)
    pct:SetText(percent(d.goal) .. "%")
  end
  local function stop() g.from = nil; g:SetScript("OnUpdate", nil); o:Hide(); pct:Hide() end
  g:SetScript("OnClick", function() if not g.from then ns.SetScale(1) end end)
  g:SetScript("OnMouseDown", function(_, button)
    if button ~= "LeftButton" then return end
    local s, x, y = f:GetScale() or 1, cursor()
    local left, top = f:GetLeft(), f:GetTop()
    if not (left and top) then return end
    left, top = left * s, top * s
    if x - left < 20 or top - y < 20 then return end
    g.from = { scale = s, left = left, top = top, w = x - left, h = top - y,
      wide = f:GetWidth(), high = f:GetHeight(), sw = UIParent:GetWidth(), sh = UIParent:GetHeight() }
    aim()
    o:Show(); pct:Show()
    g:SetScript("OnUpdate", aim)
  end)
  g:SetScript("OnMouseUp", function(_, button)
    if button == "RightButton" or not g.from then return end
    aim()
    local d = g.from
    local left, top = corner(d.goal)
    stop()
    if percent(d.goal) ~= percent(d.scale) then ns.SetScale(d.goal, left, top) end
  end)
  g:SetScript("OnHide", stop)
  UI.grip = g
end

local function BuildUI()
  local f = CreateFrame("Frame", "StatCapFrame", UIParent, "BackdropTemplate")
  f:SetSize(268, 400)
  f:SetPoint(StatCapDB.point or "CENTER", UIParent, StatCapDB.point or "CENTER",
    StatCapDB.x or 0, StatCapDB.y or 0)
  f:SetBackdrop({
    bgFile = "Interface\\Buttons\\WHITE8x8",
    edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1,
  })
  f:SetBackdropColor(0.06, 0.06, 0.08, 0.94)
  f:SetBackdropBorderColor(0.35, 0.30, 0.10, 1)
  f:SetMovable(true); f:EnableMouse(true); f:RegisterForDrag("LeftButton")
  f:SetClampedToScreen(true)
  f:SetScale(StatCapDB.shownScale or StatCapDB.scale or 1)   -- its place was saved at this size
  -- Without this the window interleaves with another addon's window it lies
  -- over. Click, open or drag it and it takes the top, as the popups do.
  f:SetToplevel(true)
  f:SetScript("OnShow", function(self) self:Raise() end)
  f:SetScript("OnDragStart", function(self) self:Raise(); self:StartMoving() end)
  f:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    local p, _, _, x, y = self:GetPoint()
    StatCapDB.point, StatCapDB.x, StatCapDB.y = p, x, y
  end)
  -- ESC closes the window (and its popups) like a normal frame
  tinsert(UISpecialFrames, "StatCapFrame")
  f:SetScript("OnHide", function()
    if UI.gemPopup then UI.gemPopup:Hide() end
    if UI.enchPopup then UI.enchPopup:Hide() end
    if UI.notesPopup then UI.notesPopup:Hide() end
    StatCapDB.shown = false
  end)

  UI.BuildGrip(f)

  local logo = f:CreateTexture(nil, "ARTWORK")
  logo:SetSize(16, 16)
  logo:SetPoint("TOPLEFT", PAD, -8)
  logo:SetTexture("Interface\\AddOns\\StatCap\\Media\\logo")
  UI.logo = logo
  local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  title:SetPoint("TOPLEFT", PAD + 21, -10)
  title:SetText("|cffffd100StatCap|r")
  UI.title = title

  local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", 2, 2)
  close:SetScript("OnClick", function() UI.hideAll() end)
  AddCloseGlow(close)

  -- Info button: all the notes live here so the panel stays clean
  local infoBtn = CreateFrame("Button", nil, f)
  infoBtn:SetSize(18, 18)
  infoBtn:SetPoint("RIGHT", close, "LEFT", 0, 0)
  local itx = infoBtn:CreateTexture(nil, "ARTWORK")
  itx:SetAllPoints(); itx:SetTexture("Interface\\FriendsFrame\\InformationIcon")
  infoBtn:RegisterForClicks("LeftButtonUp")
  infoBtn:SetScript("OnClick", function()
    if UI.notesPopup and UI.notesPopup:IsShown() then UI.notesPopup:Hide()
    elseif UI.notesPopup then RefreshNotes(); UI.notesPopup:Show() end
  end)
  UI.infoBtn = infoBtn

  local info = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  info:SetJustifyH("LEFT")
  UI.info = info

  -- Selector row 1: class / spec / mode
  local row1 = CreateFrame("Frame", nil, f); row1:SetHeight(20)
  UI.classBtn = MakeButton(row1, function(_, button) UI.cycleClass(button == "RightButton" and -1 or 1) end)
  UI.classBtn:SetPoint("LEFT", 0, 0)
  UI.specBtn = MakeButton(row1, function(_, button) UI.cycleSpec(button == "RightButton" and -1 or 1) end)
  UI.autoBtn = MakeButton(row1, function() UI.toggleMode() end)
  -- No tooltip here on purpose: a button labelled AUTO / MANUAL explains itself,
  -- and a four-line panel covering the window to say so was just in the way.
  UI.row1 = row1

  -- Selector row 2: context
  local row2 = CreateFrame("Frame", nil, f); row2:SetHeight(20)
  UI.ctxBtn = MakeButton(row2, function(_, button) UI.cycleContext(button == "RightButton" and -1 or 1) end)
  UI.ctxBtn:SetPoint("LEFT", 0, 0)
  UI.gemBtn = MakeButton(row2, function()
    if UI.gemPopup and UI.gemPopup:IsShown() then UI.gemPopup:Hide()
    elseif UI.gemPopup then UI.gemPopup:Show() end
  end)
  UI.gemBtn:SetLabel("GEMS")
  UI.gemBtn:SetPoint("LEFT", UI.ctxBtn, "RIGHT", 6, 0)
  UI.enchBtn = MakeButton(row2, function()
    if UI.enchPopup and UI.enchPopup:IsShown() then UI.enchPopup:Hide()
    elseif UI.enchPopup then UI.enchPopup:Show() end
  end)
  UI.enchBtn:SetLabel("ENCH")
  UI.enchBtn:SetPoint("LEFT", UI.gemBtn, "RIGHT", 6, 0)
  UI.row2 = row2

  -- NOW advice line (trade advisor)
  local nowLine = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  nowLine:SetWidth(268 - 2 * PAD); nowLine:SetJustifyH("LEFT")
  UI.nowLine = nowLine
  if UI.DressNow then UI.DressNow(f, nowLine) end

  -- Priority
  local ph = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  ph:SetJustifyH("LEFT")
  UI.prioHeader = ph
  UI.prio = {}
  for i = 1, PRIO_MAX do
    local t = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    t:SetJustifyH("LEFT")
    UI.prio[i] = t
    if UI.DressRow then UI.DressRow(f, t, i) end
  end



  -- Caps
  local ch = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  ch:SetJustifyH("LEFT")
  ch:SetWordWrap(false)   -- a section header never wraps; too long = truncate
  UI.capHeader = ch
  UI.bars = {}
  for i = 1, BAR_MAX do UI.bars[i] = MakeBar(f) end
  UI.radar = MakeRadar(f)
  UI.radar:Hide()

  -- Hovered-item compare (footer)
  local ch2 = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  ch2:SetJustifyH("LEFT")
  UI.compareHeader = ch2
  local cl = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  cl:SetWidth(268 - 2 * PAD); cl:SetJustifyH("LEFT")
  UI.compareLine = cl

  UI.frame = f
  BuildGemPopup()
  BuildEnchantPopup()
  BuildNotesPopup()
  return f
end

------------------------------------------------------------------------
-- Layout helper
local function PlaceRow(obj, y)
  if obj == UI.nowLine and UI.nowBox then y = y - 5 end   -- its box reaches five above the words
  obj:ClearAllPoints()
  obj:SetPoint("TOPLEFT", UI.frame, "TOPLEFT", PAD, y)
  obj:SetPoint("TOPRIGHT", UI.frame, "TOPRIGHT", -PAD, y)
end

------------------------------------------------------------------------
-- UPGRADES IN YOUR BAGS: a section at the foot of the panel, on every client (Adam's pick,
-- 24 Dec 2026: sheet N1, option 1). What the bag badges mark one by one, in one list: the
-- upgrades in the bags by how much they give, the biggest first, each with the worn item it
-- was measured against under its name. No text is cut - a long name wraps and the panel
-- grows with the list - and past ns.BAG_ROWS rows one line says how many more there are.
-- /stc bags turns the section off.
-- The bags are read again only when something an answer rests on has changed (an event of the
-- game, or the list the items are judged by): hovering an item redraws the panel, and it must
-- not send sixty items through the scoring each time.
------------------------------------------------------------------------
ns.BAG_ROWS = 5
ns.bagListDirty = true
ns.bagR = {}     -- [link] = the reading behind bagCache[link], set in the same breath
ns.BagUpgradeList = function()
  -- The key names what the list was judged by. Only TBC has a table of weights (the same table
  -- for as long as the spec is); the other four clients hand out a fresh empty one at every
  -- refresh, and its address in the key made every refresh read all the bags again.
  local w, db = curCtx.weights, StatCapDB or {}
  local key = tostring(curCtx.role) .. ((type(w) == "table" and next(w) ~= nil) and tostring(w) or "")
    .. tostring(curCtx.context) .. tostring(ns.fvSd)
    .. tostring(curCtx.retailSd) .. tostring(ns.bagListKey and ns.bagListKey() or "")
    .. tostring(db.minUpgrade) .. tostring(db.armorStrict)
  if not ns.bagListDirty and ns.bagList and ns.bagList.key == key then return ns.bagList end
  -- In a fight the ratings move with every proc and each move redraws the panel; what lies in
  -- the bags is the same, and nobody swaps gear from this list mid-fight. The list waits.
  if ns.bagList and type(UnitAffectingCombat) == "function" and UnitAffectingCombat("player") then return ns.bagList end
  local getLink = (C_Container and C_Container.GetContainerItemLink) or rawget(_G, "GetContainerItemLink")
  local getSlots = (C_Container and C_Container.GetContainerNumSlots) or rawget(_G, "GetContainerNumSlots")
  local list, seen = { key = key }, {}
  wipe(ns.bagR)      -- holds the readings of what lies in the bags now, and nothing older
  if type(getLink) == "function" and type(getSlots) == "function" then
    for bag = 0, 4 do
      for slot = 1, tonumber(safe(getSlots, bag)) or 0 do
        local link = safe(getLink, bag, slot)
        if type(link) == "string" and not seen[link] then
          seen[link] = true
          local pct = bagUpgradePct(link, true)
          local r = pct and (ns.bagR[link] or evalItem(link))
          if r then
            local vs = (r.why and r.why.vs) or (r.vsName ~= "empty slot" and r.vsName) or nil
            local _, class = UnitClass("player")
            list[#list + 1] = { link = link, name = r.name or "?", sort = pct, pct = r.pct and pct or nil, vs = vs,
              lines = ns.WhyLines(r, link, class, (ns.fvSd and ns.fvSd.whyKey) or ns.whySpec, UnitLevel("player")) }
          end
        end
      end
    end
  end
  table.sort(list, function(a, b)
    if a.sort ~= b.sort then return a.sort > b.sort end
    return a.name < b.name
  end)
  ns.bagList, ns.bagListDirty = list, false
  return list
end
------------------------------------------------------------------------
-- WHY? (Adam's pick, 27 Dec 2026: sheet "why-brevet", option 1): a letter at the end of each
-- row of UPGRADES IN YOUR BAGS. A click unfolds it into a note beside the panel that says in a
-- line or two what makes the item an upgrade; a click on the letter or the note folds it up
-- again. The words are made from the reckoning Shift shows on the tooltip (r.why), so the two
-- cannot disagree. It gives the reason and no advice: what any player knows is not said.
------------------------------------------------------------------------
-- The strike a spec is known by, for the line about a weapon's speed. Under level 40 the
-- talent may not be there yet, and the line says "your strikes".
ns.WHY_STRIKE = { ["WARRIOR/Arms"] = "Mortal Strike", ["ROGUE/Combat"] = "Sinister Strike",
  ["SHAMAN/Enhancement"] = "Stormstrike" }
ns.WHY_NAME = { Gems = "socket stats", ["Armor Pen"] = "Armor Penetration" }
-- Caster stats on a weapon a warrior, rogue or hunter swings: counted a tenth, never a reason.
ns.WHY_CASTER = { ["Spell Damage"] = true, ["Healing Power"] = true, ["Spell Power"] = true, Healing = true,
  ["Spell Hit"] = true, ["Spell Crit"] = true, ["Spell Haste"] = true, ["Spell Piercing"] = true, MP5 = true }
-- Is the new weapon the one with more damage per second, and does it swing slower? Each nil when it
-- cannot be told (two weapons come off, or the tooltip did not say).
ns.WhySwing = function(link, vs)
  local function speed(l)
    local x = ns.wxSeen[l]
    if x and x.speed then return x.speed end
    local st = ns.fvSd and ns.ForeverItemStats and ns.ForeverItemStats(l)
    return st and st.speed
  end
  for _, slot in ipairs({ 16, 17, 18 }) do
    local worn = GetInventoryItemLink("player", slot)
    if worn and vs and GetItemInfo(worn) == vs then
      local new, old, a, b = getWeaponDPS(link), getWeaponDPS(worn), speed(link), speed(worn)
      local more, slower
      if new and old and new ~= old then more = new > old end
      if a and b and a ~= b then slower = a > b end
      return more, slower
    end
  end
end
-- The note's lines: { { up = true or false, text = "..." }, ... }, the gains first; nil when
-- there is no reckoning to tell from.
ns.WhyLines = function(r, link, class, specKey, level)
  local why = r and r.why
  if not why or #why.rows == 0 then return nil end
  local physical = class == "WARRIOR" or class == "ROGUE" or class == "HUNTER"
  local out, stats = {}, { [true] = {}, [false] = {} }
  local function say(up, text) out[#out + 1] = { up = up, text = text } end
  if not why.vs then say(true, "You have nothing in that slot.") end
  local function weapon(up, row)
    if row[1] == "Chance on hit" then
      say(up, up and "Its chance on hit, about one proc a minute." or "Less from chance on hit.")
      return
    end
    -- the damage did not move the way the damage per second did: the swing's speed did it, where
    -- the speed did move that way (each kind of weapon has a usual speed of its own)
    local more, slower = ns.WhySwing(link, why.vs)
    if more ~= up and slower == up then
      local strike = (level or 0) >= 40 and ns.WHY_STRIKE[specKey or ""]
      say(up, (up and "Slower swing: " or "Faster swing: ") .. (strike and (strike .. " hits ") or "your strikes hit ")
        .. (up and "harder." or "softer."))
    else
      say(up, up and "More weapon damage." or "Less weapon damage.")
    end
  end
  for _, up in ipairs({ true, false }) do
    local at
    for _, row in ipairs(why.rows) do                    -- the biggest first (Whole.whyRows)
      if (row[2] > 0) == up and not (physical and ns.WHY_CASTER[row[1]]) then
        if row[1] == "Weapon damage" or row[1] == "Chance on hit" then weapon(up, row)
        elseif #stats[up] < 3 then
          if not at then say(up, ""); at = #out end      -- keeps the stats' place among the lines
          local name = ns.WHY_NAME[row[1]] or (row[1]:match("^Weapon Skill")) or row[1]
          local twice
          for _, n in ipairs(stats[up]) do twice = twice or n == name end
          if not twice then table.insert(stats[up], name) end
        end
      end
    end
    if at then
      local n = stats[up]
      local list = #n > 1 and (table.concat(n, ", ", 1, #n - 1) .. " and " .. n[#n]) or n[1]
      out[at].text = (up and "More " or "Less ") .. list .. "."
    end
  end
  return #out > 0 and out or nil
end

-- The parchment. It hangs on the panel, so it moves, scales and closes with it.
UI.WhyNote = function()
  if UI.whyNote then return UI.whyNote end
  local p = CreateFrame("Button", "StatCapWhyNote", UI.frame)
  p:SetSize(196, 100)
  p:SetFrameStrata("HIGH")
  p:SetClampedToScreen(true)
  p:RegisterForClicks("LeftButtonUp")
  p:SetScript("OnClick", function() ns.WhyToggle(nil) end)
  local bg = p:CreateTexture(nil, "BACKGROUND")
  bg:SetAllPoints()
  bg:SetTexture("Interface\\QuestFrame\\QuestBG")
  bg:SetTexCoord(0, 300 / 512, 0, 336 / 512)            -- the sheet of parchment on that texture
  local ink = CreateFrame("Frame", nil, p)              -- the writing: shown once the sheet is open
  ink:SetAllPoints()
  p.ink = ink
  local title = ink:CreateFontString(nil, "ARTWORK", "GameFontNormal")
  title:SetFont("Fonts\\MORPHEUS.TTF", 18, "")
  title:SetTextColor(0.16, 0.08, 0.01); title:SetShadowOffset(0, 0); title:SetShadowColor(0, 0, 0, 0)
  title:SetPoint("TOPLEFT", 16, -13)
  title:SetText("Why?")
  p.title, p.lines = title, {}
  p:SetScript("OnUpdate", function(self, elapsed)
    if not self.full then return end
    self.t = math.min(1, (self.t or 1) + (elapsed or 0) / 0.18)
    self:SetHeight(math.max(14, self.full * self.t))
    if self.t >= 1 then self.full = nil; self.ink:Show() end
  end)
  p:Hide()
  UI.whyNote = p
  return p
end
-- Writes the note for a row of the list and puts it beside the panel, level with the row: on the
-- right, or on the left when the screen ends there. unfold: it was just clicked open.
UI.ShowWhy = function(row, e, unfold)
  local p = UI.WhyNote()
  local wide = p:GetWidth() - 34
  local y = -13 - math.max(p.title:GetStringHeight(), 16) - 5
  for i = 1, math.max(#e.lines, #p.lines) do
    local ln, fs = e.lines[i], p.lines[i]
    if ln and not fs then
      fs = p.ink:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
      fs:SetJustifyH("LEFT"); fs:SetShadowOffset(0, 0); fs:SetShadowColor(0, 0, 0, 0); fs:SetTextColor(0.2, 0.1, 0.02)
      if fs.SetWordWrap then fs:SetWordWrap(true) end
      p.lines[i] = fs
    end
    if ln then
      fs:SetWidth(wide)
      fs:SetText((ln.up and "|cff14581b+|r " or "|cff8c1a0c-|r ") .. ln.text)
      fs:ClearAllPoints(); fs:SetPoint("TOPLEFT", p, "TOPLEFT", 16, y)
      fs:Show()
      y = y - math.max(fs:GetStringHeight(), 10) - 5
    elseif fs then fs:Hide() end
  end
  local high = -y + 12
  local right = UI.frame:GetRight()
  local screen = UIParent:GetRight()
  local scale = UI.frame:GetEffectiveScale() / UIParent:GetEffectiveScale()
  local left = right and screen and (right + 6 + p:GetWidth()) * scale > screen
  p:ClearAllPoints()
  if left then p:SetPoint("TOPRIGHT", UI.frame, "TOPLEFT", -6, row.y + 8)
  else p:SetPoint("TOPLEFT", UI.frame, "TOPRIGHT", 6, row.y + 8) end
  if unfold then
    p.full, p.t = high, 0
    p.ink:Hide(); p:SetHeight(14)
  elseif p.full then p.full = high                      -- redrawn while it unfolds
  else p:SetHeight(high) end
  p:Show()
end
-- A click on a letter opens its note, or folds it up when it is the one that is open.
ns.WhyToggle = function(link)
  ns.whyOpen = (link and ns.whyOpen ~= link) and link or nil
  ns.whyUnfold = ns.whyOpen ~= nil
  for _, row in ipairs(UI.bagRows or {}) do UI.WhyLetter(row, row.e) end
  if not ns.whyOpen and UI.whyNote then UI.whyNote:Hide() end
end
UI.WhyLetter = function(row, e)
  row.e = e
  if not (e and e.lines) then
    if row.why then row.why:Hide() end
    return
  end
  if not row.why then
    local b = CreateFrame("Button", nil, UI.frame)
    b:SetSize(16, 16)
    b:RegisterForClicks("LeftButtonUp")
    local tx = b:CreateTexture(nil, "ARTWORK")
    tx:SetAllPoints(); tx:SetTexture("Interface\\Icons\\INV_Letter_15"); tx:SetTexCoord(0.07, 0.93, 0.07, 0.93)
    local glow = b:CreateTexture(nil, "BACKGROUND")     -- gold round the letter whose note is open
    glow:SetPoint("TOPLEFT", -1, 1); glow:SetPoint("BOTTOMRIGHT", 1, -1)
    glow:SetColorTexture(1, 0.82, 0, 1)
    b.glow = glow
    b:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
    b:SetScript("OnClick", function() if row.e then ns.WhyToggle(row.e.link) end end)
    row.why = b
  end
  row.why:ClearAllPoints()
  row.why:SetPoint("TOPRIGHT", UI.frame, "TOPRIGHT", -PAD, row.y + 1)
  row.why:Show()
  local open = ns.whyOpen == e.link
  row.why.glow:SetShown(open)
  if open then
    UI.ShowWhy(row, e, ns.whyUnfold)
    ns.whyUnfold = false
  end
end

-- Places the section from y down and returns the y under it (y itself when there is nothing
-- to show). Called by every client's layout, right before the panel takes its height.
UI.BagUpgrades = function(y)
  local f = UI.frame
  if not f then return y end
  if UI.Dress then UI.Dress() end     -- every layout passes here last: the headings get their rules
  if not UI.bagHeader then
    UI.bagHeader = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    UI.bagHeader:SetJustifyH("LEFT")
    UI.bagMore = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    UI.bagMore:SetJustifyH("LEFT")
    UI.bagRows = {}
    for i = 1, ns.BAG_ROWS do
      local row = { name = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"),
                    pct = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"),
                    sub = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall") }
      row.name:SetJustifyH("LEFT"); row.sub:SetJustifyH("LEFT"); row.pct:SetJustifyH("RIGHT")
      if row.name.SetWordWrap then row.name:SetWordWrap(true); row.sub:SetWordWrap(true) end
      UI.bagRows[i] = row
    end
  end
  local list = (StatCapDB and StatCapDB.bagList == false or not f:IsShown()) and {} or ns.BagUpgradeList()
  local function hide(row) row.name:Hide(); row.pct:Hide(); row.sub:Hide(); UI.WhyLetter(row, nil) end
  -- an open note goes with its item: worn, sold, or past the last row
  local open
  for i, e in ipairs(list) do if i <= ns.BAG_ROWS and e.lines and e.link == ns.whyOpen then open = true end end
  if not open then
    ns.whyOpen = nil
    if UI.whyNote then UI.whyNote:Hide() end
  end
  if #list == 0 then
    UI.bagHeader:Hide(); UI.bagMore:Hide()
    for _, row in ipairs(UI.bagRows) do hide(row) end
    if UI.Rule then UI.Rule("bagHeader") end
    return y
  end
  local big, strong = ns.UpgradeSteps()
  y = y - 6
  UI.bagHeader:SetText("|cffffd100UPGRADES IN YOUR BAGS|r")
  PlaceRow(UI.bagHeader, y); UI.bagHeader:Show()
  if UI.Rule then UI.Rule("bagHeader") end
  y = y - math.max(UI.bagHeader:GetStringHeight() + 4, 16)
  for i, row in ipairs(UI.bagRows) do
    local e = list[i]
    if e then
      local hex = (not e.pct or e.pct >= big) and "bf5aff" or (e.pct >= strong and "ffb020" or "40ff9a")
      local icon = rawget(_G, "GetItemIcon") and GetItemIcon(e.link)
      row.pct:SetText("|cff" .. hex .. (e.pct and string.format("+%.1f%%", math.min(e.pct, 999)) or "empty slot") .. "|r")
      row.pct:ClearAllPoints()
      row.pct:SetPoint("TOPRIGHT", f, "TOPRIGHT", -PAD - 21, y)      -- the letter stands after it
      row.y = y
      UI.WhyLetter(row, e)
      -- the item in its own colour (its link carries it), wrapping left of the percent
      row.name:SetText((icon and ("|T" .. icon .. ":14:14:0:0|t ") or "") .. (e.link:match("(|c%x+).-|h%[") or "")
        .. e.name .. "|r")
      -- a width of its own, so a long name wraps under itself and its height can be asked for
      local wide = (f:GetWidth() or 268) - 2 * PAD
      row.name:ClearAllPoints()
      row.name:SetWidth(wide - 93)
      row.name:SetPoint("TOPLEFT", f, "TOPLEFT", PAD, y)
      row.name:Show(); row.pct:Show()
      y = y - math.max(row.name:GetStringHeight(), 12) - 1
      if e.vs then
        row.sub:SetText("over " .. e.vs)
        row.sub:ClearAllPoints()
        row.sub:SetWidth(wide - 21)
        row.sub:SetPoint("TOPLEFT", f, "TOPLEFT", PAD, y)
        row.sub:Show()
        y = y - math.max(row.sub:GetStringHeight(), 10)
      else row.sub:Hide() end
      y = y - 5
    else hide(row) end
  end
  if #list > #UI.bagRows then
    UI.bagMore:SetText(string.format("+%d more", #list - #UI.bagRows))
    PlaceRow(UI.bagMore, y); UI.bagMore:Show()
    y = y - math.max(UI.bagMore:GetStringHeight() + 2, 12)
  else UI.bagMore:Hide() end
  return y
end

------------------------------------------------------------------------
-- YOUR OWN ORDER: arrows on the panel's stat list (Adam's pick, 24 Dec 2026: sheet N3, option
-- 1). Every engine but TBC's values a stat by its place in the list, so moving a stat up or
-- down is all it takes: the list is kept per character and specialization, the panel says
-- "your own order" in amber by the heading, and one button goes back to the guide's order.
-- An own order comes before every list the addon would pick itself, the leveling one too.
-- TBC has no arrows: its verdicts rest on weights per point, not on the order shown.
-- The list a spec is judged by is handed out through ns.OwnOrder wherever an engine or a panel
-- fetches it: the guide's own table, or a stand-in with the same fields and the player's order.
------------------------------------------------------------------------
ns.OwnKey = function(class, spec, leveling)
  return tostring(UnitName and UnitName("player") or "?") .. "-" .. tostring(GetRealmName and GetRealmName() or "?")
    .. ":" .. tostring(class) .. "/" .. tostring(spec) .. (leveling and "/leveling" or "")
end
ns.ownProxy = {}
-- The saved order is matched against the list it stands in for, every time it is used: a class's
-- leveling list and its level-60 list are different lists (each has its own saved order), and a
-- guide's list can gain or lose a stat with an update. The stats the list still has keep the
-- player's order among themselves; a stat the list has gained stays where the guide puts it (it
-- was priced as "not on the list" before, 24 Dec 2026); one the list no longer has is dropped.
ns.OwnOrder = function(sd, class, spec)
  local own = sd and StatCapDB and StatCapDB.own and StatCapDB.own[ns.OwnKey(class, spec, sd.leveling)]
  if type(own) ~= "table" or #own == 0 then return sd end
  local base = sd.stats
  if type(base) == "table" and type(base[1]) == "string" then
    local has, kept, taken = {}, {}, {}
    for _, name in ipairs(base) do
      if has[name] then return sd end   -- a list that names a stat twice is left as the guide has it
      has[name] = true
    end
    for _, name in ipairs(own) do
      if has[name] and not taken[name] then taken[name] = true; kept[#kept + 1] = name end
    end
    local merged, k, same = {}, 0, true
    for i, name in ipairs(base) do
      if taken[name] then k = k + 1; merged[i] = kept[k] else merged[i] = name end
      if merged[i] ~= name then same = false end
    end
    if same then return sd end      -- nothing of the player's own is left in it: the guide's order
    own = merged
  end
  local id = tostring(sd) .. "|" .. table.concat(own, ",")
  local px = ns.ownProxy[id]
  if not px then
    px = setmetatable({ stats = own, ownOrder = true, guide = sd }, { __index = sd })
    ns.ownProxy[id] = px
  end
  return px
end
ns.OwnChanged = function()
  UI.hoverLink = nil
  ns.bagListDirty, ns.fvTotal = true, nil
  curCtx.wholeMists, curCtx.wholeRetail, curCtx.retailSd = nil, nil, nil
  wipe(bagCache)
  if Refresh then Refresh() end
end
ns.OwnMove = function(idx, dir)
  local st = UI.ownState
  local j = idx + dir
  if not st or j < 1 or j > #st.list then return end
  local new = {}
  for i, name in ipairs(st.list) do new[i] = name end
  new[idx], new[j] = new[j], new[idx]
  StatCapDB.own = StatCapDB.own or {}
  StatCapDB.own[ns.OwnKey(st.class, st.spec, st.leveling)] = new
  ns.OwnChanged()
end
ns.OwnReset = function()
  local st = UI.ownState
  if not (st and StatCapDB.own) then return end
  StatCapDB.own[ns.OwnKey(st.class, st.spec, st.leveling)] = nil
  ns.OwnChanged()
end
-- The arrows beside the rows of the list just drawn. list: the stats in the order shown;
-- offset: rows above the first stat (retail lists item level and the primary first). Called
-- with no list where the panel shows none. Only for your own class: MANUAL browsing another
-- class shows its guide, and nothing of yours is judged by it.
UI.OwnControls = function(list, class, spec, sd, offset)
  UI.ownBtns = UI.ownBtns or {}
  offset = offset or 0
  local _, mine = UnitClass("player")
  local on = (list and sd and class == mine and #list > 1) and true or false
  UI.ownState = on and { list = list, class = class, spec = spec, own = sd.ownOrder and true or false,
                         leveling = sd.leveling and true or false } or nil
  for i = 1, PRIO_MAX do
    local b, idx = UI.ownBtns[i], i - offset
    if on and idx >= 1 and idx <= #list then
      if not b then
        b = {}
        for k, dir in pairs({ up = -1, down = 1 }) do
          local btn = CreateFrame("Button", nil, UI.frame)
          btn:SetSize(14, 14)
          btn:SetNormalTexture(dir < 0 and "Interface\\Buttons\\Arrow-Up-Up" or "Interface\\Buttons\\Arrow-Down-Up")
          btn:SetPushedTexture(dir < 0 and "Interface\\Buttons\\Arrow-Up-Down" or "Interface\\Buttons\\Arrow-Down-Down")
          btn:SetPoint("RIGHT", UI.prio[i], "RIGHT", dir < 0 and -18 or -2, dir < 0 and 2 or -2)
          btn.dir = dir
          btn:SetScript("OnClick", function(self) ns.OwnMove(self.idx, self.dir) end)
          b[k] = btn
        end
        UI.ownBtns[i] = b
      end
      b.up.idx, b.down.idx = idx, idx
      if idx > 1 then b.up:Show() else b.up:Hide() end
      if idx < #list then b.down:Show() else b.down:Hide() end
    elseif b then b.up:Hide(); b.down:Hide() end
    -- the row's number stands clear of its arrows
    local v = UI.prio[i] and UI.prio[i].scVal
    if v then
      v:ClearAllPoints()
      v:SetPoint("RIGHT", UI.prio[i], "RIGHT", (on and idx >= 1 and idx <= #list) and -38 or -4, 0)
    end
  end
  if on and sd.ownOrder then      -- the heading says whose order it is, in place of the guide's name
    local t = (UI.prioHeader:GetText() or ""):gsub("%s*|cff888888%(.-%)|r%s*$", "")
    UI.prioHeader:SetText(t .. "  |cffffb020your own order|r")
  end
end
-- The way back, on a line of its own under the list; takes no room while the guide's order stands.
UI.OwnResetRow = function(y)
  if not (UI.ownState and UI.ownState.own) then
    if UI.ownReset then UI.ownReset:Hide() end
    return y
  end
  if not UI.ownReset then
    UI.ownReset = MakeButton(UI.frame, function() ns.OwnReset() end)
    UI.ownReset.text:SetTextColor(1, 0.82, 0)
  end
  UI.ownReset:SetLabel("Back to the guide's order")
  UI.ownReset:ClearAllPoints()
  UI.ownReset:SetPoint("TOPLEFT", UI.frame, "TOPLEFT", PAD, y - 3)
  UI.ownReset:Show()
  return y - 26
end

------------------------------------------------------------------------
-- RETAIL path. Detect spec via GetSpecialization, read live secondaries, and
-- coach item level > primary > secondary priority (no caps). Fills the SAME
-- widgets as the classic Refresh; classic code is never touched on retail.
------------------------------------------------------------------------
local function RetailDetect()
  local _, detClass = UnitClass("player")
  local db = StatCapDB
  local class, specName
  if db.manual then
    class = db.manualClass or detClass
  else
    class = detClass
    local idx = safe(GetSpecialization)
    if idx and type(GetSpecializationInfo) == "function" then
      local sid, name = safe(GetSpecializationInfo, idx)
      specName = RetailSpecKey(sid, name)
    end
  end
  local roster = ns.SpecData()
  local rc = roster and roster.classes and roster.classes[class]
  if not rc then
    class = (roster and roster.classOrder and roster.classOrder[1]) or class
    rc = roster and roster.classes and roster.classes[class]
  end
  -- Manual mode must always land on a real spec: a spec name left over from
  -- another class falls back to the first spec of the class now selected.
  if db.manual then
    specName = db.manualSpec
    if rc and not (specName and rc.specs and rc.specs[specName]) then
      specName = rc.specOrder and rc.specOrder[1]
    end
  end
  local sd = rc and specName and rc.specs and rc.specs[specName] or nil
  return class, specName, sd
end

-- Midnight 12.x: combat stats become "secret" values while in combat and any
-- arithmetic on them errors. Strip them to nil; the UI shows "(combat)" instead.
local function desecret(v)
  if v == nil then return nil end
  if issecretvalue and issecretvalue(v) then return nil end
  local ok = pcall(function() return v + 0 end)
  if ok then return v end
  return nil
end

local function ReadSecondaries()
  return {
    Crit        = desecret(safe(GetCritChance)),
    Haste       = desecret(safe(GetHaste)),
    Mastery     = desecret(safe(GetMasteryEffect)),
    Versatility = desecret(safe(GetCombatRatingBonus, CR_VERSATILITY)),
  }
end

-- Raw secondary RATING - what the diminishing-returns thresholds are defined in.
-- Haste/Crit rating is one number for melee/ranged/spell, so the melee index is
-- fine for every spec. Same desecret guard as the percentages: in combat these
-- come back as secret values and the bars say "(combat)".
local CR_IDX = {
  Haste       = CR_HASTE_MELEE or 20,
  Crit        = CR_CRIT_MELEE or 9,
  Mastery     = CR_MASTERY or 26,
  Versatility = CR_VERSATILITY_DAMAGE_DONE or 29,
}
local function ReadRatings()
  local t = {}
  for name, idx in pairs(CR_IDX) do t[name] = desecret(safe(GetCombatRating, idx)) end
  return t
end

-- Where a rating sits against its DR ladder. Returns bracket (0 = below the first
-- threshold, 1..5 = paying 10..50% more per point), the rating over the threshold,
-- and the width of one bracket. nil dr = stat has no ladder in the data.
local function DRState(name, rating)
  local dr = D.retail and D.retail.DR and D.retail.DR[name]
  if not dr or not rating then return nil end
  local width = dr / 3
  local over = rating - dr
  local bracket = 0
  if over > 0 then bracket = math.min(5, math.ceil(over / width)) end
  return bracket, over, width, dr
end

local function RefreshRetail()
  if not UI.frame then return end
  local class, specName, sd = RetailDetect()
  if ns.OwnOrder then sd = ns.OwnOrder(sd, class, specName) end
  curCtx.role = nil               -- classic scoring path stays off on retail
  curCtx.weights = {}
  curCtx.retailSd = sd or false   -- cache for retail gear-compare (tooltip + bags)
  wipe(bagCache)
  UI.gemBtn:Hide(); UI.enchBtn:Hide()   -- retail: gem/enchant = your #1 secondary (see notes)

  local level = UnitLevel("player") or 1
  local cc = (RAID_CLASS_COLORS and class and RAID_CLASS_COLORS[class]) or { r = 1, g = 1, b = 1 }
  local hex = string.format("%02x%02x%02x", cc.r * 255, cc.g * 255, cc.b * 255)
  UI.info:SetText(string.format("Lv %d  |cff%s%s|r  \226\128\162  %s",
    level, hex, class or "?", specName or "no spec"))

  local manual = StatCapDB.manual
  UI.classBtn:SetLabel(class or "?")
  UI.specBtn:SetLabel(specName or "?")
  UI.autoBtn:SetLabel(manual and "|cffffff00MANUAL|r" or "|cff40ff40AUTO|r")
  UI.classBtn:SetAlpha(manual and 1 or 0.45)
  UI.specBtn:SetAlpha(manual and 1 or 0.45)
  UI.specBtn:SetPoint("LEFT", UI.classBtn, "RIGHT", 4, 0)
  -- Keep the row inside the frame: AUTO pins to the right edge, and the Spec
  -- button shrinks (text truncates) if a long spec name would overflow.
  UI.autoBtn:ClearAllPoints()
  UI.autoBtn:SetPoint("RIGHT", UI.autoBtn:GetParent(), "RIGHT", 0, 0)
  local rowW = UI.autoBtn:GetParent():GetWidth() or 0
  local maxSpec = rowW - UI.classBtn:GetWidth() - UI.autoBtn:GetWidth() - 12
  if maxSpec > 40 and UI.specBtn:GetWidth() > maxSpec then
    UI.specBtn:SetWidth(maxSpec)
    UI.specBtn.text:SetWidth(maxSpec - 12)
  end
  -- Row 2 is empty on retail: gems/enchants live in the notes, and there are no
  -- leveling/pre-raid/endgame tiers to cycle - the button only ever restated the
  -- flavor and did nothing when clicked.
  UI.ctxBtn:Hide()
  UI.row2:Hide()
  UI.prioHeader:SetText("|cffffd100PRIORITY|r")

  local display = {}
  if sd then
    -- No "(biggest upgrade)" / "(main stat)" tags: a numbered list already says
    -- which entry matters most, and the panel header already says the spec.
    display[#display + 1] = "Item Level"
    display[#display + 1] = (sd.primary or "Primary")
    for _, st in ipairs(sd.stats or {}) do display[#display + 1] = st end
  end
  for i = 1, PRIO_MAX do
    local t, e = UI.prio[i], display[i]
    if e then t:SetText("|cffaaaaaa" .. i .. ".|r  " .. e); t:Show()
    else t:SetText(""); t:Hide() end
  end
  if UI.OwnControls then UI.OwnControls(sd and sd.stats, class, specName, sd, 2) end

  -- Live secondaries against their diminishing-returns thresholds. Retail has no
  -- caps, but it has this: rating past the first DR point buys 10% less, and each
  -- further bracket 10% more. So the bar is "how far to the DR point", full = you
  -- are there, colour = which bracket you are paying. Where the spec's guide states
  -- a rating target (Sub Rogue haste, Elemental mastery) a tick marks it.
  -- These are always read off YOUR character - there is no way to read another
  -- spec's stats, you don't have them. Browsing someone else's spec in MANUAL
  -- therefore leaves a Shaman priority list above a Rogue's numbers, so say so
  -- rather than let the panel look like it half-updated.
  local sec, rat = ReadSecondaries(), ReadRatings()
  UI.capHeader:SetText("|cffffd100YOUR SECONDARIES|r  |cff888888(Diminishing Returns)|r")
  UI.capHeader:Show()
  -- Ordered by what the spec actually wants rather than a fixed Crit/Haste/Mastery
  -- list: your own numbers read in the spec's priority order is the comparison that
  -- answers "what should I chase next". All four always show.
  local SECONDARY = { Crit = true, Haste = true, Mastery = true, Versatility = true }
  local show, seen = {}, {}
  for _, name in ipairs((sd and sd.stats) or {}) do
    if SECONDARY[name] and not seen[name] then
      seen[name] = true
      show[#show + 1] = name
    end
  end
  for _, name in ipairs({ "Crit", "Haste", "Mastery", "Versatility" }) do
    if not seen[name] then show[#show + 1] = name end
  end
  local overDR, belowTarget = {}, {}
  for i = 1, BAR_MAX do
    local b, name = UI.bars[i], show[i]
    if name then
      local pct, r = sec[name], rat[name]
      local bracket, over, _, dr = DRState(name, r)
      local tgt = sd and sd.targets and sd.targets[name] and sd.targets[name][1]
      -- Label: stat name plus the guide target's NUMBER only. Spelling out every
      -- context ("~1100 raid / ~700 M+") ran into the value text and got clipped
      -- mid-word. The number is what you gear against; which context it belongs
      -- to is spelled out in the NOW line and in full behind the "i".
      if tgt then
        b.label:SetText(name .. "  |cff888888target ~" .. tgt[1] .. "|r")
      else
        b.label:SetText(name)
      end
      -- tick at the target, as a fraction of the DR ladder (clamped to the bar)
      if tgt and dr then
        b.bar.markFrac = math.min(1, tgt[1] / dr)
        local w = b.bar:GetWidth()
        if w and w > 0 then
          b.bar.mark:ClearAllPoints()
          b.bar.mark:SetPoint("LEFT", b.bar, "LEFT", w * b.bar.markFrac, 0)
        end
        b.bar.mark:Show()
      else
        b.bar.markFrac = nil
        b.bar.mark:Hide()
      end
      if r == nil or pct == nil then
        b.bar:SetValue(0)
        b.bar:SetStatusBarColor(0.3, 0.55, 0.9)
        b.val:SetText("|cff888888(combat)|r")
      elseif not dr then
        b.bar:SetValue(0)
        b.bar:SetStatusBarColor(0.3, 0.55, 0.9)
        b.val:SetText(fmt(pct) .. "%")
      else
        b.bar:SetValue(math.min(1, r / dr))
        if bracket == 0 then b.bar:SetStatusBarColor(0.3, 0.55, 0.9)      -- below DR: blue
        elseif bracket == 1 then b.bar:SetStatusBarColor(0.85, 0.65, 0.1) -- first bracket: gold
        else b.bar:SetStatusBarColor(0.8, 0.25, 0.2) end                  -- deeper: red
        local ratingTxt
        if bracket == 0 then
          ratingTxt = string.format("|cff888888%d / %d|r", math.floor(r + 0.5), dr)
        else
          ratingTxt = string.format("|cffffa000%d (+%d, -%d%%)|r",
            math.floor(r + 0.5), math.floor(over + 0.5), bracket * 10)
          overDR[#overDR + 1] = { name, bracket, over }
        end
        b.val:SetText(fmt(pct) .. "%   " .. ratingTxt)
        if tgt and r < tgt[1] then belowTarget[#belowTarget + 1] = { name, tgt[1] - r, tgt[2] } end
      end
      b:Show()
    else b:Hide() end
  end

  -- NOW line: the concrete "what to chase" answer built from the bars above.
  if sd then
    local top = (sd.stats and sd.stats[1]) or "your top secondary"
    local parts = { "Item level first, then " .. (sd.primary or "primary") .. ". Favor " .. top .. "." }
    for _, o in ipairs(overDR) do
      parts[#parts + 1] = string.format("%s is past its DR (+%d rating) - each point there buys %d%% less.",
        o[1], math.floor(o[3] + 0.5), o[2] * 10)
    end
    for _, t in ipairs(belowTarget) do
      parts[#parts + 1] = string.format("%s target (%s): %d rating to go.", t[1], t[3], math.floor(t[2] + 0.5))
    end
    UI.nowLine:SetText("|cffffd100NOW:|r |cffffffff" .. table.concat(parts, " ") .. "|r")
  else
    UI.nowLine:SetText("|cffffd100NOW:|r |cffffffffPick a specialization to get advice. Item level is always your biggest upgrade.|r")
  end
  UI.nowLine:Show()

  -- Balance radar, fed from ratings (see MakeRadar). Hidden while the client is
  -- withholding stats in combat, because an all-zero diamond would read as data.
  if sec.Crit or sec.Haste or sec.Mastery or sec.Versatility then
    UpdateRadar(UI.radar, sec, sd and sd.stats)
    UI.radar:Show()
  else
    UI.radar:Hide()
  end

  -- Notes behind the "i" icon (RefreshNotes just renders UI.infoParts - flavor-neutral)
  UI.infoParts = {}
  if sd and sd.notes then UI.infoParts[#UI.infoParts + 1] = sd.notes end
  -- Guide rating targets in full. The bar label only has room for the number, so
  -- this is where "which one is the raid target" actually gets answered.
  if sd and sd.targets then
    for _, stat in ipairs({ "Crit", "Haste", "Mastery", "Versatility" }) do
      local tl = sd.targets[stat]
      if tl then
        local parts = {}
        for _, t in ipairs(tl) do parts[#parts + 1] = "~" .. t[1] .. " rating (" .. t[2] .. ")" end
        UI.infoParts[#UI.infoParts + 1] =
          stat .. " target from the guide: " .. table.concat(parts, ", ") ..
          ". The tick on the bar marks the first one."
      end
    end
  end
  -- Versatility's live value used to be quoted here because it had no bar. It has
  -- one now, so the note keeps only the part the bars can't say.
  UI.infoParts[#UI.infoParts + 1] =
    "Retail has no stat caps - item level dominates. What it has is diminishing returns on " ..
    "secondary RATING (level 90): Haste 1320, Crit 1380, Mastery 1380, Versatility 1620. " ..
    "Rating past that point buys 10% less; every further bracket (about a third of the " ..
    "threshold) costs another 10%, down to -50%. The bars run 0 to that first threshold: " ..
    "blue = below it, gold = first bracket, red = deeper. Rating over the line is not " ..
    "wasted, it just buys less than the same rating in a stat still under its line.\n\n" ..
    "Mastery is the odd one out: its rating follows the same ladder as Crit, but the " ..
    "percentage it turns into is scaled per spec - so 50% Mastery from 575 rating is " ..
    "perfectly normal. Read the rating against the line, not the percentage."
  if D.retail and D.retail.GEM_NOTE then UI.infoParts[#UI.infoParts + 1] = D.retail.GEM_NOTE end
  if UI.notesPopup and UI.notesPopup:IsShown() then RefreshNotes(specName) end

  -- Panel footer compare is a classic feature; tooltips carry the verdict on retail
  UI.compareHeader:Hide()
  UI.compareLine:Hide()

  -- Layout (mirror of the classic Refresh's layout pass - without this, nothing
  -- is anchored and the window renders empty)
  local y = -34
  PlaceRow(UI.info, y); y = y - math.max(UI.info:GetStringHeight() + 4, 18)
  PlaceRow(UI.row1, y); y = y - 24
  if UI.row2:IsShown() then PlaceRow(UI.row2, y); y = y - 26 end
  if UI.nowLine:IsShown() then
    PlaceRow(UI.nowLine, y); y = y - (UI.nowLine:GetStringHeight() + 8)
  end
  PlaceRow(UI.prioHeader, y); y = y - math.max(UI.prioHeader:GetStringHeight() + 4, 16)
  for i = 1, PRIO_MAX do
    if UI.prio[i]:IsShown() then PlaceRow(UI.prio[i], y); y = y - 15 end
  end
  if UI.OwnResetRow then y = UI.OwnResetRow(y) end
  y = y - 6
  PlaceRow(UI.capHeader, y); y = y - math.max(UI.capHeader:GetStringHeight() + 5, 18)
  for i = 1, BAR_MAX do
    if UI.bars[i]:IsShown() then PlaceRow(UI.bars[i], y); y = y - 34 end
  end
  if UI.radar:IsShown() then
    PlaceRow(UI.radar, y); y = y - (RADAR_H + 6)
  end
  -- Fixed floor = the tallest layout (rogue: 6 priorities + 3 cap bars), so the
  -- window keeps ONE size no matter which class/spec/context you toggle to.
  if UI.BagUpgrades then y = UI.BagUpgrades(y) end
  UI.frame:SetHeight(math.max(-y + PAD, 430))
  ns.FitScale()
end

------------------------------------------------------------------------
-- FOREVER path. Everything here was read off the beta client (1.60.1, 18 Sep
-- 2026), nothing is carried over from Vanilla by assumption. The skill list lives
-- in C_SkillInfo and each line is a struct: name, rank, maxRank, modifier,
-- tempPoints, isHeader, skillID, skillLineCategoryID. Category 6 is "Weapon
-- Skills" and Defense (skill 95) sits in it. Lines are picked by id and category,
-- never by name - names are localized. Stat priorities are deliberately absent:
-- Forever's talents are new and unmapped, and a guessed weight is worse than none.
------------------------------------------------------------------------
local FOREVER_WEAPON_CATEGORY, FOREVER_DEFENSE_ID = 6, 95

-- Weapon type -> skill line. This is Blizzard's own table, from the Forever
-- character sheet (Blizzard_UIPanels_Game/Camelot/PaperDollFrameStats.lua, build
-- 1.60.1.69913), which resolves the equipped weapon the same way: item id ->
-- GetItemInfoInstant -> weapon subclass -> skill id, and Unarmed for an empty hand.
local FOREVER_WEAPON_SKILL = {
  [W.SWORD1] = 43,  [W.AXE1] = 44,  [W.BOW] = 45,    [W.GUN] = 46,   [W.MACE1] = 54,
  [W.SWORD2] = 55,  [W.STAFF] = 136, [W.MACE2] = 160, [W.AXE2] = 172, [W.DAGGER] = 173,
  [W.THROWN] = 176, [W.XBOW] = 226,  [W.WAND] = 228,  [W.POLE] = 229, [W.FIST] = 473,
}
-- Fist weapons: that same file maps them to 162 (Unarmed) while the constants next
-- to it name 473 (Fist Weapons). Whichever of the two the character has wins.
local FOREVER_UNARMED_ID, FOREVER_FIST_ID = 162, 473
-- Bear and Cat Form fight with the "Feral Combat" line, not with the weapon in hand:
-- measured on the beta (25 Sep 2026) - fifteen Feral Combat skill-ups moved the sheet's
-- crit by exactly 15 x 0.04 while the mace's own skill-up moved nothing. Kept on ns:
-- this chunk is at Lua's limit of 200 locals.
ns.FOREVER_FERAL_ID = 3014

-- Skill ids of what the character is holding: main hand, off-hand, ranged slot -
-- except for a hunter, whose bow or gun is the weapon that matters, so the ranged
-- slot leads there (a level-1 hunter otherwise gets coached on the dagger).
-- "have" is the set of skill ids the character actually owns.
local function ForeverEquippedSkills(have)
  local ids, seen = {}, {}
  local _, class = UnitClass("player")
  -- Any form, as in Blizzard's own sheet code (Camelot/PaperDollFrameStats.lua,
  -- PaperDollFrame_GetEquippedWeaponSkillID: GetShapeshiftForm() ~= 0 -> 3014).
  if class == "DRUID" and have[ns.FOREVER_FERAL_ID] and (safe(GetShapeshiftForm) or 0) ~= 0 then
    return { ns.FOREVER_FERAL_ID }, { [ns.FOREVER_FERAL_ID] = true }
  end
  -- A hybrid hunter (Survival on Forever) fights in melee first: its melee weapon leads.
  local hybrid = ns.fvSd and ns.fvSd.attack == "hybrid"
  local order = (class == "HUNTER" and not hybrid) and { 18, 16, 17 } or { 16, 17, 18 }
  for _, slot in ipairs(order) do
    local id
    local itemID = GetInventoryItemID("player", slot)
    if itemID then
      local _, _, _, _, _, classID, subclassID = GetItemInfoInstant(itemID)
      if classID == WEAPON_CLASS_ID then id = FOREVER_WEAPON_SKILL[subclassID] end
      if id == FOREVER_FIST_ID and not have[id] then id = FOREVER_UNARMED_ID end
    elseif slot == 16 then
      id = FOREVER_UNARMED_ID
    end
    if id and not seen[id] then seen[id] = true; ids[#ids + 1] = id end
  end
  return ids, seen
end

local function ForeverSkills()
  local weapons, defense = {}, nil
  if not (C_SkillInfo and C_SkillInfo.GetNumSkillLines and C_SkillInfo.GetSkillLineInfo) then
    return weapons, defense
  end
  local n = safe(C_SkillInfo.GetNumSkillLines)
  if type(n) ~= "number" then return weapons, defense end
  for i = 1, n do
    local s = safe(C_SkillInfo.GetSkillLineInfo, i)
    if type(s) == "table" and not s.isHeader and s.skillLineCategoryID == FOREVER_WEAPON_CATEGORY then
      local rank, max = desecret(s.rank), desecret(s.maxRank)
      if rank and max and max > 0 then
        local line = { id = s.skillID, name = s.name or "?", rank = rank, max = max,
                       bonus = num(desecret(s.modifier)) + num(desecret(s.tempPoints)) }
        if s.skillID == FOREVER_DEFENSE_ID then defense = line else weapons[#weapons + 1] = line end
      end
    end
  end
  -- What you are holding comes first, in slot order; after that, whatever you
  -- have trained the most.
  local have = {}
  for _, line in ipairs(weapons) do have[line.id] = true end
  local order, equipped = ForeverEquippedSkills(have)
  local pos = {}
  for i, id in ipairs(order) do pos[id] = i end
  table.sort(weapons, function(a, b)
    local pa, pb = pos[a.id], pos[b.id]
    if pa or pb then
      if pa and pb then return pa < pb end
      return pa ~= nil
    end
    if a.rank ~= b.rank then return a.rank > b.rank end
    return a.name < b.name
  end)
  for _, line in ipairs(weapons) do line.equipped = equipped[line.id] or false end
  return weapons, defense
end

-- How much hit is enough. Forever's character sheet says it in words: the hit tooltip
-- is built from CR_<CLASS>_HIT_CAP_TOOLTIP (warrior, hunter and rogue have their own,
-- everyone else gets CR_DEFAULT_HIT_CAP_TOOLTIP), e.g. "To never miss Raid Bosses:
-- 8.00% Melee, 17.00% Spells, 27.00% Dual Wielding / To never miss Lvl %d Targets:
-- 5.00% Melee, 4.00% Spells, 24.00% Dual Wielding". The numbers are READ from that
-- text, by position rather than by word, so they follow the client's language and
-- any rebalancing Blizzard does. The constants are what the beta said on 20 Sep 2026
-- and are only the fallback for a text that no longer has the shape above.
local function ForeverCaps()
  local caps = { boss = { melee = 8, spell = 17, dual = 27 }, level = { melee = 5, spell = 4, dual = 24 }, fromGame = false }
  local _, class = UnitClass("player")
  local text = (class and rawget(_G, "CR_" .. class .. "_HIT_CAP_TOOLTIP")) or rawget(_G, "CR_DEFAULT_HIT_CAP_TOOLTIP")
  if type(text) ~= "string" then return caps end
  local n = {}
  for whole, frac in text:gmatch("(%d+)[%.,](%d+)%%") do
    local v = tonumber(whole .. "." .. frac)
    if v and v > 0 and v < 100 then n[#n + 1] = v end
  end
  if #n == 6 then
    caps.boss  = { melee = n[1], spell = n[2], dual = n[3] }
    caps.level = { melee = n[4], spell = n[5], dual = n[6] }
    caps.fromGame = true
  elseif #n == 4 then
    caps.boss  = { melee = n[1], spell = n[2] }
    caps.level = { melee = n[3], spell = n[4] }
    caps.fromGame = true
  end
  return caps
end

-- Measured on the beta on four classes (warrior, rogue, mage, paladin), melee and
-- ranged: every point a weapon skill sits below its maximum costs 0.04% crit with
-- that weapon. It is the same constant Blizzard's sheet uses for Defense.
local FOREVER_CRIT_PER_SKILL = 0.04

-- Forever's spec and item verdicts. Forever has ONE specialization per class (named after
-- the class) and keeps the three classic talent trees inside one trait tree, so the game
-- cannot be asked which tree you play: StatCap reads the points spent in each tree off the
-- talent window's three tree headings, and adds up the ranks you bought per tree by talent
-- name (StatCapData_Forever.lua) only on a client without them. The stat list for that tree
-- is Forever's own where its launch guides agree on a level-60 order (D.forever.specs), and
-- Era's (Wowhead Classic) as a stand-in for every other tree; the panel says which it is.
-- Everything lives on ns: this file sits at Lua's limit of 200 locals per chunk.
-- The item verdicts (ForeverItemStats/ItemScore/CharTotal/EvalItem) also judge on Classic
-- Era since 1.3.0: the same Vanilla items and tooltips, with Era's list set by its refresh.
do
  local function isSecretValue(v) return issecretvalue ~= nil and issecretvalue(v) and true or false end
  -- The points spent in each of the three trees, the way Forever's own talent window shows them
  -- in its tree headings (Blizzard_ClassTalentsFrame on Forever): one trait group per classic
  -- tree from C_Traits.GetGroupDisplayInfoByTreeID, laid out left to right in the order it
  -- returns them, and each group's spent count from C_Traits.GetGroupCurrencyInfo. No talent name
  -- in it, so it reads the same in every client language and is right for a talent the name list
  -- has not caught up with. Where all three headings name a tree the way Era does (an English
  -- client), each group goes to the tree its heading names; otherwise the window's order, which
  -- is Era's. A tree the currency answer leaves out (nothing spent in it: the window shows 0) or
  -- answers without a currency counts as 0. Nil when the client offers no such data or the
  -- currency call fails, so the names decide. The second return is what the client answered, for
  -- /stc dump: each group's id, order, skill line, heading, tree and spent count.
  ns.ForeverGroupPoints = function(TR, configID, treeID, class)
    if not (TR and TR.GetGroupDisplayInfoByTreeID and TR.GetGroupCurrencyInfo and treeID) then return nil end
    local infos = safe(TR.GetGroupDisplayInfoByTreeID, treeID)
    if type(infos) ~= "table" then return nil end
    local ids, raw = {}, {}
    for i, d in ipairs(infos) do
      local id = type(d) == "table" and tonumber(desecret(d.groupID)) or nil
      local name = type(d) == "table" and d.displayName or nil
      if isSecretValue(name) or type(name) ~= "string" or name == "" then name = nil end
      raw[i] = { groupID = id, order = type(d) == "table" and desecret(d.orderIndex) or nil,
                 skill = type(d) == "table" and desecret(d.skillLineID) or nil, name = name }
      if not id then return nil, raw end
      ids[i] = id
    end
    if #ids ~= 3 then return nil, raw end
    local tree = { 1, 2, 3 }
    local cd = D.era and D.era.classes and D.era.classes[class or ""]
    if cd and type(cd.tabSpec) == "table" then
      local byName, taken = {}, {}
      for i = 1, 3 do
        local word = raw[i].name and raw[i].name:match("^(%a+)")
        for t = 1, 3 do
          local era = type(cd.tabSpec[t]) == "string" and cd.tabSpec[t]:match("^(%a+)")
          if word and era == word and not taken[t] then byName[i], taken[t] = t, true; break end
        end
      end
      if byName[1] and byName[2] and byName[3] then tree = byName end
    end
    local cur = safe(TR.GetGroupCurrencyInfo, configID, ids)
    if type(cur) ~= "table" then return nil, raw end
    local pts = { 0, 0, 0 }
    for i = 1, 3 do
      raw[i].tree, raw[i].spent = tree[i], "none"
      for _, gi in ipairs(cur) do
        if type(gi) == "table" and tonumber(desecret(gi.traitNodeGroupID)) == ids[i] then
          local c = type(gi.currencyInfos) == "table" and gi.currencyInfos[1]
          if type(c) == "table" then
            pts[tree[i]] = tonumber(desecret(c.spent)) or 0
            raw[i].spent = pts[tree[i]]
          else
            raw[i].spent = "no currency"
          end
          break
        end
      end
    end
    return pts, raw
  end

  -- Ranks bought per tree. The trees' own spent counts decide (ns.ForeverGroupPoints above);
  -- the talents themselves (D.forever.talentSpell by spell id, any language; D.forever.talentTree by
  -- English name) decide only on a client that offers no such counts,
  -- and are always read too, so /stc dump shows both readings side by side.
  -- detail = also list every talent with ranks, for /stc dump.
  -- Cached until the talents change (the event handler clears ns.foreverTalents). A reading made
  -- before the talent tree is there to read is not kept: the next look tries again.
  ns.ForeverTalentPoints = function(detail)
    if ns.foreverTalents and not detail then return ns.foreverTalents end
    local out = { pts = { 0, 0, 0 }, byName = { 0, 0, 0 }, unmatched = {}, nodes = 0, source = "none" }
    local _, class = UnitClass("player")
    local map = D.forever and D.forever.talentTree and D.forever.talentTree[class or ""]
    -- The talent's spell id first: it is the same in every client language, the name is not.
    local bySpell = D.forever and D.forever.talentSpell and D.forever.talentSpell[class or ""]
    local CT, TR = C_ClassTalents, C_Traits
    if not (CT and TR and CT.GetActiveConfigID and TR.GetConfigInfo and TR.GetTreeNodes) then
      out.missing = true
      ns.foreverTalents = out
      return out
    end
    -- The setup of the talent group in use, the way Forever's own talent window finds it.
    out.group = ns.TalentGroup()
    out.activeConfigID = safe(CT.GetActiveConfigID)
    local configID = out.group and C_SpecializationInfo and safe(C_SpecializationInfo.GetCombatConfigIDForSpecGroup, out.group)
      or out.activeConfigID
    local cfg = configID and safe(TR.GetConfigInfo, configID)
    local treeID = type(cfg) == "table" and type(cfg.treeIDs) == "table" and cfg.treeIDs[1] or nil
    local nodes = treeID and safe(TR.GetTreeNodes, treeID)
    out.configID, out.treeID = configID, treeID
    if not map then out.noNames = true end
    if detail then out.talents = {} end
    local spellName = (C_Spell and C_Spell.GetSpellName) or GetSpellInfo
    local readNodes = TR.GetNodeInfo and TR.GetEntryInfo and TR.GetDefinitionInfo
    for _, nodeID in ipairs(readNodes and type(nodes) == "table" and nodes or {}) do
      local node = safe(TR.GetNodeInfo, configID, nodeID)
      if type(node) == "table" then
        out.nodes = out.nodes + 1
        local ranks = tonumber(desecret(node.ranksPurchased)) or 0
        local entryID = (type(node.activeEntry) == "table" and node.activeEntry.entryID)
          or (type(node.entryIDs) == "table" and node.entryIDs[1]) or nil
        local entry = entryID and safe(TR.GetEntryInfo, configID, entryID)
        local def = type(entry) == "table" and entry.definitionID and safe(TR.GetDefinitionInfo, entry.definitionID)
        local name
        if type(def) == "table" then
          name = def.overrideName
          if (type(name) ~= "string" or name == "") and def.spellID and spellName then name = safe(spellName, def.spellID) end
        end
        if isSecretValue(name) or type(name) ~= "string" or name == "" then name = nil end
        local sid = type(def) == "table" and tonumber(desecret(def.spellID)) or nil
        local tree = (sid and bySpell and bySpell[sid]) or (name and map and map[name])
        if tree then out.byName[tree] = out.byName[tree] + ranks
        elseif name and #out.unmatched < 60 then out.unmatched[#out.unmatched + 1] = name end
        if detail and ranks > 0 then
          out.talents[#out.talents + 1] = string.format("%s %d/%s tree %s", name or ("node " .. tostring(nodeID)),
            ranks, tostring(desecret(node.maxRanks)), tostring(tree or "?"))
        end
      end
    end
    out.byGroup, out.groups = ns.ForeverGroupPoints(TR, configID, treeID, class)
    -- Counts that say nothing is spent while the talents have ranks were read too early: the talents
    -- decide, and a reading with no points in it is not kept, so the next look asks again.
    local function sum(t) return t[1] + t[2] + t[3] end
    if out.byGroup and (sum(out.byGroup) > 0 or sum(out.byName) == 0) then out.pts, out.source = out.byGroup, "groups"
    else out.pts, out.source = out.byName, "names" end
    if not detail and treeID and type(nodes) == "table" and sum(out.byGroup or out.pts) > 0 then ns.foreverTalents = out end
    return out
  end

  -- Era's entry for the tree, with Forever's own fields laid over it where it has any
  ns.ForeverSpec = function(class, spec)
    local cd = D.era and D.era.classes and D.era.classes[class or ""]
    local base = cd and cd.specs and cd.specs[spec or ""]
    if not base then return nil end
    local over = D.forever and D.forever.specs and D.forever.specs[class or ""]
    over = over and over[spec]
    if not over then return base end
    local m = {}
    for k, v in pairs(base) do m[k] = v end
    for k, v in pairs(over) do m[k] = v end
    return m
  end

  -- Below the level cap a tree is judged by its class's leveling list (D.era.leveling), where
  -- the class has one for it: the tree's own data with the list, the note and the source
  -- line swapped. AUTO only - MANUAL browses the level-60 lists as they are - and
  -- /stc leveling turns it off for the player who gears for 60 on the way up.
  ns.fvLevelCache = {}
  ns.fvLevelingSd = function(class, spec, sd)
    if not sd or (StatCapDB and (StatCapDB.manual or StatCapDB.leveling == false)) then return sd end
    local lv = tonumber(desecret(safe(UnitLevel, "player"))) or 0
    if lv <= 0 or lv >= (tonumber(safe(GetMaxPlayerLevel)) or 60) then return sd end
    local l = D.era and D.era.leveling and D.era.leveling[class or ""]
    if not l or (l.trees and not l.trees[spec or ""]) then return sd end
    local key = class .. "/" .. tostring(spec)
    local c = ns.fvLevelCache[key]
    if not c or c.base ~= sd.stats then
      local m = {}
      for k, v in pairs(sd) do m[k] = v end
      m.stats, m.notes, m.source, m.leveling = l.stats, l.notes, l.source, true
      c = { base = sd.stats, sd = m }
      ns.fvLevelCache[key] = c
    end
    return c.sd
  end

  -- Class, spec name, spec data, detected spec. AUTO = ns.TreePick (the points, and how you
  -- fight); MANUAL browses like on every other client.
  ns.ForeverPick = function()
    local E = D.era
    local _, class = UnitClass("player")
    local cd = E and E.classes and E.classes[class or ""]
    local detected
    if cd then
      detected = ns.TreePick(class, ns.ForeverTalentPoints().pts, cd.tabSpec)
    end
    local pc, ps = class, detected
    local db = StatCapDB
    if db and db.manual and E then
      if E.classes[db.manualClass or ""] then pc = db.manualClass end
      local pcd = E.classes[pc or ""]
      ps = (pcd and pcd.specs[db.manualSpec or ""] and db.manualSpec) or (pcd and pcd.specOrder[1])
    end
    return pc, ps, ns.fvLevelingSd(pc, ps, ns.ForeverSpec(pc, ps)), detected
  end

  -- What one point of a stat costs on a Vanilla-style item, against one point of a primary
  -- stat (the usual Vanilla item-budget prices; % stats per 1%). With the spec's list it
  -- decides what an item is worth: the list's first stat counts in full, each step down
  -- 0.15 less (never under 0.25), a stat the list leaves out 0.1.
  local BUDGET = {
    Strength = 1, Agility = 1, Stamina = 1, Intellect = 1, Spirit = 1,
    ["Attack Power"] = 0.5, Hit = 10, Crit = 14, ["Spell Hit"] = 8, ["Spell Crit"] = 14,
    ["Spell Damage"] = 0.86, ["Healing Power"] = 0.45, MP5 = 2.5, Armor = 0.03,
    Defense = 1.5, Dodge = 12, Parry = 15, Block = 5, ["Block Value"] = 0.65,
    ["Spell Penetration"] = 0.5,
    -- Read since 19 Dec 2026 (CoachProbe/unread_lines.py: they were on items and in the lists,
    -- and counted nothing). Expertise and haste per 1%, at what the usual Classic scales give
    -- them against hit; weapon skill per point, two-fifths of 1% hit.
    Expertise = 9.4, Haste = 8, ["Spell Haste"] = 8, ["Weapon Skill"] = 4,
    ["Ranged Attack Power"] = 0.5, ["Feral Attack Power"] = 0.5,
    ["Fire Damage"] = 0.86, ["Frost Damage"] = 0.86, ["Arcane Damage"] = 0.86,
    ["Shadow Damage"] = 0.86, ["Nature Damage"] = 0.86, ["Holy Damage"] = 0.86,
  }
  -- A weapon's damage per second, in the same units: one DPS is fourteen attack power, which
  -- is seven points of a primary stat. Weapon damage heads every melee and hunter list in
  -- Forever's own guides (Icy Veins, Sep 2026). Pawn's Forever scales put it at 6 to 6.5.
  local DPS_BUDGET = 7
  -- A Classic Era hunter's bow, though: Pawn's Classic scales (from Wowhead) give a hunter's
  -- ranged DPS 2.4 to 2.6 points of Agility, not seven - most of the shot is not the bow. At
  -- seven a bow outweighed everything else a hunter wears (checked 9 Dec 2026).
  local DPS_BUDGET_ERA_RANGED = 2.5
  local KEYS = {
    ITEM_MOD_STRENGTH_SHORT = "Strength", ITEM_MOD_AGILITY_SHORT = "Agility",
    ITEM_MOD_STAMINA_SHORT = "Stamina", ITEM_MOD_INTELLECT_SHORT = "Intellect",
    ITEM_MOD_SPIRIT_SHORT = "Spirit", ITEM_MOD_ATTACK_POWER_SHORT = "Attack Power",
    ITEM_MOD_SPELL_HEALING_DONE_SHORT = "Healing Power", ITEM_MOD_SPELL_DAMAGE_DONE_SHORT = "Spell Damage",
    ITEM_MOD_POWER_REGEN0_SHORT = "MP5", ITEM_MOD_MANA_REGENERATION_SHORT = "MP5",
    ITEM_MOD_BLOCK_VALUE_SHORT = "Block Value", ITEM_MOD_DEFENSE_SKILL_RATING_SHORT = "Defense",
    RESISTANCE0_NAME = "Armor",
    ITEM_MOD_RANGED_ATTACK_POWER_SHORT = "Ranged Attack Power", ITEM_MOD_FERAL_ATTACK_POWER_SHORT = "Feral Attack Power",
    ITEM_MOD_SPELL_PENETRATION_SHORT = "Spell Penetration",
  }
  -- The chances an item gives are read off its tooltip, where the game says them in percent
  -- ("Equip: Improves your chance to hit by 1%."); the item-stats call did not show one on
  -- the beta (6 Oct 2026). English wordings, like the other tooltip fallbacks here.
  local LINES = {
    { "improves your chance to hit with spells by (%d+)%%", "Spell Hit" },
    { "improves your chance to get a critical strike with spells by (%d+)%%", "Spell Crit" },
    { "improves your chance to hit by (%d+)%%", "Hit" },
    { "improves your chance to get a critical strike by (%d+)%%", "Crit" },
    { "increases your chance to dodge an attack by (%d+)%%", "Dodge" },
    { "increases your chance to parry an attack by (%d+)%%", "Parry" },
    { "increases your chance to block attacks with a shield by (%d+)%%", "Block" },
    -- Forever's own (read off its tooltips, 19 Dec 2026): expertise, and one haste for both
    { "reduces chance to be dodged or parried by (%d+)%%", "Expertise" },
    { "increases your attack speed and casting speed by (%d+)%%", "hastes" },
  }
  -- Used only when the item-stats call has none of these
  local FALLBACK = {
    { "increases damage and healing done by magical spells and effects by up to (%d+)", "both" },
    { "increases healing done by spells and effects by up to (%d+)", "Healing Power" },
    { "restores (%d+) mana per 5 sec", "MP5" },
    { "increased defense %+(%d+)", "Defense" },
    -- 19 Dec 2026: lines that sat on items and counted nothing (CoachProbe/unread_lines.py)
    { "%+(%d+) ranged attack power", "Ranged Attack Power" },
    { "%+(%d+) attack power in cat, bear, and dire bear forms only", "Feral Attack Power" },
    { "decreases the magical resistances of your spell targets by (%d+)", "Spell Penetration" },
    { "your spells pierce (%d+) magical resistance", "Spell Penetration" },
    { "increases damage done by fire spells and effects by up to (%d+)", "Fire Damage" },
    { "increases damage done by frost spells and effects by up to (%d+)", "Frost Damage" },
    { "increases damage done by arcane spells and effects by up to (%d+)", "Arcane Damage" },
    { "increases damage done by shadow spells and effects by up to (%d+)", "Shadow Damage" },
    { "increases damage done by nature spells and effects by up to (%d+)", "Nature Damage" },
    { "increases damage done by holy spells and effects by up to (%d+)", "Holy Damage" },
  }
  -- Weapon skill (Classic Era's "Equip: Increased Swords +5."): it counts for the weapon type the
  -- character fights with. English only; longest name first. The number is the weapon subclass.
  ns.fvSkills = {
    { "two%-handed swords", 8 }, { "two%-handed axes", 1 }, { "two%-handed maces", 5 },
    { "swords", 7 }, { "axes", 0 }, { "maces", 4 }, { "daggers", 15 }, { "fist weapons", 13 },
    { "polearms", 6 }, { "staves", 10 }, { "bows", 2 }, { "guns", 3 }, { "crossbows", 18 },
  }
  -- A school's spell damage counts for the specs that cast that school; the rest of a spec's
  -- damage comes from other schools, so it counts nothing there (a Fire mage's Frost Bolt is a
  -- rank-one slow). Healers cast no damage school worth counting.
  ns.fvSchools = {
    ["MAGE/Arcane"] = { Arcane = true }, ["MAGE/Fire"] = { Fire = true }, ["MAGE/Frost"] = { Frost = true },
    ["WARLOCK/Affliction"] = { Shadow = true }, ["WARLOCK/Demonology"] = { Shadow = true },
    ["WARLOCK/Destruction"] = { Shadow = true, Fire = true }, ["PRIEST/Shadow"] = { Shadow = true },
    ["DRUID/Balance"] = { Nature = true, Arcane = true }, ["SHAMAN/Elemental"] = { Nature = true, Fire = true },
  }
  -- The same lines in the client's own language, read off Blizzard's spell texts for each
  -- language by Tools/gen_locale_data.py (StatCapData_Era.lua). Tried before the English ones.
  do
    local tl = D.era and D.era.TIP_LINES and D.era.TIP_LINES[(rawget(_G, "GetLocale") and GetLocale()) or ""]
    for i, p in ipairs(tl and tl.lines or {}) do table.insert(LINES, i, p) end
    for i, p in ipairs(tl and tl.fallback or {}) do table.insert(FALLBACK, i, p) end
    -- the client language's words for a proc's damage and its weapon-skill lines (same generator)
    ns.fvProcWords, ns.fvSkillLines = tl and tl.proc, tl and tl.skills
    -- every client has the proc words (StatCapData.lua, Tools/gen_line_data.py: the four clients'
    -- texts together); the Era file's own stay for a package without them
    local pwAll = D.PROC_WORDS and D.PROC_WORDS[(rawget(_G, "GetLocale") and GetLocale()) or ""]
    if pwAll then ns.fvProcWords = pwAll end
    D.PROC_WORDS = nil
    -- retail reads no effect line by its words and never asks for the lines' table (ns.locSetup)
    if RETAIL and not FOREVER then D.LINES = nil end
    -- A chance may be written with a decimal: Forever says "by 1.0%" where Classic Era says
    -- "by 1%" (seen 19 Dec 2026 - the whole-number pattern read nothing, and a chest with 1%
    -- hit scored as if it had none). Every line reads both, with a point or a comma.
    for _, p in ipairs(LINES) do p[1] = (p[1]:gsub("%(%%d%+%)", "(%%d+[%%.,]?%%d*)")) end
    local eq = rawget(_G, "ITEM_SPELL_TRIGGER_ONEQUIP")
    ns.fvEquip = type(eq) == "string" and ns.lower(eq) or nil
    local onhit = rawget(_G, "ITEM_SPELL_TRIGGER_ONPROC")   -- "Chance on hit:"
    ns.fvProc = type(onhit) == "string" and ns.lower(onhit) or nil
  end

  -- What a weapon's "Chance on hit:" line deals each time it fires, read off the line itself:
  -- Forever changed these weapons (Diabolic Skiver says 173 to 196 there, 160 to 180 on Classic
  -- Era), so the tooltip is the one source that is right on both. Only damage counts - a stun,
  -- a slow or a buff reads as nothing. A range ("173 to 196") reads in every language by the
  -- word between its two numbers; a single number of damage, at once or over time, reads in
  -- English and, since 24 Dec 2026, in the client's own language (ns.fvProcWords below).
  -- A line that hits harder below a share of the target's health ("50% increased damage
  -- to targets below 25% health", Forever's wording) counts that: the target is taken to lose
  -- its health evenly, so it is below 25% for a quarter of the fight - an estimate.
  ns.FV_RANGE = { " to ", " bis ", " à ", " a ", " до ", "~", "到", "至", " %- ", "%-" }
  ns.fvProcDamage = function(t)
    -- ns.fvProcLoc: did the client language's word list give part of the sum? Such a reading
    -- counts, but it is no proof that the line was read whole (the lists read 439 of 9333 texts
    -- differently from English, 25 Dec 2026), so it never allows the grey "Not an upgrade".
    ns.fvProcLoc = false
    local more, below = t:match("(%d+)%% increased damage to targets below (%d+)%% health")
    more = more and (1 + tonumber(more) / 100 * math.min(1, tonumber(below) / 100)) or 1
    t = t:gsub("health", "")
    if t:find("heal", 1, true) or t:find("absorb", 1, true) then return 0 end
    local sum = 0
    for _, c in ipairs(ns.FV_RANGE) do
      t = t:gsub("(%d+)" .. c .. "(%d+)", function(a, b)
        a, b = tonumber(a), tonumber(b)
        if b >= a and b <= a * 3 then sum = sum + (a + b) / 2; return "\1" end
      end)
    end
    t = t:gsub("%d+%%", "")
    t = t:gsub("(%d+) %a* ?damage every (%d+) sec%a*%.? for (%d+) sec", function(n, every, dur)
      n, every, dur = tonumber(n), tonumber(every), tonumber(dur)
      if every > 0 then sum = sum + n * math.floor(dur / every); return "\1" end
    end)
    for n in t:gmatch("(%d+) %a* ?damage") do sum = sum + tonumber(n) end
    for n in t:gmatch("steals (%d+) life") do sum = sum + tonumber(n) end
    -- The client's own language (ns.fvProcWords, from Blizzard's spell texts: Tools/gen_locale_data.py):
    -- a number in one of the language's wordings for damage; with its word for "every N sec" on
    -- the line, the one number left over is how long it lasts, and the damage counts once a
    -- tick; a line that steals life. The English steps above read nothing in such a text.
    local pw = ns.fvProcWords
    -- a heal or a shield, as in English above. The words are Lua patterns and the text gets a
    -- space in front, so a word can ask for its own start ("[^%a]cura" is no part of "oscura",
    -- "heil[^i]" none of "heiligschaden").
    local tn = pw and pw.never and (" " .. t)
    for _, word in ipairs(pw and pw.never or {}) do
      if tn:find(word) then return sum * more end
    end
    if pw then
      local every
      for _, p in ipairs(pw.every or {}) do
        every = tonumber(t:match(p))
        if every then break end
      end
      -- the exact wordings the language's spell texts put between a number and its damage
      -- ("7 punkt(e) naturschaden", "7 points de dégâts"): a multiplier ("7-mal mehr schaden") or
      -- a bonus ("um 7 erhöht") is no such wording
      local amounts = {}
      for _, pat in ipairs(pw.damage or {}) do
        t = t:gsub(pat, function(n) amounts[#amounts + 1] = tonumber(n); return "\2" end)
      end
      local ticks = 1
      if every and every > 0 and #amounts == 1 then
        local others, seenE = {}, false               -- (the amount is already taken out of the text)
        for n in t:gmatch("%d+") do
          n = tonumber(n)
          if n == every and not seenE then seenE = true
          else others[#others + 1] = n end
        end
        if #others == 1 and math.floor(others[1] / every) >= 1 then ticks = math.floor(others[1] / every) end
      end
      for _, n in ipairs(amounts) do sum = sum + n * ticks end
      if #amounts > 0 then ns.fvProcLoc = true end
      for _, p in ipairs(pw.steal or {}) do
        local n = tonumber(t:match(p))
        if n then sum = sum + n; ns.fvProcLoc = true; break end
      end
    end
    return sum * more
  end
  -- A weapon fires such a line about once a minute whatever its speed: the game gives a weapon
  -- with no rate of its own a chance per hit that grows with its speed (all but 16 of the 373
  -- such weapons in Classic Era's data carry no rate of their own).
  -- The rule, as the open server emulators have it (CMaNGOS Classic, Unit::GetWeaponProcChance,
  -- read 24 Dec 2026): a swing of the main hand fires it at speed x 1.8%, of the off hand at
  -- speed x 1.6%. White swings are then 60 / speed x speed x 1.8% = 1.08 a minute in the main
  -- hand, about 1 once the swings that miss are taken off, and 1.6 / 1.8 of that in the off hand.
  -- A strike made between two swings (Mortal Strike, Sinister Strike) rolls no chance there -
  -- the chance is given only while the swing itself is ready - so a spec's strikes add none.
  -- The rate a single weapon has of its own is not in the game's data files (the server keeps
  -- it; only Corrupted Ashbringer's 10% a hit is), so it is not known here.
  ns.FV_PROCS_PER_MIN = 1
  ns.fvProcRate = function(offhand)
    return ns.FV_PROCS_PER_MIN * (offhand and (1.6 / 1.8) or 1)
  end
  -- What a "Chance on hit:" line gives that is no damage of its own, where it is plainly more
  -- damage (English wordings; 33 of Classic Era's 363 such weapons and 13 of TBC's 258 carry one,
  -- wago.tools 24 Dec 2026 - Ironfoe, Thrash Blade, Flurry Axe, Destiny, The Jackhammer):
  --   * a stat for a while ("Increases Strength by 120 for 30 sec"): the stat times the share
  --     of the time it is up, a proc a minute (ns.FV_PROCS_PER_MIN) - 60 Strength there;
  --   * attack speed for a while: that percent of haste, the same way;
  --   * extra attacks ("Grants 2 extra attacks on your next swing"): that many white swings.
  -- Returns { [stat] = average amount } (or nil) and the number of extra attacks (or nil). A
  -- stun, a slow, armor taken off the target, a shield and a heal stay uncounted.
  ns.FV_PROC_STAT = { strength = "Strength", agility = "Agility", ["attack power"] = "Attack Power",
    ["haste rating"] = "Haste Rating" }
  ns.fvProcBuff = function(t)
    if ns.locLines == nil then ns.locSetup() end
    if ns.locLines then
      local got, more = ns.locRead("h", t)
      if got or more then return got, more end
    end
    local out, extra
    local function up(dur) return math.min(1, tonumber(dur) * ns.FV_PROCS_PER_MIN / 60) end
    for stat, n, dur in t:gmatch("increases? ([%a' ]-) by (%d+) for (%d+) sec") do
      stat = stat:gsub("^your ", ""):gsub("^the wielder's ", "")
      local name = ns.FV_PROC_STAT[stat]
      if name then out = out or {}; out[name] = (out[name] or 0) + tonumber(n) * up(dur) end
    end
    local pct, dur = t:match("attack speed by (%d+)%% for (%d+) sec")
    if pct then out = out or {}; out.Haste = (out.Haste or 0) + tonumber(pct) * up(dur) end
    local n = t:match("grants (%d+) extra attack")
    if n then extra = tonumber(n) elseif t:find("grants an extra attack", 1, true) then extra = 1 end
    return out, extra
  end

  -- Weapon speed. A strike that hits for the weapon's damage (Mortal Strike, Whirlwind, Sinister
  -- Strike, Stormstrike, Aimed Shot, a Seal of Command swing) hits harder with a slower weapon
  -- of the same DPS, while the white swings even out. So a weapon is worth its DPS times
  -- (60 + n x speed) / (60 + n x usual speed), n being how many such strikes the spec lands in a
  -- minute beside its white swings, and the usual speed the one the game itself normalizes
  -- that kind of weapon to. n is an estimate from each strike's cooldown and what the rage,
  -- energy or mana of a fight allows; a tank, a caster and a cat have none.
  ns.FV_STRIKES = {
    ["WARRIOR/Arms"] = 12, ["WARRIOR/Fury"] = 5, ["PALADIN/Retribution"] = 5,
    ["ROGUE/Assassination"] = 10, ["ROGUE/Combat"] = 12, ["ROGUE/Subtlety"] = 9,
    ["SHAMAN/Enhancement"] = 5,
    ["HUNTER/Beast Mastery"] = 6, ["HUNTER/Marksmanship"] = 10, ["HUNTER/Survival"] = 8,
  }
  -- daggers: the spec's strikes ask for a dagger (ns.FV_DAGGER_SPECS); only then is a dagger
  -- measured against a dagger's own usual speed
  ns.fvUsualSpeed = function(link, loc, ranged, daggers)
    if ranged then return 2.8 end
    if loc == "INVTYPE_2HWEAPON" then return 3.3 end
    local _, _, _, _, _, classID, sub = GetItemInfoInstant(link)
    return (daggers and classID == 2 and sub == 15) and 1.7 or 2.4      -- a dagger spec's dagger, any other one-hander
  end
  -- The stats an item is counted for: the ones the tables above read off it. A row of a
  -- stat list that is not among them keeps its place in the order, and the notes name it.
  ns.fvCounted = {}
  for _, name in pairs(KEYS) do ns.fvCounted[name] = true end
  for _, p in ipairs(LINES) do ns.fvCounted[p[2]] = true end
  ns.fvCounted.Haste, ns.fvCounted["Spell Haste"], ns.fvCounted["Weapon Skill"] = true, true, true
  ns.fvCounted.hastes = nil
  ns.fvCounted["Spell Piercing"] = true   -- Forever's name for spell penetration (its lists' row)
  for _, p in ipairs(FALLBACK) do
    if p[2] == "both" then ns.fvCounted["Spell Damage"], ns.fvCounted["Healing Power"] = true, true
    else ns.fvCounted[p[2]] = true end
  end

  -- Everything one item gives: { [stat name] = amount, dps = n, speed = n, proc = damage }
  ns.ForeverItemStats = function(link)
    local out = {}
    if ns.fxUnread and link then ns.fxUnread[link] = false end
    local stats = safe((C_Item and C_Item.GetItemStats) or GetItemStats, link)
    if type(stats) == "table" then
      for key, v in pairs(stats) do
        local name = KEYS[key]
        v = tonumber(desecret(v))
        if v then
          if name then out[name] = (out[name] or 0) + v
          elseif key == "ITEM_MOD_SPELL_POWER_SHORT" then
            out["Spell Damage"] = (out["Spell Damage"] or 0) + v
            out["Healing Power"] = (out["Healing Power"] or 0) + v
          elseif key == "ITEM_MOD_DAMAGE_PER_SECOND_SHORT" then out.dps = v end
        end
      end
    end
    scanTip:SetOwner(UIParent, "ANCHOR_NONE")
    scanTip:ClearLines()
    if pcall(scanTip.SetHyperlink, scanTip, link) then
      for i = 2, scanTip:NumLines() do
        local fs = _G["StatCapScanTipTextLeft" .. i]
        local text = fs and fs:GetText()
        -- the weapon's speed stands on the right of its damage line ("Speed 3.60", "Tempo 3,60")
        local rf = not out.speed and _G["StatCapScanTipTextRight" .. i]
        local rt = rf and (not rf.IsShown or rf:IsShown()) and rf:GetText()
        if type(rt) == "string" and not isSecretValue(rt) then
          local sp = rt:match("(%d+[%.,]%d%d)%s*$")
          sp = sp and tonumber((sp:gsub(",", ".")))
          if sp and sp >= 0.5 and sp <= 6 then out.speed = sp end
        end
        if type(text) == "string" and not isSecretValue(text) then
          local low = ns.lower(text)
          local fx = ns.fxLine and link and ns.fxLine(low)
          local was = fx and ns.fxSum(out)
          -- what a "Use:" line gives for a while, as its average (ns.fvWhile)
          local awhile = ns.fvWhile(low)
          for name, v in pairs(awhile or {}) do out["Proc " .. name] = (out["Proc " .. name] or 0) + v end
          local pr = ns.fvProc
          local hit = (pr and pr ~= "" and low:sub(1, #pr) == pr and low:sub(#pr + 1))
            or low:match("^chance on hit:(.*)")
          if hit then
            local d = ns.fvProcDamage(hit)
            if d > 0 then
              out.proc = (out.proc or 0) + d
              -- counted, but read through the language's word list: no grey line on its word
              if ns.fvProcLoc and link and ns.fxUnread then ns.fxUnread[link] = true end
            end
            local buff, extra = ns.fvProcBuff(hit)
            for name, v in pairs(buff or {}) do out["Proc " .. name] = (out["Proc " .. name] or 0) + v end
            if extra then out.extra = (out.extra or 0) + extra end
          end
          -- The client's own lines are anchored at the start of the effect, after "Equip:"
          -- (Korean and Chinese put a qualifier first: "한손 검의 무기 막기 확률이" is parry with
          -- one-handed swords only). The English lines read anywhere, as before.
          local eq = ns.fvEquip
          if eq and eq ~= "" and low:sub(1, #eq) == eq then low = (low:sub(#eq + 1):gsub("^%s+", "")) end
          for _, p in ipairs(LINES) do
            local n = low:match(p[1])
            n = n and tonumber((n:gsub(",", ".")))
            if n then
              if p[2] == "hastes" then   -- one line, both hastes: a spec's list names the one it uses
                out.Haste, out["Spell Haste"] = (out.Haste or 0) + n, (out["Spell Haste"] or 0) + n
              else out[p[2]] = (out[p[2]] or 0) + n end
              break
            end
          end
          local skilled
          for _, sk in ipairs(ns.fvSkillLines or {}) do      -- the client's own language first
            local n = tonumber(low:match(sk[1]))
            if n then out["Weapon Skill " .. sk[2]] = (out["Weapon Skill " .. sk[2]] or 0) + n; skilled = true; break end
          end
          for _, sk in ipairs(skilled and {} or ns.fvSkills) do
            local n = tonumber(low:match("increased " .. sk[1] .. " %+(%d+)"))
            if n then out["Weapon Skill " .. sk[2]] = (out["Weapon Skill " .. sk[2]] or 0) + n; break end
          end
          -- A line read as "for a while" is no lasting stat as well: the English lines below read
          -- anywhere in a line, and a "Use: Increases damage and healing done by magical spells
          -- and effects by up to 175 for 15 sec." counted its 175 in full on top of its average
          -- (English only: the other languages' lines are anchored) until 25 Dec 2026.
          for _, p in ipairs(awhile and {} or FALLBACK) do
            local n = tonumber(low:match(p[1]))
            if n then
              if p[2] == "both" then
                if not out["Spell Damage"] then out["Spell Damage"] = n end
                if not out["Healing Power"] then out["Healing Power"] = n end
              elseif not out[p[2]] then out[p[2]] = n end
              break
            end
          end
          -- an effect line that added nothing, and is not a stat the game's table gave already
          if fx and ns.fxSum(out) == was then
            local known
            for _, p in ipairs(FALLBACK) do
              if low:match(p[1]) then known = true; break end
            end
            -- ... nor a line that only says in words what the game's own table gave as a number
            -- ("Equip: +62 Attack Power." comes with the item's stats on these clients)
            if not known and type(stats) == "table" then
              for num in low:gmatch("%d+[%.,]?%d*") do
                local want = tonumber((num:gsub(",", ".")))
                for _, sv in pairs(stats) do
                  if want and tonumber(desecret(sv)) == want then known = true; break end
                end
                if known then break end
              end
            end
            if not known then ns.fxUnread[link] = true end
          end
        end
      end
    end
    if not out.dps then out.dps = getWeaponDPS(link) end
    -- an extra attack is one more white swing: the weapon's DPS times its speed
    if out.extra and out.dps and out.speed then out.proc = (out.proc or 0) + out.extra * out.dps * out.speed end
    out.extra = nil
    return out
  end

  -- What one point of a stat is worth to this spec: its price and the list weight it takes.
  -- The stats read since 19 Dec 2026 count only where they do something: ranged attack power
  -- for a shooter, feral attack power for a cat or a bear, a school's damage for the specs that
  -- cast it, a weapon skill for the weapon type the character fights with.
  --
  -- Attack power a fighting spec's list leaves out still comes from its main stat: it weighs one
  -- step under Strength or Agility, not 0.1 (a hunter's +20 attack power read as a single point
  -- of Agility, calib.py 19 Dec 2026). On Classic Era a point of spell damage is worth 1.7 points
  -- of a primary to a caster (Pawn's nine Classic caster scales put it at 2.2-5.3 Intellect),
  -- not the 0.86 it costs on an item: at 0.86 a Fire mage's spell-damage pieces read at 0.4 of
  -- what they are, a Shadow priest's too. Forever's own lists put spell damage near the top and
  -- read right at 0.86.
  ns.FV_ERA_SPELL_DAMAGE = 1.7
  ns.fvApWeight = function(sd, w)
    if sd.attack ~= "melee" and sd.attack ~= "ranged" and sd.attack ~= "hybrid" then return 0.1 end
    return math.max(0.1, math.max(w.Strength or 0, w.Agility or 0) - 0.15)
  end
  ns.fvPrice = function(name, sd, w, link)
    -- what a "Chance on hit:" line gives for a while (ns.fvProcBuff) is worth what the stat is
    local buffed = name:match("^Proc (.+)$")
    if buffed then
      if buffed:find(" Rating", 1, true) then return nil end       -- a rating: not a stat of these clients
      return ns.fvPrice(buffed, sd, w, link)
    end
    local price = BUDGET[name]
    if price and ns.ERA and name:match("^%a+ Damage$") then
      price = ns.FV_ERA_SPELL_DAMAGE
    end
    -- a chance the leveling list leaves out: what 1% of it adds to this character's own damage
    if price and sd.leveling and not w[name] and ns.fvOne and ns.fvOne.list == sd.stats and ns.fvOne[name] then
      return ns.fvOne[name], 1
    end
    if price then
      if name == "Attack Power" then return price, w[name] or ns.fvApWeight(sd, w) end
      if name == "Ranged Attack Power" then
        if sd.attack ~= "ranged" and sd.attack ~= "hybrid" then return nil end
        return price, w[name] or w["Attack Power"] or ns.fvApWeight(sd, w)
      elseif name == "Feral Attack Power" then
        local _, class = UnitClass("player")
        if class ~= "DRUID" or sd.attack ~= "melee" then return nil end
        return price, w[name] or w["Attack Power"] or ns.fvApWeight(sd, w)
      end
      local school = name:match("^(%a+) Damage$")
      if school and school ~= "Spell" then
        if not (sd.fvSchool and sd.fvSchool[school]) then return nil end
        return price, w["Spell Damage"] or 0.1
      end
      if name == "Spell Penetration" then return price, w[name] or w["Spell Piercing"] or 0.1 end
      return price, w[name] or 0.1
    end
    local sub = tonumber(name:match("^Weapon Skill (%d+)$"))
    if not sub or sd.attack == "spell" or not sd.attack then return nil end
    -- the item's own type when it is a weapon, else the weapons the character holds
    local _, _, _, _, _, classID, own = GetItemInfoInstant(link)
    local fights = false
    if classID == 2 then fights = own == sub
    else
      for _, slot in ipairs({ 16, 17, 18 }) do
        local l = GetInventoryItemLink("player", slot)
        if l and select(7, GetItemInfoInstant(l)) == sub then fights = true end
      end
    end
    if not fights then return nil end
    return BUDGET["Weapon Skill"], w["Weapon Skill"] or 0.1
  end
  -- the school a spec casts rides on its list (ns.ForeverSpec copies it onto Forever's own).
  -- Under a name of its own: the Era list's `school` is a number its panel reads the school's
  -- talent hit, spell crit and spell damage with, and must stay what the data file says.
  for class, cd in pairs((D.era and D.era.classes) or {}) do
    for spec, sd in pairs(cd.specs or {}) do
      sd.fvSchool = ns.fvSchools[class .. "/" .. spec]
      sd.strikes = ns.FV_STRIKES[class .. "/" .. spec]
      sd.whyKey = class .. "/" .. spec                 -- the note names its strike (ns.WhyLines)
      sd.daggers = ns.FV_DAGGER_SPECS[class .. "/" .. spec]
    end
  end

  local function listWeights(sd)
    local w = {}
    for i, st in ipairs(sd.stats or {}) do w[st] = math.max(0.25, 1 - (i - 1) * 0.15) end
    return w
  end

  -- The chances, priced per 1%. 1% hit makes a character about 1% stronger whatever its size,
  -- but a fixed price does not shrink with it: a level-20 warrior with about 150 points in all
  -- read 1% hit as +6% (calib.py, 19 Dec 2026). So 1% costs at most a share of what the
  -- character has without its chances (ns.ForeverCharTotal works it out): never above 1.5%.
  ns.fvPct = { Hit = true, Crit = true, ["Spell Hit"] = true, ["Spell Crit"] = true, Dodge = true,
    Parry = true, Block = true, Expertise = true, Haste = true, ["Spell Haste"] = true }
  ns.FV_PCT_SHARE = 0.015

  -- 1% hit or crit while leveling (27 Dec 2026). The leveling lists name no hit and no crit, and a
  -- stat a list leaves out counts a tenth: 1% crit read as 1.4 Strength, and a helm that gave it up
  -- for nothing was an UPGRADE to a level-46 warrior. The guides leave them out because low-level
  -- gear has next to none, not because they do nothing. So they are worked out instead: 1% hit
  -- or crit is 1% more damage, and what the character deals is on the sheet - its weapon's damage
  -- per second plus attack power / 14, priced as weapon damage is (level 46: 41 + 35 DPS, so 5.3
  -- Strength). Haste speeds the white swings alone and counts six-tenths of it. A caster's 1% is
  -- of its spells: a nuke of the level hits for about what 9 spell damage a level add, on top of
  -- the spell damage it wears; a spell crit adds half the hit. Estimates, all of them.
  -- items: the worn gear, { link, stats, offhand, slot }. Kept with the list it was made for.
  ns.fvOnePercent = function(sd, w, items)
    if not sd.leveling then ns.fvOne = nil; return end
    local level = tonumber(desecret(safe(UnitLevel, "player"))) or 1
    local one = { list = sd.stats }
    if sd.attack == "spell" then
      local spell = 9 * level
      for _, it in ipairs(items) do spell = spell + (it[2]["Spell Damage"] or 0) end
      local pts = 0.01 * spell * (ns.ERA and ns.FV_ERA_SPELL_DAMAGE or BUDGET["Spell Damage"]) * (w["Spell Damage"] or 0.1)
      one["Spell Hit"], one["Spell Crit"], one["Spell Haste"] = pts, pts / 2, pts
    elseif sd.attack == "melee" or sd.attack == "ranged" or sd.attack == "hybrid" then
      local ranged = sd.attack == "ranged"
      local read = ranged and rawget(_G, "UnitRangedAttackPower") or rawget(_G, "UnitAttackPower")
      local b, plus, minus
      if read then b, plus, minus = safe(read, "player") end
      b = desecret(b)
      -- withheld in a fight: the last one read; never read yet: about what a leveling character has
      local ap = b and (num(b) + num(desecret(plus)) + num(desecret(minus))) or (ns.fvAp and ns.fvAp[sd.attack]) or 9 * level
      if b then ns.fvAp = ns.fvAp or {}; ns.fvAp[sd.attack] = ap end
      local dps = 0                                                 -- the weapon's; attack power beside it
      local _, class = UnitClass("player")
      if class == "DRUID" then dps = dps + 0.9 * level              -- a form's own claws: about 55 at level 60
      else
        for _, it in ipairs(items) do
          if it[4] == (ranged and 18 or 16) then dps = dps + (it[2].dps or 0)
          elseif it[4] == 17 and not ranged then dps = dps + (it[2].dps or 0) / 2 end
        end
      end
      local per = ((ns.ERA and ranged) and DPS_BUDGET_ERA_RANGED or DPS_BUDGET) * math.max(w.Strength or 0.1, w.Agility or 0.1)
      -- attack power at its own price: Era prices a bow's damage lower than the rest
      local pts = 0.01 * (dps * per + ap / 14 * DPS_BUDGET * math.max(w.Strength or 0.1, w.Agility or 0.1))
      one.Hit, one.Crit, one.Expertise, one.Haste = pts, pts, pts, pts * 0.6
    end
    ns.fvOne = one
  end

  -- Hit against its cap (24 Dec 2026). The panel knows where the character stands against the
  -- cap it plays to (the hit bar: Forever's own cap, Classic Era's with the weapon skill in it),
  -- and the verdicts now ask: hit below the cap is worth its price, hit past it a small rest -
  -- a twentieth, or a fifth for a spec that dual wields, whose white swings still gain. Before
  -- this a character at 9% read one more percent of hit like one at 0%.
  -- A head: { x0 = hit past the cap in percent (negative: still missing), over = the rest }.
  -- The worn gear's hit is valued together against the cap (ns.ForeverCharTotal), and a swap by
  -- the hit it adds or takes from where the character stands (ns.ForeverEvalItem); an item's
  -- own points leave the stat out wherever a head is handed in. Without a hit bar - no panel
  -- drawn yet, a healer, a value the game withholds in combat - hit counts as it always did.
  ns.fvHeads = function(rows, sd)
    local h
    for _, r in ipairs(rows or {}) do
      local stat = tostring(r.kind or r.label or ""):lower():find("spell", 1, true) and "Spell Hit" or "Hit"
      if type(r.cur) == "number" and type(r.cap) == "number" and not (h and h[stat]) then
        h = h or {}
        h[stat] = { x0 = r.cur - r.cap, over = (stat == "Hit" and sd and sd.dw) and 0.2 or 0.05 }
      end
    end
    return h
  end
  -- A hit value the client withholds in a fight drops its bar - and dropped the cap with it, so
  -- hit was priced in full again and badges and verdicts changed mid-fight. While the fight
  -- lasts the verdicts keep the cap they last knew for the same list, stat by stat (as
  -- ForeverCharTotal keeps the sheet). Out of a fight a missing bar means there is none.
  ns.fvKeepHead = function(heads, sd)
    local base = type(sd) == "table" and (rawget(sd, "guide") or sd) or nil
    if not base then return heads end
    local kept = ns.fvHeadKept
    if kept and kept.sd == base and type(UnitAffectingCombat) == "function" and UnitAffectingCombat("player") then
      for stat, b in pairs(kept.heads) do
        if not (heads and heads[stat]) then heads = heads or {}; heads[stat] = b end
      end
    end
    ns.fvHeadKept = heads and { sd = base, heads = heads } or nil
    return heads
  end
  -- what d percent more (or less) of the stat is worth from x0 on, in percents at full price
  ns.fvCapGain = function(b, d, x0)
    x0 = x0 or b.x0
    local function f(x) return math.min(x, 0) + b.over * math.max(x, 0) end
    return f(x0 + d) - f(x0)
  end

  -- s: the item's stats, when the caller has read them already. offhand: it sits (or would
  -- sit) in the off hand, which strikes for half damage - its weapon DPS counts half. Counted
  -- in full, a one-hander with +5.6 DPS over the off-hand read BIG (+8% overall) for a level-36
  -- dual-wielding warrior it makes about 2% stronger (dump, 9 Dec 2026). cap: the most 1% of a
  -- chance may cost (0 leaves the chances out; nil prices them in full, as the tests ask).
  -- parts, sign: a table that takes each stat's points (times sign), for the reckoning the
  -- tooltip shows - the new item with +1, the one it replaces with -1.
  -- heads: the stats valued against a cap elsewhere (ns.fvHeads) - left out of the item's points.
  ns.ForeverItemScore = function(link, sd, equipLoc, s, offhand, cap, parts, sign, heads)
    local w = listWeights(sd)
    s = s or ns.ForeverItemStats(link)
    local score = 0
    for name, v in pairs(s) do
      local price, weight = ns.fvPrice(name, sd, w, link)
      -- (a proc's stat is priced as the stat itself, and meets the same ceiling)
      if price and cap and ns.fvPct[type(name) == "string" and name:match("^Proc (.+)$") or name] then
        price = math.min(price, cap)
      end
      if heads and heads[name] then price = nil end
      if price then
        score = score + v * price * weight
        if parts then
          -- what a proc or a Use gives for a while ("Proc Strength") stands in the stat's own row
          local row = name:match("^Proc (.+)$") or name
          parts[row] = (parts[row] or 0) + sign * v * price * weight
        end
      end
    end
    -- weapon damage counts for the hands the spec fights with. A hybrid (Forever's Survival,
    -- played in melee with the bow beside it) counts both: the melee weapon in full, the bow
    -- at half - it still shoots, but most of the damage is swung.
    local loc = equipLoc or select(4, GetItemInfoInstant(link))
    local hybrid = sd.attack == "hybrid"
    local melee = (sd.attack == "melee" or hybrid) and MELEE_WEAPONS[loc]
    local ranged = (sd.attack == "ranged" or hybrid) and RANGED_WEAPONS[loc]
    if s.dps and (melee or ranged) then
      -- in the units of the spec's main stat: a DPS is worth seven points of Strength (or
      -- Agility), and Strength counts at its own place in the list. Counted at seven full
      -- points, a weapon stood for 55-70% of a warrior where the usual scales give it 30-50%,
      -- and every armor piece read small beside it (calib.py, 19 Dec 2026). Mists does the same.
      local per = (ns.ERA and ranged and not hybrid) and DPS_BUDGET_ERA_RANGED or DPS_BUDGET
      per = per * math.max(w.Strength or 0.1, w.Agility or 0.1)
      -- its speed, for the hand the spec's strikes are made with (never the off hand)
      local dps, n = s.dps, sd.strikes
      if n and s.speed and not offhand then
        dps = dps * (60 + n * s.speed) / (60 + n * ns.fvUsualSpeed(link, loc, ranged, sd.daggers))
      end
      -- what its "Chance on hit:" deals, as damage per second; it fires for its full damage in
      -- either hand
      local proc = (s.proc or 0) * ns.fvProcRate(offhand) / 60
      local half = (hybrid and ranged) and 0.5 or 1
      score = score + (dps * (offhand and 0.5 or 1) + proc) * per * half
      if parts then
        parts["Weapon damage"] = (parts["Weapon damage"] or 0) + sign * dps * (offhand and 0.5 or 1) * per * half
        if proc > 0 then parts["Chance on hit"] = (parts["Chance on hit"] or 0) + sign * proc * per * half end
      end
    end
    return score
  end

  -- The whole character, in the points an item scores: everything it wears, plus the five
  -- base stats it has without that gear (the character sheet minus what the worn items
  -- give; enchants and buffs stay on the character's side). Gear alone is no measure: a
  -- level-8 mage in greys and whites (dumped 6 Nov 2026) wore 36 armor and not one other
  -- stat, so six armor more was 17% of the gear - and 0.05% of the character.
  -- Counted again only when something it is made of changes: a worn item, a stat, the list.
  local PRIMARY = { "Strength", "Agility", "Stamina", "Intellect", "Spirit" }   -- UnitStat's order
  ns.ForeverCharTotal = function(sd)
    local key = { table.concat(sd.stats or {}, ","), sd.attack or "" }
    for slot = 1, 18 do key[#key + 1] = GetInventoryItemLink("player", slot) or "" end
    -- In combat the game hides the character sheet (UnitStat turns secret): keep the last
    -- sheet read, and before there is one say nothing. A hidden sheet counted as zero would
    -- shrink the character to its gear and inflate every percent again - six armor read
    -- +16.7% mid-fight - and the bag badges would keep that after the fight.
    local eff = {}
    for i = 1, 5 do
      local _, v = safe(UnitStat, "player", i)
      v = tonumber(desecret(v)) or (ns.fvEff and ns.fvEff[i])
      if v == nil then return nil end
      eff[i] = v
      key[#key + 1] = v
    end
    ns.fvEff = eff
    local heads = ns.fvHead
    for _, stat in ipairs({ "Hit", "Spell Hit" }) do
      local b = heads and heads[stat]
      key[#key + 1] = b and string.format("%.2f/%.2f", b.x0, b.over) or "-"
    end
    key = table.concat(key, ";")
    local c = ns.fvTotal
    if c and c.key == key then return c.total, c.gear, c.own end
    local w = listWeights(sd)
    local base, worn, items = 0, {}, {}
    for slot = 1, 18 do
      local link = slot ~= 4 and GetInventoryItemLink("player", slot)   -- not the shirt
      if link then
        local s = ns.ForeverItemStats(link)
        items[#items + 1] = { link, s, slot == 17, slot }
        base = base + ns.ForeverItemScore(link, sd, nil, s, slot == 17, 0)
        for _, stat in ipairs(PRIMARY) do worn[stat] = (worn[stat] or 0) + (s[stat] or 0) end
      end
    end
    ns.fvOnePercent(sd, w, items)
    local own = 0
    for i, stat in ipairs(PRIMARY) do
      own = own + math.max(0, eff[i] - (worn[stat] or 0)) * BUDGET[stat] * (w[stat] or 0.1)
    end
    -- what 1% of a chance may cost: a share of the character without its chances
    local cap = ns.FV_PCT_SHARE * (base + own)
    local gear = 0
    for _, it in ipairs(items) do gear = gear + ns.ForeverItemScore(it[1], sd, nil, it[2], it[3], cap, nil, nil, heads) end
    -- the worn gear's hit, valued together against the cap: from the character without it to where it stands
    local capped = {}
    for stat, b in pairs(heads or {}) do
      local wornHit = 0
      for _, it in ipairs(items) do wornHit = wornHit + (it[2][stat] or 0) end
      local price, weight = ns.fvPrice(stat, sd, w, items[1] and items[1][1])
      if price and wornHit ~= 0 then
        capped[stat] = math.min(price, cap) * weight * ns.fvCapGain(b, wornHit, b.x0 - wornHit)
        gear = gear + capped[stat]
      end
    end
    ns.fvTotal = { key = key, total = gear + own, gear = gear, own = own, cap = cap, heads = heads, capped = capped }
    return gear + own, gear, own
  end

  -- Which equipped slots a new item competes with, and whether their scores add up
  local function slots(equipLoc)
    local mh = GetInventoryItemLink("player", 16)
    local oh = GetInventoryItemLink("player", 17)
    local mhLoc = mh and select(4, GetItemInfoInstant(mh))
    local ohLoc = oh and select(4, GetItemInfoInstant(oh))
    if equipLoc == "INVTYPE_2HWEAPON" then
      if oh then return { 16, 17 }, true end          -- must beat both hands together
      return { 16 }, false
    end
    if mhLoc == "INVTYPE_2HWEAPON" then
      -- an off-hand means giving up the two-hander: a loadout choice, not an upgrade
      if equipLoc == "INVTYPE_SHIELD" or equipLoc == "INVTYPE_WEAPONOFFHAND" or equipLoc == "INVTYPE_HOLDABLE" then return nil end
      if equipLoc == "INVTYPE_WEAPON" or equipLoc == "INVTYPE_WEAPONMAINHAND" then return { 16 }, false end
    end
    if equipLoc == "INVTYPE_WEAPON" then
      -- one hand: the main hand, or either hand while dual wielding
      if ohLoc == "INVTYPE_WEAPON" or ohLoc == "INVTYPE_WEAPONOFFHAND" then return { 16, 17 }, false end
      return { 16 }, false
    end
    return SLOTMAP[equipLoc], false
  end

  ns.ForeverEvalItem = function(link)
    local sd = ns.fvSd
    if not sd or not sd.stats or #sd.stats == 0 or type(GetItemInfoInstant) ~= "function" then return nil end
    local equipLoc = select(4, GetItemInfoInstant(link))
    if not equipLoc or not SLOTMAP[equipLoc] then return nil end
    if cannotEquip(link) or ClassLocked(link) then return nil end
    -- a tank holds a shield: a two-hander is not its upgrade
    local _, class = UnitClass("player")
    if sd.role == "TANK" and equipLoc == "INVTYPE_2HWEAPON" and (class == "WARRIOR" or class == "PALADIN") then return nil end
    local list, combined = slots(equipLoc)
    if not list then return nil end
    -- the item you are wearing is not its own upgrade - not even over an empty second ring
    -- slot (beta dump, 6 Oct 2026: the worn ring read as "empty slot")
    for _, slot in ipairs(list) do
      if GetInventoryItemLink("player", slot) == link then return nil end
    end
    local name = GetItemInfo(link) or (link:match("%[(.-)%]")) or "item"
    local st = ns.ForeverItemStats(link)
    local total = ns.ForeverCharTotal(sd)
    if not total or total <= 0 then return nil end
    local cap = ns.fvTotal and ns.fvTotal.cap
    -- What it competes with: both hands together (a two-hander), or else the slot where it
    -- gains most - for a ring the weaker ring; for a one-hander while dual wielding the main
    -- hand (its DPS in full) or the off hand (half). Of two equal gains an empty slot wins:
    -- the new ring goes there and nothing is given up. "Empty" means no item at all - a staff
    -- that scores nothing for a caster is still worn.
    -- Hit against its cap (ns.fvHeads): the swap's hit, from where the character stands
    local heads = ns.fvTotal and ns.fvTotal.heads
    local listW = heads and listWeights(sd)
    local function capGain(olds, parts)
      local v = 0
      for stat, b in pairs(heads or {}) do
        local d = st[stat] or 0
        for _, es in ipairs(olds) do d = d - (es[stat] or 0) end
        local price, weight = ns.fvPrice(stat, sd, listW, link)
        if price and d ~= 0 then
          local pts = math.min(price, cap or price) * weight * ns.fvCapGain(b, d)
          v = v + pts
          if parts then parts[stat] = (parts[stat] or 0) + pts end
        end
      end
      return v
    end
    local delta, empty, best
    if combined then
      local eqScore, olds = 0, {}
      empty = true
      for _, slot in ipairs(list) do
        local eqLink = GetInventoryItemLink("player", slot)
        if eqLink then
          local es = ns.ForeverItemStats(eqLink)
          olds[#olds + 1] = es
          eqScore, empty = eqScore + ns.ForeverItemScore(eqLink, sd, nil, es, slot == 17, cap, nil, nil, heads), false
        end
      end
      delta = ns.ForeverItemScore(link, sd, equipLoc, st, nil, cap, nil, nil, heads) - eqScore + capGain(olds)
    else
      for _, slot in ipairs(list) do
        local eqLink = GetInventoryItemLink("player", slot)
        local es = eqLink and ns.ForeverItemStats(eqLink)
        local sc = eqLink and ns.ForeverItemScore(eqLink, sd, nil, es, slot == 17, cap, nil, nil, heads) or 0   -- an empty slot scores 0
        local d = ns.ForeverItemScore(link, sd, equipLoc, st, slot == 17, cap, nil, nil, heads) - sc + capGain({ es })
        if not delta or d > delta or (d == delta and not eqLink) then delta, empty, best = d, not eqLink, slot end
      end
    end
    -- The reckoning: what the gain is made of, stat by stat, and what it was measured against.
    -- The same scoring once more, the new item added and the worn one taken away.
    local parts, against, olds = {}, {}, {}
    ns.ForeverItemScore(link, sd, equipLoc, st, (not combined) and best == 17, cap, parts, 1, heads)
    for _, slot in ipairs(combined and list or { best }) do
      local eqLink = GetInventoryItemLink("player", slot)
      if eqLink then
        local es = ns.ForeverItemStats(eqLink)
        olds[#olds + 1] = es
        ns.ForeverItemScore(eqLink, sd, nil, es, slot == 17, cap, parts, -1, heads)
        against[#against + 1] = GetItemInfo(eqLink) or (eqLink:match("%[(.-)%]")) or "item"
      end
    end
    capGain(olds, parts)
    local why = { vs = #against > 0 and table.concat(against, " + ") or nil, rows = {} }
    for stat, pts in pairs(parts) do
      -- to the nearest tenth, a loss as a gain: floor(x - 0.5) took every loss a tenth too far
      -- (-0.23% read -0.3%, and -0.01% got a row saying -0.1%)
      local pct = pts / total * 1000
      pct = (pct >= 0 and math.floor(pct + 0.5) or math.ceil(pct - 0.5)) / 10
      if pct ~= 0 then why.rows[#why.rows + 1] = { stat, pct } end
    end
    table.sort(why.rows, function(a, b)
      if math.abs(a[2]) ~= math.abs(b[2]) then return math.abs(a[2]) > math.abs(b[2]) end
      return a[1] < b[1]
    end)
    -- How much stronger the item makes the character: the gain as a share of everything the
    -- character has (ns.ForeverCharTotal), not of the item it replaces. Measured against the
    -- old item, a weak slot inflated everything: six armor over a pair of five-armor shoes
    -- read +120% and a skull for a mage they make 0.05% stronger.
    -- Rounded to a tenth here, once: the tooltip line, the badge and their steps all read
    -- this one number, so a printed 5.0 can never land in a different step than another 5.0.
    local share = math.floor(delta / total * 1000 + 0.5) / 10
    return { name = name, delta = delta, share = share, pct = (not empty) and share or nil, why = why }
  end
end

local function RefreshForever()
  if not UI.frame then return end
  -- class = what you are (skills, caps); pickClass/specName/sd = the list shown, which
  -- MANUAL can browse to another class. Verdicts only ever judge your own class's list.
  local _, class = UnitClass("player")
  local pickClass, specName, sd = ns.ForeverPick()
  if ns.OwnOrder then sd = ns.OwnOrder(sd, pickClass, specName) end
  curCtx.role = nil
  curCtx.weights = {}
  curCtx.retailSd = false
  ns.fvSd = (pickClass == class) and sd or nil
  wipe(bagCache)
  UI.gemBtn:Hide(); UI.enchBtn:Hide(); UI.ctxBtn:Hide()
  UI.row2:Hide()
  UI.radar:Hide()
  UI.compareHeader:Hide(); UI.compareLine:Hide()

  local level = UnitLevel("player") or 1
  local cc = (RAID_CLASS_COLORS and pickClass and RAID_CLASS_COLORS[pickClass]) or { r = 1, g = 1, b = 1 }
  local hex = string.format("%02x%02x%02x", cc.r * 255, cc.g * 255, cc.b * 255)
  UI.info:SetText(string.format("Lv %d  |cff%s%s|r  \226\128\162  %s  \226\128\162  Forever",
    level, hex, pickClass or "?", specName or "no talents yet"))

  -- Class / spec row: AUTO follows your talent points, MANUAL browses
  local manual = StatCapDB.manual
  UI.row1:Show()
  UI.classBtn:SetLabel(pickClass or "?")
  UI.specBtn:SetLabel(specName or "?")
  UI.autoBtn:SetLabel(manual and "|cffffff00MANUAL|r" or "|cff40ff40AUTO|r")
  UI.classBtn:SetAlpha(manual and 1 or 0.45)
  UI.specBtn:SetAlpha(manual and 1 or 0.45)
  UI.specBtn:SetPoint("LEFT", UI.classBtn, "RIGHT", 4, 0)
  UI.autoBtn:ClearAllPoints()
  UI.autoBtn:SetPoint("RIGHT", UI.autoBtn:GetParent(), "RIGHT", 0, 0)
  do
    local rowW = UI.autoBtn:GetParent():GetWidth() or 0
    local maxSpec = rowW - UI.classBtn:GetWidth() - UI.autoBtn:GetWidth() - 12
    if maxSpec > 40 and UI.specBtn:GetWidth() > maxSpec then
      UI.specBtn:SetWidth(maxSpec)
      UI.specBtn.text:SetWidth(maxSpec - 12)
    end
  end

  -- Your numbers, computed the way Forever's own character sheet computes them
  -- (Blizzard_UIPanels_Game/Camelot/PaperDollFrameStats.lua): hit is rating bonus
  -- PLUS the flat modifier, crit and haste come per attack type, block only counts
  -- with a shield, and the sheet hides a modifier that is zero - so does this.
  -- Which attack types a class sees is the one thing decided here: a mage has no
  -- use for melee hit, a hunter wants ranged next to melee.
  local lines = {}
  local SPELL_ONLY = { MAGE = true, WARLOCK = true, PRIEST = true }
  local HYBRID     = { PALADIN = true, SHAMAN = true, DRUID = true }
  local function pct(v) return "|cffffffff" .. fmt(v) .. "%|r" end
  local function sum(a, b)
    a, b = desecret(a), desecret(b)
    if a == nil and b == nil then return nil end
    return num(a) + num(b)
  end
  local function typed(label, melee, ranged, spell, always)
    local parts
    if SPELL_ONLY[class] then parts = { { nil, spell } }
    elseif class == "HUNTER" then parts = { { "ranged", ranged }, { "melee", melee } }
    elseif HYBRID[class] then parts = { { "melee", melee }, { "spell", spell } }
    else parts = { { nil, melee } } end
    local any, out = false, {}
    for _, part in ipairs(parts) do
      local v = part[2]
      if v == nil then
        -- withheld in combat: say so for the lines that always show, and leave a
        -- zero-hidden line hidden rather than advertise a stat you may not have
        if always then out[#out + 1] = "|cff888888(combat)|r"; any = true end
      else
        if v > 0 then any = true end
        out[#out + 1] = (part[1] and (part[1] .. " ") or "") .. pct(v)
      end
    end
    if any or always then lines[#lines + 1] = label .. "  " .. table.concat(out, " / ") end
  end
  local hitMelee  = sum(safe(GetCombatRatingBonus, CR_HIT_MELEE),  safe(GetHitModifier))
  local hitRanged = sum(safe(GetCombatRatingBonus, CR_HIT_RANGED), safe(GetRangedHitModifier))
  local hitSpell  = sum(safe(GetCombatRatingBonus, CR_HIT_SPELL),  safe(GetSpellHitModifier))
  typed("Crit", desecret(safe(GetCritChance)), desecret(safe(GetRangedCritChance)),
    desecret(safe(GetSpellCritChance)), true)
  local rangedHaste, ammoHaste = safe(GetRangedHaste)
  typed("Haste", desecret(safe(GetMeleeHaste)), sum(rangedHaste, ammoHaste),
    desecret(safe(UnitSpellHaste, "player")))
  local expertise   -- the main hand's, kept for the Expertise row of a stat list below
  if not SPELL_ONLY[class] then
    local exp, offExp = safe(GetExpertise)
    exp, offExp = desecret(exp), desecret(offExp)
    expertise = exp
    local _, offSpeed = safe(UnitAttackSpeed, "player")
    if exp and exp > 0 then
      lines[#lines + 1] = "Expertise  " .. pct(exp) .. ((offSpeed and offExp) and (" / " .. pct(offExp)) or "")
    end
    local arp = desecret(safe(GetArmorPenetration))
    if arp and arp > 0 then lines[#lines + 1] = "Armor penetration  |cffffffff" .. math.floor(arp + 0.5) .. "|r" end
  end
  local function avoid(label, v)
    v = desecret(v)
    if v and v > 0 then lines[#lines + 1] = label .. "  " .. pct(v) end
  end
  avoid("Dodge", safe(GetDodgeChance))
  avoid("Parry", safe(GetParryChance))
  local hasShield = C_PaperDollInfo and C_PaperDollInfo.OffhandHasShield and safe(C_PaperDollInfo.OffhandHasShield)
  if hasShield then
    local chance, value = desecret(safe(GetBlockChance)), desecret(safe(GetShieldBlock))
    if chance and chance > 0 then
      lines[#lines + 1] = "Block  " .. pct(chance) .. (value and ("  |cff888888blocks " .. math.floor(value + 0.5) .. "|r") or "")
    end
  end
  local list = (sd and sd.stats) or {}
  -- Forever's own list for this tree (its source line says so), or Era's standing in for it
  local ownList = sd ~= nil and type(sd.source) == "string" and sd.source:find("Forever", 1, true) ~= nil
  if #list > 0 then
    -- The tree's stat list, each with your own number next to it
    local function p2(v) v = desecret(v); return v and string.format("%.2f%%", v) or nil end
    local function big(v)
      v = desecret(v)
      if not v then return nil end
      v = math.floor(v + 0.5)
      return (type(BreakUpLargeNumbers) == "function" and BreakUpLargeNumbers(v)) or tostring(v)
    end
    local function unitStat(i) local _, eff = safe(UnitStat, "player", i); return eff end
    local function lowestSchool(fn)
      local m
      for school = 2, 7 do
        local v = desecret(safe(fn, school))
        if v and (not m or v < m) then m = v end
      end
      return m
    end
    -- a hybrid hunter's crit, attack power, haste and hit are read in melee, where most of its damage is
    local ranged = class == "HUNTER" and not (sd and sd.attack == "hybrid")
    local VALUE = {
      Strength = function() return big(unitStat(1)) end,
      Agility = function() return big(unitStat(2)) end,
      Stamina = function() return big(unitStat(3)) end,
      Intellect = function() return big(unitStat(4)) end,
      Spirit = function() return big(unitStat(5)) end,
      Hit = function() return p2(ranged and hitRanged or hitMelee) end,
      ["Spell Hit"] = function() return p2(hitSpell) end,
      Crit = function() return p2(safe(ranged and GetRangedCritChance or GetCritChance)) end,
      ["Spell Crit"] = function() return p2(lowestSchool(GetSpellCritChance)) end,
      ["Attack Power"] = function()
        local b, p, n = safe(ranged and UnitRangedAttackPower or UnitAttackPower, "player")
        b = desecret(b)   -- withheld in combat: no number, never a zero
        if b == nil then return nil end
        return big(b + num(desecret(p)) + num(desecret(n)))
      end,
      ["Spell Damage"] = function() return big(lowestSchool(GetSpellBonusDamage)) end,
      ["Healing Power"] = function() return big(safe(GetSpellBonusHealing)) end,
      Armor = function() local _, eff = safe(UnitArmor, "player"); return big(eff) end,
      Dodge = function() return p2(safe(GetDodgeChance)) end,
      Parry = function() return p2(safe(GetParryChance)) end,
      Block = function() return p2(safe(GetBlockChance)) end,
      Defense = function()
        -- Forever's character sheet reads UnitDefenseSkill; the client has no UnitDefense
        local b, m = safe(UnitDefenseSkill or UnitDefense, "player")
        b = desecret(b)
        return b and big(b + num(desecret(m)))
      end,
      Haste = function() return p2(safe(ranged and GetRangedHaste or GetMeleeHaste)) end,
      -- Rows Forever's own lists rank and no item is counted for: your own number all the same.
      -- Spell Piercing is what Forever's character sheet calls spell penetration.
      Expertise = function() return p2(expertise) end,
      ["Spell Haste"] = function() return p2(safe(UnitSpellHaste, "player")) end,
      ["Spell Piercing"] = function() return big(safe(GetSpellPenetration)) end,
    }
    UI.prioHeader:SetText("|cffffd100YOUR STATS, IN ORDER|r  |cff888888(" ..
      (sd.leveling and "leveling guide" or ownList and "Forever guide" or "Classic list for now") .. ")|r")
    for i = 1, PRIO_MAX do
      local t, st = UI.prio[i], list[i]
      if st then
        local v = VALUE[st] and VALUE[st]()
        t:SetText("|cffaaaaaa" .. i .. ".|r  " .. st .. (v and ("  |cffffffff" .. v .. "|r") or ""))
        t:Show()
      else t:SetText(""); t:Hide() end
    end
    if UI.OwnControls then UI.OwnControls(list, pickClass, specName, sd) end
  else
    if UI.OwnControls then UI.OwnControls(nil) end
    UI.prioHeader:SetText("|cffffd100YOUR NUMBERS|r")
    for i = 1, PRIO_MAX do
      local t, e = UI.prio[i], lines[i]
      if e then t:SetText("|cffaaaaaa" .. e .. "|r"); t:Show()
      else t:SetText(""); t:Hide() end
    end
  end

  -- HIT: one bar per attack type the class fights with, against what the game says
  -- is enough. While leveling that is a target of your own level; from five levels
  -- below the level cap it is a raid boss, because that is the number gear is then
  -- chosen by. A value the client withholds in combat simply drops its bar.
  local caps = ForeverCaps()
  local maxLevel = safe(GetMaxPlayerLevel) or 60
  local vsBoss = level >= maxLevel - 5
  local target = vsBoss and caps.boss or caps.level
  local versus = vsBoss and "raid bosses" or ("level " .. level)                 -- on the bar label
  local aTarget = vsBoss and "a raid boss" or ("a level " .. level .. " target")   -- in a sentence
  local hitRows = {}
  local function hitRow(label, cur, cap)
    if cur and cap then hitRows[#hitRows + 1] = { label = label .. " vs " .. versus, kind = label:lower(), cur = cur, cap = cap } end
  end
  -- Once your tree is known (your own class, AUTO or MANUAL), the bars follow it: the caps
  -- that tree plays against and nothing else. A healer has no hit cap at all. Before the
  -- first talent point the class decides, as it always did.
  local own = sd ~= nil and pickClass == class
  local attack = own and sd.attack or nil
  local healer = own and sd.role == "HEALER"
  local caster = (own and (attack == "spell" or healer)) or ((not own) and SPELL_ONLY[class])
  if own then
    if attack == "spell" then hitRow("Spell hit", hitSpell, target.spell)
    elseif attack == "ranged" then hitRow("Ranged hit", hitRanged, target.melee)
    elseif attack == "melee" then hitRow("Melee hit", hitMelee, target.melee)
    elseif attack == "hybrid" then hitRow("Melee hit", hitMelee, target.melee); hitRow("Ranged hit", hitRanged, target.melee) end
  elseif SPELL_ONLY[class] then hitRow("Spell hit", hitSpell, target.spell)
  elseif class == "HUNTER" then hitRow("Ranged hit", hitRanged, target.melee)
  elseif HYBRID[class] then hitRow("Melee hit", hitMelee, target.melee); hitRow("Spell hit", hitSpell, target.spell)
  else hitRow("Melee hit", hitMelee, target.melee) end
  -- the verdicts value hit against the cap these bars show (ns.fvHeads), for the list they judge by
  ns.fvHead = (own and ns.fvSd and ns.fvHeads) and ns.fvHeads(hitRows, sd) or nil
  if ns.fvKeepHead then ns.fvHead = ns.fvKeepHead(ns.fvHead, own and ns.fvSd and sd or nil) end

  -- WEAPON SKILL & DEFENSE: only what is in your hands, then Defense. A skill for a
  -- weapon you are not holding is noise, so it gets no bar. A pure caster never
  -- swings its staff and is not hit for its Defense: the only line it gets is the
  -- wand it actually fires.
  local weapons, defense = ForeverSkills()
  local skillRows = {}
  for _, sk in ipairs(weapons) do
    if sk.equipped and (not caster or sk.id == 228) and #skillRows < BAR_MAX - #hitRows - 1 then
      skillRows[#skillRows + 1] = sk
    end
  end
  -- Defense: a tank tree's cap; before a tree is known, every class that is hit in melee
  if defense and ((own and sd.role == "TANK") or ((not own) and not SPELL_ONLY[class])) then
    skillRows[#skillRows + 1] = defense
  end
  local function critCost(sk)
    if caster or sk.id == FOREVER_DEFENSE_ID or sk.rank >= sk.max then return 0 end
    return (sk.max - sk.rank) * FOREVER_CRIT_PER_SKILL
  end
  -- Two decimals under 1%: at low level 0.16% and 0.24% are different answers, and
  -- one decimal would print both as 0.2%.
  local function costText(cost)
    return string.format(cost < 1 and "%.2f%%" or "%.1f%%", cost)
  end

  if not UI.fvHitHeader then
    local h = UI.frame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    h:SetJustifyH("LEFT"); h:SetWordWrap(false)
    UI.fvHitHeader = h
  end
  UI.fvHitHeader:SetText("|cffffd100HIT|r  |cff888888(what the game says is enough)|r")
  if #hitRows > 0 then UI.fvHitHeader:Show() else UI.fvHitHeader:Hide() end
  UI.capHeader:SetText("|cffffd100WEAPON SKILL & DEFENSE|r  |cff888888(rank / max)|r")
  if #skillRows > 0 then UI.capHeader:Show() else UI.capHeader:Hide() end

  for i = 1, BAR_MAX do
    local b = UI.bars[i]
    local h, sk = hitRows[i], skillRows[i - #hitRows]
    b.bar.markFrac = nil
    b.bar.mark:Hide()
    if h then
      local done = h.cur >= h.cap
      b.label:SetText(h.label)
      b.bar:SetValue(math.min(1, h.cur / h.cap))
      if done then b.bar:SetStatusBarColor(0.2, 0.7, 0.2) else b.bar:SetStatusBarColor(0.3, 0.55, 0.9) end
      b.val:SetText(fmt(h.cur) .. "% / " .. fmt(h.cap) .. "%" .. (done and "  |cff40ff40capped|r" or ""))
      b:Show()
    elseif sk then
      b.label:SetText(sk.name)
      b.bar:SetValue(math.min(1, sk.rank / sk.max))
      if sk.rank >= sk.max then b.bar:SetStatusBarColor(0.2, 0.7, 0.2)   -- at its maximum: green
      else b.bar:SetStatusBarColor(0.85, 0.65, 0.1) end                  -- room to grow: gold
      local txt = string.format("%d / %d", sk.rank, sk.max)
      if sk.bonus > 0 then txt = txt .. string.format("  |cff40ff40(+%d)|r", sk.bonus) end
      local cost = sk.equipped and critCost(sk) or 0
      if cost > 0 then txt = txt .. "  |cffff9040-" .. costText(cost) .. " crit|r" end
      b.val:SetText(txt)
      b:Show()
    else b:Hide() end
  end

  -- NOW: the one thing worth acting on. A weapon skill that is behind is the only
  -- thing a leveling character can fix on the spot, so it goes first; hit is only
  -- worth a sentence once there is some on the gear or the boss number applies.
  local top = weapons[1]
  local mainHit = hitRows[1]
  -- a hybrid has two hit bars: NOW speaks of the one with most to go, and names it
  if attack == "hybrid" then
    for _, h in ipairs(hitRows) do
      if h.cap - h.cur > mainHit.cap - mainHit.cur then mainHit = h end
    end
  end
  local now
  local topCost = (top and top.equipped) and critCost(top) or 0
  if topCost > 0 and top.id == ns.FOREVER_FERAL_ID then
    now = string.format("%s is %d of %d - that is costing you %s crit in this form. It only rises while you " ..
      "fight in Bear or Cat Form.", top.name, top.rank, top.max, costText(topCost))
  elseif topCost > 0 then
    now = string.format("%s is %d of %d - that is costing you %s crit with it. It only rises while you " ..
      "fight with that weapon.", top.name, top.rank, top.max, costText(topCost))
  elseif mainHit and mainHit.cur < mainHit.cap and (vsBoss or mainHit.cur > 0) then
    now = string.format("You have %.1f%% of the %.1f%% %s it takes to never miss %s - %.1f%% to go.",
      mainHit.cur, mainHit.cap, attack == "hybrid" and mainHit.kind or "hit", aTarget, mainHit.cap - mainHit.cur)
  elseif mainHit and mainHit.cur >= mainHit.cap then
    now = "You never miss " .. aTarget .. " any more. More hit does nothing - put the budget elsewhere."
  elseif healer then
    now = "Healers have no hit cap." .. (list[1] and (" " .. list[1] .. " comes first for you.") or "")
  elseif top and not caster then
    now = top.name .. " is at its maximum. Nothing to fix right now."
  else
    now = "Nothing to fix right now." .. (list[1] and (" " .. list[1] .. " comes first for your tree.") or "")
  end
  UI.nowLine:SetText("|cffffd100NOW:|r |cffffffff" .. now .. "|r")
  UI.nowLine:Show()

  -- The rows of the shown list that no item is counted for, as a sentence for the notes
  local uncounted = {}
  for _, st in ipairs(list) do
    if not (ns.fvCounted and ns.fvCounted[st]) then uncounted[#uncounted + 1] = st end
  end
  if #uncounted > 0 then
    uncounted = " " .. table.concat(uncounted, ", ", 1, #uncounted - 1) .. (#uncounted > 1 and " and " or "") ..
      uncounted[#uncounted] .. " on an item " .. (#uncounted > 1 and "are" or "is") ..
      " not counted in the upgrade line yet."
  else uncounted = "" end
  local defCap = 440
  local defText = rawget(_G, "DEFAULT_STATDEFENSE_TOOLTIP")
  if type(defText) == "string" then
    -- The tooltip also says "200% damage" and "150% damage": colour codes and percent numbers
    -- go first, and only a number a Defense skill can be is taken
    local n = tonumber((defText:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("%d+[%.,]?%d*%%+", "")):match("(%d%d%d)"))
    if n and n >= 300 and n <= 600 then defCap = n end
  end
  UI.infoParts = {
    "StatCap on World of Warcraft: Forever coaches from what the game itself states - the caps, weapon " ..
    "skill and Defense numbers here are the game's own, none carried over from Classic by assumption.",
    string.format("HIT. Forever's own hit tooltip says that to never miss a target of your level you need " ..
      "%s%% melee or ranged hit and %s%% spell hit, and against raid bosses %s%% and %s%%.%s The bar " ..
      "switches to the raid boss number five levels below the level cap.",
      fmt(caps.level.melee), fmt(caps.level.spell), fmt(caps.boss.melee), fmt(caps.boss.spell),
      caps.level.dual and string.format(" While dual wielding it lists %s%% and %s%% instead.",
        fmt(caps.level.dual), fmt(caps.boss.dual)) or ""),
    "WEAPON SKILL. Every point a weapon skill sits below its maximum costs 0.04% crit with that weapon " ..
    "(measured on Forever's beta, before launch), and the game's own text says it lowers your chance to " ..
    "hit as well. The maximum is five per character level.",
    string.format("DEFENSE. The game's Defense tooltip says %d Defense makes you immune to critical strikes " ..
      "from raid bosses. Crushing blows come from enemies three or more levels above you.", defCap),
    -- An own list brings its own note (the order, where the guides differ, that they call it
    -- untested) and source line. A stand-in prints its source line and says what it is; Era's
    -- note stays out, because its numbers and talents are Classic's, not Forever's.
    -- The weapon-damage clause is for the trees that swing or shoot; the last sentence names
    -- the rows no item is counted for, so the line above it promises nothing it does not do.
    (#list > 0) and ("STAT LIST. " .. ((ownList or sd.leveling) and ((sd.notes or "") .. " " .. sd.source)
        or ((sd.source and (sd.source .. " ") or "") .. "Forever's launch guides have no settled order " ..
          "for this tree yet, so the Classic order stands in for now.")) ..
      " The list above and the upgrade line on item tooltips follow that order" ..
      ((sd.attack == "melee" or sd.attack == "ranged" or sd.attack == "hybrid") and " - with weapon damage first for melee and " ..
        "hunters, as " .. (sd.leveling and "the leveling" or "Forever's") .. " guides put it" or "") .. "." .. uncounted)
      or "STAT LIST. Spend a talent point and StatCap reads your tree from it - or pick one with the " ..
      "buttons above. Upgrade lines on item tooltips follow the list of your tree.",
  }
  if UI.notesPopup and UI.notesPopup:IsShown() then RefreshNotes("Forever") end

  -- Layout: what you can act on first (NOW, hit, weapon skill), your raw numbers last
  local y = -34
  PlaceRow(UI.info, y); y = y - math.max(UI.info:GetStringHeight() + 4, 18)
  PlaceRow(UI.row1, y); y = y - 24
  PlaceRow(UI.nowLine, y); y = y - (UI.nowLine:GetStringHeight() + 8)
  if #hitRows > 0 then
    PlaceRow(UI.fvHitHeader, y); y = y - math.max(UI.fvHitHeader:GetStringHeight() + 5, 18)
    for i = 1, #hitRows do PlaceRow(UI.bars[i], y); y = y - 34 end
    y = y - 2
  end
  if #skillRows > 0 then
    PlaceRow(UI.capHeader, y); y = y - math.max(UI.capHeader:GetStringHeight() + 5, 18)
    for i = #hitRows + 1, BAR_MAX do
      if UI.bars[i]:IsShown() then PlaceRow(UI.bars[i], y); y = y - 34 end
    end
    y = y - 2
  end
  PlaceRow(UI.prioHeader, y); y = y - math.max(UI.prioHeader:GetStringHeight() + 4, 16)
  for i = 1, PRIO_MAX do
    if UI.prio[i]:IsShown() then PlaceRow(UI.prio[i], y); y = y - 15 end
  end
  if UI.OwnResetRow then y = UI.OwnResetRow(y) end
  if UI.BagUpgrades then y = UI.BagUpgrades(y) end
  UI.frame:SetHeight(math.max(-y + PAD, 300))
  ns.FitScale()
end

------------------------------------------------------------------------
-- MISTS path (Mists of Pandaria Classic 5.5.x). Caps like TBC - hit and expertise
-- against a raid boss - with specializations like retail. The cap numbers are the
-- game's own. Blizzard's Mists character sheet (Blizzard_CharacterFrame: Cata/
-- PaperDollFrame.lua + Mists/PaperDollFrameUtil.lua, build 5.5.4.69934) computes
--   miss  = base miss - hit rating bonus - hit modifier
--   dodge = base dodge - expertise
--   parry = base parry - the expertise left over once dodge is gone
-- with the base chance per level difference in PaperDollFrameUtil.Constants. That
-- table is read when the client has it loaded; MISTS_BASE is a copy of the same
-- numbers, so nothing here depends on the character sheet having been opened.
-- Both are fields on UI rather than locals: this file sits at Lua's 200-local
-- limit for one chunk.
------------------------------------------------------------------------
UI.MISTS_BASE = {
  BaseMissChancePhysical = { [0] = 3.0, [1] = 4.5, [2] = 6.0, [3] = 7.5 },
  BaseMissChanceSpell    = { [0] = 6.0, [1] = 9.0, [2] = 12.0, [3] = 15.0 },
  BaseEnemyDodgeChance   = { [0] = 3.0, [1] = 4.5, [2] = 6.0, [3] = 7.5 },
  BaseEnemyParryChance   = { [0] = 3.0, [1] = 4.5, [2] = 6.0, [3] = 7.5 },
}

-- The base chance the game's sheet starts from, its own table when loaded, else the copy.
UI.MistsBase = function(key, offset)
  local util = rawget(_G, "PaperDollFrameUtil")
  local t = type(util) == "table" and type(util.Constants) == "table" and util.Constants[key]
  return (type(t) == "table" and tonumber(t[offset])) or UI.MISTS_BASE[key][offset]
end

-- Rating per 1%: the character's own ratio whenever there is rating to read it from,
-- else the level-cap number the data file carries (it is stated in the guides).
UI.MistsPerPct = function(cr)
  local r, b = desecret(safe(GetCombatRating, cr)), desecret(safe(GetCombatRatingBonus, cr))
  if r and b and r > 0 and b > 0 then return r / b end
  local roster = ns.SpecData()
  local maxLevel = safe(GetMaxPlayerLevel) or 90
  if (UnitLevel("player") or 1) >= maxLevel and roster and roster.RATING_PER_PCT then return roster.RATING_PER_PCT end
  return nil
end

-- Where the character stands against its caps: one reading for the panel's bars and the
-- item verdicts, so the two can never disagree. What the spec attacks with decides which
-- caps it has: melee and ranged need hit and expertise, casters spell hit, healers nothing.
-- A tank faces the boss, so parry counts for it; a damage dealer stands behind.
UI.MistsCaps = function(sd)
  local level = UnitLevel("player") or 1
  local maxLevel = safe(GetMaxPlayerLevel) or 90
  local c = { level = level, maxLevel = maxLevel, vsBoss = level >= maxLevel - 5 }
  c.off = c.vsBoss and 3 or 0
  c.attack = sd and sd.attack
  c.tank = sd and sd.role == "TANK"
  c.reads = c.attack or ((sd and sd.primary == "Intellect") and "spell") or "melee"
  c.hitCR = (c.attack == "ranged" and CR_HIT_RANGED) or (c.attack == "spell" and CR_HIT_SPELL) or CR_HIT_MELEE
  local function sum(a, b)
    a, b = desecret(a), desecret(b)
    if a == nil and b == nil then return nil end
    return num(a) + num(b)
  end
  local e1, _, e3 = safe(rawget(_G, "GetExpertisePercent") or GetExpertise)
  c.exp = desecret(c.reads == "ranged" and e3 or e1)
  if c.reads == "spell" then c.hit = sum(safe(GetCombatRatingBonus, CR_HIT_SPELL), safe(GetSpellHitModifier))
  else c.hit = sum(safe(GetCombatRatingBonus, c.hitCR), safe(GetHitModifier)) end
  -- A caster's expertise counts toward spell hit in combat, but the character sheet
  -- leaves it out of the spell hit it shows. Players measured it on Mists Classic
  -- (Blizzard forums, "Expertise doesn't increase spell hit for casters") and every
  -- caster guide caps hit and expertise together at 15%. So it is added here.
  if c.attack == "spell" and c.hit and c.exp then c.hit = c.hit + c.exp end
  return c
end

------------------------------------------------------------------------
-- Mists item verdicts (1.3.0). The measure every client uses: an item's gain as a share of
-- the whole character (all it wears plus its own base stats), the steps in ns.FV, the off
-- hand's weapon DPS at half. Built like Forever's engine - the spec's stat list sets the
-- weights, its first stat in full and each step down 0.15 less (never under 0.25), a stat
-- the list leaves out 0.1 - with what Mists adds:
--  * ratings - hit, expertise, crit, haste, mastery, dodge, parry - read off GetItemStats.
--    One point of rating costs an item what one point of a primary costs; stamina comes at
--    one and a half to the point, so a point of it counts two thirds. Spell power counts as
--    intellect. A weapon's DPS counts as so many points of the primary as the spec gets out of
--    it (Whole.MISTS_WDPS), not as the fourteen attack power a point buys on a single swing.
--  * hit and expertise are worth their place on the list up to the cap the panel shows and
--    next to nothing past it - a twentieth, as on TBC; a fifth for a dual-wielder, whose
--    white swings keep missing longer. Counted in rating from the character's own distance
--    to the cap, so the item taken off is part of the sum: losing the hit that kept you
--    capped costs. A caster's expertise, and Spirit where the spec turns it into hit, fill
--    the spell hit cap with it.
--  * no ranged slot: a bow, gun or crossbow is a two-hander in the main hand, a wand a
--    one-hander there (retailTwoHander). Titan's Grip as on retail.
--  * reforging, gems and enchants are not read: both sides are judged on the item's own
--    stats, which a reforge can move either way. The distance to the cap is the sheet's,
--    so they are in that.
-- Verdicts judge the specialization you play, not the one MANUAL browses (as on retail).
-- No Mists client was at hand when this was built (9 Dec 2026): every number here is
-- checked by mock tests only (CoachProbe/test_mists.py).
------------------------------------------------------------------------
Whole.MISTS_KEYS = {
  ITEM_MOD_STRENGTH_SHORT = "Strength", ITEM_MOD_AGILITY_SHORT = "Agility",
  ITEM_MOD_STAMINA_SHORT = "Stamina", ITEM_MOD_INTELLECT_SHORT = "Intellect",
  ITEM_MOD_SPIRIT_SHORT = "Spirit",
  ITEM_MOD_HIT_RATING_SHORT = "Hit", ITEM_MOD_HIT_SPELL_RATING_SHORT = "Hit",
  ITEM_MOD_HIT_MELEE_RATING_SHORT = "Hit", ITEM_MOD_HIT_RANGED_RATING_SHORT = "Hit",
  ITEM_MOD_EXPERTISE_RATING_SHORT = "Expertise",
  ITEM_MOD_CRIT_RATING_SHORT = "Crit", ITEM_MOD_CRIT_SPELL_RATING_SHORT = "Crit",
  ITEM_MOD_CRIT_MELEE_RATING_SHORT = "Crit", ITEM_MOD_CRIT_RANGED_RATING_SHORT = "Crit",
  ITEM_MOD_HASTE_RATING_SHORT = "Haste", ITEM_MOD_MASTERY_RATING_SHORT = "Mastery",
  ITEM_MOD_DODGE_RATING_SHORT = "Dodge", ITEM_MOD_PARRY_RATING_SHORT = "Parry",
  ITEM_MOD_SPELL_POWER_SHORT = "Spell Power",
}
Whole.MISTS_BUDGET = { Stamina = 2 / 3 }    -- every other stat: one point is one point
-- One point of weapon DPS, in points of the primary stat, by spec. From the shipped EP presets
-- of WoWSims MoP (the Mists Classic simulator, phase 5: ui/specs/*/presets/ep) and Pawn's Mists
-- scales (from Wowhead), which agree within about 0.3 where both list it; checked 9 Dec 2026.
-- Seven (14 attack power on one swing, the Classic rule) made a Beast Mastery hunter's bow 65% of
-- the whole character: a heroic bow read +8.4% and a heroic belt 0.3%. A pet, bleeds and
-- attack-power spells take most of a hunter's damage off the bow, so it is 0.75 there.
-- [1]: a two-hander, a ranged weapon or the main hand; oneHand: a one-hander in the main hand
-- where the spec plays either; oh: the off hand's share of the main hand's weight (else half).
Whole.MISTS_WDPS = {
  ["HUNTER/Beast Mastery"] = { 0.75 }, ["HUNTER/Marksmanship"] = { 1.8 }, ["HUNTER/Survival"] = { 0.7 },
  ["ROGUE/Assassination"] = { 1.4, oh = 0.2 }, ["ROGUE/Combat"] = { 1.4, oh = 0.27 },
  ["ROGUE/Subtlety"] = { 1.4, oh = 0.18 },
  ["DRUID/Feral"] = { 0.75 }, ["MONK/Windwalker"] = { 2.4, oh = 0.5 },
  ["SHAMAN/Enhancement"] = { 0.8, oh = 0.85 },
  ["WARRIOR/Arms"] = { 3.6 }, ["WARRIOR/Fury"] = { 2.4, oh = 0.55 },
  ["PALADIN/Retribution"] = { 1.8 },
  ["DEATHKNIGHT/Frost"] = { 3.0, oneHand = 1.6, oh = 0.48 }, ["DEATHKNIGHT/Unholy"] = { 0.7 },
}
Whole.MISTS_WDPS_TANK = { 1.0 }      -- no source lists a tank's weapon DPS: an estimate, one primary point
Whole.MISTS_WDPS_OTHER = { 1.5 }     -- a melee or ranged spec the table does not name
-- Weapon speed (ns.weaponExtras). The weights above are set for the weapons of the level, and
-- those come at one speed per kind: of the 1,416 weapons of item level 450 and up in the game's
-- data (wago.tools, 24 Dec 2026) 187 of 430 two-handers swing at 3.6, 440 of 558 one-handers at
-- 2.6, 145 of 190 daggers at 1.8 and 122 of 232 ranged weapons at 3.0. So a weapon of that speed
-- counts as before, and only an odd one - mostly a levelling weapon - moves.
Whole.MISTS_SPEED = { two = 3.6, one = 2.6, dagger = 1.8, ranged = 3.0 }
-- ns.fvWhile's names in this engine's (attack power is not a stat of a Mists item)
Whole.MISTS_WHILE = { Strength = "Strength", Agility = "Agility", Intellect = "Intellect", Spirit = "Spirit",
  ["Crit Rating"] = "Crit", ["Haste Rating"] = "Haste", ["Mastery Rating"] = "Mastery", ["Dodge Rating"] = "Dodge",
  ["Parry Rating"] = "Parry", ["Spell Damage"] = "Spell Power" }
-- The strikes a minute that hit for the weapon's own damage, by spec: an ESTIMATE from each
-- strike's cooldown, not measured. A monk's strikes count the weapon's DPS and not its swing, a
-- cat's and a bear's count neither, a tank has none.
Whole.MISTS_STRIKES = {
  ["WARRIOR/Arms"] = 20, ["WARRIOR/Fury"] = 14, ["PALADIN/Retribution"] = 18,
  ["DEATHKNIGHT/Frost"] = 18, ["DEATHKNIGHT/Unholy"] = 12,
  ["ROGUE/Assassination"] = 10, ["ROGUE/Combat"] = 18, ["ROGUE/Subtlety"] = 14,
  ["SHAMAN/Enhancement"] = 8,
  ["HUNTER/Beast Mastery"] = 20, ["HUNTER/Marksmanship"] = 20, ["HUNTER/Survival"] = 20,
}
Whole.MISTS_PRIMARY = { "Strength", "Agility", "Stamina", "Intellect", "Spirit" }   -- UnitStat's order

-- Everything one item gives: { [stat name] = amount, dps = n }
function Whole.mistsStats(link)
  local seen = ns.seen and ns.seen.mists
  local kept = seen and link and ns.Recall(seen, link)
  if kept then return kept end
  local out = {}
  local stats = ns.itemStats and ns.itemStats(link) or safe((C_Item and C_Item.GetItemStats) or GetItemStats, link)
  if type(stats) == "table" then
    for key, v in pairs(stats) do
      v = tonumber(desecret(v))
      local name = Whole.MISTS_KEYS[key]
      if v and name then out[name] = (out[name] or 0) + v
      elseif v and key == "ITEM_MOD_DAMAGE_PER_SECOND_SHORT" then out.dps = v end
    end
  end
  if not out.dps then out.dps = getWeaponDPS(link) end
  -- what its lines give for a while (a "Use:", a proc with its chance and cooldown on the line):
  -- kept apart from the item's own stats, which the character's base stats are worked out from
  out.awhile = ns.whileOf and ns.whileOf(link) or nil
  if seen and link and type(stats) == "table" and next(stats) ~= nil then
    ns.Remember(seen, link, out, ns.printOf(out) + (type(out.awhile) == "table" and ns.printOf(out.awhile) or 0))
  end
  return out
end

-- The spec you play, its weights and where it stands against its caps; nil without a spec.
-- A cap is a bucket: the stats that fill it, the weight they have below it, what is left of
-- that weight past it, and the rating still missing (negative: rating past the cap; nil: the
-- rating per percent is not known, and the stats count at their weight).
function Whole.mistsCtx()
  local roster = ns.SpecData()
  local _, class = UnitClass("player")
  local rc = roster and roster.classes and roster.classes[class]
  local idx = safe(GetSpecialization)
  local sid, sname
  if idx then sid, sname = safe(GetSpecializationInfo, idx) end
  local key = RetailSpecKey(sid, sname)
  local sd = rc and key and rc.specs and rc.specs[key]
  if sd and ns.OwnOrder then sd = ns.OwnOrder(sd, class, key) end
  if not sd or not sd.stats or #sd.stats == 0 then return nil end
  local w = {}
  for i, st in ipairs(sd.stats) do w[st] = math.max(0.25, 1 - (i - 1) * 0.15) end
  local ctx = { sd = sd, class = class, spec = key, w = w, buckets = {}, capped = {} }
  local attack = sd.attack
  if attack then
    local caps = UI.MistsCaps(sd)
    local function bucket(stats, weight, cur, cap, cr, over)
      local per = cur and UI.MistsPerPct(cr)
      local b = { stats = stats, w = weight or 0.1, over = over, cap = cap, cur = cur,
                  head = per and (cap - cur) * per or nil }
      for _, st in ipairs(stats) do ctx.capped[st] = b end
      ctx.buckets[#ctx.buckets + 1] = b
    end
    if attack == "spell" then
      local st = { "Hit", "Expertise" }
      if sd.spiritIsHit then st[3] = "Spirit" end
      bucket(st, w.Hit, caps.hit, UI.MistsBase("BaseMissChanceSpell", caps.off), CR_HIT_SPELL, 0.05)
    else
      local oh = GetInventoryItemLink("player", 17)
      local ohLoc = oh and select(4, GetItemInfoInstant(oh))
      local dw = attack == "melee" and (ohLoc == "INVTYPE_WEAPON" or ohLoc == "INVTYPE_WEAPONOFFHAND"
        or ohLoc == "INVTYPE_2HWEAPON")
      bucket({ "Hit" }, w.Hit, caps.hit, UI.MistsBase("BaseMissChancePhysical", caps.off), caps.hitCR,
        dw and 0.2 or 0.05)
      local cap = UI.MistsBase("BaseEnemyDodgeChance", caps.off)
      if caps.tank then cap = cap + UI.MistsBase("BaseEnemyParryChance", caps.off) end
      bucket({ "Expertise" }, w.Expertise, caps.exp, cap, CR_EXPERTISE, 0.05)
    end
  end
  return ctx
end

-- What a change of dR rating in a cap's stats is worth, from x0 rating past the cap
-- (default: where the character stands now). Below the cap a point is worth the weight,
-- past it the small remainder.
function Whole.mistsCapGain(b, dR, x0)
  if not b.head then return dR * b.w end
  x0 = x0 or -b.head
  local function f(x) return b.w * (math.min(x, 0) + b.over * math.max(x, 0)) end
  return f(x0 + dR) - f(x0)
end

-- The rating an item gives toward one cap
function Whole.mistsRating(b, st)
  local r = 0
  for _, name in ipairs(b.stats) do r = r + (st[name] or 0) end
  return r
end

-- An item's points from everything but the capped stats (those are counted per swap, above).
-- offhand: it sits (or would sit) in the off hand, where its weapon DPS counts half.
-- parts, sign: a table that takes each stat's points (times sign), for the reckoning (ns.AddWhy).
function Whole.mistsScore(ctx, link, st, offhand, parts, sign)
  local w, score = ctx.w, 0
  local function part(row, pts)
    if parts and pts ~= 0 then parts[row] = (parts[row] or 0) + sign * pts end
  end
  for name, v in pairs(st) do
    if name ~= "dps" and type(v) == "number" and not ctx.capped[name] then
      local wt = (name == "Spell Power") and w.Intellect or w[name]
      score = score + v * (Whole.MISTS_BUDGET[name] or 1) * (wt or 0.1)
      part(name, v * (Whole.MISTS_BUDGET[name] or 1) * (wt or 0.1))
    end
  end
  for name, v in pairs(st.awhile or {}) do      -- a stat for a while, at the stat's weight
    name = Whole.MISTS_WHILE[name]
    if name and not ctx.capped[name] then
      local wt = (name == "Spell Power") and w.Intellect or w[name]
      score = score + v * (Whole.MISTS_BUDGET[name] or 1) * (wt or 0.1)
      part(name, v * (Whole.MISTS_BUDGET[name] or 1) * (wt or 0.1))
    end
  end
  local loc = select(4, GetItemInfoInstant(link))
  local melee = ctx.sd.attack == "melee" and MELEE_WEAPONS[loc]
  local ranged = ctx.sd.attack == "ranged" and RANGED_WEAPONS[loc]
  if st.dps and (melee or ranged) then
    local k = Whole.MISTS_WDPS[ctx.class .. "/" .. tostring(ctx.spec)]
      or (ctx.sd.role == "TANK" and Whole.MISTS_WDPS_TANK) or Whole.MISTS_WDPS_OTHER
    local per = (loc ~= "INVTYPE_2HWEAPON" and not ranged and k.oneHand) or k[1]
    -- its speed and its "Chance on hit:" (ns.weaponExtras): the proc counts in full in either hand
    local dps, add, buff = st.dps, 0, nil
    if ns.weaponExtras then
      dps, add, buff = ns.weaponExtras(link, dps, Whole.MISTS_STRIKES[ctx.class .. "/" .. tostring(ctx.spec)], loc,
        ranged, offhand, Whole.MISTS_SPEED, (ns.FV_DAGGER_SPECS or {})[ctx.class .. "/" .. tostring(ctx.spec)])
    end
    score = score + (dps * (offhand and (k.oh or 0.5) or 1) + add) * per * (w[ctx.sd.primary] or 0.1)
    part("Weapon damage", dps * (offhand and (k.oh or 0.5) or 1) * per * (w[ctx.sd.primary] or 0.1))
    part("Chance on hit", add * per * (w[ctx.sd.primary] or 0.1))
    for name, v in pairs(buff or {}) do      -- what its proc gives for a while, at the stat's weight
      if name == "Haste Rating" then name = "Haste" elseif name == "Haste" then name = nil end   -- a percent: no rating
      if name and name ~= "Attack Power" and not ctx.capped[name] then
        score = score + v * (Whole.MISTS_BUDGET[name] or 1) * (w[name] or 0.1)
        part(name, v * (Whole.MISTS_BUDGET[name] or 1) * (w[name] or 0.1))
      end
    end
  end
  return score
end

-- The whole character: everything worn (its capped stats valued together, against the
-- cap), plus the five base stats it has without that gear. Counted again only when a worn
-- item, the sheet, the spec or the distance to a cap changes.
function Whole.mistsTotal(ctx)
  local eff = Whole.sheet()
  if not eff then return nil end
  local key = { ctx.spec, tostring(ctx.sd), table.concat(eff, ",") }
  for _, b in ipairs(ctx.buckets) do key[#key + 1] = b.head and string.format("%.1f/%.2f", b.head, b.over) or "-" end
  for slot = 1, 18 do key[#key + 1] = GetInventoryItemLink("player", slot) or "" end
  key = table.concat(key, ";")
  local c = curCtx.wholeMists
  if c and c.key == key then return c.total, c.gear, c.own end
  local gear, worn, rating = 0, {}, {}
  for slot = 1, 18 do
    local l = slot ~= 4 and GetInventoryItemLink("player", slot)   -- not the shirt
    if l then
      local st = Whole.mistsStats(l)
      gear = gear + Whole.mistsScore(ctx, l, st, slot == 17)
      for _, stat in ipairs(Whole.MISTS_PRIMARY) do worn[stat] = (worn[stat] or 0) + (st[stat] or 0) end
      for i, b in ipairs(ctx.buckets) do rating[i] = (rating[i] or 0) + Whole.mistsRating(b, st) end
    end
  end
  for i, b in ipairs(ctx.buckets) do
    local r = rating[i] or 0
    gear = gear + Whole.mistsCapGain(b, r, b.head and (-b.head - r))   -- from bare to what you wear
  end
  local own = 0
  for i, stat in ipairs(Whole.MISTS_PRIMARY) do
    own = own + math.max(0, eff[i] - (worn[stat] or 0)) * (Whole.MISTS_BUDGET[stat] or 1) * (ctx.w[stat] or 0.1)
  end
  curCtx.wholeMists = { key = key, total = gear + own, gear = gear, own = own }
  return gear + own, gear, own
end

-- Which worn slots a new item competes with, and whether their scores add up. Forever's
-- rules on retail's weapons: no ranged slot, Titan's Grip.
function Whole.mistsSlots(link, equipLoc)
  local two = retailTwoHander(link)
  if RANGED_WEAPONS[equipLoc] and not two then equipLoc = "INVTYPE_WEAPONMAINHAND" end   -- a wand
  local mh = GetInventoryItemLink("player", 16)
  local oh = GetInventoryItemLink("player", 17)
  local mhTwo = mh and retailTwoHander(mh)
  local ohLoc = oh and select(4, GetItemInfoInstant(oh))
  if two then
    if oh and mhTwo then return { 16, 17 }, false end   -- Titan's Grip: replaces the weaker one
    if oh then return { 16, 17 }, true end              -- must beat both hands together
    return { 16 }, false
  end
  if mhTwo and not oh then
    -- an off-hand means giving up the two-hander: a loadout choice, not an upgrade
    if equipLoc == "INVTYPE_SHIELD" or equipLoc == "INVTYPE_WEAPONOFFHAND" or equipLoc == "INVTYPE_HOLDABLE" then return nil end
    if equipLoc == "INVTYPE_WEAPON" or equipLoc == "INVTYPE_WEAPONMAINHAND" then return { 16 }, false end
  end
  if equipLoc == "INVTYPE_WEAPON" then
    -- one hand: the main hand, or either hand while dual wielding
    if ohLoc == "INVTYPE_WEAPON" or ohLoc == "INVTYPE_WEAPONOFFHAND" or ohLoc == "INVTYPE_2HWEAPON" then
      return { 16, 17 }, false
    end
    return { 16 }, false
  end
  return SLOTMAP[equipLoc], false
end

function Whole.mistsEval(link)
  if type(GetItemInfoInstant) ~= "function" then return nil end
  local equipLoc = select(4, GetItemInfoInstant(link))
  if not equipLoc or not SLOTMAP[equipLoc] then return nil end
  if cannotEquip(link) or ClassLocked(link) then return nil end
  local ctx = Whole.mistsCtx()
  if not ctx then return nil end
  -- a tank holds a shield: a two-hander is not its upgrade
  if ctx.sd.role == "TANK" and equipLoc == "INVTYPE_2HWEAPON" and (ctx.class == "WARRIOR" or ctx.class == "PALADIN") then
    return nil
  end
  local list, combined = Whole.mistsSlots(link, equipLoc)
  if not list or Whole.worn(link, list) then return nil end
  local total = Whole.mistsTotal(ctx)
  if not total or total <= 0 then return nil end
  local st = Whole.mistsStats(link)
  -- The gain of wearing it in place of the items in `slots`, the new one in the off hand or not
  -- parts, against: filled for the reckoning (ns.AddWhy) - each stat's points, the stats that
  -- fill a cap as one row under the cap's first stat, and the names of what is taken off
  local function gain(slots, offhand, parts, against)
    local d = Whole.mistsScore(ctx, link, st, offhand, parts, 1)
    local old = {}
    for _, slot in ipairs(slots) do
      local eqLink = GetInventoryItemLink("player", slot)
      if eqLink then
        local est = Whole.mistsStats(eqLink)
        d = d - Whole.mistsScore(ctx, eqLink, est, slot == 17, parts, -1)
        old[#old + 1] = est
        if against then against[#against + 1] = GetItemInfo(eqLink) or "?" end
      end
    end
    for _, b in ipairs(ctx.buckets) do
      local dR = Whole.mistsRating(b, st)
      for _, est in ipairs(old) do dR = dR - Whole.mistsRating(b, est) end
      d = d + Whole.mistsCapGain(b, dR)
      if parts and Whole.mistsCapGain(b, dR) ~= 0 then
        parts[b.stats[1]] = (parts[b.stats[1]] or 0) + Whole.mistsCapGain(b, dR)
      end
    end
    return d, #old == 0
  end
  -- Both hands together (a two-hander), or else the slot where it gains most - for a ring
  -- the weaker ring, for a one-hander while dual wielding the main hand or the off hand.
  -- Of two equal gains an empty slot wins. "Empty" means no item at all.
  local delta, empty, best
  if combined then
    delta, empty = gain(list, false)
  else
    for _, slot in ipairs(list) do
      local d, e = gain({ slot }, slot == 17)
      if not delta or d > delta or (d == delta and e) then delta, empty, best = d, e, slot end
    end
  end
  local share = Whole.share(delta, total)
  if not share then return nil end
  local name = GetItemInfo(link) or (link:match("%[(.-)%]")) or "item"
  -- the reckoning: the chosen swap once more, stat by stat
  local parts, against = {}, {}
  gain(combined and list or { best }, (not combined) and best == 17, parts, against)
  return { name = name, delta = delta, share = share, pct = (not empty) and share or nil,
           why = Whole.whyRows and Whole.whyRows(parts, total, against) or nil }
end

UI.RefreshMists = function()
  if not UI.frame then return end
  local class, specName, sd = RetailDetect()
  if ns.OwnOrder then sd = ns.OwnOrder(sd, class, specName) end
  curCtx.role = nil
  curCtx.weights = {}
  curCtx.retailSd = false
  wipe(bagCache)
  UI.gemBtn:Hide(); UI.enchBtn:Hide(); UI.ctxBtn:Hide(); UI.row2:Hide()
  UI.radar:Hide()
  UI.compareHeader:Hide(); UI.compareLine:Hide()
  if UI.fvHitHeader then UI.fvHitHeader:Hide() end

  local level = UnitLevel("player") or 1
  local cc = (RAID_CLASS_COLORS and class and RAID_CLASS_COLORS[class]) or { r = 1, g = 1, b = 1 }
  local hex = string.format("%02x%02x%02x", cc.r * 255, cc.g * 255, cc.b * 255)
  UI.info:SetText(string.format("Lv %d  |cff%s%s|r  \226\128\162  %s",
    level, hex, class or "?", specName or "no spec"))

  -- Class / spec row, as on retail: AUTO follows the character, MANUAL browses.
  local manual = StatCapDB.manual
  UI.row1:Show()
  UI.classBtn:SetLabel(class or "?")
  UI.specBtn:SetLabel(specName or "?")
  UI.autoBtn:SetLabel(manual and "|cffffff00MANUAL|r" or "|cff40ff40AUTO|r")
  UI.classBtn:SetAlpha(manual and 1 or 0.45)
  UI.specBtn:SetAlpha(manual and 1 or 0.45)
  UI.specBtn:SetPoint("LEFT", UI.classBtn, "RIGHT", 4, 0)
  UI.autoBtn:ClearAllPoints()
  UI.autoBtn:SetPoint("RIGHT", UI.autoBtn:GetParent(), "RIGHT", 0, 0)
  local rowW = UI.autoBtn:GetParent():GetWidth() or 0
  local maxSpec = rowW - UI.classBtn:GetWidth() - UI.autoBtn:GetWidth() - 12
  if maxSpec > 40 and UI.specBtn:GetWidth() > maxSpec then
    UI.specBtn:SetWidth(maxSpec)
    UI.specBtn.text:SetWidth(maxSpec - 12)
  end

  local function base(key, offset) return UI.MistsBase(key, offset) end
  local perPct = UI.MistsPerPct
  local caps = UI.MistsCaps(sd)    -- the same reading the item verdicts weigh against
  local maxLevel, vsBoss, off = caps.maxLevel, caps.vsBoss, caps.off
  local versus = vsBoss and "a raid boss" or ("level " .. level)
  local attack, tank, reads, hitCR = caps.attack, caps.tank, caps.reads, caps.hitCR
  local exp, hit = caps.exp, caps.hit

  local function ratingOf(pct, cr)
    local p = perPct(cr)
    return p and math.floor(pct * p + 0.5) or nil
  end

  local rows = {}
  if attack and hit then
    rows[#rows + 1] = { kind = "hit", cr = hitCR, cur = hit,
      label = (attack == "spell" and "Spell hit") or (attack == "ranged" and "Ranged hit") or "Hit",
      cap = base(attack == "spell" and "BaseMissChanceSpell" or "BaseMissChancePhysical", off) }
  end
  if attack and attack ~= "spell" and exp then
    local dodge = base("BaseEnemyDodgeChance", off)
    rows[#rows + 1] = { kind = "dodge", cr = CR_EXPERTISE, cur = exp, cap = dodge,
      label = tank and "Expertise - dodge" or "Expertise" }
    if tank then
      rows[#rows + 1] = { kind = "parry", cr = CR_EXPERTISE, cur = math.max(0, exp - dodge),
        cap = base("BaseEnemyParryChance", off), label = "Expertise - parry" }
    end
  end

  UI.capHeader:SetText("|cffffd100" .. (attack == "spell" and "SPELL HIT" or "HIT & EXPERTISE") ..
    "|r  |cff888888(vs " .. versus .. ")|r")
  if #rows > 0 then UI.capHeader:Show() else UI.capHeader:Hide() end
  for i = 1, BAR_MAX do
    local b, r = UI.bars[i], rows[i]
    b.bar.markFrac = nil
    b.bar.mark:Hide()
    if r then
      local done = r.cur >= r.cap - 0.005
      b.label:SetText(r.label)
      b.bar:SetValue(r.cap > 0 and math.min(1, r.cur / r.cap) or 1)
      if done then b.bar:SetStatusBarColor(0.2, 0.7, 0.2) else b.bar:SetStatusBarColor(0.3, 0.55, 0.9) end
      b.val:SetText(string.format("%.2f%% / %.2f%%", r.cur, r.cap) .. (done and "  |cff40ff40capped|r" or ""))
      b:Show()
    else b:Hide() end
  end

  -- The stat list, each with the character's own number next to it.
  local list = (sd and sd.stats) or {}
  local function p2(v) v = desecret(v); return v and string.format("%.2f%%", v) or nil end
  local function big(v)
    v = desecret(v)
    if not v then return nil end
    v = math.floor(v + 0.5)
    return (type(BreakUpLargeNumbers) == "function" and BreakUpLargeNumbers(v)) or tostring(v)
  end
  local function unitStat(i) local _, eff = safe(UnitStat, "player", i); return eff end
  local function lowestSchool(fn)
    local m
    for school = 2, 7 do
      local v = desecret(safe(fn, school))
      if v and (not m or v < m) then m = v end
    end
    return m
  end
  local VALUE = {
    Strength  = function() return big(unitStat(1)) end,
    Agility   = function() return big(unitStat(2)) end,
    Stamina   = function() return big(unitStat(3)) end,
    Intellect = function() return big(unitStat(4)) end,
    Spirit    = function() return big(unitStat(5)) end,
    Hit       = function() return hit and p2(hit) end,
    Expertise = function() return exp and p2(exp) end,
    Mastery   = function() return p2((safe(GetMasteryEffect))) end,
    Crit      = function()
      if reads == "spell" then return p2(lowestSchool(GetSpellCritChance)) end
      return p2(safe(reads == "ranged" and GetRangedCritChance or GetCritChance))
    end,
    Haste     = function()
      if reads == "spell" then return p2(safe(UnitSpellHaste, "player")) end
      return p2(safe(reads == "ranged" and GetRangedHaste or GetMeleeHaste))
    end,
    ["Spell Power"] = function()
      if sd and sd.role == "HEALER" then return big(safe(GetSpellBonusHealing)) end
      return big(lowestSchool(GetSpellBonusDamage))
    end,
    ["Attack Power"] = function()
      local b, p, n = safe(reads == "ranged" and UnitRangedAttackPower or UnitAttackPower, "player")
      if b == nil then return nil end
      return big(num(desecret(b)) + num(desecret(p)) + num(desecret(n)))
    end,
    Armor = function() local _, eff = safe(UnitArmor, "player"); return big(eff) end,
    Dodge = function() return p2(safe(GetDodgeChance)) end,
    Parry = function() return p2(safe(GetParryChance)) end,
  }
  UI.prioHeader:SetText("|cffffd100PRIORITY|r")
  for i = 1, PRIO_MAX do
    local t, st = UI.prio[i], list[i]
    if st then
      local v = VALUE[st] and VALUE[st]()
      t:SetText("|cffaaaaaa" .. i .. ".|r  " .. st .. (v and ("  |cffffffff" .. v .. "|r") or ""))
      t:Show()
    else t:SetText(""); t:Hide() end
  end
  if UI.OwnControls then UI.OwnControls(#list > 0 and list or nil, class, specName, sd) end

  -- NOW: the one thing to do. Missing a cap first; rating past a cap next, since
  -- that rating can be reforged into something that works; else the next stat.
  local RATED = { Crit = true, Haste = true, Mastery = true, Spirit = true, Dodge = true, Parry = true }
  -- Where Spirit turns into hit for the spec, reforging it "into Hit" moves nothing.
  if sd and sd.spiritIsHit and attack then RATED.Spirit = nil end
  local function lowestRated()   -- where reforged rating comes from
    for i = #list, 1, -1 do if RATED[list[i]] then return list[i] end end
  end
  local function bestRated()     -- where surplus rating should go
    for _, st in ipairs(list) do if RATED[st] then return st end end
  end
  local now
  local short
  for _, r in ipairs(rows) do if r.cur < r.cap - 0.005 then short = r; break end end
  if not sd then
    now = "Pick a specialization to get advice."
  elseif not attack then
    now = string.format("Healers have no hit or expertise cap. Your best secondary stat is %s.",
      bestRated() or "Spirit")
  elseif not vsBoss then
    now = string.format("While leveling, %s and item level carry you. Hit and expertise start to " ..
      "matter at level %d, against raid bosses.", sd.primary or "your main stat", maxLevel - 5)
  elseif short then
    local left = short.cap - short.cur
    local src = lowestRated()
    local what = (short.kind == "hit") and "hit" or "expertise"
    local lead = (short.kind == "hit" and "You miss a raid boss %.2f%% of the time.")
      or (short.kind == "dodge" and "A raid boss dodges %.2f%% of your attacks.")
      or "A raid boss still parries %.2f%% of your attacks from the front."
    local need = ratingOf(left, short.cr)
    now = string.format(lead, left) ..
      (need and string.format(" About %d %s rating to go.", need, what) or "") ..
      (src and (" Reforge " .. src .. " into " .. (what == "hit" and "Hit" or "Expertise") .. ".") or "")
  else
    local over
    for _, r in ipairs(rows) do
      local last = r.kind == "hit" or r.kind == "parry" or (r.kind == "dodge" and not tank)
      if last and r.cur - r.cap > 0.5 then over = r; break end
    end
    local best = bestRated() or "your next stat"
    if over then
      local extra = over.cur - over.cap
      local spare = ratingOf(extra, over.cr)
      now = string.format("You have %.2f%% more %s than a raid boss needs%s. Reforge it into %s.",
        extra, over.kind == "hit" and "hit" or "expertise",
        spare and string.format(" - about %d rating", spare) or "", best)
    else
      now = string.format("%s capped. Your next best stat is %s.",
        attack == "spell" and "Spell hit is" or "Hit and expertise are", best)
    end
  end
  UI.nowLine:SetText("|cffffd100NOW:|r |cffffffff" .. now .. "|r")
  UI.nowLine:Show()

  -- Notes behind the "i" icon
  local dw = tonumber(rawget(_G, "DUAL_WIELD_HIT_PENALTY")) or 19
  UI.infoParts = {}
  if sd and sd.notes then UI.infoParts[#UI.infoParts + 1] = sd.notes end
  if sd and sd.capNote then UI.infoParts[#UI.infoParts + 1] = sd.capNote end
  -- Only the notes that fit the role: a mage has no use for dual wielding or parry,
  -- a healer for any of it.
  if attack == "spell" then
    UI.infoParts[#UI.infoParts + 1] = string.format("SPELL HIT. The game's own character sheet starts " ..
      "a raid boss at %.1f%% spell miss and takes your hit off that. Your expertise counts toward it " ..
      "too - hit and expertise together fill the %.1f%% - but the sheet leaves expertise out of the " ..
      "spell hit it shows. StatCap adds it in, so the bar can read higher than the sheet.",
      base("BaseMissChanceSpell", 3), base("BaseMissChanceSpell", 3))
  elseif attack then
    UI.infoParts[#UI.infoParts + 1] = string.format("HIT. The game's own character sheet starts a raid " ..
      "boss at %.1f%% miss and takes your hit off that. Dual wielding adds %d%% to white swings only - " ..
      "special attacks use the %.1f%%, and that is the number the bar shows.",
      base("BaseMissChancePhysical", 3), dw, base("BaseMissChancePhysical", 3))
    UI.infoParts[#UI.infoParts + 1] = string.format("EXPERTISE. Expertise takes away a raid boss's " ..
      "%.1f%% dodge first, and only then its %.1f%% parry. A boss cannot parry what hits it from behind, " ..
      "so a damage dealer stops at %.1f%%; a tank faces it and needs %.1f%%.",
      base("BaseEnemyDodgeChance", 3), base("BaseEnemyParryChance", 3), base("BaseEnemyDodgeChance", 3),
      base("BaseEnemyDodgeChance", 3) + base("BaseEnemyParryChance", 3))
  end
  if attack then
    UI.infoParts[#UI.infoParts + 1] = "REFORGE. A reforger moves part of one secondary stat on an item " ..
      "into another the item does not already have. Take it from the lowest stat on your list, and put it " ..
      "into hit or expertise until they are capped."
  end
  if sd and sd.source then UI.infoParts[#UI.infoParts + 1] = sd.source end
  if UI.notesPopup and UI.notesPopup:IsShown() then RefreshNotes(specName) end

  -- Layout: NOW, then the caps you can act on, then the list
  local y = -34
  PlaceRow(UI.info, y); y = y - math.max(UI.info:GetStringHeight() + 4, 18)
  PlaceRow(UI.row1, y); y = y - 24
  PlaceRow(UI.nowLine, y); y = y - (UI.nowLine:GetStringHeight() + 8)
  if #rows > 0 then
    PlaceRow(UI.capHeader, y); y = y - math.max(UI.capHeader:GetStringHeight() + 5, 18)
    for i = 1, #rows do PlaceRow(UI.bars[i], y); y = y - 34 end
    y = y - 2
  end
  PlaceRow(UI.prioHeader, y); y = y - math.max(UI.prioHeader:GetStringHeight() + 4, 16)
  for i = 1, PRIO_MAX do
    if UI.prio[i]:IsShown() then PlaceRow(UI.prio[i], y); y = y - 15 end
  end
  if UI.OwnResetRow then y = UI.OwnResetRow(y) end
  if UI.BagUpgrades then y = UI.BagUpgrades(y) end
  UI.frame:SetHeight(math.max(-y + PAD, 300))
  ns.FitScale()
end

------------------------------------------------------------------------
-- ERA path (Classic Era 1.15.x - Season of Discovery and Hardcore realms run on the
-- same client). No specializations: the spec is the talent tree with the most
-- points, as on TBC. Era's own character sheet shows no hit at all (Blizzard_
-- CharacterFrame/Vanilla/PaperDollFrame.lua, build 1.15.9.69722), so hit is the
-- game's hit modifier and the cap is worked out from your weapon skill with the
-- attack table Classic players measured (github.com/magey/classic-warrior/wiki/
-- Attack-table; Wowhead's pages agree: 9% at 300 skill, 6% at 305):
--   gap = target defense - weapon skill               (a raid boss has 315)
--   gap > 10:  miss 5% + gap * 0.2%, and the first (gap - 10) * 0.2% of hit is ignored
--   gap <= 10: miss 5% + gap * 0.1%
-- Spells: a target of your level resists 4%, one three levels up 17%, and 99% is the
-- most that can land - so 3% and 16% of spell hit (Wowhead's spell hit table).
-- All fields on UI/ns: this file sits at Lua's 200-local limit for one chunk.
------------------------------------------------------------------------
UI.ERA_SPELL_MISS = { [0] = 4, [1] = 5, [2] = 6, [3] = 17 }

-- Talent hit that only counts for one school, which the game's spell hit number leaves
-- out. The game's data says why: these four are "Modifies Hit Chance (16)" effects on
-- certain spells, while the hit number adds up "Mod ... Hit Chance %" auras only -
-- Surefooted, which is one, measured inside it (Wowhead Classic spell pages 11222,
-- 29438, 18174, 15260 vs 19290; CharacterStatsClassic adds three of them by hand too).
-- Found by tier and column, never by index: this client's index order within a tree
-- is not the tree's layout (Improved Corruption, tier 1 column 3, reads as index 3).
-- Positions from LibClassicInspector's Era tables, which match the client's own tier
-- and column for every talent the dumps showed. maxRank is the identity check.
-- { tab, tier, column, maxRank, % per rank, schools, only for spec }
UI.ERA_SCHOOL_HIT = {
  MAGE    = { { 1, 1, 2, 5, 2, { [7] = true } },                              -- Arcane Focus
              { 3, 1, 3, 3, 2, { [3] = true, [5] = true } } },                -- Elemental Precision
  WARLOCK = { { 1, 1, 2, 5, 2, { [6] = true }, "Affliction" } },              -- Suppression
  PRIEST  = { { 3, 2, 3, 5, 2, { [6] = true } } },                            -- Shadow Focus
}

-- Class, spec and spec data. AUTO reads the points in the talent trees (the fifth
-- return of GetTalentTabInfo on this client, read off the probe 24 Sep 2026) and how
-- you fight (ns.TreePick). MANUAL browses like everywhere else.
ns.EraPick = function()
  local E = D and D.era
  local _, class = UnitClass("player")
  local cd = E and E.classes[class or ""]
  local detected
  if cd and type(GetTalentTabInfo) == "function" then
    local points, group = { 0, 0, 0 }, ns.TalentGroup()
    for i = 1, 3 do
      local ok, _, _, _, _, pts = pcall(GetTalentTabInfo, i, false, false, group)
      points[i] = ok and tonumber(pts) or 0
    end
    detected = ns.TreePick(class, points, cd.tabSpec)
  end
  local pc, ps = class, detected
  local db = StatCapDB
  if db and db.manual and E then
    if E.classes[db.manualClass or ""] then pc = db.manualClass end
    local pcd = E.classes[pc or ""]
    ps = (pcd and pcd.specs[db.manualSpec or ""] and db.manualSpec) or (pcd and pcd.specOrder[1])
  end
  local pcd = E and E.classes[pc or ""]
  return pc, ps, pcd and pcd.specs[ps or ""], detected
end

UI.RefreshEra = function()
  if not UI.frame then return end
  local class, specName, sd = ns.EraPick()
  if ns.OwnOrder then sd = ns.OwnOrder(sd, class, specName) end
  curCtx.role = nil
  curCtx.weights = {}
  curCtx.retailSd = false
  wipe(bagCache)
  UI.gemBtn:Hide(); UI.enchBtn:Hide(); UI.ctxBtn:Hide(); UI.row2:Hide()
  UI.radar:Hide()
  UI.compareHeader:Hide(); UI.compareLine:Hide()

  -- Season of Discovery runs on this client, but its runes rewrite what each spec
  -- wants: the caps still hold there, the Era stat lists do not.
  local sodId = (Enum and Enum.SeasonID and Enum.SeasonID.SeasonOfDiscovery) or 2
  local sod = C_Seasons ~= nil and safe(C_Seasons.GetActiveSeason) == sodId

  -- The item verdicts (tooltip line, bag badges) run on Forever's engine, which judges with
  -- this list. Only your own class's list, as on Forever: MANUAL browsing another class
  -- changes the panel, never what your bags say. None on Season of Discovery, where the
  -- panel shows no list either.
  local _, ownClass = UnitClass("player")
  ns.fvSd = (not sod and class == ownClass) and sd or nil

  local level = UnitLevel("player") or 1
  local cc = (RAID_CLASS_COLORS and class and RAID_CLASS_COLORS[class]) or { r = 1, g = 1, b = 1 }
  local hex = string.format("%02x%02x%02x", cc.r * 255, cc.g * 255, cc.b * 255)
  UI.info:SetText(string.format("Lv %d  |cff%s%s|r  \226\128\162  %s%s",
    level, hex, class or "?", specName or "no talents yet", sod and "  \226\128\162  Season of Discovery" or ""))

  -- Class / spec row: AUTO follows the character, MANUAL browses.
  local manual = StatCapDB.manual
  UI.row1:Show()
  UI.classBtn:SetLabel(class or "?")
  UI.specBtn:SetLabel(specName or "?")
  UI.autoBtn:SetLabel(manual and "|cffffff00MANUAL|r" or "|cff40ff40AUTO|r")
  UI.classBtn:SetAlpha(manual and 1 or 0.45)
  UI.specBtn:SetAlpha(manual and 1 or 0.45)
  UI.specBtn:SetPoint("LEFT", UI.classBtn, "RIGHT", 4, 0)
  UI.autoBtn:ClearAllPoints()
  UI.autoBtn:SetPoint("RIGHT", UI.autoBtn:GetParent(), "RIGHT", 0, 0)
  local rowW = UI.autoBtn:GetParent():GetWidth() or 0
  local maxSpec = rowW - UI.classBtn:GetWidth() - UI.autoBtn:GetWidth() - 12
  if maxSpec > 40 and UI.specBtn:GetWidth() > maxSpec then
    UI.specBtn:SetWidth(maxSpec)
    UI.specBtn.text:SetWidth(maxSpec - 12)
  end

  -- Against whom: a target of your own level while leveling, a raid boss from five
  -- levels below the cap, because that is the number gear is then chosen by.
  local maxLevel = safe(GetMaxPlayerLevel) or 60
  local vsBoss = level >= maxLevel - 5
  local targetLevel = vsBoss and (maxLevel + 3) or level
  -- Before the first talent point there is no spec yet; the class still decides what
  -- it hits with, so the weapon skill and hit bars are there from level 1.
  local attack
  if sd then attack = sd.attack
  else attack = ({ MAGE = "spell", PRIEST = "spell", WARLOCK = "spell", HUNTER = "ranged" })[class or ""] or "melee" end
  local school = sd and sd.school
  local tank = sd and sd.role == "TANK"
  local function hitCap(skill, vsLevel)
    local gap = math.max(0, (vsLevel or targetLevel) * 5 - skill)
    if gap > 10 then return 5 + gap * 0.2 + (gap - 10) * 0.2 end
    return 5 + gap * 0.1
  end

  -- Weapon skill in your hands: base, plus what racials and items add
  local mhBase, mhMod, ohBase, ohMod = safe(UnitAttackBothHands, "player")
  local rBase, rMod = safe(UnitRangedAttack, "player")
  local mhSkill = num(mhBase) + num(mhMod)
  local rSkill = num(rBase) + num(rMod)
  -- Against a raid boss before the level cap, the cap is worked out with the skill the weapon
  -- has at the cap: five a level, plus what racials and items add. Today's skill would put a
  -- level-55 character at 19%, and no gear is chosen by that number.
  local early = vsBoss and level < maxLevel
  local function capSkill(skill, mod) return early and (maxLevel * 5 + num(mod)) or skill end

  local hitRows = {}
  local talentHit = 0
  if attack == "spell" then
    local spellHit = desecret(safe(GetSpellHitModifier))
    for _, t in ipairs(UI.ERA_SCHOOL_HIT[class or ""] or {}) do
      if school and t[6][school] and (not t[7] or t[7] == specName) then
        for i = 1, tonumber((safe(GetNumTalents, t[1]))) or 0 do
          local ok, _, _, tier, column, rank, maxRank = pcall(GetTalentInfo, t[1], i, false, false, ns.TalentGroup())
          if ok and tier == t[2] and column == t[3] then
            if maxRank == t[4] and rank and rank > 0 then talentHit = talentHit + rank * t[5] end
            break
          end
        end
      end
    end
    local d = math.min(3, math.max(0, targetLevel - level))
    if spellHit then
      hitRows[1] = { label = "Spell hit", cur = spellHit + talentHit, cap = UI.ERA_SPELL_MISS[d] - 1 }
    end
  elseif attack == "ranged" then
    -- The hit modifier carries gear AND talent hit: a level-52 hunter with Surefooted 3/3
    -- and 1% on the legs read 4 (24 Sep 2026). This client has no GetRangedHitModifier.
    local h = desecret(safe(rawget(_G, "GetRangedHitModifier") or GetHitModifier))
    -- Biznicks 247x128 Accurascope: +3% ranged hit the modifier does not include
    -- (enchant 2523; CharacterStatsClassic adds it the same way)
    local link = GetInventoryItemLink("player", 18)
    if h and link and tonumber(link:match("item:%d+:(%d*)") or "") == 2523 then h = h + 3 end
    local sk = capSkill(rSkill, rMod)
    if h then hitRows[1] = { label = "Ranged hit", cur = h, cap = hitCap(sk), skill = sk } end
  elseif attack == "melee" then
    local h = desecret(safe(GetHitModifier))
    local sk = capSkill(mhSkill, mhMod)
    if h then hitRows[1] = { label = "Hit", cur = h, cap = hitCap(sk), skill = sk } end
  end
  -- the verdicts value hit against the cap this bar shows (ns.fvHeads), for the list they judge by
  ns.fvHead = (ns.fvSd and ns.fvHeads) and ns.fvHeads(hitRows, sd) or nil
  if ns.fvKeepHead then ns.fvHead = ns.fvKeepHead(ns.fvHead, ns.fvSd and sd or nil) end
  local versus = vsBoss and "raid bosses" or ("level " .. level)
  for _, r in ipairs(hitRows) do r.label = r.label .. " vs " .. versus end

  -- Weapon skill bars: only what is in your hands. Melee gets main hand (and off-hand
  -- when it holds a weapon), a hunter the bow or gun, a caster the wand it fires.
  -- Tanks get Defense on top. A weapon racial is already inside the base skill the
  -- game reports (a level-1 human reads 6 in maces: 1 plus the racial 5), so it
  -- raises the maximum too.
  local skillRows = {}
  local _, race = UnitRace("player")
  local racialKinds = RACIAL_WEAPONS[race or ""] or {}
  local function weaponRow(slot, hand, base, mod)
    local link = GetInventoryItemLink("player", slot)
    local kind = link and select(3, GetItemInfoInstant(link))
    if not link and slot ~= 16 then return end
    base = tonumber(base)
    if not base or base <= 0 then return end
    -- The weapon type alone fits the bar ("Main hand - Two-Handed Maces" was cut off in
    -- the client, 24 Sep 2026); the off-hand only says so when it is the same type.
    local name = kind or "Unarmed"
    if hand == "Wand" then name = hand
    elseif hand == "Off hand" and skillRows[1] and skillRows[1].kind == (kind or "unarmed") then name = hand end
    skillRows[#skillRows + 1] = { name = name, kind = kind or "unarmed",
      rank = base, max = level * 5 + (weaponBenefits(link, racialKinds) and 5 or 0),
      bonus = num(tonumber(mod)), weapon = true }
  end
  -- A druid fights in forms, where weapon skill does not apply: no weapon bars there.
  local druid = class == "DRUID"
  if attack == "melee" and not druid then
    weaponRow(16, "Main hand", mhBase, mhMod)
    if IsDualWielding() then weaponRow(17, "Off hand", ohBase, ohMod) end
  elseif attack == "ranged" then
    weaponRow(18, "Ranged", rBase, rMod)
  elseif GetInventoryItemLink("player", 18) and not druid then
    weaponRow(18, "Wand", rBase, rMod)
  end
  if tank then
    local base, mod = safe(UnitDefense, "player")
    base = tonumber(base)
    if base then
      skillRows[#skillRows + 1] = { name = "Defense", rank = base, max = level * 5, bonus = num(tonumber(mod)),
        cap = vsBoss and 440 or nil }
    end
  end
  local CRIT_PER_SKILL = 0.04   -- per point below the maximum (measured on Forever, same ruleset)
  local function critCost(sk)
    if not sk.weapon or sk.rank >= sk.max then return 0 end
    return (sk.max - sk.rank) * CRIT_PER_SKILL
  end
  local function costText(cost) return string.format(cost < 1 and "%.2f%%" or "%.1f%%", cost) end

  if not UI.fvHitHeader then
    local h = UI.frame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    h:SetJustifyH("LEFT"); h:SetWordWrap(false)
    UI.fvHitHeader = h
  end
  UI.fvHitHeader:SetText(attack == "spell" and "|cffffd100SPELL HIT|r  |cff888888(the most that can land)|r"
    or "|cffffd100HIT|r  |cff888888(what it takes to never miss)|r")
  if #hitRows > 0 then UI.fvHitHeader:Show() else UI.fvHitHeader:Hide() end
  UI.capHeader:SetText("|cffffd100" .. (tank and "WEAPON SKILL & DEFENSE" or "WEAPON SKILL") ..
    "|r  |cff888888(skill / max)|r")
  if #skillRows > 0 then UI.capHeader:Show() else UI.capHeader:Hide() end

  for i = 1, BAR_MAX do
    local b = UI.bars[i]
    local h, sk = hitRows[i], skillRows[i - #hitRows]
    b.bar.markFrac = nil
    b.bar.mark:Hide()
    if h then
      local done = h.cur >= h.cap - 0.005
      b.label:SetText(h.label)
      b.bar:SetValue(math.min(1, h.cur / h.cap))
      if done then b.bar:SetStatusBarColor(0.2, 0.7, 0.2) else b.bar:SetStatusBarColor(0.3, 0.55, 0.9) end
      b.val:SetText(fmt(h.cur) .. "% / " .. fmt(h.cap) .. "%" .. (done and "  |cff40ff40capped|r" or ""))
      b:Show()
    elseif sk then
      local total = sk.rank + sk.bonus
      local goal = sk.cap or sk.max
      local shown = sk.cap and total or sk.rank
      b.label:SetText(sk.name .. (sk.cap and " vs raid bosses" or ""))
      b.bar:SetValue(math.min(1, shown / goal))
      if shown >= goal then b.bar:SetStatusBarColor(0.2, 0.7, 0.2)
      else b.bar:SetStatusBarColor(0.85, 0.65, 0.1) end
      local txt = string.format("%d / %d", shown, goal)
      if not sk.cap and sk.bonus > 0 then txt = txt .. string.format("  |cff40ff40(+%d)|r", sk.bonus) end
      local cost = critCost(sk)
      if cost > 0 then txt = txt .. "  |cffff9040-" .. costText(cost) .. " crit|r" end
      b.val:SetText(txt)
      b:Show()
    else b:Hide() end
  end

  -- The stat list, each with the character's own number next to it. Not on Season
  -- of Discovery, where the Era guides do not apply.
  local list = (not sod and sd and sd.stats) or {}
  local reads = attack or "spell"
  local function p2(v) v = desecret(v); return v and string.format("%.2f%%", v) or nil end
  local function big(v)
    v = desecret(v)
    if not v then return nil end
    v = math.floor(v + 0.5)
    return (type(BreakUpLargeNumbers) == "function" and BreakUpLargeNumbers(v)) or tostring(v)
  end
  local function unitStat(i) local _, eff = safe(UnitStat, "player", i); return eff end
  local mainHit = hitRows[1]
  local VALUE = {
    Strength  = function() return big(unitStat(1)) end,
    Agility   = function() return big(unitStat(2)) end,
    Stamina   = function() return big(unitStat(3)) end,
    Intellect = function() return big(unitStat(4)) end,
    Spirit    = function() return big(unitStat(5)) end,
    Hit       = function() return mainHit and p2(mainHit.cur) end,
    ["Spell Hit"] = function() return mainHit and p2(mainHit.cur) end,
    Crit      = function() return p2(safe(reads == "ranged" and GetRangedCritChance or GetCritChance)) end,
    ["Spell Crit"] = function() return p2(safe(GetSpellCritChance, school or 2)) end,
    Haste     = function() return p2(safe(GetMeleeHaste)) end,
    ["Spell Damage"]  = function() return big(safe(GetSpellBonusDamage, school or 2)) end,
    ["Healing Power"] = function() return big(safe(GetSpellBonusHealing)) end,
    ["Attack Power"] = function()
      local b, p, n = safe(reads == "ranged" and UnitRangedAttackPower or UnitAttackPower, "player")
      if b == nil then return nil end
      return big(num(desecret(b)) + num(desecret(p)) + num(desecret(n)))
    end,
    ["Weapon Skill"] = function() return mhSkill > 0 and tostring(mhSkill) or nil end,
    Defense = function() local b, m = safe(UnitDefense, "player"); return b and tostring(num(b) + num(m)) end,
    Armor = function() local _, eff = safe(UnitArmor, "player"); return big(eff) end,
    Dodge = function() return p2(safe(GetDodgeChance)) end,
  }
  UI.prioHeader:SetText("|cffffd100PRIORITY|r" .. (sd and sd.leveling and "  |cff888888(leveling guide)|r" or vsBoss and "" or "  |cff888888(for level 60 raiding)|r"))
  for i = 1, PRIO_MAX do
    local t, st = UI.prio[i], list[i]
    if st then
      local v = VALUE[st] and VALUE[st]()
      t:SetText("|cffaaaaaa" .. i .. ".|r  " .. st .. (v and ("  |cffffffff" .. v .. "|r") or ""))
      t:Show()
    else t:SetText(""); t:Hide() end
  end
  if UI.OwnControls then UI.OwnControls(#list > 0 and list or nil, class, specName, sd) end

  -- NOW: the one thing to do. A weapon skill that lags is the one thing a leveling
  -- character can fix on the spot, so it goes first; then hit; then the next stat.
  local IS_HIT = { Hit = true, ["Spell Hit"] = true, ["Weapon Skill"] = true }
  local function nextStat()
    for _, st in ipairs(list) do if not IS_HIT[st] then return st end end
  end
  -- (a caster's wand gets its bar, but never the NOW line)
  local lag
  if attack == "melee" or attack == "ranged" then
    for _, sk in ipairs(skillRows) do if sk.weapon and sk.rank < sk.max then lag = sk; break end end
  end
  local now
  if lag then
    -- it only costs hit while the skill sits below the target's defense
    local hurtsHit = lag.rank + lag.bonus < targetLevel * 5
    now = string.format("Your %s skill is %d of %d - that costs you %s crit%s. " ..
      "It only rises while you fight with that weapon.", lag.kind, lag.rank, lag.max, costText(critCost(lag)),
      hurtsHit and " and raises the hit you need" or "")
  elseif not sd then
    now = level < 10 and "Talents start at level 10 - StatCap reads your spec from where you spend them."
      or "Spend a talent point and StatCap reads your spec from it."
  elseif sd.role == "HEALER" then
    now = "Healers have no hit cap." .. (list[1] and (" " .. list[1] .. " comes first for you.") or "")
  elseif mainHit and mainHit.cur < mainHit.cap - 0.005 and (vsBoss or mainHit.cur > 0) then
    local left = mainHit.cap - mainHit.cur
    if attack == "spell" then
      -- 1% of spells is always resisted, on top of what hit can remove
      now = string.format("%s resists %.1f%% of your spells - %.1f%% more spell hit to go.",
        vsBoss and "A raid boss" or ("A level " .. level .. " target"), left + 1, left)
    else
      now = string.format("You miss %s %.1f%% of the time - %.1f%% more hit to go.",
        vsBoss and "a raid boss" or ("a level " .. level .. " target"), left, left)
    end
    if vsBoss and mainHit.skill and mainHit.skill < targetLevel * 5 - 10 and not druid then
      now = now .. string.format(" %d more weapon skill would lower the cap to %.1f%%.",
        targetLevel * 5 - 10 - mainHit.skill, hitCap(targetLevel * 5 - 10))
    elseif list[1] and not IS_HIT[list[1]] then
      now = now .. " Your guide still ranks " .. list[1] .. " above it."
    end
  elseif mainHit and mainHit.cur >= mainHit.cap - 0.005 then
    local nx = nextStat()
    now = (sd.dw and "Hit is capped for your specials; past it, hit still helps your white swings."
      or "Hit is capped - more does nothing.") .. (nx and (" Your next stat is " .. nx .. ".") or "")
  else
    -- only a stat the guide put first; no list (Season of Discovery), no stat named
    local nx = nextStat()
    now = (nx and string.format("While leveling, %s carries you.", nx) or "Nothing to fix right now.") ..
      string.format(" The hit bar switches to raid bosses at level %d.", maxLevel - 5)
  end
  UI.nowLine:SetText("|cffffd100NOW:|r |cffffffff" .. now .. "|r")
  UI.nowLine:Show()

  -- Notes behind the "i" icon, only the ones that fit the role
  UI.infoParts = {}
  if sod then
    UI.infoParts[#UI.infoParts + 1] = "SEASON OF DISCOVERY. Runes change what each spec wants, so the " ..
      "Classic Era stat lists are switched off here. Hit caps and weapon skill work the same, and stay on."
  elseif sd and sd.notes then
    UI.infoParts[#UI.infoParts + 1] = sd.notes
  end
  if attack == "melee" or attack == "ranged" then
    local skill = mainHit and mainHit.skill or 300
    UI.infoParts[#UI.infoParts + 1] = string.format("HIT. A raid boss has 315 defense. At 300 weapon skill " ..
      "you miss it 8%% of the time, and because the gap is over 10 points the game also ignores your first " ..
      "1%% of hit - so you need 9%%. At 305 the gap is 10, and 6%% does it. %s your skill " ..
      "of %d puts the cap at %.1f%%.%s",
      early and ("At level " .. maxLevel) or "Against raid bosses", skill, hitCap(skill, maxLevel + 3),
      sd and sd.dw and " Dual wielding adds 19% to white swings only; specials use the cap above." or "")
    if not druid then
      UI.infoParts[#UI.infoParts + 1] = "WEAPON SKILL. The maximum is five per level. Every point below it " ..
        "costs about 0.04% crit and raises the hit you need; extra skill from racials and items lowers it."
    end
  elseif attack == "spell" then
    UI.infoParts[#UI.infoParts + 1] = "SPELL HIT. A raid boss resists 17% of your spells, and 1% always gets " ..
      "resisted - so 16% spell hit is the cap (3% against a target of your level)." ..
      (talentHit > 0 and string.format(" The game's spell hit number leaves out talents that only work for " ..
        "one school; StatCap adds your %d%% from them.", talentHit) or "")
  end
  if tank then
    UI.infoParts[#UI.infoParts + 1] = "DEFENSE. 440 defense stops raid bosses from landing critical strikes on you."
  end
  if not sod and sd and sd.source then UI.infoParts[#UI.infoParts + 1] = sd.source end
  if UI.notesPopup and UI.notesPopup:IsShown() then RefreshNotes(specName) end

  -- Layout: NOW, then what you can act on (hit, weapon skill), then the list
  local y = -34
  PlaceRow(UI.info, y); y = y - math.max(UI.info:GetStringHeight() + 4, 18)
  PlaceRow(UI.row1, y); y = y - 24
  PlaceRow(UI.nowLine, y); y = y - (UI.nowLine:GetStringHeight() + 8)
  if #hitRows > 0 then
    PlaceRow(UI.fvHitHeader, y); y = y - math.max(UI.fvHitHeader:GetStringHeight() + 5, 18)
    for i = 1, #hitRows do PlaceRow(UI.bars[i], y); y = y - 34 end
    y = y - 2
  end
  if #skillRows > 0 then
    PlaceRow(UI.capHeader, y); y = y - math.max(UI.capHeader:GetStringHeight() + 5, 18)
    for i = #hitRows + 1, BAR_MAX do
      if UI.bars[i]:IsShown() then PlaceRow(UI.bars[i], y); y = y - 34 end
    end
    y = y - 2
  end
  if #list > 0 then
    PlaceRow(UI.prioHeader, y); y = y - math.max(UI.prioHeader:GetStringHeight() + 4, 16)
    UI.prioHeader:Show()
    for i = 1, PRIO_MAX do
      if UI.prio[i]:IsShown() then PlaceRow(UI.prio[i], y); y = y - 15 end
    end
    if UI.OwnResetRow then y = UI.OwnResetRow(y) end
  else
    UI.prioHeader:Hide()
    if UI.ownReset then UI.ownReset:Hide() end   -- no list, no way back to show
  end
  if UI.BagUpgrades then y = UI.BagUpgrades(y) end
  UI.frame:SetHeight(math.max(-y + PAD, 300))
  ns.FitScale()
end

------------------------------------------------------------------------
-- Refresh: fill everything in
------------------------------------------------------------------------
function Refresh()
  if not UI.frame then return end
  if FOREVER then return RefreshForever() end
  if MISTS then return UI.RefreshMists() end
  if ns.ERA then return UI.RefreshEra() end
  if RETAIL then return RefreshRetail() end
  local class, spec, context = Resolve()
  local cd = D.classes[class]
  local sd = cd.specs[spec]
  local s = ReadStats()
  curCtx.role = sd.role
  curCtx.weights = sd.weights or D.WEIGHTS[sd.role] or {}
  ns.whySpec = tostring(class) .. "/" .. tostring(spec)
  curCtx.strikes = ns.TBC_STRIKES[ns.whySpec]
  curCtx.daggers = ns.FV_DAGGER_SPECS[tostring(class) .. "/" .. tostring(spec)]
  curCtx.context = context
  curCtx.charTotal = nil   -- gear changed or context flipped: total is stale
  wipe(bagCache)

  local level = UnitLevel("player") or 1
  local cc = (RAID_CLASS_COLORS and RAID_CLASS_COLORS[class]) or { r = 1, g = 1, b = 1 }
  local hex = string.format("%02x%02x%02x", cc.r * 255, cc.g * 255, cc.b * 255)
  local ctxLabel = ({ leveling = "Leveling", preraid = "Pre-raid", endgame = "Endgame" })[context] or "Leveling"
  UI.info:SetText(string.format("Lv %d  |cff%s%s|r  \226\128\162  %s  (%s)",
    level, hex, class, spec, ctxLabel))

  local manual = StatCapDB.manual
  UI.classBtn:SetLabel(class)
  UI.specBtn:SetLabel(spec)
  UI.autoBtn:SetLabel(manual and "|cffffff00MANUAL|r" or "|cff40ff40AUTO|r")
  UI.classBtn:SetAlpha(manual and 1 or 0.45)
  UI.specBtn:SetAlpha(manual and 1 or 0.45)
  UI.specBtn:SetPoint("LEFT", UI.classBtn, "RIGHT", 4, 0)
  -- Keep the row inside the frame: AUTO pins to the right edge, and the Spec
  -- button shrinks (text truncates) if a long spec name would overflow.
  UI.autoBtn:ClearAllPoints()
  UI.autoBtn:SetPoint("RIGHT", UI.autoBtn:GetParent(), "RIGHT", 0, 0)
  local rowW = UI.autoBtn:GetParent():GetWidth() or 0
  local maxSpec = rowW - UI.classBtn:GetWidth() - UI.autoBtn:GetWidth() - 12
  if maxSpec > 40 and UI.specBtn:GetWidth() > maxSpec then
    UI.specBtn:SetWidth(maxSpec)
    UI.specBtn.text:SetWidth(maxSpec - 12)
  end

  -- Classic keeps row 2: here the context button really does cycle
  -- leveling / pre-raid / endgame, and gems + enchants have their own popups.
  UI.row2:Show()
  UI.ctxBtn:Show()
  UI.ctxBtn:SetLabel("Context: " .. ctxLabel)

  -- Just "PRIORITY": the context already stands in the title line AND on the
  -- Context button - a third repeat was noise, not information.
  UI.prioHeader:SetText("|cffffd100PRIORITY|r")

  -- Build the live (cap-aware) display list + the NOW trade advice
  local base = resolveList(sd, context)
  local display = buildDisplay(context, sd.role, base, s)
  local nowText = nowAdvice(context, sd.role, base, s)

  for i = 1, PRIO_MAX do
    local t, e = UI.prio[i], display[i]
    if e then
      if e.done then
        t:SetText("|cff666666" .. i .. ". " .. e.text .. "  (capped)|r")
      else
        t:SetText("|cffaaaaaa" .. i .. ".|r  " .. e.text)
      end
      t:Show()
    else t:SetText(""); t:Hide() end
  end

  if nowText then
    UI.nowLine:SetText("|cffffd100NOW:|r |cffffffff" .. nowText .. "|r")
    UI.nowLine:Show()
  else UI.nowLine:Hide() end

  -- Spec note gathered for the info tooltip (combined with the caps note below)
  local noteText = (context ~= "leveling") and sd.notes or nil

  -- Gems live in the popup; keep it updated (belowHit swaps the yellow socket)
  local belowHit = false
  if sd.role == "caster" then belowHit = s.spellHitTotal < D.CAP.spellHitPct
  elseif sd.role == "ranged" then belowHit = s.rangedHitTotal < s.capRangedHit
  elseif sd.role == "melee" or sd.role == "meleeDW" then belowHit = s.meleeHitTotal < s.capMeleeHit end
  RefreshGems(sd.role, belowHit, spec, context ~= "endgame")
  RefreshEnchants(sd.role, spec)

  -- Caps exist at all levels, but you never reach them while leveling -> hide the section
  -- there (keep the info in the notes popup) and show the live bars only at 70.
  local showBars = (context ~= "leveling")
  local bars = showBars and CapBarsFor(sd.role, s) or {}
  if showBars then
    UI.capHeader:SetText("|cffffd100CAPS|r  |cff888888(live, vs boss +3)|r")
    UI.capHeader:Show()
  else
    UI.capHeader:Hide()
  end
  local capNote
  if not showBars then
    capNote = "Caps (hit 9% / expertise 26) are reached at 70 with gear - not a leveling concern."
  elseif #bars == 0 then
    if sd.role == "healer" then capNote = "No hard cap - balance throughput vs mana."
    elseif sd.role == "tankDruid" then capNote = "Bear: uncrittable via agility/resilience, not defense."
    else capNote = "" end
  else
    capNote = "Hit includes your talents AND Draenei aura (auto-detected from buffs). Debuffs on the boss (Misery / Totem of Wrath) lower the need further."
  end

  -- All notes gathered behind the info icon / Notes popup
  UI.infoParts = {}
  if noteText and noteText ~= "" then UI.infoParts[#UI.infoParts + 1] = noteText end
  if capNote and capNote ~= "" then UI.infoParts[#UI.infoParts + 1] = capNote end
  RefreshNotes(spec)

  for i = 1, BAR_MAX do
    local b, data = UI.bars[i], bars[i]
    if data then
      b.label:SetText(data.label)
      local col = data.done and { 0.25, 0.8, 0.25 } or { 0.85, 0.65, 0.1 }
      b.bar:SetStatusBarColor(col[1], col[2], col[3])
      b.bar:SetValue(data.frac)
      local curStr = (data.unit == "%") and (fmt(data.cur) .. "%") or tostring(math.floor(data.cur + 0.5))
      local tgtStr = (data.unit == "%") and (data.target .. "%") or tostring(data.target)
      local nt = data.done and ("|cff40ff40" .. data.needText .. "|r") or ("|cffffd100" .. data.needText .. "|r")
      b.val:SetText(curStr .. " / " .. tgtStr .. "  " .. nt)
      b:Show()
    else b:Hide() end
  end

  -- Hovered-item compare footer
  local hlabel, hhex
  if UI.hover then hlabel, hhex = verdictOf(UI.hover) end
  if hlabel then
    UI.compareHeader:SetText("|cffffd100HOVERED ITEM|r")
    UI.compareLine:SetText("|cff88aaff" .. UI.hover.name .. "|r  |cff" .. hhex .. hlabel .. "|r")
    UI.compareHeader:Show(); UI.compareLine:Show()
  else
    UI.compareHeader:Hide(); UI.compareLine:Hide()
  end

  -- Layout
  local y = -34
  PlaceRow(UI.info, y); y = y - math.max(UI.info:GetStringHeight() + 4, 18)
  PlaceRow(UI.row1, y); y = y - 24
  if UI.row2:IsShown() then PlaceRow(UI.row2, y); y = y - 26 end
  if UI.nowLine:IsShown() then
    PlaceRow(UI.nowLine, y); y = y - (UI.nowLine:GetStringHeight() + 8)
  end
  PlaceRow(UI.prioHeader, y); y = y - math.max(UI.prioHeader:GetStringHeight() + 4, 16)
  for i = 1, PRIO_MAX do
    if display[i] then PlaceRow(UI.prio[i], y); y = y - 15 end
  end
  if UI.OwnResetRow then y = UI.OwnResetRow(y) end
  if UI.capHeader:IsShown() then
    y = y - 6
    PlaceRow(UI.capHeader, y); y = y - math.max(UI.capHeader:GetStringHeight() + 5, 18)
  end
  for i = 1, BAR_MAX do
    if bars[i] then PlaceRow(UI.bars[i], y); y = y - 34 end
  end
  if UI.compareLine:IsShown() then
    y = y - 8
    PlaceRow(UI.compareHeader, y); y = y - math.max(UI.compareHeader:GetStringHeight() + 4, 15)
    PlaceRow(UI.compareLine, y); y = y - (UI.compareLine:GetStringHeight() + 4)
  end

  -- Fixed floor = the tallest layout (rogue: 6 priorities + 3 cap bars), so the
  -- window keeps ONE size no matter which class/spec/context you toggle to.
  if UI.BagUpgrades then y = UI.BagUpgrades(y) end
  UI.frame:SetHeight(math.max(-y + PAD, 430))
  ns.FitScale()
end

------------------------------------------------------------------------
-- Mode / cycle actions
------------------------------------------------------------------------
local function indexOf(t, v) for i, x in ipairs(t) do if x == v then return i end end return 1 end

-- The two flavors browse different rosters: retail has 13 classes and 39 specs,
-- classic the 9 TBC ones. Everything below works off whichever pair applies.
local function browseTables()
  if FOREVER then return D.era.classOrder, D.era.classes end
  if RETAIL or MISTS then local r = ns.SpecData(); return r.classOrder, r.classes end
  if ns.ERA then return D.era.classOrder, D.era.classes end
  return D.classOrder, D.classes
end

local function currentPick()
  if FOREVER then local c, s = ns.ForeverPick(); return c, s end
  if RETAIL or MISTS then local c, s = RetailDetect(); return c, s end
  if ns.ERA then local c, s = ns.EraPick(); return c, s end
  local c, s = Resolve(); return c, s
end

UI.cycleClass = function(dir)
  if not StatCapDB.manual then return end
  dir = dir or 1
  local order, classes = browseTables()
  local class = StatCapDB.manualClass or DetectClass()
  if not classes[class] then class = order[1] end
  local n = #order
  local i = indexOf(order, class)
  local nextClass = order[((i - 1 + dir) % n) + 1]
  StatCapDB.manualClass = nextClass
  StatCapDB.manualSpec = classes[nextClass].specOrder[1]
  Refresh()
end

UI.cycleSpec = function(dir)
  if not StatCapDB.manual then return end
  dir = dir or 1
  local order, classes = browseTables()
  local class = StatCapDB.manualClass or DetectClass()
  if not classes[class] then class = order[1] end
  local cd = classes[class]
  local _, curSpec = currentPick()
  local so = cd.specOrder
  local n = #so
  local i = indexOf(so, curSpec)
  StatCapDB.manualClass = class
  StatCapDB.manualSpec = so[((i - 1 + dir) % n) + 1]
  Refresh()
end

UI.toggleMode = function()
  local db = StatCapDB
  if db.manual then
    db.manual = false
  else
    -- Seed manual mode with whatever is already on screen, so the first click
    -- only changes the mode - you start browsing from where you actually are.
    local class, spec = currentPick()
    db.manual = true
    db.manualClass = class
    db.manualSpec = spec
  end
  Refresh()
end

UI.cycleContext = function(dir)
  if RETAIL or MISTS or ns.ERA then return end   -- no leveling/preraid/endgame tiers there (yet)
  dir = dir or 1
  local order = { "leveling", "preraid", "endgame" }
  local _, _, cur = Resolve()
  local n = #order
  local i = indexOf(order, cur)
  StatCapDB.contextMode = order[((i - 1 + dir) % n) + 1]
  Refresh()
end

-- Close the main window and every StatCap popup (gems / enchants)
UI.hideAll = function()
  if UI.frame then UI.frame:Hide() end
  if UI.gemPopup then UI.gemPopup:Hide() end
  if UI.enchPopup then UI.enchPopup:Hide() end
  if UI.notesPopup then UI.notesPopup:Hide() end
  StatCapDB.shown = false
end

------------------------------------------------------------------------
-- Debounce refresh
------------------------------------------------------------------------
local pending
local function ScheduleRefresh()
  if pending then return end
  pending = true
  if C_Timer and C_Timer.After then
    C_Timer.After(0.15, function() pending = false; ns.Guard("panel", Refresh) end)
  else pending = false; ns.Guard("panel", Refresh) end
end
ns.ScheduleRefresh = ScheduleRefresh

------------------------------------------------------------------------
-- Minimap button (toggle the window without typing /stc)
------------------------------------------------------------------------
-- Every badge in the addon is registered here so a surface can be switched off
-- and the ones already drawn disappear with it, instead of lingering until the
-- window happens to redraw.
local badgeHolders = {}
local function BadgeSurfaceOn(surface)
  local b = StatCapDB and StatCapDB.badges
  return not (surface and b and b[surface] == false)
end
-- Both switches must work in BOTH directions at once, without waiting for the
-- window to redraw - a bag that is already open and idle would otherwise make
-- the switch look one-way.
--
-- Rather than each switch remembering what it hid, a badge remembers the ITEM
-- it was drawn for, and the switches just ask the question again. That is what
-- keeps the master switch and the per-surface ones from treading on each other:
-- turn everything off, turn one surface off, turn everything back on, and that
-- one surface correctly stays hidden.
local function HideBadge(holder)
  if not holder then return end
  holder.scLink = nil
  holder:Hide()
end

-- Assigned further down, where the badge visuals live. Declared here because
-- every settings switch above needs to redraw badges that are already up.
local ApplyGlowBadge

-- Re-decides every badge that is currently on screen. Each one remembers the
-- item it was drawn for, so this can simply ask the question again - which
-- makes EVERY setting take effect at once: the master switch, the per-surface
-- ones, the threshold, the armour filter, the badge size and the pulse. The
-- alternative was a special case per setting, and the ones without a special
-- case are exactly the ones that look broken.
local function RefreshBadges()
  UI.hoverLink = nil         -- a setting changed (every badge switch ends here)
  local master = not StatCapDB or StatCapDB.bagBadge
  for _, h in ipairs(badgeHolders) do
    local pct = (master and h.scLink and BadgeSurfaceOn(h.scSurface))
      and bagUpgradePct(h.scLink) or nil
    if pct and ApplyGlowBadge then
      ApplyGlowBadge(h, pct)
      h:Show()
    else
      h:Hide()
    end
  end
end

-- Everything below is APPEARANCE. The weights and the caps are deliberately not
-- in here: knowing where TBC's caps sit, and scoring a capped stat at nearly
-- nothing without being told to, is the whole point of the addon. Pawn already
-- exists for people who want to tune weights, and a StatCap whose numbers you
-- can break is just a worse Pawn.
-- The first value of each choice is what the menu saves. The four choices are shown on
-- the whole-character scale (ns.FV.floors), so a choice saved before 1.3.0 keeps its place.
local UPGRADE_FLOORS = {
  { 1,  "anything (" .. ns.FV.floors[1] .. "%)" },
  { 5,  ns.FV.floors[5] .. "%" },
  { 10, ns.FV.floors[10] .. "%" },
  { 25, "big upgrades only (" .. ns.FV.floors[25] .. "%)" },
}
local BADGE_SIZES = { 14, 18, 22, 26 }
local ICON_SIZES = { 12, 14, 18, 22 }

-- Which surfaces the upgrade badge may draw on, in the order they appear in the
-- menu. Everything is on until switched off, so a new surface never arrives
-- silently disabled for someone who has settings saved from an older version.
local BADGE_SURFACES = {
  { "bags",    "Bags" },
  { "quest",   "Quest rewards" },
  { "vendor",  "Vendor" },
  { "loot",    "Loot" },
  { "roll",    "Loot rolls" },
  { "craft",   "Crafting" },
  { "bank",    "Bank" },
  { "mail",    "Mail" },
  { "auction", "Auction house" },
  { "trade",   "Trade" },
  { "atlas",   "AtlasLoot" },
}
-- The Great Vault exists on retail only; elsewhere the menu does not offer a
-- switch for a window that cannot open.
if RETAIL then table.insert(BADGE_SURFACES, 6, { "vault", "Great Vault" }) end

-- Right-click settings menu -- tries the modern Menu API, falls back to EasyMenu
local settingsMenuFrame
local function ShowSettingsMenu(anchor)
  local db = StatCapDB
  db.badges = db.badges or {}
  local function toggleSurface(key)
    -- Spelled out rather than an and/or one-liner: the value being flipped is
    -- false-or-nil, and that idiom cannot express it - "(x == false) or nil"
    -- evaluates to nil in both directions, so the switch never actually
    -- switched off. Absent still means on, so turning it back on removes the key.
    if db.badges[key] == false then db.badges[key] = nil else db.badges[key] = false end
    RefreshBadges()
    wipe(bagCache)
  end
  local function applyScale(s) ns.SetScale(s) end
  local scaleMenu = {}                                   -- the old menu's list, for a client without the new one
  for i, s in ipairs(ns.SCALES) do
    scaleMenu[i] = { text = math.floor(s * 100 + 0.5) .. "%", checked = function() return (db.scale or 1) == s end,
      func = function() applyScale(s) end }
  end
  local function resetPos()
    db.point, db.x, db.y = "CENTER", 0, 0
    if UI.frame then UI.frame:ClearAllPoints(); UI.frame:SetPoint("CENTER") end
  end
  local function hideMinimap()
    if not db.minimap.hide then StatCap_ToggleMinimap() end
  end

  -- 1) modern Menu API (Anniversary / retail-based client)
  if MenuUtil and MenuUtil.CreateContextMenu then
    local ok = pcall(MenuUtil.CreateContextMenu, anchor or UIParent, function(_, root)
      root:CreateTitle("StatCap")
      root:CreateCheckbox("Tooltip verdict line", function() return db.tooltip end,
        function() db.tooltip = not db.tooltip end)
      root:CreateCheckbox("Gem hint on empty sockets", function() return db.gemHints ~= false end,
        function() if db.gemHints == false then db.gemHints = nil else db.gemHints = false end end)
      root:CreateCheckbox("Upgrade badges", function() return db.bagBadge end,
        function() db.bagBadge = not db.bagBadge; RefreshBadges(); wipe(bagCache) end)
      local where = root:CreateButton("Show badges in")
      for _, sf in ipairs(BADGE_SURFACES) do
        where:CreateCheckbox(sf[2], function() return db.badges[sf[1]] ~= false end,
          function() toggleSurface(sf[1]) end)
      end
      local floorSub = root:CreateButton("Flag upgrades above")
      for _, f in ipairs(UPGRADE_FLOORS) do
        floorSub:CreateRadio(f[2], function() return (db.minUpgrade or 1) == f[1] end,
          function() db.minUpgrade = f[1]; wipe(bagCache); RefreshBadges() end)
      end
      root:CreateCheckbox("Pulse the badge", function() return not db.noPulse end,
        function() db.noPulse = not db.noPulse or nil; RefreshBadges() end)
      local badgeSub = root:CreateButton("Badge size")
      for _, n in ipairs(BADGE_SIZES) do
        badgeSub:CreateRadio(tostring(n), function() return (db.badgeSize or 18) == n end,
          function() db.badgeSize = n; RefreshBadges() end)
      end
      local iconSub = root:CreateButton("Tooltip icon size")
      for _, n in ipairs(ICON_SIZES) do
        iconSub:CreateRadio(tostring(n), function() return (db.iconSize or 14) == n end,
          function() db.iconSize = n end)
      end
      root:CreateCheckbox("Hide off-type armour entirely", function() return db.armorStrict end,
        function() db.armorStrict = not db.armorStrict; wipe(bagCache); RefreshBadges() end)
      local scaleSub = root:CreateButton("Window scale")
      for _, s in ipairs(ns.SCALES) do
        scaleSub:CreateRadio(math.floor(s * 100 + 0.5) .. "%", function() return (db.scale or 1) == s end,
          function() applyScale(s) end)
      end
      root:CreateButton("Reset position", resetPos)
      root:CreateButton("Hide minimap button", hideMinimap)
    end)
    if ok then return end
  end

  -- 2) legacy EasyMenu fallback
  if type(EasyMenu) == "function" then
    settingsMenuFrame = settingsMenuFrame or CreateFrame("Frame", "StatCapSettingsMenu", UIParent, "UIDropDownMenuTemplate")
    local menu = {
      { text = "StatCap", isTitle = true, notCheckable = true },
      { text = "Tooltip verdict line", keepShownOnClick = true, checked = function() return db.tooltip end,
        func = function() db.tooltip = not db.tooltip end },
      { text = "Gem hint on empty sockets", keepShownOnClick = true,
        checked = function() return db.gemHints ~= false end,
        func = function() if db.gemHints == false then db.gemHints = nil else db.gemHints = false end end },
      { text = "Upgrade badges", keepShownOnClick = true, checked = function() return db.bagBadge end,
        func = function() db.bagBadge = not db.bagBadge; RefreshBadges(); wipe(bagCache) end },
      { text = "Show badges in", notCheckable = true, hasArrow = true, menuList = (function()
          local t = {}
          for _, sf in ipairs(BADGE_SURFACES) do
            t[#t + 1] = { text = sf[2], keepShownOnClick = true,
              checked = function() return db.badges[sf[1]] ~= false end,
              func = function() toggleSurface(sf[1]) end }
          end
          return t
        end)() },
      { text = "Flag upgrades above", notCheckable = true, hasArrow = true, menuList = (function()
          local t = {}
          for _, f in ipairs(UPGRADE_FLOORS) do
            t[#t + 1] = { text = f[2], checked = function() return (db.minUpgrade or 1) == f[1] end,
              func = function() db.minUpgrade = f[1]; wipe(bagCache); RefreshBadges() end }
          end
          return t
        end)() },
      { text = "Pulse the badge", keepShownOnClick = true, checked = function() return not db.noPulse end,
        func = function() db.noPulse = not db.noPulse or nil; RefreshBadges() end },
      { text = "Badge size", notCheckable = true, hasArrow = true, menuList = (function()
          local t = {}
          for _, n in ipairs(BADGE_SIZES) do
            t[#t + 1] = { text = tostring(n), checked = function() return (db.badgeSize or 18) == n end,
              func = function() db.badgeSize = n; RefreshBadges() end }
          end
          return t
        end)() },
      { text = "Tooltip icon size", notCheckable = true, hasArrow = true, menuList = (function()
          local t = {}
          for _, n in ipairs(ICON_SIZES) do
            t[#t + 1] = { text = tostring(n), checked = function() return (db.iconSize or 14) == n end,
              func = function() db.iconSize = n end }
          end
          return t
        end)() },
      { text = "Hide off-type armour entirely", keepShownOnClick = true,
        checked = function() return db.armorStrict end,
        func = function() db.armorStrict = not db.armorStrict; wipe(bagCache); RefreshBadges() end },
      { text = "Window scale", notCheckable = true, hasArrow = true, menuList = scaleMenu },
      { text = "Reset position", notCheckable = true, func = resetPos },
      { text = "Hide minimap button", notCheckable = true, func = hideMinimap },
      { text = "Close", notCheckable = true, func = function() end },
    }
    local ok = pcall(EasyMenu, menu, settingsMenuFrame, "cursor", 0, 0, "MENU")
    if ok then return end
  end

  print("|cffffd100StatCap|r: couldn't open settings (MenuUtil=" .. tostring(MenuUtil ~= nil)
    .. ", EasyMenu=" .. tostring(type(EasyMenu)) .. "). Send me this line.")
end

-- LibDBIcon, not a hand-rolled button. Two independent signals asked for it:
-- a CurseForge comment on TrinketCoach ("only dragable in a circle") and
-- Leatrix Plus, which puts a "please ask the author to use LibDBIcon" tooltip
-- on every button it does not recognise. The library gives free placement
-- around any minimap shape, a saved position, hide/show, and it is what
-- Leatrix / HidingBar / ElvUI / SexyMap all know how to collect. On retail it
-- also registers us in the Addon Compartment, so hiding the button never
-- loses the way in; on classic /stc is the way back.
local LDB    = LibStub and LibStub("LibDataBroker-1.1", true)
local DBIcon = LibStub and LibStub("LibDBIcon-1.0", true)
local MM_NAME = "StatCap"

local mmObject = LDB and LDB:NewDataObject(MM_NAME, {
  type = "launcher",
  icon = "Interface\\AddOns\\StatCap\\Media\\logo",   -- the logo the AddOns list shows (every TOC's IconTexture)
  OnClick = function(self, button)
    if button == "RightButton" then ShowSettingsMenu(self)
    elseif UI.frame and UI.frame:IsShown() then UI.hideAll()
    elseif UI.frame then UI.frame:Show(); StatCapDB.shown = true; Refresh() end
  end,
  -- Left-click is guessable on a button whose whole job is clicking; RIGHT-click
  -- is not, and it is where every setting lives - including which windows the
  -- upgrade badges may draw in. A menu nobody can find is a menu nobody has.
  -- Plain AddLine, not AddDoubleLine: a double line pins its halves to opposite
  -- edges and the tooltip is as wide as its longest line, so two short words
  -- ended up with a canyon between them. Stacked and left-aligned reads as one
  -- list, with the clickable part gold and the explanation grey.
  OnTooltipShow = function(tt)
    tt:AddLine("StatCap")
    tt:AddLine("|cffd9b85aRight-click|r for settings and badge options", 0.6, 0.6, 0.6)
    tt:AddLine("|cffd9b85a/stc minimap|r hides this button", 0.5, 0.5, 0.5)
  end,
})

-- Global on purpose: the settings menu (built earlier in the file) calls it.
function StatCap_ToggleMinimap()
  local db = StatCapDB
  db.minimap.hide = not db.minimap.hide
  if DBIcon and DBIcon:IsRegistered(MM_NAME) then
    if db.minimap.hide then DBIcon:Hide(MM_NAME) else DBIcon:Show(MM_NAME) end
  end
  print("|cffffd100StatCap|r: minimap button " .. (db.minimap.hide
    and "hidden - /stc opens the window, /stc minimap brings the button back" or "shown") .. ".")
end

-- Called once the saved variables exist. StatCapDB.minimap is the table
-- LibDBIcon owns (hide, minimapPos, lock); the old minimapHidden /
-- minimapX/Y / minimapAngle fields from the hand-rolled button are migrated
-- and dropped.
local function CreateMinimapButton()
  local db = StatCapDB
  db.minimap = db.minimap or {}
  if db.minimapHidden ~= nil then
    db.minimap.hide = db.minimapHidden and true or nil
    db.minimapHidden = nil
  end
  db.minimapX, db.minimapY, db.minimapAngle = nil, nil, nil
  if DBIcon and mmObject and not DBIcon:IsRegistered(MM_NAME) then
    DBIcon:Register(MM_NAME, mmObject, db.minimap)
    if DBIcon.AddButtonToCompartment then DBIcon:AddButtonToCompartment(MM_NAME) end
  end
end
------------------------------------------------------------------------
-- Glow badge: the shared visual for "this item is an upgrade", drawn on bag
-- items (via Baganator) and quest reward buttons alike. A small frame, not a
-- bare FontString: a FontString can't hold a glow behind itself. The frame
-- carries a star-burst glow (ADD blend, same texture action buttons use for
-- procs) with the number/skull on top in the damage font.
------------------------------------------------------------------------
local BADGE_SKULL = "|TInterface\\TargetingFrame\\UI-TargetingFrame-Skull:0|t"

-- Global on purpose: the settings menu is built earlier in the file than the
-- badge code, so it cannot see a local declared down here.
function StatCapPulseOn()
  return not (StatCapDB and StatCapDB.noPulse)
end

-- surface = which switch in "Show badges in" owns this badge. Registering here
-- rather than at each call site is deliberate: the bag and quest paths build
-- their badges directly instead of going through BadgeButton, so a register
-- kept in BadgeButton missed exactly the surface people turn off first.
local function CreateGlowBadge(parent, surface)
  local holder = CreateFrame("Frame", nil, parent)
  holder.scSurface = surface
  badgeHolders[#badgeHolders + 1] = holder
  holder:SetSize(18, 18)
  local glow = holder:CreateTexture(nil, "ARTWORK")
  glow:SetTexture("Interface\\Cooldown\\star4")
  glow:SetBlendMode("ADD")
  glow:SetPoint("CENTER")
  local text = holder:CreateFontString(nil, "OVERLAY", "NumberFontNormal")
  text:SetPoint("CENTER")
  -- Pulse (slow breathe in/out, like an actionbar proc). Every tier plays it;
  -- the skull still stands out via colour and the icon itself.
  local ag = glow:CreateAnimationGroup()
  ag:SetLooping("BOUNCE")
  local alpha = ag:CreateAnimation("Alpha")
  alpha:SetFromAlpha(0.35); alpha:SetToAlpha(0.95); alpha:SetDuration(0.8)
  local scale = ag:CreateAnimation("Scale")
  scale:SetScaleFrom(0.85, 0.85); scale:SetScaleTo(1.12, 1.12); scale:SetDuration(0.8)
  holder.glow, holder.text, holder.pulse = glow, text, ag
  -- Hiding a frame STOPS its animations, and both Baganator and the quest UI
  -- hide/show these constantly - without this the pulse dies after the first
  -- refresh and the badge goes static. Restart it every time we come back.
  holder:SetScript("OnShow", function(self)
    if self.scOn and StatCapPulseOn() and not self.pulse:IsPlaying() then self.pulse:Play() end
  end)
  return holder
end

-- Same tiers and colours as the tooltip verdict: green + (solid), gold + (2%+
-- overall), purple skull (5%+ overall, or an empty slot), from the same
-- ns.UpgradeSteps. The skull texture is height 0 = follows the font size, so
-- everything scales together via /stc badge N.
ApplyGlowBadge = function(holder, pct, tier)
  local size = (StatCapDB and StatCapDB.badgeSize) or 18
  if holder.scSize ~= size then
    -- DAMAGE_TEXT_FONT (skurri) is the fat font floating combat numbers use -
    -- it reads "bold" at any size; THICKOUTLINE keeps it crisp on busy icons.
    holder.text:SetFont(DAMAGE_TEXT_FONT or STANDARD_TEXT_FONT, size, "THICKOUTLINE")
    holder:SetSize(size, size)
    holder.glow:SetSize(size * 2.1, size * 2.1)
    holder.scSize = size
  end
  local r, g, b
  local big, strong = ns.UpgradeSteps()
  -- tier comes from GearCoach at vendors: the skull is "this IS the goal" and
  -- the gold + is "the road there", regardless of how big the raw upgrade is.
  -- "green" caps an ordinary upgrade at the green + so the vendor never shows
  -- a second skull with a different meaning. No tier = the usual %-ladder.
  if tier == "bis" then holder.text:SetText(BADGE_SKULL); r, g, b = 0.75, 0.35, 1
  elseif tier == "budget" then holder.text:SetText("+"); r, g, b = 1, 0.82, 0
  elseif tier == "green" then holder.text:SetText("+"); r, g, b = 0.3, 1, 0.3
  elseif pct >= big then holder.text:SetText(BADGE_SKULL); r, g, b = 0.75, 0.35, 1
  elseif pct >= strong then holder.text:SetText("+"); r, g, b = 1, 0.82, 0
  else holder.text:SetText("+"); r, g, b = 0.3, 1, 0.3 end
  holder.text:SetTextColor(r, g, b)
  holder.glow:SetVertexColor(r, g, b, 0.9)
  holder.scOn = true     -- OnShow reads this to revive the pulse after a Hide
  -- Some people cannot stand animated UI, and a badge that sits still is still
  -- a badge. Stopping the group leaves the glow wherever the animation was, so
  -- put the alpha back to something deliberate.
  if StatCapPulseOn() then
    if not holder.pulse:IsPlaying() then holder.pulse:Play() end
  else
    if holder.pulse:IsPlaying() then holder.pulse:Stop() end
    holder.glow:SetAlpha(0.75)
  end
end

------------------------------------------------------------------------
-- Baganator: the glow badge as a corner widget on bag items
-- (uses the same public API as the itemtier reference addon)
------------------------------------------------------------------------
local function SetupBaganatorBadge()
  if UI.baganatorDone then return end
  local baganator = rawget(_G, "Baganator")
  if not baganator then UI.bagStatus = "Baganator not loaded"; return end
  if not (baganator.API and baganator.API.RegisterCornerWidget) then
    UI.bagStatus = "this Baganator version has NO RegisterCornerWidget API"
    return
  end

  -- Baganator calls this for every item it draws, inside its own layout pass:
  -- an error thrown in here takes the whole bag window down with it. Our badge
  -- is never worth someone's bags, so the real work runs inside a pcall and a
  -- failure just means "no badge on this item".
  local function OnUpdateInner(holder, details)
    local link = details and details.itemLink
    if not link then return nil end          -- item data not ready; Baganator retries
    local pct = BadgeSurfaceOn("bags") and bagUpgradePct(link) or nil
    if pct then
      holder.scLink = link
      ApplyGlowBadge(holder, pct)
      -- Break out of Baganator's corner-slot layout and anchor exactly like the
      -- default-bag overlay: centered on the icon's top-left corner, above count
      -- text. Baganator re-anchors on every layout pass, so re-assert each update.
      local btn = holder:GetParent()
      if btn then
        holder:ClearAllPoints()
        holder:SetPoint("CENTER", btn, "TOPLEFT", 5, -5)
        holder:SetFrameLevel(btn:GetFrameLevel() + 5)
      end
      return true
    end
    holder.scOn = false
    holder.pulse:Stop()
    return false
  end

  local function OnUpdate(holder, details)
    local ok, res = pcall(OnUpdateInner, holder, details)
    if ok then return res end
    if not UI.bagErrShown then
      UI.bagErrShown = true   -- once per session; the bags keep working
      print("|cffffd100StatCap|r: badge skipped in Baganator (" .. tostring(res) .. ")")
    end
    return false
  end

  -- The id keeps the old name on purpose: Baganator stores a player's corner
  -- choice under it, and a new id would take the badge out of every bag that had
  -- it switched on. While an old StatCoach copy still runs (the session before
  -- its reload) it holds this id, Baganator asserts, and the pcall keeps it quiet.
  local ok, err = pcall(baganator.API.RegisterCornerWidget,
    "StatCap Upgrade", "statcoach_upgrade",
    OnUpdate, function(parent) return CreateGlowBadge(parent, "bags") end,
    { corner = "top_left", priority = 3 })
  if ok then
    UI.baganatorDone = true
    UI.bagStatus = "registered OK - if no '+', enable 'StatCap Upgrade' in Baganator settings -> icon corners"
  else
    UI.bagStatus = "register FAILED: " .. tostring(err)
  end
end

------------------------------------------------------------------------
-- Quest reward badges: the glow badge directly on the reward buttons, visible
-- at the moment of choice without hovering (the same surface Pawn picked).
-- Works without Baganator - it anchors on Blizzard's own quest UI.
------------------------------------------------------------------------
local function UpdateQuestBadges()
  local rf = QuestInfoFrame and QuestInfoFrame.rewardsFrame
  if not rf or not rf.RewardButtons then return end
  for _, btn in pairs(rf.RewardButtons) do
    local holder = btn.scBadge
    local pct, link
    -- A currency reward keeps its own index in GetID, and asking for the ITEM at
    -- that index names a different reward - so a currency button could wear the
    -- badge of the piece beside it. Only buttons that hold an item are asked.
    if btn:IsShown() and btn.type and btn.GetID
       and (btn.objectType == nil or btn.objectType == "item") then
      -- questLog set = viewing from the quest log; nil = talking to the NPC.
      -- Spells yield no equip location in evalItem and fall through to "no badge".
      if QuestInfoFrame.questLog then
        link = GetQuestLogItemLink(btn.type, btn:GetID())
      else
        link = GetQuestItemLink(btn.type, btn:GetID())
      end
      pct = (link and BadgeSurfaceOn("quest")) and bagUpgradePct(link) or nil
    end
    if pct then
      if not holder then
        holder = CreateGlowBadge(btn, "quest")
        holder:SetPoint("CENTER", btn.Icon or btn, "TOPLEFT", 5, -5)
        btn.scBadge = holder
      end
      holder.scLink = link
      ApplyGlowBadge(holder, pct)
      holder:Show()
    elseif holder then
      HideBadge(holder)
    end
  end
end

if type(QuestInfo_Display) == "function" then
  hooksecurefunc("QuestInfo_Display", function()
    UpdateQuestBadges()
    -- Item data often isn't cached the instant the panel opens; one delayed
    -- pass catches the stragglers without polling.
    C_Timer.After(0.3, UpdateQuestBadges)
  end)
end

------------------------------------------------------------------------
-- Badges on the other places items show up. Every surface is the same three
-- steps - find the button, ask for its link, put the shared badge on it - so
-- they all go through one helper. Each hook is guarded on the global existing:
-- a frame Blizzard renames on some client simply gets no badges rather than
-- throwing, which is how the bag hook below already behaves.
------------------------------------------------------------------------
-- pos = { point, relativePoint, x, y }; the default sits on an item icon's
-- top-left corner. Rows that are pure TEXT (the trade skill list) pass their
-- own so the badge lands beside the name instead of on top of it.
local function BadgeButton(btn, link, anchor, pos, surface)
  if not btn then return end
  local pct = (link and BadgeSurfaceOn(surface)) and bagUpgradePct(link) or nil
  -- At a vendor, three questions get three icons - when GearCoach is loaded to
  -- answer the first two: SKULL "this is your BiS", GOLD + "the road there"
  -- (pre-raid picks and last season's honor pieces), GREEN + "an upgrade right
  -- now" for everything off the lists. BiS/road show even when the piece is
  -- not an upgrade - the goal does not stop being the goal because you own it.
  -- Without GearCoach, vendor badges keep the ordinary %-ladder.
  local tier
  if link and surface == "vendor" and type(_G.GearCoach_BisTier) == "function" then
    local id = tonumber(link:match("item:(%d+)"))
    tier = id and _G.GearCoach_BisTier(id) or nil
    if not tier and pct then
      -- The green + covers armor and jewelry only. A weapon is a SPEC decision,
      -- not a stat delta - a dagger can out-score a Fury warrior's sword and
      -- still be wrong - and any weapon actually worth buying is on the lists
      -- and just got its skull or gold + above. Weapons off the lists stay bare.
      local classID = select(6, GetItemInfoInstant(link))
      local WEAPON = (Enum and Enum.ItemClass and Enum.ItemClass.Weapon) or 2
      if classID ~= WEAPON then tier = "green" end
      -- And when the piece you WEAR in that slot is on your GearCoach list, the
      -- list already made the call - PvP gear spends half its budget on stamina
      -- and resilience, which a dps stat-score prices at nothing, so any plain
      -- stat-stick "beats" it on paper. The curated choice outranks the math:
      -- a dressed slot holds its tongue at the vendor.
      if tier == "green" then
        local equipLoc = select(4, GetItemInfoInstant(link))
        local slots = equipLoc and SLOTMAP[equipLoc]
        for _, slot in ipairs(slots or {}) do
          local eq = GetInventoryItemLink("player", slot)
          local eqId = eq and tonumber(eq:match("item:(%d+)"))
          if eqId and _G.GearCoach_BisTier(eqId, true) then tier = nil; break end
        end
      end
    end
    if not tier then pct = nil end   -- vendor shows the three curated icons, nothing else
  end
  local holder = btn.scBadge
  if pct or tier then
    if not holder then
      holder = CreateGlowBadge(btn, surface)
      holder:SetPoint(pos and pos[1] or "CENTER", anchor or btn,
                      pos and pos[2] or "TOPLEFT",
                      pos and pos[3] or 5, pos and pos[4] or -5)
      btn.scBadge = holder
    end
    holder.scLink = link
    ApplyGlowBadge(holder, pct or 0, tier)
    holder:Show()
  elseif holder then
    HideBadge(holder)
  end
end

-- VENDOR. The one that earns its keep day to day: "is this worth buying".
if type(MerchantFrame_UpdateMerchantInfo) == "function" then
  hooksecurefunc("MerchantFrame_UpdateMerchantInfo", function()
    local perPage = MERCHANT_ITEMS_PER_PAGE or 10
    for i = 1, perPage do
      local btn = _G["MerchantItem" .. i .. "ItemButton"]
      local index = ((MerchantFrame and MerchantFrame.page or 1) - 1) * perPage + i
      BadgeButton(btn, btn and btn:IsShown() and GetMerchantItemLink(index) or nil, nil, nil, "vendor")
    end
  end)
end

-- LOOT. Deciding what to roll on, before it is in a bag to compare against.
if type(LootFrame_Update) == "function" then
  hooksecurefunc("LootFrame_Update", function()
    for i = 1, (LOOTFRAME_NUMBUTTONS or 4) do
      local btn = _G["LootButton" .. i]
      local slot = btn and btn:IsShown() and btn:GetID() or nil
      BadgeButton(btn, slot and GetLootSlotLink(slot) or nil, nil, nil, "loot")
    end
  end)
end

-- BANK. Where the "why am I still keeping this" pile lives. Bag-slot buttons
-- inside the bank are ordinary container buttons and the bag hook below already
-- covers them; this is the bank's own 28 slots.
if type(BankFrameItemButton_Update) == "function" then
  local getLink = (C_Container and C_Container.GetContainerItemLink) or GetContainerItemLink
  hooksecurefunc("BankFrameItemButton_Update", function(btn)
    if not btn or btn.isBag or not btn.GetID or not getLink then return end
    BadgeButton(btn, getLink(BANK_CONTAINER or -1, btn:GetID()), nil, nil, "bank")
  end)
end

-- MAIL. The open letter, not the inbox list: attachments are where the choice
-- is, and a letter can carry more than the one item the list shows.
if type(OpenMail_Update) == "function" then
  hooksecurefunc("OpenMail_Update", function()
    local mailID = InboxFrame and InboxFrame.openMailID
    for i = 1, (ATTACHMENTS_MAX_RECEIVE or 16) do
      local btn = _G["OpenMailAttachmentButton" .. i]
      local link = (mailID and btn and btn:IsShown()) and GetInboxItemLink(mailID, i) or nil
      BadgeButton(btn, link, nil, nil, "mail")
    end
  end)
end

-- AUCTION HOUSE. The game loads either auction window only when it is first opened, long after
-- this file has run, so each is hooked when its own addon arrives (ns.ahHooks: the addon's
-- name -> the hook, which says true once it is in place). Until 25 Dec 2026 the hook was tried
-- once, as this file loaded, and so never took unless another addon had opened the window first.
ns.ahHooks = {
  -- The old window (Classic Era, TBC, and Mists where the realm still uses it), browse results.
  -- The list is paged and scrolled, so the row index is the scroll offset plus the row - not
  -- the row on its own.
  Blizzard_AuctionUI = function()
    if type(AuctionFrameBrowse_Update) ~= "function" then return false end
    hooksecurefunc("AuctionFrameBrowse_Update", function()
      local offset = (FauxScrollFrame_GetOffset and BrowseScrollFrame)
        and FauxScrollFrame_GetOffset(BrowseScrollFrame) or 0
      for i = 1, (NUM_BROWSE_TO_DISPLAY or 8) do
        local btn = _G["BrowseButton" .. i]
        local link = (btn and btn:IsShown()) and GetAuctionItemLink("list", offset + i) or nil
        BadgeButton(btn, link, nil, nil, "auction")
      end
    end)
    return true
  end,
  -- The new window (retail, Forever, and Mists where the realm uses it): AuctionHouseFrame, as
  -- Blizzard's own interface source has it (Blizzard_AuctionHouseUI, read 25 Dec 2026 for all
  -- three clients; not seen in a game). Only the buy view of one item is marked: its rows carry
  -- the auction's own item link (rowData.itemLink). The browse list is NOT marked: a row there
  -- is an item key (item, level, suffix) and Blizzard's own code can only turn it into the plain
  -- item of that number, which is another item wherever a level, a suffix or a crafter's stats
  -- differ - a badge would be a guess.
  Blizzard_AuctionHouseUI = function()
    local buy = type(AuctionHouseFrame) == "table" and AuctionHouseFrame.ItemBuyFrame
    local list = type(buy) == "table" and buy.ItemList
    local box = type(list) == "table" and list.ScrollBox
    if not (type(box) == "table" and type(box.Update) == "function" and type(box.ForEachFrame) == "function") then
      return false
    end
    hooksecurefunc(box, "Update", ns.AhSoon)
    if type(list.SetSelectedEntry) == "function" then hooksecurefunc(list, "SetSelectedEntry", ns.AhSoon) end
    return true
  end,
}
-- The one badge of the buy view sits on its big item button. It speaks for the row that is
-- picked; with none picked, for the rows on screen when they all are the same item - never for
-- a row of another item than the one the view is showing (old rows stay until new ones arrive).
ns.AhBadge = function()
  local buy = type(AuctionHouseFrame) == "table" and AuctionHouseFrame.ItemBuyFrame
  local list, display = type(buy) == "table" and buy.ItemList, type(buy) == "table" and buy.ItemDisplay
  local btn = type(display) == "table" and display.ItemButton
  local box = type(list) == "table" and list.ScrollBox
  if not (type(btn) == "table" and type(box) == "table" and type(box.ForEachFrame) == "function") then return end
  local want = type(buy.itemKey) == "table" and buy.itemKey.itemID
  local function linkOf(row)
    if type(row) ~= "table" or type(row.itemKey) ~= "table" or row.itemKey.itemID ~= want then return nil end
    local l = row.itemLink
    if type(l) ~= "string" or (issecretvalue and issecretvalue(l)) or not l:find("|Hitem:", 1, true) then return nil end
    return l
  end
  local link, mixed
  if want and (not buy.IsShown or buy:IsShown()) then
    link = type(list.GetSelectedEntry) == "function" and linkOf(list:GetSelectedEntry()) or nil
    if not link then
      box:ForEachFrame(function(frame)
        local l = type(frame) == "table" and linkOf(frame.rowData)
        if l then
          if not link then link = l elseif link ~= l then mixed = true end
        end
      end)
      if mixed then link = nil end
    end
  end
  BadgeButton(btn, link, nil, nil, "auction")
end
-- the list redraws many times while it fills and scrolls: one look, a moment later
ns.AhSoon = function()
  if ns.ahWait or not (C_Timer and C_Timer.After) then return end
  ns.ahWait = true
  C_Timer.After(0, function()
    ns.ahWait = nil
    ns.Guard("auction", ns.AhBadge)
  end)
end
ns.AhHook = function(name)
  local hook = ns.ahHooks[name]
  if hook and hook() then ns.ahHooks[name] = nil end
end
ns.AhHook("Blizzard_AuctionUI")          -- already there: another addon opened it, or a test did
ns.AhHook("Blizzard_AuctionHouseUI")
if next(ns.ahHooks) and type(CreateFrame) == "function" then
  ns.ahFrame = CreateFrame("Frame")
  ns.ahFrame:RegisterEvent("ADDON_LOADED")
  ns.ahFrame:SetScript("OnEvent", function(self, _, name)
    if ns.ahHooks[name] then ns.Guard("auction", ns.AhHook, name) end
    if not next(ns.ahHooks) then self:UnregisterEvent("ADDON_LOADED") end
  end)
end

-- TRADE, the other player's side. What you are being handed is the half worth
-- judging; your own side you already decided on.
if type(TradeFrame_Update) == "function" then
  hooksecurefunc("TradeFrame_Update", function()
    for i = 1, (MAX_TRADE_ITEMS or 7) do
      local btn = _G["TradeRecipientItem" .. i .. "ItemButton"]
      local link = (btn and btn:IsShown()) and GetTradeTargetItemLink(i) or nil
      BadgeButton(btn, link, nil, nil, "trade")
    end
  end)
end

-- LOOT ROLLS. The shortest decision window in the game - need or greed, on a
-- timer, usually with three other people waiting - so the badge is worth more
-- here than anywhere else. The tooltip already carried a verdict; this puts it
-- on the icon so it is readable without hovering at all.
-- Classic clients open a roll through GroupLootFrame_OpenNewFrame; retail and
-- Forever run the newer loot UI, where the same step is
-- GroupLootContainer_OpenNewFrame - and a queued roll that waited for a free
-- frame comes back through it too. Whichever the client has is hooked.
function ns.BadgeLootRolls()
  for i = 1, (NUM_GROUP_LOOT_FRAMES or 4) do
    local f = _G["GroupLootFrame" .. i]
    local link = (f and f:IsShown() and f.rollID) and GetLootRollItemLink(f.rollID) or nil
    BadgeButton(f, link, f and (f.IconFrame or _G["GroupLootFrame" .. i .. "IconFrame"]), nil, "roll")
  end
end
for _, opener in ipairs({ "GroupLootFrame_OpenNewFrame", "GroupLootContainer_OpenNewFrame" }) do
  if type(_G[opener]) == "function" then hooksecurefunc(opener, ns.BadgeLootRolls) end
end

-- CRAFTING. Standing at the anvil with the mats in your bags is a decision,
-- and TBC is full of crafted gear worth wearing. The list rows are plain TEXT,
-- not item icons, so the badge sits at the right-hand edge rather than covering
-- the recipe name. Headers and enchant recipes produce no equippable link and
-- fall through to no badge on their own.
if type(TradeSkillFrame_Update) == "function" then
  hooksecurefunc("TradeSkillFrame_Update", function()
    local offset = (FauxScrollFrame_GetOffset and TradeSkillListScrollFrame)
      and FauxScrollFrame_GetOffset(TradeSkillListScrollFrame) or 0
    for i = 1, (TRADE_SKILLS_DISPLAYED or 8) do
      local btn = _G["TradeSkillSkill" .. i]
      local link = (btn and btn:IsShown()) and GetTradeSkillItemLink(offset + i) or nil
      BadgeButton(btn, link, btn, { "RIGHT", "RIGHT", -6, 0 }, "craft")
    end
  end)
end

-- ATLASLOOT. A third-party list, so this is the one hook that can break when
-- someone else ships an update - it is guarded accordingly and simply does
-- nothing if their button API moves. Their buttons carry the item on
-- .ItemID, and Button.Proto is a public table, so no internals are poked.
local atlasHooked = false
local function SetupAtlasLootBadges()
  if atlasHooked then return true end
  local B = rawget(_G, "AtlasLoot")
  B = B and B.Button
  if not (B and type(B.AddType) == "function") then return false end
  -- AddType hands back the EXISTING type table when it is already registered,
  -- so this reads their item type rather than declaring anything.
  local ok, Item = pcall(B.AddType, B, "Item", "i")
  if not (ok and Item and type(Item.Refresh) == "function") then return false end

  -- Refresh, not SetContentTable. SetContentTable only files the raw row away
  -- in __atlaslootinfo - the ItemID does not exist yet when it returns, which
  -- is why the first attempt at this badged nothing at all. Refresh runs after
  -- the item is resolved, and AtlasLoot calls it again when data arrives for a
  -- row that was still uncached, so late items fix themselves with no retry.
  hooksecurefunc(Item, "Refresh", function(btn)
    if not (btn and btn.ItemID) then return end
    BadgeButton(btn, select(2, GetItemInfo(btn.ItemID)), btn.icon or btn, nil, "atlas")
  end)
  if type(Item.OnClear) == "function" then
    hooksecurefunc(Item, "OnClear", function(btn)
      if btn and btn.scBadge then HideBadge(btn.scBadge) end
    end)
  end
  atlasHooked = true
  return true
end

------------------------------------------------------------------------
-- Default Blizzard bags: the same glow badge with NO bag addon required.
-- We hook Blizzard's own container buttons, which always exist. Two paths,
-- guarded by capability (not by flavor) so whichever this client has is used:
--   classic-style: global ContainerFrame_Update(frame)
--   modern-style:  frame:UpdateItems() on each container frame instance
-- If Baganator (or another bag addon) replaces the default bags, these frames
-- are simply hidden and the hooks draw nothing - no conflict, no cost.
------------------------------------------------------------------------
local function BadgeContainerButton(btn, link)
  local pct = (link and BadgeSurfaceOn("bags")) and bagUpgradePct(link) or nil
  local holder = btn.scBadge
  if pct then
    if not holder then
      holder = CreateGlowBadge(btn, "bags")
      holder:SetFrameLevel(btn:GetFrameLevel() + 5)  -- above count text / cooldowns
      holder:SetPoint("CENTER", btn, "TOPLEFT", 5, -5)
      btn.scBadge = holder
    end
    holder.scLink = link
    ApplyGlowBadge(holder, pct)
    holder:Show()
  elseif holder then
    HideBadge(holder)
  end
end

local CGetContainerLink = (C_Container and C_Container.GetContainerItemLink) or GetContainerItemLink

if type(ContainerFrame_Update) == "function" then
  hooksecurefunc("ContainerFrame_Update", function(frame)
    local bag = frame:GetID()
    local fname = frame:GetName()
    for i = 1, (frame.size or 0) do
      local btn = _G[fname .. "Item" .. i]
      if btn then
        BadgeContainerButton(btn, CGetContainerLink(bag, btn:GetID()))
      end
    end
  end)
end

do
  -- Modern clients: UpdateItems lives as a COPY on each frame instance (mixins
  -- are copied at creation), so hooking the mixin table after the fact does
  -- nothing - each existing frame must be hooked individually.
  local function HookModernBag(frame)
    if not (frame and type(frame.UpdateItems) == "function" and frame.EnumerateValidItems) then return end
    hooksecurefunc(frame, "UpdateItems", function(self)
      for _, btn in self:EnumerateValidItems() do
        if btn and btn.GetBagID then
          BadgeContainerButton(btn, CGetContainerLink(btn:GetBagID(), btn:GetID()))
        end
      end
    end)
  end
  for i = 1, 13 do HookModernBag(_G["ContainerFrame" .. i]) end
  HookModernBag(rawget(_G, "ContainerFrameCombinedBags"))
end

------------------------------------------------------------------------
-- 1.3.0: the badge in more places. Every one of them goes through BadgeButton
-- or BadgeContainerButton, so it asks bagUpgradePct - the same number, floor and
-- steps as the tooltip line - and obeys the same switches.
------------------------------------------------------------------------
-- QUEST LOG on TBC, Era and Forever. Talking to the NPC goes through
-- QuestInfo_Display (above), but these clients draw the quest LOG's rewards on
-- their own buttons, QuestLogItem1-10, through QuestFrameItems_Update("QuestLog").
-- A spell reward borrows one of those buttons and keeps the last quest's .type,
-- so it is skipped by its rewardType rather than trusted to have no link.
if type(QuestFrameItems_Update) == "function" then
  hooksecurefunc("QuestFrameItems_Update", function(questState)
    if questState ~= "QuestLog" then return end
    for i = 1, (MAX_NUM_ITEMS or 10) do
      local btn = _G["QuestLogItem" .. i]
      local link
      if btn and btn:IsShown() and btn.type and btn.GetID
         and btn.rewardType ~= "spell" and btn.rewardType ~= "currency" then
        link = GetQuestLogItemLink(btn.type, btn:GetID())
      end
      BadgeButton(btn, link, btn and (_G["QuestLogItem" .. i .. "IconTexture"] or btn), nil, "quest")
    end
  end)
end

-- Retail's own windows load on demand, so they are hooked when they arrive.
-- Called from the event handler on every ADDON_LOADED; each part runs once.
function ns.SetupLoadOnDemandBadges()
  -- REWARD CHOICES (retail): "pick one" windows that hand out gear. The option
  -- frames come from pools, so the hook goes on the mixin before the first one
  -- is made - every frame made after copies the hooked Setup.
  local pc = rawget(_G, "PlayerChoiceBaseOptionItemRewardMixin")
  if not ns.choiceHooked and type(pc) == "table" and type(pc.Setup) == "function" then
    ns.choiceHooked = true
    local function badgeChoice(self, info)
      local btn = self and self.itemButton
      if not btn then return end
      local getInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
      local link = btn.itemLink or (info and info.itemId and select(2, getInfo(info.itemId)))
      BadgeButton(btn, link, btn.icon or btn.Icon or btn, nil, "quest")
      return link
    end
    hooksecurefunc(pc, "Setup", function(self, info)
      -- The item is often not cached the instant the window opens; one later
      -- pass catches it, like the quest window above.
      if not badgeChoice(self, info) then C_Timer.After(0.3, function() badgeChoice(self, info) end) end
    end)
  end

  -- GREAT VAULT (retail). Each of the nine slots has one ItemFrame that shows
  -- the piece on offer once the vault has rolled it. SetDisplayedItem runs when
  -- the item data is in; its copy on each frame is what Blizzard calls, so each
  -- frame is hooked on its own. A locked slot hides its ItemFrame, and the badge
  -- goes with it.
  local wf = rawget(_G, "WeeklyRewardsFrame")
  if not ns.vaultHooked and wf and type(wf.Activities) == "table"
     and C_WeeklyRewards and C_WeeklyRewards.GetItemHyperlink then
    ns.vaultHooked = true
    local function badgeVault(item)
      local id = item.displayedItemDBID
      local link = (id and item:IsShown()) and C_WeeklyRewards.GetItemHyperlink(id) or nil
      BadgeButton(item, link, item.Icon or item, nil, "vault")
    end
    for _, act in ipairs(wf.Activities) do
      local item = act.ItemFrame
      if item and type(item.SetDisplayedItem) == "function" then
        hooksecurefunc(item, "SetDisplayedItem", badgeVault)
      end
    end
  end
end

-- BAG ADDONS beyond Baganator: ElvUI, AdiBags, ArkInventory and BetterBags. Each
-- is reached only through what it offers other addons (a method, a message, its
-- API table); a missing addon, or a version without that route, just means no
-- badge there. Their badges belong to the "Bags" switch like every other bag.
-- Like Baganator, an error in here must never take someone's bags down, so
-- every call runs in a pcall and says so once.
function ns.BadgeBagAddonButton(btn, link, who)
  if not btn then return end
  local ok, err = pcall(BadgeContainerButton, btn, link)
  if not ok and not UI.bagAddonErr then
    UI.bagAddonErr = true
    print("|cffffd100StatCap|r: badge skipped in " .. who .. " (" .. tostring(err) .. ")")
  end
end

function ns.SetupBagAddonBadges()
  local done = UI.bagAddonsDone or {}
  UI.bagAddonsDone = done
  local LS = rawget(_G, "LibStub")
  local AceAddon = LS and LS("AceAddon-3.0", true)

  -- ElvUI: B:UpdateSlot(frame, bagID, slotID) draws every slot - bags, bank and
  -- warband alike - and sets slot.itemLink (nil for an empty slot).
  local elv = rawget(_G, "ElvUI")
  if not done.elvui and type(elv) == "table" and type(elv[1]) == "table" and elv[1].GetModule then
    local ok, B = pcall(elv[1].GetModule, elv[1], "Bags", true)
    if ok and type(B) == "table" and type(B.UpdateSlot) == "function" then
      done.elvui = true
      hooksecurefunc(B, "UpdateSlot", function(_, frame, bagID, slotID)
        local bag = frame and frame.Bags and frame.Bags[bagID]
        local slot = bag and bag[slotID]
        if slot then ns.BadgeBagAddonButton(slot, slot.itemLink, "ElvUI") end
      end)
    end
  end

  -- AdiBags: every button sends AdiBags_UpdateButton(button) when it is drawn;
  -- the buttons are pooled, so a released one drops its badge. AdiBags carries
  -- its own copy of the message library, so we register through its own
  -- RegisterMessage, with our table as the listener.
  local adi = rawget(_G, "AdiBags")
  if not adi and AceAddon then
    local ok, a = pcall(AceAddon.GetAddon, AceAddon, "AdiBags", true)
    adi = ok and a or nil
  end
  if not done.adibags and type(adi) == "table" and type(adi.RegisterMessage) == "function" then
    local listener = {}
    local ok = pcall(adi.RegisterMessage, listener, "AdiBags_UpdateButton", function(_, button)
      if button then ns.BadgeBagAddonButton(button, button.hasItem and button.itemLink or nil, "AdiBags") end
    end)
    if ok then
      done.adibags = true
      pcall(adi.RegisterMessage, listener, "AdiBags_ReleaseButton", function(_, button)
        if button and button.scBadge then HideBadge(button.scBadge) end
      end)
    end
  end

  -- ArkInventory: ArkInventory.API.ItemFrameUpdated(button) runs whenever a
  -- button's content changes, and ItemFrameItemTableGet(button).h is its link.
  -- Another character's bags (offline) are not yours to upgrade, so no badge.
  local ark = rawget(_G, "ArkInventory")
  local api = type(ark) == "table" and ark.API
  if not done.ark and type(api) == "table" and type(api.ItemFrameUpdated) == "function"
     and type(api.ItemFrameItemTableGet) == "function" then
    done.ark = true
    local function badgeArk(button)
      if not button then return end
      local ok, data = pcall(api.ItemFrameItemTableGet, button)
      local link = ok and type(data) == "table" and data.h or nil
      if link and data.loc_id and type(api.LocationIsOffline) == "function" then
        local ok2, off = pcall(api.LocationIsOffline, data.loc_id)
        if ok2 and off then link = nil end
      end
      ns.BadgeBagAddonButton(button, link, "ArkInventory")
    end
    hooksecurefunc(api, "ItemFrameUpdated", badgeArk)
    -- Buttons drawn before we got here get their badge now, not at the next change.
    if type(api.ItemFrameLoadedIterate) == "function" then
      pcall(function() for _, button in api.ItemFrameLoadedIterate() do badgeArk(button) end end)
    end
  end

  -- BetterBags: its Events module sends item/Updated for every drawn button -
  -- including free-slot buttons, which carry no item - and item/Clearing when a
  -- pooled button is wiped. The arguments are found by shape (the item object
  -- has GetItemData; the button follows it), so a context argument added in
  -- front, as newer versions do, does not throw them off.
  if not done.betterbags and AceAddon then
    local ok, bb = pcall(AceAddon.GetAddon, AceAddon, "BetterBags", true)
    local okE, events = false, nil
    if ok and type(bb) == "table" and type(bb.GetModule) == "function" then
      okE, events = pcall(bb.GetModule, bb, "Events", true)
    end
    if okE and type(events) == "table" and type(events.RegisterMessage) == "function" then
      local function itemAndButton(...)
        for i = 1, select("#", ...) do
          local v = select(i, ...)
          if type(v) == "table" and type(v.GetItemData) == "function" then
            return v, (select(i + 1, ...))
          end
        end
      end
      local okR = pcall(events.RegisterMessage, events, "item/Updated", function(...)
        local item, button = itemAndButton(...)
        if not (item and button) then return end
        local okD, d = pcall(item.GetItemData, item)
        local link = okD and type(d) == "table" and not d.isItemEmpty and not item.isFreeSlot
          and d.itemInfo and d.itemInfo.itemLink or nil
        ns.BadgeBagAddonButton(button, link, "BetterBags")
      end)
      if okR then
        done.betterbags = true
        pcall(events.RegisterMessage, events, "item/Clearing", function(...)
          local _, button = itemAndButton(...)
          if button and button.scBadge then HideBadge(button.scBadge) end
        end)
      end
    end
  end
end

------------------------------------------------------------------------
-- Character-pane cap tooltips (classic only): hovering a combat stat row on
-- the paperdoll appends the live cap bars - the same data as the window's
-- CAPS section - to Blizzard's own stat tooltip. Only rows whose tooltip
-- mentions a cap-related stat get the block, so Strength/Spirit stay clean.
-- Retail hooks the same way but shows the DR ladder instead (block below).
------------------------------------------------------------------------
-- Shared by both flavors' character-pane tooltips.
-- REAL status bars inside the tooltip, not text pretending to be one. Each cap
-- reserves a blank tooltip line, and a pooled StatusBar (same look as the
-- window's cap bars) is anchored onto that line's FontString - so the bars ride
-- along wherever the tooltip goes and vanish with it. Fill = progress, colour =
-- status (red / gold / green), text is secondary.
local tipBars = {}
local function GetTipBar(i)
  local b = tipBars[i]
  if b then return b end
  b = CreateFrame("StatusBar", nil, GameTooltip, "BackdropTemplate")
  b:SetHeight(13)
  b:SetStatusBarTexture("Interface\\TargetingFrame\\UI-StatusBar")
  b:SetMinMaxValues(0, 1)
  b:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8",
    edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
  b:SetBackdropColor(0.05, 0.05, 0.06, 0.9)
  b:SetBackdropBorderColor(0, 0, 0, 1)
  -- TWO texts on the bar (label left, numbers right) - the third, centred one
  -- is what collided on narrow tooltips, so the need-rating lives only in the
  -- StatCap window now. Compact: one line per cap.
  b.label = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  b.label:SetPoint("LEFT", 4, 0)
  b.value = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  b.value:SetPoint("RIGHT", -4, 0)
  tipBars[i] = b
  return b
end
local function HideTipBars()
  for _, b in ipairs(tipBars) do b:Hide() end
end


if not RETAIL and not MISTS and not ns.ERA then
  -- Every row in the Melee/Ranged/Spell/Defenses panels gets the cap block;
  -- only the Base Stats rows stay clean. Blacklist beats whitelist here: the
  -- panels' titles vary ("Bonus Damage", "Mana Regen", "Resilience", ...) and a
  -- keyword whitelist kept missing rows. Read the SHOWN tooltip's title - the
  -- rows build their tooltips three different ways, the title is always there.
  -- These read Blizzard's OWN stat-row tooltips, so the words to look for have
  -- to come from the client, not from English. Every list below is the game's
  -- wording PLUS the English one it replaces: these are all widening `find`
  -- checks, so keeping both can only ever match more, never less, and an
  -- English client behaves exactly as it did before.
  local function words(englishList, ...)
    local seen, out = {}, {}
    for i = 1, select("#", ...) do
      local v = rawget(_G, (select(i, ...)))
      if type(v) == "string" and v ~= "" then
        v = ns.lower(v)
        if not seen[v] then seen[v] = true; out[#out + 1] = v end
      end
    end
    for _, v in ipairs(englishList) do
      if not seen[v] then seen[v] = true; out[#out + 1] = v end
    end
    return out
  end

  local BASE_STATS = words({ "strength", "agility", "stamina", "intellect", "spirit" },
    "ITEM_MOD_STRENGTH_SHORT", "ITEM_MOD_AGILITY_SHORT", "ITEM_MOD_STAMINA_SHORT",
    "ITEM_MOD_INTELLECT_SHORT", "ITEM_MOD_SPIRIT_SHORT")
  local W_HIT     = words({ "hit" }, "STAT_HIT_CHANCE")
  local W_EXP     = words({ "expertise", "weapon skill" }, "STAT_EXPERTISE")
  local W_DEFENSE = words({ "defense", "armor" }, "DEFENSE", "STAT_CATEGORY_DEFENSE", "STAT_ARMOR")
  local W_AVOID   = words({ "dodge", "parry", "block", "resilience" },
    "STAT_DODGE", "STAT_PARRY", "STAT_BLOCK", "STAT_RESILIENCE")

  local function anyWord(low, list)
    for _, w in ipairs(list) do
      if low:find(w, 1, true) then return true end
    end
    return false
  end
  -- Titles carry EMBEDDED COLOUR CODES ("|cffffffffAgility 301...") - strip them
  -- before matching, or anchored patterns ("starts with agility") never fire.
  local function TooltipTitle()
    local fs = _G["GameTooltipTextLeft1"]
    local t = fs and fs:GetText()
    if type(t) ~= "string" then return "" end
    return ns.lower((t:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("^%s+", "")))
  end
  local function TooltipWantsCaps()
    local low = TooltipTitle()
    if low == "" then return false end
    for _, w in ipairs(BASE_STATS) do
      if low:sub(1, #w) == w then return false end   -- plain compare: a stat name is not a pattern
    end
    return true
  end

  -- Which cap kinds does the hovered stat row ask about? Hovering a cap stat
  -- shows just ITS bar(s); hovering anything without a cap (Crit, Damage,
  -- Power, ...) shows the full overview. nil = no specific match = show all.
  local function WantedKinds()
    local low = TooltipTitle()
    if anyWord(low, W_HIT) then return { hit = true } end
    if anyWord(low, W_EXP) then return { expertise = true } end
    if anyWord(low, W_DEFENSE) then return { defense = true, avoid = true } end
    if anyWord(low, W_AVOID) then return { avoid = true, defense = true } end
    return nil
  end

  local function AddCapLines(tt)
    HideTipBars()
    local role = curCtx and curCtx.role
    if not role then return false end
    local bars = CapBarsFor(role, ReadStats())
    if #bars == 0 then
      -- Healers have no hard caps - say so instead of silence, so an empty
      -- block never reads as "the addon is broken".
      tt:AddLine(" ")
      tt:AddLine("StatCap: no hard caps for this spec", 0.6, 0.6, 0.6)
      return true
    end
    -- Filter to the hovered stat's caps. A cap-stat with NO matching bar for
    -- this spec (Armor on a DPS, Expertise on a hunter) shows nothing at all -
    -- an unrelated overview there is noise, not help. Stats with no cap-kind
    -- (Crit, Damage, Power...) keep the full overview.
    local kinds = WantedKinds()
    if kinds then
      local filtered = {}
      for _, b in ipairs(bars) do
        if kinds[b.kind] then filtered[#filtered+1] = b end
      end
      if #filtered == 0 then return false end
      bars = filtered
    end
    tt:AddLine(" ")
    tt:AddLine("StatCap - caps (vs boss +3)", 1, 0.82, 0)
    for i, b in ipairs(bars) do
      tt:AddLine(" ")   -- reserve the vertical space the bar sits on
      local lineFS = _G["GameTooltipTextLeft" .. tt:NumLines()]
      local bar = GetTipBar(i)
      bar:ClearAllPoints()
      bar:SetPoint("TOPLEFT", lineFS, "TOPLEFT", 0, 1)
      bar:SetPoint("RIGHT", tt, "RIGHT", -10, 0)
      bar:SetValue(b.frac)
      if b.done then bar:SetStatusBarColor(0.2, 0.75, 0.25)
      elseif b.frac >= 0.5 then bar:SetStatusBarColor(0.85, 0.65, 0.1)
      else bar:SetStatusBarColor(0.8, 0.25, 0.2) end
      bar.label:SetText(b.label)
      if b.done then
        bar.value:SetText("|cff40ff40capped|r")
      else
        local cur = (b.unit == "%") and (fmt(b.cur) .. "%") or tostring(math.floor(b.cur + 0.5))
        local tgt = (b.unit == "%") and (b.target .. b.unit) or tostring(b.target)
        bar.value:SetText(cur .. " / " .. tgt)
      end
      bar:Show()
    end
    return true
  end

  -- Hook the TOOLTIP, not the stat rows: the rows build their tooltips three
  -- different ways (static .tooltip field, OnEnter-built, and whatever the Hit
  -- row does), and hooking each row missed some. Every path ends in GameTooltip
  -- showing - so decide there: owner inside the character frame + cap-related
  -- title = append the block. scCapsAdded guards the re-Show() recursion.
  local function OwnerIsCharacterPane(owner)
    local cf = rawget(_G, "CharacterFrame")
    local node = owner
    for _ = 1, 4 do
      if not node then return false end
      if node == cf then return true end
      node = node:GetParent()
    end
    return false
  end

  -- Append runs deferred ONE frame: some rows (Hit Rating) Show() first and add
  -- their body text after - waiting a frame means we always append LAST. All
  -- gates are evaluated inside the deferred call, because at schedule time the
  -- new row's owner/title may not be set yet.
  local function ScheduleCapAppend(tt)
    if tt.scCapsPending then return end
    tt.scCapsPending = true
    C_Timer.After(0, function()
      tt.scCapsPending = nil
      if tt.scCapsAdded or not tt:IsShown() then return end
      -- Paperdoll tab only: keeps Reputation/Skills-tab tooltips (also children
      -- of CharacterFrame) from getting a caps block they have no business with.
      local pd = rawget(_G, "PaperDollFrame")
      if not (pd and pd:IsVisible()) then return end
      local owner = tt:GetOwner()
      if not owner or not OwnerIsCharacterPane(owner) then return end
      -- Owner must be an actual STAT ROW (PlayerStatFrameLeft1..6 / Right1..6).
      -- Everything in CharacterFrame owns tooltips - the Reputation/Skills/PvP
      -- tab buttons included - and they all passed the looser gates.
      local oname = owner:GetName()
      if type(oname) ~= "string" or not oname:find("^PlayerStatFrame") then return end
      local _, itemLink = tt:GetItem()
      if itemLink then return end        -- equipped-item tooltips: never touch
      if TooltipWantsCaps() and AddCapLines(tt) then
        tt.scCapsAdded = true
        tt:Show()
      end
    end)
  end
  GameTooltip:HookScript("OnShow", ScheduleCapAppend)
  -- CRUCIAL: moving between stat rows REUSES the shown tooltip (no Hide/Show) -
  -- OnTooltipCleared is the only signal a new row took over. Without this, the
  -- first row's bars stay glued in place for every later row.
  GameTooltip:HookScript("OnTooltipCleared", function(tt)
    tt.scCapsAdded = nil
    HideTipBars()
    ScheduleCapAppend(tt)
  end)
  GameTooltip:HookScript("OnHide", function(tt)
    tt.scCapsAdded = nil
    HideTipBars()
  end)
  UI.capRowsHooked = "GameTooltip OnShow (covers all stat rows)"
end

------------------------------------------------------------------------
-- Character-pane DR tooltips (retail only): hovering Crit / Haste / Mastery /
-- Versatility on the paperdoll appends that stat's diminishing-returns bar -
-- the same data as the window's YOUR SECONDARIES section - to Blizzard's own
-- stat tooltip. Retail's stat rows are pooled frames (no PlayerStatFrame*
-- names) but each carries `.stat` = "HASTE" / "CRITCHANCE" / "MASTERY" /
-- "VERSATILITY", which is a cleaner gate than a name ever was.
------------------------------------------------------------------------
if RETAIL and not FOREVER then   -- the DR ladder is a level-90 retail rule
  local STAT_KEY = { CRITCHANCE = "Crit", HASTE = "Haste", MASTERY = "Mastery", VERSATILITY = "Versatility" }

  local function AddDRLines(tt, name)
    HideTipBars()
    local r = ReadRatings()[name]
    local bracket, over, _, dr = DRState(name, r)
    if not dr then return false end
    tt:AddLine(" ")
    tt:AddLine("StatCap - diminishing returns", 1, 0.82, 0)
    tt:AddLine(" ")   -- reserve the line the bar sits on
    local lineFS = _G["GameTooltipTextLeft" .. tt:NumLines()]
    local bar = GetTipBar(1)
    bar:ClearAllPoints()
    bar:SetPoint("TOPLEFT", lineFS, "TOPLEFT", 0, 1)
    bar:SetPoint("RIGHT", tt, "RIGHT", -10, 0)
    bar.label:SetText(name)
    if r == nil then
      bar:SetValue(0)
      bar:SetStatusBarColor(0.3, 0.55, 0.9)
      bar.value:SetText("|cff888888(combat)|r")
    else
      bar:SetValue(math.min(1, r / dr))
      if bracket == 0 then bar:SetStatusBarColor(0.3, 0.55, 0.9)
      elseif bracket == 1 then bar:SetStatusBarColor(0.85, 0.65, 0.1)
      else bar:SetStatusBarColor(0.8, 0.25, 0.2) end
      if bracket == 0 then
        bar.value:SetText(string.format("%d / %d", math.floor(r + 0.5), dr))
      else
        bar.value:SetText(string.format("|cffffa000%d (+%d, -%d%%)|r",
          math.floor(r + 0.5), math.floor(over + 0.5), bracket * 10))
      end
    end
    bar:Show()
    if r ~= nil then
      if bracket == 0 then
        tt:AddLine(string.format("%d rating below the DR line - full value per point.",
          math.floor(dr - r + 0.5)), 0.6, 0.6, 0.6, true)
      else
        tt:AddLine(string.format("Past the DR line by %d rating - each point there buys %d%% less.",
          math.floor(over + 0.5), bracket * 10), 0.6, 0.6, 0.6, true)
      end
    end
    local sd = curCtx and curCtx.retailSd
    local tgts = sd and sd.targets and sd.targets[name]
    if tgts then
      local parts = {}
      for _, tg in ipairs(tgts) do parts[#parts + 1] = "~" .. tg[1] .. " (" .. tg[2] .. ")" end
      tt:AddLine("Guide target: " .. table.concat(parts, " / "), 0.7, 0.7, 0.7, true)
    end
    return true
  end

  local function ScheduleDRAppend(tt)
    if tt.scCapsPending then return end
    tt.scCapsPending = true
    C_Timer.After(0, function()
      tt.scCapsPending = nil
      if tt.scCapsAdded or not tt:IsShown() then return end
      local pd = rawget(_G, "PaperDollFrame")
      if not (pd and pd:IsVisible()) then return end
      local owner = tt:GetOwner()
      local key = owner and type(owner) == "table" and rawget(owner, "stat")
      local name = key and STAT_KEY[key]
      if not name then return end
      local ok, _, itemLink = pcall(tt.GetItem, tt)
      if ok and itemLink then return end
      if AddDRLines(tt, name) then
        tt.scCapsAdded = true
        tt:Show()
      end
    end)
  end
  GameTooltip:HookScript("OnShow", ScheduleDRAppend)
  GameTooltip:HookScript("OnTooltipCleared", function(tt)
    tt.scCapsAdded = nil
    HideTipBars()
    ScheduleDRAppend(tt)
  end)
  GameTooltip:HookScript("OnHide", function(tt)
    tt.scCapsAdded = nil
    HideTipBars()
  end)
  UI.capRowsHooked = "GameTooltip OnShow (retail: owner.stat gate)"
end

------------------------------------------------------------------------
-- The old name. StatCap was called StatCoach until 1.2.0. The game keeps an
-- addon's saved settings under its FOLDER name, and addon apps delete the old
-- StatCoach folder when they update to StatCap, so StatCap's zip carries a
-- StatCoach folder of its own: no code, load-on-demand, holding only the old
-- saved table (Tools/stub.toc). On StatCap's very first load we load that folder,
-- copy the settings once, and switch it off again.
-- A player who unzips by hand over the old folder gets its TOC replaced by the
-- settings-only one, so the old code stops loading. If an old full copy still
-- runs anyway, every TOC lists StatCoach under OptionalDeps, so it loaded first:
-- its table is copied the same way, and it is quieted for this session.
-- Switching off uses no character argument (as Blizzard's AddOnUtil and WeakAuras
-- do): the whole account on retail, the realm being played on the Classic clients.
-- Keep the folder, OptionalDeps and this function in every release from 1.2.0 on:
-- an account that has not run StatCap since 1.1.x still needs them.
-- A field on ns, not a local: the main chunk sits at Lua's 200-locals limit.
------------------------------------------------------------------------
ns.TakeOverOldName = function()
  local api = C_AddOns or {}
  local function call(fn, ...) if fn then return pcall(fn, ...) end return false end
  local function oldCode() return type(SlashCmdList) == "table" and SlashCmdList.STATCOACH ~= nil end
  -- Only the old full addon defines the STATCOACH slash command; the settings-only
  -- folder has no code. Read before anything below reroutes it, and again after a load.
  local oldRuns = oldCode()
  -- One more try is owed after a reload when an old full copy was installed but did
  -- not load (see below). Cleared here, so it is exactly one.
  local retry = type(StatCapDB) == "table" and StatCapDB.awaitStatCoach == true
  if retry then StatCapDB.awaitStatCoach = nil end
  local firstRun = StatCapDB == nil or retry
  local carried, await = false, false
  if firstRun then
    if type(StatCoachDB) ~= "table" then
      -- Switched on first: the old StatCoach may have been off for this character,
      -- and LoadAddOn refuses an addon that is off. Missing folder = nothing loads.
      call(api.EnableAddOn or EnableAddOn, "StatCoach")
      call(api.LoadAddOn or LoadAddOn, "StatCoach")
      if oldCode() then oldRuns = true end   -- the load ran an old full copy
    end
    if type(StatCoachDB) == "table" and not StatCoachDB.movedToStatCap then
      local function copy(v, seen)
        if type(v) ~= "table" then return v end
        if seen[v] then return seen[v] end
        local c = {}
        seen[v] = c
        for k, x in pairs(v) do c[copy(k, seen)] = copy(x, seen) end
        return c
      end
      StatCapDB = copy(StatCoachDB, {})
      StatCapDB.fromStatCoach = true
      -- Marked in the OLD table, which the client writes back at logout: a player who
      -- resets StatCap by deleting its saved file must not get the old settings again.
      StatCoachDB.movedToStatCap = true
      carried = true
    elseif type(StatCoachDB) ~= "table" and not retry and api.DoesAddOnExist and api.IsAddOnLoadOnDemand and api.IsAddOnLoadable then
      -- An old FULL StatCoach folder is installed (a hand install that kept it) but did
      -- not load: it was off for this character, or the client would not load it now.
      -- It stays on, so it loads first after a reload (OptionalDeps) and its table is
      -- read then - unless the client would not load it at all (out of date).
      local okE, exists = call(api.DoesAddOnExist, "StatCoach")
      local okD, onDemand = call(api.IsAddOnLoadOnDemand, "StatCoach")
      local okL, loadable = call(api.IsAddOnLoadable, "StatCoach", UnitName and UnitName("player") or nil)
      if okE and exists and okD and not onDemand and okL and loadable then
        StatCapDB = StatCapDB or {}
        StatCapDB.awaitStatCoach = true
        await = true
      end
    end
  end
  local disable, save = api.DisableAddOn or DisableAddOn, api.SaveAddOns or SaveAddOns
  if (firstRun or oldRuns) and not await then
    -- Off from the next load for every character in the client's list, and saved at
    -- once: the game's AddOns list undoes unsaved switches when it is closed without OK.
    call(disable, "StatCoach")
    call(save)
  elseif await then
    call(save)   -- keeps the switch-on above, so the old copy loads after the reload
  elseif not firstRun and not oldRuns and api.GetAddOnEnableState then
    -- Later logins: a character made since, or another realm on a Classic client, can
    -- still have the folder on. C_AddOns only: the old global takes (character, name).
    local ok, state = call(api.GetAddOnEnableState, "StatCoach")
    if ok and type(state) == "number" and state > 0 then
      call(disable, "StatCoach")
      call(save)
    end
  end
  if oldRuns then
    -- Until the reload both copies run. Quiet the old one for this session: its
    -- window and minimap button go away, and /stc and /statcoach reach StatCap
    -- whichever registration the chat frame reads last. Its tooltip hook cannot be
    -- taken back, so the reload is still asked for. All of it after the copy above,
    -- since hiding the old window writes into the old table.
    if SlashCmdList and SlashCmdList.STATCAP then SlashCmdList.STATCOACH = SlashCmdList.STATCAP end
    local oldFrame = rawget(_G, "StatCoachFrame")
    if oldFrame and oldFrame.Hide then pcall(oldFrame.Hide, oldFrame) end
    local icon = LibStub and LibStub("LibDBIcon-1.0", true)
    if icon then
      pcall(icon.Hide, icon, "StatCoach")
      if icon.RemoveButtonFromCompartment then pcall(icon.RemoveButtonFromCompartment, icon, "StatCoach") end
    end
  end
  if carried or oldRuns or await then
    print("|cffffd100StatCap:|r StatCoach is now called StatCap."
      .. (carried and " Your settings came along." or "")
      .. (await and " Type /reload to bring your settings along."
          or oldRuns and " Type /reload to finish the switch." or ""))
  end
  ns.oldName = { carried = carried, oldRan = oldRuns, firstRun = firstRun, await = await }   -- read by /stc dump
end

------------------------------------------------------------------------
-- Events + init
------------------------------------------------------------------------
local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_ENTERING_WORLD")
ev:RegisterEvent("PLAYER_LEVEL_UP")
ev:RegisterEvent("CHARACTER_POINTS_CHANGED")
ev:RegisterEvent("PLAYER_EQUIPMENT_CHANGED")
ev:RegisterEvent("COMBAT_RATING_UPDATE")
if not RETAIL then pcall(ev.RegisterEvent, ev, "ACTIVE_TALENT_GROUP_CHANGED") end   -- dual spec
if RETAIL then ev:RegisterEvent("PLAYER_SPECIALIZATION_CHANGED") end  -- retail spec swaps
-- Mists: spec swaps too. pcall, as for Forever: an unknown event is an error.
if MISTS then pcall(ev.RegisterEvent, ev, "PLAYER_SPECIALIZATION_CHANGED") end
-- Forever: skill-ups move the bars. pcall because registering an event the client
-- does not know is an error, and the event list of that client is not published.
if FOREVER then
  pcall(ev.RegisterEvent, ev, "SKILL_LINES_CHANGED")
  pcall(ev.RegisterEvent, ev, "UPDATE_SHAPESHIFT_FORM")   -- a druid's line follows Bear and Cat Form
  pcall(ev.RegisterEvent, ev, "TRAIT_CONFIG_UPDATED")     -- the talent points decide the tree
  pcall(ev.RegisterEvent, ev, "PLAYER_TALENT_UPDATE")
  pcall(ev.RegisterEvent, ev, "TRAIT_TREE_CURRENCY_INFO_UPDATED")   -- the trees' spent counts
  pcall(ev.RegisterEvent, ev, "ACTIVE_COMBAT_CONFIG_CHANGED")       -- another saved talent setup
end
if ns.ERA then
  pcall(ev.RegisterEvent, ev, "SKILL_LINES_CHANGED")
  pcall(ev.RegisterEvent, ev, "UPDATE_SHAPESHIFT_FORM")   -- a feral druid's list follows bear form
end
if not RETAIL and not MISTS and not FOREVER then
  pcall(ev.RegisterEvent, ev, "UPDATE_SHAPESHIFT_FORM")   -- stance and form tell a tank from a damage dealer
  pcall(ev.RegisterEvent, ev, "PLAYER_TALENT_UPDATE")
end
-- Shift pressed over an item already on screen: the reckoning joins the tooltip that is up.
pcall(ev.RegisterEvent, ev, "BAG_UPDATE_DELAYED")           -- the panel lists the upgrades in the bags
pcall(ev.RegisterEvent, ev, "PLAYER_REGEN_ENABLED")         -- ... and reads them again when a fight is over
if pcall(ev.RegisterEvent, ev, "MODIFIER_STATE_CHANGED") then
  ns.OnModifier = function()
    local tt = GameTooltip
    if tt and tt:IsShown() and tt.scLink and tt.scR then ns.AddWhy(tt, tt.scR, tt.scLink, true) end
  end
end
ev:SetScript("OnEvent", function(_, event, arg1)
  if event == "MODIFIER_STATE_CHANGED" then
    if ns.OnModifier then ns.OnModifier() end
    return
  end
  UI.hoverLink = nil         -- the item under the mouse is judged anew after any change
  if event == "PLAYER_REGEN_ENABLED" then     -- a fight is over: the bag list may be read again, nothing more
    ns.bagListDirty = true
    if UI.frame then ScheduleRefresh() end
    return
  end
  ns.bagListDirty = true     -- a bag, the gear or the character changed: the list of upgrades is read again
  -- a new level, a talent, a spec or a new world can change what an item's tooltip says to this
  -- character; a rating, a gear swap, a bag or a skill point cannot (the link is the same item)
  if event ~= "COMBAT_RATING_UPDATE" and event ~= "PLAYER_EQUIPMENT_CHANGED" and event ~= "BAG_UPDATE_DELAYED"
     and event ~= "SKILL_LINES_CHANGED" and event ~= "UPDATE_SHAPESHIFT_FORM" and event ~= "PLAYER_REGEN_ENABLED"
     and ns.Forget then
    ns.Forget()
  end
  if FOREVER and event ~= "ADDON_LOADED" and event ~= "COMBAT_RATING_UPDATE" then ns.foreverTalents = nil end
  if event == "ADDON_LOADED" and arg1 == ADDON then
    ns.TakeOverOldName()
    StatCapDB = StatCapDB or {}
    local db = StatCapDB
    db.badges = db.badges or {}   -- per-surface badge switches; absent = on
    -- Diagnostics are for reading once, not for living in the database. Both
    -- /stc stats and /stc globals write a snapshot; drop it at the next login so
    -- a debugging session cannot quietly leave 20 KB behind forever.
    db.statCheck, db.globals, db.panelDump = nil, nil, nil
    db.locked = nil   -- window lock removed in 1.1.15; drop the leftover key
    db.point = db.point or "CENTER"; db.x = db.x or 0; db.y = db.y or 0
    if db.contextMode ~= "leveling" and db.contextMode ~= "preraid" and db.contextMode ~= "endgame" then
      db.contextMode = nil  -- let Resolve() pick by level
    end
    if db.shown == nil then db.shown = true end
    if db.tooltip == nil then db.tooltip = true end
    if db.bagBadge == nil then db.bagBadge = true end
    if db.scale == nil then db.scale = 1 end
    if db.armorStrict == nil then db.armorStrict = false end
    if db.iconSize == nil then db.iconSize = 14 end
    if db.badgeSize == nil then db.badgeSize = 18 end
    BuildUI()
    CreateMinimapButton()
    if not db.shown then UI.frame:Hide() end
    Refresh()
    SetupBaganatorBadge()
    atlasHooked = SetupAtlasLootBadges()
    ns.SetupBagAddonBadges()
    ns.SetupLoadOnDemandBadges()
  elseif UI.frame then
    SetupBaganatorBadge()   -- retry until Baganator's API is available
    if not atlasHooked then atlasHooked = SetupAtlasLootBadges() end
    if event == "ADDON_LOADED" then   -- a bag addon or one of Blizzard's own windows arrived
      ns.SetupBagAddonBadges()
      ns.SetupLoadOnDemandBadges()
    end
    ScheduleRefresh()
  end
end)

------------------------------------------------------------------------
-- Slash
------------------------------------------------------------------------
-- Public, for GearCoach: "what should this slot be enchanted with?" Answers for
-- the character's LIVE role (talents), which is the enchant you would actually
-- buy right now. Returns name, sourceText-or-nil; nil for slots with no enchant.
function StatCap_EnchantFor(slot)
  local role = curCtx and curCtx.role
  if not role or RETAIL then return nil end
  for _, e in ipairs((D.ENCHANTS or {})[role] or {}) do
    if e.slot == slot then
      return e.ench, e.vendor and e.vendor.where or nil
    end
  end
  return nil
end
-- GearCoach 1.9 asks by the name from before the rename.
StatCoach_EnchantFor = StatCap_EnchantFor

-- /stc dump: write what the panel shows RIGHT NOW into SavedVariables - every line,
-- every bar with its text, fill and colour, and where each one sits - so wording and
-- layout can be read off disk after a /reload and held against the numbers the game
-- reports, instead of from a screenshot. Works on every flavor; shows nothing.
local function DumpPanel()
  if not UI.frame then return end
  Refresh()
  local function text(fs)
    if fs and fs.GetText and fs:IsShown() then return fs:GetText() end
    return nil
  end
  local function box(o)   -- where it sits, to catch text running into text
    if not (o and o.GetTop and o:GetTop()) then return nil end
    return { top = math.floor(o:GetTop() + 0.5), bottom = math.floor(o:GetBottom() + 0.5),
             left = math.floor(o:GetLeft() + 0.5), right = math.floor(o:GetRight() + 0.5) }
  end
  local function sec(v) return (issecretvalue and issecretvalue(v)) and true or false end
  local _, class = UnitClass("player")
  local d = {
    when = date("%Y-%m-%d %H:%M:%S"),
    flavor = FOREVER and "forever" or (MISTS and "mists") or (ns.ERA and "era") or (RETAIL and "retail" or "classic"),
    class = class, level = UnitLevel("player"),
    frame = box(UI.frame), frameShown = UI.frame:IsShown() and true or false,
    inCombat = UnitAffectingCombat("player") and true or false,
    specWhy = ns.specKept and (ns.specKept.spec .. " (" .. ns.specKept.key .. ", " .. ns.specKept.why .. ")") or nil,
    secret = {   -- which sheet inputs the game hides from addons right now (true = secret)
      hitRating = sec(safe(GetCombatRatingBonus, CR_HIT_MELEE)), meleeHit = sec(safe(GetHitModifier)),
      rangedHit = sec(safe(GetRangedHitModifier)), spellHit = sec(safe(GetSpellHitModifier)),
      crit = sec(safe(GetCritChance)), rangedCrit = sec(safe(GetRangedCritChance)), spellCrit = sec(safe(GetSpellCritChance)),
    },
    info = text(UI.info), now = text(UI.nowLine), nowBox = box(UI.nowLine),
    hitHeader = text(UI.fvHitHeader), capHeader = text(UI.capHeader), prioHeader = text(UI.prioHeader),
    lines = {}, bars = {},
  }
  for i = 1, PRIO_MAX do
    local t = text(UI.prio[i])
    if t then d.lines[#d.lines + 1] = { text = t, box = box(UI.prio[i]) } end
  end
  for i = 1, BAR_MAX do
    local b = UI.bars[i]
    if b and b:IsShown() then
      local r, g, bl = b.bar:GetStatusBarColor()
      d.bars[#d.bars + 1] = {
        label = b.label:GetText(), value = b.val:GetText(), fill = b.bar:GetValue(),
        color = string.format("%.2f,%.2f,%.2f", r or 0, g or 0, bl or 0),
        labelCut = (b.label.IsTruncated and b.label:IsTruncated()) and true or false,
        box = box(b),
      }
    end
  end
  if MISTS then
    local function v(fn, ...) local ok, a, b, c = pcall(fn, ...); if ok then return { a, b, c } end end
    local util = rawget(_G, "PaperDollFrameUtil")
    d.raw = {
      interface = select(4, GetBuildInfo()),
      spec = v(GetSpecializationInfo, (safe(GetSpecialization)) or 0),
      hitRatingMelee = v(GetCombatRating, CR_HIT_MELEE), hitBonusMelee = v(GetCombatRatingBonus, CR_HIT_MELEE),
      hitRatingRanged = v(GetCombatRating, CR_HIT_RANGED), hitBonusRanged = v(GetCombatRatingBonus, CR_HIT_RANGED),
      hitRatingSpell = v(GetCombatRating, CR_HIT_SPELL), hitBonusSpell = v(GetCombatRatingBonus, CR_HIT_SPELL),
      expRating = v(GetCombatRating, CR_EXPERTISE), expBonus = v(GetCombatRatingBonus, CR_EXPERTISE),
      hitModifier = v(GetHitModifier), spellHitModifier = v(GetSpellHitModifier),
      expertise = v(GetExpertise), expertisePercent = rawget(_G, "GetExpertisePercent") and v(GetExpertisePercent),
      spirit = v(UnitStat, "player", 5),
      sheetMissMelee = rawget(_G, "GetMeleeMissChance") and v(GetMeleeMissChance, 3, true),
      sheetMissSpell = rawget(_G, "GetSpellMissChance") and v(GetSpellMissChance, 3),
      constantsLoaded = (type(util) == "table" and type(util.Constants) == "table") and true or false,
    }
  end
  if ns.ERA then
    -- Every return, as text, so a nil in the middle cannot cut the list short
    local function v(fn, ...)
      local r = { pcall(fn, ...) }
      if not r[1] then return { error = tostring(r[2]) } end
      local out = {}
      for i = 2, 9 do out[#out + 1] = tostring(r[i]) end
      return out
    end
    -- Talents with points in them, and every tooltip line on the gear that speaks of
    -- hit or skill: the two things the game's hit numbers may or may not include.
    local talents = {}
    for tab = 1, 3 do
      for i = 1, tonumber((safe(GetNumTalents, tab))) or 0 do
        local ok, name, _, tier, col, rank, maxRank = pcall(GetTalentInfo, tab, i, false, false, ns.TalentGroup())
        if ok and rank and rank > 0 then
          talents[#talents + 1] = string.format("%d/%d %s tier %s col %s %s/%s", tab, i, tostring(name),
            tostring(tier), tostring(col), tostring(rank), tostring(maxRank))
        end
      end
    end
    local gear = {}
    for slot = 1, 18 do
      local link = GetInventoryItemLink("player", slot)
      if link then
        local lines = {}
        scanTip:SetOwner(UIParent, "ANCHOR_NONE")
        scanTip:ClearLines()
        if pcall(scanTip.SetHyperlink, scanTip, link) then
          for i = 2, scanTip:NumLines() do
            local fs = _G["StatCapScanTipTextLeft" .. i]
            local t = fs and fs:GetText()
            if t and (t:lower():find("hit") or t:lower():find("skill")) then lines[#lines + 1] = t end
          end
        end
        gear[#gear + 1] = { slot = slot, link = link, lines = lines }
      end
    end
    local spellCrit = {}
    for school = 2, 7 do spellCrit[school - 1] = tostring(safe(GetSpellCritChance, school)) end
    d.raw = {
      interface = select(4, GetBuildInfo()),
      season = C_Seasons and v(C_Seasons.GetActiveSeason), form = v(GetShapeshiftFormID),
      talentGroup = ns.TalentGroup(),
      tabs = { v(GetTalentTabInfo, 1, false, false, ns.TalentGroup()), v(GetTalentTabInfo, 2, false, false, ns.TalentGroup()),
               v(GetTalentTabInfo, 3, false, false, ns.TalentGroup()) },
      hitModifier = v(GetHitModifier), spellHitModifier = v(GetSpellHitModifier),
      rangedHitModifier = rawget(_G, "GetRangedHitModifier") and v(GetRangedHitModifier) or "absent",
      attackBothHands = v(UnitAttackBothHands, "player"), rangedAttack = v(UnitRangedAttack, "player"),
      defense = v(UnitDefense, "player"), crit = v(GetCritChance), rangedCrit = v(GetRangedCritChance),
      spellCrit = spellCrit, talents = talents, gear = gear,
    }
  end
  if FOREVER then
    -- What an item gives us to score on this engine: the ITEM_MOD_* stats the API
    -- returns, its tooltip lines, its level and DPS - for everything worn and carried.
    -- Forever's verdict line will stand on this reading (2 Oct 2026). A secret value
    -- is written as the word, never the value.
    local function sec(x)
      if issecretvalue and issecretvalue(x) then return "<secret>" end
      return x
    end
    local getStats = (C_Item and C_Item.GetItemStats) or GetItemStats
    local getInstant = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
    local getLevel = (C_Item and C_Item.GetDetailedItemLevelInfo) or GetDetailedItemLevelInfo
    local getLink = (C_Container and C_Container.GetContainerItemLink) or GetContainerItemLink
    local getSlots = (C_Container and C_Container.GetContainerNumSlots) or GetContainerNumSlots
    local items = {}
    local function add(where, link)
      if type(link) ~= "string" or #items >= 40 then return end
      local stats = {}
      local ok, t = pcall(getStats, link)
      if ok and type(t) == "table" then
        for k, v in pairs(t) do
          local okK, key = pcall(tostring, k)
          stats[okK and key or "?"] = sec(v)
        end
      else stats.error = tostring(t) end
      local lines = {}
      scanTip:SetOwner(UIParent, "ANCHOR_NONE")
      scanTip:ClearLines()
      if pcall(scanTip.SetHyperlink, scanTip, link) then
        for i = 1, math.min(scanTip:NumLines(), 16) do
          local fs = _G["StatCapScanTipTextLeft" .. i]
          local text = fs and fs:GetText()
          if text then lines[#lines + 1] = sec(text) end
        end
      end
      local okI, _, _, _, equipLoc, _, classID, subID = pcall(getInstant, link)
      local okL, ilvl = pcall(getLevel, link)
      items[#items + 1] = { where = where, link = link, equipLoc = okI and equipLoc or nil,
        classID = okI and classID or nil, subID = okI and subID or nil,
        ilvl = okL and sec(ilvl) or nil, dps = getWeaponDPS(link), stats = stats, lines = lines }
    end
    for slot = 1, 18 do add("slot" .. slot, GetInventoryItemLink("player", slot)) end
    for bag = 0, 4 do
      for s = 1, tonumber(safe(getSlots, bag)) or 0 do add("bag" .. bag .. "/" .. s, safe(getLink, bag, s)) end
    end
    local t = ns.ForeverTalentPoints(true)
    local pc, ps, _, detected = ns.ForeverPick()
    local scores = {}
    for _, it in ipairs(items) do
      local r = ns.ForeverEvalItem(it.link)
      if r then
        scores[#scores + 1] = string.format("%s: delta %.2f, %.1f%% overall%s", r.name, r.delta, r.share,
          r.pct and "" or " (empty slot)")
      end
    end
    -- what the percents are a share of: the character, split into worn gear and own stats
    local total, gearPart, ownPart
    if ns.fvSd then total, gearPart, ownPart = ns.ForeverCharTotal(ns.fvSd) end
    d.raw = { interface = select(4, GetBuildInfo()), project = WOW_PROJECT_ID,
              getItemStats = getStats and "present" or "absent", items = items,
              talents = { configID = t.configID, activeConfigID = t.activeConfigID, group = t.group, treeID = t.treeID, nodes = t.nodes, missing = t.missing,
                          pts = t.pts, source = t.source, byGroup = t.byGroup, byName = t.byName,
                          groups = t.groups, noNames = t.noNames, unmatched = t.unmatched, bought = t.talents,
                          pick = (pc or "?") .. " / " .. (ps or "none"), detected = detected },
              verdicts = scores, character = total and { total = total, gear = gearPart, own = ownPart } or nil }
  end
  do
    -- Every client (Forever too since 19 Dec 2026; 1.3.0 for the rest): the verdict on everything
    -- carried, and the whole character its percent is a share of - so one dump on real gear shows
    -- whether the steps sit right, and a number seen in the game can be counted again.
    local getLink = (C_Container and C_Container.GetContainerItemLink) or GetContainerItemLink
    local getSlots = (C_Container and C_Container.GetContainerNumSlots) or GetContainerNumSlots
    local verdicts = {}
    for bag = 0, 4 do
      for slot = 1, tonumber(safe(getSlots, bag)) or 0 do
        local link = safe(getLink, bag, slot)
        local r = type(link) == "string" and #verdicts < 60 and evalItem(link)
        if r then
          verdicts[#verdicts + 1] = string.format("bag%d/%d %s: delta %.1f, %s%% overall%s%s", bag, slot,
            r.name or "?", r.delta or 0, tostring(r.share), r.pct and "" or " (empty slot)",
            (r.pctGemmed and r.pctGemmed ~= r.pct) and (", gemmed " .. r.pctGemmed .. "%") or "")
        end
      end
    end
    local total
    if FOREVER or ns.ERA then
      -- Forever's engine: the total split into worn gear and own stats, the list it judged by,
      -- what 1% of a chance may cost, and each worn item's points
      local t, gearPart, ownPart
      if ns.fvSd then t, gearPart, ownPart = ns.ForeverCharTotal(ns.fvSd) end
      local pc, ps = (FOREVER and ns.ForeverPick or ns.EraPick)()
      local cap = ns.fvSd and ns.fvTotal and ns.fvTotal.cap
      local worn = {}
      for slot = 1, 18 do
        local link = ns.fvSd and slot ~= 4 and GetInventoryItemLink("player", slot)
        if link then
          worn[#worn + 1] = string.format("slot%d %s: %.2f", slot, GetItemInfo(link) or link,
            ns.ForeverItemScore(link, ns.fvSd, nil, nil, slot == 17, cap, nil, nil, ns.fvTotal and ns.fvTotal.heads))
        end
      end
      -- hit valued against its cap stands apart from the items: one line per cap, the worn gear's hit together
      for stat, pts in pairs(ns.fvTotal and ns.fvTotal.capped or {}) do
        local b = ns.fvTotal.heads[stat]
        worn[#worn + 1] = string.format("slot0 %s against its cap (%+.1f%% from it): %.2f", stat, b.x0, pts)
      end
      total = { total = t, gear = gearPart, own = ownPart, cap = cap, worn = worn,
                pick = (pc or "?") .. " / " .. (ps or "none"),
                judging = ns.fvSd and "yes" or "no (no list of your own class, or Season of Discovery)" }
    elseif MISTS then
      -- the total split into worn gear and own stats, the spec it judged by, and each cap
      -- with the rating still missing (negative: past it)
      local ctx = Whole.mistsCtx()
      local t, gearPart, ownPart
      if ctx then t, gearPart, ownPart = Whole.mistsTotal(ctx) end
      local caps = {}
      for _, b in ipairs(ctx and ctx.buckets or {}) do
        caps[#caps + 1] = string.format("%s: %s%% of %s%%, %s", table.concat(b.stats, "+"), tostring(b.cur),
          tostring(b.cap), b.head and string.format("%.0f rating to go", b.head) or "rating per % unknown")
      end
      total = { total = t, gear = gearPart, own = ownPart, spec = ctx and ctx.spec, caps = caps,
                judging = ctx and "yes" or "no (no specialization)" }
    elseif RETAIL then
      local sd = retailSpecSD()
      total = sd and Whole.retail(sd)
    elseif curCtx.role then
      total = CharTotalScore(curCtx.role, curCtx.weights or {}, ReadStats())
    end
    d.whole = { verdicts = verdicts, character = total }
    -- TBC and Mists: each worn item's points, as Forever's dump has them in character.worn, so
    -- a number seen in the game can be counted again (CoachProbe/regn_efter.py). On Mists the
    -- stats that fill a cap are not in an item's own points: they are valued together.
    if MISTS or (curCtx.role and not (FOREVER or ns.ERA or RETAIL)) then
      local ctx = MISTS and Whole.mistsCtx()
      local role, weights, s = curCtx.role, curCtx.weights or {}, (not MISTS) and ReadStats() or nil
      local worn = {}
      for slot = 1, 18 do
        local link = slot ~= 4 and GetInventoryItemLink("player", slot)
        local pts
        if link and MISTS then pts = ctx and Whole.mistsScore(ctx, link, Whole.mistsStats(link), slot == 17)
        elseif link then pts = scoreItem(link, role, weights, s, false, slot == 17) end
        if pts then worn[#worn + 1] = string.format("slot%d %s: %.2f", slot, GetItemInfo(link) or link, pts) end
      end
      d.whole.worn = worn
      d.whole.role, d.whole.strikes = (not MISTS) and role or nil, (not MISTS) and curCtx.strikes or nil
    end
  end
  d.oldName = ns.oldName
  if next(ns.faults) ~= nil then d.faults = ns.faults end
  StatCapDB.panelDump = d
  print("|cffffd100StatCap|r: panel written (" .. #d.bars .. " bars, " .. #d.lines .. " lines) - /reload saves it to disk.")
end

-- /statcoach is the command from before the rename. It still answers, so a habit
-- or a macro does not stop working on the day the name changed.
SLASH_STATCAP1 = "/statcap"
SLASH_STATCAP2 = "/stc"
SLASH_STATCAP3 = "/statcoach"
SlashCmdList["STATCAP"] = function(msg)
  msg = (msg or ""):lower():gsub("%s+", "")
  if msg == "dump" then
    DumpPanel()
  elseif msg == "reset" then
    StatCapDB.point, StatCapDB.x, StatCapDB.y = "CENTER", 0, 0
    if UI.frame then UI.frame:ClearAllPoints(); UI.frame:SetPoint("CENTER") end
    print("|cffffd100StatCap|r: position reset.")
  elseif msg == "leveling" then
    StatCapDB.leveling = (StatCapDB.leveling == false) and nil or false
    print("|cffffd100StatCap|r: below the level cap your class's leveling list "
      .. (StatCapDB.leveling == false and "is off - the level-60 list judges." or "judges (AUTO only)."))
    if Refresh then Refresh() end
  elseif msg == "why" then
    local nxt = { shift = "always", always = "off", off = "shift" }
    StatCapDB.why = nxt[StatCapDB.why or "shift"]
    if StatCapDB.why == "shift" then StatCapDB.why = nil end
    print("|cffffd100StatCap|r: what an upgrade is made of shows "
      .. (({ always = "on every upgrade", off = "never" })[StatCapDB.why or ""] or "while you hold Shift") .. ".")
  elseif msg == "order" then
    -- /stc order: back to the guide's order for the list the panel shows (the button does the same)
    ns.OwnReset()
    print("|cffffd100StatCap|r: the guide's order stands again for this specialization.")
  elseif msg == "bags" then
    if StatCapDB.bagList == false then StatCapDB.bagList = nil else StatCapDB.bagList = false end
    print("|cffffd100StatCap|r: the panel " .. (StatCapDB.bagList == false and "no longer lists" or "lists")
      .. " the upgrades in your bags.")
    if Refresh then Refresh() end
  elseif msg == "down" then
    if StatCapDB.down == false then StatCapDB.down = nil else StatCapDB.down = false end
    print("|cffffd100StatCap|r: an item that is no upgrade "
      .. (StatCapDB.down == false and "gets no line." or "says so in grey (\"Not an upgrade\")."))
  elseif msg == "tooltip" then
    StatCapDB.tooltip = not StatCapDB.tooltip
    print("|cffffd100StatCap|r: tooltip verdict " .. (StatCapDB.tooltip and "ON" or "OFF") .. ".")
  elseif msg == "bag" then
    SetupBaganatorBadge()
    print("|cffffd100StatCap|r bag badge: " .. (UI.bagStatus or "not attempted yet"))
  elseif msg == "caps" then
    print("|cffffd100StatCap|r cap tooltips: " .. tostring(UI.capRowsHooked or "not active (retail has no caps)"))
  elseif msg == "stats" then
    -- Reads every equipped item TWICE: once with the patterns built from this
    -- client's own wordings, once with the old hand-written English ones. On an
    -- English client the two must agree on every number - that is the whole
    -- proof that the rewrite did not change what anyone already sees. Any red
    -- line is a pattern that lost or gained something, and says which stat.
    -- Written to SavedVariables as well as printed. Chat output cannot be read
    -- back off disk, and asking anyone to retype thirty numbers off a screenshot
    -- is how transcription errors get mistaken for bugs.
    local report = { at = date("%c"), locale = GetLocale(), build = select(1, GetBuildInfo()), lines = {} }
    -- Same lookup the aura check uses, recorded so the id can be confirmed too.
    -- Retail removed the GetSpellInfo global in 12.0 and C_Spell.GetSpellInfo
    -- hands back a table; TBC still has the old one. Prefer the new, fall
    -- back to the old, and never call a nil (9 Sep 2026 migration scan).
    local function spellName(id)
      if C_Spell and C_Spell.GetSpellInfo then
        local info = C_Spell.GetSpellInfo(id)
        return info and info.name
      end
      return GetSpellInfo and GetSpellInfo(id)
    end
    report.heroicPresence = tostring(spellName(HEROIC_PRESENCE))
    report.inspiringPresence = tostring(spellName(INSPIRING_PRESENCE))
    local diffs = 0
    report.patternCount = #PARSE_LOCALE
    print("|cffffd100StatCap|r stat patterns (from client wordings | old English):")
    for slot = 1, 18 do
      local link = GetInventoryItemLink("player", slot)
      if link then
        local a = statTableFromTooltip(link, PARSE_LOCALE)
        local b = statTableFromTooltip(link, PARSE)
        local keys, diff = {}, false
        for k in pairs(a) do keys[k] = true end
        for k in pairs(b) do keys[k] = true end
        local bits = {}
        for k in pairs(keys) do
          local x, y = a[k] or 0, b[k] or 0
          -- __socketColors is a TABLE of colour counts, not a number, and
          -- this loop compares and prints numbers: an equipped item with an
          -- empty socket crashed the whole report on "concatenate a table".
          -- Reached first on retail (9 Sep 2026) once the GetSpellInfo call
          -- above stopped failing ahead of it; TBC had the same hole.
          if type(x) == "number" and type(y) == "number" then
            if x ~= y then diff = true end
            bits[#bits + 1] = k .. " " .. x .. "|" .. y .. (x ~= y and " <<" or "")
          end
        end
        table.sort(bits)
        if diff then diffs = diffs + 1 end
        local row = (GetItemInfo(link) or link) .. "  " .. table.concat(bits, ", ")
        report.lines[#report.lines + 1] = (diff and "DIFF " or "same ") .. row
        print((diff and "|cffff8080" or "|cff88cc88") .. row .. "|r")
      end
    end
    report.diffCount = diffs
    StatCapDB.statCheck = report
    print(("green = the two agree, red = they differ (<< marks the stat). %d of %d items differ.")
      :format(diffs, #report.lines))
    print("Saved to StatCapDB.statCheck - /reload writes it to disk.")
  elseif msg == "globals" then
    -- The tooltip has to stay the stat source on this client, so the way to make
    -- it speak other languages is to build its patterns from the game's OWN
    -- wordings. This captures them; it is the input to that rewrite, not part of
    -- it. Harmless to run, writes nothing but a record of what the client says.
    local out = { at = date("%c"), locale = GetLocale(),
                  build = select(1, GetBuildInfo()), strings = {} }
    for k, v in pairs(_G) do
      if type(k) == "string" and type(v) == "string"
         and (k:find("^ITEM_MOD_") or k:find("^EMPTY_SOCKET") or k:find("^STAT_")) then
        out.strings[k] = v
      end
    end
    for _, k in ipairs({ "DPS_TEMPLATE", "ARMOR", "RESISTANCE0_NAME", "ITEM_SOCKET_BONUS",
                         "ITEM_SET_BONUS", "ITEM_SET_NAME", "SHIELD_BLOCK", "BLOCK_CHANCE",
                         "ITEM_SPELL_TRIGGER_ONEQUIP", "ITEM_SPELL_TRIGGER_ONUSE" }) do
      local v = rawget(_G, k)
      if type(v) == "string" then out.strings[k] = v end
    end
    local n = 0
    for _ in pairs(out.strings) do n = n + 1 end
    StatCapDB.globals = out
    print(("|cffffd100StatCap|r: captured %d wordings to StatCapDB.globals - /reload writes it to disk."):format(n))
  elseif msg == "armor" then
    StatCapDB.armorStrict = not StatCapDB.armorStrict
    print("|cffffd100StatCap|r: off-type armor is now "
      .. (StatCapDB.armorStrict and "HIDDEN (strict filter)" or "shown with a scoring penalty (default)") .. ".")
  elseif msg:match("^icon") then
    -- msg has whitespace stripped, so "/stc icon 20" arrives as "icon20"
    local n = tonumber(msg:match("^icon(%d+)$"))
    if n then
      StatCapDB.iconSize = math.max(10, math.min(30, n))
      print("|cffffd100StatCap|r: upgrade icon size set to " .. StatCapDB.iconSize .. ".")
    else
      print("|cffffd100StatCap|r: icon size is " .. (StatCapDB.iconSize or 14)
        .. ". Use /stc icon 10-30 (default 14).")
    end
  elseif msg:match("^badge") then
    local n = tonumber(msg:match("^badge(%d+)$"))
    if n then
      StatCapDB.badgeSize = math.max(10, math.min(30, n))
      wipe(bagCache)
      print("|cffffd100StatCap|r: bag badge size set to " .. StatCapDB.badgeSize
        .. " (reopen your bags to see it).")
    else
      print("|cffffd100StatCap|r: bag badge size is " .. (StatCapDB.badgeSize or 18)
        .. ". Use /stc badge 10-30 (default 18).")
    end
  elseif msg == "calib" then
    StatCapDB.calib = not StatCapDB.calib
    local n = StatCapDB.pctlog and #StatCapDB.pctlog or 0
    print("|cffffd100StatCap|r: percent calibration logging "
      .. (StatCapDB.calib and "ON" or "OFF") .. " (" .. n .. " verdicts on file"
      .. (n >= 500 and " - FULL" or "") .. "). /reload writes to disk.")
  elseif msg == "calibwipe" then
    StatCapDB.pctlog, StatCapDB.calib = nil, nil
    print("|cffffd100StatCap|r: calibration log deleted.")
  elseif msg == "minimap" then
    StatCap_ToggleMinimap()
  elseif UI.frame and UI.frame:IsShown() then
    UI.hideAll()
  elseif UI.frame then
    UI.frame:Show(); StatCapDB.shown = true; Refresh()
  end
end
