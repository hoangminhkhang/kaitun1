--[[
    Bee Swarm Kaitun v1.2-fixed - guide-aware progression (NO-UI test build)
    FIX: Luau 0.700 compile failed 'Out of local registers ... exceeded limit 200'
    at starTreatPendingCount (line 9785) - 201 top-level locals. Same fix as
    v1.6.3: the first 40 top-level helpers below are global `function` instead
    of `local function` (globals cost no local register; call sites unchanged).
    Also adds the boot print v1.2 never had, so Delta load can be confirmed.
    ANTI-LAG (1+2, ported from v1.6.3): (1) DescendantAdded events only
    enqueue - one worker drains max FixLagQueueBatch=150/tick, so sprinkler
    token floods no longer spike a single frame; token fast-path uses
    fastHideNode + FastHidden skip in optimizeObject. (2) Adaptive FPS:
    watchdog sets Runtime.FpsLow (2 low 5s-windows to enter, 2 good to
    leave) - re-hide interval x2 and scanner cadence floored at 0.5s while
    low. Both default ON via FixLagQueueBatch / FixLagAdaptive.
    Place: Bee Swarm Simulator (1537690962)

    Main flow:
      Tele reward map -> Claim hive -> redeem material codes -> buy gear per bee milestone
      -> buy hive slot -> buy/hatch Basic Egg -> farm/convert -> repeat until target.

    Parallel: auto-buy event bees at the Ticket Shop in order Tabby -> Photon ->
    Cobalt -> Crimson as soon as tickets suffice (see EventBeeSequence + EventBeeShop loop).

    Early-game build leans blue per BSS Game Guide: prioritize sprinkler,
    Bubble Wand when macroing, Bubble Mask and endgame material preservation.
]]

if game.PlaceId ~= 1537690962 then
    warn("[BSS Kaitun] Wrong game. Current PlaceId: " .. tostring(game.PlaceId))
    return
end

print("[BSS Kaitun] v1.2-fixed boot - file loaded, PlaceId=" .. tostring(game.PlaceId))

repeat task.wait() until game:IsLoaded()

local ENV = (getgenv and getgenv()) or _G
local SYN = rawget(ENV, "syn")
local GetThreadIdentity = rawget(ENV, "getthreadidentity")
    or rawget(ENV, "get_thread_identity")
    or (type(SYN) == "table" and SYN.get_thread_identity)
local SetThreadIdentity = rawget(ENV, "setthreadidentity")
    or rawget(ENV, "set_thread_identity")
    or (type(SYN) == "table" and SYN.set_thread_identity)
if ENV.__BSS_KAITUN and type(ENV.__BSS_KAITUN.Shutdown) == "function" then
    pcall(ENV.__BSS_KAITUN.Shutdown)
    task.wait(0.25)
end
if ENV.__BSS_BEAR_QUEST and type(ENV.__BSS_BEAR_QUEST.Shutdown) == "function" then
    pcall(ENV.__BSS_BEAR_QUEST.Shutdown)
    task.wait(0.2)
end

-- Older builds hid the game's ScreenGuis (hide-game-UI feature, removed).
-- Shutdown kills the old threads but the ALREADY-disabled ScreenGuis stay
-- off - restore every one of them at boot so the game UI always comes back.
do
    local restorePlayer = game:GetService("Players").LocalPlayer
    local deadline = os.clock() + 5
    while not (restorePlayer and restorePlayer:FindFirstChildOfClass("PlayerGui"))
        and os.clock() < deadline do
        task.wait(0.1)
        restorePlayer = game:GetService("Players").LocalPlayer
    end
    local playerGui = restorePlayer and restorePlayer:FindFirstChildOfClass("PlayerGui")
    if playerGui then
        local restored = 0
        for _, screen in ipairs(playerGui:GetChildren()) do
            if screen:IsA("ScreenGui") and not screen.Enabled then
                pcall(function() screen.Enabled = true end)
                restored += 1
            end
        end
        if restored > 0 then
            print("[BSS Kaitun] Restored " .. restored .. " ScreenGui(s) hidden by an older build")
        end
    end
end

-- ==========================================================================
--  USER SETTINGS - the keys players actually flip. One per line.
--  Everything below keeps safe internal defaults; no need to edit further.
-- ==========================================================================
local USER_DEFAULTS = {
    Enabled = true,
    AutoFarm = true,
    AutoConvert = true,
    AutoTokens = true,
    AutoQuest = true,
    AutoQuestFeedTasks = true,
    -- Cap for quest feeds whose task text has NO "feed N" number: never
    -- dump the whole stock in one call (burned piles of food into a bee).
    QuestFeedMaxBlindBatch = 10,
    AutoQuestJellyTasks = true,
    AutoQuestMobs = true,
    AutoTreatBees = true,
    AutoCompareAmulets = true,
    -- KEEP-OLD policy: an equipped amulet is never traded away for a new offer
    -- (comparison skipped while an amulet of that type is on). Free slot =
    -- still accepts. Set false to return to stat-comparison mode.
    AmuletKeepOld = true,
    AutoRJGiftedFarm = true,
    AutoRJUpgradeBasic = true,
    AutoStarTreat = true,
    AutoBuyStarTreat = true,
    AutoMeteor = true,
    AutoTriggerMeteor = true,
    AutoFarmMondoChick = true,
    AutoFarmLeaves = true,
    AutoFarmSparkles = true,
    AutoFarmFireflies = true,
    AutoFarmSprouts = true,
    AutoFarmVicious = true,
    AutoFarmViciousAlways = true,
    AutoMaterials = true,
    AutoBlender = true,
    AutoPlanters = true,
    AutoMaterialPlanters = true,
    AutoNectarCondenser = true,
    AutoClaimBadges = true,
    AutoWealthClock = true,
    AutoFreeToys = true,
    AutoProgression = true,
    AutoBuyHiveSlots = true,
    AutoBuyBasicEggs = true,
    AutoBuyEventBees = true,
    AutoClaimViciousBee = true,
    AutoHatchEventBees = true,
    AutoTeleRewards = true,
    AutoUnlockBlueHQ = true,
    AutoBuySprinklers = true,
    AutoBuyPlanters = true,
    AutoPlaceSprinkler = true,
    FarmField = "Sunflower Field",
    RedeemCodes = true,
-- (AmuletKeepOld da khai bao o tren - ban dup da xoa)
    StarTreatOrder = {"Vicious", "Tabby", "Photon", "Cobalt", "Crimson"},
    RJShopHoneyBudget = 5000000000,
    RJTargetGiftedTypes = 15,
    TreatBudgetPercent = 10,
}

-- ==========================================================================
--  INTERNAL DEFAULTS - intervals, cooldowns, thresholds, positions and data
--  tables. Leave untouched; override at runtime with getgenv().KaitunConfig.
-- ==========================================================================
local DEFAULT_CONFIG = {
    ConvertPercent = 1,
    ConvertFinishPercent = 0.01,
    TweenSpeed = 100,
    TokenTweenSpeed = 150,
    SmartMove = true,
    -- Atlas-style physics flight: far travel drives the character with
    -- AlignPosition/AlignOrientation constraints (Humanoid Physics state)
    -- instead of anchoring + stepping the CFrame every frame. The character
    -- stays physics-simulated the whole way: no anchor toggles, natural
    -- accel/decel (Responsiveness), and supersede/cancel paths tear the
    -- constraints down through the shared releaseTweenRoot funnel.
    -- false = legacy anchored glide.
    PhysicsFlight = true,
    -- Responsiveness of the far-travel AlignPosition pull (atlas tweenTo =
    -- 20, gentle; 200 is reserved for token chases and feels rubber-bandy
    -- over long legs).
    FlightResponsiveness = 20,
    FieldMoveSpeed = 120,
    SmartWalkDistance = 10,
    SmartArrivalDistance = 6,
    SmartFieldWalkTimeout = 12,
    SmartFieldPathfind = true,
    FieldPathfindCooldown = 6,
    -- STUMP FIELD NAV: FlowerZones["Stump Field"] la hinh chu nhat 110.5x113.3
    -- nhung mat di duoc la DINH GOC CAY hinh tron - goc tay-bac va dai canh bac
    -- cua zone nam NGOAI stump (san thap hon 20+ stud). Do vung di duoc bang
    -- raycast that cua place roi di chuyen bang A* tren luoi do.
    StumpFieldNav = true,
    StumpNavCellSize = 5,
    -- Atlas-style corner avoidance: no hopping - when the walk gets near one
    -- of the field's 4 corners, glide back toward the field center instead.
    FieldCornerAvoid = true,
    FieldCornerDistance = 18,
    FarmStepDelay = 0.15,
    DigInterval = 0.22,
    TokenMaxChaseDistance = 115,
    TokenFieldPadding = 4,
    TokenMinHeightFromField = -3,
    TokenMaxHeightFromField = 8,
    TokenAttemptCooldown = 1.5,
    TokenSweepDuration = 1.4,
    TokenMaxPerSweep = 4,
    TokenSearchDepth = 3,
    TokenSearchBreadth = 8,
    TokenDefaultLifetime = 20,
    TokenCollectDelay = 0.15,
    TokenLookaheadDiscount = 0.84,
    TokenTravelPenalty = 0.22,
    TokenUrgencyBonus = 0.45,
    -- Mob-aware token chasing + smart farm routing (threat map is shared).
    TokenPathfind = true,
    TokenPathMargin = 4,
    TokenDetourMaxStuds = 60,
    TokenDetourCacheSeconds = 1,
    FarmAvoidMobs = true,
        -- Mobs trigger the dodge hop only when CLOSE (video feedback: hopping with
    -- nothing near the player looked broken). Threat retreat keeps its band.
    MobJumpRadius = 30,
    -- Hazard scanner: only "goo" is name-evidenced (workspace instance per
    -- Atlas decompile) and false-positive-safe; stick/spike/web matched normal
    -- field objects (Sticker Stack etc.), so mobs are avoided by position
    -- (threat map) instead of by name patterns.
    HazardNamePatterns = {"goo"},
    MeteorPartFallback = false,
    MeteorRequiredMythicTypes = 3,
    -- Seconds (79200 = 22h).
    MeteorSummonerCooldown = 79200,
    -- REAL mythics chi co 4: Buoyant/Tadpole la EVENT bees (buon gia) —
    -- nhung vao gate thi meteor summoner fire khi machine van khoa.
    MythicBeeTypes = {"Fuzzy", "Precise", "Spicy", "Vector"},
    QuestNPCs = {"Mother Bear", "Black Bear", "Science Bear", "Polar Bear"},
    QuestFarmPriority = {"Mother Bear", "Black Bear", "Science Bear", "Polar Bear"},
        QuestNPCBeeRequirements = {["Science Bear"] = 10, ["Polar Bear"] = 25},
        -- Mid-game switch: once the hive reaches this many bees, the Black
        -- Bear chain outranks Mother's endless cycle until the Diamond Egg
        -- rule stops it (see questNpcPriority).
        BlackBearPriorityAfterBees = 10,
    -- Stop Black Bear once this quest is active: any later quest proves the Diamond Egg is claimed.
    BlackBearStopAfterQuest = "Quest Of Legends",
    -- Pipe-separated Black Bear quests past the Diamond Egg; parsed into a lookup set once.
    BlackBearPastQuests = "High Altitude|Blissfully Blue|Rouge Round-up|White As Snow"
        .. "|Solo On The Stump|Colorful Craving|Pumpkins, Please!|Smorgasbord"
        .. "|Pollen Fetcher 5|White Clover Redux|Strawberry Field Forever|Tasting The Sky"
        .. "|Whispy and Crispy|Walk Through The Woods|Get Red-y|One Stop On The Tip Top"
        .. "|Blue Mushrooms 2|Pretty Pumpkins|Black Bear, Why?|Bee A Star"
        .. "|Bamboo Boogie 2: Bamboo Boogaloo|Rocky Red Mountain|Can't Without Ants"
        .. "|The 15 Bee Zone|Bubble Trouble|Sweet And Sour|Rare Red Clover|Low Tier Treck"
        .. "|Okey-Pokey|Pollen Fetcher 6|Capsaicin Collector|Mountain Mix|You Blue It"
        .. "|Variety Fetcher 2|Getting Stumped|Weed Wacker 3|All-Whitey Then"
        .. "|Red Delicacy|Boss Battles|Myth In The Making",
    TreatCycleHours = 1,
    TreatHoneyCost = 10,
    TreatBuyChunk = 100,
    TreatWorkerInterval = 5,
    QuestJellyBatchMax = 5,
    CommonBeeTypes = {"Basic", "Bumble", "Cool", "Hasty", "Rascal", "Stubborn"},
    QuestCheckInterval = 3,
    QuestScanInterval = 5,
    MotherFeedInterval = 10,
    QuestInteractTimeout = 12,
    QuestFarmSeconds = 8,
    FarmBurstSeconds = 5,
    ScienceQuestConfirmTimeout = 6,
    QuestMobFightTimeout = 24,
    QuestMobSpawnWait = 12,
    QuestMobSpawnGrace = 15,
    QuestMobRecheckInterval = 20,
    BadgeClaimInterval = 1.25,
    AutoToys = {
        -- Cooldowns verified against the place model; the toy's own "Cooldown"
        -- child (read live at claim time) always overrides these fallbacks.
        {Name = "Free Ant Pass Dispenser", Cooldown = 7200},
        {Name = "Blue Field Booster", Cooldown = 2700, FieldBoost = "Blue"},
    },
    BoostedFieldWhitelist = {"Pine Tree Forest", "Blue Flower Field", "Bamboo Field"},
    RJQuestReserve = 5,
    RJBuyChunk = 100,
    RJMinStock = 20,
    RJRollDelay = 0.03,
    RJStockResyncEvery = 25,
    StarTreatTicketCost = 1000,
    MondoChickFightTimeout = 120,
    -- Opportunistic bonus mobs (no quest needed): OFF by default - when ON it
    -- only fights LIVE mobs within BonusMobMaxDistance (passing-by loot), and
    -- only when the mob level <= the hive AVERAGE. Stump Snail skipped.
    AutoFarmBonusMobs = false,
    BonusMobFightTimeout = 120,
    BonusMobMaxDistance = 80,
    -- Boss scheduler: cooldown-aware Coconut Crab / King Beetle / Tunnel Bear /
    -- Stump Snail kills (snail = chip pass, its HP persists across sessions).
    -- Level gate: mob level must be <= hive average (same rule as bonus mobs).
    AutoBossScheduler = true,
    BossCheckInterval = 30,
    BossFightTimeout = 300,
    BossSnailChipSeconds = 180,
    BossLootRadius = 150,
    BossLootSweepSeconds = 20,
    -- Honeystorm toy: fire when its server cooldown is up, then farm Clover
    -- Field + sweep tokens while the storm rains honey tokens.
    AutoHoneystorm = true,
    HoneystormSweepSeconds = 35,
    -- Puffshroom chase: highest level then nearest; on burst, trail to an
    -- equal-or-higher rarity puff; shared 300s budget per chase.
    AutoFarmPuffshrooms = true,
    PuffshroomMaxSeconds = 300,
    -- Memory Match: toy-triggered minigame solver (GUI-only, never moves the
    -- character). Lowest urgency - runs in the toy worker, yields to farm.
    AutoMemoryMatch = true,
    MemoryMatchMaxAttempts = 20,
    -- Blue Field Booster: only tap when this many blue bee TYPES are in the hive.
    BlueBoosterMinDiscoveries = 3,
    -- Re-scan the stats payload for active field boosts this often (picks up
    -- boosts from any source, not just our own booster tap).
    BoostRescanInterval = 60,
    -- Quest farming rides the active field boost when the boost field advances
    -- at least one objective (pollx2+ while progressing quests).
    BoostedQuestFarm = true,
    WealthClockInterval = 3600,
    WealthClockCheckInterval = 15,
    WealthClockRetryInterval = 60,
    BadgeNames = {
        "Pepper", "Coconut", "Playtime", "Honey", "Quest", "Battle", "Ability", "Goo",
        "Sunflower", "Dandelion", "Mushroom", "Blue Flower", "Clover", "Spider",
        "Bamboo", "Strawberry", "Pineapple", "Pumpkin", "Cactus", "Rose", "Pine Tree", "Stump",
    },
    SpecialEffectScanInterval = 1,
    SpecialEffectPriorityInterval = 20,
    SpecialEffectMaxDistance = 180,
    AvoidMob = true,
    -- STUMP SNAIL: boss song hang GIO trong Stump Field. Stance mode thay no
    -- -> park + bounce lien tuc (90s cap roi lap lai) = khong farm duoc.
    -- true = bo qua Snail khi farm/ne duong; quest + bonus route van thay no
    -- vi doc thang workspace.Monsters.
    IgnoreStumpSnail = true,
    MobScanRadius = 55,
    MobJumpInterval = 0.12,
    AvoidMobDamageThreshold = 0.5,
    AvoidMobRelocateCooldown = 2.5,
    AvoidMobArrivalDistance = 5,
    AvoidMobRelocateTimeout = 4,
    -- Damage-dodge nudge: this many studs PAST the threat radius (a short
    -- hop out of the swing band at DEFAULT game speed, not a boosted sprint).
    AvoidMobNudgeStuds = 6,
    -- CAMP-DEADLOCK BREAKER: when a stationary mob parks inside the threat
    -- band for this many seconds (no damage because the bounce immunity
    -- works), run the escape anyway instead of bouncing in place forever.
    AvoidMobCampEscapeSeconds = 3,
    MobThreatRadius = 16,
    -- STANCE MODE (mặc định, theo spec user): khi CÓ mob sống trong field
    -- đang farm -> DỪNG farming, đứng tại chỗ NHẢY LIÊN TỤC (trên không =
    -- miễn nhiễm) cho tới khi mob trong field chết hết. Không đi né, không
    -- farm tranh thủ lúc đánh nhau. Tắt (false) để dùng mode né chủ động.
    AvoidMobStance = true,
    -- STANCE OVERTIME CAP: mob của người CHƠI KHÁC park trong field không
    -- bao giờ chết bởi bees của mình -> stance đứng vĩnh viễn = farm chết
    -- (Pine Tree etc). Quá N giây stance liên tục -> hạ xuống active-dodge
    -- (vẫn nhảy khi mob áp sát) để farm chay tiếp.
    AvoidMobStanceMaxSeconds = 90,
    -- ACTIVE danger radius (chỉ dùng khi AvoidMobStance = false).
    MobActiveRadius = 11,
    MobThreatHoldSeconds = 2,
    FireflyScanInterval = 0.25,
    FireflyLandingVelocity = 0.15,
    FireflyMaxFieldHeight = 4,
    -- Idle window: đàn bay mà không có tiến triển quá X giây thì bỏ pass.
    FireflyFarmBudget = 18,
    -- Hard cap cho 1 pass follow đàn đom đóm (atlas dùng 120s).
    FireflyFollowMaxSeconds = 120,
    FireflyTouchTimeout = 2.5,
    FireflyTokenWindow = 3,
    FireflyRetryCooldown = 1.25,
    SproutScanInterval = 0.25,
    SproutFarmSlice = 3,
    SproutMaxFarmSeconds = 180,
    -- TOTAL cap per sprout (weak collectors need several 180s passes; the
    -- sprout itself despawns after roughly 10-15 minutes).
    SproutMaxTotalSeconds = 900,
    SproutDropWindow = 20,
    ViciousRespectHiveLevel = true,
    MaterialFarmSeconds = 10,
    MaterialCombatSeconds = 18,
    -- Ride height EXTRA above the vic/bonus-mob head (trên nửa thân + số này).
    -- Nâng từ 3 lên 5: vẫn dính đòn khi mob nhấp nhô lúc lunge.
        MaterialStatsInterval = 2,
    MaterialPlanterHarvestPercent = 0.98,
    MaterialPlanterActionCooldown = 5,
    PlanterHarvestPercent = 0.98,
    PlanterRescanInterval = 30,
    -- Harvest cadence per planter: growth >= threshold AND this long since the
    -- last harvest of THAT planter (2h rhythm; Paper/Plastic growth fits it).
    PlanterHarvestInterval = 7200,
    -- PlanterModelCollect is a one-way RemoteEvent (verified in the place
    -- model): fire from anywhere, confirm by the planter disappearing, and
    -- only escalate to the walking fallback after repeated silent failures.
    PlanterRemoteHarvest = true,
    PlanterRemoteRetries = 2,
    -- Nectar priority order only; entry gates come from the game's own
    -- FIELD_REQUIREMENTS table, and the spread covers all five nectar types.
    PlanterFieldPlan = {
        "Sunflower Field",
        "Blue Flower Field",
        "Clover Field",
        "Bamboo Field",
        "Spider Field",
        "Strawberry Field",
        "Pineapple Patch",
        "Stump Field",
        "Rose Field",
        "Pine Tree Forest",
        "Pumpkin Patch",
        "Cactus Field",
        "Mountain Top Field",
        "Coconut Field",
        "Pepper Patch",
    },
    NectarCondenserCooldown = 10,
    BlenderCheckInterval = 10,
    BlenderMovePosition = Vector3.new(-431.53, 68.78, 41.02),
    ProgressionTargetBees = 45,
    EventBeeCheckInterval = 0.5,
    EventBeeStatsRefreshInterval = 2,
    EventBeeRetryCooldown = 12,
    -- Shop/Item names verified against Workspace.Shops.TicketShop.Items in the
    -- place model; PackageTypes carry the real ItemType (TabbyBee etc).
    EventBeeSequence = {
        {Shop = "TicketShop", Item = "Tabby Bee", Category = "Eggs", Type = "Tabby", TicketCost = 500,
            PackageTypes = {"TabbyBee", "Tabby Bee", "Tabby"}},
        {Shop = "TicketShop", Item = "Photon Bee", Category = "Eggs", Type = "Photon", TicketCost = 500,
            PackageTypes = {"PhotonBee", "Photon Bee", "Photon"}},
        {Shop = "TicketShop", Item = "Cobalt Bee", Category = "Eggs", Type = "Cobalt", TicketCost = 250,
            PackageTypes = {"CobaltBee", "Cobalt Bee", "Cobalt"}},
        {Shop = "TicketShop", Item = "Crimson Bee", Category = "Eggs", Type = "Crimson", TicketCost = 250,
            PackageTypes = {"CrimsonBee", "Crimson Bee", "Crimson"}},
        -- Vicious khong ban o shop: claim bang 250 stinger tai workspace.Toys
        -- ["Vicious Bee Claimer"] (atlas claimer flow). Mua xong egg vao
        -- Player.Eggs.ViciousBee -> HatchNextEventBee hatch nhu event bee khac.
        {Shop = "Toys", Item = "Vicious Bee", Category = "Eggs", Type = "Vicious", StingerCost = 250,
            Claimer = "Vicious Bee Claimer", PackageTypes = {"ViciousBee", "Vicious Bee", "Vicious"}},
    },
    TeleRewardDwellSeconds = 2,
    -- Every world reward AND every normal pollen token is a Part named "C" with
    -- the same Size and FrontDecal/BackDecal (verified against the token template
    -- ReplicatedStorage.Collectibles.C), so proximity alone cannot tell them
    -- apart. Real rewards sit 0.00-2.37 studs from these coordinates; 4 is tight
    -- enough to reject a token drifting past, loose enough for the Y offset.
    TeleRewardRadius = 4,
    -- Texture = decal asset id of the reward, read from the live place. A spot
    -- only teleports when a collectible with THAT texture is within the radius.
    -- A spot without a Texture is never teleported to (its reward is gone).
    TeleRewardSpots = {
        {Label = "Diamond Egg", CFrame = CFrame.new(42, 149, -531), Texture = "1471850677"},
        {Label = "Star Jelly", CFrame = CFrame.new(-413.77, 17.17, 467.18), Texture = "2319943273"},
        {Label = "Gold Egg", CFrame = CFrame.new(83.94, 68.01, -142.12), Texture = "1471849394"},
        {Label = "Star Jelly", CFrame = CFrame.new(-435.52, 93.26, 48.78), Texture = "2319943273"},
        {Label = "Star Jelly", CFrame = CFrame.new(-480.57, 69.39, -0.42), Texture = "2319943273"},
        {Label = "Ticket", CFrame = CFrame.new(5.215, 174.664, -96.96), Texture = "1674871631"},
        {Label = "Enzymes", CFrame = CFrame.new(-105.185, 71.711, 557.967), Texture = "2584584968"},
        {Label = "Enzymes", CFrame = CFrame.new(-115.21, 71.747, 558.186), Texture = "3080740120"},
        {Label = "Ticket", CFrame = CFrame.new(-124.223, 71.747, 558.221), Texture = "1674871631"},
        {Label = "Jelly", CFrame = CFrame.new(87.597, 310.219, -294.334), Texture = "1471882621"},
        {Label = "Star Jelly", CFrame = CFrame.new(524.506, 151.902, -411.876), Texture = "2319943273"},
        {Label = "Glue", CFrame = CFrame.new(369.314, 84.816, -237.077), Texture = "2504978518"},
        {Label = "Jelly", CFrame = CFrame.new(110.861, 63.718, -59.578), Texture = "1471882621"},
        {Label = "Jelly", CFrame = CFrame.new(218.618, 35.427, -29.126), Texture = "1471882621"},
        {Label = "Jelly", CFrame = CFrame.new(263.946, 57.138, 108.369), Texture = "1471882621"},
        {Label = "Jelly", CFrame = CFrame.new(314.312, 61.638, 213.964), Texture = "1471882621"},
        {Label = "Jelly", CFrame = CFrame.new(34.864, 57.965, 190.511), Texture = "1471882621"},
        {Label = "Jelly", CFrame = CFrame.new(-64.232, 37.717, 113.388), Texture = "1471882621"},
        {Label = "Jelly", CFrame = CFrame.new(146.351, 37.496, 266.086), Texture = "1471882621"},
        -- No reward within 39.7 studs in the live place: seasonal/removed.
        {Label = "Bear Cookie", CFrame = CFrame.new(47.836, 52.594, 398.93)},
        {Label = "Enzymes", CFrame = CFrame.new(226.929, 25252.527, -716.011), Texture = "2584584968"},
        {Label = "Glitter", CFrame = CFrame.new(301.8563537597656, 25283.02734375, -807.7046508789062), Texture = "2542899798"},
        {Label = "Star Jelly", CFrame = CFrame.new(271.973, 25294.129, -871.085), Texture = "2319943273"},
        {Label = "Jelly", CFrame = CFrame.new(-189.317, 64.263, 367.295), Texture = "1471882621"},
        {Label = "Enzymes", CFrame = CFrame.new(3.3575220108032227, 304.2304992675781, -266.304931640625), Texture = "2584584968"},
        -- No reward within 62.9 studs in the live place.
        {Label = "Bloom Sake", CFrame = CFrame.new(329.359, 193.14, -234.35)},
        {Label = "Glitter", CFrame = CFrame.new(-336.5309143066406, 132.36778259277344, -384.9282531738281), Texture = "2542899798"},
        {Label = "Jelly", CFrame = CFrame.new(-357.5382080078125, 129.8998565673828, -227.21456909179688), Texture = "1471882621"},
        {Label = "Ticket", CFrame = CFrame.new(-232.84506225585938, 184.9242706298828, -249.955322265625), Texture = "1674871631"},
        -- No reward within 104.6 studs in the live place.
        {Label = "Bear Cookie", CFrame = CFrame.new(-465.8412780761719, 109.4454116821289, -175.78443908691406)},
        {Label = "Ticket", CFrame = CFrame.new(98.66006469726562, 35.20281219482422, 355.489013671875), Texture = "1674871631"},
        {Label = "Ticket", CFrame = CFrame.new(-374.18780517578125, 19.293209075927734, 494.7056884767185), Texture = "1674871631"},
        {Label = "Ticket", CFrame = CFrame.new(14.022793769836426, 4.5928144454956055, 68.14900207519531), Texture = "1674871631"},
        {Label = "Ticket", CFrame = CFrame.new(-54.35238265991211, 19.424358367919922, -62.27788543701172), Texture = "1674871631"},
        {Label = "Ticket", CFrame = CFrame.new(-380.6947021484375, 54.6801872253418, 206.6320037841797), Texture = "1674871631"},
        {Label = "Ticket", CFrame = CFrame.new(131.64907836914062, 117.50926208496094, -63.04363250732422), Texture = "1674871631"},
        {Label = "Ticket", CFrame = CFrame.new(338.76171875, 130.92079162597656, -233.84364318847656), Texture = "1674871631"},
        -- No reward within 18.2 studs in the live place.
        {Label = "Pine Tree", CFrame = CFrame.new(23.648874282836914, 17.36900520324707, 390.58270263671875)},
        {Label = "Gumdrop", CFrame = CFrame.new(32.6508674621582, 13.400006294250488, 405.8634033203125), Texture = "1838129169"},
        -- No reward within 33.9 studs in the live place.
        {Label = "Pine Tree", CFrame = CFrame.new(43.54356384277344, 13.86900520324707, 373.79779052734375)},
    },
    BlueHQRequiredDiscoveries = 4,
    BlueBeeTypes = {
        "Bumble", "Cool", "Bubble", "Bucko", "Frosty", "Ninja", "Diamond",
        "Tadpole", "Buoyant", "Cobalt",
    },
    BlueJellyRollsPerPass = 8,
    BlueJellyRollDelay = 0.2,
    BlueJellyCheckInterval = 1,
    MinSprinklerBees = 25,
    DynamicField = true,
    MacroMode = true,
            LowGraphics = true,
    FixLagAtlasMode = true,
    FixLagHideBees = true,
    FixLagHideTokens = true,
    FixLagHideFlowers = true,
    FixLagHideHives = true,
    FixLagHideParticles = true,
    FixLagHideDecorations = true,
    FixLagDeleteDecorations = true,
    FixLagHidePlayers = true,
    -- Atlas-EXACT player removal (Character:Destroy on everyone else).
    -- Zero render/physics cost but brutal: if the game re-creates or reads
    -- other characters it can misbehave, so the transparency hide above
    -- stays the default and this is opt-in.
    FixLagDestroyPlayers = false,
    FixLagHideWeather = true,
    FixLagRemoveTextures = true,
    FixLagPlasticMaterials = true,
    FixLagDisableLights = true,
    FixLagStopBeeAnimations = true,
    -- Boot sweep chunk: so node optimize moi frame luc quet workspace. 200
    -- (thay vi 350): cloud phone yeu, chunk cang nho frame cang nhe -> het
    -- dung hinh luc anti-lag load lan dau.
    FixLagScanBatch = 200,
    -- Anti-lag queue: DescendantAdded bursts (sprinkler token floods) are
    -- drained at most this many objects per tick instead of optimizing
    -- synchronously inside the event, which spiked the frame that spawned
    -- hundreds of tokens at once.
    FixLagQueueBatch = 150,
    -- Adaptive throttling: when FPS stays low, the scanners and the re-hide
    -- pass slow down instead of competing with the renderer for CPU.
    FixLagAdaptive = true,
    -- FLOWER LIFECYCLE (game mechanic): dug tiles SINK and later REGROW -
    -- the regrow animation restores Transparency, so a one-time hide fades
    -- back. Maintenance re-applies only CHANGED properties (compare-before-
    -- write) on the priority folders at this interval (seconds). 15s = đủ
    -- nhanh che regrow mà không đốt CPU quét 41k node quá fréquemment.
    FixLagRehideInterval = 15,
    FixLagHideSky = true,
    FixLagBrightness = 0.65,
    -- Executor-side frame cap (setfpscap): a farming bot gains nothing past
    -- 60fps but the GPU pays for every frame. 0 disables. Re-applied by the
    -- 12s anti-lag loop because some executors reset it on teleport.
    FixLagFpsCap = 60,
    -- Early material codes only; boost codes stay in BoostCodes to avoid wasting field boosts.
    PromoCodes = {
        "BeesBuzz123", "38217", "BopMaster", "Connoisseur",
        "Crawlers", "Nectar", "Roof", "Wax",
    },
    BoostCodes = {
        "FOURtunate",
    },
    UseBoostCodesEarly = false,
    FieldByBees = {
        {Bees = 1, Field = "Sunflower Field"},
        {Bees = 5, Field = "Bamboo Field"},
        {Bees = 15, Field = "Pine Tree Forest"},
    },
    BestColorFields = {
        White = {"Pumpkin Patch", "Cactus Field", "Clover Field", "Spider Field", "Dandelion Field", "Sunflower Field"},
        Red = {"Rose Field", "Strawberry Field", "Mushroom Field"},
        Blue = {"Pine Tree Forest", "Bamboo Field", "Blue Flower Field"},
    },
    ProgressionMilestones = {
        {TargetBees = 5, Items = {
            {Shop = "BasicShop", Item = "Clippers", Category = "Collector", Type = "Clippers", HoneyCost = 2200},
            {Shop = "BasicShop", Item = "Backpack", Category = "Accessory", Type = "Backpack", HoneyCost = 5500},
        }},
        {TargetBees = 10, Items = {
            {Shop = "BasicShop", Item = "Canister", Category = "Accessory", Type = "Canister", HoneyCost = 22000},
            {Shop = "BasicShop", Item = "Vacuum", Category = "Collector", Type = "Vacuum", HoneyCost = 14000},
            {Shop = "BasicShop", Item = "Basic Boots", Category = "Accessory", Type = "Basic Boots", HoneyCost = 4400, RequiresMaterials = true, SupersededBy = {"Hiking Boots", "Beekeeper's Boots", "Coconut Clogs"}},
            {Shop = "BasicShop", Item = "Belt Pocket", Category = "Accessory", Type = "Belt Pocket", HoneyCost = 14000, RequiresMaterials = true, SupersededBy = {"Belt Bag", "Mondo Belt Bag", "Honeycomb Belt", "Petal Belt", "Coconut Belt"}},
            {Shop = "BasicShop", Item = "Helmet", Category = "Accessory", Type = "Helmet", HoneyCost = 30000, RequiresMaterials = true, SupersededBy = {"Propeller Hat", "Beekeeper's Mask", "Bubble Mask", "Diamond Mask"}},
        }},
        {TargetBees = 15, Items = {
            {Shop = "ProShop", Item = "Pulsar", Category = "Collector", Type = "Pulsar", HoneyCost = 125000},
            {Shop = "ProShop", Item = "Mega-Jug", Category = "Accessory", Type = "Mega-Jug", HoneyCost = 50000},
            {Shop = "ProShop", Item = "Compressor", Category = "Accessory", Type = "Compressor", HoneyCost = 160000},
        }},
        {TargetBees = 20, EggRushAfter = true, Items = {
            {Shop = "ProShop", Item = "Port-O-Hive", Category = "Accessory", Type = "Port-O-Hive", HoneyCost = 1250000},
            {Shop = "ProShop", Item = "Propeller Hat", Category = "Accessory", Type = "Propeller Hat", HoneyCost = 2500000, RequiresMaterials = true, SupersededBy = {"Beekeeper's Mask", "Bubble Mask", "Diamond Mask"}},
            {Shop = "BlueHQ", Item = "Bubble Wand", Category = "Collector", Type = "Bubble Wand", HoneyCost = 3500000, SupersededBy = {"Porcelain Dipper", "Petal Wand", "Tide Popper"}},
            {Shop = "ProShop", Item = "Looker Guard", Category = "Accessory", Type = "Looker Guard", HoneyCost = 300000, RequiresMaterials = true,
                SupersededBy = {"Elite Blue Guard", "Elite Red Guard", "Cobalt Guard", "Crimson Guard"}},
            {Shop = "ProShop", Item = "Brave Guard", Category = "Accessory", Type = "Brave Guard", HoneyCost = 300000, RequiresMaterials = true,
                SupersededBy = {"Elite Blue Guard", "Elite Red Guard", "Cobalt Guard", "Crimson Guard"}},
        }},
        {TargetBees = 25, EggRushAfter = true, Items = {
            {Shop = "BlueHQ", Item = "Bubble Wand", Category = "Collector", Type = "Bubble Wand", HoneyCost = 3500000, SupersededBy = {"Porcelain Dipper", "Petal Wand", "Tide Popper"}},
            {Shop = "BlueHQ", Item = "Elite Blue Guard", Category = "Accessory", Type = "Elite Blue Guard", HoneyCost = 5000000, RequiresMaterials = true, SupersededBy = {"Cobalt Guard"}},
            {Shop = "RedHQ", Item = "Elite Red Guard", Category = "Accessory", Type = "Elite Red Guard", HoneyCost = 5000000, RequiresMaterials = true, SupersededBy = {"Crimson Guard"}},
        }},
        {TargetBees = 30, Items = {
            {Shop = "BlueHQ", Item = "Blue Port-O-Hive", Category = "Accessory", Type = "Blue Port-O-Hive", HoneyCost = 12500000, RequiresMaterials = true},
            {Shop = "Mountaintop", Item = "Beekeeper's Mask", Category = "Accessory", Type = "Beekeeper's Mask", HoneyCost = 20000000, RequiresMaterials = true, SupersededBy = {"Bubble Mask", "Diamond Mask"}},
            {Shop = "Mountaintop", Item = "Mondo Belt Bag", Category = "Accessory", Type = "Mondo Belt Bag", HoneyCost = 12400000, RequiresMaterials = true, SupersededBy = {"Honeycomb Belt", "Petal Belt", "Coconut Belt"}},
            {Shop = "Mountaintop", Item = "Beekeeper's Boots", Category = "Accessory", Type = "Beekeeper's Boots", HoneyCost = 15000000, RequiresMaterials = true, SupersededBy = {"Coconut Clogs", "Gummy Boots"}},
        }},
        {TargetBees = 34, Items = {
            {Shop = "Mountaintop", Item = "Porcelain Dipper", Category = "Collector", Type = "Porcelain Dipper", HoneyCost = 150000000},
        }},
        {TargetBees = 35, Items = {
            {Shop = "Mountaintop", Item = "Porcelain Port-O-Hive", Category = "Accessory", Type = "Porcelain Port-O-Hive", HoneyCost = 250000000, RequiresMaterials = true},
            {Shop = "BlueHQ", Item = "Bubble Mask", Category = "Accessory", Type = "Bubble Mask", HoneyCost = 100000000, RequiresMaterials = true, SupersededBy = {"Diamond Mask"}},
        }},
        {TargetBees = 40, Items = {
            {Shop = "MasterRoomShop", Item = "Cobalt Guard", Category = "Accessory", Type = "Cobalt Guard", HoneyCost = 200000000, RequiresMaterials = true},
            {Shop = "MasterRoomShop", Item = "Crimson Guard", Category = "Accessory", Type = "Crimson Guard", HoneyCost = 200000000, RequiresMaterials = true},
            {Shop = "DiamondMaskShop", Item = "Diamond Mask", Category = "Accessory", Type = "Diamond Mask", HoneyCost = 5000000000, RequiresMaterials = true},
        }},
        {TargetBees = 45, Items = {
            {Shop = "Petal Shop", Item = "Petal Belt", Category = "Accessory", Type = "Petal Belt", HoneyCost = 15000000000, RequiresMaterials = true, Optional = true},
            {Shop = "CoconutShop", Item = "Coconut Canister", Category = "Accessory", Type = "Coconut Canister", HoneyCost = 25000000000, RequiresMaterials = true, Optional = true},
        }},
    },
    SprinklerSequence = {
        {Shop = "BadgeBearersGuild", Item = "Basic Sprinkler", Category = "Sprinkler", Type = "Basic Sprinkler"},
        {Shop = "BadgeBearersGuild", Item = "Silver Soakers", Category = "Sprinkler", Type = "Silver Soakers"},
        {Shop = "BadgeBearersGuild", Item = "Golden Gushers", Category = "Sprinkler", Type = "Golden Gushers"},
        {Shop = "BadgeBearersGuild", Item = "Diamond Drenchers", Category = "Sprinkler", Type = "Diamond Drenchers"},
        {Shop = "BadgeBearersGuild", Item = "The Supreme Saturator", Category = "Sprinkler", Type = "The Supreme Saturator"},
    },
    -- Planter mua mot lan dung vinh vien (Eggs namespace). Shop lay theo atlas
    -- route: Dapper cho phan lon, Hydroponic o BlueHQ, Petal/Plenty o Petal Shop.
    -- Item = Type ID vi workspace.Shops.*.Items dat ten camel-case (PlasticPlanter).
    PlanterSequence = {
        {Shop = "DapperPlanterShop", Item = "PlasticPlanter", Category = "Eggs", Type = "PlasticPlanter"},
        {Shop = "DapperPlanterShop", Item = "CandyPlanter", Category = "Eggs", Type = "CandyPlanter"},
        {Shop = "DapperPlanterShop", Item = "Blue ClayPlanter", Category = "Eggs", Type = "Blue ClayPlanter"},
        {Shop = "DapperPlanterShop", Item = "Red ClayPlanter", Category = "Eggs", Type = "Red ClayPlanter"},
        {Shop = "DapperPlanterShop", Item = "TackyPlanter", Category = "Eggs", Type = "TackyPlanter"},
        {Shop = "DapperPlanterShop", Item = "PesticidePlanter", Category = "Eggs", Type = "PesticidePlanter"},
        {Shop = "BlueHQ", Item = "HydroponicPlanter", Category = "Eggs", Type = "HydroponicPlanter"},
        {Shop = "Petal Shop", Item = "PetalPlanter", Category = "Eggs", Type = "PetalPlanter"},
        {Shop = "DapperPlanterShop", Item = "Heat-TreatedPlanter", Category = "Eggs", Type = "Heat-TreatedPlanter"},
        {Shop = "Petal Shop", Item = "PlentyPlanter", Category = "Eggs", Type = "PlentyPlanter"},
    },
    BasicEgg = {Shop = "EggDispenser", Item = "BasicEgg", Category = "Eggs", Type = "Basic", Amount = 1},
    RetryDelay = 2,
    RemoteTimeout = 5,
    StatsRefreshTimeout = 0.35,
    StatsRefreshMinInterval = 0.75,
    LocalStateHoldDuration = 15,
    PurchaseRetryCooldown = 20,
    DeniedPurchaseRetryCooldown = 45,
    UnknownPurchaseRetryCooldown = 5,
    StarterPurchaseRetryCooldown = 2,
    StarterDataRetryCooldown = 1,
    DeferredRetryInterval = 30,
    ConvertTimeout = 180,
    MeteorTokenSweepTime = 25,
    MeteorFieldGraceTime = 1.25,
    MeteorImpactLeadFraction = 0.6,
    MeteorFallbackLifetime = 5,
    MeteorTriggerInterval = 60,
    MaxDeferredPurchasesPerPass = 1,
}

function deepCopy(value)
    if type(value) ~= "table" then
        return value
    end
    local copy = {}
    for key, child in pairs(value) do
        copy[key] = deepCopy(child)
    end
    return copy
end

function merge(target, source)
    if type(source) ~= "table" then
        return target
    end
    for key, value in pairs(source) do
        local replaceTable = key == "PromoCodes" or key == "BoostCodes" or key == "FieldByBees"
            or key == "ProgressionMilestones" or key == "SprinklerSequence"
            or key == "QuestNPCs" or key == "QuestFarmPriority" or key == "BadgeNames"
            or key == "BlueBeeTypes" or key == "MythicBeeTypes" or key == "BestColorFields"
            or key == "EventBeeSequence" or key == "TeleRewardSpots" or key == "CommonBeeTypes"
            or key == "AutoToys" or key == "BoostedFieldWhitelist" or key == "BlackBearPastQuests"
        if type(value) == "table" and type(target[key]) == "table" and not replaceTable then
            merge(target[key], value)
        else
            target[key] = deepCopy(value)
        end
    end
    return target
end

local Config = {}
for key, value in pairs(DEFAULT_CONFIG) do Config[key] = value end
for key, value in pairs(USER_DEFAULTS) do Config[key] = value end
if type(ENV.BSS_KAITUN_CONFIG) == "table" then
    -- Legacy override hook kept for existing loaders.
    merge(Config, ENV.BSS_KAITUN_CONFIG)
end
do
    local ok, overrides = pcall(function() return getgenv().KaitunConfig end)
    if ok and type(overrides) == "table" then
        for key, value in pairs(overrides) do Config[key] = value end
    end
end
-- Mother Bear returns to the kaitun: "Feed Treats" and "Use Royal Jelly" tasks now have
-- automatic handlers; pollen/mob tasks go through the quest router like other bears.
-- Polar Bear joined last: run when the other bears have nothing to do.
Config.QuestNPCs = {"Mother Bear", "Black Bear", "Science Bear", "Polar Bear"}
Config.QuestFarmPriority = {"Mother Bear", "Black Bear", "Science Bear", "Polar Bear"}
if Config.FixLagAtlasMode then
    -- Atlas preset: old configs must not accidentally re-enable heavy visuals.
    Config.LowGraphics = true
    Config.FixLagHideBees = true
    Config.FixLagHideTokens = true
    Config.FixLagHideFlowers = true
    Config.FixLagHideHives = true
    Config.FixLagHideParticles = true
    Config.FixLagHideDecorations = true
    Config.FixLagDeleteDecorations = true
    Config.FixLagHideWeather = true
    Config.FixLagRemoveTextures = true
    Config.FixLagPlasticMaterials = true
    Config.FixLagDisableLights = true
    Config.FixLagStopBeeAnimations = true
    Config.FixLagHidePlayers = true
end

-- Requirements are kept in one table so the purchase scheduler, material UI and
-- Blender planner all use the same target. Keys match PlayerStats.Eggs and the
-- recipe names exposed by ReplicatedStorage.BlenderRecipes. Helpers are methods
-- instead of top-level locals so executor Luau compilers stay below 200 registers.
local MaterialSystem = {}
MaterialSystem.Gear = {
    ["Basic Boots"] = {SunflowerSeed = 3, Blueberry = 3},
    ["Belt Pocket"] = {SunflowerSeed = 10},
    Helmet = {Pineapple = 5, MoonCharm = 1},
    ["Propeller Hat"] = {Gumdrops = 25, Pineapple = 100, MoonCharm = 5},
    ["Blue Port-O-Hive"] = {BlueExtract = 2, SoftWax = 2},
    ["Beekeeper's Mask"] = {Enzymes = 5, Glue = 3, Glitter = 1},
    ["Mondo Belt Bag"] = {SoftWax = 1, Pineapple = 150, SunflowerSeed = 150, Stinger = 10},
    ["Beekeeper's Boots"] = {Oil = 5, BlueExtract = 3, RedExtract = 3},
    ["Elite Blue Guard"] = {BlueExtract = 3, Blueberry = 50, RoyalJelly = 5, MoonCharm = 15},
    ["Elite Red Guard"] = {RedExtract = 3, Strawberry = 50, RoyalJelly = 5, Stinger = 5},
    ["Looker Guard"] = {SunflowerSeed = 25},
    ["Brave Guard"] = {Stinger = 3},
    ["Porcelain Port-O-Hive"] = {Glitter = 3, SoftWax = 3, MoonCharm = 10},
    ["Bubble Mask"] = {Blueberry = 500, BlueExtract = 50, Oil = 25, Glitter = 15},
    ["Cobalt Guard"] = {BlueExtract = 100, Stinger = 100, Enzymes = 50, Glitter = 25},
    ["Diamond Mask"] = {BlueExtract = 250, Oil = 150, Glitter = 100, DiamondEgg = 5, ComfortingVial = 1},
    ["Petal Belt"] = {SpiritPetal = 1, StarJelly = 25, Glitter = 50, Glue = 100},
    ["Crimson Guard"] = {RedExtract = 100, Stinger = 100, Oil = 50, Glitter = 25},
    ["Coconut Canister"] = {
        Coconut = 250, TropicalDrink = 150, RedExtract = 150,
        BlueExtract = 150, RefreshingVial = 2,
    },
}

MaterialSystem.Recipes = {
    RedExtract = {Recipe = "RedExtract", Yield = 1, Ingredients = {Strawberry = 50, RoyalJelly = 10}},
    BlueExtract = {Recipe = "BlueExtract", Yield = 1, Ingredients = {Blueberry = 50, RoyalJelly = 10}},
    Enzymes = {Recipe = "Enzymes", Yield = 1, Ingredients = {Pineapple = 50, RoyalJelly = 10}},
    Oil = {Recipe = "Oil", Yield = 1, Ingredients = {SunflowerSeed = 50, RoyalJelly = 10}},
    Glue = {Recipe = "Glue", Yield = 1, Ingredients = {Gumdrops = 50, RoyalJelly = 10}},
    TropicalDrink = {Recipe = "TropicalDrink", Yield = 1, Ingredients = {Coconut = 10, Enzymes = 2, Oil = 2}},
    Gumdrops = {Recipe = "Gumdrops", Yield = 1, Ingredients = {Strawberry = 3, Blueberry = 3, Pineapple = 3}},
    MoonCharm = {Recipe = "MoonCharm", Yield = 1, Ingredients = {Pineapple = 5, Gumdrops = 5, RoyalJelly = 1}},
    Glitter = {Recipe = "Glitter", Yield = 1, Ingredients = {MoonCharm = 25, MagicBean = 1}},
    StarJelly = {Recipe = "StarJelly", Yield = 1, Ingredients = {RoyalJelly = 100, Glitter = 3}},
    SoftWax = {Recipe = "SoftWax", Yield = 1, Ingredients = {Honeysuckle = 5, Oil = 1, Enzymes = 1, RoyalJelly = 10}},
    PurplePotion = {Recipe = "PurplePotion", Yield = 1, Ingredients = {Neonberry = 3, RedExtract = 3, BlueExtract = 3, Glue = 3}},
    SuperSmoothie = {Recipe = "SuperSmoothie", Yield = 1, Ingredients = {Neonberry = 3, StarJelly = 3, PurplePotion = 3, TropicalDrink = 6}},
    HardWax = {Recipe = "HardWax", Yield = 1, Ingredients = {SoftWax = 3, Enzymes = 3, Bitterberry = 33, RoyalJelly = 33}},
    CausticWax = {Recipe = "CausticWax", Yield = 1, Ingredients = {HardWax = 5, Enzymes = 5, Neonberry = 25, RoyalJelly = 5252}},
    SwirledWax = {Recipe = "SwirledWax", Yield = 1, Ingredients = {HardWax = 3, SoftWax = 9, PurplePotion = 6, RoyalJelly = 3333}},
    Turpentine = {Recipe = "Turpentine", Yield = 1, Ingredients = {Honeysuckle = 1000, SuperSmoothie = 10, CausticWax = 10, StarJelly = 100}},
}

MaterialSystem.Aliases = {
    SunflowerSeed = {"SunflowerSeed", "Sunflower Seed", "Sunflower Seeds"},
    Strawberry = {"Strawberry", "Strawberries"},
    Blueberry = {"Blueberry", "Blueberries"},
    Pineapple = {"Pineapple", "Pineapples"},
    Coconut = {"Coconut", "Coconuts"},
    Honeysuckle = {"Honeysuckle", "Honeysuckles"},
    Stinger = {"Stinger", "Stingers"},
    Gumdrops = {"Gumdrops", "Gumdrop"},
    Glitter = {"Glitter", "Glitters"},
    Glue = {"Glue", "Glues"},
    Oil = {"Oil", "Oils"},
    Enzymes = {"Enzymes", "Enzyme"},
    StarJelly = {"StarJelly", "Star Jelly", "Star Jellies"},
    SoftWax = {"SoftWax", "Soft Wax", "Soft Waxes"},
    RoyalJelly = {"RoyalJelly", "Royal Jelly", "Royal Jellies"},
    RedExtract = {"RedExtract", "Red Extract", "Red Extracts"},
    BlueExtract = {"BlueExtract", "Blue Extract", "Blue Extracts"},
    TropicalDrink = {"TropicalDrink", "Tropical Drink", "Tropical Drinks"},
    MoonCharm = {"MoonCharm", "Moon Charm", "Moon Charms"},
    MagicBean = {"MagicBean", "Magic Bean", "Magic Beans"},
    DiamondEgg = {"Diamond", "DiamondEgg", "Diamond Egg", "Diamond Eggs"},
    ComfortingVial = {"ComfortingVial", "Comforting Vial"},
    RefreshingVial = {"RefreshingVial", "Refreshing Vial"},
    SpiritPetal = {"SpiritPetal", "Spirit Petal"},
    PurplePotion = {"PurplePotion", "Purple Potion", "Purple Potions"},
    SuperSmoothie = {"SuperSmoothie", "Super Smoothie", "Super Smoothies"},
    HardWax = {"HardWax", "Hard Wax", "Hard Waxes"},
    CausticWax = {"CausticWax", "Caustic Wax", "Caustic Waxes"},
    SwirledWax = {"SwirledWax", "Swirled Wax", "Swirled Waxes"},
    Turpentine = {"Turpentine", "Turpentines"},
    Neonberry = {"Neonberry", "Neonberries"},
    Bitterberry = {"Bitterberry", "Bitterberries"},
    -- PLANTER: key = ten catalog (ChoosePlanter truyen vao), alias = Type ID
    -- that cua server (kho Items/Eggs dung cung namespace voi ItemPackageEvent
    -- Purchase - xac minh tu purchase list cua atlas). Khong co alias nay thi
    -- Amount("The Planter Of Plenty") = 0 vinh vien vi strip-space ra
    -- "ThePlanterOfPlenty" != "PlentyPlanter"; cac loai khac phai scan live
    -- Player.Eggs moi lan goi. Type ID giu nguyen quirks: "Blue ClayPlanter",
    -- "Heat-TreatedPlanter". Paper/Ticket/Sticker/Festive khong mua duoc bang
    -- honey nen khong co trong purchase list - Type ID suy doan tu quy tac
    -- bo space (fallback live van cover neu sai).
    ["Plastic Planter"] = {"Plastic Planter", "PlasticPlanter"},
    ["Candy Planter"] = {"Candy Planter", "CandyPlanter"},
    ["Blue Clay Planter"] = {"Blue Clay Planter", "Blue ClayPlanter", "BlueClayPlanter"},
    ["Red Clay Planter"] = {"Red Clay Planter", "Red ClayPlanter", "RedClayPlanter"},
    ["Tacky Planter"] = {"Tacky Planter", "TackyPlanter"},
    ["Pesticide Planter"] = {"Pesticide Planter", "PesticidePlanter"},
    ["Hydroponic Planter"] = {"Hydroponic Planter", "HydroponicPlanter"},
    ["Petal Planter"] = {"Petal Planter", "PetalPlanter"},
    ["Heat-Treated Planter"] = {"Heat-Treated Planter", "Heat-TreatedPlanter", "HeatTreatedPlanter"},
    ["The Planter Of Plenty"] = {"The Planter Of Plenty", "PlentyPlanter"},
    ["Paper Planter"] = {"Paper Planter", "PaperPlanter"},
    ["Ticket Planter"] = {"Ticket Planter", "TicketPlanter"},
    ["Sticker Planter"] = {"Sticker Planter", "StickerPlanter"},
    ["Festive Planter"] = {"Festive Planter", "FestivePlanter"},
}

MaterialSystem.Priority = {
    "Honeysuckle", "Coconut", "MagicBean", "RoyalJelly", "SunflowerSeed",
    "Strawberry", "Blueberry", "Pineapple", "Gumdrops", "MoonCharm", "Oil",
    "Enzymes", "Glue", "RedExtract", "BlueExtract", "SoftWax", "Glitter",
    "StarJelly", "TropicalDrink", "Neonberry", "Bitterberry", "PurplePotion",
    "HardWax", "CausticWax", "SwirledWax", "SuperSmoothie", "Turpentine",
    "Stinger", "DiamondEgg", "SpiritPetal", "ComfortingVial", "RefreshingVial",
}

for _, milestone in ipairs(Config.ProgressionMilestones or {}) do
    for _, entry in ipairs(milestone.Items or {}) do
        if not entry.Materials and MaterialSystem.Gear[entry.Type] then
            entry.Materials = deepCopy(MaterialSystem.Gear[entry.Type])
        end
    end
end

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local VirtualUser = game:GetService("VirtualUser")
local Lighting = game:GetService("Lighting")
local HttpService = game:GetService("HttpService")
local LogService = game:GetService("LogService")

local Player = Players.LocalPlayer
repeat task.wait() until Player

local Events = ReplicatedStorage:WaitForChild("Events", 30)
if not Events then
    warn("[BSS Kaitun] ReplicatedStorage.Events not found")
    return
end

local okStat, StatCache = pcall(require, ReplicatedStorage:WaitForChild("ClientStatCache"))
local okPackages, ItemPackages = pcall(require, ReplicatedStorage:WaitForChild("ItemPackages"))
local okQuests, Quests = pcall(require, ReplicatedStorage:WaitForChild("Quests", 30))
do
    local ok, value = pcall(require, ReplicatedStorage:FindFirstChild("BlenderRecipes"))
    MaterialSystem.BlenderRecipes = ok and value or nil
    ok, value = pcall(require, ReplicatedStorage:FindFirstChild("OsTime"))
    MaterialSystem.OsTime = ok and value or nil
    ok, value = pcall(require, ReplicatedStorage:FindFirstChild("LocalPlanters"))
    MaterialSystem.LocalPlanters = ok and value or nil
end

local Runtime = {
    Running = true,
    State = "Starting",
    Detail = "Waiting for character",
    StartedAt = os.clock(),
    Connections = {},
    MovementOwner = nil,
    TweenRoot = nil,
    TweenRootWasAnchored = false,
    TweenGeneration = 0,
    MeteorQueue = {},
    MeteorPriorityActive = false,
    MeteorHandling = false,
    MeteorLockedField = "",
    RedeemedThisRun = {},
    RedeemedCodes = {},      -- persistent per-account set (file-backed)
    RedeemedCodesLoaded = false,
    TeleRewardsDone = false,
    TeleRewardsCollected = 0,
    CompletedGear = {},
    ProgressStage = "Bootstrap",
    BootstrapComplete = false,
    CurrentField = "",
    DeferredItems = {},
    LastSprinklerPlace = -math.huge,
    LastSprinklerField = "",
    LastProgressMaintenance = -math.huge,
    LastMeteorTrigger = -math.huge,
    NextMeteorTriggerCheck = 0,
    LastError = "",
    StatsRefreshInFlight = false,
    LastStats = nil,
    LastStatsRefresh = -math.huge,
    TokenCooldowns = setmetatable({}, {__mode = "k"}),
    TokenFirstSeen = setmetatable({}, {__mode = "k"}),
    TokensCollected = 0,
    LastTokenPlan = "",
    LastTokenScore = 0,
    WaitingForEggFunds = false,
    HiveCapacityFloor = 25,
    ReservedHiveCells = {},
    BasicEggShadow = nil,
    BasicEggShadowUntil = -math.huge,
    PurchaseRetryAt = {},
    EventBeePending = false,
    EventBeeBusy = false,
    EventBeePurchased = {},
    EventBeesPurchased = 0,
    EventBeesHatched = 0,
    LastEventBeeCheck = -math.huge,
    LastEventBeeStatsRefresh = -math.huge,
    LastDeferredRetry = -math.huge,
    NextGearTarget = nil,
    LastQuestCheck = -math.huge,
    LastBadgeClaim = -math.huge,
    BadgeClaimCursor = 1,
    BadgeChecks = 0,
    LastBadgeName = "",
    LastWealthClockAttempt = -math.huge,
-- (TweenRoot da khai bao o tren - ban dup da xoa)
    TweenRootWasAnchored = false,
    TweenRootReleaseAt = nil,
    Glide = nil,
    GlideRunnerConnection = nil,
    ToyRetryAt = {},
    ToyConsecutiveBusy = {},
    ToyMissingWarned = {},
    ToysClaimed = 0,
    RJGiftedTypes = {},
    RJGiftedCount = 0,
    RJHoneySpent = 0,
    RJUnitCost = nil,
    RJUnitCostFallback = 10000,
    RJStock = 0,
    PlanterHarvests = 0,
    RJRollsSinceSync = 0,
    RJRollsTotal = 0,
    RJRollsThisCell = 0,
    RHSacrificeKey = nil,
    RJStopReason = "",
    RJLastWork = -math.huge,
    StarTreatsUsed = 0,
    BoostedField = nil,
    BoostedFieldUntil = 0,
    MondoChickPending = false,
    MondoChickRetryAt = 0,
    ViciousPending = false,
    ViciousBusy = false,
    ViciousRetryAt = 0,
    BonusMobPending = nil,
    BonusMobBusy = false,
    BonusMobRetryAt = {},
    BlackBearStopped = false,
    BlackBearPastSet = nil,
    NextWealthClockCheck = 0,
    WealthClockClaims = 0,
    ServerNowFunction = nil,
    BlueJellyBusy = false,
    BlueJellyCell = nil,
    BlueJellyRolls = 0,
    LastBlueJellyCheck = -math.huge,
    LastSpecialEffectScan = -math.huge,
    LastSpecialEffectFarm = os.clock(),
    CurrentQuest = "",
    QuestFarming = false,
    QuestCurrentField = "",
    CurrentQuestMob = "",
    QuestMobRetryAt = {},
    MonsterTypes = nil,
    NPCModuleError = "",
    FlowerEffectCooldown = setmetatable({}, {__mode = "k"}),
    Digging = false,
    AvoidingMob = false,
    MobHoldPosition = false,
    MobRelocating = false,
    MobRelocateTarget = false,
    MobRelocateUntil = 0,
    MobThreatUntil = 0,
    MobLastHumanoid = false,
    MobLastHealth = false,
    MobLastDamageAt = -math.huge,
    MaterialCombat = false,
    MaterialTarget = "",
    MaterialName = "",
    MaterialStats = nil,
    LastMaterialStats = -math.huge,
    BlenderStartedAt = -math.huge,
    BlenderRecipe = "",
    BlenderCount = 0,
    LastBlenderCheck = -math.huge,
    LastMaterialPlanterAction = -math.huge,
    LastNectarCondenserAction = -math.huge,
    NectarCondenserObject = nil,
    MaterialRequirements = {},
    FireflyPending = false,
    FireflyBusy = false,
    FireflyCenter = nil,
    FireflyCenterAt = 0,
    FireflyCooldowns = setmetatable({}, {__mode = "k"}),
    FirefliesCollected = 0,
    LastFireflySeen = -math.huge,
    SproutPending = false,
    SproutBusy = false,
    SproutMarker = false,
    SproutField = "",
    SproutsFarmed = 0,
    LowGraphicsBound = false,
    LowGraphicsWatched = setmetatable({}, {__mode = "k"}),
    -- Weak-keyed set of instances the priority fast-hide already handled:
    -- the generic workspace sweep skips them (41k flower nodes would
    -- otherwise pay optimizeObject TWICE).
    FastHidden = setmetatable({}, {__mode = "k"}),
    -- Ring buffer cho nil-call correlator (remoteTelemetry ghi, correlator
    -- doc khi game LocalScript obfuscated error) — BAT BUOC khoi tao: write
    -- khong guard da tung la load-killer (chunk chet tai badge worker).
    RemoteFireRing = {},
    HoneyRateSamples = {},
    HoneyRateTotal = 0,
    TreatCycleStart = nil,
    TreatCycleBase = 0,
    TreatCycleBudget = 0,
    TreatCycleBoughtHoney = 0,
    TreatFocusKey = nil,
    TreatFocusLevel = nil,
    TreatBusy = false,
    UI = {},
}

ENV.__BSS_KAITUN = Runtime

function connect(signal, callback)
    local connection = signal:Connect(callback)
    table.insert(Runtime.Connections, connection)
    return connection
end

function setStatus(state, detail)
    if Runtime.MeteorPriorityActive and Runtime.MeteorHandling and state ~= "Auto meteor" then return end
    Runtime.State = state or Runtime.State
    Runtime.Detail = detail or ""
    if Runtime.UI and Runtime.UI.SetStatus then
        local combined = tostring(Runtime.State) .. "|" .. tostring(Runtime.Detail)
        if combined ~= Runtime._lastUIStatus then
            Runtime._lastUIStatus = combined
            pcall(Runtime.UI.SetStatus, Runtime.State, Runtime.Detail)
        end
    end
end

-- Background workers refresh the status line at most once per interval so the
-- UI keeps showing the FOREGROUND activity (farm/quest) instead of flickering
-- between systems every pass.
function setStatusBackground(state, detail, seconds)
    if os.clock() >= (Runtime.BackgroundStatusAt or 0) then
        Runtime.BackgroundStatusAt = os.clock() + (seconds or 30)
        setStatus(state, detail)
    end
end

function reportError(scope, err)
    Runtime.LastError = tostring(scope) .. ": " .. tostring(err)
    warn("[BSS Kaitun] " .. Runtime.LastError)
end

function getCharacter(timeout)
    local deadline = os.clock() + (timeout or 20)
    repeat
        local character = Player.Character
        local humanoid = character and character:FindFirstChildOfClass("Humanoid")
        local root = character and character:FindFirstChild("HumanoidRootPart")
        if character and humanoid and root and humanoid.Health > 0 then
            return character, humanoid, root
        end
        task.wait(0.2)
    until not Runtime.Running or os.clock() >= deadline
    return nil
end

function liveCoreValue(name)
    local coreStats = Player:FindFirstChild("CoreStats")
    local value = coreStats and coreStats:FindFirstChild(name)
    if value and value:IsA("ValueBase") then
        return tonumber(value.Value)
    end
    return nil
end

function coreValue(name, fallback)
    local value = liveCoreValue(name)
    if value ~= nil then return value end
    return fallback or 0
end

-- Tracks honey/h over a 10-minute sliding window: only increases count (buying
-- lowers Honey but is not counted negative). Samples every 10s, keeps 10 minutes max.
function Runtime.UpdateHoneyRate()
    local now = os.clock()
    local samples = Runtime.HoneyRateSamples
    if samples[#samples] and now - samples[#samples][1] < 10 then return end
    local honey = liveCoreValue("Honey")
    if honey == nil then return end
    if Runtime.HoneyRateLast ~= nil and honey > Runtime.HoneyRateLast then
        Runtime.HoneyRateTotal += honey - Runtime.HoneyRateLast
    end
    Runtime.HoneyRateLast = honey
    table.insert(samples, {now, Runtime.HoneyRateTotal})
    while #samples > 1 and now - samples[1][1] > 600 do table.remove(samples, 1) end
end

function Runtime.HoneyPerHour()
    Runtime.UpdateHoneyRate()
    local samples = Runtime.HoneyRateSamples
    if #samples < 2 then return 0 end
    local first, last = samples[1], samples[#samples]
    local window = last[1] - first[1]
    if window < 30 then return 0 end
    return (last[2] - first[2]) / window * 3600
end

function getStats(refresh)
    if not okStat or not StatCache then
        return Runtime.LastStats
    end
    local refreshDue = os.clock() - Runtime.LastStatsRefresh >= Config.StatsRefreshMinInterval
    if refresh and refreshDue and not Runtime.StatsRefreshInFlight then
        Runtime.LastStatsRefresh = os.clock()
        Runtime.StatsRefreshInFlight = true
        task.spawn(function()
            local ok, result = pcall(StatCache.Update, StatCache)
            if ok and type(result) == "table" then Runtime.LastStats = result end
            Runtime.StatsRefreshInFlight = false
        end)
        local deadline = os.clock() + Config.StatsRefreshTimeout
        while Runtime.Running and Runtime.StatsRefreshInFlight and os.clock() < deadline do task.wait(0.05) end
    end
    local ok, result = pcall(StatCache.Get, StatCache)
    if ok and type(result) == "table" then
        Runtime.LastStats = result
        return result
    end
    return Runtime.LastStats
end

function pollenRatio()
    local pollen = tonumber(coreValue("Pollen", 0)) or 0
    local capacity = tonumber(coreValue("Capacity", 0)) or 0
    if capacity <= 0 then
        return 0, pollen, capacity
    end
    return pollen / capacity, pollen, capacity
end

function formatNumber(number)
    number = tonumber(number) or 0
    local abs = math.abs(number)
    if abs >= 1e12 then return string.format("%.2fT", number / 1e12) end
    if abs >= 1e9 then return string.format("%.2fB", number / 1e9) end
    if abs >= 1e6 then return string.format("%.2fM", number / 1e6) end
    if abs >= 1e3 then return string.format("%.1fK", number / 1e3) end
    return tostring(math.floor(number + 0.5))
end

-- REMOTE TELEMETRY + GLOBAL SOFT LIMITER: "Remote event invocation discarded
-- (exceeds limit)" = mot remote nao do bi fire qua tan. Track fires/remote
-- rolling 1s; flood >40/s -> warn DUNG TEN remote (de fix dung cho); tong
-- >80/s -> yield nhe de duoi nguong discard (max legit ~35/s, khong anh
-- huong cadence nao).
local remoteFireLog = {}
local globalFireWindowStart, globalFireWindowCount = os.clock(), 0
function remoteTelemetry(name)
    local now = os.clock()
    if now - globalFireWindowStart >= 1 then
        globalFireWindowStart = now
        globalFireWindowCount = 0
    end
    globalFireWindowCount += 1
    local log = remoteFireLog[name]
    if not log or now - log.WindowStart >= 1 then
        log = {Count = 0, WindowStart = now}
        remoteFireLog[name] = log
    end
    log.Count += 1
    -- RING BUFFER cho correlator: khi game LocalScript obfuscated error
    -- "attempt to call a nil value", in ra 30 remote gan nhat + state —
    -- dung de bat thu pham gay loi trong game client.
    Runtime.RemoteFireRing = Runtime.RemoteFireRing or {}
    local ring = Runtime.RemoteFireRing
    ring[#ring + 1] = {T = now, Name = name}
    if #ring > 40 then table.remove(ring, 1) end
    if log.Count == 41 then
        warn("[BSS Kaitun] REMOTE FLOOD: '" .. name
            .. "' >40 fire/giay - day la thu gay 'invocation discarded'")
    end
    while Runtime.Running and globalFireWindowCount > 80 do
        local nowX = os.clock()
        if nowX - globalFireWindowStart >= 1 then break end
        task.wait(0.02)
    end
end

function remoteCall(name, ...)
    local remote = Events:FindFirstChild(name)
    if not remote then
        return false, "missing remote " .. name
    end
    if remote:IsA("RemoteFunction") then
        remoteTelemetry(name)
        local arguments = table.pack(...)
        local packed, completed
        task.spawn(function()
            packed = table.pack(pcall(remote.InvokeServer, remote, table.unpack(arguments, 1, arguments.n)))
            completed = true
        end)
        local deadline = os.clock() + Config.RemoteTimeout
        while Runtime.Running and not completed and os.clock() < deadline do task.wait(0.05) end
        if not completed then return false, "remote timeout: " .. name end
        if not packed[1] then
            return false, packed[2]
        end
        return true, table.unpack(packed, 2, packed.n)
    end
    if remote:IsA("RemoteEvent") or remote:IsA("UnreliableRemoteEvent") then
        remoteTelemetry(name)
        local ok, err = pcall(remote.FireServer, remote, ...)
        return ok, err
    end
    return false, "invalid remote class " .. remote.ClassName
end

function Runtime.ClaimNextBadge()
    local interval = math.max(0.5, tonumber(Config.BadgeClaimInterval) or 1.25)
    if not Config.AutoClaimBadges
        or os.clock() - Runtime.LastBadgeClaim < interval then return false end
    local badges = Config.BadgeNames or {}
    if #badges <= 0 then return false end
    local cursor = math.clamp(tonumber(Runtime.BadgeClaimCursor) or 1, 1, #badges)
    local badgeName = badges[cursor]
    Runtime.LastBadgeClaim = os.clock()
    Runtime.LastBadgeName = badgeName
    Runtime.BadgeChecks += 1
    Runtime.BadgeClaimCursor = cursor >= #badges and 1 or cursor + 1
    local ok = remoteCall("BadgeEvent", "Collect", badgeName)
    if Runtime.BadgeClaimCursor == 1 then task.defer(function() getStats(true) end) end
    return ok
end

function MaterialSystem.Stats(force)
    local now = os.clock()
    if not force and Runtime.MaterialStats
        and now - Runtime.LastMaterialStats < Config.MaterialStatsInterval then
        return Runtime.MaterialStats
    end

    local stats = getStats(force == true)
    if type(stats) == "table" and type(stats.Eggs) == "table" then
        Runtime.MaterialStats = stats
    end

    -- ClientStatCache is delayed or blocked on several mobile executors. This
    -- server snapshot is also the authoritative source for BlenderState.
    -- Single-flight: concurrent workers each firing RetrievePlayerStats can
    -- land out of order and overwrite a newer snapshot with an older one.
    if force or not Runtime.MaterialStats or type(Runtime.MaterialStats.Eggs) ~= "table" then
        if Runtime.ServerStatsInFlight then
            local deadline = os.clock() + (tonumber(Config.StatsRefreshTimeout) or 5)
            while Runtime.Running and Runtime.ServerStatsInFlight and os.clock() < deadline do
                task.wait(0.05)
            end
            return Runtime.MaterialStats or stats or {}
        end
        Runtime.ServerStatsInFlight = true
        local ok, serverStats = remoteCall("RetrievePlayerStats")
        Runtime.ServerStatsInFlight = false
        if ok and type(serverStats) == "table" then
            Runtime.MaterialStats = serverStats
            Runtime.LastStats = serverStats
        end
    end
    Runtime.LastMaterialStats = now
    return Runtime.MaterialStats or stats or {}
end

function MaterialSystem.Amount(material, stats)
    stats = stats or MaterialSystem.Stats(false)
    local inventory = type(stats) == "table" and stats.Eggs or nil
    if type(inventory) ~= "table" then inventory = {} end
    local aliases = MaterialSystem.Aliases[material] or {material}
    local best = tonumber(inventory[material]) or 0
    for _, alias in ipairs(aliases) do
        best = math.max(best, tonumber(inventory[alias]) or 0)
    end
    -- Cold StatCache fallback: read the LIVE per-item counter on the player.
    -- BSS keeps every owned item count (eggs AND planters AND treats) as a
    -- ValueBase under Player.Eggs - the place model confirms planters share
    -- the EggTypes item namespace (PlasticPlanterIcon etc.), and a cold
    -- stats cache at boot must not lock planting out for the session.
    if best <= 0 then
        local eggsFolder = Player:FindFirstChild("Eggs")
        local value = eggsFolder and eggsFolder:FindFirstChild(material)
        -- Alias lookup truoc khi scan: "The Planter Of Plenty" -> "PlentyPlanter"
        -- (strip-space khong bao gio khop ten nay). O(1) moi alias.
        if not value and eggsFolder then
            for _, alias in ipairs(aliases) do
                value = eggsFolder:FindFirstChild(alias)
                if value then break end
            end
        end
        if not value and eggsFolder then
            -- Ten co the camel-case / khong space ("PlasticPlanter") - so
            -- khop strip-space truoc khi tuyet bo, neu khong planting chet
            -- im lang ca session.
            local stripped = material:gsub("%s", "")
            for _, child in ipairs(eggsFolder:GetChildren()) do
                if child.Name:gsub("%s", "") == stripped then
                    value = child
                    break
                end
            end
        end
        if value and value:IsA("ValueBase") then
            best = tonumber(value.Value) or 0
        end
    end
    return best
end

-- CANONICAL PRECOMPUTE: ~90 entries × lower+gsub PER CALL x per-ingredient
-- trong planner loop. Map normalized->canonical build lazy 1 lan (first-wins
-- giu dung thu tu Aliases truoc Recipes nhu ban cu).
local canonicalLookup
function MaterialSystem.Canonical(name)
    if not canonicalLookup then
        canonicalLookup = {}
        local function addKey(canonical)
            local normalized = string.lower(tostring(canonical)):gsub("[^%w]", "")
            if not canonicalLookup[normalized] then
                canonicalLookup[normalized] = tostring(canonical)
            end
        end
        for canonical, aliases in pairs(MaterialSystem.Aliases or {}) do
            addKey(canonical)
            for _, alias in ipairs(aliases) do addKey(alias) end
        end
        for canonical in pairs(MaterialSystem.Recipes or {}) do addKey(canonical) end
    end
    local normalized = string.lower(tostring(name or "")):gsub("[^%w]", "")
    return canonicalLookup[normalized] or tostring(name)
end

function MaterialSystem.Recipe(material)
    local fallback = MaterialSystem.Recipes[material]
    local recipes = MaterialSystem.BlenderRecipes
    if type(recipes) == "table" and type(recipes.Get) == "function" then
        local recipeName = fallback and fallback.Recipe or material
        local ok, result = pcall(recipes.Get, recipeName)
        if ok and type(result) == "table" and type(result.Ingredients) == "table" then
            local ingredients = {}
            for _, ingredient in pairs(result.Ingredients) do
                if type(ingredient) == "table" and ingredient.Type and tonumber(ingredient.Amount) then
                    ingredients[MaterialSystem.Canonical(ingredient.Type)] = tonumber(ingredient.Amount)
                end
            end
            if next(ingredients) then
                return {
                    Recipe = recipeName,
                    Yield = tonumber(result.Yield or result.Amount) or (fallback and fallback.Yield) or 1,
                    Ingredients = ingredients,
                }
            end
        end
    end
    return fallback
end

function MaterialSystem.Display(material)
    return tostring(material):gsub("(%l)(%u)", "%1 %2")
end

function objectPosition(object)
    if not object then return nil end
    if object:IsA("BasePart") then return object.Position end
    if object:IsA("Attachment") then return object.WorldPosition end
    if object:IsA("Model") then return object:GetPivot().Position end
    local part = object:FindFirstChildWhichIsA("BasePart", true)
    return part and part.Position or nil
end

-- FIELD BOUNDS MEMO: zone/platform geometry la TINH (CFrame/Size khong doi)
-- nhung fieldBoundsOf/fieldContainsPosition chay hang tram lan/giay (token
-- scan, coverage, corner-avoid 0.05s tick...) — Model GetBoundingBox la
-- descendant walk. Memo per-instance chi cho con cua FlowerZones.
local fieldBoundsMemo = setmetatable({}, {__mode = "k"})

function fieldContainsPosition(field, position, padding)
    if not field or not position then return false end
    local boundsCFrame, boundsSize
    if field.Parent and field.Parent.Name == "FlowerZones" then
        local memo = fieldBoundsMemo[field]
        if memo then
            boundsCFrame, boundsSize = memo[1], memo[2]
        else
            if field:IsA("BasePart") then
                boundsCFrame, boundsSize = field.CFrame, field.Size
            elseif field:IsA("Model") then
                local ok, cf, size = pcall(field.GetBoundingBox, field)
                if ok then boundsCFrame, boundsSize = cf, size end
            else
                local part = field:FindFirstChildWhichIsA("BasePart", true)
                if part then boundsCFrame, boundsSize = part.CFrame, part.Size end
            end
            if boundsCFrame and boundsSize then
                fieldBoundsMemo[field] = {boundsCFrame, boundsSize}
            end
        end
    else
        -- Non-zone path (hive platform, poly...): giu nguyen khong memo.
        if field:IsA("BasePart") then
            boundsCFrame, boundsSize = field.CFrame, field.Size
        elseif field:IsA("Model") then
            local ok, cf, size = pcall(field.GetBoundingBox, field)
            if ok then boundsCFrame, boundsSize = cf, size end
        else
            local part = field:FindFirstChildWhichIsA("BasePart", true)
            if part then boundsCFrame, boundsSize = part.CFrame, part.Size end
        end
    end
    if not boundsCFrame or not boundsSize then return false end
    local localPoint = boundsCFrame:PointToObjectSpace(position)
    local extra = tonumber(padding) or 0
    return math.abs(localPoint.X) <= boundsSize.X * 0.5 + extra
        and math.abs(localPoint.Z) <= boundsSize.Z * 0.5 + extra
end

-- ZONES CACHE: flowerFieldAtPosition duoc goi hang chuc lan/giay (token scan,
-- coverage point, farm point, mob field...) — moi lan la 1 GetChildren() alloc
-- + 23 lan PointToObjectSpace. Cache list 10s (zones tinh theo server) bo tron
-- phan alloc; chi phi con lai la 23 phep so sanh bounds — bat tranh.
local flowerZonesCache, flowerZonesCacheAt = nil, 0
function getFlowerZoneList()
    local now = os.clock()
    if not flowerZonesCache or now - flowerZonesCacheAt > 10 then
        local zones = workspace:FindFirstChild("FlowerZones")
        flowerZonesCache = zones and zones:GetChildren() or nil
        flowerZonesCacheAt = now
    end
    return flowerZonesCache
end

function flowerFieldAtPosition(position, padding)
    if not position then return nil end
    local zoneList = getFlowerZoneList()
    if not zoneList then return nil end
    for _, field in ipairs(zoneList) do
        if field.Parent and fieldContainsPosition(field, position, padding) then return field end
    end
    return nil
end

    local function fieldBoundsOf(field)
        if not field then return nil, nil end
        -- Memo path cho FlowerZones children (fieldContainsPosition cung viet
        -- cung memo nay — bounds tinh, doc la O(1)).
        if field.Parent and field.Parent.Name == "FlowerZones" then
            local memo = fieldBoundsMemo[field]
            if memo then return memo[1], memo[2] end
            local cf, size
            if field:IsA("BasePart") then
                cf, size = field.CFrame, field.Size
            elseif field:IsA("Model") then
                local ok, c, s = pcall(field.GetBoundingBox, field)
                if ok then cf, size = c, s end
            else
                local part = field:FindFirstChildWhichIsA("BasePart", true)
                if part then cf, size = part.CFrame, part.Size end
            end
            if cf and size then fieldBoundsMemo[field] = {cf, size} end
            return cf, size
        end
        if field:IsA("BasePart") then
            return field.CFrame, field.Size
        elseif field:IsA("Model") then
            local ok, cf, size = pcall(field.GetBoundingBox, field)
            if ok then return cf, size end
            return nil, nil
        end
        local part = field:FindFirstChildWhichIsA("BasePart", true)
        if part then return part.CFrame, part.Size end
        return nil, nil
    end

    -- Distance (XZ plane) from a position to the NEAREST of the field's 4
    -- corners: the corners hold the boundary wall + prop piles, so movement
    -- steers away from them instead of walking into a stall.
    local function fieldCornerDistance(field, position)
        local cf, size = fieldBoundsOf(field)
        if not cf or not size then return nil end
        local halfX = math.max(1, size.X * 0.5)
        local halfZ = math.max(1, size.Z * 0.5)
        local flat = Vector3.new(position.X, 0, position.Z)
        local best
        for _, signX in ipairs({1, -1}) do
            for _, signZ in ipairs({1, -1}) do
                local world = cf:PointToWorldSpace(Vector3.new(halfX * signX, 0, halfZ * signZ))
                local d = (Vector3.new(world.X, 0, world.Z) - flat).Magnitude
                if not best or d < best then best = d end
            end
        end
        return best
    end

    local function fieldCenterPosition(field, atY)
        local cf = fieldBoundsOf(field)
        if not cf then return nil end
        return Vector3.new(cf.Position.X, atY or cf.Position.Y, cf.Position.Z)
    end

    -- ATLAS PHYSICS FLIGHT (mined from atlasbss flyTo): movement by
    -- AlignPosition (OneAttachment, Responsiveness 200, MaxForce huge,
    -- MaxVelocity capped) + AlignOrientation (rigid, heading frozen) while
    -- the Humanoid sits in Physics state. No anchor, no per-frame CFrame
    -- writes. releaseTweenRoot funnels releaseFlight so EVERY existing
    -- supersede/cancel path (cancelMovement, glide runner, new tweenTo,
    -- avoid-mob takeover) destroys the constraints - a leaked Physics state
    -- or constraint would leave the character unable to walk.
    local FLIGHT_POSITION_NAME = "BSSKaitunFlightPosition"
    local FLIGHT_ORIENTATION_NAME = "BSSKaitunFlightOrientation"

    local function releaseFlight()
        if Runtime.FlightNoclipConnection then
            pcall(Runtime.FlightNoclipConnection.Disconnect, Runtime.FlightNoclipConnection)
            Runtime.FlightNoclipConnection = nil
        end
        local root = Runtime.FlightRoot
        Runtime.FlightRoot = nil
        if not root then return end
        pcall(function()
            for _, child in ipairs(root:GetChildren()) do
                if child.Name == FLIGHT_POSITION_NAME
                    or child.Name == FLIGHT_ORIENTATION_NAME then
                    child:Destroy()
                end
            end
            local humanoid = root.Parent
                and root.Parent:FindFirstChildOfClass("Humanoid")
            if humanoid then
                -- Physics state ignores MoveTo: always hand control back,
                -- even when the flight ended mid-air (atlas drops the same
                -- Freefall on arrival).
                humanoid:ChangeState(Enum.HumanoidStateType.Freefall)
            end
        end)
    end

    -- Atlas tuning: far travel pulls GENTLY (atlas tweenTo uses 20; the
    -- snappy 200 is for token chases) - high responsiveness on long legs
    -- rubber-bands and overshoots arrivals.
    local function engageFlight(root, humanoid, position, maxVelocity, responsiveness)
        releaseFlight()
        local ok = pcall(function()
            -- Stale constraints from a superseded flight (atlas cleans the
            -- same way): two AlignPositions fighting is a hard stall.
            for _, child in ipairs(root:GetChildren()) do
                if child.Name == FLIGHT_POSITION_NAME
                    or child.Name == FLIGHT_ORIENTATION_NAME then
                    child:Destroy()
                end
            end
            local attachment = root:FindFirstChild("RootAttachment")
            if not attachment then error("RootAttachment missing") end
            local alignPosition = Instance.new("AlignPosition")
            alignPosition.Name = FLIGHT_POSITION_NAME
            alignPosition.Mode = Enum.PositionAlignmentMode.OneAttachment
            alignPosition.Attachment0 = attachment
            alignPosition.Responsiveness = responsiveness or 200
            alignPosition.MaxForce = math.huge
            alignPosition.MaxVelocity = math.clamp(maxVelocity, 40, 300)
            alignPosition.Position = position
            alignPosition.Parent = root
            local alignOrientation = Instance.new("AlignOrientation")
            alignOrientation.Name = FLIGHT_ORIENTATION_NAME
            alignOrientation.Attachment0 = attachment
            alignOrientation.Mode = Enum.OrientationAlignmentMode.OneAttachment
            alignOrientation.RigidityEnabled = true
            alignOrientation.CFrame = root.CFrame
            alignOrientation.Parent = root
            humanoid:ChangeState(Enum.HumanoidStateType.Freefall)
            humanoid:ChangeState(Enum.HumanoidStateType.Physics)
        end)
        if ok then
            Runtime.FlightRoot = root
            -- ATLAS NOCLIP FLIGHT (tweenTo 7003-7009): a physics pull would
            -- stall on the first cliff/cave wall, so a PreSimulation writer
            -- keeps every character part CanCollide=false for the whole
            -- flight. No manual restore on teardown: the humanoid re-asserts
            -- limb collisions itself the moment the writer is gone (atlas's
            -- stopMovement relies on exactly this).
            local character = root.Parent
            local noclipOk, noclipConnection = pcall(function()
                return RunService.PreSimulation:Connect(function()
                    -- Destroyed-character hardening: stop churning a dead
                    -- subtree the frames between destroy and releaseFlight.
                    if not character.Parent then return end
                    for _, part in ipairs(character:GetDescendants()) do
                        if part:IsA("BasePart") and part.CanCollide then
                            part.CanCollide = false
                        end
                    end
                end)
            end)
            if noclipOk and noclipConnection then
                Runtime.FlightNoclipConnection = noclipConnection
            end
        else
            -- releaseFlight is a no-op here (FlightRoot is only set on
            -- success): tear down whatever got parented before the throw -
            -- a half-attached AlignPosition drags the character forever.
            pcall(function()
                for _, child in ipairs(root:GetChildren()) do
                    if child.Name == FLIGHT_POSITION_NAME
                        or child.Name == FLIGHT_ORIENTATION_NAME then
                        child:Destroy()
                    end
                end
            end)
        end
        return ok
    end

    local function releaseTweenRoot()
    releaseFlight()
    local root = Runtime.TweenRoot
    if root then
        pcall(function()
            root.AssemblyLinearVelocity = Vector3.zero
            root.AssemblyAngularVelocity = Vector3.zero
            root.Anchored = Runtime.TweenRootWasAnchored
        end)
    end
    Runtime.TweenRoot = nil
    Runtime.TweenRootWasAnchored = false
end

function restoreFieldMoveSpeed(expectedGeneration)
    if expectedGeneration ~= nil and Runtime.FieldSpeedGeneration ~= expectedGeneration then return end
    local humanoid = Runtime.FieldSpeedHumanoid
    local original = Runtime.FieldSpeedOriginal
    if humanoid and humanoid.Parent and original ~= nil then
        pcall(function()
            -- If the game changed speed via buff/debuff, do not overwrite the new value.
            if humanoid.WalkSpeed == Config.FieldMoveSpeed then humanoid.WalkSpeed = original end
        end)
    end
    Runtime.FieldSpeedHumanoid = nil
    Runtime.FieldSpeedOriginal = nil
    Runtime.FieldSpeedGeneration = nil
end

function applyFieldMoveSpeed(humanoid, generation)
    restoreFieldMoveSpeed()
    Runtime.FieldSpeedHumanoid = humanoid
    Runtime.FieldSpeedOriginal = humanoid.WalkSpeed
    Runtime.FieldSpeedGeneration = generation
    pcall(function() humanoid.WalkSpeed = Config.FieldMoveSpeed end)
end

-- Glide engine ----------------------------------------------------------------
-- One persistent Heartbeat runner interpolates the anchored root every frame.
-- Per-frame lerp instead of TweenService removes tween spin-up jitter, and
-- consecutive moves retarget without re-anchoring, so chained hops (farm steps,
-- token routes, vicious follow) no longer freeze between steps.
local GLIDE_ANCHOR_GRACE = 0.45

function glideRunnerStep(deltaTime)
    local root = Runtime.TweenRoot
    if not root or not root.Parent then
        Runtime.Glide = nil
        Runtime.TweenRootReleaseAt = nil
        releaseTweenRoot()
        if Runtime.GlideRunnerConnection then
            pcall(Runtime.GlideRunnerConnection.Disconnect, Runtime.GlideRunnerConnection)
            Runtime.GlideRunnerConnection = nil
        end
        return
    end
    local glide = Runtime.Glide
    if glide then
        local current = root.CFrame
        local target = glide.CFrame
        local remaining = (target.Position - current.Position).Magnitude
        -- Rotation-stable glide: interpolate POSITION only and keep the root's
        -- current orientation for the whole flight. Lerping the raw CFrame
        -- toward CFrame.new(position) (identity rotation) spun the character
        -- mid-flight and snapped it again on arrival (user-visible "bi xoay").
        local rotation = current - current.Position
        if remaining <= 0.35 then
            root.CFrame = CFrame.new(target.Position) * rotation
            Runtime.Glide = nil
            Runtime.TweenRootReleaseAt = os.clock() + GLIDE_ANCHOR_GRACE
            return
        end
        -- Ease-out over the last 6 studs: an abrupt constant-speed stop reads
        -- as the character skating across the ground (slippery); decelerating
        -- into the target looks like a normal player braking to a halt.
        local easeSpeed = remaining < 6
            and glide.Speed * (0.35 + 0.65 * remaining / 6)
            or glide.Speed
        local step = math.min(easeSpeed * deltaTime, remaining)
        root.CFrame = CFrame.new(current.Position:Lerp(target.Position, step / remaining)) * rotation
        return
    end
    local releaseAt = Runtime.TweenRootReleaseAt
    if releaseAt and os.clock() >= releaseAt then
        Runtime.TweenRootReleaseAt = nil
        releaseTweenRoot()
        -- Idle: disconnect so idle accounts pay zero Heartbeat dispatches.
        -- ensureGlideRunner() reconnects automatically on the next glide.
        if Runtime.GlideRunnerConnection then
            pcall(Runtime.GlideRunnerConnection.Disconnect, Runtime.GlideRunnerConnection)
            Runtime.GlideRunnerConnection = nil
        end
    end
end

function ensureGlideRunner()
    if Runtime.GlideRunnerConnection then return end
    -- Deliberately NOT via connect(): the runner disconnects and reconnects on
    -- every idle/grace cycle, and each register would leak a dead connection
    -- into Runtime.Connections (unbounded growth over 24/7 sessions).
    local ok, connection = pcall(function()
        return RunService.Heartbeat:Connect(glideRunnerStep)
    end)
    if ok and connection then Runtime.GlideRunnerConnection = connection end
end

-- Field "pathfinding" (geometric): verified against the place model - all
-- 13,685 flower tiles and every one of the 23 FlowerZone Parts are
-- CanCollide=false, so fields are FLAT AND OBSTACLE-FREE and the Roblox
-- navmesh inside them is empty: PathfindingService.ComputeAsync could only
-- ever return the straight line back (pure latency + async stalls). Detours
-- are therefore computed GEOMETRICALLY: a candidate ladder of midpoint arcs
-- (offset perpendicular to the straight segment, far side of the threat
-- first, both legs threat-verified, midpoint clamped into the field).
-- Instant, smooth, zero service calls. Used by the stuck-watchdog walk AND
-- token detours.
function computeFieldPath(rootPosition, position, startField)
    local margin = math.max(0, tonumber(Config.TokenPathMargin) or 4)
    -- Stump Field first: the threat detour below only dodges MOBS, never
    -- geometry, so it cannot route around the stump rim (the bot just walks
    -- off the edge). The measured-grid A* handles that; nil = straight is fine.
    if startField then
        local stumpPath = Runtime.StumpNav.Path(startField, rootPosition, position)
        if stumpPath then return stumpPath end
    end
    local threat = type(Runtime.SegmentThreat) == "function"
        and Runtime.SegmentThreat(rootPosition, position, margin) or nil
    if not threat then
        return nil -- straight line is clear; the caller walks directly
    end
    local from = Vector3.new(rootPosition.X, 0, rootPosition.Z)
    local to = Vector3.new(position.X, 0, position.Z)
    local direction = to - from
    local length = direction.Magnitude
    if length < 4 then return nil end
    direction = direction / length
    local flatThreat = Vector3.new(threat.Position.X, 0, threat.Position.Z)
    local mid = from:Lerp(to, 0.5)
    local perp = Vector3.new(-direction.Z, 0, direction.X)
    -- Detour on the side of the line FARTHER from the threat first.
    local farSide = (mid + perp * 8 - flatThreat).Magnitude
        >= (mid - perp * 8 - flatThreat).Magnitude and 1 or -1
    -- Field clamp: in narrow fields the arc midpoint would exit the bounds.
    -- Project it back INSIDE (5-stud inset) instead of failing the whole
    -- detour - the old give-up made narrow-field detours impossible.
    if startField then
        local boundsCFrame, boundsSize = fieldBoundsOf(startField)
        if boundsCFrame and boundsSize then
            local inverse = boundsCFrame:Inverse()
            local localMid = inverse * Vector3.new(
                mid.X, boundsCFrame.Position.Y, mid.Z)
            local halfX = math.max(0, boundsSize.X / 2 - 5)
            local halfZ = math.max(0, boundsSize.Z / 2 - 5)
            local clamped = boundsCFrame * Vector3.new(
                math.clamp(localMid.X, -halfX, halfX), localMid.Y,
                math.clamp(localMid.Z, -halfZ, halfZ))
            mid = Vector3.new(clamped.X, 0, clamped.Z)
        end
    end
    -- Candidate ladder: far side then near side, offset growing. The first
    -- arc whose BOTH legs are threat-clear wins; arcing around one threat
    -- straight into a second used to kill the detour downstream, now it
    -- just tries the next candidate (threats are 0.5s-cached: cheap).
    local baseOffset = math.max(threat.Radius + margin + 4, 10)
    local height = math.max(rootPosition.Y, position.Y)
    local goal = {Position = Vector3.new(to.X, height, to.Z)}
    for _, grow in ipairs({0, 6, 12}) do
        for _, sideSign in ipairs({farSide, -farSide}) do
            local midPoint = mid + perp * (sideSign * (baseOffset + grow))
            -- Stump rim: the zone rectangle is not the walkable bed, so an arc
            -- that stays "inside the field" can still hang over the edge.
            midPoint = Runtime.StumpNav.Clamp(startField, midPoint) or midPoint
            if not startField
                or flowerFieldAtPosition(
                    Vector3.new(midPoint.X, rootPosition.Y, midPoint.Z), 0) == startField then
                local waypoint = {Position = Vector3.new(midPoint.X, height, midPoint.Z)}
                if not Runtime.SegmentThreat(rootPosition, waypoint.Position, margin)
                    and not Runtime.SegmentThreat(waypoint.Position, goal.Position, margin) then
                    -- Consumers (walkFieldPath, Runtime.DetourWaypoints) walk
                    -- from index 2 assuming usable[1] is the START node - the
                    -- PathfindingService contract this replaced. Returning
                    -- {waypoint, goal} silently skipped the detour leg (and
                    -- made DetourWaypoints re-test the blocked straight line,
                    -- rejecting every geometric detour).
                    local start = {Position = Vector3.new(from.X, height, from.Z)}
                    return {start, waypoint, goal}
                end
            end
        end
    end
    return nil
end

-- Obstacle memory: positions where walking recently ground to a halt. New
-- walks whose straight route passes a fresh memory pathfind IMMEDIATELY
-- instead of re-stalling for the full 1.2s watchdog first.
function rememberStuckSpot(position)
    local now = os.clock()
    Runtime.StuckSpots = Runtime.StuckSpots or {}
    -- Prune expired entries, then cap the list.
    local fresh = {}
    for _, spot in ipairs(Runtime.StuckSpots) do
        if now - spot.At < 60 then table.insert(fresh, spot) end
    end
    table.insert(fresh, {Position = position, At = now})
    while #fresh > 16 do table.remove(fresh, 1) end
    Runtime.StuckSpots = fresh
end

function straightPassesStuckSpot(from, to)
    local now = os.clock()
    local flatFrom = Vector3.new(from.X, 0, from.Z)
    local flatTo = Vector3.new(to.X, 0, to.Z)
    local length = (flatTo - flatFrom).Magnitude
    if length < 4 then return false end
    local steps = math.max(1, math.ceil(length / 4))
    for _, spot in ipairs(Runtime.StuckSpots or {}) do
        if now - spot.At < 60 then
            local flatSpot = Vector3.new(spot.Position.X, 0, spot.Position.Z)
            for step = 0, steps do
                local point = flatFrom:Lerp(flatTo, step / steps)
                if (point - flatSpot).Magnitude <= 8 then return true end
            end
        end
    end
    return false
end

function walkFieldPath(humanoid, root, position, generation)
    local startField = flowerFieldAtPosition(root.Position, Config.TokenFieldPadding)
    local usable = computeFieldPath(root.Position, position, startField)
    if not usable then return false end
    local index = 2
    while index <= #usable do
        local waypoint = usable[index]
        -- Corner cutting: when a LATER waypoint is already closer than the
        -- current one, the character drifted past it - skip ahead instead of
        -- doubling back.
        while index < #usable
            and (root.Position - usable[index + 1].Position).Magnitude
                < (root.Position - waypoint.Position).Magnitude do
            index += 1
            waypoint = usable[index]
        end
        if waypoint.Action == Enum.PathWaypointAction.Jump then
            -- Hop-free movement: skip jump waypoints (AgentCanJump=false keeps
            -- these out of fresh paths anyway).
            index += 1
            continue
        end
        humanoid:MoveTo(waypoint.Position)
        local waypointStart = os.clock()
        local waypointDeadline = waypointStart + 2
        local lastDistance = (root.Position - waypoint.Position).Magnitude
        while Runtime.Running and Runtime.TweenGeneration == generation
            and humanoid.Health > 0 and not Runtime.AvoidingMob
            and (root.Position - waypoint.Position).Magnitude > 3
            and os.clock() < waypointDeadline do
            local distanceNow = (root.Position - waypoint.Position).Magnitude
            if distanceNow < lastDistance - 0.3 then lastDistance = distanceNow end
            -- Give up on a stalled waypoint at 1.5s and move to the next one
            -- (no hop - the corner-avoid glide handles problem spots).
            if os.clock() - waypointStart > 1.5 then break end
            task.wait(0.05)
        end
        if Runtime.TweenGeneration ~= generation then return false end
        -- A mob engaged mid-path: hand control back to the walk loop (it holds
        -- position while threatened and resumes direct walking afterwards).
        if Runtime.AvoidingMob then return false end
        index += 1
    end
    return (root.Position - position).Magnitude <= math.max(4, Config.SmartArrivalDistance + 2)
end

function tweenTo(target, speed, owner, forceWalk, preferGlide)
    local position
    local targetCFrame
    if typeof(target) == "CFrame" then
        targetCFrame = target
        position = target.Position
    elseif typeof(target) == "Vector3" then
        position = target
        targetCFrame = CFrame.new(target)
    elseif typeof(target) == "Instance" then
        position = objectPosition(target)
        targetCFrame = position and CFrame.new(position)
    end
    if not targetCFrame then return false, "invalid target" end

    -- Meteor owns the shared mover as soon as it is detected. This prevents a
    -- farm/quest/shop loop that was already running from immediately replacing
    -- the emergency move with its own destination.
    local movementOwner = tostring(owner or "SmartMove")
    local meteorOwner = string.find(movementOwner, "Meteor", 1, true) == 1
    if Config.AutoMeteor and Runtime.MeteorPriorityActive and not meteorOwner then
        return false, "meteor priority"
    end

    local _, humanoid, root = getCharacter()
    if not root then return false, "character unavailable" end

    -- SAME-TARGET EARLY-OUT: combat loops (vic thorn stand, mondo offset, mob
    -- ride) re-issue CFrame giong heet moi tick — full setup (gen bump,
    -- release, field lookups) moi tick = churn thuan. Cung owner + cung diem
    -- (<1.5 stud) + khong glide dang chay + character da o gan diem: thanh
    -- cong ngay, giu nguyen ownership (khong bump generation vi khong supersede
    -- ai — waiter cu da thoat tu lau).
    if Runtime.MovementOwner == movementOwner and Runtime.LastMoveTarget
        and (Runtime.LastMoveTarget - position).Magnitude < 1.5
        and Runtime.Glide == nil and Runtime.TweenRoot == nil
        and (root.Position - position).Magnitude
            <= math.max(5, tonumber(Config.SmartArrivalDistance) or 6) + 2 then
        return true
    end

    -- Supersede any older move before choosing the new route.
    Runtime.TweenGeneration += 1
    local generation = Runtime.TweenGeneration
    Runtime.Glide = nil
    restoreFieldMoveSpeed()
    releaseTweenRoot()
    Runtime.MovementOwner = movementOwner
    Runtime.LastMoveTarget = position

    local moveSpeed = math.max(tonumber(speed) or Config.TweenSpeed, 1)
    local distance = (root.Position - position).Magnitude
    local startField = flowerFieldAtPosition(root.Position, Config.TokenFieldPadding)
    local targetField = flowerFieldAtPosition(position, 0)
    local walkingInsideField = startField ~= nil and targetField == startField

    -- Always walk when both points are inside the same FlowerZone, exactly like a
    -- normal player. Short non-field moves also walk. Obstruction falls back to tween.
    -- Meteor tokens always walk. If a token is no longer in the current field,
    -- cancel the target instead of tweening the player across fields.
    if forceWalk and not walkingInsideField then
        Runtime.MovementOwner = nil
        return false, "walk target outside current field"
    end
    -- preferGlide bypasses the walk branch: the vic-ride targets a point IN
    -- THE AIR (mob head) whose XZ is inside the field - without this flag the
    -- walk path would ground-follow the mob instead of gliding onto it.
    if forceWalk or (not preferGlide and Config.SmartMove
        and (walkingInsideField or distance <= Config.SmartWalkDistance)) then
        -- GROUND-LEVEL walk goal: token targets carry +1.5 Y - walking at an
        -- elevated point makes the humanoid tip-toe/hop, and the arrival snap
        -- then lifts the character 1.5 studs just to fall right back (the
        -- visible "nhảy lên 1 cái" after each token grab). Walks aim at the
        -- character's own height; glides keep the original target.
        position = Vector3.new(position.X, root.Position.Y, position.Z)
        targetCFrame = CFrame.new(position)
        -- Standing INSIDE a field boosts the walk even when the target is a
        -- few studs past the zone edge (bees drop tokens on field borders all
        -- the time): without this those chases crawl at base 16 speed.
        if startField and (walkingInsideField or distance <= Config.SmartWalkDistance * 3) then
            walkingInsideField = true
        end
        -- Walking needs physics: release a still-anchored root left over from the
        -- previous glide's grace window, otherwise MoveTo silently stalls.
        if Runtime.TweenRoot == root then releaseTweenRoot() end
        if walkingInsideField then applyFieldMoveSpeed(humanoid, generation) end
        -- Obstacle memory: a fresh stuck spot on the straight route engages
        -- pathfinding right away instead of re-stalling for the watchdog.
        if Config.SmartFieldPathfind and walkingInsideField
            and os.clock() >= (Runtime.LastFieldPathfindAt or 0)
                + math.max(2, tonumber(Config.FieldPathfindCooldown) or 6)
            and (straightPassesStuckSpot(root.Position, position)
                or Runtime.StumpNav.Blocked(startField, root.Position, position)) then
            Runtime.LastFieldPathfindAt = os.clock()
            setStatus("Smart move", "Known obstacle ahead - pathfinding early")
            walkFieldPath(humanoid, root, position, generation)
        end
        humanoid:MoveTo(position)
        local maxWalkTime = forceWalk and math.min(4, Config.SmartFieldWalkTimeout)
            or (walkingInsideField and Config.SmartFieldWalkTimeout or 4)
        local walkDeadline = os.clock() + math.clamp(
            distance / math.max(humanoid.WalkSpeed, 1) + 1.5,
            1,
            maxWalkTime
        )
        local mobPaused = false
        local lastWalkTick = os.clock()
        local lastWalkDistance = (root.Position - position).Magnitude
        local stuckTicks = 0
        while Runtime.Running and Runtime.TweenGeneration == generation and humanoid.Health > 0
            and (root.Position - position).Magnitude > Config.SmartArrivalDistance and os.clock() < walkDeadline do
            local now = os.clock()
            if walkingInsideField and Runtime.AvoidingMob then
                -- Time spent jump-dodging mobs does not count toward the MoveTo timeout.
                walkDeadline += now - lastWalkTick
                mobPaused = true
                if Runtime.MobRelocating and typeof(Runtime.MobRelocateTarget) == "Vector3" then
                    -- Avoid-Mob worker and Smart Move issue the same destination, preventing
                    -- a token/field route MoveTo from dragging the player back into danger.
                    humanoid:MoveTo(Runtime.MobRelocateTarget)
                else
                    Runtime.MobHoldPosition = Runtime.MobHoldPosition or root.Position
                    humanoid:Move(Vector3.zero, false)
                    humanoid:MoveTo(Runtime.MobHoldPosition)
                end
            elseif mobPaused then
                mobPaused = false
                Runtime.MobHoldPosition = nil
                humanoid:MoveTo(position)
            end
            -- Atlas-style corner avoidance: near one of the field's 4 corners
            -- the walk glides back to the field center, then resumes straight
            -- at the destination. Skipped when the DESTINATION is itself near
            -- that corner (a corner token must stay chaseable).
            if walkingInsideField and Config.FieldCornerAvoid
                and not mobPaused and not Runtime.AvoidingMob
                and os.clock() >= (Runtime.LastCornerAvoidAt or 0) + 3 then
                local cornerDistance = fieldCornerDistance(startField, root.Position)
                local targetCornerDistance = fieldCornerDistance(startField, position)
                if cornerDistance and cornerDistance < (tonumber(Config.FieldCornerDistance) or 18)
                    and (not targetCornerDistance or targetCornerDistance >= cornerDistance) then
                    local center = fieldCenterPosition(startField, root.Position.Y)
                    -- Threat-blind centers fought the mob detours: only glide
                    -- when the center itself is clear of mobs/hazards.
                    if center and Runtime.SegmentThreat(center, center,
                        math.max(8, tonumber(Config.MobThreatRadius) or 16) + 2) == nil then
                        Runtime.LastCornerAvoidAt = os.clock()
                        setStatus("Smart move", "Near field corner - gliding to center")
                        local cornerStart = os.clock()
                        if Runtime.TweenRoot ~= root then
                            releaseTweenRoot()
                            Runtime.TweenRoot = root
                            Runtime.TweenRootWasAnchored = root.Anchored
                            pcall(function() root.Anchored = true end)
                        end
                        Runtime.TweenRootReleaseAt = nil
                        Runtime.Glide = {
                            CFrame = CFrame.new(center),
                            Speed = math.max(40, tonumber(Config.TweenSpeed) or 85),
                            Generation = generation,
                        }
                        ensureGlideRunner()
                        while Runtime.Running and Runtime.TweenGeneration == generation
                            and Runtime.Glide ~= nil and not Runtime.AvoidingMob
                            and os.clock() - cornerStart < 4 do
                            task.wait(0.05)
                        end
                        Runtime.Glide = nil
                        releaseTweenRoot()
                        -- The detour neither burns the walk timeout nor counts
                        -- as progress; walking resumes exactly where it left.
                        walkDeadline += os.clock() - cornerStart
                        lastWalkTick = os.clock()
                        lastWalkDistance = (root.Position - position).Magnitude
                        stuckTicks = 0
                        humanoid:MoveTo(position)
                    end
                end
            end
            -- Stuck watchdog: walking against a tree/rock/hedge makes no progress.
            -- One pathfinding detour is computed (cooldown-gated), then SmartMove
            -- resumes straight at the target.
            if Config.SmartFieldPathfind and walkingInsideField
                and not mobPaused and not Runtime.AvoidingMob then
                local distanceNow = (root.Position - position).Magnitude
                if distanceNow < lastWalkDistance - 0.5 then
                    lastWalkDistance = distanceNow
                    stuckTicks = 0
                else
                    stuckTicks += 1
                end
                -- Hop-free: stalls are handled by the corner-avoid glide and
                -- the pathfinding detour below - never by bunny-hopping.
                if stuckTicks >= 24 and os.clock() >= (Runtime.LastFieldPathfindAt or 0)
                    + math.max(2, tonumber(Config.FieldPathfindCooldown) or 6) then
                    Runtime.LastFieldPathfindAt = os.clock()
                    stuckTicks = 0
                    rememberStuckSpot(root.Position)
                    setStatus("Smart move", "Stuck - pathfinding around obstacle")
                    local pathStartedAt = os.clock()
                    walkFieldPath(humanoid, root, position, generation)
                    -- Detour time does not burn the walk timeout (same rule as
                    -- mob dodging); otherwise a good path still ends in a glide.
                    walkDeadline += os.clock() - pathStartedAt
                    lastWalkDistance = (root.Position - position).Magnitude
                    humanoid:MoveTo(position)
                end
            end
            lastWalkTick = now
            task.wait(0.05)
        end
        if Runtime.TweenGeneration ~= generation then
            restoreFieldMoveSpeed(generation)
            return false, "move superseded"
        end
        if (root.Position - position).Magnitude <= Config.SmartArrivalDistance then
            restoreFieldMoveSpeed(generation)
            Runtime.MovementOwner = nil
            return true
        end
        restoreFieldMoveSpeed(generation)
        if forceWalk then
            Runtime.MovementOwner = nil
            return false, "walk timeout"
        end
    end

    -- ATLAS PHYSICS FLIGHT branch: far travel without anchoring. Arrival
    -- semantics match the legacy glide (generation-supersede aware, deadline
    -- capped); supersede paths kill the constraints via releaseTweenRoot ->
    -- releaseFlight. Falls through to the anchored glide when disabled.
    -- preferGlide (vic/crab head-rides) keeps the legacy chained-anchor
    -- glide: those retarget up to 20 Hz and per-tick flight cycles would
    -- churn constraints and Freefall-flicker on the mob's head.
    if Config.PhysicsFlight and not preferGlide then
        releaseTweenRoot()
        local flightSpeed = math.clamp(moveSpeed, 40, 300)

        -- ATLAS CAVE RELAY (tweenTo 6961-6969): when the straight ray to the
        -- goal crosses workspace.Cave, fly to a relay field first and
        -- continue from there - pulling straight through the cave wedges the
        -- character into geometry even with noclip. Atlas relays via Spider
        -- Field from 60 above (<25 bees) or Mountain Top from 20 below (25+);
        -- Spider works for every hive, so it is used unconditionally here.
        local relayTarget = position
        if distance > 60 then
            local cave = workspace:FindFirstChild("Cave")
            if cave then
                local relayOk, blocked = pcall(function()
                    local params = RaycastParams.new()
                    params.FilterDescendantsInstances = {cave}
                    params.FilterType = Enum.RaycastFilterType.Include
                    local direction = position - root.Position
                    return workspace:Raycast(root.Position, direction, params) ~= nil
                end)
                if relayOk and blocked then
                    local zones = workspace:FindFirstChild("FlowerZones")
                    local relayZone = zones and zones:FindFirstChild("Spider Field")
                    -- Model-zone safe (the field stack defends against Models
                    -- everywhere else - this path must too or the relay
                    -- silently never fires and we pull straight through the
                    -- cave we just detected).
                    local relayBase = nil
                    if relayZone then
                        if relayZone:IsA("BasePart") then
                            relayBase = relayZone.Position
                        else
                            local part = relayZone:FindFirstChildWhichIsA("BasePart", true)
                            relayBase = part and part.Position or nil
                        end
                    end
                    if relayBase then
                        relayTarget = relayBase + Vector3.new(0, 60, 0)
                    else
                        setStatus("Smart move", "Cave crossing - no relay zone")
                    end
                end
            end
        end

        local routeSucceeded = Runtime.Running and Runtime.TweenGeneration == generation
            and humanoid.Health > 0 and root.Parent ~= nil

        local function flyLeg(goal)
            if not engageFlight(root, humanoid, goal, flightSpeed,
                tonumber(Config.FlightResponsiveness) or 20) then
                return false
            end
            local duration = math.clamp(
                (goal - root.Position).Magnitude / flightSpeed, 0.05, 30)
            local deadline = os.clock() + duration + 1.5
            while Runtime.Running and Runtime.TweenGeneration == generation
                and humanoid.Health > 0 and Runtime.FlightRoot ~= nil
                and os.clock() < deadline do
                if (root.Position - goal).Magnitude <= Config.SmartArrivalDistance then
                    break
                end
                task.wait(0.05)
            end
            -- Ownership guard: a superseding tweenTo already tore OUR
            -- constraints down (and may have engaged ITS OWN flight) - a
            -- blind release here would kill the successor's fresh flight.
            if Runtime.TweenGeneration == generation then releaseFlight() end
            return Runtime.TweenGeneration == generation
                and root.Parent ~= nil
                and (root.Position - goal).Magnitude <= Config.SmartArrivalDistance + 2
        end

        if routeSucceeded then
            if relayTarget ~= position then
                routeSucceeded = flyLeg(relayTarget)
                if routeSucceeded then routeSucceeded = flyLeg(position) end
            else
                routeSucceeded = flyLeg(position)
            end
        end
        if Runtime.TweenGeneration == generation then
            Runtime.MovementOwner = nil
            restoreFieldMoveSpeed(generation)
        end
        return routeSucceeded
            and root.Parent ~= nil
            and (root.Position - position).Magnitude <= Config.SmartArrivalDistance + 4
    end

    -- Reuse the root still anchored by the previous glide when its grace window
    -- has not expired: chained hops (farm steps, token routes, vicious follow)
    -- retarget without toggling Anchored, which is what caused the visible hitch.
    if Runtime.TweenRoot ~= root then
        releaseTweenRoot()
        Runtime.TweenRoot = root
        Runtime.TweenRootWasAnchored = root.Anchored
        pcall(function()
            root.AssemblyLinearVelocity = Vector3.zero
            root.AssemblyAngularVelocity = Vector3.zero
            root.Anchored = true
        end)
    end
    Runtime.TweenRootReleaseAt = nil

    -- Direct route: frame-synced glide via the Heartbeat runner (no TweenService
    -- object churn, no tween spin-up, smooth chained moves).
    local routeSucceeded = Runtime.Running and Runtime.TweenGeneration == generation
        and humanoid.Health > 0 and root.Parent ~= nil
    if routeSucceeded and distance > Config.SmartArrivalDistance then
        Runtime.Glide = {CFrame = targetCFrame, Speed = moveSpeed, Generation = generation}
        ensureGlideRunner()
        local duration = math.clamp(distance / moveSpeed, 0.05, 30)
        local deadline = os.clock() + duration + 1
        while Runtime.Running and Runtime.TweenGeneration == generation and humanoid.Health > 0
            and Runtime.Glide ~= nil and Runtime.Glide.Generation == generation
            and os.clock() < deadline do task.wait(0.05) end
        if Runtime.Glide ~= nil and Runtime.Glide.Generation == generation then
            Runtime.Glide = nil -- timed out; the runner's grace release unanchors later
        end
        routeSucceeded = (root.Position - position).Magnitude <= Config.SmartArrivalDistance
    end

    local arrived = routeSucceeded and (root.Position - position).Magnitude <= Config.SmartArrivalDistance
    if arrived and root.Parent then
        pcall(function()
            -- Rotation-preserving snap: every glide keeps the character's
            -- heading frozen; rewriting the raw targetCFrame here would spin
            -- it one frame before the next move (the visible arrival jerk).
            root.CFrame = CFrame.new(targetCFrame.Position) * (root.CFrame - root.CFrame.Position)
            root.AssemblyLinearVelocity = Vector3.zero
            root.AssemblyAngularVelocity = Vector3.zero
        end)
    end
    if Runtime.TweenGeneration == generation then
        Runtime.MovementOwner = nil
        restoreFieldMoveSpeed(generation)
        -- Deferred release: keep the root anchored briefly so the next chained
        -- move reuses it. The runner unanchors automatically if nothing follows.
        Runtime.TweenRootReleaseAt = os.clock() + GLIDE_ANCHOR_GRACE
    end
    return arrived
end

function cancelMovement()
    Runtime.TweenGeneration += 1
    Runtime.Glide = nil
    Runtime.TweenRootReleaseAt = nil
    Runtime.MovementOwner = nil
    Runtime.LastMoveTarget = nil
    Runtime.Digging = false
    Runtime.ViciousClaimBusy = false
    Runtime.QuestFarming = false
    Runtime.AvoidingMob = false
    Runtime.MaterialCombat = false
    Runtime.MobHoldPosition = nil
    Runtime.MobRelocating = false
    Runtime.MobRelocateTarget = nil
    Runtime.MobRelocateUntil = 0
    Runtime.MobLastHumanoid = nil
    Runtime.MobLastHealth = nil
    Runtime.MobLastDamageAt = -math.huge
    Runtime.FireflyBusy = false
    Runtime.FireflyPending = false
    Runtime.SproutBusy = false
    Runtime.SproutPending = false
    Runtime.SproutMarker = false
    Runtime.SproutField = ""
    -- FarmVicious has no error cleanup on the FarmSource path; a throw leaving
    -- ViciousBusy set would disable vicious farming until re-execution.
    Runtime.ViciousBusy = false
    -- Same for the two planter movers (main loop + planter worker share it).
    Runtime.PlanterBusy = false
    restoreFieldMoveSpeed()
    releaseTweenRoot()
end

-- Register Shutdown early so re-running the script still cleans the old instance,
-- even when that instance is mid-progression and has not reached the main loop.
function Runtime.Shutdown()
    if not Runtime.Running then return end
    Runtime.Running = false
    cancelMovement()
    for _, connection in ipairs(Runtime.Connections) do pcall(connection.Disconnect, connection) end
    Runtime.Connections = {}
    if Runtime.UI.Screen then pcall(Runtime.UI.Screen.Destroy, Runtime.UI.Screen) end
    if Runtime.UI.TopScreen then pcall(Runtime.UI.TopScreen.Destroy, Runtime.UI.TopScreen) end
    if Runtime.UI.Destroy then pcall(Runtime.UI.Destroy) end
    if ENV.__BSS_KAITUN == Runtime then ENV.__BSS_KAITUN = nil end
end

-- PERF: Runtime.Connections là mảng STRONG giữ MỌI connection tạo qua connect().
-- Watch per-object (keepDisabled cho mỗi emitter/trail/beam/light, Animator mỗi
-- bee, ChildAdded mỗi folder...) chết theo instance, nhưng connection object vẫn
-- nằm lại mảng và closure ghim instance chết -> mảng phình VÔ HẠN theo session
-- (sprinkler flood sinh hàng nghìn emitter) -> GC pressure -> drop FPS lũy tiến
-- ("farm một lúc rồi lag"). Prune connection đã chết (Connected = false: instance
-- bị destroy hoặc đã Disconnect) định kỳ để giải phóng closure + instance.
-- Compact 2 con trỏ O(n), không yield giữa chừng nên atomic với connect() khác.
local function pruneConnections()
    local conns = Runtime.Connections
    local n = #conns
    if n == 0 then return 0 end
    local write = 0
    for read = 1, n do
        local conn = conns[read]
        local alive = false
        pcall(function() alive = conn.Connected end)
        if alive then
            write += 1
            conns[write] = conn
        end
    end
    for i = write + 1, n do conns[i] = nil end
    return n - write
end
task.spawn(function()
    while Runtime.Running do
        task.wait(20)
        pruneConnections()
    end
end)

function getPackage(entry)
    return {Category = entry.Category, Type = entry.Type, Amount = entry.Amount}
end

function beeTypePresent(value)
    if value == nil then return false end
    local normalized = string.lower(tostring(value))
    return normalized ~= "" and normalized ~= "none" and normalized ~= "empty" and normalized ~= "nil"
end

function workspaceBeeCount()
    local reference = Player:FindFirstChild("Honeycomb")
    local hive = reference and reference:IsA("ObjectValue") and reference.Value
    local cells = hive and hive:FindFirstChild("Cells")
    if not cells then return 0 end
    local count = 0
    for _, cell in ipairs(cells:GetChildren()) do
        local cellType = cell:FindFirstChild("CellType") or cell:FindFirstChild("BeeType")
        local value = cellType and cellType:IsA("ValueBase") and tostring(cellType.Value) or ""
        if beeTypePresent(value) then count += 1 end
    end
    return count
end

-- beeCount TTL CACHE: 29 call sites, vai site poll 0.05s (wait hatch confirm)
-- va gate per-pass — moi lan = stats.Honeycomb walk + full Cells iteration
-- (~300 instance reads). TTL 0.35s du ngan de hatch confirm khong tre (poll
-- doc duoc con ong moi trong vong ke), markBeeHatched invalidate ngay.
local beeCountCache, beeCountCacheAt = nil, 0
function beeCount()
    local now = os.clock()
    if beeCountCache and now - beeCountCacheAt < 0.35 then
        return beeCountCache
    end
    local stats = getStats(false)
    local honeycomb = stats and stats.Honeycomb
    local count = 0
    if type(honeycomb) == "table" then
        for _, row in pairs(honeycomb) do
            if type(row) == "table" and beeTypePresent(row.Type or row.BeeType) then
                count += 1
            elseif type(row) == "table" then
                for _, cell in pairs(row) do
                    if type(cell) == "table" and beeTypePresent(cell.Type or cell.BeeType) then count += 1 end
                end
            end
        end
    end
    -- Only count replicated evidence. Never invent a local floor after a remote call.
    count = math.max(count, workspaceBeeCount())
    beeCountCache = count
    beeCountCacheAt = now
    return count
end

function hiveCapacity()
    local stats = getStats(false)
    local purchases = stats and stats.Totals and stats.Totals.Purchases
    local capacity = 25 + (tonumber(purchases and purchases.HiveSlots) or 0)
    if capacity >= Runtime.HiveCapacityFloor then Runtime.HiveCapacityFloor = capacity end
    return math.max(capacity, Runtime.HiveCapacityFloor)
end

function rawPackageHas(package, stats)
    if not (okPackages and ItemPackages and stats) then return false end
    local ok, result = pcall(ItemPackages.PlayerHas, package, stats)
    return ok and result == true
end

function currentGearAtLeast(entry, stats)
    if not stats then return false end
    if entry.ForceOwn then return false end
    if entry.Category == "Collector" then
        -- Ranks follow the guide route, not the game's declaration order. Rake at 800
        -- honey must not make the script skip Clippers/Vacuum.
        local ranks = {None = 0, Scooper = 0, Rake = 1, Clippers = 2, Magnet = 2,
            Vacuum = 3, ["Super-Scooper"] = 4, Pulsar = 5, Scissors = 6,
            ["Electro-Magnet"] = 7, ["Honey Dipper"] = 8, ["Bubble Wand"] = 9,
            Scythe = 9, ["Golden Rake"] = 10, ["Spark Staff"] = 11,
            ["Porcelain Dipper"] = 12, ["Petal Wand"] = 13, ["Tide Popper"] = 14,
            ["Dark Scythe"] = 14, Gummyballer = 14}
        local targetRank = ranks[entry.Type]
        return targetRank ~= nil and (ranks[stats.EquippedCollector or "None"] or 0) >= targetRank
    end
    if entry.Category == "Accessory" then
        local ranks = {None = 0, Pouch = 0, Jar = 1, Backpack = 2, Canister = 3,
            ["Mega-Jug"] = 5, Compressor = 6, ["Elite Barrel"] = 7,
            ["Port-O-Hive"] = 8, ["Blue Port-O-Hive"] = 9, ["Red Port-O-Hive"] = 9,
            ["Porcelain Port-O-Hive"] = 10, ["Coconut Canister"] = 11}
        local targetRank = ranks[entry.Type]
        if targetRank then
            local equipped = stats.EquippedBackpack or stats.EquippedContainer or "None"
            return (ranks[equipped] or 0) >= targetRank
        end
    end
    return false
end

function livePlayerHas(entry)
    -- ClientStatCache updates slowly after Purchase on some mobile executors.
    -- Character/Backpack replicate faster than stats as proof for collectors/accessories.
    -- ipairs stops at the first nil, so a hole here would silently skip the
    -- Backpack whenever the character is dead/respawning. Build it dense.
    local containers = {}
    if Player.Character then table.insert(containers, Player.Character) end
    local backpack = Player:FindFirstChildOfClass("Backpack")
    if backpack then table.insert(containers, backpack) end
    for _, container in ipairs(containers) do
        if container then
            local exact = container:FindFirstChild(tostring(entry.Type), true)
            if exact and (exact:IsA("Tool") or exact:IsA("Accessory") or exact:IsA("Model")) then return true end
        end
    end
    return false
end

function playerHas(entry, refresh)
    -- Local proof is required on executors where ItemPackages cannot be required.
    -- Without this, a confirmed purchase is forgotten on the next scheduler pass.
    if Runtime.CompletedGear[entry.Type] then return true end
    -- Starter-gear snapshot (scanned right before the hive claim): covers the
    -- window before stats replicate on rejoin/pre-equipped accounts.
    if Runtime.SeedGear and (Runtime.SeedGear[tostring(entry.Item)]
        or Runtime.SeedGear[tostring(entry.Type)]) then return true end
    local stats = getStats(refresh)
    if currentGearAtLeast(entry, stats) then return true end
    if rawPackageHas(getPackage(entry), stats) then return true end
    if livePlayerHas(entry) then return true end
    if type(entry.SupersededBy) == "table" then
        for _, itemType in ipairs(entry.SupersededBy) do
            -- FULL battery, không chỉ stats: accessory tốt hơn đang ĐEO trên
            -- người / nằm trong backpack / có trong SeedGear snapshot nhưng
            -- chưa kịp replicate vào stats thì CŨNG phải tính là đã có -
            -- nếu không bot vẫn mua cái cũ (đúng case "cũ chưa mua mà đã
            -- có đồ better thì bỏ qua cái cũ").
            local pseudoEntry = {Category = entry.Category, Type = itemType, Item = itemType}
            if Runtime.SeedGear and (Runtime.SeedGear[tostring(itemType)]) then return true end
            if currentGearAtLeast(pseudoEntry, stats) then return true end
            if rawPackageHas({Category = entry.Category, Type = itemType}, stats) then return true end
            if livePlayerHas(pseudoEntry) then return true end
        end
    end
    if entry.Category == "Eggs" and stats and stats.Eggs then
        return (tonumber(stats.Eggs[entry.Type]) or 0) > 0
    end
    return false
end

function packageReadiness(entry)
    local stats = getStats(false)
    local liveHoney = liveCoreValue("Honey")
    local knownHoneyCost = tonumber(entry.HoneyCost)
    if knownHoneyCost and liveHoney ~= nil and liveHoney < knownHoneyCost then return "honey" end
    if not (okPackages and ItemPackages and stats) then
        -- Mobile executors may forbid requiring ItemPackages. Honey-only items can
        -- still be bought safely from their verified fixed cost. Crafted gear gets
        -- one controlled remote probe and is deferred if the server rejects it.
        if knownHoneyCost then return entry.RequiresMaterials and "probe" or "ready" end
        return "unknown"
    end
    local package = getPackage(entry)
    local okReq, unlocked = pcall(ItemPackages.CanPurchase, package, stats)
    local okCost, cost = pcall(ItemPackages.GetCost, package, stats)
    if not okCost or cost == nil then
        -- ItemPackages.GetCost is commonly blocked or returns nil on mobile
        -- executors even though the purchase remote still works. Do not leave a
        -- fresh account parked at its hive when this route already supplies the
        -- verified fixed honey price (Clippers, Backpack, Basic Egg, etc.).
        if knownHoneyCost then return entry.RequiresMaterials and "probe" or "ready" end
        return "unknown"
    end
    local missingHoney, missingMaterial = false, false
    local function checkHoney(amount)
        amount = tonumber(amount)
        if amount ~= nil and liveHoney ~= nil and liveHoney < amount then missingHoney = true end
    end

    if type(cost) == "number" then
        checkHoney(cost)
    elseif type(cost) ~= "table" then
        if knownHoneyCost then return entry.RequiresMaterials and "probe" or "ready" end
        return "unknown"
    elseif tonumber(cost.Honey) then
        checkHoney(cost.Honey)
    end

    local costs = type(cost) == "table" and (cost[1] and cost or {cost}) or {}
    for _, requirement in ipairs(costs) do
        if type(requirement) == "number" then
            checkHoney(requirement)
        elseif type(requirement) == "table" then
            if requirement == cost and tonumber(requirement.Honey) then
                checkHoney(requirement.Honey)
                continue
            end
            local requirementType = tostring(requirement.Category or requirement.Type or requirement.Name or "")
            if string.lower(requirementType) == "honey" then
            -- CoreStats updates faster than ClientStatCache. This prevents a stale
            -- cache from sending the player back to a shop before they can pay.
            local amount = tonumber(requirement.Amount or requirement.Value or requirement.Cost
                or requirement.Price or requirement.Quantity)
                if amount ~= nil then checkHoney(amount)
                elseif not rawPackageHas(requirement, stats) then missingHoney = true end
            elseif not rawPackageHas(requirement, stats) then
                missingMaterial = true
            end
        end
    end
    if missingMaterial then return "material" end
    if missingHoney then return "honey" end
    if okReq and unlocked == false then return "locked" end
    return "ready"
end

-- Next-gear target tracking: which accessory the script is saving honey for
-- right now, with its honey cost. Powers the dedicated UI line and the farm
-- status suffix so the goal stays visible while farming.
function entryCostHoney(entry)
    if okPackages and ItemPackages and type(ItemPackages.GetCost) == "function" then
        local ok, cost = pcall(ItemPackages.GetCost, getPackage(entry), getStats(false))
        if ok then
            if type(cost) == "number" then return cost end
            if type(cost) == "table" then
                if tonumber(cost.Honey) then return tonumber(cost.Honey) end
                local first = cost[1]
                if type(first) == "table" and tonumber(first.Honey) then return tonumber(first.Honey) end
            end
        end
    end
    return tonumber(entry.HoneyCost)
end

function Runtime.SetNextGearTarget(entry)
    if type(entry) ~= "table" then return end
    Runtime.NextGearTarget = {
        Item = tostring(entry.Item or entry.Type or "?"),
        Cost = entryCostHoney(entry),
        At = os.clock(),
    }
end

function Runtime.ClearNextGearTarget()
    Runtime.NextGearTarget = nil
end

function Runtime.GearStatusText()
    local target = Runtime.NextGearTarget
    if type(target) ~= "table" then return "" end
    local cost = tonumber(target.Cost)
    if not cost or cost <= 0 then
        return "Next gear: " .. tostring(target.Item) .. " | saving honey"
    end
    local honey = liveCoreValue("Honey") or 0
    local percent = math.min(100, math.floor(honey / cost * 100 + 0.5))
    return string.format("Next gear: %s | %s / %s honey (%d%%)",
        tostring(target.Item), formatNumber(honey), formatNumber(cost), percent)
end

function findShopItem(entry)
    local shops = workspace:FindFirstChild("Shops")
    local shop = shops and shops:FindFirstChild(entry.Shop, true)
    local items = shop and shop:FindFirstChild("Items")
    local item = items and items:FindFirstChild(entry.Item, true)
    if not item and shop then item = shop:FindFirstChild(entry.Item, true) end
    return item, shop
end

local function moveToShopItem(entry)
    local item, shop = findShopItem(entry)
    if not item then return false end
    setStatus("Buying gear", entry.Item .. " @ " .. entry.Shop)
    local position = objectPosition(item)
    if not position and shop then position = objectPosition(shop) end
    return position and tweenTo(CFrame.new(position + Vector3.new(0, 3, 0)), Config.TweenSpeed, "Shop") or false
end

local function purchaseAndEquip(entry, fastRetry)
    if Runtime.MeteorPriorityActive then return false, "meteor" end
    if Runtime.CompletedGear[entry.Type] then return true, "owned" end
    if playerHas(entry, false) then
        if entry.Category ~= "Eggs" then
            task.spawn(function() remoteCall("ItemPackageEvent", "Equip", getPackage(entry)) end)
        end
        Runtime.CompletedGear[entry.Type] = true
        return true, "owned"
    end

    local purchaseKey = tostring(entry.Category) .. ":" .. tostring(entry.Type)
    local now = os.clock()
    local retryAt = Runtime.PurchaseRetryAt[purchaseKey] or 0
    if retryAt > now then return false, "cooldown", retryAt - now end
    local readiness = packageReadiness(entry)
    if readiness == "unknown" then
        Runtime.PurchaseRetryAt[purchaseKey] = now
            + (fastRetry and Config.StarterDataRetryCooldown or Config.UnknownPurchaseRetryCooldown)
        setStatus("Waiting for shop data", entry.Item)
        task.defer(function() getStats(true) end)
        return false, "unknown"
    elseif readiness ~= "ready" and readiness ~= "probe" then
        return false, readiness
    end
    Runtime.PurchaseRetryAt[purchaseKey] = now + Config.PurchaseRetryCooldown

    local moved = moveToShopItem(entry)
    if moved then
        task.wait(0.3)
    else
        -- Shop model may be renamed/streamed out while the purchase remote is still
        -- valid. Attempt once instead of freezing progression at the missing model.
        setStatus("Buying gear", "Remote fallback: " .. entry.Item)
    end
    if Runtime.MeteorPriorityActive then
        Runtime.PurchaseRetryAt[purchaseKey] = nil
        return false, "meteor"
    end
    local honeyBefore = liveCoreValue("Honey")
    local ok, purchased = remoteCall("ItemPackageEvent", "Purchase", getPackage(entry))
    local remoteConfirmed = ok and purchased == true
    -- Purchase often returns nil even when the server accepted. Equipping immediately
    -- applies the item on success and makes inventory/equipped stats replicate faster.
    if ok and entry.Category ~= "Eggs" then
        remoteCall("ItemPackageEvent", "Equip", getPackage(entry))
    end
    if remoteConfirmed then
        Runtime.CompletedGear[entry.Type] = true
        Runtime.PurchaseRetryAt[purchaseKey] = nil
        task.defer(function() getStats(true) end)
        return true, "purchased"
    end
    task.wait(0.8)
    getStats(true)
    local honeyAfter = liveCoreValue("Honey")
    local honeySpent = honeyBefore ~= nil and honeyAfter ~= nil and honeyAfter < honeyBefore
    local acquired = playerHas(entry, false) or (ok and honeySpent)
    if acquired then
        Runtime.CompletedGear[entry.Type] = true
        Runtime.PurchaseRetryAt[purchaseKey] = nil
        if entry.Category ~= "Eggs" then
            task.spawn(function() remoteCall("ItemPackageEvent", "Equip", getPackage(entry)) end)
        end
        return true, "verified"
    else
        Runtime.PurchaseRetryAt[purchaseKey] = os.clock()
            + (fastRetry and Config.StarterPurchaseRetryCooldown or Config.DeniedPurchaseRetryCooldown)
        local reason = ok and ("server result=" .. tostring(purchased)) or tostring(purchased)
        setStatus("Waiting to buy", entry.Item .. " | " .. reason)
    end
    return false, "purchase_failed"
end

local function resolveHiveFromPlatform(platform)
    local value = platform and platform:FindFirstChild("Hive")
    if value and value:IsA("ObjectValue") then return value.Value end
    return nil
end

local function findOwnedHive()
    local honeycombRef = Player:FindFirstChild("Honeycomb")
    if honeycombRef and honeycombRef:IsA("ObjectValue") and honeycombRef.Value then
        local hive = honeycombRef.Value
        for _, platform in ipairs((workspace:FindFirstChild("HivePlatforms") or workspace):GetChildren()) do
            if resolveHiveFromPlatform(platform) == hive then return hive, platform end
        end
        return hive, nil
    end
    local platforms = workspace:FindFirstChild("HivePlatforms")
    if platforms then
        for _, platform in ipairs(platforms:GetChildren()) do
            local ref = platform:FindFirstChild("PlayerRef")
            if ref and ref:IsA("ObjectValue") and ref.Value == Player then
                return resolveHiveFromPlatform(platform), platform
            end
        end
    end
    local honeycombs = workspace:FindFirstChild("Honeycombs")
    if honeycombs then
        for _, hive in ipairs(honeycombs:GetChildren()) do
            local owner = hive:FindFirstChild("Owner") or hive:FindFirstChild("PlayerRef")
            if owner and owner:IsA("ObjectValue") and owner.Value == Player then return hive, nil end
        end
    end
    return nil
end

local function findFreeHive()
    local platforms = workspace:FindFirstChild("HivePlatforms")
    if platforms then
        for _, platform in ipairs(platforms:GetChildren()) do
            local ref = platform:FindFirstChild("PlayerRef")
            local hive = resolveHiveFromPlatform(platform)
            local owner = hive and (hive:FindFirstChild("Owner") or hive:FindFirstChild("PlayerRef"))
            local free = (not ref or ref.Value == nil) and (not owner or owner.Value == nil)
            local id = hive and hive:FindFirstChild("HiveID")
            if free and id and id:IsA("ValueBase") then return hive, platform, id.Value end
        end
    end
    local honeycombs = workspace:FindFirstChild("Honeycombs")
    if honeycombs then
        for _, hive in ipairs(honeycombs:GetChildren()) do
            local owner = hive:FindFirstChild("Owner") or hive:FindFirstChild("PlayerRef")
            local id = hive:FindFirstChild("HiveID")
            if (not owner or owner.Value == nil) and id and id:IsA("ValueBase") then
                return hive, nil, id.Value
            end
        end
    end
    return nil
end

-- Executor workspace data folder: all per-player files live in ONE place
-- (bss_kaitun_data/) instead of littering the workspace root. Falls back to
-- flat files when the executor has no folder API.
local DataDir = ""
local function dataPath(name)
    if DataDir == "" then
        local isfolderFn = rawget(ENV, "isfolder")
        local makefolderFn = rawget(ENV, "makefolder")
        if type(isfolderFn) == "function" and type(makefolderFn) == "function" then
            pcall(function()
                if not isfolderFn("bss_kaitun_data") then makefolderFn("bss_kaitun_data") end
            end)
            local ok, exists = pcall(isfolderFn, "bss_kaitun_data")
            if ok and exists then DataDir = "bss_kaitun_data/" end
        end
    end
    return DataDir .. name
end

-- One-shot starter-gear scan (runs BEFORE the hive is claimed): names every
-- Tool and Accessory the player holds/wears so progression KNOWS what the
-- account already owns before stats replicate (rejoin with equipped gear, or
-- a pre-set account) - otherwise the scheduler re-buys owned items.
function Runtime.ScanStarterGear()
    if Runtime.SeedGearScanned then return 0 end
    -- Character readiness: scan chay khi character chua spawn thi worn gear
    -- mat mat cho ca session - cho toi 3s truoc khi quet.
    getCharacter(3)
    Runtime.SeedGearScanned = true
    Runtime.SeedGear = {}
    -- ipairs stops at the first nil, so a hole here would silently skip the
    -- Backpack whenever the character is dead/respawning. Build it dense.
    local containers = {}
    if Player.Character then table.insert(containers, Player.Character) end
    local backpack = Player:FindFirstChildOfClass("Backpack")
    if backpack then table.insert(containers, backpack) end
    for _, container in ipairs(containers) do
        if container then
            for _, object in ipairs(container:GetChildren()) do
                if object:IsA("Tool") or object:IsA("Accessory") then
                    Runtime.SeedGear[object.Name] = true
                end
            end
        end
    end
    local names = {}
    for name in pairs(Runtime.SeedGear) do table.insert(names, name) end
    table.sort(names)
    if #names > 0 then
        warn("[BSS Kaitun] Starter gear (" .. #names .. "): " .. table.concat(names, ", "))
        local writefileFn = rawget(ENV, "writefile")
        if type(writefileFn) == "function" then
            pcall(writefileFn, dataPath("bss_kaitun_gear_" .. tostring(Player.UserId) .. ".txt"),
                table.concat(names, "\n"))
        end
    end
    return #names
end

local function claimHive()
    -- SCAN TRUOC early-return: hive da so huu (REJOIN — dung case scan
    -- duoc sinh ra) thi truoc day SeedGear khong bao gio duoc populate ->
    -- scheduler re-buy owned gear khi stats lag. Scan la one-shot + re.
    Runtime.ScanStarterGear()
    if findOwnedHive() then return true end
    setStatus("Init", "Claiming hive")
    for attempt = 1, 12 do
        if not Runtime.Running then return false end
        while Runtime.Running and Runtime.MeteorPriorityActive do task.wait(0.05) end
        local hive, platform, hiveId = findFreeHive()
        if hiveId ~= nil then
            local target = platform and (platform:FindFirstChild("Platform") or platform) or hive
            local position = objectPosition(target)
            if position then tweenTo(CFrame.new(position + Vector3.new(0, 3, 0)), Config.TweenSpeed, "ClaimHive") end
            remoteCall("ClaimHive", hiveId)
            task.wait(1)
            if findOwnedHive() then return true end
        else
            setStatus("Init", "Waiting for free hive (" .. attempt .. "/12)")
            task.wait(Config.RetryDelay)
        end
    end
    return false
end

local function redeemCodes()
    if not Config.RedeemCodes then return end
    -- Codes are ONE-TIME per account: the redeemed set is persisted to an
    -- executor file per UserId, so rejoining or re-running never re-fires
    -- already-used codes (each one costs ~0.5s of remote + wait time).
    if not Runtime.RedeemedCodesLoaded then
        Runtime.RedeemedCodesLoaded = true
        local readfileFn = rawget(ENV, "readfile") or (type(readfile) == "function" and readfile)
        if type(readfileFn) == "function" then
            local ok, content = pcall(readfileFn,
                dataPath("bss_kaitun_codes_" .. tostring(Player.UserId) .. ".txt"))
            if ok and type(content) == "string" then
                for code in string.gmatch(content, "[^\r\n]+") do
                    local trimmed = code:match("^%s*(.-)%s*$")
                    if trimmed ~= "" then Runtime.RedeemedCodes[trimmed] = true end
                end
            end
        end
    end
    local function persistCode(code)
        Runtime.RedeemedCodes[code] = true
        local readfileFn = rawget(ENV, "readfile") or (type(readfile) == "function" and readfile)
        local writefileFn = rawget(ENV, "writefile") or (type(writefile) == "function" and writefile)
        if type(writefileFn) ~= "function" then return end
        local existing = ""
        if type(readfileFn) == "function" then
            local okRead, content = pcall(readfileFn,
                dataPath("bss_kaitun_codes_" .. tostring(Player.UserId) .. ".txt"))
            if okRead and type(content) == "string" then existing = content end
        end
        pcall(writefileFn, dataPath("bss_kaitun_codes_" .. tostring(Player.UserId) .. ".txt"),
            existing .. code .. "\n")
    end
    local function redeemList(codes, label)
        for index, code in ipairs(codes) do
            if not Runtime.Running then return end
            while Runtime.Running and Runtime.MeteorPriorityActive do task.wait(0.05) end
            if type(code) == "string" and code ~= ""
                and not Runtime.RedeemedCodes[code]
                and not Runtime.RedeemedThisRun[code] then
                setStatus("Redeem code", string.format("%s %d/%d - %s", label, index, #codes, code))
                local ok = remoteCall("PromoCodeEvent", code)
                Runtime.RedeemedThisRun[code] = true
                -- Only persist on a successful fire: a failed send must retry
                -- next run; a server-side "already used" answer is impossible
                -- to distinguish from success, but firing a used code once more
                -- is harmless and still gets marked done.
                if ok ~= false then persistCode(code) end
                task.wait(0.45)
            end
        end
    end
    redeemList(Config.PromoCodes, "material")
    if Config.UseBoostCodesEarly then redeemList(Config.BoostCodes, "boost") end
    getStats(true)
end

-- Cross-server memory for tele rewards: world pickups are ONE-TIME per
-- account, so a PER-SPOT ledger file per UserId (executor file storage)
-- remembers exactly which spots this account already handled. The old
-- all-or-nothing "done" marker both over- and under-marked: a crash
-- mid-sweep lost everything (full re-sweep next run), and stopping the
-- script mid-sweep marked unvisited spots done forever. Each spot is now
-- saved the moment it is visited (or confirmed empty), so an interruption
-- loses at most the single spot in flight, and adding spots to
-- TeleRewardSpots later sweeps only the new ones. Delete the file to
-- force a full re-sweep. Keys are ROUNDED COORDINATES - labels duplicate
-- ("Star Jelly" x3...) and would collapse into one entry.
local function teleRewardSpotKey(spot, index)
    local position = spot.CFrame and spot.CFrame.Position
    if position then
        return string.format("%d_%d_%d",
            math.floor(position.X + 0.5),
            math.floor(position.Y + 0.5),
            math.floor(position.Z + 0.5))
    end
    return tostring(index)
end

local function teleRewardFilePath()
    return dataPath("bss_kaitun_rewards_" .. tostring(Player.UserId) .. ".txt")
end

-- Ledger = set of spot keys this account already handled.
local function loadTeleRewardLedger(spots)
    local ledger = {}
    local readfileFn = rawget(ENV, "readfile") or (type(readfile) == "function" and readfile)
    if type(readfileFn) == "function" then
        local ok, content = pcall(readfileFn, teleRewardFilePath())
        if ok and type(content) == "string" then
            if content:find("done", 1, true) then
                -- Legacy full-sweep marker: every configured spot counts.
                for index, spot in ipairs(spots) do
                    ledger[teleRewardSpotKey(spot, index)] = true
                end
            else
                for key in content:gmatch("[^%s\r\n]+") do
                    ledger[key] = true
                end
            end
        end
    end
    return ledger
end

local function saveTeleRewardLedger(ledger)
    local writefileFn = rawget(ENV, "writefile") or (type(writefile) == "function" and writefile)
    if type(writefileFn) ~= "function" then return end
    local keys = {}
    for key in pairs(ledger) do table.insert(keys, key) end
    table.sort(keys)
    pcall(writefileFn, teleRewardFilePath(), table.concat(keys, "\n"))
end

function Runtime.TeleRewardsClaimed()
    -- LEDGER LA NGUON TRUTH DUY NHAT: CollectWorldRewards tu check per-spot
    -- (skip spot da lay) nen ham nay chi con dung cho truy van ben ngoai.
    local spots = Config.TeleRewardSpots or {}
    if #spots == 0 then return true end
    local ledger = loadTeleRewardLedger(spots)
    for index, spot in ipairs(spots) do
        if not ledger[teleRewardSpotKey(spot, index)] then return false end
    end
    return true
end

function Runtime.MarkTeleRewardsDone()
    -- Force-finish: mark every configured spot done.
    local spots = Config.TeleRewardSpots or {}
    local ledger = loadTeleRewardLedger(spots)
    for index, spot in ipairs(spots) do
        ledger[teleRewardSpotKey(spot, index)] = true
    end
    saveTeleRewardLedger(ledger)
end

-- Tele reward phase (from telebss rewards.txt): instantly teleport to each
-- map reward point on game entry, BEFORE claiming hive/hatching. Each point: set
-- CFrame directly onto the reward, stand still + nudge up/down via CFrame
-- to trigger the touch pickup. No tweening, no flying up. Meteor stays top priority.
--
-- AUTO-DETECTION: the Collectibles folder spawns ON DEMAND (absent until the
-- first pickup exists - verified in-game), so each spot re-resolves and re-scans
-- it. A spot is only visited when a live collectible sits within TeleRewardRadius
-- studs AND its decal texture matches the spot's verified reward id: seasonal
-- rewards removed after Beesmas cost nothing (no tele, no dwell), and a normal
-- token drifting past is never mistaken for one. No folder = no teleport, ever.
function Runtime.CollectWorldRewards()
    if not Config.AutoTeleRewards or Runtime.TeleRewardsDone then return false end
    local spots = Config.TeleRewardSpots or {}
    -- Mark done on entry: the progression recovery loop never
    -- re-runs this phase within a single execution.
    Runtime.TeleRewardsDone = true
    if #spots <= 0 then return false end
    -- Per-spot ledger: crash-safe, marks each spot the moment it is handled.
    local ledger = loadTeleRewardLedger(spots)
    local alreadyDone = 0
    for index, spot in ipairs(spots) do
        if ledger[teleRewardSpotKey(spot, index)] then alreadyDone += 1 end
    end
    -- Skip forever once this account swept every one-time reward.
    if alreadyDone >= #spots then
        setStatus("Tele reward", "One-time rewards already collected - skipping")
        warn("[BSS Kaitun] Tele rewards already collected (one-time) - skipping phase")
        return false
    end
    local dwell = math.max(0.3, tonumber(Config.TeleRewardDwellSeconds) or 2)

    local function pin(root, cframe)
        pcall(function()
            root.CFrame = cframe
            root.AssemblyLinearVelocity = Vector3.zero
        end)
    end

    -- Reward identity: a normal token and a world reward are the same Part "C"
    -- with the same Size and FrontDecal/BackDecal, so only the decal texture
    -- tells a real reward from a pollen token drifting past the coordinates.
    local function collectibleTexture(object)
        local decal = object:FindFirstChild("FrontDecal") or object:FindFirstChild("BackDecal")
        return decal and tostring(decal.Texture):match("(%d+)") or nil
    end
    local radius = math.max(1, tonumber(Config.TeleRewardRadius) or 4)
    -- Short grace window: the folder spawns once the first reward replicates.
    local collectiblesFolder = workspace:FindFirstChild("Collectibles")
    local graceDeadline = os.clock() + 3
    while not collectiblesFolder and Runtime.Running
        and not Runtime.MeteorPriorityActive and os.clock() < graceDeadline do
        task.wait(0.25)
        collectiblesFolder = workspace:FindFirstChild("Collectibles")
    end
    -- Bang chung rewards replicate trong session: chi khi co chung thi
    -- empty-spot moi duoc persist (an toan cho reward den muon).
    if collectiblesFolder and #collectiblesFolder:GetChildren() > 0 then
        Runtime.TeleSawCollectibles = true
    end

    local visitedInstances = {}
    local skipped = 0
    for index, spot in ipairs(spots) do
        if not Runtime.Running then break end
        while Runtime.Running and Runtime.MeteorPriorityActive do task.wait(0.1) end
        if not Runtime.Running then break end
        local key = teleRewardSpotKey(spot, index)
        if ledger[key] then continue end -- this account already took it
        local _, _, root = getCharacter(8)
        if not root then continue end
        -- Re-resolve per spot: the folder can appear mid-sweep. A nil folder
        -- used to fall through to a BLIND teleport to spot.CFrame, which is how
        -- the bot visited long-dead reward coordinates.
        collectiblesFolder = workspace:FindFirstChild("Collectibles")
        if not collectiblesFolder then
            skipped += 1
            continue -- left unmarked: retry next session instead of guessing
        end
        local children = collectiblesFolder:GetChildren()
        if #children > 0 then Runtime.TeleSawCollectibles = true end
        if not spot.Texture then
            -- No verified reward texture for this coordinate -> never teleport.
            -- Proximity alone cannot tell a reward from a normal token parked on
            -- the same spot (identical Part "C", Size and decal structure).
            -- Left unmarked so a restored seasonal reward can be picked up once
            -- its texture id is added to the config.
            skipped += 1
            continue
        end
        -- Nearest live collectible within the radius AND carrying this spot's
        -- reward texture.
        local best, bestPosition, bestDistance
        for _, object in ipairs(children) do
            if not visitedInstances[object] then
                local position = objectPosition(object)
                if position then
                    local distance = (position - spot.CFrame.Position).Magnitude
                    if distance <= radius and (not bestDistance or distance < bestDistance) then
                        if collectibleTexture(object) == tostring(spot.Texture) then
                            best, bestPosition, bestDistance = object, position, distance
                        end
                    end
                end
            end
        end
        if not best then
            skipped += 1
            -- Empty-mark CHI persist khi Collectibles da tung co noi dung
            -- trong session (reward chua replicate -> cham do co the la
            -- token thuong gan do, hoac reward dang tren duong): neu khong
            -- thi cham do duoc retry o session sau thay vi mat vinh vien.
            if Runtime.TeleSawCollectibles then
                ledger[key] = true
                saveTeleRewardLedger(ledger)
            end
            continue -- reward removed (e.g. Beesmas ended) - zero time spent
        end
        visitedInstances[best] = true
        local targetCFrame = CFrame.new(bestPosition)
        setStatus("Tele reward", string.format("%d/%d %s", index, #spots, tostring(spot.Label or "reward")))
        pin(root, targetCFrame)
        -- Stand on the reward point, nudging up/down to trigger the touch pickup.
        local deadline = os.clock() + dwell
        while Runtime.Running and not Runtime.MeteorPriorityActive and os.clock() < deadline do
            local _, _, currentRoot = getCharacter(2)
            if not currentRoot then break end
            pin(currentRoot, targetCFrame + Vector3.new(0, 1, 0))
            task.wait(0.12)
            pin(currentRoot, targetCFrame)
            task.wait(0.12)
        end
        Runtime.TeleRewardsCollected += 1
        -- Save the moment the spot is handled: mid-sweep crashes keep every
        -- earlier spot marked (the old code lost the whole sweep).
        ledger[key] = true
        saveTeleRewardLedger(ledger)
    end
    local remaining = 0
    for index, spot in ipairs(spots) do
        if not ledger[teleRewardSpotKey(spot, index)] then remaining += 1 end
    end
    setStatus("Tele reward", string.format("Done %d/%d spots (%d empty, %d already had, %d left) - moving to hive claim",
        Runtime.TeleRewardsCollected, #spots, skipped, alreadyDone, remaining))
    task.wait(0.2)
    return true
end

local function rawEggCount(eggType)
    local stats = getStats(false)
    return tonumber(stats and stats.Eggs and stats.Eggs[eggType]) or 0
end

local function eggCount(eggType)
    if eggType == "Basic" and Runtime.BasicEggShadow ~= nil
        and os.clock() < Runtime.BasicEggShadowUntil then
        return Runtime.BasicEggShadow
    end
    return rawEggCount(eggType)
end

local function setBasicEggShadow(count)
    Runtime.BasicEggShadow = math.max(0, tonumber(count) or 0)
    Runtime.BasicEggShadowUntil = os.clock() + Config.LocalStateHoldDuration
end

local function creditBasicEgg()
    setBasicEggShadow(eggCount("Basic") + 1)
end

local function consumeBasicEgg()
    setBasicEggShadow(math.max(0, eggCount("Basic") - 1))
end

local function buyBasicEgg()
    if Runtime.MeteorPriorityActive then return false end
    if eggCount("Basic") > 0 then
        Runtime.WaitingForEggFunds = false
        return true
    end
    if not Config.AutoBuyBasicEggs then return false end
    local purchaseKey = "Eggs:Basic"
    if (Runtime.PurchaseRetryAt[purchaseKey] or 0) > os.clock() then return false end
    local readiness = packageReadiness(Config.BasicEgg)
    local fallbackProbe = readiness == "unknown"
    if readiness == "honey" then
        Runtime.WaitingForEggFunds = true
        Runtime.ProgressStage = "Saving honey for Basic Egg"
        setStatus("Farm egg money", "Not enough honey - no Purchase call")
        return false
    elseif readiness == "locked" or readiness == "material" then
        setStatus("Basic Egg locked", readiness)
        return false
    elseif readiness == "unknown" then
        -- The user-confirmed ItemPackageEvent remote works globally. On executors
        -- that cannot require ItemPackages, probe it directly instead of repeatedly
        -- tweening to Basic Shop merely to check the price.
        setStatus("Buying Basic Egg", "Remote fallback - skip the dispenser")
    end
    Runtime.WaitingForEggFunds = false
    Runtime.PurchaseRetryAt[purchaseKey] = os.clock() + Config.PurchaseRetryCooldown
    setStatus("Buying Basic Egg", "Buying eggs for the hive")
    local before = eggCount("Basic")
    local beforeRaw = rawEggCount("Basic")
    local honeyBefore = liveCoreValue("Honey")
    if Runtime.MeteorPriorityActive then
        Runtime.PurchaseRetryAt[purchaseKey] = nil
        return false
    end
    local ok, result = remoteCall("ItemPackageEvent", "Purchase", getPackage(Config.BasicEgg))
    local remoteConfirmed = ok and result == true
    if remoteConfirmed then
        creditBasicEgg()
        Runtime.WaitingForEggFunds = false
        Runtime.PurchaseRetryAt[purchaseKey] = nil
        task.defer(function() getStats(true) end)
        return true
    end
    task.wait(0.8)
    getStats(true)
    local afterRaw = rawEggCount("Basic")
    local honeyAfter = liveCoreValue("Honey")
    local honeySpent = honeyBefore ~= nil and honeyAfter ~= nil and honeyAfter < honeyBefore
    local acquired = afterRaw > beforeRaw or (ok and honeySpent)
    if not acquired then
        Runtime.PurchaseRetryAt[purchaseKey] = os.clock()
            + (fallbackProbe and Config.UnknownPurchaseRetryCooldown or Config.DeniedPurchaseRetryCooldown)
        if packageReadiness(Config.BasicEgg) == "honey" then Runtime.WaitingForEggFunds = true end
        setStatus("Waiting for Basic Egg", ok and ("server result=" .. tostring(result)) or tostring(result))
    else
        setBasicEggShadow(math.max(before + 1, afterRaw))
        Runtime.WaitingForEggFunds = false
    end
    if acquired then Runtime.PurchaseRetryAt[purchaseKey] = nil end
    return acquired
end

local function eggFundingBlocked()
    if not Runtime.WaitingForEggFunds then return false end
    if eggCount("Basic") > 0 then
        Runtime.WaitingForEggFunds = false
        return false
    end
    local readiness = packageReadiness(Config.BasicEgg)
    if readiness == "honey" then return true end
    Runtime.WaitingForEggFunds = false
    return false
end

local function hatchResponseAccepted(ok, beforeEggs, remaining, success)
    if not ok then return false end
    if success == true or remaining == true then return true end
    for _, result in pairs({remaining, success}) do
        if type(result) == "table" and (result.Success == true or result.Succeeded == true or result.Ok == true) then
            return true
        end
    end
    local remainingEggs = tonumber(remaining)
    if remainingEggs ~= nil then
        return beforeEggs > 0 and remainingEggs < beforeEggs
    end
    return false
end

local function applyHatchResponse(eggType, remaining, success, honeycomb, discoveredBees, eggUses)
    if success ~= true or not okStat or type(StatCache) ~= "table" or type(StatCache.Set) ~= "function" then return end
    pcall(StatCache.Set, StatCache, {"Eggs", eggType}, remaining)
    if type(honeycomb) == "table" then pcall(StatCache.Set, StatCache, "Honeycomb", honeycomb) end
    if discoveredBees ~= nil then pcall(StatCache.Set, StatCache, "DiscoveredBees", discoveredBees) end
    if eggUses ~= nil then pcall(StatCache.Set, StatCache, {"Totals", "EggUses"}, eggUses) end
    local ok, refreshed = pcall(StatCache.Get, StatCache)
    if ok and type(refreshed) == "table" then Runtime.LastStats = refreshed end
end

local function hiveCellKey(x, y)
    return tostring(x) .. ":" .. tostring(y)
end

local function hiveCellData(x, y)
    local stats = getStats(false)
    local honeycomb = stats and stats.Honeycomb
    if type(honeycomb) ~= "table" then return nil end
    local direct = honeycomb[tostring(x) .. "," .. tostring(y)]
        or honeycomb[tostring(x) .. ":" .. tostring(y)]
    if type(direct) == "table" then return direct end
    local row = honeycomb[x] or honeycomb[tostring(x)]
    if type(row) == "table" then
        local cell = row[y] or row[tostring(y)]
        if type(cell) == "table" then return cell end
    end
    for _, cell in pairs(honeycomb) do
        if type(cell) == "table" then
            local cellX = tonumber(cell.CellX or cell.X or cell.Column)
            local cellY = tonumber(cell.CellY or cell.Y or cell.Row)
            if cellX == x and cellY == y then return cell end
        end
    end
    return nil
end

local function workspaceHiveCellOccupied(x, y)
    local reference = Player:FindFirstChild("Honeycomb")
    local hive = reference and reference:IsA("ObjectValue") and reference.Value
    local cells = hive and hive:FindFirstChild("Cells")
    if not cells then return false end
    local cell = cells:FindFirstChild("C" .. tostring(x) .. "," .. tostring(y))
        or cells:FindFirstChild(tostring(x) .. "," .. tostring(y))
    if not cell then return false end
    local cellType = cell:FindFirstChild("CellType") or cell:FindFirstChild("BeeType")
    local value = cellType and cellType:IsA("ValueBase") and tostring(cellType.Value) or ""
    return beeTypePresent(value)
end

local function hiveCellOccupied(x, y)
    if workspaceHiveCellOccupied(x, y) then return true end
    -- Reservations are a short-lived bridge until the hive replicates; they
    -- expire so a false-positive hatch cannot shrink the usable cells forever.
    local reservedUntil = Runtime.ReservedHiveCells[hiveCellKey(x, y)]
    if reservedUntil then
        if os.clock() < reservedUntil then return true end
        Runtime.ReservedHiveCells[hiveCellKey(x, y)] = nil
    end
    local cell = hiveCellData(x, y)
    return type(cell) == "table" and beeTypePresent(cell.Type or cell.BeeType)
end

local function waitForHatchConfirmation(beforeBees, x, y, timeout)
    local deadline = os.clock() + (timeout or 2)
    -- StatCache.Update may yield for hundreds of milliseconds on mobile. Refresh
    -- it off-thread and let the fast replicated hive check drive progression.
    task.defer(function() getStats(true) end)
    repeat
        if workspaceHiveCellOccupied(x, y) or beeCount() > beforeBees then return true end
        task.wait(0.05)
    until not Runtime.Running or os.clock() >= deadline
    return workspaceHiveCellOccupied(x, y) or beeCount() > beforeBees
end

local function markBeeHatched(x, y)
    Runtime.ReservedHiveCells[hiveCellKey(x, y)] = os.clock() + 120
    consumeBasicEgg()
    Runtime.WaitingForEggFunds = false
    -- Hatch lam doi bee count: invalidate cache de cac poll sau thay ngay.
    beeCountCacheAt = 0
    -- Async stats refresh: bee da duoc chung minh boi hatch response nen
    -- vong chinh chay tiep bang cache non-blocking.
    task.defer(function() getStats(true) end)
end

local function hatchOneBasicEgg()
    if Runtime.MeteorPriorityActive then return false end
    local beforeBees = beeCount()
    setStatus("Hatching Basic Egg", string.format("Hive %d/%d bee", beforeBees, hiveCapacity()))

    -- ClaimHive grants a free Basic Egg, but ClientStatCache can arrive late. Try
    -- the center cell first before walking to the dispenser or spending honey.
    if eggCount("Basic") <= 0 and beforeBees <= 0 then
        local beforeEggs = eggCount("Basic")
        if Runtime.MeteorPriorityActive then return false end
        local ok, remaining, success, honeycomb, discoveredBees, eggUses = remoteCall("ConstructHiveCellFromEgg", 3, 3, "Basic", 1)
        applyHatchResponse("Basic", remaining, success, honeycomb, discoveredBees, eggUses)
        local accepted = hatchResponseAccepted(ok, beforeEggs, remaining, success)
        -- ACCEPTED = server da bao success: tind ngay, dung doi honeycomb
        -- table hoac confirm nua (animation no~ 3-4s se lam confirm fail ->
        -- loop ban remote hang loat vao cac o ke = dung yen hang chuc giay).
        if accepted
            or (ok and success == true and type(honeycomb) == "table")
            or waitForHatchConfirmation(beforeBees, 3, 3, accepted and 1.5 or 0.45) then
            markBeeHatched(3, 3)
            return true
        end
        task.defer(function() getStats(true) end)
    end
    if eggCount("Basic") <= 0 and not buyBasicEgg() then return false end

    local order = {{3, 3}, {3, 4}, {3, 5}, {2, 3}, {4, 3}}
    -- The game's HoneycombTools iterates CellX 1..5 and CellY 1..10.
    for x = 1, 5 do
        for y = 1, 10 do table.insert(order, {x, y}) end
    end
    local seen = {}
    for _, cell in ipairs(order) do
        if Runtime.MeteorPriorityActive then return false end
        local key = cell[1] .. ":" .. cell[2]
        if not seen[key] and not hiveCellOccupied(cell[1], cell[2]) then
            seen[key] = true
            local beforeEggs = eggCount("Basic")
            local ok, remaining, success, honeycomb, discoveredBees, eggUses = remoteCall(
                "ConstructHiveCellFromEgg", cell[1], cell[2], "Basic", 1
            )
            applyHatchResponse("Basic", remaining, success, honeycomb, discoveredBees, eggUses)
            local accepted = hatchResponseAccepted(ok, beforeEggs, remaining, success)
            -- ACCEPTED = tin ngay (xem giai thich o nhanh (3,3) ben tren):
            -- khong thi loop chay 55 o x (remote + confirm 0.45s) = dung yen
            -- hang chuc giay va dot trung.
            if accepted
                or (ok and success == true and type(honeycomb) == "table")
                or waitForHatchConfirmation(beforeBees, cell[1], cell[2], accepted and 1.5 or 0.45) then
                markBeeHatched(cell[1], cell[2])
                return true
            end
        end
    end
    task.defer(function() getStats(true) end)
    return beeCount() > beforeBees
end

function Runtime.NormalizeEventBeeName(value)
    local normalized = string.lower(tostring(value or "")):gsub("[^%w]", "")
    normalized = normalized:gsub("jelly$", ""):gsub("egg$", ""):gsub("bee$", "")
    return normalized
end

function Runtime.EventBeeInventory(entry, stats)
    stats = stats or MaterialSystem.Stats(false)
    local inventory = type(stats) == "table" and stats.Eggs or nil
    if type(inventory) ~= "table" then return 0, nil end
    local wanted = Runtime.NormalizeEventBeeName(entry.Type)
    for key, value in pairs(inventory) do
        local rawName = string.lower(tostring(key)):gsub("[^%w]", "")
        local amount = tonumber(value) or 0
        -- Permanent Event Jelly proves ownership but is not an egg and must not
        -- be sent to an empty hive cell as if it were one.
        if amount > 0 and not rawName:find("jelly", 1, true)
            and Runtime.NormalizeEventBeeName(key) == wanted then
            return amount, tostring(key)
        end
    end
    return 0, nil
end

function Runtime.EventBeeInHive(entry, stats)
    local wanted = Runtime.NormalizeEventBeeName(entry.Type)
    local reference = Player:FindFirstChild("Honeycomb")
    local hive = reference and reference:IsA("ObjectValue") and reference.Value
    local cells = hive and hive:FindFirstChild("Cells")
    if cells then
        for _, cell in ipairs(cells:GetChildren()) do
            local cellType = cell:FindFirstChild("CellType") or cell:FindFirstChild("BeeType")
            if cellType and cellType:IsA("ValueBase")
                and Runtime.NormalizeEventBeeName(cellType.Value) == wanted then return true end
        end
    end

    stats = stats or MaterialSystem.Stats(false)
    local honeycomb = type(stats) == "table" and stats.Honeycomb or nil
    local visited = {}
    local function scan(value)
        if type(value) == "string" then return Runtime.NormalizeEventBeeName(value) == wanted end
        if type(value) ~= "table" or visited[value] then return false end
        visited[value] = true
        if scan(value.Type) or scan(value.BeeType) then return true end
        for _, child in pairs(value) do if scan(child) then return true end end
        return false
    end
    return scan(honeycomb)
end

function Runtime.EventBeeDiscovered(entry, stats)
    stats = stats or MaterialSystem.Stats(false)
    local discovered = type(stats) == "table" and stats.DiscoveredBees or nil
    if type(discovered) ~= "table" then return false end
    local wanted, visited = Runtime.NormalizeEventBeeName(entry.Type), {}
    local function scan(key, value)
        if type(key) == "string" and value ~= false and value ~= 0
            and Runtime.NormalizeEventBeeName(key) == wanted then return true end
        if type(value) == "string" then return Runtime.NormalizeEventBeeName(value) == wanted end
        if type(value) ~= "table" or visited[value] then return false end
        visited[value] = true
        for childKey, child in pairs(value) do if scan(childKey, child) then return true end end
        return false
    end
    return scan(nil, discovered)
end

function Runtime.EventBeePackages(entry)
    local result = {}
    for _, packageType in ipairs(entry.PackageTypes or {entry.Type}) do
        table.insert(result, {Category = entry.Category or "Eggs", Type = packageType, Amount = 1})
    end
    return result
end

function Runtime.EventBeeOwned(entry, stats)
    if Runtime.EventBeePurchased[entry.Type] then return true end
    stats = stats or MaterialSystem.Stats(false)
    if Runtime.EventBeeInHive(entry, stats) or Runtime.EventBeeDiscovered(entry, stats) then return true end
    if Runtime.EventBeeInventory(entry, stats) > 0 then return true end
    for _, package in ipairs(Runtime.EventBeePackages(entry)) do
        if rawPackageHas(package, stats) then return true end
    end
    return false
end

function Runtime.TicketCount(stats)
    stats = stats or MaterialSystem.Stats(false)
    local inventory = type(stats) == "table" and stats.Eggs or nil
    return math.max(0, math.floor(tonumber(inventory and (inventory.Ticket or inventory.Tickets)) or 0))
end

function Runtime.EventBeePackage(entry, stats)
    local candidates = Runtime.EventBeePackages(entry)
    if okPackages and ItemPackages and stats then
        for _, package in ipairs(candidates) do
            local ok, cost = pcall(ItemPackages.GetCost, package, stats)
            if ok and cost ~= nil then return package end
        end
    end
    -- Egg system names event eggs by bee type (Basic uses Type="Basic").
    return candidates[1] or {Category = "Eggs", Type = entry.Type, Amount = 1}
end

function Runtime.NextEventBee(refresh)
    -- The buy loop runs every 0.5s but must not force RetrievePlayerStats/StatCache
    -- every tick: only refresh when EventBeeStatsRefreshInterval is due; between
    -- checks use cached stats. At this rate tickets are still bought within ~2s of
    -- becoming affordable.
    if refresh and os.clock() - Runtime.LastEventBeeStatsRefresh
        < math.max(0.5, tonumber(Config.EventBeeStatsRefreshInterval) or 2) then
        refresh = false
    elseif refresh then
        Runtime.LastEventBeeStatsRefresh = os.clock()
    end
    local stats = MaterialSystem.Stats(refresh == true)
    local tickets = Runtime.TicketCount(stats)
    for _, entry in ipairs(Config.EventBeeSequence or {}) do
        if not Runtime.EventBeeOwned(entry, stats) then return entry, tickets, stats end
    end
    return nil, tickets, stats
end

function Runtime.BuyNextEventBee()
    if not Config.AutoBuyEventBees or not Config.Enabled or Runtime.EventBeeBusy
        or Runtime.MeteorPriorityActive or Runtime.BossBusy
        or Runtime.HoneystormBusy or Runtime.PuffshroomBusy then return false end
    local now = os.clock()
    if now - Runtime.LastEventBeeCheck < math.max(0.2, tonumber(Config.EventBeeCheckInterval) or 0.5) then
        return false
    end
    Runtime.LastEventBeeCheck = now
    local entry, tickets, stats = Runtime.NextEventBee(true)
    Runtime.EventBeePending = entry or false
    if not entry then return false end
    -- Claimer bees (Vicious) are not shop packages: firing Purchase here would
    -- be rejected and burn the retry cooldown. Runtime.ClaimViciousBee owns them.
    if entry.Claimer then return false end

    local required = math.max(0, math.floor(tonumber(entry.TicketCost) or 0))
    -- Strict order: below 500 for Tabby/Photon keep the tickets; do not skip ahead
    -- to buy the 250-cost Cobalt/Crimson first.
    if tickets < required then return false end
    local purchaseKey = "EventBee:" .. tostring(entry.Type)
    if (Runtime.PurchaseRetryAt[purchaseKey] or 0) > now then return false end

    Runtime.EventBeeBusy = true
    Runtime.PurchaseRetryAt[purchaseKey] = now + math.max(2, tonumber(Config.EventBeeRetryCooldown) or 12)
    setStatus("Buying Event Bee", string.format("%s | %d/%d tickets", entry.Item, tickets, required))
    local package = Runtime.EventBeePackage(entry, stats)
    if Runtime.MeteorPriorityActive then
        Runtime.EventBeeBusy = false
        Runtime.PurchaseRetryAt[purchaseKey] = nil
        return false
    end
    local ok, result = remoteCall("ItemPackageEvent", "Purchase", package)
    task.wait(0.8)
    local refreshed = MaterialSystem.Stats(true)
    local ticketsAfter = Runtime.TicketCount(refreshed)
    local acquired = Runtime.EventBeeOwned(entry, refreshed)
        or (ok and result == true) or (required > 0 and ticketsAfter <= tickets - required)
    if acquired then
        Runtime.EventBeePurchased[entry.Type] = true
        Runtime.EventBeesPurchased += 1
        Runtime.EventBeePending = false
        Runtime.PurchaseRetryAt[purchaseKey] = nil
        setStatus("Bought Event Bee", entry.Item .. " | " .. tostring(ticketsAfter) .. " tickets left")
    elseif ok then
        -- Remote CHAP NHAN (ok) nhung khong detect duoc success (stats lag
        -- qua 12s retry tren executor mobile): event bee egg la MUA HANG LOAT
        -- - re-fire lam thu hai = mat ticket. Backoff dai de stats kip gap.
        Runtime.PurchaseRetryAt[purchaseKey] = os.clock() + 120
        setStatus("Waiting for Event Bee", entry.Item .. " | unconfirmed - 120s settle")
    else
        setStatus("Waiting for Event Bee", entry.Item .. " | server result=" .. tostring(result))
    end
    Runtime.EventBeeBusy = false
    return acquired
end

function Runtime.HatchNextEventBee()
    if not Config.AutoHatchEventBees or Runtime.MeteorPriorityActive then return false end
    local stats = MaterialSystem.Stats(false)
    for _, entry in ipairs(Config.EventBeeSequence or {}) do
        local amount, eggType = Runtime.EventBeeInventory(entry, stats)
        if amount > 0 and eggType and not Runtime.EventBeeInHive(entry, stats) then
            local order = {{3, 3}, {3, 4}, {3, 5}, {2, 3}, {4, 3}}
            for x = 1, 5 do for y = 1, 10 do table.insert(order, {x, y}) end end
            local seen = {}
            for _, cell in ipairs(order) do
                local key = hiveCellKey(cell[1], cell[2])
                if not seen[key] and not hiveCellOccupied(cell[1], cell[2]) then
                    seen[key] = true
                    local beforeBees = beeCount()
                    setStatus("Hatch Event Bee", entry.Item)
                    local ok, remaining, success, honeycomb, discoveredBees, eggUses = remoteCall(
                        "ConstructHiveCellFromEgg", cell[1], cell[2], eggType, 1
                    )
                    applyHatchResponse(eggType, remaining, success, honeycomb, discoveredBees, eggUses)
                    local accepted = hatchResponseAccepted(ok, amount, remaining, success)
                    if accepted
                        or (ok and success == true and type(honeycomb) == "table")
                        or waitForHatchConfirmation(beforeBees, cell[1], cell[2], accepted and 1.5 or 0.6) then
                        Runtime.ReservedHiveCells[key] = os.clock() + 120
                        Runtime.EventBeePurchased[entry.Type] = true
                        Runtime.EventBeesHatched += 1
                        task.defer(function() MaterialSystem.Stats(true) end)
                        return true
                    end
                    return false
                end
            end
        end
    end
    return false
end

-- Vicious Bee: khong mua bang ticket/honey - claim bang 250 stinger tai
-- workspace.Toys["Vicious Bee Claimer"] (atlas claimer flow). Claim xong egg
-- ViciousBee nam trong Player.Eggs -> HatchNextEventBee hatch o pass ke tiep.
-- Claimer-ready gate: atlas reads Activatables.Toys.ButtonText(player, toy)
-- -> text,status and skips when status == "Red" (claimer on cooldown).
-- Fallback when the module is unavailable: red/cooldown text replicated
-- under the toy. Nothing readable -> proceed (egg-only proof below is safe).
local function claimerReady(toy)
    local activatables = ReplicatedStorage:FindFirstChild("Activatables")
    local toysModule = activatables and activatables:FindFirstChild("Toys")
    if toysModule then
        local okModule, module = pcall(require, toysModule)
        if okModule and type(module) == "table" and type(module.ButtonText) == "function" then
            local okText, text, status = pcall(module.ButtonText, Players.LocalPlayer, toy)
            if okText and text ~= nil then return status ~= "Red", tostring(text) end
        end
    end
    for _, desc in ipairs(toy:GetDescendants()) do
        if desc:IsA("TextLabel") or desc:IsA("TextButton") then
            local color = desc.TextColor3
            local text = tostring(desc.Text or "")
            if (color.R > 0.6 and color.G < 0.45) or text:find("%d+:%d+") then
                return false, text
            end
        end
    end
    return true, nil
end

function Runtime.ClaimViciousBee()
    if not Config.AutoClaimViciousBee or not Config.Enabled or Runtime.MeteorPriorityActive then
        return false
    end
    if Runtime.Converting or Runtime.PlanterBusy or Runtime.ViciousBusy or Runtime.Digging
        or Runtime.ViciousClaimBusy or Runtime.BossBusy or Runtime.HoneystormBusy
        or Runtime.PuffshroomBusy or Runtime.MovementOwner ~= nil then
        return false
    end
    local now = os.clock()
    if now < (Runtime.ViciousClaimRetryAt or 0) then return false end
    local stats = MaterialSystem.Stats(false)
    local entry
    for _, candidate in ipairs(Config.EventBeeSequence or {}) do
        if candidate.Claimer and not Runtime.EventBeeOwned(candidate, stats) then
            entry = candidate
            break
        end
    end
    if not entry then return false end
    local cost = math.max(1, tonumber(entry.StingerCost) or 250)
    local stingers = MaterialSystem.Amount("Stinger", stats)
    if stingers < cost then return false end
    local toys = workspace:FindFirstChild("Toys")
    local toy = toys and toys:FindFirstChild(entry.Claimer)
    if not toy then
        Runtime.ViciousClaimRetryAt = now + 600
        if not Runtime.ViciousClaimWarned then
            Runtime.ViciousClaimWarned = true
            warn("[BSS Kaitun] " .. entry.Claimer .. " khong ton tai trong workspace.Toys - park 10 phut")
        end
        return false
    end
    local ready, readyText = claimerReady(toy)
    if not ready then
        Runtime.ViciousClaimRetryAt = now + 60
        setStatus("Claim Vicious Bee", "claimer busy: " .. tostring(readyText or "Red"))
        return false
    end
    Runtime.ViciousClaimRetryAt = now + 30
    Runtime.ViciousClaimBusy = true
    setStatus("Claim Vicious Bee", string.format("%d/%d stingers", stingers, cost))
    local platform = toy:FindFirstChild("Platform")
    local position = objectPosition(platform or toy)
    if not position or not tweenTo(CFrame.new(position + Vector3.new(0, 3, 0)), Config.TweenSpeed, "ViciousClaim") then
        Runtime.ViciousClaimBusy = false
        return false
    end
    if Runtime.MeteorPriorityActive then
        Runtime.ViciousClaimBusy = false
        return false
    end
    local prompt = toy:FindFirstChildWhichIsA("ProximityPrompt", true)
    local firePrompt = rawget(ENV, "fireproximityprompt")
    if prompt and type(firePrompt) == "function" then pcall(firePrompt, prompt) end
    local ok = remoteCall("ToyEvent", entry.Claimer)
    task.wait(0.8)
    local refreshed = MaterialSystem.Stats(true)
    -- Egg-only proof: a raw stinger delta false-positives when anything else
    -- spends stingers concurrently (quest feed, crafts).
    local acquired = Runtime.EventBeeOwned(entry, refreshed)
    if acquired then
        Runtime.EventBeePurchased[entry.Type] = true
        Runtime.EventBeesPurchased += 1
        Runtime.ViciousClaimRetryAt = nil
        Runtime.ViciousClaimBusy = false
        setStatus("Claimed Vicious Bee", entry.Item .. " egg received - hatching next")
        task.defer(function() MaterialSystem.Stats(true) end)
        return true
    end
    -- Egg chua replicate (stats lag): re-fire som co the claim lan 2 mat 250
    -- stinger nua. Park dai cho stats settle (giong event bee unconfirmed).
    Runtime.ViciousClaimRetryAt = os.clock() + 120
    Runtime.ViciousClaimBusy = false
    setStatus("Waiting for Vicious Bee", ok and "unconfirmed - 120s settle" or "server rejected")
    return false
end

local HIVE_SLOT = {Shop = "Mountaintop", Item = "Hive Slot", Category = "HiveSlot", Type = "Hive Slot", Amount = 1}

local function buyHiveSlot()
    if not Config.AutoBuyHiveSlots then return false end
    if Runtime.MeteorPriorityActive then return false end
    -- STATS GATE: purchases.HiveSlots chua replicate → capacity = 25 cứng →
    -- account nhiều slot bị coi là full → mua slot tràn giá cao vô nghĩa.
    -- Cần 1 lần stats load thành công trước khi probe.
    if not okStat or Runtime.LastStats == nil then
        getStats(true)
        if not okStat or Runtime.LastStats == nil then return false end
    end
    local before = hiveCapacity()
    local purchaseKey = "HiveSlot:Hive Slot"
    if (Runtime.PurchaseRetryAt[purchaseKey] or 0) > os.clock() then return false end
    local readiness = packageReadiness(HIVE_SLOT)
    local fallbackProbe = readiness == "unknown"
    if readiness == "honey" then
        setStatus("Farm hive money", "Not enough honey - skip the shop")
        return false
    elseif readiness == "locked" or readiness == "material" then
        setStatus("Hive Slot locked", readiness)
        return false
    elseif readiness == "unknown" then
        -- Cost scales with slot count; when ItemPackages is unavailable the server
        -- remains the source of truth. Probe once under the normal purchase cooldown.
        setStatus("Opening hive slot", "Remote fallback")
    end
    Runtime.PurchaseRetryAt[purchaseKey] = os.clock() + Config.PurchaseRetryCooldown
    setStatus("Opening hive slot", string.format("Hive capacity: %d", before))
    local moved = fallbackProbe or moveToShopItem(HIVE_SLOT)
    if not moved then setStatus("Opening hive slot", "Remote fallback") end
    if Runtime.MeteorPriorityActive then
        Runtime.PurchaseRetryAt[purchaseKey] = nil
        return false
    end
    local ok, result = remoteCall("ItemPackageEvent", "Purchase", getPackage(HIVE_SLOT))
    local remoteConfirmed = ok and result == true
    if remoteConfirmed then
        Runtime.HiveCapacityFloor = math.max(Runtime.HiveCapacityFloor, before + 1)
        Runtime.PurchaseRetryAt[purchaseKey] = nil
        task.defer(function() getStats(true) end)
        return true
    end
    task.wait(0.8)
    getStats(true)
    local acquired = hiveCapacity() > before
    if not acquired then
        Runtime.PurchaseRetryAt[purchaseKey] = os.clock()
            + (fallbackProbe and Config.UnknownPurchaseRetryCooldown or Config.DeniedPurchaseRetryCooldown)
        setStatus("Waiting for Hive Slot", ok and ("server result=" .. tostring(result)) or tostring(result))
    else
        Runtime.PurchaseRetryAt[purchaseKey] = nil
    end
    return acquired
end

local function growHiveOneBee()
    if Runtime.MeteorPriorityActive then return false end
    local count = beeCount()
    if count >= Config.ProgressionTargetBees then return true end
    if count >= hiveCapacity() and not buyHiveSlot() then return false end
    if Runtime.HatchNextEventBee() then return true end
    return hatchOneBasicEgg()
end

-- Wealth Clock is a ToyEvent instant. Prefer the game's replicated ToyTimes and
-- Cooldown values so re-executing the kaitun does not reset its one-hour timer.
function Runtime.ClaimWealthClock()
    if not Config.AutoWealthClock or not Config.Enabled or Runtime.MeteorPriorityActive then return false end
    -- The walk below SUPERSEDES the shared mover. Firing it mid-conversion yanks
    -- the character off the hive, pollen freezes, and the 180s convert pass burns
    -- out without converting - the "stuck at the clock" loop. Yield instead.
    if Runtime.Converting or Runtime.PlanterBusy or Runtime.ViciousBusy
        or Runtime.Digging or Runtime.QuestFarming or Runtime.ViciousClaimBusy
        or Runtime.BossBusy or Runtime.HoneystormBusy or Runtime.PuffshroomBusy
        or Runtime.MovementOwner ~= nil then
        return false
    end
    local now = os.clock()
    if now < (Runtime.NextWealthClockCheck or 0) then return false end

    local interval = math.max(60, tonumber(Config.WealthClockInterval) or 3600)
    local toy = workspace:FindFirstChild("Toys")
    toy = toy and toy:FindFirstChild("Wealth Clock")
    local cooldown = toy and toy:FindFirstChild("Cooldown")
    if cooldown and cooldown:IsA("ValueBase") then interval = math.max(60, tonumber(cooldown.Value) or interval) end

    local serverNow = os.time()
    if type(Runtime.ServerNowFunction) ~= "function" then
        local module = ReplicatedStorage:FindFirstChild("OsTime")
        if module and module:IsA("ModuleScript") then
            local ok, value = pcall(require, module)
            if ok and type(value) == "function" then Runtime.ServerNowFunction = value end
        end
    end
    if type(Runtime.ServerNowFunction) == "function" then
        local ok, value = pcall(Runtime.ServerNowFunction)
        if ok and tonumber(value) then serverNow = tonumber(value) end
    end

    local stats = getStats(false)
    local toyTimes = type(stats) == "table" and stats.ToyTimes or nil
    local lastActivation = type(toyTimes) == "table" and tonumber(toyTimes["Wealth Clock"]) or nil
    if lastActivation then
        local remaining = interval - (serverNow - lastActivation)
        if remaining > 0 then
            Runtime.NextWealthClockCheck = now + math.max(1, math.min(remaining, tonumber(Config.WealthClockCheckInterval) or 15))
            return false
        end
    elseif now - Runtime.LastWealthClockAttempt < interval then
        Runtime.NextWealthClockCheck = Runtime.LastWealthClockAttempt + interval
        return false
    end

    Runtime.LastWealthClockAttempt = now
    setStatus("Wealth Clock", "Auto claim reward every hour")
    -- Walk to the clock like a real player (quest-NPC style), then claim -
    -- but NEVER while another mover owns the character (the farm step would
    -- supersede the walk within one burst and the remote would fire far away).
    -- Falls back to the pure remote claim if the toy is not replicated.
    local clockToy = workspace:FindFirstChild("Toys")
    clockToy = clockToy and clockToy:FindFirstChild("Wealth Clock")
    local anchor = clockToy and (clockToy:FindFirstChild("Platform", true) or clockToy)
    local clockPosition = anchor and objectPosition(anchor)
    if clockPosition and not Runtime.MeteorPriorityActive and Runtime.MovementOwner == nil then
        setStatus("Wealth Clock", "Walking to the clock")
        tweenTo(CFrame.new(clockPosition + Vector3.new(0, 3, 0)), Config.TweenSpeed, "WealthClock")
        task.wait(0.3)
    end
    if Runtime.MeteorPriorityActive then
        Runtime.LastWealthClockAttempt = 0 -- retried as soon as the meteor ends
        return false
    end
    -- DISTANCE RE-CHECK: farm tween co the da supersede walk giua chung -
    -- fire remote tu xa = server reject + vong "unconfirmed 30s" dai dai.
    if clockPosition then
        local _, _, rootNow = getCharacter(1)
        if not rootNow
            or (rootNow.Position - clockPosition).Magnitude > 15 then
            -- Long backoff: a 30s retry re-hijacks the mover every half minute
            -- and starves farm/convert for the whole session.
            Runtime.NextWealthClockCheck = os.clock() + 120
            return false
        end
    end
    local ok = remoteCall("ToyEvent", "Wealth Clock")
    if ok then
        local before = lastActivation
        task.delay(2, function()
            -- The claim is counted ONLY when ToyTimes actually ADVANCES: an old
            -- timestamp is not proof the server accepted this fire, and treating
            -- it as one locked the clock out for a hour on a rejected claim.
            local fresh = getStats(true)
            local toyTimes = type(fresh) == "table" and fresh.ToyTimes or nil
            local stamp = type(toyTimes) == "table" and tonumber(toyTimes["Wealth Clock"]) or nil
            if stamp and stamp ~= before then
                Runtime.WealthClockClaims += 1
                Runtime.NextWealthClockCheck = os.clock() + interval
                warn(string.format("[BSS Kaitun] Wealth Clock claimed (%d total)",
                    Runtime.WealthClockClaims))
            else
                warn("[BSS Kaitun] Wealth Clock claim unconfirmed - retrying in 30s")
                Runtime.NextWealthClockCheck = os.clock() + 30
            end
        end)
        task.defer(function() getStats(true) end)
        return true
    end
    Runtime.NextWealthClockCheck = now + math.max(5, tonumber(Config.WealthClockRetryInterval) or 60)
    return false
end

local FIELD_REQUIREMENTS = {
    ["Mushroom Field"] = 0, ["Blue Flower Field"] = 0, ["Sunflower Field"] = 0,
    ["Dandelion Field"] = 0, ["Clover Field"] = 0, ["PuffField"] = 0,
    ["Strawberry Field"] = 5, ["Bamboo Field"] = 5, ["Spider Field"] = 5,
    ["Pineapple Patch"] = 10, ["Stump Field"] = 10,
    ["Rose Field"] = 15, ["Pine Tree Forest"] = 15, ["Pumpkin Patch"] = 15,
    ["Cactus Field"] = 15, ["Mountain Top Field"] = 25,
    ["Coconut Field"] = 35, ["Pepper Patch"] = 35,
}

local function findField(name)
    local zones = workspace:FindFirstChild("FlowerZones")
    return zones and name and zones:FindFirstChild(name) or nil
end

local function fieldUnlocked(name)
    if not name or not findField(name) then return false end
    return beeCount() >= (FIELD_REQUIREMENTS[name] or math.huge)
end

local function selectedFieldName()
    -- A booster-buffed field (x2+ pollen) always wins: farm exactly that field
    -- until the buff expires.
    if Runtime.BoostedField and os.clock() < (Runtime.BoostedFieldUntil or 0)
        and fieldUnlocked(Runtime.BoostedField) then
        return Runtime.BoostedField
    end
    if not Config.DynamicField then return Config.FarmField end
    local count = beeCount()
    local selected = Config.FarmField
    local bestRequirement = -math.huge
    for _, rule in ipairs(Config.FieldByBees) do
        local requirement = tonumber(rule.Bees) or 0
        if requirement <= count and requirement >= bestRequirement then
            selected = rule.Field
            bestRequirement = requirement
        end
    end
    return selected
end

local function getField()
    local zones = workspace:FindFirstChild("FlowerZones")
    if not zones then return nil end
    local fieldName = selectedFieldName()
    local field = zones:FindFirstChild(fieldName) or zones:FindFirstChild(Config.FarmField) or zones:FindFirstChildWhichIsA("BasePart")
    Runtime.CurrentField = field and field.Name or fieldName
    return field
end

-- Honey farm đẩy tiến trình mua item: field blue theo số ong.
-- >15 ong -> Pine Tree Forest, >=5 -> Bamboo Field, còn lại Blue Flower Field.
-- Field boost (x2 pollen) vẫn ưu tiên; DynamicField=false thì giữ FarmField cấu hình.
local function honeyFarmField()
    if Runtime.BoostedField and os.clock() < (Runtime.BoostedFieldUntil or 0)
        and fieldUnlocked(Runtime.BoostedField) then
        return findField(Runtime.BoostedField)
    end
    if not Config.DynamicField then return findField(Config.FarmField) end
    local count = beeCount()
    local candidates
    if count > 15 then
        candidates = {"Pine Tree Forest", "Bamboo Field", "Blue Flower Field"}
    elseif count >= 5 then
        candidates = {"Bamboo Field", "Blue Flower Field"}
    else
        candidates = {"Blue Flower Field"}
    end
    for _, name in ipairs(candidates) do
        if fieldUnlocked(name) then return findField(name) end
    end
    return findField("Blue Flower Field")
end

local function fieldPoint(field)
    -- Bounds-based for BOTH zone shapes (Part and Model): Model zones used to
    -- fall into a tiny pivot +/- 12 stud box - the farm-clustering bug where
    -- the character only twitched around one spot (Pineapple Patch etc).
    local boundsCFrame, boundsSize = fieldBoundsOf(field)
    if boundsCFrame and boundsSize then
        local x = (math.random() - 0.5) * math.max(2, boundsSize.X * 0.72)
        local z = (math.random() - 0.5) * math.max(2, boundsSize.Z * 0.72)
        local point = (boundsCFrame * CFrame.new(x, boundsSize.Y / 2 + 3, z)).Position
        return Runtime.StumpNav.Clamp(field, point) or point
    end
    local position = objectPosition(field)
    if not position then return nil end
    local point = position + Vector3.new(math.random(-12, 12), 3, math.random(-12, 12))
    return Runtime.StumpNav.Clamp(field, point) or point
end

-- STUMP FIELD NAV -------------------------------------------------------------
-- Do luong that cua place (raycast, khong hard-code toa do): zone Stump Field
-- la hinh chu nhat 110.5 x 113.3, nhung mat di duoc la DINH GOC CAY hinh tron.
-- 18/529 o luoi 5-stud nam NGOAI stump (san thap hon 20+ stud), tap trung o
-- goc tay-bac va dai canh bac. Coverage grid chu nhat cu trai deu khap zone
-- nen cu chon diem roi khoi stump; computeFieldPath cu chi ne MOB chu khong
-- ne geometry, nen watchdog "stuck -> pathfind" khong giai quyet duoc gi.
-- Module nay do vung di duoc bang raycast that roi di chuyen bang A* + rut
-- gon duong (string pulling). Moi ham deu degrade ve no-op khi khong phai
-- Stump Field hoac luoi chua build duoc.
Runtime.StumpNav = {}
do
    local nav = Runtime.StumpNav
    local grid = nil
    local NEIGHBOURS = {
        {1, 0}, {-1, 0}, {0, 1}, {0, -1},
        {1, 1}, {1, -1}, {-1, 1}, {-1, -1},
    }
    -- Cardinal probes only: a diagonal probe would mark a cell blocked just
    -- because a wall sits beside it, shrinking the walkable map for nothing.
    local PROBES = {
        Vector3.new(1, 0, 0), Vector3.new(-1, 0, 0),
        Vector3.new(0, 0, 1), Vector3.new(0, 0, -1),
    }

    local function cellSize()
        return math.clamp(tonumber(Config.StumpNavCellSize) or 5, 3, 12)
    end

    local function build(field)
        local cf, size = fieldBoundsOf(field)
        if not cf or not size then return nil end
        local step = cellSize()
        local cols = math.max(2, math.ceil(size.X / step))
        local rows = math.max(2, math.ceil(size.Z / step))
        local exclude = {}
        for _, name in ipairs({"FlowerZones", "Collectibles", "Bees", "NPCBees",
            "Monsters", "Territories", "MonsterSpawners"}) do
            local folder = workspace:FindFirstChild(name)
            if folder then table.insert(exclude, folder) end
        end
        local params = RaycastParams.new()
        params.FilterType = Enum.RaycastFilterType.Exclude
        params.FilterDescendantsInstances = exclude
        params.RespectCanCollide = true
        params.IgnoreWater = true
        local down = Vector3.new(0, -120, 0)
        -- Reference surface = the floor under the zone CENTRE. The rim reads
        -- 20+ studs lower, so a tight band around the centre rejects it.
        local centreHit = workspace:Raycast(cf.Position + Vector3.new(0, 60, 0), down, params)
        local refY = centreHit and centreHit.Position.Y or (cf.Position.Y + size.Y * 0.5)
        local free, cells, list = {}, {}, {}
        local count = 0
        for col = 1, cols do
            free[col], cells[col] = {}, {}
            for row = 1, rows do
                local world = (cf * CFrame.new(
                    (col - 0.5) * step - size.X * 0.5, 0,
                    (row - 0.5) * step - size.Z * 0.5)).Position
                local hit = workspace:Raycast(world + Vector3.new(0, 60, 0), down, params)
                if hit and math.abs(hit.Position.Y - refY) <= 2.5 then
                    local eye = Vector3.new(world.X, hit.Position.Y + 3, world.Z)
                    local clear = true
                    for _, probe in ipairs(PROBES) do
                        if workspace:Raycast(eye, probe * (step * 0.5 + 2.5), params) then
                            clear = false
                            break
                        end
                    end
                    if clear then
                        free[col][row] = true
                        cells[col][row] = world
                        list[#list + 1] = {col, row}
                        count += 1
                    end
                end
            end
        end
        -- A failed/partial sweep (streaming, place not loaded) must not be
        -- cached as "the field is tiny": leave grid nil and retry next call.
        if count < math.max(8, cols * rows * 0.2) then return nil end
        return {
            Field = field, CFrame = cf, Size = size, Step = step,
            Cols = cols, Rows = rows, Free = free, Cells = cells, List = list,
            RefY = refY, Params = params, Down = down,
        }
    end

    -- A cell is classified by its CENTRE, but the stump rim is curved: a point
    -- jittered 2 studs towards the edge of a rim cell can still fall off.
    -- Re-read the real floor before handing a point to the mover.
    local function surfaceOk(g, position)
        local hit = workspace:Raycast(
            Vector3.new(position.X, g.RefY + 60, position.Z), g.Down, g.Params)
        return hit ~= nil and math.abs(hit.Position.Y - g.RefY) <= 2.5
    end

    function nav.Grid(field)
        if not Config.StumpFieldNav or not field or field.Name ~= "Stump Field" then
            return nil
        end
        if grid and grid.Field == field and grid.Step == cellSize() then return grid end
        local ok, built = pcall(build, field)
        grid = ok and built or nil
        return grid
    end

    local function cellOf(g, position)
        local point = g.CFrame:PointToObjectSpace(position)
        local col = math.floor((point.X + g.Size.X * 0.5) / g.Step) + 1
        local row = math.floor((point.Z + g.Size.Z * 0.5) / g.Step) + 1
        if col < 1 or col > g.Cols or row < 1 or row > g.Rows then return nil end
        return col, row
    end

    local function nearestCell(g, position)
        local col, row = cellOf(g, position)
        if col and g.Free[col][row] then return col, row end
        local bestCol, bestRow, bestDistance
        for _, cell in ipairs(g.List) do
            local world = g.Cells[cell[1]][cell[2]]
            local distance = (world.X - position.X) ^ 2 + (world.Z - position.Z) ^ 2
            if not bestDistance or distance < bestDistance then
                bestCol, bestRow, bestDistance = cell[1], cell[2], distance
            end
        end
        return bestCol, bestRow
    end

    function nav.IsFree(field, position)
        local g = nav.Grid(field)
        if not g or not position then return false end
        local col, row = cellOf(g, position)
        return col ~= nil and g.Free[col][row] == true
    end

    -- Pull an off-stump target back onto the stump. Returns the input unchanged
    -- when it is already walkable, nil when nav is inactive.
    function nav.Clamp(field, position)
        local g = nav.Grid(field)
        if not g or not position then return nil end
        local col, row = cellOf(g, position)
        if col and g.Free[col][row] then return position end
        local nearCol, nearRow = nearestCell(g, position)
        if not nearCol then return nil end
        local world = g.Cells[nearCol][nearRow]
        return Vector3.new(world.X, position.Y, world.Z)
    end

    function nav.SegmentClear(field, from, to)
        local g = nav.Grid(field)
        if not g or not from or not to then return true end
        local flatFrom = Vector3.new(from.X, 0, from.Z)
        local flatTo = Vector3.new(to.X, 0, to.Z)
        local steps = math.max(1, math.ceil((flatTo - flatFrom).Magnitude / (g.Step * 0.5)))
        for index = 0, steps do
            local col, row = cellOf(g, flatFrom:Lerp(flatTo, index / steps))
            if not col or not g.Free[col][row] then return false end
        end
        return true
    end

    function nav.Blocked(field, from, to)
        if not nav.Grid(field) then return false end
        return not nav.SegmentClear(field, from, to)
    end

    -- A* over the measured walkable cells, then string-pulled into a few long
    -- legs. Same contract as computeFieldPath: nil = walk straight, otherwise
    -- usable[1] is the START node and consumers walk from index 2.
    function nav.Path(field, from, to)
        local g = nav.Grid(field)
        if not g or not from or not to then return nil end
        if nav.SegmentClear(field, from, to) then return nil end
        local startCol, startRow = nearestCell(g, from)
        local goalCol, goalRow = nearestCell(g, to)
        if not startCol or not goalCol then return nil end
        local rows = g.Rows
        local startKey = (startCol - 1) * rows + (startRow - 1)
        local goalKey = (goalCol - 1) * rows + (goalRow - 1)
        local gScore, cameFrom, closed = {[startKey] = 0}, {}, {}
        local open = {{Key = startKey, Col = startCol, Row = startRow, F = 0}}
        local found = false
        while #open > 0 do
            local bestIndex = 1
            for index = 2, #open do
                if open[index].F < open[bestIndex].F then bestIndex = index end
            end
            local node = table.remove(open, bestIndex)
            if closed[node.Key] then continue end
            closed[node.Key] = true
            if node.Key == goalKey then found = true break end
            for _, dir in ipairs(NEIGHBOURS) do
                local col, row = node.Col + dir[1], node.Row + dir[2]
                if col >= 1 and col <= g.Cols and row >= 1 and row <= rows
                    and g.Free[col][row] then
                    local diagonal = dir[1] ~= 0 and dir[2] ~= 0
                    -- No corner cutting: a diagonal needs BOTH orthogonal
                    -- neighbours free or the leg squeezes through a wall corner.
                    if not diagonal
                        or (g.Free[col][node.Row] and g.Free[node.Col][row]) then
                        local key = (col - 1) * rows + (row - 1)
                        if not closed[key] then
                            local cost = gScore[node.Key] + (diagonal and 1.4142 or 1)
                            if not gScore[key] or cost < gScore[key] then
                                gScore[key] = cost
                                cameFrom[key] = node.Key
                                local dx, dy = math.abs(col - goalCol), math.abs(row - goalRow)
                                table.insert(open, {
                                    Key = key, Col = col, Row = row,
                                    F = cost + math.max(dx, dy) + 0.4142 * math.min(dx, dy),
                                })
                            end
                        end
                    end
                end
            end
        end
        if not found then return nil end
        local height = math.max(from.Y, to.Y)
        local raw = {Vector3.new(from.X, height, from.Z)}
        local key = goalKey
        local chain = {}
        while key do
            chain[#chain + 1] = key
            key = cameFrom[key]
        end
        for index = #chain, 1, -1 do
            local nodeKey = chain[index]
            local world = g.Cells[math.floor(nodeKey / rows) + 1][nodeKey % rows + 1]
            raw[#raw + 1] = Vector3.new(world.X, height, world.Z)
        end
        -- A token can sit over the rim: end at the last walkable cell instead
        -- of an unreachable point the humanoid would stall against forever.
        if nav.IsFree(field, to) and surfaceOk(g, to) then
            raw[#raw + 1] = Vector3.new(to.X, height, to.Z)
        end
        local usable = {{Position = raw[1]}}
        local anchor = 1
        while anchor < #raw do
            local farthest = anchor + 1
            for index = #raw, anchor + 2, -1 do
                if nav.SegmentClear(field, raw[anchor], raw[index]) then
                    farthest = index
                    break
                end
            end
            usable[#usable + 1] = {Position = raw[farthest]}
            anchor = farthest
        end
        -- Off-stump goal whose nearest walkable cell is the one we already stand
        -- on: the "path" is a zero-length no-op. nil lets the caller skip the
        -- target instead of treating it as routed and walking off the rim.
        local last = usable[#usable].Position
        if (Vector3.new(last.X, 0, last.Z)
            - Vector3.new(from.X, 0, from.Z)).Magnitude < 1 then
            return nil
        end
        return usable
    end

    -- Coverage sweep over MEASURED walkable cells only (same shuffled-queue
    -- contract as farmCoveragePoint, so the whole stump still gets swept).
    function nav.Point(field, root)
        local g = nav.Grid(field)
        if not g then return nil end
        local queue = Runtime.StumpNavQueue
        if not queue or queue.Grid ~= g or #queue.Order == 0 then
            queue = {Grid = g, Order = {}}
            for index = 1, #g.List do queue.Order[index] = index end
            for index = #queue.Order, 2, -1 do
                local swap = math.random(index)
                queue.Order[index], queue.Order[swap] = queue.Order[swap], queue.Order[index]
            end
            Runtime.StumpNavQueue = queue
        end
        local margin = math.max(8, tonumber(Config.MobThreatRadius) or 16) + 4
        local lift = g.Size.Y * 0.5 + 3
        local fallback, fallbackAt
        for offset = 1, math.min(#queue.Order, 4) do
            local cell = g.List[queue.Order[offset]]
            local centre = g.Cells[cell[1]][cell[2]]
            -- Jitter stays INSIDE the cell (0.4 * step < half a cell), so a
            -- free cell can never jitter into a rim cell.
            local point = centre + Vector3.new(
                (math.random() - 0.5) * g.Step * 0.8, lift,
                (math.random() - 0.5) * g.Step * 0.8)
            if not surfaceOk(g, point) then
                point = centre + Vector3.new(0, lift, 0)
            end
            if not Config.FarmAvoidMobs or not root
                or Runtime.SegmentThreat(root.Position, point, margin) == nil then
                table.remove(queue.Order, offset)
                return point
            end
            if not fallback then fallback, fallbackAt = point, offset end
        end
        if fallbackAt then table.remove(queue.Order, fallbackAt) end
        return fallback
    end
end

-- COVERAGE GRID: fields are flat obstacle-free beds, so "pathfinding" is not
-- the problem - POINT SELECTION is. Divide the field bounds into a cell grid,
-- visit cells in shuffled order (jittered inside each cell), reshuffle when
-- done: guaranteed full-field sweep, clustering impossible, no per-field data.
-- Stump Field is the exception (see Runtime.StumpNav above): its bed is round.
local function farmCoveragePoint(field, root)
    local stumpPoint = Runtime.StumpNav.Point(field, root)
    if stumpPoint then return stumpPoint end
    local boundsCFrame, boundsSize = fieldBoundsOf(field)
    if not boundsCFrame or not boundsSize then return fieldPoint(field) end
    Runtime.FarmGrids = Runtime.FarmGrids or {}
    local cols = math.clamp(math.floor(boundsSize.X / 25 + 0.5), 2, 5)
    local rows = math.clamp(math.floor(boundsSize.Z / 25 + 0.5), 2, 5)
    local state = Runtime.FarmGrids[field.Name]
    if not state or state.Cols ~= cols or state.Rows ~= rows then
        state = {Cols = cols, Rows = rows, Queue = {}}
        Runtime.FarmGrids[field.Name] = state
    end
    if #state.Queue == 0 then
        for row = 1, rows do
            for col = 1, cols do table.insert(state.Queue, {col, row}) end
        end
        for index = #state.Queue, 2, -1 do
            local swap = math.random(index)
            state.Queue[index], state.Queue[swap] = state.Queue[swap], state.Queue[index]
        end
    end
    local margin = math.max(8, tonumber(Config.MobThreatRadius) or 16) + 4
    local fallback, fallbackIndex
    for index = 1, math.min(#state.Queue, 4) do
        local cell = state.Queue[index]
        local halfX, halfZ = boundsSize.X / cols / 2, boundsSize.Z / rows / 2
        local center = (boundsCFrame * CFrame.new(
            (cell[1] - 0.5) / cols * boundsSize.X - boundsSize.X / 2,
            boundsSize.Y / 2 + 3,
            (cell[2] - 0.5) / rows * boundsSize.Z - boundsSize.Z / 2)).Position
        local point = center
            + Vector3.new((math.random() - 0.5) * halfX, 0, (math.random() - 0.5) * halfZ)
        if not Config.FarmAvoidMobs or not root
            or Runtime.SegmentThreat(root.Position, point, margin) == nil then
            table.remove(state.Queue, index)
            return point
        end
        if not fallback then fallback, fallbackIndex = point, index end
    end
    -- Every nearby cell mob-blocked: still advance (fallback cell) so the
    -- sweep never stalls; the avoid worker owns the actual dodging.
    if fallbackIndex then table.remove(state.Queue, fallbackIndex) end
    return fallback
end

local function fieldSurfaceOffset(field, position)
    if not field or not position then return nil end
    local boundsCFrame, boundsSize
    if field:IsA("BasePart") then
        boundsCFrame, boundsSize = field.CFrame, field.Size
    elseif field:IsA("Model") then
        boundsCFrame, boundsSize = field:GetBoundingBox()
    else
        local part = field:FindFirstChildWhichIsA("BasePart", true)
        if part then boundsCFrame, boundsSize = part.CFrame, part.Size end
    end
    if not boundsCFrame or not boundsSize then return nil end
    local localPoint = boundsCFrame:PointToObjectSpace(position)
    return localPoint.Y - boundsSize.Y * 0.5
end

local function tokenNearFieldSurface(field, position)
    local offset = fieldSurfaceOffset(field, position)
    return offset ~= nil
        and offset >= Config.TokenMinHeightFromField
        and offset <= Config.TokenMaxHeightFromField
end

local function tokenAllowed(token)
    if not token or not token.Parent then return false end
    local cooldownUntil = Runtime.TokenCooldowns[token]
    if cooldownUntil and cooldownUntil > os.clock() then return false end
    if cooldownUntil then Runtime.TokenCooldowns[token] = nil end
    local owner = token:FindFirstChild("PlayerName") or token:FindFirstChild("Owner")
    if owner and owner:IsA("StringValue") and owner.Value ~= "" and owner.Value ~= Player.Name then return false end
    if owner and owner:IsA("ObjectValue") and owner.Value and owner.Value ~= Player then return false end
    return objectPosition(token) ~= nil
end

local TOKEN_UTILITY = {
    ticket = 18, mythic = 18, star = 16, jelly = 16, diamond = 15,
    link = 14, boost = 13, inspire = 12, precision = 11, baby = 10,
    focus = 9, haste = 9, rage = 8, bomb = 7, pollen = 6, honey = 5,
}

local function tokenDescriptor(token)
    local descriptor = string.lower(token.Name)
    local value = token:FindFirstChild("TokenType") or token:FindFirstChild("Type")
    if value and value:IsA("StringValue") then descriptor ..= " " .. string.lower(value.Value) end
    return descriptor
end

local function tokenNumber(token, names)
    for _, name in ipairs(names) do
        local ok, attribute = pcall(token.GetAttribute, token, name)
        if ok and tonumber(attribute) then return tonumber(attribute) end
        local value = token:FindFirstChild(name)
        if value and value:IsA("ValueBase") and tonumber(value.Value) then return tonumber(value.Value) end
    end
    return nil
end

local function tokenUtility(token, descriptor)
    local utility = 3
    for keyword, weight in pairs(TOKEN_UTILITY) do
        if descriptor:find(keyword, 1, true) then utility = math.max(utility, weight) end
    end
    local reward = tokenNumber(token, {"Honey", "HoneyValue", "Pollen", "PollenValue", "Reward", "RewardValue", "Value"})
    if reward and reward > 0 then utility += math.log(1 + reward) * 0.7 end
    return utility
end

local function tokenLifetime(token, now)
    local firstSeen = Runtime.TokenFirstSeen[token]
    if not firstSeen then
        firstSeen = now
        Runtime.TokenFirstSeen[token] = now
    end
    local absoluteExpiry = tokenNumber(token, {"ExpiresAt", "ExpirationTime", "ExpireTime"})
    local explicitRemaining = tokenNumber(token, {"TimeLeft", "Remaining", "RemainingTime"})
    local lifetime = tokenNumber(token, {"Lifetime", "Duration", "LifeTime"}) or Config.TokenDefaultLifetime
    local remaining = explicitRemaining
    if not remaining and absoluteExpiry then
        if absoluteExpiry > 100000000 then
            local ok, serverNow = pcall(workspace.GetServerTimeNow, workspace)
            if ok then remaining = absoluteExpiry - serverNow end
        else
            remaining = absoluteExpiry - now
        end
    end
    remaining = remaining or (lifetime - (now - firstSeen))
    return math.max(0, remaining), math.max(0.1, lifetime)
end

local function tokenEffects(descriptor)
    local speedMultiplier = descriptor:find("haste", 1, true) and 1.25 or 1
    local rewardMultiplier = 1
    for _, keyword in ipairs({"boost", "focus", "inspire", "precision", "rage", "baby", "link"}) do
        if descriptor:find(keyword, 1, true) then
            rewardMultiplier = 1.1
            break
        end
    end
    return speedMultiplier, rewardMultiplier
end

local function standingField()
    local _, _, root = getCharacter(1)
    if not root then return nil end
    local field = flowerFieldAtPosition(root.Position, Config.TokenFieldPadding)
    if field then Runtime.CurrentField = field.Name end
    return field
end

-- THREAT MAP -------------------------------------------------------------------
-- One shared picture of "what hurts": live mobs (same source the avoid worker
-- reads) plus named hazards (goo patches, stick-bug debris, spike telegraphs).
-- The token scorer and the farm mover query it so routes go AROUND danger at
-- planning time, instead of the old walk-in / stop / jump pattern.
local function threatPlanRadius(object)
    if object:IsA("BasePart") then
        return math.max(object.Size.X, object.Size.Z) * 0.5 + 3
    end
    local ok, _, boundsSize = pcall(function() return object:GetBoundingBox() end)
    if ok and boundsSize then
        return math.max(boundsSize.X, boundsSize.Z) * 0.5 + 3
    end
    return 6
end

-- Farm-side mob ignore list. Global, not local: top-level local registers are
-- capped at 200 (see header). Quest/bonus routing reads workspace.Monsters
-- directly, so an ignored mob is still fightable for quests.
function mobIgnoredForFarm(object)
    if not object or not Config.IgnoreStumpSnail then return false end
    -- PREFIX match: the live boss spawns as "Stump Snail (Lvl 6)" (exact
    -- Monsters.ChildAdded name), so an equality test against "stumpsnail"
    -- missed it -> stance mode parked the bot bouncing in Stump Field forever.
    local normalized = string.lower(tostring(object.Name)):gsub("[^%w]", "")
    return string.find(normalized, "stumpsnail", 1, true) == 1
end

local function collectThreats(field)
    local threats = {}
    local mobRadius = math.max(8, tonumber(Config.MobThreatRadius) or 16)
    local monsters = workspace:FindFirstChild("Monsters")
    if monsters then
        for _, mob in ipairs(monsters:GetChildren()) do
            local mobHumanoid = mob:FindFirstChildOfClass("Humanoid")
            if mobHumanoid and mobHumanoid.Health > 0 and not mobIgnoredForFarm(mob) then
                local position = objectPosition(mob)
                if position then
                    table.insert(threats, {Position = position, Radius = mobRadius, Kind = "Mob"})
                end
            end
        end
    end
    -- Hazards: shallow name-pattern scans only (cheap, TTL-cached).
    local patterns = Config.HazardNamePatterns or {}
    -- Dense list: workspace.Effects is often absent, and a nil first slot would
    -- make ipairs skip the field entirely (hazard scan silently dead).
    local containers = {}
    local effects = workspace:FindFirstChild("Effects")
    if effects then table.insert(containers, effects) end
    if field then table.insert(containers, field) end
    for _, container in ipairs(containers) do
        if container then
            for _, object in ipairs(container:GetChildren()) do
                local lowered = string.lower(tostring(object.Name))
                for _, pattern in ipairs(patterns) do
                    if lowered ~= "" and string.find(lowered, pattern, 1, true) then
                        local position = objectPosition(object)
                        if position then
                            table.insert(threats, {
                                Position = position,
                                Radius = math.max(6, threatPlanRadius(object)),
                                Kind = "Hazard",
                            })
                        end
                        break
                    end
                end
            end
        end
    end
    -- Telegraph avoid (Atlas technique): mob ATTACK TELEGRAPHS tracked live
    -- from workspace.Particles by the watcher worker: vicious spike disks
    -- (avoid 8), stick-bug spinners (20), windy gusts/tornadoes (22). Dodging
    -- the telegraph means never getting hit at all.
    for part, radius in pairs(Runtime.TelegraphAvoid or {}) do
        if typeof(part) == "Instance" and part.Parent then
            local position = objectPosition(part)
            if position then
                table.insert(threats, {
                    Position = position,
                    Radius = radius,
                    Kind = "Telegraph",
                })
            end
        end
    end
    return threats
end

function Runtime.RefreshThreats(force)
    local now = os.clock()
    if not force and now - (Runtime.ThreatsAt or 0) < 0.5 then return Runtime.Threats or {} end
    Runtime.ThreatsAt = now
    Runtime.Threats = collectThreats(standingField())
    return Runtime.Threats
end

-- Block check for a straight segment (XZ plane): samples every 4 studs against
-- every threat circle; margin grows the circles (player body width).
function Runtime.SegmentThreat(from, to, margin)
    margin = margin or 0
    local threats = Runtime.RefreshThreats()
    if #threats == 0 then return nil end
    local flatFrom = Vector3.new(from.X, 0, from.Z)
    local flatTo = Vector3.new(to.X, 0, to.Z)
    local length = (flatTo - flatFrom).Magnitude
    local steps = math.max(1, math.ceil(length / 4))
    for step = 0, steps do
        local point = flatFrom:Lerp(flatTo, step / steps)
        for _, threat in ipairs(threats) do
            local threatFlat = Vector3.new(threat.Position.X, 0, threat.Position.Z)
            if (point - threatFlat).Magnitude <= threat.Radius + margin then
                return threat
            end
        end
    end
    return nil
end

-- Detour cache keyed by rounded endpoints: repeated queries inside one sweep
-- reuse the ComputeAsync result instead of paying for it again.
Runtime.DetourCache = {}
-- Counter chuyen vao Runtime (giam top-level local register)

function Runtime.DetourWaypoints(from, to, margin)
    margin = margin or 0
    local key = string.format("%.0f|%.0f|%.0f|%.0f", from.X, from.Z, to.X, to.Z)
    local cached = Runtime.DetourCache[key]
    local now = os.clock()
    if cached and now - cached.At < (tonumber(Config.TokenDetourCacheSeconds) or 1) then
        return cached.Waypoints, cached.Length
    end
    if (Runtime.DetourCacheCount or 0) > 32 then
        Runtime.DetourCache = {}
        Runtime.DetourCacheCount = 0
    end
    local waypoints, length
    local _, _, root = getCharacter(1)
    local startField = standingField()
    if root then
        local usable = computeFieldPath(root.Position, to, startField)
        if usable then
            -- Every leg of the polyline must be clear, or there is no detour.
            length = 0
            local previous = from
            local clear = true
            for index = 2, #usable do
                local point = usable[index].Position
                length += (Vector3.new(point.X, 0, point.Z)
                    - Vector3.new(previous.X, 0, previous.Z)).Magnitude
                if Runtime.SegmentThreat(previous, point, margin) then
                    clear = false
                    break
                end
                previous = point
            end
            if clear and length <= (tonumber(Config.TokenDetourMaxStuds) or 60) then
                waypoints = usable
            end
        end
    end
    if Runtime.DetourCache[key] == nil then
        Runtime.DetourCacheCount = (Runtime.DetourCacheCount or 0) + 1
    end
    Runtime.DetourCache[key] = {At = now, Waypoints = waypoints, Length = length or 0}
    return waypoints, waypoints and length or nil
end

-- Telegraph watcher (Atlas technique, event-driven): mob attacks are announced
-- by Particles long before they land: vicious ground-spike "WarningDisk"
-- (avoid 8), stick-bug "Spinner" debris (20), windy "Gust"/"TornadoInstance"
-- (22). Tracking ChildAdded/Removed costs nothing per frame and feeds the
-- shared threat map, so EVERY mover (tokens, farm, quests) dodges telegraphs.
Runtime.TelegraphAvoid = {}
do
    local function trackTelegraph(object)
        local lowered = string.lower(tostring(object and object.Name or ""))
        if lowered == "warningdisk" then
            local ok, sizeX = pcall(function() return object.Size.X end)
            if ok and sizeX and sizeX >= 9 and sizeX <= 11 then
                Runtime.TelegraphAvoid[object] = 8 -- vicious spike disk
            end
        elseif lowered == "waitingthorn" then
            -- Vicious sting telegraph (atlas-exact: tracked.avoid radius 8) -
            -- the ACTUAL damage source near a vic, previously untracked.
            Runtime.TelegraphAvoid[object] = 8
        elseif lowered == "spinner" then
            local part = object:FindFirstChild("Part")
            if part then
                Runtime.TelegraphAvoid[part] = 20 -- stick-bug spinner debris
            else
                task.spawn(function()
                    local added = object.ChildAdded:Wait()
                    if added and added.Name == "Part" and object.Parent then
                        Runtime.TelegraphAvoid[added] = 20
                    end
                end)
            end
        elseif lowered == "gust" or lowered == "tornadoinstance" then
            Runtime.TelegraphAvoid[object] = 22 -- windy tornado
        end
    end
    task.spawn(function()
        while Runtime.Running do
            local particles = workspace:FindFirstChild("Particles")
            if particles then
                -- Generic folder watcher: tracks telegraph children AND, for
                -- the vicious "WTs" subfolder (where WaitingThorn lives one
                -- level deep), attaches the same watch recursively.
                local conns = {}
                local function watchFolder(folder)
                    for _, object in ipairs(folder:GetChildren()) do
                        if object.Name == "WTs" then
                            watchFolder(object)
                        else
                            pcall(trackTelegraph, object)
                        end
                    end
                    table.insert(conns, connect(folder.ChildAdded, function(object)
                        if object.Name == "WTs" then
                            watchFolder(object)
                        else
                            pcall(trackTelegraph, object)
                        end
                    end))
                    table.insert(conns, connect(folder.ChildRemoved, function(object)
                        Runtime.TelegraphAvoid[object] = nil
                        local inner = object:FindFirstChild("Part")
                        if inner then Runtime.TelegraphAvoid[inner] = nil end
                    end))
                end
                watchFolder(particles)
                local gone = false
                table.insert(conns, connect(particles.Destroying, function() gone = true end))
                while Runtime.Running and not gone and particles.Parent do
                    task.wait(2)
                    -- Prune entries whose instance vanished (defensive).
                    for part in pairs(Runtime.TelegraphAvoid) do
                        if typeof(part) ~= "Instance" or not part.Parent then
                            Runtime.TelegraphAvoid[part] = nil
                        end
                    end
                end
                for _, conn in ipairs(conns) do pcall(function() conn:Disconnect() end) end
                Runtime.TelegraphAvoid = {}
            else
                task.wait(2)
            end
        end
    end)
end

-- =============================================================================
-- DETECTOR HUB (event-driven detection layer, atlas tracked.* style): thay
-- polling muu cho cac container runtime bang ChildAdded/ChildRemoved duy tri
-- index truc tiep. Callbacks RẺ (khong yield, khong work) — chi bump version
-- + wake adaptive scanner; scanner/consumer van la nguon truth quet lai.
--  * Collectibles/Monsters/NPCBees/Sprouts/Particles.Folder2 → version counter
--    + wake (detection latency 0.6-2.4s backoff → 1 tick khi object spawn).
--  * Monsters ChildAdded ten chua vicious/mondochick → set pending ngay.
--  * Flowers DescendantAdded/Removing "Sparkles"/"LeafBurst" → tile index
--    (thay cho walk 1-2k tiles moi giay cua nearestFlowerEffect).
-- Container runtime-only: loop 2s re-attach khi folder xuat hien/rebuild.
-- =============================================================================
Runtime.DetectionVersions = {Tokens = 0, Monsters = 0, NPCBees = 0, Sprouts = 0, Folder2 = 0}
Runtime.FlowerEffectIndex = setmetatable({}, {__mode = "k"}) -- [tile] = "Sparkles"/"Leaves"

do
    local watched = {} -- [folderName] = {Folder = Instance, Conns = {...}}
    local populatedFlowerEffects = false

    local function wake()
        Runtime.LastScannerHitAt = os.clock()
    end

    local function ensureWatch(folderName, onAdded, onRemoved, folderInstance)
        local state = watched[folderName]
        if state and state.Folder.Parent then
            return state.Folder
        end
        -- folderInstance: container long sau (VD Particles.Folder2 khong nam
        -- o workspace root — lookup by name cu khong bao gio thay no).
        local folder = folderInstance or workspace:FindFirstChild(folderName)
        if not folder then
            watched[folderName] = nil
            return nil
        end
        local entry = {Folder = folder, Conns = {}}
        watched[folderName] = entry
        local function teardown()
            for _, conn in ipairs(entry.Conns) do pcall(conn.Disconnect, conn) end
            if watched[folderName] == entry then watched[folderName] = nil end
        end
        table.insert(entry.Conns, connect(folder.ChildAdded, function(child)
            Runtime.DetectionVersions[folderName] = (Runtime.DetectionVersions[folderName] or 0) + 1
            onAdded(child)
            wake()
        end))
        table.insert(entry.Conns, connect(folder.ChildRemoved, function(child)
            Runtime.DetectionVersions[folderName] = (Runtime.DetectionVersions[folderName] or 0) + 1
            onRemoved(child)
            wake()
        end))
        table.insert(entry.Conns, connect(folder.Destroying, teardown))
        table.insert(entry.Conns, connect(folder.AncestryChanged, function()
            if not folder:IsDescendantOf(workspace) then teardown() end
        end))
        return folder
    end

    task.spawn(function()
        while Runtime.Running do
            -- Collectibles: version bump (token scan tu doc folder, hub chi
            -- danh thuc adaptive cadence + cho scheduler biet co moi).
            ensureWatch("Collectibles", function() wake() end, function() wake() end)
            -- Monsters: version + IMMEDIATE pending cho mob cao gia tri.
            ensureWatch("Monsters", function(child)
                local lowered = string.lower(tostring(child.Name))
                if Config.AutoFarmViciousAlways and Config.AutoFarmVicious
                    and string.find(lowered, "vicious", 1, true) then
                    Runtime.ViciousPending = true
                end
                if Config.AutoFarmMondoChick and string.find(lowered, "mondochick", 1, true) then
                    Runtime.MondoChickPending = true
                end
            end, function() wake() end)
            -- NPCBees: firefly den di — wake de scanner gap ngay (dem qua ban
            -- ngay, dem co firefly thi catch window ngan).
            ensureWatch("NPCBees", function(child)
                if string.lower(tostring(child.Name)) == "firefly" then
                    Runtime.LastFireflySeen = os.clock()
                end
                wake()
            end, function() wake() end)
            -- Sprouts + Particles.Folder2 (runtime containers). Folder2 long
            -- trong Particles — truyen folderInstance (ensureWatch lookup by
            -- name chi thay workspace root).
            ensureWatch("Sprouts", function() wake() end, function() wake() end)
            local folder2 = workspace:FindFirstChild("Particles")
                and workspace.Particles:FindFirstChild("Folder2")
            if folder2 then
                ensureWatch("Folder2", function() wake() end, function() wake() end, folder2)
            else
                watched["Folder2"] = nil
            end
            -- Flowers: SPARKLES/LEAFBURST tile index (deep events — tile duoc
            -- them marker luc runtime; tile moi join vao la DescendantAdded).
            local flowersWatched = ensureWatch("Flowers", function(descendant)
                local name = tostring(descendant.Name)
                local tile = descendant.Parent
                if tile and tile.Parent then
                    if name == "Sparkles" and Config.AutoFarmSparkles then
                        Runtime.FlowerEffectIndex[tile] = "Sparkles"
                    elseif name == "LeafBurst" and Config.AutoFarmLeaves then
                        Runtime.FlowerEffectIndex[tile] = "Leaves"
                    end
                end
            end, function(descendant)
                if descendant.Name == "Sparkles" or descendant.Name == "LeafBurst" then
                    local tile = descendant.Parent
                    if tile and Runtime.FlowerEffectIndex[tile] then
                        Runtime.FlowerEffectIndex[tile] = nil
                    end
                end
            end)
            -- ONE-TIME POPULATE: marker ton tai TRUOC watch bat dau khong bao
            -- gio fire ChildAdded (van ton tai cho den khi duoc thu hoam) —
            -- quet 1 lan (batched) sau 5s cho world replicate, roi index-first
            -- la day du.
            if flowersWatched and not populatedFlowerEffects
                and os.clock() - (Runtime.StartedAt or 0) > 5 then
                populatedFlowerEffects = true
                local flowersFolder = watched.Flowers and watched.Flowers.Folder
                if flowersFolder then
                    local scanned = 0
                    for _, descendant in ipairs(flowersFolder:GetDescendants()) do
                        local name = descendant.Name
                        if descendant.Parent then
                            if name == "Sparkles" and Config.AutoFarmSparkles then
                                Runtime.FlowerEffectIndex[descendant.Parent] = "Sparkles"
                            elseif name == "LeafBurst" and Config.AutoFarmLeaves then
                                Runtime.FlowerEffectIndex[descendant.Parent] = "Leaves"
                            end
                        end
                        scanned += 1
                        if scanned % 1500 == 0 then task.wait() end
                    end
                end
            end
            task.wait(2)
        end
    end)
end

local function scanTokenNodesInStandingField()
    local folder = workspace:FindFirstChild("Collectibles")
    local _, humanoid, root = getCharacter(1)
    local field = standingField()
    if not folder or not humanoid or not root or not field then return {}, nil, nil end
    local now = os.clock()
    Runtime.RefreshThreats()
    local pathfind = Config.TokenPathfind ~= false
    local pathMargin = math.max(0, tonumber(Config.TokenPathMargin) or 4)
    local nodes = {}
    for _, token in ipairs(folder:GetChildren()) do
        if tokenAllowed(token) then
            local position = objectPosition(token)
            if fieldContainsPosition(field, position, 0) and tokenNearFieldSurface(field, position) then
                local distance = (position - root.Position).Magnitude
                if distance <= Config.TokenMaxChaseDistance then
                    local descriptor = tokenDescriptor(token)
                    local remaining, lifetime = tokenLifetime(token, now)
                    if remaining > 0 then
                        local utility = tokenUtility(token, descriptor)
                        -- Mob-aware greedy: a token whose straight path crosses
                        -- a mob/hazard is DEMOTED, not dropped - the DFS can
                        -- still pick it when everything else is worse.
                        local rootBlocked = pathfind
                            and Runtime.SegmentThreat(root.Position, position, pathMargin) ~= nil
                        table.insert(nodes, {
                            Token = token,
                            Position = position,
                            Descriptor = descriptor,
                            Utility = utility,
                            Remaining = remaining,
                            Lifetime = lifetime,
                            RootBlocked = rootBlocked,
                            Greedy = utility / math.max(0.1, distance / math.max(humanoid.WalkSpeed, 1) + Config.TokenCollectDelay)
                                * (rootBlocked and 0.25 or 1),
                        })
                    end
                end
            end
        end
    end
    table.sort(nodes, function(a, b) return a.Greedy > b.Greedy end)
    while #nodes > Config.TokenSearchBreadth do table.remove(nodes) end
    -- Blocked-pair matrix (node -> node): the DFS asks "is this hop clear?"
    -- up to hundreds of times per scan; O(1) lookups beat re-sampling the
    -- same segments in every recursion branch.
    if pathfind then
        for i, node in ipairs(nodes) do
            node.Blocked = {}
            for j, other in ipairs(nodes) do
                if i ~= j then
                    node.Blocked[j] = Runtime.SegmentThreat(node.Position, other.Position, pathMargin) ~= nil
                end
            end
        end
    end
    return nodes, root, humanoid
end

local function searchTokenRoute(nodes, rootPosition, fromIndex, elapsed, depth, used, speedMultiplier, rewardMultiplier)
    if depth <= 0 then return 0, {} end
    local fromPosition = fromIndex == 0 and rootPosition or nodes[fromIndex].Position
    local bestScore, bestRoute = 0, {}
    for index, node in ipairs(nodes) do
        if not used[index] and node.Token.Parent then
            -- The DFS never plans THROUGH danger: a hop crossing a mob/hazard
            -- circle is skipped (per-hop O(1) matrix lookup, no resampling).
            local blocked = Config.TokenPathfind ~= false
                and ((fromIndex == 0 and node.RootBlocked)
                    or (fromIndex > 0 and node.Blocked and node.Blocked[fromIndex]))
            if not blocked then
            local travelTime = (node.Position - fromPosition).Magnitude
                / math.max(1, 16 * speedMultiplier)
            local arrival = elapsed + travelTime + Config.TokenCollectDelay
            if arrival < node.Remaining then
                local timeLeftAtArrival = node.Remaining - arrival
                local urgency = 1 + Config.TokenUrgencyBonus
                    * math.clamp(1 - timeLeftAtArrival / node.Lifetime, 0, 1)
                local immediate = node.Utility * rewardMultiplier * urgency
                    - travelTime * Config.TokenTravelPenalty
                local effectSpeed, effectReward = tokenEffects(node.Descriptor)
                used[index] = true
                local futureScore, futureRoute = searchTokenRoute(
                    nodes,
                    rootPosition,
                    index,
                    arrival,
                    depth - 1,
                    used,
                    math.min(2, speedMultiplier * effectSpeed),
                    math.min(1.5, rewardMultiplier * effectReward)
                )
                used[index] = nil
                local total = immediate + futureScore * Config.TokenLookaheadDiscount
                if total > bestScore then
                    bestScore = total
                    bestRoute = {index}
                    for _, futureIndex in ipairs(futureRoute) do table.insert(bestRoute, futureIndex) end
                end
            end
            end
        end
    end
    return bestScore, bestRoute
end

local function findBestTokenInStandingField()
    local nodes, root, humanoid = scanTokenNodesInStandingField()
    if not root or not humanoid or #nodes == 0 then
        Runtime.LastTokenPlan = ""
        Runtime.LastTokenScore = 0
        return nil, 0, {}
    end
    local score, route = searchTokenRoute(
        nodes,
        root.Position,
        0,
        0,
        math.max(1, Config.TokenSearchDepth),
        {},
        math.max(0.25, humanoid.WalkSpeed / 16),
        1
    )
    local planNames = {}
    for _, index in ipairs(route) do table.insert(planNames, nodes[index].Descriptor) end
    Runtime.LastTokenPlan = table.concat(planNames, " -> ")
    Runtime.LastTokenScore = score
    local first = route[1] and nodes[route[1]]
    -- Fresh plan: stale detours from the previous sweep die here.
    Runtime.TokenDetours = {}
    -- Lazy detour: only the token we actually chase pays for ComputeAsync.
    if first and Config.TokenPathfind ~= false and first.RootBlocked then
        local waypoints = Runtime.DetourWaypoints(root.Position, first.Position, Config.TokenPathMargin)
        if waypoints then
            Runtime.TokenDetours[first.Token] = waypoints
        else
            -- No clear route to the best token: skip this sweep round.
            Runtime.LastTokenPlan = ""
            Runtime.LastTokenScore = 0
            Runtime.TokenRouteCache = nil
            return nil, 0, {}
        end
    end
    -- ROUTE CACHE: planner da tinh san ca route (score roi). sweepTokens pop
    -- lan luot tu day thay vi FULL SCAN + DFS MOI LAN nhatis 1 token -
    -- sprinkler flood tram token thi day chinh la cai fps drop.
    Runtime.TokenRouteCache = {
        At = os.clock(), Nodes = nodes, Route = route,
        RootX = root.Position.X, RootZ = root.Position.Z,
    }
    return first and first.Token or nil, score, route
end

-- Pop token TIEP THEO tu route planner da tinh san (khong re-scan). Token
-- mat/het cooldown/het han tu nhay qua; cache het han (3s) hoac player
-- di xa qua 25 studs thi vo hieu - luc do sweep se plan lai dung 1 lan.
local function takeCachedRouteToken()
    local cache = Runtime.TokenRouteCache
    if not cache then return nil end
    if os.clock() - cache.At > 3 then
        Runtime.TokenRouteCache = nil
        return nil
    end
    local _, _, root = getCharacter(1)
    if not root
        or (Vector3.new(root.Position.X, 0, root.Position.Z)
            - Vector3.new(cache.RootX, 0, cache.RootZ)).Magnitude > 25 then
        Runtime.TokenRouteCache = nil
        return nil
    end
    while #cache.Route > 0 do
        local index = table.remove(cache.Route, 1)
        local node = cache.Nodes[index]
        local token = node and node.Token
        if token and token.Parent
            and os.clock() >= (Runtime.TokenCooldowns[token] or 0) then
            return token
        end
    end
    Runtime.TokenRouteCache = nil
    return nil
end

local function collectToken(token, owner)
    if not tokenAllowed(token) then return false end
    local position = objectPosition(token)
    if not position then return false end
    local field = standingField()
    if not field or not fieldContainsPosition(field, position, 0)
        or not tokenNearFieldSurface(field, position) then return false end
    Runtime.TokenCooldowns[token] = os.clock() + Config.TokenAttemptCooldown
    local movementOwner = owner or "Token"
    -- Choke-point threat guard: every chase passes here (moon charms and the
    -- vic/planter sweeps too, where the avoid worker is disabled). Mob-fight
    -- owners intentionally walk INTO the mob and are exempt.
    local lowerOwner = string.lower(movementOwner)
    local exempt = string.find(lowerOwner, "meteor", 1, true)
        or string.find(lowerOwner, "vicious", 1, true)
        or string.find(lowerOwner, "mondo", 1, true)
        or string.find(lowerOwner, "questmob", 1, true)
        or string.find(lowerOwner, "bossdrop", 1, true)
    local detour
    if Config.TokenPathfind ~= false and not exempt then
        local _, _, guardRoot = getCharacter(1)
        if guardRoot and Runtime.SegmentThreat(guardRoot.Position, position, Config.TokenPathMargin) then
            detour = Runtime.TokenDetours and Runtime.TokenDetours[token]
                or select(1, Runtime.DetourWaypoints(guardRoot.Position, position, Config.TokenPathMargin))
            if not detour then
                -- Nothing clear leads there: skip the token (the attempt
                -- cooldown charged above throttles any rescans).
                return false
            end
        end
    end
    -- Detour pre-legs walk in ONE generation (one tweenTo per waypoint would
    -- churn generations, reset corner-avoid and leave ownership gaps), then
    -- the usual final leg to the token below.
    if detour then
        local _, detourHumanoid, detourRoot = getCharacter(1)
        if detourHumanoid and detourRoot then
            Runtime.TweenGeneration += 1
            local generation = Runtime.TweenGeneration
            Runtime.Glide = nil
            releaseTweenRoot()
            Runtime.MovementOwner = movementOwner
            applyFieldMoveSpeed(detourHumanoid, generation)
            for _, waypoint in ipairs(detour) do
                if Runtime.TweenGeneration ~= generation then break end
                detourHumanoid:MoveTo(waypoint.Position)
                local legDeadline = os.clock() + 2
                while Runtime.Running and Runtime.TweenGeneration == generation
                    and detourHumanoid.Health > 0 and not Runtime.AvoidingMob
                    and (detourRoot.Position - waypoint.Position).Magnitude > 3.5
                    and os.clock() < legDeadline do
                    task.wait(0.05)
                end
                if Runtime.TweenGeneration ~= generation or Runtime.AvoidingMob then break end
            end
        end
    end
    local meteorWalk = string.find(lowerOwner, "meteor", 1, true) == 1
    local ok = tweenTo(CFrame.new(position + Vector3.new(0, 1.5, 0)),
        Config.TokenTweenSpeed, movementOwner, meteorWalk)
    if ok then task.wait(0.12) end
    local _, _, root = getCharacter(1)
    local collected = ok and (not token.Parent or (root and (root.Position - position).Magnitude <= 7))
    if collected then
        Runtime.TokensCollected += 1
        Runtime.TokenCooldowns[token] = os.clock() + 0.45
    else
        Runtime.TokenCooldowns[token] = os.clock() + Config.TokenAttemptCooldown * 2
    end
    return collected
end

local function sweepTokens(duration, owner)
    if not Config.AutoTokens then return 0 end
    local deadline = os.clock() + math.max(0, duration or Config.TokenSweepDuration)
    local collected, attempts = 0, 0
    local meteorOwner = string.find(tostring(owner or ""), "Meteor", 1, true) == 1
    while Runtime.Running and Config.Enabled and os.clock() < deadline
        and (not Runtime.MeteorPriorityActive or meteorOwner)
        and collected < Config.TokenMaxPerSweep and attempts < Config.TokenMaxPerSweep * 2 do
        -- ROUTE CACHE truoc: 1 plan phuc vu ca sweep - full scan + DFS chi
        -- chay lai khi cache het/het han. (Sprinkler flood truoc day quet
        -- lai toan bo token per token = fps drop.)
        local token = takeCachedRouteToken()
        if not token then
            token = findBestTokenInStandingField()
        end
        if not token then break end
        attempts += 1
        if collectToken(token, owner or "TokenSweep") then collected += 1 end
    end
    return collected
end

-- Area loot vacuum (boss drops / mondo scatter / puffshroom bursts): unlike
-- sweepTokens this is NOT bound to the standing field - it walks to each
-- token's field first so collectToken's field-surface gate passes. Owner
-- naming matters: "MondoDrop"/"BossDrop" etc. ride the threat-exempt list.
function Runtime.SweepAreaLoot(origin, radius, seconds, owner)
    if not Config.AutoTokens or not origin then return 0 end
    local deadline = os.clock() + math.max(0, seconds or 15)
    local collected, attempts = 0, 0
    local movementOwner = owner or "AreaLoot"
    local maxPer = tonumber(Config.TokenMaxPerSweep) or 60
    while Runtime.Running and Config.Enabled and os.clock() < deadline
        and not Runtime.MeteorPriorityActive
        and collected < maxPer and attempts < maxPer * 2 do
        local collectibles = workspace:FindFirstChild("Collectibles")
        if not collectibles then break end
        local best, bestDist = nil, nil
        for _, token in ipairs(collectibles:GetChildren()) do
            if tokenAllowed(token) then
                local position = objectPosition(token)
                if position then
                    local dist = (position - origin).Magnitude
                    if dist <= radius and (not bestDist or dist < bestDist) then
                        best, bestDist = token, dist
                    end
                end
            end
        end
        if not best then break end
        attempts += 1
        local position = objectPosition(best)
        local field = position and flowerFieldAtPosition(position, 8) or nil
        local standing = standingField()
        if position and field and (not standing or standing.Name ~= field.Name) then
            if not tweenTo(CFrame.new(position + Vector3.new(0, 1.5, 0)), Config.TokenTweenSpeed, movementOwner) then
                Runtime.TokenCooldowns[best] = os.clock() + (tonumber(Config.TokenAttemptCooldown) or 1)
                continue
            end
            task.wait(0.15)
        end
        if collectToken(best, movementOwner) then collected += 1 end
    end
    return collected
end

-- Is a placed sprinkler still standing near this field's center? (They
-- despawn when their duration ends - throttled shallow scan.)
local function fieldHasActiveSprinkler(field)
    if os.clock() < (Runtime.SprinklerCheckAt or 0) then
        return Runtime.SprinklerFieldHas ~= nil and Runtime.SprinklerFieldHas == field.Name
    end
    Runtime.SprinklerCheckAt = os.clock() + 2
    -- PRIMARY: instance tu track - sau khi fire remote, watcher 3s bat dung
    -- model sprinkler BAT KU noi nao trong workspace (khong dua vao ten cha
    -- hay folder cu the). Con song trong bounds field = dang hoat dong.
    local tracked = Runtime.SprinklerInstance
    if tracked and tracked.Parent then
        local position = objectPosition(tracked)
        if position then
            local boundsCFrame, boundsSize = fieldBoundsOf(field)
            if boundsCFrame and boundsSize then
                local localPoint = boundsCFrame:PointToObjectSpace(position)
                if math.abs(localPoint.X) <= boundsSize.X * 0.5 + 10
                    and math.abs(localPoint.Z) <= boundsSize.Z * 0.5 + 10 then
                    Runtime.SprinklerFieldHas = field.Name
                    return true
                end
            end
        end
    else
        Runtime.SprinklerInstance = nil
    end
    -- FALLBACK: scan cu (con tre cua workspace, ten chua sprinkler, gan center)
    local center = fieldCenterPosition(field)
    local found = false
    if center then
        local flatCenter = Vector3.new(center.X, 0, center.Z)
        for _, object in ipairs(workspace:GetChildren()) do
            if string.find(string.lower(object.Name), "sprinkler", 1, true) then
                local position = objectPosition(object)
                if position
                    and (Vector3.new(position.X, 0, position.Z) - flatCenter).Magnitude <= 25 then
                    Runtime.SprinklerInstance = object
                    found = true
                    break
                end
            end
        end
    end
    Runtime.SprinklerFieldHas = found and field.Name or nil
    return found
end

-- Watcher: bat model sprinkler xuat hien sau khi fire remote. CHAT CHE:
-- (a) bo qua Tool/Accessory ("Sprinkler Builder" trong nguoi cung chua chu
-- "sprinkler" -> false positive chan placement mai mai), (b) bo qua instance
-- co Humanoid ancestor (character cua bat ky ai), (c) chi nhan instance nam
-- TRONG field vua fire - sprinkler nguoi khac o field khac khong set instance
-- (de no-show backoff tu xu ly, het loop yank center).
local function watchSprinklerSpawn(field)
    -- Khong dung "a, b = field and f(field) or nil, nil": ve phai luon nil
    -- nen fieldSize khong bao gio duoc gan -> bo loc field ben duoi la dead code.
    local fieldCFrame, fieldSize
    if field then fieldCFrame, fieldSize = fieldBoundsOf(field) end
    local conn
    conn = workspace.DescendantAdded:Connect(function(object)
        local name = object.Name
        if #name < 9 or not name:lower():find("sprinkler", 1, true) then return end
        if object:IsA("Tool") or object:IsA("Accessory") then return end
        local model = object:FindFirstAncestorOfClass("Model")
        if model and model:FindFirstChildOfClass("Humanoid") then return end
        if fieldCFrame and fieldSize then
            local position = objectPosition(object)
            if position then
                local localPoint = fieldCFrame:PointToObjectSpace(position)
                if math.abs(localPoint.X) > fieldSize.X * 0.5 + 10
                    or math.abs(localPoint.Z) > fieldSize.Z * 0.5 + 10 then
                    return -- thuoc field khac: bo qua
                end
            end
        end
        Runtime.SprinklerInstance = object
        Runtime.SprinklerWatchUntil = 0
        pcall(function() conn:Disconnect() end)
    end)
    task.delay(3.2, function()
        pcall(function() conn:Disconnect() end)
    end)
end

local function placeSprinklerIfNeeded(field)
    if not Config.AutoPlaceSprinkler or not field then return false end
    if beeCount() < Config.MinSprinklerBees then return false end
    local fieldName = field.Name
    -- TRONG WATCH WINDOW sau lan fire truoc: return false TUC THI, khong
    -- tween khong fire - day la loop yank player ve center + tween churn
    -- gay fps drop khi detection hut.
    if os.clock() < (Runtime.SprinklerWatchUntil or 0) then return false end
    -- Backoff sau 1 lan fire hong (het sprinkler / server tu choi): nghi dai.
    if os.clock() < (Runtime.SprinklerRetryAt or 0) then return false end
    -- Per-field ONCE: lan dau tien den field hoac khi maintenance xac nhan
    -- sprinkler cu DA CHET (LastSprinklerField bi maintenance clear). Cac
    -- lan goi trong cung field-visit: chi check detection gia, khong move.
    if Runtime.LastSprinklerField == fieldName then
        if fieldHasActiveSprinkler(field) then return false end
        -- tracked instance chet (het han) -> cho phep place lai xuong duoi
    end
    local center = fieldCenterPosition(field)
    if not center then return false end
    -- The active drops at the player's feet: stand the center before firing.
    setStatus("Sprinkler", fieldName .. " | center drop")
    tweenTo(CFrame.new(center), Config.TweenSpeed, "Sprinkler")
    task.wait(0.25)
    watchSprinklerSpawn(field)
    local ok = remoteCall("PlayerActivesCommand", {Name = "Sprinkler Builder"})
    if ok then
        Runtime.LastSprinklerPlace = os.clock()
        Runtime.LastSprinklerField = fieldName
        Runtime.SprinklerFieldHas = fieldName
        Runtime.SprinklerCheckAt = os.clock() + 4
        Runtime.SprinklerWatchUntil = os.clock() + 4
        -- Khong thay sprinkler nao xuat hien trong window -> fire da hong:
        -- GIU LastSprinklerField (dung re-fire trong visit nay) + backoff 60s.
        task.delay(4, function()
            if Runtime.Running and not Runtime.SprinklerInstance then
                Runtime.SprinklerRetryAt = os.clock() + 60
                Runtime.SprinklerFieldHas = nil
                setStatus("Sprinkler", fieldName .. " | no sprinkler appeared - stop this visit")
            end
        end)
        setStatus("Sprinkler", fieldName .. " | placed at center")
    end
    return ok
end

local function farmStep(seconds, overrideField, state, detail)
    if Runtime.MeteorPriorityActive then return false end
    local field = overrideField or getField()
    if not field then
        setStatus("Farm", "Field not found: " .. tostring(selectedFieldName()))
        task.wait(1)
        return false
    end
    if not fieldUnlocked(field.Name) then
        setStatus("Field locked", string.format("%s | needs %d bees", field.Name, FIELD_REQUIREMENTS[field.Name] or -1))
        return false
    end
    Runtime.CurrentField = field.Name
    local deadline = os.clock() + (seconds or 2)
    -- Surface the gear being saved for while farming: "Bamboo Field | next: Pouch 42%".
    local detailText = detail or Runtime.CurrentField
    if not detail then
        local target = Runtime.NextGearTarget
        if type(target) == "table" then
            local cost = tonumber(target.Cost)
            if cost and cost > 0 then
                local honey = liveCoreValue("Honey") or 0
                detailText = string.format("%s | next: %s %d%%",
                    Runtime.CurrentField, tostring(target.Item),
                    math.min(100, math.floor(honey / cost * 100 + 0.5)))
            else
                detailText = Runtime.CurrentField .. " | next: " .. tostring(target.Item)
            end
        end
    end
    setStatus(state or "Farm pollen", detailText)
    Runtime.Digging = true
    if standingField() ~= field then
        local openingPoint = fieldPoint(field)
        if openingPoint then tweenTo(CFrame.new(openingPoint), Config.TweenSpeed, "Farm") end
    end
    if Runtime.MeteorPriorityActive then Runtime.Digging = false return false end
    placeSprinklerIfNeeded(field)
    while Runtime.Running and Config.Enabled and not Runtime.MeteorPriorityActive and os.clock() < deadline do
        if Runtime.BootstrapComplete and Config.AutoFarmFireflies
            and Runtime.FireflyPending and not Runtime.FireflyBusy then
            Runtime.Digging = false
            return true
        end
        if Runtime.BootstrapComplete and Config.AutoFarmSprouts
            and Runtime.SproutPending and not Runtime.SproutBusy then
            Runtime.Digging = false
            return true
        end
        local ratio = pollenRatio()
        if Config.AutoConvert and ratio >= Config.ConvertPercent then Runtime.Digging = false return true end
        -- A quest finished mid-burst: hand control back NOW so the scheduler
        -- walks to the bear instead of burning the rest of the farm pass.
        if os.clock() >= (Runtime.NextQuestDoneProbe or 0) then
            Runtime.NextQuestDoneProbe = os.clock() + 2
            if Runtime.AnyQuestComplete() then
                Runtime.LastQuestCheck = 0
                Runtime.Digging = false
                return true
            end
        end
        -- Mob threat active: the avoid worker owns the character (retreat/hold).
        -- Issuing farm moves now would drag the character back through the mob.
        if os.clock() < (Runtime.MobThreatUntil or 0) then
            task.wait(0.15)
            continue
        end
        if Config.AutoTokens then
            local remaining = math.max(0, deadline - os.clock())
            if sweepTokens(math.min(Config.TokenSweepDuration, remaining), "FarmToken") > 0 then continue end
        end
        -- Coverage sweep: next cell from the shuffled grid (mob-clear cells
        -- preferred, blocked ones only as fallback). Replaces the old random
        -- 3-candidate pick that clustered in one area on Model-shape zones.
        local _, _, farmRoot = getCharacter(1)
        local point = farmCoveragePoint(field, farmRoot)
        if point then
            local startedAt = os.clock()
            tweenTo(CFrame.new(point), Config.TweenSpeed, "Farm")
            placeSprinklerIfNeeded(field)
            -- Only idle for the REMAINDER of the step delay: travel time already
            -- served as the per-spot dig pause, so the character flows between
            -- points instead of move - full stop - move.
            local idle = Config.FarmStepDelay - (os.clock() - startedAt)
            if idle > 0 then task.wait(idle) end
        else
            task.wait(Config.FarmStepDelay)
        end
    end
    Runtime.Digging = false
    return true
end

-- Quest router ---------------------------------------------------------------
local QUEST_NPC_SET = {}
for _, npcName in ipairs(Config.QuestNPCs) do QUEST_NPC_SET[npcName] = true end

local FIELD_COLORS = {
    ["Sunflower Field"] = "White", ["Dandelion Field"] = "White", ["Clover Field"] = "White",
    ["Spider Field"] = "White", ["Cactus Field"] = "White", ["Pumpkin Patch"] = "White",
    ["Pineapple Patch"] = "White", ["Coconut Field"] = "White",
    ["Mushroom Field"] = "Red", ["Strawberry Field"] = "Red", ["Rose Field"] = "Red",
    ["Pepper Patch"] = "Red", ["Blue Flower Field"] = "Blue", ["Bamboo Field"] = "Blue",
    ["Pine Tree Forest"] = "Blue", ["Stump Field"] = "Blue",
}

-- Free toys (Ant Pass, Blue Field Booster...): same pattern as Wealth Clock - reads
-- ToyTimes + the toy instance's Cooldown. Shared pads get a confirm + 90s retry
-- loop because the server silently drops fires while globally busy.
function Runtime.ClaimFreeToys()
    if not Config.AutoFreeToys or not Config.Enabled or Runtime.MeteorPriorityActive then return false end
    local now = os.clock()
    if now < (Runtime.NextFreeToyCheck or 0) then return false end
    Runtime.NextFreeToyCheck = now + 5
    -- Periodic boost pickup: boosts from ANY source (dispensers, gifted-bee
    -- tokens, our own booster tap) land in stats. RESCAN CA KHI BOOST DANG
    -- ACTIVE: boost manh hon xuat hien giua window phai duoc bat + expiry
    -- cap nhat tai cho (DetectFieldBoost tu set BoostedField/Until).
    if os.clock() >= (Runtime.NextBoostRescanAt or 0) then
        Runtime.NextBoostRescanAt = os.clock()
            + math.max(30, tonumber(Config.BoostRescanInterval) or 60)
        Runtime.DetectFieldBoost(MaterialSystem.Stats(false))
    end
    local stats = getStats(false)
    local serverNow = MaterialSystem.Clock()
    local toysFolder = workspace:FindFirstChild("Toys")
    if not Runtime.ToyDiagnosticsShown then
        Runtime.ToyDiagnosticsShown = true
        for _, toyEntry in ipairs(Config.AutoToys or {}) do
            local toyName = tostring(toyEntry.Name or "")
            local instance = toysFolder and toysFolder:FindFirstChild(toyName)
            warn(string.format("[BSS Kaitun] Toy '%s': %s",
                toyName, instance and "found in workspace.Toys" or "not in workspace.Toys (remote still fired)"))
        end
    end
    for _, toyEntry in ipairs(Config.AutoToys or {}) do
        local toyName = tostring(toyEntry.Name or "")
        -- Blue Field Booster gate: the hive needs enough BLUE bee TYPES before
        -- the pad is worth tapping (re-check every 5 min until it qualifies).
        if toyEntry.FieldBoost == "Blue"
            and (type(Runtime.BlueDiscoveryCount) == "function"
                and Runtime.BlueDiscoveryCount(false) or 0)
            < math.max(1, tonumber(Config.BlueBoosterMinDiscoveries) or 3) then
            Runtime.ToyRetryAt[toyName] = now + 300
        elseif toyName ~= "" and (Runtime.ToyRetryAt[toyName] or 0) <= now then
            local cooldown = math.max(60, tonumber(toyEntry.Cooldown) or 7200)
            local toyInstance = toysFolder and toysFolder:FindFirstChild(toyName)
            if toyInstance then
                local cooldownValue = toyInstance:FindFirstChild("Cooldown")
                if cooldownValue and cooldownValue:IsA("ValueBase") then
                    cooldown = math.max(60, tonumber(cooldownValue.Value) or cooldown)
                end
            end
            local toyTimes = type(stats) == "table" and stats.ToyTimes or nil
            local lastUse = type(toyTimes) == "table" and tonumber(toyTimes[toyName]) or nil
            local remaining = lastUse and math.max(0, cooldown - (serverNow - lastUse)) or 0
            if remaining > 0 then
                Runtime.ToyRetryAt[toyName] = now + math.clamp(remaining, 5, 300)
            elseif not toyInstance then
                -- KHONG fire cho toy khong ton tai trong workspace.Toys: game
                -- client handler goi nil voi ten khong biet (bug "attempt to
                -- call a nil value" LocalScript line 1) + server cung reject.
                -- Park dai + warn mot lan de sua config/nhan dien build khac.
                Runtime.ToyRetryAt[toyName] = now + 600
                if not Runtime.ToyMissingWarned[toyName] then
                    Runtime.ToyMissingWarned[toyName] = true
                    warn("[BSS Kaitun] Toy '" .. toyName
                        .. "' khong ton tai trong workspace.Toys - KHONG fire (park 10 phut)")
                end
            else
                -- Shared pads (field boosters) can be globally busy: the server
                -- silently drops the fire and our ToyTimes stays empty. So do NOT
                -- park for the full cooldown - fire, confirm via a fresh stats
                -- read, and retry every 90s until the server accepts the tap.
                Runtime.ToyRetryAt[toyName] = now + 90
                setStatus("Free toy", toyName)
                if remoteCall("ToyEvent", toyName) then
                    task.delay(2, function()
                        -- Two-chance confirmation: the stats refresh is async and
                        -- can still be stale 2s after the tap.
                        local function confirmed()
                            local fresh = MaterialSystem.Stats(true)
                            local freshTimes = type(fresh) == "table" and fresh.ToyTimes or nil
                            if type(freshTimes) == "table" then
                                return tonumber(freshTimes[toyName])
                            end
                            return nil
                        end
                        local recorded = confirmed()
                        if not recorded then
                            task.wait(6)
                            recorded = confirmed()
                        end
                        if recorded then
                            Runtime.ToyConsecutiveBusy[toyName] = nil
                            Runtime.ToysClaimed += 1
                            Runtime.ToyRetryAt[toyName] = os.clock() + cooldown
                            warn(string.format("[BSS Kaitun] %s tapped (next in %.0f min)",
                                toyName, cooldown / 60))
                            if toyEntry.FieldBoost then
                                Runtime.DetectFieldBoost(MaterialSystem.Stats(false), toyEntry.FieldBoost)
                            end
                        else
                            -- Unconfirmed taps: the server may be busy OR the
                            -- ToyTimes key may not match. Either way it gates
                            -- duplicate taps itself, so after 3 tries park for
                            -- the full cooldown and warn only every 3rd attempt.
                            local busy = (Runtime.ToyConsecutiveBusy[toyName] or 0) + 1
                            Runtime.ToyConsecutiveBusy[toyName] = busy
                            if busy >= 3 then
                                Runtime.ToyRetryAt[toyName] = os.clock() + cooldown
                                if busy % 3 == 0 then
                                    warn(string.format(
                                        "[BSS Kaitun] %s unconfirmed after %d taps - parking %.0f min",
                                        toyName, busy, cooldown / 60))
                                end
                            else
                                Runtime.ToyRetryAt[toyName] = os.clock() + 45
                                warn(string.format("[BSS Kaitun] %s busy on server - retrying in 45s (%d/3)",
                                    toyName, busy))
                            end
                        end
                    end)
                end
            end
        end
    end
    return true
end

-- Find the buffed field in stats (field name -> multiplier/expire map).
-- Only fields in BoostedFieldWhitelist (the 3 main blue fields) are accepted;
-- preferring the field matching the tapped booster color (Blue), and among
-- candidates the HIGHEST multiplier wins (verified mechanic: 1 Blue HQ boost
-- kich hoat dong thoi x1 Pine + x1 Bamboo + x3 Blue Flower — cu nen farm
-- x1 thi x3 het han trong).
function Runtime.DetectFieldBoost(stats, colorHint)
    if type(stats) ~= "table" then return false end
    local whitelist = Config.BoostedFieldWhitelist
    -- Lowercased lookup maps: game key "Pine Tree Forest Boost" deriver ra
    -- base lowercase — exact-case FIELD_COLORS/whitelist khong bao gio match
    -- (ca boost x3 khong bao gio duoc ride).
    local whitelistLower = {}
    if type(whitelist) == "table" then
        for _, name in ipairs(whitelist) do
            whitelistLower[string.lower(name)] = true
        end
    end
    local colorsLower = {}
    for name, color in pairs(FIELD_COLORS) do
        colorsLower[string.lower(name)] = color
    end
    local function allowed(fieldNameLower)
        if next(whitelistLower) == nil then return true end
        return whitelistLower[fieldNameLower] == true
    end
    local visited = {}
    local best, bestIsHinted, bestMultiplier
    local function scan(value)
        if type(value) ~= "table" or visited[value] then return end
        visited[value] = true
        for key, child in pairs(value) do
            -- TWO shapes, dung khac nhau:
            --  * "<Field> Boost" suffix (game buff-tile key, lowercase-base):
            --    TIN TUYET DOI la boost (bo qua pollen-total false positive
            --    bang chinh shape) — day la path da chet vi case bug, gio moi
            --    song lai.
            --  * bare field-name: cung co the la boost (value nho 2..10) NHUNG
            --    pollen TOTALS cung dung key nay (x9585) -> gate <=10 giu nhu
            --    cu, ranking se uu suffix/bigger multiplier.
            local boostKey = false
            local trusted = false
            local baseLower
            if type(key) == "string" then
                local lowerKey = string.lower(key)
                local suffixBase = string.match(lowerKey, "^(.-)%s+boost$")
                if suffixBase and colorsLower[suffixBase] ~= nil and allowed(suffixBase) then
                    baseLower = suffixBase
                    boostKey = true
                    trusted = true
                elseif colorsLower[lowerKey] ~= nil and allowed(lowerKey) then
                    baseLower = lowerKey
                    boostKey = true
                end
            end
            if boostKey then
                local multiplier = tonumber(child)
                if type(child) == "table" then
                    multiplier = tonumber(child.Value or child.Mult or child.Boost or child.Amount or child.Multiplier)
                end
                if multiplier and multiplier > 1
                    and (trusted or multiplier <= 10) then
                    local hinted = colorHint ~= nil and colorsLower[baseLower] == colorHint
                    -- RANKING: multiplier cao thang (x3 > x1); hoa thi uu
                    -- field trung mau booster.
                    if not best or multiplier > (bestMultiplier or 0)
                        or (multiplier == bestMultiplier and hinted and not bestIsHinted) then
                        best = baseLower
                        bestIsHinted = hinted
                        bestMultiplier = multiplier
                    end
                end
            elseif type(child) == "table" then
                scan(child)
            end
        end
    end
    scan(stats)
    if best and fieldUnlocked(best) then
        -- Khong ha cap boost dang manh hon/equal van con window.
        if Runtime.BoostedField and os.clock() < (Runtime.BoostedFieldUntil or 0)
            and (Runtime.BoostedFieldMultiplier or 0) >= (bestMultiplier or 0) then
            return true
        end
        -- Tra ve ten field GOC (fieldUnlocked/field lookup dung exact-case):
        -- map baseLower ve ten FlowerZone that.
        local zones = workspace:FindFirstChild("FlowerZones")
        local resolved
        if zones then
            for _, zone in ipairs(zones:GetChildren()) do
                if string.lower(zone.Name) == best then resolved = zone.Name break end
            end
        end
        resolved = resolved or best
        if fieldUnlocked(resolved) then
            Runtime.BoostedField = resolved
            Runtime.BoostedFieldMultiplier = bestMultiplier
            Runtime.BoostedFieldUntil = os.clock() + 900
            setStatus("Field boost", string.format("%s | x%s | farm this field for %d min",
                resolved, tostring(bestMultiplier or "?"), 15))
            return true
        end
    end
    return false
end

local function questCall(method, ...)
    if not okQuests or type(Quests) ~= "table" or type(Quests[method]) ~= "function" then return nil end
    local oldIdentity
    if type(GetThreadIdentity) == "function" then pcall(function() oldIdentity = GetThreadIdentity() end) end
    if type(SetThreadIdentity) == "function" then pcall(SetThreadIdentity, 2) end
    local packed = table.pack(pcall(Quests[method], Quests, ...))
    if type(SetThreadIdentity) == "function" and oldIdentity ~= nil then pcall(SetThreadIdentity, oldIdentity) end
    if not packed[1] then return nil end
    return table.unpack(packed, 2, packed.n)
end

local function activeBearQuests(refresh)
    -- TTL cache: each scan invokes the quest module twice PER QUEST through an
    -- identity-2 call - not cheap. All background systems share one snapshot;
    -- only quest turn-ins (refresh=true) bypass it to see the new quest fast.
    local now = os.clock()
    local cache = Runtime.QuestScanCache
    if not refresh and cache and now - cache.At < (tonumber(Config.QuestScanInterval) or 5) then
        return cache.List
    end
    local stats = getStats(refresh)
    local active = stats and stats.Quests and stats.Quests.Active
    local result = {}
    if type(active) == "table" then
        for _, entry in pairs(active) do
            local questName = type(entry) == "table" and entry.Name or entry
            if type(questName) == "string" then
                local info = questCall("Get", questName)
                if type(info) == "table" and QUEST_NPC_SET[info.NPC] and not info.Hidden then
                    local progress = questCall("Progress", questName, stats)
                    table.insert(result, {
                        Name = questName,
                        NPC = info.NPC,
                        Info = info,
                        Progress = type(progress) == "table" and progress or {},
                    })
                end
            end
        end
    end
    Runtime.QuestScanCache = {At = now, List = result}
    return result
end

-- Black Bear Diamond Egg stop rule. The quest line is strictly sequential, so
-- the account's ACTIVE quest alone reveals progress - no script history needed:
--   "past"   = active quest is after "Quest Of Legends" (Star/Mythic line or a
--              repeatable "Black Bear: ...") -> Diamond Egg already claimed.
--   "at"     = active quest IS the Diamond Egg quest -> complete it, then stop.
--   "before" = earlier quest -> keep going. "none" = no Black Bear quest yet.
local function normalizedQuestName(value)
    return string.lower(tostring(value or "")):gsub("[^%w]", "")
end

function Runtime.BlackBearStopState()
    if Runtime.BlackBearStopped then return "past" end
    if not Config.BlackBearStopAfterQuest then return "before" end
    if not Runtime.BlackBearPastSet then
        Runtime.BlackBearPastSet = {}
        for name in string.gmatch(tostring(Config.BlackBearPastQuests or ""), "[^|]+") do
            Runtime.BlackBearPastSet[normalizedQuestName(name)] = true
        end
    end
    local stopQuest = normalizedQuestName(Config.BlackBearStopAfterQuest)
    for _, quest in ipairs(activeBearQuests(false)) do
        if quest.NPC == "Black Bear" then
            local name = normalizedQuestName(quest.Name)
            if name == stopQuest then return "at" end
            if Runtime.BlackBearPastSet[name] then return "past" end
            -- Repeatable quests ("Black Bear: ...") only unlock after the full line.
            if string.sub(name, 1, 9) == "blackbear" then return "past" end
            return "before"
        end
    end
    return "none"
end

local function questTaskDescription(taskData, stats)    if type(taskData.Description) == "string" then return taskData.Description end
    if type(taskData.Description) == "function" then
        local ok, value = pcall(taskData.Description, stats)
        if ok then return tostring(value) end
    end
    return tostring(taskData.Type or "Quest task")
end

-- Live BSS progress shape (same triple atlas reads): {fraction, current, goal}.
-- fraction >= 1 is the game's own "Complete!" signal. The old min/max read of
-- [1]/[2] compared the FRACTION against the CURRENT count, so a finished task
-- {1, 25, 25} read as 1 < 25 = incomplete and no quest was ever turned in.
local function questProgressIncomplete(progress)
    if type(progress) ~= "table" then return true end
    local fraction = tonumber(progress[1])
    local current = tonumber(progress[2])
    local goal = tonumber(progress[3])
    if fraction and current and goal then
        return not (fraction >= 1 or (goal > 0 and current >= goal))
    end
    if fraction and current then
        return fraction < 1
    end
    return (fraction or 0) < 1
end

-- Turn-in gate: EVERY task must have a progress entry that reads complete.
-- Iterating Progress instead of Tasks silently skipped tasks whose entry had
-- not replicated yet (Progress is sparse right after accepting), so a quest
-- that was merely ACCEPTED looked "all done" and the bot walked to the bear to
-- claim it. Same rule incompleteQuestObjectives uses, so farming and turning in
-- can no longer disagree about whether a quest is finished.
-- Global, not local: top-level local registers are capped at 200 (see header).
function questAllTasksComplete(quest)
    local tasks = quest.Info and quest.Info.Tasks
    if type(tasks) ~= "table" or #tasks == 0 then return false end
    for index in ipairs(tasks) do
        if questProgressIncomplete(quest.Progress[index] or {}) then return false end
    end
    return true
end

-- Mid-burst probe for farmStep: cached quest scan only (no remote refresh), so
-- a quest that finishes while farming materials is claimed within seconds
-- instead of after the whole farm pass. Global: farmStep is defined earlier.
function Runtime.AnyQuestComplete()
    if not Config.AutoQuest then return false end
    for _, quest in ipairs(activeBearQuests(false)) do
        if questAllTasksComplete(quest) then return true end
    end
    return false
end

local function incompleteQuestObjectives(refresh)
    local stats = getStats(refresh)
    local objectives = {}
    for _, quest in ipairs(activeBearQuests(refresh)) do
        for index, taskData in ipairs(quest.Info.Tasks or {}) do
            local progress = quest.Progress[index] or {}
            if questProgressIncomplete(progress) then
                table.insert(objectives, {
                    Quest = quest.Name,
                    NPC = quest.NPC,
                    Task = taskData,
                    Progress = progress,
                    Description = questTaskDescription(taskData, stats),
                })
            end
        end
    end
    return objectives
end

Runtime.WaitForScienceQuest = function(previousQuest)
    local deadline = os.clock() + math.max(2, tonumber(Config.ScienceQuestConfirmTimeout) or 6)
    repeat
        local scienceQuest
        for _, quest in ipairs(activeBearQuests(true)) do
            if quest.NPC == "Science Bear" then
                scienceQuest = quest
                if not previousQuest or quest.Name ~= previousQuest then break end
            end
        end
        if scienceQuest and (not previousQuest or scienceQuest.Name ~= previousQuest) then
            Runtime.CurrentQuest = scienceQuest.Name
            local objectives = incompleteQuestObjectives(false)
            local count = 0
            for _, objective in ipairs(objectives) do
                if objective.NPC == "Science Bear" and objective.Quest == scienceQuest.Name then count += 1 end
            end
            setStatus("Science quest", string.format("%s | scan %d objective", scienceQuest.Name, count))
            return scienceQuest
        end
        task.wait(0.25)
    until not Runtime.Running or Runtime.MeteorPriorityActive or os.clock() >= deadline
    return nil
end

local function bestUnlockedColorField(color)
    local wanted = tostring(color)
    local configured = Config.BestColorFields[wanted] or {}
    for _, name in ipairs(configured) do
        if FIELD_COLORS[name] == wanted and fieldUnlocked(name) then return name end
    end
    local current = standingField()
    if current and FIELD_COLORS[current.Name] == wanted and fieldUnlocked(current.Name) then return current.Name end
    for name, fieldColor in pairs(FIELD_COLORS) do
        if fieldColor == wanted and fieldUnlocked(name) then return name end
    end
    return nil
end

-- Spawner names come from Workspace.MonsterSpawners (same source used by the
-- game's timer UI). Cooldowns are fallbacks only; MonsterTypes is authoritative.
Runtime.MobRoutes = {
    ["Ladybug"] = {
        Fields = {"Mushroom Field", "Clover Field", "Strawberry Field"},
        Spawners = {"MushroomBush", "Ladybug Bush", "Ladybug Bush 2", "Ladybug Bush 3"}, Cooldown = 300,
    },
    ["Rhino Beetle"] = {
        Fields = {"Blue Flower Field", "Clover Field", "Bamboo Field", "Pineapple Patch"},
        Spawners = {"Rhino Bush", "Rhino Cave 1", "Rhino Cave 2", "Rhino Cave 3", "PineappleBeetle"}, Cooldown = 300,
    },
    ["Spider"] = {Fields = {"Spider Field"}, Spawners = {"Spider Cave"}, Cooldown = 1800},
    ["Mantis"] = {
        Fields = {"Pineapple Patch", "Pine Tree Forest"},
        Spawners = {"ForestMantis1", "ForestMantis2", "PineappleMantis1"}, Cooldown = 1200,
    },
    ["Scorpion"] = {Fields = {"Rose Field"}, Spawners = {"RoseBush", "RoseBush2"}, Cooldown = 1200},
    ["Werewolf"] = {
        Fields = {"Cactus Field", "Pumpkin Patch", "Pine Tree Forest"},
        Spawners = {"WerewolfCave"}, Cooldown = 3600,
    },
    ["King Beetle"] = {Fields = {"Clover Field"}, Spawners = {"King Beetle Cave"}, Cooldown = 86400},
    ["Tunnel Bear"] = {Fields = {}, Spawners = {"TunnelBear"}, Cooldown = 172800, AllowNoField = true},
    ["Stump Snail"] = {Fields = {"Stump Field"}, Spawners = {"StumpSnail"}, Cooldown = 345600},
    -- Coconut Crab (36h cooldown on Coconut Field): fought HEAD-RIDE style by
    -- the bonus-mob worker / boss scheduler (same technique as the Vicious ride).
    -- Stump Snail above stays quest-only for the bonus worker: an hours-long
    -- fight wastes it; the scheduler runs a bounded chip pass instead.
    ["Coconut Crab"] = {Fields = {"Coconut Field"}, Spawners = {"CoconutCrab"}, Cooldown = 129600},
}

Runtime.NormalizeMobType = function(value)
    local normalized = string.lower(tostring(value or "")):gsub("[^%w]", "")
    normalized = normalized:gsub("ladybugs$", "ladybug"):gsub("spiders$", "spider")
        :gsub("mantises$", "mantis"):gsub("scorpions$", "scorpion")
        :gsub("werewolves$", "werewolf"):gsub("rhinobeetles$", "rhinobeetle")
    return normalized
end

-- ROUTE PRECOMPUTE: QuestMobRoute re-normalize 10 route names per call +
-- FindLiveQuestMob re-fetch Monsters + re-normalize moi mob name PER ROUTE
-- (ScanBonusMob goi per route per 0.25s tick = 10 Monsters scans + tens of
-- gsub/tick). Map normalized->canonical build 1 lan; FindLiveQuestMob nhan
-- Monsters folder tu ngoai de ScanBonusMob fetch 1 lan/tick.
local mobRouteByNormalized = nil
local function normalizedRouteMap()
    if not mobRouteByNormalized then
        mobRouteByNormalized = {}
        for name in pairs(Runtime.MobRoutes) do
            mobRouteByNormalized[Runtime.NormalizeMobType(name)] = name
        end
    end
    return mobRouteByNormalized
end

Runtime.QuestMobRoute = function(value)
    local wanted = Runtime.NormalizeMobType(value)
    local canonical = normalizedRouteMap()[wanted]
    if canonical then return canonical, Runtime.MobRoutes[canonical] end
    return nil
end

Runtime.FindLiveQuestMob = function(mobType, monstersFolder)
    local canonical = Runtime.QuestMobRoute(mobType)
    local monsters = monstersFolder or workspace:FindFirstChild("Monsters")
    if not canonical or not monsters then return nil end
    local wanted = Runtime.NormalizeMobType(canonical)
    for _, mob in ipairs(monsters:GetChildren()) do
        local humanoid = mob:FindFirstChildOfClass("Humanoid")
        if humanoid and humanoid.Health > 0 and objectPosition(mob)
            and string.find(Runtime.NormalizeMobType(mob.Name), wanted, 1, true) then return mob end
    end
    return nil
end

Runtime.NearestMobField = function(position, route)
    local best, bestDistance
    for _, fieldName in ipairs(route.Fields or {}) do
        if fieldUnlocked(fieldName) then
            local field = findField(fieldName)
            local point = field and objectPosition(field)
            local distance = position and point and (point - position).Magnitude or math.huge
            if field and (not best or distance < bestDistance) then
                best, bestDistance = field, distance
            end
        end
    end
    return best
end

Runtime.QuestMobSpawnerReady = function(spawner, route, stats)
    if not spawner then return false, math.huge end
    local attachment = spawner:FindFirstChild("Attachment") or spawner:FindFirstChild("TimerAttachment")
    local timerGui = attachment and attachment:FindFirstChild("TimerGui")
    local timerLabel = timerGui and timerGui:FindFirstChild("TimerLabel")
    if timerLabel and timerLabel:IsA("GuiObject") and timerLabel.Visible == false then return true, 0 end

    if Runtime.MonsterTypes == nil then
        local module = ReplicatedStorage:FindFirstChild("MonsterTypes")
        local ok, value = false, nil
        if module then ok, value = pcall(require, module) end
        if ok and type(value) == "table" then Runtime.MonsterTypes = value else Runtime.MonsterTypes = false end
    end
    local cooldown = tonumber(route.Cooldown) or 300
    local typeValue = spawner:FindFirstChild("MonsterType")
    if type(Runtime.MonsterTypes) == "table" and type(Runtime.MonsterTypes.Get) == "function" and typeValue then
        local ok, definition = pcall(Runtime.MonsterTypes.Get, typeValue.Value)
        local moduleCooldown = ok and type(definition) == "table" and definition.Stats
            and tonumber(definition.Stats.RespawnCooldown) or nil
        if moduleCooldown then cooldown = moduleCooldown end
    end
    local reduction = 0
    pcall(function() reduction = tonumber(stats.ModifierCaches.Value.MonsterCooldownReduction._) or 0 end)
    cooldown *= math.clamp(1 - reduction, 0.05, 1)
    local monsterTimes = type(stats) == "table" and stats.MonsterTimes or nil
    local lastKill = type(monsterTimes) == "table" and tonumber(monsterTimes[spawner.Name]) or nil
    if not lastKill then return timerLabel == nil or not timerLabel.Visible, 0 end
    local remaining = cooldown + math.max(0, tonumber(Config.QuestMobSpawnGrace) or 15) - (MaterialSystem.Clock() - lastKill)
    return remaining <= 0, math.max(0, remaining)
end

Runtime.FindQuestMobJob = function(mobType)
    if not Config.AutoQuestMobs or Runtime.MeteorPriorityActive then return nil end
    local canonical, route = Runtime.QuestMobRoute(mobType)
    if not canonical then
        -- Some quest definitions use a generic "Monsters" target. In that case,
        -- pick the first currently available route instead of farming a random field.
        local generic = Runtime.NormalizeMobType(mobType)
        if generic ~= "" and generic ~= "monster" and generic ~= "monsters" and generic ~= "any" then return nil end
        for routeName in pairs(Runtime.MobRoutes) do
            local job = Runtime.FindQuestMobJob(routeName)
            if job then return job end
        end
        return nil
    end
    local live = Runtime.FindLiveQuestMob(canonical)
    local livePosition = live and objectPosition(live)
    if live then
        local field = Runtime.NearestMobField(livePosition, route)
        if field or route.AllowNoField then return {Name = canonical, Route = route, Live = live, Field = field} end
    end
    if (Runtime.QuestMobRetryAt[canonical] or 0) > os.clock() then return nil end

    local spawners = workspace:FindFirstChild("MonsterSpawners")
    local stats = getStats(false) or {}
    local shortest = math.huge
    for _, spawnerName in ipairs(route.Spawners or {}) do
        local spawner = spawners and spawners:FindFirstChild(spawnerName)
        if spawner then
            local ready, remaining = Runtime.QuestMobSpawnerReady(spawner, route, stats)
            shortest = math.min(shortest, remaining or math.huge)
            if ready then
                local field = Runtime.NearestMobField(objectPosition(spawner), route)
                if field or route.AllowNoField then
                    return {Name = canonical, Route = route, Spawner = spawner, Field = field}
                end
            end
        end
    end
    local retry = shortest < math.huge and shortest or (tonumber(Config.QuestMobRecheckInterval) or 20)
    Runtime.QuestMobRetryAt[canonical] = os.clock() + math.clamp(retry, 3, 60)
    return nil
end

Runtime.FarmQuestMob = function(objective, seconds)
    local taskData = objective and objective.Task or nil
    local job = taskData and Runtime.FindQuestMobJob(taskData.MonsterType) or nil
    if not job then return false, false end
    Runtime.CurrentQuest = objective.Quest
    Runtime.CurrentQuestMob = job.Name
    Runtime.CurrentField = job.Field and job.Field.Name or ""
    Runtime.QuestCurrentField = Runtime.CurrentField
    Runtime.QuestFarming = true
    Runtime.Digging = true
    setStatus("Kill quest mob", string.format("%s | %s", objective.Quest, job.Name))

    local destination = job.Field and fieldPoint(job.Field) or objectPosition(job.Spawner or job.Live)
    if destination and not tweenTo(CFrame.new(destination + Vector3.new(0, 3, 0)), Config.TweenSpeed, "QuestMob") then
        Runtime.Digging, Runtime.QuestFarming = false, false
        return false, true
    end
    local deadline = os.clock() + math.max(6, tonumber(seconds) or tonumber(Config.QuestMobFightTimeout) or 24)
    local spawnDeadline = os.clock() + math.max(2, tonumber(Config.QuestMobSpawnWait) or 12)
    local sawLive = false
    while Runtime.Running and Config.Enabled and not Runtime.MeteorPriorityActive and os.clock() < deadline do
        local live = Runtime.FindLiveQuestMob(job.Name)
        if live then
            sawLive = true
            local position = objectPosition(live)
            local _, humanoid, root = getCharacter(1)
            if not humanoid or not root then break end
            if position and humanoid and root and (root.Position - position).Magnitude > Config.MobScanRadius then
                tweenTo(CFrame.new(position + Vector3.new(0, 2, 8)), Config.TweenSpeed, "QuestMob")
            elseif position and root and (root.Position - position).Magnitude < 6 then
                -- Hop-free dodge: contact range -> backstep glide to the safe
                -- 8-stud offset (bees keep attacking; the player never jumps).
                tweenTo(CFrame.new(position + Vector3.new(0, 2, 8)), Config.TokenTweenSpeed, "QuestMob", nil, true)
            else
                humanoid:Move(Vector3.zero, false)
            end
            Runtime.DigOnce()
        elseif sawLive or os.clock() >= spawnDeadline then
            break
        end
        task.wait(0.2)
    end
    Runtime.Digging = false
    Runtime.QuestFarming = false
    Runtime.CurrentQuestMob = ""
    Runtime.QuestMobRetryAt[job.Name] = os.clock() + (sawLive and 2 or math.max(5, tonumber(Config.QuestMobRecheckInterval) or 20))
    if sawLive and Config.AutoTokens then sweepTokens(2, "QuestMobDrop") end
    task.defer(function() getStats(true) end)
    return sawLive, true
end

local function objectiveField(objective)
    local taskData = objective.Task
    if taskData.Zone then
        if fieldUnlocked(taskData.Zone) then return taskData.Zone, true end
        -- Farming an alternate field does not advance objectives requiring a specific Zone.
        -- Skip locked objectives so the planner can move to Science Bear.
        return nil, true
    end
    local color = taskData.Color or taskData.Tag
    if color and Config.BestColorFields[tostring(color)] then return bestUnlockedColorField(color), false end
    local kind = tostring(taskData.Type or "")
    if kind == "Defeat Monsters" then
        -- Kill objectives are handled by the cooldown-aware mob scheduler only.
        return nil, true
    end
    if kind == "Collect Pollen" or kind == "Collect Goo" then
        return bestUnlockedColorField("White") or selectedFieldName(), false
    end
    return nil, false
end

local function fieldAdvancesObjective(fieldName, objective)
    local taskData = objective.Task
    if taskData.Zone then
        return taskData.Zone == fieldName and fieldUnlocked(taskData.Zone)
    end
    local color = taskData.Color or taskData.Tag
    if color and Config.BestColorFields[tostring(color)] then return FIELD_COLORS[fieldName] == tostring(color) end
    if taskData.Type == "Defeat Monsters" then return false end
    return taskData.Type == "Collect Pollen" or taskData.Type == "Collect Goo"
end

-- Dynamic bear priority. Mother-first fits the early hive (her treats and
-- Royal Jelly feed growth, and her feed tasks already complete off-thread).
-- From ~10 bees the Black Bear CHAIN is the real progression line, so it takes
-- the front until the Diamond Egg rule stops it - then Mother cycles again.
local function questNpcPriority()
    local stopped = Runtime.BlackBearStopped
        or (type(Runtime.BlackBearStopState) == "function"
            and Runtime.BlackBearStopState() == "past")
    if not stopped and beeCount() >= math.max(1, tonumber(Config.BlackBearPriorityAfterBees) or 10) then
        return {"Black Bear", "Mother Bear", "Science Bear", "Polar Bear"}
    end
    return Config.QuestFarmPriority or Config.QuestNPCs or {}
end

local function chooseQuestField(objectives)
    local candidates = {}
    local npcRanks = {}
    for index, npcName in ipairs(questNpcPriority()) do
        npcRanks[npcName] = index
    end
    for _, objective in ipairs(objectives) do
        local name, explicit = objectiveField(objective)
        if name and fieldUnlocked(name) then
            candidates[name] = candidates[name] or {
                Name = name, Score = 0, Objectives = {}, Explicit = false,
                NPCRank = math.huge, PrimaryObjective = nil,
            }
            candidates[name].Explicit = candidates[name].Explicit or explicit
        end
    end
    for _, candidate in pairs(candidates) do
        for _, objective in ipairs(objectives) do
            if fieldAdvancesObjective(candidate.Name, objective) then
                table.insert(candidate.Objectives, objective)
                candidate.Score += 10 + (objective.Task.Zone and 5 or 0)
                local rank = npcRanks[objective.NPC] or 999
                if rank < candidate.NPCRank then
                    candidate.NPCRank = rank
                    candidate.PrimaryObjective = objective
                end
            end
        end
    end
    local current = standingField()
    local best
    for _, candidate in pairs(candidates) do
        if current and current.Name == candidate.Name then candidate.Score += 8 end
        -- An objective that NAMES this field outranks same-rank guesses: the
        -- game explicitly asked for it, so treat it as +6 (ties only - the
        -- NPC rank still dominates).
        if candidate.Explicit then candidate.Score += 6 end
        if not best or candidate.NPCRank < best.NPCRank
            or (candidate.NPCRank == best.NPCRank and candidate.Score > best.Score) then
            best = candidate
        end
    end
    return best
end

local function findQuestNPC(name)
    local folder = workspace:FindFirstChild("NPCs")
    return folder and (folder:FindFirstChild(name) or folder:FindFirstChild(name, true)) or nil
end

local function npcDialogueVisible()
    local playerGui = Player:FindFirstChildOfClass("PlayerGui")
    local screenGui = playerGui and playerGui:FindFirstChild("ScreenGui")
    local npcGui = screenGui and screenGui:FindFirstChild("NPC")
    return npcGui ~= nil and npcGui.Visible == true, npcGui
end

local function incrementNPCDialogue()
    local playerGui = Player:FindFirstChildOfClass("PlayerGui")
    local cameraGui = playerGui and playerGui:FindFirstChild("Camera")
    local controllers = cameraGui and cameraGui:FindFirstChild("Controllers")
    local npcController = controllers and controllers:FindFirstChild("NPC")
    local increment = npcController and npcController:FindFirstChild("IncrementDialogue")
    if increment then return pcall(function() increment:Invoke() end) end
    local visible, npcGui = npcDialogueVisible()
    local overlay = visible and npcGui:FindFirstChild("ButtonOverlay", true)
    if overlay and overlay:IsA("GuiButton") and overlay.Visible then
        -- GuiButton khong co Activate: dung ActivateButton (firesignal + VIM).
        return MaterialSystem.ActivateButton(overlay)
    end
    return false
end

-- Pane LUA CHON (OptionFrame): IncrementDialogue KHONG di tiep qua pane nay -
-- phai bam nut option (atlas skipDialog bam Option1 cho bear quest). Thieu
-- buoc nay thi dialog dung o pane accept va spin het QuestInteractTimeout.
local function pressNPCOption(npcGui)
    local optionFrame = npcGui and npcGui:FindFirstChild("OptionFrame")
    if not optionFrame or not optionFrame.Visible then return false end
    for _, optionName in ipairs({"Option1", "Option2", "Option3"}) do
        local button = optionFrame:FindFirstChild(optionName)
        if button and button:IsA("GuiButton") and button.Visible then
            return MaterialSystem.ActivateButton(button)
        end
    end
    return false
end

local function interactQuestNPC(name)
    local npc = findQuestNPC(name)
    local platform = npc and npc:FindFirstChild("Platform", true)
    if not npc or not platform or not platform:IsA("BasePart") then
        Runtime.NPCModuleError = "NPC.Platform not found"
        return false
    end
    setStatus("Going to NPC", name)
    if not tweenTo(CFrame.new(platform.Position + Vector3.new(0, 5, 0)), Config.TweenSpeed, "QuestNPC") then return false end
    -- Short settle only: the arrival check below gates the interaction anyway.
    task.wait(0.3)
    if Runtime.MeteorPriorityActive then return false end
    local _, _, root = getCharacter(1)
    local distance = root and (root.Position - platform.Position).Magnitude or math.huge
    if distance > 25 then
        Runtime.NPCModuleError = string.format("out of range %.1f studs", distance)
        return false
    end

    local activatables = ReplicatedStorage:FindFirstChild("Activatables")
    local moduleScript = activatables and activatables:FindFirstChild("NPCs")
    local okRequire, npcModule = false, nil
    if moduleScript then okRequire, npcModule = pcall(require, moduleScript) end
    if not okRequire or type(npcModule) ~= "table" or type(npcModule.ButtonEffect) ~= "function" then
        Runtime.NPCModuleError = okRequire and "ButtonEffect missing" or tostring(npcModule)
        return false
    end

    local opened = false
    for attempt = 1, 3 do
        if Runtime.MeteorPriorityActive then return false end
        setStatus("Turn in/accept quest", string.format("%s | attempt %d/3", name, attempt))
        local oldIdentity
        if type(GetThreadIdentity) == "function" then pcall(function() oldIdentity = GetThreadIdentity() end) end
        if type(SetThreadIdentity) == "function" then pcall(SetThreadIdentity, 2) end
        local invoked, invokeError = pcall(npcModule.ButtonEffect, Player, npc)
        if type(SetThreadIdentity) == "function" and oldIdentity ~= nil then pcall(SetThreadIdentity, oldIdentity) end
        if not invoked then Runtime.NPCModuleError = tostring(invokeError) end
        local deadline = os.clock() + 1.5
        repeat
            opened = npcDialogueVisible()
            if opened then break end
            task.wait(0.05)
        until os.clock() >= deadline or not Runtime.Running or Runtime.MeteorPriorityActive
        if opened then break end
    end
    if not opened then return false end

    -- Dialogue sweep: panes transition with brief invisible gaps and BSS
    -- animates pane text. Advance at 20Hz (0.2s/tick cu cham gap 4 lan; 60Hz
    -- spam moi double-skip pane), pane option thi BAM NUT thay vi increment.
    -- Only treat the GUI as closed after it stays hidden past a grace window
    -- (atlas thoat ngay nhung no mo lai dialog neu quest van pending; o day
    -- grace 0.6s du phu gap giua cac pane).
    local deadline = os.clock() + Config.QuestInteractTimeout
    local hiddenSince = nil
    while Runtime.Running and not Runtime.MeteorPriorityActive and os.clock() < deadline do
        local visible, npcGui = npcDialogueVisible()
        if visible then
            hiddenSince = nil
            if not pressNPCOption(npcGui) then
                incrementNPCDialogue()
            end
            task.wait(0.05)
        else
            if not hiddenSince then hiddenSince = os.clock() end
            if os.clock() - hiddenSince > 0.6 then break end
            task.wait(0.05)
        end
    end
    task.wait(0.25)
    getStats(true)
    Runtime.NPCModuleError = ""
    return true
end

local function maintainBearQuests()
    if not Config.AutoQuest or os.clock() - Runtime.LastQuestCheck < Config.QuestCheckInterval then return false end
    Runtime.LastQuestCheck = os.clock()
    local active = activeBearQuests(true)
    local currentBees = beeCount()
    -- Same dynamic order the farm router uses: turn in / re-accept from the
    -- highest-priority bear first so accept-order matches farm priority.
    for _, npcName in ipairs(questNpcPriority()) do
        local requiredBees = tonumber((Config.QuestNPCBeeRequirements or {})[npcName]) or 0
        if currentBees < requiredBees then continue end
        local hasQuest, allDone, previousQuest = false, true, nil
        for _, quest in ipairs(active) do
            if quest.NPC == npcName then
                hasQuest = true
                previousQuest = previousQuest or quest.Name
                if not questAllTasksComplete(quest) then allDone = false end
            end
        end
        -- Diamond Egg stop rule: never interact with Black Bear again once the
        -- Diamond Egg quest is done or provably already claimed on this account.
        if npcName == "Black Bear" and Config.BlackBearStopAfterQuest
            and Runtime.BlackBearStopState() == "past" then
            continue
        end
        if not hasQuest or allDone then
            local stopAfterTurnIn = npcName == "Black Bear" and hasQuest
                and Runtime.BlackBearStopState() == "at"
            local ok = interactQuestNPC(npcName)
            if not ok then
                setStatus("Quest NPC error", npcName .. " | " .. Runtime.NPCModuleError)
            elseif stopAfterTurnIn then
                Runtime.BlackBearStopped = true
                setStatus("Black Bear done", "Diamond Egg claimed - stopping Black Bear quests")
            elseif npcName == "Science Bear" then
                local confirmed = Runtime.WaitForScienceQuest(previousQuest)
                if not confirmed then
                    -- Bounded backoff: forcing an immediate full rescan here
                    -- turned a failed replication into a hot NPC-interact loop.
                    Runtime.LastQuestCheck = os.clock()
                    Runtime.NPCModuleError = "Science quest not replicated - will rescan"
                    setStatus("Waiting for Science quest", Runtime.NPCModuleError)
                end
            end
            -- A FAILED interact must not claim the tick: turn-in now runs ahead
            -- of the convert gate, so returning true here on every failure would
            -- starve conversion for the whole session.
            return ok
        end
    end
    return false
end

-- Mother Bear quest engine: auto-completes "Feed X Treats" and "Use X Royal
-- Jelly" tasks. Both share the ConstructHiveCellFromEgg remote (like Basic Egg
-- and Unlock Blue HQ): eggType = "Treat" or "RoyalJelly". Jelly only targets
-- non-gifted common bees so event/mythic bees stay untouched.
local function hiveBeeCells()
    -- Short shared TTL: the treat/quest/RJ/star-treat workers all scan the
    -- hive inside the same instant; a 0.5s cache dedupes those repeats without
    -- serving stale data (cell state changes are re-read live where it matters).
    local now = os.clock()
    local cached = Runtime.HiveCellsCache
    if cached and now - cached.At < 0.5 then return cached.Cells end
    local reference = Player:FindFirstChild("Honeycomb")
    local hive = reference and reference:IsA("ObjectValue") and reference.Value
    local cells = hive and hive:FindFirstChild("Cells")
    if not cells then return {} end
    local result = {}
    for _, cell in ipairs(cells:GetChildren()) do
        local x, y = cell.Name:match("^C(%d+),(%d+)$")
        local cellType = cell:FindFirstChild("CellType") or cell:FindFirstChild("BeeType")
        if x and y and cellType and cellType:IsA("ValueBase") then
            local locked = cell:FindFirstChild("CellLocked")
            local cellTypeText = tostring(cellType.Value)
            table.insert(result, {
                Instance = cell,
                X = tonumber(x),
                Y = tonumber(y),
                Type = cellTypeText,
                -- Precomputed: consumer (RJ upgrade/star treat/leveler) cần
                -- normalized type — 1 lần per cell per cache thay vì gsub
                -- chain per cell per consumer pass.
                Normalized = Runtime.NormalizeEventBeeName(cellTypeText),
                Gifted = cell:FindFirstChild("GiftedCell") ~= nil,
                Locked = locked and locked:IsA("ValueBase") and locked.Value == true or false,
            })
        end
    end
    Runtime.HiveCellsCache = {At = now, Cells = result}
    return result
end

-- TYPE SETS (precomputed): IsCommon/IsBlue/IsMythic goi PER CELL trong moi
-- scan hive — cu goi la loop config + 2 gsub/entry. Set normalization mot
-- lan, membership sau do la O(1). Lazy-build sau khi Config override xong.
local commonBeeSet, blueBeeSet, mythicBeeSet
local function buildBeeTypeSets()
    if commonBeeSet then return end
    commonBeeSet, blueBeeSet, mythicBeeSet = {}, {}, {}
    local function add(set, list)
        for _, name in ipairs(list or {}) do
            set[string.lower(tostring(name)):gsub("[^%w]", ""):gsub("bee$", "")] = true
        end
    end
    add(commonBeeSet, Config.CommonBeeTypes or {})
    add(blueBeeSet, Config.BlueBeeTypes or {})
    add(mythicBeeSet, Config.MythicBeeTypes or {})
end

function Runtime.IsCommonBeeType(value)
    buildBeeTypeSets()
    local normalized = string.lower(tostring(value or "")):gsub("[^%w]", ""):gsub("bee$", "")
    return commonBeeSet[normalized] == true
end

-- Safe target bee: non-gifted common is always safe; when not
-- commonOnly, fall back to the first unlocked bee (feed only).
function Runtime.FindQuestTargetBee(commonOnly)
    local fallback
    for _, entry in ipairs(hiveBeeCells()) do
        if beeTypePresent(entry.Type) and not entry.Locked then
            if Runtime.IsCommonBeeType(entry.Type) and not entry.Gifted then
                return entry
            end
            fallback = fallback or entry
        end
    end
    if commonOnly then return nil end
    return fallback
end

-- QUEST FEED target: the LOWEST-LEVEL bee this pass. The old first-cell
-- pick dumped every feed batch into ONE bee (it rocketed ahead, then the
-- leveler burned extra treats catching the rest up). Feeding the lowest
-- bee self-spreads: once fed, its level rises and the next pass naturally
-- picks another - no extra state needed.
function Runtime.FindQuestFeedBee()
    local best, bestLevel = nil, math.huge
    for _, entry in ipairs(hiveBeeCells()) do
        if beeTypePresent(entry.Type) and not entry.Locked then
            local level = Runtime.HiveBeeLevel(entry)
            if level and level < bestLevel then
                best, bestLevel = entry, level
            end
        end
    end
    if not best then
        -- No readable levels (fresh hive / Gui not replicated): old pick.
        return Runtime.FindQuestTargetBee(false)
    end
    return best
end

-- Task classification by Type + Description: "jelly" = use royal jelly,
-- "treat" = feed treat, nil = other. Case-insensitive matching toler
-- differences between quest module versions.
function Runtime.QuestTaskKind(objective)
    local taskData = type(objective) == "table" and objective.Task or {}
    local text = string.lower(tostring(taskData.Type or "") .. " " .. tostring(objective and objective.Description or ""))
    if text:find("collect", 1, true) then return nil end
    local jelly = text:find("jelly", 1, true) ~= nil or text:find("jelli", 1, true) ~= nil
    local feed = text:find("feed", 1, true) ~= nil
    local use = text:find("use", 1, true) ~= nil
    -- Treat-family tasks include the SPECIFIC foods Mother Bear asks for
    -- ("Feed X Strawberries/Blueberries/Pineapples/Sunflower Seeds"), not just
    -- the generic word "treat".
    local treat = text:find("treat", 1, true) ~= nil
        or text:find("strawberr", 1, true) ~= nil
        or text:find("blueberr", 1, true) ~= nil
        or text:find("pineapple", 1, true) ~= nil
        or text:find("sunflower seed", 1, true) ~= nil
    if jelly and (use or feed) then return "jelly" end
    if treat and (feed or use) then return "treat" end
    return nil
end

function Runtime.QuestTaskStillIncomplete(objective)
    for _, other in ipairs(incompleteQuestObjectives(true)) do
        if other.Quest == objective.Quest
            and (other.Task == objective.Task
                or tostring(other.Description) == tostring(objective.Description)) then
            return true
        end
    end
    return false
end

-- Quest treat identification: Mother Bear tasks can require SPECIFIC foods
-- ("Feed X Strawberries/Blueberries/Pineapples/Sunflower Seeds"). The specific
-- food is parsed from the task text and matched to its inventory key; generic
-- "Treats" fall back to "Treat". Checked longest-first so "Sunflower Seeds"
-- never matches the shorter words inside other names.
local QUEST_TREAT_KEYS = {
    {Pattern = "sunflowerseed", Key = "SunflowerSeed", Label = "Sunflower Seeds"},
    {Pattern = "strawberry", Key = "Strawberry", Label = "Strawberries"},
    {Pattern = "blueberry", Key = "Blueberry", Label = "Blueberries"},
    {Pattern = "pineapple", Key = "Pineapple", Label = "Pineapples"},
    {Pattern = "treat", Key = "Treat", Label = "Treats"},
}

local function questTreatInfo(objective)
    local taskData = type(objective) == "table" and objective.Task or {}
    local text = string.lower(tostring(taskData.Type or "") .. " " .. tostring(objective and objective.Description or ""))
        :gsub("[^%w]", "")
        -- Plural fix: "blueberries"/"strawberries" do NOT contain the singular
        -- pattern ("blueberry"/"strawberry" - y vs i), so without this the
        -- match fell through to the "Treat" default and fed the WRONG food.
        :gsub("berries", "berry")
    for _, entry in ipairs(QUEST_TREAT_KEYS) do
        if text:find(entry.Pattern, 1, true) then
            return entry.Key, entry.Label
        end
    end
    return "Treat", "Treats"
end

local function questTreatStock(key, stats)
    -- Treats live in stats.Treats on live builds; scan defensively because the
    -- exact table name has varied across game versions.
    if type(stats) ~= "table" then return 0 end
    local direct = type(stats.Treats) == "table" and tonumber(stats.Treats[key]) or nil
    if direct then return math.floor(direct) end
    local found
    local visited = {}
    local function scan(value, depth)
        if found or type(value) ~= "table" or visited[value] or depth > 4 then return end
        visited[value] = true
        for k, child in pairs(value) do
            if k == key and tonumber(child) then found = tonumber(child) return end
            -- Khong lan vao subtree tong ket (Totals/Used/Spent/History):
            -- leaf trung ten o day la LUOT TIEU THU it thoi, khong phai stock
            -- -> feed thay vi dat deficit, remote spam vinh vien.
            local lowered = string.lower(tostring(k))
            if type(child) == "table"
                and not (lowered:find("total", 1, true) or lowered:find("used", 1, true)
                    or lowered:find("spent", 1, true) or lowered:find("history", 1, true)) then
                scan(child, depth + 1)
            end
        end
    end
    scan(stats, 0)
    return math.floor(found or 0)
end

-- Bee-leveling treats share the quest-feed reader: on live builds the count
-- lives in stats.Treats, not stats.Eggs (Amount("Treat") reads Eggs only and
-- would always report 0 -> endless buying, never feeding).
local function treatStock(stats)
    return questTreatStock("Treat", stats)
end

-- Out-of-stock quest tasks stand down for a while (go farm/do other work)
-- but are REMEMBERED: after the cooldown they retry automatically, so rewards
-- or sprout drops resume the feed as soon as food appears.
local function markQuestTaskCooldown(objective, seconds)
    Runtime.QuestFeedRetryAt = Runtime.QuestFeedRetryAt or {}
    Runtime.QuestFeedRetryAt[tostring(objective and objective.Quest)
        .. "|" .. tostring(objective and objective.Description)] = os.clock()
        + (seconds or 45)
end

function Runtime.FeedQuestTreats(objective)
    if not Config.AutoQuestFeedTasks or Runtime.MeteorPriorityActive then return false end
    -- Treat leveler dang dump batch: hai remote ConstructHiveCellFromEgg
    -- dong thoi se dot treat vuot qua reserve cua quest.
    if Runtime.TreatBusy then return false end
    -- Cached stats only: this runs off-thread while the farm moves; the server
    -- caps the consumption to the real stock, so a stale read is harmless.
    local stats = MaterialSystem.Stats(false)
    -- Feed EXACTLY the food the objective names: the game counts "Feed 30
    -- Treats" ONLY for plain Treats (Blueberries/Pineapples/etc. have their
    -- own objectives) - substituting another food just burns resources.
    -- Out of the right food -> deficit memory + other work until it arrives.
    local treatKey, treatLabel = questTreatInfo(objective)
    local treats = questTreatStock(treatKey, stats)
    -- Stock minus what the material planner still needs for its recipe: feeding
    -- the craft batch away is what made "farm pineapple -> craft" impossible.
    local feedable = math.max(0, treats - Runtime.MaterialCraftReserve(treatKey))
    -- Goal + remaining computed UP FRONT so shortages are remembered exactly.
    local taskText = string.lower(tostring(objective and objective.Description or ""))
    -- SO CO PHAY: "Feed 1,000 Treats" - %d+ don le dung o dau phay -> goal=1
    -- -> feed tung vien (bug "bao h xong"). Bat ca day so+phay roi lam sach.
    local goalText = string.match(taskText, "feed%s+([%d%,%.]+)")
    local goal = goalText and tonumber((goalText:gsub("[%,%.]", ""))) or nil
    local ratio = 0
    local current, target
    if goal and goal >= 1 then
        -- Live shape {fraction, current, goal}. The old min/max([1],[2]) read
        -- treated the fraction as a count: a half-done {0.5, 12, 25} became
        -- ratio 0.5/12 and fed ~24 instead of 13 - and a DONE {1, 25, 25} still
        -- looked 4% done, dumping the whole craft stock into the bee.
        local progress = type(objective.Progress) == "table" and objective.Progress or {}
        local fraction = tonumber(progress[1]) or 0
        current = tonumber(progress[2])
        target = tonumber(progress[3])
        if current and target and target >= 1 then
            ratio = math.clamp(math.max(fraction, current / target), 0, 0.99)
        elseif fraction > 0 and fraction <= 1 then
            -- lone fraction {0.95}: first la TI LE khong phai so luong
            ratio = math.clamp(fraction, 0, 0.99)
        else
            ratio = math.clamp(fraction / goal, 0, 0.99)
        end
    end
    local remaining
    if current and target and target >= 1 then
        remaining = math.max(1, math.ceil(target - current))
    elseif goal and goal >= 1 then
        remaining = math.max(1, math.ceil(goal * (1 - ratio)))
    end
    Runtime.QuestFeedDeficit = Runtime.QuestFeedDeficit or {}
    local taskKey = tostring(objective.Quest) .. "|" .. tostring(objective.Description)
    if feedable <= 0 then
        markQuestTaskCooldown(objective, 45)
        if remaining then
            -- Remember EXACTLY how many are missing: the worker auto-feeds the
            -- moment this much food arrives from farming.
            Runtime.QuestFeedDeficit[taskKey] =
                {TreatKey = treatKey, Label = treatLabel, Missing = remaining}
            setStatusBackground("Quest feed", treats > 0
                and string.format("%d %s reserved for craft - feed after the recipe", treats, treatLabel)
                or string.format("Missing %d %s - farming, auto-feed when it arrives", remaining, treatLabel))
        else
            setStatus("Quest feed", string.format("Out of %s - doing other work, retry in 45s", treatLabel))
        end
        return false
    end
    local bee = Runtime.FindQuestFeedBee()
    if not bee then
        setStatus("Quest feed", "No bee found to feed")
        return false
    end
    -- Feed only what the quest still NEEDS: a 1-seed task never burns the
    -- whole stock, and a partially-fed task tops up just the remainder.
    -- Unknown goal (no "feed N" in the text): CAP the pass - the old
    -- feed-everything behaviour dumped the entire stock into one bee.
    local batch = math.min(feedable,
        math.max(1, math.floor(tonumber(Config.QuestFeedMaxBlindBatch) or 10)))
    if remaining then
        batch = math.min(feedable, remaining)
        if batch < remaining then
            Runtime.QuestFeedDeficit[taskKey] =
                {TreatKey = treatKey, Label = treatLabel, Missing = remaining - batch}
        else
            Runtime.QuestFeedDeficit[taskKey] = nil -- fully covered
        end
    end
    Runtime.CurrentQuest = objective.Quest
    setStatus("Quest feed", string.format("Feed %d %s | %s (%d,%d)",
        batch, treatLabel, bee.Type, bee.X, bee.Y))
    Runtime.QuestFeedBusy = true
    local ok, remoteRemaining, success, honeycomb, discoveredBees, eggUses = remoteCall(
        "ConstructHiveCellFromEgg", bee.X, bee.Y, treatKey, batch)
    applyHatchResponse(treatKey, remoteRemaining, success, honeycomb, discoveredBees, eggUses)
    Runtime.QuestFeedBusy = false
    task.wait(0.4)
    task.defer(function() MaterialSystem.Stats(true) end)
    return ok
end

function Runtime.UseQuestRoyalJelly(objective)
    if not Config.AutoQuestJellyTasks or Runtime.MeteorPriorityActive then return false end
    local used, usedConfirmed = 0, 0
    local maxUses = math.max(1, math.floor(tonumber(Config.QuestJellyBatchMax) or 5))
    while used < maxUses and Runtime.Running and not Runtime.MeteorPriorityActive do
        local stats = MaterialSystem.Stats(false) -- cached; server caps real use
        local jelly = math.floor(MaterialSystem.Amount("RoyalJelly", stats))
        if jelly <= Runtime.MaterialCraftReserve("RoyalJelly") then
            markQuestTaskCooldown(objective, 45)
            setStatus("Quest jelly", jelly > 0
                and "Royal Jelly reserved for craft - retry in 45s"
                or "Out of Royal Jelly - doing other work, retry in 45s")
            break
        end
        local bee = Runtime.FindQuestTargetBee(true)
        if not bee then
            setStatus("Quest jelly", "No non-gifted common bee left for jelly")
            break
        end
        Runtime.CurrentQuest = objective.Quest
        setStatus("Quest jelly", string.format("Using Royal Jelly on %s (%d,%d)", bee.Type, bee.X, bee.Y))
        local ok, remaining, success, honeycomb, discoveredBees, eggUses = remoteCall(
            "ConstructHiveCellFromEgg", bee.X, bee.Y, "RoyalJelly", 1)
        applyHatchResponse("RoyalJelly", remaining, success, honeycomb, discoveredBees, eggUses)
        if ok then
            usedConfirmed += 1
            -- Shared pool bookkeeping: keep the RJ farmer/upgrader counters in
            -- sync with quest consumption (bounded drift otherwise).
            Runtime.RJStock = math.max(0, Runtime.RJStock - 1)
        end
        used += 1
        task.wait(0.3)
        if not Runtime.QuestTaskStillIncomplete(objective) then break end
    end
    -- Chi return true khi co it nhat 1 remote CONFIRMED: transport-dead x5
    -- thi phai de worker dung lai thay vi rate-limit minh tren he thong lam
    -- khong gi.
    if usedConfirmed > 0 then task.defer(function() MaterialSystem.Stats(true) end) end
    return usedConfirmed > 0
end

-- Auto treat (independent of quests): HOURLY CYCLE. Every 1h, take 10% of the
-- honey earned in the past hour to buy treats, then feed ALL treats in stock
-- to the lowest-level bee until the whole hive is equal. When the budget runs
-- out, wait for the next hourly cycle.
function Runtime.HiveBeeLevel(entry)
    local cell = entry.Instance
    if not cell then return nil end
    for _, name in ipairs({"Level", "BeeLevel", "CellLevel"}) do
        local value = cell:FindFirstChild(name)
        if value and value:IsA("ValueBase") and tonumber(value.Value) then
            return tonumber(value.Value)
        end
    end
    local bee = cell:FindFirstChild("Bee")
    if bee and bee:IsA("ObjectValue") and bee.Value then
        for _, name in ipairs({"Level", "BeeLevel"}) do
            local value = bee.Value:FindFirstChild(name)
            if value and value:IsA("ValueBase") and tonumber(value.Value) then
                return tonumber(value.Value)
            end
        end
    end
    local data = hiveCellData(entry.X, entry.Y)
    if type(data) == "table" then
        local level = tonumber(data.Level or data.BeeLevel or data.CellLevel)
        if level then return level end
    end
    return nil
end

function Runtime.TreatCycleRollover()
    local now = os.clock()
    local cycleSeconds = math.max(60, (tonumber(Config.TreatCycleHours) or 1) * 3600)
    if Runtime.TreatCycleStart == nil then
        -- First hour has no budget yet: start measuring honey from script start.
        Runtime.TreatCycleStart = now
        Runtime.TreatCycleBase = Runtime.HoneyRateTotal
        return
    end
    if now - Runtime.TreatCycleStart < cycleSeconds then return end
    local earned = math.max(0, Runtime.HoneyRateTotal - (Runtime.TreatCycleBase or 0))
    local percent = math.clamp(tonumber(Config.TreatBudgetPercent) or 10, 0, 100)
    Runtime.TreatCycleBudget = earned * percent / 100
    Runtime.TreatCycleBoughtHoney = 0
    Runtime.TreatCycleBase = Runtime.HoneyRateTotal
    Runtime.TreatCycleStart = now
    setStatus("Treat bee", string.format("New cycle: budget %s honey (%d%% of earned honey)",
        formatNumber(Runtime.TreatCycleBudget), percent))
end

-- Treats earmarked by pending quest-feed deficits: bee leveling must leave
-- this many in stock or the quest worker starves behind it.
local function questTreatReserve(treatKey)
    local reserve = 0
    for _, entry in pairs(Runtime.QuestFeedDeficit or {}) do
        if entry and entry.TreatKey == treatKey and tonumber(entry.Missing) then
            reserve += entry.Missing
        end
    end
    return reserve
end

-- Craft earmark: while the material planner is farming a food for a recipe,
-- quest feeding must not eat it. Self-expiring so a goal that stopped being
-- worked on cannot lock the quest worker out for the rest of the session.
function Runtime.MaterialCraftReserve(key)
    local action = Runtime.MaterialFarmAction
    if not action or action.Kind ~= "farm" then return 0 end
    if os.clock() - (Runtime.MaterialFarmActionAt or 0) > 120 then return 0 end
    local canonical = MaterialSystem.Canonical(key)
    if MaterialSystem.Canonical(action.Material) ~= canonical then return 0 end
    local owned = MaterialSystem.Amount(canonical, MaterialSystem.Stats(false))
    return math.max(0, (tonumber(action.Required) or 0) - owned)
end

function Runtime.BuyTreatsForCycle()
    local unitCost = math.max(1, tonumber(Config.TreatHoneyCost) or 10)
    local budget = Runtime.TreatCycleBudget or 0
    local boughtHoney = Runtime.TreatCycleBoughtHoney or 0
    local remainingHoney = budget - boughtHoney
    if remainingHoney < unitCost then
        setStatus("Treat bee", string.format("Hourly budget used (%s/%s honey) - wait for next hour",
            formatNumber(boughtHoney), formatNumber(budget)))
        return 0
    end
    local purchaseKey = "Eggs:Treat"
    if (Runtime.PurchaseRetryAt[purchaseKey] or 0) > os.clock() then return 0 end
    Runtime.PurchaseRetryAt[purchaseKey] = os.clock() + 2
    -- Buy in big chunks (package Amount - same mechanism as shop "Treat x100"
    -- items) to spend the budget fast instead of trickling one by one.
    local affordable = math.floor(remainingHoney / unitCost)
    local chunk = math.min(affordable, math.max(1, math.floor(tonumber(Config.TreatBuyChunk) or 100)))
    -- Wallet gate: with honey below the chunk price the server just denies the
    -- purchase and this loop would spam ~11 denied remotes every pass.
    local honeyNow = liveCoreValue("Honey")
    if honeyNow and honeyNow < chunk * unitCost then
        setStatus("Treat bee", string.format("Honey %s below %s treat price - farming",
            formatNumber(honeyNow), formatNumber(chunk * unitCost)))
        return 0
    end
    setStatus("Treat bee", string.format("Buy %d treats | budget %s/%s honey",
        chunk, formatNumber(boughtHoney), formatNumber(budget)))
    -- CONFIRM RACE FIX: cached stats co the la PRE-purchase snapshot (worker
    -- khac refresh lien tuc + RetrievePlayerStats in-flight) -> gained=0 du
    -- chunk da landed → mua don le them (mat that) + khong charge budget.
    -- Zero con tro truoc khi doc baseline = ep refresh that.
    Runtime.LastStatsRefresh = 0
    local treatsBefore = treatStock(MaterialSystem.Stats(false))
    -- HONEY DELTA thay vi gained * unitCost guess: gia server that khac
    -- TreatHoneyCost thi budget "10% earned" sai lech moi cycle.
    local honeyBefore = liveCoreValue("Honey")
    local ok, result = remoteCall("ItemPackageEvent", "Purchase",
        {Category = "Eggs", Type = "Treat", Amount = chunk})
    task.wait(0.5)
    -- Blocking refresh (forced): purchase phai duoc confirm bang delta THAT.
    Runtime.LastStatsRefresh = 0
    MaterialSystem.Stats(true)
    local treatsAfter = treatStock(MaterialSystem.Stats(false))
    local honeyAfter = liveCoreValue("Honey")
    local gained = treatsAfter - treatsBefore
    if gained > 0 then
        -- 0 la truthy trong Lua: "delta and math.max(0,delta) or fallback"
        -- khong bao gio fallback khi delta=0 -> budget khong bi charge.
        -- Dung if/else ro rang; delta khong doc duoc thi uoc theo gia config.
        local spent
        if honeyBefore and honeyAfter and honeyBefore > honeyAfter then
            spent = honeyBefore - honeyAfter
        else
            spent = gained * unitCost
        end
        Runtime.TreatCycleBoughtHoney = boughtHoney + spent
        Runtime.PurchaseRetryAt[purchaseKey] = nil
        return gained
    end
    -- Server rejected the chunk purchase: fall back to single buys (max 10/pass),
    -- BREAK ngay khi khong xac nhan duoc don dau tien (denied spam vinh vien).
    local bought = 0
    for _ = 1, math.min(chunk, 10) do
        local okOne = remoteCall("ItemPackageEvent", "Purchase",
            {Category = "Eggs", Type = "Treat", Amount = 1})
        if not okOne then break end
        task.wait(0.3)
        Runtime.LastStatsRefresh = 0
        MaterialSystem.Stats(true)
        local singleGained = treatStock(MaterialSystem.Stats(false)) - treatsAfter - bought
        if singleGained <= 0 then break end -- denied: dung, khong spam tiep
        bought += 1
    end
    if bought > 0 then
        local honeyNow2 = liveCoreValue("Honey")
        local spent
        if honeyBefore and honeyNow2 and honeyBefore > honeyNow2 then
            spent = honeyBefore - honeyNow2
        else
            spent = bought * unitCost
        end
        Runtime.TreatCycleBoughtHoney = boughtHoney + spent
        Runtime.PurchaseRetryAt[purchaseKey] = nil
        return bought
    end
    return 0
end

function Runtime.TreatLowestBee()
    if Runtime.TreatBusy or Runtime.QuestFeedBusy or Runtime.MeteorPriorityActive then return false end
    Runtime.UpdateHoneyRate()
    Runtime.TreatCycleRollover()

    -- Scan the hive: read each bee's level, sort ascending.
    local cells = {}
    for _, entry in ipairs(hiveBeeCells()) do
        if beeTypePresent(entry.Type) and not entry.Locked then
            local level = Runtime.HiveBeeLevel(entry)
            if level then table.insert(cells, {Cell = entry, Level = level}) end
        end
    end
    if #cells < 2 then return false end
    table.sort(cells, function(a, b) return a.Level < b.Level end)
    local lowest = cells[1]
    local highest = cells[#cells]

    local target, targetLevel, focusMode
    if lowest.Level < highest.Level then
        -- A lowest bee exists: feed it (classic mode), clear any stale focus.
        Runtime.TreatFocusKey = nil
        target, targetLevel, focusMode = lowest.Cell, lowest.Level, false
    else
        -- Hive fully equal: focus one random bee and keep it until it LEVELS
        -- UP, then switch - the system never idles. After the focused bee
        -- levels up, the hive is uneven again and later passes equalize it.
        focusMode = true
        local focus
        if Runtime.TreatFocusKey then
            for _, item in ipairs(cells) do
                if hiveCellKey(item.Cell.X, item.Cell.Y) == Runtime.TreatFocusKey then
                    focus = item
                    break
                end
            end
        end
        if focus and focus.Level > (Runtime.TreatFocusLevel or focus.Level) then
            -- Focused bee just leveled: hand control back to equalize mode.
            Runtime.TreatFocusKey = nil
            return false
        end
        if not focus then
            focus = cells[math.random(1, #cells)]
            Runtime.TreatFocusKey = hiveCellKey(focus.Cell.X, focus.Cell.Y)
            Runtime.TreatFocusLevel = focus.Level
        end
        target, targetLevel = focus.Cell, focus.Level
    end

    Runtime.TreatBusy = true
    local handled = false
    -- Pending quest feed outranks bee leveling: never dip into the treats the
    -- quest worker is still waiting for.
    local reserve = questTreatReserve("Treat")
    local treats = treatStock(MaterialSystem.Stats(false))
    if reserve > 0 and treats <= reserve then
        Runtime.TreatBusy = false
        return false
    end
    if treats <= 0 then treats = Runtime.BuyTreatsForCycle() end
    if treats > 0 then
        -- Feed everything ABOVE the quest reserve in a single remote call.
        local batch = reserve > 0 and (treats - reserve) or treats
        if batch <= 0 then
            Runtime.TreatBusy = false
            return false
        end
        setStatus("Treat bee", focusMode
            and string.format("Focus feed %d treats | %s lv.%d | hive equal, keep until level up",
                batch, target.Type, targetLevel)
            or string.format("Feed %d treats | %s lv.%d | lowest in hive",
                batch, target.Type, targetLevel))
        local ok, remaining, success, honeycomb, discoveredBees, eggUses = remoteCall(
            "ConstructHiveCellFromEgg", target.X, target.Y, "Treat", batch)
        applyHatchResponse("Treat", remaining, success, honeycomb, discoveredBees, eggUses)
        task.wait(0.4)
        task.defer(function() MaterialSystem.Stats(true) end)
        handled = ok
    end
    Runtime.TreatBusy = false
    return handled
end

-- Read a mob's level (Vicious/Werewolf...): a Level value on the model, or
-- "Lv. X" in the name / health-bar BillboardGui.
function Runtime.MobLevel(mob)
    if not mob then return nil end
    for _, name in ipairs({"Level", "MobLevel", "MonsterLevel"}) do
        local value = mob:FindFirstChild(name)
        if value and value:IsA("ValueBase") and tonumber(value.Value) then
            return tonumber(value.Value)
        end
    end
    local levelInName = tostring(mob.Name):match("[Ll][Vv]%.?%s*(%d+)")
    if levelInName then return tonumber(levelInName) end
    for _, descendant in ipairs(mob:GetDescendants()) do
        if descendant:IsA("TextLabel") then
            local level = tostring(descendant.Text):match("[Ll][Vv]%.?%s*(%d+)")
            if level then return tonumber(level) end
        end
    end
    return nil
end

-- Average level of every bee in the hive (reuses the treat level reader).
function Runtime.HiveAverageLevel()
    local total, count = 0, 0
    for _, entry in ipairs(hiveBeeCells()) do
        if beeTypePresent(entry.Type) then
            local level = Runtime.HiveBeeLevel(entry)
            if level then
                total += level
                count += 1
            end
        end
    end
    if count <= 0 then return nil end
    return total / count
end

-- Amulet engine ---------------------------------------------------------------
-- The server offers new amulets via LocalAmuletEvent. The Accept signature was
-- verified from a real remote: ClientAcceptAmulet:FireServer(type, name, statsString)
-- with statsString like "\n+48% Convert Rate\n+1% Critical Chance...". Compare
-- EACH STAT against the equipped amulet of the same type (no made-up weights):
-- replace only on a strict win - no stat worse and at least one
-- stat better; otherwise (mixed or identical) -> keep.
function Runtime.ParseAmuletStats(text)
    -- Pattern chuan cua atlas: bat ca "+48%", "-3%", "x1.5" va "+Passive:".
    -- Parser "+"-only cu bo lot stat am/multiplier/passive -> amulet kem hon
    -- van bi accept. Chuan hoa moi gia tri ve bonus fraction (x1.5 = 0.5,
    -- +48% = 0.48) de so sanh cung thang do.
    local plain = tostring(text or ""):gsub("<br%s*/?>", "\n"):gsub("<[^>]*>", "")
        :gsub("&nbsp;", " ")
    local stats, passives, complete = {}, {}, true
    for line in plain:gmatch("[^\r\n]+") do
        line = line:gsub(",", "")
        local passive = line:match("^%s*%+?Passive:%s*(.+)$")
        if passive then
            passives[passive:gsub("%s+$", "")] = true
        else
            local value, percent, name = line:match("^%s*([x+%-]?%d+%.?%d*)(%%?)%s+(.+)")
            if value and name then
                local sign = value:sub(1, 1)
                local number = tonumber(value:match("%d+%.?%d*")) or 0
                if sign == "-" then number = -number end
                if sign == "x" then number = number - 1 end
                if percent == "%" then number = number / 100 end
                local label = name:gsub("^%s+", ""):gsub("%s+$", "")
                local key = string.lower(label)
                local entry = stats[key] or {Value = 0, Name = label}
                entry.Value += number
                stats[key] = entry
            elseif line:find("%S") then
                complete = false
            end
        end
    end
    return stats, passives, complete
end

-- Compare stat by stat: returns (betterCount, worseCount, notes, newComplete,
-- oldComplete). A new stat the old one lacks = better; an old stat missing
-- from the new one = worse. Passive: gained = better, lost = worse.
function Runtime.CompareAmuletStats(newText, oldText)
    local newStats, newPassives, newComplete = Runtime.ParseAmuletStats(newText)
    local oldStats, oldPassives, oldComplete = Runtime.ParseAmuletStats(oldText)
    local better, worse = 0, 0
    local notes = {}
    local function note(text)
        if #notes < 4 then table.insert(notes, text) end
    end
    for key, stat in pairs(newStats) do
        local oldValue = oldStats[key] and oldStats[key].Value or 0
        if stat.Value > oldValue + 1e-9 then
            better += 1
            note(string.format("%s: %g -> %g", key, oldValue, stat.Value))
        elseif stat.Value < oldValue - 1e-9 then
            worse += 1
            note(string.format("%s: %g -> %g", key, oldValue, stat.Value))
        end
    end
    for key, stat in pairs(oldStats) do
        if not newStats[key] then
            worse += 1
            note(string.format("%s: %g -> mat", key, stat.Value))
        end
    end
    for passive in pairs(newPassives) do
        if not oldPassives[passive] then
            better += 1
            note("+Passive " .. passive)
        end
    end
    for passive in pairs(oldPassives) do
        if not newPassives[passive] then
            worse += 1
            note("-Passive " .. passive)
        end
    end
    return better, worse, notes, newComplete, oldComplete
end

-- Find the equipped same-type amulet stats inside PlayerStats. The layout is
-- unverified, so scan defensively: Amulets[type] = {Name, Stats},
-- entries with Type/Name containing "Amulet", or an amulet key holding raw stats text.
function Runtime.EquippedAmuletStatsText(amuletType)
    local stats = MaterialSystem.Stats(false)
    local wanted = string.lower(tostring(amuletType or "")):gsub("[^%w]", "")
    local visited = {}
    local function scanEntry(entry)
        if type(entry) ~= "table" then return nil end
        local text = entry.Stats or entry.Text or entry.Description or entry.StatsText
        if type(text) == "string" and (text:find("+", 1, true)
            or text:find("Passive:", 1, true) or text:find("%-%d") or text:find("x%d")) then
            local name = tostring(entry.Name or entry.AmuletName or "")
            local entryType = string.lower(tostring(entry.Type or entry.AmuletType or "")):gsub("[^%w]", "")
            if wanted == "" or entryType == wanted or name:lower():find(wanted, 1, true) then
                return text
            end
        end
        return nil
    end
    local function scan(value)
        if type(value) ~= "table" or visited[value] then return nil end
        visited[value] = true
        for key, child in pairs(value) do
            local normalizedKey = string.lower(tostring(key)):gsub("[^%w]", "")
            -- key matching the amulet type (e.g. Amulets.Ant) or a key containing "amulet"
            if type(child) == "table" then
                if wanted ~= "" and (normalizedKey == wanted or tostring(key):lower():find(wanted, 1, true)) then
                    local direct = scanEntry(child)
                    if direct then return direct end
                end
                if normalizedKey:find("amulet", 1, true) then
                    local direct = scanEntry(child)
                    if direct then return direct end
                end
                local nested = scan(child)
                if nested then return nested end
            elseif type(child) == "string" and normalizedKey:find("amulet", 1, true)
                and (child:find("+", 1, true) or child:find("Passive:", 1, true)
                    or child:find("%-%d") or child:find("x%d")) then
                return child
            end
        end
        return nil
    end
    return scan(stats)
end

function Runtime.HandleAmuletOffer(...)
    if not Config.AutoCompareAmulets then return end
    local args = table.pack(...)

    -- Parse the offer: 3 strings (type, name, stats) or a table payload.
    local amuletType, amuletName, statsText
    local strings = {}
    for i = 1, args.n do
        if type(args[i]) == "string" then table.insert(strings, args[i]) end
    end
    for _, text in ipairs(strings) do
        -- Offer co the chi toan stat am/multiplier/passive (khong co "+").
        if (text:find("+", 1, true) or text:find("Passive:", 1, true)
            or text:find("%-%d") or text:find("x%d")) and not statsText then
            statsText = text
        end
    end
    for _, text in ipairs(strings) do
        if text ~= statsText then
            if string.lower(text):find("amulet", 1, true) and not amuletName then
                amuletName = text
            elseif not amuletType then
                amuletType = text
            end
        end
    end
    if not statsText then
        for i = 1, args.n do
            if type(args[i]) == "table" then
                local payload = args[i]
                amuletType = amuletType or payload.Type or payload.AmuletType or payload.Category
                amuletName = amuletName or payload.Name or payload.AmuletName
                statsText = statsText or payload.Stats or payload.Text or payload.Description
                if type(statsText) == "table" then
                    -- Structured stat list (no "+X%" string anywhere): rebuild
                    -- the "+N Name" text the comparer expects. Entry shapes
                    -- seen across builds: {Stat/Name/Key, Value/Amount/Mult}.
                    local parts = {}
                    for _, entry in ipairs(statsText) do
                        if type(entry) == "string" then
                            table.insert(parts, entry)
                        elseif type(entry) == "table" then
                            local label = tostring(entry.Stat or entry.Name or entry.Key or "")
                            local value = tonumber(entry.Value or entry.Amount or entry.Mult
                                or entry.Multiplier or entry.Bonus)
                            if label ~= "" and value then
                                table.insert(parts, string.format("+%g %s", value, label))
                            end
                        end
                    end
                    statsText = #parts > 0 and table.concat(parts, ", ") or nil
                end
            end
        end
    end
    if not statsText then
        -- Ground-truth capture: dump the raw offer ONCE per session so the
        -- parser can be locked to the live shape (silent drops were the whole
        -- "amulet not working" symptom).
        if not Runtime.AmuletPayloadDumped then
            Runtime.AmuletPayloadDumped = true
            local pieces = {}
            for i = 1, math.min(args.n, 4) do
                pieces[i] = typeof(args[i]) == "table" and "{table}"
                    or tostring(args[i]):sub(1, 80)
            end
            warn("[BSS Kaitun] Amulet offer UNPARSED (args: " .. table.concat(pieces, " | ") .. ")")
            for i = 1, args.n do
                if type(args[i]) == "table" then
                    for key, child in pairs(args[i]) do
                        warn(string.format("[BSS Kaitun]   offer[%s].%s = %s",
                            i, tostring(key), type(child) == "table" and "{table}" or tostring(child):sub(1, 60)))
                    end
                end
            end
        end
        return
    end

    -- 3-arg signature da verify (type, name, statsString): type nil + name nil
    -- = server chac chan reject + offer treo vinh vien (GUI poller bi cam khi
    -- remote ton tai) -> bo qua luot nay, dump payload cho recon.
    if amuletType == nil and amuletName == nil then
        if not Runtime.AmuletNilTypeDumped then
            Runtime.AmuletNilTypeDumped = true
            warn("[BSS Kaitun] Amulet offer khong parse duoc type/name - bo qua (xem payload dump)")
        end
        return
    end

    local currentText = Runtime.EquippedAmuletStatsText(amuletType)
    local accept = true
    local detail = "no amulet of this type yet"
    if currentText then
        if Config.AmuletKeepOld then
            -- KEEP-OLD policy: never lose the equipped amulet of this type to
            -- an offer, no matter how good it looks (comparison skipped).
            accept = false
            detail = "keep-old policy"
        else
            local better, worse, notes, newComplete, oldComplete =
                Runtime.CompareAmuletStats(statsText, currentText)
            if not newComplete or not oldComplete then
                -- Khong doc du toan bo stat -> khong dam bao replace an toan.
                accept = false
                detail = "stat text khong doc du - giu cu"
            else
                accept = worse <= 0 and better > 0
                detail = string.format("%d stat(s) better, %d worse%s", better, worse,
                    #notes > 0 and (" | " .. table.concat(notes, ", ")) or "")
            end
        end
    end
    setStatus("Amulet", string.format("%s %s | %s",
        accept and "REPLACE" or "KEEP", tostring(amuletName or "?"), detail))
    Runtime.AmuletRemoteAt = os.clock()
    task.wait(0.3)
    remoteCall(accept and "ClientAcceptAmulet" or "ClientRejectAmulet",
        amuletType, amuletName, statsText)
    task.defer(function() MaterialSystem.Stats(true) end)
end

local amuletOfferRemote = Events:FindFirstChild("LocalAmuletEvent")
if amuletOfferRemote and amuletOfferRemote:IsA("RemoteEvent") then
    connect(amuletOfferRemote.OnClientEvent, function(...)
        local ok, err = xpcall(Runtime.HandleAmuletOffer, debug.traceback, ...)
        if not ok then reportError("Amulet", err) end
    end)
    warn("[BSS Kaitun] Auto amulet armed (remote listener + GUI fallback)")
else
    warn("[BSS Kaitun] LocalAmuletEvent not found - GUI fallback only")
end
-- Diagnostic-only listener: ServerOfferReward may be the real offer channel on
-- some servers. It is LOGGED, never answered - learning the shape without the
-- risk of double-accepting an offer LocalAmuletEvent already handled.
do
    local rewardRemote = Events:FindFirstChild("ServerOfferReward")
    if rewardRemote and rewardRemote:IsA("RemoteEvent") then
        connect(rewardRemote.OnClientEvent, function(...)
            if Runtime.AmuletRewardDumped or not Config.AutoCompareAmulets then return end
            -- "InitChar" = broadcast khoi tao nhan vat cua server (payload
            -- first arg la user-id string) - KHONG phai amulet, bo qua im.
            local firstArg = select(1, ...)
            if tostring(firstArg) == "InitChar" then return end
            Runtime.AmuletRewardDumped = true
            local pieces = {}
            for i = 1, math.min(select("#", ...), 4) do
                local value = select(i, ...)
                pieces[i] = typeof(value) == "table" and "{table}" or tostring(value):sub(1, 80)
            end
            warn("[BSS Kaitun] ServerOfferReward payload (log-only): " .. table.concat(pieces, " | "))
        end)
    end
end

-- GUI fallback: some servers drive the amulet offer purely through the GUI, so
-- also poll PlayerGui for the comparison menu. Reads the game's own green/red
-- stat coloring (green = better, red = worse - zero guesswork) and clicks the
-- game's own Accept/Decline button, which fires the correct remotes itself.
local AMULET_ACCEPT_WORDS = {"accept", "take", "equip", "replace", "confirm"}
local AMULET_DECLINE_WORDS = {"decline", "keep", "cancel", "discard", "current"}

function Runtime.IsAmuletGui(object)
    local cursor, depth = object, 0
    while cursor and cursor ~= Player and depth < 12 do
        if string.lower(cursor.Name):find("amulet", 1, true) then return true end
        cursor = cursor.Parent
        depth += 1
    end
    return false
end

function Runtime.HandleAmuletGui()
    if not Config.AutoCompareAmulets then return false end
    -- Yield while the remote path just answered the same offer.
    if os.clock() - (Runtime.AmuletRemoteAt or 0) < 3 then return false end
    local now = os.clock()
    if now - (Runtime.AmuletGuiAt or 0) < 1.5 then return false end
    local playerGui = Player:FindFirstChildOfClass("PlayerGui")
    if not playerGui then return false end

    -- PRE-FILTER (2 cap, ~50-100 nodes thay vi GetDescendants 2-5k): deep
    -- scan chi chay khi ton tai container ten chua "amulet" o cap 1-2;
    -- steady state = chi re-probe nhe.
    local hasAmuletContainer = false
    for _, screen in ipairs(playerGui:GetChildren()) do
        if string.lower(screen.Name):find("amulet", 1, true) then
            hasAmuletContainer = true
            break
        end
        if screen:IsA("ScreenGui") or screen:IsA("Frame") or screen:IsA("Folder") then
            for _, child in ipairs(screen:GetChildren()) do
                if string.lower(child.Name):find("amulet", 1, true) then
                    hasAmuletContainer = true
                    break
                end
            end
            if hasAmuletContainer then break end
        end
    end
    if not hasAmuletContainer then return false end

    local statLabels, acceptButton, declineButton, titleText = {}, nil, nil, nil
    for _, object in ipairs(playerGui:GetDescendants()) do
        if Runtime.IsAmuletGui(object) then
            if object:IsA("TextLabel") and MaterialSystem.GuiVisible(object) then
                local text = tostring(object.Text)
                -- find("%d", 1, true) la tim chuoi literal "%d" (khong bao gio
                -- match) -> statLabels luon rong, amulet khong bao gio duoc so sanh.
                -- Stat AM (vd "-3% Capacity") khong co "+" - phai bat ca "-"
                -- neu khong amulet co stat do van bi accept.
                if (text:find("+", 1, true) or text:find("-", 1, true)) and text:find("%d") then
                    table.insert(statLabels, object)
                elseif not titleText and #text > 3 then
                    titleText = text
                end
            elseif object:IsA("TextButton") and MaterialSystem.GuiVisible(object) then
                local label = string.lower(tostring(object.Text)):gsub("[^%w]", "")
                if not acceptButton then
                    for _, word in ipairs(AMULET_ACCEPT_WORDS) do
                        if label:find(word, 1, true) then acceptButton = object break end
                    end
                end
                if not declineButton then
                    for _, word in ipairs(AMULET_DECLINE_WORDS) do
                        if label:find(word, 1, true) then declineButton = object break end
                    end
                end
            end
        end
    end

    if not acceptButton and not declineButton then
        Runtime.AmuletGuiAttempts = 0
        return false
    end

    -- Replace only when nothing is red and at least one stat is green.
    local green, red = 0, 0
    for _, label in ipairs(statLabels) do
        local color = label.TextColor3
        if color then
            if color.G > color.R + 0.2 and color.G > 0.45 then green += 1
            elseif color.R > color.G + 0.2 and color.R > 0.45 then red += 1 end
        end
    end
    local accept
    if red > 0 then
        accept = false
    elseif green > 0 then
        -- KEEP-OLD policy outranks the green/red comparison: the equipped
        -- amulet of this type is never traded away via the GUI either.
        accept = not (Config.AmuletKeepOld
            and Runtime.EquippedAmuletStatsText(nil) ~= nil)
    else
        -- No colored stats: accept only when no amulet of that kind is on.
        accept = Runtime.EquippedAmuletStatsText(nil) == nil
    end

    Runtime.AmuletGuiAt = now
    Runtime.AmuletGuiAttempts = (Runtime.AmuletGuiAttempts or 0) + 1
    if Runtime.AmuletGuiAttempts > 6 then return false end
    -- Chi click nut DUNG CHIEU: keep-old/decline ma chi co nut accept thi
    -- tuyet doi khong bam (bam nham = mat amulet dang doi theo policy).
    local button = accept and acceptButton or declineButton
    if not button then return false end
    warn(string.format("[BSS Kaitun] Amulet GUI: %s | green=%d red=%d -> %s",
        tostring(titleText or "?"), green, red, accept and "REPLACE" or "KEEP"))
    setStatus("Amulet", string.format("%s %s | %d green %d red (gui)",
        accept and "REPLACE" or "KEEP", tostring(titleText or "?"), green, red))
    MaterialSystem.ActivateButton(button)
    return true
end

-- GUI fallback for amulet offers: only polled when the server does NOT deliver
-- offers through LocalAmuletEvent (a connected remote makes this full PlayerGui
-- scan per second pure waste).
task.spawn(function()
    while Runtime.Running do
        if Config.Enabled and Config.AutoCompareAmulets
            and not (amuletOfferRemote and amuletOfferRemote:IsA("RemoteEvent")) then
            local ok, err = xpcall(Runtime.HandleAmuletGui, debug.traceback)
            if not ok then reportError("AmuletGui", err) end
        end
        task.wait(1)
    end
end)

local function questWork(seconds)
    if not Config.AutoQuest then return false end
    if maintainBearQuests() then return true end
    local objectives = incompleteQuestObjectives(false) -- shared TTL snapshot
    -- Do not surface the first objective when it is locked; the UI only shows quests
    -- the scheduler is actually working on.
    Runtime.CurrentQuest = ""
    Runtime.QuestCurrentField = ""
    -- Drop Black Bear objectives once the Diamond Egg rule says stop (e.g. an
    -- already-accepted later quest on an account that passed the line before).
    if Config.BlackBearStopAfterQuest
        and (Runtime.BlackBearStopped or Runtime.BlackBearStopState() == "past") then
        local filtered = {}
        for _, objective in ipairs(objectives) do
            if objective.NPC ~= "Black Bear" then table.insert(filtered, objective) end
        end
        objectives = filtered
    end
    -- Feed treat / use Royal Jelly moved to a BACKGROUND worker (remote-only,
    -- no movement needed): questWork no longer blocks on inventory checks, so
    -- the character keeps farm-moving while feeds happen off-thread.
    local plan = chooseQuestField(objectives)
    -- NPC khong co trong priority list (999) phai KHONG cut-in-line: coi nhu
    -- hang duoi cung (math.huge) thay vi 999 > moi rank thuc.
    local planRank = plan and (plan.NPCRank == 999 and math.huge or plan.NPCRank) or math.huge
    -- Mob objectives also respect NPC order (the SAME dynamic order the field
    -- plan uses, or the two rank systems would disagree). E.g. when Science
    -- has a farmable objective, out-of-order jobs must not cut in line.
    for rank, npcName in ipairs(questNpcPriority()) do
        if rank > planRank then break end
        for _, objective in ipairs(objectives) do
            if objective.NPC == npcName and objective.Task
                and tostring(objective.Task.Type) == "Defeat Monsters" then
                local _, attempted = Runtime.FarmQuestMob(objective, Config.QuestMobFightTimeout)
                if attempted then return true end
            end
        end
    end
    -- Blocked on a kill-mob cooldown (typical Polar Bear flow): camp Pine Tree
    -- Forest and farm while waiting; FarmQuestMob grabs the mob the moment its
    -- spawner is ready, then maintainBearQuests turns the quest in at the bear.
    -- Only reached when there is NO other quest plan left (a lower-rank pollen
    -- plan outranks camping, otherwise it starves for the whole mob cooldown).
    if not plan and Config.AutoQuestMobs and fieldUnlocked("Pine Tree Forest") then
        for _, objective in ipairs(objectives) do
            if objective.Task and tostring(objective.Task.Type) == "Defeat Monsters" then
                local campField = findField("Pine Tree Forest")
                if campField then
                    Runtime.CurrentQuest = objective.Quest
                    Runtime.QuestFarming = true
                    local ok = farmStep(seconds or Config.QuestFarmSeconds, campField,
                        "Waiting for mob", "Pine Tree Forest | mob cooldown")
                    Runtime.QuestFarming = false
                    return ok
                end
            end
        end
    end
    -- Boost awareness: while a field booster is active, farm the boost field
    -- when it advances at least one objective - quest progress AND x2+ pollen
    -- in the same pass instead of ignoring the boost (pollen totals are the
    -- scarce resource early game).
    if plan and Config.BoostedQuestFarm ~= false
        and Runtime.BoostedField and os.clock() < (Runtime.BoostedFieldUntil or 0)
        and fieldUnlocked(Runtime.BoostedField) and plan.Name ~= Runtime.BoostedField then
        for _, objective in ipairs(objectives) do
            if fieldAdvancesObjective(Runtime.BoostedField, objective) then
                plan = {
                    Name = Runtime.BoostedField,
                    Score = plan.Score + 50,
                    Objectives = plan.Objectives,
                    Explicit = plan.Explicit,
                    NPCRank = plan.NPCRank,
                    PrimaryObjective = plan.PrimaryObjective,
                }
                break
            end
        end
    end
    if not plan then return false end
    local field = findField(plan.Name)
    if not field or not fieldUnlocked(plan.Name) then return false end
    local first = plan.PrimaryObjective or plan.Objectives[1]
    Runtime.CurrentQuest = first and first.Quest or Runtime.CurrentQuest
    Runtime.QuestCurrentField = plan.Name
    Runtime.QuestFarming = true
    local detail = string.format("%s | %s | %d objective", Runtime.CurrentQuest, plan.Name, #plan.Objectives)
    local ok = farmStep(seconds or Config.QuestFarmSeconds, field, "Farm quest", detail)
    Runtime.QuestFarming = false
    return ok
end

-- Leaves and Sparkles are markers attached to real flower tiles. They are
-- handled as short scheduler jobs so they never fight the quest/farm mover.
local function nearestFlowerEffect()
    if os.clock() - Runtime.LastSpecialEffectScan < Config.SpecialEffectScanInterval then return nil end
    Runtime.LastSpecialEffectScan = os.clock()
    local flowers = workspace:FindFirstChild("Flowers")
    local _, _, root = getCharacter(1)
    if not flowers or not root then return nil end
    -- Leaves are opportunistic field work: never leave the field the player is
    -- currently standing in just because a LeafBurst spawned elsewhere.
    local playerField = flowerFieldAtPosition(root.Position, 0)

    -- INDEX-FIRST (detector hub): tile da duoc danh dau Sparkles/LeafBurst qua
    -- DescendantAdded event — khong FindFirstChild per tile nua (1-2k tiles
    -- x 2 lookups moi giay la chi phi cu). Loc cung logic voi legacy scan.
    local indexBest, indexBestDistance, indexBestKind, indexBestField
    local indexHits = 0
    for flower, kind in pairs(Runtime.FlowerEffectIndex) do
        if flower.Parent then
            indexHits += 1
            if (Runtime.FlowerEffectCooldown[flower] or 0) <= os.clock() then
                local position = objectPosition(flower)
                local field = position and flowerFieldAtPosition(position, kind == "Leaves" and 0 or 8)
                local distance = position and (root.Position - position).Magnitude
                local allowedField = kind ~= "Leaves" or (playerField and field == playerField)
                if allowedField and field and fieldUnlocked(field.Name)
                    and distance and distance <= Config.SpecialEffectMaxDistance
                    and (not indexBestDistance or distance < indexBestDistance) then
                    indexBest, indexBestDistance, indexBestKind, indexBestField =
                        flower, distance, kind, field
                end
            end
        else
            Runtime.FlowerEffectIndex[flower] = nil
        end
    end
    if indexHits > 0 then
        return indexBest, indexBestKind, indexBestField
    end

    -- FALLBACK legacy scan (index chua kip populate — vua join/ua vua bat dau).
    local best, bestDistance, bestKind, bestField
    for _, flower in ipairs(flowers:GetChildren()) do
        local kind
        if Config.AutoFarmSparkles and flower:FindFirstChild("Sparkles") then kind = "Sparkles"
        elseif Config.AutoFarmLeaves and flower:FindFirstChild("LeafBurst") then kind = "Leaves" end
        if kind and (Runtime.FlowerEffectCooldown[flower] or 0) <= os.clock() then
            local position = objectPosition(flower)
            local field = position and flowerFieldAtPosition(position, kind == "Leaves" and 0 or 8)
            local distance = position and (root.Position - position).Magnitude
            local allowedField = kind ~= "Leaves" or (playerField and field == playerField)
            if allowedField and field and fieldUnlocked(field.Name)
                and distance and distance <= Config.SpecialEffectMaxDistance
                and (not bestDistance or distance < bestDistance) then
                best, bestDistance, bestKind, bestField = flower, distance, kind, field
            end
        end
    end
    return best, bestKind, bestField
end

local function farmFlowerEffect()
    local flower, kind, field = nearestFlowerEffect()
    if not flower then return false end
    local position = objectPosition(flower)
    if not position then return false end
    if kind == "Leaves" then
        local _, _, root = getCharacter(1)
        local playerField = root and flowerFieldAtPosition(root.Position, 0)
        if not playerField or playerField ~= field or not fieldContainsPosition(field, position, 0) then
            return false
        end
    end
    Runtime.FlowerEffectCooldown[flower] = os.clock() + 8
    Runtime.CurrentField = field.Name
    Runtime.Digging = true
    setStatus("Farm " .. kind, field.Name)
    local moved = tweenTo(CFrame.new(position + Vector3.new(0, 2.5, 0)), Config.TokenTweenSpeed, "FlowerEffect")
    if moved then
        task.wait(0.25)
        Runtime.DigOnce()
        task.wait(0.45)
        Runtime.DigOnce()
        if kind == "Sparkles" and Config.AutoTokens then sweepTokens(1.2, "SparklesToken") end
    end
    Runtime.Digging = false
    return moved
end

local function nearbyLiveMobs(field)
    -- ALL live mobs near the character (single pass), not just the first one:
    -- retreat planning must respect every mob, or it runs straight into one.
    local monsters = workspace:FindFirstChild("Monsters")
    local _, _, root = getCharacter(1)
    local list = {}
    if not monsters or not root then return list end
    for _, object in ipairs(monsters:GetChildren()) do
        local humanoid = object:FindFirstChildOfClass("Humanoid")
        local position = objectPosition(object)
        if humanoid and humanoid.Health > 0 and position
            and not mobIgnoredForFarm(object)
            and (root.Position - position).Magnitude <= Config.MobScanRadius
            and (not field or fieldContainsPosition(field, position, 15)) then
            table.insert(list, {Instance = object, Position = position})
        end
    end
    return list
end

-- When hit, retreat toward the field center if it is safe from EVERY mob.
-- Otherwise pick the candidate point with the largest minimum distance to all
-- mobs; a point inside any mob's danger zone is rejected outright. Returns nil
-- when nothing is safe: the caller then HOLDS POSITION instead of running
-- blindly through mobs (running through them is what caused deaths).
Runtime.FindMobEscapePosition = function(field, rootPosition, mobs)
    if not field or not rootPosition then return nil end
    local center = objectPosition(field)
    if field:IsA("BasePart") then
        center = (field.CFrame * CFrame.new(0, field.Size.Y / 2 + 3, 0)).Position
    end
    if not center then return nil end

    local safeDistance = math.max(8, tonumber(Config.MobThreatRadius) or 16) + 2
    local function minMobDistance(position)
        local best
        for _, mob in ipairs(mobs or {}) do
            local distance = (position - mob.Position).Magnitude
            if not best or distance < best then best = distance end
        end
        return best or math.huge
    end

    if (rootPosition - center).Magnitude > 4 and minMobDistance(center) >= safeDistance then
        return center
    end

    local best, bestScore
    for _ = 1, 10 do
        local candidate = fieldPoint(field)
        if candidate then
            local separation = minMobDistance(candidate)
            if separation >= safeDistance then
                local travel = (candidate - rootPosition).Magnitude
                local score = separation + math.min(travel, 20) * 0.3
                if not bestScore or score > bestScore then
                    best, bestScore = candidate, score
                end
            end
        end
    end
    return best
end

task.spawn(function()
    while Runtime.Running do
        local threatening = false
        local mobNear = false
        if Config.AvoidMob and Runtime.Digging and not Runtime.MeteorPriorityActive
            and not Runtime.MaterialCombat and Runtime.CurrentField ~= "" then
            local field = findField(Runtime.CurrentField)
            local _, humanoid, root = getCharacter(1)
            local damaged = false
            if humanoid then
                if Runtime.MobLastHumanoid ~= humanoid then
                    Runtime.MobLastHumanoid = humanoid
                    Runtime.MobLastHealth = humanoid.Health
                else
                    local previousHealth = tonumber(Runtime.MobLastHealth) or humanoid.Health
                    damaged = previousHealth - humanoid.Health
                        >= math.max(0.1, tonumber(Config.AvoidMobDamageThreshold) or 0.5)
                    Runtime.MobLastHealth = humanoid.Health
                end
            end
            local mobs = nearbyLiveMobs(field)
            -- Jump trigger = ANY mob inside the scan radius (mobs only connect
            -- while the character is grounded, so hopping starts early).
            -- Threat (retreat + farm pause) still requires the mob inside the
            -- small danger radius, so mob-heavy fields keep farming while hopping.
            local threatRadius = math.max(8, tonumber(Config.MobThreatRadius) or 16)
            -- Hop band: the dodge hop fires only when a mob is CLOSE (default
            -- 30). At the old 55-stud scan radius the character hopped with no
            -- mob anywhere near it (video feedback) - pure noise.
            local jumpRadius = math.max(threatRadius + 4, tonumber(Config.MobJumpRadius) or 30)
            local nearestDistance = nil
            if root then
                for _, mob in ipairs(mobs) do
                    local distance = (root.Position - mob.Position).Magnitude
                    if not nearestDistance or distance < nearestDistance then
                        nearestDistance = distance
                    end
                end
                mobNear = nearestDistance ~= nil
                    and nearestDistance <= jumpRadius
            end
            -- STANCE MODE (default): ANY live mob in the working field parks
            -- the bot - hold position and bounce (airborne = immune) until
            -- the field is clear. No farming mid-fight, no walking away.
            -- Non-stance mode keeps the active-danger rule instead (hold
            -- only inside the small active radius or right after a hit).
            if Config.AvoidMobStance then
                -- Stance OVERTIME cap + HYSTERESIS: mob nhap nhay 1 tick rong
                -- (mob A despawn truoc mob B spawn / detection miss) KHONG
                -- duoc reset timer 90s - chi clear sau khi list rong LIEN TUC
                -- 4s. Khong thi stance vien vien truoc mob bat tu.
                if #mobs > 0 then
                    Runtime.StanceSince = Runtime.StanceSince or os.clock()
                    Runtime.StanceEmptySince = nil
                else
                    Runtime.StanceEmptySince = Runtime.StanceEmptySince or os.clock()
                    if os.clock() - Runtime.StanceEmptySince >= 4 then
                        Runtime.StanceSince = nil
                    end
                end
                local stanceOvertime = Runtime.StanceSince ~= nil
                    and os.clock() - Runtime.StanceSince
                        >= math.max(30, tonumber(Config.AvoidMobStanceMaxSeconds) or 90)
                if not stanceOvertime then
                    threatening = #mobs > 0 and humanoid ~= nil and root ~= nil and not root.Anchored
                else
                    threatening = humanoid ~= nil and root ~= nil and not root.Anchored
                        and nearestDistance ~= nil
                        and nearestDistance <= math.max(6, tonumber(Config.MobActiveRadius) or 11)
                end
            else
                threatening = humanoid ~= nil and root ~= nil and not root.Anchored
                    and nearestDistance ~= nil
                    and (nearestDistance <= math.max(6, tonumber(Config.MobActiveRadius) or 11)
                        or (damaged and nearestDistance <= threatRadius))
            end
            -- While GLIDING the root is anchored, so the threat branch above can
            -- never run - without this, a glide path straight through a mob eats
            -- every hit. Cancel the glide (or an atlas-style physics flight -
            -- same rule, different mover) on damage: the mover is torn down and
            -- the normal jump-dodge/retreat takes over on the next tick.
            if damaged and nearestDistance ~= nil and nearestDistance <= threatRadius
                and humanoid ~= nil and root ~= nil
                and (root.Anchored or Runtime.FlightRoot ~= nil) then
                Runtime.Glide = nil
                releaseTweenRoot()
                Runtime.MobThreatUntil = os.clock()
                    + math.max(1, tonumber(Config.MobThreatHoldSeconds) or 4)
            end
            if threatening then
                -- Renew the hold while danger persists; farmStep pauses meanwhile.
                local now = os.clock()
                Runtime.MobThreatUntil = now + math.max(1, tonumber(Config.MobThreatHoldSeconds) or 4)
                Runtime.AvoidingMob = true
                -- Kill any in-flight glide/farm move: the retreat owns the character.
                if damaged then Runtime.Glide = nil end
                -- CAMP-DEADLOCK BREAKER: a stationary mob parked inside the
                -- threat band keeps `threatening` true forever, and the
                -- continuous bounce makes us immune so `damaged` NEVER fires
                -- the escape - the old bot stood in place bouncing until the
                -- mob died. Track how long the threat has persisted; past the
                -- camp threshold run the SAME default-speed nudge WITHOUT
                -- needing damage, then restart the window (a persistent
                -- follower gets kited out of the field nudge by nudge).
                Runtime.MobThreatSince = Runtime.MobThreatSince or now
                local camped = now - Runtime.MobThreatSince
                    >= math.max(1, tonumber(Config.AvoidMobCampEscapeSeconds) or 3)
                local relocateCooldown = math.max(0.5, tonumber(Config.AvoidMobRelocateCooldown) or 2.5)
                -- Stance mode: NO escape - the spec is to stand and bounce
                -- until the field clears, never walk away.
                if not Config.AvoidMobStance and (damaged or camped)
                    and now - (Runtime.MobLastDamageAt or -math.huge) >= relocateCooldown then
                    Runtime.MobLastDamageAt = now
                    Runtime.MobThreatSince = now
                    Runtime.TweenGeneration += 1
                    releaseTweenRoot()
                    -- Dodge at the GAME'S DEFAULT speed (drop the field move
                    -- boost): a short nudge just past the swing band looks and
                    -- plays like a real player dodging, and the continuous
                    -- bounce below carries the actual immunity meanwhile.
                    restoreFieldMoveSpeed()
                    local nearest = nil
                    for _, mob in ipairs(mobs) do
                        if not nearest or (root.Position - mob.Position).Magnitude
                            < (root.Position - nearest).Magnitude then
                            nearest = mob.Position
                        end
                    end
                    local escape = nil
                    if nearest then
                        local away = root.Position - nearest
                        if away.Magnitude > 0.5 then
                            escape = root.Position + away.Unit
                                * (threatRadius + math.max(4, tonumber(Config.AvoidMobNudgeStuds) or 6))
                        end
                    end
                    if escape and Runtime.SegmentThreat(root.Position, escape, 2) then
                        -- The nudge path crosses a second mob: full escape finder.
                        escape = Runtime.FindMobEscapePosition(field, root.Position, mobs)
                    end
                    if escape then
                        Runtime.MobRelocating = true
                        Runtime.MobRelocateTarget = escape
                        Runtime.MobRelocateUntil = now
                            + math.max(1.5, tonumber(Config.AvoidMobRelocateTimeout) or 4)
                        Runtime.MobHoldPosition = nil
                        humanoid:MoveTo(escape)
                        setStatus("Avoid mob", damaged and "Hit - nudging out at default speed"
                            or "Mob camping - walking out at default speed")
                    else
                        -- Nowhere safe: hold + bounce (airborne swings whiff).
                        Runtime.MobRelocating = false
                        Runtime.MobRelocateTarget = nil
                        Runtime.MobHoldPosition = root.Position
                        humanoid:Move(Vector3.zero, false)
                        humanoid:MoveTo(root.Position)
                        setStatus("Avoid mob", "Hit - no safe point, holding + bouncing")
                    end
                end

                if Runtime.MobRelocating and typeof(Runtime.MobRelocateTarget) == "Vector3" then
                    if (root.Position - Runtime.MobRelocateTarget).Magnitude
                        <= math.max(2, tonumber(Config.AvoidMobArrivalDistance) or 5)
                        or now >= Runtime.MobRelocateUntil then
                        Runtime.MobRelocating = false
                        Runtime.MobRelocateTarget = nil
                        Runtime.MobRelocateUntil = 0
                    else
                        -- Walk to the safe point; airborne hits miss (game mechanic).
                        humanoid:MoveTo(Runtime.MobRelocateTarget)
                    end
                end
                if not Runtime.MobRelocating then
                    -- Hold position while threatened.
                    Runtime.MobHoldPosition = Runtime.MobHoldPosition or root.Position
                    humanoid:Move(Vector3.zero, false)
                    humanoid:MoveTo(Runtime.MobHoldPosition)
                    if Config.AvoidMobStance and not Runtime.StanceAnnouncedAt then
                        Runtime.StanceAnnouncedAt = now
                        setStatus("Avoid mob", string.format(
                            "%d mob in %s - standing + bouncing until clear",
                            #mobs, tostring(field and field.Name or "?")))
                    end
                end
            elseif os.clock() >= (Runtime.MobThreatUntil or 0) then
                Runtime.AvoidingMob = false
                Runtime.MobHoldPosition = nil
                Runtime.MobRelocating = false
                Runtime.MobRelocateTarget = nil
                Runtime.MobRelocateUntil = 0
                Runtime.MobThreatSince = nil
                Runtime.StanceAnnouncedAt = nil
                Runtime.StanceSince = nil
            end
            -- Hop-free proximity response: a CLOSE mob (not yet threat-range)
            -- triggers a short backstep glide away from it. The threat branch
            -- above still handles real danger with retreat/hold.
            if mobNear and humanoid and root and not root.Anchored
                and not threatening and not Runtime.AvoidingMob
                and os.clock() >= (Runtime.NextMobBackstepAt or 0) then
                Runtime.NextMobBackstepAt = os.clock() + 1.5
                local nearest = nil
                for _, mob in ipairs(mobs) do
                    if not nearest or (root.Position - mob.Position).Magnitude
                        < (root.Position - nearest).Magnitude then
                        nearest = mob.Position
                    end
                end
                local away = root.Position
                    + (root.Position - (nearest or root.Position)).Unit * 10
                tweenTo(CFrame.new(away), Config.TokenTweenSpeed, "MobBackstep", nil, true)
            end
            -- Danger jump (game mechanic): mobs only connect hits while the
            -- character is GROUNDED, so while HOLDING under active threat the
            -- bot BOUNCES CONTINUOUSLY - Jump is re-asserted every grounded
            -- tick. EXCEPT while relocating: constant re-jumping kills the
            -- MoveTo's horizontal progress (the humanoid hops vertically in
            -- place), so an escaping character WALKS and only a HOLDING one
            -- bounces.
            if (threatening or Runtime.AvoidingMob) and humanoid and root
                and not root.Anchored and not Runtime.MobRelocating
                and humanoid.FloorMaterial ~= Enum.Material.Air then
                humanoid.Jump = true
            end
        else
            Runtime.AvoidingMob = false
            Runtime.MobHoldPosition = nil
            Runtime.MobRelocating = false
            Runtime.MobRelocateTarget = nil
            Runtime.MobRelocateUntil = 0
            Runtime.MobThreatSince = nil
            Runtime.StanceAnnouncedAt = nil
            Runtime.StanceSince = nil
            Runtime.MobLastHumanoid = nil
            Runtime.MobLastHealth = nil
        end
        -- CPU saver: tick at jump cadence while any mob is around, 0.25s otherwise.
        task.wait((threatening or mobNear)
            and math.max(0.08, tonumber(Config.MobJumpInterval) or 0.12) or 0.25)
    end
end)

local function hivePhase(hive)
    local phase = hive and hive:FindFirstChild("Phase")
    return phase and phase:IsA("ValueBase") and tostring(phase.Value) or ""
end

-- On Runtime, not a top-level local: the chunk is already at the Luau 200
-- local-register ceiling (see header).
function Runtime.ConvertPollenInner()
    if not Config.AutoConvert then return false end
    if Runtime.MeteorPriorityActive then return false end
    local hive, platform = findOwnedHive()
    if not hive then return false end
    local target = platform and (platform:FindFirstChild("Platform") or platform) or hive
    local position = objectPosition(target)
    if not position then return false end

    setStatus("Convert honey", "Tween to hive")
    if not tweenTo(CFrame.new(position + Vector3.new(0, 3, 0)), Config.TweenSpeed, "Convert") then return false end
    task.wait(0.25)
    if Runtime.MeteorPriorityActive then return false end
    -- CORESTATS MISSING GUARD: pollenRatio tra 0/0 khi CoreStats chua
    -- replicate (join/respawn/teleport) → ratio <= 0.01 lam convert bao
    -- "done" VOI DAY DAY → caller ping-pong tween hive ↔ farm. Bail out.
    local capacity = liveCoreValue("Capacity")
    if not capacity or capacity <= 0 then
        setStatus("Convert honey", "Capacity not replicated - retry later")
        return false
    end
    if hivePhase(hive) == "Idle" or hivePhase(hive) == "" then
        remoteCall("PlayerHiveCommand", "ToggleHoneyMaking")
    end

    local deadline = os.clock() + Config.ConvertTimeout
    local lastPollen = math.huge
    local lastProgress = os.clock()
    while Runtime.Running and Config.Enabled and not Runtime.MeteorPriorityActive and os.clock() < deadline do
        local ratio, pollen = pollenRatio()
        setStatus("Convert honey", formatNumber(pollen) .. " pollen left")
        if ratio <= Config.ConvertFinishPercent or pollen <= 0 then break end
        if pollen < lastPollen then
            lastPollen = pollen
            lastProgress = os.clock()
        elseif os.clock() - lastProgress > 8 and hivePhase(hive) ~= "Making" then
            -- Retry khi server khong DANG convert (Idle hoac Phase mat hanh)
            -- — gate cu chi dung "Idle" nen phase rơi mất = park 180s timeout
            -- moi pass.
            remoteCall("PlayerHiveCommand", "ToggleHoneyMaking")
            lastProgress = os.clock()
        end
        task.wait(0.5)
    end

    if Runtime.Running and Config.Enabled and not Runtime.MeteorPriorityActive
        and hivePhase(hive) ~= "" and hivePhase(hive) ~= "Idle" then
        remoteCall("PlayerHiveCommand", "ToggleHoneyMaking")
    end
    return select(1, pollenRatio()) <= Config.ConvertFinishPercent
end

-- Conversion owns the character for up to ConvertTimeout seconds. Anything that
-- tweens during that window (Wealth Clock, side jobs) pauses honey making, so
-- the pass burns its whole timeout without converting a single pollen.
local function convertPollen()
    if os.clock() < (Runtime.ConvertHoldUntil or 0) then return false end
    -- Planter harvest/claim dang giu mover: keo character khoi hive luc nay
    -- dot chay pass convert (timeout 180s + fail streak hold).
    if Runtime.PlanterBusy or Runtime.ViciousClaimBusy or Runtime.BossBusy
        or Runtime.HoneystormBusy or Runtime.PuffshroomBusy then return false end
    Runtime.Converting = true
    local ok, result = pcall(Runtime.ConvertPollenInner)
    Runtime.Converting = false
    if not ok then
        reportError("Convert", result)
        result = false
    end
    if result then
        Runtime.ConvertFailStreak = 0
    else
        Runtime.ConvertFailStreak = (Runtime.ConvertFailStreak or 0) + 1
        if Runtime.ConvertFailStreak >= 3 then
            -- Three dead passes in a row: stop re-tweening to a hive that will
            -- not convert and let quests/farming run for a minute instead.
            Runtime.ConvertHoldUntil = os.clock() + 60
            Runtime.ConvertFailStreak = 0
        end
    end
    return result
end

-- Material planner -----------------------------------------------------------
function MaterialSystem.OrderedKeys(map)
    local result, used = {}, {}
    for _, material in ipairs(MaterialSystem.Priority) do
        if map[material] ~= nil then
            table.insert(result, material)
            used[material] = true
        end
    end
    local remainder = {}
    for material in pairs(map) do
        if not used[material] then table.insert(remainder, material) end
    end
    table.sort(remainder)
    for _, material in ipairs(remainder) do table.insert(result, material) end
    return result
end

function MaterialSystem.Requirements(entry, stats)
    local requirements = deepCopy(entry and entry.Materials or {})
    local cached = entry and Runtime.MaterialRequirements[entry.Type]
    if type(cached) == "table" then
        merge(requirements, cached)
        return requirements
    end
    if okPackages and ItemPackages and entry and type(ItemPackages.GetCost) == "function" then
        local ok, cost = pcall(ItemPackages.GetCost, getPackage(entry), stats or MaterialSystem.Stats(false))
        if ok and type(cost) == "table" then
            local visited = {}
            local function scanCost(requirement)
                if type(requirement) ~= "table" or visited[requirement] then return end
                visited[requirement] = true
                local rawName = requirement.Type or requirement.Name or requirement.Item
                local category = string.lower(tostring(requirement.Category or rawName or ""))
                local amount = tonumber(requirement.Amount or requirement.Value or requirement.Cost
                    or requirement.Price or requirement.Quantity)
                if rawName and amount and amount > 0 and category ~= "honey" then
                    local material = MaterialSystem.Canonical(rawName)
                    requirements[material] = math.max(tonumber(requirements[material]) or 0, amount)
                end
                for _, child in pairs(requirement) do
                    if type(child) == "table" then scanCost(child) end
                end
            end
            scanCost(cost)
            Runtime.MaterialRequirements[entry.Type] = deepCopy(requirements)
        end
    end
    return requirements
end

function MaterialSystem.Deficits(entry, stats)
    local requirements = MaterialSystem.Requirements(entry, stats)
    local deficits = {}
    for material, required in pairs(requirements) do
        local canonical = MaterialSystem.Canonical(material)
        required = tonumber(required) or 0
        local owned = MaterialSystem.Amount(canonical, stats)
        if required > owned then
            deficits[canonical] = {Owned = owned, Required = required, Missing = required - owned}
        end
    end
    return deficits, requirements
end

-- =============================================================================
-- ITEM CATALOG (tab "Items"): liệt kê TẤT CẢ item trong game + mats owned/req.
-- Nguồn: workspace.Shops (ground truth) gộp curated milestones + Gear mats.
-- Mats req: Requirements (live ItemPackages.GetCost -> entry.Materials curated).
-- Cloud phone hay chặn GetCost -> curated Gear là fallback tĩnh cho item lớn.
-- =============================================================================
local ITEM_CATEGORY_ORDER = {
    "Collector", "Mask", "Guard", "Belt", "Boots", "Backpack",
    "Sprinkler", "Planter", "Bee", "Other",
}

-- Group mịn để UI nhóm (không dùng cho GetCost).
function MaterialSystem.InferGroup(name)
    local n = string.lower(tostring(name or ""))
    if n:find("planter", 1, true) then return "Planter" end
    if n:find("sprinkler", 1, true) or n:find("soaker", 1, true) or n:find("gusher", 1, true) then return "Sprinkler" end
    if n:find("guard", 1, true) then return "Guard" end
    if n:find("mask", 1, true) or n:find("helmet", 1, true) or n:find("hat", 1, true) then return "Mask" end
    if n:find("belt", 1, true) then return "Belt" end
    if n:find("boots", 1, true) or n:find("clogs", 1, true) or n:find("shoes", 1, true) then return "Boots" end
    if n:find("backpack", 1, true) or n:find("canister", 1, true) or n:find("port-o-hive", 1, true)
        or n:find("jug", 1, true) or n:find("pocket", 1, true) or n:find("bag", 1, true) then return "Backpack" end
    if n:find("wand", 1, true) or n:find("dipper", 1, true) or n:find("scooper", 1, true)
        or n:find("rake", 1, true) or n:find("clippers", 1, true) or n:find("vacuum", 1, true)
        or n:find("pulsar", 1, true) or n:find("scissors", 1, true) or n:find("popper", 1, true) then return "Collector" end
    if n:find("egg", 1, true) or n:find("bee", 1, true) or n:find("jelly", 1, true) or n:find("treat", 1, true) then return "Bee" end
    return "Other"
end

-- Category thô đúng namespace ItemPackages (GetCost cần "Accessory"/"Collector"...).
function MaterialSystem.PackageCategory(name)
    local n = string.lower(tostring(name or ""))
    if n:find("sprinkler", 1, true) or n:find("soaker", 1, true) or n:find("gusher", 1, true) then return "Sprinkler" end
    if n:find("planter", 1, true) then return "Planter" end
    if n:find("wand", 1, true) or n:find("dipper", 1, true) or n:find("scooper", 1, true)
        or n:find("rake", 1, true) or n:find("clippers", 1, true) or n:find("vacuum", 1, true)
        or n:find("pulsar", 1, true) or n:find("scissors", 1, true) or n:find("popper", 1, true) then return "Collector" end
    return "Accessory"
end

-- PURE: gộp shopItems + curated + gearMats, dedup theo Type, gắn badge owned, sort.
function MaterialSystem.BuildItemCatalog(shopItems, curated, completed, gearMats)
    local byType = {}
    local function ensure(typeName, shop, item)
        typeName = tostring(typeName or item or "")
        if typeName == "" then return nil end
        local entry = byType[typeName]
        if not entry then
            entry = {
                Type = typeName, Item = tostring(item or typeName), Shop = shop,
                Group = MaterialSystem.InferGroup(typeName),
                Category = MaterialSystem.PackageCategory(typeName),
            }
            byType[typeName] = entry
        end
        if shop and not entry.Shop then entry.Shop = shop end
        return entry
    end
    for _, c in ipairs(curated or {}) do
        local entry = ensure(c.Type or c.Item, c.Shop, c.Item)
        if entry then
            entry.HoneyCost = c.HoneyCost or entry.HoneyCost
            if c.Category then entry.Category = c.Category end
            if c.Materials then entry.Materials = c.Materials end
            entry.InProgression = true
        end
    end
    for typeName, mats in pairs(gearMats or {}) do
        local entry = ensure(typeName, nil, typeName)
        if entry and not entry.Materials then entry.Materials = mats end
    end
    for _, s in ipairs(shopItems or {}) do
        ensure(s.Item, s.Shop, s.Item)
    end
    local list = {}
    for _, entry in pairs(byType) do
        entry.Completed = (completed and completed[entry.Type]) and true or false
        table.insert(list, entry)
    end
    local rank = {}
    for i, c in ipairs(ITEM_CATEGORY_ORDER) do rank[c] = i end
    table.sort(list, function(a, b)
        local ra, rb = rank[a.Group] or 99, rank[b.Group] or 99
        if ra ~= rb then return ra < rb end
        local ca, cb = tonumber(a.HoneyCost) or 0, tonumber(b.HoneyCost) or 0
        if ca ~= cb then return ca < cb end
        return tostring(a.Item) < tostring(b.Item)
    end)
    return list
end

-- Glue: enumerate workspace.Shops.<Shop>.Items.<Item> (tất cả item thật).
function MaterialSystem.CollectShopItems()
    local result = {}
    local shops = workspace:FindFirstChild("Shops")
    if not shops then return result end
    for _, shop in ipairs(shops:GetChildren()) do
        local items = shop:FindFirstChild("Items", true)
        if items then
            for _, item in ipairs(items:GetChildren()) do
                table.insert(result, {Shop = shop.Name, Item = item.Name})
            end
        end
    end
    return result
end

function MaterialSystem.ItemCatalog(force)
    if not force and Runtime.ItemCatalogCache
        and os.clock() - (Runtime.ItemCatalogAt or 0) < 30 then
        return Runtime.ItemCatalogCache
    end
    local curated = {}
    for _, milestone in ipairs(Config.ProgressionMilestones or {}) do
        for _, entry in ipairs(milestone.Items or {}) do table.insert(curated, entry) end
    end
    for _, entry in ipairs(Config.SprinklerSequence or {}) do table.insert(curated, entry) end
    local shopItems = MaterialSystem.CollectShopItems()
    local list = MaterialSystem.BuildItemCatalog(shopItems, curated, Runtime.CompletedGear, MaterialSystem.Gear)
    Runtime.ItemCatalogCache = list
    Runtime.ItemCatalogAt = os.clock()
    return list
end

-- Detail 1 item: mats owned/required/missing + nguồn kiếm. HasMatData=false khi
-- không đọc được req (GetCost blocked + không curated) -> UI báo "chưa có data".
function MaterialSystem.ItemDetail(entry, stats)
    if type(entry) ~= "table" then return nil end
    stats = stats or MaterialSystem.Stats(false)
    local requirements = MaterialSystem.Requirements(entry, stats)
    local rows, hasData = {}, false
    for _, material in ipairs(MaterialSystem.OrderedKeys(requirements)) do
        local required = tonumber(requirements[material]) or 0
        if required > 0 then
            hasData = true
            local canonical = MaterialSystem.Canonical(material)
            local owned = MaterialSystem.Amount(canonical, stats)
            local source
            if MaterialSystem.PuffMaterials and MaterialSystem.PuffMaterials[canonical] then
                source = "Puffshroom"
            elseif MaterialSystem.Recipe(canonical) then
                source = "Blender"
            else
                local field = MaterialSystem.Field(canonical)
                source = field and field.Name or "Farm"
            end
            table.insert(rows, {
                Material = canonical,
                Display = MaterialSystem.Display(canonical),
                Owned = owned, Required = required,
                Missing = math.max(0, required - owned),
                Source = source,
            })
        end
    end
    return {
        Item = entry.Item or entry.Type, Type = entry.Type, Shop = entry.Shop,
        Group = entry.Group or MaterialSystem.InferGroup(entry.Type or entry.Item),
        HoneyCost = entry.HoneyCost,
        Completed = (Runtime.CompletedGear and Runtime.CompletedGear[entry.Type]) and true or false,
        Rows = rows, HasMatData = hasData,
    }
end

function MaterialSystem.Resolve(material, required, reservations, stats, visiting)
    material = MaterialSystem.Canonical(material)
    required = math.max(0, tonumber(required) or 0)
    local owned = MaterialSystem.Amount(material, stats)
    if owned >= required then return nil end
    visiting = visiting or {}
    if visiting[material] then
        return {Kind = "farm", Material = material, Required = required, Owned = owned}
    end

    local recipe = MaterialSystem.Recipe(material)
    if not recipe then
        return {Kind = "farm", Material = material, Required = required, Owned = owned}
    end

    visiting[material] = true
    local crafts = math.ceil((required - owned) / math.max(1, tonumber(recipe.Yield) or 1))
    for _, ingredient in ipairs(MaterialSystem.OrderedKeys(recipe.Ingredients)) do
        local ingredientNeed = (tonumber(recipe.Ingredients[ingredient]) or 0) * crafts
            + (tonumber(reservations[ingredient]) or 0)
        if MaterialSystem.Amount(ingredient, stats) < ingredientNeed then
            local action = MaterialSystem.Resolve(ingredient, ingredientNeed, reservations, stats, visiting)
            visiting[material] = nil
            if action then return action end
        end
    end
    visiting[material] = nil
    return {
        Kind = "craft", Material = material, Recipe = recipe.Recipe,
        Count = crafts, Required = required, Owned = owned,
    }
end

function MaterialSystem.NextAction(entry, stats, farmOnly)
    local deficits, requirements = MaterialSystem.Deficits(entry, stats)
    for _, material in ipairs(MaterialSystem.OrderedKeys(deficits)) do
        local action = MaterialSystem.Resolve(material, deficits[material].Required, requirements, stats, {})
        if action and (not farmOnly or action.Kind == "farm") then return action, deficits, requirements end
    end
    return nil, deficits, requirements
end

function MaterialSystem.Clock()
    if type(MaterialSystem.OsTime) == "function" then
        local ok, value = pcall(MaterialSystem.OsTime)
        if ok and tonumber(value) then return tonumber(value) end
    end
    return os.time()
end

function MaterialSystem.BlenderStatus(force)
    local stats = MaterialSystem.Stats(force == true)
    local blender = type(stats) == "table" and stats.BlenderState or nil
    if type(blender) ~= "table" or not blender.Recipe or (tonumber(blender.Count) or 0) <= 0 then
        Runtime.BlenderRecipe = ""
        Runtime.BlenderCount = 0
        return "idle", nil, 0
    end

    local count = math.max(1, tonumber(blender.Count) or 1)
    Runtime.BlenderRecipe = tostring(blender.Recipe)
    Runtime.BlenderCount = count
    if Runtime.BlenderStartedAt == -math.huge then Runtime.BlenderStartedAt = os.clock() end

    local elapsed
    if tonumber(stats.PlaytimeAtLoad) and tonumber(stats.LoadTime) and tonumber(blender.StartTime) then
        elapsed = tonumber(stats.PlaytimeAtLoad) + (MaterialSystem.Clock() - tonumber(stats.LoadTime))
            - tonumber(blender.StartTime)
        if elapsed < 0 then
            -- UNIT SKEW: StartTime epoch-based con PlaytimeAtLoad playtime-based
            -- (hoac nguoc lai) -> elapsed am khong lo -> remaining dong bang o
            -- "580 min" va ClaimBlender khong bao gio chay. Log 1 lan + doi
            -- sang dong ho local.
            if not Runtime.BlenderUnitSkewWarned then
                Runtime.BlenderUnitSkewWarned = true
                warn("[BSS Kaitun] Blender StartTime unit skew (elapsed="
                    .. string.format("%.0f", elapsed) .. ") - fallback to local clock")
            end
            elapsed = os.clock() - Runtime.BlenderStartedAt
        end
    else
        elapsed = os.clock() - Runtime.BlenderStartedAt
    end
    local remaining = math.max(0, count * 300 - math.max(0, elapsed or 0))
    return remaining <= 0 and "done" or "crafting", blender, remaining
end

function MaterialSystem.MoveToBlender()
    local blenderObject = workspace:FindFirstChild("Blender", true)
    local position = objectPosition(blenderObject) or Config.BlenderMovePosition
    if typeof(position) ~= "Vector3" then return false end
    setStatus("Blender", "Going to the blender")
    return tweenTo(CFrame.new(position + Vector3.new(0, 3, 0)), Config.TweenSpeed, "Blender")
end

function MaterialSystem.StartBlender(action)
    if not Config.AutoBlender or not action or action.Kind ~= "craft" then return false end
    if Runtime.MeteorPriorityActive then return false end
    -- BACKOFF: PlaceOrder tra nil/ket qua khong xac nhan duoc (BlenderState
    -- khong populate tren build/executor do) thi khong re-fire moi pass -
    -- moi lan chap nhan = dot nguyen lieu lan nua cho deficit van mo.
    if os.clock() < (Runtime.BlenderStartBackoff or 0) then return false end
    local state = MaterialSystem.BlenderStatus(true)
    if state ~= "idle" then return false end
    MaterialSystem.MoveToBlender()
    task.wait(0.35)
    if Runtime.MeteorPriorityActive then return false end
    setStatus("Blender", string.format("Craft x%d %s", action.Count, MaterialSystem.Display(action.Material)))
    local ok, result = remoteCall("BlenderCommand", "PlaceOrder", {
        Recipe = action.Recipe,
        Count = math.max(1, math.floor(action.Count)),
    })
    if ok and result == true then
        Runtime.BlenderStartedAt = os.clock()
        Runtime.BlenderRecipe = tostring(action.Recipe)
        Runtime.BlenderCount = action.Count
        Runtime.LastMaterialStats = -math.huge
        return true
    end
    -- result nil (khong xac nhan duoc) HOAC false (rejected): backoff 120s.
    Runtime.BlenderStartBackoff = os.clock() + 120
    setStatus("Blender error", tostring(result or "PlaceOrder unconfirmed - 120s backoff"))
    return false
end

function MaterialSystem.ClaimBlender()
    if Runtime.MeteorPriorityActive then return false end
    -- Retry cooldown sau mot lan StopOrder fail (chong spam tween/remote).
    if os.clock() < (Runtime.BlenderClaimRetryAt or 0) then return false end
    local state, blender = MaterialSystem.BlenderStatus(true)
    if state ~= "done" then return false end
    MaterialSystem.MoveToBlender()
    task.wait(0.35)
    if Runtime.MeteorPriorityActive then return false end
    setStatus("Blender", "Claim " .. tostring(blender and blender.Recipe or Runtime.BlenderRecipe))
    local ok, result = remoteCall("BlenderCommand", "StopOrder")
    if ok and result ~= false then
        Runtime.BlenderStartedAt = -math.huge
        Runtime.BlenderRecipe = ""
        Runtime.BlenderCount = 0
        Runtime.LastMaterialStats = -math.huge
        MaterialSystem.Stats(true)
        return true
    end
    -- StopOrder fail: retry cooldown (nếu server coi StopOrder = cancel thi
    -- spam = mat nguyen lieu; fail im lang thi cung dung tween/remote loop).
    Runtime.BlenderClaimRetryAt = os.clock() + 60
    return false
end

-- Honeysuckle + các loại Wax rơi từ Puffshroom, KHÔNG farm field thường.
-- Khi quest/craft cần thì canh puff để kiếm (FarmSource route sang FarmPuffshroom).
MaterialSystem.PuffMaterials = {
    Honeysuckle = true, SoftWax = true, HardWax = true, CausticWax = true, SwirledWax = true,
}

function MaterialSystem.Field(material)
    if MaterialSystem.PuffMaterials[material] then return nil end
    local candidates = {
        SunflowerSeed = {"Sunflower Field"},
        Strawberry = {"Strawberry Field", "Mushroom Field"},
        Blueberry = {"Bamboo Field", "Blue Flower Field"},
        -- Pineapple tokens exist ONLY in Pineapple Patch; farming elsewhere can
        -- never produce them.
        Pineapple = {"Pineapple Patch"},
        Coconut = {"Coconut Field"},
        MagicBean = {"Clover Field", "Sunflower Field"},
        -- RJ material farm (user spec): Pine Tree Forest khi zone đã unlock
        -- (>= 15 ong), chưa thì rơi xuống blue field gần nhất - Bamboo
        -- (>= 5 ong), cuối cùng Blue Flower cho account mới (0 ong).
        RoyalJelly = {"Pine Tree Forest", "Bamboo Field", "Blue Flower Field"},
        Neonberry = {"Cactus Field", "Pineapple Patch", "Clover Field"},
        Bitterberry = {"Cactus Field", "Pineapple Patch", "Clover Field"},
        ComfortingVial = {"Dandelion Field", "Bamboo Field", "Pine Tree Forest"},
        RefreshingVial = {"Blue Flower Field", "Strawberry Field", "Coconut Field"},
        DiamondEgg = {"Pine Tree Forest", "Bamboo Field", "Sunflower Field"},
        SpiritPetal = {"Pine Tree Forest", "Bamboo Field", "Sunflower Field"},
        Stinger = {"Pepper Patch", "Mountain Top Field", "Rose Field", "Cactus Field", "Spider Field", "Clover Field"},
    }
    for _, name in ipairs(candidates[material] or {}) do
        if fieldUnlocked(name) then return findField(name) end
    end
    -- The material HAS known sources but every one of them is still locked at
    -- this hive size: report nil instead of farming a field that can never
    -- drop it (the caller defers the gear instead of blocking hive growth).
    if candidates[material] then return nil end
    local fallback = selectedFieldName()
    return fieldUnlocked(fallback) and findField(fallback) or findField("Sunflower Field")
end

-- TRUE when at least one missing material of a gear entry can be progressed
-- right now: via a special source (mob/sprout/firefly/NPC), a blender recipe,
-- or an unlocked farm field. If FALSE the milestone defers the gear instead of
-- stalling hive growth (eggs) on an impossible material.
function MaterialSystem.HasGatherableMaterial(deficits)
    local special = {
        Stinger = true, MoonCharm = true, MagicBean = true, RoyalJelly = true,
        Neonberry = true, Bitterberry = true, DiamondEgg = true, SpiritPetal = true,
        ComfortingVial = true, RefreshingVial = true,
    }
    for material in pairs(deficits or {}) do
        local canonical = MaterialSystem.Canonical(material) or material
        if special[canonical] or special[material] then return true end
        if MaterialSystem.PuffMaterials[canonical] or MaterialSystem.PuffMaterials[material] then return true end
        if MaterialSystem.Recipes[canonical] then return true end -- blender-craftable
        if MaterialSystem.Field(material) ~= nil then return true end
    end
    return false
end

function MaterialSystem.FindSprout()
    -- Sprout markers live in RUNTIME-ONLY containers (verified via MCP probe
    -- of the live place: workspace.Sprouts exists but is empty in the file,
    -- Particles.Folder2 is also created on demand). The old code scanned
    -- ONLY Particles, so on builds that spawn markers under
    -- workspace.Sprouts a sprout in ANY field went undetected - the visible
    -- "sprout in another field is never farmed" bug. Scan BOTH containers;
    -- the Particles fallback stays descendants-only (the permanent
    -- "Sprout Summoner" toy MeshPart lives under Workspace.Toys and must
    -- never poison the nearest-first pick).
    local candidates = {}
    local particles = workspace:FindFirstChild("Particles")
    local folder2 = particles and particles:FindFirstChild("Folder2")
    if folder2 then
        for _, object in ipairs(folder2:GetChildren()) do
            table.insert(candidates, object)
        end
    end
    local sproutsFolder = workspace:FindFirstChild("Sprouts")
    if sproutsFolder then
        for _, object in ipairs(sproutsFolder:GetChildren()) do
            -- Prefix match: markers may be "Sprout", "Sprout1", "SproutModel"...
            if string.sub(object.Name, 1, 6) == "Sprout" then
                table.insert(candidates, object)
            end
        end
    end
    if #candidates == 0 and particles and os.clock() >= (Runtime.NextSproutDeepScanAt or 0) then
        -- PERF: GetDescendants duyệt TOÀN BỘ Particles — folder này phình to vì
        -- spore puff khi farm Honeysuckle + sprinkler + effects. Scanner gọi
        -- FindSprout mỗi 0.25s và lúc KHÔNG có sprout (đa số thời gian) fallback
        -- này chạy MỖI tick -> deep traversal 4Hz = lag lũy tiến đúng khúc
        -- Honeysuckle. Direct Folder2/Sprouts ở trên vẫn mỗi tick (rẻ, là đường
        -- detect chính); deep scan chỉ 2s/lần, nhịn 4s khi FpsLow để trả CPU
        -- cho renderer. Sprout sống lâu nên trễ 2s không mất gì.
        Runtime.NextSproutDeepScanAt = os.clock() + (Runtime.FpsLow and 4 or 2)
        for _, object in ipairs(particles:GetDescendants()) do
            local n = object.Name
            if n == "Sprout" or string.sub(n, 1, 6) == "Sprout" then
                table.insert(candidates, object)
            end
        end
    end
    local _, _, root = getCharacter(1)
    local best, bestField, bestDistance
    for _, object in ipairs(candidates) do
        if object.Name == "Sprout" or string.sub(object.Name, 1, 6) == "Sprout" then
            local position = objectPosition(object)
            local field = position and flowerFieldAtPosition(position, 12) or nil
            if position and field and fieldUnlocked(field.Name) then
                local distance = root and (root.Position - position).Magnitude or 0
                if not bestDistance or distance < bestDistance then
                    best, bestField, bestDistance = object, field, distance
                end
            end
        end
    end
    return best, bestField
end

function MaterialSystem.FarmSprout()
    if not Config.AutoFarmSprouts or Runtime.SproutBusy or Runtime.MeteorPriorityActive then return false end
    -- Fireflies only appear at night with a shorter catch window than Sprouts.
    if Config.AutoFarmFireflies and Runtime.FireflyPending and not Runtime.FireflyBusy then return false end

    local sprout, field = MaterialSystem.FindSprout()
    if not sprout or not field then
        Runtime.SproutPending = false
        Runtime.SproutMarker = false
        Runtime.SproutField = ""
        return false
    end

    Runtime.SproutBusy = true
    Runtime.SproutPending = sprout
    Runtime.SproutMarker = sprout
    Runtime.SproutField = field.Name
    Runtime.CurrentField = field.Name
    local handled, popped = false, false
    -- Sprouts despawn after roughly 10-15 minutes: cap the TOTAL farm time
    -- so a collector too weak to ever finish one cannot loop on it forever.
    local totalDeadline = os.clock()
        + math.max(60, tonumber(Config.SproutMaxTotalSeconds) or 900)
    while Runtime.Running and Config.Enabled and not Runtime.MeteorPriorityActive
        and os.clock() < totalDeadline do
        -- PER-PASS deadline: when it expires with the sprout STILL ALIVE,
        -- extend with a fresh pass instead of tearing the whole farm down
        -- (the old code cleaned up and re-walked the field every 180s).
        local passDeadline = os.clock()
            + math.max(15, tonumber(Config.SproutMaxFarmSeconds) or 180)
        while Runtime.Running and Config.Enabled and not Runtime.MeteorPriorityActive
            and os.clock() < passDeadline do
            if Config.AutoFarmFireflies and Runtime.FireflyPending and not Runtime.FireflyBusy then break end
            -- POP = OUR sprout instance is GONE. A DIFFERENT sprout merely
            -- being nearer now (multi-sprout events) is NOT a pop - the old
            -- instance-compare against FindSprout() mistook that, counted a
            -- fake "popped" (SproutsFarmed++) and wasted the 20s drop window.
            if not (sprout.Parent ~= nil and sprout:IsDescendantOf(workspace)) then
                popped = true
                break
            end
            -- Convert immediately when the bag fills and return if the marker survives. Without
            -- this step, small-bag accounts would stall on the Sprout forever.
            if Config.AutoConvert and pollenRatio() >= Config.ConvertPercent then
                Runtime.Digging = false
                convertPollen()
            else
                local worked = farmStep(math.max(0.5, tonumber(Config.SproutFarmSlice) or 3),
                    field, "Auto Sprout", "Breaking Sprout | " .. field.Name)
                handled = worked or handled
            end
            task.wait(0.05)
        end
        if popped or not Runtime.Running or Runtime.MeteorPriorityActive then break end
        if Config.AutoFarmFireflies and Runtime.FireflyPending and not Runtime.FireflyBusy then break end
        -- Pass done, sprout alive: refresh the field and keep going.
        local _, currentField = MaterialSystem.FindSprout()
        if currentField then field = currentField end
        setStatus("Auto Sprout", "Sprout still standing | continuing | " .. field.Name)
    end

    if popped and not Runtime.MeteorPriorityActive then
        Runtime.SproutsFarmed += 1
        Runtime.Digging = true
        Runtime.CurrentField = field.Name
        setStatus("Auto Sprout", "Sprout popped | collecting tokens " .. field.Name)
        if standingField() ~= field then
            local point = fieldPoint(field)
            if point then tweenTo(CFrame.new(point), Config.TweenSpeed, "SproutDrop") end
        end
        local dropDeadline = os.clock() + math.max(1, tonumber(Config.SproutDropWindow) or 20)
        while Runtime.Running and Config.Enabled and not Runtime.MeteorPriorityActive
            and os.clock() < dropDeadline do
            if Config.AutoFarmFireflies and Runtime.FireflyPending and not Runtime.FireflyBusy then break end
            local remaining = math.max(0, dropDeadline - os.clock())
            local collected = Config.AutoTokens
                and sweepTokens(math.min(1.5, remaining), "SproutDrop") or 0
            handled = collected > 0 or handled
            if collected == 0 then task.wait(0.15) end
        end
    end

    Runtime.Digging = false
    Runtime.SproutBusy = false
    Runtime.SproutPending = false
    Runtime.SproutMarker = false
    Runtime.SproutField = ""
    return handled or popped
end

Runtime.ScanSprout = MaterialSystem.FindSprout
Runtime.FarmSprout = MaterialSystem.FarmSprout

-- group: snapshot các đom đóm của đàn đang follow. Khi còn thành viên sống
-- thì CHỈ chọn trong đàn (không nhảy sang đàn khác đậu ở field cũ); hết đàn
-- thì ưu tiên field cũ rồi mới tới gần nhất toàn cục.
-- Firefly chỉ xuất hiện BAN ĐÊM theo clock game (cùng ngưỡng 19h-5h với
-- Night Memory Match). Gate mọi nhánh firefly theo đêm: ban ngày không quét
-- NPCBees/Collectibles đuổi theo đàn không tồn tại, không tốn CPU vô ích.
local function isNightTime()
    local ok, clock = pcall(function() return Lighting.ClockTime end)
    if not ok or type(clock) ~= "number" then return true end
    return clock >= 19 or clock <= 5
end

function MaterialSystem.FindFirefly(preferField, group)
    local folder = workspace:FindFirstChild("NPCBees")
    local _, _, root = getCharacter(1)
    if not folder or not root then return nil end
    local groupHasMembers = false
    if group then
        for member in pairs(group) do
            if member.Parent then groupHasMembers = true break end
        end
    end
    local best, bestField, bestDistance
    local prefBest, prefField, prefDistance
    local groupBest, groupField, groupDistance
    local now = os.clock()
    local landingSpeed = math.max(0, tonumber(Config.FireflyLandingVelocity) or 0.15)
    local maxHeight = math.max(1, tonumber(Config.FireflyMaxFieldHeight) or 4)
    for _, firefly in ipairs(folder:GetChildren()) do
        if firefly.Name == "Firefly" and (Runtime.FireflyCooldowns[firefly] or 0) <= now then
            local velocity = firefly:FindFirstChild("BodyVelocity", true)
            local linearVelocity = firefly:FindFirstChildWhichIsA("LinearVelocity", true)
            local position = objectPosition(firefly)
            local speed = velocity and velocity.Velocity.Magnitude
                or (linearVelocity and linearVelocity.VectorVelocity.Magnitude)
            -- Fireflies can only be triggered once landed. Do not
            -- chase a flying one; it switches fields before the player can touch it.
            if position and speed and speed <= landingSpeed then
                local field = flowerFieldAtPosition(position, 6)
                local surfaceHeight = field and fieldSurfaceOffset(field, position) or nil
                local distance = (root.Position - position).Magnitude
                if field and fieldUnlocked(field.Name) and surfaceHeight
                    and surfaceHeight >= -2 and surfaceHeight <= maxHeight then
                    if group and group[firefly] then
                        if not groupDistance or distance < groupDistance then
                            groupBest, groupField, groupDistance = firefly, field, distance
                        end
                    elseif preferField and field.Name == preferField.Name then
                        if not prefDistance or distance < prefDistance then
                            prefBest, prefField, prefDistance = firefly, field, distance
                        end
                    elseif not bestDistance or distance < bestDistance then
                        best, bestField, bestDistance = firefly, field, distance
                    end
                end
            end
        end
    end
    if groupHasMembers then return groupBest, groupField end
    if prefBest then return prefBest, prefField end
    return best, bestField
end

-- Real mechanic (wiki): 8 fireflies land in a circle in one field; after nudging
-- all 8, rewards spawn in the MIDDLE of the formation. This computes the circle
-- center as the average position of the firefly group in the field.
function MaterialSystem.FireflyFormationCenter(field)
    local folder = workspace:FindFirstChild("NPCBees")
    if not folder then return nil end
    local sum, count = Vector3.zero, 0
    for _, firefly in ipairs(folder:GetChildren()) do
        if firefly.Name == "Firefly" then
            local position = objectPosition(firefly)
            if position and (not field or fieldContainsPosition(field, position, 15)) then
                sum += position
                count += 1
            end
        end
    end
    if count >= 2 then return sum / count end
    return nil
end

function MaterialSystem.FindMoonCharmToken(field, origin, radius)
    local collectibles = workspace:FindFirstChild("Collectibles")
    local _, _, root = getCharacter(1)
    if not collectibles or not root then return nil end
    local best, bestDistance
    for _, token in ipairs(collectibles:GetChildren()) do
        local position = objectPosition(token)
        if position and tokenAllowed(token) and (not field or fieldContainsPosition(field, position, 4))
            and (not field or tokenNearFieldSurface(field, position))
            and (not origin or (position - origin).Magnitude <= (radius or 40)) then
            local descriptor = tokenDescriptor(token)
            local decal = token:FindFirstChild("FrontDecal", true) or token:FindFirstChildWhichIsA("Decal", true)
            local texture = decal and tostring(decal.Texture) or ""
            local moonCharm = descriptor:find("moon", 1, true) or texture:find("2306224708", 1, true)
            if moonCharm then
                local distance = (root.Position - position).Magnitude
                if not bestDistance or distance < bestDistance then best, bestDistance = token, distance end
            end
        end
    end
    return best
end

function MaterialSystem.FarmFirefly()
    if not Config.AutoFarmFireflies or Runtime.FireflyBusy or Runtime.MeteorPriorityActive then return false end
    if not isNightTime() then
        Runtime.FireflyPending = false
        return false
    end
    local currentField = standingField()
    local looseMoonCharm = currentField and MaterialSystem.FindMoonCharmToken(currentField, nil, nil) or nil
    if looseMoonCharm then
        Runtime.FireflyBusy = true
        setStatus("Auto Fireflies", "Collecting Moon Charm | " .. currentField.Name)
        local collected = collectToken(looseMoonCharm, "FireflyMoonCharm")
        Runtime.FireflyBusy = false
        Runtime.FireflyPending = false
        return collected
    end
    local firefly, field = MaterialSystem.FindFirefly()
    if not firefly or not field then Runtime.FireflyPending = false return false end

    Runtime.FireflyBusy = true
    -- Snapshot cả đàn trong field: follow đúng nhóm này xuyên field
    -- (atlas-style), không nhảy sang đom đóm gần nhất toàn cục sau mỗi lần loot.
    local group = {}
    local npcFolder = workspace:FindFirstChild("NPCBees")
    if npcFolder then
        for _, npc in ipairs(npcFolder:GetChildren()) do
            local position = npc.Name == "Firefly" and objectPosition(npc)
            if position and fieldContainsPosition(field, position, 15) then
                group[npc] = true
            end
        end
    end
    local handled = false
    local hardDeadline = os.clock() + math.max(10, tonumber(Config.FireflyFollowMaxSeconds) or 120)
    local idleWindow = math.max(3, tonumber(Config.FireflyFarmBudget) or 18)
    local lastProgressAt = os.clock()
    while Runtime.Running and Config.Enabled and not Runtime.MeteorPriorityActive
        and os.clock() < hardDeadline and isNightTime() do
        if Config.AutoConvert and pollenRatio() >= Config.ConvertPercent then
            Runtime.Digging = false
            convertPollen()
            lastProgressAt = os.clock()
        end
        if firefly and field then
            local position = objectPosition(firefly)
            if not position or not fieldUnlocked(field.Name) then
                firefly, field = nil, nil
            else
                -- Update the formation center while the group is still in the field.
                local center = MaterialSystem.FireflyFormationCenter(field)
                if center then
                    Runtime.FireflyCenter = center
                    Runtime.FireflyCenterAt = os.clock()
                end
                Runtime.CurrentField = field.Name
                Runtime.Digging = true
                setStatus("Auto Fireflies", "Waiting for Firefly to land | " .. field.Name)
                local moved = tweenTo(CFrame.new(position + Vector3.new(0, 1.5, 0)), Config.TokenTweenSpeed, "Firefly")
                Runtime.FireflyCooldowns[firefly] = os.clock()
                    + math.max(0.5, tonumber(Config.FireflyRetryCooldown) or 1.25)
                if moved then
                    handled = true
                    lastProgressAt = os.clock()
                    Runtime.FirefliesCollected += 1
                    -- Stay on the Firefly until it starts flying again; that signals
                    -- the touch registered and a Moon Charm may have spawned.
                    local touchDeadline = os.clock() + math.max(0.5, tonumber(Config.FireflyTouchTimeout) or 2.5)
                    while firefly.Parent and not Runtime.MeteorPriorityActive and os.clock() < touchDeadline do
                        local velocity = firefly:FindFirstChild("BodyVelocity", true)
                        local speed = velocity and velocity.Velocity.Magnitude or math.huge
                        if speed > math.max(0, tonumber(Config.FireflyLandingVelocity) or 0.15) then break end
                        local _, humanoid = getCharacter(1)
                        if humanoid then humanoid:MoveTo(position) end
                        task.wait(0.08)
                    end
                    Runtime.DigOnce()

                    local tokenDeadline = math.min(hardDeadline,
                        os.clock() + math.max(1, tonumber(Config.FireflyTokenWindow) or 3))
                    local moonCollected = false
                    repeat
                        local token = MaterialSystem.FindMoonCharmToken(field, position, 45)
                        if token then
                            moonCollected = collectToken(token, "FireflyMoonCharm") or moonCollected
                        else
                            task.wait(0.1)
                        end
                    until not Runtime.Running or Runtime.MeteorPriorityActive or os.clock() >= tokenDeadline
                    if not moonCollected and Config.AutoTokens then sweepTokens(1, "FireflyDrop") end
                    lastProgressAt = os.clock()
                end
                if Runtime.MeteorPriorityActive then break end
                firefly, field = MaterialSystem.FindFirefly(field, group)
            end
        end
        if not firefly and not Runtime.MeteorPriorityActive then
            -- Cả đàn đang bay: bám theo tâm đàn (trung bình vị trí các con
            -- còn sống) chờ đàn đậu lại, thay vì bỏ về field farm.
            local sum, count = Vector3.zero, 0
            for member in pairs(group) do
                if not member.Parent then
                    group[member] = nil
                else
                    local position = objectPosition(member)
                    if position then
                        sum += position
                        count += 1
                    end
                end
            end
            if count == 0 then break end
            local center = sum / count
            Runtime.FireflyCenter = center
            Runtime.FireflyCenterAt = os.clock()
            if os.clock() - lastProgressAt > idleWindow then break end
            Runtime.Digging = true
            setStatus("Auto Fireflies", "Following firefly group")
            tweenTo(CFrame.new(center + Vector3.new(0, 3, 0)), Config.TokenTweenSpeed, "Firefly")
            task.wait(0.2)
            firefly, field = MaterialSystem.FindFirefly(field, group)
        end
    end

    -- The whole group has flown up (no landed fireflies left): rewards spawn at the
    -- CENTER of the formation - fly to the tracked center to collect.
    if handled and not firefly and typeof(Runtime.FireflyCenter) == "Vector3"
        and os.clock() - (Runtime.FireflyCenterAt or 0) <= 30
        and not Runtime.MeteorPriorityActive then
        setStatus("Auto Fireflies", "Collecting formation center reward")
        Runtime.Digging = true
        if tweenTo(CFrame.new(Runtime.FireflyCenter + Vector3.new(0, 2, 0)),
            Config.TokenTweenSpeed, "Firefly") then
            Runtime.DigOnce()
            if Config.AutoTokens then sweepTokens(4, "FireflyCenter") end
            local centerDeadline = os.clock() + 3
            repeat
                local token = MaterialSystem.FindMoonCharmToken(nil, Runtime.FireflyCenter, 30)
                if token then collectToken(token, "FireflyMoonCharm") end
                task.wait(0.1)
            until not Runtime.Running or Runtime.MeteorPriorityActive or os.clock() >= centerDeadline
        end
        Runtime.FireflyCenter = nil
        Runtime.Digging = false
    end
    Runtime.Digging = false
    Runtime.FireflyBusy = false
    Runtime.FireflyPending = false
    return handled
end

Runtime.ScanFirefly = MaterialSystem.FindFirefly
Runtime.FarmFirefly = MaterialSystem.FarmFirefly

-- Unified scanner: ONE loop updates Sprout + Firefly/Moon
-- Charm + Mondo Chick - halving workspace traversals versus the two separate
-- loops. Read-only, never owns movement; the scheduler handles each job
-- at the nearest yield point in order Meteor > Firefly > Sprout > Mondo.
task.spawn(function()
    while Runtime.Running do
        local enabled = Config.Enabled and not Runtime.MeteorPriorityActive
        if enabled and Config.AutoFarmSprouts and not Runtime.SproutBusy then
            local sprout, field = MaterialSystem.FindSprout()
            Runtime.SproutPending = sprout or false
            Runtime.SproutMarker = sprout or false
            Runtime.SproutField = field and field.Name or ""
        elseif not Runtime.SproutBusy then
            Runtime.SproutPending = false
            Runtime.SproutMarker = false
            Runtime.SproutField = ""
        end
        if enabled and Config.AutoFarmFireflies and not Runtime.FireflyBusy and isNightTime() then
            local npcBees = workspace:FindFirstChild("NPCBees")
            local exists = npcBees and npcBees:FindFirstChild("Firefly")
            if exists then Runtime.LastFireflySeen = os.clock() end
            if exists or os.clock() - Runtime.LastFireflySeen <= 5 then
                local currentField = standingField()
                local moonCharm = currentField and MaterialSystem.FindMoonCharmToken(currentField, nil, nil) or nil
                local firefly = moonCharm and nil or MaterialSystem.FindFirefly()
                Runtime.FireflyPending = moonCharm or firefly or false
            else
                -- During the day, skip scanning all Collectibles every tick.
                Runtime.FireflyPending = false
            end
        elseif not Runtime.FireflyBusy then
            Runtime.FireflyPending = false
        end
        if enabled and Config.AutoFarmMondoChick and type(Runtime.FindMondoChick) == "function" then
            Runtime.MondoChickPending = Runtime.FindMondoChick() ~= nil
        end
        if enabled and Config.AutoFarmPuffshrooms and not Runtime.PuffshroomBusy
            and type(Runtime.FindPuffshroom) == "function" then
            local okPuff, puff = pcall(Runtime.FindPuffshroom)
            Runtime.PuffshroomPending = (okPuff and puff) and puff.Model or false
        elseif not Runtime.PuffshroomBusy then
            Runtime.PuffshroomPending = false
        end
        if enabled and Config.AutoFarmViciousAlways and Config.AutoFarmVicious
            and type(MaterialSystem.FindVicious) == "function" then
            Runtime.ViciousPending = MaterialSystem.FindVicious() ~= nil
        end
        -- Bonus mobs (read-only pick): a live/ready mob lands in Pending; the
        -- scheduler's priority slots do the actual fighting.
        if enabled and Config.AutoFarmBonusMobs
            and type(Runtime.ScanBonusMob) == "function" then
            local okScan, errScan = pcall(Runtime.ScanBonusMob)
            if not okScan then reportError("BonusMobScan", errScan) end
        end
        -- ADAPTIVE CADENCE: khi co pending (sprout/firefly/mob) hoac vua co
        -- hoat dong giay thi giu cadence nhanh (detection latency thap);
        -- ruoi roi 120s khong pending → backoff x2.4 (mang tro luc, calo CPU
        -- giam ~60% khi farm la nhung khong co event). Su kien luon den qua
        -- worker khac nen backoff chi danh cho luc that su trong.
        if Runtime.SproutPending or Runtime.FireflyPending
            or Runtime.MondoChickPending or Runtime.ViciousPending
            or Runtime.BonusMobPending or Runtime.PuffshroomPending then
            Runtime.LastScannerHitAt = os.clock()
        end
        local baseCadence = math.max(0.15, math.min(
            math.max(0.1, tonumber(Config.SproutScanInterval) or 0.25),
            math.max(0.1, tonumber(Config.FireflyScanInterval) or 0.25)))
        -- Adaptive: while FPS is low, scan at most every 0.5s. The scans
        -- walk NPCBees/Monsters/Collectibles, so slowing them is the fastest
        -- way to give the renderer its CPU back.
        local scanInterval = baseCadence
        if Config.FixLagAdaptive and Runtime.FpsLow then
            scanInterval = math.max(scanInterval, 0.5)
        end
        local idleBackoff = os.clock() - (Runtime.LastScannerHitAt or 0) > 120
        task.wait(idleBackoff and scanInterval * 2.4 or scanInterval)
    end
end)

function MaterialSystem.FindVicious()
    local monsters = workspace:FindFirstChild("Monsters")
    if monsters then
        for _, mob in ipairs(monsters:GetChildren()) do
            local humanoid = mob:FindFirstChildOfClass("Humanoid")
            if string.find(string.lower(mob.Name), "vicious", 1, true)
                and humanoid and humanoid.Health > 0 and objectPosition(mob) then
                return mob, false
            end
        end
    end
    local particles = workspace:FindFirstChild("Particles")
    local waiting = particles and particles:FindFirstChild("WTs")
    waiting = waiting and waiting:FindFirstChild("WaitingThorn")
    return waiting, waiting ~= nil
end

function MaterialSystem.FarmVicious()
    if not Config.AutoFarmVicious then return false end
    if Runtime.MeteorPriorityActive or Runtime.ViciousBusy then return false end
    local target, thorn = MaterialSystem.FindVicious()
    local position = objectPosition(target)
    local field = position and flowerFieldAtPosition(position, 18) or nil
    if not target or not position or not field or not fieldUnlocked(field.Name) then return false end

    Runtime.CurrentField = field.Name
    Runtime.Digging = true
    Runtime.MaterialCombat = true
    Runtime.ViciousBusy = true
    setStatus("Farm material", "Stinger | Vicious @ " .. field.Name)
    -- Phase 1: tween to the field first (a point inside the field near the vic).
    local entryPoint = fieldPoint(field)
    if entryPoint then
        tweenTo(CFrame.new(entryPoint), Config.TweenSpeed, "Vicious")
    end
    if thorn then
        local spawnDeadline = os.clock() + 4
        repeat
            task.wait(0.2)
            target, thorn = MaterialSystem.FindVicious()
        until not Runtime.Running or Runtime.MeteorPriorityActive or not thorn or os.clock() >= spawnDeadline
    end

    -- Phase 2 (ATLAS TECHNIQUE, mined from atlasbss 58301-58336): NO riding.
    -- Stand at GROUND level beside the WaitingThorn telegraph (thorn position
    -- + (0,0,5), arrive within 6 studs) whenever it is up, and otherwise farm
    -- points AROUND the vic (atlas: origin vic-15Y, range 30) with the thorn
    -- in the shared avoid map (radius 8 - the telegraph watcher now tracks
    -- it). Damage safety comes from dodging the thorn circle, NOT from
    -- hovering - the ride took hits during lunges.
    local deadline = os.clock() + Config.MaterialCombatSeconds
    while Runtime.Running and Config.Enabled and not Runtime.MeteorPriorityActive and os.clock() < deadline do
        local mob = select(1, MaterialSystem.FindVicious())
        if not mob or not string.find(string.lower(mob.Name), "vicious", 1, true) then break end
        local mobPosition = objectPosition(mob)
        local _, humanoid, root = getCharacter(1)
        if not humanoid or not root or not mobPosition then break end
        -- A mid-fight cancelMovement clears MaterialCombat; re-assert so the
        -- avoid-mob worker never treats the vic we are fighting as a threat.
        Runtime.MaterialCombat = true
        Runtime.Digging = true

        -- Direct thorn lookup (FindVicious's second return only fires when
        -- the vic itself is gone).
        local particles = workspace:FindFirstChild("Particles")
        local wts = particles and particles:FindFirstChild("WTs")
        local thornInstance = wts and wts:FindFirstChild("WaitingThorn")
        local thornPosition = thornInstance and objectPosition(thornInstance) or nil

        if thornPosition then
            -- atlas: walkTo(thorn.Position + (0,0,5)), 6-stud arrival band.
            local stand = Vector3.new(thornPosition.X, root.Position.Y, thornPosition.Z + 5)
            if (root.Position - stand).Magnitude > 6 then
                -- forceWalk co the fail sau khi bi knockback ra khoi field:
                -- retry 1 lan khong forceWalk thay vi dung nhan ToolCollect
                -- het 18s deadline.
                if not tweenTo(CFrame.new(stand), Config.TweenSpeed, "Vicious", true) then
                    tweenTo(CFrame.new(stand), Config.TweenSpeed, "Vicious")
                end
            else
                humanoid:Move(Vector3.zero, false)
                humanoid:MoveTo(root.Position)
            end
        else
            -- atlas: farmStep around the vic (origin vic ground, range ~30).
            -- Port: threat-clear candidate points in a disc at the vic's
            -- ground level - the shared threat map already carries the thorn.
            local ground = Vector3.new(mobPosition.X, root.Position.Y, mobPosition.Z)
            local point
            for _ = 1, 6 do
                local angle = math.random() * math.pi * 2
                local radius = 8 + math.random() * 18
                local candidate = ground
                    + Vector3.new(math.cos(angle) * radius, 0, math.sin(angle) * radius)
                if flowerFieldAtPosition(candidate, 0) == field
                    and Runtime.SegmentThreat(root.Position, candidate, 4) == nil then
                    point = candidate
                    break
                end
            end
            if point then
                if not tweenTo(CFrame.new(point), Config.TweenSpeed, "Vicious", true) then
                    tweenTo(CFrame.new(point), Config.TweenSpeed, "Vicious")
                end
            else
                task.wait(0.15)
            end
        end
        -- Dig stays rate-limited (the dig worker also fires while
        -- Digging is held).
        if os.clock() >= (Runtime.LastVicToolCollect or 0) + 0.2 then
            Runtime.LastVicToolCollect = os.clock()
            Runtime.DigOnce()
        end
        task.wait(0.1)
    end
    sweepTokens(3, "ViciousDrop")
    Runtime.MaterialCombat = false
    Runtime.ViciousBusy = false
    Runtime.Digging = false
    return true
end

-- Mondo Chick: spawns hourly on Mountain Top Field, drops Bitterberry/
-- Neonberry for the blender. The scanner sets MondoChickPending; the scheduler
-- calls FarmMondoChick at a safe yield point (like Sprout/Firefly).
function Runtime.FindMondoChick()
    local monsters = workspace:FindFirstChild("Monsters")
    if not monsters then return nil end
    for _, mob in ipairs(monsters:GetChildren()) do
        local humanoid = mob:FindFirstChildOfClass("Humanoid")
        local normalized = string.lower(mob.Name):gsub("[^%w]", "")
        if humanoid and humanoid.Health > 0 and objectPosition(mob)
            and string.find(normalized, "mondochick", 1, true) then
            return mob
        end
    end
    return nil
end

function Runtime.FarmMondoChick()
    if not Config.AutoFarmMondoChick or Runtime.MeteorPriorityActive then return false end
    if beeCount() < (FIELD_REQUIREMENTS["Mountain Top Field"] or math.huge) then return false end
    local chick = Runtime.FindMondoChick()
    if not chick then
        Runtime.MondoChickPending = false
        return false
    end
    -- LEVEL GATE ( nhu vicious/bonus): chick qua level so voi average hive
    -- la fight khong bao gio xong -> danh 2/3 runtime vo ich. Level cao qua
    -- thi retry sau 30s thay vi cam dau vao ngay.
    do
        local chickLevel = Runtime.MobLevel and Runtime.MobLevel(chick) or nil
        local average = Runtime.HiveAverageLevel and Runtime.HiveAverageLevel() or nil
        if chickLevel and average and chickLevel > average + 10 then
            Runtime.MondoChickRetryAt = os.clock() + 30
            Runtime.MondoChickPending = false
            setStatus("Mondo Chick", string.format("Skipped: lv.%d vs hive avg %.1f - too strong",
                chickLevel, average))
            return false
        end
    end

    Runtime.CurrentField = "Mountain Top Field"
    Runtime.Digging = true
    setStatus("Mondo Chick", "Fighting Mondo Chick | Mountain Top Field")
    local deadline = os.clock() + math.max(30, tonumber(Config.MondoChickFightTimeout) or 120)
    local lastChickPos = nil
    while Runtime.Running and Config.Enabled and not Runtime.MeteorPriorityActive and os.clock() < deadline do
        chick = Runtime.FindMondoChick()
        if not chick then break end
        local position = objectPosition(chick)
        local _, humanoid, root = getCharacter(1)
        if not position or not humanoid or not root then break end
        lastChickPos = position
        if (root.Position - position).Magnitude > 24 then
            tweenTo(CFrame.new(position + Vector3.new(0, 2, 8)), Config.TweenSpeed, "MondoChick")
        else
            -- Hop-free: stand the safe offset; bees do the damage.
            humanoid:Move(Vector3.zero, false)
        end
        Runtime.DigOnce()
        task.wait(0.2)
    end
    sweepTokens(3, "MondoDrop")
    -- Vacuum scatter: chick loot drops across Mountain Top, not just the
    -- standing field - area sweep from the last known chick position.
    if lastChickPos then
        Runtime.SweepAreaLoot(lastChickPos, 120, 15, "MondoDrop")
    end
    Runtime.Digging = false
    Runtime.MondoChickPending = false
    -- Dead or expired: wait 60s before rescanning to avoid retry spam.
    Runtime.MondoChickRetryAt = os.clock() + 60
    task.defer(function() getStats(true) end)
    return true
end

-- BONUS MOB SCANNER ------------------------------------------------------------
-- Opportunistic hunting without a quest: whenever a mob is live or its spawner
-- is ready, fight it. Rules: fight ONLY when the mob's level <= the hive's
-- AVERAGE bee level; Stump Snail is never bonus-farmed (hours-long fight);
-- Coconut Crab is fought HEAD-RIDE style (the Vicious technique).
local function bonusMobLevelAllowed(mob)
    local mobLevel = Runtime.MobLevel(mob)
    local hiveLevel = Runtime.HiveAverageLevel()
    if not mobLevel or not hiveLevel then return true end
    return mobLevel <= hiveLevel
end

function Runtime.ScanBonusMob()
    if not Config.AutoFarmBonusMobs or not Config.Enabled
        or Runtime.MeteorPriorityActive or Runtime.BonusMobBusy
        or Runtime.ViciousBusy or Runtime.PlanterBusy or Runtime.Digging then
        Runtime.BonusMobPending = nil
        return
    end
    -- LIVE-ONLY and NEARBY: spawner "ready" checks are gone on purpose --
    -- Ladybug/Rhino spawners reset every 5 minutes, so "ready" was ALWAYS
    -- true and the character farmed mobs nonstop instead of pollen. Bonus mobs
    -- are now strictly opportunistic: a live mob within BonusMobMaxDistance
    -- of the player (drops bonus loot while passing by), never a trip.
    local _, _, scanRoot = getCharacter(1)
    if not scanRoot then Runtime.BonusMobPending = nil return end
    local maxDistance = math.max(30, tonumber(Config.BonusMobMaxDistance) or 80)
    -- Monsters fetch ONCE per tick (10 routes x re-fetch per route cu la
    -- 10 workspace scans moi 0.25s tick).
    local monstersFolder = workspace:FindFirstChild("Monsters")
    for canonical, route in pairs(Runtime.MobRoutes or {}) do
        if canonical ~= "Stump Snail"
            and os.clock() >= (Runtime.BonusMobRetryAt[canonical] or 0) then
            local live = Runtime.FindLiveQuestMob(canonical, monstersFolder)
            local position = live and objectPosition(live)
            if live and position
                and (scanRoot.Position - position).Magnitude <= maxDistance then
                if bonusMobLevelAllowed(live) then
                    Runtime.BonusMobPending = {
                        Name = canonical, Route = route, Live = live,
                        Field = Runtime.NearestMobField(position, route),
                    }
                    return
                end
                Runtime.BonusMobRetryAt[canonical] = os.clock() + 30
            end
        end
    end
    Runtime.BonusMobPending = nil
end

function Runtime.FarmBonusMob(jobOverride)
    local pending = jobOverride or Runtime.BonusMobPending
    if not pending or (not jobOverride and not Config.AutoFarmBonusMobs)
        or Runtime.MeteorPriorityActive or Runtime.PlanterBusy or Runtime.ViciousBusy then
        if not jobOverride then Runtime.BonusMobPending = nil end
        return false
    end
    local fightTimeout = tonumber(pending.FightTimeout) or tonumber(Config.BonusMobFightTimeout) or 120
    Runtime.BonusMobBusy = true
    Runtime.Digging = true
    local canonical = pending.Name
    local route = pending.Route
    Runtime.CurrentField = pending.Field and pending.Field.Name or Runtime.CurrentField
    setStatus("Bonus mob", canonical .. (pending.Field and (" | " .. pending.Field.Name) or ""))
    local sawLive = false
    if canonical == "Coconut Crab" then
        -- HEAD-RIDE variant: stand on the crab's head and follow continuously -
        -- the chained anchor-grace keeps the character from falling (Vicious
        -- ride technique). Dig stays rate-limited to the dig cadence.
        local deadline = os.clock() + math.max(30, fightTimeout)
        while Runtime.Running and Config.Enabled and not Runtime.MeteorPriorityActive
            and os.clock() < deadline do
            local mob = Runtime.FindLiveQuestMob(canonical)
            if not mob then break end
            local mobPosition = objectPosition(mob)
            local _, humanoid, root = getCharacter(1)
            if not mobPosition or not humanoid or not root then break end
            sawLive = true
            -- Re-check the level gate on the live mob (a spawner-path mob only
            -- reveals its level once spawned).
            if not bonusMobLevelAllowed(mob) then
                setStatus("Bonus mob", string.format("Skip %s: level above hive average", canonical))
                Runtime.BonusMobRetryAt[canonical] = os.clock() + 60
                break
            end
            local mobHeight = 8
            pcall(function() mobHeight = mob:GetExtentsSize().Y end)
            local rideTarget = CFrame.new(mobPosition
                + Vector3.new(0, math.clamp(mobHeight * 0.5, 3, 12) + 3, 0))
            -- A mid-fight cancelMovement clears MaterialCombat; re-assert so the
            -- avoid worker never treats the mob we are riding as a threat.
            Runtime.MaterialCombat = true
            Runtime.Digging = true
            if (root.Position - rideTarget.Position).Magnitude > 2 then
                tweenTo(rideTarget, Config.TokenTweenSpeed, "BonusMob", nil, true)
            else
                humanoid:Move(Vector3.zero, false)
                Runtime.TweenRootReleaseAt = os.clock() + GLIDE_ANCHOR_GRACE
            end
            if os.clock() >= (Runtime.LastVicToolCollect or 0) + 0.2 then
                Runtime.LastVicToolCollect = os.clock()
                Runtime.DigOnce()
            end
            task.wait(0.05)
        end
    else
        -- Normal mobs: FarmQuestMob-style fight (retween when far, hop-dodge,
        -- ToolCollect; wait out the spawn window when only the spawner was ready).
        local destination = pending.Field and fieldPoint(pending.Field)
            or objectPosition(pending.Spawner or pending.Live)
        if destination then
            tweenTo(CFrame.new(destination + Vector3.new(0, 3, 0)), Config.TweenSpeed, "BonusMob")
        end
        local deadline = os.clock() + math.max(6, fightTimeout)
        local spawnDeadline = os.clock() + math.max(2, tonumber(Config.QuestMobSpawnWait) or 12)
        while Runtime.Running and Config.Enabled and not Runtime.MeteorPriorityActive
            and os.clock() < deadline do
            local mob = Runtime.FindLiveQuestMob(canonical)
            if not mob then
                if sawLive or os.clock() >= spawnDeadline then break end
                task.wait(0.2)
            else
                if not bonusMobLevelAllowed(mob) then
                    Runtime.BonusMobRetryAt[canonical] = os.clock() + 60
                    break
                end
                sawLive = true
                local position = objectPosition(mob)
                local _, humanoid, root = getCharacter(1)
                if not position or not humanoid or not root then break end
                if (root.Position - position).Magnitude > (tonumber(Config.MobScanRadius) or 55) then
                    tweenTo(CFrame.new(position + Vector3.new(0, 2, 8)), Config.TweenSpeed, "BonusMob")
                elseif (root.Position - position).Magnitude < 6 then
                    -- Hop-free dodge: contact range -> backstep glide to offset.
                    tweenTo(CFrame.new(position + Vector3.new(0, 2, 8)), Config.TokenTweenSpeed, "BonusMob", nil, true)
                else
                    humanoid:Move(Vector3.zero, false)
                end
                Runtime.DigOnce()
                task.wait(0.2)
            end
        end
    end
    if sawLive and Config.AutoTokens then sweepTokens(3, "BonusDrop") end
    Runtime.Digging = false
    Runtime.MaterialCombat = false
    Runtime.BonusMobBusy = false
    Runtime.BonusMobPending = nil
    -- The kill puts the spawner on its real cooldown; route.Cooldown is the
    -- fallback when MonsterTimes has not replicated yet.
    Runtime.BonusMobRetryAt[canonical] = os.clock() + math.max(60, tonumber(route.Cooldown) or 300)
    task.defer(function() getStats(true) end)
    return true
end

-- Boss scheduler: cooldown-aware kills of the four world bosses, independent
-- of quests. Reuses the bonus-mob combat (crab head-ride) with a per-boss
-- timeout; snail gets a bounded chip pass (its HP persists across sessions).
-- Level gate = bonusMobLevelAllowed (mob level <= hive average) checked on the
-- LIVE mob, plus a pre-check so a too-strong live boss is never walked to.
Runtime.BossRetryAt = Runtime.BossRetryAt or {}
local BOSS_ORDER = {"Coconut Crab", "King Beetle", "Tunnel Bear", "Stump Snail"}
function Runtime.BossSchedulerStep()
    if not Config.AutoBossScheduler or not Config.Enabled or Runtime.MeteorPriorityActive then
        return false
    end
    if Runtime.Converting or Runtime.PlanterBusy or Runtime.ViciousBusy or Runtime.BonusMobBusy
        or Runtime.BossBusy or Runtime.Digging or Runtime.QuestFarming or Runtime.ViciousClaimBusy
        or Runtime.MovementOwner ~= nil then
        return false
    end
    local now = os.clock()
    if now < (Runtime.BossCheckAt or 0) then return false end
    Runtime.BossCheckAt = now + math.max(10, tonumber(Config.BossCheckInterval) or 30)
    if Config.AutoConvert and select(1, pollenRatio()) >= Config.ConvertPercent then return false end
    local stats = getStats(false)
    if type(stats) ~= "table" then return false end
    local spawners = workspace:FindFirstChild("MonsterSpawners")
    for _, name in ipairs(BOSS_ORDER) do
        if now >= (Runtime.BossRetryAt[name] or 0) then
            local route = Runtime.MobRoutes[name]
            if route then
                local job
                local live = Runtime.FindLiveQuestMob(name)
                if live then
                    if bonusMobLevelAllowed(live) then
                        local field = Runtime.NearestMobField(objectPosition(live), route)
                        if field or route.AllowNoField then
                            job = {Name = name, Route = route, Live = live, Field = field}
                        end
                    else
                        setStatus("Boss scheduler", string.format("Skip %s: level above hive average", name))
                        Runtime.BossRetryAt[name] = now + 600
                    end
                elseif spawners then
                    for _, spawnerName in ipairs(route.Spawners or {}) do
                        local spawner = spawners:FindFirstChild(spawnerName)
                        if spawner and Runtime.QuestMobSpawnerReady(spawner, route, stats) then
                            local field = Runtime.NearestMobField(objectPosition(spawner), route)
                            if field or route.AllowNoField then
                                job = {Name = name, Route = route, Spawner = spawner, Field = field}
                                break
                            end
                        end
                    end
                end
                if job then
                    job.FightTimeout = name == "Stump Snail"
                        and (tonumber(Config.BossSnailChipSeconds) or 180)
                        or (tonumber(Config.BossFightTimeout) or 300)
                    local origin = objectPosition(job.Live or job.Spawner)
                        or (job.Field and fieldPoint(job.Field))
                    Runtime.BossBusy = true
                    setStatus("Boss scheduler", name)
                    local ok, fought = xpcall(function() return Runtime.FarmBonusMob(job) end, debug.traceback)
                    if not ok then
                        Runtime.BonusMobBusy = false
                        Runtime.Digging = false
                        Runtime.MaterialCombat = false
                        reportError("BossScheduler", fought)
                    end
                    Runtime.BossBusy = false
                    if ok and fought then
                        Runtime.BossRetryAt[name] = os.clock() + math.max(60, tonumber(route.Cooldown) or 300)
                        if origin and Config.AutoTokens then
                            Runtime.SweepAreaLoot(origin, tonumber(Config.BossLootRadius) or 150,
                                tonumber(Config.BossLootSweepSeconds) or 20, "BossDrop")
                        end
                        return true
                    end
                    Runtime.BossRetryAt[name] = os.clock() + 600
                    return false
                end
            end
        end
    end
    return false
end

-- HONEYSTORM ----------------------------------------------------------------
-- Honeystorm is a TOY (workspace.Toys.Honeystorm), not a workspace happening:
-- fire ToyEvent when its server cooldown is up, then farm Clover Field and
-- sweep tokens while the storm rains honey tokens. Confirmation is ONLY a
-- ToyTimes stamp advance (fresh stats read) - never the remote's return value.
function Runtime.HoneystormStep()
    if not Config.AutoHoneystorm or not Config.Enabled or Runtime.MeteorPriorityActive then
        return false
    end
    if Runtime.Converting or Runtime.PlanterBusy or Runtime.ViciousBusy or Runtime.BonusMobBusy
        or Runtime.BossBusy or Runtime.Digging or Runtime.QuestFarming or Runtime.ViciousClaimBusy
        or Runtime.HoneystormBusy or Runtime.PuffshroomBusy or Runtime.MovementOwner ~= nil then
        return false
    end
    local now = os.clock()
    if now < (Runtime.HoneystormCheckAt or 0) then return false end
    Runtime.HoneystormCheckAt = now + 30
    if not Runtime.HoneystormProbeDone then
        Runtime.HoneystormProbeDone = true
        local happenings = workspace:FindFirstChild("Happenings")
        warn(string.format("[BSS Kaitun] Honeystorm probe: workspace.Happenings %s"
            .. " (external-storm object unverified - toy-driven only)",
            happenings and "present" or "absent"))
    end
    local toysFolder = workspace:FindFirstChild("Toys")
    local toy = toysFolder and toysFolder:FindFirstChild("Honeystorm")
    if not toy then
        Runtime.HoneystormCheckAt = now + 600
        if not Runtime.HoneystormMissingWarned then
            Runtime.HoneystormMissingWarned = true
            warn("[BSS Kaitun] Toy 'Honeystorm' khong ton tai trong workspace.Toys - park 10 phut")
        end
        return false
    end
    local cooldown = 3600
    local cooldownValue = toy:FindFirstChild("Cooldown")
    if cooldownValue and cooldownValue:IsA("ValueBase") then
        cooldown = math.max(60, tonumber(cooldownValue.Value) or cooldown)
    end
    local stats = getStats(false)
    local toyTimes = type(stats) == "table" and stats.ToyTimes or nil
    local lastUse = type(toyTimes) == "table" and tonumber(toyTimes.Honeystorm) or nil
    local remaining = lastUse and math.max(0, cooldown - (MaterialSystem.Clock() - lastUse)) or 0
    if remaining > 0 then
        Runtime.HoneystormCheckAt = now + math.clamp(remaining, 5, 300)
        return false
    end
    if not remoteCall("ToyEvent", "Honeystorm") then
        Runtime.HoneystormCheckAt = now + 90
        return false
    end
    local function stamped()
        local fresh = getStats(true)
        local freshTimes = type(fresh) == "table" and fresh.ToyTimes or nil
        return type(freshTimes) == "table" and tonumber(freshTimes.Honeystorm) or nil
    end
    local recorded = stamped()
    if not recorded or (lastUse and recorded <= lastUse) then
        task.wait(2)
        recorded = stamped()
    end
    if not recorded or (lastUse and recorded <= lastUse) then
        Runtime.HoneystormCheckAt = now + 120
        setStatus("Honeystorm", "tap unconfirmed - retrying later")
        return false
    end
    Runtime.HoneystormCheckAt = os.clock() + cooldown
    Runtime.HoneystormBusy = true
    setStatus("Honeystorm", "Storm active | farming Clover Field")
    local field = findField("Clover Field")
    local deadline = os.clock() + math.max(5, tonumber(Config.HoneystormSweepSeconds) or 35)
    while Runtime.Running and Config.Enabled and not Runtime.MeteorPriorityActive
        and os.clock() < deadline do
        if Config.AutoFarmFireflies and Runtime.FireflyPending and not Runtime.FireflyBusy then break end
        if Config.AutoConvert and pollenRatio() >= Config.ConvertPercent then
            Runtime.Digging = false
            -- convertPollen gates on HoneystormBusy: drop it for our own convert.
            Runtime.HoneystormBusy = false
            convertPollen()
            Runtime.HoneystormBusy = true
        elseif field then
            farmStep(math.max(0.5, tonumber(Config.SproutFarmSlice) or 3),
                field, "Honeystorm", "Honeystorm | Clover Field")
        end
        sweepTokens(1, "HoneystormDrop")
        task.wait(0.05)
    end
    Runtime.Digging = false
    Runtime.HoneystormBusy = false
    return true
end

-- PUFFSHROOM CHASE ----------------------------------------------------------
-- Detection is atlas-verified: workspace.Happenings.Puffshrooms, name/rarity/
-- level from Puffball Top.Attachment.Gui.NameRow.TextLabel, remaining time from
-- Gui.BarRow.Bar.NumberLabel ("m:ss" or "Ns"), position from Puffball Stem.
local PUFF_RARITY_RANK = {Common = 1, Rare = 2, Epic = 3, Legendary = 4, Mythic = 5}

-- PERF: atlas dùng cache event-driven (tracked.puffshrooms nạp bằng ChildAdded/
-- ChildRemoved trên workspace.Happenings.Puffshrooms) thay vì GetChildren() mỗi
-- lần tìm. Scanner gọi FindPuffshroom ~4Hz kể cả lúc KHÔNG có puff: polling
-- GetChildren + FindFirstChild("Happenings") mỗi nhịp đốt CPU vô ích trên cloud
-- phone. Cache rỗng -> next() = nil trả ngay, zero traversal. Connection đi qua
-- connect() nên pruneConnections() dọn khi folder chết; self-prune Parent = nil
-- phòng ChildRemoved trượt (burst giữa vòng farm).
local trackedPuffshrooms = {}
local puffTrackingFolder = nil
local function ensurePuffTracking()
    local happenings = workspace:FindFirstChild("Happenings")
    local folder = happenings and happenings:FindFirstChild("Puffshrooms")
    if not folder then
        if puffTrackingFolder then
            trackedPuffshrooms = {}
            puffTrackingFolder = nil
        end
        return nil
    end
    if puffTrackingFolder == folder then return folder end
    puffTrackingFolder = folder
    trackedPuffshrooms = {}
    for _, puff in ipairs(folder:GetChildren()) do trackedPuffshrooms[puff] = true end
    connect(folder.ChildAdded, function(puff)
        if puffTrackingFolder == folder then trackedPuffshrooms[puff] = true end
    end)
    connect(folder.ChildRemoved, function(puff)
        if puffTrackingFolder == folder then trackedPuffshrooms[puff] = nil end
    end)
    return folder
end

function Runtime.FindPuffshroom(minRarity)
    if not ensurePuffTracking() or next(trackedPuffshrooms) == nil then return nil end
    local _, _, root = getCharacter(1)
    local minRank = PUFF_RARITY_RANK[minRarity or "Common"] or 1
    local crabLive, mondoLive = nil, nil
    local best = nil
    for puff in pairs(trackedPuffshrooms) do
        if puff.Parent == nil then
            trackedPuffshrooms[puff] = nil
            continue
        end
        local top = puff:FindFirstChild("Puffball Top")
        local stem = puff:FindFirstChild("Puffball Stem")
        local attachment = top and top:FindFirstChild("Attachment")
        local gui = attachment and attachment:FindFirstChild("Gui")
        local nameRow = gui and gui:FindFirstChild("NameRow")
        local nameLabel = nameRow and nameRow:FindFirstChild("TextLabel")
        if stem and nameLabel then
            local text = tostring(nameLabel.Text or "")
            local rarity = string.match(text, "(%a*)%s+Puffshroom") or "Common"
            local level = tonumber(string.match(text, "Lvl (%d+)")) or 1
            local rank = PUFF_RARITY_RANK[rarity] or 1
            local remaining = math.huge
            local barRow = gui:FindFirstChild("BarRow")
            local bar = barRow and barRow:FindFirstChild("Bar")
            local numberLabel = bar and bar:FindFirstChild("NumberLabel")
            if numberLabel then
                local timerText = tostring(numberLabel.Text or "")
                local minutes, seconds = string.match(timerText, "(%d+):(%d+)")
                if minutes then
                    remaining = tonumber(minutes) * 60 + tonumber(seconds)
                else
                    remaining = tonumber(string.match(timerText, "%d+")) or math.huge
                end
            end
            local position = objectPosition(stem)
            local field = position and flowerFieldAtPosition(position, 8)
            -- Atlas self-prune: puff sắp nổ (<10s) bỏ khỏi cache luôn, khỏi parse lại.
            if remaining < 10 then
                trackedPuffshrooms[puff] = nil
                continue
            end
            if rank >= minRank and position and field then
                -- Atlas skips: Coconut Field while the crab is alive, Mountain
                -- Top while the Mondo Chick is alive (fight owns the field).
                if field.Name == "Coconut Field" then
                    if crabLive == nil then
                        crabLive = Runtime.FindLiveQuestMob("Coconut Crab") ~= nil
                    end
                    if crabLive then continue end
                elseif field.Name == "Mountain Top Field" then
                    if mondoLive == nil then
                        mondoLive = type(Runtime.FindMondoChick) == "function"
                            and Runtime.FindMondoChick() ~= nil
                    end
                    if mondoLive then continue end
                end
                local distance = root and (root.Position - position).Magnitude or 0
                if not best or level > best.Level
                    or (level == best.Level and distance < best.Distance) then
                    best = {Model = puff, Position = position, Field = field,
                        Rarity = rarity, Rank = rank, Level = level, Distance = distance}
                end
            end
        end
    end
    return best
end

function Runtime.FarmPuffshroom()
    if not Config.AutoFarmPuffshrooms or not Config.Enabled or Runtime.MeteorPriorityActive then
        return false
    end
    if Runtime.PuffshroomBusy or Runtime.Converting or Runtime.PlanterBusy or Runtime.ViciousBusy
        or Runtime.BossBusy or Runtime.HoneystormBusy then
        return false
    end
    local job = Runtime.FindPuffshroom()
    if not job then
        Runtime.PuffshroomPending = false
        return false
    end
    Runtime.PuffshroomBusy = true
    Runtime.Digging = true
    Runtime.CurrentField = job.Field and job.Field.Name or Runtime.CurrentField
    setStatus("Puffshroom", job.Rarity .. " lv." .. job.Level .. " | " .. tostring(Runtime.CurrentField))
    local handled = false
    local deadline = os.clock() + math.max(30, tonumber(Config.PuffshroomMaxSeconds) or 300)
    local lastPosition = job.Position
    while Runtime.Running and Config.Enabled and not Runtime.MeteorPriorityActive
        and os.clock() < deadline do
        local iterStart = os.clock()
        if Config.AutoFarmFireflies and Runtime.FireflyPending and not Runtime.FireflyBusy then break end
        -- Sprout pending: farmStep sẽ return NGAY lập tức mỗi vòng -> vòng puff
        -- quay 20Hz (tween chồng tween + setStatus liên tục) = lag đúng lúc
        -- farm Honeysuckle. Nhường sprout cho scheduler như firefly.
        if Config.AutoFarmSprouts and Runtime.SproutPending and not Runtime.SproutBusy then break end
        local puff = job.Model
        if not (puff.Parent ~= nil and puff:IsDescendantOf(workspace)) then
            -- Burst: trail to an equal-or-higher rarity puff (atlas behavior),
            -- otherwise stop and vacuum the burst loot below.
            local nextJob = Runtime.FindPuffshroom(job.Rarity)
            if not nextJob or nextJob.Model == puff then break end
            job = nextJob
            Runtime.CurrentField = job.Field and job.Field.Name or Runtime.CurrentField
            setStatus("Puffshroom", "Trail | " .. job.Rarity .. " lv." .. job.Level)
        end
        lastPosition = job.Position
        if Config.AutoConvert and pollenRatio() >= Config.ConvertPercent then
            Runtime.Digging = false
            -- convertPollen gates on PuffshroomBusy: drop it for our own convert.
            Runtime.PuffshroomBusy = false
            convertPollen()
            Runtime.PuffshroomBusy = true
            Runtime.Digging = true
        else
            local _, _, root = getCharacter(1)
            if root and (root.Position - job.Position).Magnitude > 12
                and os.clock() >= (Runtime.NextPuffApproachAt or 0) then
                Runtime.NextPuffApproachAt = os.clock() + 0.5
                tweenTo(CFrame.new(job.Position + Vector3.new(0, 2, 0)), Config.TweenSpeed, "Puffshroom")
            end
            if job.Field then
                local worked = farmStep(math.max(0.5, tonumber(Config.SproutFarmSlice) or 3),
                    job.Field, "Puffshroom",
                    job.Rarity .. " Puffshroom lv." .. job.Level .. " | " .. job.Field.Name)
                handled = worked or handled
            end
        end
        sweepTokens(1, "PuffDrop")
        -- Nhịp tối thiểu 0.25s/vòng: farmStep có thể return sớm (convert/sprout
        -- pending) khiến vòng lặp quay 20Hz; nghỉ bù cho đủ nhịp để không đốt
        -- CPU + không spam tween/status mỗi 0.05s.
        local elapsed = os.clock() - iterStart
        task.wait(elapsed < 0.2 and (0.25 - elapsed) or 0.05)
    end
    if lastPosition and not Runtime.MeteorPriorityActive then
        Runtime.SweepAreaLoot(lastPosition, 25, 10, "PuffDrop")
    end
    Runtime.Digging = false
    Runtime.PuffshroomBusy = false
    Runtime.PuffshroomPending = false
    return handled
end

-- MEMORY MATCH --------------------------------------------------------------
-- Toy-triggered minigame solver. Board/card paths are atlas-verified; the flip
-- goes through the game's own RegisterTileSelected(matchGame, tile) with the
-- active game pulled from MemoryMatchManager.SetActiveGame's upvalue #2.
local MEMORY_MATCH_TOYS = {
    {Name = "Memory Match", Bees = 10, Honey = 25000},
    {Name = "Mega Memory Match", Bees = 15, Honey = 500000},
    {Name = "Night Memory Match", Bees = 30, Honey = 5000000, NightOnly = true},
    {Name = "Extreme Memory Match", Bees = 35, Honey = 25000000},
}
Runtime.MemoryMatchToyRetryAt = Runtime.MemoryMatchToyRetryAt or {}

function Runtime.FindMemoryMatchBoard()
    local playerGui = Player:FindFirstChildOfClass("PlayerGui")
    local screenGui = playerGui and playerGui:FindFirstChild("ScreenGui")
    local layer = screenGui and screenGui:FindFirstChild("MinigameLayer")
    if not layer or not layer.Visible then return nil end
    for _, child in ipairs(layer:GetChildren()) do
        local pos = child.Position
        if not (pos and pos.Y and pos.Y.Scale == 1) then
            local grid = child:FindFirstChild("GuiGrid")
            local chances = child:FindFirstChild("ChancesFrame")
            local countLabel = chances and chances:FindFirstChild("CountLabel")
            if grid and countLabel and tostring(countLabel.Text) ~= "0" then
                local tiles = {}
                for _, tile in ipairs(grid:GetChildren()) do
                    if tile:FindFirstChild("MemoryMatchGuiSlot") then
                        table.insert(tiles, tile)
                    end
                end
                if #tiles > 0 then
                    return {Frame = child, Grid = grid, CountLabel = countLabel, Tiles = tiles}
                end
            end
        end
    end
    return nil
end

-- Unrevealed tiles show the placeholder image (3690982763) -> nil, so the
-- solver treats them as unknown. ObjBorder.Visible = currently revealed.
local function memoryMatchCard(tile)
    local ok, card = pcall(function()
        return tile.StageGrow.StagePop.StageFlip.ObjCard.ObjContent.GuiTile.StageGrow.StagePop.StageFlip.ObjCard
    end)
    if not ok or not card then return nil end
    local content = card:FindFirstChild("ObjContent")
    local image = content and content:FindFirstChild("ObjImage")
    if not image then return nil end
    local id = string.match(tostring(image.Image or ""), "%d+")
    if not id or id == "3690982763" then return nil end
    local count = 1
    local textCount = image:FindFirstChild("TextCount")
    if textCount then
        count = tonumber((string.gsub(tostring(textCount.Text or ""), "x", ""))) or 1
    end
    local border = card:FindFirstChild("ObjBorder")
    return {Id = id, Count = count, Revealed = border ~= nil and border.Visible == true}
end

local function memoryMatchFlipSetup()
    local ok, result = pcall(function()
        local managerModule = ReplicatedStorage:FindFirstChild("MemoryMatchManager")
        local guiFolder = ReplicatedStorage:FindFirstChild("Gui")
        local guiModule = guiFolder and guiFolder:FindFirstChild("MemoryMatch")
        if not managerModule or not guiModule then return nil end
        local register = require(guiModule).RegisterTileSelected
        local setActive = require(managerModule).SetActiveGame
        local getupvalue = (debug and debug.getupvalue) or rawget(ENV, "getupvalue")
        if type(register) ~= "function" or type(setActive) ~= "function"
            or type(getupvalue) ~= "function" then return nil end
        local matchGame = getupvalue(setActive, 2)
        if not matchGame or not matchGame.Grid then return nil end
        return {Register = register, Game = matchGame}
    end)
    if ok then return result end
    return nil
end

function Runtime.TriggerMemoryMatchToy()
    local stats = getStats(false)
    local serverNow = MaterialSystem.Clock()
    local toysFolder = workspace:FindFirstChild("Toys")
    local bees = beeCount()
    local honey = liveCoreValue("Honey") or 0
    local clockTime = Lighting.ClockTime
    local isNight = clockTime >= 19 or clockTime <= 5
    for _, entry in ipairs(MEMORY_MATCH_TOYS) do
        if bees >= entry.Bees and honey > entry.Honey
            and (not entry.NightOnly or isNight)
            and os.clock() >= (Runtime.MemoryMatchToyRetryAt[entry.Name] or 0) then
            local toy = toysFolder and toysFolder:FindFirstChild(entry.Name)
            if not toy then
                Runtime.MemoryMatchToyRetryAt[entry.Name] = os.clock() + 600
            else
                local cooldown = 600
                local cooldownValue = toy:FindFirstChild("Cooldown")
                if cooldownValue and cooldownValue:IsA("ValueBase") then
                    cooldown = math.max(60, tonumber(cooldownValue.Value) or cooldown)
                end
                local toyTimes = type(stats) == "table" and stats.ToyTimes or nil
                local lastUse = type(toyTimes) == "table" and tonumber(toyTimes[entry.Name]) or nil
                local remaining = lastUse and math.max(0, cooldown - (serverNow - lastUse)) or 0
                if remaining > 0 then
                    Runtime.MemoryMatchToyRetryAt[entry.Name] = os.clock() + math.clamp(remaining, 5, 300)
                else
                    Runtime.MemoryMatchToyRetryAt[entry.Name] = os.clock() + 90
                    if remoteCall("ToyEvent", entry.Name) then
                        local function stamped()
                            local fresh = getStats(true)
                            local freshTimes = type(fresh) == "table" and fresh.ToyTimes or nil
                            return type(freshTimes) == "table" and tonumber(freshTimes[entry.Name]) or nil
                        end
                        local recorded = stamped()
                        if not recorded or (lastUse and recorded <= lastUse) then
                            task.wait(2)
                            recorded = stamped()
                        end
                        if recorded and not (lastUse and recorded <= lastUse) then
                            Runtime.MemoryMatchToyRetryAt[entry.Name] = os.clock() + cooldown
                            -- The board opens async after the tap: poll up to 2s.
                            local deadline = os.clock() + 2
                            local board = nil
                            repeat
                                board = Runtime.FindMemoryMatchBoard()
                                if board then break end
                                task.wait(0.1)
                            until os.clock() >= deadline
                            if board then return board end
                        end
                    end
                end
            end
        end
    end
    return nil
end

function Runtime.SolveMemoryMatch(board)
    local setup = memoryMatchFlipSetup()
    if not setup then
        Runtime.MemoryMatchCheckAt = os.clock() + 600
        if not Runtime.MemoryMatchFlipWarned then
            Runtime.MemoryMatchFlipWarned = true
            warn("[BSS Kaitun] Memory Match: khong lay duoc matchGame/RegisterTileSelected - park 10 phut")
        end
        return false
    end
    Runtime.MemoryMatchBusy = true
    setStatus("Memory Match", "Solving board")
    local memory, matched = {}, {}
    local attempts, flips = 0, 0
    local maxAttempts = math.max(1, tonumber(Config.MemoryMatchMaxAttempts) or 20)
    local function flip(index)
        if Runtime.MeteorPriorityActive then return false end
        local okTile, tile = pcall(setup.Game.Grid.GetTileAtIndex, setup.Game.Grid, index)
        if not okTile or not tile then return false end
        local okFlip = pcall(setup.Register, setup.Game, tile)
        flips += 1
        task.wait(0.3)
        return okFlip
    end
    while Runtime.Running and Config.Enabled and not Runtime.MeteorPriorityActive
        and attempts < maxAttempts do
        if tostring(board.CountLabel.Text) == "0" then break end
        if setup.Game.Finished then break end
        if not board.Frame.Parent or board.Frame.Visible == false then break end
        attempts += 1
        local unknown = {}
        for i, tile in ipairs(board.Tiles) do
            if not matched[i] then
                local card = memoryMatchCard(tile)
                if card then
                    memory[i] = card
                elseif not memory[i] then
                    table.insert(unknown, i)
                end
            end
        end
        -- 1) Known pair (same image id + same count): flip both, mark matched.
        local pairA, pairB = nil, nil
        for i, card in pairs(memory) do
            if not matched[i] then
                for j, other in pairs(memory) do
                    if j > i and not matched[j]
                        and card.Id == other.Id and card.Count == other.Count then
                        pairA, pairB = i, j
                        break
                    end
                end
            end
            if pairA then break end
        end
        if pairA then
            if not memory[pairA].Revealed then flip(pairA) end
            if not memory[pairB].Revealed then flip(pairB) end
            matched[pairA], matched[pairB] = true, true
        elseif #unknown >= 2 then
            -- 2) Explore two unknown tiles and record what they reveal.
            flip(unknown[1])
            local cardA = memoryMatchCard(board.Tiles[unknown[1]])
            if cardA then memory[unknown[1]] = cardA end
            flip(unknown[2])
            local cardB = memoryMatchCard(board.Tiles[unknown[2]])
            if cardB then memory[unknown[2]] = cardB end
        elseif #unknown == 1 then
            flip(unknown[1])
            local card = memoryMatchCard(board.Tiles[unknown[1]])
            if card then memory[unknown[1]] = card end
        else
            break
        end
    end
    Runtime.MemoryMatchBusy = false
    Runtime.MemoryMatchCheckAt = os.clock() + 30
    if flips > 0 then
        setStatus("Memory Match", string.format("Done | %d flips", flips))
    end
    return flips > 0
end

function Runtime.MemoryMatchStep()
    if not Config.AutoMemoryMatch or not Config.Enabled or Runtime.MeteorPriorityActive then
        return false
    end
    if Runtime.Converting or Runtime.PlanterBusy or Runtime.ViciousBusy or Runtime.BonusMobBusy
        or Runtime.BossBusy or Runtime.HoneystormBusy or Runtime.PuffshroomBusy
        or Runtime.Digging or Runtime.QuestFarming or Runtime.ViciousClaimBusy
        or Runtime.MemoryMatchBusy or Runtime.MovementOwner ~= nil then
        return false
    end
    local now = os.clock()
    if now < (Runtime.MemoryMatchCheckAt or 0) then return false end
    Runtime.MemoryMatchCheckAt = now + 30
    -- A board already open (our tap or the player's) is solved first.
    local board = Runtime.FindMemoryMatchBoard() or Runtime.TriggerMemoryMatchToy()
    if not board then return false end
    return Runtime.SolveMemoryMatch(board)
end

-- Vicious always-on: no material planner needed - whenever a live vic spawns
-- (night), fight it and bank stingers. Level gate: only fight vic whose level
-- is BELOW the hive average (read from the real hive); skip stronger ones.
function Runtime.ViciousLevelAllowed(mob)
    if not Config.ViciousRespectHiveLevel then return true end
    local mobLevel = Runtime.MobLevel(mob)
    local hiveLevel = Runtime.HiveAverageLevel()
    if not mobLevel or not hiveLevel then return true end
    return mobLevel < hiveLevel
end

function Runtime.FarmViciousAlways()
    if not Config.AutoFarmViciousAlways or not Config.AutoFarmVicious then return false end
    if Runtime.MeteorPriorityActive or Runtime.ViciousBusy then return false end
    local mob = MaterialSystem.FindVicious()
    if not mob then
        Runtime.ViciousPending = false
        return false
    end
    if not Runtime.ViciousLevelAllowed(mob) then
        local mobLevel = Runtime.MobLevel(mob) or 0
        local hiveLevel = Runtime.HiveAverageLevel() or 0
        setStatus("Vicious Bee", string.format("Skip: vic lv.%d >= hive avg lv.%.1f", mobLevel, hiveLevel))
        Runtime.ViciousPending = false
        Runtime.ViciousRetryAt = os.clock() + 30
        return false
    end
    return MaterialSystem.FarmVicious()
end

function MaterialSystem.PlanterData()
    local planters = MaterialSystem.LocalPlanters
    if type(planters) ~= "table"
        or type(planters.LoadPlanter) ~= "function" then return {} end
    local getUpvalues = (debug and debug.getupvalues) or rawget(ENV, "getupvalues")
    if type(getUpvalues) ~= "function" then return {} end
    local ok, upvalues = pcall(getUpvalues, planters.LoadPlanter)
    if not ok or type(upvalues) ~= "table" then return {} end
    local result, seen = {}, {}
    for _, candidate in pairs(upvalues) do
        if type(candidate) == "table" then
            for _, data in pairs(candidate) do
                if type(data) == "table" and data.IsMine and data.ActorID and data.Pos
                    and not seen[data.ActorID] then
                    seen[data.ActorID] = true
                    table.insert(result, data)
                end
            end
        end
    end
    return result
end

function MaterialSystem.PlanterProgress(data)
    -- nil = growth unreadable (Gui not replicated yet): callers must skip the
    -- planter instead of treating it as 0% (which wedged the slot forever).
    local gui = data and data.Gui
    if not (gui and gui.Bar and gui.Bar.FillBar) then return nil end
    local ok, value = pcall(function()
        return gui.Bar.FillBar.Size.X.Scale / math.max(0.001, gui.Bar.Size.X.Scale)
    end)
    return ok and math.clamp(tonumber(value) or 0, 0, 1) or nil
end

function MaterialSystem.PlanterName(data)
    if data and data.PotModel then return tostring(data.PotModel) end
    return ""
end

function MaterialSystem.ChoosePlanter(stats, active)
    -- INVENTORY-GATED choice: a planter is only planted when the player
    -- OWNS a spare one - Amount() reads the owned count (stats.Eggs, with
    -- a live Player.Eggs fallback) and subtracts the ones already growing.
    -- Names verified against the place model's Planter Pots catalog.
    local folder = ReplicatedStorage:FindFirstChild("LocalPlanters")
    folder = folder and folder:FindFirstChild("Planter Pots")
    if not folder then return nil end
    local used = {}
    for _, data in ipairs(active) do
        local name = MaterialSystem.PlanterName(data)
        used[name] = (used[name] or 0) + 1
    end
    local priority = {
        "Blue Clay Planter", "Tacky Planter", "Candy Planter", "Plastic Planter",
        "Paper Planter", "Red Clay Planter", "Pesticide Planter", "Heat-Treated Planter",
        "Hydroponic Planter", "Petal Planter", "The Planter Of Plenty",
        "Festive Planter", "Ticket Planter", "Sticker Planter",
    }
    local available = {}
    for _, model in ipairs(folder:GetChildren()) do available[model.Name] = true end
    for _, name in ipairs(priority) do
        if available[name] and MaterialSystem.Amount(name, stats) > (used[name] or 0) then return name end
    end
    for name in pairs(available) do
        if MaterialSystem.Amount(name, stats) > (used[name] or 0) then return name end
    end
    -- DIAGNOSTIC: catalog co item nhung Amount == 0 het -> Amount lookup
    -- sai nguon (Player.Eggs naming?) - canh bao mot lan de khong chet im.
    if not Runtime.PlanterAmountWarned and Runtime.BootstrapComplete then
        Runtime.PlanterAmountWarned = true
        -- available la dict (khong phai array): #available luon = 0.
        local catalogCount = 0
        for _ in pairs(available) do catalogCount += 1 end
        warn("[BSS Kaitun] Planter catalog co " .. catalogCount
            .. " loai nhung khong loai nao duoc dem duoc - kiem tra Player.Eggs naming")
    end
    return nil
end

-- REMOTE ("từ xa") PLANT - blink-plant. The server validates the player's
-- STANDING FIELD when PlayerActivesCommand fires (planter goes into the
-- field under the character), so the trip is the only slow part. Instead
-- of walking: one replicated CFrame write puts the character in the field,
-- the remote fires, the planter spawn is CONFIRMED against LocalPlanters
-- (new ActorID), then one CFrame write returns the character home. Two
-- writes total, no tween, no walk. Returns false when the planter never
-- appears - callers fall back to the legacy walk-and-fire path.
function Runtime.PlantAt(point, planterName)
    if typeof(point) ~= "Vector3" or type(planterName) ~= "string" then return false end
    local _, humanoid, root = getCharacter(2)
    if not root or not humanoid or humanoid.Health <= 0 then return false end
    -- Blink ghi CFrame tho: glide runner dang chay se ghi de len tung frame
    -- va keo character ve route cu -> plant sai field. Chi blink khi mover ranh.
    if Runtime.MovementOwner ~= nil or Runtime.Glide ~= nil then return false end
    local generation = Runtime.TweenGeneration
    local home = root.CFrame
    local wasAnchored = root.Anchored
    pcall(function()
        -- Anchor during the blink so the game physics cannot drift the
        -- character off the field between the write and the remote fire.
        root.Anchored = true
        root.CFrame = CFrame.new(point + Vector3.new(0, 3, 0))
        root.AssemblyLinearVelocity = Vector3.zero
        root.AssemblyAngularVelocity = Vector3.zero
    end)
    task.wait(0.2) -- let the standing field replicate to the server
    if Runtime.TweenGeneration ~= generation or Runtime.Glide ~= nil then
        pcall(function()
            root.CFrame = home
            root.Anchored = wasAnchored
        end)
        return false
    end
    local before = {}
    for _, data in ipairs(MaterialSystem.PlanterData()) do before[data.ActorID] = true end
    remoteCall("PlayerActivesCommand", {Name = planterName})
    local confirmed = false
    local deadline = os.clock() + 1.5
    while os.clock() < deadline and Runtime.Running do
        task.wait(0.1)
        for _, data in ipairs(MaterialSystem.PlanterData()) do
            if not before[data.ActorID] then
                confirmed = true
                break
            end
        end
        if confirmed then break end
    end
    pcall(function()
        root.CFrame = home
        root.AssemblyLinearVelocity = Vector3.zero
        root.Anchored = wasAnchored
    end)
    return confirmed
end

function MaterialSystem.PlanterWork(material, field, stats)
    if not Config.AutoMaterialPlanters or not field
        or os.clock() - Runtime.LastMaterialPlanterAction < Config.MaterialPlanterActionCooldown then return false end
    if material ~= "Honeysuckle" and material ~= "ComfortingVial" and material ~= "RefreshingVial" then
        return false
    end
    -- Shared mover guard with the Auto Planter worker: two tweening movers
    -- would supersede each other and fire remotes from the wrong field.
    if Runtime.PlanterBusy then return false end

    local active = MaterialSystem.PlanterData()
    for _, data in ipairs(active) do
        local position = typeof(data.Pos) == "Vector3" and data.Pos or objectPosition(data.PotModel)
        local progress = MaterialSystem.PlanterProgress(data)
        local planterField = position and flowerFieldAtPosition(position + Vector3.new(0, 4, 0), 8) or nil
        if planterField == field and progress and progress >= Config.MaterialPlanterHarvestPercent then
            Runtime.LastMaterialPlanterAction = os.clock()
            Runtime.PlanterBusy = true
            -- pcall-clear: 1 throw giua busy window khong duoc ket PlanterBusy
            -- (keo ca 2 he planter chet den khi re-execute).
            local okHarvest, harvestErr = pcall(function()
                setStatus("Farm material", "Harvest " .. MaterialSystem.PlanterName(data) .. " @ " .. field.Name)
                tweenTo(CFrame.new(position + Vector3.new(0, 3, 0)), Config.TweenSpeed, "MaterialPlanter")
                return remoteCall("PlanterModelCollect", data.ActorID)
            end)
            Runtime.PlanterBusy = false
            if not okHarvest then reportError("PlanterWork", harvestErr) end
            local ok = okHarvest and select(1, harvestErr) or false
            if ok then
                task.wait(1)
                sweepTokens(3, "PlanterDrop")
            end
            return ok
        end
    end

    if #active >= 3 then return false end
    local planterName = MaterialSystem.ChoosePlanter(stats, active)
    local point = planterName and fieldPoint(field) or nil
    if not planterName or not point then return false end
    Runtime.LastMaterialPlanterAction = os.clock()
    Runtime.PlanterBusy = true
    local okPlant, plantErr = pcall(function()
        setStatus("Farm material", "Plant " .. planterName .. " @ " .. field.Name)
        -- Blink-plant first; the walk is only the fallback for a failed fire.
        local planted = Runtime.PlantAt(point, planterName)
        if not planted then
            tweenTo(CFrame.new(point), Config.TweenSpeed, "MaterialPlanter")
            task.wait(0.35)
            planted = select(1, remoteCall("PlayerActivesCommand", {Name = planterName}))
        end
        return planted and true or false
    end)
    Runtime.PlanterBusy = false
    if not okPlant then reportError("PlanterWork", plantErr) end
    return okPlant and plantErr or false
end

function MaterialSystem.GuiVisible(object)
    -- Object mo coi (Parent nil) = da bi destroy -> khong visible. Vong lap cu
    -- thoat khi current nil va tra TRUE cho object da remove.
    if not object or not object.Parent then return false end
    local current = object
    while current and current ~= Player do
        if current:IsA("GuiObject") and not current.Visible then return false end
        if current:IsA("ScreenGui") and not current.Enabled then return false end
        current = current.Parent
    end
    return true
end

function MaterialSystem.ActivateButton(button)
    if not button or not button:IsA("GuiButton") or not MaterialSystem.GuiVisible(button) then return false end
    local fireSignal = rawget(ENV, "firesignal") or firesignal
    if type(fireSignal) == "function" then
        local ok = pcall(fireSignal, button.MouseButton1Click)
        if ok then return true end
        ok = pcall(fireSignal, button.Activated)
        if ok then return true end
    end
    -- GuiButton KHONG co method Activate (pcall(button.Activate, button) cu
    -- throw error ngoai pcall vi index truoc). Fallback that su: click ao tai
    -- tam button, cong GuiInset tru khi ScreenGui.IgnoreGuiInset.
    return pcall(function()
        local screen = button:FindFirstAncestorWhichIsA("ScreenGui")
        local inset = Vector2.zero
        if screen and not screen.IgnoreGuiInset then
            inset = game:GetService("GuiService"):GetGuiInset()
        end
        local center = button.AbsolutePosition + button.AbsoluteSize * 0.5 + inset
        local input = game:GetService("VirtualInputManager")
        input:SendMouseButtonEvent(center.X, center.Y, 0, true, game, 0)
        task.wait(0.05)
        input:SendMouseButtonEvent(center.X, center.Y, 0, false, game, 0)
    end)
end

function MaterialSystem.IsNectarMenu(object)
    local current, depth = object, 0
    while current and current ~= Player and depth < 10 do
        local name = string.lower(current.Name):gsub("[^%w]", "")
        if name:find("nectar", 1, true) or name:find("condenser", 1, true) then return true end
        current = current.Parent
        depth += 1
    end
    return false
end

function MaterialSystem.FindCondenser()
    local cached = Runtime.NectarCondenserObject
    if cached and cached.Parent then return cached end
    -- Negative cache: khong co condenser thi moi lan goi lai quet toan bo
    -- workspace (hang nghin instance). Chi quet lai moi 60s.
    if not cached and os.clock() < (Runtime.NectarCondenserNextScan or 0) then return nil end
    cached = workspace:FindFirstChild("Nectar Condenser", true)
        or workspace:FindFirstChild("NectarCondenser", true)
    if not cached then
        for _, object in ipairs(workspace:GetDescendants()) do
            local normalized = string.lower(object.Name):gsub("[^%w]", "")
            if normalized:find("nectarcondenser", 1, true) then cached = object break end
        end
    end
    Runtime.NectarCondenserObject = cached
    if not cached then Runtime.NectarCondenserNextScan = os.clock() + 60 end
    return cached
end

function MaterialSystem.TryCondenser(material)
    if not Config.AutoNectarCondenser or beeCount() < 35
        or (material ~= "ComfortingVial" and material ~= "RefreshingVial")
        or os.clock() - Runtime.LastNectarCondenserAction < Config.NectarCondenserCooldown then return false end
    local condenser = MaterialSystem.FindCondenser()
    local position = objectPosition(condenser)
    if not condenser or not position then return false end

    Runtime.LastNectarCondenserAction = os.clock()
    setStatus("Farm material", "Nectar Condenser | " .. MaterialSystem.Display(material))
    if not tweenTo(CFrame.new(position + Vector3.new(0, 3, 0)), Config.TweenSpeed, "NectarCondenser") then
        return false
    end

    local opened = false
    local prompt = condenser:FindFirstChildWhichIsA("ProximityPrompt", true)
    local click = condenser:FindFirstChildWhichIsA("ClickDetector", true)
    local firePrompt = rawget(ENV, "fireproximityprompt")
    local fireClick = rawget(ENV, "fireclickdetector")
    if prompt and type(firePrompt) == "function" then opened = pcall(firePrompt, prompt) end
    if not opened and click and type(fireClick) == "function" then opened = pcall(fireClick, click) end
    if not opened then return false end
    task.wait(0.6)

    local wanted = string.lower(material:gsub("Vial", ""))
    local playerGui = Player:FindFirstChildOfClass("PlayerGui")
    local selected = false
    if playerGui then
        for _, object in ipairs(playerGui:GetDescendants()) do
            if object:IsA("GuiButton") and MaterialSystem.GuiVisible(object) and MaterialSystem.IsNectarMenu(object) then
                local label = object:IsA("TextButton") and object.Text or ""
                local text = string.lower(tostring(label) .. " " .. object.Name)
                if text:find(wanted, 1, true) then
                    selected = MaterialSystem.ActivateButton(object)
                    if selected then break end
                end
            end
        end
    end
    if not selected then return false end
    task.wait(0.25)

    for _, object in ipairs(playerGui:GetDescendants()) do
        if object:IsA("GuiButton") and MaterialSystem.GuiVisible(object) and MaterialSystem.IsNectarMenu(object) then
            local label = object:IsA("TextButton") and object.Text or ""
            local text = string.lower(tostring(label) .. " " .. object.Name)
            if text:find("condense", 1, true) or text:find("confirm", 1, true)
                or text:find("create", 1, true) then
                MaterialSystem.ActivateButton(object)
                break
            end
        end
    end
    task.wait(0.75)
    Runtime.LastMaterialStats = -math.huge
    MaterialSystem.Stats(true)
    return true
end

function MaterialSystem.FarmSource(action, entry)
    if Runtime.MeteorPriorityActive then return false end
    local material = MaterialSystem.Canonical(action.Material)
    Runtime.MaterialName = material
    Runtime.MaterialTarget = entry and entry.Type or ""
    -- Earmark the batch: the quest-feed worker runs off-thread and would
    -- otherwise eat the pineapple being farmed to craft with.
    Runtime.MaterialFarmAction = action
    Runtime.MaterialFarmActionAt = os.clock()
    Runtime.ProgressStage = string.format("Materials for %s", Runtime.MaterialTarget)
    setStatus("Farm material", string.format("%s %d/%d | %s",
        MaterialSystem.Display(material), action.Owned or 0, action.Required or 0, Runtime.MaterialTarget))

    if select(1, pollenRatio()) >= Config.ConvertPercent and Config.AutoConvert then
        return convertPollen()
    end
    if material == "Stinger" and MaterialSystem.FarmVicious() then return true end
    if material == "MoonCharm" and MaterialSystem.FarmFirefly() then return true end
    if (material == "MagicBean" or material == "RoyalJelly" or material == "MoonCharm"
        or material == "Neonberry" or material == "Bitterberry")
        and MaterialSystem.FarmSprout() then return true end
    if MaterialSystem.PuffMaterials[material] then
        -- Honeysuckle/Wax chỉ kiếm từ puffshroom. Scanner đã canh PuffshroomPending
        -- (~0.25s/lần); KHÔNG có puff thì đừng gọi FarmPuffshroom -> nó quét
        -- FindPuffshroom thừa mỗi vòng main loop (lag đúng lúc farm Honeysuckle).
        -- Có puff (pending truthy) mới farm; không thì nhường cho việc khác.
        if Config.AutoFarmPuffshrooms and Runtime.PuffshroomPending
            and Runtime.FarmPuffshroom() then return true end
        return false
    end
    if material == "MoonCharm" and farmFlowerEffect() then return true end
    local field = MaterialSystem.Field(material)
    if field == nil then
        -- Every source field for this material is still locked: nothing useful
        -- to do here (the milestone defers the gear until a source unlocks).
        -- Drop the earmark too - nothing is being farmed, so holding quest food
        -- hostage for a recipe that cannot progress would deadlock the feeder.
        Runtime.MaterialFarmAction = nil
        return false
    end
    if MaterialSystem.PlanterWork(material, field, MaterialSystem.Stats(false)) then return true end
    if MaterialSystem.TryCondenser(material) then return true end
    if material == "DiamondEgg" or material == "SpiritPetal"
        or material == "ComfortingVial" or material == "RefreshingVial" then
        local materialNPC = material == "SpiritPetal" and "Spirit Bear"
            or ((material == "ComfortingVial" or material == "RefreshingVial") and "Dapper Bear" or nil)
        if materialNPC and beeCount() >= 35 then
            QUEST_NPC_SET[materialNPC] = true
            local hasMaterialQuest, materialQuestDone = false, true
            for _, quest in ipairs(activeBearQuests(true)) do
                if quest.NPC == materialNPC then
                    hasMaterialQuest = true
                    if not questAllTasksComplete(quest) then materialQuestDone = false end
                end
            end
            if (not hasMaterialQuest or materialQuestDone) and interactQuestNPC(materialNPC) then return true end
        end
        if Config.AutoQuest and maintainBearQuests() then return true end
        if Config.AutoQuest and questWork(Config.QuestFarmSeconds) then return true end
    end

    if field then
        return farmStep(Config.MaterialFarmSeconds, field, "Farm material",
            MaterialSystem.Display(material) .. " | " .. field.Name)
    end
    task.wait(1)
    return false
end

function MaterialSystem.Work(entry)
    if not Config.AutoMaterials or not entry or not entry.RequiresMaterials then return false end
    if Runtime.MeteorPriorityActive then return false end
    if Config.AutoFarmFireflies and Runtime.FireflyPending and MaterialSystem.FarmFirefly() then return true end
    if Config.AutoFarmSprouts and Runtime.SproutPending and MaterialSystem.FarmSprout() then return true end
    local force = os.clock() - Runtime.LastBlenderCheck >= Config.BlenderCheckInterval
    if force then Runtime.LastBlenderCheck = os.clock() end
    local stats = MaterialSystem.Stats(force)
    local action, deficits = MaterialSystem.NextAction(entry, stats, false)
    if not next(deficits) then
        Runtime.MaterialName = ""
        Runtime.MaterialTarget = ""
        Runtime.MaterialFarmAction = nil
        Runtime.DeferredItems[entry.Type] = nil
        return true
    end

    -- `stats` was refreshed immediately above; do not invoke RetrievePlayerStats
    -- a second time in the same scheduler tick.
    local state, blender, remaining = MaterialSystem.BlenderStatus(false)
    if state == "done" then
        MaterialSystem.ClaimBlender()
        return false
    elseif state == "crafting" then
        Runtime.ProgressStage = string.format("Blender x%d %s", tonumber(blender.Count) or 0, tostring(blender.Recipe))
        setStatus("Blender running", string.format("%s | %.1f min left", tostring(blender.Recipe), remaining / 60))
        -- Blender consumes ingredients as soon as the order starts. Add its
        -- pending output to a virtual inventory so the planner does not farm the
        -- exact same input batch again during the wait.
        local virtualStats = {}
        for key, value in pairs(stats) do virtualStats[key] = value end
        virtualStats.Eggs = {}
        for key, value in pairs(stats.Eggs or {}) do virtualStats.Eggs[key] = value end
        local pendingMaterial = MaterialSystem.Canonical(blender.Recipe)
        local pendingRecipe = MaterialSystem.Recipe(pendingMaterial)
        local pendingYield = pendingRecipe and pendingRecipe.Yield or 1
        virtualStats.Eggs[pendingMaterial] = MaterialSystem.Amount(pendingMaterial, stats)
            + (tonumber(blender.Count) or 0) * (tonumber(pendingYield) or 1)
        local farmAction = MaterialSystem.NextAction(entry, virtualStats, true)
        if farmAction then return MaterialSystem.FarmSource(farmAction, entry) end
        Runtime.MaterialFarmAction = nil
        -- Ingredients for the current queue are already consumed. Keep earning
        -- honey/tokens instead of standing beside the Blender.
        return farmStep(math.min(Config.MaterialFarmSeconds, 8), MaterialSystem.Field("RoyalJelly"),
            "Waiting for Blender", string.format("%s | %.1f min", tostring(blender.Recipe), remaining / 60))
    end

    if action and action.Kind == "craft" then
        MaterialSystem.StartBlender(action)
        return false
    elseif action then
        return MaterialSystem.FarmSource(action, entry)
    end
    return false
end

local function meteorPosition(value)
    if typeof(value) == "Vector3" then return value end
    if typeof(value) == "CFrame" then return value.Position end
    if typeof(value) == "Instance" then return objectPosition(value) end
    return nil
end

local function enqueueMeteor(data)
    if type(data) ~= "table" then return false end
    local position = meteorPosition(data.Position or data.Pos)
    if not position then return false end
    local now = os.clock()
    local readyAt = tonumber(data.ReadyAt) or now
    local expireAt = tonumber(data.ExpireAt) or (now + Config.MeteorFallbackLifetime)
    if expireAt <= now then return false end

    for _, queued in ipairs(Runtime.MeteorQueue) do
        local differentDetector = data.Source ~= queued.Source
        if (queued.Position - position).Magnitude < 3
            and (differentDetector or math.abs(queued.ExpireAt - expireAt) < 2) then
            -- LocalFX timing is authoritative; the white Neon part is fallback.
            if data.Source == "LocalFX" or queued.Source ~= "LocalFX" then
                queued.ReadyAt = readyAt
                queued.ExpireAt = expireAt
                queued.Source = data.Source
            end
            queued.Marker = data.Marker or queued.Marker
            local queuedField = flowerFieldAtPosition(position, 10)
            queued.FieldName = queuedField and queuedField.Name or queued.FieldName
            if Config.AutoMeteor then
                Runtime.MeteorPriorityActive = true
                if not Runtime.MeteorHandling then cancelMovement() end
            end
            return true
        end
    end

    local meteorField = flowerFieldAtPosition(position, 10)
    table.insert(Runtime.MeteorQueue, {
        Position = position,
        ReadyAt = readyAt,
        ExpireAt = expireAt,
        Source = data.Source or "Fallback",
        Marker = data.Marker,
        FieldName = meteorField and meteorField.Name or nil,
    })
    table.sort(Runtime.MeteorQueue, function(a, b) return a.ReadyAt < b.ReadyAt end)
    while #Runtime.MeteorQueue > 30 do table.remove(Runtime.MeteorQueue) end
    if Config.AutoMeteor then
        Runtime.MeteorPriorityActive = true
        if not Runtime.MeteorHandling then cancelMovement() end
    end
    return true
end

local localFX = Events:FindFirstChild("LocalFX")
if localFX and localFX:IsA("RemoteEvent") then
    connect(localFX.OnClientEvent, function(effectName, payload)
        if effectName == "MythicMeteor" and type(payload) == "table" then
            local started = os.clock()
            local total = math.max(0.1, (tonumber(payload.Delay) or 2.5) + (tonumber(payload.Dur) or 0.8))
            local queued = enqueueMeteor({
                Position = payload.Pos or payload.Position,
                ReadyAt = started + total * math.clamp(Config.MeteorImpactLeadFraction, 0, 1),
                ExpireAt = started + total,
                Source = "LocalFX",
            })
            -- DETECTOR DUY NHAT theo mac dinh: payload shape bat ngo (Pos
            -- khong phai Vector3/CFrame/Instance) thi meteor bi im lang —
            -- warn 1 lan de recon thay vi mat het shower khong ai hay.
            if not queued and not Runtime.MeteorPayloadWarned then
                Runtime.MeteorPayloadWarned = true
                warn("[BSS Kaitun] MythicMeteor payload khong parse duoc Position - shower co the bi bo qua (recon needed)")
            end
        end
    end)
end

local function isMeteorMarker(object)
    local particlesFolder = workspace:FindFirstChild("Particles")
    return object and object.Parent == particlesFolder and object:IsA("BasePart") and object.Name == "Part"
        and object.BrickColor == BrickColor.new("Institutional white")
        and object.Material == Enum.Material.Neon
end

local function trackMeteorMarker(object)
    task.defer(function()
        if not Config.MeteorPartFallback or not object or not object.Parent or not isMeteorMarker(object) then return end
        enqueueMeteor({
            Position = object.Position,
            ReadyAt = os.clock(),
            ExpireAt = os.clock() + Config.MeteorFallbackLifetime,
            Source = "NeonPart",
            Marker = object,
        })
    end)
end

local particles = workspace:FindFirstChild("Particles")
if Config.MeteorPartFallback and particles then
    -- Do not scan old white Neon parts at startup: several unrelated effects use
    -- the same generic Part signature and used to create fake meteor jobs.
    connect(particles.ChildAdded, trackMeteorMarker)
end

local function triggerMeteorIfReady()
    if not Config.AutoTriggerMeteor then return end
    local now = os.clock()
    if now < (Runtime.NextMeteorTriggerCheck or 0) then return end
    local checkInterval = math.max(30, tonumber(Config.MeteorTriggerInterval) or 60)
    Runtime.NextMeteorTriggerCheck = now + checkInterval

    -- The machine is locked until 3 distinct Mythic bee types are discovered.
    -- Listening to server-wide showers remains enabled for every account.
    local required = math.max(1, tonumber(Config.MeteorRequiredMythicTypes) or 3)
    if type(Runtime.MythicDiscoveryCount) ~= "function"
        or Runtime.MythicDiscoveryCount(false) < required then return end

    local cooldown = math.max(60, tonumber(Config.MeteorSummonerCooldown) or 79200)
    local toy = workspace:FindFirstChild("Toys")
    toy = toy and toy:FindFirstChild("Mythic Meteor Shower")
    local cooldownValue = toy and toy:FindFirstChild("Cooldown")
    if cooldownValue and cooldownValue:IsA("ValueBase") then
        cooldown = math.max(60, tonumber(cooldownValue.Value) or cooldown)
    end
    local stats = getStats(false)
    local toyTimes = type(stats) == "table" and stats.ToyTimes or nil
    local lastUse = type(toyTimes) == "table" and tonumber(toyTimes["Mythic Meteor Shower"]) or nil
    -- CLOCK: ToyTimes la server-time — so khop voi OsTime module (khac
    -- device-clock skew cua os.time() tren mobile executor).
    local serverNow = MaterialSystem.Clock()
    if lastUse then
        local remaining = cooldown - (serverNow - lastUse)
        if remaining > 0 then
            Runtime.NextMeteorTriggerCheck = now + math.max(30, math.min(remaining, checkInterval))
            return
        end
    elseif now - Runtime.LastMeteorTrigger < cooldown then
        return
    end

    Runtime.LastMeteorTrigger = now
    -- Trying the summoner is not proof that a shower exists. Only the actual
    -- MythicMeteor LocalFX event is allowed to change status/claim movement.
    -- FIRE FAIL = KHONG dot cooldown 22h: remote chet/timeout/server tu choi
    -- (machine van khoa) thi retry sau 60s thay vi park ca ngay.
    local fireOk = remoteCall("ToyEvent", "Mythic Meteor Shower")
    if fireOk then
        Runtime.NextMeteorTriggerCheck = now + cooldown
    else
        Runtime.NextMeteorTriggerCheck = now + 60
    end
end

local function handleMeteor()
    if Runtime.MeteorHandling then return false end
    Runtime.MeteorHandling = true
    Runtime.MeteorPriorityActive = true
    local function finish(result)
        Runtime.MeteorHandling = false
        Runtime.MeteorPriorityActive = Config.AutoMeteor and #Runtime.MeteorQueue > 0
        if #Runtime.MeteorQueue == 0 then Runtime.MeteorLockedField = "" end
        return result
    end

    local function meteorField(queued)
        if not queued then return nil end
        local field = queued.FieldName and findField(queued.FieldName)
            or flowerFieldAtPosition(queued.Position, 10)
        if field then queued.FieldName = field.Name end
        return field
    end
    local function removeMeteor(queued)
        for index = #Runtime.MeteorQueue, 1, -1 do
            if Runtime.MeteorQueue[index] == queued then
                table.remove(Runtime.MeteorQueue, index)
                return
            end
        end
    end
    local function pruneQueue()
        local now = os.clock()
        for index = #Runtime.MeteorQueue, 1, -1 do
            local queued = Runtime.MeteorQueue[index]
            local invalidFallback = queued.Source == "NeonPart"
                and (not queued.Marker or not queued.Marker.Parent or not isMeteorMarker(queued.Marker))
            local field = meteorField(queued)
            if queued.ExpireAt <= now or invalidFallback or not field or not fieldUnlocked(field.Name) then
                table.remove(Runtime.MeteorQueue, index)
            end
        end
    end
    local function firstMeteorInField(fieldName)
        local best, bestIndex
        for index, queued in ipairs(Runtime.MeteorQueue) do
            if queued.FieldName == fieldName and (not best or queued.ReadyAt < best.ReadyAt) then
                best, bestIndex = queued, index
            end
        end
        return best, bestIndex
    end

    pruneQueue()
    if #Runtime.MeteorQueue == 0 then return finish(false) end

    -- Keep the field being handled. Without a lock, prefer the player's current field;
    -- if it has no meteor, take the earliest impact's field.
    local lockedName = Runtime.MeteorLockedField
    local meteor = lockedName ~= "" and firstMeteorInField(lockedName) or nil
    if not meteor then
        local currentField = standingField()
        if currentField then
            meteor = firstMeteorInField(currentField.Name)
            if meteor then lockedName = currentField.Name end
        end
    end
    if not meteor then
        meteor = Runtime.MeteorQueue[1]
        local selectedField = meteorField(meteor)
        lockedName = selectedField and selectedField.Name or ""
    end
    local field = meteorField(meteor)
    if not meteor or not field or not fieldUnlocked(field.Name) then
        if meteor then removeMeteor(meteor) end
        Runtime.MeteorLockedField = ""
        return finish(false)
    end
    Runtime.MeteorLockedField = field.Name
    Runtime.CurrentField = field.Name
    Runtime.Digging = true
    setStatus("Auto meteor", string.format("Lock field %s | heading to impact", field.Name))
    local target = meteor.Position + Vector3.new(0, 3, 0)
    -- Tween only once when entering the field. Later impacts in the same field walk.
    local moved = tweenTo(CFrame.new(target), Config.TokenTweenSpeed, "MeteorImpact", standingField() == field)
    if not moved then
        Runtime.Digging = false
        removeMeteor(meteor)
        return finish(false)
    end

    -- Match the source timing: be on the impact point from 60% of Delay+Dur
    -- until the meteor expires. Dig while waiting instead of standing idle.
    -- Dig RATE-LIMITED (Heartbeat-rate ~60Hz spam khac voi moi noi khac).
    while Runtime.Running and Config.Enabled and Config.AutoMeteor and os.clock() < meteor.ReadyAt do
        if os.clock() >= (Runtime.LastVicToolCollect or 0) + 0.2 then
            Runtime.LastVicToolCollect = os.clock()
            Runtime.DigOnce()
        end
        task.wait(0.08)
    end
    while Runtime.Running and Config.Enabled and Config.AutoMeteor and os.clock() <= meteor.ExpireAt do
        local _, humanoid, root = getCharacter(1)
        if humanoid and root and (root.Position - target).Magnitude > 4 then humanoid:MoveTo(target) end
        if os.clock() >= (Runtime.LastVicToolCollect or 0) + 0.2 then
            Runtime.LastVicToolCollect = os.clock()
            Runtime.DigOnce()
        end
        RunService.Heartbeat:Wait()
    end
    removeMeteor(meteor)
    pruneQueue()

    -- COLLECT HET TOKEN cua meteor nay roi moi di bat meteor khac: sweep den
    -- khi field khong con token (khong con grace 1.25s bo roi token nhu cu).
    -- Chi cat som khi impact tiep theo sap san sang (phai di cho kip) hoac
    -- cham safety cap MeteorTokenSweepTime. Meteor cung field cho den ReadyAt
    -- cua no trong luc sweep - het token thi xu ly ngay tick sau.
    local sweepTime = math.max(1, tonumber(Config.MeteorTokenSweepTime) or 25)
    local grace = math.max(0.25, tonumber(Config.MeteorFieldGraceTime) or 1.25)
    local tokenDeadline = os.clock() + sweepTime
    setStatus("Auto meteor", string.format("Lock field %s | collecting all tokens", field.Name))
    local emptyScans = 0
    while Runtime.Running and Config.Enabled and Config.AutoMeteor and os.clock() < tokenDeadline do
        pruneQueue()
        local upcoming = Runtime.MeteorQueue[1]
        if upcoming then
            -- min() giu deadline don dieu: ReadyAt da qua thi chi con grace
            -- ngan tu thoi diem nay, khong bi keo dai moi vong lap.
            tokenDeadline = math.min(tokenDeadline, math.max(upcoming.ReadyAt, os.clock() + grace))
        end
        if standingField() ~= field then break end
        -- ROUTE CACHE truoc (nhu sweepTokens): full scan + DFS 12.5Hz trong
        -- token flood cua shower chinh la fps drop da gap.
        local token = takeCachedRouteToken()
        if not token then
            token = findBestTokenInStandingField()
        end
        if token then
            emptyScans = 0
            collectToken(token, "MeteorToken")
        else
            -- Token co the no cham mot nhip sau impact: xac nhan trong vai
            -- lan quet lien tiep roi moi ket luan da het token.
            emptyScans += 1
            if emptyScans >= 3 then break end
            task.wait(0.15)
        end
    end

    -- Only drop the lock when the field truly has no meteors. Events arriving while
    -- collecting tokens keep the lock and outrank every other field.
    pruneQueue()
    if not firstMeteorInField(field.Name) then Runtime.MeteorLockedField = "" end
    Runtime.Digging = false
    return finish(true)
end

-- Event-driven priority supervisor. The normal progression loop may be inside a
-- long quest/material/convert operation, so polling only at the end of that loop
-- can miss an impact. This worker cancels the current mover immediately and is
-- the only worker allowed to acquire MeteorHandling.
task.spawn(function()
    while Runtime.Running do
        if Config.Enabled and Config.AutoMeteor and #Runtime.MeteorQueue > 0 then
            Runtime.MeteorPriorityActive = true
            if not Runtime.MeteorHandling then
                cancelMovement()
                local ok, err = xpcall(handleMeteor, debug.traceback)
                if not ok then
                    Runtime.MeteorHandling = false
                    Runtime.MeteorPriorityActive = #Runtime.MeteorQueue > 0
                    Runtime.MeteorLockedField = ""
                    Runtime.Digging = false
                    cancelMovement()
                    reportError("MeteorPriority", err)
                end
            end
        elseif not Runtime.MeteorHandling
            and (not Config.Enabled or not Config.AutoMeteor or #Runtime.MeteorQueue == 0) then
            -- Enabled=false + queue non-empty phai cung clear flag: bootstrap
            -- (claimHive/redeemList/progressionWork) spin vinh vien khi paused
            -- neu flag treo true. Nhung KHONG clear giuc luc handleMeteor dang
            -- sweep token (queue rong van phai giu priority de worker khac
            -- khong cuop mover giua chung).
            Runtime.MeteorPriorityActive = false
        end
        -- CPU saver: poll fast (0.03s) only with active meteors; with an empty queue
        -- 0.2s suffices since meteors arrive via LocalFX events, not polling.
        task.wait(#Runtime.MeteorQueue > 0 and 0.03 or 0.2)
    end
end)

local function applyLowGraphics(enabled)
    Config.LowGraphics = enabled
    if not enabled then return end

    local beeRoots = {Bees = true, NPCBees = true}
    local tokenRoots = {Collectibles = true}
    local flowerRoots = {Flowers = true}
    local hiveRoots = {Honeycombs = true, HivePlatforms = true}
    local decorationRoots = {Decorations = true, Decor = true, Decoratives = true,
        -- Hang rao quanh hive/nha = Map.Fences (atlas anti-lag destroy chung);
        -- HiveDeco = model trang tri quanh hive + sticker canvas.
        Fences = true, HiveDeco = true}
    local decorationPropNames = {pineapple = true, ["giant pineapple"] = true, ["pineapple decoration"] = true,
        mushroom = true, mushrooms = true, bush = true, bushes = true, bamboo = true,
        rock = true, rocks = true, sunflower = true}
    local function decorationPropName(name)
        local lower = string.lower(name)
        return decorationPropNames[lower] == true or lower:find("^blue flower") ~= nil
    end
    local weatherRoots = {Particles = true, Effects = true, Clouds = true, Weather = true}

    local function visualGroups(object)
        local beeVisual, tokenVisual, flowerVisual, hiveVisual = false, false, false, false
        local decorationVisual, weatherVisual = false, false
        local cursor = object
        while cursor and cursor ~= workspace do
            local name = cursor.Name
            if beeRoots[name] then beeVisual = true
            elseif tokenRoots[name] then tokenVisual = true
            elseif flowerRoots[name] then flowerVisual = true
            elseif hiveRoots[name] then hiveVisual = true
            elseif decorationRoots[name] then decorationVisual = true
            elseif weatherRoots[name] then weatherVisual = true
            elseif decorationPropName(name) then decorationVisual = true end
            cursor = cursor.Parent
        end
        return beeVisual, tokenVisual, flowerVisual, hiveVisual, decorationVisual, weatherVisual
    end

    local function disposableDecoration(object)
        if not Config.FixLagDeleteDecorations then return nil end
        local cursor = object
        local insideDecorations = false
        local namedProp
        while cursor and cursor ~= workspace do
            local parent = cursor.Parent
            if cursor.Name == "Decorations" then insideDecorations = true end
            if parent and parent.Name == "Decorations" then insideDecorations = true end
            if cursor.Name == "Misc" and parent and parent.Name == "Decorations" then return cursor end
            if cursor.Name == "Decor" or cursor.Name == "Decoratives" then return cursor end
            if decorationPropName(cursor.Name) then namedProp = cursor end
            cursor = parent
        end
        return insideDecorations and namedProp or nil
    end

    local function keepDisabled(object)
        if Runtime.LowGraphicsWatched[object] then return end
        Runtime.LowGraphicsWatched[object] = true
        -- SURRENDER GUARD: gameplay effects (SPRINKLER mist, bee pollen...) la
        -- game chu dong bat lai emitter lien tuc - cuoc chien Enabled
        -- game-bat/minh-tat o tan so signal = FPS DROP dung luc sprinkler
        -- chay. Sau vai lan thua thi NGUNG canh tranh (disconnect hook):
        -- vai emitter chay than thien hon hang nghin property war/frame.
        -- Nguong 3 (thay vi 8): dau hang som hon, bot property war luc sprinkler.
        local reEnables = 0
        local conn
        conn = connect(object:GetPropertyChangedSignal("Enabled"), function()
            if Runtime.Running and Config.LowGraphics and object.Parent and object.Enabled then
                reEnables += 1
                if reEnables > 3 then
                    Runtime.LowGraphicsWatched[object] = nil
                    pcall(function() conn:Disconnect() end)
                    return
                end
                object.Enabled = false
            end
        end)
    end

    local function optimizeObject(object)
        if not object or not object.Parent then return end
        -- Already fast-hidden (priority folders, token fast-path): the full
        -- cascade below (ancestor walk + ~15 IsA checks) would be pure waste
        -- on every sprinkler-flood token. Transparency=1 already hides it.
        if Runtime.FastHidden[object] then return end
        -- ONE ancestor walk truoc: root group quyet dinh ca hidden lẫn việc
        -- có cần disposable check hay không. Disposable chi ton tai duoi
        -- Decorations/Decor - object nam duoi Bees/Tokens/Flowers/Hives
        -- (da so descendants moi khi sprinkler flood token) bo tron lan
        -- ancestor walk thu hai.
        local underBees, underTokens, underFlowers, underHives, underDecorations, weatherVisual = visualGroups(object)
        local disposable = (underBees or underTokens or underFlowers or underHives)
            and nil or disposableDecoration(object)
        if disposable and disposable.Parent then
            -- Remove only identified local-only decor groups; never touch 30BeeZone,
            -- gate, field, shop, NPC, toy, hive or any other gameplay folder.
            disposable:Destroy()
            return
        end
        local beeVisual = Config.FixLagHideBees and underBees
        local hidden = beeVisual or (Config.FixLagHideTokens and underTokens)
            or (Config.FixLagHideFlowers and underFlowers)
            or (Config.FixLagHideHives and underHives)
            or (Config.FixLagHideDecorations and underDecorations)
            or (Config.FixLagHideWeather and weatherVisual)
        local character = Player.Character
        local playerVisual = character and (object == character or object:IsDescendantOf(character))
        if object:IsA("Model") then
            if not playerVisual then pcall(function() object.LevelOfDetail = Enum.ModelLevelOfDetail.StreamingMesh end) end
        elseif object:IsA("BasePart") then
            pcall(function()
                object.CastShadow = false
                object.Reflectance = 0
                object.MaterialVariant = ""
                -- Keep the meteor marker's material so the fallback detector still
                -- recognizes the Neon part; also keeps the local character from going gray/plastic.
                if Config.FixLagPlasticMaterials and not weatherVisual and not playerVisual then
                    object.Material = Enum.Material.Plastic
                end
                if hidden then
                    -- Transparency is a client-side change; instances still exist so
                    -- token/flower/meteor scanners keep reading Position and attributes normally.
                    object.LocalTransparencyModifier = 1
                    object.Transparency = 1
                end
                if object:IsA("Part") then
                    object.TopSurface = Enum.SurfaceType.Smooth
                    object.BottomSurface = Enum.SurfaceType.Smooth
                end
            end)
            if object:IsA("MeshPart") then
                -- RenderFidelity is EDIT-ONLY: writing it at run-time is blocked
                -- by the engine for MeshParts AND SolidModels alike, printing a
                -- console warning per attempt (that warning spam stalled the
                -- script). Never touch it; texture stripping stays.
                if hidden or (Config.FixLagRemoveTextures and not playerVisual) then
                    pcall(function() object.TextureID = "" end)
                end
            end
        elseif object:IsA("SpecialMesh") then
            if Config.FixLagRemoveTextures and not playerVisual then object.TextureId = "" end
        elseif object:IsA("SurfaceAppearance") then
            -- Destroy()ing a SurfaceAppearance makes the engine print
            -- "tried to set the parent ... to NULL" per object (parent chain
            -- is protected). Blank the map references instead: same PBR
            -- savings, zero warnings.
            if Config.FixLagRemoveTextures and not playerVisual then
                pcall(function()
                    object.ColorMap = ""
                    object.NormalMap = ""
                    object.MetalnessMap = ""
                    object.RoughnessMap = ""
                end)
            end
        elseif object:IsA("Decal") or object:IsA("Texture") then
            if hidden then
                -- LTM survives the regrow tween that resets Transparency to 0.
                if object.LocalTransparencyModifier ~= 1 then object.LocalTransparencyModifier = 1 end
                if object.Transparency ~= 1 then object.Transparency = 1 end
            elseif Config.FixLagRemoveTextures and not playerVisual then
                object.Transparency = 1
            end
        elseif object:IsA("BillboardGui") or object:IsA("SurfaceGui") then
            -- Token/bee labels float on GUI layers that part Transparency
            -- never hides - disable the whole gui when its group is hidden.
            if hidden or (Config.FixLagRemoveTextures and not playerVisual) then
                pcall(function() object.Enabled = false end)
            end
        elseif object:IsA("ParticleEmitter") then
            if hidden or Config.FixLagHideParticles then
                pcall(function()
                    object.Enabled = false
                    object.Rate = 0
                    object.Lifetime = NumberRange.new(0)
                    object:Clear()
                end)
                keepDisabled(object)
            end
        elseif object:IsA("Trail") then
            if hidden or Config.FixLagHideParticles then
                pcall(function()
                    object.Enabled = false
                    object.Lifetime = 0
                    object:Clear()
                end)
                keepDisabled(object)
            end
        elseif object:IsA("Beam") or object:IsA("Smoke") or object:IsA("Fire") or object:IsA("Sparkles") then
            if hidden or Config.FixLagHideParticles then
                object.Enabled = false
                keepDisabled(object)
            end
        elseif object:IsA("PointLight") or object:IsA("SpotLight") or object:IsA("SurfaceLight") then
            if hidden or Config.FixLagDisableLights then
                object.Enabled = false
                keepDisabled(object)
            end
        elseif object:IsA("Animator") and beeVisual and Config.FixLagStopBeeAnimations then
            pcall(function()
                for _, track in ipairs(object:GetPlayingAnimationTracks()) do track:Stop(0) end
            end)
            if not Runtime.LowGraphicsWatched[object] then
                Runtime.LowGraphicsWatched[object] = true
                connect(object.AnimationPlayed, function(track)
                    if Runtime.Running and Config.LowGraphics then pcall(track.Stop, track, 0) end
                end)
            end
        elseif object:IsA("Explosion") then
            pcall(function()
                object.Visible = false
                object.BlastPressure = 0
                object.BlastRadius = 0
            end)
        elseif object:IsA("BillboardGui") or object:IsA("SurfaceGui") then
            if hidden then object.Enabled = false end
        elseif object:IsA("Highlight") then
            if hidden then object.Enabled = false end
        elseif object:IsA("Sound") and hidden then
            pcall(function()
                object.Volume = 0
                object:Stop()
            end)
        elseif object:IsA("Clouds") then
            object.Enabled = false
        elseif object:IsA("Sky") and Config.FixLagHideSky then
            pcall(function()
                object.SkyboxBk, object.SkyboxDn, object.SkyboxFt = "", "", ""
                object.SkyboxLf, object.SkyboxRt, object.SkyboxUp = "", "", ""
                object.CelestialBodiesShown = false
                object.StarCount = 0
            end)
        elseif object:IsA("Atmosphere") and Config.FixLagHideSky then
            pcall(function()
                object.Color = Color3.fromRGB(120, 120, 120)
                object.Decay = Color3.fromRGB(90, 90, 90)
                object.Density = 0
                object.Glare = 0
                object.Haze = 0
            end)
        elseif object:IsA("BloomEffect") or object:IsA("BlurEffect")
            or object:IsA("DepthOfFieldEffect") or object:IsA("SunRaysEffect") then
            object.Enabled = false
        elseif object:IsA("ColorCorrectionEffect") then
            -- No gray post-processing: it tints the whole viewport and may
            -- make users think PlayerGui is hidden/grayed too.
            object.Enabled = false
        end
    end

    local function applyLightingSettings()
        pcall(function() workspace.GlobalWind = Vector3.zero end)
        pcall(function() settings().Rendering.AntiAliasing = false end)
        -- Executor frame cap: permanent GPU headroom for a farming bot.
        -- Guarded - setfpscap only exists on executor environments, and a
        -- 0/nil cap means "leave it alone".
        do
            local cap = tonumber(Config.FixLagFpsCap) or 0
            if cap > 0 and setfpscap then
                pcall(setfpscap, math.floor(cap))
            end
        end
        pcall(function()
            Lighting.GlobalShadows = false
            Lighting.Brightness = math.clamp(tonumber(Config.FixLagBrightness) or 0.65, 0, 3)
            Lighting.ExposureCompensation = -0.35
            Lighting.EnvironmentDiffuseScale = 0
            Lighting.EnvironmentSpecularScale = 0
            Lighting.Ambient = Color3.fromRGB(85, 85, 85)
            Lighting.OutdoorAmbient = Color3.fromRGB(75, 75, 75)
            Lighting.FogColor = Color3.fromRGB(105, 105, 105)
            Lighting.FogStart = 0
            Lighting.FogEnd = 100000
            Lighting.ColorShift_Top = Color3.new(0, 0, 0)
            Lighting.ColorShift_Bottom = Color3.new(0, 0, 0)
        end)
        if sethiddenproperty then
            pcall(sethiddenproperty, Lighting, "Technology", Enum.Technology.Compatibility)
        else
            pcall(function() Lighting.Technology = Enum.Technology.Compatibility end)
        end
        if Config.FixLagHideSky then
            local oldGray = Lighting:FindFirstChild("BSSKaitunGray")
            if oldGray and oldGray:IsA("ColorCorrectionEffect") then oldGray.Enabled = false end
            local flatSky = Lighting:FindFirstChild("BSSKaitunSky")
            if not flatSky then
                flatSky = Instance.new("Sky")
                flatSky.Name = "BSSKaitunSky"
                flatSky.Parent = Lighting
            end
            pcall(function()
                flatSky.SkyboxBk, flatSky.SkyboxDn, flatSky.SkyboxFt = "", "", ""
                flatSky.SkyboxLf, flatSky.SkyboxRt, flatSky.SkyboxUp = "", "", ""
                flatSky.CelestialBodiesShown = false
                flatSky.StarCount = 0
            end)
        end
    end

    applyLightingSettings()
    pcall(function() settings().Rendering.QualityLevel = Enum.QualityLevel.Level01 end)
    local terrain = workspace:FindFirstChildOfClass("Terrain")
    if terrain then
        pcall(function()
            terrain.WaterWaveSize = 0
            terrain.WaterWaveSpeed = 0
            terrain.WaterReflectance = 0
            terrain.WaterTransparency = 1
            terrain.Decoration = false
        end)
        if sethiddenproperty then pcall(sethiddenproperty, terrain, "Decoration", false) end
        for _, object in ipairs(terrain:GetChildren()) do pcall(optimizeObject, object) end
    end
    -- PRIORITY FAST-HIDE: the big visual folders go FIRST in one shallow
    -- recursive pass (no per-object ancestor walks, no decoration checks) -
    -- Flowers alone is ~41k descendants (measured), so this pass is written
    -- HOT: no per-node pcall closures (41k closures = GC churn), compare-
    -- before-write (a read never dirties the property; most nodes are
    -- already hidden on re-runs), and processed nodes are marked in the
    -- weak FastHidden set so the generic sweep skips them.
    local function fastHideNode(node)
        if node:IsA("BasePart") then
            if node.LocalTransparencyModifier ~= 1 then node.LocalTransparencyModifier = 1 end
            if node.Transparency ~= 1 then node.Transparency = 1 end
            -- CastShadow write skipped: GlobalShadows=false (forced above)
            -- already zeroes sun shadow cost for every part.
            Runtime.FastHidden[node] = "part"
        elseif node:IsA("Decal") or node:IsA("Texture") then
            -- LTM, not just Transparency: the regrow animation tweens
            -- Transparency back to 0, which used to fade the flower texture
            -- back in. LTM is client-only and the game never writes it.
            if node.LocalTransparencyModifier ~= 1 then node.LocalTransparencyModifier = 1 end
            if node.Transparency ~= 1 then node.Transparency = 1 end
            Runtime.FastHidden[node] = "decal"
        elseif node:IsA("BillboardGui") or node:IsA("SurfaceGui") then
            if node.Enabled then node.Enabled = false end
            Runtime.FastHidden[node] = "gui"
        elseif node:IsA("ParticleEmitter") then
            if node.Enabled then node.Enabled = false end
            if node.Rate ~= 0 then node.Rate = 0 end
            Runtime.FastHidden[node] = "emitter"
        end
    end

    local function fastWalk(root, handler, yieldBatch)
        local stack = {root}
        local processed = 0
        while #stack > 0 do
            local node = table.remove(stack)
            if node ~= root then
                handler(node)
                processed += 1
                if processed % yieldBatch == 0 then task.wait() end
            end
            for _, child in ipairs(node:GetChildren()) do table.insert(stack, child) end
        end
    end

    local function fastHideTree(root)
        -- 250 (thay vi 1500): 41k flower node ghi Transparency theo chunk.
        -- Chunk 1500 = ca nghin property write/frame -> dong bang luc boot.
        -- 250/frame quet dan trong vai giay thay vi freeze mot frame.
        fastWalk(root, fastHideNode, 250)
    end

    -- RE-HIDE MAINTENANCE (the actual sink/regrow fix): dug flower tiles
    -- sink, the game regrows them and the regrow animation restores
    -- Transparency - a one-time hide visibly fades back over minutes. This
    -- pass re-applies ONLY properties the game changed back (compare-before-
    -- write), so a steady-state pass over 41k flower nodes is 41k cheap
    -- reads, not 41k writes.
    local function fastRehideNode(node)
        -- Kind map tu FastHidden: bo IsA per node (41k IsA moi pass = GC/CPU
        -- churn). Node chua mark thi hide mot lan roi danh dau "skip".
        local kind = Runtime.FastHidden[node]
        if not kind then
            -- Catch-all: nodes added DURING the boot sweep (before DescendantAdded
            -- was bound) never got hidden at all. Hide them here once, then mark
            -- "skip" so non-visual nodes cost one hash read on later passes.
            fastHideNode(node)
            if not Runtime.FastHidden[node] then Runtime.FastHidden[node] = "skip" end
            return
        end
        if kind == "skip" then return end
        if kind == "part" then
            if node.Transparency ~= 1 then node.Transparency = 1 end
            if node.LocalTransparencyModifier ~= 1 then node.LocalTransparencyModifier = 1 end
        elseif kind == "decal" then
            if node.LocalTransparencyModifier ~= 1 then node.LocalTransparencyModifier = 1 end
            if node.Transparency ~= 1 then node.Transparency = 1 end
        elseif kind == "gui" then
            if not node.Enabled then return end
            node.Enabled = false
        elseif kind == "emitter" then
            if node.Enabled then node.Enabled = false end
            if node.Rate ~= 0 then node.Rate = 0 end
        end
    end
    local priorityFolderNames = {}
    if Config.FixLagHideFlowers then table.insert(priorityFolderNames, "Flowers") end
    if Config.FixLagHideBees then
        table.insert(priorityFolderNames, "Bees")
        table.insert(priorityFolderNames, "NPCBees")
    end
    if Config.FixLagHideTokens then table.insert(priorityFolderNames, "Collectibles") end
    if Config.FixLagHideHives then
        table.insert(priorityFolderNames, "Honeycombs")
        table.insert(priorityFolderNames, "HivePlatforms")
    end
    -- Resolve by NAME every pass, not once at boot: a folder captured at boot
    -- that the game later replaces (or that did not exist yet) left the re-hide
    -- walk pointing at a dead instance, so regrown flowers stayed visible.
    local function resolvePriorityFolders()
        local folders = {}
        for _, name in ipairs(priorityFolderNames) do
            local folder = workspace:FindFirstChild(name)
            if folder then table.insert(folders, folder) end
        end
        return folders
    end
    local priorityHidden = setmetatable({}, {__mode = "k"})
    local function hidePriorityFolder(folder)
        if priorityHidden[folder] then return end
        priorityHidden[folder] = true
        fastHideTree(folder)
    end
    -- BOOT DEFER: cho client load/render frame dau tien truoc khi quet nang.
    -- Neu quet ngay lap tuc luc spawn, hang nghin property write don vao dung
    -- frame khoi tao -> dung hinh. Nghi mot nhip roi quet dan tung chunk nho.
    task.wait()
    local priorityFolders = resolvePriorityFolders()
    for _, folder in ipairs(priorityFolders) do
        hidePriorityFolder(folder)
        task.wait()
    end
    local scanBatch = math.max(50, tonumber(Config.FixLagScanBatch) or 200)
    for index, object in ipairs(workspace:GetDescendants()) do
        -- Priority-hidden nodes (41k flower descendants...) skip the full
        -- optimizeObject - one hash lookup instead of the whole cascade.
        if not Runtime.FastHidden[object] then
            pcall(optimizeObject, object)
        end
        if index % scanBatch == 0 then task.wait() end
    end
    -- Lighting descendants: truoc day quet mot mach khong yield -> spike
    -- frame. Chia chunk nhu workspace sweep de frame nhe.
    for index, object in ipairs(Lighting:GetDescendants()) do
        pcall(optimizeObject, object)
        if index % scanBatch == 0 then task.wait() end
    end

    -- Batched DescendantAdded queue: a sprinkler token flood used to run
    -- optimizeObject synchronously inside every event (hundreds of
    -- ancestor walks in a single frame). Now events only enqueue, and one
    -- worker drains at most FixLagQueueBatch objects per tick.
    local optimizeQueue, optimizeHead, optimizeTail = {}, 1, 0
    local function enqueueOptimize(object)
        if not object then return end
        -- #optimizeQueue is a border search over a hole-y array (drained slots
        -- are nil'd): appending at #queue+1 lands below optimizeHead (skipped)
        -- or on a pending slot (overwritten). Measured: 175 of 360 queued
        -- objects lost under a continuous flood. Track the tail explicitly.
        optimizeTail += 1
        optimizeQueue[optimizeTail] = object
    end
    task.spawn(function()
        local batch = math.max(25, tonumber(Config.FixLagQueueBatch) or 150)
        while Runtime.Running do
            -- Adaptive: FPS thấp -> xử ÍT object/tick + nghỉ DÀI để nhường CPU
            -- cho renderer. Trước đây queue quay 150/frame task.wait(0) bất kể
            -- FPS -> anti-lag tranh CPU đúng lúc lag -> spiral xuống sâu hơn.
            local low = Config.FixLagAdaptive and Runtime.FpsLow
            local tickBatch = low and math.max(10, math.floor(batch / 5)) or batch
            local processed = 0
            while optimizeHead <= optimizeTail and processed < tickBatch do
                local object = optimizeQueue[optimizeHead]
                optimizeQueue[optimizeHead] = nil
                optimizeHead += 1
                processed += 1
                if Runtime.Running and Config.LowGraphics then
                    pcall(optimizeObject, object)
                end
            end
            if optimizeHead > optimizeTail then
                optimizeQueue, optimizeHead, optimizeTail = {}, 1, 0
            end
            if processed > 0 then
                task.wait(low and 0.05 or 0)
            else
                task.wait(0.1)
            end
        end
    end)

    if Runtime.LowGraphicsBound then return end
    Runtime.LowGraphicsBound = true
    connect(workspace.DescendantAdded, function(object)
        if Runtime.Running and Config.LowGraphics then enqueueOptimize(object) end
    end)
    -- Token fast-path: tokens pop in with a visible Part + decal + gui before
    -- the generic descendant pass reaches each child. Hide the whole token
    -- subtree in one shot the instant it spawns (scanners still read Position).
    if Config.FixLagHideTokens then
        local collectibles = workspace:FindFirstChild("Collectibles")
        if collectibles then
            connect(collectibles.ChildAdded, function(token)
                if not (Runtime.Running and Config.LowGraphics) then return end
                -- fastHideNode (not optimizeObject): hides in one pass and
                -- marks FastHidden, so the queued DescendantAdded events
                -- for this token's children skip the full cascade entirely.
                pcall(fastHideNode, token)
                for _, child in ipairs(token:GetDescendants()) do
                    pcall(fastHideNode, child)
                end
            end)
        end
    end
    connect(Lighting.DescendantAdded, function(object)
        if Runtime.Running and Config.LowGraphics then enqueueOptimize(object) end
    end)
    -- Atlas anti-lag hardening: the game RE-ENABLES shadows/lighting presets on
    -- respawn and zone changes - re-force them on every Lighting change, and
    -- turn the server-side pollen popup spam off once.
    connect(Lighting.Changed, function()
        if not (Runtime.Running and Config.LowGraphics) then return end
        pcall(function()
            Lighting.GlobalShadows = false
            Lighting.ExposureCompensation = -0.35
            Lighting.EnvironmentDiffuseScale = 0
            Lighting.EnvironmentSpecularScale = 0
        end)
    end)
    -- FLOWER SINK/REGROW maintenance: re-hide restored properties forever,
    -- not just once at boot. Scoped to the priority folders (the game only
    -- re-animates flowers/hives there), batched, compare-before-write.
    task.spawn(function()
        while Runtime.Running and Config.LowGraphics do
            -- Adaptive: while FPS is low the re-hide pass runs half as often
            -- instead of competing with the renderer for the same CPU.
            local interval = math.max(2, tonumber(Config.FixLagRehideInterval) or 8)
            if Config.FixLagAdaptive and Runtime.FpsLow then interval = interval * 2 end
            task.wait(interval)
            -- Sprinkler liveness: tracked instance chet (het han) -> clear
            -- flag de farm pass ke tiep dat lai DUNG MOT LAN.
            if Runtime.LastSprinklerField and Runtime.SprinklerInstance
                and not Runtime.SprinklerInstance.Parent then
                Runtime.SprinklerInstance = nil
                Runtime.LastSprinklerField = nil
                Runtime.SprinklerFieldHas = nil
            end
            priorityFolders = resolvePriorityFolders()
            for _, folder in ipairs(priorityFolders) do
                if folder.Parent then
                    hidePriorityFolder(folder)
                    -- GetDescendants MỘT lần (1 array) thay vì fastWalk gọi
                    -- GetChildren MỖI node: Flowers ~41k node = 41k lần cấp
                    -- phát table mỗi pass -> GC churn nặng trên cloud phone.
                    -- Cùng hành vi hide, chỉ rẻ hơn nhiều khi duyệt.
                    local descendants = folder:GetDescendants()
                    for i, node in ipairs(descendants) do
                        fastRehideNode(node)
                        if i % 2000 == 0 then task.wait() end
                    end
                end
            end
        end
    end)
    task.defer(function()
        remoteCall("PlayerSettingsEvent", "PollenPopUps", false)
    end)
    -- FPS WATCHDOG, now ADAPTIVE: it used to only warn every 5s while FPS
    -- was low. Now it sets Runtime.FpsLow (hysteresis: 2 low windows to
    -- enter, 2 good windows to leave) and the script throttles ITSELF -
    -- scanners scan slower, the re-hide pass runs half as often - instead
    -- of competing with the renderer for the same CPU while lagging.
    task.spawn(function()
        if not RunService or not RunService.RenderStepped then return end
        local accum, frames = 0, 0
        local windowStart = os.clock()
        local lowWindows, goodWindows = 0, 0
        -- Routed through connect() so Shutdown disconnects it: the old raw
        -- :Connect leaked a live RenderStepped callback after shutdown
        -- (it kept running and referencing Runtime on a dead script).
        connect(RunService.RenderStepped, function(delta)
            accum += delta
            frames += 1
        end)
        while Runtime.Running do
            task.wait(5)
            local elapsed = os.clock() - windowStart
            windowStart = os.clock()
            if elapsed > 0.5 and frames > 0 then
                local fps = frames / elapsed
                if fps <= 30 then
                    lowWindows += 1
                    goodWindows = 0
                elseif fps >= 45 then
                    goodWindows += 1
                    lowWindows = 0
                else
                    lowWindows, goodWindows = 0, 0
                end
                if Config.FixLagAdaptive and lowWindows >= 2 and not Runtime.FpsLow then
                    Runtime.FpsLow = true
                    local tokens = 0
                    pcall(function()
                        local folder = workspace:FindFirstChild("Collectibles")
                        tokens = folder and #folder:GetChildren() or 0
                    end)
                    warn(string.format("[BSS Kaitun] fps %d LOW | %s | %s | tokens=%d | conns=%d | %s - throttling scanners + re-hide",
                        math.floor(fps + 0.5), tostring(Runtime.State),
                        tostring(Runtime.Detail), tokens, #Runtime.Connections, tostring(Runtime.CurrentField)))
                elseif Config.FixLagAdaptive and goodWindows >= 2 and Runtime.FpsLow then
                    Runtime.FpsLow = false
                    warn(string.format("[BSS Kaitun] fps %d recovered - full speed",
                        math.floor(fps + 0.5)))
                end
            end
            accum, frames = 0, 0
        end
    end)
    -- Hide every other player: their characters + accessories + tools are one of
    -- the biggest lag sources on busy servers. Local-only hiding (render), no effect
    -- on gameplay for either side.
    if Config.FixLagHidePlayers then
        local function hideCharacter(character)
            if not character or character == Player.Character then return end
            for _, descendant in ipairs(character:GetDescendants()) do
                if descendant:IsA("BasePart") then
                    pcall(function()
                        descendant.LocalTransparencyModifier = 1
                        descendant.CastShadow = false
                    end)
                elseif descendant:IsA("Decal") then
                    pcall(function() descendant.Transparency = 1 end)
                elseif descendant:IsA("ParticleEmitter") or descendant:IsA("Trail") then
                    pcall(function()
                        descendant.Enabled = false
                        descendant.Rate = 0
                    end)
                elseif descendant:IsA("Animator") then
                    pcall(function()
                        for _, track in ipairs(descendant:GetPlayingAnimationTracks()) do
                            track:Stop(0)
                        end
                    end)
                end
            end
        end
        local function bindPlayer(otherPlayer)
            if otherPlayer == Player then return end
            -- Atlas-exact option (opt-in): destroy the character outright -
            -- zero render/animation/physics cost, versus the transparency
            -- hide below which only stops rendering + animations.
            if Config.FixLagDestroyPlayers then
                if otherPlayer.Character then
                    pcall(function() otherPlayer.Character:Destroy() end)
                end
                connect(otherPlayer.CharacterAdded, function(character)
                    if Runtime.Running and Config.FixLagDestroyPlayers then
                        pcall(function() character:Destroy() end)
                    end
                end)
                -- Respawn raced the Destroy->Connect window: catch the
                -- character that appeared in between (otherwise it stays
                -- visible until the NEXT respawn).
                if otherPlayer.Character then
                    pcall(function() otherPlayer.Character:Destroy() end)
                end
                return
            end
            if otherPlayer.Character then hideCharacter(otherPlayer.Character) end
            connect(otherPlayer.CharacterAdded, hideCharacter)
        end
        for _, otherPlayer in ipairs(Players:GetPlayers()) do bindPlayer(otherPlayer) end
        connect(Players.PlayerAdded, bindPlayer)
    end
    -- (Hide game UI removed per user request: game's own ScreenGuis stay ON.)
    task.spawn(function()
        while Runtime.Running and Config.LowGraphics do
            applyLightingSettings()
            pcall(function() settings().Rendering.QualityLevel = Enum.QualityLevel.Level01 end)
            -- New objects are handled by DescendantAdded; do not rescan the
            -- whole workspace periodically - that rescan itself spikes on mobile.
            task.wait(12)
        end
    end)
end

-- =============================================================================
-- EMBEDDED UI (ui.lua merged inline - no loadstring/readfile dependency)
-- =============================================================================
local UI = (function()
-- =============================================================================
-- BSS KAITUN UI  (ui.lua)  --  product build: polished, persistent, zero deps
-- =============================================================================
-- CONTRACT TÍCH HỢP (main script) - giữ nguyên từ bản trước:
--   local UI = loadstring(readfile("ui.lua"))()
--   UI.SetStatus(stateText, detailText)
--   UI.SetStats{HoneyPerHour=.., Uptime=.., Bees=.., Honey=.., Capacity=.., ...}
--   UI.SetGear("Pulsar | 42%")
--   UI.SetPlanters{{Name="Paper Planter", Field="Clover", Percent=0.64}}
--   UI.DefineControls{{Tab="Farm", Key="AutoFarm", Kind="Toggle", Label="Auto Farm"}, ...}
--     Kind: Toggle | Slider | Section | Button | Textbox/Input | Dropdown | Keybind
--     Dropdown: Options={...}, Default=..   Keybind: Default="E"   Textbox: Numeric=true
--   UI.OnChange(key, fn) / UI.SetValues(Config) / UI.Toggle(false)
--   UI.Notify(title, message, seconds, "info"|"good"|"warn")   -- toast (auto vào Log)
--   UI.Log(message, "info"|"good"|"warn"|"dim")                -- log panel Status
--   UI.CycleTheme() / UI.SetTheme("Honey"|"Midnight")          -- đổi theme TOÀN CÂY
--
-- BUYER EXPERIENCE:
--  * Bo tròn toàn bộ (window 14px, card 10px, control 8px) + shadow mềm
--  * Gradient title bar + accent, hover trên mọi row/tab, knob toggle nảy
--    (Back easing), slider có núm tròn phóng to khi chạm
--  * Toast notification xếp chồng góc phải, tự biến mất
--  * 2 theme: Honey (mặc định) / Midnight - đổi bằng nút 🎨, repaint TOÀN CÂY
--    (mọi card/stroke/control/hex/toast/pill/scrollbar ăn màu ngay)
--  * Sparkline honey/h (40 cột) + Log panel ngay tab Status
--  * TỰ LƯU: vị trí cửa sổ, trạng thái collapse, theme + toàn bộ Values ra
--    bss_kaitun_ui.json (writefile nếu executor hỗ trợ) - mở lại giữ nguyên
--  * Animation: cửa sổ trượt vào khi load, đổi tab có slide nhẹ
--
-- IDEAS còn lại (chưa làm):
--  [1] Minimap: chấm field + player + mob (Frame-based)
--  [2] Planter countdown mm:ss khi có dữ liệu giờ
--  [3] Boost tracker: field boost đang chạy + giây còn lại
--  [4] Nút "Panic" dừng mọi mover cạnh cửa sổ
-- =============================================================================

local getgenvFn = getgenv or function() return _G end
local ENV = getgenvFn()

if ENV.__BSSKaitunUI_Cleanup and type(ENV.__BSSKaitunUI_Cleanup) == "function" then
    pcall(ENV.__BSSKaitunUI_Cleanup)
end

local Players = game:GetService("Players")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local HttpService = game:GetService("HttpService")

local Player = Players.LocalPlayer
local writefileFn = rawget(ENV, "writefile") or (writefile and writefile)
local readfileFn = rawget(ENV, "readfile") or (readfile and readfile)
local SAVE_NAME = "bss_kaitun_ui.json"

-- =============================================================================
-- Themes
-- =============================================================================
local THEMES = {
    Honey = {
        Accent = Color3.fromRGB(255, 176, 32),
        AccentDim = Color3.fromRGB(196, 132, 25),
        AccentSoft = Color3.fromRGB(255, 208, 120),
        Background = Color3.fromRGB(24, 24, 28),
        Panel = Color3.fromRGB(32, 32, 38),
        PanelHover = Color3.fromRGB(44, 44, 52),
        PanelLight = Color3.fromRGB(48, 48, 57),
        Stroke = Color3.fromRGB(70, 70, 82),
        Text = Color3.fromRGB(240, 240, 240),
        TextDim = Color3.fromRGB(165, 165, 175),
        Good = Color3.fromRGB(96, 205, 125),
        Bad = Color3.fromRGB(235, 95, 95),
    },
    Midnight = {
        Accent = Color3.fromRGB(96, 165, 250),
        AccentDim = Color3.fromRGB(70, 125, 200),
        AccentSoft = Color3.fromRGB(150, 190, 250),
        Background = Color3.fromRGB(16, 18, 26),
        Panel = Color3.fromRGB(22, 25, 35),
        PanelHover = Color3.fromRGB(32, 36, 50),
        PanelLight = Color3.fromRGB(36, 41, 56),
        Stroke = Color3.fromRGB(55, 62, 84),
        Text = Color3.fromRGB(235, 240, 250),
        TextDim = Color3.fromRGB(150, 158, 178),
        Good = Color3.fromRGB(96, 205, 125),
        Bad = Color3.fromRGB(235, 95, 95),
    },
}
local currentThemeName = "Honey"
local T = THEMES.Honey

local WINDOW_SIZE = UDim2.fromOffset(500, 360)
local R_WINDOW, R_CARD, R_CTRL, R_PILL = 14, 10, 8, 999

-- =============================================================================
-- Helpers
-- =============================================================================
local function create(className, props, parent)
    local object = Instance.new(className)
    for key, value in pairs(props or {}) do
        if key ~= "Parent" then object[key] = value end
    end
    object.Parent = parent
    return object
end

local function corner(object, radius)
    create("UICorner", {CornerRadius = UDim.new(0, radius or R_CTRL)}, object)
    return object
end

local function strokeOf(object, color, thickness, transparency)
    create("UIStroke", {
        Color = color or T.Stroke, Thickness = thickness or 1,
        Transparency = transparency or 0,
    }, object)
    return object
end

local function vGradient(object, topAlpha, bottomAlpha)
    create("UIGradient", {
        Rotation = 90,
        Color = ColorSequence.new(Color3.new(1, 1, 1), Color3.new(1, 1, 1)),
        Transparency = NumberSequence.new({
            NumberSequenceKeypoint.new(0, topAlpha or 0),
            NumberSequenceKeypoint.new(1, bottomAlpha or 0.25),
        }),
    }, object)
    return object
end

local function pad(object, all)
    create("UIPadding", {
        PaddingTop = UDim.new(0, all), PaddingBottom = UDim.new(0, all),
        PaddingLeft = UDim.new(0, all), PaddingRight = UDim.new(0, all),
    }, object)
    return object
end

local function setText(object, text)
    pcall(function() object.Text = text end)
    return object
end

-- =============================================================================
-- Game image resolver: lấy texture CỦA CHÍNH GAME (client đã load sẵn, không
-- cần download gì) gán vào ImageLabel.Image qua chuỗi rbxassetid từ
-- Decal.Texture. Nguồn chính: ReplicatedStorage.EggTypes.<...>Icon (icon
-- planter/egg/tròng game). Tên lộn xộn ("Plastic Planter" -> "PlasticPlanterIcon",
-- "The Planter Of Plenty" -> "PlentyPlanterIcon") nên so khớp BẰNG CHUẨN HÓA:
-- bỏ mọi ký tự không phải chữ-số, thử full-name rồi từ-cuối + "plantericon".
-- =============================================================================
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local function normalizeImageName(text)
    -- Ngoặc đơn ép gsub trả MỘT giá trị (string + count). Không có nó,
    -- table.insert(words, normalizeImageName(w)) nhận 3 args -> crash
    -- "number expected, got string", bị pcall nuốt -> mọi icon game mất tăm.
    return (string.lower(tostring(text or "")):gsub("[^%w]", ""))
end

local function textureOf(instance)
    if not instance then return nil end
    if instance:IsA("Decal") or instance:IsA("Texture") then
        return instance.Texture ~= "" and instance.Texture or nil
    end
    if instance:IsA("ImageLabel") or instance:IsA("ImageButton") then
        return instance.Image ~= "" and instance.Image or nil
    end
    local inner = instance:FindFirstChildWhichIsA("Decal", true)
        or instance:FindFirstChildWhichIsA("Texture", true)
        or instance:FindFirstChildWhichIsA("ImageLabel", true)
    return textureOf(inner)
end

local function resolveGameImage(itemName)
    if type(itemName) ~= "string" or itemName == "" then return nil end
    local eggTypes = ReplicatedStorage:FindFirstChild("EggTypes")
    if not eggTypes then return nil end
    local wantedFull = normalizeImageName(itemName) .. "icon"
    local words = {}
    for word in itemName:gmatch("%S+") do table.insert(words, normalizeImageName(word)) end
    local wantedLast = words[#words] and (words[#words] .. "plantericon") or nil
    local best
    for _, child in ipairs(eggTypes:GetChildren()) do
        local normalized = normalizeImageName(child.Name)
        if normalized == wantedFull
            or (wantedLast and normalized == wantedLast) then
            best = child
            if normalized == wantedFull then break end
        end
    end
    if not best then
        -- Fallback thoải mái hơn: icon chứa nguyên tên chuẩn hóa.
        local stripped = normalizeImageName(itemName)
        for _, child in ipairs(eggTypes:GetChildren()) do
            local normalized = normalizeImageName(child.Name)
            if normalized:sub(1, #stripped) == stripped then
                best = child
                break
            end
        end
    end
    return textureOf(best)
end

-- =============================================================================
-- Icon item phủ MỌI category (cho tab Items + detail):
--   1. EggTypes "<Name>Icon"  -> egg/planter/material/vial/wax/drive/treat/ticket...
--   2. Buffs "<Item Name> Icon" -> mask/guard/belt/boots + drive/extract...
--   3. Accessories "<Item Name>" -> vài mask/hat có Decal.
--   4. BeeTypes.Thumbnails "<Tên>" -> event bee (Photon/Crimson/Cobalt...),
--      cùng nguồn mặt ong của Show Hive.
-- Collector/backpack/sprinkler là model 3D màu, KHÔNG có icon Decal trong game
-- -> trả nil, UI hiện placeholder chữ cái đầu (không đoán bừa asset id).
-- Index dựng MỘT lần (lazy) rồi tra O(1); cache kết quả theo tên. Mọi bước
-- pcall-guard để folder thiếu trên client lạ không crash.
-- =============================================================================
local itemImageCache = {}
local buffIconIndex, accIconIndex, beeThumbIndex
local function buildIconIndex(folder)
    local index = {}
    if folder then
        for _, child in ipairs(folder:GetChildren()) do
            local ok, tex = pcall(textureOf, child)
            if ok and tex then index[normalizeImageName(child.Name)] = tex end
        end
    end
    return index
end
-- Icon trưng bày trong shop (Dapper bundle...): vài item chỉ có ảnh ở chính
-- model trưng bày workspace.Shops.<shop>.Items.<item>.
local shopIconIndex
local function buildShopIconIndex()
    local index = {}
    local shops = workspace:FindFirstChild("Shops")
    if shops then
        for _, shop in ipairs(shops:GetChildren()) do
            local items = shop:FindFirstChild("Items", true)
            if items then
                for _, item in ipairs(items:GetChildren()) do
                    local ok, tex = pcall(textureOf, item)
                    if ok and tex then index[normalizeImageName(item.Name)] = tex end
                end
            end
        end
    end
    return index
end
local function resolveItemImage(itemName)
    if type(itemName) ~= "string" or itemName == "" then return nil end
    local cached = itemImageCache[itemName]
    if cached ~= nil then return cached or nil end
    local texture = resolveGameImage(itemName)
    -- Egg: EggTypes đặt tên "BasicIcon"/"SilverIcon" (không có chữ Egg) nên
    -- "Basic Egg" không khớp full -> thử bỏ đuôi "egg" ("Basic" -> BasicIcon).
    if not texture then
        local bare = itemName:gsub("%s*[Ee]gg%s*$", "")
        if bare ~= itemName and bare ~= "" then texture = resolveGameImage(bare) end
    end
    if not texture then
        if not buffIconIndex then
            buffIconIndex = buildIconIndex(ReplicatedStorage:FindFirstChild("Buffs"))
        end
        texture = buffIconIndex[normalizeImageName(itemName) .. "icon"]
    end
    if not texture then
        if not accIconIndex then
            accIconIndex = buildIconIndex(ReplicatedStorage:FindFirstChild("Accessories"))
        end
        texture = accIconIndex[normalizeImageName(itemName)]
    end
    if not texture then
        if not shopIconIndex then
            shopIconIndex = buildShopIconIndex()
        end
        texture = shopIconIndex[normalizeImageName(itemName)]
    end
    -- Event bee: "Photon Bee" -> Thumbnails.Photon (bỏ đuôi "bee"). Chỉ áp dụng
    -- khi tên kết thúc bằng "bee" để không nhầm item khác.
    if not texture then
        local wanted = normalizeImageName(itemName)
        if wanted:sub(-3) == "bee" then
            if not beeThumbIndex then
                local beeTypes = ReplicatedStorage:FindFirstChild("BeeTypes")
                beeThumbIndex = buildIconIndex(beeTypes and beeTypes:FindFirstChild("Thumbnails"))
            end
            texture = beeThumbIndex[wanted] or beeThumbIndex[wanted:gsub("bee$", "")]
        end
    end
    -- Bulk pack ("Treat x10", "RoyalJelly x100"...): dùng icon của bản lẻ.
    if not texture then
        local base = itemName:gsub("%s*[xX]%s*%d+$", "")
        if base ~= itemName and base ~= "" then texture = resolveItemImage(base) end
    end
    itemImageCache[itemName] = texture or false
    return texture
end

-- Tool collect/backpack/sprinkler: game KHÔNG có icon Decal cho chúng, nhưng
-- model thật nằm trong ReplicatedStorage (CollectorModels / BackpackModels /
-- Sprinklers.Models) -> UI render model thật bằng ViewportFrame làm "ảnh".
-- Index dựng một lần (lazy), cache theo tên; khớp tên gốc rồi tới bỏ tiền tố
-- ("Coconut Canister" -> "Canister", "Blue Port-O-Hive" -> "Port-O-Hive").
local toolModelIndex
local itemModelCache = {}
local function buildToolModelIndex()
    local index = {}
    local sprinklers = ReplicatedStorage:FindFirstChild("Sprinklers")
    local folders = {
        ReplicatedStorage:FindFirstChild("CollectorModels"),
        ReplicatedStorage:FindFirstChild("BackpackModels"),
        sprinklers and sprinklers:FindFirstChild("Models"),
    }
    for _, folder in ipairs(folders) do
        if folder then
            for _, child in ipairs(folder:GetChildren()) do
                index[normalizeImageName(child.Name)] = child
            end
        end
    end
    -- Shop display: item không có model trong RS (Parachute/Glider...) vẫn có
    -- model trưng bày ở workspace.Shops.<shop>.Items -> preview fallback.
    local shops = workspace:FindFirstChild("Shops")
    if shops then
        for _, shop in ipairs(shops:GetChildren()) do
            local items = shop:FindFirstChild("Items", true)
            if items then
                for _, item in ipairs(items:GetChildren()) do
                    local key = normalizeImageName(item.Name)
                    if not index[key] then index[key] = item end
                end
            end
        end
    end
    return index
end
local function resolveItemModel(itemName)
    if type(itemName) ~= "string" or itemName == "" then return nil end
    local cached = itemModelCache[itemName]
    if cached ~= nil then return cached or nil end
    if not toolModelIndex then toolModelIndex = buildToolModelIndex() end
    local model = toolModelIndex[normalizeImageName(itemName)]
    if not model then
        local words = {}
        for word in itemName:gmatch("%S+") do table.insert(words, word) end
        for i = 2, #words do
            model = toolModelIndex[normalizeImageName(table.concat(words, " ", i))]
            if model then break end
        end
    end
    itemModelCache[itemName] = model or false
    return model
end

-- Texture nền honeycomb (nếu game có sẵn ảnh pattern) - tiled, rất mờ, làm
-- nền chìm cho panel hive. Không tìm thấy thì bỏ qua (panel vẫn có gradient).
local hivePatternCache
local function resolveHivePattern()
    if hivePatternCache ~= nil then return hivePatternCache end
    hivePatternCache = false
    local roots = {
        ReplicatedStorage:FindFirstChild("Assets"),
        ReplicatedStorage:FindFirstChild("UI"),
        ReplicatedStorage:FindFirstChild("Images"),
        ReplicatedStorage,
    }
    for _, root in ipairs(roots) do
        if root then
            for _, child in ipairs(root:GetChildren()) do
                local n = normalizeImageName(child.Name)
                if n:find("honeycomb", 1, true) or n:find("hexpattern", 1, true)
                    or n:find("combpattern", 1, true) then
                    local tex = textureOf(child)
                    if tex then
                        hivePatternCache = tex
                        return tex
                    end
                end
            end
        end
    end
    return false
end

-- Hover theo ROLE (không giữ giá trị màu cũ) để đổi theme là ăn ngay.
local function hoverify(object, baseRole, hoverRole)
    object.MouseEnter:Connect(function()
        TweenService:Create(object, TweenInfo.new(0.12), {BackgroundColor3 = T[hoverRole] or T.PanelHover}):Play()
    end)
    object.MouseLeave:Connect(function()
        TweenService:Create(object, TweenInfo.new(0.18), {BackgroundColor3 = T[baseRole] or T.PanelLight}):Play()
    end)
end

local function themeColor()
    return T
end

-- =============================================================================
-- Root ScreenGui (gethui > CoreGui > PlayerGui)
-- =============================================================================
local rootGui
do
    local candidates = {}
    local gethuiFn = rawget(ENV, "gethui") or (gethui and gethui)
    if type(gethuiFn) == "function" then
        pcall(function() table.insert(candidates, gethuiFn()) end)
    end
    table.insert(candidates, game:GetService("CoreGui"))
    if Player then table.insert(candidates, Player:FindFirstChildOfClass("PlayerGui")) end

    rootGui = create("ScreenGui", {
        Name = "BSSKaitunCard", ResetOnSpawn = false,
        ZIndexBehavior = Enum.ZIndexBehavior.Sibling, DisplayOrder = 9,
    })
    for _, candidate in ipairs(candidates) do
        if candidate then
            local ok = pcall(function() rootGui.Parent = candidate end)
            if ok and rootGui.Parent == candidate then break end
        end
    end
    if not rootGui.Parent then
        rootGui.Parent = Player and Player:FindFirstChildOfClass("PlayerGui")
    end
end

-- =============================================================================
-- UI table
-- =============================================================================
local UI = {
    Values = {}, _tabs = {}, _pages = {}, _callbacks = {}, _refs = {},
    _built = {}, _themeListeners = {},
}

-- =============================================================================
-- THEME REPAINT TOÀN CÂY: đổi theme phải ăn MỌI phần tử (card, stroke, control,
-- hex, toast, pill, scrollbar...) chứ không chỉ vài phần tĩnh. Cách chắc chắn
-- mà không phải bind từng create(): dựng map màu-cũ -> màu-mới theo ROLE rồi
-- quét rootGui, hễ thuộc tính màu nào khớp màu palette cũ thì thay màu mới.
-- Màu tự do (rarity, GOLD, trắng/đen...) không nằm trong palette nên giữ nguyên.
-- Color3 là userdata nên KHÔNG dùng làm key table được (hash theo identity) ->
-- key bằng chuỗi "R,G,B" làm tròn.
-- =============================================================================
local function colorKey(c)
    return string.format("%d,%d,%d",
        math.floor(c.R * 255 + 0.5), math.floor(c.G * 255 + 0.5), math.floor(c.B * 255 + 0.5))
end

local function repaintTheme(oldPalette, newPalette)
    local map = {}
    for role, oldColor in pairs(oldPalette) do
        local newColor = newPalette[role]
        if newColor then map[colorKey(oldColor)] = newColor end
    end
    local function swap(color)
        local replacement = map[colorKey(color)]
        return replacement or color
    end
    for _, obj in ipairs(rootGui:GetDescendants()) do
        pcall(function()
            if obj:IsA("GuiObject") then
                obj.BackgroundColor3 = swap(obj.BackgroundColor3)
            end
            if obj:IsA("TextLabel") or obj:IsA("TextButton") or obj:IsA("TextBox") then
                obj.TextColor3 = swap(obj.TextColor3)
            end
            if obj:IsA("ImageLabel") or obj:IsA("ImageButton") then
                obj.ImageColor3 = swap(obj.ImageColor3)
            end
            if obj:IsA("ScrollingFrame") then
                obj.ScrollBarImageColor3 = swap(obj.ScrollBarImageColor3)
            end
            if obj:IsA("UIStroke") then
                obj.Color = swap(obj.Color)
            end
        end)
    end
end

-- =============================================================================
-- Window + shadow + title bar
-- =============================================================================
local shadow = corner(create("Frame", {
    Name = "Shadow",
    Size = WINDOW_SIZE + UDim2.fromOffset(10, 12),
    Position = UDim2.new(1, -WINDOW_SIZE.X.Offset - 24, 0, 58),
    BackgroundColor3 = Color3.new(0, 0, 0),
    BackgroundTransparency = 0.82,
    BorderSizePixel = 0,
}, rootGui), 18)

local window = corner(create("Frame", {
    Name = "Window",
    Size = WINDOW_SIZE,
    Position = UDim2.new(1, -WINDOW_SIZE.X.Offset - 20, 0, 60),
    BackgroundColor3 = T.Background,
    Active = true,
    ClipsDescendants = false,
}, rootGui), R_WINDOW)
strokeOf(window, T.Stroke, 1, 0.25)
vGradient(window, 0, 0.06)

local titleBar = create("Frame", {
    Name = "TitleBar",
    Size = UDim2.new(1, 0, 0, 40),
    BackgroundColor3 = T.Panel,
}, window)
corner(titleBar, R_WINDOW)
-- Phủ đáy titleBar để chỉ bo TRÊN (UICorner không bo được nửa góc).
create("Frame", {
    Name = "SquarePatch",
    Size = UDim2.new(1, 0, 0.5, 0),
    Position = UDim2.new(0, 0, 0.5, 0),
    BackgroundColor3 = T.Panel,
    BorderSizePixel = 0,
}, titleBar)
vGradient(titleBar, 0, 0.18)

-- Chấm accent nhấp nhô trước tiêu đề.
local statusDot = create("Frame", {
    Name = "Dot",
    Size = UDim2.fromOffset(8, 8),
    Position = UDim2.fromOffset(14, 16),
    BackgroundColor3 = T.Good,
}, titleBar)
corner(statusDot, R_PILL)

local titleLabel = create("TextLabel", {
    Name = "Title",
    Size = UDim2.new(1, -170, 1, 0),
    Position = UDim2.fromOffset(30, 0),
    BackgroundTransparency = 1,
    Font = Enum.Font.GothamBold,
    Text = "BSS Kaitun",
    TextColor3 = T.Accent,
    TextSize = 16,
    TextXAlignment = Enum.TextXAlignment.Left,
}, titleBar)

local themeButton = corner(create("TextButton", {
    Name = "Theme",
    Size = UDim2.fromOffset(30, 26),
    Position = UDim2.new(1, -100, 0.5, -13),
    BackgroundColor3 = T.PanelLight,
    Font = Enum.Font.GothamBold,
    Text = "🎨",
    TextColor3 = T.Text,
    TextSize = 13,
}, titleBar), R_CTRL)
hoverify(themeButton, "PanelLight", "PanelHover")

local collapseButton = corner(create("TextButton", {
    Name = "Collapse",
    Size = UDim2.fromOffset(34, 26),
    Position = UDim2.new(1, -60, 0.5, -13),
    BackgroundColor3 = T.PanelLight,
    Font = Enum.Font.GothamBold,
    Text = "—",
    TextColor3 = T.Text,
    TextSize = 13,
}, titleBar), R_CTRL)
hoverify(collapseButton, "PanelLight", "PanelHover")
local collapsed = false

-- Drag (freeze Scale->Offset trước khi kéo + release toàn cục + clamp theo viewport)
do
    local dragging, dragStart, startPos
    titleBar.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1
            or input.UserInputType == Enum.UserInputType.Touch then
            dragging = true
            dragStart = input.Position
            pcall(function()
                window.Position = UDim2.fromOffset(
                    window.AbsolutePosition.X - rootGui.AbsolutePosition.X,
                    window.AbsolutePosition.Y - rootGui.AbsolutePosition.Y)
                shadow.Position = UDim2.fromOffset(
                    window.Position.X.Offset - 5, window.Position.Y.Offset - 6)
            end)
            startPos = window.Position
        end
    end)
    UserInputService.InputEnded:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1
            or input.UserInputType == Enum.UserInputType.Touch then
            if dragging then UI._saveSoon() end
            dragging = false
        end
    end)
    UserInputService.InputChanged:Connect(function(input)
        if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement
            or input.UserInputType == Enum.UserInputType.Touch) then
            local delta = input.Position - dragStart
            local maxX = math.max(80, rootGui.AbsoluteSize.X - 80)
            local maxY = math.max(40, rootGui.AbsoluteSize.Y - 40)
            local x = math.clamp(startPos.X.Offset + delta.X,
                -WINDOW_SIZE.X.Offset + 80, maxX)
            local y = math.clamp(startPos.Y.Offset + delta.Y, 0, maxY)
            window.Position = UDim2.fromOffset(x, y)
            shadow.Position = UDim2.fromOffset(x - 5, y - 6)
        end
    end)
end

local bodyHolder = create("Frame", {
    Name = "Body",
    Size = UDim2.new(1, 0, 1, -40),
    Position = UDim2.fromOffset(0, 40),
    BackgroundTransparency = 1,
    ClipsDescendants = true,
}, window)

-- =============================================================================
-- Tab system (icon + label + underline active)
-- =============================================================================
local tabBar = create("Frame", {
    Name = "Tabs",
    Size = UDim2.new(1, -20, 0, 34),
    Position = UDim2.fromOffset(10, 6),
    BackgroundColor3 = T.Panel,
}, bodyHolder)
corner(tabBar, R_CARD)

local pageHolder = create("Frame", {
    Name = "Pages",
    Size = UDim2.new(1, -20, 1, -76),
    Position = UDim2.fromOffset(10, 48),
    BackgroundTransparency = 1,
    ClipsDescendants = true,
}, bodyHolder)

local TAB_DEFS = {
    {Name = "Status", Icon = "📊"},
    {Name = "Farm", Icon = "🏡"},
    {Name = "Move", Icon = "👟"},
    {Name = "Hive", Icon = "🍯"},
    {Name = "Lag", Icon = "⚡"},
    {Name = "Planter", Icon = "🪴"},
    {Name = "Items", Icon = "🎒"},
}

do
    create("UIListLayout", {
        FillDirection = Enum.FillDirection.Horizontal,
        Padding = UDim.new(0, 4),
        SortOrder = Enum.SortOrder.LayoutOrder,
        HorizontalAlignment = Enum.HorizontalAlignment.Center,
    }, tabBar)
    pad(tabBar, 4)

    for index, def in ipairs(TAB_DEFS) do
        local button = corner(create("TextButton", {
            Name = def.Name,
            LayoutOrder = index,
            Size = UDim2.new(0, 64, 1, 0),
            BackgroundColor3 = T.PanelLight,
            Font = Enum.Font.GothamMedium,
            Text = def.Icon .. " " .. def.Name,
            TextColor3 = T.TextDim,
            TextSize = 10,
        }, tabBar), R_CTRL)
        local underline = corner(create("Frame", {
            Name = "Underline",
            Size = UDim2.new(0, 0, 0, 3),
            Position = UDim2.new(0.5, 0, 1, -3),
            AnchorPoint = Vector2.new(0.5, 0),
            BackgroundColor3 = T.Accent,
        }, button), R_PILL)

        local page = create("ScrollingFrame", {
            Name = def.Name,
            Size = UDim2.new(1, 0, 1, 0),
            BackgroundTransparency = 1,
            BorderSizePixel = 0,
            ScrollBarThickness = 4,
            ScrollBarImageColor3 = T.AccentDim,
            CanvasSize = UDim2.new(0, 0, 0, 0),
            AutomaticCanvasSize = Enum.AutomaticSize.Y,
            Visible = index == 1,
        }, pageHolder)
        create("UIListLayout", {
            Padding = UDim.new(0, 6),
            SortOrder = Enum.SortOrder.LayoutOrder,
        }, page)
        pad(page, 4)

        button.MouseEnter:Connect(function()
            if not page.Visible then
                TweenService:Create(button, TweenInfo.new(0.12),
                    {BackgroundColor3 = T.PanelHover}):Play()
            end
        end)
        button.MouseLeave:Connect(function()
            if not page.Visible then
                TweenService:Create(button, TweenInfo.new(0.18),
                    {BackgroundColor3 = T.PanelLight}):Play()
            end
        end)
        button.MouseButton1Click:Connect(function()
            for name, other in pairs(UI._pages) do
                other.Visible = (name == def.Name)
            end
            for name, other in pairs(UI._tabs) do
                local active = (name == def.Name)
                other.BackgroundColor3 = active and T.Accent or T.PanelLight
                pcall(function()
                    other.TextColor3 = active and T.Background or T.TextDim
                end)
                local bar = other:FindFirstChild("Underline")
                if bar then
                    TweenService:Create(bar, TweenInfo.new(0.2, Enum.EasingStyle.Quad), {
                        Size = active and UDim2.new(0.6, 0, 0, 3) or UDim2.new(0, 0, 0, 3),
                    }):Play()
                end
            end
            -- Slide nhẹ khi đổi tab.
            page.Position = UDim2.fromOffset(10, 0)
            TweenService:Create(page, TweenInfo.new(0.18, Enum.EasingStyle.Quad), {
                Position = UDim2.fromOffset(0, 0),
            }):Play()
        end)
        UI._tabs[def.Name] = button
        UI._pages[def.Name] = page
    end
    UI._tabs.Status.BackgroundColor3 = T.Accent
    UI._tabs.Status.TextColor3 = T.Background
    local firstBar = UI._tabs.Status:FindFirstChild("Underline")
    if firstBar then firstBar.Size = UDim2.new(0.6, 0, 0, 3) end
end

-- =============================================================================
-- Components
-- =============================================================================
local function applyValue(key, value)
    UI.Values[key] = value
    UI._saveSoon()
    local callback = UI._callbacks[key]
    if type(callback) == "function" then
        task.spawn(function() pcall(callback, value) end)
    end
end

local function buildToggle(page, def, order)
    local row = corner(create("Frame", {
        Name = "Ctrl_" .. tostring(def.Key),
        LayoutOrder = order,
        Size = UDim2.new(1, 0, 0, 42),
        BackgroundColor3 = T.Panel,
    }, page), R_CTRL)
    strokeOf(row, T.Stroke, 1, 0.55)
    create("TextLabel", {
        Size = UDim2.new(1, -76, 1, 0),
        Position = UDim2.fromOffset(14, 0),
        BackgroundTransparency = 1,
        Font = Enum.Font.Gotham,
        Text = def.Label or def.Key,
        TextColor3 = def.Danger and T.Bad or T.Text,
        TextSize = 14,
        TextXAlignment = Enum.TextXAlignment.Left,
    }, row)
    local track = corner(create("TextButton", {
        Size = UDim2.fromOffset(48, 26),
        Position = UDim2.new(1, -60, 0.5, -13),
        BackgroundColor3 = T.PanelLight,
        Text = "",
    }, row), R_PILL)
    strokeOf(track, T.Stroke, 1, 0.4)
    local knob = corner(create("Frame", {
        Size = UDim2.fromOffset(20, 20),
        Position = UDim2.fromOffset(3, 3),
        BackgroundColor3 = T.TextDim,
    }, track), R_PILL)

    local function render(state)
        TweenService:Create(track, TweenInfo.new(0.18), {
            BackgroundColor3 = state and T.Accent or T.PanelLight,
        }):Play()
        TweenService:Create(knob, TweenInfo.new(0.22, Enum.EasingStyle.Back, Enum.EasingDirection.Out), {
            Position = state and UDim2.fromOffset(25, 3) or UDim2.fromOffset(3, 3),
            BackgroundColor3 = state and T.Background or T.TextDim,
        }):Play()
    end
    local current = UI.Values[def.Key] and true or false
    render(current)
    track.MouseButton1Click:Connect(function()
        current = not current
        render(current)
        applyValue(def.Key, current)
    end)
    UI._refs[def.Key] = {Render = function(value) render(value and true or false) end}
    return row
end

local function buildSlider(page, def, order)
    local min = tonumber(def.Min) or 0
    local max = tonumber(def.Max) or 100
    local step = math.max(0.01, tonumber(def.Step) or 1)
    local row = corner(create("Frame", {
        Name = "Ctrl_" .. tostring(def.Key),
        LayoutOrder = order,
        Size = UDim2.new(1, 0, 0, 52),
        BackgroundColor3 = T.Panel,
    }, page), R_CTRL)
    strokeOf(row, T.Stroke, 1, 0.55)
    create("TextLabel", {
        Size = UDim2.new(1, -96, 0, 20),
        Position = UDim2.fromOffset(14, 6),
        BackgroundTransparency = 1,
        Font = Enum.Font.Gotham,
        Text = def.Label or def.Key,
        TextColor3 = T.Text,
        TextSize = 14,
        TextXAlignment = Enum.TextXAlignment.Left,
    }, row)
    local valueLabel = create("TextLabel", {
        Size = UDim2.fromOffset(78, 20),
        Position = UDim2.new(1, -90, 0, 6),
        BackgroundTransparency = 1,
        Font = Enum.Font.GothamBold,
        Text = "-",
        TextColor3 = T.Accent,
        TextSize = 14,
        TextXAlignment = Enum.TextXAlignment.Right,
    }, row)
    local bar = corner(create("Frame", {
        Size = UDim2.new(1, -28, 0, 8),
        Position = UDim2.new(0, 14, 1, -16),
        BackgroundColor3 = T.PanelLight,
    }, row), R_PILL)
    local fill = corner(create("Frame", {
        Size = UDim2.new(0, 0, 1, 0),
        BackgroundColor3 = T.Accent,
    }, bar), R_PILL)
    vGradient(fill, 0, 0.3)
    local handle = corner(create("Frame", {
        AnchorPoint = Vector2.new(0.5, 0.5),
        Size = UDim2.fromOffset(14, 14),
        Position = UDim2.new(0, 0, 0.5, 0),
        BackgroundColor3 = T.Text,
        ZIndex = 2,
    }, fill), R_PILL)
    strokeOf(handle, T.Accent, 2, 0)

    local function snap(value)
        return math.clamp(math.floor(value / step + 0.5) * step, min, max)
    end
    local function render(value)
        value = snap(tonumber(value) or min)
        local alpha = math.clamp((value - min) / math.max(0.001, max - min), 0, 1)
        fill.Size = UDim2.new(alpha, 0, 1, 0)
        setText(valueLabel, tostring(value))
    end
    render(tonumber(UI.Values[def.Key]) or min)

    local draggingSlider = false
    local function setFromX(x)
        local alpha = math.clamp((x - bar.AbsolutePosition.X) / math.max(1, bar.AbsoluteSize.X), 0, 1)
        local value = snap(min + (max - min) * alpha)
        render(value)
        applyValue(def.Key, value)
    end
    bar.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1
            or input.UserInputType == Enum.UserInputType.Touch then
            draggingSlider = true
            TweenService:Create(handle, TweenInfo.new(0.12), {Size = UDim2.fromOffset(18, 18)}):Play()
            setFromX(input.Position.X)
        end
    end)
    UserInputService.InputEnded:Connect(function(input)
        if (input.UserInputType == Enum.UserInputType.MouseButton1
            or input.UserInputType == Enum.UserInputType.Touch) and draggingSlider then
            draggingSlider = false
            TweenService:Create(handle, TweenInfo.new(0.15), {Size = UDim2.fromOffset(14, 14)}):Play()
        end
    end)
    UserInputService.InputChanged:Connect(function(input)
        if draggingSlider and (input.UserInputType == Enum.UserInputType.MouseMovement
            or input.UserInputType == Enum.UserInputType.Touch) then
            setFromX(input.Position.X)
        end
    end)
    UI._refs[def.Key] = {Render = function(value) render(tonumber(value) or min) end}
    return row
end

-- =============================================================================
-- Control kinds MỚI: Section / Button / Textbox / Dropdown / Keybind.
-- Cùng pattern buildX(page, def, order) -> row, đăng ký UI._refs[Key].Render
-- để SetValues repaint được. Màu dùng T.* nên đổi theme là ăn (repaintTheme).
-- =============================================================================
local dropdownPopups = {}

local function buildSection(page, def, order)
    local row = create("Frame", {
        Name = "Section_" .. tostring(def.Label or order),
        LayoutOrder = order,
        Size = UDim2.new(1, 0, 0, 26),
        BackgroundTransparency = 1,
    }, page)
    create("TextLabel", {
        Size = UDim2.new(1, -8, 1, 0),
        Position = UDim2.fromOffset(4, 0),
        BackgroundTransparency = 1,
        Font = Enum.Font.GothamBold,
        Text = string.upper(tostring(def.Label or "")),
        TextColor3 = T.AccentDim,
        TextSize = 11,
        TextXAlignment = Enum.TextXAlignment.Left,
    }, row)
    create("Frame", {
        Size = UDim2.new(1, -8, 0, 1),
        Position = UDim2.new(0, 4, 1, -2),
        BackgroundColor3 = T.Stroke,
        BackgroundTransparency = 0.4,
        BorderSizePixel = 0,
    }, row)
    return row
end

local function buildButton(page, def, order)
    local row = corner(create("TextButton", {
        Name = "Ctrl_" .. tostring(def.Key),
        LayoutOrder = order,
        Size = UDim2.new(1, 0, 0, 40),
        BackgroundColor3 = T.Panel,
        Font = Enum.Font.GothamMedium,
        Text = def.Label or def.Key,
        TextColor3 = def.Danger and T.Bad or T.Text,
        TextSize = 14,
        AutoButtonColor = false,
    }, page), R_CTRL)
    strokeOf(row, T.Stroke, 1, 0.55)
    hoverify(row, "Panel", "PanelHover")
    row.MouseButton1Click:Connect(function()
        TweenService:Create(row, TweenInfo.new(0.08), {BackgroundColor3 = T.AccentDim}):Play()
        task.delay(0.12, function()
            TweenService:Create(row, TweenInfo.new(0.16), {BackgroundColor3 = T.Panel}):Play()
        end)
        local callback = UI._callbacks[def.Key]
        if type(callback) == "function" then
            task.spawn(function() pcall(callback) end)
        end
    end)
    UI._refs[def.Key] = {Render = function() end}
    return row
end

local function buildTextbox(page, def, order)
    local row = corner(create("Frame", {
        Name = "Ctrl_" .. tostring(def.Key),
        LayoutOrder = order,
        Size = UDim2.new(1, 0, 0, 42),
        BackgroundColor3 = T.Panel,
    }, page), R_CTRL)
    strokeOf(row, T.Stroke, 1, 0.55)
    create("TextLabel", {
        Size = UDim2.new(1, -150, 1, 0),
        Position = UDim2.fromOffset(14, 0),
        BackgroundTransparency = 1,
        Font = Enum.Font.Gotham,
        Text = def.Label or def.Key,
        TextColor3 = T.Text,
        TextSize = 14,
        TextXAlignment = Enum.TextXAlignment.Left,
    }, row)
    local box = corner(create("TextBox", {
        Size = UDim2.new(0, 130, 0, 26),
        Position = UDim2.new(1, -142, 0.5, -13),
        BackgroundColor3 = T.PanelLight,
        Font = Enum.Font.Gotham,
        Text = tostring(UI.Values[def.Key] or def.Default or ""),
        PlaceholderText = def.Placeholder or "...",
        TextColor3 = T.Text,
        PlaceholderColor3 = T.TextDim,
        TextSize = 13,
        ClearTextOnFocus = false,
        TextXAlignment = Enum.TextXAlignment.Left,
    }, row), R_CTRL)
    strokeOf(box, T.Stroke, 1, 0.4)
    pad(box, 5)
    local function commit()
        local value = box.Text
        if def.Numeric then
            value = tonumber(value) or tonumber(def.Default) or 0
        end
        applyValue(def.Key, value)
    end
    box.FocusLost:Connect(function() commit() end)
    UI._refs[def.Key] = {Render = function(v) box.Text = tostring(v == nil and "" or v) end}
    return row
end

local function buildDropdown(page, def, order)
    local options = type(def.Options) == "table" and def.Options or {}
    local row = corner(create("Frame", {
        Name = "Ctrl_" .. tostring(def.Key),
        LayoutOrder = order,
        Size = UDim2.new(1, 0, 0, 42),
        BackgroundColor3 = T.Panel,
    }, page), R_CTRL)
    strokeOf(row, T.Stroke, 1, 0.55)
    create("TextLabel", {
        Size = UDim2.new(1, -180, 1, 0),
        Position = UDim2.fromOffset(14, 0),
        BackgroundTransparency = 1,
        Font = Enum.Font.Gotham,
        Text = def.Label or def.Key,
        TextColor3 = T.Text,
        TextSize = 14,
        TextXAlignment = Enum.TextXAlignment.Left,
    }, row)
    local btn = corner(create("TextButton", {
        Size = UDim2.new(0, 160, 0, 26),
        Position = UDim2.new(1, -172, 0.5, -13),
        BackgroundColor3 = T.PanelLight,
        Text = "",
        AutoButtonColor = false,
    }, row), R_CTRL)
    strokeOf(btn, T.Stroke, 1, 0.4)
    local btnLabel = create("TextLabel", {
        Size = UDim2.new(1, -26, 1, 0),
        Position = UDim2.fromOffset(9, 0),
        BackgroundTransparency = 1,
        Font = Enum.Font.Gotham,
        Text = "-",
        TextColor3 = T.Text,
        TextSize = 13,
        TextXAlignment = Enum.TextXAlignment.Left,
        TextTruncate = Enum.TextTruncate.AtEnd,
    }, btn)
    create("TextLabel", {
        Size = UDim2.fromOffset(16, 16),
        Position = UDim2.new(1, -20, 0.5, -8),
        BackgroundTransparency = 1,
        Font = Enum.Font.GothamBold,
        Text = "▾",
        TextColor3 = T.TextDim,
        TextSize = 12,
    }, btn)
    local current = UI.Values[def.Key]
    if current == nil then current = def.Default or options[1] end
    local function render(v) btnLabel.Text = tostring(v == nil and "-" or v) end
    render(current)

    local popup
    local function closePopup()
        if popup then pcall(function() popup:Destroy() end) popup = nil end
        dropdownPopups[def.Key] = nil
    end
    local function openPopup()
        closePopup()
        local abs = btn.AbsolutePosition
        local size = btn.AbsoluteSize
        local height = math.min(190, math.max(30, #options * 28 + 8))
        popup = corner(create("Frame", {
            Name = "DropdownPopup",
            Size = UDim2.fromOffset(size.X, height),
            Position = UDim2.fromOffset(abs.X - rootGui.AbsolutePosition.X,
                abs.Y - rootGui.AbsolutePosition.Y + size.Y + 4),
            BackgroundColor3 = T.Panel,
            ZIndex = 60,
            ClipsDescendants = true,
        }, rootGui), R_CTRL)
        strokeOf(popup, T.Accent, 1, 0.25)
        dropdownPopups[def.Key] = closePopup
        local scroll = create("ScrollingFrame", {
            Size = UDim2.new(1, 0, 1, 0),
            BackgroundTransparency = 1,
            BorderSizePixel = 0,
            ScrollBarThickness = 3,
            ScrollBarImageColor3 = T.AccentDim,
            CanvasSize = UDim2.fromOffset(0, #options * 28 + 8),
            ZIndex = 61,
        }, popup)
        create("UIListLayout", {Padding = UDim.new(0, 2), SortOrder = Enum.SortOrder.LayoutOrder}, scroll)
        pad(scroll, 4)
        for i, opt in ipairs(options) do
            local optBtn = corner(create("TextButton", {
                LayoutOrder = i,
                Size = UDim2.new(1, -8, 0, 26),
                BackgroundColor3 = (opt == current) and T.AccentDim or T.PanelLight,
                Font = Enum.Font.Gotham,
                Text = tostring(opt),
                TextColor3 = T.Text,
                TextSize = 13,
                AutoButtonColor = false,
                ZIndex = 62,
            }, scroll), R_CTRL)
            optBtn.MouseEnter:Connect(function()
                TweenService:Create(optBtn, TweenInfo.new(0.1), {BackgroundColor3 = T.PanelHover}):Play()
            end)
            optBtn.MouseLeave:Connect(function()
                TweenService:Create(optBtn, TweenInfo.new(0.12), {
                    BackgroundColor3 = (opt == current) and T.AccentDim or T.PanelLight,
                }):Play()
            end)
            optBtn.MouseButton1Click:Connect(function()
                current = opt
                render(opt)
                applyValue(def.Key, opt)
                closePopup()
            end)
        end
    end
    btn.MouseButton1Click:Connect(function()
        if popup then closePopup() else openPopup() end
    end)
    UserInputService.InputBegan:Connect(function(input)
        if not popup or not popup.Parent or not btn.Parent then return end
        if input.UserInputType ~= Enum.UserInputType.MouseButton1
            and input.UserInputType ~= Enum.UserInputType.Touch then return end
        local p = input.Position
        local pa, ps = popup.AbsolutePosition, popup.AbsoluteSize
        local ba, bs = btn.AbsolutePosition, btn.AbsoluteSize
        local inPopup = p.X >= pa.X and p.X <= pa.X + ps.X and p.Y >= pa.Y and p.Y <= pa.Y + ps.Y
        local inBtn = p.X >= ba.X and p.X <= ba.X + bs.X and p.Y >= ba.Y and p.Y <= ba.Y + bs.Y
        if not inPopup and not inBtn then closePopup() end
    end)
    UI._refs[def.Key] = {Render = function(v) current = v; render(v) end}
    return row
end

local function buildKeybind(page, def, order)
    local row = corner(create("Frame", {
        Name = "Ctrl_" .. tostring(def.Key),
        LayoutOrder = order,
        Size = UDim2.new(1, 0, 0, 42),
        BackgroundColor3 = T.Panel,
    }, page), R_CTRL)
    strokeOf(row, T.Stroke, 1, 0.55)
    create("TextLabel", {
        Size = UDim2.new(1, -130, 1, 0),
        Position = UDim2.fromOffset(14, 0),
        BackgroundTransparency = 1,
        Font = Enum.Font.Gotham,
        Text = def.Label or def.Key,
        TextColor3 = T.Text,
        TextSize = 14,
        TextXAlignment = Enum.TextXAlignment.Left,
    }, row)
    local btn = corner(create("TextButton", {
        Size = UDim2.new(0, 110, 0, 26),
        Position = UDim2.new(1, -122, 0.5, -13),
        BackgroundColor3 = T.PanelLight,
        Text = "",
        AutoButtonColor = false,
    }, row), R_CTRL)
    strokeOf(btn, T.Stroke, 1, 0.4)
    local btnLabel = create("TextLabel", {
        Size = UDim2.new(1, -12, 1, 0),
        Position = UDim2.fromOffset(6, 0),
        BackgroundTransparency = 1,
        Font = Enum.Font.GothamBold,
        Text = "None",
        TextColor3 = T.Text,
        TextSize = 12,
        TextXAlignment = Enum.TextXAlignment.Center,
    }, btn)
    local current = UI.Values[def.Key] or def.Default or "None"
    local listening = false
    local capture
    local function render(v)
        btnLabel.Text = listening and "press key..." or tostring(v or "None")
        btnLabel.TextColor3 = listening and T.Accent or T.Text
    end
    render(current)
    btn.MouseButton1Click:Connect(function()
        if listening then return end
        listening = true
        render(current)
        capture = UserInputService.InputBegan:Connect(function(input)
            if input.UserInputType ~= Enum.UserInputType.Keyboard then return end
            if capture then capture:Disconnect() capture = nil end
            listening = false
            if input.KeyCode == Enum.KeyCode.Escape then
                render(current)
                return
            end
            current = input.KeyCode.Name
            render(current)
            applyValue(def.Key, current)
        end)
    end)
    UI._refs[def.Key] = {Render = function(v) current = v; render(v) end}
    return row
end

-- =============================================================================
-- Status page
-- =============================================================================
local statusLabel, statusCard, statCells, gearLine, bagFill, bagFillText, planterCells
local renderHoneyGraph, logAppend
local honeyHistory = {}
do
    local page = UI._pages.Status
    local order = 0
    local function nextOrder() order += 1 return order end

    statusCard = corner(create("Frame", {
        Name = "StatusCard",
        LayoutOrder = nextOrder(),
        Size = UDim2.new(1, 0, 0, 46),
        BackgroundColor3 = T.Panel,
    }, page), R_CARD)
    strokeOf(statusCard, T.AccentDim, 1, 0.6)
    vGradient(statusCard, 0, 0.22)
    statusLabel = create("TextLabel", {
        Size = UDim2.new(1, -18, 1, 0),
        Position = UDim2.fromOffset(9, 0),
        BackgroundTransparency = 1,
        Font = Enum.Font.GothamBold,
        Text = "booting...",
        TextColor3 = T.Text,
        TextSize = 15,
        TextXAlignment = Enum.TextXAlignment.Left,
        TextTruncate = Enum.TextTruncate.AtEnd,
    }, statusCard)

    statCells = {}
    local statKeys = {
        {"HoneyPerHour", "HONEY / H"},
        {"Uptime", "UPTIME"},
        {"Bees", "BEES"},
        {"Tokens", "TOKENS"},
        {"Honey", "HONEY"},
        {"Capacity", "BAG SIZE"},
        {"SproutsFarmed", "SPROUTS"},
        {"PlanterHarvests", "HARVESTS"},
    }
    for index, entry in ipairs(statKeys) do
        local rowIndex = math.ceil(index / 2)
        local rowFrame = statCells["Row" .. rowIndex]
        if not rowFrame then
            rowFrame = create("Frame", {
                Name = "Row" .. rowIndex,
                LayoutOrder = nextOrder(),
                Size = UDim2.new(1, 0, 0, 42),
                BackgroundTransparency = 1,
            }, page)
            create("UIListLayout", {
                FillDirection = Enum.FillDirection.Horizontal,
                Padding = UDim.new(0, 6),
            }, rowFrame)
            statCells["Row" .. rowIndex] = rowFrame
        end
        local cell = corner(create("Frame", {
            Name = "Cell_" .. entry[1],
            Size = UDim2.new(0.5, -3, 1, 0),
            BackgroundColor3 = T.Panel,
        }, rowFrame), R_CTRL)
        strokeOf(cell, T.Stroke, 1, 0.6)
        create("TextLabel", {
            Size = UDim2.new(1, -14, 0, 13),
            Position = UDim2.fromOffset(8, 4),
            BackgroundTransparency = 1,
            Font = Enum.Font.Gotham,
            Text = entry[2],
            TextColor3 = T.TextDim,
            TextSize = 10,
            TextXAlignment = Enum.TextXAlignment.Left,
        }, cell)
        local valueLabel = create("TextLabel", {
            Size = UDim2.new(1, -14, 0, 19),
            Position = UDim2.fromOffset(8, 17),
            BackgroundTransparency = 1,
            Font = Enum.Font.GothamBold,
            Text = "-",
            TextColor3 = T.Text,
            TextSize = 15,
            TextXAlignment = Enum.TextXAlignment.Left,
        }, cell)
        statCells[entry[1]] = valueLabel
    end

    gearLine = create("TextLabel", {
        LayoutOrder = nextOrder(),
        Size = UDim2.new(1, 0, 0, 20),
        BackgroundTransparency = 1,
        Font = Enum.Font.GothamMedium,
        Text = "next gear: -",
        TextColor3 = T.AccentSoft,
        TextSize = 13,
        TextXAlignment = Enum.TextXAlignment.Left,
    }, page)

    local bagFrame = corner(create("Frame", {
        Name = "Bag",
        LayoutOrder = nextOrder(),
        Size = UDim2.new(1, 0, 0, 26),
        BackgroundColor3 = T.Panel,
    }, page), R_CTRL)
    strokeOf(bagFrame, T.Stroke, 1, 0.6)
    local bagTrack = corner(create("Frame", {
        Size = UDim2.new(1, -8, 0, 12),
        Position = UDim2.new(0, 4, 0.5, -6),
        BackgroundColor3 = T.PanelLight,
        ZIndex = 1,
    }, bagFrame), R_PILL)
    bagFill = corner(create("Frame", {
        Size = UDim2.new(0, 0, 1, 0),
        BackgroundColor3 = T.Good,
        ZIndex = 2,
    }, bagTrack), R_PILL)
    vGradient(bagFill, 0, 0.35)
    bagFillText = create("TextLabel", {
        Size = UDim2.new(1, 0, 1, 0),
        BackgroundTransparency = 1,
        Font = Enum.Font.GothamMedium,
        Text = "bag -",
        TextColor3 = T.Text,
        TextSize = 12,
        ZIndex = 3,
    }, bagFrame)

    local planterFrame = corner(create("Frame", {
        Name = "Planters",
        LayoutOrder = nextOrder(),
        Size = UDim2.new(1, 0, 0, 80),
        BackgroundColor3 = T.Panel,
    }, page), R_CARD)
    strokeOf(planterFrame, T.Stroke, 1, 0.6)
    create("TextLabel", {
        Size = UDim2.new(1, 0, 0, 16),
        Position = UDim2.fromOffset(9, 3),
        BackgroundTransparency = 1,
        Font = Enum.Font.GothamBold,
        Text = "PLANTERS",
        TextColor3 = T.TextDim,
        TextSize = 10,
        TextXAlignment = Enum.TextXAlignment.Left,
    }, planterFrame)
    do
        local slots = create("Frame", {
            Size = UDim2.new(1, -14, 0, 50),
            Position = UDim2.fromOffset(7, 22),
            BackgroundTransparency = 1,
        }, planterFrame)
        create("UIListLayout", {
            FillDirection = Enum.FillDirection.Horizontal,
            Padding = UDim.new(0, 6),
        }, slots)
        planterCells = {}
        for slot = 1, 3 do
            local cell = corner(create("Frame", {
                Size = UDim2.new(0.333, -4, 1, 0),
                BackgroundColor3 = T.PanelLight,
            }, slots), R_CTRL)
            -- Icon THẬT của planter lấy từ EggTypes của game (rbxassetid trực
            -- tiếp - client đã có texture, không download gì cả).
            local iconImage = create("ImageLabel", {
                Name = "Icon",
                Size = UDim2.fromOffset(22, 22),
                Position = UDim2.fromOffset(4, 3),
                BackgroundTransparency = 1,
                Image = "",
                ScaleType = Enum.ScaleType.Fit,
            }, cell)
            local nameLabel = create("TextLabel", {
                Size = UDim2.new(1, -32, 0, 14),
                Position = UDim2.fromOffset(28, 4),
                BackgroundTransparency = 1,
                Font = Enum.Font.GothamMedium,
                Text = "-",
                TextColor3 = T.Text,
                TextSize = 11,
                TextTruncate = Enum.TextTruncate.AtEnd,
                TextXAlignment = Enum.TextXAlignment.Left,
            }, cell)
            local fieldLabel = create("TextLabel", {
                Size = UDim2.new(1, -32, 0, 12),
                Position = UDim2.fromOffset(28, 18),
                BackgroundTransparency = 1,
                Font = Enum.Font.Gotham,
                Text = "",
                TextColor3 = T.TextDim,
                TextSize = 10,
                TextTruncate = Enum.TextTruncate.AtEnd,
                TextXAlignment = Enum.TextXAlignment.Left,
            }, cell)
            local fillTrack = corner(create("Frame", {
                Size = UDim2.new(1, -12, 0, 7),
                Position = UDim2.new(0, 6, 1, -13),
                BackgroundColor3 = T.Background,
            }, cell), R_PILL)
            local fillBar = corner(create("Frame", {
                Size = UDim2.new(0, 0, 1, 0),
                BackgroundColor3 = T.Accent,
            }, fillTrack), R_PILL)
            planterCells[slot] = {Name = nameLabel, Field = fieldLabel, Fill = fillBar, Icon = iconImage}
        end
    end

    -- SPARKLINE honey/h: 40 cột Frame, mẫu mới nhất bên phải + tô accent.
    -- Dữ liệu lấy từ SetStats.HoneyPerHour (main đã đẩy sẵn mỗi nhịp).
    local GRAPH_N = 40
    local graphFrame = corner(create("Frame", {
        Name = "HoneyGraph",
        LayoutOrder = nextOrder(),
        Size = UDim2.new(1, 0, 0, 78),
        BackgroundColor3 = T.Panel,
    }, page), R_CARD)
    strokeOf(graphFrame, T.Stroke, 1, 0.6)
    create("TextLabel", {
        Size = UDim2.new(1, -14, 0, 16),
        Position = UDim2.fromOffset(9, 3),
        BackgroundTransparency = 1,
        Font = Enum.Font.GothamBold,
        Text = "HONEY / H  ·  LAST 40",
        TextColor3 = T.TextDim,
        TextSize = 10,
        TextXAlignment = Enum.TextXAlignment.Left,
    }, graphFrame)
    local chart = create("Frame", {
        Size = UDim2.new(1, -16, 0, 46),
        Position = UDim2.fromOffset(8, 24),
        BackgroundTransparency = 1,
        ClipsDescendants = true,
    }, graphFrame)
    create("UIListLayout", {
        FillDirection = Enum.FillDirection.Horizontal,
        Padding = UDim.new(0, 1),
        SortOrder = Enum.SortOrder.LayoutOrder,
        VerticalAlignment = Enum.VerticalAlignment.Bottom,
        HorizontalAlignment = Enum.HorizontalAlignment.Left,
    }, chart)
    local graphBars = {}
    for i = 1, GRAPH_N do
        graphBars[i] = corner(create("Frame", {
            LayoutOrder = i,
            Size = UDim2.new(1 / GRAPH_N, -1, 0, 0),
            BackgroundColor3 = T.AccentDim,
            BackgroundTransparency = 0.6,
        }, chart), 2)
    end
    function renderHoneyGraph()
        local maxValue = 1
        for _, v in ipairs(honeyHistory) do
            if v > maxValue then maxValue = v end
        end
        local n = #honeyHistory
        for i = 1, GRAPH_N do
            local bar = graphBars[i]
            local idx = n - GRAPH_N + i
            local v = idx >= 1 and honeyHistory[idx] or nil
            if v then
                local ratio = math.clamp(v / maxValue, 0.05, 1)
                bar.Size = UDim2.new(1 / GRAPH_N, -1, ratio, 0)
                bar.BackgroundColor3 = (idx == n) and T.Accent or T.AccentDim
                bar.BackgroundTransparency = (idx == n) and 0 or 0.3
            else
                bar.Size = UDim2.new(1 / GRAPH_N, -1, 0, 0)
                bar.BackgroundTransparency = 0.6
            end
        end
    end

    -- LOG PANEL: dòng console gần nhất trong UI (UI.Log). Tự cuộn xuống đáy.
    local logFrame = corner(create("Frame", {
        Name = "Log",
        LayoutOrder = nextOrder(),
        Size = UDim2.new(1, 0, 0, 110),
        BackgroundColor3 = T.Panel,
    }, page), R_CARD)
    strokeOf(logFrame, T.Stroke, 1, 0.6)
    create("TextLabel", {
        Size = UDim2.new(1, -14, 0, 16),
        Position = UDim2.fromOffset(9, 3),
        BackgroundTransparency = 1,
        Font = Enum.Font.GothamBold,
        Text = "LOG",
        TextColor3 = T.TextDim,
        TextSize = 10,
        TextXAlignment = Enum.TextXAlignment.Left,
    }, logFrame)
    local logScroll = create("ScrollingFrame", {
        Size = UDim2.new(1, -12, 1, -22),
        Position = UDim2.fromOffset(6, 18),
        BackgroundTransparency = 1,
        BorderSizePixel = 0,
        ScrollBarThickness = 3,
        ScrollBarImageColor3 = T.AccentDim,
        CanvasSize = UDim2.new(0, 0, 0, 0),
        AutomaticCanvasSize = Enum.AutomaticSize.Y,
        ScrollingDirection = Enum.ScrollingDirection.Y,
    }, logFrame)
    create("UIListLayout", {Padding = UDim.new(0, 1), SortOrder = Enum.SortOrder.LayoutOrder}, logScroll)
    local logLines, logOrder = {}, 0
    function logAppend(message, kind)
        local color = T.Text
        if kind == "good" then color = T.Good
        elseif kind == "warn" then color = T.Bad
        elseif kind == "dim" then color = T.TextDim end
        logOrder = logOrder + 1
        local line = create("TextLabel", {
            LayoutOrder = logOrder,
            Size = UDim2.new(1, -4, 0, 14),
            BackgroundTransparency = 1,
            Font = Enum.Font.Code,
            Text = os.date("%H:%M:%S") .. "  " .. tostring(message),
            TextColor3 = color,
            TextSize = 11,
            TextXAlignment = Enum.TextXAlignment.Left,
            TextTruncate = Enum.TextTruncate.AtEnd,
        }, logScroll)
        table.insert(logLines, line)
        if #logLines > 40 then
            local old = table.remove(logLines, 1)
            pcall(function() old:Destroy() end)
        end
        task.defer(function()
            pcall(function()
                logScroll.CanvasPosition = Vector2.new(0,
                    math.max(0, logScroll.AbsoluteCanvasSize.Y - logScroll.AbsoluteSize.Y))
            end)
        end)
    end

    -- Footer version line.
    create("TextLabel", {
        LayoutOrder = nextOrder(),
        Size = UDim2.new(1, 0, 0, 14),
        BackgroundTransparency = 1,
        Font = Enum.Font.Gotham,
        Text = "BSS Kaitun • ui v2",
        TextColor3 = T.TextDim,
        TextSize = 10,
        TextXAlignment = Enum.TextXAlignment.Right,
        TextTransparency = 0.35,
    }, page)
end

-- =============================================================================
-- =============================================================================
-- Hive page (tab 🍯): tổng quan tổ ong - cấp độ trung bình, gifted, màu.
-- Main đẩy dữ liệu qua UI.SetHive{...} và UI.SetHiveGrid{{Type=,Gifted=,Level=,X=,Y=}}.
-- =============================================================================
-- Phân loại màu ô ong (file-level để SetHiveGrid dùng được - local trong
-- do-block dưới kia sẽ không thấy).
local HIVE_EVENT_MARKS = {
    bear = true, cobalt = true, crimson = true, digital = true,
    festive = true, gummy = true, photon = true, puppy = true,
    tabby = true, vicious = true, windy = true,
}
-- =============================================================================
-- RARITY -> MÀU Ô (giống ảnh mẫu hive của game):
--   Common trắng, Rare xanh lá, Epic xanh dương, Legendary đỏ,
--   Mythic tím, Event cyan. Gifted = viền VÀNG + tint kim nhẹ.
-- =============================================================================
local GOLD = Color3.fromRGB(255, 210, 63)
local RARITY_COLORS = {
    Common = Color3.fromRGB(232, 230, 223),
    Rare = Color3.fromRGB(155, 214, 90),
    Epic = Color3.fromRGB(91, 155, 239),
    Legendary = Color3.fromRGB(239, 106, 90),
    Mythic = Color3.fromRGB(185, 166, 236),
    Event = Color3.fromRGB(111, 227, 214),
}
local BEE_RARITY = {
    basic = "Common",
    bomber = "Rare", brave = "Rare", bumble = "Rare", cool = "Rare", hasty = "Rare",
    looker = "Rare", rad = "Rare", rascal = "Rare", stubborn = "Rare",
    baby = "Epic", carpenter = "Epic", commander = "Epic", demon = "Epic",
    exhausted = "Epic", fire = "Epic", frosty = "Epic", honey = "Epic",
    rage = "Epic", riley = "Epic", shy = "Epic",
    bucko = "Legendary", diamond = "Legendary", lion = "Legendary", music = "Legendary",
    ninja = "Legendary", shimmer = "Legendary", shocked = "Legendary",
    buoyant = "Mythic", fuzzy = "Mythic", precise = "Mythic", spicy = "Mythic",
    tadpole = "Mythic", vector = "Mythic",
    bear = "Event", cobalt = "Event", crimson = "Event", digital = "Event",
    festive = "Event", gummy = "Event", photon = "Event", puppy = "Event",
    tabby = "Event", vicious = "Event", windy = "Event",
}
local function rarityOf(beeType)
    local n = normalizeImageName(beeType)
    local bare = n:gsub("bee$", "")
    return BEE_RARITY[bare] or BEE_RARITY[n]
        or (HIVE_EVENT_MARKS[n] or HIVE_EVENT_MARKS[bare]) and "Event" or "Common"
end

-- =============================================================================
-- HEXAGON bằng Frame: flat-top = kim cương trái (45°) + chữ nhật giữa + kim
-- cương phải. Các ô khớp cạnh nhau khi COL_PITCH = HEX_W - HEX_H/2 (tổ ong
-- liền mạch, không hở/không chồng). Cột chẵn/lẻ lệch nhau nửa ô theo chiều dọc.
-- =============================================================================
local HEX_W, HEX_H = 88, 62
local COL_PITCH = HEX_W - HEX_H / 2          -- 57: cạnh phải ô trước = cạnh trái ô sau
local ROW_PITCH = HEX_H
local COL_OFFSET = HEX_H / 2                 -- cột chẵn (1,3,5) đẩy xuống nửa ô
local GRID_COLS, GRID_ROWS = 5, 10
local GRID_W = (GRID_COLS - 1) * COL_PITCH + HEX_W
local GRID_H = (GRID_ROWS - 1) * ROW_PITCH + HEX_H + COL_OFFSET

local function makeHex(parent, zIndex)
    local holder = create("Frame", {
        BackgroundTransparency = 1, BorderSizePixel = 0,
        ClipsDescendants = true, ZIndex = zIndex,
        Size = UDim2.fromOffset(1, 1),
    }, parent)
    local left = create("Frame", {
        BorderSizePixel = 0, AnchorPoint = Vector2.new(0.5, 0.5),
        Rotation = 45, ZIndex = zIndex,
    }, holder)
    local right = create("Frame", {
        BorderSizePixel = 0, AnchorPoint = Vector2.new(0.5, 0.5),
        Rotation = 45, ZIndex = zIndex,
    }, holder)
    local mid = create("Frame", {BorderSizePixel = 0, ZIndex = zIndex}, holder)
    return {Frame = holder, Left = left, Right = right, Mid = mid}
end

local function layoutHex(hex, w, h, x, y, color)
    hex.Frame.Position = UDim2.fromOffset(x, y)
    hex.Frame.Size = UDim2.fromOffset(w, h)
    local side = h / math.sqrt(2)
    hex.Left.Size = UDim2.fromOffset(side, side)
    hex.Left.Position = UDim2.fromOffset(h / 2, h / 2)
    hex.Left.BackgroundColor3 = color
    hex.Right.Size = UDim2.fromOffset(side, side)
    hex.Right.Position = UDim2.fromOffset(w - h / 2, h / 2)
    hex.Right.BackgroundColor3 = color
    hex.Mid.Position = UDim2.fromOffset(h / 2, 0)
    hex.Mid.Size = UDim2.fromOffset(math.max(0, w - h), h)
    hex.Mid.BackgroundColor3 = color
end

-- =============================================================================
-- MERGE BEE: mặt ong ghép KÍN ô hex (clip theo silhouette lục giác như tổ trong
-- game). Hex = kim cương trái (45°) + chữ nhật giữa + kim cương phải (45°). Mỗi
-- mảnh là Frame ClipsDescendants xoay theo hex, chứa CÙNG một ảnh ong xoay NGƯỢC
-- lại (-45°) để ảnh luôn thẳng đứng và căn giữa ô hex. Ba mảnh ghép lại = ảnh ong
-- bị cắt đúng hình lục giác. ScaleType.Fit nên không méo; phần mũi hex ngoài ảnh
-- hở ra nền màu rarity bên dưới. Không cần biết kích thước pixel ảnh nguồn.
-- =============================================================================
local function makeHexFace(parent, zIndex)
    local w, h = HEX_W, HEX_H
    local side = h / math.sqrt(2)
    local s2 = math.sqrt(2)
    local C = Vector2.new(0.5, 0.5)
    local O = Vector2.new(0, 0)
    local images = {}
    local function piece(fw, fh, fx, fy, frot, fanchor, ix, iy, irot, ianchor)
        local clip = create("Frame", {
            BackgroundTransparency = 1, BorderSizePixel = 0,
            ClipsDescendants = true, ZIndex = zIndex,
            AnchorPoint = fanchor, Rotation = frot,
            Size = UDim2.fromOffset(fw, fh),
            Position = UDim2.fromOffset(fx, fy),
        }, parent)
        local img = create("ImageLabel", {
            BackgroundTransparency = 1, ZIndex = zIndex,
            AnchorPoint = ianchor, Rotation = irot,
            Size = UDim2.fromOffset(w, h),
            Position = UDim2.fromOffset(ix, iy),
            Image = "", ScaleType = Enum.ScaleType.Fit,
        }, clip)
        images[#images + 1] = img
    end
    -- Giữa: clip chữ nhật (không xoay), ảnh phủ kín ô hex, căn trái về (0,0).
    piece(w - h, h, h / 2, 0, 0, O, -h / 2, 0, 0, O)
    -- Trái: kim cương 45°, ảnh -45° căn giữa ô (toạ độ suy từ hình học hex).
    piece(side, side, h / 2, h / 2, 45, C, w / (2 * s2), (2 * h - w) / (2 * s2), -45, C)
    -- Phải: đối xứng trái.
    piece(side, side, w - h / 2, h / 2, 45, C, (2 * h - w) / (2 * s2), w / (2 * s2), -45, C)
    return {Images = images}
end

local function setBeeFace(face, image)
    if type(face) ~= "table" or type(face.Images) ~= "table" then return end
    local img = image or ""
    for _, label in ipairs(face.Images) do
        label.Image = img
    end
end

-- MẶT ONG THẬT: nguồn chuẩn = BeeTypes.Thumbnails/<Tên> ( GiftedThumbnails
-- cho ong gifted - đúng bộ asset UI hive của game tự dùng). Fallback:
-- TopDecals rồi GiftedBeeModels.FaceTexture. Cache theo loại + gifted.
local beeFaceCache = {}
local function beeFaceTexture(beeType, gifted)
    local key = tostring(beeType or "") .. (gifted and "|g" or "")
    if beeFaceCache[key] ~= nil then return beeFaceCache[key] end
    local texture
    local firstName = tostring(beeType or ""):match("^(%S+)")
    if firstName and firstName ~= "" then
        local beeTypes = ReplicatedStorage:FindFirstChild("BeeTypes")
        if beeTypes then
            local folder = beeTypes:FindFirstChild(gifted and "GiftedThumbnails" or "Thumbnails")
            texture = textureOf(folder and folder:FindFirstChild(firstName))
            if not texture and folder then
                -- Khớp CHUẨN HÓA (tránh lệch "Basic Bee" / "BasicBee"):
                -- so tên loại (bỏ đuôi "bee") với tên child đã chuẩn hóa.
                local wanted = normalizeImageName(beeType)
                local wantedBare = wanted:gsub("bee$", "")
                for _, child in ipairs(folder:GetChildren()) do
                    local n = normalizeImageName(child.Name)
                    if n == wanted or n == wantedBare then
                        texture = textureOf(child)
                        break
                    end
                end
            end
            if not texture then
                local decals = beeTypes:FindFirstChild("TopDecals")
                texture = textureOf(decals and decals:FindFirstChild(firstName))
            end
        end
        if not texture then
            local models = ReplicatedStorage:FindFirstChild("GiftedBeeModels")
            texture = textureOf(models and models:FindFirstChild(firstName))
        end
    end
    beeFaceCache[key] = texture or false
    if not texture then
        print("[BSS UI] bee icon not found for: " .. tostring(beeType) .. " (gifted=" .. tostring(gifted and true or false) .. ")")
    end
    return texture
end
local hiveCells
do
    local page = UI._pages.Hive
    if page then
        create("TextLabel", {
            LayoutOrder = 1,
            Size = UDim2.new(1, 0, 0, 20),
            BackgroundTransparency = 1,
            Font = Enum.Font.GothamMedium,
            Text = "HIVE OVERVIEW",
            TextColor3 = T.AccentDim,
            TextSize = 12,
            TextXAlignment = Enum.TextXAlignment.Left,
        }, page)
        hiveCells = {}
        local hiveKeys = {
            {"Bees", "BEES"},
            {"Gifted", "GIFTED"},
            {"AverageLevel", "AVG LEVEL"},
            {"Blue", "BLUE"},
            {"Red", "RED"},
            {"Event", "EVENT"},
        }
        for index, entry in ipairs(hiveKeys) do
            local rowIndex = math.ceil(index / 2)
            local rowFrame = hiveCells["Row" .. rowIndex]
            if not rowFrame then
                rowFrame = create("Frame", {
                    Name = "Row" .. rowIndex,
                    LayoutOrder = 10 + rowIndex,
                    Size = UDim2.new(1, 0, 0, 46),
                    BackgroundTransparency = 1,
                }, page)
                create("UIListLayout", {
                    FillDirection = Enum.FillDirection.Horizontal,
                    Padding = UDim.new(0, 6),
                }, rowFrame)
                hiveCells["Row" .. rowIndex] = rowFrame
            end
            local cell = corner(create("Frame", {
                Name = "Cell_" .. entry[1],
                Size = UDim2.new(0.5, -3, 1, 0),
                BackgroundColor3 = T.Panel,
            }, rowFrame), R_CTRL)
            strokeOf(cell, T.Stroke, 1, 0.6)
            create("TextLabel", {
                Size = UDim2.new(1, -14, 0, 14),
                Position = UDim2.fromOffset(8, 6),
                BackgroundTransparency = 1,
                Font = Enum.Font.Gotham,
                Text = entry[2],
                TextColor3 = T.TextDim,
                TextSize = 10,
                TextXAlignment = Enum.TextXAlignment.Left,
            }, cell)
            local valueLabel = create("TextLabel", {
                Size = UDim2.new(1, -14, 0, 20),
                Position = UDim2.fromOffset(8, 21),
                BackgroundTransparency = 1,
                Font = Enum.Font.GothamBold,
                Text = "-",
                TextColor3 = T.Text,
                TextSize = 16,
                TextXAlignment = Enum.TextXAlignment.Left,
            }, cell)
            hiveCells[entry[1]] = valueLabel
        end
        -- SHOW HIVE toggle: comb ẩn mặc định, bấm mới hiện tổ ong (bấm lại ẩn).
        local hiveShown = false
        local toggleRow = corner(create("Frame", {
            Name = "ShowHiveToggle",
            LayoutOrder = 15,
            Size = UDim2.new(1, 0, 0, 42),
            BackgroundColor3 = T.Panel,
        }, page), R_CTRL)
        strokeOf(toggleRow, T.Stroke, 1, 0.55)
        create("TextLabel", {
            Size = UDim2.new(1, -76, 1, 0),
            Position = UDim2.fromOffset(14, 0),
            BackgroundTransparency = 1,
            Font = Enum.Font.GothamMedium,
            Text = "🍯  Show Hive",
            TextColor3 = T.Text,
            TextSize = 14,
            TextXAlignment = Enum.TextXAlignment.Left,
        }, toggleRow)
        local hiveTrack = corner(create("TextButton", {
            Name = "Track",
            Size = UDim2.fromOffset(48, 26),
            Position = UDim2.new(1, -60, 0.5, -13),
            BackgroundColor3 = T.PanelLight,
            Text = "",
            AutoButtonColor = false,
        }, toggleRow), R_PILL)
        strokeOf(hiveTrack, T.Stroke, 1, 0.4)
        local hiveKnob = corner(create("Frame", {
            Name = "Knob",
            Size = UDim2.fromOffset(20, 20),
            Position = UDim2.fromOffset(3, 3),
            BackgroundColor3 = T.TextDim,
        }, hiveTrack), R_PILL)
        -- SHOW HIVE: tổ ong lục giác 50 slot giống ảnh mẫu - flat-top, cột
        -- chẵn/lẻ lệch nửa ô, màu theo rarity, GIFTED viền vàng + ✦, mặt ong
        -- thật ở giữa, level góc dưới-trái có viền đen. Page tự scroll.
        local gridFrame = corner(create("Frame", {
            Name = "HiveGrid",
            LayoutOrder = 20,
            Size = UDim2.new(1, 0, 0, 21 + GRID_H + 12),
            BackgroundColor3 = T.Panel,
            Visible = false,
        }, page), R_CARD)
        strokeOf(gridFrame, T.Stroke, 1, 0.6)
        vGradient(gridFrame, 0, 0.12)
        local hivePattern = resolveHivePattern()
        if hivePattern then
            create("ImageLabel", {
                Name = "Pattern",
                Size = UDim2.new(1, 0, 1, 0),
                BackgroundTransparency = 1,
                Image = hivePattern,
                ImageColor3 = T.Accent,
                ImageTransparency = 0.9,
                ScaleType = Enum.ScaleType.Tile,
                TileSize = UDim2.fromOffset(58, 58),
                ZIndex = 0,
            }, gridFrame)
        end
        local gridCountLabel = create("TextLabel", {
            Size = UDim2.new(1, -14, 0, 16),
            Position = UDim2.fromOffset(8, 3),
            BackgroundTransparency = 1,
            Font = Enum.Font.GothamBold,
            Text = "HONEYCOMB  -/50",
            TextColor3 = T.TextDim,
            TextSize = 10,
            TextXAlignment = Enum.TextXAlignment.Left,
        }, gridFrame)
        hiveCells.GridCount = gridCountLabel
        local gridHolder = create("Frame", {
            Name = "Comb",
            Size = UDim2.fromOffset(GRID_W, GRID_H),
            Position = UDim2.new(0.5, -GRID_W / 2, 0, 21),
            BackgroundTransparency = 1,
        }, gridFrame)
        hiveCells.GridSlot = {}
        for slot = 1, 50 do
            local col = (slot - 1) % GRID_COLS        -- X 1..5
            local row = math.floor((slot - 1) / GRID_COLS) -- Y 1..10
            local cx = col * COL_PITCH
            local cy = row * ROW_PITCH + (col % 2 == 0 and COL_OFFSET or 0)
            local cell = create("Frame", {
                Name = "Slot" .. slot,
                BackgroundTransparency = 1,
                Position = UDim2.fromOffset(cx, cy),
                Size = UDim2.fromOffset(HEX_W, HEX_H),
                Visible = false,
            }, gridHolder)
            -- Viền (hex ngoài) + ruột (hex trong nhỏ hơn) = viền theo silhouette.
            local border = makeHex(cell, 1)
            local fill = makeHex(cell, 2)
            layoutHex(border, HEX_W, HEX_H, 0, 0, T.Background)
            layoutHex(fill, HEX_W - 4, HEX_H - 4, 2, 2, T.PanelLight)
            local face = makeHexFace(cell, 3)
            local levelText = create("TextLabel", {
                Name = "Level",
                Size = UDim2.fromOffset(36, 16),
                Position = UDim2.fromOffset(8, HEX_H - 20),
                BackgroundTransparency = 1,
                Font = Enum.Font.GothamBold,
                Text = "",
                TextColor3 = Color3.new(1, 1, 1),
                TextSize = 14,
                TextXAlignment = Enum.TextXAlignment.Left,
                TextStrokeTransparency = 0,
                TextStrokeColor3 = Color3.new(0, 0, 0),
                ZIndex = 4,
            }, cell)
            local star = create("TextLabel", {
                Name = "Star",
                Size = UDim2.fromOffset(16, 16),
                Position = UDim2.fromOffset(HEX_W - 22, 5),
                BackgroundTransparency = 1,
                Font = Enum.Font.GothamBold,
                Text = "✦",
                TextColor3 = GOLD,
                TextSize = 13,
                TextStrokeTransparency = 0.4,
                TextStrokeColor3 = Color3.new(0, 0, 0),
                Visible = false,
                ZIndex = 4,
            }, cell)
            hiveCells.GridSlot[slot] = {
                Frame = cell, Border = border, Fill = fill,
                Level = levelText, Face = face, Star = star,
            }
        end
        -- Nối dây Show Hive: bật/tắt comb, nảy knob, đổi màu track theo trạng thái.
        hiveCells.GridFrame = gridFrame
        local function renderHiveToggle()
            hiveTrack.BackgroundColor3 = hiveShown and T.Accent or T.PanelLight
            hiveKnob.BackgroundColor3 = hiveShown and T.Background or T.TextDim
            TweenService:Create(hiveKnob, TweenInfo.new(0.16, Enum.EasingStyle.Quad), {
                Position = hiveShown and UDim2.fromOffset(25, 3) or UDim2.fromOffset(3, 3),
            }):Play()
        end
        hiveTrack.MouseButton1Click:Connect(function()
            hiveShown = not hiveShown
            gridFrame.Visible = hiveShown
            renderHiveToggle()
        end)
        renderHiveToggle()
    end
end

-- Toasts (góc phải trên, xếp chồng, tự biến mất)
-- =============================================================================
local toastHolder = create("Frame", {
    Name = "Toasts",
    Size = UDim2.fromOffset(300, 400),
    Position = UDim2.new(1, -320, 0, 8),
    BackgroundTransparency = 1,
}, rootGui)
create("UIListLayout", {
    Padding = UDim.new(0, 6),
    SortOrder = Enum.SortOrder.LayoutOrder,
    HorizontalAlignment = Enum.HorizontalAlignment.Right,
}, toastHolder)

function UI.Notify(title, message, seconds, kind)
    local palette = {
        info = {Bar = T.Accent, Icon = "ℹ️"},
        good = {Bar = T.Good, Icon = "✅"},
        warn = {Bar = T.Bad, Icon = "⚠️"},
    }
    local skin = palette[kind] or palette.info
    local card = corner(create("Frame", {
        Name = "Toast",
        Size = UDim2.new(1, 0, 0, 54),
        BackgroundColor3 = T.Panel,
        Position = UDim2.new(1, 60, 0, 0),
    }, toastHolder), R_CARD)
    strokeOf(card, skin.Bar, 1, 0.2)
    create("Frame", {
        Size = UDim2.new(0, 4, 1, -10),
        Position = UDim2.fromOffset(4, 5),
        BackgroundColor3 = skin.Bar,
        BorderSizePixel = 0,
    }, card)
    create("TextLabel", {
        Size = UDim2.new(1, -44, 0, 18),
        Position = UDim2.fromOffset(16, 6),
        BackgroundTransparency = 1,
        Font = Enum.Font.GothamBold,
        Text = tostring(title or ""),
        TextColor3 = T.Text,
        TextSize = 13,
        TextXAlignment = Enum.TextXAlignment.Left,
        TextTruncate = Enum.TextTruncate.AtEnd,
    }, card)
    create("TextLabel", {
        Size = UDim2.new(1, -44, 0, 26),
        Position = UDim2.fromOffset(16, 24),
        BackgroundTransparency = 1,
        Font = Enum.Font.Gotham,
        Text = tostring(message or ""),
        TextColor3 = T.TextDim,
        TextSize = 12,
        TextXAlignment = Enum.TextXAlignment.Left,
        TextTruncate = Enum.TextTruncate.AtEnd,
        TextWrapped = true,
    }, card)
    card.Position = UDim2.new(1, 60, 0, 0)
    TweenService:Create(card, TweenInfo.new(0.28, Enum.EasingStyle.Back, Enum.EasingDirection.Out), {
        Position = UDim2.new(0, 0, 0, 0),
    }):Play()
    if UI.Log then UI.Log(tostring(title or "") .. ": " .. tostring(message or ""), kind) end
    task.delay(math.max(1.5, tonumber(seconds) or 4), function()
        local out = TweenService:Create(card, TweenInfo.new(0.3, Enum.EasingStyle.Quad, Enum.EasingDirection.In), {
            Position = UDim2.new(1, 60, 0, 0), BackgroundTransparency = 1,
        })
        out:Play()
        out.Completed:Wait()
        pcall(function() card:Destroy() end)
    end)
end

-- =============================================================================
-- Floating toggle pill (mặc định góc dưới-phải): ẩn/hiện cửa sổ, kéo được.
-- =============================================================================
local togglePill = corner(create("TextButton", {
    Name = "TogglePill",
    AnchorPoint = Vector2.new(1, 1),
    Position = UDim2.new(1, -16, 1, -16),
    Size = UDim2.fromOffset(48, 48),
    BackgroundColor3 = T.Panel,
    Text = "🐝",
    Font = Enum.Font.GothamBold,
    TextSize = 22,
    AutoButtonColor = false,
}, rootGui), 14)
strokeOf(togglePill, T.Accent, 1.5, 0.25)
vGradient(togglePill, 0, 0.25)
hoverify(togglePill, "Panel", "PanelHover")
local pillMoved = false -- kéo pill rồi thả = KHÔNG toggle (chỉ click-thật mới)

do
    local pillDragging, pillDragStart, pillStart
    togglePill.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1
            or input.UserInputType == Enum.UserInputType.Touch then
            pillDragging = true
            pillMoved = false
            pillDragStart = input.Position
            pillStart = togglePill.Position
            -- PERF/leak: mỗi lần tap pill tạo 1 input.Changed connection; phải
            -- disconnect khi End, nếu không chúng tích lũy theo số lần chạm.
            local changedConn
            changedConn = input.Changed:Connect(function()
                if input.UserInputState == Enum.UserInputState.End then
                    if pillDragging then UI._saveSoon() end
                    pillDragging = false
                    if changedConn then changedConn:Disconnect() changedConn = nil end
                end
            end)
        end
    end)
    UserInputService.InputChanged:Connect(function(input)
        if pillDragging and (input.UserInputType == Enum.UserInputType.MouseMovement
            or input.UserInputType == Enum.UserInputType.Touch) then
            local delta = input.Position - pillDragStart
            if delta.Magnitude > 6 then pillMoved = true end
            -- Kéo theo Anchor(1,1): offset âm kể từ mép phải/dưới.
            local x = math.clamp(pillStart.X.Offset - delta.X, 8, rootGui.AbsoluteSize.X - 8)
            local y = math.clamp(pillStart.Y.Offset - delta.Y, 8, rootGui.AbsoluteSize.Y - 8)
            togglePill.Position = UDim2.new(1, -x, 1, -y)
        end
    end)
end

-- =============================================================================
-- Persistence (bss_kaitun_ui.json): vị trí + collapse + theme + Values
-- =============================================================================
local saveQueued = false
function UI._saveSoon()
    if saveQueued or type(writefileFn) ~= "function" then return end
    saveQueued = true
    task.delay(0.5, function()
        saveQueued = false
        local payload = {
            X = window.Position.X.Offset, Y = window.Position.Y.Offset,
            Collapsed = collapsed or nil, Theme = currentThemeName,
            PillX = -togglePill.Position.X.Offset, PillY = -togglePill.Position.Y.Offset,
            Values = UI.Values,
        }
        local ok, encoded = pcall(function() return HttpService:JSONEncode(payload) end)
        if ok and encoded then pcall(writefileFn, SAVE_NAME, encoded) end
    end)
end

local function loadSaved()
    if type(readfileFn) ~= "function" then return nil end
    local ok, content = pcall(readfileFn, SAVE_NAME)
    if not ok or type(content) ~= "string" or content == "" then return nil end
    local okDecode, data = pcall(function() return HttpService:JSONDecode(content) end)
    if okDecode and type(data) == "table" then return data end
    return nil
end

-- =============================================================================
-- Public API
-- =============================================================================
local function formatCount(number)
    number = tonumber(number) or 0
    local abs = math.abs(number)
    if abs >= 1e9 then return string.format("%.2fB", number / 1e9) end
    if abs >= 1e6 then return string.format("%.2fM", number / 1e6) end
    if abs >= 1e3 then return string.format("%.1fK", number / 1e3) end
    return tostring(math.floor(number + 0.5))
end

function UI.SetStatus(stateText, detailText)
    local combined = tostring(stateText or "")
        .. (detailText and detailText ~= "" and (" | " .. tostring(detailText)) or "")
    pcall(function() statusLabel.Text = combined end)
    -- Dot màu theo trạng thái: đang farm = xanh, meteor/warn = đỏ.
    local lower = string.lower(combined)
    local color = T.Good
    if string.find(lower, "meteor", 1, true) or string.find(lower, "avoid", 1, true) then
        color = T.Bad
    elseif string.find(lower, "convert", 1, true) or string.find(lower, "buy", 1, true) then
        color = T.Accent
    end
    pcall(function()
        TweenService:Create(statusDot, TweenInfo.new(0.3), {BackgroundColor3 = color}):Play()
    end)
end

function UI.SetStats(stats)
    if type(stats) ~= "table" then return end
    for key, value in pairs(stats) do
        local label = statCells[tostring(key)]
        if label then
            local rendered
            if key == "Uptime" then
                local seconds = math.max(0, math.floor(tonumber(value) or 0))
                rendered = string.format("%02d:%02d:%02d",
                    math.floor(seconds / 3600), math.floor(seconds / 60) % 60, seconds % 60)
            elseif key == "Honey" or key == "Capacity" or key == "HoneyPerHour" then
                rendered = formatCount(value)
            else
                rendered = tostring(value)
            end
            pcall(function() label.Text = rendered end)
        end
    end
    local honey = tonumber(stats.Honey)
    local capacity = tonumber(stats.Capacity)
    if honey and capacity and capacity > 0 then
        local ratio = math.clamp(honey / capacity, 0, 1)
        pcall(function()
            bagFill.Size = UDim2.new(ratio, 0, 1, 0)
            bagFill.BackgroundColor3 = ratio > 0.85 and T.Bad or T.Good
            bagFillText.Text = string.format("bag %s / %s (%d%%)",
                formatCount(honey), formatCount(capacity), math.floor(ratio * 100 + 0.5))
        end)
    end
    -- Sparkline: ghi mẫu honey/h mới rồi vẽ lại (giữ tối đa 40 mẫu).
    local hph = tonumber(stats.HoneyPerHour)
    if hph and renderHoneyGraph then
        table.insert(honeyHistory, hph)
        if #honeyHistory > 40 then table.remove(honeyHistory, 1) end
        pcall(renderHoneyGraph)
    end
end

function UI.SetGear(text)
    pcall(function() gearLine.Text = "next gear: " .. tostring(text or "-") end)
end

-- Log panel (Status): UI.Log("message", "info"|"good"|"warn"|"dim"). Giữ 40 dòng.
function UI.Log(message, kind)
    if logAppend then pcall(logAppend, message, kind) end
end

-- Hive tab: main đẩy {Bees, Gifted, AverageLevel, Blue, Red, Event}.
function UI.SetHive(stats)
    if type(stats) ~= "table" or type(hiveCells) ~= "table" then return end
    for key, value in pairs(stats) do
        local label = hiveCells[tostring(key)]
        if label then
            local rendered
            if key == "AverageLevel" then
                rendered = string.format("%.1f", tonumber(value) or 0)
            else
                rendered = tostring(value)
            end
            pcall(function() label.Text = rendered end)
        end
    end
end

-- SHOW HIVE: vẽ tổ ong lục giác 50 slot. entries = mảng {
--   Type = "Basic Bee", Gifted = true/false, Level = 7,
--   X = col 1-5, Y = row 1-10 (tuỳ chọn - thiếu thì điền tuần tự)}.
-- Màu theo rarity, gifted = viền vàng dày + ✦ + tint kim, mặt ong thật ở giữa.
function UI.SetHiveGrid(entries, existingSlots)
    if type(hiveCells) ~= "table" or type(hiveCells.GridSlot) ~= "table" then return end
    -- PERF: grid mặc định ẨN (hiveShown = false). Mỗi lần vẽ lại tốn ~2500
    -- property write + 50 texture lookup; bỏ qua hết khi người dùng không xem
    -- tổ ong (AutoHive vẫn gọi mỗi 2.5s). Đây là nguồn tụt FPS lớn nhất của UI.
    local gridFrame = hiveCells.GridFrame
    if gridFrame and not gridFrame.Visible then return end
    local darkBorder = T.Background
    local emptyFill = T.PanelLight
    -- Reset: ẩn hết, chỉ hiện slot đã MỞ trong hive (tổ thật chỉ có ô đã
    -- unlock). existingSlots = mảng {X=,Y=} các ô tồn tại; nil = hiện đủ 50.
    for slot = 1, 50 do
        local cell = hiveCells.GridSlot[slot]
        pcall(function()
            cell.Frame.Visible = false
            layoutHex(cell.Border, HEX_W, HEX_H, 0, 0, darkBorder)
            layoutHex(cell.Fill, HEX_W - 4, HEX_H - 4, 2, 2, emptyFill)
            setBeeFace(cell.Face, "")
            cell.Level.Text = ""
            cell.Star.Visible = false
        end)
    end
    if type(existingSlots) == "table" then
        for _, slot in ipairs(existingSlots) do
            if type(slot) == "table" and type(slot.X) == "number" and type(slot.Y) == "number" then
                -- 5 cột × 10 hàng: index = (Y-1)*5 + X.
                local index = math.clamp(math.floor((slot.Y - 1) * 5 + slot.X + 0.5), 1, 50)
                local cell = hiveCells.GridSlot[index]
                if cell then pcall(function() cell.Frame.Visible = true end) end
            end
        end
    else
        for slot = 1, 50 do
            local cell = hiveCells.GridSlot[slot]
            pcall(function() cell.Frame.Visible = true end)
        end
    end
    local list = type(entries) == "table" and entries or {}
    local filled = 0
    for index, entry in ipairs(list) do
        if type(entry) == "table" and entry.Type then
            filled += 1
            local slot = index
            if type(entry.X) == "number" and type(entry.Y) == "number" then
                slot = math.clamp(math.floor((entry.Y - 1) * 5 + entry.X + 0.5), 1, 50)
            end
            local cell = hiveCells.GridSlot[slot]
            if cell then
                local gifted = entry.Gifted and true or false
                local base = RARITY_COLORS[rarityOf(entry.Type)] or RARITY_COLORS.Common
                local fillC = gifted and base:Lerp(GOLD, 0.28) or base
                local borderC = gifted and GOLD or darkBorder
                local b = gifted and 4 or 2
                -- Mặt ong thật: bản gifted riêng (nền vàng) khi có ✦.
                local face = beeFaceTexture(entry.Type, gifted)
                pcall(function()
                    cell.Frame.Visible = true
                    layoutHex(cell.Border, HEX_W, HEX_H, 0, 0, borderC)
                    layoutHex(cell.Fill, HEX_W - 2 * b, HEX_H - 2 * b, b, b, fillC)
                    setBeeFace(cell.Face, face)
                    cell.Level.Text = tostring(tonumber(entry.Level) or "")
                    cell.Star.Visible = gifted
                end)
            end
        end
    end
    if hiveCells.GridCount then
        pcall(function() hiveCells.GridCount.Text = string.format("HONEYCOMB  %d/50", filled) end)
    end
end

-- =============================================================================
-- AUTO HIVE: đọc TRỰC TIẾP hive thật trong game (không cần main đẩy gì).
-- Công thức giống hệt hiveBeeCells của script chính: cell tên "C<x>,<y>",
-- loại ở CellType/BeeType, gifted = có con "GiftedCell", level ở
-- Level/BeeLevel/CellLevel (fallback qua ObjectValue "Bee"). Poll nhẹ mỗi
-- 2.5s và tự cập nhật cả 6 ô stat + comb 50 slot.
-- =============================================================================
-- Level fallback: module stats của game - stats.Honeycomb["x,y"].Level
-- (công thức hiveCellData của script chính). Lazy require, không yield.
local statCacheModule
local function getStatCache()
    if statCacheModule ~= nil then return statCacheModule end
    local module = ReplicatedStorage:FindFirstChild("ClientStatCache")
    if not module then return nil end
    local ok, result = pcall(require, module)
    statCacheModule = (ok and type(result) == "table") and result or false
    return statCacheModule
end

local statCacheLastUpdate = 0
local function statHiveLevel(x, y)
    local cache = getStatCache()
    if type(cache) ~= "table" then return nil end
    -- Get trước; nếu chưa có bảng Honeycomb (cache lạnh) thì Update một
    -- nhịp rồi Get lại - đúng vòng getStats của script chính.
    local ok, stats = pcall(cache.Get, cache)
    if not ok or type(stats) ~= "table" or type(stats.Honeycomb) ~= "table" then
        if type(cache.Update) == "function" and os.clock() - statCacheLastUpdate > 2 then
            statCacheLastUpdate = os.clock()
            pcall(cache.Update, cache)
            ok, stats = pcall(cache.Get, cache)
        end
    end
    if not ok or type(stats) ~= "table" then return nil end
    local honeycomb = stats.Honeycomb
    if type(honeycomb) ~= "table" then return nil end
    -- Dạng THẬT của bảng (khám phá từ atlas): Honeycomb["x<col>"]["y<row>"],
    -- level field tên "Lvl". Thử đủ các biến thể key cho chắc.
    local column = honeycomb["x" .. tostring(x)]
        or honeycomb[x] or honeycomb[tostring(x)]
        or honeycomb[tostring(x) .. "," .. tostring(y)]
    local cell = nil
    if type(column) == "table" then
        cell = column["y" .. tostring(y)]
            or column[y] or column[tostring(y)]
    end
    if type(cell) ~= "table" and type(column) == "table" then
        cell = column -- dạng phẳng "x,y" trả thẳng cell
    end
    if type(cell) ~= "table" then
        local row = honeycomb[x] or honeycomb[tostring(x)]
        if type(row) == "table" then
            cell = row[y] or row[tostring(y)]
        end
    end
    if type(cell) ~= "table" then
        for _, entry in pairs(honeycomb) do
            if type(entry) == "table" then
                local cx = tonumber(entry.CellX or entry.X or entry.Column)
                local cy = tonumber(entry.CellY or entry.Y or entry.Row)
                if cx == x and cy == y then
                    cell = entry
                    break
                end
            end
        end
    end
    if type(cell) == "table" then
        return tonumber(cell.Lvl or cell.Level or cell.BeeLevel or cell.CellLevel)
    end
    return nil
end

local function readHiveCell(cell)
    local x, y = cell.Name:match("^C(%d+),(%d+)$")
    if not x or not y then return nil end
    local cellType = cell:FindFirstChild("CellType") or cell:FindFirstChild("BeeType")
    if not (cellType and cellType:IsA("ValueBase")) then return nil end
    local beeType = tostring(cellType.Value)
    -- Cell trống của game ghi "Empty" - phải lọc đủ cả 4 dạng (v1.2
    -- beeTypePresent) kẻo 50 ô "Empty" + COMB 50/50 như bản trước.
    local normalizedType = normalizeImageName(beeType)
    if normalizedType == "" or normalizedType == "none"
        or normalizedType == "empty" or normalizedType == "nil" then
        return nil
    end
    local level
    for _, name in ipairs({"Level", "BeeLevel", "CellLevel"}) do
        local value = cell:FindFirstChild(name)
        if value and value:IsA("ValueBase") and tonumber(value.Value) then
            level = tonumber(value.Value)
            break
        end
    end
    if not level then
        local bee = cell:FindFirstChild("Bee")
        if bee and bee:IsA("ObjectValue") and bee.Value then
            for _, name in ipairs({"Level", "BeeLevel"}) do
                local value = bee.Value:FindFirstChild(name)
                if value and value:IsA("ValueBase") and tonumber(value.Value) then
                    level = tonumber(value.Value)
                    break
                end
            end
        end
    end
    if not level then
        level = statHiveLevel(tonumber(x), tonumber(y))
    end
    return {
        X = tonumber(x), Y = tonumber(y),
        Type = beeType,
        Gifted = cell:FindFirstChild("GiftedCell") ~= nil,
        Level = level,
    }
end

local autoHiveRunning = false
function UI.AutoHive(intervalSeconds)
    if autoHiveRunning then return end
    autoHiveRunning = true
    task.spawn(function()
        while rootGui.Parent do
            -- PERF: tab Hive đang đóng thì khỏi đọc comb + vẽ grid altogether.
            -- Mặc định mở tab Status, nên gần như luôn skip -> UI gần như 0 cost
            -- nền. Mở tab Hive xong tick kế (<=2.5s) tự populate.
            local hivePage = UI._pages and UI._pages.Hive
            if hivePage and not hivePage.Visible then
                task.wait(math.max(1, tonumber(intervalSeconds) or 2.5))
                continue
            end
            local reference = Player and Player:FindFirstChild("Honeycomb")
            local hive = reference and reference:IsA("ObjectValue") and reference.Value
            local cellsFolder = hive and hive:FindFirstChild("Cells")
            if cellsFolder then
                local entries = {}
                local slotList = {}
                local bees, giftedCount = 0, 0
                local blueCount, redCount, eventCount = 0, 0, 0
                local levelTotal, levelCount = 0, 0
                for _, cell in ipairs(cellsFolder:GetChildren()) do
                    local entry = readHiveCell(cell)
                    if entry then
                        table.insert(entries, entry)
                        table.insert(slotList, {X = entry.X, Y = entry.Y})
                        bees += 1
                        if entry.Gifted then giftedCount += 1 end
                        if entry.Level then
                            levelTotal += entry.Level
                            levelCount += 1
                        end
                        local n = normalizeImageName(entry.Type)
                        local bare = n:gsub("bee$", "")
                        if HIVE_EVENT_MARKS[n] or HIVE_EVENT_MARKS[bare] then
                            eventCount += 1
                        elseif n:find("blue", 1, true) then
                            blueCount += 1
                        elseif n:find("red", 1, true) then
                            redCount += 1
                        end
                    else
                        -- Ô đã mở nhưng trống: vẫn vẽ placeholder cho đúng
                        -- hình dáng tổ thật.
                        local ex, ey = cell.Name:match("^C(%d+),(%d+)$")
                        if ex and ey then
                            table.insert(slotList, {X = tonumber(ex), Y = tonumber(ey)})
                        end
                    end
                end
                UI.SetHiveGrid(entries, slotList)
                UI.SetHive{
                    Bees = bees,
                    Gifted = giftedCount,
                    AverageLevel = levelCount > 0 and (levelTotal / levelCount) or 0,
                    Blue = blueCount,
                    Red = redCount,
                    Event = eventCount,
                }
            end
            task.wait(math.max(1, tonumber(intervalSeconds) or 2.5))
        end
        autoHiveRunning = false
    end)
end

function UI.SetPlanters(entries)
    for slot = 1, 3 do
        local entry = type(entries) == "table" and entries[slot] or nil
        local cell = planterCells[slot]
        if cell then
            pcall(function()
                if entry then
                    cell.Name.Text = tostring(entry.Name or "Planter")
                    cell.Field.Text = tostring(entry.Field or "")
                    cell.Fill.Size = UDim2.new(math.clamp(tonumber(entry.Percent) or 0, 0, 1), 0, 1, 0)
                    cell.Icon.Image = resolveGameImage(tostring(entry.Name or "")) or ""
                else
                    cell.Name.Text = "-"
                    cell.Field.Text = ""
                    cell.Fill.Size = UDim2.new(0, 0, 1, 0)
                    cell.Icon.Image = ""
                end
            end)
        end
    end
end

-- Public: lấy asset string (rbxassetid://...) của icon item trong game - gán
-- trực tiếp vào bất kỳ ImageLabel.Image nào, không cần tải file.
function UI.GetGameImage(itemName)
    return resolveGameImage(itemName)
end

-- Icon phủ mọi category (EggTypes + Buffs + Accessories); nil nếu game không
-- có icon (collector/backpack/sprinkler) -> UI tự hiện placeholder.
function UI.GetItemImage(itemName)
    return resolveItemImage(itemName)
end

-- Model thật trong game cho item không có icon Decal -> ViewportFrame preview.
function UI.GetItemModel(itemName)
    return resolveItemModel(itemName)
end

-- =============================================================================
-- ITEMS TAB: master-detail browser. List tất cả item -> bấm vào -> mats owned/req.
-- Perf: chỉ build/refresh khi tab Items visible; row pool tái sử dụng (không
-- Instance.new mỗi lần refresh); detail lazy (chỉ build khi bấm); 1 icon/detail.
-- =============================================================================
local itemsSource = nil
local itemsCatalog = {}
local itemsRows = {}
local itemsMatRows = {}
local itemsListFrame, itemsRowsHolder, itemsDetailFrame
local itemsSearch, itemsCount
local itemsMatsHolder, itemsNoData
local itemsHeaderIcon, itemsHeaderTitle, itemsHeaderSub, itemsHeaderInitial
local itemsHeaderViewport, itemsHeaderViewportModel
local itemsCurrentEntry, itemsCurrentType = nil, nil
local itemsOpen, itemsClose, itemsRefresh, itemsApplyFilter

local function itemsMakeRow(parent, order)
    local button = corner(create("TextButton", {
        Name = "ItemRow",
        LayoutOrder = order,
        Size = UDim2.new(1, 0, 0, 42),
        BackgroundColor3 = T.Panel,
        AutoButtonColor = false,
        Text = "",
    }, parent), R_CTRL)
    strokeOf(button, T.Stroke, 1, 0.7)
    -- Icon tile: ảnh game nếu có, không thì chữ cái đầu trên nền màu category.
    local iconTile = corner(create("Frame", {
        Name = "IconTile",
        Size = UDim2.fromOffset(32, 32),
        Position = UDim2.new(0, 6, 0.5, -16),
        BackgroundColor3 = T.PanelLight,
    }, button), R_CTRL)
    local icon = create("ImageLabel", {
        Name = "Icon",
        Size = UDim2.new(1, -4, 1, -4),
        Position = UDim2.fromOffset(2, 2),
        BackgroundTransparency = 1,
        ScaleType = Enum.ScaleType.Fit,
        Image = "",
    }, iconTile)
    local initial = create("TextLabel", {
        Name = "Initial",
        Size = UDim2.new(1, 0, 1, 0),
        BackgroundTransparency = 1,
        Font = Enum.Font.GothamBold,
        Text = "?",
        TextColor3 = T.AccentDim,
        TextSize = 15,
    }, iconTile)
    local name = create("TextLabel", {
        Size = UDim2.new(1, -176, 1, 0),
        Position = UDim2.fromOffset(46, 0),
        BackgroundTransparency = 1,
        Font = Enum.Font.GothamMedium,
        Text = "",
        TextColor3 = T.Text,
        TextSize = 13,
        TextXAlignment = Enum.TextXAlignment.Left,
        TextTruncate = Enum.TextTruncate.AtEnd,
    }, button)
    local meta = create("TextLabel", {
        Size = UDim2.new(0, 120, 1, 0),
        Position = UDim2.new(1, -126, 0, 0),
        BackgroundTransparency = 1,
        Font = Enum.Font.Gotham,
        Text = "",
        TextColor3 = T.TextDim,
        TextSize = 11,
        TextXAlignment = Enum.TextXAlignment.Right,
        TextTruncate = Enum.TextTruncate.AtEnd,
    }, button)
    local row = {Root = button, Name = name, Meta = meta, Icon = icon, Initial = initial, IconTile = iconTile, IconType = nil, Entry = nil}
    hoverify(button, "Panel", "PanelHover")
    button.MouseButton1Click:Connect(function()
        if row.Entry then itemsOpen(row.Entry) end
    end)
    return row
end

-- ViewportFrame render MODEL THẬT của game cho item không có icon Decal
-- (collector/backpack/sprinkler). Chỉ tạo khi cần; clone + camera fit lại
-- mỗi lần đổi item, clone cũ destroy để không tích instance trong pool.
local function itemsFitViewport(viewport, model)
    local clone = model:Clone()
    for _, descendant in ipairs(clone:GetDescendants()) do
        if descendant:IsA("Script") or descendant:IsA("LocalScript") then
            descendant:Destroy()
        end
    end
    -- Tool trong RS là Accessory (không phải PVInstance) -> bản thân nó không
    -- có PivotTo/GetBoundingBox. Bọc clone vào Model để pivot/bbox chạy trên
    -- toàn bộ geometry (Handle + Model con); Model mới có pivot = tâm bbox nên
    -- PivotTo(gốc) đưa tool về đúng tâm camera.
    local root = Instance.new("Model")
    clone.Parent = root
    root:PivotTo(CFrame.new(0, 0, 0))
    local _, size = root:GetBoundingBox()
    local span = math.max(size.X, size.Y, size.Z, 1)
    root.Parent = viewport
    local camera = viewport:FindFirstChildOfClass("Camera")
    if not camera then camera = create("Camera", {}, viewport) end
    camera.CFrame = CFrame.lookAt(Vector3.new(span * 0.9, span * 0.6, span * 1.2), Vector3.zero)
    viewport.CurrentCamera = camera
    return root
end

local function itemsSetRowViewport(row, model)
    if not model then
        if row.Viewport then row.Viewport.Visible = false end
        if row.ViewportModel then
            pcall(function() row.ViewportModel:Destroy() end)
            row.ViewportModel = nil
        end
        return nil
    end
    if not row.Viewport then
        row.Viewport = create("ViewportFrame", {
            Name = "Preview",
            Size = UDim2.new(1, 0, 1, 0),
            BackgroundTransparency = 1,
            Ambient = Color3.fromRGB(190, 190, 190),
            LightColor = Color3.fromRGB(255, 255, 255),
            LightDirection = Vector3.new(-1, -1, -1),
        }, row.IconTile)
    end
    if row.ViewportModel then pcall(function() row.ViewportModel:Destroy() end) end
    row.ViewportModel = itemsFitViewport(row.Viewport, model)
    row.Viewport.Visible = true
    return row.Viewport
end

local function itemsSetHeaderViewport(model)
    if not model then
        if itemsHeaderViewport then itemsHeaderViewport.Visible = false end
        if itemsHeaderViewportModel then
            pcall(function() itemsHeaderViewportModel:Destroy() end)
            itemsHeaderViewportModel = nil
        end
        return nil
    end
    if not itemsHeaderViewport then
        itemsHeaderViewport = create("ViewportFrame", {
            Name = "Preview",
            Size = UDim2.new(1, 0, 1, 0),
            BackgroundTransparency = 1,
            Ambient = Color3.fromRGB(190, 190, 190),
            LightColor = Color3.fromRGB(255, 255, 255),
            LightDirection = Vector3.new(-1, -1, -1),
        }, itemsHeaderIcon.Parent)
    end
    if itemsHeaderViewportModel then pcall(function() itemsHeaderViewportModel:Destroy() end) end
    itemsHeaderViewportModel = itemsFitViewport(itemsHeaderViewport, model)
    itemsHeaderViewport.Visible = true
    return itemsHeaderViewport
end

-- Gắn icon cho row: chỉ resolve/ghi khi đổi type (pool reuse + refresh rẻ).
-- IconType ghi SAU cùng: resolve ném lỗi thì row không bị khóa ở type đó,
-- refresh sau còn thử lại được.
local function itemsSetRowIcon(row, entry)
    local itemType = entry.Type or entry.Item
    if row.IconType == itemType then return end
    local tex = UI.GetItemImage(entry.Item or entry.Type or "")
    if tex then
        itemsSetRowViewport(row, nil)
        row.Icon.Image = tex
        row.Icon.Visible = true
        row.Initial.Visible = false
    else
        local model = UI.GetItemModel(entry.Item or entry.Type or "")
        if model and itemsSetRowViewport(row, model) then
            row.Icon.Image = ""
            row.Icon.Visible = false
            row.Initial.Visible = false
        else
            itemsSetRowViewport(row, nil)
            row.Icon.Image = ""
            row.Icon.Visible = false
            row.Initial.Visible = true
            setText(row.Initial, string.upper(string.sub(tostring(entry.Item or entry.Type or "?"), 1, 1)))
        end
    end
    row.IconType = itemType
end

local function itemsMakeMatRow(parent, order)
    local frame = corner(create("Frame", {
        Name = "MatRow",
        LayoutOrder = order,
        Size = UDim2.new(1, 0, 0, 34),
        BackgroundColor3 = T.Panel,
    }, parent), R_CTRL)
    strokeOf(frame, T.Stroke, 1, 0.7)
    local iconTile = corner(create("Frame", {
        Name = "IconTile",
        Size = UDim2.fromOffset(24, 24),
        Position = UDim2.new(0, 6, 0.5, -12),
        BackgroundColor3 = T.PanelLight,
    }, frame), R_CTRL)
    local icon = create("ImageLabel", {
        Name = "Icon",
        Size = UDim2.new(1, -4, 1, -4),
        Position = UDim2.fromOffset(2, 2),
        BackgroundTransparency = 1,
        ScaleType = Enum.ScaleType.Fit,
        Image = "",
    }, iconTile)
    local initial = create("TextLabel", {
        Name = "Initial",
        Size = UDim2.new(1, 0, 1, 0),
        BackgroundTransparency = 1,
        Font = Enum.Font.GothamBold,
        Text = "?",
        TextColor3 = T.AccentDim,
        TextSize = 12,
    }, iconTile)
    local name = create("TextLabel", {
        Size = UDim2.new(1, -156, 0, 16),
        Position = UDim2.fromOffset(38, 3),
        BackgroundTransparency = 1,
        Font = Enum.Font.GothamMedium,
        Text = "",
        TextColor3 = T.Text,
        TextSize = 12,
        TextXAlignment = Enum.TextXAlignment.Left,
        TextTruncate = Enum.TextTruncate.AtEnd,
    }, frame)
    local source = create("TextLabel", {
        Size = UDim2.new(1, -156, 0, 12),
        Position = UDim2.fromOffset(38, 19),
        BackgroundTransparency = 1,
        Font = Enum.Font.Gotham,
        Text = "",
        TextColor3 = T.TextDim,
        TextSize = 10,
        TextXAlignment = Enum.TextXAlignment.Left,
        TextTruncate = Enum.TextTruncate.AtEnd,
    }, frame)
    local count = create("TextLabel", {
        Size = UDim2.new(0, 110, 1, 0),
        Position = UDim2.new(1, -116, 0, 0),
        BackgroundTransparency = 1,
        Font = Enum.Font.GothamBold,
        Text = "",
        TextColor3 = T.Text,
        TextSize = 13,
        TextXAlignment = Enum.TextXAlignment.Right,
    }, frame)
    return {Root = frame, Name = name, Source = source, Count = count,
        Icon = icon, Initial = initial, IconTile = iconTile, IconType = nil}
end

-- Grow pool tới n, ẩn phần thừa. Không phá row cũ -> không Instance.new lại.
local function itemsEnsureRows(pool, make, parent, n)
    for i = #pool + 1, n do pool[i] = make(parent, i) end
    for i = 1, #pool do pool[i].Root.Visible = (i <= n) end
end

local itemsBuildToken = 0

itemsApplyFilter = function()
    if not itemsRowsHolder then return end
    local query = string.lower(tostring(itemsSearch and itemsSearch.Text or ""))
    query = query:gsub("^%s+", ""):gsub("%s+$", "")
    local filtered = {}
    for _, entry in ipairs(itemsCatalog) do
        if query == "" then
            table.insert(filtered, entry)
        else
            local hay = string.lower(tostring(entry.Item or "") .. " " .. tostring(entry.Type or "")
                .. " " .. tostring(entry.Group or "") .. " " .. tostring(entry.Shop or ""))
            if hay:find(query, 1, true) then table.insert(filtered, entry) end
        end
    end
    -- Count label NGAY sau filter: không còn cảnh "0 items" treo giữa lúc
    -- build row (list chưa bind xong vẫn hiện đúng số lượng).
    setText(itemsCount, tostring(#filtered) .. " items")
    itemsBuildToken += 1
    local token = itemsBuildToken
    -- Chunk 12 row/frame: tạo ~100 row x 7 instance trong MỘT frame chính là
    -- cú đóng băng lúc mở tab. Chunk đầu bind ngay để list hiện liền, phần
    -- còn lại trải qua các frame sau; token hủy build cũ khi filter đổi.
    local chunk = 12
    local first = math.min(chunk, #filtered)
    for i = first + 1, #itemsRows do itemsRows[i].Root.Visible = false end
    local function bindRange(from, to)
        for i = from, to do
            local entry = filtered[i]
            if not entry then break end
            -- pcall từng row: một row lỗi (icon/instance) không được abort
            -- cả list như trước (pcall ngoài nuốt lỗi -> list cụt giữa chừng).
            local ok, err = pcall(function()
                local row = itemsRows[i]
                if not row then
                    row = itemsMakeRow(itemsRowsHolder, i)
                    itemsRows[i] = row
                end
                row.Root.Visible = true
                row.Entry = entry
                local label = tostring(entry.Item or entry.Type or "?")
                if entry.Completed then label = "✓ " .. label end
                setText(row.Name, label)
                row.Name.TextColor3 = entry.Completed and T.Good or T.Text
                local meta
                if tonumber(entry.HoneyCost) then
                    meta = formatCount(entry.HoneyCost) .. " honey"
                else
                    meta = tostring(entry.Group or "")
                end
                setText(row.Meta, meta)
                itemsSetRowIcon(row, entry)
            end)
            if not ok then warn("[BSS Kaitun] items row " .. i .. ": " .. tostring(err)) end
        end
    end
    bindRange(1, first)
    if first < #filtered then
        task.spawn(function()
            local i = first + 1
            while i <= #filtered do
                if token ~= itemsBuildToken then return end
                local page = UI._pages and UI._pages.Items
                if not page or not page.Visible then return end
                local last = math.min(i + chunk - 1, #filtered)
                bindRange(i, last)
                i = last + 1
                task.wait()
            end
        end)
    end
end

itemsOpen = function(entry)
    if not itemsSource or type(itemsSource.GetDetail) ~= "function" then return end
    local ok, detail = pcall(itemsSource.GetDetail, entry)
    if not ok or type(detail) ~= "table" then return end
    itemsCurrentEntry = entry
    itemsListFrame.Visible = false
    itemsDetailFrame.Visible = true
    setText(itemsHeaderTitle, tostring(detail.Item or entry.Item or "?"))
    local subParts = {}
    if detail.Group then table.insert(subParts, tostring(detail.Group)) end
    if detail.Shop then table.insert(subParts, tostring(detail.Shop)) end
    if tonumber(detail.HoneyCost) then table.insert(subParts, formatCount(detail.HoneyCost) .. " honey") end
    setText(itemsHeaderSub, table.concat(subParts, "  •  "))
    -- Icon chỉ resolve khi đổi item (resolveItemImage có cache theo tên).
    local itemType = detail.Type or detail.Item
    if itemType ~= itemsCurrentType then
        itemsCurrentType = itemType
        local tex = UI.GetItemImage(detail.Item or detail.Type or "")
        local model = nil
        if not tex then model = UI.GetItemModel(detail.Item or detail.Type or "") end
        pcall(function()
            itemsHeaderIcon.Image = tex or ""
            itemsHeaderIcon.Visible = tex ~= nil
            if model then
                itemsSetHeaderViewport(model)
                itemsHeaderInitial.Visible = false
            else
                itemsSetHeaderViewport(nil)
                itemsHeaderInitial.Visible = tex == nil
                if not tex then
                    setText(itemsHeaderInitial, string.upper(string.sub(tostring(detail.Item or detail.Type or "?"), 1, 1)))
                end
            end
        end)
    end
    local rows = detail.Rows or {}
    local hasData = detail.HasMatData and #rows > 0
    itemsEnsureRows(itemsMatRows, itemsMakeMatRow, itemsMatsHolder, hasData and #rows or 0)
    if hasData then
        for i, mat in ipairs(rows) do
            local row = itemsMatRows[i]
            setText(row.Name, tostring(mat.Display or mat.Material or "?"))
            setText(row.Source, "nguồn: " .. tostring(mat.Source or "Farm"))
            local owned = tonumber(mat.Owned) or 0
            local required = tonumber(mat.Required) or 0
            setText(row.Count, formatCount(owned) .. " / " .. formatCount(required))
            row.Count.TextColor3 = (owned >= required) and T.Good or T.Bad
            -- Icon mats: EggTypes phủ gần hết (Strawberry/Enzymes/Glue/Extract...).
            local matType = mat.Material or mat.Display
            if row.IconType ~= matType then
                row.IconType = matType
                local okIcon = pcall(function()
                    local mtex = UI.GetItemImage(mat.Display or mat.Material or "")
                    if mtex then
                        row.Icon.Image = mtex
                        row.Icon.Visible = true
                        row.Initial.Visible = false
                    else
                        row.Icon.Image = ""
                        row.Icon.Visible = false
                        row.Initial.Visible = true
                        setText(row.Initial, string.upper(string.sub(tostring(mat.Display or mat.Material or "?"), 1, 1)))
                    end
                end)
                if not okIcon then row.IconType = nil end
            end
        end
    end
    itemsMatsHolder.Visible = hasData
    itemsNoData.Visible = not hasData
end

itemsClose = function()
    if not itemsDetailFrame then return end
    itemsDetailFrame.Visible = false
    itemsListFrame.Visible = true
end

itemsRefresh = function(force)
    local page = UI._pages and UI._pages.Items
    if not page or not page.Visible then return end
    if not itemsSource or type(itemsSource.GetCatalog) ~= "function" then return end
    -- Đang xem detail 1 item -> chỉ refresh owned/req của item đó (rẻ hơn rebuild list).
    if itemsDetailFrame and itemsDetailFrame.Visible then
        if itemsCurrentEntry then itemsOpen(itemsCurrentEntry) end
        return
    end
    local ok, list = pcall(itemsSource.GetCatalog, force)
    if not ok or type(list) ~= "table" then return end
    itemsCatalog = list
    itemsApplyFilter()
end

function UI.BindItemSource(source)
    if type(source) ~= "table" then return end
    itemsSource = source
end

function UI.RefreshItems(force)
    itemsRefresh(force and true or false)
end

do
    local page = UI._pages.Items
    if page then
        itemsListFrame = create("Frame", {
            Name = "ItemsList",
            LayoutOrder = 1,
            Size = UDim2.new(1, 0, 0, 0),
            AutomaticSize = Enum.AutomaticSize.Y,
            BackgroundTransparency = 1,
        }, page)
        create("UIListLayout", {
            Padding = UDim.new(0, 6),
            SortOrder = Enum.SortOrder.LayoutOrder,
        }, itemsListFrame)

        local searchRow = create("Frame", {
            Name = "SearchRow",
            LayoutOrder = 1,
            Size = UDim2.new(1, 0, 0, 34),
            BackgroundTransparency = 1,
        }, itemsListFrame)
        create("UIListLayout", {
            FillDirection = Enum.FillDirection.Horizontal,
            Padding = UDim.new(0, 6),
            SortOrder = Enum.SortOrder.LayoutOrder,
        }, searchRow)
        itemsSearch = corner(create("TextBox", {
            Name = "Search",
            LayoutOrder = 1,
            Size = UDim2.new(1, -90, 1, 0),
            BackgroundColor3 = T.PanelLight,
            Font = Enum.Font.Gotham,
            PlaceholderText = "Search items...",
            PlaceholderColor3 = T.TextDim,
            Text = "",
            TextColor3 = T.Text,
            TextSize = 13,
            TextXAlignment = Enum.TextXAlignment.Left,
            ClearTextOnFocus = false,
        }, searchRow), R_CTRL)
        create("UIPadding", {PaddingLeft = UDim.new(0, 8), PaddingRight = UDim.new(0, 8)}, itemsSearch)
        itemsCount = create("TextLabel", {
            Name = "Count",
            LayoutOrder = 2,
            Size = UDim2.new(0, 84, 1, 0),
            BackgroundTransparency = 1,
            Font = Enum.Font.Gotham,
            Text = "0 items",
            TextColor3 = T.TextDim,
            TextSize = 11,
            TextXAlignment = Enum.TextXAlignment.Right,
        }, searchRow)

        itemsRowsHolder = create("Frame", {
            Name = "Rows",
            LayoutOrder = 2,
            Size = UDim2.new(1, 0, 0, 0),
            AutomaticSize = Enum.AutomaticSize.Y,
            BackgroundTransparency = 1,
        }, itemsListFrame)
        create("UIListLayout", {
            Padding = UDim.new(0, 4),
            SortOrder = Enum.SortOrder.LayoutOrder,
        }, itemsRowsHolder)

        itemsDetailFrame = create("Frame", {
            Name = "ItemsDetail",
            LayoutOrder = 2,
            Size = UDim2.new(1, 0, 0, 0),
            AutomaticSize = Enum.AutomaticSize.Y,
            BackgroundTransparency = 1,
            Visible = false,
        }, page)
        create("UIListLayout", {
            Padding = UDim.new(0, 6),
            SortOrder = Enum.SortOrder.LayoutOrder,
        }, itemsDetailFrame)

        local backButton = corner(create("TextButton", {
            Name = "Back",
            LayoutOrder = 1,
            Size = UDim2.new(0, 92, 0, 30),
            BackgroundColor3 = T.PanelLight,
            Font = Enum.Font.GothamMedium,
            Text = "← Items",
            TextColor3 = T.Text,
            TextSize = 12,
            AutoButtonColor = false,
        }, itemsDetailFrame), R_CTRL)
        hoverify(backButton, "PanelLight", "PanelHover")
        backButton.MouseButton1Click:Connect(function() itemsClose() end)

        local headerCard = corner(create("Frame", {
            Name = "Header",
            LayoutOrder = 2,
            Size = UDim2.new(1, 0, 0, 64),
            BackgroundColor3 = T.Panel,
        }, itemsDetailFrame), R_CARD)
        strokeOf(headerCard, T.AccentDim, 1, 0.6)
        local headerIconTile = corner(create("Frame", {
            Name = "IconTile",
            Size = UDim2.fromOffset(48, 48),
            Position = UDim2.fromOffset(8, 8),
            BackgroundColor3 = T.PanelLight,
        }, headerCard), R_CTRL)
        itemsHeaderIcon = create("ImageLabel", {
            Name = "Icon",
            Size = UDim2.new(1, -6, 1, -6),
            Position = UDim2.fromOffset(3, 3),
            BackgroundTransparency = 1,
            ScaleType = Enum.ScaleType.Fit,
            Image = "",
        }, headerIconTile)
        itemsHeaderInitial = create("TextLabel", {
            Name = "Initial",
            Size = UDim2.new(1, 0, 1, 0),
            BackgroundTransparency = 1,
            Font = Enum.Font.GothamBold,
            Text = "?",
            TextColor3 = T.AccentDim,
            TextSize = 22,
        }, headerIconTile)
        itemsHeaderTitle = create("TextLabel", {
            Name = "Title",
            Size = UDim2.new(1, -72, 0, 22),
            Position = UDim2.fromOffset(64, 8),
            BackgroundTransparency = 1,
            Font = Enum.Font.GothamBold,
            Text = "",
            TextColor3 = T.Text,
            TextSize = 15,
            TextXAlignment = Enum.TextXAlignment.Left,
            TextTruncate = Enum.TextTruncate.AtEnd,
        }, headerCard)
        itemsHeaderSub = create("TextLabel", {
            Name = "Sub",
            Size = UDim2.new(1, -72, 0, 18),
            Position = UDim2.fromOffset(64, 32),
            BackgroundTransparency = 1,
            Font = Enum.Font.Gotham,
            Text = "",
            TextColor3 = T.TextDim,
            TextSize = 11,
            TextXAlignment = Enum.TextXAlignment.Left,
            TextTruncate = Enum.TextTruncate.AtEnd,
        }, headerCard)

        itemsMatsHolder = create("Frame", {
            Name = "Mats",
            LayoutOrder = 3,
            Size = UDim2.new(1, 0, 0, 0),
            AutomaticSize = Enum.AutomaticSize.Y,
            BackgroundTransparency = 1,
        }, itemsDetailFrame)
        create("UIListLayout", {
            Padding = UDim.new(0, 4),
            SortOrder = Enum.SortOrder.LayoutOrder,
        }, itemsMatsHolder)

        itemsNoData = create("TextLabel", {
            Name = "NoData",
            LayoutOrder = 4,
            Size = UDim2.new(1, 0, 0, 44),
            BackgroundTransparency = 1,
            Font = Enum.Font.Gotham,
            Text = "Chưa có data mats cho item này (GetCost bị chặn trên cloud phone và item chưa có trong curated list).",
            TextColor3 = T.TextDim,
            TextSize = 12,
            TextWrapped = true,
            TextXAlignment = Enum.TextXAlignment.Left,
            Visible = false,
        }, itemsDetailFrame)

        local searchToken = 0
        itemsSearch:GetPropertyChangedSignal("Text"):Connect(function()
            searchToken += 1
            local token = searchToken
            task.delay(0.15, function()
                if token == searchToken and page.Visible and itemsListFrame.Visible then
                    itemsApplyFilter()
                end
            end)
        end)

        local itemsTab = UI._tabs.Items
        if itemsTab then
            itemsTab.MouseButton1Click:Connect(function()
                itemsClose()
                UI.RefreshItems(true)
            end)
        end
    end
end

function UI.DefineControls(definitions)
    if type(definitions) ~= "table" then return end
    -- Đóng popup dropdown đang mở (parent = rootGui, không nằm trong row).
    for _, closer in pairs(dropdownPopups) do pcall(closer) end
    dropdownPopups = {}
    for _, rows in pairs(UI._built) do
        for _, row in ipairs(rows) do pcall(function() row:Destroy() end) end
    end
    UI._built = {}
    local builders = {
        Toggle = buildToggle, Slider = buildSlider, Section = buildSection,
        Button = buildButton, Textbox = buildTextbox, Input = buildTextbox,
        Dropdown = buildDropdown, Keybind = buildKeybind,
    }
    for index, def in ipairs(definitions) do
        local page = UI._pages[tostring(def.Tab)]
        local kind = tostring(def.Kind or "Toggle")
        local build = builders[kind] or buildToggle
        -- Section chỉ cần Label; các kind khác cần Key.
        if page and def.Tab ~= "Status" and (def.Key or kind == "Section") then
            local row = build(page, def, 100 + index)
            local list = UI._built[tostring(def.Tab)] or {}
            table.insert(list, row)
            UI._built[tostring(def.Tab)] = list
        end
    end
end

function UI.OnChange(key, callback)
    if type(key) == "string" and type(callback) == "function" then
        UI._callbacks[key] = callback
        task.spawn(function() pcall(callback, UI.Values[key]) end)
    end
end

function UI.SetValues(values)
    if type(values) ~= "table" then return end
    for key, value in pairs(values) do
        UI.Values[key] = value
        local ref = UI._refs[tostring(key)]
        if ref and ref.Render then pcall(ref.Render, value) end
    end
end

local uiVisible = true
local windowHome = nil -- vị trí thật của window (trước khi slide-out ẩn đi)
function UI.Toggle(visible)
    pcall(function()
        if visible == nil then visible = not uiVisible end
        visible = visible and true or false
        if visible == uiVisible then return end
        uiVisible = visible
        if visible then
            local home = windowHome or window.Position
            windowHome = nil
            window.Position = home
            window.Visible = true
            shadow.Visible = true
            window.Position = UDim2.new(home.X.Scale, home.X.Offset + 70,
                home.Y.Scale, home.Y.Offset)
            TweenService:Create(window, TweenInfo.new(0.35, Enum.EasingStyle.Quint, Enum.EasingDirection.Out), {
                Position = home,
            }):Play()
            TweenService:Create(shadow, TweenInfo.new(0.35), {BackgroundTransparency = 0.82}):Play()
        else
            -- Nhớ vị trí thật trước khi trượt ra ngoài màn hình.
            windowHome = window.Position
            local slideOut = UDim2.new(windowHome.X.Scale, windowHome.X.Offset + 70,
                windowHome.Y.Scale, windowHome.Y.Offset)
            TweenService:Create(window, TweenInfo.new(0.28, Enum.EasingStyle.Quad, Enum.EasingDirection.In), {
                Position = slideOut,
            }):Play()
            TweenService:Create(shadow, TweenInfo.new(0.28), {BackgroundTransparency = 1}):Play()
            task.delay(0.32, function()
                if not uiVisible then
                    window.Visible = false
                    shadow.Visible = false
                end
            end)
        end
    end)
end

-- PERF: cho main biết cửa sổ có đang hiện không để gate feed thread (ẩn = khỏi
-- cập nhật stats/gear/planters, UI gần như 0 cost nền khi collapse về pill).
function UI.IsVisible()
    return uiVisible and rootGui.Parent ~= nil and true or false
end

togglePill.MouseButton1Click:Connect(function()
    -- Kéo-để-di-chuyển không được tính là click toggle.
    if pillMoved then pillMoved = false return end
    -- Feedback nảy nhẹ rồi toggle.
    TweenService:Create(togglePill, TweenInfo.new(0.1, Enum.EasingStyle.Quad), {
        Size = UDim2.fromOffset(42, 42),
    }):Play()
    task.delay(0.1, function()
        TweenService:Create(togglePill, TweenInfo.new(0.18, Enum.EasingStyle.Back, Enum.EasingDirection.Out), {
            Size = UDim2.fromOffset(48, 48),
        }):Play()
    end)
    UI.Toggle()
end)

function UI.CycleTheme()
    local names = {}
    for name in pairs(THEMES) do table.insert(names, name) end
    table.sort(names)
    local index = table.find(names, currentThemeName) or 1
    UI.SetTheme(names[index % #names + 1])
end

function UI.SetTheme(name)
    local palette = THEMES[name] or THEMES.Honey
    local oldPalette = T
    currentThemeName = name
    T = palette
    -- Repaint TOÀN CÂY (mọi card/stroke/control/hex/toast/pill/scrollbar).
    repaintTheme(oldPalette, palette)
    for _, listener in ipairs(UI._themeListeners) do
        pcall(listener, palette)
    end
    UI.Notify("Theme", "Switched to " .. currentThemeName, 2, "info")
    UI._saveSoon()
end

function UI.Destroy()
    pcall(function() rootGui:Destroy() end)
    if ENV.BSSKaitunUI == UI then ENV.BSSKaitunUI = nil end
end

-- =============================================================================
-- Boot
-- =============================================================================
-- 1) Config từ main (nếu đặt trước) rồi file lưu đè lên các khóa đã lưu.
if type(ENV.BSS_KAITUN_CONFIG) == "table" then
    for key, value in pairs(ENV.BSS_KAITUN_CONFIG) do UI.Values[key] = value end
end
local saved = loadSaved()
if saved then
    if type(saved.Values) == "table" then
        for key, value in pairs(saved.Values) do UI.Values[key] = value end
    end
    if type(saved.X) == "number" and type(saved.Y) == "number" then
        local maxX = math.max(80, rootGui.AbsoluteSize.X - 80)
        local maxY = math.max(40, rootGui.AbsoluteSize.Y - 40)
        local x = math.clamp(saved.X, -WINDOW_SIZE.X.Offset + 80, maxX)
        local y = math.clamp(saved.Y, 0, maxY)
        window.Position = UDim2.fromOffset(x, y)
        shadow.Position = UDim2.fromOffset(x - 5, y - 6)
    end
    if type(saved.PillX) == "number" and type(saved.PillY) == "number" then
        local px = math.clamp(saved.PillX, 8, math.max(8, rootGui.AbsoluteSize.X - 8))
        local py = math.clamp(saved.PillY, 8, math.max(8, rootGui.AbsoluteSize.Y - 8))
        togglePill.Position = UDim2.new(1, -px, 1, -py)
    end
    if saved.Theme and THEMES[saved.Theme] then
        currentThemeName = saved.Theme
        T = THEMES[saved.Theme]
    end
end

-- Collapse (sau khi restore vị trí, áp trạng thái lưu).
themeButton.MouseButton1Click:Connect(function() UI.CycleTheme() end)
collapseButton.MouseButton1Click:Connect(function()
    collapsed = not collapsed
    setText(collapseButton, collapsed and "+" or "—")
    TweenService:Create(bodyHolder, TweenInfo.new(0.28, Enum.EasingStyle.Quad), {
        Size = collapsed and UDim2.new(1, 0, 0, 0) or UDim2.new(1, 0, 1, -40),
    }):Play()
    TweenService:Create(window, TweenInfo.new(0.28, Enum.EasingStyle.Quad), {
        Size = collapsed and UDim2.fromOffset(WINDOW_SIZE.X.Offset, 40) or WINDOW_SIZE,
    }):Play()
    TweenService:Create(shadow, TweenInfo.new(0.28, Enum.EasingStyle.Quad), {
        Size = collapsed and UDim2.fromOffset(WINDOW_SIZE.X.Offset + 10, 46)
            or WINDOW_SIZE + UDim2.fromOffset(10, 12),
    }):Play()
    UI._saveSoon()
end)

-- Animation mở cửa sổ lần đầu: trượt từ phải + fade shadow.
if not (saved and saved.Collapsed) then
    local finalX = window.Position
    window.Position = UDim2.new(finalX.X.Scale, finalX.X.Offset + 60, finalX.Y.Scale, finalX.Y.Offset)
    shadow.BackgroundTransparency = 1
    TweenService:Create(window, TweenInfo.new(0.45, Enum.EasingStyle.Quint, Enum.EasingDirection.Out), {
        Position = finalX,
    }):Play()
    TweenService:Create(shadow, TweenInfo.new(0.45), {BackgroundTransparency = 0.82}):Play()
else
    collapsed = true
    setText(collapseButton, "+")
    bodyHolder.Size = UDim2.new(1, 0, 0, 0)
    window.Size = UDim2.fromOffset(WINDOW_SIZE.X.Offset, 40)
    shadow.Size = UDim2.fromOffset(WINDOW_SIZE.X.Offset + 10, 46)
end

-- Auto hive data: đọc comb thật mỗi 2.5s ngay khi UI load (main vẫn có thể
-- đè bằng SetHiveGrid/SetHive riêng nếu muốn).
UI.AutoHive()

ENV.BSSKaitunUI = UI
ENV.__BSSKaitunUI_Cleanup = function()
    pcall(function() rootGui:Destroy() end)
    if ENV.BSSKaitunUI == UI then ENV.BSSKaitunUI = nil end
    ENV.__BSSKaitunUI_Cleanup = nil
end

return UI

end)()

-- =============================================================================
-- EMBEDDED UI WIRING (ui.lua merged inline above; single-file, zero deps)
-- =============================================================================
Runtime.UI = UI

local function kaitunHumanize(key)
    return (tostring(key):gsub("(%l)(%u)", "%1 %2"):gsub("(%u)(%u%l)", "%1 %2"))
end

local function kaitunCoerceValue(current, value)
    if value == nil then return current end
    local kind = type(current)
    if kind == "boolean" then return value and true or false
    elseif kind == "number" then return tonumber(value) or current
    elseif kind == "string" then return tostring(value) end
    return current
end

-- Control panel maps onto the UI's existing tabs (Status/Farm/Move/Hive/Lag/Planter).
local KAITUN_UI_LAYOUT = {
    {Tab = "Farm", Sections = {
        {"General", {"Enabled", "AutoFarm", "AutoConvert", "AutoTokens", "FarmField"}},
        {"Gather", {"AutoFarmLeaves", "AutoFarmSparkles", "AutoFarmFireflies", "AutoFarmSprouts"}},
        {"Combat", {"AutoFarmVicious", "AutoFarmViciousAlways", "AutoFarmMondoChick"}},
        {"Events", {"AutoMeteor", "AutoTriggerMeteor", "AutoWealthClock", "AutoFreeToys"}},
        {"Quests", {"AutoQuest", "AutoQuestFeedTasks", "AutoQuestJellyTasks", "AutoQuestMobs", "AutoTreatBees", "QuestFeedMaxBlindBatch"}},
    }},
    {Tab = "Planter", Sections = {
        {"Materials", {"AutoMaterials", "AutoBlender", "AutoNectarCondenser"}},
        {"Planters", {"AutoPlanters", "AutoMaterialPlanters", "AutoBuyPlanters"}},
    }},
    {Tab = "Hive", Sections = {
        {"Progression", {"AutoProgression", "AutoBuyHiveSlots", "AutoBuyBasicEggs", "AutoBuyEventBees", "AutoHatchEventBees", "AutoClaimViciousBee", "AutoBuySprinklers", "AutoTeleRewards", "AutoUnlockBlueHQ", "AutoClaimBadges"}},
        {"Royal Jelly", {"AutoRJGiftedFarm", "AutoRJUpgradeBasic", "RJShopHoneyBudget", "RJTargetGiftedTypes"}},
        {"Treats", {"AutoStarTreat", "AutoBuyStarTreat", "TreatBudgetPercent"}},
        {"Amulets", {"AutoCompareAmulets", "AmuletKeepOld", "RedeemCodes"}},
    }},
    {Tab = "Move", Sections = {
        {"Movement", {"TweenSpeed", "AutoPlaceSprinkler"}},
        {"Pacing", {"ConvertPercent", "FarmBurstSeconds", "QuestFarmSeconds"}},
    }},
    {Tab = "Lag", Sections = {
        {"Graphics", {"LowGraphics", "FixLagAdaptive", "FixLagHidePlayers", "FixLagHideBees", "FixLagHideTokens", "FixLagHideFlowers"}},
    }},
}

local function kaitunControlDefs(layout, config)
    local defs = {}
    for _, tab in ipairs(layout) do
        for _, section in ipairs(tab.Sections) do
            table.insert(defs, {Tab = tab.Tab, Kind = "Section", Label = section[1]})
            for _, key in ipairs(section[2]) do
                local value = config[key]
                local kind = type(value)
                local def
                if kind == "boolean" then
                    def = {Tab = tab.Tab, Key = key, Kind = "Toggle", Label = kaitunHumanize(key)}
                elseif kind == "number" then
                    def = {Tab = tab.Tab, Key = key, Kind = "Textbox", Numeric = true, Default = value, Label = kaitunHumanize(key)}
                elseif kind == "string" then
                    def = {Tab = tab.Tab, Key = key, Kind = "Textbox", Default = value, Label = kaitunHumanize(key)}
                end
                if def then table.insert(defs, def) end
            end
        end
    end
    return defs
end

-- Persisted UI values (bss_kaitun_ui.json) flow back into Config on re-run.
for key, value in pairs(UI.Values) do
    if Config[key] ~= nil then Config[key] = kaitunCoerceValue(Config[key], value) end
end

local controlDefs = kaitunControlDefs(KAITUN_UI_LAYOUT, Config)
pcall(function() UI.DefineControls(controlDefs) end)
pcall(function() UI.SetValues(Config) end)
for _, def in ipairs(controlDefs) do
    if def.Key and Config[def.Key] ~= nil then
        local key = def.Key
        UI.OnChange(key, function(value) Config[key] = kaitunCoerceValue(Config[key], value) end)
    end
end

-- Items tab: bridge catalog/detail từ MaterialSystem (live GetCost -> curated Gear).
pcall(function()
    UI.BindItemSource{
        GetCatalog = MaterialSystem.ItemCatalog,
        GetDetail = MaterialSystem.ItemDetail,
    }
end)
-- Refresh owned/req định kỳ CHỈ khi tab Items mở + cửa sổ hiện (cloud phone đỡ tốn).
task.spawn(function()
    while Runtime.Running do
        local itemsPage = UI._pages and UI._pages.Items
        if UI.IsVisible() and itemsPage and itemsPage.Visible then
            pcall(function() UI.RefreshItems(false) end)
        end
        task.wait(5)
    end
end)

-- Live status/stats/gear/planters feed (the Hive tab self-feeds via UI.AutoHive).
task.spawn(function()
    while Runtime.Running do
        -- PERF: chỉ feed khi cửa sổ đang hiện. Ẩn (collapse về pill) hoặc GUI
        -- đã destroy -> bỏ qua, khỏi tốn PlanterData/debug.getupvalues + sparkline.
        if UI.IsVisible() then
            pcall(function()
                UI.SetStats{
                    HoneyPerHour = Runtime.HoneyPerHour(),
                    Uptime = os.clock() - (Runtime.StartedAt or os.clock()),
                    Bees = beeCount(),
                    Honey = liveCoreValue("Honey") or 0,
                    Capacity = liveCoreValue("Capacity") or 0,
                }
                UI.SetGear(Runtime.GearStatusText())
                local planters = {}
                for _, data in ipairs(MaterialSystem.PlanterData()) do
                    local position = typeof(data.Pos) == "Vector3" and data.Pos or objectPosition(data.PotModel)
                    local field = position and flowerFieldAtPosition(position + Vector3.new(0, 4, 0), 8) or nil
                    table.insert(planters, {
                        Name = MaterialSystem.PlanterName(data),
                        Field = field and field.Name or "",
                        Percent = MaterialSystem.PlanterProgress(data) or 0,
                    })
                end
                UI.SetPlanters(planters)
            end)
        end
        task.wait(2)
    end
end)

-- Insert key toggles the window (the floating pill also works).
pcall(function()
    local inputService = game:GetService("UserInputService")
    connect(inputService.InputBegan, function(input, processed)
        if processed then return end
        if input.KeyCode == Enum.KeyCode.Insert then UI.Toggle() end
    end)
end)

pcall(function() UI.Notify("BSS Kaitun", "UI ready - Insert to toggle", 3, "good") end)

-- CONSOLE STATUS (fallback log alongside the embedded UI above - prints state
-- changes + a 30s uptime/honey/gear summary so headless runs still report).
task.spawn(function()
    local lastPrinted = ""
    while Runtime.Running do
        local statusText = Runtime.State
            .. (Runtime.Detail ~= "" and (" | " .. Runtime.Detail) or "")
        if statusText ~= lastPrinted then
            lastPrinted = statusText
            print("[BSS Kaitun] " .. statusText)
        end
        task.wait(0.5)
    end
end)
task.spawn(function()
    while Runtime.Running do
        local elapsed = math.max(0, math.floor(os.clock() - Runtime.StartedAt))
        local gearText = Runtime.GearStatusText()
        print(string.format("[BSS Kaitun] uptime %02d:%02d:%02d | honey %s/h | next gear: %s",
            math.floor(elapsed / 3600), math.floor(elapsed / 60) % 60, elapsed % 60,
            formatNumber(Runtime.HoneyPerHour()),
            gearText ~= "" and gearText or "stage complete"))
        task.wait(30)
    end
end)

-- NIL-CALL CORRELATOR: game client co cac LocalScript obfuscated (ten random,
-- "Line 1") bat dau call nil khi xu ly state ta tao ra (hatch FX, actives,
-- toy handler...). Stack cua chung vo ich — nhung khi loi xuat hien, in ra
-- 30 remote gan nhat + state de BAT DINH DANH hanh dong gay loi. Throttle
-- 15s de loi spam khong spam correlator.
task.spawn(function()
    local lastCorrelate = 0
    connect(LogService.OnClientMessage, function(messageType, message)
        if messageType ~= Enum.MessageType.Error then return end
        local text = tostring(message or "")
        if not text:find("attempt to call a nil value", 1, true) then return end
        if text:find("kaitun_v1.2", 1, true) then return end -- loi cua ta da co reportError rieng
        if os.clock() - lastCorrelate < 15 then return end
        lastCorrelate = os.clock()
        local pieces = {}
        local ring = Runtime.RemoteFireRing or {}
        local from = math.max(1, #ring - 9)
        for i = #ring, from, -1 do
            local entry = ring[i]
            table.insert(pieces, string.format("%s(%.1fs ago)", entry.Name, os.clock() - entry.T))
        end
        warn(string.format(
            "[BSS Kaitun] nil-call correlate | state=%s | %s | field=%s | remotes moi nhat: %s",
            tostring(Runtime.State), tostring(Runtime.Detail),
            tostring(Runtime.CurrentField),
            #pieces > 0 and table.concat(pieces, ", ") or "(khong co remote nao trong vong 40 fire)"))
    end)
end)
if Config.LowGraphics then task.spawn(applyLowGraphics, true) end

-- Anti AFK
connect(Player.Idled, function()
    pcall(function()
        VirtualUser:CaptureController()
        VirtualUser:ClickButton2(Vector2.new())
    end)
end)

-- Read-only ticket check + one Purchase remote; never owns the mover so it can
-- buy even mid farm/convert. Meteor remains absolute priority.
task.spawn(function()
    while Runtime.Running do
        if Config.Enabled and Config.AutoBuyEventBees and not Runtime.MeteorPriorityActive then
            local ok, err = xpcall(Runtime.BuyNextEventBee, debug.traceback)
            if not ok then
                Runtime.EventBeeBusy = false
                reportError("EventBeeShop", err)
            end
        end
        task.wait(math.max(0.2, math.min(1, tonumber(Config.EventBeeCheckInterval) or 0.5)))
    end
end)

-- Auto treat worker: quest-independent, remote-only (no movement). Feeds the
-- lowest bee with stock treats (buys more within the 10% honey/h budget).
task.spawn(function()
    while Runtime.Running do
        if Config.Enabled and Config.AutoTreatBees and not Runtime.MeteorPriorityActive then
            local ok, err = xpcall(Runtime.TreatLowestBee, debug.traceback)
            if not ok then
                Runtime.TreatBusy = false
                reportError("TreatWorker", err)
            end
        end
        task.wait(math.max(2, tonumber(Config.TreatWorkerInterval) or 5))
    end
end)

-- RJ Gifted Farmer + Star Treat (ported from the tested standalone v4) --------
-- Mechanic (remote-spy verified): ConstructHiveCellFromEgg(x, y, "RoyalJelly", 1)
-- is exactly what the game's own Auto-Jelly loop spams; one request per roll.
-- Gated on full Mountain Top gear + Bubble Mask, honey budget capped, quest
-- reserve kept. Star Treats (100% gift) go to event bees in config order -
-- event bees can ONLY be gifted that way, and they are NEVER RJ-sacrificed.
local RJ_EVENT_TYPES = {}
for _, eventEntry in ipairs(Config.EventBeeSequence or {}) do
    RJ_EVENT_TYPES[Runtime.NormalizeEventBeeName(eventEntry.Type)] = true
end

local function rjIsEventBeeType(value)
    return RJ_EVENT_TYPES[Runtime.NormalizeEventBeeName(value)] == true
end

-- GATE CACHE: gate scan (toan bo stats depth-6 + GetDescendants Character/
-- Backpack) chay MOI LAN ROLL (~10Hz) = hot path nhat cua worker. Verdict
-- on dinh 5s; truong hop vua mua do moi thi co the tre toi 5s - chap nhan
-- duoc doi voi tan so roll.
function Runtime.RJGatePassed(quiet)
    local now = os.clock()
    if now < (Runtime.RJGateCacheUntil or 0) then
        return Runtime.RJGateCached == true
    end
    Runtime.RJGateCacheUntil = now + 5
    local owned = {}
    local visited = {}
    local function scan(value, depth)
        if type(value) ~= "table" or visited[value] or depth > 6 then return end
        visited[value] = true
        for key, child in pairs(value) do
            if type(key) == "string" then owned[key] = true end
            if type(child) == "string" then owned[child] = true end
            if type(child) == "table" then scan(child, depth + 1) end
        end
    end
    scan(getStats(false), 0)
    -- ipairs stops at the first nil, so a hole here would silently skip the
    -- Backpack whenever the character is dead/respawning. Build it dense.
    local containers = {}
    if Player.Character then table.insert(containers, Player.Character) end
    local backpack = Player:FindFirstChildOfClass("Backpack")
    if backpack then table.insert(containers, backpack) end
    for _, container in ipairs(containers) do
        if container then
            for _, object in ipairs(container:GetDescendants()) do
                if object:IsA("Tool") or object:IsA("Accessory") then
                    owned[object.Name] = true
                end
            end
        end
    end
    -- Every line needs one owned item: mask, belt, boots, collector, hive.
    local gateLines = {
        {"Bubble Mask", "Diamond Mask"},
        {"Mondo Belt Bag", "Honeycomb Belt", "Petal Belt", "Coconut Belt"},
        {"Beekeeper's Boots", "Coconut Clogs", "Gummy Boots"},
        {"Porcelain Dipper", "Petal Wand", "Tide Popper"},
        {"Porcelain Port-O-Hive", "Coconut Canister"},
    }
    for _, line in ipairs(gateLines) do
        local satisfied = false
        for _, itemName in ipairs(line) do
            if owned[itemName] then satisfied = true break end
        end
        if not satisfied then
            Runtime.RJGateCached = false
            if not quiet and Runtime.RJLastGateReport ~= table.concat(line, "/") then
                Runtime.RJLastGateReport = table.concat(line, "/")
                setStatus("RJ Gifted gate", "Missing one of: " .. table.concat(line, " / "))
            end
            return false
        end
    end
    Runtime.RJGateCached = true
    return true
end

local function rjDiscoverPackage()
    local shops = workspace:FindFirstChild("Shops")
    if shops then
        for _, shop in ipairs(shops:GetDescendants()) do
            if shop:IsA("BasePart") or shop:IsA("Model") then
                local itemName = string.lower(tostring(shop.Name)):gsub("%s", "")
                if itemName == "royaljelly" or itemName == "royaljellyshop" then
                    local itemType = shop:FindFirstChild("ItemType")
                    local itemCategory = shop:FindFirstChild("ItemCategory")
                    if itemType and itemCategory and itemType:IsA("ValueBase") and itemCategory:IsA("ValueBase") then
                        return {Category = tostring(itemCategory.Value), Type = tostring(itemType.Value)}
                    end
                end
            end
        end
    end
    return {Category = "Eggs", Type = "RoyalJelly"}
end

local function rjBuy()
    if Runtime.RJStock >= (tonumber(Config.RJMinStock) or 20) + (tonumber(Config.RJQuestReserve) or 5) then return end
    if Runtime.RJHoneySpent >= (tonumber(Config.RJShopHoneyBudget) or 5e9) then
        if Runtime.RJStopReason == "" then
            Runtime.RJStopReason = "budget"
            setStatus("RJ Gifted", string.format("Honey budget spent (%s) - rolling stops",
                formatNumber(Runtime.RJHoneySpent)))
        end
        return
    end
    local honey = liveCoreValue("Honey")
    if honey and honey <= 1000000 then
        setStatus("RJ Gifted", "Honey too low for RJ purchase - farming")
        return
    end
    local package = rjDiscoverPackage()
    -- Verify the purchase by the REAL inventory delta (a fired RemoteEvent says
    -- nothing about whether the server accepted it), and count honey with a
    -- per-jelly floor: honey keeps GROWING while we wait, so a naive
    -- before/after read undercounts and silently blows the budget.
    getStats(true)
    local beforeRJ = rawEggCount("RoyalJelly")
    local totalBought, totalSpent = 0, 0
    for _, amount in ipairs({tonumber(Config.RJBuyChunk) or 100, 10, 1}) do
        local roundHoney = liveCoreValue("Honey") or 0
        local ok = remoteCall("ItemPackageEvent", "Purchase",
            {Category = package.Category, Type = package.Type, Amount = amount})
        if not ok then
            task.wait(0.2)
            continue
        end
        task.wait(0.6)
        getStats(true)
        local bought = math.max(0, rawEggCount("RoyalJelly") - beforeRJ - totalBought)
        local measured = math.max(0, roundHoney - (liveCoreValue("Honey") or roundHoney))
        if bought > 0 then
            if measured > 0 then
                -- Learn the real unit cost whenever the window shows a net drop.
                Runtime.RJUnitCost = measured / bought
            end
            totalBought += bought
            -- Unit-cost fallback: neu cua so khong hien net drop (honey van
            -- tang vi farming song song) thi van TRANG KHOAN theo gia uc
            -- luong thay vi 0 - nguoc lai RJShopHoneyBudget khong bao gio
            -- chay, mua vinh vien vuot ngan sach.
            totalSpent += math.max(measured, bought * (Runtime.RJUnitCost
                or tonumber(Config.RJUnitCostFallback) or 10000))
            -- Confirmed: stop climbing down the ladder.
            break
        end
        -- Fire accepted but stock did not move: the server denied this amount
        -- (usually honey < chunk price) - fall through to the next smaller one.
    end
    if totalBought > 0 then
        Runtime.RJHoneySpent += totalSpent
        Runtime.RJStock += totalBought
        setStatus("RJ Gifted", string.format("Bought %d RJ | budget %s/%s",
            totalBought, formatNumber(Runtime.RJHoneySpent), formatNumber(Config.RJShopHoneyBudget or 5e9)))
    else
        setStatus("RJ Gifted", "Purchase not confirmed - retrying later")
        Runtime.RJNextBuy = os.clock() + 15
    end
end

local function rjSeedGiftedTypes()
    for _, cell in ipairs(hiveBeeCells()) do
        if cell.Gifted and not Runtime.RJGiftedTypes[cell.Type] then
            Runtime.RJGiftedTypes[cell.Type] = true
            Runtime.RJGiftedCount += 1
        end
    end
end

local function rjPickSacrifice()
    -- Pin cua Blue loop: sac cell nay ghi de con ong blue vua tim duoc.
    local pinnedKey = nil
    local pinned = Runtime.BlueJellyCell
    if pinned and pinned.Parent then
        local px, py = pinned.Name:match("^C(%d+),(%d+)$")
        pinnedKey = px and (px .. "," .. py) or nil
    end
    local cells = hiveBeeCells()
    local byKey = {}
    local commonFallback, anyFallback, duplicateGifted
    for _, cell in ipairs(cells) do
        byKey[cell.X .. "," .. cell.Y] = cell
        local isPinned = pinnedKey ~= nil and (cell.X .. "," .. cell.Y) == pinnedKey
        -- Event bees are NEVER sacrificed: they are only replaceable with money
        -- (tickets) and are the Star Treat targets.
        if rjIsEventBeeType(cell.Type) or isPinned then continue end
        if cell.Locked then continue end
        if not cell.Gifted then
            anyFallback = anyFallback or cell
            if Runtime.IsCommonBeeType(cell.Type) then
                commonFallback = commonFallback or cell
            end
        elseif Runtime.RJGiftedTypes[cell.Type] then
            duplicateGifted = duplicateGifted or cell
        end
    end
    if Runtime.RHSacrificeKey and byKey[Runtime.RHSacrificeKey]
        and Runtime.RHSacrificeKey ~= pinnedKey then
        local current = byKey[Runtime.RHSacrificeKey]
        if not rjIsEventBeeType(current.Type) and not current.Locked
            and (not current.Gifted or Runtime.RJGiftedTypes[current.Type]) then
            return current
        end
    end
    local chosen = commonFallback or anyFallback or duplicateGifted
    if chosen then Runtime.RHSacrificeKey = chosen.X .. "," .. chosen.Y end
    return chosen
end

function Runtime.RJRollStep()
    if Runtime.MeteorPriorityActive then return "yield" end
    local target = tonumber(Config.RJTargetGiftedTypes) or 15
    if Runtime.RJGiftedCount >= target then
        if Runtime.RJStopReason == "" then
            Runtime.RJStopReason = "target"
            setStatus("RJ Gifted", string.format("Target reached: %d gifted types", Runtime.RJGiftedCount))
        end
        return "done"
    end
    if not Runtime.RJGatePassed() then
        -- Cheap local scan (cached stats + backpack): re-check quickly so the
        -- roll loop starts within seconds of the last gear item landing.
        task.wait(10)
        return "wait"
    end
    if not Runtime.RJGateWasActive then
        -- Gate just flipped on: the basic-upgrader and quest jelly consume the
        -- SAME stash - re-anchor the shared counter to the real inventory.
        Runtime.RJGateWasActive = true
        getStats(true)
        Runtime.RJStock = rawEggCount("RoyalJelly")
    end
    -- Reuse the live sacrifice cell across rolls: a full hive rescan per roll
    -- (rjPickSacrifice) at 30+ rolls/second was the hottest scan in the script.
    -- The instance read below (GiftedCell/CellType/Locked) is O(1).
    local sacrifice
    local cached = Runtime.RHSacrificeInstance
    if cached and cached.Parent and not cached:FindFirstChild("GiftedCell") then
        local locked = cached:FindFirstChild("CellLocked")
        if not (locked and locked:IsA("ValueBase") and locked.Value == true) then
            local x, y = cached.Name:match("^C(%d+),(%d+)$")
            if x then
                sacrifice = {X = tonumber(x), Y = tonumber(y), Instance = cached}
            end
        end
    end
    if not sacrifice then
        sacrifice = rjPickSacrifice()
        Runtime.RHSacrificeInstance = sacrifice and sacrifice.Instance or nil
    end
    if not sacrifice then
        setStatus("RJ Gifted", "No sacrifice cell available")
        task.wait(10)
        return "wait"
    end
    if os.clock() >= (Runtime.RJNextBuy or 0)
        and Runtime.RJStock <= (tonumber(Config.RJQuestReserve) or 5) + (tonumber(Config.RJMinStock) or 20) then
        rjBuy()
    end
    if Runtime.RJStock <= (tonumber(Config.RJQuestReserve) or 5) then
        if Runtime.RJStopReason == "budget" then return "done" end
        setStatus("RJ Gifted", "Waiting for honey to buy more RJ")
        task.wait(5)
        return "wait"
    end
    local ok = remoteCall("ConstructHiveCellFromEgg", sacrifice.X, sacrifice.Y, "RoyalJelly", 1)
    if not ok then
        -- Fire rejected: do not burn the counter on a phantom roll - re-sync
        -- from the live inventory and back off briefly. min() keeps any
        -- concurrent decrement from another worker from being clobbered.
        Runtime.RJStock = math.min(Runtime.RJStock, rawEggCount("RoyalJelly"))
        Runtime.RJNextBuy = os.clock() + 10
        task.wait(1)
        return "wait"
    end
    Runtime.RJStock -= 1
    Runtime.RJRollsSinceSync += 1
    Runtime.RJRollsThisCell += 1
    Runtime.RJRollsTotal += 1
    task.wait(math.max(0.01, tonumber(Config.RJRollDelay) or 0.03))
    -- Direct instance read instead of a full hive rescan: GiftedCell appearing
    -- (and the new CellType) is the entire result we need.
    local sacInstance = sacrifice.Instance
    if sacInstance and sacInstance.Parent then
        local cellType = sacInstance:FindFirstChild("CellType") or sacInstance:FindFirstChild("BeeType")
        local freshType = cellType and cellType:IsA("ValueBase") and tostring(cellType.Value) or sacrifice.Type
        if sacInstance:FindFirstChild("GiftedCell") then
            if not freshType then
                -- Rare: gifted flag without a readable CellType (the cached
                -- instance path carries no Type) - one full scan registers it.
                rjSeedGiftedTypes()
                Runtime.RHSacrificeKey = nil
                Runtime.RHSacrificeInstance = nil
                setStatus("RJ Gifted", "New gifted bee registered (full rescan)")
            elseif not Runtime.RJGiftedTypes[freshType] then
                Runtime.RJGiftedTypes[freshType] = true
                Runtime.RJGiftedCount += 1
                Runtime.RHSacrificeKey = nil
                Runtime.RHSacrificeInstance = nil
                setStatus("RJ Gifted", string.format("*** NEW GIFTED TYPE: %s (%d/%d) | %d rolls ***",
                    freshType, Runtime.RJGiftedCount, target, Runtime.RJRollsThisCell))
            else
                setStatus("RJ Gifted", string.format("Gifted duplicate %s after %d rolls - same cell",
                    freshType, Runtime.RJRollsThisCell))
            end
            Runtime.RJRollsThisCell = 0
        elseif Runtime.RJRollsSinceSync >= (tonumber(Config.RJStockResyncEvery) or 25) then
            Runtime.RJRollsSinceSync = 0
            -- Off-thread refresh; the defer writes the corrected count back.
            -- min() so a decrement landing during the yield window survives.
            task.defer(function()
                getStats(true)
                Runtime.RJStock = math.min(Runtime.RJStock, rawEggCount("RoyalJelly"))
            end)
        end
    end
    return "rolling"
end

-- Star Treat worker step: first non-gifted event bee in config order gets
-- star treats until gifted; keeps going through the whole list - never stops
-- early while star treats remain and a target is missing.
local function starTreatPendingCount(cells)
    cells = cells or hiveBeeCells()
    local pending = 0
    for _, beeName in ipairs(Config.StarTreatOrder or {"Vicious", "Tabby", "Photon", "Cobalt", "Crimson"}) do
        local wanted = Runtime.NormalizeEventBeeName(beeName)
        for _, cell in ipairs(cells) do
            if not cell.Locked and (cell.Normalized or Runtime.NormalizeEventBeeName(cell.Type)) == wanted and not cell.Gifted then
                pending += 1
                break
            end
        end
    end
    return pending
end

-- Buy one Star Treat from the Ticket Tent with tickets. The package is read
-- from the replicated shop item (ItemType/ItemCategory StringValues, same as
-- every other shop) so the real Category/Type is used instead of a guess.
-- SCOPED stock lookup (thay deepFindNumber doc loi): deep-find bat ky leaf
-- "StarTreat" deu bat ca LUOT TIEU THU trong subtree Totals/Used/Spent/History
-- -> false unconfirmed vinh vien (gift stall) / re-purchase. Doc stats.Treats
-- truoc, deep-scan co exclusion nhu questTreatStock.
local function starTreatStock(stats)
    if type(stats) ~= "table" then return 0 end
    local treats = type(stats.Treats) == "table" and tonumber(stats.Treats.StarTreat) or nil
    if treats then return math.floor(treats) end
    local found
    local visited = {}
    local function scan(value, depth)
        if found or type(value) ~= "table" or visited[value] or depth > 4 then return end
        visited[value] = true
        for k, child in pairs(value) do
            if k == "StarTreat" and tonumber(child) then found = tonumber(child) return end
            local lowered = string.lower(tostring(k))
            if type(child) == "table"
                and not (lowered:find("total", 1, true) or lowered:find("used", 1, true)
                    or lowered:find("spent", 1, true) or lowered:find("history", 1, true)) then
                scan(child, depth + 1)
            end
        end
    end
    scan(stats, 0)
    return math.floor(found or 0)
end

-- Force-refresh bypass MinInterval: cac worker khac refresh lien tuc nen
-- getStats(true) thuong bo qua -> doc nhan ban PRE-purchase/gift = false
-- unconfirmed. Zero con tro truoc khi doc la cach ep refresh that.
local function forceFreshStats()
    Runtime.LastStatsRefresh = 0
    return getStats(true)
end

local function buyStarTreat()
    local package
    local shops = workspace:FindFirstChild("Shops")
    if shops then
        for _, shop in ipairs(shops:GetDescendants()) do
            if shop:IsA("BasePart") or shop:IsA("Model") then
                if Runtime.NormalizeEventBeeName(shop.Name) == "startreat" then
                    local itemType = shop:FindFirstChild("ItemType")
                    local itemCategory = shop:FindFirstChild("ItemCategory")
                    if itemType and itemCategory and itemType:IsA("ValueBase") and itemCategory:IsA("ValueBase") then
                        package = {Category = tostring(itemCategory.Value), Type = tostring(itemType.Value)}
                    end
                    break
                end
            end
        end
    end
    package = package or {Category = "Eggs", Type = "StarTreat"}
    local before = starTreatStock(forceFreshStats())
    local ok = remoteCall("ItemPackageEvent", "Purchase",
        {Category = package.Category, Type = package.Type, Amount = 1})
    if ok then
        task.wait(0.6)
        -- Confirmed by the real stock delta: a fired-but-denied purchase must
        -- not report success (the caller would burn the next pass on nothing).
        if starTreatStock(forceFreshStats()) > before then
            setStatus("Star Treat", "Bought Star Treat from Ticket Tent")
            return true
        end
    end
    Runtime.StarTreatRetryAt = os.clock() + 30
    setStatus("Star Treat", string.format("Star Treat purchase failed (%s/%s) - retry in 30s",
        tostring(package.Category), tostring(package.Type)))
    return false
end

function Runtime.StarTreatStep()
    if not Config.AutoStarTreat then return "off" end
    if os.clock() < (Runtime.StarTreatRetryAt or 0) then return "cooldown" end
    -- ONE hive scan per pass, shared by the pending check and the gifting loop.
    local cells = hiveBeeCells()
    -- Nothing to gift: stay SILENT so this worker never overwrites the status
    -- of active systems (farm/RJ/treat).
    if starTreatPendingCount(cells) <= 0 then return "done" end
    local stats = getStats(false)
    local starTreats = starTreatStock(stats)
    if starTreats <= 0 then
        -- Empty stock: Mother Bear quests deliver them passively, but spare
        -- tickets can buy one right away once the bee-egg queue is finished
        -- (bees outrank gifting for tickets).
        local pending = starTreatPendingCount(cells)
        if pending > 0 and Config.AutoBuyStarTreat
            and (type(Runtime.NextEventBee) ~= "function" or Runtime.NextEventBee(false) == nil) then
            local tickets = Runtime.TicketCount(stats)
            local cost = math.max(1, tonumber(Config.StarTreatTicketCost) or 1000)
            if tickets >= cost then
                if buyStarTreat() then
                    task.wait(1.5)
                    return "bought"
                end
                return "wait"
            end
            setStatusBackground("Star Treat", string.format("Saving tickets: %s/%s (%d event bee(s) waiting)",
                formatNumber(tickets), formatNumber(cost), pending))
        elseif pending > 0 then
            setStatusBackground("Star Treat", "No Star Treat - waiting for Mother Bear quest rewards")
        end
        return "wait"
    end
    for _, beeName in ipairs(Config.StarTreatOrder or {"Vicious", "Tabby", "Photon", "Cobalt", "Crimson"}) do
        local wanted = Runtime.NormalizeEventBeeName(beeName)
        for _, cell in ipairs(cells) do
            if not cell.Locked and (cell.Normalized or Runtime.NormalizeEventBeeName(cell.Type)) == wanted and not cell.Gifted then
                setStatus("Star Treat", string.format("Using on %s (%d,%d) | stock %d",
                    cell.Type, cell.X, cell.Y, starTreats))
                -- Baseline FRESH ngay truoc khi fire (B2): cached stock gap
                -- nua vong worker khac = false unconfirmed → 30s backoff moi pass.
                starTreats = starTreatStock(forceFreshStats())
                if starTreats <= 0 then return "wait" end
                local ok = remoteCall("ConstructHiveCellFromEgg", cell.X, cell.Y, "StarTreat", 1)
                if ok then
                    task.wait(1)
                    -- Confirm consumption by the REAL stock delta: a fired
                    -- RemoteEvent says nothing about server-side acceptance,
                    -- and an unconfirmed loop would spam every 3s pass.
                    local fresh = starTreatStock(forceFreshStats())
                    if fresh >= starTreats then
                        Runtime.StarTreatRetryAt = os.clock() + 30
                        setStatus("Star Treat", "StarTreat use not confirmed - retry in 30s")
                        return "unconfirmed"
                    end
                    Runtime.StarTreatsUsed += 1
                    -- Direct instance read for the gifted confirmation.
                    if cell.Instance and cell.Instance.Parent
                        and cell.Instance:FindFirstChild("GiftedCell") then
                        setStatus("Star Treat", string.format("*** %s is now GIFTED ***", cell.Type))
                    end
                    return "used"
                end
                -- Wrong remote signature or transport failure: back off so the
                -- worker never spams rejected calls.
                Runtime.StarTreatRetryAt = os.clock() + 30
                setStatus("Star Treat", "Remote rejected StarTreat - retry in 30s")
                return "reject"
            end
        end
    end
    return "done" -- all event bees gifted (or none owned): silent
end

-- Auto RJ on NON-GIFTED BASIC bees only: Royal Jelly never rolls commons, so
-- every use upgrades a Basic into a Rare+ roll (1/250 gifts it). Basics carry
-- no useful token, other commons keep theirs. Quest jelly keeps its reserve;
-- when stock runs short the worker stands down (other work continues) and
-- re-checks every 60s; the RJ Gifted Farmer takes over once its gate passes.
function Runtime.RJUpgradeBasicStep()
    if Runtime.MeteorPriorityActive then return end
    -- Hand-off: once the RJ Gifted Farmer is gated in, it owns all RJ spending.
    if Config.AutoRJGiftedFarm and os.clock() >= (Runtime.RJGateCheckAt or 0) then
        Runtime.RJGateCheckAt = os.clock() + 120
        Runtime.RJGateActive = Runtime.RJGatePassed(true)
    end
    if Config.AutoRJGiftedFarm and Runtime.RJGateActive then return end
    -- ONE shared pool with the RJ farmer and quest jelly: two independent
    -- counters drifted apart (double-spend) during the 120s gate-check window.
    local reserve = math.max(1, tonumber(Config.RJQuestReserve) or 5)
        + Runtime.MaterialCraftReserve("RoyalJelly")
    if Runtime.RJStock <= reserve or (Runtime.RJUpgradeSyncs or 0) >= 20 then
        Runtime.RJUpgradeSyncs = 0
        getStats(true)
        local real = rawEggCount("RoyalJelly")
        if Runtime.RJStock <= reserve then
            -- RE-SEED khi counter da chet o duoi reserve: min()-only khong bao
            -- gio hoi phuc counter bi seed sai truoc khi stats replicate ->
            -- RJ upgrade dung vien ca session. Blocking refresh o tren da gioi
            -- han cua so concurrent-decrement.
            Runtime.RJStock = real
        else
            Runtime.RJStock = math.min(Runtime.RJStock, real)
        end
    end
    if Runtime.RJStock <= reserve then
        -- Not enough above the quest reserve: stand down, remember, re-check.
        Runtime.RJUpgradeRetryAt = os.clock() + 30
        return
    end
    for _, cell in ipairs(hiveBeeCells()) do
        -- SKIP cell Blue loop dang ghim (BlueJellyCell): roll vao day ghi de
        -- con ong blue vua tim duoc = mat RJ + mat find.
        local pinned = Runtime.BlueJellyCell
        local cellKey = cell.X .. "," .. cell.Y
        local pinnedKey = nil
        if pinned and pinned.Parent then
            local px, py = pinned.Name:match("^C(%d+),(%d+)$")
            pinnedKey = px and (px .. "," .. py) or nil
        end
        if not cell.Locked and not cell.Gifted and cellKey ~= pinnedKey
            and (cell.Normalized or Runtime.NormalizeEventBeeName(cell.Type)) == "basic" then
            local ok = remoteCall("ConstructHiveCellFromEgg", cell.X, cell.Y, "RoyalJelly", 1)
            if ok then
                Runtime.RJStock -= 1
                Runtime.RJUpgradeSyncs = (Runtime.RJUpgradeSyncs or 0) + 1
                setStatus("RJ upgrade", string.format("Royal Jelly on %s (%d,%d) | stock %d",
                    cell.Type, cell.X, cell.Y, Runtime.RJStock))
            end
            task.wait(0.3)
            return
        end
    end
    -- No non-gifted Basic left: STOP entirely (per request). A script restart
    -- re-arms the worker.
    Runtime.RJUpgradeExhausted = true
    setStatus("RJ upgrade", "No non-gifted Basic bee left - stopped")
    warn("[BSS Kaitun] RJ upgrade stopped: no non-gifted Basic bees in hive")
end

-- Two dedicated workers: the RJ roll loop keeps the tested standalone pace
-- (one request per roll, tiny yield), while Star Treat fires at most once per
-- 3s pass. Both yield to Meteor immediately and never stop until done.
task.spawn(function()
    task.wait(5) -- let bootstrap stats land first
    rjSeedGiftedTypes()
    -- Seed the local stock counter from the real inventory: an account with a
    -- full RJ stash must not trigger an immediate purchase.
    Runtime.RJStock = rawEggCount("RoyalJelly")
    while Runtime.Running do
        local result = "off"
        if Config.Enabled and not Runtime.MeteorPriorityActive and Config.AutoRJGiftedFarm then
            local ok, err = xpcall(function() result = Runtime.RJRollStep() end, debug.traceback)
            if not ok then
                reportError("RJGifted", err)
                task.wait(3)
            end
        end
        if result == "done" then
            task.wait(30)
        elseif result ~= "rolling" then
            task.wait(2)
        end
    end
end)

task.spawn(function()
    while Runtime.Running do
        if Config.Enabled and not Runtime.MeteorPriorityActive then
            local ok, err = xpcall(Runtime.StarTreatStep, debug.traceback)
            if not ok then reportError("StarTreat", err) end
        end
        task.wait(3)
    end
end)

-- Quest feed/jelly worker: the instant tasks are remote-only, so they run
-- OFF-THREAD - the farm mover never pauses for inventory checks. Uses cached
-- stats (no blocking remote per pass); over-reading stock is harmless because
-- the server caps consumption to what is actually owned. Remembered deficits
-- (missing food) unlock EARLY the moment enough food arrives from farming.
task.spawn(function()
    while Runtime.Running do
        if Config.Enabled and Config.AutoQuest and not Runtime.MeteorPriorityActive then
            -- Light pacing: at most ONE feed/jelly use per interval, so Mother
            -- progresses steadily while field quests and farming dominate.
            local interval = math.max(3, tonumber(Config.MotherFeedInterval) or 10)
            if os.clock() >= (Runtime.LastMotherFeedAt or 0) + interval then
                local ok, err = xpcall(function()
                    local objectives = incompleteQuestObjectives(false)
                    local retryAt = Runtime.QuestFeedRetryAt or {}
                    local deficitMap = Runtime.QuestFeedDeficit or {}
                    -- Deficits of tasks no longer in the quest list (turned in)
                    -- are pruned.
                    local seen = {}
                    for _, objective in ipairs(objectives) do
                        seen[tostring(objective.Quest) .. "|" .. tostring(objective.Description)] = true
                    end
                    for key in pairs(deficitMap) do
                        if not seen[key] then deficitMap[key] = nil end
                    end
                    -- Same prune for retry cooldowns of turned-in quests.
                    for key in pairs(retryAt) do
                        if not seen[key] then retryAt[key] = nil end
                    end
                    local now = os.clock()
                    for _, objective in ipairs(objectives) do
                        local kind = Runtime.QuestTaskKind(objective)
                        local taskKey = tostring(objective.Quest) .. "|" .. tostring(objective.Description)
                        if now >= (retryAt[taskKey] or 0) then
                            if kind == "jelly" and Runtime.UseQuestRoyalJelly(objective) then
                                Runtime.LastMotherFeedAt = os.clock()
                                return
                            end
                            if kind == "treat" and Runtime.FeedQuestTreats(objective) then
                                Runtime.LastMotherFeedAt = os.clock()
                                return
                            end
                        elseif deficitMap[taskKey] then
                            -- Food arrived while farming: clear the cooldown so the
                            -- next pass feeds exactly the missing amount. FRESH
                            -- stats read (single-flight + worker cadence caps the
                            -- cost): a stale cache used to keep the unlock blind
                            -- for seconds after the food actually landed.
                            local deficit = deficitMap[taskKey]
                            if questTreatStock(deficit.TreatKey, MaterialSystem.Stats(true))
                                > Runtime.MaterialCraftReserve(deficit.TreatKey) then
                                Runtime.QuestFeedRetryAt[taskKey] = nil
                            end
                        end
                    end
                end, debug.traceback)
                if not ok then
                    Runtime.QuestFeedBusy = false
                    reportError("QuestFeed", err)
                end
            end
        end
        task.wait(5)
    end
end)

-- Auto RJ on Basic bees: one use per pass, stands down politely when the
-- stock is needed for quests or the RJ Gifted Farmer takes over. Stops when
-- the hive has no non-gifted Basic bee left, but a cheap local hive scan
-- every 5s re-arms it the moment a newly hatched Basic appears.
task.spawn(function()
    while Runtime.Running do
        if Runtime.RJUpgradeExhausted then
            -- Cheap detection pass (workspace only, zero remotes).
            for _, cell in ipairs(hiveBeeCells()) do
                if not cell.Locked and not cell.Gifted
                    and (cell.Normalized or Runtime.NormalizeEventBeeName(cell.Type)) == "basic" then
                    Runtime.RJUpgradeExhausted = false
                    Runtime.RJUpgradeRetryAt = 0
                    break
                end
            end
        elseif Config.Enabled and Config.AutoRJUpgradeBasic
            and not Runtime.MeteorPriorityActive
            and os.clock() >= (Runtime.RJUpgradeRetryAt or 0) then
            local ok, err = xpcall(Runtime.RJUpgradeBasicStep, debug.traceback)
            if not ok then reportError("RJUpgrade", err) end
        end
        task.wait(0.5)
    end
end)

-- AUTO PLANTER -----------------------------------------------------------------
-- Independent of the material farm: keeps up to 3 planters (the game's cap)
-- growing in plan-worthy fields, harvests at full growth (drops only pay out
-- while growth advances; ~2h for a Plastic Planter, 1h for Paper), then
-- replants. Planter type/nectar facts: one planter per type AND per field, the
-- nectar harvested is decided by the FIELD, and planters return to the
-- inventory after harvest (they are permanent items).
function Runtime.PlanterCycleStep()
    if not Config.Enabled or Runtime.MeteorPriorityActive then return "yield" end
    if Runtime.PlanterBusy then return "yield" end -- material planter mover owns movement
    local stats = MaterialSystem.Stats(false)
    local active = MaterialSystem.PlanterData()

    -- 1) Harvest DUE planters: growth at/over threshold AND the per-planter
    -- cadence elapsed. Remote-first (no tween): the collect remote is one-way
    -- so confirmation = the planter vanishing from LocalPlanters; walking is
    -- the escalation path, and only there are the field tokens sweepable.
    local nowClock = os.clock()
    Runtime.PlanterHarvestedAt = Runtime.PlanterHarvestedAt or {}
    Runtime.PlanterRemoteFails = Runtime.PlanterRemoteFails or {}
    Runtime.PlanterBackoffUntil = Runtime.PlanterBackoffUntil or {}
    for _, data in ipairs(active) do
        local progress = MaterialSystem.PlanterProgress(data)
        if progress and progress >= (tonumber(Config.PlanterHarvestPercent) or 0.98) then
            local id = tostring(data.ActorID)
            if nowClock >= (Runtime.PlanterHarvestedAt[id] or 0)
                + math.max(0, tonumber(Config.PlanterHarvestInterval) or 7200)
                and nowClock >= (Runtime.PlanterBackoffUntil[id] or 0) then
                local position = typeof(data.Pos) == "Vector3" and data.Pos or objectPosition(data.PotModel)
                local field = position and flowerFieldAtPosition(position + Vector3.new(0, 4, 0), 8) or nil
                Runtime.PlanterBusy = true
                setStatus("Planter", string.format("Harvest %s @ %s (%d%% grown)",
                    MaterialSystem.PlanterName(data), field and field.Name or "?",
                    math.floor(progress * 100 + 0.5)))
                local gone = function()
                    local fresh = MaterialSystem.PlanterData()
                    -- An EMPTY read is inconclusive (module/upvalue hiccup):
                    -- treating it as "vanished" would record a phantom harvest.
                    if #fresh == 0 then return false end
                    for _, entry in ipairs(fresh) do
                        if tostring(entry.ActorID) == id then return false end
                    end
                    return true
                end
                local ok = false
                if Config.PlanterRemoteHarvest ~= false then
                    for _ = 1, math.max(1, tonumber(Config.PlanterRemoteRetries) or 2) do
                        remoteCall("PlanterModelCollect", data.ActorID)
                        task.wait(1.5)
                        if gone() then
                            ok = true
                            break
                        end
                        Runtime.PlanterRemoteFails[id] = (Runtime.PlanterRemoteFails[id] or 0) + 1
                    end
                end
                if not ok then
                    -- Server likely validated proximity: walk over ONCE and
                    -- tap on site - the drops land nearby, so sweep them too.
                    if Runtime.Converting then
                        Runtime.PlanterBusy = false
                        return "idle"
                    end
                    if position then
                        tweenTo(CFrame.new(position + Vector3.new(0, 3, 0)), Config.TweenSpeed, "Planter")
                        remoteCall("PlanterModelCollect", data.ActorID)
                        task.wait(1.5)
                        ok = gone()
                        if ok then sweepTokens(3, "PlanterDrop") end
                    end
                end
                if ok then
                    Runtime.PlanterHarvests += 1
                    Runtime.PlanterHarvestedAt[id] = nowClock
                    Runtime.PlanterRemoteFails[id] = nil
                    Runtime.PlanterBackoffUntil[id] = nil
                else
                    -- Backoff so a wedged planter cannot retry every 30s and
                    -- yank the character cross-map forever (5min -> 1h cap).
                    Runtime.PlanterBackoffUntil[id] = nowClock
                        + math.min(300 * math.max(1, Runtime.PlanterRemoteFails[id] or 1), 3600)
                end
                Runtime.PlanterBusy = false
                return ok and "harvested" or "harvest-failed"
            end
        end
    end
    -- Prune state for planters that no longer exist (ActorIDs rotate per plant).
    local liveIds = {}
    for _, data in ipairs(active) do liveIds[tostring(data.ActorID)] = true end
    for mapName in pairs({PlanterHarvestedAt = true, PlanterRemoteFails = true, PlanterBackoffUntil = true}) do
        for key in pairs(Runtime[mapName] or {}) do
            if not liveIds[key] then Runtime[mapName][key] = nil end
        end
    end

    -- 2) Fill the free slots: walk the plan in order; field unlock comes from
    -- the game's own FIELD_REQUIREMENTS (the plan's order is nectar priority,
    -- not bee gates). A rejected plant falls through to the NEXT candidate
    -- field instead of parking the whole plan on one head-of-line failure.
    local usable = #active
    local occupied = {}
    for _, data in ipairs(active) do
        local position = typeof(data.Pos) == "Vector3" and data.Pos or objectPosition(data.PotModel)
        local field = position and flowerFieldAtPosition(position + Vector3.new(0, 4, 0), 8) or nil
        if field then occupied[field.Name] = true end
    end
    if usable >= 3 then return "full" end
    local attempts, failed = 0, false
    for _, entry in ipairs(Config.PlanterFieldPlan or {}) do
        local fieldName = type(entry) == "table" and tostring(entry.Field) or tostring(entry)
        if not occupied[fieldName] and fieldUnlocked(fieldName) then
            local field = findField(fieldName)
            local point = field and fieldPoint(field) or nil
            local planterName = point and MaterialSystem.ChoosePlanter(stats, active) or nil
            if point and planterName then
                attempts += 1
                Runtime.PlanterBusy = true
                setStatus("Planter", string.format("Plant %s @ %s (%d/3 active)",
                    planterName, fieldName, math.min(usable + 1, 3)))
                -- The material mover may have planted here: re-verify the
                -- field is still free before firing (no walk to wait out).
                local stillFree = true
                for _, data in ipairs(MaterialSystem.PlanterData()) do
                    local pos = typeof(data.Pos) == "Vector3" and data.Pos or objectPosition(data.PotModel)
                    local fld = pos and flowerFieldAtPosition(pos + Vector3.new(0, 4, 0), 8) or nil
                    if fld and fld.Name == fieldName then stillFree = false break end
                end
                if stillFree and not Runtime.Converting then
                    -- Blink-plant first; walk-and-fire only as fallback.
                    local planted = Runtime.PlantAt(point, planterName)
                    if not planted then
                        tweenTo(CFrame.new(point), Config.TweenSpeed, "Planter")
                        task.wait(0.35)
                        -- Transport-ok is NOT planted: confirm a new ActorID
                        -- appears (same proof as PlantAt) before reporting success.
                        local beforeIds = {}
                        for _, data in ipairs(MaterialSystem.PlanterData()) do beforeIds[data.ActorID] = true end
                        remoteCall("PlayerActivesCommand", {Name = planterName})
                        local confirmDeadline = os.clock() + 1.5
                        while os.clock() < confirmDeadline and Runtime.Running do
                            task.wait(0.1)
                            for _, data in ipairs(MaterialSystem.PlanterData()) do
                                if not beforeIds[data.ActorID] then
                                    planted = true
                                    break
                                end
                            end
                            if planted then break end
                        end
                    end
                    Runtime.PlanterBusy = false
                    if planted then
                        task.wait(0.5)
                        return "planted"
                    end
                    failed = true
                    if attempts >= 2 then break end
                    continue
                end
                Runtime.PlanterBusy = false
            end
        end
    end
    if failed then return "plant-failed" end
    return "idle"
end

task.spawn(function()
    task.wait(10) -- let LocalPlanters load and bootstrap stats land first
    while Runtime.Running do
        if Config.Enabled and Config.AutoPlanters and not Runtime.PlanterBusy
            and not Runtime.Converting and not Runtime.ViciousClaimBusy
            and not Runtime.ViciousBusy and not Runtime.Digging and not Runtime.QuestFarming
            and not Runtime.BossBusy and not Runtime.HoneystormBusy and not Runtime.PuffshroomBusy
            and Runtime.MovementOwner == nil
            and os.clock() >= (Runtime.PlanterScanAt or 0) then
            local ok, result = xpcall(Runtime.PlanterCycleStep, debug.traceback)
            if not ok then
                reportError("PlanterCycle", result)
                -- The step may have died between setting and clearing its busy
                -- flag; clear it here or the worker blocks forever.
                Runtime.PlanterBusy = false
                Runtime.PlanterScanAt = os.clock() + (tonumber(Config.PlanterRescanInterval) or 30)
            elseif result == "harvested" or result == "planted" then
                -- An action just landed: re-check quickly so the remaining
                -- slots/harvests fill without waiting a full scan cycle.
                Runtime.PlanterScanAt = os.clock() + 5
            else
                Runtime.PlanterScanAt = os.clock() + (tonumber(Config.PlanterRescanInterval) or 30)
            end
        end
        task.wait(1)
    end
end)

-- BadgeEvent is a RemoteEvent, so claim one badge per pass. This avoids the
-- invocation-queue spam caused by firing every badge in the same frame.
task.spawn(function()
    while Runtime.Running do
        if Config.Enabled and Config.AutoClaimBadges then Runtime.ClaimNextBadge() end
        -- ClaimNextBadge already rate-limits via BadgeClaimInterval, so polling faster
        -- gains nothing; match it to cut wasted CPU loops.
        task.wait(math.max(0.5, tonumber(Config.BadgeClaimInterval) or 1.25))
    end
end)

-- Low-priority hourly rewards: Wealth Clock + free toys (Ant Pass, Blue Field
-- Booster). The clock DOES own the mover for its walk, so it stands down while
-- converting; both always yield to the Meteor supervisor.
task.spawn(function()
    while Runtime.Running do
        if Config.Enabled and not Runtime.MeteorPriorityActive then
            if Config.AutoWealthClock then
                local ok, err = xpcall(Runtime.ClaimWealthClock, debug.traceback)
                if not ok then
                    Runtime.NextWealthClockCheck = os.clock() + math.max(5, tonumber(Config.WealthClockRetryInterval) or 60)
                    reportError("WealthClock", err)
                end
            end
            if Config.AutoFreeToys then
                local ok, err = xpcall(Runtime.ClaimFreeToys, debug.traceback)
                if not ok then
                    Runtime.NextFreeToyCheck = os.clock() + 30
                    reportError("FreeToys", err)
                end
            end
            if Config.AutoMemoryMatch then
                local ok, err = xpcall(Runtime.MemoryMatchStep, debug.traceback)
                if not ok then
                    Runtime.MemoryMatchBusy = false
                    Runtime.MemoryMatchCheckAt = os.clock() + 60
                    reportError("MemoryMatch", err)
                end
            end
        end
        task.wait(math.max(1, math.min(15, tonumber(Config.WealthClockCheckInterval) or 15)))
    end
end)

-- Macro-gating for milestone entries. Declared BEFORE its first caller
-- (EnsureCollectorEquipped): a later local would compile to a nil global
-- there and the dig worker's pcall would swallow the failure silently.
local function entryEnabled(entry)
    if entry.NonMacroOnly and Config.MacroMode then return false end
    if entry.MacroOnly and not Config.MacroMode then return false end
    return true
end

-- Collector equip: after a rejoin/death the collector sits in the backpack
-- unequipped AND stats.EquippedCollector can stay stale ("Vacuum") while
-- nothing is held - trusting stats meant the equip path never re-ran and dig
-- no-oped FOREVER. Verify the tool is PHYSICALLY in the Character; if not,
-- equip directly from the Backpack (instant, client-side) with the remote as
-- fallback. DigOnce (below) does the actual collecting.
function Runtime.EnsureCollectorEquipped()
    -- Later milestones hold better collectors: keep the LAST owned match.
    local best
    for _, milestone in ipairs(Config.ProgressionMilestones or {}) do
        for _, entry in ipairs(milestone.Items or {}) do
            if entry.Category == "Collector" and entryEnabled(entry) and playerHas(entry, false) then
                best = entry
            end
        end
    end
    if not best then return false end
    local heldName = tostring(best.Item)
    local type_ = tostring(best.Type)
    local character = Player.Character
    if character then
        -- IsA("Tool") bat buoc: Accessory/Model trung ten se false-positive
        -- "dang cam" -> khong bao gio equip collector that.
        local held = character:FindFirstChild(heldName) or character:FindFirstChild(type_)
        if held and held:IsA("Tool") then
            return false -- dang cam that tren nguoi
        end
    end
    -- Instant client-side equip from the Backpack when possible.
    local backpack = Player:FindFirstChildOfClass("Backpack")
    local tool = backpack
        and (backpack:FindFirstChild(heldName) or backpack:FindFirstChild(type_))
    if tool and tool:IsA("Tool") then
        local humanoid = character and character:FindFirstChildOfClass("Humanoid")
        if humanoid then pcall(function() humanoid:EquipTool(tool) end) end
    end
    -- Remote fallback (server-side equip state) - du route client thanh cong.
    remoteCall("ItemPackageEvent", "Equip",
        {Mute = true, Category = "Collector", Type = best.Type})
    setStatus("Dig", "Equipped collector: " .. tostring(best.Item))
    return true
end

-- Dig: the game's own collect entry point is Collectors.LocalCollect.Run -
-- exactly what the tool's client scripts call on a swing (and what proven
-- scripts call for auto dig). Firing ToolCollect bare does NOT collect on
-- current BSS ("khong thay dig"), so LocalCollect is primary; the remote is
-- only a fallback for executors that cannot require the module. The collector
-- must still be HELD: EnsureCollectorEquipped verifies it physically.
function Runtime.DigOnce()
    local run = Runtime.LocalCollectRun
    if run == nil and os.clock() >= (Runtime.LocalCollectRetryAt or 0) then
        Runtime.LocalCollectRetryAt = os.clock() + 30
        local collectors = ReplicatedStorage:FindFirstChild("Collectors")
        local module = collectors and collectors:FindFirstChild("LocalCollect")
        if module then
            local ok, result = pcall(require, module)
            if ok and type(result) == "table" and type(result.Run) == "function" then
                run = result.Run
                Runtime.LocalCollectRun = run
                Runtime.LocalCollectFails = 0
            end
        end
    end
    if run then
        if pcall(run) then return true end
        -- Transient errors (respawn window) fall through to the remote for
        -- this tick; a persistently broken module is re-required after 5 fails.
        Runtime.LocalCollectFails = (Runtime.LocalCollectFails or 0) + 1
        if Runtime.LocalCollectFails >= 5 then
            Runtime.LocalCollectRun = nil
            Runtime.LocalCollectFails = 0
            Runtime.LocalCollectRetryAt = os.clock() + 30
        end
    end
    return remoteCall("ToolCollect")
end

task.spawn(function()
    while Runtime.Running do
        if Config.Enabled and Config.AutoFarm and (Runtime.Digging or Runtime.State == "Auto meteor") then
            if os.clock() >= (Runtime.NextCollectorEquipCheck or 0) then
                Runtime.NextCollectorEquipCheck = os.clock() + 5
                pcall(Runtime.EnsureCollectorEquipped)
            end
            Runtime.DigOnce()
        end
        task.wait(math.max(0.08, Config.DigInterval))
    end
end)

function Runtime.IsBlueBeeType(value)
    buildBeeTypeSets()
    local normalized = string.lower(tostring(value or "")):gsub("[^%w]", ""):gsub("bee$", "")
    return blueBeeSet[normalized] == true
end

-- Shared discovery scanner: Blue/Mythic counts chi khac nhau o predicate.
-- Mot implementation duy nhat thay vi 2 ban copy (normalize/mark/scan).
-- Tra ve nil, rawDiscovered khi stats.DiscoveredBees khong phai table.
function Runtime.ScanDiscoveredBees(refresh, isBeeType)
    local stats = getStats(refresh == true)
    local discovered = type(stats) == "table" and stats.DiscoveredBees or nil
    if type(discovered) ~= "table" then return nil, discovered end
    local found, visited = {}, {}
    local function normalize(value)
        return string.lower(tostring(value or "")):gsub("[^%w]", ""):gsub("bee$", "")
    end
    local function mark(value)
        if isBeeType(value) then found[normalize(value)] = true end
    end
    local function scan(key, value)
        if type(key) == "string" and value ~= false and value ~= 0 then mark(key) end
        if type(value) == "string" then
            mark(value)
        elseif type(value) == "table" and not visited[value] then
            visited[value] = true
            mark(value.Type or value.BeeType or value.Name)
            for childKey, child in pairs(value) do scan(childKey, child) end
        end
    end
    scan(nil, discovered)
    local count = 0
    for _ in pairs(found) do count += 1 end
    return count, found
end

function Runtime.BlueDiscoveryCount(refresh)
    local count, found = Runtime.ScanDiscoveredBees(refresh, Runtime.IsBlueBeeType)
    if not count then return 0, {} end
    return count, found
end

function Runtime.IsMythicBeeType(value)
    buildBeeTypeSets()
    local normalized = string.lower(tostring(value or "")):gsub("[^%w]", ""):gsub("bee$", "")
    return mythicBeeSet[normalized] == true
end

function Runtime.MythicDiscoveryCount(refresh)
    local count, found = Runtime.ScanDiscoveredBees(refresh, Runtime.IsMythicBeeType)
    if count then return count, found end
    -- FAIL CLOSED + diagnostic: 0 vinh vien = meteor gate + blue gate
    -- deadlock khong ai hay. Warn 1 lan de recon bong shape.
    if not Runtime.DiscoveredShapeWarned then
        Runtime.DiscoveredShapeWarned = true
        warn("[BSS Kaitun] stats.DiscoveredBees khong phai table ("
            .. typeof(found) .. ") - discovery gates fail closed")
    end
    return 0, {}
end

function Runtime.FindSafeBasicBeeCell()
    local reference = Player:FindFirstChild("Honeycomb")
    local hive = reference and reference:IsA("ObjectValue") and reference.Value
    local cells = hive and hive:FindFirstChild("Cells")
    if not cells then return nil end
    for _, cell in ipairs(cells:GetChildren()) do
        local cellType = cell:FindFirstChild("CellType") or cell:FindFirstChild("BeeType")
        local locked = cell:FindFirstChild("CellLocked")
        local x, y = cell.Name:match("^C(%d+),(%d+)$")
        -- Normalized compare: the replicated CellType spelling has varied
        -- ("BasicBee"/"Basic Bee"/"Basic") and a hard-coded string would stall
        -- the Blue HQ unlock forever.
        if x and y and cellType and cellType:IsA("ValueBase")
            and Runtime.NormalizeEventBeeName(tostring(cellType.Value)) == "basic"
            and not cell:FindFirstChild("GiftedCell")
            and (not locked or not locked:IsA("ValueBase") or locked.Value == false) then
            return cell, tonumber(x), tonumber(y)
        end
    end
    return nil
end

function Runtime.UnlockBlueHQ()
    local required = math.max(1, tonumber(Config.BlueHQRequiredDiscoveries) or 4)
    if not Config.AutoUnlockBlueHQ then return false, "disabled" end
    if Runtime.BlueDiscoveryCount(false) >= required then
        Runtime.BlueJellyCell = nil
        return true, "unlocked"
    end
    local interval = math.max(0.5, tonumber(Config.BlueJellyCheckInterval) or 1)
    if Runtime.BlueJellyBusy or os.clock() - Runtime.LastBlueJellyCheck < interval then
        return false, "cooldown"
    end
    Runtime.LastBlueJellyCheck = os.clock()
    Runtime.BlueJellyBusy = true
    local completed, unlocked, reason = xpcall(function()
        local cell = Runtime.BlueJellyCell
        local x, y
        if cell and cell.Parent then
            x, y = cell.Name:match("^C(%d+),(%d+)$")
            x, y = tonumber(x), tonumber(y)
        end
        if not cell or not cell.Parent or not x or not y then
            cell, x, y = Runtime.FindSafeBasicBeeCell()
            Runtime.BlueJellyCell = cell
        end
        if not cell then
            setStatus("Unlock Blue HQ", "Waiting for a safe Basic Bee for Royal Jelly")
            return false, "no_basic"
        end
        local locked = cell:FindFirstChild("CellLocked")
        if cell:FindFirstChild("GiftedCell")
            or (locked and locked:IsA("ValueBase") and locked.Value == true) then
            Runtime.BlueJellyCell = nil
            return false, "protected_cell"
        end
        local cellType = cell:FindFirstChild("CellType") or cell:FindFirstChild("BeeType")
        if cellType and Runtime.IsBlueBeeType(cellType.Value) then
            Runtime.BlueJellyCell = nil
            return true, "blue_found"
        end

        local stats = MaterialSystem.Stats(true)
        local jelly = math.floor(MaterialSystem.Amount("RoyalJelly", stats))
        -- RJ ACCOUNTING: blue loop tung la ngoai Shared RJStock/quest reserve
        -- -> stash chay ve 0 trong khi counter van bao cao con, RJ farmer spam
        -- remote fail + quest reserve bi an. Dong bo nhu RJRollStep.
        Runtime.RJStock = math.max(0, math.min(Runtime.RJStock, jelly))
        if Runtime.RJStock <= (tonumber(Config.RJQuestReserve) or 5) then
            setStatus("Unlock Blue HQ", "RJ chi du cho quest reserve - stop blue rolls")
            return false, "reserve_protected"
        end
        if jelly <= 0 then
            setStatus("Unlock Blue HQ", "Out of Royal Jelly - wait for token/quest rewards")
            return false, "no_jelly"
        end
        local beforeBlue = Runtime.BlueDiscoveryCount(false)
        local maxRolls = math.min(jelly, math.max(1, tonumber(Config.BlueJellyRollsPerPass) or 8))
        for roll = 1, maxRolls do
            if not Runtime.Running or not cell.Parent then return false, "stopped" end
            if Runtime.MeteorPriorityActive then return false, "meteor" end
            if Runtime.RJStock <= (tonumber(Config.RJQuestReserve) or 5) then return false, "reserve_protected" end
            if cell:FindFirstChild("GiftedCell") then
                Runtime.BlueJellyCell = nil
                return false, "gifted_protected"
            end
            cellType = cell:FindFirstChild("CellType") or cell:FindFirstChild("BeeType")
            local oldType = cellType and tostring(cellType.Value) or ""
            setStatus("Unlock Blue HQ", string.format("Blue discovered %d/%d | RJ roll %d/%d",
                beforeBlue, required, roll, maxRolls))
            local ok, remaining, success, honeycomb, discoveredBees, eggUses = remoteCall(
                "ConstructHiveCellFromEgg", x, y, "RoyalJelly", 1
            )
            if not ok then return false, "remote_failed" end
            applyHatchResponse("RoyalJelly", remaining, success, honeycomb, discoveredBees, eggUses)
            Runtime.RJStock = math.max(0, Runtime.RJStock - 1)
            task.wait(math.max(0.08, tonumber(Config.BlueJellyRollDelay) or 0.2))
            cellType = cell:FindFirstChild("CellType") or cell:FindFirstChild("BeeType")
            local currentType = cellType and tostring(cellType.Value) or ""
            local blueCount = Runtime.BlueDiscoveryCount(false)
            if Runtime.IsBlueBeeType(currentType) or blueCount > beforeBlue or blueCount >= required then
                Runtime.BlueJellyCell = nil
                task.defer(function() getStats(true) end)
                return true, "blue_found"
            end
            -- CONSUMED ROLL: server bao success nhung CellType chua replicate
            -- qua 0.2s lag = khong re-roll cung cell (wasted RJ + overwrite
            -- con ong moi).
            if success == true then
                Runtime.BlueJellyCell = nil
                return false, "roll_consumed_awaiting_replication"
            end
            if currentType == oldType and (tonumber(remaining) or 0) >= 0 and remaining ~= nil then
                -- RJ da an nhung type chua doi: doi them thay vi re-roll ngay
                task.wait(1)
            end
        end
        task.defer(function() getStats(true) end)
        return false, "pass_complete"
    end, debug.traceback)
    Runtime.BlueJellyBusy = false
    if not completed then
        reportError("BlueHQJelly", unlocked)
        return false, "error"
    end
    return unlocked, reason
end

local function nextOutstandingMaterialEntry(includeOptional)
    local stats = MaterialSystem.Stats(false)
    for _, milestone in ipairs(Config.ProgressionMilestones or {}) do
        for _, entry in ipairs(milestone.Items or {}) do
            if entryEnabled(entry) and entry.RequiresMaterials
                and (includeOptional or not entry.Optional) and not playerHas(entry, false) then
                local deficits = MaterialSystem.Deficits(entry, stats)
                if next(deficits) then return entry, deficits end
            end
        end
    end
    return nil
end

local function deferItem(entry, reason)
    Runtime.DeferredItems[entry.Type] = reason
end

local function upgradeSprinkler()
    if not Config.AutoBuySprinklers then return false end
    if Runtime.MeteorPriorityActive then return false end
    if Runtime.Converting or Runtime.PlanterBusy or Runtime.ViciousBusy
        or Runtime.Digging or Runtime.ViciousClaimBusy or Runtime.MovementOwner ~= nil then
        return false
    end
    if beeCount() < Config.MinSprinklerBees then return false end
    local upgraded = false
    for _, entry in ipairs(Config.SprinklerSequence) do
        if playerHas(entry, false) then
            Runtime.DeferredItems[entry.Type] = nil
            if not Runtime.CompletedGear[entry.Type] then
                Runtime.CompletedGear[entry.Type] = true
                task.spawn(function() remoteCall("ItemPackageEvent", "Equip", getPackage(entry)) end)
            end
        else
            local readiness = packageReadiness(entry)
            if readiness == "ready" or readiness == "unknown" then
                setStatus("Upgrading sprinkler", entry.Item)
                if purchaseAndEquip(entry) then
                    Runtime.DeferredItems[entry.Type] = nil
                    upgraded = true
                else
                    deferItem(entry, readiness)
                    return upgraded
                end
            else
                deferItem(entry, readiness)
                return upgraded
            end
        end
    end
    return upgraded
end

local function milestoneHasMissingRequiredGear(milestone)
    for _, entry in ipairs(milestone.Items or {}) do
        if entryEnabled(entry) and not entry.Optional and not playerHas(entry, false) then
            local deferred = Runtime.DeferredItems[entry.Type]
            if deferred ~= "locked" then return true end
        end
    end
    return false
end

local function nextMilestone(count)
    for _, milestone in ipairs(Config.ProgressionMilestones) do
        local target = tonumber(milestone.TargetBees) or math.huge
        -- Accounts that already have many bees must still backfill old mandatory gear in
        -- slide order; higher gear in SupersededBy counts as satisfied.
        if milestoneHasMissingRequiredGear(milestone) or count < target then return milestone end
    end
    return nil
end

-- Planter ownership must be PERMANENT: a planted reusable planter leaves
-- Player.Eggs at 0 until harvest, so stock-only checks would re-buy it every
-- pass. Totals.Purchases/EggsReceived + active pots prove the one-time buy.
local function planterOwned(entry, stats)
    if Runtime.CompletedGear[entry.Type] then return true end
    local totals = type(stats) == "table" and stats.Totals or nil
    local purchases = type(totals) == "table" and totals.Purchases or nil
    local purchasedEggs = type(purchases) == "table" and purchases.Eggs or nil
    local received = type(totals) == "table" and totals.EggsReceived or nil
    if (type(purchasedEggs) == "table" and tonumber(purchasedEggs[entry.Type]))
        or (type(received) == "table" and tonumber(received[entry.Type])) then
        return true
    end
    if MaterialSystem.Amount(entry.Type, stats) > 0 then return true end
    local wanted = string.lower(tostring(entry.Type)):gsub("%s", "")
    for _, data in ipairs(MaterialSystem.PlanterData()) do
        if string.lower(tostring(MaterialSystem.PlanterName(data))):gsub("%s", "") == wanted then
            return true
        end
    end
    return false
end

local function buyNextPlanter()
    if not Config.AutoBuyPlanters or not Config.Enabled or Runtime.MeteorPriorityActive then
        return false
    end
    if Runtime.Converting or Runtime.PlanterBusy or Runtime.ViciousBusy or Runtime.Digging
        or Runtime.ViciousClaimBusy or Runtime.MovementOwner ~= nil then
        return false
    end
    local stats = getStats(false)
    for _, entry in ipairs(Config.PlanterSequence or {}) do
        if planterOwned(entry, stats) then
            Runtime.DeferredItems[entry.Type] = nil
        else
            if entry.Shop == "DapperPlanterShop" then
                local gate = workspace:FindFirstChild("Gates")
                local door = gate and gate:FindFirstChild("Dapper Shop")
                door = door and door:FindFirstChild("Door")
                if beeCount() < 10 or (door and door.CanCollide) then return false end
            elseif entry.Shop == "Petal Shop" then
                if beeCount() < 35 then return false end
            elseif entry.Shop == "BlueHQ" then
                if Runtime.BlueDiscoveryCount(false) < (tonumber(Config.BlueHQRequiredDiscoveries) or 4) then
                    return false
                end
            end
            local readiness = packageReadiness(entry)
            if readiness == "ready" or readiness == "unknown" then
                setStatus("Buying planter", entry.Item)
                local purchased = purchaseAndEquip(entry)
                if purchased then
                    Runtime.DeferredItems[entry.Type] = nil
                    return true
                end
                deferItem(entry, readiness)
                return false
            end
            deferItem(entry, readiness)
            return false
        end
    end
    return false
end

local function retryDeferredItems()
    if Runtime.MeteorPriorityActive then return end
    if Runtime.Converting or Runtime.PlanterBusy or Runtime.ViciousBusy
        or Runtime.Digging or Runtime.ViciousClaimBusy or Runtime.MovementOwner ~= nil then
        return
    end
    if os.clock() - Runtime.LastDeferredRetry < Config.DeferredRetryInterval then return end
    Runtime.LastDeferredRetry = os.clock()
    local purchaseAttempts = 0
    for _, milestone in ipairs(Config.ProgressionMilestones) do
        for _, entry in ipairs(milestone.Items or {}) do
            if Runtime.DeferredItems[entry.Type] and entryEnabled(entry) then
                if playerHas(entry, false) then
                    Runtime.DeferredItems[entry.Type] = nil
                else
                    local readiness = packageReadiness(entry)
                    if readiness == "ready" or readiness == "probe" then
                        purchaseAttempts += 1
                        setStatus("Retry progression", entry.Item)
                        if purchaseAndEquip(entry) then
                            Runtime.DeferredItems[entry.Type] = nil
                        else
                            local after = packageReadiness(entry)
                            if not okPackages then
                                Runtime.DeferredItems[entry.Type] = entry.RequiresMaterials and "material" or "locked"
                            else
                                Runtime.DeferredItems[entry.Type] = after == "probe" and "material" or after
                            end
                        end
                        if purchaseAttempts >= Config.MaxDeferredPurchasesPerPass then return end
                    else
                        Runtime.DeferredItems[entry.Type] = readiness
                    end
                end
            end
        end
    end
end

local function processMilestone(milestone, fastRetry)
    if Runtime.MeteorPriorityActive then return false, nil, "meteor", 0.05 end
    local count = beeCount()
    local target = tonumber(milestone.TargetBees) or count + 1
    Runtime.ProgressStage = string.format("%d -> %d bees | gear order", count, target)
    for _, entry in ipairs(milestone.Items or {}) do
        if entryEnabled(entry) then
            if playerHas(entry, false) then
                Runtime.DeferredItems[entry.Type] = nil
            else
                if entry.Type == "Bubble Wand" and Config.AutoUnlockBlueHQ
                    and Runtime.BlueDiscoveryCount(false) < (tonumber(Config.BlueHQRequiredDiscoveries) or 4) then
                    Runtime.UnlockBlueHQ()
                end
                if Config.AutoMaterials and entry.RequiresMaterials then
                    local stats = MaterialSystem.Stats(os.clock() - Runtime.LastMaterialStats >= Config.MaterialStatsInterval)
                    local deficits = MaterialSystem.Deficits(entry, stats)
                    if next(deficits) then
                        if not MaterialSystem.HasGatherableMaterial(deficits) then
                            -- Every source is locked at this hive size (e.g.
                            -- Pineapples before 10 bees): defer without blocking
                            -- so hive growth (eggs) continues. Resumed
                            -- automatically once a source field unlocks.
                            deferItem(entry, "locked")
                            continue
                        end
                        deferItem(entry, "material")
                        if not entry.Optional then return false, entry, "material" end
                        continue
                    end
                end
                local readiness = packageReadiness(entry)
                if readiness == "locked" then
                    if fastRetry and not entry.Optional then return false, entry, readiness end
                    deferItem(entry, readiness)
                elseif readiness == "material" then
                    deferItem(entry, readiness)
                    if not entry.Optional then return false, entry, readiness end
                elseif readiness == "honey" and not entry.Optional then
                    Runtime.SetNextGearTarget(entry)
                    return false, entry, "honey"
                elseif readiness == "honey" then
                    Runtime.SetNextGearTarget(entry)
                    deferItem(entry, readiness)
                else
                    setStatus("Progression gear", entry.Item)
                    local purchased, purchaseReason, retryDelay = purchaseAndEquip(entry, fastRetry)
                    if purchased then
                        Runtime.DeferredItems[entry.Type] = nil
                        Runtime.ClearNextGearTarget()
                    else
                        local after = packageReadiness(entry)
                        if fastRetry and not entry.Optional then
                            Runtime.SetNextGearTarget(entry)
                            return false, entry, purchaseReason or after, retryDelay
                        elseif not okPackages then
                            -- Mobile fallback cannot distinguish a server gate from
                            -- missing materials. Defer and continue hive growth.
                            deferItem(entry, entry.RequiresMaterials and "material" or "locked")
                        elseif entry.Optional or after == "locked" or after == "material" or after == "probe" then
                            -- A crafted item probed without ItemPackages must never
                            -- freeze hive growth. Retry it later after more materials.
                            deferItem(entry, after == "probe" and "material" or after)
                        else
                            return false, entry, purchaseReason or after, retryDelay
                        end
                    end
                end
            end
        end
    end
    return true
end

local function progressionWork(reason, allowSideJobs)
    if not Config.Enabled then
        setStatus("Paused", "Set Enabled=true in config")
        task.wait(0.5)
        return
    end
    -- A detected meteor outranks conversion, quests, purchases and farming.
    if Config.AutoMeteor and (Runtime.MeteorPriorityActive or #Runtime.MeteorQueue > 0) then
        task.wait(0.05)
        return
    end
    if allowSideJobs == nil then allowSideJobs = Runtime.BootstrapComplete end
    if allowSideJobs then
        triggerMeteorIfReady()
        if Config.AutoMeteor and (Runtime.MeteorPriorityActive or #Runtime.MeteorQueue > 0) then
            -- The dedicated supervisor owns the mover and handles the queue.
            task.wait(0.05)
            return
        end
        if Config.AutoFarmFireflies and Runtime.FireflyPending and MaterialSystem.FarmFirefly() then return end
        if Config.AutoFarmSprouts and Runtime.SproutPending and MaterialSystem.FarmSprout() then return end
        if Config.AutoHoneystorm and Runtime.HoneystormStep() then return end
        if Config.AutoFarmPuffshrooms and Runtime.PuffshroomPending and Runtime.FarmPuffshroom() then return end
        if Config.AutoFarmMondoChick and Runtime.MondoChickPending
            and os.clock() >= (Runtime.MondoChickRetryAt or 0)
            and Runtime.FarmMondoChick() then return end
        if Config.AutoFarmViciousAlways and Runtime.ViciousPending
            and os.clock() >= (Runtime.ViciousRetryAt or 0) then
            local ok, result = xpcall(Runtime.FarmViciousAlways, debug.traceback)
            if not ok then
                -- Clear day du bo flag cua vic fight: thieu MaterialCombat/
                -- Digging khiếp avoid worker coi moi mob la non-threat ->
                -- di bo vao mob ca session.
                Runtime.ViciousBusy = false
                Runtime.MaterialCombat = false
                Runtime.Digging = false
                reportError("ViciousAlways", result)
            elseif result then
                return
            end
        end
        -- Bonus mobs (no quest needed): level-gated, snail-free, crab rides.
        if Config.AutoFarmBonusMobs and Runtime.BonusMobPending
            and not Runtime.PlanterBusy then
            local okBonus, resultBonus = xpcall(Runtime.FarmBonusMob, debug.traceback)
            if not okBonus then
                Runtime.BonusMobBusy = false
                Runtime.Digging = false
                Runtime.MaterialCombat = false
                Runtime.BonusMobPending = nil
                reportError("BonusMob", resultBonus)
            elseif resultBonus then
                return
            end
        end
        if Config.AutoBossScheduler and Runtime.BossSchedulerStep() then return end
    end
    -- Quest turn-in outranks conversion: a finished quest must be claimed even
    -- with a full pollen bar, otherwise the ConvertPercent=1 gate below returns
    -- every tick and the bear is never visited.
    if allowSideJobs and Config.AutoQuest and maintainBearQuests() then return end
    -- Pre-target the main state machine is not spawned yet, so its 30s
    -- maintenance never runs: planter buys + Vicious claim must live here too.
    if allowSideJobs then
        if buyNextPlanter() then return end
        if Runtime.ClaimViciousBee() then return end
    end
    local ratio = pollenRatio()
    if Config.AutoConvert and ratio >= Config.ConvertPercent
        and os.clock() >= (Runtime.ConvertHoldUntil or 0) then
        convertPollen()
        return
    end
    if allowSideJobs then
        if os.clock() - Runtime.LastSpecialEffectFarm >= Config.SpecialEffectPriorityInterval and farmFlowerEffect() then
            Runtime.LastSpecialEffectFarm = os.clock()
            return
        end
        if Config.AutoQuest and questWork(Config.QuestFarmSeconds) then return end
    end
    if Config.AutoFarm then
        setStatus("Farm progression", reason or "Saving honey for gear/egg/hive slot")
        -- Short bursts: quest turn-ins, conversions and affordable-gear purchases
        -- are re-evaluated between bursts instead of after one long 10s block.
        farmStep(math.max(2, tonumber(Config.FarmBurstSeconds) or 5), honeyFarmField())
    else
        setStatus("Progression waiting", "Enable Auto Farm or add resources")
        task.wait(1)
    end
end

local function progression()
    -- Map rewards first: sweep the reward spots before claiming hive/hatching.
    -- Rewards are world pickups needing no hive; an error in this phase never
    -- blocks the main progression flow.
    do
        local okReward, errReward = pcall(Runtime.CollectWorldRewards)
        if not okReward then reportError("TeleRewards", errReward) end
    end
    while Runtime.Running and not claimHive() do
        setStatus("Init", "Hive not claimed yet - retrying")
        task.wait(Config.RetryDelay)
    end
    if not Runtime.Running then return false end

    redeemCodes()

    -- A fresh account must have a bee before any gear honey grind is possible.
    -- Required opening order: ClaimHive -> redeem material codes -> hatch now.
    while Runtime.Running and beeCount() <= 0 do
        Runtime.ProgressStage = "First bee"
        if eggFundingBlocked() then
            Runtime.ProgressStage = "Saving honey for first Basic Egg"
            progressionWork("Farm honey for the first Basic Egg", false)
        else
            if Config.AutoProgression and growHiveOneBee() then break end
            setStatus("First bee", "Waiting for Basic Egg from hive or retry purchase")
            task.wait(Config.RetryDelay)
            getStats(true)
        end
    end

    -- Opening order is strict: first real bee, then starter gear. Routine side
    -- jobs stay disabled here; an actually detected meteor still preempts it.
    if Runtime.Running and Config.AutoProgression then
        local starterMilestone = Config.ProgressionMilestones[1]
        while Runtime.Running and starterMilestone do
            Runtime.ProgressStage = "Starter gear after first bee"
            local ready, blockedEntry, blockReason, retryDelay = processMilestone(starterMilestone, true)
            if ready then break end
            if blockReason == "honey" then
                progressionWork("Saving honey for " .. tostring(blockedEntry and blockedEntry.Item or "starter gear"), false)
            else
                setStatus("Retry starter shop", tostring(blockedEntry and blockedEntry.Item or "starter gear")
                    .. " | " .. tostring(blockReason or "waiting for server"))
                task.wait(math.clamp(tonumber(retryDelay) or 1, 0.5, 3))
                getStats(true)
            end
        end
    end
    Runtime.BootstrapComplete = true
    if Runtime.Running and Config.AutoQuest then
        Runtime.ProgressStage = "Starter gear done - claim quests"
        for _ = 1, #Config.QuestNPCs do
            Runtime.LastQuestCheck = -math.huge
            if not maintainBearQuests() then break end
            task.wait(0.15)
        end
    end

    while Runtime.Running do
        if Config.AutoMeteor and (Runtime.MeteorPriorityActive or #Runtime.MeteorQueue > 0) then
            task.wait(0.05)
            continue
        end
        local count = beeCount()
        if count >= Config.ProgressionTargetBees and not nextMilestone(count) then break end
        if not Config.AutoProgression then
            Runtime.ProgressStage = "Paused"
            setStatus("Progression off", "Set AutoProgression=true in config")
            task.wait(0.5)
            continue
        end
        if not Config.Enabled then
            progressionWork()
            continue
        end

        -- Khong blocking refresh tai day: hatch response + deferred refresh
        -- tu markBeeHatched dan du lieu moi vao cache nen; blocking Get tai
        -- cho nay chinh la khoang dung yen sau moi lan hatch.
        getStats(false)
        if eggFundingBlocked() then
            Runtime.ProgressStage = "Saving honey for Basic Egg"
            progressionWork("Farm honey for Basic Egg")
            continue
        end
        local milestone = nextMilestone(beeCount())
        if not milestone then Runtime.ClearNextGearTarget() end
        local ready, blockedEntry, blockReason = true, nil, nil
        if milestone then ready, blockedEntry, blockReason = processMilestone(milestone) end

        if ready then
            -- Current mandatory gear always wins. Parallel guide goals (guards and
            -- sprinklers) are retried only after that order has been satisfied.
            Runtime.ClearNextGearTarget()
            local before = beeCount()
            local eggRush = milestone and milestone.EggRushAfter and before < 25
            if eggRush then
                Runtime.ProgressStage = string.format("Egg rush %d -> 25 bees | skip side gear", before)
                setStatus("Focus Basic Egg", "Side gear paused, prioritize hatching to 25 bees")
            else
                retryDeferredItems()
                upgradeSprinkler()
            end
            if growHiveOneBee() then
                local after = beeCount()
                -- SETTLE WAIT: stats/workspace can 1-2s de replicate con ong
                -- moi; stale count khiên loop hatch LIÊN TỤC nhiều ô khác
                -- nhau (overshoot target + đốt trứng).
                local settleDeadline = os.clock() + 2
                while Runtime.Running and beeCount() <= before
                    and os.clock() < settleDeadline do
                    task.wait(0.1)
                end
                Runtime.ProgressStage = string.format("Hive %d/%d bees", beeCount(), Config.ProgressionTargetBees)
                if beeCount() <= before then task.wait(Config.RetryDelay) end
            else
                progressionWork("Saving honey for Basic Egg or Hive Slot")
            end
        else
            if blockReason == "material" and blockedEntry and Config.AutoMaterials then
                MaterialSystem.Work(blockedEntry)
            else
                progressionWork("Saving honey for " .. tostring(blockedEntry and blockedEntry.Item or "gear"))
            end
        end
    end

    if beeCount() >= Config.ProgressionTargetBees then
        Runtime.ProgressStage = string.format("Target reached: %d bees", beeCount())
        upgradeSprinkler()
    end
    return true
end

-- BOOT MARK: phai dat TRUOC vong blocking (while progression) — cu print
-- nam SAU main loop nen cau truc khong bao gio in (nguoi dung tuong "khong
-- chay" trong khi thuc te da load ok). Day la bang chung load that su.
print("[BSS Kaitun] Loaded (v1.2 build 1108 | hideGameUI=REMOVED | sprout=duo-container | detector-hub)")

while Runtime.Running do
    local okProgression, progressionError = xpcall(progression, debug.traceback)
    if okProgression then break end
    reportError("Progression", progressionError)
    setStatus("Recovery progression", "Restarting after error")
    if not Runtime.MeteorHandling then cancelMovement() end
    task.wait(Config.RetryDelay)
end

-- Main state machine ----------------------------------------------------------
task.spawn(function()
    while Runtime.Running do
        local iterStart = os.clock()
        local ok, err = xpcall(function()
            if not Config.Enabled then
                setStatus("Paused", "Set Enabled=true in config")
                task.wait(0.5)
                return
            end
            if not getCharacter(5) then
                setStatus("Respawning", "Waiting for character")
                task.wait(1)
                return
            end

            -- Absolute runtime priority: do not start maintenance, materials,
            -- quests or conversion while a meteor is queued/in progress.
            triggerMeteorIfReady()
            if Config.AutoMeteor and (Runtime.MeteorPriorityActive or #Runtime.MeteorQueue > 0) then
                task.wait(0.05)
                return
            end

            if Config.AutoFarmFireflies and Runtime.FireflyPending and MaterialSystem.FarmFirefly() then return end
            if Config.AutoFarmSprouts and Runtime.SproutPending and MaterialSystem.FarmSprout() then return end
            if Config.AutoHoneystorm and Runtime.HoneystormStep() then return end
            if Config.AutoFarmPuffshrooms and Runtime.PuffshroomPending and Runtime.FarmPuffshroom() then return end
            if Config.AutoFarmMondoChick and Runtime.MondoChickPending
                and os.clock() >= (Runtime.MondoChickRetryAt or 0)
                and Runtime.FarmMondoChick() then return end
            if Config.AutoFarmViciousAlways and Runtime.ViciousPending
                and os.clock() >= (Runtime.ViciousRetryAt or 0) then
                local ok, result = xpcall(Runtime.FarmViciousAlways, debug.traceback)
                if not ok then
                    Runtime.ViciousBusy = false
                    Runtime.MaterialCombat = false
                    Runtime.Digging = false
                    reportError("ViciousAlways", result)
                elseif result then
                    return
                end
            end

            if Config.AutoFarmBonusMobs and Runtime.BonusMobPending
                and not Runtime.PlanterBusy then
                local okBonus, resultBonus = xpcall(Runtime.FarmBonusMob, debug.traceback)
                if not okBonus then
                    Runtime.BonusMobBusy = false
                    Runtime.Digging = false
                    Runtime.MaterialCombat = false
                    Runtime.BonusMobPending = nil
                    reportError("BonusMob", resultBonus)
                elseif resultBonus then
                    return
                end
            end

            if Config.AutoBossScheduler and Runtime.BossSchedulerStep() then return end

            if os.clock() - Runtime.LastProgressMaintenance >= 30 then
                Runtime.LastProgressMaintenance = os.clock()
                if Config.AutoProgression then
                    retryDeferredItems()
                    upgradeSprinkler()
                    buyNextPlanter()
                end
                -- Vicious claim owns the mover for one tween; hatch is remote-only
                -- and must also run post-target (growHiveOneBee stops at target).
                if Runtime.ClaimViciousBee() then return end
                Runtime.HatchNextEventBee()
            end

            -- Turn-in BEFORE materials: a gear recipe can stay outstanding for
            -- hours, and the old `Work(entry); return` below skipped the bear
            -- visit for that whole time - finished quests were never claimed.
            if Config.AutoQuest and maintainBearQuests() then return end
            if Config.AutoMaterials and beeCount() >= Config.ProgressionTargetBees then
                local materialEntry = nextOutstandingMaterialEntry(true)
                -- Fall through when the material pass did nothing (blender just
                -- started, source field locked, convert on hold) instead of
                -- returning into a hot no-op loop.
                if materialEntry and MaterialSystem.Work(materialEntry) then return end
            end
            local ratio = pollenRatio()
            if Config.AutoConvert and ratio >= Config.ConvertPercent
                and os.clock() >= (Runtime.ConvertHoldUntil or 0) then
                convertPollen()
            elseif os.clock() - Runtime.LastSpecialEffectFarm >= Config.SpecialEffectPriorityInterval and farmFlowerEffect() then
                Runtime.LastSpecialEffectFarm = os.clock()
            elseif Config.AutoQuest and questWork(Config.QuestFarmSeconds) then
                -- Quest job already used the shared mover/farmer.
            elseif Config.AutoFarm then
                farmStep(3, honeyFarmField())
            else
                setStatus("Ready", "Set AutoFarm=true in config")
                task.wait(0.5)
            end
        end, debug.traceback)
        if not ok then
            reportError("MainLoop", err)
            setStatus("Self recovery", Runtime.LastError)
            if not Runtime.MeteorHandling then cancelMovement() end
            task.wait(1)
        else
            -- Floor nhịp vòng: nhiều nhánh return sớm KHÔNG yield (hết puff,
            -- farmStep field locked, questWork hết việc...). Không có wait cuối
            -- vòng -> main loop quay full-CPU, mỗi vòng Stats + setStatus +
            -- pollenRatio = lag đúng lúc farm Honeysuckle. Đảm bảo mỗi vòng
            -- >= 0.1s; vòng đã làm việc thật (>= 0.1s) thì không chờ thêm.
            local elapsed = os.clock() - iterStart
            if elapsed < 0.1 then task.wait(0.1 - elapsed) end
        end
    end
end)
