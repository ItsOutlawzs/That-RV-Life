-- =====================================================================================================================
-- That RV Life - claim an RV, walk into a static interior, decorate it, and use it (sleep / eat / wardrobe)
-- For ViceHook 0.16.0+ (Lua 5.4 mods).  Install as  scripts\rv-safehouse\main.lua + manifest.ini
--
-- SOURCE TAGS (so a failing call can be traced back to where it was verified):
--   [API]   ViceHook-0.18.0-windows-x64\lua-api.md  (section name in brackets after it)
--   [COOK n] vicehook-0.18.0\docs\cookbook.md, recipe n
--   [NAT]   ViceHook-0.18.0-windows-x64\SDK\inc\natives.h   NAMESPACE::NAME (confidence comment from that header)
--   [VMENU] ViceHook-0.18.0-windows-x64\docs\VICEMENU.md
--
-- WHAT IS *NOT* IN THIS GAME'S API (checked against natives.h and the docs, so it is handled in a fallback way):
--   * no screen-fade native       -> Fade module draws a black full-screen rectangle with vh.draw.rect          [API Drawing]
--   * no armour native            -> VICEMENU.md "Armour: no native ... named for armour"; the Eat buff is stamina instead
--   * no ped-component / outfit   -> Wardrobe uses vh.change_model (saved ped-model looks)                      [API Spawning]
--   * no money API in Lua         -> the RVSafehouseMoney.asi plugin (moneyGet/moneyAdd) over the event bus; without it a virtual budget in vh.store
--   * no CREATE_OBJECT native     -> vh.spawn_object(model_key, pos)                                            [API Spawning]
--   * ENTITY::DELETE_ENTITY takes `Any` (a pointer), which a Lua entity can't be passed to -> Pool module tries it,
--     and if the game keeps the entity it is hidden and re-used instead of deleted.
-- Every native goes through N(), which pcall()s it: a missing/failed native logs once to ViceHook.log and the feature
-- degrades, it never turns the mod off.
-- =====================================================================================================================

local MOD = "That RV Life"
local function isFlat(cat) return cat == "barricade" or cat == "walldecor" end   -- boards and wall hangings: no collision, no floor snap
local FILE_LAYOUT, FILE_CATALOG, FILE_CONFIG = "rv_layout.json", "rv_catalog.txt", "rv_config.txt"  -- [API Files]: plain names in the mod folder
local LAYOUT_VERSION = 1

