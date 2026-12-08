-- The Golden Thugget: Comm — addon messaging that works regardless of where players stand.
--   GUILD / GROUP (party or raid) are broadcast routes. "Everyone" tables are a guild
--   message plus a whisper to each player who has checked in with the house (Host.lua).
--   Direct messages go over Battle.net game data when the target is a BNet friend
--   (works cross-realm), otherwise addon WHISPER (same or connected realm).
local _, ns = ...
if ns.skip then return end
local Comm = {}
ns.Comm = Comm

local PREFIX = "GoldThugget"
Comm.PREFIX = PREFIX
local MAXLEN = 250          -- hard limit is 255
-- Pacing: a byte budget like ChatThrottleLib's long-standing safe defaults
-- (800 bytes a second, 4000-byte burst). /gt speedtest on WoW Forever (v3.14.2)
-- showed no client throttle at 30-message bursts or 3/s, so the old 1 message a
-- second was the bottleneck. A full-size message costs ~300, a small one ~80.
local CAP, REFILL = 4000, 800
local OVERHEAD = 40 -- per message, as ChatThrottleLib counts it
local function cost(item) return #item.msg + #PREFIX + OVERHEAD end

-- Two queues: game messages first, lobby chatter (announcements, seat lists,
-- ledger posts) only when there's room, so a busy lobby never delays a roll.
local queue, lowQueue = {}, {}
local tokens = CAP
local lastRefill = 0

---------------------------------------------------------------------------
-- Sending
---------------------------------------------------------------------------
local function inLockdown()
	return C_ChatInfo.InChatMessagingLockdown and C_ChatInfo.InChatMessagingLockdown()
end

local THROTTLED = {}
if Enum and Enum.SendAddonMessageResult then
	local E = Enum.SendAddonMessageResult
	if E.AddonMessageThrottle then THROTTLED[E.AddonMessageThrottle] = true end
	if E.ChannelThrottle then THROTTLED[E.ChannelThrottle] = true end
end

-- who we've addon-whispered lately (name -> time). WoW answers a whisper to
-- someone offline with "No player named 'X' is currently playing." in chat;
-- for our own addon whispers that line is noise, so it's filtered (below).
local whispered = {}
Comm.offline = {} -- name -> when WoW last told us they're offline

local function rawSend(item)
	if item.chat == "WHISPER" and item.target then whispered[item.target] = GetTime() end
	if item.bnid then
		local ok = pcall(BNSendGameData, item.bnid, PREFIX, item.msg)
		return true -- either sent or not retryable
	end
	local ok, res = pcall(C_ChatInfo.SendAddonMessage, PREFIX, item.msg, item.chat, item.target)
	if ok and THROTTLED[res] then return false end -- retry later
	return true
end

