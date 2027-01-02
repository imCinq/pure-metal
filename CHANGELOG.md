# Changelog

## 1.5.0.1

**Shaders**
- Shadows of solid blocks now have sharp edges at any distance, instead of turning blurry partway along.

**Fixes**
- Fixed block shadows flickering as you move ([#46](https://github.com/imCinq/pure-metal/issues/46)).
- Fixed shadows of thin blocks and pillars fading when you look along the ground.
- Slightly improved flickering of tree shadows as you move.
- Fixed Xaero's World Map showing a black screen ([#47](https://github.com/imCinq/pure-metal/issues/47)).
- Fixed blue lines on boats in water with Water Effects on ([#49](https://github.com/imCinq/pure-metal/issues/49)).

**Miscellaneous**
- Removed copied Sodium shader code from the mod.

## 1.5.0

<img src="docs/gallery/11-water-ripples-1.5.0.webp" width="400" alt="Pure Metal 1.5.0 Shaders: water ripples from a boat, a swimmer, a dive, animals, and from underwater">

> Happy New Year's everybody! Hope you all have an amazing 2027 :) 

**Shaders**
- Added water ripples from players, boats and mobs, including splash rings when they fall in (High and Ultra). Ultra has higher quality waves.
- Added a soft, slightly moving shoreline where water meets land.
- Water gets darker and bluer the deeper you look while underwater.
- Shadows on nearby snow have clean edges that stay in place as you move.
- Snow on leaves no longer flickers in the wind.
- Reduced flicker of small sunlit and shaded spots near you with MetalFX Temporal.
- Nearby terrain is less foggy with Distant Horizons and now matches the terrain behind it (with Glow and Light Shafts on).

**Performance**
- Pure Metal is now much faster in heavy terrain. Compared to 1.4.2 at a mountain view with 32 chunks and Shaders off:
  - About 55% more FPS on average with Sodium.
  - About 45% more FPS on average without Sodium.
- Added Hidden Terrain Culling. Terrain hidden behind hills and mountains is no longer drawn.
  - About 11% more FPS when standing still with Sodium and Shaders off.
  - About 7% more FPS when standing still with Sodium and Medium Shaders.
  - About 6% more FPS when standing still without Sodium and with Medium Shaders.
  - Works with and without Sodium.
- Reduced input delay with VSync off and high FPS, by waiting for the newest frame before sending it to the screen.
  - About 13 ms less on 60 Hz displays.
- Improved FPS by about 2% to 6% when looking at the horizon during the day with Shaders off.
- Reduced memory use by about 170 MB at 12 chunks with Metal 3 (without Sodium).
- Reduced CPU work when drawing terrain (without Sodium).

**Terrain LOD**
- Updated Terrain LOD, which improves FPS by about 20% at 32 chunks.
- Far blocks, caves, kelp and snow take less work to draw and look almost the same.
- LOD Distance is now called Full Detail Distance.
  - It now shows the distance in chunks.
  - The default is now 60% of your Render Distance instead of 80%.
  - If you already use Pure Metal, set it to 60% yourself.
- Improved compatibility with future Sodium versions.

**Settings**
- Added Allow Tearing, which replaces High Refresh Boost. Off by default.
  - Shows more of the frames your Mac renders.
  - Lowers input delay by about 20 ms at 60 Hz.
  - Works on every display with VSync off, instead of just 200 Hz and above.
  - The picture can tear when you turn quickly.
- Improved Auto Render Scale.
  - Lowers Render Scale faster when FPS drops below your target.
  - Returns to full quality sooner when your GPU can handle it.
- Shaders now has its own settings page.
- Settings are now grouped into Display, Performance and Advanced instead of Miscellaneous and Experimental.
- Metal 4 is no longer experimental. Pick Metal 3 or Metal 4 with the new Metal API option.
  - Metal 3 is still the default.
- You can switch between Metal 3 and Metal 4 while playing, without restarting or rejoining your world.
- Color Space is no longer experimental and is now under Display.

**Fixes**
- Fixed white spots flashing on distant snow when moving the camera.
- Fixed tiny white dots flickering between blocks, most visible in dark caves.
- Fixed Distant Horizons terrain taking on the color of the sky, such as blue mountains by day and orange ones at sunset (fixes [#44](https://github.com/imCinq/pure-metal/issues/44)).
- Fixed thin dark lines across distant water with Shaders on.
- Fixed jagged pale lines in water reflections on High and Ultra.
- Fixed missing and flickering shadows from trees high above distant ground on Medium, High and Ultra.
- Fixed Terrain LOD doing nothing on NeoForge without Sodium.
- Fixed about 90 MB of memory staying in use after turning off High shaders with Metal 4.

**Miscellaneous**
- F3 now shows how many frames per second your Mac renders and how many reach the screen.
- Added more automated tests for water, sky, terrain and Sodium.

## 1.4.2

**Shaders**
- Looking up from underwater, the edges of the sky shimmer less as you move.
- Waterfalls look brighter against the daytime sky and keep their reflections.
- Reduced flicker in light shafts and caustics when swimming up or down through a waterfall at lake level.
- Caustics now fall on submerged floors and walls at the base of waterfalls and stay out of shadowed areas.
- Waterfalls blend more smoothly into lakes, with fewer bright or dark patches on their undersides.
- Cloud shadows show fewer stripes when the sun is low.
- Shadows and torchlight on nearby ground keep their contrast at low render scales.

**Distant Horizons**
- Added 3.5.0 to the tested versions and fixed distant water detection when LOD transparency is off.

**Settings**
- The Wind Strength tooltip now makes it clearer that 0% turns off both wind and plant bending.

**Fixes**
- Fixed bright streaks on signs when moving the camera.
- Fixed a second outline around blocks viewed from underwater near the surface.
- Fixed ice, stained glass and other see-through blocks disappearing underwater when viewed from above with Improved Transparency off ([#40](https://github.com/imCinq/pure-metal/issues/40)).
- Fixed a hard line across shaded shulker boxes and chests ([#41](https://github.com/imCinq/pure-metal/issues/41)).
- Fixed water looking too dark over deep lakebeds.
- Fixed bloom dimming haze and light shafts in the Overworld and underwater.
- Fixed shadows sometimes failing to update after a block changed.

**Miscellaneous**
- Removed unused code and simplified parts of the renderer.
- Improved automated testing for shaders and rendering.

## 1.4.1

**Shaders**
- Shadow edges crawl and shimmer much less with MetalFX Temporal.
- Textures in the distance are a little sharper with Temporal (macOS 26 or newer).

**Performance**
- Medium, High and Ultra are a bit faster when no reflective block is in view.
- The download is much smaller, about 1.3 MB instead of 3.1 MB.

**Distant Horizons**
- Far terrain sparkles less while you move with shaders on.
- Fixed Pure Metal's clouds drawing over far mountains and hills.
- Distant Horizons' own clouds no longer show while Pure Metal's clouds are still loading.
- Fixed Distant Horizons' own clouds staying hidden after you turn Shaders off.
- If far terrain may flicker because Distant Horizons' Anti-Aliasing is on, a chat message now says where to turn it off.

**Fixes**
- Fixed flickering streaks and jagged patches of light in shadows next to tall seagrass and other two block plants.
- Fixed looking up from underwater with Water Effects on: plants no longer cut the view above into strips, and fish, flowing water and holes in ice no longer show bright outlines, streaks or wrong colors ([#37](https://github.com/imCinq/pure-metal/issues/37)).
- Fixed flickering dark lines, jumping light and patches of shade that followed you underwater.
- Fixed bright blocks near lights burning out to white, and mobs, players and particles glowing in front of lights, with Glow and Light Shafts on ([#36](https://github.com/imCinq/pure-metal/issues/36)).
- Fixed thin dark lines along block edges on dirt paths and farmland with shadows on ([#38](https://github.com/imCinq/pure-metal/issues/38)).

## 1.4.0

![Pure Metal 1.4.0 Shaders: sun rays and light patterns underwater](docs/gallery/10-underwater-1.4.0.webp)

**Shaders**
- Added Reflective Materials on High and Ultra. Iron, gold, diamond, emerald, netherite and clean copper blocks now softly reflect the world around them.
- Added sun rays and moving light patterns underwater on High and Ultra (on Medium with Glow and Light Shafts on). They only show where the sun reaches, so caves and ledges stay dark.
- With Glow and Light Shafts on, water changes color with the time of day when you're underwater, with darker depths and nights and golden rays when the sun is low.
- Underwater looks deeper blue, with calmer ripples.
- Clearer view of the world above when you look up through the water surface.

**Performance**
- Terrain is faster on Fabric without Sodium, because Pure Metal now recognizes Fabric API's terrain shader instead of falling back to slower math.
- Water reflections are cheaper on High and Ultra.
- Distant terrain is cheaper to draw with Texture Filtering set to RGSS.
- Light shafts are slightly cheaper on Medium, High and Ultra.
- Some GPU buffer copies are faster.

**Settings**
- Water Reflections is now called Water Effects and also turns the underwater rays and light patterns on or off.
- The Pure Metal button is now at the top of Video Settings.
- The F3 screen now shows Pure Metal as the renderer.

**Fixes**
- Fixed distant shadows flickering while moving on Fabric without Sodium, when Fabric API is installed.
- Fixed players disappearing in water when seen from above with Improved Transparency off.
- Fixed some combined draws being drawn in the wrong order.

## 1.3.2

![Pure Metal 1.3.2 Shaders: 1.3.1 (left) and 1.3.2 (right)](docs/gallery/9-shaders-1.3.2.webp)

*Left: 1.3.1 · Right: 1.3.2.*

**Shaders**
- Clouds look less smooth and rounded, with sharper edges and better shading inside them.
- More contrast between sunlit slopes and shade during the day, slightly warmer dirt and leaves, softer snow at night, a darker night sky and clearer mid-distance haze in the Overworld.
- Grass and plants now bend out of the way when you walk through them, in first and third person, with matching shadows.

**Performance**
- Water hidden behind solid blocks skips wave and reflection shading ([#25](https://github.com/imCinq/pure-metal/pull/25) by [@F1Justin](https://github.com/F1Justin)).

**Performance (experimental)**
- `-Dpuremetal.residentModels=true` (Metal 3 only): keeps closed chests and shulker boxes on the GPU instead of re-uploading them every frame, roughly doubling FPS when there are lots of them (by [@F1Justin](https://github.com/F1Justin)).
- `-Dpuremetal.terrainTrim=true`: skips hidden groups of vanilla terrain faces facing away from or outside the camera view (without Sodium or Shaders).

**Fixes**
- Fixed missing water reflections on Metal 4 ([#26](https://github.com/imCinq/pure-metal/pull/26) by [@F1Justin](https://github.com/F1Justin)).
- Ice, glass and other translucent blocks no longer show through dense clouds when you're inside or above them.
- Ores only light up their veins at night now instead of the whole stone block (including iron, copper and gold).
- Colored block lighting stays on bright walls next to light sources without tinting the light source itself, and shadows around bright blocks like glowstone blend more smoothly.
- Distant grass and flowers flicker less in shadow while moving.
- Fixed a potential crash when merging render passes.

**Translations**
- Added Japanese (`ja_jp`) translation ([#24](https://github.com/imCinq/pure-metal/pull/24) by [@kazuto06302](https://github.com/kazuto06302)).

## 1.3.1

**Minecraft 26.4.1**
- Pure Metal now runs on Minecraft 26.4.1 as well as 26.4, with the same jar (Fabric and NeoForge).

**Performance**
- Metal 4 is about 25% faster with shaders off and now about as fast as Metal 3, because the GPU can work on several passes and frames at once instead of one after another.
- Metal 4 also skips saving screen buffers that are about to be cleared anyway.

## 1.3.0

![Pure Metal 1.3.0 Shaders: colored sunlight through stained glass](docs/gallery/8-shaders-1.3.0.webp)

> This update brought quite a few bugs along the way. I fixed most of them. If you run into anything else, please let me know in [Issues](https://github.com/imCinq/pure-metal/issues), it really helps.

**Performance**
- Vanilla rendering is faster, with about 14% more FPS than 1.2.0 with shaders off, thanks to skipping faces that can't be seen (without Sodium), cheaper terrain reads and fewer redundant passes.

**Shader Optimizations**
- Shadows on Ultra catch up faster after you move, teleport or edit blocks.
- Clouds are cheaper on High and Ultra, and so are sky and water on Ultra.
- Steadier shadows cost a bit of FPS compared to 1.2.0, mostly over forests and grass. Getting it back is planned for 1.3.1.
- Changing settings, weather or the view causes far fewer stutters, because shaders now build in the background.
- The first time you enter a world after an update no longer freezes for several seconds, because shaders now build while the game starts.

**Lighting**
- Sunlight now takes on the color of stained glass it passes through on Ultra.
- Nearby walls and floors now softly reflect their color onto each other in daylight on High and Ultra.
- Colored Block Lighting is brighter on High and Ultra and keeps its color further from the light, with extra color contrast when the slider is above 60%.
- Walls lit by lava no longer glow like light sources themselves.
- Glowing ore veins are brighter on High and Ultra.
- Tree shadows now sway with Wind Strength on Medium, High and Ultra, while trunks and solid blocks stay still.
- Ambient occlusion is smoother at block corners on Medium, High and Ultra, and no longer ripples while you move.
- Distant Horizons terrain now fades into the sky and catches the sun glow on Medium, High and Ultra, even with vanilla fog off.
- HDR Highlights can now make every color glow, with more range and a HUD that stays at its normal brightness (partly fixes [#16](https://github.com/imCinq/pure-metal/issues/16)).

**Experimental**
- Added a Display P3 color option that can bring back the more saturated look from before 26.2 on wide-gamut screens, while sRGB keeps Minecraft's standard colors (fixes [#16](https://github.com/imCinq/pure-metal/issues/16)).

**Fixes**
- Water reflections and refraction no longer glitch next to blocks and stepped walls.
- Leaf litter and flower beds no longer flicker at sunset or darken the ground in their gaps.
- Shaded blocks no longer get thin lit lines along their edges, and snow and slabs no longer get dotted ones.
- Grass on Ultra no longer shows dark stripes or blinking bright specks in the shadows, even in strong wind.
- The soft shading wave that slid across blocks while moving is gone on Medium, High and Ultra.
- Shadows on distant leaves are steadier while you move.
- Distant snow no longer has a bright, straight-edged patch that moves along with you.
- Rows of distant trees now fade into shadow instead of suddenly turning darker.
- Distant grass and snowy treetops no longer switch brightness when you enter another chunk.
- Grass and flowers, near and far, flicker much less while you move, and tall grass stays steady where a shadow crosses it.
- Distant snowy hills no longer have small shadows blinking on and off.
- Clouds no longer flicker in blocks when you are at cloud height.
- Shadows on distant terrain are much steadier while you move, most of all on Medium, and blink less when you enter another chunk.
- Sunrise and sunset no longer show large shadow stripes jumping along the ground, repeating dark bands from clouds, or huge shadows appearing when new hills load.
- Light rays draw fewer faint lines across the ground at sunrise and sunset.

**Compatibility**
- NeoForge is now built against 26.4.0.32-beta, and versions from 26.4.0.2-beta on are still accepted.

## 1.2.0

<img src="docs/gallery/6-aurora-1.2.0.webp" width="49%" alt="Pure Metal 1.2.0 Shaders: Aurora Nights"> <img src="docs/gallery/7-rainbow-1.2.0.webp" width="49%" alt="Pure Metal 1.2.0 Shaders: a rainbow after rain">

**Sky & Weather**
- Added Aurora Nights on High and Ultra. Some clear nights now light up with a soft aurora, more often and brighter in snowy biomes. It's client only, and players who join a server with the same address see the same aurora nights.
- Added rainbows after rain on High and Ultra. They show up opposite the sun, with a faint second bow.
- Added wet ground in rain on High and Ultra, with soft reflections and smooth dry edges under overhangs.
- Stronger atmospheric haze in the Overworld, so distant terrain fades into the sky and thins out with height.

**Lighting**
- Added Colored Block Lighting on High and Ultra (60% by default). Torches, lava and other light sources now tint the blocks around them.
- Waving Leaves is now part of Wind Strength. Set the slider to 0% to turn swaying off.

**Shader Optimizations**
- Ambient occlusion on High and Ultra now runs on a quarter-resolution grid, making it about a fifth cheaper.
- Water reflections skip their Hi-Z build when there's been no water on screen for a moment.

**MetalFX**
- Added MetalFX Output Size (Half or Full) for large displays without HiDPI, like a 4K monitor at native resolution. Half is the default and keeps MetalFX Temporal below 100% faster than native there.
- Render Scale now shows "Native + AA" when MetalFX Temporal runs at 100%.

**Fixes**
- Fixed sun shadows popping and flickering with MetalFX Temporal, both when standing still and when moving.
- Shadow edges crawl and flicker much less while moving without MetalFX Temporal. Far terraces can still shimmer a little.
- Fixed block edges on far terraces picking up the lighting of the wrong face, which made distant hillsides flicker.
- Fixed small plants like dead bushes, grass and flowers looking lighter from far away than up close.

Thanks to [minecraft-metal-shaders](https://github.com/GaelQuinta/minecraft-metal-shaders), an amazing mod and the inspiration for many of these shader features.

## 1.1.2

**First release for Minecraft 26.4**, for Fabric and NeoForge (NeoForge 26.4.0.2-beta or newer; NeoForge 26.4 is still in beta).

> Still on Minecraft 26.3? Use [Pure Metal 1.1.1](https://github.com/imCinq/pure-metal/releases/tag/v1.1.1), the final 26.3 release.

- Everything from 1.1.1, ported to Minecraft 26.4, plus the changes below.
- Works with Sodium, Sodium Extra and Distant Horizons for 26.4 (tested with Sodium 0.9.4, Sodium Extra 0.9.9 and Distant Horizons 3.4.1). Other versions work too: if a Sodium or Sodium Extra update changes the terrain shader, only Fast Terrain turns itself off, and other Distant Horizons versions show "untested version" in F3.
- Supports the new 26.4 renderer: render pass subpasses with input attachments (used by the new transparency pass) and terrain vertex pulling.
- Fast terrain math recognizes the new 26.4 terrain shaders, including improved fog and the boat water mask.
- Stencil (used by some mods) now works on Fabric too: 26.4 moved it from NeoForge into the game, and Pure Metal reads it for both loaders. Fast terrain math also recognizes NeoForge's own 26.4 terrain shader.
- New: snow lying on leaves now sways with the leaves when Waving Leaves is on.
- Fast Terrain now stays on with Sodium Extra installed (its fog shape shader change is verified and accepted).
- Distant Horizons LOD water now gets Pure Metal's water shading with Shaders on even when DH transparency is off (water is found by DH's block material).
- Pure Metal Shaders: far grass and ground no longer flicker when seen from high above (most visible with MetalFX Temporal). Distant blocks now get the same steady lighting far leaves already had.
- MetalFX Temporal with Sodium and Shaders: fixed large parts of the world flickering. Sodium's terrain now gets the same per-frame jitter as the rest of the world.
- Vanilla clouds draw correctly with 26.4 Improved Fog (a depth-writing pipeline could fail to build on Metal).

## 1.1.1

- Suppressed Distant Horizons’ blocky cloud layer while Pure Metal’s volumetric clouds are active.
- Fixed flickering terrain shadows with Distant Horizons. Its fade pass erased Pure Metal’s terrain light data.
- Tall structures overhead no longer fade out with Distant Horizons when their chunk is nearby.
- Fixed thin structures flickering behind volumetric clouds.
- The NeoForge build now shows its icon in launchers such as Prism.
- Fixed missing terrain lighting with Sodium and Sodium Extra. Pure Metal now selects free shader varying locations for light packing and LOD texture rendering. [#9](https://github.com/imCinq/pure-metal/issues/9)
- Corrected a half-level offset when reading block light and sky light from Sodium terrain.
- Fixed dark patches and moving shadow outlines on swaying leaf blocks, most visible on close-up mangroves at high wind strength.
- Stabilized shadows on upright plants such as grass, especially where thin blades meet the ground.
- Added a Wind Strength slider to the vanilla and Sodium video settings. It ranges from 25% to 200% and defaults to 100%. Leaf sway reaches its cap at 150% in clear weather.
- Extended Waving Leaves to vines, hanging moss, and mangrove propagules.

## 1.1.0

![Pure Metal 1.1.0 Shaders: water, volumetric clouds, and Distant Horizons Lite LODs](docs/gallery/5-shaders-1.1.0.webp)

**Shaders Visual Overhaul**
- Reworked sky, atmosphere, and lighting balance with softer, more natural saturation while preserving Waving Leaves and plants.
- Reworked volumetric clouds: cleaner edges without silhouette cracks or strobing, reduced temporal ghosting/trailing, softer sunlit undersides, and fixed per-preset cloud shadow step counts to prevent shadow pops as sun elevation changes.
- Reworked water above and below the surface: unified exact-normal shading across flat ceilings (Snell's window + TIR), sloped flowing water, and vertical waterfall sides, with cleaner ripples, reflections, and shorelines.

**Distant Horizons: Lite LOD Shaders & Performance**
- Added Lite LOD Shaders for Distant Horizons: distant LOD terrain now receives Pure Metal's sun relighting, canopy ambient lift, subtle distant sun glow, and a lightweight far-LOD animated water pass with sky Fresnel reflections and sun glint.
- Enabled relaxed Metal math (`MTLMathModeRelaxed`) on Distant Horizons pipelines when Fast Terrain is active.
- Automatically hides Distant Horizons' blocky clouds when Pure Metal's volumetric clouds are active, and keeps Pure Metal's volumetric clouds rendering even when Distant Horizons disables vanilla clouds.
- This is a lite version, not final.

**Shader Optimizations**
- Reduced per-pixel ALU and division overhead in Hi-Z SSR (`wa_ssr`), water surface/waves (`wa_shade`, `wa_waves`), and sun normal reconstruction (`sun_normal_raw`).

**Fixes**
- Fixed the vanilla Pure Metal settings screen stacking duplicate option lists when clicking the Shaders preset button.
- Attempted fix for Ultra shadow flicker ([#9](https://github.com/imCinq/pure-metal/issues/9)): switched cloud shadows to a fixed per-preset step count so sample positions no longer jump as sun elevation changes, alongside cloud raymarch edge fixes.

## 1.0.0

**New: Shaders** (built in, optional: Off, Low, Medium, High, Ultra)
- Real sun shadows with warm sunlight and cool shade, contact shadows and ambient occlusion.
- A real sky with sunrise and sunset glow, and color grading.
- Volumetric clouds that cast moving shadows on the ground.
- Water with waves, depth tint, sun glints and reflections of the sky, clouds and (High and Ultra) the land around it.
- Glow (bloom), distance haze and light shafts.
- Works in the Nether, the End and underwater, with and without Improved Transparency, on Metal 3 and Metal 4, with and without Sodium.
- Each preset sets the effects; Shader Shadows, Volumetric Clouds, Water Reflections and Glow and Light Shafts can also be changed on their own.
- Off costs nothing and looks exactly like before.

**New: Waving Leaves** (needs Shaders): leaves, or leaves and plants, sway gently in the wind.

**New**
- MetalFX Temporal anti-aliasing at 100% Render Scale: with MetalFX Temporal selected, the world is drawn at full resolution and MetalFX smooths jagged edges and leaf and fence shimmer without lowering resolution. Active on non-Retina displays (or when the Temporal output is full size). Choose Bilinear to turn it off. Falls back to normal rendering if the Mac does not support it.

**Improvements**
- Auto Render Scale no longer hitches when it changes scale with MetalFX Temporal: the upscaler is kept and resized in place instead of being rebuilt, so the image stays steady and temporal history is not lost.
- MetalFX Temporal now ghosts less behind rain, snow, particles and clouds (water and glass stay steady).
- Works with future Sodium versions: Fast Terrain, the distant-terrain texture repeat, the RGSS speedup and the settings note now check only the parts of Sodium they use, instead of needing an exact known build. They turn off only if Sodium changes those parts.
- Works with future Distant Horizons versions: any official DH build that keeps what Pure Metal relies on runs on Metal (F3 shows "untested version" for builds other than 3.3.4), instead of only builds matching 3.3.4.
- Smooth Frame Pacing now works with FPS caps below the display's refresh rate, pacing frames evenly at the cap instead of only at full refresh.
- Distant Horizons now runs on Metal on NeoForge too.
- When another mod made Metal turn off at launch, the settings screens name that mod.
- The settings screen only mentions Fast Terrain when it's off, and says why.

**Fixes**
- Fixed a rare Metal 4 GPU page fault caused by recycled texture resource IDs.
- Fixed a warning screen on NeoForge at launch caused by an outdated mod icon setting.

## 0.6.1

**Fixes**
- Fixed a native Metal buffer memory leak that could cause RAM and swap usage to grow unboundedly over long play sessions, especially with Distant Horizons and Sodium ([#6](https://github.com/imCinq/pure-metal/issues/6)).
- Render Scale below 100% now keeps the main target's depth-stencil format instead of replacing it with a depth-only target, fixing stencil crashes and missing stencil effects for NeoForge mods. MetalFX Temporal now works on depth-stencil targets on both Metal 3 and Metal 4, and mid-frame resizes triggered by mods no longer leave mismatched render targets.
- Fixed a Metal 4 shutdown race where a presentation callback could run after the surface was torn down, and hardened shutdown when the GPU fails to allocate a drain command buffer.
- Fixed first-launch startup recovery, OpenGL crash attribution, and saving Pure Metal settings on fresh profiles where the `config/` directory does not exist yet.
- Fixed depth/stencil-only render passes with unused color attachment slots receiving `0x0` dimensions, dropped obsolete deferred Render Scale upscales when a color clear overwrites them, and ordered pending clears ahead of the HDR Highlights world mask pass.
- Deduplicated native depth-stencil state caching across different stencil reference values and fixed a rare depth-state leak on failed pipeline creation.

**Improvements**
- The GPU buffer pool now expires idle buffers during gameplay and evicts the oldest unused entries when full, keeping memory usage steadier and preventing one-off buffer sizes (such as from Distant Horizons) from starving common sizes of pooling.

## 0.6.0

**New**
- NeoForge 26.3 support: Pure Metal now ships a NeoForge jar alongside the Fabric jar, with Metal 3 and Metal 4 rendering, Fast Terrain, Terrain LOD, Render Scale, HDR Highlights, Smooth Frame Pacing, Sodium's Pure Metal settings page, and NeoForge viewport/stencil support. Distant Horizons support stays Fabric-only for now and falls back to the normal backend on NeoForge.
- Native F3 GPU % and profiler timing: Pure Metal now reports real frame GPU times on both Metal 3 and Metal 4.
- Crash log check for OpenGL-only mods: if another mod calls OpenGL directly while Metal is active and crashes the game, Pure Metal checks recent JVM crash logs on the next launch and reports the likely mod or calling class when identifiable instead of leaving you guessing why Metal turned off.

**Improvements**
- HDR Highlights now apply only to the 3D world, leaving menus, chat and the HUD at normal brightness. It also toggles on and off live without restarting, uses macOS 26 display headroom info where available, and has moved from Experimental to Miscellaneous.
- Smooth Frame Pacing has moved from Experimental to Miscellaneous, and handles display refresh-rate switches more cleanly.
- Optional hooks now degrade safely if another mod changes a target class, instead of crashing on startup.
- Closing the game no longer hangs if a window or presentation callback stalls during shutdown.
- Metal 4 now supports per-pass GPU timing (`-PpassTiming`) for developer profiling.

## 0.5.3

**Improvements**
- Smoother frame times without Sodium: Pure Metal now paces background chunk builds to your Mac's performance cores and thermal state, stepping down when your Mac warms up so sudden terrain bursts do not stall the game. The cap turns off during loading screens so worlds still load at full speed.
- End-of-frame terrain uploads (without Sodium): finished terrain chunks and occlusion updates now upload between frames instead of mid-frame, avoiding extra GPU work before the HUD on both Metal 3 and Metal 4.
- Sound playback priority: raises Minecraft's sound thread priority on macOS while Pure Metal is active so playing sounds is less likely to cause brief hitches when the CPU is busy (works with and without Sodium).
- Fast Terrain: added shader support for Sodium 0.9.3, 0.9.4-beta.1 and 0.9.4-beta.2 so Fast Terrain stays on with newer Sodium releases.

## 0.5.2

**Fixes**
- MetalFX Temporal: fixed vertical motion vectors and sub-pixel jitter signs. Fast camera movement no longer ghosts the way it did before, and distant edges stay steady below 100% Render Scale.
- Metal 4: allocations freed and reused across frames stay in the residency set while still in use, failed command encoders close their command buffer cleanly, and the Metal 4 shader compiler initializes safely across threads.
- Unaligned writes and copies to GPU-written buffers now use a GPU byte-copy fallback instead of corrupting adjacent bytes, and partial region clears check both color and depth targets before queuing work (with `RG16_FLOAT` support added).
- Fixed a potential crash on shutdown after Metal 3 profiling splits and cleared worker-thread references when Sodium Terrain LOD meshing finishes.

**Improvements**
- Starting the game with an Intel (x86_64) Java runtime under Rosetta now explains that Pure Metal needs an ARM64 (Apple Silicon) Java 25 build instead of reporting an unsupported Mac.
- When Pure Metal is inactive, the F3 line shows the active graphics backend instead of always saying OpenGL.
- Error details written to `puremetal-benchmark.txt` now redact personal paths.
- Removed the fast-motion ghosting note from the MetalFX Temporal descriptions in the README and Video Settings.

## 0.5.1

**New**
- High Refresh Boost (Experimental, off by default): on displays running at 200 Hz or faster with VSync off, finished frames no longer wait for the next display refresh, which can show more frames per second and make motion smoother. May cause screen tearing, mainly in fullscreen. In exclusive fullscreen it goes by the fullscreen mode's refresh rate, not the desktop's. ([#5](https://github.com/imCinq/pure-metal/pull/5) by @CrashSystemZ)

**Fixes**
- HDR Highlights: brightness changes ease in smoothly again, and the HDR check no longer runs 10 times a second all the time. The timer behind both only started during benchmarks.
- Auto Render Scale aims at the real refresh rate in exclusive fullscreen instead of the desktop's, so a 60 Hz fullscreen mode on a 120 Hz Mac no longer lowers Render Scale for no reason.
- If Pure Metal's settings file cannot be read, it is kept as a backup next to it and settings save again. Before, every change was lost at the next launch.
- Logs and the benchmark file always use a dot for decimals, also on systems set to a comma.

**Benchmark JAR**
- The benchmark now really loads 16 chunks. Before, the world kept your own render distance (12 on default settings), so results from players below 16 measured a smaller world.
- Your graphics preset is no longer switched to Custom after a run.
- Leaving the world, quitting or opening a menu during a run now writes an INVALID result instead of a misleading one.

**Settings**
- Experimental options (Metal 4, Smooth Frame Pacing, HDR Highlights, High Refresh Boost) share one tooltip layout, end with "Experimental.", and say when they have no effect right now and why, for example "VSync is on".

## 0.5.0

**New**
- Battery Saver (off by default): caps FPS at 60, or your display's refresh rate if that is lower. If your Mac gets hot, it drops to 30 FPS and returns to normal after about 10 calm seconds. A lower Max FPS you set is kept, and Render Scale is not changed.
- HDR Highlights (Experimental, off by default): lets the sun, bright sky and white highlights, plus the brightest yellow parts of lava and fire, shine brighter than normal white on Mac screens with extra brightness headroom. Needs a restart to take effect. Screens without much headroom get a smaller boost. On a screen with no HDR at all, such as an external SDR monitor, it turns itself off and the settings tooltip and F3 say so. Menus fade back to normal brightness while a screen is open. It is off while Battery Saver is on.

**Improvements**
- Render Scale below 100% is faster: the upscale is now merged into the next pass instead of being drawn on its own, and the scaled depth is no longer stored.
- Auto Render Scale no longer keeps stepping down when a lower size does not make the game faster. It goes back up and waits a while before trying again.
- The Render Scale tooltip now recommends MetalFX Temporal below 100%, which gives the steadiest image.
- Settings are regrouped: Faster World Generation and Battery Saver are under Miscellaneous; Metal 4, Smooth Frame Pacing and HDR Highlights are under Experimental, on both Pure Metal's settings and the Sodium page.

## 0.4.5

**Improvements**
- Fast terrain: terrain shaders now compile with relaxed math, vertex and fragment together, for vanilla terrain and for Sodium 0.9.2, 0.9.3-beta.1 and 0.9.3-beta.5. In a same-session A/B on an M2 at 3420x2148 with Sodium on Metal 3, GPU time per frame dropped from 11.1 to 5.6 ms (157 to 294 FPS). Results depend on the Mac, the world and the settings.
- It only applies while the terrain shaders are the unmodified stock ones. If a resource pack or another mod changes them, or the Sodium version is not one of the above, terrain keeps the exact math. Removing the pack and reloading resources turns it back on without a restart.
- It is off by default on macOS 14 and older, which lack the relaxed math mode it needs. `-Dpuremetal.fastTerrainMath=off` turns it off on any macOS.
- The F3 screen and the top of Pure Metal's settings (Video Settings and the Sodium page) show `Fast terrain: On` or `Fast terrain: Off (reason)`.

## 0.4.4.1

- Improved recovery from Metal 4 presentation stutter after switching windows.
- Avoided a long wait when Metal 4 presentation callbacks do not arrive at shutdown.
- Removed the in-game GitHub star reminder. The dismissible card in Sodium settings remains.
- Updated the mod icon.

## 0.4.4

**Fixes**
- Recover Metal presentation pacing after a shown frame confirms older presentation callbacks were missed.

**Improvements**
- Distant Horizons 3.3.x versions with the same checked classes as 3.3.4 can use the Metal path, with an untested-version warning. DH 3.3.3 was checked in Loom; other 3.3.x releases beyond 3.3.3 and 3.3.4 have not been tested.
- Sodium Terrain LOD hooks are skipped if their checked class shapes do not match, helping avoid failures when Sodium changes.
- Added a dismissible GitHub star card to the Pure Metal page in Sodium and a one-time in-game reminder during the first hour of play.

## 0.4.3

Distant Horizons support is now on by default, and a set of small fixes and doc updates ship with it.

**Improvements**
- Distant Horizons support is on by default with DH 3.3.4 and no Iris. The `-Dpuremetal.experimentalDistantHorizons=true` JVM argument is no longer needed. Add `-Dpuremetal.experimentalDistantHorizons=false` to turn it off, in any letter case. If DH stays installed with the support off, or with another DH version, the game runs without Metal, so remove DH to keep Metal without it. It is tested on DH 3.3.4 only. The F3 line reads `DH: on` when it is active.

**Fixes**
- Shutdown GPU waits are now limited to 5 seconds each, so a stuck GPU is much less likely to hang quitting. If work does not finish, Pure Metal logs it and keeps the state alive instead of freeing it under pending GPU work.
- Invalid buffer writes, texture buffer views, pipeline vertex layouts and inline constants are rejected with an error instead of writing out of bounds.
- The world-generation FPS cap, Smooth Frame Pacing, Terrain LOD and Render Scale entries on the Pure Metal screen now show the current value when the screen opens, including after a change in Sodium's settings.
- The whole-texture fallback for a region clear logs its warning once instead of on every call.

**Docs**
- The benchmark table in the README is fullscreen. `docs/BENCHMARKING.md` lists `BENCH_PREWARM` and `BENCH_COOLDOWN`.
- `docs/DESIGN.md` no longer contains owner-only workflow rules.

## 0.4.2

Adds Auto Render Scale, a dedicated settings screen, more Terrain LOD simplification and an experimental Smooth Frame Pacing option. The new options are off by default.

**New**
- Auto Render Scale: a new option under Render Scale, off by default. It lowers Render Scale when your GPU can't keep up with your FPS target (Max FPS, or your display's refresh rate if unlimited) and raises it again when it can, using 100, 85, 70 and 60%. Render Scale is greyed out while it is on, and the F3 line shows the current step. At very high FPS targets it may stay at a lower step.
- Smooth Frame Pacing (Experimental): a new option, off by default, that only works with VSync on. Each frame is shown on the next display refresh at an even rhythm, and a frame that is already late is never held back. In a test at 60 Hz, it made no measurable difference to hitches or latency.
- Video Settings now has one button that opens a Pure Metal settings screen, and Pure Metal's page in Sodium's settings is a single page with named sections.

**Improvements**
- Terrain LOD now also simplifies the outer band: groups of plain leaf blocks merge into one cube, small plants such as grass, ferns and flowers are not drawn far away, and tops of calm water merge. Glass is unchanged.
- Fewer memory allocations while chunks build now applies to every Sodium from 0.9.2 on, as long as its code matches what Pure Metal expects. If it doesn't match, Pure Metal leaves Sodium's code alone.

**Compatibility**
- Far water merging supports Sodium 0.9.2 and 0.9.3. With other versions, water tops simply stay unmerged.
- Tested on an Apple M2. Other Macs should work but were not tested for this release.
- Iris and other shader mods are still not supported.

Everything from 0.4.1 is included.

## 0.4.1

Adds an optional Faster World Generation setting and experimental Distant Horizons support, plus rendering fixes and less work while building chunks. The new options are off by default.

**New**
- Faster World Generation: a new option in Video Settings and Sodium's settings, off by default. In singleplayer, while chunks near you are still missing, FPS is limited to twice your refresh rate (at most 259) so the CPU time saved goes to building chunks. Normal FPS returns once they have loaded, so walking around is barely affected. Over the same flight into new terrain it finished about 38% more chunks, and about 59% more with C2ME.
- Distant Horizons (Experimental): Pure Metal can now run Distant Horizons 3.3.4 on Metal. Add `-Dpuremetal.experimentalDistantHorizons=true` to your launcher's JVM arguments and keep DH's rendering engine on AUTO. Distant terrain may take time to generate. Not supported with Iris.
- The Pure Metal line on the F3 screen shows whether the Distant Horizons path is on, or why it is off (version, modified build, engine setting, unreadable config, Iris).
- Clear log messages when Distant Horizons can't use the experimental path, for example "Distant Horizons 3.3.5 found, the experimental path needs 3.3.4", or which rendering engine setting to change.

**Improvements**
- Terrain LOD does less scanning and meshing work.
- Fewer memory allocations while Sodium 0.9.2 or 0.9.3-beta.1 builds chunks with blocks and fluids.

**Fixes**
- Clears meant for part of the screen now clear only that area instead of the whole image. If an area can't be cleared on its own, the whole image is cleared as before instead of failing.
- Depth clear values outside the valid range are now clamped instead of clearing nothing.

**Compatibility**
- Tested with Sodium 0.9.2 and 0.9.3-beta.1, and with C2ME.
- Distant Horizons 3.3.4 was tested in game on one setup; other versions keep the normal fallback.
- Tested on an Apple M2. Other Macs should work but were not tested for this release.
- Iris and other shader mods are still not supported.

Everything from 0.4.0 is included.

## 0.4.0

Adds an experimental Metal 4 mode, a Pure Metal line on the F3 screen, and safer startup. Nothing changes unless you turn Metal 4 on.

**New**
- Metal 4 (Experimental): a new option in Video Settings and Sodium's settings that runs Pure Metal on Apple's newer Metal 4 API. It needs macOS 26 and is off by default. Metal 3 is still the faster and more stable choice, so only turn it on if you want to try it. Changing it takes effect after a restart.
- On older macOS versions the Metal 4 option is greyed out, and its tooltip explains why.
- The F3 screen now shows a Pure Metal line: which renderer is running (Metal 3 or Metal 4), your GPU, and the upscaler and render scale in use. Handy for bug reports. You can hide it in the F3 settings like any other line.

**Fixes**
- If Minecraft switched your Graphics API to OpenGL after a crash that had nothing to do with Metal, Pure Metal now switches it back to Default.
- More reliable startup crash recovery: Pure Metal only skips Metal after a start that really failed, and running two game instances at once no longer confuses this check.
- The log now says why Metal didn't start, for example when Graphics API isn't set to Default.
- The note under Pure Metal's title in Sodium's settings is easier to read on bright backgrounds.

**Compatibility**
- Tested with and without Sodium 0.9.2.
- Tested on an Apple M2. Other Macs should work but were not tested for this release.
- Iris and other shader mods are still not supported.

Everything from 0.3.2 is included.
