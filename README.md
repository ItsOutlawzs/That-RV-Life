![That RV Life](docs/banner.png)

# That RV Life

**Turn an RV into your mobile safehouse in offline single-player GTA VI.**

Buy an RV from Lakeland RV Sales, paint it, furnish the inside with real in-game furniture, sleep in it, eat in it, change outfits in it and take it wherever you go. Everything is paid for with your own in-game cash, and everything works with a keyboard or a controller.

`v0.9.0` &nbsp;|&nbsp; GTA VI story mode, build 1.0.2.1 &nbsp;|&nbsp; offline only &nbsp;|&nbsp; needs [ViceHook](https://github.com/0x000NULL/vicehook) with ViceLua

## Screenshots

| | |
|---|---|
| ![Lakeland RV Sales showroom](docs/screenshots/01-showroom.jpg)<br>Lakeland RV Sales: buy, store or sell your RV | ![Furniture shop](docs/screenshots/02-furniture-shop.jpg)<br>Furniture shop with 400+ items in 13 categories |
| ![Live decorator](docs/screenshots/03-decorator.jpg)<br>Live decorator: move, turn and tilt every piece | ![Fridge](docs/screenshots/04-fridge.jpg)<br>Eat from the fridge |
| ![Sleep](docs/screenshots/05-sleep.jpg)<br>Sleep until dawn, morning, noon or night | ![Basketball](docs/screenshots/06-basketball.jpg)<br>Basketball: shot meter and a perfect release |
| ![Bike rack](docs/screenshots/07-bike-rack.jpg)<br>Put your bike on the rack | ![On the road](docs/screenshots/08-on-the-road.jpg)<br>Your RV goes where you go |

---

## Features

### Lakeland RV Sales
- A dealership with its own map marker. Walk up to the front door and a prompt opens the showroom.
- Two RVs at launch: the **Willard Trotter** and the **Willard '83 Moocher**. Add more in `rv_dealer.txt`.
- Pay with the cash on your HUD. Selling an RV pays back **75%** of its price.
- The showroom is a full 3D view with letterbox bars and a proper menu, so you look at the RV while you pick it.
- A **garage**: store your RV and take it out again later. The map marker disappears while the RV is stored and the **RV menu** only works while it is out. You can keep one RV per model.

### Paint your RV
- Customize in a 3D view: **Paint 1** (body) and **Paint 2** (trim), 11 colours each, plus a 5-step tint.
- The mod remembers your look per RV model, and a stored RV comes back with it.

### Your interior
- Each RV model has its own interior. Use the prompt at the side door to go in and out.
- A fade and a proper entry point so going in feels clean, and furniture is placed relative to the RV.
- Furniture and paint are saved per model and come back with the RV.
- **RV menu**: stand at the menu spot on the side of the RV and a prompt opens it. Enter or leave, customize, move the bike on the rack, or fix an RV that is flipped over.

### Furniture shop and live decorator (400+ items)
- Furniture from the game's own props: beds, TVs and electronics, kitchen and fridges, storage, seating, tables and desks, PC and desk gear, game room gear, lighting, decor, wall decor, outdoor and camping gear, and window coverings.
- **Live placement** with a gizmo: move, height, turn, tilt, roll, snap to 90, drop to the floor, level out. Step sizes from 1 cm to 1 m.
- A detached **free camera** while you place, so the character's view never gets in the way. Mouse or right stick turns it, A/D and Z/C work too. The arrow keys follow what you see on screen.
- Everything you place is **saved** and comes back every time.
- Selling furniture pays back 75%.
- Edit `rv_catalog.txt` to add your own items (`category|label|model|price|z_offset|zone`).

### Living in it
- **Sleep:** use a bed and pick **dawn, morning, noon or night**. It sets the time of day and refills health and stamina.
- **Eat:** use a fridge or kitchen for water, soda, coffee, energy drinks, snacks and full meals. The food shows in your hand with an animation and gives health or a stamina boost.
- **Wardrobe:** save up to **9 outfits** from what you are wearing, name them and wear them later. The wardrobe uses the compiled plugin.
- **Sit** on chairs, sofas, stools and benches. Nudge the seat and it remembers where you sit for that model.
- **Basketball:** place a hoop and a ball from the Outdoor furniture. Walk up to the ball and use the prompt to pick it up. Stand still and you dribble, and with `ball_walk_dribble` on (the default, still experimental) you also dribble while walking and running; the ball bounces off the ground in time with the game's clips. Hold LT / right click to aim: the camera locks on the hoop in front of you. Hold RT / left click to fill the shot meter and release in the green zone: **a green release always scores** and shows PERFECT RELEASE, like NBA 2K. The green zone shrinks the further you are from the hoop, and near misses only drop from close in. The ball flies a fixed arc, drops through the net or bounces off the rim, then stays where it lands so you can pick it up and shoot again. Leave it for 45 seconds and it goes back to where you placed it. "Put the basketball back" in the RV menu returns it to its spot.
- **Bike rack:** a bike can ride on the back of the RV, and you can adjust it.

### Controller support
- Every menu, prompt, the decorator and the showroom work with a controller. The prompts show Xbox or PlayStation button icons and a d-pad icon.
- Keyboard and controller can be mixed. The on-screen hints switch to whichever you used last.

### Polish
- A clean, game-style menu with a header, glide highlight, scrollbar, a cash display and footer hints.
- Prompts show the right key or button, and the map marker shows the dealership name.
- No pop-up when the mod loads. Developer tools are hidden unless you turn them on.

---

## Requirements

- GTA VI story mode, build 1.0.2.1, **offline**
- [ViceHook](https://github.com/0x000NULL/vicehook) 0.16.0 or newer with **ViceLua** (tested on 0.18.0). ViceMenu is optional: it only adds a settings page.
- Windows 64-bit

## Install

1. Download the zip from the [latest release](../../releases/latest).
2. Copy its **`mods`** folder over the **`mods`** folder of your game (the one that holds `ViceHook.dll` and `ViceLua.asi`).
   This puts `RVSafehouseMoney.asi` beside them and the mod in `mods\scripts\rv-safehouse\`.
3. Start the game. The first time, restart it once so the plugin loads.

**Updating:** your saves (`store.json`, `rv_layout.json`) are not in the zip, so copying over an old install keeps them. The folder and plugin keep the internal name `rv-safehouse` / `RVSafehouseMoney` on purpose so earlier saves still load.

## About the plugin

`RVSafehouseMoney.asi` lets the mod pay with your game cash and read what you are wearing. It touches **only the wallet** (the cash on your HUD) and your clothes. It never touches the bank or the stash and does nothing until the mod asks. Its source is in [`plugin/`](plugin/). Without it the mod falls back to its own budget and the wardrobe is unavailable.

## How to play

1. Go to **Lakeland RV Sales** (marked on the map) and use the prompt at the front door.
2. Buy an RV. It appears outside the shop. Paint it from the customize option.
3. It is yours the moment you buy it, with nothing to claim.
4. Stand at the **RV menu** spot beside your RV (the prompt appears there) and pick **Open Furniture & Decorator** to buy and place furniture. Use the prompt at the side door to go inside.
5. Use your bed, fridge and wardrobe.
6. Park it in the garage at Lakeland RV Sales when you are done.

## Controls

| | Keyboard | Controller |
|---|---|---|
| RV menu (furniture, paint, bike rack, fix RV) | prompt at the spot beside the RV | the same prompt |
| Menus | arrows, Enter, Backspace | d-pad, A, B |
| Prompts | E | d-pad right (`pad_interact`) |
| Place: move | arrows | left stick |
| Place: height, turn | W/S, Q/E | triggers (height), bumpers (turn) |
| Place: tilt, roll | R/T, G/H | hold Back + right stick |
| Place: view | mouse, A/D, Z/C | right stick (turn, zoom) |
| Place: step size, snap, floor, level | Tab, B, F, X | on-screen hints |
| Place: confirm, cancel | Enter, Backspace | A, B |

There are no hotkeys: everything starts from a prompt. The prompt key can be changed in ViceMenu > Lua mods > That RV Life, or, without ViceMenu, with `key_interact` in `rv_config.txt`.

## Settings (`mods/scripts/rv-safehouse/rv_config.txt`)

One `key = value` per line. Edit, save, restart the game.

| Key | What it does |
|---|---|
| `door_side`, `door_y` | where the side door is on the RV |
| `pad_interact` | controller button for prompts (default d-pad right) |
| `menu_radius` | size of the RV menu spot, in metres |
| `place_look` | how fast the placing camera turns |
| `ball_hand` | where the basketball sits in your hand: right, forward, up (metres) |
| `ball_sound` | 1 plays the dribble, rim and swish sounds, 0 is silent |
| `ball_dribble` | 1 dribbles when you stand still with the ball, 0 turns it off |
| `ball_walk_dribble` | 1 also dribbles while you walk and run, 0 only when standing still |
| `ball_anim` | 1 plays the game's basketball jump-shot clip when you shoot, 0 turns it off |
| `ball_return_s` | seconds a ball can lie after a shot before it goes back to its spot, as if you were done playing (default 45, 0 = it stays) |
| `hoop_aim` | fine-tune the height the shot aims at: positive aims higher, negative lower (metres) |
| `dealer_radius` | how close you stand to Lakeland RV Sales for its prompt |
| `rv_sell_percent` | percent paid back on sales (default 75) |

## Known limits

- Saved outfits last until you close the game. The game gives mods no way to put saved clothes back on.
- Sleeping and eating do not clear the in-game "Tired & Hungry" status. Sleep refills health and stamina and sets the clock.
- A stored RV comes back as a fresh vehicle with your saved paint and furniture. Vehicle damage, trunk contents and the exact parked spot are not kept.
- One RV per model.
- Some props have no collision on purpose (wall decor, window coverings).

## Adding your own RVs and furniture

Add an RV in `rv_dealer.txt` (`name|model|price`) and furniture in `rv_catalog.txt` (`category|label|model|price|z_offset|zone`), then restart the game. The mod uses only documented ViceHook calls, and the source comments name the header or doc each native comes from.

## Troubleshooting

- **Nothing happens:** check `ViceHook.log` in the mods folder, and that ViceHook and ViceLua are there.
- **"plugin isn't running":** `RVSafehouseMoney.asi` must sit in the same folder as `ViceHook.dll`. Restart the game.
- Do not run another script extender's loader (such as VISE) in the same game folder unless you know it works with ViceHook.
- Found a bug? Open an issue and attach `ViceHook.log`.

## Credits

Created by [Outlawzs](https://github.com/ItsOutlawzs). Contributor: Claude (Anthropic), who helped write and test the mod. Requires ViceHook by its author.

## License

[MIT](LICENSE). Offline single-player use only. Not affiliated with Rockstar Games. Requires ViceHook by its author.