local function pump()
	local now = GetTime()
	tokens = math.min(CAP, tokens + (now - lastRefill) * REFILL)
	lastRefill = now
	if inLockdown() then return end
	while true do
		local q = (#queue > 0 and queue) or (#lowQueue > 0 and lowQueue)
		if not q or tokens < cost(q[1]) then break end
		local c = cost(q[1])
		if rawSend(q[1]) then
			table.remove(q, 1)
			tokens = tokens - c
		else
			tokens = 0
			break
		end
	end
end

local partSeq = 0
local function enqueue(msg, chat, target, bnid, low)
	local queue = low and lowQueue or queue
	-- a resend of something still waiting to go out adds nothing (retries pile up when busy)
	for _, it in ipairs(queue) do
		if it.whole == msg and it.target == target and it.chat == chat and it.bnid == bnid then return pump() end
	end
	if #msg <= MAXLEN then
		queue[#queue + 1] = { msg = msg, whole = msg, chat = chat, target = target, bnid = bnid }
	else
		partSeq = partSeq % 999 + 1
		local size = MAXLEN - 16
		local n = math.ceil(#msg / size)
		for i = 1, n do
			queue[#queue + 1] = {
				msg = ("~%d~%d~%d~"):format(partSeq, i, n) .. msg:sub((i - 1) * size + 1, i * size),
				chat = chat, target = target, bnid = bnid, whole = i == n and msg or nil,
			}
		end
	end
	pump()
end

---------------------------------------------------------------------------
-- Housekeeping
---------------------------------------------------------------------------
-- Versions before 3.29 kept everyone in a hidden chat channel. Custom channels are
-- unreliable on WoW Forever (they get stuck), so it's gone: step out if WoW still
-- has us in it.
function Comm:LeaveOldChannel()
	if not (GetChannelName and LeaveChannelByName) then return end
	local seen = {}
	for _, name in ipairs({ "GoldenThugget", ns.db.settings.channel or "GoldenThugget" }) do
		if not seen[name:lower()] then
			seen[name:lower()] = true
			local id = GetChannelName(name)
			if id and id > 0 then pcall(LeaveChannelByName, name) end
		end
	end
end

-- "No player named 'X' is currently playing.": X is offline. When our addon just
-- whispered X that line is noise (an offline house, a player who logged out), so
-- it's noted and kept out of chat.
local function initOffline()
	if not ERR_CHAT_PLAYER_NOT_FOUND_S then return end
	local pat = "^" .. ERR_CHAT_PLAYER_NOT_FOUND_S:gsub("[%^%$%(%)%.%[%]%*%+%-%?]", "%%%0"):gsub("%%s", "(.+)", 1) .. "$"
	local function ours(msg)
		if issecretvalue and issecretvalue(msg) then return end
		local who = type(msg) == "string" and msg:match(pat)
		if not who then return end
		local full = ns.Full(who)
		local t = whispered[who] or (full and whispered[full])
		if t and GetTime() - t < 15 then
			if full then Comm.offline[full] = GetTime() end
			return full or who
		end
	end
	ns.On("CHAT_MSG_SYSTEM", function(msg)
		local who = ours(msg)
		if who and Comm.onOffline then Comm.onOffline(who) end
	end)
	local add = ChatFrame_AddMessageEventFilter or (ChatFrameUtil and ChatFrameUtil.AddMessageEventFilter)
	if add then pcall(add, "CHAT_MSG_SYSTEM", function(_, _, msg) if ours(msg) then return true end end) end
end

---------------------------------------------------------------------------
-- Battle.net lookup (cross-realm direct messaging)
---------------------------------------------------------------------------
local bnCache, bnCacheTime = {}, -100

local function rebuildBN()
	wipe(bnCache)
	bnCacheTime = GetTime()
	if not (C_BattleNet and C_BattleNet.GetFriendNumGameAccounts and BNGetNumFriends) then return end
	local numFriends = BNGetNumFriends() or 0
	for i = 1, numFriends do
		local n = C_BattleNet.GetFriendNumGameAccounts(i) or 0
		for j = 1, n do
			local info = C_BattleNet.GetFriendGameAccountInfo(i, j)
			if info and info.isOnline and info.characterName and info.realmName
				and info.clientProgram == BNET_CLIENT_WOW
				and (not WOW_PROJECT_ID or not info.wowProjectID or info.wowProjectID == WOW_PROJECT_ID) then
				bnCache[info.characterName .. "-" .. ns.NormRealm(info.realmName)] = info.gameAccountID
			end
		end
	end
end

function Comm:FindBN(fullName)
	if ns.forever then return nil end -- one realm per ruleset: plain whispers reach everyone
	if GetTime() - bnCacheTime > 15 then rebuildBN() end
	return bnCache[fullName]
end

---------------------------------------------------------------------------
-- Public send API
---------------------------------------------------------------------------
-- Direct message to one player, anywhere.
function Comm:SendTo(msg, fullName, low)
	if not fullName or fullName == ns.me then return end
	local bnid = self:FindBN(fullName)
	if bnid then
		enqueue(msg, nil, nil, bnid, low)
	else
		enqueue(msg, "WHISPER", fullName, nil, low)
	end
end

-- how many messages are waiting (for the house window)
function Comm:Backlog() return #queue + #lowQueue end

-- roughly how long until everything waiting now has gone out
function Comm:BacklogSeconds()
	local bytes = 0
	for _, it in ipairs(queue) do bytes = bytes + cost(it) end
	for _, it in ipairs(lowQueue) do bytes = bytes + cost(it) end
	return math.max(0, bytes - tokens) / REFILL
end

-- Broadcast on a shared route. Returns false if the route isn't usable right now.
function Comm:SendRoute(msg, route, low)
	if route == "GUILD" then
		if not IsInGuild() then return false end
		enqueue(msg, "GUILD", nil, nil, low)
	elseif route == "GROUP" then
		local chat
		if LE_PARTY_CATEGORY_INSTANCE and IsInGroup(LE_PARTY_CATEGORY_INSTANCE) then chat = "INSTANCE_CHAT"
		elseif IsInRaid() then chat = "RAID"
		elseif IsInGroup() then chat = "PARTY" end
		if not chat then return false end
		enqueue(msg, chat, nil, nil, low)
	else
		return false
	end
	return true
end

function Comm:RouteAvailable(route)
	if route == "GUILD" then return IsInGuild() end
	if route == "GROUP" then return IsInGroup() or IsInRaid() end
	return true
end

---------------------------------------------------------------------------
-- Receiving
---------------------------------------------------------------------------
local parts = {}

local function deliver(sender, msg, via)
	if not sender or sender == ns.me then return end
	local seq, i, n, payload = msg:match("^~(%d+)~(%d+)~(%d+)~(.*)$")
	if seq then
		i, n = tonumber(i), tonumber(n)
		local key = sender .. "#" .. seq
		local buf = parts[key]
		if not buf then
			buf = { n = n, got = 0, t = GetTime() }
			parts[key] = buf
		end
		if not buf[i] then
			buf[i] = payload
			buf.got = buf.got + 1
		end
		if buf.got < buf.n then return end
		parts[key] = nil
		msg = table.concat(buf, "", 1, buf.n)
	end
	if Comm.handler then Comm.handler(sender, msg, via) end
end

function Comm:Init()
	C_ChatInfo.RegisterAddonMessagePrefix(PREFIX)
	lastRefill = GetTime()

	ns.On("CHAT_MSG_ADDON", function(prefix, msg, chatType, sender)
		if prefix ~= PREFIX then return end
		deliver(ns.Full(sender), msg, chatType)
	end)

	ns.On("BN_CHAT_MSG_ADDON", function(prefix, msg, chatType, gameAccountID)
		if prefix ~= PREFIX then return end
		local info = C_BattleNet and C_BattleNet.GetGameAccountInfoByID and C_BattleNet.GetGameAccountInfoByID(gameAccountID)
		if not (info and info.characterName and info.realmName) then return end
		deliver(info.characterName .. "-" .. ns.NormRealm(info.realmName), msg, "BN")
	end)

	ns.On("BN_FRIEND_INFO_CHANGED", function() bnCacheTime = -100 end)

	C_Timer.NewTicker(0.25, function()
		pump()
		local now = GetTime()
		for k, buf in pairs(parts) do
			if now - buf.t > 60 then parts[k] = nil end
		end
	end)

	initOffline()
	for _, t in ipairs({ 3, 12, 30 }) do C_Timer.After(t, function() Comm:LeaveOldChannel() end) end
end
