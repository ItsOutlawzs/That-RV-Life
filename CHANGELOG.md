# Changelog

## 0.9.0
First public release.
- Lakeland RV Sales with the Willard Trotter and the Willard '83 Moocher, a 3D showroom, a garage and 75% sell-back.
- Paint in a 3D view (body and trim, 11 colours each, 5-step tint), remembered per model.
- Per-model interiors, a side-door prompt and an RV menu spot.
- Live furniture placement with a free camera, mouse and right-stick view, fine step sizes and 400+ items.
- Sleep (dawn, morning, noon, night), fridge food with props, a 9-slot wardrobe, sitting and a bike rack.
- Keyboard and controller support throughout.
- Basketball hoops and a ball you can pick up and shoot.
- RVSafehouseMoney.asi plugin for the wallet and outfits.

### Basketball update
- Shot meter works like NBA 2K: a green-zone release always scores; early or late can still go in; far off rims out.
- The ball flies a fixed arc to the hoop, so it no longer passes through the RV.
- The dribble bounces off the ground in time with the animation, and works while walking and running (`ball_walk_dribble`).
- The ball now stays in play after a shot (pick it up and shoot again); the Shoot prompt is gone while you hold the ball.
- PERFECT RELEASE feedback on a green release; the green zone shrinks with distance and near misses are rarer from far away.
- Sounds for the dribble, the rim and the swish (`ball_sound`); the shot now aims at the actual rim height.
- A ball left lying for 45 seconds returns to its placed spot (`ball_return_s`).