-- ---------------------------------------------------------------------------------------------------------------------
-- 0. Small helpers
-- ---------------------------------------------------------------------------------------------------------------------
local function log(...) vh.log(...) end                                  -- [API Messages and time]
local Text = {}            -- the mod's own text box (defined near the end)
local UI, In = {}, {}     -- UI kit + keyboard/pad input layer (section 6b)
local Showroom = {}    -- 3D view for choosing the RV's look (defined with the menus)
local Msg = {list = {}}     -- the mod's own on-screen messages (bottom left, a few seconds each): they do not need ViceMenu
local function say(text)
  text = MOD .. ": " .. tostring(text)
  log(text)                                                                 -- [API Messages and time] vh.log (ViceHook.log)
  Msg.list[#Msg.list + 1] = {t = text, at = vh.ticks()}
  if #Msg.list > 4 then table.remove(Msg.list, 1) end
end
local function has(name) return vh.has and vh.has(name) or false end    -- [API The API level and hashes]
local function clamp(v, lo, hi) return v < lo and lo or (v > hi and hi or v) end
local function round(v, n) local m = 10 ^ (n or 0) return math.floor(v * m + 0.5) / m end
local function dist(a, b) local dx, dy, dz = a.x - b.x, a.y - b.y, (a.z or 0) - (b.z or 0) return math.sqrt(dx * dx + dy * dy + dz * dz) end
local function near(a, b, r) local dx, dy = a.x - b.x, a.y - b.y return dx * dx + dy * dy <= r * r and math.abs(a.z - b.z) < 3.5 end   -- horizontal radius, 3.5 m height tolerance
local function dist2d(a, b) local dx, dy = a.x - b.x, a.y - b.y return math.sqrt(dx * dx + dy * dy) end
local function money(n) return "$" .. tostring(math.floor(n)):reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", "") end
local function hex(key) return string.format("0x%X", key) end           -- [API Values]: model keys as hex text

-- Defensive native call. Returns ok, value. A bad name / unhandled native / wrong arg is logged ONCE and returns false.
-- [API vh.native]: "When it is an error: when the running game has no handler for the native."
local warned = {}
local function N(name, ...)
  local ok, res = pcall(vh.native, name, ...)
  if not ok then
    if not warned[name] then warned[name] = true log("native unavailable: " .. name .. " -> " .. tostring(res)) end
    return false, nil
  end
  return true, res
end
local function NV(name, ...) local ok, r = N(name, ...) if ok then return r end end

-- Natives that write through a pointer (typed `Any` in natives.h) are called BY ID with vh.buffer arguments, exactly as
-- cookbook recipe 13 does. [API vh.native(id,...)], [API vh.native_id], [API vh.buffer]
local idCache = {}
local function NP(name, ...)
  if idCache[name] == nil then idCache[name] = (vh.native_id and vh.native_id(name)) or false end
  if not idCache[name] then
    if not warned[name] then warned[name] = true log("no native id for " .. name) end
    return false, nil
  end
  local ok, res = pcall(vh.native, idCache[name], ...)
  if not ok then
    if not warned[name] then warned[name] = true log("native unavailable: " .. name .. " -> " .. tostring(res)) end
    return false, nil
  end
  return true, res
end

-- Runs fn so an error can never reach ViceHook (which would turn the whole mod off). [API intro: "An error only turns off the mod"]
local errCount = {}
local function safe(tag, fn, ...)
  local ok, err = pcall(fn, ...)
  if not ok then
    errCount[tag] = (errCount[tag] or 0) + 1
    if errCount[tag] <= 3 then log("error in " .. tag .. ": " .. tostring(err)) end
    if errCount[tag] == 3 then say(tag .. " keeps failing - see ViceHook.log") end
  end
  return ok
end

-- ---------------------------------------------------------------------------------------------------------------------
-- 1. Config files (plain text, edited by hand) and the furniture catalog
-- ---------------------------------------------------------------------------------------------------------------------
local CFG = {
  dealer_enabled = 1,              -- 1 = the RV dealer (map blip + "browse RVs" prompt + buy-and-claim)
  dealer_x      = -3651.8,         -- Colton Garage, Lummox County (Kerosene locations.txt, L5597); F9 > "Put the RV dealer here" overrides this
  dealer_y      = 7212.8,
  pad_interact  = "right",         -- controller button for the world prompts (Enter, Sit, Buy...): right, left, up, down, x, y, lb, rb, ls, rs
  place_look    = 1.0,             -- how fast the mouse / right stick turns the view while placing furniture
  ball_hand     = "0,0,0",         -- where the basketball sits in your hand: right, forward, up (metres)
  ball_walk_dribble = 1,           -- 1 = also dribble while walking and running (the game's clips; experimental), 0 = only when standing still
  ball_sound    = 1,               -- 1 = dribble, rim and swish sounds, 0 = silent
  ball_dribble  = 1,               -- 1 = dribble (the game's clip) when you stand still with the ball (0 = off)
  ball_anim     = 1,               -- 1 = play the game's own basketball jump-shot clip when you shoot (0 = off)
  ball_return_s = 45,              -- seconds a shot ball can lie there before it goes back to its spot (you are done playing; 0 = never)
  hoop_aim      = 0.0,             -- fine-tune: the shot aims this far above (+) or below (-) where the rim is thought to be (metres)
  menu_radius   = 1.2,             -- metres around the RV-menu spot (beside the RV) where its prompt shows
  dealer_radius = 2.5,             -- metres around the dealer spot in which the prompt shows
  rv_words      = "trotter,journey,osprey,willard,rv,camper,motorhome",  -- a vehicle model name containing one of these is an RV
  door_side     = "right",   -- side of the RV that has the door: right | left
  door_y        = -0.5,      -- metres along the RV (negative = behind its middle)
  door_reach    = 1.9,       -- how close (m) to the door point the "Enter" prompt appears
  zone_radius   = 2.0,       -- how close (m) to a bed / TV / fridge / wardrobe its prompt appears
  exit_radius   = 1.3,       -- how close (m) to the anchor the "Exit" prompt appears
  entry_forward = 1.5,       -- you appear this many metres in front of the anchor (it is the exit pad)
  root_height   = 1.0,       -- ped root is this far above the floor (used when no ground can be probed)
  clutter_radius = 8.0,      -- metres around the anchor in which the room's default props are hidden (Clear room clutter)
  eat_ms        = 4000,
  anim_sleep = "", anim_eat = "", anim_drink = "", anim_sit = "",
  sit_yaw = 90.0,      -- degrees added to the chair's heading to get the way you face when you sit (the camping chair's front is 90 degrees off its model heading; -90 or 180 for other props)
  sit_back = 0.45, sit_side = 0.0, sit_up = 0.0,   -- metres to nudge where you sit: back = away from the way you face (towards the backrest), side = to your right, up = higher
  sit_restart_s = 9,   -- scenario only: start the pose again every N seconds (0 = off). Use it if the pose ends by itself after a while.
  sit_call = "inplace",    -- "inplace" or "atpos" (TASK_START_SCENARIO_AT_POSITION: pins the pose to the seat spot; experimental)
  sit_refresh_s = 12,      -- start the pose again every N seconds, a little before the game ends it (0 = only when it has ended)
  sit_noclear = 1,         -- 1 = restart the pose without clearing the old one first (less flash; experimental), 0 = clear first (a split-second upright flash)
  sit_attach = 1,          -- 1 = fix you to the chair while sitting (you move with it), 0 = just stand where the seat is
  sit_enabled = 1,         -- 1 = show the Sit prompt on chairs
  key_interact = "",   -- keys set in rv_config.txt (empty = the settings page / defaults)
  bike_model = "scorcher", -- the bike on the rear rack: any bicycle name from ViceMenu > Vehicles > Bicycles (bmx, cruiser, scorcher, tribike...)
  rv_sell_percent = 75,    -- selling your RV at the dealer gives back this % of its list price
  bike_price = 150,        -- what the bike costs the first time you take it (it is yours after that)
  bike_rack_prop = "prop_am_bikerack_01a",   -- the rack prop on the back of the RV ("" = no rack, just the bike)
  sit_mode = "scenario",   -- "clip" (the pose's looping animation: plays until you get up, nothing restarts) or "scenario" (the game's own sequence: ends by itself, restarted every few seconds)
  sit_use = "scenario",    -- "clip" (the pose's looping clip, holds until you get up) or "scenario" (the game's own scenario; ends by itself after its sequence)
  sit_scenario = "",   -- force ONE pose for every seat: a label from ViceMenu > Player > Animations > Sit (or a 0x hash). Empty = the pose chosen in F9 > Sit poses   -- "dictionary|clip" from ViceMenu > Player > Animations > Clips (empty = none)
  food_bone = 6286, food_hand = "0,0,0,0,0,0",   -- the hand bone the food is fastened to (right hand), and its offset x,y,z + rotation rx,ry,rz in that hand
  food_hold = "0.22,0.30,0.25",   -- where the food sits in your hands (right, forward, up from your middle, metres)
  spot_sleep = "-1.6,1.0", spot_eat = "1.6,1.0", spot_wardrobe = "-1.6,-1.0", spot_tv = "0.0,-1.8", -- default zones (x,y from anchor)
}
local CONFIG_DEFAULT = [[
# rv-safehouse config - one "key = value" per line, "#" starts a comment. Edit, save, then restart the game.
# Words that mark a vehicle model name as an RV (only used when "Any vehicle can be a safehouse" is OFF in the settings page)
rv_words = trotter,journey,osprey,willard,rv,camper,motorhome
# Controller: the button for the world prompts (Enter, Sit, Browse...). right, left, up, down, x, y, lb, rb, ls, rs.  LB + Back (View) opens the main menu.
# pad_interact = right
# Which side of the RV the side door is on (right/left) and how far along the RV (metres, negative = towards the back)
door_side = right
door_y = -0.5
# Room clutter: radius (m) around the interior anchor in which default props are hidden
clutter_radius = 8.0
# Interior lining of walls + ceiling (look only, no collision): a wood panel from objects.txt, or "none" for bare slabs. Lamps: warm light under each ceiling light
# Optional: size of one slab as "width,height" (metres) - empty = measured. If the walk cannot find the edges a 1.2 x 1.2 m tile is used (always seals).
# Interior theme: warm_wood | cream | dark | metal. Light: prop (auto = first ceiling lamp that exists), warm tungsten tint r,g,b
# Only needed if ViceHook.log says the game reports no bounds: the panel prop's own x,y,z size in metres (thin axis included), e.g. 2,0.1,2
# Optional animations, written dictionary|clip. Find names in ViceMenu > Player > Animations > Clips. Empty = no animation.
anim_sleep =
anim_eat =
anim_drink =
anim_sit =
# Where you sit, in metres from the chair's centre (tune if you sit in front of / beside / above the seat): back = towards the backrest, side = to your right, up = higher
sit_yaw = 90
sit_back = 0.45
sit_side = 0.0
sit_up = 0.0
# clip = the pose's looping clip (holds until you get up), scenario = the game's scenario (ends by itself after its sequence)
sit_call = inplace
sit_noclear = 1
sit_refresh_s = 12
sit_attach = 1
sit_enabled = 1
# Bike rack on the back of the RV: stand behind the RV for the prompts. Bike = any bicycle from ViceMenu > Vehicles > Bicycles
bike_model = scorcher
bike_price = 150
bike_rack_prop = prop_am_bikerack_01a
sit_mode = scenario
sit_use = scenario
# scenario only: start the pose again every N seconds (0 = off), if it ends by itself after a while
sit_restart_s = 9
# Sitting: leave empty for the default poses. Or force one pose (a label from ViceMenu > Player > Animations > Sit, or a 0x hash) for every seat.
sit_scenario =
# Interact key (only needed without ViceMenu; empty = E). Key names: E, F, G, X, C
key_interact =
# Where the food from the fridge sits in your hands while you eat (right, forward, up from your middle, metres)
food_hold = 0.22,0.30,0.25
# Default interactive spots (metres from the interior anchor), used until you place a bed/TV/fridge/wardrobe yourself
spot_sleep = -1.6,1.0
spot_eat = 1.6,1.0
spot_wardrobe = -1.6,-1.0
spot_tv = 0.0,-1.8
]]
local function setConfigLine(key, value)    -- rewrite "key = value" in rv_config.txt (or append it)
  local text = vh.read_file(FILE_CONFIG) or ""
  local line, n = key .. " = " .. value, 0
  local out = {}
  for l in (text .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    if l:match("^%s*" .. key .. "%s*=") then if n == 0 then out[#out + 1] = line end n = n + 1 else out[#out + 1] = l end
  end
  while #out > 0 and out[#out] == "" do out[#out] = nil end
  if n == 0 then out[#out + 1] = line end
  vh.write_file(FILE_CONFIG, table.concat(out, "\n") .. "\n")
end
local function loadConfig()
  local text = vh.read_file(FILE_CONFIG)                                  -- [API Files], [COOK 40]
  if not text then vh.write_file(FILE_CONFIG, CONFIG_DEFAULT) return end
  for line in text:gmatch("[^\r\n]+") do                                  -- one setting per line; "#" lines are comments
    local key, value = line:match("^%s*([%w_]+)[ \t]*=[ \t]*(.-)%s*$")
    if key and CFG[key] ~= nil then
      if type(CFG[key]) == "number" then CFG[key] = tonumber(value) or CFG[key] else CFG[key] = value end
    end
  end
end

-- Catalog: category|label|model_name|price|z_offset|zone      (model_name = a name from ViceMenu > Spawn > Props)
-- Names below were taken from Kerosene\objects.txt (names read from a running GTA VI 1.0.2.1 and confirmed with IS_MODEL_VALID).
-- Each is still checked with vh.find_model() when the shop opens; an unknown name is shown "(not in this game)" and can't be bought.
local CATS = {
  {id = "beds",      name = "Beds",                          zone = "sleep"},
  {id = "tv",        name = "TVs / Electronics",             zone = "tv"},
  {id = "kitchen",   name = "Kitchen / Fridge / Food",       zone = "eat"},
  {id = "storage",   name = "Wardrobes / Dressers",          zone = "wardrobe"},
  {id = "seating",   name = "Seating",                       zone = "none"},
  {id = "tables",    name = "Tables & Desks",                zone = "none"},
  {id = "gaming",    name = "PC & Desk Electronics (set on a desk)", zone = "none"},
  {id = "gameroom",  name = "Game Room & Big Gear",          zone = "none"},
  {id = "lighting",  name = "Lighting",                      zone = "none"},
  {id = "decor",     name = "Decor",                         zone = "none"},
  {id = "walldecor", name = "Wall Decor & Art",              zone = "none", nocol = true},   -- hung at any height: no floor snap, no collision
  {id = "outdoor",   name = "Outdoor & Camping",             zone = "none"},
  {id = "barricade", name = "Window Barricades & Coverings", zone = "none", nocol = true},   -- no collision: can't trap you at the door
}
local CATALOG_DEFAULT = [[
# rv-safehouse catalog:  category|label|model_name|price|z_offset|zone
# categories: beds, tv, kitchen, storage, seating, tables, gaming, gameroom, lighting, decor, walldecor, outdoor, barricade
# zone: sleep|tv|eat|wardrobe|none (empty = the category's default). Names verified against Kerosene\objects.txt (GTA VI 1.0.2.1).
# Edit freely, save, then restart the game (or restart the game). A name the game doesn't know shows '(not in this game)'.
beds|Double bed|prop_am_bed_queen_01a|1200|0|
beds|Double mattress|prop_am_mattress_double_02a|500|0|
beds|Single mattress (worn)|prop_am_rub_mattress_01a|120|0|
beds|Single mattress (rubbish)|prefab_am_rubbish_mattress_single_01|150|0|
beds|Bed (motel style)|prop_am_bed_ky35_hse1b_01a|900|0|
beds|Lounger bed|prop_am_lounger_bed_02a|450|0|
beds|Lounger bed (alt)|prop_am_lounger_bed_02b|450|0|
beds|Dog bed|prop_am_dog_bed_01a|60|0|
beds|Bed pillow|prop_am_bedpillow_01b|40|0|
tv|Flat TV|prop_am_tv_01a|450|0|
tv|TV (modern)|prop_am_tv_10a|700|0|
tv|TV (wide)|prop_am_tv_08b|650|0|
tv|TV (medium)|prop_am_tv_05a|400|0|
tv|TV (compact)|prop_am_tv_07a|300|0|
tv|TV (older flatscreen)|prop_am_tv_02b|250|0|
tv|TV (older flatscreen 2)|prop_am_tv_03a|250|0|
tv|CRT TV|prop_am_rub_tv_01a|120|0|
tv|CRT monitor|prop_am_monitor_crt_01a|90|0|
tv|LCD monitor|prop_am_monitor_lcd_01a|150|0|
tv|Laptop|prop_am_laptop_01a|250|0|
tv|Stereo|prop_am_stereo_02a|200|0|
tv|Radio|prop_am_radio_01a|60|0|
tv|Alarm clock radio|prop_am_radio_alarm_01a|40|0|
tv|Portable speaker|prop_am_speaker_portable_01a|80|0|
kitchen|Fridge|prop_am_fridge_01d|600|0|
kitchen|Fridge (tall)|prop_am_fridge_02a|650|0|
kitchen|Half fridge|prop_am_fridge_half_01a|400|0|
kitchen|Bar fridge|prop_am_bar_fridge_01a|350|0|
kitchen|Bar fridge 2|prop_am_bar_fridge_02a|350|0|
kitchen|Rubbish fridge (old)|prop_am_rub_fridge_01a|80|0|
kitchen|Microwave|prop_am_microwave_01a|120|0|
kitchen|Microwave 2|prop_am_microwave_01b|120|0|
kitchen|Oven (old)|prop_am_rub_oven_01a|150|0|
kitchen|Camping stove|prop_am_camping_stove_01a|90|0|
kitchen|Coffee machine|prop_am_coffee_machine_02a|200|0|
kitchen|Water cooler|prop_am_watercooler_01a|180|0|
kitchen|Ice cooler box|prop_am_ice_cooler_01a|60|0|
kitchen|Cafe counter|prop_am_counter_cafe_02a|700|0|
kitchen|Burger meal|prop_am_food_burger_meal_01a|25|0|
kitchen|Burger|prop_am_food_burger_01a|15|0|
kitchen|Pizza box|prop_am_food_box_pizza_01a|20|0|
kitchen|Fruit bowl|prop_am_bowl_fruit_01a|20|0|
kitchen|Fruit bowl 2|prop_am_bowl_fruit_02a|20|0|
kitchen|Soda cans pack|prop_am_soda_ecola_pack_01b|20|0|
storage|Storage cabinet|prop_am_storage_cabinet_01a|300|0|
storage|Drawers unit|prop_am_drawers_unit_01a|250|0|
storage|Drawers unit 2|prop_am_drawers_unit_01c|250|0|
storage|Cabinet with drawers|prop_am_cabinet_drawers_01a|280|0|
storage|Cabinet with drawers 2|prop_am_cabinet_drawers_04a|280|0|
storage|Locker|prop_am_locker_02b|220|0|
storage|Mini drawers|prop_am_drawers_mini_02a|120|0|
storage|Old drawers|prop_am_rub_drawers_01a|60|0|
storage|Coat rack|prop_am_coatrack_01a|60|0|
storage|Clothes horse|prop_am_clothes_horse_01a|50|0|
storage|Shelving unit|prop_am_storage_shelf_03a|180|0|
storage|Book shelf|prop_am_shelf_book_01a|220|0|
seating|Sofa 3-seat|prop_am_sofa_01a_3s|700|0|
seating|Sofa 3-seat 2|prop_am_sofa_02a_3s|700|0|
seating|Sofa 2-seat|prop_am_sofa_10a_2s|500|0|
seating|Sofa 2-seat 2|prop_am_sofa_21a_2s|500|0|
seating|Armchair|prop_am_chair_arm_10a|250|0|
seating|Armchair 2|prop_am_chair_arm_11a|250|0|
seating|Leather chair|prop_am_chair_leather_02a|300|0|
seating|Rocking chair|prop_am_chair_rocking_01a|200|0|
seating|Camping chair|prop_am_chair_camping_01a|60|0|
seating|Deck chair|prop_am_chair_deck_01a|60|0|
seating|Dining chair|prop_am_chair_wood_02a|90|0|
seating|Bar stool|prop_am_chair_stool_01a|70|0|
seating|Corner sofa|prop_am_sofa_corner_01a|900|0|
seating|Bench|prop_am_bench_int_02b|150|0|
seating|Cushion|prop_am_cushion_02a|20|0|
seating|Coffee table|prop_am_table_coffee_02a|150|0|
seating|Dining table|prop_am_table_dining_02a|300|0|
seating|Side table|prop_am_table_side_small_03a|80|0|
seating|Desk|prop_am_desk_office_04b|220|0|
lighting|Floor lamp|prop_am_light_floor_lamp_01a|90|0|
lighting|Floor lamp (arc)|prop_am_light_floor_arc_01a|120|0|
lighting|Globe lamp|prop_am_light_globe_lamp_01a|60|0|
lighting|Table lamp (liquid)|prop_am_light_table_liquid_lamp_01a|70|0|
lighting|Table lamp (task)|prop_am_light_table_task_02a|60|0|
lighting|Salt lamp|prop_am_lamp_salt_01a|50|0|
lighting|Candle lamp|prop_am_lamp_candle_01a|30|0|
lighting|Pineapple lamp|prop_am_light_pineapple_lamp_01a|50|0|
lighting|Chandelier|prop_am_light_chandelier_01a|400|0|
lighting|Pendant light|prop_am_light_pendant_orb_02a|110|0|
lighting|Ceiling light|prop_am_ceilinglight_01a|80|0|
lighting|Wall sconce|prop_am_light_sconce_barn_01a|60|0|
lighting|Lantern|prop_am_lantern_01a|40|0|
lighting|Hanging lantern|prop_am_light_hanging_lantern_01a|60|0|
lighting|Chinese lantern|prop_am_light_chinese_lantern_01a|40|0|
lighting|Fairy lights|prop_am_fairylight_01d|45|0|
lighting|Rope light|prop_am_rope_light_01c|40|0|
decor|Yoga mat|prop_am_yogamat_01a|30|0|
decor|Bamboo mat|prop_am_mat_bamboo_01a|40|0|
decor|Flower pot|prop_am_garden_flower_01b|35|0|
decor|Pot (roman)|prop_am_pot_roman_01a|50|0|
decor|Vase|prop_am_vase_01a|40|0|
decor|Vase (bamboo)|prop_am_vase_bamboo_01a|40|0|
decor|Books|prop_am_books_01a|25|0|
decor|Candles|prop_am_candles_01a|20|0|
decor|Wall clock|prop_am_clock_wall_01a|45|0|
decor|Grandfather clock|prop_am_clock_grandfather_01a|450|0|
decor|Wall art|prop_am_house_wallart_03a|80|0|
decor|Wall art 2|prop_am_house_wallart_07c|80|0|
decor|Sculpture|prop_am_art_sculpture_01a|150|0|
decor|Guitar (electric)|prop_am_guitar_electric_01a|300|0|
decor|Chess set|prop_am_chess_01a|30|0|
decor|Wind chimes|prop_am_wind_chimes_01a|25|0|
decor|Gnome|prop_am_gnome_01a|30|0|
decor|Pool table|prop_am_pool_table_01a|1200|0|
decor|Swiss ball|prop_am_swissball_01a|25|0|
barricade|Wood plank|prop_am_wood_plank_01a|20|0|
barricade|Wood plank 2|prop_am_wood_plank_01b|20|0|
barricade|Wood planks|prop_am_wood_planks_01a|40|0|
barricade|Wood planks (wide)|prop_am_wood_planks_02a|40|0|
barricade|Rough plank|prop_am_wood_plank_ky35_01a|20|0|
barricade|Rough plank 2|prop_am_wood_plank_ky35_02a|20|0|
barricade|Plywood stack|prop_am_plywood_stack_01a|60|0|
barricade|Plywood stack 2|prop_am_plywood_stack_02a|60|0|
barricade|Wood panel|prop_am_tilable_wood_01a|50|0|
barricade|Wood panel 2|prop_am_tilable_wood_01b|50|0|
barricade|Wood panel 3|prop_am_tilable_wood_01c|50|0|
barricade|Wood panel 4|prop_am_tilable_wood_02a|50|0|
barricade|Wood panel 5|prop_am_tilable_wood_02c|50|0|
barricade|Shutter boards|prop_am_shuttering_01a|80|0|
barricade|Steel sheet|prop_am_steel_sheet_01a|100|0|
barricade|Steel sheet 2|prop_am_steel_sheet_02b|100|0|
barricade|Drywall board stack|prop_am_drywall_stack_01a|60|0|
barricade|Plaster wall panel|prop_am_wall_plaster_clean_sml_mid_01a|120|0|
barricade|Plaster wall panel (tall)|prop_am_wall_plaster_clean_tall_mid_01b|160|0|
barricade|Office partition|prop_am_partition_office_02a|120|0|
barricade|Curtain|prop_am_curtain_ds08_apt_01a|70|0|
barricade|Tarp (wire fence)|prop_am_fence_wire_tarp_01a|40|0|
barricade|Tarp (wire fence 2)|prop_am_fence_wire_tarp_01b|40|0|
barricade|Window canopy|prop_am_window_canopy_01a|90|0|
barricade|Window canopy 2|prop_am_window_canopy_01b|90|0|
barricade|Fence board|prop_am_fencetech_wood_11_plank|30|0|
walldecor|Wall art 3|prop_am_house_wallart_03b|80|0|
walldecor|Wall art 4|prop_am_house_wallart_06b|80|0|
walldecor|Wall art 5|prop_am_house_wallart_10b|80|0|
walldecor|Wall art 6|prop_am_house_wallart_11b|80|0|
walldecor|Wall art 7|prop_am_house_wallart_13a|80|0|
walldecor|Wall art 8|prop_am_house_wallart_15a|80|0|
walldecor|Wall art 9|prop_am_house_wallart_17a|80|0|
walldecor|Wall art 10|prop_am_house_wallart_18a|80|0|
walldecor|Wall art 11|prop_am_house_wallart_19a|80|0|
walldecor|Vintage map|prop_am_map_vintage_01a|70|0|
walldecor|Mounted deer head|prop_am_trophy_deer_01a|220|0|
walldecor|Deer antlers|prop_am_trophy_deer_antler_02a|150|0|
walldecor|Mounted fish|prop_am_trophy_fish_01a|110|0|
walldecor|Mounted fish 2|prop_am_trophy_fish_02a|110|0|
walldecor|Mounted fish 3|prop_am_trophy_fish_03a|110|0|
walldecor|Trophy plaque|prop_am_trophy_generic_03a|60|0|
walldecor|Neon OPEN sign|prop_am_sign_neon_open_03a|150|0|
walldecor|Neon cocktail sign|prop_am_sign_neon_cocktail_01a|150|0|
walldecor|Neon sign (Patriot)|prop_am_sign_neon_patriot_01a|150|0|
walldecor|Neon sign (Patriot beer)|prop_am_sign_neon_patriotbeer_01a|150|0|
walldecor|Life ring|prop_am_lifering_01a|60|0|
walldecor|Surfboard (wall)|prop_am_surfboard_01a|180|0|
walldecor|Fire extinguisher (wall)|prop_am_extinguisher_wall_01a|60|0|
walldecor|Hanging towels|prop_am_towels_hanging_01b|30|0|
walldecor|Hanging towels 2|prop_am_towels_hanging_02b|30|0|
walldecor|Fishing rod display|prop_am_fish_rod_display_01a|120|0|
walldecor|Fishing rod rack|prop_am_rod_rack_02a|90|0|
walldecor|Wind chimes 2|prop_am_wind_chimes_03a|25|0|
walldecor|Wind chimes 3|prop_am_wind_chimes_04a|25|0|
walldecor|Wall clock 2|prop_am_clock_wall_01b|45|0|
walldecor|Wall clock (Ecola)|prop_am_clock_wall_ecola_01a|45|0|
walldecor|Picture light|prop_am_light_sconce_picture_01a|55|0|
walldecor|Picture light 2|prop_am_light_sconce_picture_02a|55|0|
walldecor|Wall fan|prop_am_fan_wall_01a|90|0|
walldecor|Wall speaker|prop_am_speaker_wall_01a|70|0|
walldecor|US flag|prop_am_flag_nation_us_02a|40|0|
walldecor|Leonida flag|prop_am_flag_leonida_state_seal_01a|40|0|
walldecor|Vice City flag|prop_am_flag_vice_city_seal_01a|40|0|
decor|Ceramic fish|prop_am_orn_fish_02a|30|0|
decor|Surf ornament|prop_am_orn_surf_01a|30|0|
decor|Seashell|prop_am_orn_shell_03a|20|0|
decor|Horse figurine|prop_am_orn_horse_01b|35|0|
decor|Rooster figurine|prop_am_orn_rooster_01a|35|0|
decor|Elephant figurine|prop_am_orn_elephant_01a|35|0|
decor|Crystal ball|prop_am_orn_crystal_ball_01a|40|0|
decor|Decorative bowl|prop_am_orn_bowl_02a|25|0|
decor|Decorative plate|prop_am_orn_plate_01a|25|0|
decor|Decorative tray|prop_am_orn_tray_01a|25|0|
decor|Stones|prop_am_orn_stones_01b|15|0|
decor|Incense|prop_am_orn_spiritual_incence_01a|15|0|
decor|Singing bowl|prop_am_orn_spiritual_bowl_singing_01a|40|0|
decor|Figurine|prop_am_orn_figurine_01a|30|0|
decor|Vase 3|prop_am_vase_06a|40|0|
decor|Vase 4|prop_am_vase_08a|40|0|
decor|Vase 5|prop_am_vase_19b|40|0|
decor|Playing cards|prop_am_playing_cards_01a|8|0|
decor|Guitar case|prop_am_guitar_case_01a|60|0|
decor|Guitar (electric 2)|prop_am_guitar_electric_02a|300|0|
decor|Guitar amp|prop_am_guitar_amp_02a|180|0|
decor|Sport cap|prop_am_hat_sport_01a|20|0|
decor|Thermos (Leonida)|prop_am_vacuum_bottle_leonida_01a|20|0|
decor|Dog bowl|prop_am_dog_bowl_01a|15|0|
decor|Laundry basket|prop_am_washing_basket_01a|25|0|
decor|Clothes bag|prop_am_clothes_bag_01a|25|0|
decor|Portable toilet|prop_am_toilet_portable_01a|120|0|
decor|Toilet roll|prop_am_toiletroll_01a|5|0|
decor|First aid kit|prop_am_con_firstaid_01a|40|0|
decor|First aid bag|prop_am_com_bag_firstaid_01a|40|0|
decor|Globe|prop_am_globe_01a|60|0|
decor|Fan (desk)|prop_am_fan_desk_02a|50|0|
decor|Fan (stand)|prop_am_fan_stand_01a|70|0|
decor|Ceiling fan|prop_am_fan_ceiling_01a|110|0|
decor|Jerry can|prop_am_jerrycan_01a|30|0|
kitchen|Kettle|prop_am_kettle_01a|30|0|
kitchen|Blender|prop_am_blender_01a|45|0|
kitchen|Frying pan|prop_am_pan_01a|20|0|
kitchen|Dish rack|prop_am_dishrack_01b|25|0|
kitchen|Kitchen roll|prop_am_kitchen_roll_01a|5|0|
kitchen|Coffee mug|prop_am_cup_mug_01a|5|0|
kitchen|Mug (Sunrise RV)|prop_am_cup_mug_sunriserv_01a|8|0|
kitchen|Mug (Leonida)|prop_am_cup_mug_leonida_01a|8|0|
storage|Bathroom shelving|prop_am_bathroom_shelving_01a|110|0|
storage|Coat rack 2|prop_am_coatrack_02a|60|0|
storage|Storage tub|prop_am_storage_tub_01a|30|0|
storage|Storage tub 2|prop_am_storage_tub_01b|30|0|
storage|Shoe box|prop_am_shoe_box_01a|10|0|
lighting|Kitchen fan light|prop_am_light_kitchen_fan_01a|80|0|
lighting|Candle lantern|prop_am_light_glass_candle_lantern_01a|35|0|
lighting|Lantern 2|prop_am_light_lantern_01b|40|0|
seating|Folding chair|prop_am_chair_fold_01a|50|0|
seating|Camping chair 2|prop_am_chair_camping_02a|60|0|
seating|Canvas chair|prop_am_chair_canvas_01a|70|0|
seating|Wicker chair|prop_am_chair_wicker_01a|110|0|
seating|Wicker chair 2|prop_am_chair_wicker_02a|110|0|
seating|Patio chair|prop_am_chair_metalpatio_01a|80|0|
seating|Modern chair|prop_am_chair_modern_01a|120|0|
seating|Stool 2|prop_am_chair_stool_02a|60|0|
seating|Wooden bench|prop_am_bench_wood_01b|130|0|
seating|Foam sofa|prop_am_sofa_foam_01a_1s|250|0|
seating|Rattan sofa|prop_am_sofa_ratan_01a_2s|400|0|
seating|Sofa 2-seat 3|prop_am_sofa_35a_2s|480|0|
seating|Cushion 2|prop_am_cushion_02b|20|0|
seating|Cushion 3|prop_am_cushion_03a|20|0|
seating|Cushion 4|prop_am_cushion_04a|20|0|
seating|Side table 2|prop_am_table_side_small_04a|80|0|
seating|Coffee table 2|prop_am_table_coffee_03a|150|0|
seating|Dining table 2|prop_am_table_dining_04a|300|0|
seating|Wicker table|prop_am_table_wicker_01a|120|0|
seating|Folding table|prop_am_table_plastic_folding_01a|60|0|
seating|Desk 2|prop_am_desk_office_10a|220|0|
outdoor|BBQ grill|prop_am_bbq_01a|200|0|
outdoor|BBQ smoker|prop_am_bbq_smoker_01a|280|0|
outdoor|Charcoal BBQ|prop_am_charcoal_bbq_fireking_01a|150|0|
outdoor|Fire pit|prop_am_firepit_03a|140|0|
outdoor|Chiminea|prop_am_chiminea_01a|160|0|
outdoor|Patio heater|prop_am_patio_heater_01a|180|0|
outdoor|Umbrella|prop_am_umbrella_souv_01a|60|0|
outdoor|Parasol table|prop_am_table_parasol_01a|180|0|
outdoor|Picnic table|prop_am_table_picnic_01a|220|0|
outdoor|Patio table|prop_am_table_metalpatio_01a|140|0|
outdoor|Small tent|prop_am_camping_tent_s_01a|180|0|
outdoor|Large tent|prop_am_camping_tent_l_01b|320|0|
outdoor|Packed tent|prop_am_camping_packed_tent_01a|60|0|
outdoor|Beach lounger|prop_am_lounger_01a|120|0|
outdoor|Beach lounger 2|prop_am_lounger_02a|120|0|
outdoor|Beach parasol|prop_am_parasol_beach_01a|70|0|
outdoor|Beach towel|prop_am_towel_beach_02a|15|0|
outdoor|Surfboard|prop_am_surfboard_02a|200|0|
outdoor|Kayak paddle|prop_am_kayak_paddle_01a|50|0|
outdoor|Tackle box|prop_am_fishing_tacklebox_01a|50|0|
outdoor|Fishing bucket|prop_am_fishing_bucket_01a|20|0|
outdoor|Rod tripod|prop_am_rod_tripod_01a|40|0|
outdoor|Garden hose|prop_am_garden_hose_01a|25|0|
outdoor|Watering can|prop_am_wateringcan_01a|15|0|
outdoor|Garden light|prop_am_garden_light_01a|35|0|
outdoor|Garden gnome 2|prop_am_gnome_02a|30|0|
outdoor|Flamingo ornament|prop_am_garden_ornament_flamingo_01a|30|0|
outdoor|Inflatable flamingo|prop_am_inflatable_flamingo_01a|40|0|
outdoor|Pool floatie|prop_am_inflatable_floatie_01a|25|0|
outdoor|Firewood log|prop_am_log_03a|10|0|
outdoor|Hay bale seat|prop_am_haybale_seating_01a|40|0|
outdoor|Basketball|prop_am_basketball_01a|15|0|
outdoor|Satellite dish|prop_am_satellite_dish_02a|120|0|
tables|Metal desk|prop_am_desk_metal_01a|180|0|
tables|Office desk (large 2)|prop_am_desk_office_10c|320|0|
tables|Office desk (large 3)|prop_am_desk_office_12a|340|0|
tables|Dressing table|prop_am_table_dressing_01a|220|0|
tables|Dining table 3|prop_am_table_dining_05c|280|0|
tables|Dining table 4|prop_am_table_dining_05d|280|0|
tables|Dining table 5|prop_am_table_dining_06a|280|0|
tables|Dining table 6|prop_am_table_dining_07c|280|0|
tables|Dining table 7|prop_am_table_dining_08a|280|0|
tables|Dining table 8|prop_am_table_dining_09a|280|0|
tables|Dining table 9|prop_am_table_dining_10b|280|0|
tables|Dining table 10|prop_am_table_dining_12b|280|0|
tables|Dining table 11|prop_am_table_dining_13b|280|0|
tables|Dining table 12|prop_am_table_dining_17c|280|0|
tables|Dining table 13|prop_am_table_dining_20a|280|0|
tables|Dining table 14|prop_am_table_dining_24b|280|0|
tables|Dining table 15|prop_am_table_dining_01b|280|0|
tables|Dining table 16|prop_am_table_dining_02b|280|0|
tables|Dining table 17|prop_am_table_dining_04b|280|0|
tables|Coffee table 1|prop_am_table_coffee_01a|140|0|
tables|Coffee table 3|prop_am_table_coffee_02b|140|0|
tables|Coffee table 5|prop_am_table_coffee_05a|140|0|
tables|Coffee table 6|prop_am_table_coffee_09a|140|0|
tables|Coffee table 7|prop_am_table_coffee_12a|140|0|
tables|Coffee table 8|prop_am_table_coffee_13a|140|0|
tables|Coffee table 9|prop_am_table_coffee_16a|140|0|
tables|Coffee table 10|prop_am_table_coffee_17a|140|0|
tables|Coffee table 11|prop_am_table_coffee_23a|140|0|
tables|Coffee table 12|prop_am_table_coffee_26a|140|0|
tables|Coffee table 13|prop_am_table_coffee_26b|140|0|
tables|Coffee table 14|prop_am_table_coffee_27a|140|0|
tables|Coffee table 15|prop_am_table_coffee_27b|140|0|
tables|Coffee table 16|prop_am_table_coffee_34a|140|0|
tables|Side table 1|prop_am_table_side_11a|90|0|
tables|Side table 2|prop_am_table_side_13a|90|0|
tables|Side table 3|prop_am_table_side_15a|90|0|
tables|Side table 4|prop_am_table_side_18a|90|0|
tables|Small side table 1|prop_am_table_side_small_01a|70|0|
tables|Small side table 4|prop_am_table_side_small_05a|70|0|
tables|Small side table 5|prop_am_table_side_small_06a|70|0|
tables|Small side table 6|prop_am_table_side_small_07a|70|0|
tables|Small side table 7|prop_am_table_side_small_08a|70|0|
tables|Small side table 8|prop_am_table_side_small_09a|70|0|
tables|Small side table 9|prop_am_table_side_small_10b|70|0|
tables|Small side table 10|prop_am_table_side_small_12a|70|0|
tables|Small side table 11|prop_am_table_side_small_13a|70|0|
tables|Small side table 12|prop_am_table_side_small_14a|70|0|
tables|Small side table 13|prop_am_table_side_small_14b|70|0|
tables|Small side table 14|prop_am_table_side_small_17a|70|0|
tables|Small side table 15|prop_am_table_side_small_19a|70|0|
tables|Console table 1|prop_am_table_console_02a|200|0|
tables|Console table 2|prop_am_table_console_03a|200|0|
tables|Console table 3|prop_am_table_console_04a|200|0|
tables|Console table 4|prop_am_table_console_05a|200|0|
tables|Console table 5|prop_am_table_console_06a|200|0|
tables|Console table 6|prop_am_table_console_08a|200|0|
tables|Wooden table 1|prop_am_table_wood_05a|170|0|
tables|Wooden table 2|prop_am_table_wood_05b|170|0|
tables|Wooden table 3|prop_am_table_wood_06a|170|0|
tables|Wooden table 4|prop_am_table_wood_07a|170|0|
tables|Wooden table 5|prop_am_table_wood_09a|170|0|
tables|Wooden table 6|prop_am_table_wood_cafe_01a|170|0|
tables|Glass table|prop_am_table_glass_01a|260|0|
tables|Hipster table|prop_am_table_hipster_01a|230|0|
tables|Modern table|prop_am_table_modern_02d|320|0|
tables|Metal table|prop_am_metal_table_01a|120|0|
tables|Metal table 2|prop_am_table_metal_03a|120|0|
tables|Plastic table|prop_am_table_plastic_02a|50|0|
tables|Plastic table 2|prop_am_table_plastic_03a|50|0|
tables|Plastic table 3|prop_am_table_plastic_04a|50|0|
tables|Fast-food table|prop_am_table_fastfood_01a|90|0|
tables|Barrel table|prop_am_table_barrel_01a|70|0|
tables|Folding dining table|prop_am_table_dining_06a_folded|90|0|
tables|Tablecloth table|prop_am_table_cloth_02a|120|0|
tables|Workshop table|prop_am_tool_table_01a|160|0|
tables|Paint table|prop_am_table_paints_01a|110|0|
tables|Plain table 1|prop_am_table_01a|100|0|
tables|Plain table 2|prop_am_table_02a|100|0|
tables|Plain table 3|prop_am_table_03a|100|0|
tables|Plain table 4|prop_am_table_04a|100|0|
tables|Plain table 5|prop_am_table_05a|100|0|
tables|Plain table 6|prop_am_table_08a|100|0|
tables|Plain table 7|prop_am_table_12a|100|0|
tables|Plain table 8|prop_am_table_16a|100|0|
gaming|PC tower|prop_am_pc_tower_04a|900|0.78|
gaming|PC|prop_am_pc_01a|650|0.78|
gaming|PC 2|prop_am_pc_01b|650|0.78|
gaming|Monitor (LCD 2)|prop_am_monitor_lcd_01d|320|0.78|
gaming|Monitor (LCD 3)|prop_am_monitor_lcd_01g|380|0.78|
gaming|Keyboard|prop_am_pc_keyboard_01a|70|0.78|
gaming|Headphones|prop_am_headphones_01a|140|0.78|
gaming|Laptop 2|prop_am_laptop_01b|900|0.78|
gaming|Laptop 3|prop_am_laptop_02b|800|0.78|
gaming|Tablet|prop_am_tablet_01a|350|0.78|
gaming|Tablet 2|prop_am_tablet_02a|350|0.78|
gaming|Desk speaker|prop_am_speaker_01a|90|0.78|
gaming|Desk speaker 2|prop_am_speaker_03a|90|0.78|
gaming|Bookshelf speaker|prop_am_speaker_08a|110|0.78|
gaming|Bookshelf speaker 2|prop_am_speaker_09a|110|0.78|
gaming|Studio microphone|prop_am_microphone_tabletop_02a|160|0.78|
gaming|Internet modem|prop_am_modem_01a|60|0.78|
gaming|Printer|prop_am_printer_02a|120|0.78|
gaming|Desk phone|prop_am_phone_desk_01a|40|0.78|
gaming|Security monitor|prop_am_cctv_monitor_01a|150|0.78|
gaming|Security monitor 2|prop_am_cctv_monitor_03a|150|0.78|
gaming|Turntable|prop_am_turntable_02b|220|0.78|
gaming|Cable box|prop_am_tv_cablebox_01a|50|0.78|
gameroom|Table tennis table|prop_am_table_tennis_01a|900|0|
gameroom|DJ desk|prop_am_dj_desk_01a|700|0|
gameroom|Server rack|prop_am_server_01a|800|0|
gameroom|Server rack 2|prop_am_server_02a|800|0|
gameroom|Server rack 3|prop_am_server_04b|800|0|
gameroom|Server rack 4|prop_am_server_05a|800|0|
gameroom|Server rack 5|prop_am_server_06a|800|0|
gameroom|Server rack 6|prop_am_server_07a|800|0|
gameroom|Small server|prop_am_server_small_01a|400|0|
gameroom|Pool cue|prop_am_pool_cue_01a|40|0|
gameroom|Snack vending machine|prop_am_vending_snacks_01a|900|0|
gameroom|Soda vending machine|prop_am_vending_soda_01a|900|0|
gameroom|Soda vending machine 2|prop_am_vending_soda_02a|900|0|
gameroom|Coffee vending machine|prop_am_vending_coffee_01a|900|0|
gameroom|Water vending machine|prop_am_vending_water_01a|900|0|
seating|Office chair 1|prop_am_chair_office_01a|120|0|
seating|Office chair 2|prop_am_chair_office_01b|120|0|
seating|Office chair 3|prop_am_chair_office_03a|120|0|
seating|Office chair 4|prop_am_chair_office_04a|120|0|
seating|Office chair 5|prop_am_chair_office_06a|120|0|
seating|Office chair 6|prop_am_chair_office_07a|120|0|
seating|Office chair 7|prop_am_chair_office_08a|120|0|
seating|Office chair 8|prop_am_chair_office_09a|120|0|
seating|Office chair 9|prop_am_chair_office_sn42_01a|120|0|
]]
local catalog = {}   -- catalog[cat.id] = { {label=, model=, key=, price=, zoff=, zone=}, ... }
local function loadCatalog()
  local text = vh.read_file(FILE_CATALOG)
  if not text then text = CATALOG_DEFAULT vh.write_file(FILE_CATALOG, text) end
  catalog = {}
  for _, c in ipairs(CATS) do catalog[c.id] = {} end
  for line in text:gmatch("[^\r\n]+") do
    if not line:find("^%s*#") then
      local cat, label, model, price, zoff, zone = line:match("^%s*([^|]*)|([^|]*)|([^|]*)|([^|]*)|?([^|]*)|?([^|]*)")
      cat = cat and cat:gsub("%s", "")
      if cat and catalog[cat] and model and model ~= "" then
        local def
        for _, c in ipairs(CATS) do if c.id == cat then def = c.zone end end
        zone = (zone and zone:gsub("%s", "") or "")
        local mname = model:gsub("%s", "")
        local entry = {cat = cat, label = label, model = mname,
          price = tonumber(price) or 100, zoff = tonumber(zoff) or 0.0, zone = (zone ~= "" and zone ~= "tv") and zone or def}
        setmetatable(entry, {__index = function(t, k)                          -- the model key is looked up when first needed, not for every item at load
          if k == "key" then local v = vh.find_model(t.model) if v then rawset(t, "key", v) end return v end   -- [API Spawning] vh.find_model
        end})
        table.insert(catalog[cat], entry)
      end
    end
  end
end

-- ---------------------------------------------------------------------------------------------------------------------
-- 2. Persistent state: vh.store (claim, anchor, budget, inside flag)  +  rv_layout.json (the furniture)
-- ---------------------------------------------------------------------------------------------------------------------
local S = {
  claim = nil,       -- {ent=, key=, x=,y=,z=,h=}  the claimed RV (ent is the live handle)
  inside = false, ret = nil,
  anchor = nil,      -- {x=,y=,z=,floor=}  world position of the static interior (set with the Anchor hotkey)
  busy = nil, items = {}, nextId = 1, budget = 25000,
  mode = nil,        -- nil | "menu" | "place" | "tv" | "wardrobe"
}
local settings   -- vh.settings table (filled in section 12)

local function saveState()
  if S.claim then vh.store.set("claim", {key = hex(S.claim.key), x = S.claim.x, y = S.claim.y, z = S.claim.z, h = S.claim.h, garaged = S.claim.garaged})  -- [API Storage]
  else vh.store.delete("claim") end
  if S.anchor then vh.store.set("anchor", S.anchor) end
  vh.store.set("budget", S.budget)
  vh.store.set("inside", S.inside)
end
local function loadState()
  local c = vh.store.get("claim")
  if c then S.claim = {key = math.tointeger(tonumber(c.key)), x = c.x, y = c.y, z = c.z, h = c.h, garaged = c.garaged} end
  S.anchor = vh.store.get("anchor")
  S.budget = vh.store.get("budget", S.budget)
  S.layoutModel = vh.store.get("layout_model")
end

local function layoutTable()
  local out = {v = LAYOUT_VERSION, next_id = S.nextId, items = {}}
  for _, it in ipairs(S.items) do
    out.items[#out.items + 1] = {id = it.id, cat = it.cat, label = it.label, model = it.model, key = it.key and hex(it.key) or nil,
      x = round(it.x, 3), y = round(it.y, 3), z = round(it.z, 3), yaw = round(it.yaw, 4), pitch = round(it.pitch or 0, 4), roll = round(it.roll or 0, 4), paid = it.paid, zone = it.zone}
  end
  return out
end
local function saveLayout()
  local out = layoutTable()
  local old = vh.read_file(FILE_LAYOUT)
  if old then vh.write_file("rv_layout.bak", old) end                      -- one-step backup
  vh.write_file(FILE_LAYOUT, vh.json.encode(out))                          -- [API JSON]/[API Files]
end
local function loadLayout()
  S.items = {}
  local text = vh.read_file(FILE_LAYOUT)
  if not text then return end
  local data, why = vh.json.decode(text)
  if type(data) ~= "table" or type(data.items) ~= "table" then log("rv_layout.json not readable: " .. tostring(why)) say("layout file unreadable - kept as is, see log") return end
  S.layoutFrom(data)
end
function S.layoutFrom(data)
  S.items = {}
  S.nextId = data.next_id or S.nextId or 1
  for _, d in ipairs(data.items) do
    local key = d.model and vh.find_model(d.model) or nil
    key = key or (d.key and math.tointeger(tonumber(d.key))) or nil
    S.items[#S.items + 1] = {id = d.id or S.nextId, cat = d.cat, label = d.label or d.model, model = d.model, key = key,
      x = d.x or 0, y = d.y or 0, z = d.z or 0, yaw = d.yaw or 0, pitch = d.pitch or 0, roll = d.roll or 0, paid = d.paid or 0, zone = d.zone or "none"}
    S.nextId = math.max(S.nextId, (d.id or 0) + 1)
  end
end

-- ---------------------------------------------------------------------------------------------------------------------
-- 3. Money: virtual budget (always works). In-game wallet = optional experimental setting.
-- ---------------------------------------------------------------------------------------------------------------------
local Money = {wallet = nil, seen = 0, nextId = 1, announced = false, t0 = vh.ticks()}
-- Game cash. A Lua mod can't touch the game's wallet itself, so the small plugin RVSafehouseMoney.asi does it with ViceHook's moneyGet/moneyAdd
-- and talks to this mod over ViceHook's event bus [lua-api.md "Events": vh.on / vh.emit]. Without the plugin the mod keeps its own virtual budget.
--   plugin -> mod   rvsafehouse.money.balance {v=1, wallet=N}   every second (wallet -1 = the game won't tell)
--                   rvsafehouse.money.result  {v=1, id=N, ok=bool, wallet=N}
--   mod -> plugin   rvsafehouse.money.spend / .add {id=N, amount=N}      .get {}
function Money.pluginUp() return Money.wallet ~= nil and (vh.ticks() - Money.seen) < 5000 end
function Money.useWallet() return (not settings or settings.use_wallet ~= false) and Money.pluginUp() end
function Money.get()
  if Money.useWallet() then return Money.wallet end
  return S.budget
end
local function walletPay(kind, n)       -- kind: "spend" or "add"; the wallet number is updated at once, the plugin confirms a moment later
  n = math.floor(n)
  if n < 1 then return true end
  local id = Money.nextId Money.nextId = id + 1
  Money.wallet = Money.wallet + (kind == "spend" and -n or n)
  Money.pending = Money.pending or {}
  Money.pending[id] = {kind = kind, n = n}
  return vh.emit("rvsafehouse.money." .. kind, {id = id, amount = n})              -- [API Events] vh.emit
end
function Money.spend(n)
  n = math.ceil(n)
  if Money.get() < n then return false end
  if Money.useWallet() then return walletPay("spend", n) end
  S.budget = S.budget - n vh.store.set("budget", S.budget)
  return true
end
function Money.add(n)
  if Money.useWallet() then walletPay("add", n) return end
  S.budget = S.budget + n vh.store.set("budget", S.budget)
end
vh.on("rvsafehouse.money.balance", function(_, v)                                 -- [API Events] vh.on
  if type(v) == "table" and type(v.wallet) == "number" and v.wallet >= 0 then
    Money.seen = vh.ticks()
    if not (Money.pending and next(Money.pending)) then Money.wallet = v.wallet end      -- while a payment is unconfirmed, keep the number we already worked out
    Money.wallet = Money.wallet or v.wallet
    if not Money.announced then Money.announced = true log("money: the RVSafehouseMoney plugin is running, wallet " .. tostring(v.wallet)) end
  end
end)
vh.on("rvsafehouse.money.result", function(_, v)
  if type(v) ~= "table" then return end
  local p = Money.pending and Money.pending[v.id]
  if Money.pending then Money.pending[v.id] = nil end
  if p and v.ok == false then
    log(("money: the game refused to %s $%d (wallet now %s)"):format(p.kind, p.n, tostring(v.wallet)))
    say(p.kind == "spend" and ("the game would not take $" .. p.n .. " from your cash") or ("the game would not pay $" .. p.n .. " into your cash"))
  end
end)
function Money.tick()      -- called a few times a second
  if not Money.checked and vh.ticks() - Money.t0 > 8000 then      -- 8 s after THIS mod loaded (vh.ticks counts from the game start)
    Money.checked = true
    if not Money.pluginUp() then
      log("money: no RVSafehouseMoney plugin answered - using the mod's own budget")
      if settings and settings.use_wallet ~= false then say("paying from the mod's own budget. To pay with your game cash, put RVSafehouseMoney.asi in the mods folder") end
    end
  end
end

-- ---------------------------------------------------------------------------------------------------------------------
-- 4. World helpers (all natives via N())
-- ---------------------------------------------------------------------------------------------------------------------
local function Me() return NV("PLAYER::PLAYER_PED_ID") end                -- [NAT] PLAYER::PLAYER_PED_ID (verified-medium)
local function coordsOf(e) return NV("ENTITY::GET_ENTITY_COORDS", e, true) end   -- [NAT] verified-medium
local function alive(e) return e ~= nil and NV("ENTITY::DOES_ENTITY_EXIST", e) == true end  -- [NAT] corroborated
local function myVehicle() local me = Me() return me and NV("PED::GET_VEHICLE_PED_IS_USING", me, false) or nil end -- [NAT] corroborated, [COOK 19]
local function freezeMe(on) local me = Me() if me then N("ENTITY::FREEZE_ENTITY_POSITION", me, on) end end          -- [NAT] corroborated
local function fwd(h) return -math.sin(h), math.cos(h) end                -- heading (radians) -> forward x,y   [COOK 12], [API Values]

local gz, gn = vh.buffer(8), vh.buffer(32)                                -- [API vh.buffer]
local function groundZ(x, y, fromZ)                                       -- [COOK 13]: MISC::GET_GROUND_Z_AND_NORMAL_FOR_3D_COORD
  local ok, found = NP("MISC::GET_GROUND_Z_AND_NORMAL_FOR_3D_COORD", {x = x, y = y, z = fromZ}, gz, gn)   -- [NAT] corroborated
  if ok and found == true then return gz:f32(0) end
end

local bmin, bmax, dimCache = vh.buffer(16), vh.buffer(16), {}
local dimLogged = 0
local function modelDims(ent)       -- [NAT] MISC::GET_MODEL_DIMENSIONS (natives.h). The game wants the FULL 64-bit model key ([API Spawning] vh.model_key):
  local okk, full = pcall(vh.model_key, ent)                                -- GET_ENTITY_MODEL alone is a truncated 32-bit hash and gave all-zero boxes in-game
  local short = NV("ENTITY::GET_ENTITY_MODEL", ent)
  local ck = (okk and full) or short
  if not ck then return nil end
  if dimCache[ck] == nil then
    dimCache[ck] = false
    for _, m in ipairs({okk and full or false, short or false}) do
      if m then
        for o = 0, 12, 4 do bmin:set_f32(o, 0.0) bmax:set_f32(o, 0.0) end
        local ok = NP("MISC::GET_MODEL_DIMENSIONS", m, bmin, bmax)
        if ok then
          local mn, mx = bmin:vector(0), bmax:vector(0)
          if math.max(mx.x - mn.x, mx.y - mn.y, mx.z - mn.z) > 0.01 then dimCache[ck] = {min = mn, max = mx} break end
          if dimLogged < 6 then dimLogged = dimLogged + 1 log(("dimensions: key %s gave an empty box"):format(string.format("0x%X", m))) end
        end
      end
    end
  end
  return dimCache[ck] or nil
end

local sx, sy = vh.buffer(4), vh.buffer(4)
local function toScreen(p)                                                -- [NAT] GRAPHICS::GET_SCREEN_COORD_FROM_WORLD_COORD (corroborated)
  local ok, vis = NP("GRAPHICS::GET_SCREEN_COORD_FROM_WORLD_COORD", p, sx, sy)
  if ok and vis == true then local x, y = sx:f32(0), sy:f32(0) if x >= 0 and x <= 1 and y >= 0 and y <= 1 then return x, y end end
end

-- RIDE-ALONG MODE: when the anchor was set next to the claimed RV, S.anchor.rv holds the RV's pose at that moment (x, y, z, heading in radians).
-- Everything stored in the layout stays relative to that "base frame"; the helpers below carry it into the RV's CURRENT pose, so the furniture
-- follows the vehicle. Placed pieces are also ATTACHED to the RV (ENTITY::ATTACH_ENTITY_TO_ENTITY, natives.h) so they ride smoothly while driving.
local function vehMode()
  local a = S.anchor
  local rv = S.claim and S.claim.ent
  if a and a.rv and rv and alive(rv) then return rv end
end
local function dHeading()   -- how far the RV has turned since the anchor was set
  local rv = vehMode() if not rv then return 0 end
  return (NV("ENTITY::GET_ENTITY_HEADING", rv) or S.anchor.rv.h) - S.anchor.rv.h
end
local function baseToLocal(a, bx, by, bz)   -- base-frame world point -> RV-local offset (x right, y forward, z up)
  local ra = a.rv
  local dx, dy = bx - ra.x, by - ra.y
  local c, s = math.cos(ra.h), math.sin(ra.h)
  return {x = dx * c + dy * s, y = -dx * s + dy * c, z = bz - ra.z}
end
local function wpos(r)
  local a = S.anchor
  local rv = vehMode()
  if rv then
    local l = baseToLocal(a, a.x + r.x, a.y + r.y, a.floor + r.z)
    local w = NV("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", rv, l)     -- [NAT] natives.h ENTITY (includes the RV's pitch/roll)
    if w and w.x then return {x = w.x, y = w.y, z = w.z} end
  end
  return {x = a.x + r.x, y = a.y + r.y, z = a.floor + r.z}
end
local function toBase(p)    -- current world point -> base frame (inverse of wpos, flat)
  local rv = vehMode()
  if not rv then return p end
  local ra = S.anchor.rv
  local rp = coordsOf(rv) local rh = NV("ENTITY::GET_ENTITY_HEADING", rv)
  if not (rp and rh) then return p end
  local dx, dy = p.x - rp.x, p.y - rp.y
  local c, s = math.cos(rh), math.sin(rh)
  local lx, ly = dx * c + dy * s, -dx * s + dy * c
  local c0, s0 = math.cos(ra.h), math.sin(ra.h)
  return {x = ra.x + lx * c0 - ly * s0, y = ra.y + lx * s0 + ly * c0, z = ra.z + (p.z - rp.z)}
end
local function anchorPos() local a = S.anchor return wpos({x = 0, y = 0, z = a.z - a.floor}) end

-- ---------------------------------------------------------------------------------------------------------------------
-- 5. Fade (no fade native exists: black rectangle) + jobs (step-by-step sequences using vh.wait)
-- ---------------------------------------------------------------------------------------------------------------------
local Fade = {a = 0, target = 0, rate = 0, last = nil}
function Fade.step()
  local now = vh.ticks()
  local dt = Fade.last and (now - Fade.last) or 0
  Fade.last = now
  if Fade.a ~= Fade.target then
    local d = Fade.rate * dt
    Fade.a = Fade.a < Fade.target and math.min(Fade.target, Fade.a + d) or math.max(Fade.target, Fade.a - d)
  end
  if Fade.a > 0 then vh.draw.rect(0, 0, 1, 1, math.floor(Fade.a) & 0xFF) end   -- [API Drawing] colour 0xRRGGBBAA: black + alpha
end
local function fadeTo(target, ms) Fade.target = target Fade.rate = math.abs(target - Fade.a) / math.max(ms, 1) end
function Fade.out(ms) fadeTo(255, ms) for _ = 1, 400 do if Fade.a >= 255 then break end vh.wait(0) end end  -- [API Timers] vh.wait (inside a job only)
function Fade.in_(ms) fadeTo(0, ms) for _ = 1, 400 do if Fade.a <= 0 then break end vh.wait(0) end end
function Fade.snap() Fade.a, Fade.target = 0, 0 end

local function job(tag, fn)    -- run fn as a step-by-step job; only one at a time; always un-freezes and fades back in on error
  if S.busy then return false end
  S.busy = tag
  vh.after(0, function()                                                  -- [API Timers] vh.after
    local ok, err = pcall(fn)
    if not ok then log("job " .. tag .. " failed: " .. tostring(err)) say(tag .. " failed - see ViceHook.log") Fade.snap() freezeMe(false) end
    S.busy = nil
  end)
  return true
end

-- ---------------------------------------------------------------------------------------------------------------------
-- 6. Button prompts ("E" prompt from the game's HUD; falls back to drawn text) + input helpers
-- ---------------------------------------------------------------------------------------------------------------------
local Prompt = {id = nil, text = nil, act = nil}
function Prompt.clear()
  if Prompt.id then pcall(vh.hud.clear, Prompt.id, "prompt") end         -- [API The game's HUD] vh.hud.clear
  Prompt.id, Prompt.text, Prompt.act = nil, nil, nil
end
function Prompt.set(text, act)
  Prompt.act = act
  if text == Prompt.text then return end
  if text then Prompt.at = vh.ticks() end
  Prompt.text = text
end
function Prompt.frame()
  if not Prompt.text then return end
  local ik = (settings and settings.interact_key or "E"):upper()
  vh.block_input(ik)                                                      -- [API Input] vh.block_input: the game must not also use the key
  local usePad = In.last == "pad" and In.havePad
  if usePad and In.havePad then pcall(vh.block_input, "pad") end
  UI.dim()
  local h = 40
  local gw = usePad and UI.hintW({pad = tostring(CFG.pad_interact or "right"):lower(), d = ""}, h) - 22 or UI.hintW({kb = ik, d = ""}, h) - 22
  local tw = UI.tw(Prompt.text, 28)
  local w = gw + tw + 64
  local a = clamp((vh.ticks() - (Prompt.at or 0)) / 150, 0, 1)
  local x, y = UI.W / 2 - w / 2, 905 + (1 - a) * 14
  UI.rect(x, y, w, 64, UI.rgba(0x0B1016, 215 * a))
  UI.rect(x, y + 61, w, 3, UI.rgba(UI.C.accent, 255 * a))
  UI.frameRect(x, y, w, 64, UI.rgba(0xFFFFFF, 22 * a))
  if usePad then UI.hint({pad = tostring(CFG.pad_interact or "right"):lower(), d = ""}, x + 20, y + 12, h) else UI.hint({kb = ik, d = ""}, x + 20, y + 12, h) end
  UI.text(Prompt.text, x + 20 + gw + 16, y + 15, 28, UI.rgba(UI.C.text, 255 * a))
  local pressed = In.pressed(ik)
  if pressed and Prompt.act then local act = Prompt.act Prompt.clear() safe("prompt action", act) end
end

local held = {}

-- ---------------------------------------------------------------------------------------------------------------------
-- 6b. Input layer (keyboard + pad) and the UI kit (every menu and HUD is drawn with these)
--     [API Input] vh.pad() (booleans a b x y lb rb up down left right start back ls rs, sticks lx ly rx ry, triggers lt rt, kind)
--     [API Drawing] vh.draw.rect / line / poly / text, vh.text_width, vh.screen
-- ---------------------------------------------------------------------------------------------------------------------
In.vp, In.vd, In.prev, In.last, In.chord = {}, {}, {}, "kb", false
In.kind = "xbox"
local STICK = 0.55
local PADBTN = {up = true, down = true, left = true, right = true, a = true, b = true, x = true, y = true, lb = true, rb = true, ls = true, rs = true, start = true, back = true}
function In.pressed(k) return vh.key_pressed(k) or In.vp[k] == true end
function In.down(k) return vh.key_down(k) or In.vd[k] == true end
function In.block() vh.block_input("keyboard") if In.havePad then pcall(vh.block_input, "pad") end end
function In.btn(p, name) return PADBTN[name] and p[name] == true or false end
function In.frame()
  local okp, p = pcall(vh.pad)
  local vd = {}
  In.havePad = okp and p ~= nil
  if In.havePad then
    if p.kind then In.kind = p.kind end
    local mode = Showroom.on and "showroom" or S.mode
    local stickNav = mode == "menu" or mode == "place" or mode == "bike" or mode == "food" or mode == "showroom"
    local ly, lx, rx, ry = p.ly or 0, p.lx or 0, p.rx or 0, p.ry or 0
    In.rx, In.ry, In.back = rx, ry, p.back == true
    local lt, rt = (p.lt or 0) > 0.45, (p.rt or 0) > 0.45
    vd.UP = p.up or (stickNav and ly > STICK) or false
    vd.DOWN = p.down or (stickNav and ly < -STICK) or false
    vd.LEFT = p.left or (stickNav and lx < -STICK) or false
    vd.RIGHT = p.right or (stickNav and lx > STICK) or false
    vd.RETURN = p.a or false
    if mode == "text" then vd.ESCAPE = p.b or false else vd.BACK = p.b or false end
    if mode == "place" then
      vd.W, vd.S, vd.Q, vd.E = rt, lt, p.lb or false, p.rb or false
      if p.back then vd.R, vd.T, vd.G, vd.H = ry > STICK, ry < -STICK, rx > STICK, rx < -STICK end   -- right stick turns the camera; hold Back to tilt / roll with it
      vd.TAB, vd.F, vd.B, vd.X = p.y or false, p.ls or false, p.rs or false, p.x or false
      vd.START = p.start or false
    elseif mode == "food" then
      vd.R, vd.F, vd.Q, vd.E = rt, lt, p.lb or false, p.rb or false
      vd.Z, vd.X, vd.C, vd.V = rx < -STICK, rx > STICK, ry > STICK, ry < -STICK
    elseif mode == "bike" or mode == "sit" then
      vd.R, vd.F, vd.Q, vd.E = rt, lt, p.lb or false, p.rb or false
    elseif mode == "showroom" then
      vd.A, vd.D, vd.Q, vd.E = rx < -0.3, rx > 0.3, lt, rt
    elseif mode == nil then
      local ik = (settings and settings.interact_key or "E"):upper()
      vd[ik] = In.btn(p, tostring(CFG.pad_interact or "right"):lower())
    end
    In.chord = p.lb == true and p.back == true and not In.prev.chord
    In.prev.chord = p.lb == true and p.back == true
    local any = p.a or p.b or p.x or p.y or p.lb or p.rb or p.up or p.down or p.left or p.right or p.start or p.back
      or math.abs(lx) > 0.6 or math.abs(ly) > 0.6 or math.abs(rx) > 0.6 or math.abs(ry) > 0.6 or lt or rt
    if any then In.last = "pad" end
  else In.chord = false end
  local vp = {}
  for k, v in pairs(vd) do vp[k] = v and not In.prev[k] or nil end
  for k in pairs(In.prev) do if k ~= "chord" and vd[k] == nil then In.prev[k] = nil end end
  for k, v in pairs(vd) do In.prev[k] = v end
  In.vd, In.vp = vd, vp
end
pcall(vh.on_key, function(key, down) if down then In.last = "kb" end end)   -- [API Input] vh.on_key: the keyboard was used last

local function pulse(key)   -- true on press, then repeats (350 ms delay, 60 ms rate) while held   [API Input] key_pressed / key_down
  local t = vh.ticks()
  if In.pressed(key) then held[key] = t + 350 return true end
  if In.down(key) then
    if held[key] and t >= held[key] then held[key] = t + 60 return true end
  else held[key] = nil end
  return false
end
local function pulse2(a, b) local x, y = pulse(a), pulse(b) return x or y end   -- two keys, one action (poll both: pulse keeps per-key repeat state)

-- ---- UI kit: design pixels (a 1080 px high screen; the width follows the window's shape) ----
UI.C = {accent = 0x2EC4B6, gold = 0xFFB703, text = 0xF4F7FA, dim = 0x8B98A5, off = 0x5A6570, panel = 0x0B1016, red = 0xE5484D,
        green = 0x3DD68C, blue = 0x4C8DFF, yellow = 0xFFD23F}
UI.ar = 16 / 9
local function rgba(rgb, a) return (rgb << 8) | math.floor(clamp(a, 0, 255) + 0.5) end
UI.rgba = rgba
function UI.dim()
  local ok, w, h = pcall(vh.screen)
  if ok and type(w) == "number" and type(h) == "number" and h > 0 then UI.ar = w / h end
  UI.W = 1080 * UI.ar
end
local function X(px) return px / UI.W end
local function Y(py) return py / 1080 end
function UI.rect(x, y, w, h, c) vh.draw.rect(X(x), Y(y), X(w), Y(h), c) end
function UI.vgrad(x, y, w, h, rgb, a1, a2, n)
  n = n or 10
  local sh = h / n
  for i = 0, n - 1 do UI.rect(x, y + i * sh, w, sh + 0.6, rgba(rgb, a1 + (a2 - a1) * (i / math.max(n - 1, 1)))) end
end
function UI.hgrad(x, y, w, h, rgb, a1, a2, n)
  n = n or 12
  local sw = w / n
  for i = 0, n - 1 do UI.rect(x + i * sw, y, sw + 0.6, h, rgba(rgb, a1 + (a2 - a1) * (i / math.max(n - 1, 1)))) end
end
function UI.text(s, x, y, size, c, align, font) vh.draw.text(s, X(x), Y(y), size / 1080, c, align or 0, font or 0) end
function UI.shadow(s, x, y, size, c, align, font)
  UI.text(s, x + 1.5, y + 1.5, size, 0x000000A0, align, font) UI.text(s, x, y, size, c, align, font)
end
function UI.tw(s, size)   -- width of a text in design pixels
  local ok, w = pcall(vh.text_width, s, size / 1080)
  if ok and type(w) == "number" and w > 0 then return w * UI.W end
  return #tostring(s) * size * 0.52
end
function UI.frameRect(x, y, w, h, c) UI.rect(x, y, w, 1.5, c) UI.rect(x, y + h - 1.5, w, 1.5, c) UI.rect(x, y, 1.5, h, c) UI.rect(x + w - 1.5, y, 1.5, h, c) end
function UI.panel(x, y, w, h, a)   -- dark glass: soft shade, bright top edge, thin border
  a = a or 225
  UI.vgrad(x, y, w, h, 0x0E141B, a, a * 0.88, 8)
  UI.rect(x, y, w, 2, rgba(UI.C.accent, 200))
  UI.frameRect(x, y, w, h, 0xFFFFFF18)
end
function UI.tri(cx, cy, r, dir, c)   -- small triangle: dir 1 right, -1 left, 2 up, -2 down
  local pts
  if dir == 1 then pts = {cx - r * 0.6, cy - r, cx - r * 0.6, cy + r, cx + r * 0.9, cy}
  elseif dir == -1 then pts = {cx + r * 0.6, cy - r, cx + r * 0.6, cy + r, cx - r * 0.9, cy}
  elseif dir == 2 then pts = {cx - r, cy + r * 0.6, cx + r, cy + r * 0.6, cx, cy - r * 0.9}
  else pts = {cx - r, cy - r * 0.6, cx + r, cy - r * 0.6, cx, cy + r * 0.9} end
  local t = {}
  for i = 1, #pts, 2 do t[#t + 1] = X(pts[i]) t[#t + 1] = Y(pts[i + 1]) end
  vh.draw.poly(t, c)
end
function UI.disc(cx, cy, r, c)
  local t = {}
  for i = 0, 19 do local a = i / 20 * math.pi * 2 t[#t + 1] = X(cx + math.cos(a) * r) t[#t + 1] = Y(cy + math.sin(a) * r) end
  vh.draw.poly(t, c)
end
function UI.line(x1, y1, x2, y2, w, c) vh.draw.line(X(x1), Y(y1), X(x2), Y(y2), w / 1080, c) end

-- button glyphs. Returns the width drawn. name = pad button or a keyboard cap text
local PADCAP = {
  xbox = {lb = "LB", rb = "RB", lt = "LT", rt = "RT", ls = "LS", rs = "RS", lstick = "L Stick", rstick = "R Stick", dpad = "D-Pad", start = "Menu", back = "View",
          up = "Up", down = "Down", left = "Left", right = "Right"},
  playstation = {lb = "L1", rb = "R1", lt = "L2", rt = "R2", ls = "L3", rs = "R3", lstick = "L Stick", rstick = "R Stick", dpad = "D-Pad", start = "Options", back = "Share",
          up = "Up", down = "Down", left = "Left", right = "Right"},
}
local FACE = {a = "green", b = "red", x = "blue", y = "yellow"}
local DPADG = {up = true, down = true, left = true, right = true, dpad = true}
function UI.cap(label, x, y, h, c)   -- a keycap / pill; x = left; returns width
  local w = math.max(h, UI.tw(label, h * 0.58) + h * 0.7)
  UI.rect(x, y, w, h, 0x00000090)
  UI.rect(x, y + h - 3, w, 3, rgba(c or 0xFFFFFF, 90))
  UI.frameRect(x, y, w, h, rgba(c or 0xFFFFFF, 150))
  UI.text(label, x + w / 2, y + h * 0.17, h * 0.58, 0xFFFFFFFF, 1)
  return w
end
function UI.padGlyph(name, x, y, h)
  local kind = In.kind == "playstation" and "playstation" or "xbox"
  if FACE[name] then
    local cx, cy, r = x + h / 2, y + h / 2, h / 2
    if kind == "xbox" then
      UI.disc(cx, cy, r, rgba(UI.C[FACE[name]], 235))
      UI.text(name:upper(), cx, y + h * 0.16, h * 0.62, 0x101418FF, 1)
    else
      UI.disc(cx, cy, r, 0x20262EF0)
      local c = ({a = 0x7CB7FF, b = 0xFF6B6B, x = 0xFF8FD0, y = 0x5FE0B0})[name]
      c = rgba(c, 255)
      local s = r * 0.5
      if name == "a" then UI.line(cx - s, cy - s, cx + s, cy + s, 3, c) UI.line(cx - s, cy + s, cx + s, cy - s, 3, c)
      elseif name == "b" then
        UI.disc(cx, cy, s * 1.15, c) UI.disc(cx, cy, s * 0.7, 0x20262EFF)
      elseif name == "x" then UI.rect(cx - s, cy - s, s * 2, s * 2, c) UI.rect(cx - s + 3, cy - s + 3, s * 2 - 6, s * 2 - 6, 0x20262EFF)
      else UI.tri(cx, cy + s * 0.1, s * 1.2, 2, c) UI.tri(cx, cy + s * 0.3, s * 0.6, 2, 0x20262EFF) end
    end
    return h
  end
  if DPADG[name] then   -- a d-pad icon: a cross with the pressed side lit
    local cx, cy, a, b = x + h / 2, y + h / 2, h * 0.17, h * 0.5
    local function arm(dx, dy, on)
      local c = on and 0xFFFFFFFF or 0x5A6570FF
      UI.rect(cx + (dx == 0 and -a or (dx > 0 and a * 0.4 or -b)), cy + (dy == 0 and -a or (dy > 0 and a * 0.4 or -b)), dx == 0 and a * 2 or (b - a * 0.4), dy == 0 and a * 2 or (b - a * 0.4), c)
    end
    UI.disc(cx, cy, h * 0.52, 0x20262EE0)
    arm(0, -1, name == "up" or name == "dpad") arm(0, 1, name == "down" or name == "dpad")
    arm(-1, 0, name == "left" or name == "dpad") arm(1, 0, name == "right" or name == "dpad")
    UI.rect(cx - a, cy - a, a * 2, a * 2, name == "dpad" and 0xFFFFFFFF or 0x5A6570FF)
    return h
  end
  return UI.cap(PADCAP[kind][name] or name:upper(), x, y, h, 0xCCDDEE)
end
-- one hint: {kb = "Enter", pad = "a", d = "Select"} (pad can be "lt/rt": several glyphs)
function UI.hintW(it, h)
  local dev = In.last == "pad" and In.havePad and "pad" or "kb"
  local g = dev == "pad" and it.pad or it.kb
  if not g then return 0 end
  local w = 0
  for part in tostring(g):gmatch("[^/]+") do
    if dev == "pad" then w = w + ((FACE[part] or DPADG[part]) and h or math.max(h, UI.tw(PADCAP[In.kind == "playstation" and "playstation" or "xbox"][part] or part:upper(), h * 0.58) + h * 0.7)) + 6
    else w = w + math.max(h, UI.tw(part, h * 0.58) + h * 0.7) + 6 end
  end
  return w + UI.tw(it.d, h * 0.7) + 22
end
function UI.hint(it, x, y, h)   -- draws one hint from the left; returns the x after it
  local dev = In.last == "pad" and In.havePad and "pad" or "kb"
  local g = dev == "pad" and it.pad or it.kb
  if not g then return x end
  for part in tostring(g):gmatch("[^/]+") do
    if dev == "pad" then x = x + UI.padGlyph(part, x, y, h) + 6 else x = x + UI.cap(part, x, y, h, 0xCCDDEE) + 6 end
  end
  if it.d ~= "" then UI.text(it.d, x + 2, y + h * 0.12, h * 0.7, rgba(UI.C.text, 230)) end
  return x + UI.tw(it.d, h * 0.7) + 22
end
function UI.hints(list, x, y, h, align)   -- a row of hints; align 0 left, 1 centre, 2 right of x
  h = h or 30
  local total = 0
  for _, it in ipairs(list) do total = total + UI.hintW(it, h) end
  if align == 1 then x = x - total / 2 elseif align == 2 then x = x - total end
  for _, it in ipairs(list) do x = UI.hint(it, x, y, h) end
  return total
end
-- a card of hints in columns (for the long control lists)
function UI.controls(list, x, y, w, cols, h)
  h = h or 28
  local rowH, colW = h + 10, w / cols
  for i, it in ipairs(list) do
    local c, r = (i - 1) % cols, (i - 1) // cols
    UI.hint(it, x + c * colW, y + r * rowH, h)
  end
  return math.ceil(#list / cols) * rowH
end
local function wrapText(s, n)
  local lines, cur = {}, ""
  for word in tostring(s):gmatch("%S+") do
    if #cur + #word + 1 > n and cur ~= "" then lines[#lines + 1] = cur cur = word else cur = (cur == "" and word) or (cur .. " " .. word) end
  end
  if cur ~= "" then lines[#lines + 1] = cur end
  return lines
end
UI.wrap = wrapText

-- messages: cards bottom left
function Msg.draw()
  UI.dim()
  local now = vh.ticks()
  for i = #Msg.list, 1, -1 do if now - Msg.list[i].at > 6500 then table.remove(Msg.list, i) end end
  local y = 1080 - 150
  for i = #Msg.list, 1, -1 do
    local m = Msg.list[i]
    local age = now - m.at
    local a = clamp(math.min(age / 200, (6500 - age) / 500), 0, 1)
    local body = m.t:gsub("^" .. MOD:gsub("%p", "%%%0") .. ": ", "")
    local lines = wrapText(body, 62)
    local w = 0
    for _, l in ipairs(lines) do w = math.max(w, UI.tw(l, 24)) end
    w = math.max(w + 70, 300)
    local h = 40 + #lines * 30
    local x = 56 + (1 - a) * -30
    y = y - h - 10
    UI.rect(x, y, w, h, rgba(0x0B1016, 220 * a))
    UI.rect(x, y, 5, h, rgba(UI.C.accent, 255 * a))
    UI.frameRect(x, y, w, h, rgba(0xFFFFFF, 20 * a))
    UI.text("THAT RV LIFE", x + 22, y + 8, 14, rgba(UI.C.accent, 255 * a))
    for li, l in ipairs(lines) do UI.text(l, x + 22, y + 26 + (li - 1) * 30, 24, rgba(UI.C.text, 255 * a)) end
  end
end

-- ---------------------------------------------------------------------------------------------------------------------
-- 7. Furniture objects: spawn / transform / release (Pool)
-- ---------------------------------------------------------------------------------------------------------------------
local Pool = {canDelete = nil, parked = {}}
local function setCollision(e, on) N("ENTITY::SET_ENTITY_COLLISION", e, on, on, on) end   -- [NAT] corroborated (3rd flag unknown: same as the 1st)
function Pool.release(ent, key)
  if not ent or not alive(ent) then return end
  pcall(vh.native, "ENTITY::DETACH_ENTITY", ent, true, true)                -- [NAT] natives.h (no-op when not attached)
  if Pool.canDelete ~= false then
    N("ENTITY::SET_ENTITY_AS_MISSION_ENTITY", ent, true, true)              -- [NAT] corroborated
    pcall(vh.native, "ENTITY::DELETE_ENTITY", ent)                          -- [NAT] corroborated; `Any` arg: the binding may refuse an entity
    if alive(ent) then pcall(vh.native, "OBJECT::DELETE_OBJECT", ent) end   -- [NAT] corroborated
    if not alive(ent) then Pool.canDelete = true return end
    if Pool.canDelete == nil then Pool.canDelete = false log("objects cannot be deleted from Lua on this build: hiding and re-using them instead") end
  end
  N("ENTITY::SET_ENTITY_VISIBLE", ent, false)                               -- [NAT] corroborated
  setCollision(ent, false)
  N("ENTITY::FREEZE_ENTITY_POSITION", ent, true)
  local pos = coordsOf(ent)
  if pos then N("ENTITY::SET_ENTITY_COORDS", ent, {x = pos.x, y = pos.y, z = pos.z - 300.0}, false, false, false, false, -1.0) end
  Pool.parked[key or 0] = Pool.parked[key or 0] or {}
  table.insert(Pool.parked[key or 0], ent)
end
function Pool.acquire(key)
  local list = Pool.parked[key]
  while list and #list > 0 do
    local e = table.remove(list)
    if alive(e) then N("ENTITY::SET_ENTITY_VISIBLE", e, true) return e end
  end
end
local function placeEntity(e, r, yaw, pitch, roll)   -- r = offset from the anchor; angles in radians
  local p = wpos(r)
  N("ENTITY::SET_ENTITY_COORDS", e, p, false, false, false, false, -1.0)    -- [NAT] verified-medium, [COOK 12]
  yaw = yaw + dHeading()                                                    -- ride-along mode: the room turns with the RV
  if (pitch and pitch ~= 0) or (roll and roll ~= 0) then
    -- full rotation: x = pitch, y = roll, z = yaw, order 2 (same call as cookbook recipe: SET_ENTITY_ROTATION(car, {x,y,z}, 2, true))
    N("ENTITY::SET_ENTITY_ROTATION", e, {x = pitch or 0, y = roll or 0, z = yaw}, 2, true)   -- [NAT] natives.h SET_ENTITY_ROTATION, [COOK 364]
  else
    N("ENTITY::SET_ENTITY_HEADING", e, yaw)                                  -- [NAT] corroborated (radians)
  end
end
local function makeObject(key, r, yaw, pitch, roll)
  local e = Pool.acquire(key) or vh.spawn_object(key, wpos(r))              -- [API Spawning] vh.spawn_object
  if not e then return nil end
  if vehMode() then                                                          -- ride-along: a prop born inside the RV's hull with collision on shoves (tips) the RV
    setCollision(e, false) N("ENTITY::FREEZE_ENTITY_POSITION", e, true)
  end
  placeEntity(e, r, yaw, pitch, roll)
  return e
end
local Ride = {last = nil, solidOn = false}
local function solidify(e, nocol)       -- final state of a placed piece (nocol: barricades/coverings never collide)
  N("ENTITY::RESET_ENTITY_ALPHA", e)                                         -- [NAT] corroborated
  setCollision(e, not nocol and (not vehMode() or Ride.solidOn))             -- ride-along pieces collide only while the RV is parked and held still
  N("ENTITY::FREEZE_ENTITY_POSITION", e, true)
end
-- Ride-along WITHOUT physics attachment: ATTACH_ENTITY_TO_ENTITY made the RV tip over / not follow, so pieces are frozen, non-colliding props that the
-- script re-positions from the RV's pose (Ride.follow, every frame while the RV moves). Nothing can push the RV.
local function attachToRV(e, r, yaw, pitch, roll, nocol)
  if not vehMode() then return end
  N("ENTITY::FREEZE_ENTITY_POSITION", e, true)
  setCollision(e, Ride.solidOn and not nocol)
  Ride.dirty = true
end
local Cur   -- the piece being placed (assigned in the Decorator section)
function Ride.hold(on)   -- hold the RV still while you are inside it (furniture appearing in its hull can no longer push it over); release for driving
  local rv = vehMode()
  if not rv then return end
  local want = on and not myVehicle()
  if Ride.held ~= want then
    Ride.held = want
    N("ENTITY::FREEZE_ENTITY_POSITION", rv, want and true or false)       -- [NAT] natives.h ENTITY::FREEZE_ENTITY_POSITION
  end
end
-- Solid furniture while PARKED: the RV is frozen in place (nothing can push or tip it) and the pieces collide, so you can stand on them / climb on the roof.
-- Before the RV is driven the collision goes OFF first and only then is the RV released (solid pieces inside a moving hull are what tipped it over).
function Ride.solidWanted()
  if not (settings and settings.solid_parked) then return false end
  local rv = vehMode()
  if not rv or myVehicle() or vh.ticks() < (Ride.settleUntil or 0) then return false end
  return Ride.held or (NV("ENTITY::GET_ENTITY_SPEED", rv) or 0) < 0.5      -- [NAT] natives.h ENTITY::GET_ENTITY_SPEED
end
function Ride.setSolid(on)
  if Ride.solidOn == on then return end
  Ride.solidOn = on
  for _, it in ipairs(S.items) do
    if it.ent and alive(it.ent) and not isFlat(it.cat) and not (Cur and Cur.ent == it.ent) then setCollision(it.ent, on) end
  end
end
function Ride.follow()
  local rv = vehMode()
  if not rv then Ride.last = nil return end
  local p, h = coordsOf(rv), NV("ENTITY::GET_ENTITY_HEADING", rv)
  if not (p and h) then return end
  local L = Ride.last
  if L and math.abs(L.x - p.x) < 0.003 and math.abs(L.y - p.y) < 0.003 and math.abs(L.z - p.z) < 0.003 and math.abs(L.h - h) < 0.0005 and not Ride.dirty then return end
  Ride.last = {x = p.x, y = p.y, z = p.z, h = h} Ride.dirty = false
  for _, it in ipairs(S.items) do
    if it.ent and alive(it.ent) and not it.loose and not (Cur and Cur.ent == it.ent) then placeEntity(it.ent, it, it.yaw, it.pitch or 0, it.roll or 0) end
  end
end
local function ghostify(e)       -- preview state: no collision, slightly see-through
  setCollision(e, false)
  N("ENTITY::SET_ENTITY_ALPHA", e, 150, false)                               -- [NAT] corroborated
  N("ENTITY::FREEZE_ENTITY_POSITION", e, true)
end

local Furn = {}
function Furn.spawnAll()
  Ride.dirty = true
  Ride.hold(true)                                                             -- freeze the RV before any prop appears in it
  vh.after(0, function() safe("spawn furniture", function()
    for _, it in ipairs(S.items) do
      if (S.inside or vehMode()) and it.key and not (it.ent and alive(it.ent)) then
        it.loose = nil it.ent = makeObject(it.key, it, it.yaw, it.pitch, it.roll)
        if it.ent then solidify(it.ent, isFlat(it.cat)) attachToRV(it.ent, it, it.yaw, it.pitch, it.roll, isFlat(it.cat)) else log("could not spawn " .. tostring(it.model)) end
        vh.wait(0)                                                             -- one per frame: no hitch
      end
    end
  end) end)
end
function Furn.despawnAll() for _, it in ipairs(S.items) do if it.ent then Pool.release(it.ent, it.key) it.ent = nil it.loose = nil end end end

-- ---------------------------------------------------------------------------------------------------------------------
-- 8. RV claim + blip
-- ---------------------------------------------------------------------------------------------------------------------
local Fleet = {parked = {}}  -- every RV you own: one out in the world, the rest waiting in the lot
local Profiles = {}  -- one saved interior + furniture layout per RV model (swapping models keeps each)
local Defaults = {}  -- a ready-made interior (anchor + zone spots) for each RV model, shipped in rv_defaults.json
local Look = {}     -- the RV's paint and tint, remembered (defined below, with the dealer)
local Claim = {marker = nil, lastSave = 0, confirmUntil = 0}
local Dealer = {}   -- defined further down (needs Spots and the menu screens)
local Menu          -- forward
local Bike          -- forward (the bike rack module, defined before zoneTick)
local function modelNameOf(v) local k = vh.model_key(v) return (vh.model_name(k) or ""):lower(), k end   -- [API Spawning]
local function looksLikeRV(name)
  if settings and settings.any_vehicle then return true end
  for w in CFG.rv_words:gmatch("[^,%s]+") do if name:find(w:lower(), 1, true) then return true end end
  return false
end
function Claim.refreshMarker()
  if Claim.marker then pcall(vh.marker_remove, Claim.marker) Claim.marker = nil end   -- [API Game features]
  Claim.markerGaraged = S.claim and S.claim.garaged or false
  if S.claim and S.claim.garaged then return end                                       -- stored in the lot: no map icon
  if S.claim and S.claim.ent and alive(S.claim.ent) and has("marker_add_for") then
    Claim.marker = vh.marker_add_for(S.claim.ent, "safehouse")                          -- follows the vehicle
  elseif S.claim and has("marker_add") then
    Claim.marker = vh.marker_add({x = S.claim.x, y = S.claim.y, z = S.claim.z}, "safehouse")  -- last known spot
  end
end
function Claim.tick()   -- keep the handle alive, re-find the RV after a restart, remember where it was left
  local c = S.claim
  if not c or c.garaged then return end      -- stored in the lot: nothing to look for
  if c.ent and alive(c.ent) and vh.ticks() - (Look.at or 0) > 4000 then Look.at = vh.ticks() Look.capture() end
  if not (c.ent and alive(c.ent)) then
    c.ent = nil
    local me = Me() local pos = me and coordsOf(me)
    if pos and dist(pos, c) < 150 then   -- near its last spot: look for it
      local v = NV("VEHICLE::GET_CLOSEST_VEHICLE", {x = c.x, y = c.y, z = c.z}, 30.0, 0, 70)
      if v and vh.model_key(v) == c.key then c.ent = v Claim.refreshMarker() end
    end
    return
  end
  if not S.inside and not myVehicle() and vh.ticks() - Claim.lastSave > 10000 then   -- parked: store its spot (rarely: store writes a file)
    local p = coordsOf(c.ent)
    if p and dist(p, c) > 3 then
      c.x, c.y, c.z, c.h = p.x, p.y, p.z, NV("ENTITY::GET_ENTITY_HEADING", c.ent) or c.h
      saveState()
    end
    Claim.lastSave = vh.ticks()
  end
end

-- ---------------------------------------------------------------------------------------------------------------------
-- 9. Interior enter / exit
-- ---------------------------------------------------------------------------------------------------------------------
local Interior = {}
local function doorGeometry(rv)   -- door point + the spot/heading beside the door on the outside
  local dims = modelDims(rv)
  local half = dims and (dims.max.x - dims.min.x) / 2 or 1.3
  local side = CFG.door_side:lower() == "left" and -1 or 1
  local door = NV("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", rv, {x = side * (half + 0.2), y = CFG.door_y, z = 0.0})  -- [NAT] verified-high
  local out = NV("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", rv, {x = side * (half + 1.4), y = CFG.door_y, z = 0.0})
  local h = NV("ENTITY::GET_ENTITY_HEADING", rv) or 0
  return door, out, side > 0 and h - math.pi / 2 or h + math.pi / 2         -- heading that faces away from the door
end
moveMe = function(pos, heading, keepFrozen)     -- teleport the player and wait (up to 5 s) for ground collision to load  [COOK 13]
  local me = Me()
  if not me then return false end
  N("ENTITY::FREEZE_ENTITY_POSITION", me, true)
  N("STREAMING::REQUEST_COLLISION_AT_COORD", pos)                             -- [NAT] corroborated
  N("ENTITY::SET_ENTITY_COORDS", me, pos, false, false, false, false, -1.0)   -- [NAT] verified-medium
  if heading then N("ENTITY::SET_ENTITY_HEADING", me, heading) end
  local loaded = false
  for _ = 1, 50 do
    if NV("ENTITY::HAS_COLLISION_LOADED_AROUND_ENTITY", me) then loaded = true break end   -- [NAT] corroborated
    N("STREAMING::REQUEST_COLLISION_AT_COORD", pos)
    vh.wait(100)
  end
  if not keepFrozen then N("ENTITY::FREEZE_ENTITY_POSITION", me, false) end    -- keepFrozen: the caller releases the player once it knows there is a floor
  return loaded
end
function Interior.spawnPoint()
  local a = S.anchor
  local fx, fy = fwd(a.h or 0)
  if vehMode() then return wpos({x = 0, y = 0, z = a.z - a.floor + 0.05}) end   -- inside the RV: exactly the spot you anchored on (no offset: it could be inside a wall/seat and shove the RV)
  return {x = a.x + fx * CFG.entry_forward, y = a.y + fy * CFG.entry_forward, z = a.z}
end
function Interior.enter()
  if not S.anchor then say("this RV has no interior set up yet: step inside it and use the set-up prompt") return end
  local rv = S.claim and S.claim.ent
  if not (rv and alive(rv)) then say("your RV isn't loaded here") return end
  if vehMode() then      -- ride-along: the interior IS the RV. No teleport inside (that threw you onto the roof): walk in through the door.
    job("enter", function()
      local door, out, heading = doorGeometry(rv)
      if out then freezeMe(true) moveMe(out, heading) freezeMe(false) end
      say("walk in through the RV's door - the furniture and prompts work as soon as you are inside")
    end)
    return
  end
  job("enter", function()
    local door, out, heading = doorGeometry(rv)
    local me = Me()
    local back = out or (me and coordsOf(me)) or {x = S.claim.x, y = S.claim.y, z = S.claim.z}
    S.ret = {x = back.x, y = back.y, z = back.z, h = heading or 0}
    freezeMe(true) Fade.out(600)
    local meNow = Me()
    local rideIn = vehMode() ~= nil
    if rideIn and meNow then setCollision(meNow, false) end                  -- like your noclip: no collision with the RV while you slip inside, so nothing gets pushed or flipped
    local ok = moveMe(Interior.spawnPoint(), (S.anchor.h or 0) + dHeading(), rideIn)
    if rideIn then
      meNow = Me()
      if meNow then
        N("ENTITY::FREEZE_ENTITY_POSITION", meNow, true)
        vh.wait(300)
        setCollision(meNow, true)                                             -- collision back on while still frozen exactly at floor height, then release
        vh.wait(300)
      end
    end
    local p = Me() and coordsOf(Me())
    if not ok and not vehMode() and not (p and groundZ(p.x, p.y, p.z + 1.0)) then   -- nothing solid at the anchor: don't let the player fall forever
      moveMe(S.ret, S.ret.h) Fade.in_(600) freezeMe(false)
      say("no floor loaded at the interior anchor - moved you back. Re-set the Anchor inside a real interior")
      return
    end
    S.inside = true saveState()
    Furn.spawnAll()
    Fade.in_(700) freezeMe(false)
  end)
end
function Interior.exit(silent)
  job("exit", function()
    freezeMe(true) if not silent then Fade.out(600) end
    if not vehMode() then Furn.despawnAll() end                               -- ride-along furniture stays on the RV
    local rv = S.claim and S.claim.ent
    local to = S.ret
    if rv and alive(rv) then local _, out, h = doorGeometry(rv) if out then to = {x = out.x, y = out.y, z = out.z, h = h} end end
    if to then moveMe({x = to.x, y = to.y, z = to.z}, to.h) end
    S.inside = false saveState()
    if not silent then Fade.in_(600) end freezeMe(false)
  end)
end

-- ---------------------------------------------------------------------------------------------------------------------
-- 10. Interactive zones: Sleep / Wardrobe / Eat
-- ---------------------------------------------------------------------------------------------------------------------
local ZONE_TEXT = {sleep = "Sleep", wardrobe = "Change outfit", eat = "Open the fridge"}
-- Zone spots you set yourself (F9 > Set zone spots): saved relative to the anchor, so they ride with the RV. Override placed props and defaults.
local Spots = {data = vh.store.get("spots", {})}
local SPOT_NAMES = {{"eat", "Fridge / food"}, {"sleep", "Bed (sleep)"}, {"wardrobe", "Wardrobe"}}

-- Moving the anchor (or switching to another RV of the same model) must NOT move your furniture: re-express every piece and spot in the new base frame.
local function carryFurniture(old, newA)
  if not (old and old.rv and newA and newA.rv and #S.items + (next(Spots.data) and 1 or 0) > 0) then return end
  local c1, s1 = math.cos(newA.rv.h), math.sin(newA.rv.h)
  local function carry(r, yaw)
    local l = baseToLocal(old, old.x + r.x, old.y + r.y, old.floor + r.z)             -- RV-local position under the OLD anchor
    local wx = newA.rv.x + l.x * c1 - l.y * s1
    local wy = newA.rv.y + l.x * s1 + l.y * c1
    local wz = newA.rv.z + l.z
    return {x = wx - newA.x, y = wy - newA.y, z = wz - newA.floor}, (yaw or 0) - old.rv.h + newA.rv.h
  end
  for _, it in ipairs(S.items) do
    local r, y = carry(it, it.yaw) it.x, it.y, it.z, it.yaw = r.x, r.y, r.z, y
  end
  for _, sp in pairs(Spots.data) do
    local r, y = carry(sp, sp.h) sp.x, sp.y, sp.z, sp.h = r.x, r.y, r.z, y
  end
  vh.store.set("spots", Spots.data) saveLayout()
end

-- --- RV dealer: a spot on the map (default Sunrise RV Park) where you buy an RV; it is spawned beside you and claimed as your safehouse ---
-- --- Defaults: a model's interior (where its floor is, and the fridge / bed / TV / radio / wardrobe spots) so a new owner needs no setup ---
-- Made by the mod author: set the interior up once in the RV, then F9 > "Save this interior as the default for this RV model".
-- [API Files] vh.read_file / vh.write_file, [API JSON] vh.json
local FILE_DEFAULTS = "rv_defaults.json"
function Defaults.name(key) return (key and vh.model_name(key)) or (key and hex(key)) or "?" end
function Defaults.read()
  local text = vh.read_file(FILE_DEFAULTS)
  if text then
    local d = vh.json.decode(text)
    if type(d) == "table" and type(d.models) == "table" then return d end
  end
  return {v = 1, models = {}}
end
function Defaults.get(key)
  if Defaults.cache == nil then Defaults.cache = Defaults.read() end
  return Defaults.cache.models[Defaults.name(key)]
end
function Defaults.apply(def, pos, rh)        -- put the model's ready-made interior into an RV standing at pos, heading rh
  local c, s = math.cos(rh), math.sin(rh)
  S.anchor = {x = pos.x + def.x * c - def.y * s, y = pos.y + def.x * s + def.y * c, z = pos.z + def.z, floor = pos.z + def.floor,
              h = (def.h or 0) + rh, rv = {x = pos.x, y = pos.y, z = pos.z, h = rh}}
  Spots.data = {}
  for t, sp in pairs(def.spots or {}) do local one = {} for k, v in pairs(sp) do one[k] = v end Spots.data[t] = one end
  vh.store.set("spots", Spots.data)
end
local FILE_DEALER = "rv_dealer.txt"
local DEALER_TEMPLATE = "# RV dealer list: name|model|price     (model = the name in ViceMenu's vehicle spawn list)\n"
function Dealer.list()
  local text = vh.read_file(FILE_DEALER)
  if not text then
    local line = ""
    if S.claim and S.claim.key then                                              -- seed the list with the RV you already own
      local nm = vh.model_name(S.claim.key)
      if nm then line = "Willard Trotter|" .. nm .. "|12000\n" end
    end
    text = DEALER_TEMPLATE .. line
    vh.write_file(FILE_DEALER, text)
  end
  local list = {}
  for ln in text:gmatch("[^\r\n]+") do
    ln = ln:match("^%s*(.-)%s*$")
    if ln ~= "" and ln:sub(1, 1) ~= "#" then
      local n, m, p = ln:match("^([^|]+)|([^|]+)|(%d+)")
      if n then list[#list + 1] = {name = n:match("^%s*(.-)%s*$"), model = m:match("^%s*(.-)%s*$"), price = tonumber(p)} end
    end
  end
  return list
end
function Dealer.pos()      -- a spot saved with the F9 button wins over the config default
  local d = vh.store.get("dealer_pos")
  if type(d) == "table" and d.x and d.y then return d.x, d.y end
  return CFG.dealer_x, CFG.dealer_y
end
function Dealer.here(p)    -- are we at the dealer?
  if CFG.dealer_enabled == 0 then return false end
  local x, y = Dealer.pos()
  return math.sqrt((p.x - x) ^ 2 + (p.y - y) ^ 2) < CFG.dealer_radius
end
function Dealer.blip()   -- the map marker shows from afar and goes away when you are at the shop (its in-world icon would hang in the sky)
  if CFG.dealer_enabled == 0 or not has("marker_add") then return end
  local x, y = Dealer.pos()
  local me = Me() local p = me and coordsOf(me)
  local d = p and math.sqrt((p.x - x) ^ 2 + (p.y - y) ^ 2) or 1e9
  if Dealer.marker and d < 70 then pcall(vh.marker_remove, Dealer.marker) Dealer.marker = nil return end   -- [API Game features] vh.marker_remove
  if Dealer.marker or d < 90 then return end
  Dealer.marker = vh.marker_add({x = x, y = y, z = 30.0}, "safehouse")   -- [API Game features] vh.marker_add: on the map and minimap, re-added on every load
  if Dealer.marker then            -- [lua-api.md] vh.marker_name / marker_colour / marker_scale: label, gold, bigger so it is easy to find
    pcall(vh.text_label, "RVSH_LAKELAND", "Lakeland RV Sales")                  -- [lua-api.md] vh.text_label: the game shows this text for the label key; marker_name takes a label key, not plain text
    pcall(vh.marker_name, Dealer.marker, "RVSH_LAKELAND")
    pcall(vh.marker_colour, Dealer.marker, "gold")
    pcall(vh.marker_scale, Dealer.marker, 1.4)
  end
end
function Dealer.spawnSpot()
  local d = vh.store.get("dealer_spawn")
  if type(d) == "table" and d.x and d.y and d.z then return d end
end
function Dealer.transplant(old, pos, rh)    -- the anchor of the old RV, expressed in a new RV standing at pos/rh
  local l = baseToLocal(old, old.x, old.y, old.z)
  local lf = baseToLocal(old, old.x, old.y, old.floor)
  local c, s = math.cos(rh), math.sin(rh)
  return {x = pos.x + l.x * c - l.y * s, y = pos.y + l.x * s + l.y * c, z = pos.z + l.z, floor = pos.z + lf.z,
          h = (old.h or 0) - old.rv.h + rh, rv = {x = pos.x, y = pos.y, z = pos.z, h = rh}}
end
-- --- Profiles: each RV model keeps its own interior (anchor + spots) and furniture. Switching models puts one away and brings the other back. ---
function Profiles.mark(key)                                   -- which model the current anchor / furniture belong to
  local n = key and Defaults.name(key)
  if n and n ~= S.layoutModel then S.layoutModel = n vh.store.set("layout_model", n) if Bike and Bike.useModel then Bike.useModel(key) end end
end
function Profiles.stash(name)
  if not name then return end
  if not (S.anchor or #S.items > 0 or next(Spots.data)) then return end
  vh.store.set("profile_" .. name, {anchor = S.anchor, spots = Spots.data, layout = layoutTable()})
  log(("profiles: put away the %s interior (%d furniture pieces)"):format(name, #S.items))
end
-- The RV standing at pos / rh is a different model from the one the current interior belongs to (or there is no interior yet).
-- Returns "restored", "default" or "none".
function Profiles.switchTo(key, pos, rh, fromKey)
  local name = Defaults.name(key)
  local cur = S.layoutModel or (fromKey and Defaults.name(fromKey)) or nil
  local how = "none"
  if cur and cur ~= name then
    Furn.despawnAll()
    Profiles.stash(cur)
    S.anchor, S.items, Spots.data, S.inside = nil, {}, {}, false
    local p = vh.store.get("profile_" .. name)
    if type(p) == "table" then
      if type(p.anchor) == "table" and p.anchor.rv then S.anchor = Dealer.transplant(p.anchor, pos, rh) end
      Spots.data = type(p.spots) == "table" and p.spots or {}
      if type(p.layout) == "table" and type(p.layout.items) == "table" then S.layoutFrom(p.layout) end
      how = "restored"
      log(("profiles: brought back the %s interior (%d furniture pieces)"):format(name, #S.items))
    end
    vh.store.set("spots", Spots.data) saveLayout()
  end
  if not S.anchor then
    local def = Defaults.get(key)
    if def and def.x then Defaults.apply(def, pos, rh) how = how == "none" and "default" or how end
  end
  Profiles.mark(key)
  return how
end
-- The garage. A mod cannot delete a vehicle on this build (DELETE_VEHICLE/DELETE_ENTITY take a pointer the Lua API can't pass), so
-- "stored" means: try the delete, and if the game refuses, hide it (invisible, no collision, frozen, 300 m underground) and bring it back later.
function Dealer.vanish(ent)       -- returns "deleted" or "hidden"
  if not ent or not alive(ent) then return "deleted" end
  if NV("ENTITY::IS_ENTITY_ATTACHED", ent) == true then N("ENTITY::DETACH_ENTITY", ent, true, false) end
  if Pool.canDelete ~= false then
    N("ENTITY::SET_ENTITY_AS_MISSION_ENTITY", ent, true, true)               -- [NAT] corroborated
    pcall(vh.native, "VEHICLE::DELETE_VEHICLE", ent)                         -- [NAT] natives.h (takes `Any`: the binding may refuse an entity)
    if alive(ent) then pcall(vh.native, "ENTITY::DELETE_ENTITY", ent) end
    if not alive(ent) then return "deleted" end
  end
  local pos = coordsOf(ent)
  N("ENTITY::SET_ENTITY_VISIBLE", ent, false)                                 -- [NAT] corroborated
  N("ENTITY::SET_ENTITY_COLLISION", ent, false, false, false)
  N("ENTITY::FREEZE_ENTITY_POSITION", ent, true)
  if pos then N("ENTITY::SET_ENTITY_COORDS", ent, {x = pos.x, y = pos.y, z = pos.z - 300.0}, false, false, false, false, -1.0) end
  return "hidden"
end
function Dealer.reveal(ent, target, heading)       -- show a hidden vehicle again at target
  N("ENTITY::FREEZE_ENTITY_POSITION", ent, false)
  N("ENTITY::SET_ENTITY_COORDS", ent, target, false, false, false, false, -1.0)
  N("ENTITY::SET_ENTITY_ROTATION", ent, {x = 0, y = 0, z = heading or 0}, 2, true)
  N("ENTITY::SET_ENTITY_COLLISION", ent, true, true, true)
  N("ENTITY::SET_ENTITY_VISIBLE", ent, true)
end
function Dealer.sellRV()      -- sell the RV and all furniture, forget the interior: start from scratch
  Menu.close()
  job("sellrv", function()
    if not S.claim then say("you have no RV claimed") return end
    if S.inside or myVehicle() then say("get out of your RV and stand outside first") return end
    if vh.ticks() > (Dealer.sellConfirm or 0) then
      Dealer.sellConfirm = vh.ticks() + 8000
      say("Sell your RV AND all furniture and start from scratch? Choose the same menu entry again within 8 s to confirm")
      return
    end
    Dealer.sellConfirm = 0
    local total = 0
    for _, it in ipairs(S.items) do total = total + (it.paid or 0) end
    local price = 0
    local nm = S.claim.key and vh.model_name(S.claim.key)
    for _, e in ipairs(Dealer.list()) do
      local ek = vh.find_model(e.model)
      if (ek and S.claim.key and ek == S.claim.key) or (nm and tostring(nm):lower() == e.model:lower()) then price = e.price end   -- match by model key or by name
    end
    local rvBack = math.floor(price * (tonumber(CFG.rv_sell_percent) or 75) / 100)
    Ride.setSolid(false) Ride.held = false
    Furn.despawnAll()
    S.items = {} saveLayout()
    if Bike.ent and alive(Bike.ent) then Dealer.vanish(Bike.ent) end
    if Bike.rack and alive(Bike.rack) then Pool.release(Bike.rack) end
    Bike.ent, Bike.rack, Bike.loaded, Bike.stored, Bike.want, Bike.rackOn = nil, nil, false, nil, false, false
    local rv = S.claim.ent
    if rv and alive(rv) then Dealer.vanish(rv) end
    Dealer.parked = nil
    for k in pairs(Spots.data) do Spots.data[k] = nil end vh.store.set("spots", Spots.data)    -- fridge / bed / TV spots belonged to that interior
    local soldKey = S.claim.key
    S.claim, S.anchor, S.inside = nil, nil, false
    vh.store.delete("anchor")
    Look.forget(soldKey)
    Claim.refreshMarker() saveState()
    Money.add(total + rvBack)
    say(("sold: RV %s + furniture %s. You can buy an RV at the dealer and set up a new interior"):format(money(rvBack), money(total)))
  end)
end
-- --- Look: the RV's paint, window tint, neon, rims... (the game's "parts"), remembered through the garage and a restart ---
-- [API Vehicle parts] vh.vehicle_parts(vehicle) -> ids, full / vh.add_part / vh.remove_part (lua-api.md; the same method as ViceHook's Garage example)
function Look.tbl() local t = vh.store.get("looks") return type(t) == "table" and t or {} end
function Look.data(key)
  key = key or (S.claim and S.claim.key)
  if not key then return end
  local t = Look.tbl()[Defaults.name(key)]
  if type(t) == "table" and type(t.parts) == "table" and #t.parts > 0 then return t end
  local old = vh.store.get("look")                                           -- saved before there was one look per model
  if type(old) == "table" and old.key == hex(key) and type(old.parts) == "table" and #old.parts > 0 then return old end
end
function Look.forget(key)
  key = key or (S.claim and S.claim.key)
  if key then local t = Look.tbl() t[Defaults.name(key)] = nil vh.store.set("looks", t) end
  vh.store.delete("look") Look.sig, Look.last = nil, nil
end
function Look.capture()          -- called every few seconds and before the RV goes into the lot: keeps the list of parts it wears now
  local c = S.claim
  if not (c and c.ent and alive(c.ent) and vh.vehicle_parts) then return end
  local ok, parts, full = pcall(vh.vehicle_parts, c.ent)
  if not (ok and full and type(parts) == "table" and #parts > 0) then return end
  local ids = {} for i, id in ipairs(parts) do ids[i] = id end
  table.sort(ids)
  local name = Defaults.name(c.key)
  local sig = name .. "|" .. table.concat(ids, ",")
  if sig == Look.sig then return end
  if Look.last and Look.lastName == name then                               -- something changed: write what, so the paint / tint ids can be learned from ViceHook.log
    local was, now, add, rem = {}, {}, {}, {}
    for _, id in ipairs(Look.last) do was[id] = true end
    for _, id in ipairs(ids) do now[id] = true if not was[id] then add[#add + 1] = ("0x%X"):format(id) end end
    for _, id in ipairs(Look.last) do if not now[id] then rem[#rem + 1] = ("0x%X"):format(id) end end
    log("look: parts changed  added [" .. table.concat(add, " ") .. "]  removed [" .. table.concat(rem, " ") .. "]")
  end
  Look.sig, Look.last, Look.lastName = sig, ids, name
  local t = Look.tbl() t[name] = {key = hex(c.key), parts = ids} vh.store.set("looks", t)
end
function Look.apply(v)           -- paints a freshly made RV like the one you had
  local d = Look.data()
  if not (d and v and vh.add_part and S.claim and d.key == hex(S.claim.key)) then return end
  local want = {} for _, id in ipairs(d.parts) do want[id] = true end
  local okp, have = pcall(vh.vehicle_parts, v)
  if okp and type(have) == "table" then for _, id in ipairs(have) do if not want[id] then pcall(vh.remove_part, v, id) end end end
  local missing = 0
  for _, id in ipairs(d.parts) do local oka, r = pcall(vh.add_part, v, id) if not (oka and r) then missing = missing + 1 end end
  Look.sig, Look.last = nil, nil
  log(("look: put %d parts on the new RV (%d not in this game)"):format(#d.parts, missing))
end
-- Paint / tint options. The part ids were learned in game (ViceMenu's Looks page, read from ViceHook.log): each choice is a set of vehicle parts.
Look.CATS = {
  {id = "paint1", name = "Body colour", stock = {0x6D0E5C30, 0x7AE9878C}, opts = {
    {"Harbor Grey", 0x23770BFB, 0xE7374A39}, {"Mahogany", 0x2D25E1B9, 0x3FFC14C0}, {"Yellow Bird", 0xA094DE29, 0xAA7E2EF6},
    {"Brown", 0x26021F2D, 0x312F8625}, {"Dark Beige", 0x68F0C902, 0x9C296535}, {"Pistachio Green", 0x50F2A24C, 0xE0CE7BEB},
    {"Dark Blue", 0xC37D4568, 0xF2EB6442}, {"Met Blue", 0x82E4A48E, 0x9390DC84}, {"Harbor Blue", 0x04C6F686, 0xFED7AD64},
    {"Pure Violet", 0x874F99D7, 0xB1B95B57}, {"Pink", 0x9C6EA4FB, 0xE99C8FA2}}},
  {id = "paint2", name = "Trim colour", stock = {0x13C808DD, 0x9B1E5B59}, opts = {
    {"Harbor Grey", 0x27582705, 0x95730E74}, {"Mahogany", 0x0556A130, 0xA2736A85}, {"Yellow Bird", 0xC141D669, 0xE135026F},
    {"Brown", 0x2A66BB19, 0xF55604C5}, {"Dark Beige", 0x05668AB6, 0x2E0F6C48}, {"Pistachio Green", 0x82B9D615, 0xCD392579},
    {"Dark Blue", 0x9224162F, 0xFFDA2D5F}, {"Met Blue", 0x5ACC8309, 0xC0AD5BB4}, {"Harbor Blue", 0x27126DC4, 0x8B2375FA},
    {"Pure Violet", 0x243D892F, 0x28E9AF9E}, {"Pink", 0x50929331, 0xF22BC299}}},
  -- window tint: 5 parts are the same in every step, 2 change (the order of the steps was worked out from the log: front % / back %)
  {id = "tint", name = "Window tint", stock = {}, common = {0x19F49B7B, 0x3D6B5B2B, 0x83F17461, 0x951D9C0C, 0xDE6C6DB6}, opts = {
    {"Front 10%  Back 40%", 0x01477E15, 0x876F6D18}, {"Front 20%  Back 50%", 0x876F6D18, 0xA139DA57},
    {"Front 20%  Back 70%", 0x876F6D18, 0xC7962957}, {"Front 40%  Back 70%", 0x497DF35A, 0xC7962957},
    {"Front 50%  Back 70%", 0x5F312008, 0xC7962957}}},
}
function Look.choose(cat, opt)    -- opt nil = back to the factory look for this slot
  local c = S.claim
  if not (c and c.ent and alive(c.ent) and vh.add_part) then say("your RV has to be out in the world to change its look") return end
  local mine = {}
  for _, id in ipairs(cat.stock) do mine[id] = true end
  for _, id in ipairs(cat.common or {}) do mine[id] = true end
  for _, o in ipairs(cat.opts) do for i = 2, #o do mine[o[i]] = true end end
  local okp, have = pcall(vh.vehicle_parts, c.ent)
  if okp and type(have) == "table" then for _, id in ipairs(have) do if mine[id] then pcall(vh.remove_part, c.ent, id) end end end
  local ids = opt and {table.unpack(opt, 2)} or cat.stock
  if opt then for _, id in ipairs(cat.common or {}) do ids[#ids + 1] = id end end
  local took = 0
  for _, id in ipairs(ids) do local oka, r = pcall(vh.add_part, c.ent, id) if oka and r then took = took + 1 end end
  if opt and took == 0 then log("look: this RV model did not take the parts of " .. cat.name .. " / " .. opt[1]) say("this RV model doesn't take that " .. cat.name:lower() .. " yet") return end
  Look.capture()                                                                -- remember it now
  say(cat.name .. ": " .. (opt and opt[1] or "factory"))
end
function Look.current(cat)       -- which option of this list the RV wears now (0 = none / factory)
  local c = S.claim
  if not (c and c.ent and alive(c.ent)) then return 0 end
  local ok, have = pcall(vh.vehicle_parts, c.ent)
  if not (ok and type(have) == "table") then return 0 end
  local h = {} for _, id in ipairs(have) do h[id] = true end
  for i, o in ipairs(cat.opts) do
    local all = true
    for j = 2, #o do if not h[o[j]] then all = false break end end
    if all then return i end
  end
  return 0
end
function Look.step(cat, dir)
  local n = #cat.opts
  local i = (Look.current(cat) + dir) % (n + 1)
  Look.choose(cat, i > 0 and cat.opts[i] or nil)
end
function Dealer.stored() return S.claim and S.claim.garaged == true end
function Dealer.missing()      -- claimed, not in the lot, and not in the world (after a game restart, or it was towed / blew up): a new one can be brought
  local c = S.claim
  return c and not c.garaged and not (c.ent and alive(c.ent)) or false
end
function Dealer.storeNow()   -- the garage (inside a job): your RV leaves the world and waits in the lot. true when it is stored
  do
    if not S.claim then say("you have no RV claimed") return false end
    if S.claim.garaged then say("your RV is already in the lot") return false end
    if S.inside or myVehicle() then say("get out of your RV and stand outside first") return false end
    local rv = S.claim.ent
    local sp = Dealer.spawnSpot()
    local me = Me() local p = me and coordsOf(me)
    local spot = sp or (S.claim.x and {x = S.claim.x, y = S.claim.y, z = S.claim.z, h = S.claim.h}) or p
    if not (rv and alive(rv)) then say("your RV isn't loaded here - go to it first") return false end
    Ride.setSolid(false)
    Ride.held = false
    Bike.rackOn = false if Bike.ent and alive(Bike.ent) then Bike.want = false Bike.stored = Dealer.vanish(Bike.ent) Bike.loaded = false if Bike.stored == "deleted" then Bike.ent = nil end end
    if Bike.rack and alive(Bike.rack) then Pool.release(Bike.rack) Bike.rack = nil end
    Look.capture()
    Furn.despawnAll()
    local how = Dealer.vanish(rv)
    Dealer.parked = how == "hidden" and rv or nil
    S.claim.ent = nil
    S.claim.garaged = true
    S.claim.x, S.claim.y, S.claim.z, S.claim.h = spot.x, spot.y, spot.z, spot.h or S.claim.h or 0
    S.inside = false
    Claim.refreshMarker() saveState()
    say(how == "deleted" and "RV stored in the lot (removed from the world)" or "RV stored in the lot (out of sight). Use the lot's menu to bring it out")
    log("garage: RV " .. how)
    return true
  end
end
function Dealer.store() Menu.close() job("store", Dealer.storeNow) end
function Dealer.retrieveNow()    -- (inside a job) bring the stored RV out at the delivery spot (or beside you if none is set)
  do
    local c = S.claim
    if c and not c.garaged and Dealer.missing() then c.garaged = true Dealer.parked = nil end     -- lost from the world: bring a fresh one, furniture and all
    if not (c and c.garaged) then say("your RV isn't in the lot") return end
    local me = Me() local p = me and coordsOf(me)
    if not p then return end
    local sp = Dealer.spawnSpot()
    local h = NV("ENTITY::GET_ENTITY_HEADING", me) or 0
    local fx, fy = fwd(h)
    local target = sp and {x = sp.x, y = sp.y, z = sp.z + 0.8} or {x = p.x + fx * 7.0, y = p.y + fy * 7.0, z = p.z + 0.8}
    local th = sp and (sp.h or 0) or (h + math.pi / 2)
    local v = Dealer.parked
    if v and alive(v) then
      Dealer.reveal(v, target, th)
      c.ent = v
    else
      local model = c.key
      v = model and vh.spawn_vehicle(model, target, th)                       -- [API Spawning] vh.spawn_vehicle
      if not v then say("could not bring your RV out of the lot") return end
      local old = S.anchor
      c.ent = v
      Look.apply(v)                                                            -- the same paint, tint and neon as before
      if old and old.rv and (not S.layoutModel or S.layoutModel == Defaults.name(c.key)) then
        local pos = coordsOf(v) or target
        local newA = Dealer.transplant(old, pos, NV("ENTITY::GET_ENTITY_HEADING", v) or th)
        carryFurniture(old, newA)
        S.anchor = newA
      end
    end
    Dealer.parked = nil
    c.garaged = nil
    if S.layoutModel ~= Defaults.name(c.key) then                              -- another model than the interior that is loaded: swap in this model's own interior and furniture
      Profiles.switchTo(c.key, coordsOf(c.ent) or target, NV("ENTITY::GET_ENTITY_HEADING", c.ent) or th)
    end
    local pos = coordsOf(c.ent) or target
    c.x, c.y, c.z, c.h = pos.x, pos.y, pos.z, NV("ENTITY::GET_ENTITY_HEADING", c.ent) or th
    Ride.settleUntil = vh.ticks() + 3500 Ride.dirty = true                    -- let it settle on the ground before it is held again
    Claim.refreshMarker() saveState()
    Dealer.bikeBack()
    say("your RV is out of the lot")
  end
end
function Dealer.retrieve() Menu.close() job("retrieve", Dealer.retrieveNow) end
function Dealer.bikeBack()     -- the bike (hidden with the RV in the lot) comes back on the rack
  if Bike.owned and Bike.ent and alive(Bike.ent) and Bike.stored == "hidden" then
    Bike.stored = nil
    N("ENTITY::SET_ENTITY_VISIBLE", Bike.ent, true) N("ENTITY::SET_ENTITY_COLLISION", Bike.ent, true, true, true) N("ENTITY::FREEZE_ENTITY_POSITION", Bike.ent, false)
    vh.wait(800)
    Bike.fix()
  end
end
-- --- Fleet: every RV you own. One is out in the world (S.claim); the others wait in the lot, each with its own interior, look and bike mount. ---
function Fleet.d() if Fleet.data == nil then local f = vh.store.get("fleet") Fleet.data = type(f) == "table" and f or {} end return Fleet.data end
function Fleet.save() vh.store.set("fleet", Fleet.d()) end
function Fleet.shelve()        -- the RV in S.claim (already stored in the lot) goes onto the list so another model can take its place
  local c = S.claim
  if not (c and c.key) then return end
  local name = Defaults.name(c.key)
  Fleet.d()[name] = {key = hex(c.key)}
  Fleet.parked[name] = Dealer.parked
  Dealer.parked = nil
  S.claim = nil
  Fleet.save() saveState() Claim.refreshMarker()
end
function Fleet.makeRoom()      -- (inside a job) put the RV you have away so another one can come out. false = it could not be done (a message says why)
  local c = S.claim
  if not c then return true end
  if not c.garaged then
    if Dealer.missing() then c.garaged = true Dealer.parked = nil
    elseif not Dealer.storeNow() then return false end
  end
  Fleet.shelve()
  return true
end
function Fleet.keyOf(f) return math.tointeger(tonumber(f.key)) or (f.model and vh.find_model(f.model)) or nil end    -- a saved key, or just the model's name
function Fleet.label(name, key)
  for _, e in ipairs(Dealer.list()) do
    local ek = vh.find_model(e.model)
    if (ek and key and ek == key) or e.model:lower() == name then return e.name end
  end
  return name
end
function Fleet.bringOut(name)
  Menu.close()
  job("retrieve", function()
    local f = Fleet.d()[name]
    if not f then return end
    local key = Fleet.keyOf(f)
    if not key then say("the game doesn't know the model '" .. tostring(f.model or f.key) .. "'") return end
    if not Fleet.makeRoom() then return end
    local sp = Dealer.spawnSpot()
    local me = Me() local p = me and coordsOf(me)
    local at = sp or p or {x = 0, y = 0, z = 0}
    S.claim = {key = key, garaged = true, x = at.x, y = at.y, z = at.z, h = at.h or 0}
    Dealer.parked = Fleet.parked[name]
    Fleet.parked[name] = nil
    Fleet.d()[name] = nil Fleet.save()
    Dealer.retrieveNow()
  end)
end
function Dealer.buy(e)
  Menu.close()
  job("dealer", function()
    if Money.get() < e.price then say(("not enough money: %s costs $%d, you have $%d"):format(e.name, e.price, math.floor(Money.get()))) return end
    local me = Me() local p = me and coordsOf(me)
    if not p then return end
    local h = NV("ENTITY::GET_ENTITY_HEADING", me) or 0
    local fx, fy = fwd(h)
    Money.spend(e.price)
    local model = math.tointeger(tonumber(e.model)) or vh.find_model(e.model)       -- a model KEY (integer); the list may give a name or a 0x... key
    if not model and S.claim and S.claim.key and vh.model_name(S.claim.key) == e.model then model = S.claim.key end
    if not model then
      Money.add(e.price)
      say("the game doesn't know the vehicle '" .. e.model .. "' - fix the name in " .. FILE_DEALER .. ". You were not charged")
      return
    end
    if Fleet.d()[Defaults.name(model)] then
      Money.add(e.price)
      say("you already own a " .. e.name .. " - it is waiting in the lot (garage menu). You were not charged")
      return
    end
    if S.claim and S.claim.key and S.claim.key ~= model then              -- another model than the one you have: yours goes into the garage, it is not thrown away
      if not Fleet.makeRoom() then Money.add(e.price) return end
    end
    local sp = Dealer.spawnSpot()
    local v
    if sp then      -- the delivery spot saved with F9 > "Set RV delivery spot here"
      v = vh.spawn_vehicle(model, {x = sp.x, y = sp.y, z = sp.z + 0.8}, sp.h or 0)           -- [API Spawning] vh.spawn_vehicle
    else
      v = vh.spawn_vehicle(model, {x = p.x + fx * 7.0, y = p.y + fy * 7.0, z = p.z + 0.8}, h + math.pi / 2)   -- [API Spawning] vh.spawn_vehicle: beside you, parked sideways
    end
    if not v then
      Money.add(e.price)
      say("could not create '" .. e.model .. "' (check the model name in " .. FILE_DEALER .. ") - you were not charged")
      return
    end
    local old = S.anchor
    local prevKey = S.claim and S.claim.key
    local key = vh.model_key(v)
    local pos = coordsOf(v) or p
    S.claim = {ent = v, key = key, x = pos.x, y = pos.y, z = pos.z, h = NV("ENTITY::GET_ENTITY_HEADING", v) or 0}
    Look.forget(key)
    Claim.refreshMarker()
    local msg = ("bought %s for $%d - it is now your safehouse"):format(e.name, e.price)
    if old and old.rv and prevKey == key then      -- same model as before: put the anchor, furniture and spots in the same place inside the new RV
      local newA = Dealer.transplant(old, pos, S.claim.h)
      carryFurniture(old, newA)
      S.anchor = newA
      msg = msg .. " (your furniture moved over with it)"
    else
      local how = Profiles.switchTo(key, pos, S.claim.h, prevKey)
      if how == "restored" then
        msg = msg .. ". Your interior and furniture for this model are back as you left them"
      elseif how == "default" then
        msg = msg .. ". Its interior is ready: walk in and open the furniture menu"
      elseif old then
        msg = msg .. ". New model: walk in, stand on the floor and press the prompt that appears"
      else
        msg = msg .. ". Next: walk in, stand on the floor and press the prompt that appears"
      end
    end
    S.inside = false
    saveState()
    Dealer.bikeBack()
    say(msg)
    vh.after(1500, function() safe("showroom", Showroom.begin, true) end)       -- a new RV: let the buyer choose its colours right away
  end)
end
local Zone = {}
local function parseSpot(text) local x, y = tostring(text):match("(-?[%d%.]+)%s*,%s*(-?[%d%.]+)") return tonumber(x) or 0, tonumber(y) or 0 end
function Zone.list()    -- placed props first; a default spot only for types with no placed prop
  local list, have = {}, {}
  for t, sp in pairs(Spots.data) do
    if ZONE_TEXT[t] then
      local z = {type = t, pos = wpos(sp), spot = true}
      if t == "tv" and sp.h then
        local fx, fy = fwd(sp.h)
        z.target = wpos({x = sp.x + fx * 2.5, y = sp.y + fy * 2.5, z = sp.z + 0.4})   -- the TV is 2.5 m in front of where you stood
      end
      list[#list + 1] = z have[t] = true
    end
  end
  for _, it in ipairs(S.items) do
    local zt = it.zone
    if zt and zt ~= "none" and ZONE_TEXT[zt] and not have[zt] then
      list[#list + 1] = {type = zt, pos = wpos(it), item = it}
    end
  end
  for _, z in ipairs(list) do have[z.type] = true end
  for t in pairs(ZONE_TEXT) do
    if not have[t] and CFG["spot_" .. t] then local x, y = parseSpot(CFG["spot_" .. t]) list[#list + 1] = {type = t, pos = wpos({x = x, y = y, z = S.anchor.z - S.anchor.floor})} end
  end
  return list
end

local function playAnim(spec, ms, loop)   -- spec "dict|clip" from rv_config.txt; silently skipped when unset/unknown  [API Animations]
  if not spec or spec == "" or not has("anim.play") then return false end
  local dict, clip = spec:match("^%s*([^|]+)|%s*(.-)%s*$")
  if not dict or not vh.anim.exists(dict) then log("animation dictionary not found: " .. tostring(spec)) return false end
  local me = Me()
  for _ = 1, 30 do                                                            -- play() returns false,"loading" until the dictionary has loaded
    local ok, why = vh.anim.play(me, dict, clip, {loop = loop and true or false, duration = ms or -1})
    if ok then return true, dict, clip end
    if why ~= "loading" then log("anim.play: " .. tostring(why)) return false end
    vh.wait(100)
  end
  return false
end
local function healMe(frac)    -- frac: 1 = full health (default), 0.3 = a third of what is missing
  local me = Me()
  if not me then return end
  local max = NV("ENTITY::GET_ENTITY_MAX_HEALTH", me, false)                  -- [NAT] verified-high, [COOK 9]
  local cur = NV("ENTITY::GET_ENTITY_HEALTH", me)
  local target = max
  if max and cur and frac and frac < 1 then target = math.floor(cur + (max - cur) * frac) end
  if max then N("ENTITY::SET_ENTITY_HEALTH", me, target, nil, false, false) end  -- [NAT] verified-medium
end
local function refillStamina() local me = Me() if me then N("PED::_RESTORE_PED_STAMINA", me, 100.0) end end   -- [NAT] PED::_RESTORE_PED_STAMINA (guide - unchecked)

local SLEEP_TIMES = {{"Dawn", 5, "5:00 am"}, {"Morning", 8, "8:00 am"}, {"Noon", 12, "12:00 pm"}, {"Night", 21, "9:00 pm"}}
function Zone.sleep(untilHour, name)
  job("sleep", function()
    freezeMe(true) Fade.out(900)
    playAnim(CFG.anim_sleep, 2500) vh.wait(1500)
    local h = NV("CLOCK::GET_CLOCK_HOURS")                                    -- [NAT] verified-high
    local m = NV("CLOCK::GET_CLOCK_MINUTES") or 0
    untilHour = untilHour or 8
    local hours = h and ((untilHour - h) % 24) or 8
    if h then N("CLOCK::SET_CLOCK_TIME", untilHour, 0, 0, false) end   -- [NAT] verified-high, [COOK 26]
    healMe() refillStamina()
    local me = Me() if me then pcall(vh.anim.stop, me) end
    if has("emit") then pcall(vh.emit, "rv-safehouse:slept", {hours = hours}) end   -- other mods can react [API Events]
    Fade.in_(1100) freezeMe(false)
    say(("slept until %s - health and stamina refilled"):format((name or "morning"):lower()))
  end)
end
local FOODS = {   -- what the fridge offers: heal = share of the missing health restored, boost = minutes of slower stamina drain, prop = the item you hold while you eat (names from Kerosene\objects.txt, "Food & Drink")
  {name = "Water",                heal = 0.05, boost = 0,  drink = true, prop = "prop_am_water_flow_bottle_01a"},
  {name = "Cold soda",            heal = 0.15, boost = 0,  drink = true, prop = "prop_am_soda_ecola_can_01a_open"},
  {name = "Coffee",               heal = 0.10, boost = 3,  drink = true, prop = "prop_am_cup_paper_01a"},
  {name = "Energy drink",         heal = 0.2,  boost = 5,  drink = true, prop = "prop_am_energy_blackdragon_can_01a"},
  {name = "Candy bar",            heal = 0.1,  boost = 0,  prop = "prop_am_snack_candy_bar_meteorite_01a"},
  {name = "Bag of chips",         heal = 0.15, boost = 0,  prop = "prop_am_snack_chips_quads_bag_01a_open"},
  {name = "Sandwich",             heal = 0.5,  boost = 0,  prop = "prop_am_eat_sandwich_sub_01a"},
  {name = "Burger (leftovers)",   heal = 0.8,  boost = 3,  prop = "prop_am_food_burger_01a"},
  {name = "Full meal",            heal = 1.0,  boost = 10, prop = "prop_am_food_burger_meal_01a"},
}
local function joaat(str)
  local h = 0
  for i = 1, #str do
    h = (h + str:byte(i)) & 0xFFFFFFFF
    h = (h + (h << 10)) & 0xFFFFFFFF
    h = (h ~ (h >> 6)) & 0xFFFFFFFF
  end
  h = (h + (h << 3)) & 0xFFFFFFFF
  h = (h ~ (h >> 11)) & 0xFFFFFFFF
  h = (h + (h << 15)) & 0xFFFFFFFF
  return h
end
function Zone.handIdx(me)      -- the right-hand bone of the player: tries the known bone ids and bone names until the game gives an index; remembers which one worked
  if Zone.handTry == nil then
    Zone.handTry = {}
    local want = tonumber(CFG.food_bone)
    if want and want > 0 then Zone.handTry[#Zone.handTry + 1] = {"tag", want} end
    for _, t in ipairs{28422, 57005, 6286, 58866, 26610} do Zone.handTry[#Zone.handTry + 1] = {"tag", t} end                 -- PH_R_HAND, SKEL_R_Hand, ... (GTA V bone tags)
    for _, nm in ipairs{"PH_R_HAND", "SKEL_R_Hand", "IK_R_Hand", "ph_r_hand", "skel_r_hand"} do Zone.handTry[#Zone.handTry + 1] = {"name", nm} end
  end
  if Zone.handOk then local t = Zone.handOk return (t[1] == "tag") and NV("PED::GET_PED_BONE_INDEX", me, t[2]) or NV("ENTITY::GET_ENTITY_BONE_INDEX_BY_NAME", me, joaat(t[2])) end
  for _, t in ipairs(Zone.handTry) do
    local i = (t[1] == "tag") and NV("PED::GET_PED_BONE_INDEX", me, t[2]) or NV("ENTITY::GET_ENTITY_BONE_INDEX_BY_NAME", me, joaat(t[2]))   -- [NAT] natives.h PED::GET_PED_BONE_INDEX / ENTITY::GET_ENTITY_BONE_INDEX_BY_NAME
    log(("food: hand bone %s %s -> %s"):format(t[1], tostring(t[2]), tostring(i)))
    if type(i) == "number" and i > 0 then Zone.handOk = t return i end
  end
  return nil
end
function Zone.handFor(food)        -- this food's own hand position (saved with "Food in hand"), else the common one
  local t = vh.store.get("foodhands")
  local v = type(t) == "table" and food and food.prop and t[food.prop]
  return v or CFG.food_hand or "0,0,0,0,0,0"
end
local function holdFood(food)       -- takes the food out of the fridge into your hand; returns the prop (or nil)
  local me = Me()
  if not (me and food.prop) then return nil end
  local key = vh.find_model(food.prop)                                       -- [API Spawning] vh.find_model
  if not key then log("food prop unknown: " .. tostring(food.prop)) return nil end
  local p = coordsOf(me)
  local e = Pool.acquire(key) or vh.spawn_object(key, {x = p.x, y = p.y, z = p.z + 1.0})   -- [API Spawning] vh.spawn_object
  if not e then return nil end
  local hx, hy, hz = tostring(CFG.food_hold or ""):match("^%s*(-?[%d.]+)%s*,%s*(-?[%d.]+)%s*,%s*(-?[%d.]+)")
  hx, hy, hz = tonumber(hx) or 0.22, tonumber(hy) or 0.30, tonumber(hz) or 0.25
  N("ENTITY::FREEZE_ENTITY_POSITION", e, false)
  setCollision(e, false)
  local idx = Zone.handIdx(me)
  if idx and idx > 0 then
    local a = {}
    if Zone.handTune then a = Zone.handTune else
      for v in tostring(Zone.handFor(food)):gmatch("-?[%d.]+") do a[#a + 1] = tonumber(v) end end
    N("ENTITY::ATTACH_ENTITY_TO_ENTITY", e, me, idx, {x = a[1] or 0.0, y = a[2] or 0.0, z = a[3] or 0.0}, {x = a[4] or 0.0, y = a[5] or 0.0, z = a[6] or 0.0}, false, false, false, false, 2)
    if not Zone.handLogged then Zone.handLogged = true log("food: held in the hand (bone index " .. idx .. ")") end
  else
    N("ENTITY::ATTACH_ENTITY_TO_ENTITY", e, me, 0, {x = hx, y = hy, z = hz}, {x = 0.0, y = 0.0, z = 0.0}, false, false, false, false, 2)   -- no hand bone: held in front of your middle
    if not Zone.handLogged then Zone.handLogged = true log("food: no hand bone found, holding it in front of you") end
  end
  food.key = key
  return e
end
function Zone.foodFrame()
  In.block()
  local a, st, rs, ch = Zone.handTune, 0.01, 5.0, false
  local function k(name, i, d) if pulse(name) then a[i] = a[i] + d ch = true end end
  -- the arrow keys move the item on SCREEN (left / right, away from / towards the camera), R/F straight up / down:
  -- the world move is turned into the hand's own axes by asking the game where three points of the hand are
  local me0, tag = Me(), Zone.handOk and Zone.handOk[1] == "tag" and Zone.handOk[2]
  local W
  if me0 and tag then
    local o = NV("PED::GET_PED_BONE_COORDS", me0, tag, {x = 0.0, y = 0.0, z = 0.0})          -- [NAT] natives.h PED::GET_PED_BONE_COORDS
    local ex = NV("PED::GET_PED_BONE_COORDS", me0, tag, {x = 1.0, y = 0.0, z = 0.0})
    local ey = NV("PED::GET_PED_BONE_COORDS", me0, tag, {x = 0.0, y = 1.0, z = 0.0})
    local ez = NV("PED::GET_PED_BONE_COORDS", me0, tag, {x = 0.0, y = 0.0, z = 1.0})
    if o and ex and ey and ez then
      W = {{ex.x - o.x, ex.y - o.y, ex.z - o.z}, {ey.x - o.x, ey.y - o.y, ey.z - o.z}, {ez.x - o.x, ez.y - o.y, ez.z - o.z}}
    end
  end
  local function world(name, dx, dy, dz)
    if not pulse(name) then return end
    ch = true
    if W then for i = 1, 3 do a[i] = a[i] + (W[i][1] * dx + W[i][2] * dy + W[i][3] * dz) end
    else a[1], a[2], a[3] = a[1] + dx, a[2] + dy, a[3] + dz end                                 -- no bone: use the hand's own axes
  end
  local cr = NV("CAM::GET_GAMEPLAY_CAM_ROT", 2)
  local c = cr and cr.z or 0.0
  local rx, ry, fx, fy = math.cos(c), math.sin(c), -math.sin(c), math.cos(c)
  world("RIGHT", rx * st, ry * st, 0) world("LEFT", -rx * st, -ry * st, 0)
  world("UP", fx * st, fy * st, 0) world("DOWN", -fx * st, -fy * st, 0)
  world("R", 0, 0, st) world("F", 0, 0, -st)
  k("Z", 4, rs) k("X", 4, -rs) k("C", 5, rs) k("V", 5, -rs) k("E", 6, rs) k("Q", 6, -rs)
  if ch and Zone.tuneProp and alive(Zone.tuneProp) then
    local me = Me()
    local idx = Zone.handIdx(me)
    if idx and idx > 0 then
      N("ENTITY::DETACH_ENTITY", Zone.tuneProp, true, true)
      N("ENTITY::ATTACH_ENTITY_TO_ENTITY", Zone.tuneProp, me, idx, {x = a[1], y = a[2], z = a[3]}, {x = a[4], y = a[5], z = a[6]}, false, false, false, false, 2)
    end
  end
  UI.dim() UI.panel(56, 760, 760, 250, 225)
  UI.text("FOOD IN HAND", 84, 776, 16, rgba(UI.C.accent, 255), 0, 2)
  UI.shadow("Adjust how it sits in your hand", 82, 794, 34, rgba(UI.C.text, 255), 0, 2)
  UI.text(("pos %.2f  %.2f  %.2f      turn %d  %d  %d"):format(a[1], a[2], a[3], a[4], a[5], a[6]), 84, 842, 20, rgba(UI.C.dim, 255), 0, 4)
  UI.controls({{kb = "Arrows", pad = "lstick", d = "Move"}, {kb = "R/F", pad = "rt/lt", d = "Up / down"}, {kb = "Z/X", pad = "rstick", d = "Turn"},
    {kb = "Q/E", pad = "lb/rb", d = "Roll"}, {kb = "Enter", pad = "a", d = "Save"}, {kb = "Bksp", pad = "b", d = "Cancel"}}, 84, 886, 700, 3, 28)
  local done, keep = false, false
  if vh.ticks() - (Zone.tuneAt or 0) > 600 then      -- ignore the Enter that picked the menu row
    if In.pressed("RETURN") then done, keep = true, true elseif In.pressed("BACK") then done = true end
  end
  if not (Zone.tuneProp and alive(Zone.tuneProp)) then UI.text("No item appeared - see ViceHook.log. Press back to leave.", UI.W / 2, 700, 24, rgba(UI.C.red, 255), 1) end
  if done then
    local me = Me() if me then pcall(vh.anim.stop, me) end
    if Zone.tuneProp then Pool.release(Zone.tuneProp, Zone.tuneFood.key) end
    if keep then
      local txt = ("%.2f,%.2f,%.2f,%d,%d,%d"):format(a[1], a[2], a[3], a[4], a[5], a[6])
      local t = vh.store.get("foodhands") if type(t) ~= "table" then t = {} end
      t[Zone.tuneFood.prop] = txt vh.store.set("foodhands", t) say("saved for: " .. Zone.tuneFood.name)
    else say("food position not changed") end
    Zone.handTune, Zone.tuneProp, S.mode = nil, nil, nil
  end
end
local EAT_ANIMS = {    -- guessed from the game's naming of its sit scenarios (ambient@scenarios@<pose>@<item>@<activity>@male_a@average@base); the first one that exists on this game is used
  drink = {"ambient@scenarios@stand@drink@male_a@average@base", "ambient@scenarios@stand@drink@male_a@base", "ambient@scenarios@stand@drink@male_b@average@base",
           "ambient@scenarios@stand@drink@bottle@male_a@average@base", "ambient@scenarios@stand@drink@can@male_a@average@base", "ambient@scenarios@stand@drink@coffee@male_a@average@base",
           "ambient@scenarios@lean@drink@male_a@average@base", "ambient@scenarios@stand@drink@female_a@average@base"},
  eat   = {"ambient@scenarios@stand@eat@handheldfood@sandwich@male_a@average@base", "ambient@scenarios@stand@eat@handheldfood@burger@male_a@average@base",
           "ambient@scenarios@stand@eat@handheldfood@male_a@average@base", "ambient@scenarios@stand@eat@male_a@average@base", "ambient@scenarios@stand@eat@handheldfood@hotdog@male_a@average@base",
           "ambient@scenarios@stand@eat@snack@male_a@average@base", "ambient@scenarios@lean@eat@handheldfood@sandwich@male_a@average@base"},
}
function Zone.eatAnim(food)       -- the animation for this food: the one set in rv_config.txt (anim_drink / anim_eat), else the first guess this game has
  local set = food.drink and CFG.anim_drink or CFG.anim_eat
  if set and set ~= "" then return set end
  Zone.autoAnim = Zone.autoAnim or {}
  local k = food.drink and "drink" or "eat"
  if Zone.autoAnim[k] == nil then
    Zone.autoAnim[k] = false
    for _, d in ipairs(EAT_ANIMS[k]) do
      local okx, ex = pcall(vh.anim.exists, d)
      if okx and ex then Zone.autoAnim[k] = d .. "|base" log("eating animation found: " .. d) break end
    end
  end
  return Zone.autoAnim[k] or ""
end
function Zone.eat(food)
  food = food or FOODS[#FOODS]
  job("eat", function()
    freezeMe(true)
    local held = holdFood(food)
    playAnim(Zone.eatAnim(food), CFG.eat_ms) vh.wait(CFG.eat_ms)
    if held then Pool.release(held, food.key) end                            -- eaten: it disappears from your hand
    local me = Me() if me then pcall(vh.anim.stop, me) end
    healMe(food.heal) refillStamina()
    -- "armour buff": there is NO armour native in this game ([VMENU] Armour). Replaced by slower stamina drain for a while.
    if food.boost > 0 and me and N("PED::_SET_STAMINA_DEPLETION_MULTIPLIER", me, 0.5) then   -- [NAT] guide - unchecked
      vh.after(food.boost * 60000, function() local p = Me() if p then N("PED::_SET_STAMINA_DEPLETION_MULTIPLIER", p, 1.0) end end)
    end
    freezeMe(false)
    say(("ate: %s%s"):format(food.name, food.boost > 0 and (" - stamina boost for " .. food.boost .. " min") or ""))
  end)
end

-- --- Sit: sit on a placed chair / stool / sofa (needs a seated clip in anim_sit, picked in ViceMenu > Player > Animations > Clips) ---
local Sit = {}
local SIT_WORDS = {"chair", "stool", "sofa", "couch", "bench", "seat", "recliner"}
function Sit.find(p)
  if (CFG.sit_enabled or 0) ~= 1 then return nil end   -- sitting can be switched off with sit_enabled = 0
  local best, bd
  for _, it in ipairs(S.items) do
    local m = it.model and it.model:lower()
    if m and it.ent then
      for _, w in ipairs(SIT_WORDS) do
        if m:find(w, 1, true) then
          local wp = wpos(it)
          local d = dist2d(p, wp)
          if d < 1.4 and math.abs(p.z - wp.z) < 2.0 and (not bd or d < bd) then best, bd = it, d end
          break
        end
      end
    end
  end
  return best
end
local SIT_DATA = [[
sit armchair bored male average|0x1E0970E9|ambient@scenarios@sit@armchair@bored@male_a@average@base|base
sit armchair drink male average|0x00F53088|ambient@scenarios@sit@armchair@drink@male_a@average@base|base
sit armchair eat handheldfood sandwich male average|0x3ECE1504|ambient@scenarios@sit@armchair@eat@handheldfood@sandwich@male_a@average@base|base
sit armchair fishing male average|0x48B57901|ambient@scenarios@sit@armchair@fishing@male_a@average@base|base
sit armchair male average|0x1EDC8D07|ambient@scenarios@sit@armchair@male_a@average@base|base
sit armchair recliner drink female average|0xDE9F573B|ambient@scenarios@sit@armchair@recliner@drink@female_a@average@base|base
sit armchair recliner female average|0x3F7716AD|ambient@scenarios@sit@armchair@recliner@female_a@average@base|base
sit armchair smoke male average|0xF7E1DF3B|ambient@scenarios@sit@armchair@smoke@male_a@average@base|base
sit barstool atbar cellphone male average|0x900DBE8E|ambient@scenarios@sit@barstool@atbar@cellphone@male_a@average@base|base
sit barstool atbar drink drunk male average|0x92D987A4|ambient@scenarios@sit@barstool@atbar@drink@drunk@male_a@average@base|base
sit barstool atbar drink male average|0x016476CC|ambient@scenarios@sit@barstool@atbar@drink@male_a@average@base|base
sit barstool atbar interested left drink male average|0xAE384ECD|ambient@scenarios@sit@barstool@atbar@interested@left@drink@male_a@average@base|base
sit barstool atbar interested left male average|0x4A729802|ambient@scenarios@sit@barstool@atbar@interested@left@male_a@average@base|base
sit barstool atbar interested right drink male average|0x65287E0A|ambient@scenarios@sit@barstool@atbar@interested@right@drink@male_a@average@base|base
sit barstool atbar interested right male average|0x7140C83A|ambient@scenarios@sit@barstool@atbar@interested@right@male_a@average@base|base
sit barstool atbar passedout male average|0x0B423CE7|ambient@scenarios@sit@barstool@atbar@passedout@male_a@average@base|base
sit barstool atbar smoke male average|0x57C84545|ambient@scenarios@sit@barstool@atbar@smoke@male_a@average@base|base
sit barstool atbar waiting male average|0xE82C6C29|ambient@scenarios@sit@barstool@atbar@waiting@male_a@average@base|base
sit barstool cellphone male average|0xA1E6D488|ambient@scenarios@sit@barstool@cellphone@male_a@average@base|base
sit barstool drink male average|0xBEA3A7FB|ambient@scenarios@sit@barstool@drink@male_a@average@base|base
sit barstool male average|0x1A751DE6|ambient@scenarios@sit@barstool@male_a@average@base|base
sit barstool withback atbar cellphone male average|0x1CDC344C|ambient@scenarios@sit@barstool@withback@atbar@cellphone@male_a@average@base|base
sit barstool withback atbar drink drunk female average|0xA145FEF1|ambient@scenarios@sit@barstool@withback@atbar@drink@drunk@female_a@average@base|base
sit barstool withback atbar drink male average|0x757E6B1D|ambient@scenarios@sit@barstool@withback@atbar@drink@male_a@average@base|base
sit barstool withback atbar eat handheldfood male average|0x81D23972|ambient@scenarios@sit@barstool@withback@atbar@eat@handheldfood@male_a@average@base|base
sit barstool withback atbar interested left drink female average|0x70BFC1BB|ambient@scenarios@sit@barstool@withback@atbar@interested@left@drink@female_a@average@base|base
sit barstool withback atbar interested left male average|0xC66DB5BB|ambient@scenarios@sit@barstool@withback@atbar@interested@left@male_a@average@base|base
sit barstool withback atbar interested right drink male average|0x924E8263|ambient@scenarios@sit@barstool@withback@atbar@interested@right@drink@male_a@average@base|base
sit barstool withback atbar interested right male average|0x3A9258BF|ambient@scenarios@sit@barstool@withback@atbar@interested@right@male_a@average@base|base
sit barstool withback atbar passedout male average|0xF339E9D1|ambient@scenarios@sit@barstool@withback@atbar@passedout@male_a@average@base|base
sit barstool withback atbar smoke female average|0x89271C8D|ambient@scenarios@sit@barstool@withback@atbar@smoke@female_a@average@base|base
sit barstool withback atbar waiting male average|0xEB212A8A|ambient@scenarios@sit@barstool@withback@atbar@waiting@male_a@average@base|base
sit beachchair applysuntanlotion male average|0xC7225C81|ambient@scenarios@sit@beachchair@applysuntanlotion@male_a@average@base|base
sit beachchair male average|0x3A7AD3F6|ambient@scenarios@sit@beachchair@male_a@average@base|base
sit bench attable cellphone male average|0xA9947E59|ambient@scenarios@sit@bench@attable@cellphone@male_a@average@base|base
sit bench attable male average|0xA6268CB2|ambient@scenarios@sit@bench@attable@male_a@average@base|base
sit bench bored male average|0xF8E3AE4C|ambient@scenarios@sit@bench@bored@male_a@average@base|base
sit bench cellphone male average|0xB8C21A33|ambient@scenarios@sit@bench@cellphone@male_a@average@base|base
sit bench checkmap male average|0x6E0D3E3D|ambient@scenarios@sit@bench@checkmap@male_a@average@base|base
sit bench curls leftarm male average|0xAE721438|ambient@scenarios@sit@bench@curls@leftarm@male_a@average@base|base
sit bench curls rightarm male average|0xCE5D1B62|ambient@scenarios@sit@bench@curls@rightarm@male_a@average@base|base
sit bench drink drunk male average|0x974D2A56|ambient@scenarios@sit@bench@drink@drunk@male_a@average@base|base
sit bench drink male average|0x9C97D974|ambient@scenarios@sit@bench@drink@male_a@average@base|base
sit bench eat handheldfood sandwich male average|0xA57A1677|ambient@scenarios@sit@bench@eat@handheldfood@sandwich@male_a@average@base|base
sit bench feetup legscrossed male average|0x051AB0CF|ambient@scenarios@sit@bench@feetup@legscrossed@male_a@average@base|base
sit bench interested left male average|0x328D429D|ambient@scenarios@sit@bench@interested@left@male_a@average@base|base
sit bench interested right male average|0x2149B141|ambient@scenarios@sit@bench@interested@right@male_a@average@base|base
sit bench laptop male average|0x77B8BC60|ambient@scenarios@sit@bench@laptop@male_a@average@base|base
sit bench male average|0x4867E9C3|ambient@scenarios@sit@bench@male_a@average@base|base
sit bench male xxl|0xF78A278D|ambient@scenarios@sit@bench@male_a@xxl@base|base
sit bench noback cellphone male average|0xFA6446E1|ambient@scenarios@sit@bench@noback@cellphone@male_a@average@base|base
sit bench noback drink male average|0xBE8F8536|ambient@scenarios@sit@bench@noback@drink@male_a@average@base|base
sit bench noback male average|0x7CFBB958|ambient@scenarios@sit@bench@noback@male_a@average@base|base
sit bench noback read book male average|0x0A143E92|ambient@scenarios@sit@bench@noback@read@book@male_a@average@base|base
sit bench onbackrest male average|0x9A6ED19F|ambient@scenarios@sit@bench@onbackrest@male_a@average@base|base
sit bench smoke male average|0xEF21B7ED|ambient@scenarios@sit@bench@smoke@male_a@average@base|base
sit chair applysuntanlotion male average|0x91322A9F|ambient@scenarios@sit@chair@applysuntanlotion@male_a@average@base|base
sit chair attable bored male average|0x168CA99E|ambient@scenarios@sit@chair@attable@bored@male_a@average@base|base
sit chair attable cellphone makeup female average|0xEF965A76|ambient@scenarios@sit@chair@attable@cellphone@makeup@female_a@average@base|base
sit chair attable cellphone male average|0x15EA3162|ambient@scenarios@sit@chair@attable@cellphone@male_a@average@base|base
sit chair attable checkmap male average|0xB9E863BA|ambient@scenarios@sit@chair@attable@checkmap@male_a@average@base|base
sit chair attable crossword male average|0xCBA221F0|ambient@scenarios@sit@chair@attable@crossword@male_a@average@base|base
sit chair attable drink drunk male average|0x81495A48|ambient@scenarios@sit@chair@attable@drink@drunk@male_a@average@base|base
sit chair attable drink male average|0xCECC546E|ambient@scenarios@sit@chair@attable@drink@male_a@average@base|base
sit chair attable drink smoke male average|0x7ABC10C3|ambient@scenarios@sit@chair@attable@drink@smoke@male_a@average@base|base
sit chair attable eat handheldfood elongated male average|0x90012D10|ambient@scenarios@sit@chair@attable@eat@handheldfood@elongated@male_a@average@base|base
sit chair attable eat handheldfood sandwich male average|0x1FE6514D|ambient@scenarios@sit@chair@attable@eat@handheldfood@sandwich@male_a@average@base|base
sit chair attable female average|0x3E5C6B0D|ambient@scenarios@sit@chair@attable@female_a@average@base|base
sit chair attable interested forward drink male average|0x60CA0367|ambient@scenarios@sit@chair@attable@interested@forward@drink@male_a@average@base|base
sit chair attable interested left drink male average|0x81769ACA|ambient@scenarios@sit@chair@attable@interested@left@drink@male_a@average@base|base
sit chair attable interested left male average|0xE7B42FE6|ambient@scenarios@sit@chair@attable@interested@left@male_a@average@base|base
sit chair attable interested right drink male average|0xCAB26CE5|ambient@scenarios@sit@chair@attable@interested@right@drink@male_a@average@base|base
sit chair attable interested right male average|0x8EBFF16B|ambient@scenarios@sit@chair@attable@interested@right@male_a@average@base|base
sit chair attable laptop male average|0xBC102F77|ambient@scenarios@sit@chair@attable@laptop@male_a@average@base|base
sit chair attable passedout male average|0x282AAFB0|ambient@scenarios@sit@chair@attable@passedout@male_a@average@base|base
sit chair attable read book male average|0xC4FC24F9|ambient@scenarios@sit@chair@attable@read@book@male_a@average@base|base
sit chair attable smoke male average|0xCA681FE7|ambient@scenarios@sit@chair@attable@smoke@male_a@average@base|base
sit chair attable stressed male average|0x136EB74D|ambient@scenarios@sit@chair@attable@stressed@male_a@average@base|base
sit chair attable tablet male average|0x277906BC|ambient@scenarios@sit@chair@attable@tablet@male_a@average@base|base
sit chair attable wait male average|0xA8D07DD7|ambient@scenarios@sit@chair@attable@wait@male_a@average@base|base
sit chair bored male average|0x037D369F|ambient@scenarios@sit@chair@bored@male_a@average@base|base
sit chair cellphone makeup female average|0x089A2D90|ambient@scenarios@sit@chair@cellphone@makeup@female_a@average@base|base
sit chair cellphone male average|0x96AD9101|ambient@scenarios@sit@chair@cellphone@male_a@average@base|base
sit chair clean rifle male average|0x34A2ABE4|ambient@scenarios@sit@chair@clean@rifle@male_a@average@base|base
sit chair clipboard fillout male average|0xA5644C72|ambient@scenarios@sit@chair@clipboard@fillout@male_a@average@base|base
sit chair depressed male average|0xD2CB9D8A|ambient@scenarios@sit@chair@depressed@male_a@average@base|base
sit chair drink cocktailglass posh male average|0x5CA8AF8C|ambient@scenarios@sit@chair@drink@cocktailglass@posh@male_a@average@base|base
sit chair drink cocktailglass smoke male average|0x7EE32C55|ambient@scenarios@sit@chair@drink@cocktailglass@smoke@male_a@average@base|base
sit chair drink drunk male average|0xAA9A1B77|ambient@scenarios@sit@chair@drink@drunk@male_a@average@base|base
sit chair drink fastfoodcup smoke male average|0xD7D3912D|ambient@scenarios@sit@chair@drink@fastfoodcup@smoke@male_a@average@base|base
sit chair drink gangvibe male average|0x66C55B51|ambient@scenarios@sit@chair@drink@gangvibe@male_a@average@base|base
sit chair drink male average|0x3780F770|ambient@scenarios@sit@chair@drink@male_a@average@base|base
sit chair drink smoke male average|0x293DB535|ambient@scenarios@sit@chair@drink@smoke@male_a@average@base|base
sit chair eat handheldfood sandwich male average|0x42621340|ambient@scenarios@sit@chair@eat@handheldfood@sandwich@male_a@average@base|base
sit chair exhausted female average|0x7DBC70E5|ambient@scenarios@sit@chair@exhausted@female_a@average@base|base
sit chair fallasleep male average|0x6826476F|ambient@scenarios@sit@chair@fallasleep@male_a@average@base|base
sit chair feetonchair male average|0xD1DFDD12|ambient@scenarios@sit@chair@feetonchair@male_a@average@base|base
sit chair female average|0xCE2530B4|ambient@scenarios@sit@chair@female_a@average@base|base
sit chair gangvibe female average|0x39BD2F54|ambient@scenarios@sit@chair@gangvibe@female_a@average@base|base
sit chair groom gross male average|0x0F1D26A4|ambient@scenarios@sit@chair@groom@gross@male_a@average@base|base
sit chair guard rifle bored male average|0xE514302F|ambient@scenarios@sit@chair@guard@rifle@bored@male_a@average@base|base
sit chair ill male average|0xCF24DD08|ambient@scenarios@sit@chair@ill@male_a@average@base|base
sit chair laptop male average|0xCA2CBE6E|ambient@scenarios@sit@chair@laptop@male_a@average@base|base
sit chair noback male average|0x27CE4DE8|ambient@scenarios@sit@chair@noback@male_a@average@base|base
sit chair passedout male average|0x85971DBF|ambient@scenarios@sit@chair@passedout@male_a@average@base|base
sit chair read book male average|0x0F8B1DBB|ambient@scenarios@sit@chair@read@book@male_a@average@base|base
sit chair read magazine male average|0xF235D2D9|ambient@scenarios@sit@chair@read@magazine@male_a@average@base|base
sit chair rollcigarette male average|0xAF47382D|ambient@scenarios@sit@chair@rollcigarette@male_a@average@base|base
sit chair slumped drink male average|0xFB2EBD32|ambient@scenarios@sit@chair@slumped@drink@male_a@average@base|base
sit chair slumped male average|0xBC8ECB21|ambient@scenarios@sit@chair@slumped@male_a@average@base|base
sit chair slumped smoke male average|0x48C37295|ambient@scenarios@sit@chair@slumped@smoke@male_a@average@base|base
sit chair smoke blunt male average|0xAB48B0A6|ambient@scenarios@sit@chair@smoke@blunt@male_a@average@base|base
sit chair smoke male average|0x53646925|ambient@scenarios@sit@chair@smoke@male_a@average@base|base
sit chair stressed male average|0x74D507F6|ambient@scenarios@sit@chair@stressed@male_a@average@base|base
sit chair tablet male average|0x3CA30931|ambient@scenarios@sit@chair@tablet@male_a@average@base|base
sit officechair atdesk cellphone male average|0x51CF9A20|ambient@scenarios@sit@officechair@atdesk@cellphone@male_a@average@base|base
sit officechair atdesk feetup male average|0xC18B708B|ambient@scenarios@sit@officechair@atdesk@feetup@male_a@average@base|base
sit officechair atdesk laptop female average|0x05F5805C|ambient@scenarios@sit@officechair@atdesk@laptop@female_a@average@base|base
sit officechair attable male average|0xCEDDB381|ambient@scenarios@sit@officechair@attable@male_a@average@base|base
sit officechair male average|0xBC6C3E39|ambient@scenarios@sit@officechair@male_a@average@base|base
sit sofa interested left female average|0x77D283F2|ambient@scenarios@sit@sofa@interested@left@female_a@average@base|base
sit sofa interested right male average|0xF4DD2DA1|ambient@scenarios@sit@sofa@interested@right@male_a@average@base|base
sit sofa leftside bored male average|0x29CA37CC|ambient@scenarios@sit@sofa@leftside@bored@male_a@average@base|base
sit sofa leftside drink male average|0x7AAB3F3A|ambient@scenarios@sit@sofa@leftside@drink@male_a@average@base|base
sit sofa leftside male average|0x6E4D81EE|ambient@scenarios@sit@sofa@leftside@male_a@average@base|base
sit sofa leftside smoke male average|0x7F189239|ambient@scenarios@sit@sofa@leftside@smoke@male_a@average@base|base
sit sofa middle bored female average|0x966C6544|ambient@scenarios@sit@sofa@middle@bored@female_a@average@base|base
sit sofa middle drink female average|0x7E3A8C0F|ambient@scenarios@sit@sofa@middle@drink@female_a@average@base|base
sit sofa middle male average|0xDCB81ADD|ambient@scenarios@sit@sofa@middle@male_a@average@base|base
sit sofa middle smoke male average|0xBB15628B|ambient@scenarios@sit@sofa@middle@smoke@male_a@average@base|base
sit sofa middle watchtv male average|0xA16BAC02|ambient@scenarios@sit@sofa@middle@watchtv@male_a@average@base|base
sit sofa rightside bored male average|0x3934354A|ambient@scenarios@sit@sofa@rightside@bored@male_a@average@base|base
sit sofa rightside drink male average|0x6B7E5292|ambient@scenarios@sit@sofa@rightside@drink@male_a@average@base|base
sit sofa rightside male average|0xE401DEB2|ambient@scenarios@sit@sofa@rightside@male_a@average@base|base
sit sofa rightside smoke male average|0x8A3FD5BC|ambient@scenarios@sit@sofa@rightside@smoke@male_a@average@base|base
sit sofa rightside watchtv male average|0x2ED39A75|ambient@scenarios@sit@sofa@rightside@watchtv@male_a@average@base|base
]]
Sit.poses, Sit.byName = {}, {}
for line in SIT_DATA:gmatch("[^\n]+") do
  local name, hash, dict, clip = line:match("^(.-)|(0x%x+)|(.-)|(.-)$")
  if name then
    local kind = name:match("^sit (%S+)")
    local e = {name = name, hash = tonumber(hash), kind = kind, dict = dict, clip = clip}
    Sit.poses[#Sit.poses + 1] = e Sit.byName[name] = e
  end
end
Sit.KINDS = {{"chair", "Chairs"}, {"sofa", "Sofas"}, {"armchair", "Armchairs"}, {"barstool", "Bar stools"}, {"bench", "Benches"}, {"officechair", "Office chairs"}, {"beachchair", "Beach chairs"}}
Sit.DEFAULT = {chair = "sit chair bored male average", sofa = "sit sofa leftside male average", armchair = "sit armchair male average", barstool = "sit barstool male average",
               bench = "sit bench male average", officechair = "sit officechair male average", beachchair = "sit beachchair male average"}
function Sit.kind(it)      -- which kind of seat a placed prop is, from its model name
  local m = (it.model or ""):lower()
  if m:find("sofa", 1, true) or m:find("couch", 1, true) then return "sofa" end
  if m:find("armchair", 1, true) or m:find("recliner", 1, true) then return "armchair" end
  if m:find("stool", 1, true) then return "barstool" end
  if m:find("bench", 1, true) then return "bench" end
  if m:find("office", 1, true) then return "officechair" end
  if m:find("beach", 1, true) or m:find("lounger", 1, true) then return "beachchair" end
  return "chair"
end
function Sit.chosen(kind)       -- the pose for this kind of seat: the forced one in rv_config.txt, else the one picked in F9 > Sit poses, else the default
  local forced = CFG.sit_scenario
  if forced and forced ~= "" then
    if Sit.byName[forced] then return Sit.byName[forced] end
    local h = tonumber(forced)
    if h then return {name = forced, hash = h} end
  end
  local picked = vh.store.get("sitposes", {})[kind]
  return Sit.byName[picked or ""] or Sit.byName[Sit.DEFAULT[kind]] or Sit.byName[Sit.DEFAULT.chair]
end
-- One clip the way ViceMenu's Clips page plays it: PLAY_ENTITY_SCRIPTED_ANIM with the settings block the game's own scripts fill in
-- [menu/pages/animations.cpp] playClip. (vh.anim.play plays it as a layered clip, which looks like a half-run, not a full-body pose.)
function Sit.playScripted(me, dict, clip, loop)      -- inside a job
  if not (vh.buffer and vh.anim and vh.anim.request) then return false end
  local d, c = vh.joaat(dict) & 0xFFFFFFFF, vh.joaat(clip) & 0xFFFFFFFF
  local exists = vh.anim.exists and vh.anim.exists(dict)
  for _ = 1, 50 do if vh.anim.request(dict) then break end vh.wait(100) end
  if not vh.anim.loaded(dict) then log("sit clip dictionary did not load: " .. dict .. " (game has it: " .. tostring(exists) .. ")") return false end
  local b = vh.buffer(0x100)
  b:set_u32(8, d) b:set_u32(12, c)                        -- +0: dictionary, clip (the native reads from the pointer + 8)
  b:set_f32(20, 1.0) b:set_f32(24, 1.0)                   -- +12, +16
  b:set_f32(32, 0.125) b:set_f32(36, 0.125)               -- +24 blend in, +28 blend out
  b:set_i32(40, -1)                                       -- +32 duration: forever
  b:set_i64(56, loop and 1 or 0) b:set_i64(64, 1) b:set_i64(72, 0x8000)   -- +48 flags
  b:set_f32(80, -1.0)                                     -- +72
  N("TASK::CLEAR_PED_TASKS", me, true, false)
  local ok = NP("TASK::PLAY_ENTITY_SCRIPTED_ANIM", me, b)   -- [NAT] natives.h TASK::PLAY_ENTITY_SCRIPTED_ANIM
  if ok then Sit.clipHash = {d, c} end
  return ok
end
local FILE_SITSPOTS = "rv_sitspots.txt"      -- model|back|side|up|yaw   one line per furniture model, written when you get up after nudging
function Sit.loadSpots()
  if Sit.spots then return end
  Sit.spots = {}
  local text = vh.read_file(FILE_SITSPOTS)                                   -- [API Files]
  if not text then return end
  for line in (text .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local m, b, sd, u, y = line:match("^%s*([^|#]+)|([%-%d%.]+)|([%-%d%.]+)|([%-%d%.]+)|([%-%d%.]+)")
    if m and tonumber(b) and tonumber(sd) and tonumber(u) and tonumber(y) then
      local key = m:gsub("%s+$", ""):lower()
      Sit.spots[key] = {back = tonumber(b), side = tonumber(sd), up = tonumber(u), yaw = tonumber(y)}
    end
  end
end
function Sit.saveSpots()
  local out = {"# model|back|side|up|yaw  - where you sit on each furniture model (metres, degrees). Written when you get up after nudging; edit freely."}
  local keys = {}
  for k in pairs(Sit.spots or {}) do keys[#keys + 1] = k end
  table.sort(keys)
  for _, k in ipairs(keys) do local v = Sit.spots[k] out[#out + 1] = ("%s|%.2f|%.2f|%.2f|%d"):format(k, v.back, v.side, v.up, v.yaw) end
  vh.write_file(FILE_SITSPOTS, table.concat(out, "\n") .. "\n")
end
function Sit.calcAt()      -- the seat spot from the chair's CURRENT position and heading, so it stays on the chair
  local it = Sit.item
  if not (it and it.ent and alive(it.ent) and Sit.d) then return end
  local wp = wpos(it)
  local heading = (NV("ENTITY::GET_ENTITY_HEADING", it.ent) or 0) + math.rad(Sit.d.yaw or 0)   -- radians in this build
  local fx, fy = fwd(heading)                                                  -- the way the seat faces
  local sx, sy = fy, -fx                                                       -- to the sitter's right
  Sit.at = {x = wp.x - fx * Sit.d.back + sx * Sit.d.side, y = wp.y - fy * Sit.d.back + sy * Sit.d.side, z = wp.z + CFG.root_height + Sit.d.up}
  Sit.heading = heading Sit.fx, Sit.fy = fx, fy
end
function Sit.begin(me, hash, enter)   -- start the scenario: sit_call = "inplace" (default) or "atpos" (pinned to the seat spot: how ambient peds sit for hours)
  if (CFG.sit_call or "inplace") == "atpos" and Sit.at then
    return N("TASK::TASK_START_SCENARIO_AT_POSITION", me, hash, Sit.at, Sit.heading, -1, true, true, 0, 0.0, false)   -- [NAT] natives.h TASK::TASK_START_SCENARIO_AT_POSITION (ped, hash, pos, heading, duration, sitting, teleport, ...)
  end
  return N("TASK::TASK_START_SCENARIO_IN_PLACE_HASH", me, hash, -1, enter, 0, Sit.heading, false)   -- [NAT] natives.h TASK::TASK_START_SCENARIO_IN_PLACE_HASH
end
function Sit.reseatClip()      -- clip mode: move yourself to the new spot and play the looping clip again there
  local me = Me()
  if not (me and Sit.clip and Sit.item) then return end
  job("sitclip", function()
    Sit.calcAt()
    if NV("ENTITY::IS_ENTITY_ATTACHED", me) == true then N("ENTITY::DETACH_ENTITY", me, true, false) end
    N("ENTITY::SET_ENTITY_COORDS", me, Sit.at, false, false, false, false, -1.0)
    N("ENTITY::SET_ENTITY_HEADING", me, Sit.heading)
    N("TASK::CLEAR_PED_TASKS", me, true, false)
    Sit.playScripted(me, Sit.clip[1], Sit.clip[2], true)
    if (CFG.sit_attach or 0) == 1 then Sit.attach() end
  end)
end
function Sit.reseat(light)      -- light (a restart): start the pose over the old one and re-attach in the same frame, nothing cleared, so no T-pose gap. Otherwise (a nudge): let go, move you, clear, start again, attach
  local me = Me()
  if not (me and Sit.hash and Sit.item) then return end
  Sit.calcAt()
  if light then      -- a restart: let go and put you back on the seat spot, but do NOT clear the old pose (clearing is what flashes you upright)
    if NV("ENTITY::IS_ENTITY_ATTACHED", me) == true then N("ENTITY::DETACH_ENTITY", me, true, false) end
    N("ENTITY::SET_ENTITY_COORDS", me, Sit.at, false, false, false, false, -1.0)
    N("ENTITY::SET_ENTITY_HEADING", me, Sit.heading)
    Sit.begin(me, Sit.hash, false)
    Sit.lastStart = vh.ticks()
    if (CFG.sit_attach or 0) == 1 then Sit.attach() end
    return
  end
  if NV("ENTITY::IS_ENTITY_ATTACHED", me) == true then N("ENTITY::DETACH_ENTITY", me, true, false) end
  N("ENTITY::SET_ENTITY_COORDS", me, Sit.at, false, false, false, false, -1.0)
  N("ENTITY::SET_ENTITY_HEADING", me, Sit.heading)
  N("TASK::CLEAR_PED_TASKS", me, true, false)
  Sit.begin(me, Sit.hash, false)
  Sit.lastStart = vh.ticks()
  if (CFG.sit_attach or 0) == 1 then Sit.attach() end
end
function Sit.start(it)
  if S.busy or S.mode then return end
  local me = Me()
  if not (me and it.ent and alive(it.ent)) then return end
  local pose = Sit.chosen(Sit.kind(it))
  local useClip = (not pose) and CFG.anim_sit and CFG.anim_sit ~= ""
  if not pose and not useClip then say("no sit pose available") return end
  local wp = wpos(it)
  local heading = (NV("ENTITY::GET_ENTITY_HEADING", it.ent) or 0) + math.rad(CFG.sit_yaw or 0)   -- radians in this build
  S.mode = "sit" Sit.item = it
  setCollision(it.ent, false)                                                  -- so the seat doesn't lift you onto it
  Sit.hash = nil Sit.restarts = 0 Sit.lostSince = nil Sit.pending = nil Sit.helpUntil = vh.ticks() + 7000
  Sit.corr = {x = 0, y = 0, z = 0, r = 0}
  Sit.d = {back = CFG.sit_back, side = CFG.sit_side, up = CFG.sit_up, yaw = CFG.sit_yaw}   -- from rv_config.txt: the spot you nudged yourself to is written there when you get up
  Sit.loadSpots()
  local sp = Sit.spots[(it.model or ""):lower()]                               -- this model's own spot, else the general one from rv_config.txt
  if sp then Sit.d = {back = sp.back, side = sp.side, up = sp.up, yaw = sp.yaw} end
  Sit.d0 = {back = Sit.d.back, side = Sit.d.side, up = Sit.d.up, yaw = Sit.d.yaw}
  Sit.calcAt()
  heading = Sit.heading
  N("ENTITY::SET_ENTITY_COORDS", me, Sit.at, false, false, false, false, -1.0)
  N("ENTITY::SET_ENTITY_HEADING", me, heading)
  job("sit", function()
    local ok = false
    if pose and pose.dict and pose.dict ~= "" and CFG.sit_mode ~= "scenario" then
      -- the pose's looping clip: it holds until you get up (a scenario ends after its own sequence and the ped stands again)
      N("TASK::CLEAR_PED_TASKS", me, true, false)
      ok = Sit.playScripted(me, pose.dict, pose.clip, true)
      if not ok then ok = playAnim(pose.dict .. "|" .. pose.clip, -1, true) end
      log(("sit pose '%s' as clip %s|%s: %s"):format(pose.name, pose.dict, pose.clip, ok and "playing" or "not started"))
      if ok then
        Sit.clip = {pose.dict, pose.clip} Sit.t0 = vh.ticks()
        if (CFG.sit_attach or 0) == 1 then Sit.attach() else freezeMe(true) end                           -- held on the chair: no timer, no restarts, the clip loops until you get up
        say("sitting - Backspace to get up") return
      end
    end
    if pose then
      -- exactly what ViceMenu's Animations page does: [menu/pages/animations.cpp] playScenario
      local sh = pose.hash >= 0x80000000 and pose.hash - 0x100000000 or pose.hash                   -- the game's Hash is a signed 32-bit value
      Sit.hash = sh Sit.t0 = vh.ticks() Sit.lastStart = Sit.t0
      N("TASK::CLEAR_PED_TASKS", me, true, false)
      local called, err = Sit.begin(me, sh, false)                                                     -- no walk-in animation: you are already at the seat
      if called ~= false and (CFG.sit_attach or 0) == 1 then Sit.attach() end                           -- hold on at once so the pose never starts at the wrong height
      vh.wait(900)
      local any = NV("PED::IS_PED_USING_ANY_SCENARIO", me, false)                                  -- [NAT] natives.h PED::IS_PED_USING_ANY_SCENARIO
      local this = NV("PED::IS_PED_USING_SCENARIO_HASH", me, sh)                                   -- [NAT] natives.h PED::IS_PED_USING_SCENARIO_HASH
      log(("sit pose '%s' hash %d: call ok=%s, using any scenario=%s, using this one=%s"):format(pose.name, sh, tostring(called), tostring(any), tostring(this)))
      -- the checks are not trusted (they may not see a scenario started this way): the pose is kept unless the call itself failed
      ok = called ~= false
      Sit.scenario = ok or nil
      if ok and any ~= true and this ~= true then say("pose sent, the game did not confirm it (any=" .. tostring(any) .. " this=" .. tostring(this) .. ") - Backspace to cancel") return end
    end
    if not ok and useClip then ok = playAnim(CFG.anim_sit, -1, true) if ok then freezeMe(true) end end
    if not ok then
      say("could not start the sit pose - see the log")
      Sit.stop()
      return
    end
    say("sitting - Backspace to get up")
  end)
end
function Sit.attach()      -- fix the player to the chair at the seat spot [NAT] natives.h ENTITY::ATTACH_ENTITY_TO_ENTITY (ped, chair, bone, offset, rotation, ...)
  local me, it = Me(), Sit.item
  if not (me and it and it.ent and alive(it.ent) and Sit.at) then return end
  local wp = wpos(it)
  local h = NV("ENTITY::GET_ENTITY_HEADING", it.ent) or 0                      -- radians in this build
  local dx, dy = Sit.at.x - wp.x, Sit.at.y - wp.y
  local c, sn = math.cos(h), math.sin(h)
  local k = Sit.corr or {x = 0, y = 0, z = 0, r = 0}                           -- what the measuring loop in Sit.frame has learned about how the game really applies the offset
  local off = {x = dx * c + dy * sn + k.x, y = -dx * sn + dy * c + k.y, z = Sit.at.z - wp.z + k.z}   -- the seat spot in the chair's own frame
  local rot = {x = 0.0, y = 0.0, z = Sit.heading - h + k.r}
  if NV("ENTITY::IS_ENTITY_ATTACHED", me) == true then N("ENTITY::DETACH_ENTITY", me, true, false) end   -- a second attach is ignored while attached: let go first
  local called, err = N("ENTITY::ATTACH_ENTITY_TO_ENTITY", me, it.ent, 0, off, rot, false, false, false, false, 2)
  Sit.attached = true
  Sit.attachInfo = ("attach call ok=%s err=%s  off=(%.2f,%.2f,%.2f)"):format(tostring(called), tostring(err), off.x, off.y, off.z)
  log("sit " .. Sit.attachInfo)
end
function Sit.stop()
  local me = Me()
  local d0, it0 = Sit.d0, Sit.item
  if Sit.d and d0 and it0 and it0.model and (math.abs(Sit.d.back - d0.back) > 0.001 or math.abs(Sit.d.side - d0.side) > 0.001 or math.abs(Sit.d.up - d0.up) > 0.001 or Sit.d.yaw ~= d0.yaw) then
    Sit.loadSpots()
    Sit.spots[it0.model:lower()] = {back = Sit.d.back, side = Sit.d.side, up = Sit.d.up, yaw = Sit.d.yaw}   -- remember it for this furniture model only
    Sit.saveSpots()
  end
  if me then
    pcall(vh.anim.stop, me)
    if Sit.clipHash then                                                          -- [NAT] natives.h TASK::STOP_ANIM_TASK (as ViceMenu's Stop)
      local function sg(u) return u >= 0x80000000 and u - 0x100000000 or u end
      N("TASK::STOP_ANIM_TASK", me, sg(Sit.clipHash[1]), sg(Sit.clipHash[2]), 1.0)
      Sit.clipHash = nil
    end
    N("TASK::CLEAR_PED_TASKS", me, true, false)                                   -- [NAT] natives.h TASK::CLEAR_PED_TASKS
  end
  if Sit.attached and me then N("ENTITY::DETACH_ENTITY", me, true, true) end    -- [NAT] natives.h ENTITY::DETACH_ENTITY
  Sit.attached = nil
  Sit.clip = nil
  Sit.scenario = nil
  freezeMe(false)
  local it = Sit.item Sit.item = nil
  if it and it.ent and alive(it.ent) and not isFlat(it.cat) then setCollision(it.ent, Ride.solidOn or not vehMode()) end
  if S.mode == "sit" then S.mode = nil end
end
function Sit.keepAlive()      -- the scenario ends by itself after its sequence: when the game says none is running any more, start it again
  local me = Me()
  if not (me and Sit.hash and Sit.scenario) then return end
  local now = vh.ticks()
  if now - (Sit.checked or 0) < 500 then return end
  Sit.checked = now
  if (CFG.sit_attach or 0) == 1 and Sit.item and NV("ENTITY::IS_ENTITY_ATTACHED", me) ~= true then Sit.attach() end   -- a restart lets go of you: hold on again
  local any = NV("PED::IS_PED_USING_ANY_SCENARIO", me, false)
  local this = NV("PED::IS_PED_USING_SCENARIO_HASH", me, Sit.hash)
  Sit.dbg = ("scenario any=%s this=%s restarts=%d  seated for %ds"):format(tostring(any), tostring(this), Sit.restarts or 0, math.floor((now - (Sit.t0 or now)) / 1000))
  if (CFG.sit_refresh_s or 0) > 0 and now - (Sit.lastStart or now) > CFG.sit_refresh_s * 1000 then
    Sit.restarts = (Sit.restarts or 0) + 1
    Sit.reseat(CFG.sit_noclear == 1)                                            -- before the pose ends by itself
    log("sit pose started again (timer)")
  end
  if any == true or this == true then Sit.lostSince = nil return end
  Sit.lostSince = Sit.lostSince or now
  if now - Sit.lostSince > 300 and (Sit.restarts or 0) < 500 then
    Sit.restarts = (Sit.restarts or 0) + 1 Sit.lostSince = nil
    Sit.reseat(CFG.sit_noclear == 1)                                            -- straight back into the seat
    log("sit pose restarted (" .. Sit.restarts .. ")")
  end
end
function Sit.frame()
  In.block()
  Sit.keepAlive()
  if Sit.d and Sit.at then      -- nudge where you sit: arrows = left/right/forward/back, R/F = up/down, Q/E = turn. The values shown go into rv_config.txt
    local step, dx, dy, dz, dyaw = 0.05, 0, 0, 0, 0
    if pulse("RIGHT") then dx = dx + 1 end
    if pulse("LEFT") then dx = dx - 1 end
    if pulse("UP") then dy = dy + 1 end
    if pulse("DOWN") then dy = dy - 1 end
    if pulse("R") then dz = dz + 1 end
    if pulse("F") then dz = dz - 1 end
    if pulse("E") then dyaw = dyaw + 1 end
    if pulse("Q") then dyaw = dyaw - 1 end
    if dx ~= 0 or dy ~= 0 or dz ~= 0 or dyaw ~= 0 then
      Sit.d.back = Sit.d.back - dy * step Sit.d.side = Sit.d.side + dx * step Sit.d.up = Sit.d.up + dz * step
      Sit.d.yaw = Sit.d.yaw + dyaw * 5
      Sit.helpUntil = vh.ticks() + 3000
      Sit.pending = Sit.pending or vh.ticks() Sit.lastNudge = vh.ticks()
    end
    local now = vh.ticks()
    if Sit.pending and (now - Sit.lastNudge > 250 or now - Sit.pending > 700) and (Sit.hash or Sit.clip) then   -- the pose is anchored where it started: move yourself, then start it again right there
      Sit.pending = nil
      if Sit.clip then Sit.reseatClip() else Sit.reseat() end
    end
    if vh.ticks() < (Sit.helpUntil or 0) then UI.dim() UI.panel(UI.W / 2 - 330, 840, 660, 90, 215) UI.text(("seat   back %.2f   side %.2f   up %.2f   turn %d"):format(Sit.d.back, Sit.d.side, Sit.d.up, Sit.d.yaw), UI.W / 2, 852, 20, rgba(UI.C.dim, 255), 1, 4) UI.hints({{kb = "Arrows", pad = "dpad", d = "Move"}, {kb = "R/F", pad = "rt/lt", d = "Up / down"}, {kb = "Q/E", pad = "lb/rb", d = "Turn"}}, UI.W / 2, 884, 30, 1) end
  end
  if In.pressed("BACK") then Sit.stop() return end
  UI.dim() UI.hints({{kb = "Bksp", pad = "b", d = "Get up"}}, UI.W / 2, 1000, 34, 1)
end

-- --- Outfits: what YOU are wearing, saved in slots and put back on (done by the RVSafehouseMoney plugin: ViceHook's outfitSave / outfitApply) ---
-- The game keeps a saved outfit only until it closes, so they must be saved again after a restart. Events: see plugin.cpp.
local Outfits = {mask = 0, seen = 0, SLOTS = 8}
vh.on("rvsafehouse.outfit.state", function(_, v)                                  -- [API Events] vh.on
  if type(v) == "table" and type(v.mask) == "number" then Outfits.mask = math.tointeger(v.mask) or 0 Outfits.seen = vh.ticks() end
end)
vh.on("rvsafehouse.outfit.result", function(_, v)
  if type(v) ~= "table" then return end
  local nm = Outfits.names()[tostring(v.slot)] or ("outfit " .. tostring(v.slot))
  if v.ok == 1 then
    if v.op == "save" then say("saved: " .. nm) elseif v.op == "apply" then say("now wearing: " .. nm) end
  else
    if v.op == "save" then say("the game would not save what you are wearing") elseif v.op == "apply" then say("could not put that outfit on (it is lost when the game closes - save it again)") end
  end
end)
function Outfits.names() return vh.store.get("outfitnames", {}) end
function Outfits.up() return Outfits.seen > 0 and vh.ticks() - Outfits.seen < 5000 end
function Outfits.has(i) return Outfits.mask & (1 << (i - 1)) ~= 0 end
function Outfits.save(i, name)
  if not Outfits.up() then say("outfits need RVSafehouseMoney.asi (put it in the mods folder)") return end
  local n = Outfits.names() n[tostring(i)] = name vh.store.set("outfitnames", n)
  vh.emit("rvsafehouse.outfit.save", {slot = i})
  Outfits.mask = Outfits.mask | (1 << (i - 1))
end
function Outfits.wear(i)
  if not Outfits.up() then say("outfits need RVSafehouseMoney.asi") return end
  vh.emit("rvsafehouse.outfit.apply", {slot = i})
end
function Outfits.drop(i)
  vh.emit("rvsafehouse.outfit.release", {slot = i})
  Outfits.mask = Outfits.mask & ~(1 << (i - 1))
end
function Outfits.free() for i = 1, Outfits.SLOTS do if not Outfits.has(i) then return i end end end

-- ---------------------------------------------------------------------------------------------------------------------
-- 11. Decorator: place mode with a live gizmo
-- ---------------------------------------------------------------------------------------------------------------------
local Place = {}   -- module
Cur = nil    -- (declared earlier) the piece being placed: {ent, item|nil, entry, r={x,y,z}, yaw, step, paid, fresh, orig, axis}
local STEPS = {0.01, 0.02, 0.05, 0.25, 1.0}
-- (Menu is forward-declared up with Dealer)
local onAnchorKey

local function snapAxis(vx, vy) if math.abs(vx) >= math.abs(vy) then return "x", vx >= 0 and 1 or -1 end return "y", vy >= 0 and 1 or -1 end
local function camYaw()
  if Place.camYawNow then return Place.camYawNow - dHeading() end                   -- the placing camera (below)
  local r = NV("CAM::GET_GAMEPLAY_CAM_ROT", 2) return (r and r.z or 0) - dHeading()
end
-- Placing camera: a detached scripted camera that circles the piece, so the player's own view is left alone.
-- Natives: CAM::CREATE_CAMERA / SET_CAM_COORD / POINT_CAM_AT_COORD / SET_CAM_FOV / SET_CAM_ACTIVE / RENDER_SCRIPT_CAMS / DESTROY_CAM
-- (natives.h, same calls the Showroom uses); CAM::GET_GAMEPLAY_CAM_COORD (natives.h) gives the starting view.
function Place.camStart(target)
  Place.camStop()
  local cam = NV("CAM::CREATE_CAMERA", vh.joaat("DEFAULT_SCRIPTED_CAMERA"), true)
  if not (cam and cam ~= 0) then return end
  local ctr = wpos({x = target.x, y = target.y, z = 0.5})
  local gc = NV("CAM::GET_GAMEPLAY_CAM_COORD")
  local ang, r = 0, 3.6
  if gc and gc.x and ctr then
    ang = math.atan(gc.y - ctr.y, gc.x - ctr.x)
    r = clamp(math.sqrt((gc.x - ctr.x) ^ 2 + (gc.y - ctr.y) ^ 2), 2.2, 6)
  end
  Place.cam, Place.ang, Place.r, Place.h, Place.t = cam, ang, r, 1.6, nil
  N("CAM::SET_CAM_FOV", cam, 60.0)
  N("CAM::SET_CAM_ACTIVE", cam, true)
  Place.camUpdate(target)
  N("CAM::RENDER_SCRIPT_CAMS", true, false, 0, true, false, 0)
end
function Place.camUpdate(target)
  if not Place.cam then return end
  local now = vh.ticks()
  local dt = (now - (Place.t or now)) / 1000
  if dt > 0.2 or dt < 0 then dt = 0.016 end
  Place.t = now
  if In.down("A") then Place.ang = Place.ang - 1.6 * dt elseif In.down("D") then Place.ang = Place.ang + 1.6 * dt end
  if In.down("Z") then Place.r = clamp(Place.r - 4 * dt, 1.5, 7) elseif In.down("C") then Place.r = clamp(Place.r + 4 * dt, 1.5, 7) end
  local spd = tonumber(CFG.place_look) or 1.0
  local look = 0
  if In.havePad and not In.back and math.abs(In.rx or 0) > 0.15 then look = look + In.rx * 2.2 * dt * spd end       -- right stick left/right: turn the view
  if In.havePad and not In.back and math.abs(In.ry or 0) > 0.15 then Place.r = clamp(Place.r - In.ry * 4 * dt, 1.5, 7) end   -- right stick up/down: zoom
  local okm, m = pcall(vh.mouse)                                                    -- [API Input] vh.mouse: moving the mouse turns the view
  if okm and m and m.inside then
    if Place.mx then
      local dx = m.x - Place.mx
      if math.abs(dx) > 0.0004 and math.abs(dx) < 0.25 then look = look + dx * 6.0 * spd end
    end
    Place.mx = m.x
  else Place.mx = nil end
  Place.ang = Place.ang + look
  if In.vp.START then Place.ang = Place.ang + math.pi / 2 end                      -- controller: Start turns the view a quarter
  local ctr = wpos({x = target.x, y = target.y, z = 0.5})                           -- fixed height: raising the piece never moves the view
  if not (ctr and ctr.x) then return end
  local cx, cy = ctr.x + Place.r * math.cos(Place.ang), ctr.y + Place.r * math.sin(Place.ang)
  N("CAM::SET_CAM_COORD", Place.cam, {x = cx, y = cy, z = ctr.z + Place.h}, false)
  N("CAM::POINT_CAM_AT_COORD", Place.cam, ctr)
  Place.camYawNow = math.atan(-(ctr.x - cx), ctr.y - cy)                           -- heading the camera looks along
end
function Place.camStop()
  Place.camYawNow = nil
  if Place.cam then N("CAM::RENDER_SCRIPT_CAMS", false, false, 0, true, false, 0) N("CAM::DESTROY_CAM", Place.cam, false) Place.cam = nil end
end   -- in the base frame (ride-along mode)     -- [NAT] corroborated (radians per [API Values])
function Place.snapFloor()
  local p = Cur
  local base = S.anchor.floor
  local w = wpos(p.r)
  local z = groundZ(w.x, w.y, base + 2.5) or base    -- probe down from 2.5 m above the interior floor; fall back to the stored floor
  if vehMode() then z = base end                      -- the RV's floor is part of the vehicle: the map ground under it is the road, not the floor
  local dims = modelDims(p.ent)
  p.r.z = (z - base) - (dims and dims.min.z or 0) + (p.zoff or 0)
end
function Place.begin(spec)   -- spec = {entry=catalog entry} (new)  or {item=placed item} (edit)
  if Cur or not S.anchor or not S.inside then return end
  local me = Me() local pos = me and coordsOf(me)
  if not pos then if spec.entry then Money.add(spec.entry.price) end return end
  local P = {step = 3, paid = 0, axis = "x"}
  if spec.item then
    local it = spec.item
    P.item, P.ent, P.r, P.yaw, P.zoff = it, it.ent, {x = it.x, y = it.y, z = it.z}, it.yaw, 0
    P.pitch, P.roll = it.pitch or 0, it.roll or 0
    P.orig = {x = it.x, y = it.y, z = it.z, yaw = it.yaw, pitch = it.pitch or 0, roll = it.roll or 0}
    if not (P.ent and alive(P.ent)) then say("that piece isn't loaded") return end
    pcall(vh.native, "ENTITY::DETACH_ENTITY", P.ent, true, true)             -- ride-along: take it off the RV while you move it
  else
    local e = spec.entry
    local h = (NV("ENTITY::GET_ENTITY_HEADING", me) or 0) - dHeading()
    local fx, fy = fwd(h)
    local bp = toBase(pos)
    P.entry, P.fresh, P.paid, P.zoff = e, true, e.price, e.zoff
    P.r = {x = bp.x + fx * 2.2 - S.anchor.x, y = bp.y + fy * 2.2 - S.anchor.y, z = 0}
    P.yaw = h
    P.pitch, P.roll = 0, 0
    P.ent = makeObject(e.key, P.r, P.yaw, 0, 0)
    if not P.ent then Money.add(e.price) say("the game refused " .. e.model .. " - refunded") return end
  end
  Cur = P
  S.mode = "place"
  Ride.hold(true)
  ghostify(P.ent)
  freezeMe(true)
  if P.fresh and not (P.entry and isFlat(P.entry.cat)) then Place.snapFloor() end   -- boards go where you put them
  placeEntity(P.ent, P.r, P.yaw, P.pitch, P.roll)
  Place.camStart(P.r)
end
local function endPlace()
  Place.camStop()
  Cur = nil S.mode = nil freezeMe(false)
end
function Place.confirm()
  local P = Cur
  local cat = P.item and P.item.cat or P.entry.cat
  solidify(P.ent, isFlat(cat))
  attachToRV(P.ent, P.r, P.yaw, P.pitch, P.roll, isFlat(cat))
  if P.item then
    P.item.x, P.item.y, P.item.z, P.item.yaw = P.r.x, P.r.y, P.r.z, P.yaw
    P.item.pitch, P.item.roll = P.pitch, P.roll
  else
    local e = P.entry
    S.items[#S.items + 1] = {id = S.nextId, cat = e.cat, label = e.label, model = e.model, key = e.key, x = P.r.x, y = P.r.y, z = P.r.z,
      yaw = P.yaw, pitch = P.pitch, roll = P.roll, paid = P.paid, zone = e.zone or "none", ent = P.ent}
    S.nextId = S.nextId + 1
  end
  saveLayout()
  endPlace() say("placed and saved")
  if Menu then Menu.show() end
end
function Place.cancel()
  local P = Cur
  if P.item then            -- edit: put it back where it was
    P.item.x, P.item.y, P.item.z, P.item.yaw = P.orig.x, P.orig.y, P.orig.z, P.orig.yaw
    P.item.pitch, P.item.roll = P.orig.pitch, P.orig.roll
    placeEntity(P.ent, P.item, P.item.yaw, P.item.pitch, P.item.roll) solidify(P.ent, isFlat(P.item.cat))
    attachToRV(P.ent, P.item, P.item.yaw, P.item.pitch, P.item.roll, isFlat(P.item.cat))
    say("move cancelled")
  else                      -- new purchase: remove the preview and refund in full
    Pool.release(P.ent, P.entry.key)
    Money.add(P.paid) say("cancelled - refunded " .. money(P.paid))
  end
  endPlace()
  if Menu then Menu.show() end
end
function Place.frame()
  local P = Cur
  if not (P.ent and alive(P.ent)) then say("the piece vanished - placement cancelled") endPlace() return end
  In.block()                                                -- [API Input]: keep every key from the game while decorating
  local step = STEPS[P.step]
  local moved = false
  local function nudge(axis, sign) P.r[axis] = P.r[axis] + sign * step moved = true P.axis = axis end
  if settings.cam_relative then                                              -- arrows move the piece the way they point ON SCREEN (up = away from the view)
    local function dirKey(sx, sy)
      local o = wpos(P.r)
      local ox, oy = toScreen(o)
      if ox then
        local best, ba, bs = nil, -2, 1
        for _, ax in ipairs({"x", "y"}) do
          for _, sg in ipairs({1, -1}) do
            local w = {x = o.x, y = o.y, z = o.z}
            local b = wpos({x = P.r.x + (ax == "x" and sg or 0), y = P.r.y + (ax == "y" and sg or 0), z = P.r.z})
            local ex, ey = toScreen(b)
            if ex then
              local vx, vy = (ex - ox) * 16 / 9, ey - oy
              local len = math.sqrt(vx * vx + vy * vy)
              if len > 1e-6 then
                local d = (vx * sx + vy * sy) / len
                if d > ba then best, ba, bs = ax, d, sg end
              end
            end
          end
        end
        if best then return best, bs end
      end
      local c = camYaw()                                                       -- piece not on screen: use the camera's heading
      local fx, fy = fwd(c)
      local rx, ry = math.cos(c), math.sin(c)
      if sy ~= 0 then local ax, sg = snapAxis(fx, fy) return ax, sg * -sy end
      local ax, sg = snapAxis(rx, ry) return ax, sg * sx
    end
    local ax, sg
    if pulse("UP")    then ax, sg = dirKey(0, -1) nudge(ax, sg) end
    if pulse("DOWN")  then ax, sg = dirKey(0, 1) nudge(ax, sg) end
    if pulse("RIGHT") then ax, sg = dirKey(1, 0) nudge(ax, sg) end
    if pulse("LEFT")  then ax, sg = dirKey(-1, 0) nudge(ax, sg) end
  else
    if pulse("RIGHT") then nudge("x", 1) end if pulse("LEFT") then nudge("x", -1) end
    if pulse("UP") then nudge("y", 1) end if pulse("DOWN") then nudge("y", -1) end
  end
  if pulse2("W", "PAGEUP") then nudge("z", 1) end
  if pulse2("S", "PAGEDOWN") then nudge("z", -1) end
  local okShift, shiftHeld = pcall(vh.key_down, "0x10")                        -- Shift (hex key name, [API Input])
  local rot = (okShift and shiftHeld) and math.rad(1) or math.rad(15)                           -- Shift = fine rotation
  if pulse("Q") then P.yaw = P.yaw + rot moved = true end
  if pulse("E") then P.yaw = P.yaw - rot moved = true end
  local function tilt(field, sign) P[field] = (P[field] + sign * rot) % (2 * math.pi) moved = true end
  if pulse("R") then tilt("pitch", 1) end            -- pitch (nose up/down): lean a board, stand a panel upright
  if pulse("T") then tilt("pitch", -1) end
  if pulse("G") then tilt("roll", 1) end             -- roll (sideways tilt)
  if pulse("H") then tilt("roll", -1) end
  if In.pressed("X") then P.pitch, P.roll = 0, 0 moved = true end                          -- X: level it again
  if In.pressed("B") then                                                                   -- B: snap all three angles to the nearest 90 deg
    local q = math.pi / 2
    P.yaw, P.pitch, P.roll = math.floor(P.yaw / q + 0.5) * q, math.floor(P.pitch / q + 0.5) * q, math.floor(P.roll / q + 0.5) * q
    moved = true
  end
  if In.pressed("TAB") then P.step = P.step % #STEPS + 1 end
  if In.pressed("F") then Place.snapFloor() moved = true end
  if moved then placeEntity(P.ent, P.r, P.yaw, P.pitch, P.roll) end
  Place.camUpdate(P.r)
  -- gizmo: three world axes drawn from the piece's origin (projected to the screen)
  local o = wpos(P.r)
  local sx0, sy0 = toScreen(o)
  if sx0 then
    local axes = {x = {1, 0, 0, 0xFF3B3BFF}, y = {0, 1, 0, 0x3BFF3BFF}, z = {0, 0, 1, 0x3B8BFFFF}}
    for name, a in pairs(axes) do
      local ex, ey = toScreen({x = o.x + a[1], y = o.y + a[2], z = o.z + a[3]})
      if ex then
        vh.draw.line(sx0, sy0, ex, ey, name == P.axis and 0.006 or 0.003, a[4])
        vh.draw.text(name:upper(), ex, ey - 0.02, 0.022, a[4], 1)
      end
    end
    local fx, fy = fwd(P.yaw)    -- yaw arrow
    local hx, hy = toScreen({x = o.x + fx * 1.2, y = o.y + fy * 1.2, z = o.z})
    if hx then vh.draw.line(sx0, sy0, hx, hy, 0.003, 0xFFE03BFF) vh.draw.text("FRONT", hx, hy - 0.02, 0.018, 0xFFE03BFF, 1) end
  end
  UI.dim()
  local px0, py0, pw0 = 56, 560, 640
  UI.panel(px0, py0, pw0, 464, 225)
  UI.text(P.item and "MOVING" or "PLACING", px0 + 28, py0 + 16, 16, rgba(UI.C.accent, 255), 0, 2)
  UI.shadow(P.item and P.item.label or P.entry.label, px0 + 26, py0 + 34, 38, rgba(UI.C.text, 255), 0, 2)
  UI.rect(px0 + 28, py0 + 88, pw0 - 56, 1, 0xFFFFFF30)
  local function stat(lbl, v, cx) UI.text(lbl, cx, py0 + 100, 15, rgba(UI.C.dim, 255), 0, 2) UI.text(v, cx, py0 + 118, 30, rgba(UI.C.text, 255), 0, 2) end
  stat("X", ("%.2f"):format(P.r.x), px0 + 28) stat("Y", ("%.2f"):format(P.r.y), px0 + 170) stat("HEIGHT", ("%.2f"):format(P.r.z), px0 + 312)
  stat("STEP", ("%.2f m"):format(STEPS[P.step]), px0 + 478)
  UI.text(("Turn %d   Tilt %d   Roll %d   (rotation 15 deg%s)"):format(math.floor(math.deg(P.yaw) % 360 + 0.5), math.floor(math.deg(P.pitch) % 360 + 0.5), math.floor(math.deg(P.roll) % 360 + 0.5), In.last == "pad" and "" or ", Shift = 1 deg"),
          px0 + 28, py0 + 166, 20, rgba(UI.C.dim, 255), 0, 4)
  UI.rect(px0 + 28, py0 + 200, pw0 - 56, 1, 0xFFFFFF30)
  UI.controls({
    {kb = "Arrows", pad = "lstick", d = "Move"}, {kb = "W/S", pad = "rt/lt", d = "Height"},
    {kb = "Q/E", pad = "lb/rb", d = "Turn"}, {kb = "Tab", pad = "y", d = "Step size"},
    {kb = "R/T", pad = "back/rstick", d = "Tilt"}, {kb = "G/H", pad = "back/rstick", d = "Roll"},
    {kb = "X", pad = "x", d = "Level"}, {kb = "B", pad = "rs", d = "Snap 90"},
    {kb = "F", pad = "ls", d = "To floor"}, {kb = "Mouse/A/D", pad = "rstick", d = "Turn view"}, {kb = "Z/C", pad = "rstick", d = "Zoom view"},
    {kb = "Shift", pad = nil, d = "Fine turn"},
    {kb = "Enter", pad = "a", d = "Place it"}, {kb = "Bksp", pad = "b", d = "Cancel"},
  }, px0 + 28, py0 + 214, pw0 - 56, 2, 28)
  if In.pressed("RETURN") then Place.confirm() elseif In.pressed("BACK") then Place.cancel() end
end

-- ---------------------------------------------------------------------------------------------------------------------
-- 12. On-screen menu (shop / edit / sell / wardrobe) - drawn with vh.draw, driven by vh.key_pressed
-- ---------------------------------------------------------------------------------------------------------------------
local function rvOut()   -- the player's RV is out in the world (not stored in the garage) and still loaded
  local c = S.claim
  return c and not c.garaged and c.ent and alive(c.ent) and true or false
end
local openFurniture, onHomeKey, Ball   -- defined with the hotkeys (section 13); the home menu calls them
Menu = {stack = {}, sel = 1}
local function nearestItems()
  local me = Me() local p = me and coordsOf(me)
  local list = {}
  for _, it in ipairs(S.items) do list[#list + 1] = {it = it, d = p and dist(p, wpos(it)) or 0} end
  table.sort(list, function(a, b) return a.d < b.d end)
  return list
end
local screens = {}
function screens.home()
  local rows = {}
  if not vehMode() then      -- ride-along RVs need no button: walking in or out of the RV does it
    rows[#rows + 1] = S.inside and {label = "Exit RV interior", fn = function() Menu.close() Interior.exit() end}
                                or {label = "Enter RV interior", fn = function() Menu.close() Interior.enter() end}
  end
  rows[#rows + 1] = {label = "Customize my RV: colours in a 3D view", off = not (S.claim and S.claim.ent), fn = function() Showroom.begin() end}
  rows[#rows + 1] = {label = "Bike rack: move the bike on the rack", off = not (Bike.ent and Bike.loaded), fn = Bike.adjust}
  rows[#rows + 1] = {label = "Fix RV: set it upright", off = not (S.claim and S.claim.ent), fn = function()
    Menu.close()
    local rv = S.claim and S.claim.ent
    local p = rv and alive(rv) and coordsOf(rv)
    if not p then say("your RV isn't loaded here") return end
    local h = NV("ENTITY::GET_ENTITY_HEADING", rv) or 0
    N("ENTITY::FREEZE_ENTITY_POSITION", rv, false) Ride.held = false
    N("ENTITY::SET_ENTITY_COORDS", rv, {x = p.x, y = p.y, z = p.z + 0.6}, false, false, false, false, -1.0)
    N("ENTITY::SET_ENTITY_ROTATION", rv, {x = 0, y = 0, z = h}, 2, true)        -- [NAT] natives.h (radians in this build)
    say("RV set upright")
  end}
  rows[#rows + 1] = {label = "Open Furniture & Decorator", fn = function() openFurniture() end}
  if Ball.any() then rows[#rows + 1] = {label = "Put the basketball back", fn = function() Menu.close() Ball.putBack() end} end
  rows[#rows + 1] = {label = "Close", fn = function() Menu.close() end}
  return "My RV", rows
end
function screens.main()
  local rows = {{label = "Shop: buy furniture >", go = "shop"}, {label = "Edit / move placed furniture >", go = "edit"},
    {label = "Sell placed furniture >", go = "sell"}, {label = "Add a prop by name (to the shop)", fn = function() Menu.addCustom() end},
    {label = "Close", fn = function() Menu.close() end}}
  return "Furniture  " .. money(Money.get()), rows
end
function screens.shop()
  local rows = {}
  for _, c in ipairs(CATS) do rows[#rows + 1] = {label = c.name .. " (" .. #catalog[c.id] .. ") >", go = "cat:" .. c.id} end
  return "Shop  " .. money(Money.get()), rows
end
local function catScreen(id)
  local rows, name = {}, id
  for _, c in ipairs(CATS) do if c.id == id then name = c.name end end
  for _, e in ipairs(catalog[id]) do
    local ok = e.key ~= nil
    rows[#rows + 1] = {label = e.label, right = ok and money(e.price) or "(not in this game)", off = not ok or Money.get() < e.price,
      fn = function()
        if not e.key then say(e.model .. " isn't a model in this game - edit " .. FILE_CATALOG) return end
        if not Money.spend(e.price) then say("not enough money") return end
        Menu.hide() Place.begin({entry = e})
      end}
  end
  if #rows == 0 then rows[1] = {label = "(empty - add items in " .. FILE_CATALOG .. ")", off = true} end
  return name .. "  " .. money(Money.get()), rows
end
function screens.edit()
  local rows = {}
  for _, n in ipairs(nearestItems()) do
    rows[#rows + 1] = {label = n.it.label, right = ("%.1f m"):format(n.d), hover = n.it, fn = function() Menu.hide() Place.begin({item = n.it}) end}
  end
  if #rows == 0 then rows[1] = {label = "(nothing placed yet)", off = true} end
  return "Move which piece?", rows
end
function screens.sell()
  local rows = {}
  for _, n in ipairs(nearestItems()) do
    local refund = math.floor(n.it.paid * (tonumber(CFG.rv_sell_percent) or 75) / 100)
    rows[#rows + 1] = {label = n.it.label, right = "sell " .. money(refund), hover = n.it, fn = function()
      Pool.release(n.it.ent, n.it.key)
      for i, o in ipairs(S.items) do if o == n.it then table.remove(S.items, i) break end end
      Money.add(refund) saveLayout() say("sold " .. n.it.label .. " for " .. money(refund))
      Menu.rebuild()
    end}
  end
  if #rows == 0 then rows[1] = {label = "(nothing to sell)", off = true} end
  return "Sell which piece?", rows
end
function screens.dealer()
  local rows = {}
  for _, e in ipairs(Dealer.list()) do
    rows[#rows + 1] = {label = e.name, right = "$" .. e.price, fn = function() Dealer.buy(e) end}
  end
  if #rows == 0 then rows[#rows + 1] = {label = "(no RVs listed - add some to " .. FILE_DEALER .. ")", fn = function() end} end
  local mine = S.claim and S.claim.key and Fleet.label(Defaults.name(S.claim.key), S.claim.key) or "RV"
  if Dealer.stored() then
    rows[#rows + 1] = {label = "Garage: bring out my " .. mine, fn = function() Dealer.retrieve() end}
  elseif Dealer.missing() then
    rows[#rows + 1] = {label = "Garage: my " .. mine .. " is missing - bring it out", fn = function() Dealer.retrieve() end}
  else
    rows[#rows + 1] = {label = "Garage: store my " .. mine .. " in the lot", off = not S.claim, fn = function() Dealer.store() end}
  end
  local names = {}
  for name in pairs(Fleet.d()) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    local key = Fleet.keyOf(Fleet.d()[name])
    rows[#rows + 1] = {label = "Garage: bring out my " .. Fleet.label(name, key), fn = function() Fleet.bringOut(name) end}
  end
  rows[#rows + 1] = {label = "Sell my RV + all furniture (start from scratch)", off = not S.claim, fn = function() Dealer.sellRV() end}
  rows[#rows + 1] = {label = "Close", fn = function() Menu.close() end}
  return "Lakeland RV Sales", rows
end
function screens.food()
  local rows = {}
  for _, f in ipairs(FOODS) do
    rows[#rows + 1] = {label = f.name, right = ("+%d%% health"):format(f.heal * 100) .. (f.boost > 0 and (", boost " .. f.boost .. "m") or ""),
      fn = function() Menu.close() Zone.eat(f) end}
  end
  rows[#rows + 1] = {label = "Close", fn = function() Menu.close() end}
  return "Fridge - what do you want?", rows
end
function screens.sleep()
  local rows = {}
  for _, t in ipairs(SLEEP_TIMES) do
    rows[#rows + 1] = {label = "Sleep until " .. t[1]:lower(), right = t[3], fn = function() Menu.close() Zone.sleep(t[2], t[1]) end}
  end
  rows[#rows + 1] = {label = "Never mind", fn = function() Menu.close() end}
  return "Sleep", rows
end
function screens.outfitdel()
  local rows = {}
  for i = 1, Outfits.SLOTS do
    if Outfits.has(i) then rows[#rows + 1] = {label = "Delete: " .. (Outfits.names()[tostring(i)] or ("Outfit " .. i)), fn = function() Outfits.drop(i) Menu.rebuild() end} end
  end
  rows[#rows + 1] = {label = "Back", fn = function() table.remove(Menu.stack) Menu.sel = 1 Menu.rebuild() end}
  return "Delete which outfit?", rows
end
function screens.wardrobe()
  local rows = {}
  for i = 1, Outfits.SLOTS do                                                  -- your own saved outfits come first
    if Outfits.has(i) then rows[#rows + 1] = {label = "Wear: " .. (Outfits.names()[tostring(i)] or ("Outfit " .. i)), fn = function() Menu.close() Outfits.wear(i) end} end
  end
  rows[#rows + 1] = {label = "Saved outfits last until you close the game", off = true}
  rows[#rows + 1] = {label = "Save what I'm wearing now as an outfit", fn = function()
    if not Outfits.up() then say("the new RVSafehouseMoney.asi isn't running yet - restart the game once so it loads (it was just replaced)") return end
    local slot = Outfits.free()
    if not slot then say("all " .. Outfits.SLOTS .. " outfit slots are used - delete one first") return end
    Menu.hide()
    Text.ask("Name this outfit", "Outfit " .. slot, function(text)           -- [API vh.ask_text]
      text = (text or ""):gsub("^%s+", ""):gsub("%s+$", "")
      Outfits.save(slot, text ~= "" and text or ("Outfit " .. slot))
      S.mode = "menu" Menu.rebuild()
    end)
  end}
  if Outfits.mask ~= 0 then rows[#rows + 1] = {label = "Delete an outfit >", go = "outfitdel"} end
  rows[#rows + 1] = {label = "Close", fn = function() Menu.close() end}
  return "Wardrobe - your own saved outfits", rows
end
function screens.showroom()
  local rows = {}
  for _, cat in ipairs(Look.CATS) do
    local i = Look.current(cat)
    rows[#rows + 1] = {label = cat.name, right = "<  " .. (i > 0 and cat.opts[i][1] or (cat.id == "tint" and "None" or "Factory")) .. "  >",
      cycle = function(d) Look.step(cat, d) Menu.rebuild() end, fn = function() Look.step(cat, 1) Menu.rebuild() end}
  end
  rows[#rows + 1] = {label = "Done - keep this look", fn = function() Menu.close() say("saved: your RV keeps this look, also in the garage") end}
  return "Showroom - your RV", rows
end
function screens.pickcat(ctx)
  local rows = {}
  for _, c in ipairs(CATS) do rows[#rows + 1] = {label = c.name, fn = function() ctx(c) end} end
  return "Which category?", rows
end

local function build(name, ctx)
  if name:sub(1, 4) == "cat:" then return catScreen(name:sub(5)) end
  return screens[name](ctx)
end
function Menu.rebuild()
  local top = Menu.stack[#Menu.stack]
  if not top then return end
  top.title, top.rows = build(top.name, top.ctx)
  Menu.sel = clamp(Menu.sel, 1, math.max(#top.rows, 1))
end
function Menu.push(name) Menu.stack[#Menu.stack + 1] = {name = name, sel = Menu.sel} Menu.sel = 1 Menu.rebuild() end
function Menu.open(name)
  Menu.stack = {} Menu.sel = 1 Menu.push(name) S.mode = "menu"
end
function Menu.show() if #Menu.stack > 0 then S.mode = "menu" Menu.rebuild() else Menu.open("main") end end
function Menu.hide() S.mode = nil end
function Menu.close() Showroom.stop() Menu.stack = {} S.mode = nil freezeMe(false) end
-- --- Showroom: a scripted camera circles the RV while you change its colours (same camera natives as Watch TV) ---
function Showroom.begin(fromBuy)
  local c = S.claim
  if not (c and c.ent and alive(c.ent)) then say("your RV has to be out in the world first") return end
  if Showroom.on or S.busy or (S.mode and S.mode ~= "menu") then return end
  Showroom.on = true Showroom.t = nil Showroom.r = 12 Showroom.h = 3.2
  local h = NV("ENTITY::GET_ENTITY_HEADING", c.ent) or 0
  Showroom.ang = math.atan(math.cos(h), -math.sin(h)) + 0.7                         -- start on the front corner, looking at the RV
  freezeMe(true)
  local cam = NV("CAM::CREATE_CAMERA", vh.joaat("DEFAULT_SCRIPTED_CAMERA"), true)   -- [NAT] corroborated; camera type name unverified
  if cam and cam ~= 0 then
    Showroom.cam = cam
    N("CAM::SET_CAM_FOV", cam, 50.0)
    N("CAM::SET_CAM_ACTIVE", cam, true)
    Showroom.frame()
    N("CAM::RENDER_SCRIPT_CAMS", true, false, 0, true, false, 0)
  else say("3D camera unavailable on this build: choose the colours from the menu") end
  Menu.open("showroom")
  if fromBuy then say("choose your RV's colours - Done when you like it") end
end
function Showroom.frame()
  local c = S.claim
  if not (c and c.ent and alive(c.ent)) then Menu.close() return end
  local now = vh.ticks()
  local dt = (now - (Showroom.t or now)) / 1000
  if dt > 0.2 or dt < 0 then dt = 0.016 end
  Showroom.t = now
  local spin = 0.25
  if In.down("A") then spin = -1.4 elseif In.down("D") then spin = 1.4 end
  if In.down("Q") then Showroom.r = clamp(Showroom.r - 8 * dt, 7, 20) elseif In.down("E") then Showroom.r = clamp(Showroom.r + 8 * dt, 7, 20) end
  Showroom.ang = Showroom.ang + spin * dt
  local ctr = NV("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", c.ent, {x = 0, y = -3.6, z = 1.3})   -- about the middle of the RV
  if not (ctr and ctr.x) then return end
  if Showroom.cam then
    N("CAM::SET_CAM_COORD", Showroom.cam, {x = ctr.x + Showroom.r * math.cos(Showroom.ang), y = ctr.y + Showroom.r * math.sin(Showroom.ang), z = ctr.z + Showroom.h}, false)
    N("CAM::POINT_CAM_AT_COORD", Showroom.cam, ctr)
  end
  UI.dim()
  UI.rect(0, 0, UI.W, 84, 0x000000F0) UI.rect(0, 996, UI.W, 84, 0x000000F0)
  UI.rect(0, 84, UI.W, 2, rgba(UI.C.accent, 255)) UI.rect(0, 994, UI.W, 2, rgba(UI.C.accent, 255))
  UI.text("LAKELAND  RV  SALES", UI.W - 60, 18, 20, rgba(UI.C.accent, 255), 2, 2)
  UI.shadow("Customize your RV", UI.W - 60, 38, 38, rgba(UI.C.text, 255), 2, 2)
  UI.hints({{kb = "A/D", pad = "rstick", d = "Turn view"}, {kb = "Q/E", pad = "lt/rt", d = "Zoom"}, {kb = "Arrows", pad = "dpad", d = "Change"},
            {kb = "Enter", pad = "a", d = "Next"}}, UI.W / 2, 1018, 34, 1)
end
function Showroom.stop()
  if not Showroom.on then return end
  Showroom.on = nil
  if Showroom.cam then N("CAM::RENDER_SCRIPT_CAMS", false, false, 0, true, false, 0) N("CAM::DESTROY_CAM", Showroom.cam, false) Showroom.cam = nil end
end
function Menu.addCustom()   -- type a model name, pick a category + price -> appended to rv_catalog.txt
  Menu.hide()
  Text.ask("Prop model name", "", function(text)
    text = (text:gsub("%s", ""))
    local key, kind = vh.find_model(text)
    if not key then say("'" .. text .. "' isn't in the game's spawn lists") S.mode = "menu" return end
    if kind ~= "object" then say("'" .. text .. "' is a " .. tostring(kind) .. ", not a prop") S.mode = "menu" return end
    Menu.stack[#Menu.stack + 1] = {name = "pickcat", ctx = function(c)
      local line = ("%s|%s|%s|%d|0|\n"):format(c.id, text, text, 150)
      vh.write_file(FILE_CATALOG, (vh.read_file(FILE_CATALOG) or "") .. line)
      loadCatalog() say(("added %s to %s for $150 (edit the price in %s)"):format(text, c.name, FILE_CATALOG))
      table.remove(Menu.stack) Menu.rebuild() S.mode = "menu"
    end}
    Menu.sel = 1 Menu.rebuild() S.mode = "menu"
  end)
end

function Menu.frame()
  In.block()
  local top = Menu.stack[#Menu.stack]
  if not top then S.mode = nil return end
  if not top.rows then Menu.rebuild() top = Menu.stack[#Menu.stack] end
  local rows = top.rows
  if pulse("UP") then Menu.sel = Menu.sel > 1 and Menu.sel - 1 or #rows end
  if pulse("DOWN") then Menu.sel = Menu.sel < #rows and Menu.sel + 1 or 1 end
  if not In.havePad or In.last ~= "pad" then
    if pulse("W") then Menu.sel = Menu.sel > 1 and Menu.sel - 1 or #rows end   -- raw keys: the pad's triggers never move the cursor
    if pulse("S") then Menu.sel = Menu.sel < #rows and Menu.sel + 1 or 1 end
  end
  local row = rows[Menu.sel]
  if row and row.cycle then
    if In.pressed("LEFT") then row.cycle(-1) elseif In.pressed("RIGHT") then row.cycle(1) end
  end
  if In.pressed("RETURN") and row and not row.off then
    if row.go then if row.pre then row.pre() end Menu.push(row.go) elseif row.fn then safe("menu", row.fn) end
    return
  end
  if In.pressed("BACK") then
    if #Menu.stack > 1 then table.remove(Menu.stack) Menu.sel = 1 Menu.rebuild() else Menu.close() end
    return
  end
  UI.dim()
  local now = vh.ticks()
  if Menu.shownTop ~= top then Menu.shownTop = top Menu.openAt = now Menu.glide = nil end
  local ease = clamp((now - (Menu.openAt or now)) / 220, 0, 1)
  ease = 1 - (1 - ease) ^ 3
  local isShop = top.name == "dealer"
  local title = tostring(top.title or ""):gsub("%s+cash:.*$", "")
  if isShop then title = "Showroom" end
  local x, y, w = 72 - (1 - ease) * 50, Showroom.on and 120 or 96, 640
  local HDR, RH, FTR = isShop and 138 or 118, 54, 64
  local shown = math.min(#rows, 10)
  local first = clamp(Menu.sel - 5, 1, math.max(#rows - shown + 1, 1))
  local h = HDR + shown * RH + 14 + FTR
  local A = 255 * ease
  UI.panel(x, y, w, h, 232 * ease)
  -- header
  UI.hgrad(x, y + 2, w, HDR - 2, UI.C.accent, 34 * ease, 0, 14)
  UI.text(isShop and "LAKELAND  RV  SALES" or "RV  SAFEHOUSE", x + 32, y + 20, isShop and 22 or 18, rgba(UI.C.accent, A), 0, 2)
  UI.shadow(title, x + 30, y + (isShop and 46 or 40), 52, rgba(UI.C.text, A), 0, 2)
  if isShop then UI.text("Quality RVs. Fair prices. Lakeland's own.", x + 32, y + 104, 20, rgba(UI.C.dim, A), 0, 4) end
  local cash = math.floor(Money.get() or 0)
  local cs = "$" .. tostring(cash):reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", "")
  UI.rect(x + w - 190, y + 24, 160, 46, rgba(0x000000, 130 * ease))
  UI.frameRect(x + w - 190, y + 24, 160, 46, rgba(UI.C.gold, 90 * ease))
  UI.text("CASH", x + w - 180, y + 26, 13, rgba(UI.C.gold, A), 0, 2)
  UI.text(cs, x + w - 40, y + 36, 26, rgba(UI.C.gold, A), 2, 2)
  UI.rect(x + 28, y + HDR - 2, w - 56, 1.5, rgba(0xFFFFFF, 40 * ease))
  -- rows
  local ry0 = y + HDR + 8
  local target = (Menu.sel - first) * RH
  Menu.glide = Menu.glide and (Menu.glide + (target - Menu.glide) * 0.4) or target
  if math.abs(Menu.glide - target) < 0.5 then Menu.glide = target end
  UI.hgrad(x + 8, ry0 + Menu.glide, w - 16, RH - 4, UI.C.accent, 90 * ease, 14 * ease, 16)
  UI.rect(x + 8, ry0 + Menu.glide, 5, RH - 4, rgba(UI.C.accent, A))
  for i = first, first + shown - 1 do
    local r = rows[i]
    local yy = ry0 + (i - first) * RH
    local sel = i == Menu.sel
    local col = r.off and UI.C.off or (sel and 0xFFFFFF or 0xC9D3DC)
    UI.text(r.label, x + 34 + (sel and 6 or 0), yy + 10, 27, rgba(col, A), 0, sel and 0 or 0)
    if r.right then
      local rc = r.off and UI.C.off or ((tostring(r.right):sub(1, 1) == "$") and UI.C.gold or (sel and UI.C.accent or UI.C.dim))
      if r.cycle and sel and not r.off then
        local tw = UI.tw(tostring(r.right), 25)
        UI.tri(x + w - 38, yy + RH / 2 - 2, 8, 1, rgba(UI.C.accent, A))
        UI.text(tostring(r.right), x + w - 56, yy + 11, 25, rgba(UI.C.text, A), 2)
        UI.tri(x + w - 56 - tw - 18, yy + RH / 2 - 2, 8, -1, rgba(UI.C.accent, A))
      else
        UI.text(tostring(r.right), x + w - 30, yy + 11, 25, rgba(rc, A), 2)
      end
    end
    UI.rect(x + 28, yy + RH - 2, w - 56, 1, rgba(0xFFFFFF, 12 * ease))
  end
  if #rows > shown then   -- scroll track
    local th = shown * RH - 8
    UI.rect(x + w - 10, ry0, 3, th, rgba(0xFFFFFF, 25))
    local kh = math.max(30, th * shown / #rows)
    UI.rect(x + w - 10, ry0 + (th - kh) * ((first - 1) / math.max(#rows - shown, 1)), 3, kh, rgba(UI.C.accent, 255))
  end
  -- footer
  local fy = y + h - FTR + 10
  UI.rect(x, fy - 8, w, 1, rgba(0xFFFFFF, 25 * ease))
  local list = {{kb = "Arrows", pad = "dpad", d = "Select"}, {kb = "Enter", pad = "a", d = "Confirm"}, {kb = "Bksp", pad = "b", d = (#Menu.stack > 1) and "Back" or "Close"}}
  if row and row.cycle then table.insert(list, 2, {kb = "Arrows", pad = "dpad", d = "Change"}) end
  UI.hints(list, x + 28, fy + 4, 30, 0)
  UI.text(("%d / %d"):format(Menu.sel, #rows), x + w - 30, y + HDR - 30, 18, rgba(UI.C.dim, A), 2, 4)
  -- highlight the piece under the cursor in Edit/Sell lists (screen-projected marker)
  if row and row.hover and row.hover.ent then
    local px, py = toScreen(wpos(row.hover))
    if px then
      local cx, cy = px * UI.W, py * 1080
      UI.tri(cx, cy - 6, 16, -2, rgba(UI.C.gold, 255))
      local lw = UI.tw(row.hover.label, 24) + 28
      UI.rect(cx - lw / 2, cy - 64, lw, 38, 0x000000B0)
      UI.rect(cx - lw / 2, cy - 64, lw, 3, rgba(UI.C.gold, 255))
      UI.text(row.hover.label, cx, cy - 59, 24, rgba(UI.C.text, 255), 1)
    end
  end
end

-- ---------------------------------------------------------------------------------------------------------------------
-- 13. Hotkeys, settings, ViceMenu page
-- ---------------------------------------------------------------------------------------------------------------------
local bound = {}
local function bind(slot, key, fn)   -- (re)binds a hotkey; [API vh.hotkey]: unknown name = error, fn=nil removes
  if bound[slot] then pcall(vh.hotkey, bound[slot], nil) end
  local ok = pcall(vh.hotkey, key, fn)
  if ok then bound[slot] = key else say(slot .. " key '" .. tostring(key) .. "' is not a valid key name") end
end
openFurniture = function()      -- the F6 menu: furniture only. Works from the home menu too.
  safe("furniture", function()
    if S.mode == "place" or S.busy then return end
    if S.mode and S.mode ~= "menu" then return end
    if not S.inside and S.anchor then          -- the "inside" flag can be lost (reload, failed resume): trust the player's position instead
      local me = Me() local p = me and coordsOf(me)
      if p and dist(p, anchorPos()) < 60 then S.inside = true saveState() Furn.spawnAll() end
    end
    if not S.anchor and S.claim and S.claim.ent and alive(S.claim.ent) then      -- no interior yet: standing inside the RV sets it up
      local me = Me() local p = me and coordsOf(me)
      if p then
        local lx, ly, lz = Bike.local_(S.claim.ent, p)
        if math.abs(lx) < 1.1 and ly > (Bike.edge(S.claim.ent) or -7.4) + 0.6 and ly < 3.0 and lz > -1.0 and lz < 2.2 then
          onAnchorKey()
          if S.anchor then S.inside = true saveState() Furn.spawnAll() end
        end
      end
    end
    if not S.inside then Menu.close() say(S.anchor and "your RV isn't ready: take it out first, then use the RV menu beside it" or "this RV has no interior yet: stand on its floor inside and use the prompt to set it up") return end
    Menu.open("main")
  end)
end
onHomeKey = function()
  safe("home", function()
    if S.mode == "place" then return end
    if S.mode == "menu" then Menu.close() return end
    if S.mode or S.busy then return end
    if not rvOut() then say("your RV isn't out - claim it, or take it out of the garage at Lakeland RV Sales") return end
    Menu.open("home")
  end)
end
onAnchorKey = function()
  safe("anchor", function()
    if S.inside and not (S.claim and S.claim.ent and alive(S.claim.ent)) then say("leave the RV first, then set the anchor where the interior should begin") return end   -- inside your claimed RV is exactly where it should be set
    local me = Me() local p = me and coordsOf(me)
    if not p then return end
    local floor = groundZ(p.x, p.y, p.z + 0.5) or (p.z - CFG.root_height)   -- floor level under the player (or root minus ped height)
    local rv = S.claim and S.claim.ent
    if S.claim and not (rv and alive(rv)) then                               -- handle lost: look for the claimed RV right around the player
      local v = NV("VEHICLE::GET_CLOSEST_VEHICLE", p, 25.0, 0, 70)
      if v and vh.model_key(v) == S.claim.key then S.claim.ent = v rv = v end
    end
    local rp = rv and alive(rv) and coordsOf(rv)
    local rh = rv and NV("ENTITY::GET_ENTITY_HEADING", rv)
    if not (rp and rh) then
      say(S.claim and "anchor NOT tied to the RV: your claimed RV isn't found within 25 m of you. Stand inside/next to it and press the key again" or "anchor NOT tied to an RV: claim it first (claim key), then press the anchor key inside it")
    elseif dist(p, rp) >= 12 then
      say(("anchor NOT tied to the RV: you are %.0f m from it. Stand inside it and press the key again"):format(dist(p, rp)))
    end
    if rp and rh and dist(p, rp) < 12 then
      local old = S.anchor
      local newA = {x = p.x, y = p.y, z = p.z, floor = p.z - CFG.root_height, h = NV("ENTITY::GET_ENTITY_HEADING", me) or 0,
                    rv = {x = rp.x, y = rp.y, z = rp.z, h = rh}}
      carryFurniture(old, newA)
      S.anchor = newA
      saveState()
      say("anchor set INSIDE your RV - furniture will now ride along with it. Use the RV menu > Enter to test")
      return
    end
    S.anchor = {x = p.x, y = p.y, z = p.z, floor = floor, h = NV("ENTITY::GET_ENTITY_HEADING", me) or 0}
    log("anchor set WITHOUT ride-along (not near the claimed RV)")
    saveState()
    say(("anchor set at a fixed spot (floor %.2f) - it does NOT ride with the RV. To make it ride: claim the RV, stand inside it, press the key again"):format(floor))
  end)
end

local settingsRaw = vh.settings({                                                    -- [API Settings] (page: ViceMenu > Lua mods > That RV Life: settings)
  {key = "interact_key", label = "Interact key",      default = "E",   options = {"E", "F", "G", "X", "C"}},
  {key = "any_vehicle", label = "Any vehicle can be a safehouse", default = true},
  {key = "cam_relative", label = "Arrow keys follow the camera", default = true},
  {key = "solid_parked", label = "Furniture is solid while the RV is parked (stand on it, build on the roof)", default = true},
  {key = "solid_furniture", label = "Furniture is solid while riding the RV (can tip the RV over)", default = false},
  {key = "use_wallet",  label = "Pay with game cash (needs RVSafehouseMoney.asi), else the mod's own budget", default = true},
}, function(key, value)
end)
-- Without ViceMenu there is no settings page, so the keys can also be set in rv_config.txt (key_interact);
-- a value there wins over the page.
local KEY_OVERRIDE = {interact_key = "key_interact"}
settings = setmetatable({}, {__index = function(_, k)
  local ck = KEY_OVERRIDE[k]
  local v = ck and CFG[ck]
  if type(v) == "string" and v ~= "" and #v <= 12 and not v:find("%s") then return v end      -- a key name only
  return settingsRaw[k]
end})

local page = vh.page("That RV Life")                                        -- [API Menu]
page:info("RV menu: stand beside your RV and use the prompt")
page:action("Check my game cash (plugin status)", function()
  if Money.pluginUp() then say(("game cash: %s (read by the RVSafehouseMoney plugin)"):format(money(Money.wallet)))
  else say("the RVSafehouseMoney plugin isn't running: put RVSafehouseMoney.asi in the mods folder and restart the game. Until then the mod's own budget is used") end
end)
page:action("Sell my RV + all furniture (start from scratch)", function() Dealer.sellRV() end)

-- ---------------------------------------------------------------------------------------------------------------------
-- 14. Main loops
-- ---------------------------------------------------------------------------------------------------------------------

-- ---------------------------------------------------------------------------------------------------------------------
-- Bike rack on the back of the RV: a real bicycle rides on the rear of your RV; take it off to ride, put it back to drive on.
-- Natives: ENTITY::ATTACH_ENTITY_TO_ENTITY / DETACH_ENTITY / IS_ENTITY_ATTACHED (natives.h, same calls the Sit module uses),
-- VEHICLE::SET_VEHICLE_ON_GROUND_PROPERLY (natives.h), ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS. Spawning: vh.spawn_vehicle / vh.spawn_object [API Spawning].
-- ---------------------------------------------------------------------------------------------------------------------
Bike = {ent = nil, rack = nil, loaded = false}
do
  local d = vh.store.get("bike") or {}
  Bike.owned = d.owned == true
  Bike.d = {x = d.x or 0.0, y = d.y or 0.0, z = d.z or 0.0, yaw = d.yaw or 90.0}
  Bike.rearY = d.rear     -- set with F9 > "the back of the RV is here"; otherwise the model size (or a guess)
end
function Bike.model() return S.claim and S.claim.key and Defaults.name(S.claim.key) or nil end
function Bike.save()           -- [API Storage]: the bike is yours; where it sits on the back is remembered per RV model
  local bikes = vh.store.get("bikes") if type(bikes) ~= "table" then bikes = {} end
  local m = Bike.model()
  if m then bikes[m] = {x = Bike.d.x, y = Bike.d.y, z = Bike.d.z, yaw = Bike.d.yaw, rear = Bike.rearY} vh.store.set("bikes", bikes) end
  vh.store.set("bike", {owned = Bike.owned, x = Bike.d.x, y = Bike.d.y, z = Bike.d.z, yaw = Bike.d.yaw, rear = Bike.rearY})
end
function Bike.useModel(key)    -- the RV is another model: use the bike mount saved for it (or the model's default, or the plain guess)
  local m = key and Defaults.name(key)
  if not m then return end
  local bikes = vh.store.get("bikes") if type(bikes) ~= "table" then bikes = {} end
  local b = bikes[m]
  if not b then local def = Defaults.get(key) b = def and def.bike end
  if not b and next(bikes) == nil then Bike.save() return end                 -- nothing saved per model yet: what you tuned before belongs to this RV
  if b then Bike.d = {x = b.x or 0.0, y = b.y or 0.0, z = b.z or 0.0, yaw = b.yaw or 90.0} Bike.rearY = b.rear
  else Bike.d = {x = 0.0, y = 0.0, z = 0.0, yaw = 90.0} Bike.rearY = nil end
  Bike.rackDirty = true
  if Bike.ent and alive(Bike.ent) and Bike.want then Bike.fix(true) end
end
function Bike.rv() local rv = S.claim and S.claim.ent if rv and alive(rv) then return rv end end
function Bike.edge(rv)     -- rear end and underside of the RV in its own frame (from its model size)
  local dims = modelDims(rv)
  return Bike.rearY or (dims and dims.min.y) or -3.9, dims and dims.min.z or -1.2
end
function Bike.local_(rv, p)    -- a world point in the RV's own frame (x right, y forward, z up)
  local rp, h = coordsOf(rv), NV("ENTITY::GET_ENTITY_HEADING", rv) or 0
  local dx, dy = p.x - rp.x, p.y - rp.y
  return dx * math.cos(h) + dy * math.sin(h), -dx * math.sin(h) + dy * math.cos(h), p.z - rp.z
end
function Bike.rearPoint(rv, back)    -- a point behind the RV in world coordinates
  local minY = Bike.edge(rv)
  return NV("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", rv, {x = 0.0, y = minY - (back or 0.5), z = 0.0})
end
function Bike.rackFollow()     -- every frame: keep the rack on the back of the RV (non-physics, like the furniture)
  if not (Bike.rackOn and Bike.rack and alive(Bike.rack)) then return end
  local rv = Bike.rv()
  if not rv then return end
  local p, h = coordsOf(rv), NV("ENTITY::GET_ENTITY_HEADING", rv)
  if not (p and h) then return end
  local L = Bike.rackLast
  if L and math.abs(L.x - p.x) < 0.003 and math.abs(L.y - p.y) < 0.003 and math.abs(L.z - p.z) < 0.003 and math.abs(L.h - h) < 0.0005 and not Bike.rackDirty then return end
  Bike.rackLast, Bike.rackDirty = {x = p.x, y = p.y, z = p.z, h = h}, false
  local minY, minZ = Bike.edge(rv)
  local w = NV("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", rv, {x = Bike.d.x, y = minY - 0.25 + Bike.d.y, z = minZ + 0.6 + Bike.d.z})
  if w then
    N("ENTITY::SET_ENTITY_COORDS", Bike.rack, w, false, false, false, false, -1.0)
    N("ENTITY::SET_ENTITY_HEADING", Bike.rack, h + math.rad(Bike.d.yaw - 90.0))
  end
end
function Bike.fix(quiet)   -- put the bike (and the rack) on the back of the RV
  local rv = Bike.rv()
  if not (rv and Bike.ent and alive(Bike.ent)) then return false end
  local minY, minZ = Bike.edge(rv)
  if NV("ENTITY::IS_ENTITY_ATTACHED", Bike.ent) == true then N("ENTITY::DETACH_ENTITY", Bike.ent, true, false) end   -- a second attach is ignored while attached
  local off = {x = Bike.d.x, y = minY - 0.5 + Bike.d.y, z = minZ + 0.9 + Bike.d.z}
  local rot = {x = 0.0, y = 0.0, z = math.rad(Bike.d.yaw)}                      -- radians in this build; 90 = the bike lies across the back
  local ok = N("ENTITY::ATTACH_ENTITY_TO_ENTITY", Bike.ent, rv, 0, off, rot, false, false, false, false, 2)
  Bike.loaded = ok and true or false
  Bike.want = Bike.loaded                    -- from now on the mod keeps it on the RV (Bike.tick)
  if not quiet then Bike.diagAt = vh.ticks() + 1500 end
  if Bike.rack and alive(Bike.rack) then      -- the rack is a prop the game would not carry with the RV when attached, so the script moves it every frame (Bike.rackFollow)
    if NV("ENTITY::IS_ENTITY_ATTACHED", Bike.rack) == true then N("ENTITY::DETACH_ENTITY", Bike.rack, true, false) end
    N("ENTITY::SET_ENTITY_COLLISION", Bike.rack, false, false, false)
    N("ENTITY::FREEZE_ENTITY_POSITION", Bike.rack, true)
    Bike.rackOn = true Bike.rackLast = nil
    Bike.rackFollow()
  end
  return Bike.loaded
end
function Bike.get()        -- first time: pay; after that it is yours. Spawns the bike and the rack, loaded on the back
  local rv = Bike.rv()
  if not rv then say("your RV isn't loaded here") return end
  if not Bike.owned then
    if Money.get() < (CFG.bike_price or 0) then say(("not enough money: the bike costs $%d"):format(CFG.bike_price or 0)) return end
  end
  local key = vh.find_model(tostring(CFG.bike_model))                              -- [API Spawning] vh.find_model
  if not key then say("the game doesn't know the bike '" .. tostring(CFG.bike_model) .. "' - set bike_model in rv_config.txt (a name from ViceMenu > Vehicles > Bicycles)") return end
  local at = Bike.rearPoint(rv, 2.0)
  local h = NV("ENTITY::GET_ENTITY_HEADING", rv) or 0
  local v = vh.spawn_vehicle(key, {x = at.x, y = at.y, z = at.z + 0.5}, h + math.pi / 2)   -- [API Spawning] vh.spawn_vehicle
  if not v then say("could not create the bike '" .. tostring(CFG.bike_model) .. "'") return end
  if not Bike.owned then Money.spend(CFG.bike_price or 0) Bike.owned = true Bike.save() end
  Bike.ent = v
  local rname = ""      -- no rack prop: the bike hangs on the RV by itself (the prop would not follow the RV)
  if rname ~= "" and not (Bike.rack and alive(Bike.rack)) then
    local rk = vh.find_model(rname)
    Bike.rack = rk and vh.spawn_object(rk, {x = at.x, y = at.y, z = at.z + 0.5})   -- [API Spawning] vh.spawn_object
  end
  Bike.fix()
  say(Bike.loaded and "bike on the rack" or "the bike is behind your RV (the rack attach failed, see ViceHook.log)")
end
function Bike.unload()
  local rv = Bike.rv()
  if not (rv and Bike.ent and alive(Bike.ent)) then return end
  Bike.want = false
  N("ENTITY::DETACH_ENTITY", Bike.ent, true, false)
  local at = Bike.rearPoint(rv, 2.2)
  local h = NV("ENTITY::GET_ENTITY_HEADING", rv) or 0
  N("ENTITY::SET_ENTITY_COORDS", Bike.ent, {x = at.x, y = at.y, z = at.z + 0.6}, false, false, false, false, -1.0)
  N("ENTITY::SET_ENTITY_HEADING", Bike.ent, h + math.pi / 2)
  N("VEHICLE::SET_VEHICLE_ON_GROUND_PROPERLY", Bike.ent, false, 0, false)          -- [NAT] natives.h
  Bike.loaded = false
end
function Bike.prompt(p)    -- the "E" prompt text + action when you stand at the back of the RV
  local rv = Bike.rv()
  if not rv then return nil end
  local speed = NV("ENTITY::GET_ENTITY_SPEED", rv) or 0
  if speed > 1.0 then return nil end
  local rear = Bike.rearPoint(rv, 0.8)
  local minY = Bike.edge(rv)
  local lx, ly, lz = Bike.local_(rv, p)
  if not (rear and ly < minY + 0.6 and ly > minY - 3.0 and math.abs(lx) < 1.8 and lz < 2.5 and lz > -2.5) then return nil end   -- behind the back bumper, not along the side
  if not (Bike.ent and alive(Bike.ent)) then
    Bike.ent, Bike.loaded = nil, false
    return Bike.owned and "Get your bike" or ("Buy a bike for the rack ($" .. tostring(CFG.bike_price or 0) .. ")"), Bike.get
  end
  if Bike.loaded then return "Take the bike off the rack", Bike.unload end
  return "Put the bike on the rack", function()
    local bp = coordsOf(Bike.ent)
    if bp and dist(bp, rear) > 12 then      -- it was left far away: bring it
      N("ENTITY::SET_ENTITY_COORDS", Bike.ent, {x = rear.x, y = rear.y, z = rear.z + 0.8}, false, false, false, false, -1.0)
    end
    Bike.fix()
  end
end
function Bike.diag(tag)    -- write where everything is to ViceHook.log (for tuning the rack mount)
  local rv = Bike.rv()
  local function fmt(e) local c = e and alive(e) and coordsOf(e) return c and ("(%.2f, %.2f, %.2f)"):format(c.x, c.y, c.z) or "missing" end
  local minY, minZ = 0, 0
  if rv then minY, minZ = Bike.edge(rv) end
  local dims = rv and modelDims(rv)
  local lx, ly, lz = "?", "?", "?"
  local bc, rc = Bike.ent and alive(Bike.ent) and coordsOf(Bike.ent), rv and coordsOf(rv)
  if bc and rc then
    local h = NV("ENTITY::GET_ENTITY_HEADING", rv) or 0
    local dx, dy = bc.x - rc.x, bc.y - rc.y
    lx, ly, lz = ("%.2f"):format(dx * math.cos(h) + dy * math.sin(h)), ("%.2f"):format(-dx * math.sin(h) + dy * math.cos(h)), ("%.2f"):format(bc.z - rc.z)
  end
  log(("bike %s: rv %s  bike %s (in the RV's frame: x %s, y %s, z %s)  rack %s  dims=%s  rear y %.2f  under z %.2f  attached=%s visible=%s"):format(
    tag or "", fmt(rv), fmt(Bike.ent), lx, ly, lz, fmt(Bike.rack), dims and "measured" or "NOT measured (guessing)", minY, minZ,
    tostring(Bike.ent and NV("ENTITY::IS_ENTITY_ATTACHED", Bike.ent)), tostring(Bike.ent and NV("ENTITY::IS_ENTITY_VISIBLE", Bike.ent))))   -- [NAT] natives.h ENTITY::IS_ENTITY_VISIBLE
end
function Bike.tick()       -- keep the bike and its rack on the RV: if the game lets go of either one (driving, a bump, streaming), fasten them again
  if Bike.diagAt and vh.ticks() >= Bike.diagAt then Bike.diagAt = nil Bike.diag("after loading") end
  if not Bike.want then
    if Bike.loaded and not (Bike.ent and alive(Bike.ent)) then Bike.loaded, Bike.ent = false, nil end
    return
  end
  local rv = Bike.rv()
  if not (Bike.ent and alive(Bike.ent)) then Bike.want, Bike.loaded, Bike.ent = false, false, nil return end
  if not rv then return end                                   -- RV not here (stored / far away): leave it
  if myVehicle() == Bike.ent then Bike.want, Bike.loaded = false, false return end   -- you are riding it
  local t = vh.ticks()
  if t - (Bike.lastFix or 0) < 1000 then return end
  local bikeOff = NV("ENTITY::IS_ENTITY_ATTACHED", Bike.ent) ~= true
  if not bikeOff then          -- the game says it is attached: check that it really is where the rack is (in the RV's frame)
    local bp = coordsOf(Bike.ent)
    if bp then
      local lx, ly, lz = Bike.local_(rv, bp)
      local minY = Bike.edge(rv)
      local ex, ey = Bike.d.x, minY - 0.5 + Bike.d.y
      local spd = NV("ENTITY::GET_ENTITY_SPEED", rv) or 0
      if spd > 1 and t - (Bike.lastLog or 0) > 4000 then Bike.lastLog = t log(("bike: driving %.1f m/s, bike in the RV's frame x %.2f y %.2f z %.2f (should be x %.2f y %.2f)"):format(spd, lx, ly, lz, ex, ey)) end
      if math.abs(lx - ex) > 0.8 or math.abs(ly - ey) > 0.8 then bikeOff = true log(("bike: drifted off the RV (x %.2f y %.2f) - fastening it again"):format(lx, ly)) end
    end
  end
  local rackOff = false
  if bikeOff or rackOff then
    Bike.lastFix = t
    local bp, rp = coordsOf(Bike.ent), coordsOf(rv)
    if bikeOff and bp and rp and dist(bp, rp) > 25 then        -- it got left far behind: bring it back to the rack
      local rear = Bike.rearPoint(rv, 0.5)
      if rear then N("ENTITY::SET_ENTITY_COORDS", Bike.ent, {x = rear.x, y = rear.y, z = rear.z + 0.8}, false, false, false, false, -1.0) end
    end
    Bike.fix(true)
    log("bike: it came off the RV - fastened again")
  end
end
function Bike.adjust()     -- F9 > Bike rack: move the bike on the rack with the keys
  if not (Bike.ent and alive(Bike.ent) and Bike.rv()) then say("get your bike on the rack first (stand behind the RV)") return end
  Menu.close()
  Bike.fix()
  S.mode = "bike"
end
function Bike.frame()
  In.block()
  local step, ch = 0.05, false
  if pulse("RIGHT") then Bike.d.x = Bike.d.x + step ch = true end
  if pulse("LEFT") then Bike.d.x = Bike.d.x - step ch = true end
  if pulse("UP") then Bike.d.y = Bike.d.y - step ch = true end        -- away from the RV
  if pulse("DOWN") then Bike.d.y = Bike.d.y + step ch = true end      -- toward the RV
  if pulse("R") then Bike.d.z = Bike.d.z + step ch = true end
  if pulse("F") then Bike.d.z = Bike.d.z - step ch = true end
  if pulse("E") then Bike.d.yaw = Bike.d.yaw + 5 ch = true end
  if pulse("Q") then Bike.d.yaw = Bike.d.yaw - 5 ch = true end
  if ch then Bike.fix() end
  UI.dim() UI.panel(UI.W / 2 - 380, 790, 760, 220, 225)
  UI.text("BIKE RACK", UI.W / 2 - 352, 806, 16, rgba(UI.C.accent, 255), 0, 2)
  UI.shadow("Line the bike up on the back of the RV", UI.W / 2 - 354, 824, 34, rgba(UI.C.text, 255), 0, 2)
  UI.text(("side %.2f    back %.2f    up %.2f    turn %d"):format(Bike.d.x, Bike.d.y, Bike.d.z, Bike.d.yaw), UI.W / 2 - 352, 872, 20, rgba(UI.C.dim, 255), 0, 4)
  UI.controls({{kb = "Arrows", pad = "lstick", d = "Move"}, {kb = "R/F", pad = "rt/lt", d = "Up / down"}, {kb = "Q/E", pad = "lb/rb", d = "Turn"},
    {kb = "Enter", pad = "a", d = "Save"}}, UI.W / 2 - 352, 916, 720, 3, 28)
  if In.pressed("RETURN") or In.pressed("BACK") then Bike.save() S.mode = nil say("bike rack position saved") end
end

-- ---------------------------------------------------------------------------------------------------------------------
-- Basketball: pick up a placed ball, shoot it, put it back.
-- Natives (natives.h, same calls the food-in-hand and the Sit module use): ENTITY::ATTACH_ENTITY_TO_ENTITY / DETACH_ENTITY / IS_ENTITY_ATTACHED,
-- FREEZE_ENTITY_POSITION, SET_ENTITY_COLLISION, SET_ENTITY_DYNAMIC, SET_ENTITY_VELOCITY, CAM::GET_GAMEPLAY_CAM_COORD, MISC::GET_MODEL_DIMENSIONS.
Ball = {held = nil}
local BALL_MODEL = "prop_am_basketball_01a"
local function isHoop(m) return type(m) == "string" and (m:find("prop_am_basketball_hoop", 1, true) or m == "prop_am_basketball_stand_01a") end
function Ball.find(p)        -- the placed ball within reach (it may lie anywhere after a shot)
  local best, bd
  for _, it in ipairs(S.items) do
    if it.model == BALL_MODEL and it.ent and alive(it.ent) and it ~= Ball.held and not (Ball.fly and Ball.fly.it == it) then
      local bp = coordsOf(it.ent)
      local d = bp and dist(p, bp)
      if d and d < 1.6 and (not bd or d < bd) then best, bd = it, d end
    end
  end
  return best
end
function Ball.suppress()     -- while you hold the ball the triggers must not draw or fire your gun
  local pl = NV("PLAYER::GET_PLAYER_INDEX")                                 -- [NAT] natives.h
  if pl then pcall(vh.native, "PLAYER::DISABLE_PLAYER_FIRING", pl, true) end -- [NAT] natives.h PLAYER::DISABLE_PLAYER_FIRING
  for _, c in ipairs({24, 25, 37, 140, 141, 142, 257, 263, 264}) do          -- [NAT] natives.h PAD::DISABLE_CONTROL_ACTION: attack, aim, weapon wheel, melee (GTA V control ids)
    pcall(vh.native, "PAD::DISABLE_CONTROL_ACTION", 0, c, true)
  end
end
function Ball.pickup(it)
  local me = Me()
  if not (me and it and it.ent and alive(it.ent)) then return end
  local e = it.ent
  if NV("ENTITY::IS_ENTITY_ATTACHED", e) == true then N("ENTITY::DETACH_ENTITY", e, true, true) end
  it.loose = true
  Ball.attachHand(me, e)
  pcall(vh.native, "WEAPON::SET_CURRENT_PED_WEAPON", me, joaat("WEAPON_UNARMED"), true, 0, false, false, 0)   -- [NAT] natives.h: hands free for the ball
  Ball.held = it
  say("got the basketball")
end
function Ball.target(p, fx, fy)      -- the hoop in front of you (within 30 m, 50 degrees of where the camera looks): its rim height
  local best, bd
  for _, it in ipairs(S.items) do
    if isHoop(it.model) and it.ent and alive(it.ent) then
      local hp = coordsOf(it.ent)
      if hp then
        local dx, dy = hp.x - p.x, hp.y - p.y
        local d = math.sqrt(dx * dx + dy * dy)
        if d > 1.0 and d < 30.0 and (dx * fx + dy * fy) / d > 0.64 and (not bd or d < bd) then
          local dims = modelDims(it.ent)
          local rimz                                                          -- rim height above the model's origin
          if dims then rimz = dims.max.z - 0.9                                -- the rim hangs about 0.9 m under the top of the backboard
          elseif it.model == "prop_am_basketball_stand_01a" then rimz = 3.05  -- a full stand: regulation 10 ft
          else rimz = 0.45 end                                               -- the wall / roof hoops: the rim sits just above the board's origin
          best, bd = {x = hp.x, y = hp.y, z = hp.z + rimz + (tonumber(CFG.hoop_aim) or 0.0)}, d
        end
      end
    end
  end
  return best
end
function Ball.sfx(name, pos, vol)   -- [API Sound] vh.audio.play_at: a file from the mod's folder, heard from where it happens
  if tonumber(CFG.ball_sound) == 0 or not pos then return end
  pcall(vh.audio.play_at, name, pos, 30, {volume = vol or 1.0})
end
function Ball.window(d)       -- half-width of the green zone: shrinks with distance from the hoop
  return math.max(0.035, 0.10 - 0.0035 * math.max(0, (d or 0) - 4))
end
Ball.SWEET = 0.7                                                            -- the power of a perfect release (the green zone of the meter)
function Ball.attachHand(me, e)      -- the ball in your right hand
  N("ENTITY::FREEZE_ENTITY_POSITION", e, false)
  setCollision(e, false)
  local a = {}
  for v in tostring(CFG.ball_hand or "0,0,0"):gmatch("-?[%d.]+") do a[#a + 1] = tonumber(v) end
  local idx = Zone.handIdx(me)
  if idx and idx > 0 then
    N("ENTITY::ATTACH_ENTITY_TO_ENTITY", e, me, idx, {x = a[1] or 0.0, y = a[2] or 0.0, z = a[3] or 0.0}, {x = 0.0, y = 0.0, z = 0.0}, false, false, false, false, 2)
  else
    N("ENTITY::ATTACH_ENTITY_TO_ENTITY", e, me, 0, {x = 0.22, y = 0.30, z = 0.25}, {x = 0.0, y = 0.0, z = 0.0}, false, false, false, false, 2)
  end
end
-- ---- the shot: a shot meter like NBA 2K. A release in the green zone is a make; slightly early or late can go either way; far off is a miss.
-- The ball flies a scripted arc (so the RV and the world can't get in its way): into the net on a make, onto the front or back rim on a miss.
function Ball.shoot(power, aimed)
  local it = Ball.held
  local me = Me()
  if not (it and me and it.ent and alive(it.ent)) then Ball.held = nil return end
  if power == nil then power = Ball.SWEET + (math.random() - 0.5) * 0.36 end   -- a quick shot: a gamble around the sweet spot
  local e = it.ent
  local p = coordsOf(me) or {x = 0, y = 0, z = 0}
  local bp = coordsOf(e) or p
  local gc = NV("CAM::GET_GAMEPLAY_CAM_COORD")                              -- the way the camera looks = from the camera to you
  local fx, fy = 0.0, 1.0
  if gc then
    local dx, dy = p.x - gc.x, p.y - gc.y
    local l = math.sqrt(dx * dx + dy * dy)
    if l > 0.01 then fx, fy = dx / l, dy / l end
  end
  log(("ball shot: power %.2f, in hand %s, %.2f m from you"):format(power, tostring(NV("ENTITY::IS_ENTITY_ATTACHED", e)), dist(bp, p)))
  N("ENTITY::DETACH_ENTITY", e, true, true)
  if Ball.fromAnim then                                                     -- the shot clip may have moved the ball: launch it from over your head
    bp = {x = p.x + fx * 0.35, y = p.y + fy * 0.35, z = p.z + 0.9}
    N("ENTITY::SET_ENTITY_COORDS", e, bp, false, false, false, false, -1.0)  -- [NAT] natives.h
    Ball.fromAnim = false
  end
  local tgt = Ball.target(bp, fx, fy)
  Ball.held = nil
  if tgt then
    N("ENTITY::FREEZE_ENTITY_POSITION", e, true)
    setCollision(e, false)
    local off = power - Ball.SWEET
    local make, grade
    local dx, dy = tgt.x - bp.x, tgt.y - bp.y
    local d = math.max(math.sqrt(dx * dx + dy * dy), 0.5)
    local win = Ball.window(d)
    local chance = 0.35 * math.max(0.08, math.min(1.0, 1 - (d - 4) / 22))   -- a near miss only drops from close in
    if math.abs(off) <= win then make, grade = true, "Perfect release"
    elseif math.abs(off) <= win + 0.12 then make, grade = math.random() < chance, off < 0 and "Early" or "Late"
    else make, grade = false, off < 0 and "Way too early" or "Way too late" end
    Ball.flash = {t0 = vh.ticks(), pw = power, win = win, text = (math.abs(off) <= win) and "PERFECT RELEASE" or grade:upper(), good = math.abs(off) <= win}
    local ux, uy = dx / d, dy / d
    log(("ball target: rim at %.2f, %.2f, %.2f (you at %.2f, %.2f, %.2f), distance %.1f m, green +-%.3f"):format(tgt.x, tgt.y, tgt.z, bp.x, bp.y, bp.z, d, win))
    local goal = {x = tgt.x, y = tgt.y, z = tgt.z}
    if not make then                                                        -- early = short (front rim), late = long (back rim)
      local sg = off < 0 and -1 or 1
      local miss = 0.45 + math.min(math.abs(off), 0.5) * 1.2
      local side = (math.random() - 0.5) * 0.4
      goal.x = tgt.x + ux * sg * miss - uy * side
      goal.y = tgt.y + uy * sg * miss + ux * side
    end
    Ball.fly = {it = it, e = e, p0 = bp, p1 = goal, rim = tgt, T = math.max(0.7, math.min(1.6, d / 6.5)), t0 = vh.ticks(), make = make, grade = grade, phase = 1}
    return
  end
  setCollision(e, true)                                                     -- no hoop in front of you: a plain physical throw along the camera
  N("ENTITY::FREEZE_ENTITY_POSITION", e, false)
  pcall(vh.native, "ENTITY::SET_ENTITY_DYNAMIC", e, true)                  -- [NAT] natives.h
  local sp = 4.0 + 9.0 * power
  N("ENTITY::SET_ENTITY_VELOCITY", e, {x = fx * sp, y = fy * sp, z = 0.75 * sp})   -- [NAT] natives.h
  Ball.flight = {it = it, t0 = vh.ticks()}
end
function Ball.flashHud()     -- the release feedback: the meter freezes where you let go, with a big PERFECT RELEASE on a green
  local fl = Ball.flash
  if not fl then return end
  local age = (vh.ticks() - fl.t0) / 1000
  if age > 1.6 then Ball.flash = nil return end
  local a = math.min(1, (1.6 - age) / 0.5)
  local W = UI.W
  local x, y, w, h = W / 2 - 220, 950, 440, 16
  local col = fl.good and 0x2EC4B6 or 0xFFB703
  UI.rect(x - 4, y - 4, w + 8, h + 8, UI.rgba(0x0B1016, 205 * a))
  UI.rect(x + (Ball.SWEET - fl.win) * w, y, 2 * fl.win * w, h, UI.rgba(0x2EC4B6, (fl.good and 220 or 120) * a))
  UI.rect(x + fl.pw * w - 2, y - 8, 4, h + 16, UI.rgba(col, 255 * a))
  local sz = 34 + (fl.good and math.max(0, 0.3 - age) * 60 or 0)
  UI.text(fl.text, W / 2, 880, sz, UI.rgba(col, 255 * a), 1)
end
function Ball.flyFrame()     -- every frame: move the ball along its scripted arc
  Ball.flashHud()
  local f = Ball.fly
  if not f then return end
  local e = f.e
  if not (e and alive(e)) then Ball.fly = nil return end
  local now = vh.ticks()
  local t = (now - f.t0) / 1000
  if f.phase == 1 then
    local u = math.min(t / f.T, 1.0)
    local pos = {x = f.p0.x + (f.p1.x - f.p0.x) * u, y = f.p0.y + (f.p1.y - f.p0.y) * u,
                 z = f.p0.z + (f.p1.z - f.p0.z) * u + 0.5 * 9.81 * f.T * f.T * u * (1 - u)}   -- the same arc a thrown ball would fly
    N("ENTITY::SET_ENTITY_COORDS", e, pos, false, false, false, false, -1.0)
    N("ENTITY::SET_ENTITY_ROTATION", e, {x = t * 9.0, y = 0.0, z = 0.0}, 2, true)   -- [NAT] natives.h: backspin
    if u >= 1.0 then
      if f.make then
        f.phase, f.t1 = 2, now
        Ball.sfx("sfx_swish.wav", f.rim, 1.0)
        Ball.score = (Ball.score or 0) + 1
        say(("%s - Swish! %d made"):format(f.grade, Ball.score))
      else
        Ball.fly = nil                                                      -- a miss: off the rim, then real physics
        Ball.sfx("sfx_rim.wav", f.rim, 1.0)
        setCollision(e, true)
        N("ENTITY::FREEZE_ENTITY_POSITION", e, false)
        pcall(vh.native, "ENTITY::SET_ENTITY_DYNAMIC", e, true)
        local ax, ay = f.p1.x - f.rim.x, f.p1.y - f.rim.y
        local l = math.max(math.sqrt(ax * ax + ay * ay), 0.01)
        N("ENTITY::SET_ENTITY_VELOCITY", e, {x = ax / l * 2.2, y = ay / l * 2.2, z = 2.4})
        Ball.flight = {it = f.it, t0 = now}
        say(f.grade .. " - rimmed out")
      end
    end
  else                                                                      -- through the net: it drops, then goes back to its spot
    local s = (now - f.t1) / 1000
    N("ENTITY::SET_ENTITY_COORDS", e, {x = f.p1.x, y = f.p1.y, z = f.p1.z - 0.5 * 9.81 * s * s}, false, false, false, false, -1.0)
    if s > 0.3 then                                                         -- out of the net: real physics, the ball bounces and stays where it ends up
      Ball.fly = nil
      setCollision(e, true)
      N("ENTITY::FREEZE_ENTITY_POSITION", e, false)
      pcall(vh.native, "ENTITY::SET_ENTITY_DYNAMIC", e, true)
      local dx, dy = f.p0.x - f.rim.x, f.p0.y - f.rim.y
      local l = math.max(math.sqrt(dx * dx + dy * dy), 0.01)
      N("ENTITY::SET_ENTITY_VELOCITY", e, {x = dx / l * 0.8, y = dy / l * 0.8, z = -3.0})
      Ball.flight = {it = f.it, t0 = now}
    end
  end
end
-- ---- dribbling: the game's own clips (idle, walk and run with the ball). The ball follows your hand sideways and bounces on the ground in time with it.
Ball.CLIPS = {idle = {"gameplay@sports@basketball@proto@loco@idle_dribble", "idle"},
              walk = {"gameplay@sports@basketball@proto@loco@walk", "move"},
              run = {"gameplay@sports@basketball@proto@loco@run", "move"}}           -- clip names from the game's anim.rpf (menu/cliplist.h)
function Ball.dribbleSet(me, mode)   -- mode nil = stop and take the ball back in the hand
  if Ball.dribMode == mode then return end
  local held = Ball.held
  if mode == nil then
    local old = Ball.dribMode
    Ball.dribMode, Ball.dribbling = nil, false
    if me and old then pcall(vh.anim.stop, me, Ball.CLIPS[old][1], Ball.CLIPS[old][2], 0.2) end   -- [API Animation] vh.anim.stop
    if me and held and held.ent and alive(held.ent) then Ball.attachHand(me, held.ent) end
    return
  end
  if not me then return end
  local c = Ball.CLIPS[mode]
  local ok = pcall(function() return vh.anim.exists(c[1]) and vh.anim.request(c[1]) end)
  if not (ok and vh.anim.loaded(c[1])) then return end
  if pcall(vh.anim.play, me, c[1], c[2], {loop = true, blend_in = 0.2, blend_out = 0.2}) then     -- [API Animation] vh.anim.play
    if not Ball.dribMode and held and held.ent and alive(held.ent) then
      N("ENTITY::DETACH_ENTITY", held.ent, true, true)
      setCollision(held.ent, false)
      N("ENTITY::FREEZE_ENTITY_POSITION", held.ent, true)
    end
    Ball.dribMode, Ball.dribbling, Ball.dLo, Ball.dHi, Ball.dT0 = mode, true, nil, nil, vh.ticks()
  end
end
function Ball.dribbleStop() Ball.dribbleSet(Me(), nil) end
function Ball.dribbleFrame(me)       -- the ball under your hand: the hand's up-and-down is stretched so the ball reaches the ground at the bottom
  local held = Ball.held
  if not (Ball.dribMode and held and held.ent and alive(held.ent)) then return end
  local idx = Zone.handIdx(me)
  local h = idx and idx > 0 and NV("ENTITY::GET_WORLD_POSITION_OF_ENTITY_BONE", me, idx)    -- [NAT] natives.h
  if not h then return end
  Ball.dLo = math.min(Ball.dLo or h.z, h.z) Ball.dHi = math.max(Ball.dHi or h.z, h.z)
  local gz = groundZ(h.x, h.y, h.z + 0.6) or (h.z - 0.95)
  local R = 0.12
  local z = h.z
  if Ball.dHi - Ball.dLo > 0.08 and vh.ticks() - (Ball.dT0 or 0) > 700 then
    local f = (h.z - Ball.dLo) / (Ball.dHi - Ball.dLo)
    z = gz + R + f * (Ball.dHi - gz - R)
  end
  N("ENTITY::SET_ENTITY_COORDS", held.ent, {x = h.x, y = h.y, z = z}, false, false, false, false, -1.0)
  local now = vh.ticks()                                                    -- the thump: when the ball reaches the ground and turns up again
  local pz = Ball.prevZ
  Ball.prevZ = z
  if pz and Ball.prevPrevZ and pz <= gz + R + 0.08 and pz <= Ball.prevPrevZ and z > pz and now - (Ball.lastThump or 0) > 250 then
    Ball.lastThump = now
    Ball.sfx("sfx_bounce.wav", {x = h.x, y = h.y, z = gz}, 0.8)
  end
  Ball.prevPrevZ = pz
end
function Ball.dribbleTick(me, moving, busy, dx, dy, mag)   -- idle: dribble in place; moving: walk or run with the ball; aiming / charging / shooting ends it
  if tonumber(CFG.ball_dribble) ~= 1 or not me then return end
  local now = vh.ticks()
  if busy then Ball.idleSince = now Ball.dribbleSet(me, nil) return end
  if moving then
    Ball.idleSince = now
    if tonumber(CFG.ball_walk_dribble) ~= 1 then Ball.dribbleSet(me, nil) return end
    local mode = mag > 0.6 and "run" or "walk"
    if Ball.dribMode ~= mode then Ball.dribbleSet(me, nil) Ball.dribbleSet(me, mode) end
    if Ball.dribMode == mode then                                           -- the clip plays in place: move the ped ourselves, with its own physics
      local sp = mode == "run" and 3.8 or 1.5
      pcall(vh.native, "ENTITY::SET_ENTITY_VELOCITY", me, {x = dx * sp, y = dy * sp, z = -1.0})
      N("ENTITY::SET_ENTITY_HEADING", me, math.atan(-dx, dy))               -- [NAT] natives.h (radians)
    end
    return
  end
  if Ball.dribMode == "walk" or Ball.dribMode == "run" then Ball.dribbleSet(me, nil) Ball.idleSince = now end
  Ball.idleSince = Ball.idleSince or now
  if not Ball.dribMode and now - Ball.idleSince >= 1500 then Ball.dribbleSet(me, "idle") end
end
Ball.SHOT_DICT = "gameplay@sports@basketball@proto@loco@shots@from_idle@jump_shot@ball_up"   -- clip names from the game's anim.rpf (menu/cliplist.h)
function Ball.release(power, aimed)   -- the game's own jump-shot clip; the ball leaves at the top of it
  if Ball.releasing then return end
  local me = Me()
  Ball.dribMode, Ball.dribbling = nil, false                                -- the jump-shot clip takes over from any dribble
  local anim = tonumber(CFG.ball_anim) == 1 and me
  if anim then
    local ok = pcall(function() return vh.anim.exists(Ball.SHOT_DICT) and vh.anim.request(Ball.SHOT_DICT) end)   -- [API Animation] vh.anim.exists / request
    anim = ok and vh.anim.loaded(Ball.SHOT_DICT)
  end
  if anim then
    local ok = pcall(vh.anim.play, me, Ball.SHOT_DICT, "shot_fwd_0", {blend_in = 0.1, blend_out = 0.2})   -- [API Animation] vh.anim.play
    if ok then
      Ball.releasing = true
      vh.after(380, function() Ball.releasing = false Ball.fromAnim = true safe("ball shot", function() Ball.shoot(power, aimed) end) end)
      return
    end
  end
  Ball.shoot(power, aimed)
end
function Ball.frame()        -- while you hold the ball: LT / right click aims, RT / left click charges the power meter, release shoots
  local it = Ball.held
  if not it or S.mode or S.busy then Ball.power = nil Ball.dribbleStop() return end
  pcall(vh.block_input, "mouse")                                            -- [API Input] vh.block_input: clicks must not punch / aim in the game
  Ball.suppress()
  if Ball.releasing then return end
  local okp, pad = pcall(vh.pad)
  local okm, m = pcall(vh.mouse)
  pad = okp and pad or nil m = okm and m or nil
  local aim = (pad and (pad.lt or 0) > 0.5) or (m and m.right) or false
  local fire = (pad and (pad.rt or 0) > 0.3) or (m and m.left) or false
  -- movement input, relative to the camera
  local ix = (pad and pad.lx or 0) + ((vh.key_down("D") and 1 or 0) - (vh.key_down("A") and 1 or 0))
  local iy = (pad and pad.ly or 0) + ((vh.key_down("W") and 1 or 0) - (vh.key_down("S") and 1 or 0))
  local mag = math.min(1.0, math.sqrt(ix * ix + iy * iy))
  local moving = mag > 0.2
  local me = Me()
  local pme = me and coordsOf(me)
  local gc = NV("CAM::GET_GAMEPLAY_CAM_COORD")
  local fx, fy = 0.0, 1.0
  if pme and gc then
    local dx, dy = pme.x - gc.x, pme.y - gc.y local l = math.sqrt(dx * dx + dy * dy)
    if l > 0.01 then fx, fy = dx / l, dy / l end
  end
  local wx, wy = 0.0, 0.0
  if moving then local nx, ny = ix / math.max(mag, 0.001), iy / math.max(mag, 0.001) wx, wy = fx * ny + fy * nx, fy * ny - fx * nx end
  Ball.dribbleTick(me, moving, aim or fire, wx, wy, mag)
  Ball.dribbleFrame(me)
  local tgt
  if pme then tgt = Ball.target(pme, fx, fy) end
  Ball.win = tgt and Ball.window(dist2d(pme, tgt)) or 0.10
  if not aim then tgt = nil end
  local now = vh.ticks()
  Ball.lastT = Ball.lastT or now
  local dt = math.min((now - Ball.lastT) / 1000, 0.1) Ball.lastT = now
  if fire then Ball.power = math.min(1.0, (Ball.power or 0) + dt / 1.8)
  elseif Ball.power then local pw = Ball.power Ball.power = nil Ball.release(pw, aim) return end
  -- HUD
  local W = UI.W
  local pw = Ball.power or 0
  if aim then
    UI.disc(W / 2, 540, 5, UI.rgba(tgt and 0x2EC4B6 or 0xFFFFFF, 230))
    UI.text(tgt and "LOCKED ON HOOP" or "AIMING", W / 2, 560, 22, UI.rgba(tgt and 0x2EC4B6 or 0xF4F7FA, 230), 1)
  end
  local x, y, w, h = W / 2 - 220, 950, 440, 16
  UI.rect(x - 4, y - 4, w + 8, h + 8, UI.rgba(0x0B1016, 205))
  UI.rect(x + (Ball.SWEET - Ball.win) * w, y, 2 * Ball.win * w, h, UI.rgba(0x2EC4B6, 120))
  if pw > 0 then UI.rect(x, y, w * pw, h, UI.rgba(math.abs(pw - Ball.SWEET) <= Ball.win and 0x2EC4B6 or 0xFFB703, 240)) end
  UI.frameRect(x - 4, y - 4, w + 8, h + 8, UI.rgba(0xFFFFFF, 40))
  UI.text("LT / right click: aim     RT / left click: hold, release in the green to score", W / 2, y + 28, 20, UI.rgba(0xF4F7FA, 200), 1)
end
function Ball.putBack()      -- the ball returns to the spot you placed it at
  Ball.flight, Ball.fly = nil, nil Ball.dribbleStop()
  for _, it in ipairs(S.items) do
    if it.model == BALL_MODEL and it.ent and alive(it.ent) then
      if Ball.held == it then Ball.held = nil end
      if NV("ENTITY::IS_ENTITY_ATTACHED", it.ent) == true then N("ENTITY::DETACH_ENTITY", it.ent, true, true) end
      it.loose = nil
      N("ENTITY::SET_ENTITY_VELOCITY", it.ent, {x = 0.0, y = 0.0, z = 0.0})
      placeEntity(it.ent, it, it.yaw, it.pitch or 0, it.roll or 0)
      solidify(it.ent, false) attachToRV(it.ent, it, it.yaw, it.pitch, it.roll, false)
    end
  end
  say("basketball put back")
end
function Ball.watch()        -- after a shot: did it drop through the rim? does it go back to its spot?   (20x a second)
  local f = Ball.flight
  if not f then return end
  local e = f.it.ent
  if not (e and alive(e)) or Ball.held == f.it then Ball.flight = nil return end
  local p = coordsOf(e)
  if p and f.rim and not f.scored and f.prevz and f.prevz > f.rim.z and p.z <= f.rim.z then
    local k = (f.prevz - f.rim.z) / math.max(f.prevz - p.z, 0.0001)         -- where the ball was when it crossed the rim's height
    local cx, cy = f.prevx + (p.x - f.prevx) * k, f.prevy + (p.y - f.prevy) * k
    if math.sqrt((cx - f.rim.x) ^ 2 + (cy - f.rim.y) ^ 2) < 0.45 then
      f.scored = true Ball.score = (Ball.score or 0) + 1
      say(("Swish! %d made"):format(Ball.score))
      f.returnAt = vh.ticks() + 1500                                          -- it drops into the net: the ball goes back to its spot
    end
  end
  if p then f.prevx, f.prevy, f.prevz = p.x, p.y, p.z end
  if f.returnAt and vh.ticks() > f.returnAt then Ball.flight = nil Ball.putBack() return end
  local back = tonumber(CFG.ball_return_s) or 0
  if back > 0 and vh.ticks() - f.t0 > back * 1000 then Ball.flight = nil Ball.putBack() end
end
function Ball.any() for _, it in ipairs(S.items) do if it.model == BALL_MODEL and it.ent and alive(it.ent) then return true end end end

vh.every(50, function() safe("ball", Ball.watch) end)

local function zoneTick()   -- 5x a second: which prompt (if any) should be showing?  [API Timers] vh.every
  if Ball.held then
    if myVehicle() or not (Ball.held.ent and alive(Ball.held.ent)) then Ball.putBack() Ball.held = nil
    elseif not S.mode then Prompt.clear() return end
  end
  if S.busy or S.mode or Fade.a > 0 then Prompt.clear() return end
  local me = Me() local p = me and coordsOf(me)
  if not p then return end
  if vehMode() and not myVehicle() then          -- ride-along: "inside" simply means standing inside the RV's footprint
    local rv = S.claim.ent
    local rp, rh = coordsOf(rv), NV("ENTITY::GET_ENTITY_HEADING", rv)
    if rp and rh then
      local dx, dy = p.x - rp.x, p.y - rp.y
      local lx, ly = dx * math.cos(rh) + dy * math.sin(rh), -dx * math.sin(rh) + dy * math.cos(rh)
      local lz = p.z - rp.z
      local inBox = math.abs(lx) < 1.3 and math.abs(ly) < 4.6 and lz > -1 and lz < 5.5      -- up to the roof (your root is ~1 m above your feet)
      if inBox and not S.inside then S.inside = true saveState() Furn.spawnAll()
      elseif S.inside and not inBox and (math.abs(lx) > 2.6 or math.abs(ly) > 6.0 or lz > 7) then S.inside = false saveState() end
    end
  end
  if vehMode() then
    local solid = Ride.solidWanted()
    if not solid then Ride.setSolid(false) end                                  -- collision off BEFORE the RV is released
    Ride.hold(S.inside or S.mode == "place" or solid)
    if solid and Ride.held then Ride.setSolid(true) end                         -- only once the RV is frozen
  else
    Ride.solidOn = false
  end
  if S.inside and S.anchor then
    if vehMode() and p.z < anchorPos().z - 4 and vh.ticks() - (S.lastRescue or 0) > 3000 then   -- fell through the RV floor
      S.lastRescue = vh.ticks()
      say("no floor under you inside the RV - taking you back out")
      Interior.exit(true)
      return
    end
    if not vehMode() and near(p, anchorPos(), CFG.exit_radius) and not myVehicle() then Prompt.set("Exit RV", Interior.exit) return end
    local bl = not S.mode and not myVehicle() and Ball.find(p)
    if bl then Prompt.set("Pick up the basketball", function() Ball.pickup(bl) end) return end
    local best, bd
    for _, z in ipairs(Zone.list()) do
      local d = dist2d(p, z.pos)
      if near(p, z.pos, CFG.zone_radius) and math.abs(p.z - z.pos.z) < 2.2 and (not bd or d < bd) then best, bd = z, d end   -- same level only: the roof is not "at the fridge"
    end
    if not S.mode then      -- a chair you are standing at wins over a zone that is farther away than the chair
      local sitFirst = Sit.find(p)
      if sitFirst and (not best or dist2d(p, wpos(sitFirst)) <= bd) then Prompt.set("Sit", function() Sit.start(sitFirst) end) return end
    end
    if best then
      local t = best.type
      local act = t == "sleep" and function() Menu.open("sleep") end or t == "eat" and function() Menu.open("food") end or function() Menu.open("wardrobe") end
      local txt = ZONE_TEXT[t] .. ((best.item or best.spot) and "" or " (default spot)")
      Prompt.set(txt, act)
      return
    end
    local sitIt = not S.mode and Sit.find(p)
    if sitIt then Prompt.set("Sit", function() Sit.start(sitIt) end) return end
  elseif S.claim and S.claim.ent and S.anchor and not myVehicle() and alive(S.claim.ent) then
    local door = doorGeometry(S.claim.ent)
    local speed = NV("ENTITY::GET_ENTITY_SPEED", S.claim.ent) or 0                  -- [NAT] corroborated
    if door and speed < 1.0 and not vehMode() and near(p, door, CFG.door_reach) then Prompt.set("Enter your RV", Interior.enter) return end
  end
  if not S.mode and not myVehicle() then
    local bl = Ball.find(p)
    if bl then Prompt.set("Pick up the basketball", function() Ball.pickup(bl) end) return end
  end
  if not S.mode and not myVehicle() then      -- a placed chair / sofa: works anywhere, roof included
    local sitIt = Sit.find(p)
    if sitIt then Prompt.set("Sit", function() Sit.start(sitIt) end) return end
  end
  if not S.anchor and not S.mode and not myVehicle() and S.claim and S.claim.ent and alive(S.claim.ent) then
    local lx, ly, lz = Bike.local_(S.claim.ent, p)         -- standing inside the claimed RV, which has no interior set up yet (new RV, or after a sale)
    if math.abs(lx) < 1.1 and ly > (Bike.edge(S.claim.ent) or -7.4) + 0.6 and ly < 3.0 and lz > -1.0 and lz < 2.2 then   -- from just inside the back wall (the RV's origin is nearer its front)
      Prompt.set("Set up this RV's interior here (stand on the floor)", onAnchorKey) return
    end
  end
  if not myVehicle() and not S.mode then
    local btxt, bact = Bike.prompt(p)
    if btxt then Prompt.set(btxt, bact) return end
  end
  if not S.inside and not myVehicle() and not S.mode and rvOut() then       -- beside the RV (not at the door or the bike rack): the RV menu
    local rv = S.claim.ent
    local spd = NV("ENTITY::GET_ENTITY_SPEED", rv) or 0
    local lx, ly, lz = Bike.local_(rv, p)
    local def = S.claim.key and Defaults.get(S.claim.key)
    local sp = def and def.menu
    local R = tonumber(CFG.menu_radius) or 1.2
    if sp and spd < 1.0 and math.abs(lz) < 2.5 and (lx - sp.x) ^ 2 + (ly - sp.y) ^ 2 < R * R then
      Prompt.set("RV menu", function() onHomeKey() end) return
    end
    if not sp then     -- no spot saved for this model yet: the whole middle stretch of the side
      local rear = Bike.edge(rv)
      if spd < 1.0 and math.abs(lx) < 3.4 and ly > rear + 0.8 and ly < -rear - 0.8 and math.abs(lz) < 2.5 then Prompt.set("RV menu", function() onHomeKey() end) return end
    end
  end
  if not S.inside and not myVehicle() and Dealer.here(p) then Prompt.set("Lakeland RV Sales: browse RVs", function() Menu.open("dealer") end) return end
  Prompt.clear()
end

vh.every(200, function()
  safe("tick", function() Dealer.blip() if (S.claim and S.claim.garaged or false) ~= (Claim.markerGaraged or false) then Claim.refreshMarker() end Claim.tick() Bike.tick() Money.tick() zoneTick() end)
end)

vh.on_frame(function()                                                      -- [API vh.on_frame]
  safe("frame", function()
    In.frame()
    Msg.draw()
    Fade.step()
    Ride.follow()                                                             -- ride-along: keep the furniture on the RV
    Ball.flyFrame()
    Ball.frame()
    Bike.rackFollow()
    if Showroom.on then Showroom.frame() end
    if S.busy then In.block() end
    if S.mode == "place" and Cur then Place.frame()
    elseif S.mode == "menu" then Menu.frame()
    elseif S.mode == "sit" then Sit.frame()
    elseif S.mode == "bike" then Bike.frame()
    elseif S.mode == "food" then Zone.foodFrame()
    elseif S.mode == "text" then Text.frame()
    else Prompt.frame()end
  end)
end)

-- A death or respawn while inside puts the player somewhere else: forget the interior, drop the props.  [API Events]
vh.on("player_died", function() if S.inside then S.inside = false Furn.despawnAll() saveState() end if S.mode then Menu.close() Place.camStop() Cur = nil S.mode = nil end end)
vh.on("player_spawned", function() Prompt.clear() end)

-- Put everything back when the mod is reloaded/turned off.  [API vh.on_unload]
vh.on_unload(function()
  pcall(function()
    Place.camStop()
    Ball.held = nil
    if Cur and Cur.ent and Cur.item == nil then Pool.release(Cur.ent, Cur.entry.key) end
    Furn.despawnAll()
    Fade.snap() freezeMe(false)
    local me = Me() if me then N("PED::_SET_STAMINA_DEPLETION_MULTIPLIER", me, 1.0) end
    Prompt.clear()
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------------
-- 15. Start-up
-- Text box: type a name on the keyboard (the mod's own: it does not need ViceMenu's vh.ask_text)
function Text.ask(title, start, cb)
  Text.title, Text.buf, Text.cb = title, tostring(start or ""), cb
  S.mode = "text"
end
function Text.frame()
  In.block()
  local shift = In.down("0x10")
  for c = 65, 90 do
    local k = string.char(c)
    if pulse(k) then Text.buf = Text.buf .. (shift and k or k:lower()) end
  end
  for d = 0, 9 do if pulse(tostring(d)) and not shift then Text.buf = Text.buf .. d end end
  if pulse("SPACE") then Text.buf = Text.buf .. " " end
  if pulse("0xBD") then Text.buf = Text.buf .. (shift and "_" or "-") end                  -- the minus key (underscore with Shift)
  if pulse("BACK") then Text.buf = Text.buf:sub(1, -2) end
  if #Text.buf > 40 then Text.buf = Text.buf:sub(1, 40) end
  UI.dim()
  UI.rect(0, 0, UI.W, 1080, 0x00000090)
  local tx, ty, tw0 = UI.W / 2 - 360, 400, 720
  UI.panel(tx, ty, tw0, 260, 240)
  UI.text("NAME IT", tx + 32, ty + 20, 16, rgba(UI.C.accent, 255), 0, 2)
  UI.shadow(Text.title or "Type a name", tx + 30, ty + 40, 36, rgba(UI.C.text, 255), 0, 2)
  UI.rect(tx + 32, ty + 104, tw0 - 64, 62, 0x000000A0)
  UI.frameRect(tx + 32, ty + 104, tw0 - 64, 62, rgba(UI.C.accent, 180))
  UI.text(Text.buf .. ((vh.ticks() // 400) % 2 == 0 and "|" or " "), tx + 50, ty + 116, 36, rgba(UI.C.text, 255))
  UI.hints({{kb = "Enter", pad = "a", d = "Save"}, {kb = "Bksp", d = "Delete letter"}, {kb = "Esc", pad = "b", d = "Cancel"}}, tx + 32, ty + 196, 32, 0)
  local done = pulse("RETURN") and "ok" or In.pressed("ESCAPE") and "cancel" or nil
  if done then
    local cb, text = Text.cb, Text.buf
    Text.cb = nil
    S.mode = (#Menu.stack > 0) and "menu" or nil
    if done == "ok" and cb then cb(text) end
  end
end
-- ---------------------------------------------------------------------------------------------------------------------
loadConfig()
loadCatalog()
loadState()
loadLayout()
do                                                            -- bikes saved before there was one mount per model: they belong to the RV you own
  local bikes = vh.store.get("bikes")
  if type(bikes) ~= "table" and S.claim and S.claim.key then Bike.save() end
  if S.claim and S.claim.key then Bike.useModel(S.claim.key) end
end
if not S.layoutModel and S.claim and (S.anchor or #S.items > 0) then Profiles.mark(S.claim.key) end   -- an interior from before this version belongs to the RV you own
Claim.refreshMarker()

-- Game restarted/reloaded while the player was inside: resume if they are still at the anchor, else forget it.
if vh.store.get("inside") and S.anchor then
  vh.after(1500, function() safe("resume", function()
    local me = Me() local p = me and coordsOf(me)
    if p and dist(p, anchorPos()) < 60 then S.inside = true Furn.spawnAll() else S.inside = false saveState() end
  end) end)
end

log("ready")
