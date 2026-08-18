package flyff

import "core:fmt"
import "core:math"
import "core:math/rand"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import rl "vendor:raylib"

import "../engine"

import imgui_rl "../../lib/imgui_impl_raylib"
import imgui "../../lib/odin-imgui"
import tracy "../../lib/odin-tracy"

// NOTE (raylib static link): raylib's CloseWindow / ShowCursor collide by NAME with Win32 user32.dll's,
// and memscan links user32 (global hotkeys). We statically link raylib with the linker flag
// `/WHOLEARCHIVE:raylib.lib` (see build.bat / [[memscan-build-and-test]]), which forces raylib's whole
// archive in first so its CloseWindow wins and user32's is never pulled - so `rl.CloseWindow` here is
// raylib's and tears the window down correctly. Build WITHOUT that flag and the window lingers frozen.

// ===========================================================================
// Live top-down radar window (raylib). Player + mobs + obstacles are drawn each frame from the
// CAMERA-INDEPENDENT tile object arrays (m_apObject) - see terrain.odin. The view is WORLD-ANCHORED
// (a pannable camera in world coords), so shapes and fences stay put as the player moves. Press E to
// enter the fence editor (draw +/- circles/rects/polygons with the mouse); membership shades the live
// mobs so you preview exactly what the target gate will keep. Press F to overlay the render camera's
// eye + frustum cone. The white player dot carries a facing arrow (m_fAngle, same convention as the
// tdbg HTML). See fence.odin for the model + gate.
//
// This file draws the MAP. Every widget over it is Dear ImGui and lives in gui.odin.
//
// Runs on the calling (REPL) thread until closed (ESC / window X / optional duration). Each frame it does
// all session-touching work (mouse fence edits, memory reads, collider snapshot) while holding the REPL's
// exec_mutex, then RELEASES it for the draw/present so the watcher thread can run auto_tick - so auto-farm
// keeps going while the radar is open. Because fence writes happen only inside that locked section, they
// never race the picker (which reads session.fence under the same mutex). The text command channel stays
// the headless/scripting interface (the fence is also fully authorable via the `fence` commands).
//
// It does NOT require an attached process: with none, gui.odin puts up the Attach dialog - or, if you
// take its "Work offline" way out, the chart-editing shell - and every game read is skipped (`live`).
// handle/base/layout are therefore re-read per frame rather than hoisted out of the loop; you can
// attach, detach and re-attach without closing the window. `live` gates the world INPUT too, not just
// the reads: offline the map is genuinely reachable, so nothing may assume a world is there.
// ===========================================================================

OT_MOVER_IDX :: 5 // m_apObject[] index for OT_MOVER (mobs / players / pets)

FENCE_INC :: rl.Color{46, 204, 113, 255} // + inclusion shape (green)
FENCE_EXC :: rl.Color{231, 126, 34, 255} // - exclusion / carve-out shape (orange)
FENCE_AVOID :: rl.Color{224, 40, 96, 255} // ! avoid / hard no-go shape (crimson)

// Fence shape outline color by its role (see Fence_Shape). Shared by the live draw + the editor preview.
fence_shape_color :: proc(include, avoid: bool) -> rl.Color {
  if avoid {
    return FENCE_AVOID
  }
  return include ? FENCE_INC : FENCE_EXC
}
CAM_COL :: rl.Color{90, 200, 225, 255} // camera eye + frustum cone (cyan; toggled with F)

MOB_COL :: rl.Color{231, 76, 60, 255} // attackable monster (red)
PLAYER_COL :: rl.Color{80, 150, 255, 255} // another player (azure; drawn larger, with a facing arrow)
OTHER_COL :: rl.Color{130, 140, 150, 220} // pet / egg / NPC (neutral grey)
UNCLASS_COL :: rl.Color{231, 76, 60, 255} // any mover, when the AI gate isn't configured (falls back to red)
FILTER_DIM_COL :: rl.Color{72, 80, 92, 130} // monster that DOESN'T match the active name filter (dimmed, not a target)
GIANT_COL :: rl.Color{255, 190, 60, 255} // "Giant *" monster overlay (gold); shown map-wide, even beyond vision range
AGGRO_COL :: rl.Color{255, 120, 90, 255} // ring on a mob whose m_idDest is US - it's coming for you (ladder rung 1)
// Ring + home line on a mob that just gave up the chase (mob_tint .Leash). Violet so it reads as its own
// event against the red->green leash ramp it is drawn over, rather than as one more step along it.
LEASH_RETURN_COL :: rl.Color{186, 120, 255, 235}
// The hold overlay (leash.odin's hold section): the region you can stand in while keeping the whole
// train, its best spot, the one circle that is squeezing you, and the ranked gather sites. Teal, because
// every neighbouring layer is taken - the fence is green/red, the route is violet, the leash ramp runs
// red to green, and the range ring is soft green.
HOLD_COL :: rl.Color{64, 224, 208, 255}
HOLD_FILL_A :: u8(26) // the region's wash. one convex blob, one draw, so no alpha stacking to fight
HOLD_LIMIT_COL :: rl.Color{255, 196, 84, 255} // the binding circle + a ring on the monster it belongs to
HOLD_BREAK_COL :: rl.Color{226, 86, 86, 235} // the region's label when the pile can no longer be held whole
HOLD_SITE_COL :: rl.Color{120, 200, 255, 255} // a ranked gather site
HOLD_DRAW_NS :: i64(200_000_000) // region rebuild cadence: the circles are world-anchored, so this is plenty

// Map-wide giant scan (radar_scan_giants): giants can spawn far outside the vision-range mover window, so a
// throttled full-tile pass finds every "Giant *" monster on the map and the overlay draws/rim-clamps them.
GIANT_SCAN_NS :: i64(1_200_000_000) // rescan interval (~1.2s; giants are rare + slow, so this is plenty)
SEL_COL :: rl.Color{241, 196, 15, 255} // selected-target highlight ring (yellow)
RANGE_COL :: rl.Color{46, 204, 113, 130} // attack_range ring around the player (soft green)
// Where an area cast last went off. `aoe_roam` records the CHARACTER's spot (the zone burns on the
// ground under it); `pull` records the TARGET's, which is where its splash landed - two verbs, one
// array, and in both cases the ring answers "am I spreading these out or stacking them?".
// Orange because it is fire on the floor, and because nothing else on the map is that hue - a zone must
// never be mistaken for a mob, a waypoint or the range ring.
AOE_ZONE_COL :: rl.Color{230, 126, 34, 255}
// The radar draws a zone for a fixed window rather than reading each block's `duration` argument: the
// drawing does not know which behaviour dropped it, and a couple of seconds either way changes nothing
// about the question you are asking ("are these spread out?").
AOE_ZONE_DRAW_NS :: i64(7_000_000_000)
AOE_ZONE_DRAW_RADIUS :: f32(3)

// --- Phase 4 radar interaction (click-to-target / shift-click-to-move) + juice (penya pop, move mark) ---
HIT_R :: f32(12) // screen-px radius: a left-click within this of a mob dot targets it
POP_TTL :: i64(1_200_000_000) // "+penya" pop lifetime (~1.2s): rises + fades over this
MARK_TTL :: i64(900_000_000) // move-destination marker lifetime (~0.9s)
PENYA_COL :: rl.Color{255, 208, 64, 255} // "+penya" pop text (gold)
HOVER_COL :: rl.Color{64, 224, 255, 220} // ring on the mob a plain click would target (bright cyan-blue; distinct from the yellow selection ring)
MARK_COL :: rl.Color{90, 200, 225, 255} // shift-click move-destination pip (cyan)
LASER_TTL :: i64(400_000_000) // kill laser-beam lifetime (~0.4s): drawn from you to the mob, fading out
LASER_COL :: rl.Color{255, 70, 190, 255} // kill beam (magenta - distinct from every other radar colour)

// Sweep lane paint (see sweep.odin). Amber - unused by any other radar element, so a painted route never
// reads as a mob, a fence, a collider or the trail. PAINT_BAD marks the part of an in-progress stroke the
// pre-validation rejected (behind a wall / a rock): it is drawn so you can see where the cursor went, and
// trimmed the moment you release. Drawn UNDER the range ring, the trail and every blip.
PAINT_COL :: rl.Color{255, 176, 46, 255} // painted (un-swept) lane
PAINT_BAD :: rl.Color{230, 70, 70, 255}  // the pre-validation's rejected tail, while drawing
// A stretch that threads under a tree/rock silhouette. KEPT and walkable (see sweep_obj_block - the OBB
// is the whole canopy, not the trunk), but tinted olive so "the validator saw this and let it through"
// is visible rather than looking like a miss.
PAINT_SOFT :: rl.Color{186, 168, 74, 255}
PAINT_SWATH_A :: 30                      // swath fill alpha - applied ONCE per pixel by the blit, see radar_bake_sweep
PAINT_LINE_A :: 200                      // centreline alpha (legible where the swath is faint)
PAINT_LINE_W :: f32(2.0)                 // centreline thickness (px)
// How far a mitred corner may run, in brush half-widths. A hairpin's exact miter is infinite, and a spike
// shooting off the lane reads far worse than a blunt corner - so past this the join is blunted and a round
// joint disc is dropped on the node instead (exact, and free in an opaque pass). See sweep_node_offset.
PAINT_MITER_MAX :: f32(1.6)
// Screen-space floor for the two sweep HIT TESTS (start a stroke inside the ring / click the lane to
// cancel). A melee attack_range is ~1.75 units, which at a normal zoom is a 5px ring - unclickable. The
// floor only widens what counts as a grab; the painted swath itself is always exactly attack_range wide,
// because the swath IS the ground that gets killed.
PAINT_GRAB_PX :: f32(14)

// Waypoint route flags (waypoints.odin; radar mode W). Like PAINT_GRAB_PX the grab radius is a SCREEN
// size divided by the zoom, so a flag stays as easy to hit at any scale - the alternative, a world-space
// radius, is unclickable zoomed out and swallows its neighbours zoomed in. The route is drawn whenever
// the set is non-empty, dimmed outside the editor: a route you are farming along is worth seeing without
// having to be editing it, and worth getting out of the way while you are not.
WAYPOINT_GRAB_PX :: f32(15)
WAYPOINT_POLE_PX :: f32(13) // flag pole height in screen px
WAYPOINT_FLAG_PX :: f32(9) // pennant width
WAYPOINT_DOT_R :: f32(3.5) // the base dot that marks the actual world point
WAYPOINT_DIM_A :: 110 // alpha outside waypoint mode
WAYPOINT_COL :: rl.Color{255, 196, 64, 255} // amber: unclaimed by mobs (red/green), fences (cyan) or sweep
WAYPOINT_SEL_COL :: rl.Color{255, 255, 255, 255}
WAYPOINT_LINE_COL :: rl.Color{255, 196, 64, 150}

// The BEHAVIOUR'S route, which is a different thing from the set you are editing and has to look like
// one. Violet against the editor's amber: far enough apart to tell at a glance which flags a click
// would move, and it is a hue nothing else on this map uses.
//
// It is drawn whenever a behaviour with a route is open or running, faint by default - where the bot is
// going is worth seeing while you farm, and worth staying out of the way of - and brought up to full
// strength by the `route` toggle (key P / the Overlays popup).
ROUTE_COL :: rl.Color{186, 140, 255, 255}
ROUTE_LINE_COL :: rl.Color{186, 140, 255, 150}
ROUTE_DIM_A :: 70 // fainter than a dimmed editing set: this one is background by default
ROUTE_JUMP_PX :: f32(7) // the chevron over a jump stop
ROUTE_DWELL_R :: f32(7) // the ring around a stop that holds

// One hue per SECTION, picked by position in the set rather than by hashing the name: a hash gives two
// neighbouring pockets colours that may be a shade apart, and the point of tinting them is telling them
// apart. Cycled, so a route with more sections than this repeats rather than running out.
ROUTE_SECTION_COLS := [?]rl.Color {
  {120, 220, 255, 255}, // ice
  {140, 255, 170, 255}, // mint
  {255, 170, 210, 255}, // rose
  {255, 220, 120, 255}, // sand
  {180, 190, 255, 255}, // periwinkle
}

// Player-path trail (radar juice; toggle: `trail`). A faint fading breadcrumb line behind the player,
// sampled into a radar-local ring each frame when the player has moved >= TRAIL_MIN_STEP world units
// since the last crumb (idling never grows it; a single hop > TRAIL_BREAK_STEP is a teleport / map
// change -> clear + restart). Total world length is capped at L.trail_len; alpha fades from TRAIL_MAX_A
// at the player to 0 at the tail via the L.trail_fade exponent. Deliberately thin + low-alpha, and drawn
// UNDER the mob/player dots, so it never masks a target.
TRAIL_COL :: rl.Color{235, 240, 250, 255} // soft near-white (reads as "my path", behind the white dot)
TRAIL_MAX_A :: 90                          // peak alpha at the player (out of 255) - deliberately subtle
TRAIL_W :: f32(2.0)                        // line thickness (px)
TRAIL_MIN_STEP :: f32(0.6)                 // min world-move before a new crumb is appended
TRAIL_BREAK_STEP :: f32(60.0)              // a single hop farther than this = teleport/map change -> clear
TRAIL_MAX_PTS :: 2000                      // hard cap on crumb count (safety net; > max_len/min_step so it never truncates before trail_len)

// Radar terrain hillshade (display-only; toggle: `hillshade`). A COLOURLESS shaded-relief backdrop of
// the terrain, lit from a fixed compass direction (hillshade_light, degrees CW from north; default NW).
// It reads the same heightmap the reach oracle uses (world_attr_at / decode_hgt) and shades each screen
// cell by the slope's alignment with the light, so hills/cliffs/ramps emboss in grey WITHOUT spending
// any of the map's semantic colour budget. Flat ground -> HILL_BASE (a hair above the background, which
// also demarcates "terrain here" from void/water); slopes swing +/- HILL_SPAN. Drawn UNDER everything
// (bottom layer, under crosshair/obstacles/fences/dots). Needs `worldscan` pinned; else draws nothing.
HILL_BASE :: 24     // flat-ground luminance (just above the {12,16,22} background)
HILL_SPAN :: 34     // luminance swing from base by slope-vs-light (lit ridge brighter, shadow recedes)
HILL_CELL_PX :: 8   // on-screen cell size (px), constant at every zoom; bilinear sampling fills detail
HILL_MAX_DIM :: 260 // hard cap on grid columns/rows (huge windows) so one rebuild stays bounded

// Radar no-walk overlay (display-only; toggle: `nowalk`, radar key N). The reach oracle already knows
// exactly which terrain cells stop a walker - the heightmap encodes them as an attribute (see decode_hgt
// / hattr_blocks_walk). This paints those cells onto the map, so an invisible wall becomes something you
// SEE rather than something auto discovers by walking into it. Each square is one of the game's own
// attribute cells (mpu world units, sampled on that exact grid - not a resampling of it), so what you see
// is what the reach raycast tests. Needs `worldscan` pinned, same as the hillshade; drawn over the relief
// and under obstacles/fences/dots so it never hides a mob.
NOWALK_MAX_DIM :: 220 // cap on painted cells per side; past it the sample step coarsens instead
NOWALK_A :: u8(104)   // fill alpha - reads as a hazard wash without burying the relief underneath

// Radar vision (mob-dot gather/draw radius, world units) - bounds. The max stays under one
// landscape tile side (MAP_SIZE*mpu ~ 512u) so the current 3x3 mover tile-window always covers it; a
// larger range would need radar_gather_movers' tile loop widened. Persisted as layout.radar_range.
RADAR_RANGE_MIN :: f32(40)
RADAR_RANGE_MAX :: f32(400)

// Jump dot-hop animation (see the player-dot draw): the player dot lifts along a 0.6s sine hump.
JUMP_ANIM_NS :: i64(600_000_000)
JUMP_LIFT_PX :: f32(14)

// A floating "+N penya" popup at a world point (drawn on the radar, rises + fades). Appended when the
// live penya field increases (a loot pickup); pruned once older than POP_TTL. Radar-local (see cli_radar).
Penya_Pop :: struct {
  amount: i64,
  t:      i64, // time.now()._nsec at spawn
  pos:    [3]f32,
}
// A fading destination marker where a shift-click issued a moveto.
Move_Mark :: struct {
  pos: [3]f32,
  t:   i64,
}
// A fading kill laser-beam from the player to where a mob just died (drained from session.kill_events).
Laser_Fx :: struct {
  to: [3]f32,
  t:  i64,
}

// ===========================================================================
// SFX - tiny synthesized sounds, no asset files. Built once when the radar opens; the sample buffers
// use context.allocator and are deliberately NEVER freed (a few KB, one-off per window - sidesteps any
// LoadSoundFromWave copy-semantics doubt). Play only while the radar window (+ its audio device) is up.
// ===========================================================================

SFX_SR :: 44100 // sample rate (Hz)
// Durations pre-converted to whole sample counts (Odin won't truncate a fractional float const to int).
ZAP_N :: 5733 // ~130ms
ZAP_ATK :: 132 // ~3ms attack

// Amplitude envelope for one note: linear attack over <attack> samples, then a linear taper to 0 by the
// end of <total>. Keeps note edges click-free.
sfx_env :: proc(i, total, attack: int) -> f32 {
  a := f32(1)
  if attack > 0 && i < attack {
    a = f32(i) / f32(attack)
  }
  return a * f32(total - i) / f32(total)
}

// Wrap a mono i16 PCM buffer as a Sound. The buffer is intentionally leaked (see section note).
sfx_from_samples :: proc(buf: []i16) -> rl.Sound {
  wave := rl.Wave{frameCount = u32(len(buf)), sampleRate = SFX_SR, sampleSize = 16, channels = 1, data = raw_data(buf)}
  return rl.LoadSoundFromWave(wave)
}

// ===========================================================================
// The "+penya" sound: money.wav, played without turning into a machine gun.
//
// Embedded rather than loaded, the way the fonts are (gui.odin): build.bat's resource step copies a
// directory called `resources` and this one is `resource`, so that xcopy is a no-op and nothing under
// it reaches the build output. `rl.LoadSound("uhoh.mp3")` below is the standing demonstration - it asks
// for a bare relative name for a file that lives in resource/font/sfx/, has therefore almost certainly
// never loaded, and says nothing about it because PlaySound on a zero Sound is a silent no-op.
//
// The sample is 1.223s and farming runs at roughly a kill a second, so copies of it overlap
// essentially always. That is three separate problems, and each constant below answers exactly one:
//
//   - RETRIGGER. An rl.Sound has ONE playback state; PlaySound on a playing one restarts it from
//     zero. Straight PlaySound per gain would chop a 1.2s sample into 200ms stubs - you would never
//     once hear the actual sound. Hence a pool of ALIASES (shared sample data, independent playback).
//   - CLIPPING. Independent voices sum in the mixer, so four copies of a sample mastered near full
//     scale is 4x amplitude and it distorts. Hence PENYA_SFX_DUCK: each voice already playing makes
//     the next one quieter, so the mix cannot grow past roughly one sample's worth of level.
//   - SAMENESS. The identical waveform once a second is what turns a good sound into an irritating
//     one, at any volume. Hence PENYA_SFX_PITCH_VAR.
//
// A whole frame's pops are already one trigger (the play_chime flag at the drain site), so a
// five-corpse pull is ONE voice - pitched up a little to read as bigger - and never five.
// ===========================================================================

PENYA_SFX_VOICES :: 5 // concurrent copies. A 1.2s sample at ~1 kill/s wants a few; more than this is inaudible anyway
PENYA_SFX_MIN_GAP :: f64(0.07) // seconds between voices. Below this a second trigger adds nothing but level
PENYA_SFX_DUCK :: f32(0.62) // each ALREADY-PLAYING voice multiplies the new one's volume
PENYA_SFX_VOLUME_MIN :: f32(0.15) // ...but never past this, or a good pull goes silent just when it earns most
PENYA_SFX_PITCH_VAR :: f32(0.06) // +/- 6% random pitch
PENYA_SFX_BURST_PITCH :: f32(0.03) // + per extra corpse in one batch (capped), so a big pull sounds bigger
PENYA_SFX_BURST_MAX :: f32(0.12) // ...up to here. Past ~1.15x it stops sounding like money and starts squeaking
PENYA_SFX_PAN_RANGE :: f32(0.18) // pan either side of centre (0.5). Full stereo on a HUD is a one-minute novelty

SFX_MONEY := #load("../../resource/audio/money.wav")

// The pool plus the one piece of state the rate floor needs. Owned by cli_radar for the window's life.
Penya_Sfx :: struct {
  voices:      [PENYA_SFX_VOICES]rl.Sound, // [0] is the real sound, the rest are aliases of it
  loaded:      bool,
  last_played: f64, // rl.GetTime() of the last voice started
}

// Load money.wav once and fan it out into aliases. Aliases share the sample data, so the pool costs one
// copy of the audio however many voices it has.
penya_sfx_load :: proc(sfx: ^Penya_Sfx) {
  wave := rl.LoadWaveFromMemory(".wav", raw_data(SFX_MONEY), i32(len(SFX_MONEY)))
  sfx.voices[0] = rl.LoadSoundFromWave(wave)
  for i in 1 ..< PENYA_SFX_VOICES {
    sfx.voices[i] = rl.LoadSoundAlias(sfx.voices[0])
  }
  rl.UnloadWave(wave) // LoadSoundFromWave has copied it
  sfx.loaded = true
}

// Free it. The asymmetry is load-bearing: an alias does not own its samples, so it must go through
// UnloadSoundAlias, and every alias has to go BEFORE the source whose data they are all pointing at.
penya_sfx_unload :: proc(sfx: ^Penya_Sfx) {
  if !sfx.loaded {
    return
  }
  for i := PENYA_SFX_VOICES - 1; i >= 1; i -= 1 {
    rl.UnloadSoundAlias(sfx.voices[i])
  }
  rl.UnloadSound(sfx.voices[0])
  sfx.loaded = false
}

// Play one voice for a batch of <corpses> pops. <pan> is -1..1 (left..right) from where the money
// landed relative to the view centre; <volume> is the configured level. Silently does nothing when the
// rate floor says no or every voice is busy - dropping a sound is always better than cutting one off.
penya_sfx_play :: proc(sfx: ^Penya_Sfx, corpses: int, pan: f32, volume: f32) {
  if !sfx.loaded {
    return
  }
  now := rl.GetTime()
  if now - sfx.last_played < PENYA_SFX_MIN_GAP {
    return
  }
  // The first free voice, and how many are busy - one pass answers both. A busy pool means DROP it:
  // stealing a voice is the retrigger fault by another name, and a cap that is simply "how many voices
  // exist" cannot drift out of step with reality the way a counter can.
  free := -1
  active := 0
  for i in 0 ..< PENYA_SFX_VOICES {
    if rl.IsSoundPlaying(sfx.voices[i]) {
      active += 1
    } else if free < 0 {
      free = i
    }
  }
  if free < 0 {
    return
  }
  burst := min(PENYA_SFX_BURST_MAX, f32(max(0, corpses - 1)) * PENYA_SFX_BURST_PITCH)
  level := clamp(volume, 0, 1) * (1 + burst) // a burst is a touch louder as well as a touch higher
  for _ in 0 ..< active {
    level *= PENYA_SFX_DUCK
  }
  level = max(level, min(PENYA_SFX_VOLUME_MIN, clamp(volume, 0, 1)))
  jitter := (rand.float32() * 2 - 1) * PENYA_SFX_PITCH_VAR

  voice := sfx.voices[free]
  rl.SetSoundVolume(voice, level)
  rl.SetSoundPitch(voice, 1 + jitter + burst)
  rl.SetSoundPan(voice, 0.5 + clamp(pan, -1, 1) * PENYA_SFX_PAN_RANGE)
  rl.PlaySound(voice)
  sfx.last_played = now
}

// Short descending "zap" on kill: a sine glide 1200 -> 200 Hz over ~130ms (phase-accumulated for a clean sweep).
synth_kill_zap :: proc() -> rl.Sound {
  buf := make([]i16, ZAP_N)
  phase := f32(0)
  for i in 0 ..< ZAP_N {
    freq := 1200 + (200 - 1200) * (f32(i) / f32(ZAP_N))
    phase += 2 * math.PI * freq / f32(SFX_SR)
    s := math.sin(phase) * sfx_env(i, ZAP_N, ZAP_ATK) * 0.17
    buf[i] = i16(s * 32767)
  }
  return sfx_from_samples(buf)
}

// One blip on the radar: a live mover with its world position, kind (for colour/size), the object
// pointer (to match the selected target), and - for players - a facing angle drawn like our own arrow.
Radar_Blip_Kind :: enum {
  Unclassified, // AI gate not configured - drawn like the old red mob dot
  Monster, // GetProp()->dwAI == AII_MONSTER
  Player, // species AI matches the local player's
  Other, // pet / egg / NPC
}
Radar_Blip :: struct {
  pos:          [3]f32,
  obj:          uintptr,
  kind:         Radar_Blip_Kind,
  angle:        f32,
  has_angle:    bool,
  reach_tested: bool, // did the reach pass evaluate this blip (monsters only, bounded set)
  reachable:    bool, // straight-line reach to it is clear (terrain + object OBBs) - else drawn faded
  name_match:   bool, // monster/unclass matches the active name filter (always true when no filter) - drives coloring
  aggro:        bool, // its m_idDest is US: it is chasing/attacking the player (priority-ladder rung 1)
  hitpoints:    i64, // currentHP as read during the gather (monsters/unclassified only; 0 when hp_off unpinned)
  dead:         bool, // hitpoints <= 0 - only ever true for a caller that passed keep_corpses (the death watch)
}

// A "Giant *" monster located by the throttled map-wide scan (radar_scan_giants). Cached across frames in
// cli_radar and redrawn every frame (rim-clamped when off the visible map), so a far hunt target is never
// lost even though it sits outside the normal vision-range mover window.
Radar_Giant :: struct {
  pos:  [3]f32,
  obj:  uintptr,
  name: string, // owned clone (freed when the cache is refilled / the radar closes)
}

// Per-obj mover-name cache for the radar's filter coloring (bounds the RPM cost of reading every nearby
// monster's name each frame). Lives for the radar window; names are cloned and freed on eviction / close.
Radar_Name_Entry :: struct {
  name: string, // owned clone
  at:   i64,    // last refresh (ns); re-read past RADAR_NAME_TTL_NS
}
RADAR_NAME_TTL_NS :: i64(750_000_000) // a mob's species name is stable; re-reading every ~0.75s is plenty

REACH_VIS_R :: f32(60) // only reach-test monsters within this of the player (relevance + per-frame cost bound)
REACH_VIS_MAX :: 48 // cap reach raycasts per frame (terrain raycast does per-cell reads; keep the loop smooth)

// Classify a mover for the radar from its species AI (GetProp()->dwAI). <propbase> is the resolved
// MoverProp array base (0 => gate off, everything is Unclassified). <player_ai> is the local player's
// own species AI, read live so player detection stays build-independent; 0xFFFFFFFF => don't flag
// players (couldn't resolve it, or it collided with a pet/egg/NPC/monster class - see cli_radar).
radar_classify :: proc(session: ^Session, propbase: uintptr, obj: uintptr, player_ai: u32) -> Radar_Blip_Kind {
  if propbase == 0 {
    return .Unclassified
  }
  ai := species_ai(session, propbase, obj)
  if ai == AII_MONSTER {
    return .Monster
  }
  if player_ai != 0xFFFFFFFF && ai == player_ai {
    return .Player
  }
  return .Other
}

// Radar dot colour + radius for a blip kind. Players are drawn a touch larger than mobs so they stand
// out; pets/eggs/NPCs are a muted grey; an unclassified mover falls back to the old red mob dot.
radar_blip_style :: proc(k: Radar_Blip_Kind) -> (col: rl.Color, radius: f32) {
  switch k {
  case .Player:
    return PLAYER_COL, 5
  case .Monster:
    return MOB_COL, 3
  case .Other:
    return OTHER_COL, 3
  case .Unclassified:
    return UNCLASS_COL, 3
  }
  return MOB_COL, 3
}

// Radar density-hue (display only, toggled by density_hue_on): map a monster's local pack size to a dot
// colour. A lone mob (pack 1) keeps the base red; denser packs rotate the hue toward green. The scale is
// ADAPTIVE - it normalises against the busier of a fixed floor (DENSITY_HUE_SAT_FLOOR) and the densest
// pack currently in view, so the full red->green range is used on both sparse and packed maps. With a
// fixed ceiling every dot on a real spawn map pinned to green (pack counts blow past ~8); stretching to
// the observed max keeps sparse/edge mobs red and reserves green for the genuine hotspots. Never touches
// the picker - it just visualises the same pack-size metric compute_densities feeds the auto-brain.
DENSITY_HUE_SAT_FLOOR :: 8 // on a sparse map you still need ~this many for green; denser maps stretch past it
radar_density_color :: proc(pack, maxpack: int) -> rl.Color {
  denom := max(f32(maxpack - 1), f32(DENSITY_HUE_SAT_FLOOR - 1)) // never < the floor, so green means dense
  t := clamp(f32(pack - 1) / denom, 0, 1) // 0 = lone/sparsest, 1 = densest in view
  return rl.ColorFromHSV(t * 120, 0.9, 0.95) // hue 0 (red) -> 120 (green)
}

// Radar leash-hue (display only, mob_tint .Leash): map how far through its leash a monster is to a dot
// colour. Green = freshly engaged and will follow you a long way, red = one more step and it turns
// around and runs home (see leash.odin for the two server checks this measures). The scale is FIXED,
// unlike the density hue's adaptive one, because the thresholds themselves are fixed server constants -
// normalising against the worst mob in view would make "red" mean a different distance every frame.
radar_leash_color :: proc(ratio: f32) -> rl.Color {
  return rl.ColorFromHSV((1 - clamp(ratio, 0, 1)) * 120, 0.9, 0.95) // hue 120 (green) -> 0 (red)
}

// The monster-dot tint mode as it is spelled in flyff.cfg and on the command line.
mob_tint_name :: proc(t: Radar_Mob_Tint) -> string {
  switch t {
  case .Density:
    return "density"
  case .Leash:
    return "leash"
  case .None:
    return "off"
  }
  return "off"
}

mob_tint_parse :: proc(s: string) -> (Radar_Mob_Tint, bool) {
  switch strings.to_lower(s, context.temp_allocator) {
  case "off", "none", "0":
    return .None, true
  case "density", "pack":
    return .Density, true
  case "leash":
    return .Leash, true
  }
  return .None, false
}

// `mobtint [off|density|leash]`. Re-issuing the mode that is already on turns it OFF, which is what
// makes the two Overlays rows behave like the checkboxes they look like and lets one key cycle it.
cli_mobtint :: proc(session: ^Session, args: []string) {
  if len(args) == 0 {
    fmt.printfln("mob tint: %s. usage: mobtint off|density|leash", mob_tint_name(session.layout.mob_tint))
    return
  }
  want, ok := mob_tint_parse(args[0])
  if !ok {
    fmt.eprintln("usage: mobtint off|density|leash")
    return
  }
  if want == session.layout.mob_tint {
    want = .None
  }
  session.layout.mob_tint = want
  farm_toggle_save(session)
  switch want {
  case .None:
    fmt.println("mob tint OFF - monster dots are flat red.")
  case .Density:
    fmt.println("mob tint = density - monster dots tinted by local pack size (lone red -> dense green).")
  case .Leash:
    fmt.println("mob tint = leash - green = fresh pull, red = about to give up and run home.")
    if !leash_offsets_ready(session) {
      fmt.eprintln("  ! inert: needs iddest_off/objid_off/destpos_off/hp_off/pos_off. fix: 'setup <name>'")
    }
  }
}

// `leash` - the tracker's readout: the train summary the HUD gauge shows, plus the per-monster slack
// and where each one's anchors came from, which is the only way to tell a confident colour from a
// guessed one. See leash.odin for why the anchors are estimates at all.
cli_leash :: proc(session: ^Session, args: []string) {
  if !session.attached {
    fmt.eprintln("leash: not attached.")
    return
  }
  if !leash_offsets_ready(session) {
    fmt.eprintln("leash: needs iddest_off/objid_off/destpos_off/hp_off/pos_off - run 'setup <name>'.")
    return
  }
  if !leash_wanted(session) {
    fmt.println("leash: tracker is idle (it samples while 'mobtint leash' is on or the radar is open).")
  }
  on_me, budget, fraction, have := leash_census(session)
  if have {
    fmt.printfln("  %d monster(s) on you; %.0f units of slack left (%.0f%% through the tightest leash).", on_me, budget, fraction * 100)
  } else {
    fmt.printfln("  %d monster(s) on you; no anchors yet, so no budget.", on_me)
  }
  fmt.printfln("  thresholds: %.0f from spawn (%.0f flying), %.0f from where it was last hit.", LEASH_HOME_GROUND, LEASH_HOME_FLYING, LEASH_RETURN_TO_BEGIN)
  if len(session.leash) == 0 {
    fmt.println("  tracking nothing.")
    return
  }
  world, player, ppos, ok := tc_resolve_anchors(session)
  if !ok {
    return
  }
  propbase, player_ai := radar_prop_ctx(session, player)
  blips := make([dynamic]Radar_Blip, context.temp_allocator)
  radar_gather_movers(session, world, player, propbase, player_ai, ppos[0], ppos[2], LEASH_RADIUS, &blips, nil, nil, 0)
  fmt.printfln("  tracking %d monster(s):", len(session.leash))
  for blip in blips {
    state, seen := session.leash[blip.obj]
    if !seen {
      continue
    }
    name, _ := read_mover_name(session, blip.obj)
    units, known := leash_slack(state, blip.pos)
    slack := known ? fmt.tprintf("%.0f u left", units) : "no anchor"
    home := state.home_source == .Unknown ? "home unknown" : fmt.tprintf("home %s", state.home_source == .Returned ? "exact" : "estimated")
    fmt.printfln(
      "    %-18s %s  %s%s%s",
      name == "" ? "?" : name,
      slack,
      home,
      state.have_damage ? ", engaged" : "",
      state.returning ? ", RETURNING" : "",
    )
  }
}

// `hold` / `hold on|off|toggle` - the pull-geometry readout and its radar overlay.
//
// The numeric form of the whole question "how many can I hold and where do I stand": see the hold section
// of leash.odin for why standing in one place is the answer and why the place moves. A readout with no
// side effects, like `leash`; deliberately not another census, because `aggro` already counts the train
// and `leash` already reports each member's slack and anchor confidence.
cli_hold :: proc(session: ^Session, args: []string) {
  if len(args) > 0 {
    was := session.layout.hold_on
    switch args[0] {
    case "on":
      session.layout.hold_on = true
    case "off":
      session.layout.hold_on = false
    case "toggle":
      session.layout.hold_on = !session.layout.hold_on
    case:
      fmt.eprintln("usage: hold [on|off|toggle]   (no argument prints the readout)")
      return
    }
    farm_toggle_save(session)
    if !session.layout.hold_on && was {
      clear(&session.spawn_memory)
      clear(&session.spawn_store_pos)
      clear(&session.gather_cache)
      session.spawn_memory_bound = false
    }
    if session.layout.hold_on {
      fmt.println("hold overlay ON - the region you can stand in while keeping the train, plus learned spawn ground.")
      if !leash_offsets_ready(session) {
        fmt.eprintln("  ! inert: needs iddest_off/objid_off/destpos_off/hp_off/pos_off. fix: 'setup <name>'")
      }
    } else {
      fmt.println("hold overlay OFF - remembered spawn ground dropped (it re-learns as you walk).")
    }
    return
  }
  if !session.attached {
    fmt.eprintln("hold: not attached.")
    return
  }
  if !leash_offsets_ready(session) {
    fmt.eprintln("hold: needs iddest_off/objid_off/destpos_off/hp_off/pos_off - run 'setup <name>'.")
    return
  }
  if !leash_wanted(session) {
    fmt.println("hold: the anchor tracker is idle (it samples while 'hold on' or 'mobtint leash' is set, or the radar is open).")
  }
  sol, cons, dropped, blips, ppos, ok := hold_census(session)
  if !ok {
    fmt.eprintln("hold: could not read the world/player anchors.")
    return
  }
  if !sol.known {
    fmt.println("  nothing is chasing you with a known anchor yet, so there is no region to hold.")
    fmt.printfln("  the shape of it when there is: stay within %.0f of each monster's spawn (%.0f flying) AND %.0f of where it was last hit.", LEASH_HOME_GROUND, LEASH_HOME_FLYING, LEASH_RETURN_TO_BEGIN)
    return
  }
  fmt.printfln("  holding %d monster(s); %.0f units of room from where you stand.", sol.held, sol.here)
  offset := engine.dist_horizontal(ppos, sol.center)
  fmt.printfln("  best spot is %.0f units away (%.0f, %.0f) with %.0f units of room there.", offset, sol.center[0], sol.center[2], sol.slack)
  if sol.limiter != 0 {
    name, _ := read_mover_name(session, sol.limiter)
    which := sol.limiter_kind == .Spawn ? "its spawn tether" : "where it was last hit"
    fmt.printfln("  the limit is %s - %s. Everyone else has more room than that.", name == "" ? "?" : name, which)
  }
  for obj in dropped {
    name, _ := read_mover_name(session, obj)
    fmt.printfln("  ! %s cannot be kept with the rest - no single spot holds them all.", name == "" ? "?" : name)
  }
  exact := 0
  for c in cons {
    if c.exact {
      exact += 1
    }
  }
  fmt.printfln("  %d of %d limits are measured, the rest estimated from where a monster was seen resting (+-%.0f).", exact, len(cons), LEASH_WANDER_GROUND)

  // What is safe to grab next. The ordering that actually maximises a pull: adding a monster whose tag
  // point sits outside the region shrinks it for everybody, and past a point makes it unholdable.
  listed := 0
  for blip in blips {
    if blip.kind != .Monster && blip.kind != .Unclassified || blip.aggro {
      continue
    }
    if engine.dist_horizontal(ppos, blip.pos) > LEASH_RETURN_TO_BEGIN {
      continue
    }
    state, seen := session.leash[blip.obj]
    home_known := seen && state.home_source != .Unknown
    after, verdict := hold_add_verdict(sol, blip.pos, state.home, home_known, seen && state.flying)
    if verdict == .Free {
      continue // the quiet ones are the ones you can just take
    }
    if listed == 0 {
      fmt.println("  what it would cost to add one more:")
    }
    name, _ := read_mover_name(session, blip.obj)
    if verdict == .Breaks {
      fmt.printfln("    %-18s WOULD BREAK the pile from that spot", name == "" ? "?" : name)
    } else {
      fmt.printfln("    %-18s costs room: %.0f left instead of %.0f", name == "" ? "?" : name, after, sol.slack)
    }
    listed += 1
    if listed >= 8 {
      break
    }
  }
  if listed == 0 {
    fmt.println("  every idle monster within reach can be added for free.")
  }
}

// `gather` / `gather clear` - where on this map to stand to reach the most monsters.
//
// Ranks candidate standing spots over the spawn ground learned while the hold overlay has been on. Two
// numbers per spot and they mean different things: `live` is monsters alive right now whose home is in
// reach - the count you can act on - while `ground` is remembered 30-unit spawn CELLS, which measures the
// spot rather than the moment. See the gather section of leash.odin for why territory cannot be turned
// into a monster count: respawn positions are re-randomised inside the whole spawn region every death.
cli_gather :: proc(session: ^Session, args: []string) {
  if len(args) > 0 && args[0] == "clear" {
    clear(&session.spawn_memory)
    clear(&session.spawn_store_pos)
    clear(&session.gather_cache)
    session.spawn_memory_bound = false
    session.gather_at = 0
    fmt.println("gather: remembered spawn ground cleared (it re-learns as you walk).")
    return
  }
  if len(args) > 0 {
    fmt.eprintln("usage: gather [clear]")
    return
  }
  if !session.attached {
    fmt.eprintln("gather: not attached.")
    return
  }
  if !session.layout.hold_on {
    fmt.eprintln("gather: no spawn ground is being learned - 'hold on' first, then walk the area you want ranked.")
    return
  }
  where_at := "no map bound yet"
  if session.spawn_memory_bound {
    where_at = session.spawn_memory_map_ok \
      ? fmt.tprintf("map %d", session.spawn_memory_map) \
      : fmt.tprintf("world 0x%X", session.spawn_memory_world)
  }
  fmt.printfln("  %d spawn cell(s) remembered on %s, within %.0f units of you.", len(session.spawn_memory), where_at, GATHER_WINDOW)
  if len(session.spawn_memory) == 0 {
    fmt.println("  nothing learned yet: a monster has to be seen standing still for a couple of seconds.")
    return
  }
  world, player, ppos, ok := tc_resolve_anchors(session)
  if !ok {
    fmt.eprintln("gather: could not read the world/player anchors.")
    return
  }
  propbase, player_ai := radar_prop_ctx(session, player)
  blips := make([dynamic]Radar_Blip, context.temp_allocator)
  radar_gather_movers(session, world, player, propbase, player_ai, ppos[0], ppos[2], HOLD_STORE_RADIUS, &blips, nil, nil, 0)
  anchors := gather_window_anchors(session, ppos)
  gather_sites(anchors, gather_live_anchors(session, blips[:]), GATHER_WANT, &session.gather_cache)
  session.gather_at = time.now()._nsec
  if len(session.gather_cache) == 0 {
    fmt.println("  no spot reaches any of it, which should be impossible - report this.")
    return
  }
  fmt.printfln("  best standing spots (a %.0f-unit reach, which is one tag each with no re-hitting):", LEASH_RETURN_TO_BEGIN)
  for site, i in session.gather_cache {
    away := engine.dist_horizontal(ppos, site.pos)
    fmt.printfln(
      "    %d. (%.0f, %.0f)  %3d live  %3d ground  %.0f u room  -  %.0f units %s of you",
      i + 1,
      site.pos[0],
      site.pos[2],
      site.live,
      site.ground,
      site.slack,
      away,
      compass_bearing(ppos, site.pos),
    )
  }
  fmt.printfln("  re-tagging the pile (an AOE) re-centres every %.0f circle on you, which raises the ceiling to %.0f from each spawn.", LEASH_RETURN_TO_BEGIN, LEASH_HOME_GROUND)
  fmt.println("  'live' is what you could pull now; 'ground' is remembered spawn territory, not a monster count.")
}

// Rough compass bearing from a to b, for readouts where a number of degrees would be worse. North-up
// like the radar: +z is north, +x is east.
compass_bearing :: proc(from, to: [3]f32) -> string {
  dx, dz := to[0] - from[0], to[2] - from[2]
  if abs(dx) < 0.001 && abs(dz) < 0.001 {
    return "right here"
  }
  // 8-point rose: pick the axis that dominates, then add the secondary when they are comparable.
  north_south := dz >= 0 ? "north" : "south"
  east_west := dx >= 0 ? "east" : "west"
  switch {
  case abs(dz) > abs(dx) * 2.414:
    return north_south
  case abs(dx) > abs(dz) * 2.414:
    return east_west
  case:
    return fmt.tprintf("%s-%s", north_south, east_west)
  }
}

// ===========================================================================
// Terrain hillshade relief (display-only radar backdrop). See the HILL_* constants for the design note.
// ===========================================================================

Hill_Cell :: struct {
  rect: rl.Rectangle,
  col:  rl.Color,
}

// View-keyed cache guard shared by the two static-terrain layers (hillshade + no-walk). Terrain does not
// move, so both keep their built cell lists until the camera, the zoom or the window size changes - a
// still view costs only the rect draws. One struct per layer instead of five parallel locals each.
Terrain_Layer_Cache :: struct {
  cam:   [2]f32,
  scale: f32,
  fw:    f32,
  fh:    f32,
  valid: bool,
}

terrain_layer_stale :: proc(c: Terrain_Layer_Cache, cam: [2]f32, scale, fw, fh: f32) -> bool {
  return !c.valid || c.cam != cam || c.scale != scale || c.fw != fw || c.fh != fh
}

terrain_layer_mark :: proc(c: ^Terrain_Layer_Cache, cam: [2]f32, scale, fw, fh: f32) {
  c^ = Terrain_Layer_Cache{cam = cam, scale = scale, fw = fw, fh = fh, valid = true}
}

// Grey for one hillshade cell from its terrain slope (gx,gz = dHeight/dWorld). Directional-derivative
// shading: flat -> HILL_BASE; a slope rising toward the light brightens, away darkens. Colourless (a
// faint cool tint matching the background). zexag exaggerates the vertical relief; light_deg is the
// compass bearing (deg CW from north/+z) the light comes FROM. North-up projection (see radar_w2s), so
// +z is screen-up: at 0deg the light is from the top, keeping the default NW light in the upper-left.
radar_hillshade_color :: proc(gx, gz, zexag, light_deg: f32) -> rl.Color {
  th := math.to_radians(light_deg)
  lx := math.sin(th) // horizontal light dir (north-up screen): +z (north) at 0deg -> up, +x (east) at 90deg -> right
  lz := math.cos(th)
  s := -(gx * lx + gz * lz) * zexag // > 0 = the surface faces the light
  s = clamp(s, -1, 1)
  lum := clamp(f32(HILL_BASE) + f32(HILL_SPAN) * s, 0, 255)
  return rl.Color{u8(lum * 0.86), u8(lum * 0.93), u8(lum), 255}
}

// Resolve the landscape grid once for a whole overlay rebuild: the CLandscape* array, its tile
// dimensions and the map's meters-per-unit. ok=false = terrain offsets unpinned / world not resolved /
// implausible dimensions, i.e. "there is no terrain to draw" - both terrain layers just draw nothing.
terrain_grid_ctx :: proc(session: ^Session, world: uintptr) -> (arr: uintptr, lw, lh: int, mpu: f32, ok: bool) {
  handle := session.proc_info.handle
  pt := session.ptr_size == 4 ? engine.Value_Type.U32 : engine.Value_Type.U64
  L := session.layout
  if world == 0 || L.land_off == 0 || L.landwidth_off == 0 || L.hmap_off == 0 {
    return
  }
  lw = int(read_i32_at(handle, world + uintptr(L.landwidth_off)))
  lh = int(read_i32_at(handle, world + uintptr(L.landwidth_off + 4)))
  if lw <= 0 || lh <= 0 || lw > 256 || lh > 256 {
    return 0, 0, 0, 0, false
  }
  arr = read_ptr_at(handle, world + uintptr(L.land_off), pt) // m_apLand (CLandscape**)
  if !is_heap_ptr(session, arr) {
    return 0, 0, 0, 0, false
  }
  return arr, lw, lh, f32(world_mpu(session, world)), true
}

// Load (and cache for this rebuild) a landscape tile's 129x129 heightmap floats in one bulk read.
// Returns nil for an unloaded/unreadable tile (cached as nil so we don't re-probe it every sample).
hill_tile_hmap :: proc(session: ^Session, arr: uintptr, tile: int, cache: ^map[int][]f32) -> []f32 {
  if h, ok := cache[tile]; ok {
    return h
  }
  handle := session.proc_info.handle
  ps := session.ptr_size
  pt := ps == 4 ? engine.Value_Type.U32 : engine.Value_Type.U64
  L := session.layout
  pland := read_ptr_at(handle, arr + uintptr(tile * ps), pt)
  if !is_heap_ptr(session, pland) {
    cache[tile] = nil
    return nil
  }
  hmap := read_ptr_at(handle, pland + uintptr(L.hmap_off), pt) // m_pHeightMap (float*)
  if !is_heap_ptr(session, hmap) {
    cache[tile] = nil
    return nil
  }
  buf := make([]f32, HMAP_STRIDE * HMAP_STRIDE, context.temp_allocator)
  n, ok := engine.read_into(handle, hmap, slice.to_bytes(buf))
  if !ok || n < uint(len(buf) * 4) {
    cache[tile] = nil
    return nil
  }
  cache[tile] = buf
  return buf
}

// Decoded terrain attribute + height at an integer heightmap cell (global grid coords gx,gz), resolving
// which tile owns it. ok=false = off-world / unloaded. The bulk-read building block under both the
// hillshade's bilinear sampler (height only) and the no-walk overlay (attribute only); it mirrors the
// per-cell math in world_attr_at, minus the per-sample pointer walk.
hill_corner :: proc(session: ^Session, arr: uintptr, land_width, land_height, gx, gz: int, cache: ^map[int][]f32) -> (attr: int, h: f32, ok: bool) {
  if gx < 0 || gz < 0 || gx >= land_width * MAP_SIZE || gz >= land_height * MAP_SIZE {
    return 0, 0, false
  }
  m_x := gx / MAP_SIZE
  m_z := gz / MAP_SIZE
  tile := m_x + m_z * land_width
  if tile < 0 || tile >= land_width * land_height {
    return 0, 0, false
  }
  hm := hill_tile_hmap(session, arr, tile, cache)
  if hm == nil {
    return 0, 0, false
  }
  cell := (gx - m_x * MAP_SIZE) + (gz - m_z * MAP_SIZE) * HMAP_STRIDE
  if cell < 0 || cell >= len(hm) {
    return 0, 0, false
  }
  a, height := decode_hgt(hm[cell])
  return a, height, true
}

// BILINEAR decoded terrain height at world (wx,wz) via the cached tile heightmaps - blends the 4
// surrounding mpu-spaced corners so the relief is smooth between samples instead of stair-stepped.
// ok=false when the primary (containing) corner is off-world / unloaded; far corners clamp to it at
// the loaded-terrain edge.
hill_sample :: proc(session: ^Session, arr: uintptr, land_width, land_height: int, mpu, wx, wz: f32, cache: ^map[int][]f32) -> (h: f32, ok: bool) {
  ux := wx / mpu
  uz := wz / mpu
  if ux < 0 || uz < 0 || ux >= f32(land_width * MAP_SIZE) || uz >= f32(land_height * MAP_SIZE) {
    return 0, false
  }
  ix := int(ux)
  iz := int(uz)
  fx := ux - f32(ix)
  fz := uz - f32(iz)
  _, h00, ok00 := hill_corner(session, arr, land_width, land_height, ix, iz, cache)
  if !ok00 {
    return 0, false
  }
  _, h10, ok10 := hill_corner(session, arr, land_width, land_height, ix + 1, iz, cache)
  _, h01, ok01 := hill_corner(session, arr, land_width, land_height, ix, iz + 1, cache)
  _, h11, ok11 := hill_corner(session, arr, land_width, land_height, ix + 1, iz + 1, cache)
  if !ok10 {h10 = h00}
  if !ok01 {h01 = h00}
  if !ok11 {h11 = h00}
  a := h00 + (h10 - h00) * fx
  b := h01 + (h11 - h01) * fx
  return a + (b - a) * fz, true
}

// Build the hillshade cell list for the current view. Called in the radar's LOCKED phase (it reads game
// memory). Samples the visible world rect on a grid (>= one heightmap cell, coarsened when zoomed out),
// computes each cell's slope by central differences, and emits a precomputed screen rect + grey. Each
// visible tile's heightmap is bulk-read once into a temp cache, so a rebuild costs a handful of reads.
radar_gather_hillshade :: proc(session: ^Session, world: uintptr, cam: [2]f32, scale: f32, center: rl.Vector2, fw, fh, zexag, light_deg: f32, out: ^[dynamic]Hill_Cell) {
  clear(out)
  arr, lw, lh, mpu, gok := terrain_grid_ctx(session, world)
  if !gok {
    return
  }

  // draw-cell world-size: keep cells ~HILL_CELL_PX on screen at EVERY zoom (the bilinear sampler below
  // fills in detail between the coarser mpu-spaced heightmap samples, so sub-mpu cells are meaningful -
  // this is what makes the relief smooth instead of stair-stepping to the 4-unit grid when zoomed in).
  d := f32(HILL_CELL_PX) / scale
  // visible world rect ([0,0]..[fw, fh] - the map owns the whole window); pad one cell for edge
  // gradients and snap the origin to a multiple of d so cells don't shimmer as the view pans.
  vw := fw
  c0 := radar_s2w(cam, scale, center, 0, 0)
  c1 := radar_s2w(cam, scale, center, vw, fh)
  minx := math.floor(min(c0[0], c1[0]) / d) * d - d
  minz := math.floor(min(c0[1], c1[1]) / d) * d - d
  maxx := max(c0[0], c1[0]) + d
  maxz := max(c0[1], c1[1]) + d
  cols := int((maxx - minx) / d) + 2
  rows := int((maxz - minz) / d) + 2
  // extreme zoom-out guard: coarsen d so the grid never exceeds HILL_MAX_DIM per side.
  if cols > HILL_MAX_DIM || rows > HILL_MAX_DIM {
    k := f32(max(cols, rows)) / f32(HILL_MAX_DIM)
    d *= k
    cols = int((maxx - minx) / d) + 2
    rows = int((maxz - minz) / d) + 2
  }
  // gradient stencil: at least one heightmap cell (mpu) wide so central differences straddle real
  // samples and the shading stays smooth - a sub-cell stencil would trace the bilinear grid's creases.
  gstep := max(d, mpu)

  tiles := make(map[int][]f32, 32, context.temp_allocator) // per-rebuild tile-heightmap cache
  half := d * 0.5
  for iz in 0 ..< rows {
    wz := minz + f32(iz) * d
    for ix in 0 ..< cols {
      wx := minx + f32(ix) * d
      hc, cok := hill_sample(session, arr, lw, lh, mpu, wx, wz, &tiles)
      if !cok {
        continue // no terrain here -> leave the background showing (reads as void/water)
      }
      hxp, ok1 := hill_sample(session, arr, lw, lh, mpu, wx + gstep, wz, &tiles)
      hxm, ok2 := hill_sample(session, arr, lw, lh, mpu, wx - gstep, wz, &tiles)
      hzp, ok3 := hill_sample(session, arr, lw, lh, mpu, wx, wz + gstep, &tiles)
      hzm, ok4 := hill_sample(session, arr, lw, lh, mpu, wx, wz - gstep, &tiles)
      if !ok1 {hxp = hc} // fall back to the centre height at the world edge (partial gradient)
      if !ok2 {hxm = hc}
      if !ok3 {hzp = hc}
      if !ok4 {hzm = hc}
      gx := (hxp - hxm) / (2 * gstep)
      gz := (hzp - hzm) / (2 * gstep)
      col := radar_hillshade_color(gx, gz, zexag, light_deg)
      p0 := radar_w2s(cam, scale, center, wx - half, wz - half)
      p1 := radar_w2s(cam, scale, center, wx + half, wz + half)
      // +1px on the far edges so adjacent cells overlap (no single-pixel seams between them). Build from
      // the min corner + abs size so the north-up projection's flipped z can't yield a negative-height
      // rect (raylib draws nothing for those - which is what blanked the whole relief).
      append(out, Hill_Cell{rl.Rectangle{min(p0.x, p1.x), min(p0.y, p1.y), abs(p1.x - p0.x) + 1, abs(p1.y - p0.y) + 1}, col})
    }
  }
}

// ===========================================================================
// Terrain no-walk overlay (display-only). See the NOWALK_* constants for the design note.
// ===========================================================================

// One painted blocked cell. Screen rect precomputed at gather time, like Hill_Cell.
Nowalk_Cell :: struct {
  rect: rl.Rectangle,
  col:  rl.Color,
}

// Hazard colour per blocked attribute. Warm hues only - the map's cool greys are terrain, and blue/green
// are already spoken for by fences and density. NOFLY is deliberately absent: a walker ignores it.
radar_nowalk_color :: proc(attr: int) -> rl.Color {
  switch attr {
  case HATTR_NOWALK:
    return rl.Color{224, 148, 46, NOWALK_A} // fly-only ground: you jam here, but it is not a wall
  case HATTR_NOMOVE:
    return rl.Color{214, 68, 62, NOWALK_A} // solid wall (the invisible-collision band around cliffs)
  case HATTR_DIE:
    return rl.Color{206, 46, 148, NOWALK_A} // instant-death cell - loudest colour on the map
  }
  return rl.Color{0, 0, 0, 0}
}

// Build the no-walk cell list for the current view. Called in the radar's LOCKED phase (it reads game
// memory) and cached by view like the hillshade. Walks the attribute grid itself, one sample per game
// cell, so a painted square IS a cell of the grid the reach raycast reads; zoomed far out the step
// coarsens (and the squares grow to match) so one rebuild stays bounded.
radar_gather_nowalk :: proc(session: ^Session, world: uintptr, cam: [2]f32, scale: f32, center: rl.Vector2, fw, fh: f32, out: ^[dynamic]Nowalk_Cell) {
  clear(out)
  arr, lw, lh, mpu, gok := terrain_grid_ctx(session, world)
  if !gok || mpu <= 0 {
    return
  }
  // Visible world rect -> inclusive cell range, padded a cell so a partially-visible edge cell still
  // paints. The map owns the whole window, so the rect is just the two screen corners unprojected.
  c0 := radar_s2w(cam, scale, center, 0, 0)
  c1 := radar_s2w(cam, scale, center, fw, fh)
  gx0 := int(math.floor(min(c0[0], c1[0]) / mpu)) - 1
  gz0 := int(math.floor(min(c0[1], c1[1]) / mpu)) - 1
  gx1 := int(math.floor(max(c0[0], c1[0]) / mpu)) + 1
  gz1 := int(math.floor(max(c0[1], c1[1]) / mpu)) + 1
  step := 1
  if cols, rows := gx1 - gx0 + 1, gz1 - gz0 + 1; cols > NOWALK_MAX_DIM || rows > NOWALK_MAX_DIM {
    step = (max(cols, rows) + NOWALK_MAX_DIM - 1) / NOWALK_MAX_DIM // sample every Nth cell, draw N-wide
  }
  d := mpu * f32(step)

  tiles := make(map[int][]f32, 32, context.temp_allocator) // per-rebuild tile-heightmap cache (bulk reads)
  for gz := gz0; gz <= gz1; gz += step {
    for gx := gx0; gx <= gx1; gx += step {
      attr, _, ok := hill_corner(session, arr, lw, lh, gx, gz, &tiles)
      if !ok || !hattr_blocks_walk(attr) {
        continue // off-world / unloaded / walkable -> nothing to paint
      }
      // Cell (gx,gz) governs the world square [gx*mpu, (gx+1)*mpu) - see world_attr_at's floor math.
      p0 := radar_w2s(cam, scale, center, f32(gx) * mpu, f32(gz) * mpu)
      p1 := radar_w2s(cam, scale, center, f32(gx) * mpu + d, f32(gz) * mpu + d)
      // Min corner + abs size (north-up flips z, and a negative-height rect draws nothing), +1px on the
      // far edges so neighbouring cells merge into one wall instead of showing seams between them.
      append(
        out,
        Nowalk_Cell {
          rl.Rectangle{min(p0.x, p1.x), min(p0.y, p1.y), abs(p1.x - p0.x) + 1, abs(p1.y - p0.y) + 1},
          radar_nowalk_color(attr),
        },
      )
    }
  }
}

// Resolve the MoverProp array base + the local player's own species AI, for radar classification.
// propbase = [base+propmover_rva] (0 when the AI gate isn't configured -> everything Unclassified).
// player_ai is the local player's GetProp()->dwAI, read live so other players (same AI) are flagged
// without a build-specific constant; forced to 0xFFFFFFFF (players not flagged) when it can't be read
// or would collide with a monster/pet/egg/NPC class (so those crowds can never be mislabelled players).
radar_prop_ctx :: proc(session: ^Session, player: uintptr) -> (propbase: uintptr, player_ai: u32) {
  player_ai = 0xFFFFFFFF
  if !prop_gate_ready(session) {
    return
  }
  handle := session.proc_info.handle
  pt := engine.Value_Type.U32
  if pb, ok := engine.read_value(handle, session.proc_info.base + session.layout.propmover_rva, pt); ok {
    propbase = uintptr(engine.value_as_u64(pt, pb))
  }
  if propbase == 0 || player == 0 {
    propbase = 0
    return
  }
  ai := species_ai(session, propbase, player)
  if ai != 0xFFFFFFFF && ai != AII_MONSTER && ai != AII_PET && ai != AII_EGG && ai != AII_NONE {
    player_ai = ai
  }
  return
}

// Reachability pass for the radar: flag which nearby monster blips are blocked (terrain grid + object
// OBBs) using the SAME compute_reach the target picker's gate consults, so a dot fades exactly when the
// picker would consider it unreachable. Bounded for the 30fps loop - only the nearest REACH_VIS_MAX
// monsters within REACH_VIS_R are tested (far mobs aren't actionable and the terrain raycast reads
// per-cell). Players/others are never tested. Runs under exec_mutex (reads game memory).
radar_reach_pass :: proc(session: ^Session, world: uintptr, ppos: [3]f32, mobs: []Radar_Blip) {
  tracy.ZoneN("Reach_Pass")
  if world == 0 {
    return
  }
  Reach_Idx :: struct {
    i: int,
    d: f32,
  }
  cand := make([dynamic]Reach_Idx, context.temp_allocator)
  for m, i in mobs {
    if m.kind != .Monster && m.kind != .Unclassified {
      continue
    }
    if !m.name_match {
      continue // filtered-out mob (not a target) - don't spend a raycast fading a dot we already dimmed
    }
    d := engine.dist_horizontal(m.pos, ppos)
    if d > REACH_VIS_R {
      continue
    }
    append(&cand, Reach_Idx{i, d})
  }
  slice.sort_by(cand[:], proc(a, b: Reach_Idx) -> bool {return a.d < b.d})
  n := min(len(cand), REACH_VIS_MAX)
  for k in 0 ..< n {
    m := &mobs[cand[k].i]
    res := compute_reach(session, world, ppos[0], ppos[1], ppos[2], m.pos[0], m.pos[2], allow_async = true)
    m.reach_tested = true
    m.reachable = res.status == .Clear
  }
}

// Which tool owns the map's mouse and keyboard this frame. Exactly one at a time, which is why it is an
// enum and not a bool per mode: these used to be two booleans that each toggle site had to remember to
// cross-clear, and "plain view" was spelled `!edit && !inspect` - a phrase that has to be extended by
// hand every time a mode is added, in every place it appears.
Radar_Mode :: enum {
  View, // click to target, shift-click to walk, right-drag to paint a sweep lane
  Fence, // draw the geo-fence (E)
  Inspect, // read-only obstacle identification (I)
  Waypoint, // place and order route flags (W)
}

// Radar editor tool. The three draw tools map 1:1 to Fence_Kind; Eraser deletes the shape under the cursor.
Radar_Tool :: enum {
  Circle,
  Rect,
  Polygon,
  Eraser,
}

// The handful of giants the game ships WITHOUT the "Giant" prefix. There's no cheap per-mover "is giant"
// flag to read, so - since it's only these few - we special-case them by name alongside the prefix test.
GIANT_NAME_EXCEPTIONS :: []string {
  "General Chimeradon",
  "General Bearnerky",
  "Great Chef Muffrin",
  "Queen Popcrank",
  "Boss Cardpuppet",
}

// True if a mover name marks a giant: either the "Giant" prefix, or one of the prefix-less exceptions
// above. Case-insensitive (the client's names are ASCII), matching name_has_prefix_fold.
is_giant_name :: proc(nm: string) -> bool {
  if name_has_prefix_fold(nm, "Giant") {
    return true
  }
  for ex in GIANT_NAME_EXCEPTIONS {
    if strings.equal_fold(nm, ex) {
      return true
    }
  }
  return false
}

// Case-insensitive prefix test (for the map-wide "Giant *" giant scan; the client's names are ASCII).
name_has_prefix_fold :: proc(s, prefix: string) -> bool {
  return len(s) >= len(prefix) && strings.equal_fold(s[:len(prefix)], prefix)
}

// TTL-cached mover-name read (see Radar_Name_Entry). Bounds the per-frame RPM cost of the filter coloring:
// a mob's name is stable, so we re-read it at most every RADAR_NAME_TTL_NS. Cloned names are owned by the
// cache and freed on eviction (here) and when the radar closes (radar_name_cache_free).
radar_name_cached :: proc(cache: ^map[uintptr]Radar_Name_Entry, session: ^Session, obj: uintptr, now: i64) -> (string, bool) {
  if e, ok := cache^[obj]; ok && now - e.at < RADAR_NAME_TTL_NS {
    return e.name, e.name != ""
  }
  nm, ok := read_mover_name(session, obj)
  if old, had := cache^[obj]; had && len(old.name) > 0 {
    delete(old.name) // replace the stale clone (only real clones are heap-owned)
  }
  clone: string // "" (a nil literal) for a miss - never a heap alloc, so teardown never frees a non-heap ptr
  if ok && len(nm) > 0 {
    clone = strings.clone(nm)
  }
  cache^[obj] = Radar_Name_Entry{name = clone, at = now}
  return clone, clone != ""
}

// Free every cloned name in a radar name cache and the map itself (radar-window teardown).
radar_name_cache_free :: proc(cache: ^map[uintptr]Radar_Name_Entry) {
  for _, e in cache {
    if len(e.name) > 0 {
      delete(e.name)
    }
  }
  delete(cache^)
}

// Gather live movers from the player's tile + neighbours' m_apObject[OT_MOVER] arrays, within `radius`
// of (px,pz). Camera-independent and cheap (movers per tile are few). Each is classified (monster /
// player / other) via its species AI: <propbase> is the resolved MoverProp array base (0 => everything
// Unclassified) and <player_ai> the local player's species AI (0xFFFFFFFF => don't flag players). The
// <player> object itself is skipped (it's drawn separately as the white arrow). Appends Radar_Blips.
// <keep_corpses> keeps dead-but-not-despawned monsters in the output (flagged .dead) instead of dropping
// them. Only the death watch wants that - it is the alive -> dead TRANSITION that tells it something was
// killed - and every other caller keeps the default, so nothing else sees a corpse.
radar_gather_movers :: proc(session: ^Session, world, player: uintptr, propbase: uintptr, player_ai: u32, px, pz, radius: f32, out: ^[dynamic]Radar_Blip, filter: []string, name_cache: ^map[uintptr]Radar_Name_Entry, now: i64, keep_corpses := false) {
  tracy.ZoneN("Gather_Movers")
  handle := session.proc_info.handle
  base := session.proc_info.base
  mod_end := base + uintptr(session.proc_info.module_size)
  pt := engine.Value_Type.U32
  L := session.layout
  if L.landobj_off == 0 || L.land_off == 0 || L.landwidth_off == 0 {
    return
  }
  mpu := f32(world_mpu(session, world))
  land_width := read_i32_at(handle, world + uintptr(L.landwidth_off))
  land_height := read_i32_at(handle, world + uintptr(L.landwidth_off + 4))
  arr := read_ptr_at(handle, world + uintptr(L.land_off), pt)
  if !is_heap_ptr(session, arr) || land_width <= 0 || land_height <= 0 {
    return
  }
  // Aggro highlight input (priority-ladder rung 1): our own OBJID, resolved once per gather. A mob whose
  // m_idDest equals it is coming for us. 0 = offsets unpinned -> nothing is flagged and the map looks
  // exactly as it did before. One extra 4-byte read per drawn mover.
  my_objid: u32 = 0
  if L.objid_off != 0 && L.iddest_off != 0 && player != 0 {
    if v, ok := engine.read_value(handle, player + uintptr(L.objid_off), .U32); ok {
      my_objid = u32(engine.value_as_u64(.U32, v))
    }
  }
  r2 := radius * radius
  m_x := int(px / mpu) / MAP_SIZE
  m_z := int(pz / mpu) / MAP_SIZE
  for tz := m_z - 1; tz <= m_z + 1; tz += 1 {
    for tx := m_x - 1; tx <= m_x + 1; tx += 1 {
      if tx < 0 || tz < 0 || tx >= int(land_width) || tz >= int(land_height) {
        continue
      }
      pland := read_ptr_at(handle, arr + uintptr((tx + tz * int(land_width)) * session.ptr_size), pt)
      if !is_heap_ptr(session, pland) {
        continue
      }
      arrp := read_ptr_at(handle, pland + uintptr(L.landobj_off + OT_MOVER_IDX * 4), pt)
      if !is_heap_ptr(session, arrp) {
        continue
      }
      cnt := read_i32_at(handle, pland + uintptr(L.landobj_off + LANDOBJ_MAX_ARRAY * 4 + OT_MOVER_IDX * 4))
      if cnt <= 0 || cnt > 200000 {
        continue
      }
      ab := make([]byte, int(cnt) * 4, context.temp_allocator)
      rn, _ := engine.read_into(handle, arrp, ab)
      for k in 0 ..< int(rn) / 4 {
        obj := uintptr(rd_u32le(ab, k * 4))
        if obj < 0x10000 {
          continue
        }
        if obj == player {
          continue // our own object is drawn separately (the white facing arrow)
        }
        vt := read_ptr_at(handle, obj, pt)
        if vt < base || vt >= mod_end {
          continue // not a live CObj
        }
        pos, ok := engine.read_vec3(handle, obj + uintptr(L.pos_off))
        if !ok {
          continue
        }
        dx := pos[0] - px
        dz := pos[2] - pz
        if dx * dx + dz * dz <= r2 {
          kind := radar_classify(session, propbase, obj, player_ai)
          // Drop dead-but-not-despawned monsters immediately (currentHP <= 0) so a corpse's dot vanishes on
          // death instead of lingering through the despawn animation. Same death signal obj_is_selectable
          // uses; a failed HP read leaves it drawn. Only monsters/unclassified movers corpse this way.
          // keep_corpses inverts the drop: the blip is flagged .dead and handed to the caller instead.
          hitpoints: i64
          is_dead := false
          if (kind == .Monster || kind == .Unclassified) && L.hp_off != 0 {
            if hpv, hok := engine.read_value(handle, obj + uintptr(L.hp_off), .U32); hok {
              hitpoints = i64(i32(u32(engine.value_as_u64(.U32, hpv))))
              is_dead = hitpoints <= 0
              if is_dead && !keep_corpses {
                continue
              }
            }
          }
          blip := Radar_Blip{pos = pos, obj = obj, kind = kind, name_match = true, hitpoints = hitpoints, dead = is_dead}
          if my_objid != 0 && (kind == .Monster || kind == .Unclassified) {
            if dv, dok := engine.read_value(handle, obj + uintptr(L.iddest_off), .U32); dok {
              blip.aggro = u32(engine.value_as_u64(.U32, dv)) == my_objid
            }
          }
          // Filter coloring: with an active name filter, a monster/unclassified mover whose name doesn't
          // match is drawn dimmed (not a target). No filter -> everything stays coloured (name_match true).
          if len(filter) > 0 && (kind == .Monster || kind == .Unclassified) {
            nm, nok := radar_name_cached(name_cache, session, obj, now)
            blip.name_match = nok && name_matches(nm, filter)
          }
          if blip.kind == .Player && L.angle_off != 0 { // draw other players' facing like our own
            if a, aok := read_f32_at(handle, obj + uintptr(L.angle_off)); aok {
              blip.angle = a
              blip.has_angle = true
            }
          }
          append(out, blip)
        }
      }
    }
  }
}

// Map-wide scan for "Giant *" monsters, refilling <out> (its old cloned names are freed first). Unlike
// radar_gather_movers (a 3x3 tile window bounded by the vision radius), this walks EVERY landscape tile so
// a giant that spawns far across a large area is still found - the target picker's full-memory scan can
// target such a giant, but the tile-window radar couldn't see it. Throttled by the caller (GIANT_SCAN_NS)
// since it reads a name per mover map-wide; giants are rare + slow, so a ~1.2s refresh is plenty. Corpses
// (HP<=0) are dropped. Runs under exec_mutex (reads game memory), like the gather.
radar_scan_giants :: proc(session: ^Session, world, player: uintptr, out: ^[dynamic]Radar_Giant) {
  tracy.ZoneN("Scan_Giants")
  for g in out {
    delete(g.name)
  }
  clear(out)
  handle := session.proc_info.handle
  base := session.proc_info.base
  mod_end := base + uintptr(session.proc_info.module_size)
  pt := engine.Value_Type.U32
  L := session.layout
  if L.landobj_off == 0 || L.land_off == 0 || L.landwidth_off == 0 {
    return
  }
  land_width := read_i32_at(handle, world + uintptr(L.landwidth_off))
  land_height := read_i32_at(handle, world + uintptr(L.landwidth_off + 4))
  arr := read_ptr_at(handle, world + uintptr(L.land_off), pt)
  if !is_heap_ptr(session, arr) || land_width <= 0 || land_height <= 0 {
    return
  }
  if int(land_width) * int(land_height) > 4096 {
    return // sanity clamp: a corrupt dimension would spin the tile loop forever
  }
  for tz in 0 ..< int(land_height) {
    for tx in 0 ..< int(land_width) {
      pland := read_ptr_at(handle, arr + uintptr((tx + tz * int(land_width)) * session.ptr_size), pt)
      if !is_heap_ptr(session, pland) {
        continue
      }
      arrp := read_ptr_at(handle, pland + uintptr(L.landobj_off + OT_MOVER_IDX * 4), pt)
      if !is_heap_ptr(session, arrp) {
        continue
      }
      cnt := read_i32_at(handle, pland + uintptr(L.landobj_off + LANDOBJ_MAX_ARRAY * 4 + OT_MOVER_IDX * 4))
      if cnt <= 0 || cnt > 200000 {
        continue
      }
      ab := make([]byte, int(cnt) * 4, context.temp_allocator)
      rn, _ := engine.read_into(handle, arrp, ab)
      for k in 0 ..< int(rn) / 4 {
        obj := uintptr(rd_u32le(ab, k * 4))
        if obj < 0x10000 || obj == player {
          continue
        }
        vt := read_ptr_at(handle, obj, pt)
        if vt < base || vt >= mod_end {
          continue // not a live CObj
        }
        nm, nok := read_mover_name(session, obj)
        if !nok || !is_giant_name(nm) {
          continue
        }
        if L.hp_off != 0 { // drop corpses (HP<=0), like the gather
          if hpv, hok := engine.read_value(handle, obj + uintptr(L.hp_off), .U32); hok {
            if i32(u32(engine.value_as_u64(.U32, hpv))) <= 0 {
              continue
            }
          }
        }
        pos, pok := engine.read_vec3(handle, obj + uintptr(L.pos_off))
        if !pok {
          continue
        }
        append(out, Radar_Giant{pos = pos, obj = obj, name = strings.clone(nm)})
      }
    }
  }
}

// ===========================================================================
// World <-> screen (world-anchored, pannable, zoomable). cam = the world (x,z) at the screen center;
// scale = pixels per world unit; center = screen midpoint.
// ===========================================================================

// NORTH-UP projection: world +z (north) maps to screen-UP (negative y). The game's yaw is left-handed
// (Obj.cpp: RotationY(-m_fAngle)), so a plain +z-down mapping would mirror the world and reverse the
// on-screen turn direction (clockwise in-game -> counter-clockwise on the radar). Negating z here makes
// the radar a true top-down map: turning clockwise in-game turns the facing arrow clockwise on-screen.
radar_w2s :: proc(cam: [2]f32, scale: f32, center: rl.Vector2, wx, wz: f32) -> rl.Vector2 {
  return {center.x + (wx - cam[0]) * scale, center.y - (wz - cam[1]) * scale}
}
radar_s2w :: proc(cam: [2]f32, scale: f32, center: rl.Vector2, sx, sy: f32) -> [2]f32 {
  return {cam[0] + (sx - center.x) / scale, cam[1] - (sy - center.y) / scale}
}
// ===========================================================================
// Map overlay text + rings, drawn through ImGui instead of raylib.
//
// WHY NOT rl.DrawText / rl.DrawCircleLinesV. raylib's default font is a 10px bitmap face that reads as
// a different program's UI next to Fredoka, and its circle primitives are fixed-step polygons with no
// anti-aliasing, so a 7px hover ring comes out visibly faceted. ImGui gives us the UI font and AA
// geometry for free, and both are already on screen this frame.
//
// LAYER. The BACKGROUND draw list renders after ALL raylib content but beneath every ImGui window -
// exactly where entity labels and rings want to be (on top of the map, under a dialog). That is also
// why the world-layer rings (attack_range, density radius) deliberately stay on raylib: they are drawn
// UNDER the mob dots on purpose, and this layer would put them over.
//
// THREADING. Same rule as gui.odin: these run in the unlocked draw phase, so they take plain values,
// never session pointers.
// ===========================================================================

// One map label, in the UI font, with the near-black shadow gui_gauge uses so it stays legible over
// both dark terrain and a bright hillshade. (x,y) is the top-left, matching rl.DrawText's convention so
// the call sites keep their hand-tuned offsets.
radar_label :: proc(x, y: f32, text: cstring, col: rl.Color) {
  dl := imgui.GetBackgroundDrawList()
  c := imgui.ColorConvertFloat4ToU32({f32(col.r) / 255, f32(col.g) / 255, f32(col.b) / 255, f32(col.a) / 255})
  imgui.DrawList_AddText(dl, {x + 1, y + 1}, imgui.ColorConvertFloat4ToU32({0, 0, 0, f32(col.a) / 255 * 0.75}), text)
  imgui.DrawList_AddText(dl, {x, y}, c, text)
}

// An anti-aliased ring. num_segments 0 lets ImGui pick from CircleTessellationMaxError (gui_apply_theme
// lowers it to 0.10px), so small rings stay round instead of hexagonal.
radar_ring :: proc(p: rl.Vector2, r: f32, col: rl.Color, thickness: f32 = 1) {
  c := imgui.ColorConvertFloat4ToU32({f32(col.r) / 255, f32(col.g) / 255, f32(col.b) / 255, f32(col.a) / 255})
  imgui.DrawList_AddCircle(imgui.GetBackgroundDrawList(), {p.x, p.y}, r, c, 0, thickness)
}

// Width of a label in the UI font - the rl.MeasureText replacement for centring a pop.
radar_text_w :: proc(text: cstring) -> f32 {
  return imgui.CalcTextSize(text).x
}

// Rotate a 2D world (x,z) vector by a_rad. Result is fed back through radar_w2s (which handles the z-flip),
// so this stays a plain world-space rotation.
radar_rot2 :: proc(v: [2]f32, a_rad: f32) -> [2]f32 {
  c := math.cos(a_rad)
  s := math.sin(a_rad)
  return {v[0] * c - v[1] * s, v[0] * s + v[1] * c}
}

// Draw a facing arrow at screen point <sp> for m_fAngle <a_deg> (on-screen dir = angle+180, same
// convention as the tdbg HTML). <length> = tip distance, <half> = base half-width. Shared by the local
// player (large, white) and other-player blips (small, azure).
radar_draw_arrow :: proc(sp: rl.Vector2, a_deg, length, half: f32, col: rl.Color) {
  theta := math.to_radians(a_deg + 180)
  fx := -math.sin(theta) // screen-x component
  fz := -math.cos(theta) // screen-y component (north-up projection: +world z -> screen-up)
  tip := rl.Vector2{sp.x + fx * length, sp.y + fz * length}
  bl := rl.Vector2{sp.x + fz * half, sp.y - fx * half} // base corners (perp to the heading)
  br := rl.Vector2{sp.x - fz * half, sp.y + fx * half}
  rl.DrawTriangle(tip, bl, br, col) // fill (winding may cull; outline below always shows)
  rl.DrawTriangleLines(tip, bl, br, col)
}


// Which set is being drawn, and how loud. The editing set and a behaviour's route are the same shape
// and mean completely different things - one is what a click would move, the other is where the bot
// will walk - so they are drawn in different hues and this is the switch between them.
Waypoint_Draw :: enum {
  Editing, // radar mode W: full strength, names shown, hover highlighted
  Idle, // the editing set while you are doing something else: dimmed amber
  Route_Dim, // the behaviour's route, in the background
  Route_Bright, // the same, with the `route` toggle on: full strength and every named stop labelled
}

// The waypoint route: the path first, then a numbered flag per point. Order is the whole content of a
// waypoint set, so the drawing leads with it - the connecting line with a mid-segment arrow says which
// way round the route goes, which a scatter of numbered pins does not. Dimmed outside the editor so a
// route stays readable while farming without competing with the mob dots.
//
// A stop can also say something about ITSELF - jump at it, hold on it, belong to a named section - and
// each of those gets a mark rather than a label, because the whole reason they are on the map is to be
// readable without stopping to read.
radar_draw_waypoints :: proc(set: Waypoint_Set, style: Waypoint_Draw, hover: int, cam: [2]f32, scale: f32, center: rl.Vector2) {
  if len(set.waypoints) == 0 {
    return
  }
  editing := style == .Editing
  route := style == .Route_Dim || style == .Route_Bright
  // The name is shown when this is the set you are working on, either as the flags you are editing or
  // as the route you just turned up to look at. Otherwise an ordinal, because a name per flag is
  // clutter on a map whose job is showing monsters.
  labelled := editing || style == .Route_Bright
  alpha: u8 = 255
  switch style {
  case .Editing:
    alpha = 255
  case .Idle:
    alpha = WAYPOINT_DIM_A
  case .Route_Dim:
    alpha = ROUTE_DIM_A
  case .Route_Bright:
    alpha = 255
  }
  base_col := route ? ROUTE_COL : WAYPOINT_COL
  line_base := route ? ROUTE_LINE_COL : WAYPOINT_LINE_COL
  line_col := line_base
  line_col.a = u8(f32(line_base.a) * f32(alpha) / 255)

  // Section index by first appearance, so the colours run in route order.
  section_col :: proc(set: Waypoint_Set, section: string) -> (col: rl.Color, ok: bool) {
    if section == "" {
      return {}, false
    }
    n := 0
    seen := make([dynamic]string, 0, len(ROUTE_SECTION_COLS), context.temp_allocator)
    for point in set.waypoints {
      if point.section == "" {
        continue
      }
      known := false
      for s in seen {
        if s == point.section {
          known = true
          break
        }
      }
      if known {
        continue
      }
      if point.section == section {
        return ROUTE_SECTION_COLS[n % len(ROUTE_SECTION_COLS)], true
      }
      append(&seen, point.section)
      n += 1
    }
    return {}, false
  }

  for i in 1 ..< len(set.waypoints) {
    a := radar_w2s(cam, scale, center, set.waypoints[i - 1].position[0], set.waypoints[i - 1].position[1])
    b := radar_w2s(cam, scale, center, set.waypoints[i].position[0], set.waypoints[i].position[1])
    rl.DrawLineEx(a, b, 1.5, line_col)
    // A direction arrow at the midpoint. Skipped on a very short leg, where the head would be bigger
    // than the segment it is meant to describe.
    dx := b.x - a.x
    dy := b.y - a.y
    length := math.sqrt(dx * dx + dy * dy)
    if length >= 18 {
      ux := dx / length
      uy := dy / length
      mid := rl.Vector2{(a.x + b.x) / 2, (a.y + b.y) / 2}
      tip := rl.Vector2{mid.x + ux * 5, mid.y + uy * 5}
      rl.DrawTriangle(tip, {mid.x - ux * 3 + uy * 4, mid.y - uy * 3 - ux * 4}, {mid.x - ux * 3 - uy * 4, mid.y - uy * 3 + ux * 4}, line_col)
      rl.DrawTriangleLines(tip, {mid.x - ux * 3 + uy * 4, mid.y - uy * 3 - ux * 4}, {mid.x - ux * 3 - uy * 4, mid.y - uy * 3 + ux * 4}, line_col)
    }
  }

  for point, i in set.waypoints {
    sp := radar_w2s(cam, scale, center, point.position[0], point.position[1])
    highlighted := editing && i == hover
    col := highlighted ? WAYPOINT_SEL_COL : base_col
    // A stop in a named section takes the section's hue, so a pocket reads as a region rather than as
    // three flags that happen to be near each other. The hover highlight still wins - it is answering
    // "which one would I grab", which outranks "what is this part of".
    if !highlighted {
      if sc, ok := section_col(set, point.section); ok {
        col = sc
      }
    }
    col.a = alpha
    // The dot marks the actual world point; the pole rises from it, so the flag reads as "planted here"
    // rather than floating near here.
    rl.DrawCircleV(sp, WAYPOINT_DOT_R, col)
    top := rl.Vector2{sp.x, sp.y - WAYPOINT_POLE_PX}
    rl.DrawLineEx(sp, top, 1.5, col)
    rl.DrawTriangle(top, {top.x + WAYPOINT_FLAG_PX, top.y + 3}, {top.x, top.y + 6}, col)
    rl.DrawTriangleLines(top, {top.x + WAYPOINT_FLAG_PX, top.y + 3}, {top.x, top.y + 6}, col)
    if highlighted {
      radar_ring(sp, WAYPOINT_GRAB_PX, col, 1.5)
    }
    // A HOLD is a ring around the stop - the stop grows a bit of ground you stand on. A JUMP is a
    // chevron above the flag, pointing up, which is the one gesture that reads as "up" without a word.
    if point.dwell > 0 {
      radar_ring(sp, ROUTE_DWELL_R, col, 1.5)
    }
    if point.move == .Jump {
      apex := rl.Vector2{sp.x, top.y - 5}
      rl.DrawLineEx({apex.x - ROUTE_JUMP_PX * 0.5, apex.y + ROUTE_JUMP_PX * 0.6}, apex, 2, col)
      rl.DrawLineEx(apex, {apex.x + ROUTE_JUMP_PX * 0.5, apex.y + ROUTE_JUMP_PX * 0.6}, 2, col)
    }
    label := labelled ? fmt.ctprintf("%d %s", i + 1, waypoint_label(set, i)) : fmt.ctprintf("%d", i + 1)
    radar_label(top.x + WAYPOINT_FLAG_PX + 3, top.y - 3, label, col)
  }
}

// Fence editor draw-tag <-> (include, avoid, label). Tab cycles 0->1->2 (include+ / exclude- / avoid!).
radar_fence_tag :: proc(i: int) -> (include, avoid: bool, label: cstring) {
  switch i {
  case 1:
    return false, false, "-"
  case 2:
    return false, true, "!"
  }
  return true, false, "+"
}

// Screen half-edge vector for a unit box axis' xz projection, clamped to a min pixel length so tiny
// props stay visible. <dir> = axis (x,z) - unit for the yaw-only props Flyff places; <half> = ext*scale
// pixels; <min_half> = floor so a small rock never shrinks to a dot.
radar_axis_half :: proc(dir: [2]f32, half, min_half: f32) -> [2]f32 {
  l := math.sqrt(dir[0] * dir[0] + dir[1] * dir[1])
  h := max(half, min_half)
  if l < 1e-6 { // axis has no xz footprint (box points straight up) - draw an axis-aligned stub
    return {h, 0}
  }
  return {dir[0] / l * h, dir[1] / l * h}
}

// Filled convex quad from 4 ring-ordered screen corners. raylib culls back faces (CCW in its y-down
// space), so we check the winding once and reverse the ring if needed - otherwise a translucent fill
// silently drops out for half the box orientations.
radar_fill_quad :: proc(a, b, c, d: rl.Vector2, col: rl.Color) {
  bb, dd := b, d
  cr := (bb.x - a.x) * (c.y - a.y) - (bb.y - a.y) * (c.x - a.x)
  if cr > 0 { // wrong winding for raylib - reverse the ring (a,b,c,d -> a,d,c,b)
    bb, dd = dd, bb
  }
  rl.DrawTriangle(a, bb, c, col)
  rl.DrawTriangle(a, c, dd, col)
}

// Closed 4-segment outline through the ring-ordered corners.
radar_line_loop :: proc(a, b, c, d: rl.Vector2, th: f32, col: rl.Color) {
  rl.DrawLineEx(a, b, th, col)
  rl.DrawLineEx(b, c, th, col)
  rl.DrawLineEx(c, d, th, col)
  rl.DrawLineEx(d, a, th, col)
}

// Draw one placed-object OBB as its ORIENTED xz footprint (props are yawed about Y, so rotate the box
// by its own axes instead of drawing an AABB). Blockers get a translucent fill + bright outline;
// walk-through props (GMT_ERROR) get a faint outline only. axis[1] is world-up and irrelevant top-down.
radar_draw_obb :: proc(o: Obb, cam: [2]f32, scale: f32, center: rl.Vector2) {
  u := radar_axis_half({o.axis[0][0], o.axis[0][2]}, o.ext[0] * scale, 2.5)
  v := radar_axis_half({o.axis[2][0], o.axis[2][2]}, o.ext[2] * scale, 2.5)
  u[1] = -u[1] // north-up projection: world +z maps to screen-up, so flip the extent vectors' z too
  v[1] = -v[1]
  p := radar_w2s(cam, scale, center, o.center[0], o.center[2])
  c0 := rl.Vector2{p.x - u[0] - v[0], p.y - u[1] - v[1]}
  c1 := rl.Vector2{p.x + u[0] - v[0], p.y + u[1] - v[1]}
  c2 := rl.Vector2{p.x + u[0] + v[0], p.y + u[1] + v[1]}
  c3 := rl.Vector2{p.x - u[0] + v[0], p.y - u[1] + v[1]}
  if o.decorative {
    radar_line_loop(c0, c1, c2, c3, 1, rl.Color{130, 140, 155, 95}) // walk-through -> outline only
  } else {
    radar_fill_quad(c0, c1, c2, c3, rl.Color{155, 89, 182, 70}) // blocker fill
    radar_line_loop(c0, c1, c2, c3, 1.5, rl.Color{175, 115, 205, 205}) // + bright outline
  }
}

// Inspect mode: outline one OBB in a bright cyan highlight (distinct from the purple blocker fill and the
// red eraser hover) so it's obvious which box the identity tooltip describes. Same footprint math as
// radar_draw_obb.
radar_draw_obb_hi :: proc(o: Obb, cam: [2]f32, scale: f32, center: rl.Vector2) {
  u := radar_axis_half({o.axis[0][0], o.axis[0][2]}, o.ext[0] * scale, 2.5)
  v := radar_axis_half({o.axis[2][0], o.axis[2][2]}, o.ext[2] * scale, 2.5)
  u[1] = -u[1] // north-up projection: flip z (see radar_draw_obb)
  v[1] = -v[1]
  p := radar_w2s(cam, scale, center, o.center[0], o.center[2])
  c0 := rl.Vector2{p.x - u[0] - v[0], p.y - u[1] - v[1]}
  c1 := rl.Vector2{p.x + u[0] - v[0], p.y + u[1] - v[1]}
  c2 := rl.Vector2{p.x + u[0] + v[0], p.y + u[1] + v[1]}
  c3 := rl.Vector2{p.x - u[0] + v[0], p.y - u[1] + v[1]}
  radar_fill_quad(c0, c1, c2, c3, rl.Color{90, 220, 255, 55})
  radar_line_loop(c0, c1, c2, c3, 2.5, rl.Color{90, 220, 255, 255})
}

// How opaque one sweep node still is: 1 while un-eaten, then a linear fade to 0 over SWEEP_FADE_NS after
// the circle passed over it. Fading (rather than vanishing on the frame it's eaten) is what sells "the
// circle is erasing the paint" instead of "nodes are blinking out".
sweep_node_alpha :: proc(n: Sweep_Node, now: i64) -> f32 {
  if !n.eaten {
    return 1
  }
  if n.eaten_at == 0 {
    return 0
  }
  el := now - n.eaten_at
  if el >= SWEEP_FADE_NS {
    return 0
  }
  return 1 - f32(el) / f32(SWEEP_FADE_NS)
}

// Colour for one lane segment: red if either end was rejected by the pre-validation (drawing only -
// sweep_arm trims these), olive if either end threads under a prop silhouette, else the normal amber.
sweep_seg_color :: proc(a, b: Sweep_Node) -> rl.Color {
  if !a.valid || !b.valid {
    return PAINT_BAD
  }
  if a.soft || b.soft {
    return PAINT_SOFT
  }
  return PAINT_COL
}

// Is a segment worth two triangles? The node list runs to SWEEP_MAX_NODES and most of a long lane is off
// the map at any zoom. The margin lets a segment just past the edge still paint its swath into view.
@(private = "file")
sweep_seg_visible :: proc(a, b: rl.Vector2, fw, fh, margin: f32) -> bool {
  return(
    max(a.x, b.x) >= -margin &&
    min(a.x, b.x) <= fw + margin &&
    max(a.y, b.y) >= -margin &&
    min(a.y, b.y) <= fh + margin \
  )
}

// The offset from node <i> to the lane's left edge, in WORLD xz, MITRED against its neighbours.
//
// The first cut of this drew each segment's slab independently, prev +/- n*r to cur +/- n*r, and claimed
// those tile edge-to-edge. They only do on a perfectly straight stroke. A painted lane resamples every
// SWEEP_SAMPLE (1.5 units) while the slab is 2*attack_range wide - ten times wider than it is long - so a
// hand's worth of wobble made every slab overlap a dozen of its neighbours, and at PAINT_SWATH_A each the
// alpha stacked: the band came out as a fan of bright rotated slabs, notched on the outside of every turn.
//
// Averaging the two adjacent normals and stretching by 1/cos(theta/2) makes consecutive quads SHARE their
// edge exactly, which closes the notch. <clamped> reports that the corner was too sharp to miter (the
// exact miter runs to infinity at a hairpin) - the caller drops a round joint disc there instead, which is
// the exact join and costs nothing in an opaque pass.
@(private = "file")
sweep_node_offset :: proc(nodes: []Sweep_Node, i: int, r: f32) -> (ox, oz: f32, clamped: bool) {
  // The 2D normal (left of travel) of the segment a -> b, or ok=false for a degenerate one.
  seg_normal :: proc(ax, az, bx, bz: f32) -> (nx, nz: f32, ok: bool) {
    dx := bx - ax
    dz := bz - az
    l := math.sqrt(dx * dx + dz * dz)
    if l < 1e-5 {
      return 0, 0, false
    }
    return -dz / l, dx / l, true
  }
  in_x, in_z, has_in := f32(0), f32(0), false
  out_x, out_z, has_out := f32(0), f32(0), false
  if i > 0 {
    in_x, in_z, has_in = seg_normal(nodes[i - 1].pos[0], nodes[i - 1].pos[2], nodes[i].pos[0], nodes[i].pos[2])
  }
  if i < len(nodes) - 1 {
    out_x, out_z, has_out = seg_normal(nodes[i].pos[0], nodes[i].pos[2], nodes[i + 1].pos[0], nodes[i + 1].pos[2])
  }
  switch {
  case has_in && has_out:
    mx := in_x + out_x
    mz := in_z + out_z
    l := math.sqrt(mx * mx + mz * mz)
    if l < 1e-4 {
      return in_x * r, in_z * r, true // a 180-degree reversal has no miter at all - butt it and cap it
    }
    mx /= l
    mz /= l
    // cos(theta/2), theta being the turn: the miter has to be exactly this much longer than the half-width
    // for the two slabs to meet. Both normals are the same distance off the bisector, so either will do.
    half := mx * in_x + mz * in_z
    floor := 1 / PAINT_MITER_MAX
    if half < floor {
      return mx * r * PAINT_MITER_MAX, mz * r * PAINT_MITER_MAX, true
    }
    return mx * r / half, mz * r / half, false
  case has_in:
    return in_x * r, in_z * r, false
  case has_out:
    return out_x * r, out_z * r, false
  }
  return 0, 0, false
}

// Composite one lane's SWATH into the currently bound render texture, OPAQUE.
//
// This is the whole fix for the banding. Overlapping geometry is unavoidable - a mitred strip still folds
// over itself on the inside of a tight turn, and the joint discs sit on top of two quads by construction -
// but drawn opaque into a cleared texture, overlap is free: the same colour overwrites itself, which is
// exactly the union. One tinted blit then applies PAINT_SWATH_A once per pixel instead of once per quad.
//
// Only the FULL-ALPHA part goes in here. A node the circle has passed over fades out over SWEEP_FADE_NS,
// and a single tinted blit cannot carry a per-node alpha; those segments are at most 600ms of lane behind
// the erase front, so radar_draw_sweep draws that handful straight to the screen where the old stacking is
// invisible. Runs in the UNLOCKED phase, so <nodes> must be a snapshot (the watcher reallocs the live one).
radar_bake_sweep :: proc(nodes: []Sweep_Node, r: f32, cam: [2]f32, scale: f32, center: rl.Vector2, fw, fh: f32, now: i64) {
  if len(nodes) < 2 || r <= 0 {
    return
  }
  margin := r * scale + 16
  for i in 1 ..< len(nodes) {
    a := nodes[i - 1]
    b := nodes[i]
    if sweep_node_alpha(a, now) < 1 || sweep_node_alpha(b, now) < 1 {
      continue // mid-fade: handed to the direct pass
    }
    sa := radar_w2s(cam, scale, center, a.pos[0], a.pos[2])
    sb := radar_w2s(cam, scale, center, b.pos[0], b.pos[2])
    if !sweep_seg_visible(sa, sb, fw, fh, margin) {
      continue
    }
    col := sweep_seg_color(a, b)
    col.a = 255
    ax, az, a_clamped := sweep_node_offset(nodes, i - 1, r)
    bx, bz, b_clamped := sweep_node_offset(nodes, i, r)
    radar_fill_quad(
      radar_w2s(cam, scale, center, a.pos[0] + ax, a.pos[2] + az),
      radar_w2s(cam, scale, center, b.pos[0] + bx, b.pos[2] + bz),
      radar_w2s(cam, scale, center, b.pos[0] - bx, b.pos[2] - bz),
      radar_w2s(cam, scale, center, a.pos[0] - ax, a.pos[2] - az),
      col,
    )
    // Round joint where the corner was too sharp to miter. Drawn per SEGMENT end rather than once per
    // node so a clamped node still gets its disc when its other segment was culled off-screen.
    if a_clamped {
      rl.DrawCircleV(sa, r * scale, col)
    }
    if b_clamped {
      rl.DrawCircleV(sb, r * scale, col)
    }
  }
  // Round caps at the head (the first un-eaten node - the erase front) and the tail (the lane's end).
  head := -1
  for n, i in nodes {
    if !n.eaten {
      head = i
      break
    }
  }
  if head >= 0 {
    cap_col := PAINT_COL
    cap_col.a = 255
    rl.DrawCircleV(radar_w2s(cam, scale, center, nodes[head].pos[0], nodes[head].pos[2]), r * scale, cap_col)
    last := nodes[len(nodes) - 1]
    tail_col := sweep_seg_color(last, last)
    tail_col.a = 255
    rl.DrawCircleV(radar_w2s(cam, scale, center, last.pos[0], last.pos[2]), r * scale, tail_col)
  }
}

// The on-screen half of a lane: the fading tail of the swath, then the CENTRELINE over the whole thing so
// the route stays legible where the fill is faint.
//
// <baked> says the full-alpha swath is already in the render texture and has been blitted, so only the
// segments still fading need a fill. It is false when the texture could not be created at all, in which
// case every segment is filled here - the same overlap the bake exists to avoid, but a visible lane beats
// no lane.
radar_draw_sweep :: proc(
  nodes: []Sweep_Node,
  r: f32,
  cam: [2]f32,
  scale: f32,
  center: rl.Vector2,
  fw, fh: f32,
  now: i64,
  baked: bool,
) {
  if len(nodes) < 2 || r <= 0 {
    return
  }
  margin := r * scale + 16
  for i in 1 ..< len(nodes) {
    a := nodes[i - 1]
    b := nodes[i]
    fade := min(sweep_node_alpha(a, now), sweep_node_alpha(b, now))
    if fade <= 0 || (baked && fade >= 1) {
      continue
    }
    sa := radar_w2s(cam, scale, center, a.pos[0], a.pos[2])
    sb := radar_w2s(cam, scale, center, b.pos[0], b.pos[2])
    if !sweep_seg_visible(sa, sb, fw, fh, margin) {
      continue
    }
    col := sweep_seg_color(a, b)
    col.a = u8(f32(PAINT_SWATH_A) * fade)
    ax, az, _ := sweep_node_offset(nodes, i - 1, r)
    bx, bz, _ := sweep_node_offset(nodes, i, r)
    radar_fill_quad(
      radar_w2s(cam, scale, center, a.pos[0] + ax, a.pos[2] + az),
      radar_w2s(cam, scale, center, b.pos[0] + bx, b.pos[2] + bz),
      radar_w2s(cam, scale, center, b.pos[0] - bx, b.pos[2] - bz),
      radar_w2s(cam, scale, center, a.pos[0] - ax, a.pos[2] - az),
      col,
    )
  }
  // centreline (over the swath either way - it is thin, so its own overlap is not visible)
  for i in 1 ..< len(nodes) {
    a := nodes[i - 1]
    b := nodes[i]
    fade := min(sweep_node_alpha(a, now), sweep_node_alpha(b, now))
    if fade <= 0 {
      continue
    }
    sa := radar_w2s(cam, scale, center, a.pos[0], a.pos[2])
    sb := radar_w2s(cam, scale, center, b.pos[0], b.pos[2])
    if !sweep_seg_visible(sa, sb, fw, fh, margin) {
      continue
    }
    col := sweep_seg_color(a, b)
    col.a = u8(f32(PAINT_LINE_A) * fade)
    rl.DrawLineEx(sa, sb, PAINT_LINE_W, col)
  }
  if !baked { // the caps live in the bake; without one they still belong on the screen
    head := -1
    for n, i in nodes {
      if !n.eaten {
        head = i
        break
      }
    }
    if head >= 0 {
      cap_col := PAINT_COL
      cap_col.a = PAINT_SWATH_A
      rl.DrawCircleV(radar_w2s(cam, scale, center, nodes[head].pos[0], nodes[head].pos[2]), r * scale, cap_col)
      last := nodes[len(nodes) - 1]
      tail_col := sweep_seg_color(last, last)
      tail_col.a = PAINT_SWATH_A
      rl.DrawCircleV(radar_w2s(cam, scale, center, last.pos[0], last.pos[2]), r * scale, tail_col)
    }
  }
}

// Keep <rt> the size of the window. Returns false when the texture could not be created, which is the
// caller's cue to draw the swath straight to the screen instead (radar_draw_sweep's <baked>).
radar_ensure_render_texture :: proc(rt: ^rl.RenderTexture2D, w, h: i32) -> bool {
  if rt.id != 0 && rt.texture.width == w && rt.texture.height == h {
    return true
  }
  if rt.id != 0 {
    rl.UnloadRenderTexture(rt^)
    rt^ = {}
  }
  if w <= 0 || h <= 0 {
    return false
  }
  rt^ = rl.LoadRenderTexture(w, h)
  return rt.id != 0
}

// Pick the collider box under a world point (inspect-mode hit test): the SMALLEST-footprint containing
// box wins, so a tight inner box stays selectable even when a larger one overlaps it. Returns an index
// into `obbs`, or -1 if nothing is under the point. Mirrors fence_shape_at's role for fence shapes.
obb_pick_at :: proc(obbs: []Obb, wx, wz: f32) -> int {
  best := -1
  best_area := f32(1e30)
  for o, i in obbs {
    if o.ext[0] <= 0.01 && o.ext[2] <= 0.01 {
      continue // degenerate (matches the draw skip)
    }
    if point_in_obb_xz(wx, wz, o) {
      area := o.ext[0] * o.ext[2]
      if area < best_area {
        best_area = area
        best = i
      }
    }
  }
  return best
}

// Draw one committed fence shape (green for +, orange for -). Polygons are outlined (fill needs
// triangulation and the mob shading conveys membership anyway).
radar_draw_shape :: proc(s: Fence_Shape, cam: [2]f32, scale: f32, center: rl.Vector2) {
  line := fence_shape_color(s.include, s.avoid)
  fill := line
  fill.a = 40
  switch s.kind {
  case .Circle:
    c := radar_w2s(cam, scale, center, s.cx, s.cz)
    rl.DrawCircleV(c, s.r * scale, fill)
    rl.DrawCircleLinesV(c, s.r * scale, line)
  case .Rect:
    p0 := radar_w2s(cam, scale, center, s.minx, s.minz)
    p1 := radar_w2s(cam, scale, center, s.maxx, s.maxz)
    rc := rl.Rectangle{min(p0.x, p1.x), min(p0.y, p1.y), abs(p1.x - p0.x), abs(p1.y - p0.y)} // min corner + abs size (z is flipped, see radar_w2s)
    rl.DrawRectangleRec(rc, fill)
    rl.DrawRectangleLinesEx(rc, 1.5, line)
  case .Polygon:
    n := len(s.verts)
    for i in 0 ..< n {
      a := radar_w2s(cam, scale, center, s.verts[i][0], s.verts[i][1])
      b := radar_w2s(cam, scale, center, s.verts[(i + 1) % n][0], s.verts[(i + 1) % n][1])
      rl.DrawLineEx(a, b, 1.5, line)
    }
  }
}

// Eraser hover: overlay the shape the cursor is over in red so you can see what a click will delete.
radar_draw_erase_hover :: proc(s: Fence_Shape, cam: [2]f32, scale: f32, center: rl.Vector2) {
  red := rl.Color{231, 76, 60, 255}
  fill := rl.Color{231, 76, 60, 70}
  switch s.kind {
  case .Circle:
    c := radar_w2s(cam, scale, center, s.cx, s.cz)
    rl.DrawCircleV(c, s.r * scale, fill)
    rl.DrawCircleLinesV(c, s.r * scale, red)
  case .Rect:
    p0 := radar_w2s(cam, scale, center, s.minx, s.minz)
    p1 := radar_w2s(cam, scale, center, s.maxx, s.maxz)
    rc := rl.Rectangle{min(p0.x, p1.x), min(p0.y, p1.y), abs(p1.x - p0.x), abs(p1.y - p0.y)} // min corner + abs size (z is flipped, see radar_w2s)
    rl.DrawRectangleRec(rc, fill)
    rl.DrawRectangleLinesEx(rc, 2, red)
  case .Polygon:
    n := len(s.verts)
    for i in 0 ..< n {
      a := radar_w2s(cam, scale, center, s.verts[i][0], s.verts[i][1])
      b := radar_w2s(cam, scale, center, s.verts[(i + 1) % n][0], s.verts[(i + 1) % n][1])
      rl.DrawLineEx(a, b, 2.5, red)
    }
  }
}

// Draw the render camera: eye marker + view axis + horizontal frustum cone (out to the cull far plane).
// The far plane (512) is large, so the cone edges usually run off-screen - that's the real cull region.
radar_draw_camera :: proc(eye, lookat: [3]f32, cam: [2]f32, scale: f32, center: rl.Vector2) {
  es := radar_w2s(cam, scale, center, eye[0], eye[2])
  fx := lookat[0] - eye[0]
  fz := lookat[2] - eye[2]
  flen := math.sqrt(fx * fx + fz * fz)
  if flen > 0.001 {
    fx /= flen
    fz /= flen
    half := math.to_radians(FRUSTUM_HFOV_DEG * 0.5)
    l := radar_rot2({fx, fz}, half)
    r := radar_rot2({fx, fz}, -half)
    fl := radar_w2s(cam, scale, center, eye[0] + l[0] * FRUSTUM_FAR, eye[2] + l[1] * FRUSTUM_FAR)
    fr := radar_w2s(cam, scale, center, eye[0] + r[0] * FRUSTUM_FAR, eye[2] + r[1] * FRUSTUM_FAR)
    fill := CAM_COL
    fill.a = 20
    rl.DrawTriangle(es, fl, fr, fill) // faint fill (winding may cull; the edges below always show)
    edge := CAM_COL
    edge.a = 130
    rl.DrawLineV(es, fl, edge)
    rl.DrawLineV(es, fr, edge)
    ls := radar_w2s(cam, scale, center, lookat[0], lookat[2])
    rl.DrawLineV(es, ls, rl.Color{CAM_COL.r, CAM_COL.g, CAM_COL.b, 90}) // view axis toward the aim point
  }
  rl.DrawCircleV(es, 4, CAM_COL)
  rl.DrawCircleLinesV(es, 6, CAM_COL)
}

// sfx [on|off] - master toggle for the radar's sound effects (penya-gain chime + kill zap). Persisted
// to flyff.cfg (attach-gated save: the pre-attach layout is defaults and must never overwrite a
// calibrated cfg). The sounds only exist while a radar window is open (the audio device lives with it).
cli_sfx :: proc(session: ^Session, args: []string) {
  switch {
  case len(args) == 0:
    session.layout.sfx_on = !session.layout.sfx_on
  case len(args) == 1 && args[0] == "on":
    session.layout.sfx_on = true
  case len(args) == 1 && args[0] == "off":
    session.layout.sfx_on = false
  case:
    fmt.eprintln("usage: sfx [on|off]")
    return
  }
  if session.attached {
    flyff_save_cfg(session.layout, flyff_cfg_path())
  }
  fmt.printfln("radar sfx %s.", session.layout.sfx_on ? "ON" : "OFF")
}

// fxlaser [on|off] - toggle the radar's kill laser-beam effect. Persisted like sfx.
cli_fxlaser :: proc(session: ^Session, args: []string) {
  switch {
  case len(args) == 0:
    session.layout.fx_laser_on = !session.layout.fx_laser_on
  case len(args) == 1 && args[0] == "on":
    session.layout.fx_laser_on = true
  case len(args) == 1 && args[0] == "off":
    session.layout.fx_laser_on = false
  case:
    fmt.eprintln("usage: fxlaser [on|off]")
    return
  }
  if session.attached {
    flyff_save_cfg(session.layout, flyff_cfg_path())
  }
  fmt.printfln("kill laser fx %s.", session.layout.fx_laser_on ? "ON" : "OFF")
}

// trail [on|off] - toggle the radar's fading player-path trail (a subtle breadcrumb behind the player
// dot that fades out over distance). Length + fade are `set trail_len` / `set trail_fade`. Persisted
// like sfx (attach-gated save: never overwrite a calibrated cfg with the pre-attach defaults).
// route [on|off] - the OPEN OR RUNNING BEHAVIOUR'S route at full strength on the radar.
//
// Not a visibility toggle: the route is drawn faintly whatever this says, because "where is the bot
// going to walk" is worth being able to glance at while farming. This turns it up and puts every named
// stop's label on, which is what you want while you are working on the route rather than farming it.
cli_route :: proc(session: ^Session, args: []string) {
  switch {
  case len(args) == 0:
    session.layout.route_overlay_on = !session.layout.route_overlay_on
  case len(args) == 1 && args[0] == "on":
    session.layout.route_overlay_on = true
  case len(args) == 1 && args[0] == "off":
    session.layout.route_overlay_on = false
  case:
    fmt.eprintln("usage: route [on|off]   (the behaviour's route is always drawn faintly; this brings it up)")
    return
  }
  if session.attached {
    flyff_save_cfg(session.layout, flyff_cfg_path())
  }
  fmt.printfln("behaviour route overlay %s.", session.layout.route_overlay_on ? "FULL STRENGTH" : "faint")
}

cli_trail :: proc(session: ^Session, args: []string) {
  switch {
  case len(args) == 0:
    session.layout.trail_on = !session.layout.trail_on
  case len(args) == 1 && args[0] == "on":
    session.layout.trail_on = true
  case len(args) == 1 && args[0] == "off":
    session.layout.trail_on = false
  case:
    fmt.eprintln("usage: trail [on|off]")
    return
  }
  if session.attached {
    flyff_save_cfg(session.layout, flyff_cfg_path())
  }
  fmt.printfln("player trail %s.", session.layout.trail_on ? "ON" : "OFF")
}

// hillshade [on|off] - toggle the radar's colourless terrain relief (a shaded-relief backdrop that
// embosses hills/cliffs/ramps in grey, lit from hillshade_light). Reads the terrain heightmap, so it
// needs `worldscan` pinned; the toggle still flips (it activates once terrain resolves). Depth is
// `set hillshade_z`, light direction `set hillshade_light`. Persisted like trail (attach-gated save).
cli_hillshade :: proc(session: ^Session, args: []string) {
  switch {
  case len(args) == 0:
    session.layout.hillshade_on = !session.layout.hillshade_on
  case len(args) == 1 && args[0] == "on":
    session.layout.hillshade_on = true
  case len(args) == 1 && args[0] == "off":
    session.layout.hillshade_on = false
  case:
    fmt.eprintln("usage: hillshade [on|off]")
    return
  }
  if session.attached {
    flyff_save_cfg(session.layout, flyff_cfg_path())
  }
  fmt.printfln("terrain hillshade %s.", session.layout.hillshade_on ? "ON" : "OFF")
  if session.layout.hillshade_on && !terrain_ready(session) {
    fmt.println("  note: terrain offsets not pinned yet - run 'worldscan' (in-game) so the relief has heights to draw.")
  }
}

// nowalk [on|off] - toggle the radar's no-walk overlay: the terrain cells the reach oracle treats as
// walk-blocking (NOWALK / NOMOVE / DIE), painted where they are. This is the SAME attribute grid the
// targeting reach raycast reads, so it shows you the invisible walls auto is already avoiding. Reads the
// terrain heightmap, so it needs `worldscan` pinned; the toggle still flips (it activates once terrain
// resolves). Persisted like hillshade (attach-gated save). Radar key: N.
cli_nowalk :: proc(session: ^Session, args: []string) {
  switch {
  case len(args) == 0:
    session.layout.nowalk_on = !session.layout.nowalk_on
  case len(args) == 1 && args[0] == "on":
    session.layout.nowalk_on = true
  case len(args) == 1 && args[0] == "off":
    session.layout.nowalk_on = false
  case:
    fmt.eprintln("usage: nowalk [on|off]")
    return
  }
  if session.attached {
    flyff_save_cfg(session.layout, flyff_cfg_path())
  }
  fmt.printfln("no-walk overlay %s.", session.layout.nowalk_on ? "ON" : "OFF")
  if session.layout.nowalk_on {
    fmt.println("  legend: orange = NOWALK (fly-only), red = NOMOVE (wall), magenta = DIE.")
    if !terrain_ready(session) {
      fmt.println("  note: terrain offsets not pinned yet - run 'worldscan' (in-game) so there is an attribute grid to paint.")
    }
  }
}


// radar [seconds] - open the live radar window. seconds>0 auto-closes after that long (handy for a quick
// look / headless smoke test); omit to run until you close the window. Press E in-window for the fence
// editor (see the HUD for controls); draw your fence, close the window, then `fence save <name>`.
cli_radar :: proc(session: ^Session, args: []string) {
  dur := f64(0)
  if len(args) >= 1 {
    if v, ok := strconv.parse_f64(args[0]); ok && v > 0 {
      dur = v
    }
  }
  pt := engine.Value_Type.U32

  // NOT attach-gated. The window opens with no process attached and shows the Attach dialog - it is the
  // way IN, so requiring an attach first would be a dead end (same reasoning that already dropped the
  // "setup must be complete" gate). Consequently handle/base/layout are NOT captured here: attaching from
  // inside the window would leave those stale forever. They are re-read per frame, in the locked section.
  ppos := [3]f32{0, 0, 0}
  if session.attached && session.ptr_size == 4 {
    // Read once and report BEFORE opening a window, so the data pipeline stays verifiable headlessly.
    L0 := session.layout
    view_r0 := clamp(L0.radar_range, RADAR_RANGE_MIN, RADAR_RANGE_MAX)
    world0 := read_ptr_at(session.proc_info.handle, session.proc_info.base + L0.world_rva, pt)
    p0, pok := read_player_pos(session)
    if pok {
      ppos = p0
    }
    if !pok || world0 == 0 {
      fmt.eprintln("radar: world/player not resolved yet - opening anyway so you can run Setup. Be in-game; blips appear once it resolves.")
    } else {
      probe_player := read_ptr_at(session.proc_info.handle, session.proc_info.base + L0.player_rva, pt)
      probe_pb, probe_pai := radar_prop_ctx(session, probe_player)
      probe := make([dynamic]Radar_Blip, context.temp_allocator)
      radar_gather_movers(session, world0, probe_player, probe_pb, probe_pai, ppos[0], ppos[2], view_r0 + 20, &probe, nil, nil, 0)
      probe_obbs := collect_area_colliders(session, world0, ppos[0], ppos[2])
      nmon, nply, noth := 0, 0, 0
      for b in probe {
        switch b.kind {
        case .Monster:
          nmon += 1
        case .Player:
          nply += 1
        case .Other, .Unclassified:
          noth += 1
        }
      }
      fmt.printfln(
        "radar: player (%.1f, %.1f), %d movers (%d mob, %d player, %d other), %d obstacles in view. opening window%s...",
        ppos[0], ppos[2], len(probe), nmon, nply, noth, len(probe_obbs), dur > 0 ? fmt.tprintf(" for %.0fs", dur) : "",
      )
    }
  } else {
    fmt.printfln(
      "radar: not attached - opening on the Attach dialog ('Work offline' there gets you the chart editor)%s...",
      dur > 0 ? fmt.tprintf(" for %.0fs", dur) : "",
    )
  }
  free_all(context.temp_allocator)

  // Sized for the NODE EDITOR, which is the widest thing in here: a canvas that can hold a farm chart
  // at a readable zoom plus a ~330px inspector beside it. The old 1000x820 predates the editor and left
  // the canvas about half the width it wants - `auto` opened at 51% zoom, which is roughly where node
  // titles stop being readable.
  RADAR_WIN_W :: i32(1500)
  RADAR_WIN_H :: i32(1000)
  rl.SetConfigFlags({.WINDOW_RESIZABLE})
  rl.InitWindow(RADAR_WIN_W, RADAR_WIN_H, "memscan")
  defer rl.CloseWindow() // raylib's own (via /WHOLEARCHIVE:raylib.lib) - see note atop this file
  // Tells the watcher thread the map is up, so leash_tick starts sampling for the HUD's aggro gauge
  // even when the leash TINT is not the selected one. Cleared however this proc leaves.
  session.radar_open = true
  defer session.radar_open = false
  rl.SetWindowMinSize(520, 420)
  // Shrink to fit a small display, and re-centre - the monitor can only be asked AFTER InitWindow,
  // since it is GLFW that answers.
  {
    m := rl.GetCurrentMonitor()
    mw, mh := rl.GetMonitorWidth(m), rl.GetMonitorHeight(m)
    if mw > 0 && mh > 0 {
      w := min(RADAR_WIN_W, i32(f32(mw) * 0.9))
      h := min(RADAR_WIN_H, i32(f32(mh) * 0.9))
      if w != RADAR_WIN_W || h != RADAR_WIN_H {
        mp := rl.GetMonitorPosition(m)
        rl.SetWindowSize(w, h)
        rl.SetWindowPosition(i32(mp.x) + (mw - w) / 2, i32(mp.y) + (mh - h) / 2)
      }
    }
  }
  rl.SetTargetFPS(30)
  // Kill raylib's default ESC-quits-the-window binding. ESC is a dialog/cancel key everywhere else in
  // this UI, and having it also tear down the whole window (mid-fence-edit, mid-setup) was a trap. The
  // titlebar X and the `radar <seconds>` timeout are the ways out now.
  rl.SetExitKey(.KEY_NULL)

  // Dear ImGui owns every widget now (see gui.odin). The font atlas is baked at layout.ui_scale, so the
  // scale is latched here for the window's life - `set ui_scale <n>` then re-open to change it.
  gui_init(session.layout.ui_scale)
  defer gui_shutdown()

  // Audio lives with the window: the penya sound + kill zap can only play while the radar is open, which
  // is exactly what we want. The zap is synthesized; the penya sound is embedded money.wav played
  // through a small voice pool (see Penya_Sfx). Guards on IsAudioDeviceReady so a headless / no-device
  // environment just stays silent (PlaySound on a zero Sound is a safe no-op regardless).
  rl.InitAudioDevice()
  defer rl.CloseAudioDevice()
  audio_ok := rl.IsAudioDeviceReady()
  snd_kill: rl.Sound
  penya_sfx: Penya_Sfx
  if audio_ok {
    penya_sfx_load(&penya_sfx)
    snd_kill = synth_kill_zap()
    session.alert_sound = rl.LoadSound("uhoh.mp3")
  }
  defer if audio_ok {penya_sfx_unload(&penya_sfx); rl.UnloadSound(snd_kill); rl.UnloadSound(session.alert_sound)}

  scale := f32(3.0) // pixels per world unit; mouse wheel zooms
  cam := [2]f32{ppos[0], ppos[2]} // world point at screen center; right-drag pans, C recenters on player
  // L / the toolbar camera button: lock the view on the player so the dot stays centred (pan disabled).
  // ON by default - following the player is what you want ~always, and the map-style recenter button only
  // appears once you unlock and pan away.
  cam_lock := true
  show_cam := false // F toggles the render-camera eye + frustum overlay
  show_reach := true // R toggles fading of monsters the collision check can't reach (off = less per-frame work)
  start := rl.GetTime()

  // Fence editor state - all local. session.fence is mutated only here (and by the `fence` commands),
  // always under the REPL's exec_mutex, so it never races the watcher's picker. poly_wip is heap-owned
  // (it lives across frames while the temp allocator is reclaimed each frame).
  mode := Radar_Mode.View
  tool := Radar_Tool.Circle
  tag_i := 0 // fence draw tag: 0 = include(+), 1 = exclude(-), 2 = avoid(!). Tab cycles.
  drag_active := false
  drag_start := [2]f32{}
  poly_wip := make([dynamic][2]f32)
  defer delete(poly_wip)

  // Sweep-lane stroke state - radar-local and heap-owned across frames, exactly like poly_wip. paint_wip
  // holds the stroke being drawn (pre-validated node by node); it is only ever published into
  // session.sweep_path by sweep_arm on release. paint_active suppresses the right-drag pan while a stroke
  // is live, so a paint gesture never also scrolls the map. See sweep.odin.
  paint_wip: Sweep_Wip
  defer sweep_wip_free(&paint_wip)
  paint_active := false

  // Off-screen buffer the lane's swath is composited in, kept at the window's size. WHY IT EXISTS: the
  // swath is the union of one slab per 1.5-unit sample, each 2*attack_range wide, so on any bend the slabs
  // overlap heavily - drawing them straight to the map at PAINT_SWATH_A stacked the alpha and the band
  // came out as a fan of bright rotated slabs. Painted OPAQUE into a cleared texture, overlap is free, and
  // one tinted blit applies the translucency once per pixel. See radar_bake_sweep.
  paint_rt: rl.RenderTexture2D
  defer if paint_rt.id != 0 {rl.UnloadRenderTexture(paint_rt)}

  // The BEHAVIOUR'S route, cached for drawing. Radar-local and heap-owned across frames like poly_wip,
  // and reloaded only when the NAME changes - the alternative is a file read every frame, which is what
  // the browser's throttled directory scan exists to avoid for the same reason.
  //
  // It is deliberately NOT session.script.route_set: that one only exists while something is RUNNING,
  // and the point of drawing the route is seeing it while you edit the behaviour that walks it.
  route_preview: Waypoint_Set
  route_preview_for := ""
  defer waypoint_set_free(&route_preview)
  defer delete(route_preview_for)

  // UI widget state (see gui.odin). Local, like poly_wip. Its pending strings + process rows are
  // heap-owned; freed on close (the per-frame drain frees the commands it runs).
  ps: Panel_State
  defer panel_state_free(&ps)
  recenter_req := false // set by the toolbar's recenter button, consumed at the top of the next frame

  // Phase 4 interaction state - radar-local (like poly_wip); the watcher thread never touches these.
  // The "+penya" pops, kill lasers, and move markers, plus the hover-target.
  pops := make([dynamic]Penya_Pop)
  marks := make([dynamic]Move_Mark)
  laser_fx := make([dynamic]Laser_Fx)
  defer delete(pops)
  defer delete(marks)
  defer delete(laser_fx)
  // Player-path trail - radar-local world points (like pops/marks); sampled + trimmed each frame.
  trail := make([dynamic][3]f32)
  defer delete(trail)

  // The two terrain layers - hillshade relief and the no-walk overlay. Both are cached screen-cell lists
  // rebuilt only when the view (cam/scale/size) changes, since terrain is static: a still view costs
  // only the rect draws. Cells are value-only; the guard struct is what decides "the view moved".
  hill_cells := make([dynamic]Hill_Cell)
  defer delete(hill_cells)
  hill_cache: Terrain_Layer_Cache
  nowalk_cells := make([dynamic]Nowalk_Cell)
  defer delete(nowalk_cells)
  nowalk_cache: Terrain_Layer_Cache

  // Filter-coloring name cache + map-wide giant overlay - radar-local, persist across frames (like poly_wip),
  // freed on close. The giant list is refilled by a throttled scan (GIANT_SCAN_NS); giants_at gates it.
  name_cache := make(map[uintptr]Radar_Name_Entry)
  defer radar_name_cache_free(&name_cache)
  giants := make([dynamic]Radar_Giant)
  defer {for g in giants {delete(g.name)};delete(giants)}
  giants_at := i64(0)
  // The hold overlay (leash.odin). Recomputed on HOLD_DRAW_NS rather than per frame, and persisted here
  // because it barely changes: the constraint circles are WORLD-ANCHORED, so the region only moves when a
  // monster joins the train, leaves it, or gets hit. What is recomputed every frame is the one number
  // that does move with you - hold_worst at your live position.
  hold_cons := make([dynamic]Hold_Constraint)
  defer delete(hold_cons)
  hold_dropped := make([dynamic]uintptr)
  defer delete(hold_dropped)
  hold_ring := make([dynamic][2]f32, HOLD_REGION_RAYS)
  defer delete(hold_ring)
  hold_sol: Hold_Solution
  hold_at := i64(0)
  // Seq cursors: penya/kill events are appended by the watcher (session.*_events) and drained here into
  // pops/lasers. Seed to the current seq so a freshly-opened window doesn't replay old history. Read under
  // the lock (cli_radar is entered holding exec_mutex).
  penya_seen := session.penya_seq
  kill_seen := session.kill_seq
  hover_obj: uintptr // nearest hittable mob under the cursor (view mode) - drawn as a ring, plain-click targets it
  hover_pos: [3]f32
  insp_pick := -1 // inspect mode: index into obbs of the box under the cursor this frame (-1 = none)
  insp_lines: []cstring // its identity tooltip lines (temp-allocated each frame; drawn after unlock)
  // Waypoint mode (see waypoints.odin). The hover is recomputed per frame; the grab survives across
  // frames because a drag does. -1 = none. session.waypoint_set is mutated only from the locked input
  // phase below, so the draw phase can read it after the unlock for the same reason session.fence can.
  waypoint_hover := -1
  waypoint_grab := -1
  // Bottom-left bag readout (free/total). read_inventory_counts is a ~100KB read, so throttle it (the
  // count barely moves) and persist the last result across frames; inv_have gates the whole HUD element.
  inv_used, inv_cap := 0, 0
  inv_have := false
  inv_next_read: f64 = 0

  // cli_radar is entered holding exec_mutex (run_cli locks around every command). We keep that invariant:
  // each frame's session work runs locked, and we RELEASE the lock across the draw/present so the watcher
  // can farm, re-acquiring before the next iteration. On every exit path the mutex is held (run_cli unlocks).
  for !rl.WindowShouldClose() {
    tracy.FrameMark() // closes the previous radar frame on the Tracy timeline
    tracy.ZoneN("Radar_Frame") // deferred_out auto-closes at the end of this loop iteration (incl. break)
    if dur > 0 && rl.GetTime() - start >= dur {
      break
    }

    // Open the ImGui frame FIRST: it pumps raylib's input into ImGui and computes WantCaptureMouse /
    // WantCaptureKeyboard for THIS frame, which is what gates the map input below. The matching
    // imgui_rl.end() runs inside BeginDrawing/EndDrawing at the bottom of the loop.
    imgui_rl.begin()

    fw := f32(rl.GetScreenWidth())
    fh := f32(rl.GetScreenHeight())
    center := rl.Vector2{fw / 2, fh / 2} // the map owns the whole window now; the UI floats over it
    mouse := rl.GetMousePosition()
    mw := radar_s2w(cam, scale, center, mouse.x, mouse.y) // world (x,z) under the cursor
    // Gate world input through ImGui itself: a click on a widget must never also pan/zoom/target/edit,
    // and typing in a text box must not fire the E/F/R/C/Space or fence hotkeys. This replaced a
    // hand-maintained list of panel/toolbar/button rectangles - ImGui already knows what it is hovering.
    io := imgui.GetIO()
    ui_owns_mouse := io.WantCaptureMouse || gui_modal_up(&ps, session.attached)
    typing := io.WantCaptureKeyboard

    // Everything below reads the game, so it only runs while a 32-bit process is attached. handle/base/
    // layout are re-read EVERY frame, never captured before the loop: you can attach (and re-attach) from
    // inside this window, which would leave a hoisted copy pointing at a closed handle forever.
    live := session.attached && session.ptr_size == 4
    // Every editing mode is a tool ON a world. Detaching with one open used to be impossible to reach
    // (the Attach dialog covered everything); offline it is one click, and a half-drawn polygon - or a
    // half-placed route - left armed over a blank map is a gesture waiting to land somewhere arbitrary.
    if !live && mode != .View {
      mode = .View
      clear(&poly_wip)
      waypoint_grab = -1
    }
    handle := session.proc_info.handle
    base := session.proc_info.base
    // Re-snapshot the layout every frame (under the lock): setup/findpenya from the UI and an external
    // 'set attack_range' all mutate session.layout live, and a frozen copy kept the ring, the penya watch
    // and the cold-start blip pipeline stale until the window was reopened.
    L := session.layout
    view_r := clamp(L.radar_range, RADAR_RANGE_MIN, RADAR_RANGE_MAX) // live vision radius

    if recenter_req {
      cam = {ppos[0], ppos[2]}
      recenter_req = false
    }

    // --- live player pos + facing (single player resolve) ---
    pangle: f32
    has_angle := false
    player := live ? read_ptr_at(handle, base + L.player_rva, pt) : 0
    if player != 0 {
      if p, ok := engine.read_vec3(handle, player + uintptr(L.pos_off)); ok {
        ppos = p
      }
      if L.angle_off != 0 {
        if a, ok := read_f32_at(handle, player + uintptr(L.angle_off)); ok {
          pangle = a
          has_angle = true
        }
      }
    }

    // --- player-path trail sample: distance-gated (idling doesn't grow it; a big hop = teleport ->
    // reset), then trim the oldest crumbs so the total path length stays within L.trail_len. ---
    if L.trail_on {
      if len(trail) == 0 {
        append(&trail, ppos)
      } else {
        last := trail[len(trail) - 1]
        dx := ppos[0] - last[0]
        dz := ppos[2] - last[2]
        d := math.sqrt(dx * dx + dz * dz)
        if d >= TRAIL_BREAK_STEP {
          clear(&trail)
          append(&trail, ppos)
        } else if d >= TRAIL_MIN_STEP {
          append(&trail, ppos)
        }
      }
      if L.trail_len > 0 && len(trail) >= 2 {
        acc: f32 = 0
        cut := 0
        for i := len(trail) - 1; i > 0; i -= 1 {
          dx := trail[i][0] - trail[i - 1][0]
          dz := trail[i][2] - trail[i - 1][2]
          acc += math.sqrt(dx * dx + dz * dz)
          if acc > L.trail_len {cut = i;break} // crumbs [0, cut) are older than the window
        }
        for k := 0; k < cut; k += 1 {ordered_remove(&trail, 0)}
      }
      for len(trail) > TRAIL_MAX_PTS {ordered_remove(&trail, 0)}
    } else if len(trail) > 0 {
      clear(&trail) // toggle off -> drop history so it can't reappear stale on re-enable
    }

    // TAB toggles the farm-statistics page. Handled OUTSIDE the gate below on purpose: that gate counts
    // an open page as "the UI owns this input", so putting TAB inside it would make a key that can open
    // the page and never close it again. Still not while typing (a text field wants TAB), and not in
    // Fence mode, where TAB already cycles the + / - / ! draw tag. Window-local view state like `mode`,
    // so it is assigned here rather than enqueued - there is no session to tell about it.
    if !typing && rl.IsKeyPressed(.TAB) && mode != .Fence {
      ps.stats_open = !ps.stats_open
    }

    // --- input: view controls + fence editor (both modes). Gated so the UI wins any click it wants. ---
    //
    // Two gates, not one. `!ui_owns_mouse && !typing` is "the UI does not want this input"; `live` is
    // "there is a world for it to mean something in". The second used to be free: with no process the
    // Attach dialog made gui_modal_up true and swallowed everything. Working OFFLINE is a real state
    // now, so anything that touches the game or the world - the fence, the inspector, jump, the
    // overlays, the sweep brush - has to say so itself. Pure view controls (zoom, pan, camera lock,
    // recenter, the two debug overlays) stay ungated: panning an empty map is harmless.
    if !ui_owns_mouse && !typing {
    scale += rl.GetMouseWheelMove() * 0.5
    if scale < 0.5 {scale = 0.5}
    if scale > 24 {scale = 24}
    // --- sweep gesture (see sweep.odin). A right-PRESS resolves to exactly one of three things, in this
    // order, so the three can never compete:
    //   1. a lane is armed and the press lands on it (within a brush width of an un-eaten node) -> cancel
    //      it. Checked first, so a live lane is always cancellable.
    //   2. no lane armed and the press is inside the attack-range ring -> start a stroke at our feet.
    //   3. anything else -> pan, exactly as before.
    // Sampling + the release-arm live in a later block (they need the CWorld* for validation); only the
    // decision and the pan suppression happen here. Inert while attack_range is 0 - it IS the brush width.
    // Not in waypoint mode: there, right-click opens a flag's context menu, and a sweep stroke started
    // from the same press would arm a lane behind the menu.
    if live && mode != .Waypoint && rl.IsMouseButtonPressed(.RIGHT) && !paint_active && L.attack_range > 0 {
      grab := max(L.attack_range, PAINT_GRAB_PX / scale) // keep a melee-sized ring clickable at any zoom
      if session.sweep_on {
        if sweep_hit_path(session, mw[0], mw[1], grab) {
          _, sw_left, _ := sweep_progress(session)
          sweep_clear(session)
          fmt.printfln("[sweep] cancelled (%.0f units unswept) - normal targeting resumed.", sw_left)
        }
      } else {
        rdx := mw[0] - ppos[0]
        rdz := mw[1] - ppos[2]
        if rdx * rdx + rdz * rdz <= grab * grab {
          sweep_wip_begin(&paint_wip, ppos)
          paint_active = true
        }
      }
    }
    if !cam_lock && !paint_active && rl.IsMouseButtonDown(.RIGHT) { // right-drag pans (disabled while locked to the player, or while painting a lane)
      d := rl.GetMouseDelta()
      cam[0] -= d.x / scale
      cam[1] += d.y / scale // north-up projection: screen-y is inverted vs world z (see radar_w2s)
    }
    if rl.IsKeyPressed(.F) {show_cam = !show_cam}
    if rl.IsKeyPressed(.R) {show_reach = !show_reach}
    if rl.IsKeyPressed(.L) {cam_lock = !cam_lock}
    if rl.IsKeyPressed(.C) || rl.IsKeyPressed(.HOME) {cam = {ppos[0], ppos[2]}}
    if live {
      // Each key toggles its own mode and drops back to View when pressed again - one assignment, no
      // cross-clearing, and adding a fifth mode cannot forget to turn a fourth one off.
      if rl.IsKeyPressed(.E) {mode = mode == .Fence ? .View : .Fence} // geo-fence editor
      if rl.IsKeyPressed(.I) {mode = mode == .Inspect ? .View : .Inspect} // read-only obstacle inspector
      if rl.IsKeyPressed(.W) {mode = mode == .Waypoint ? .View : .Waypoint} // route flag editor
      if rl.IsKeyPressed(.ESCAPE) && mode != .View {mode = .View} // one way out of every mode
      if rl.IsKeyPressed(.M) {panel_enqueue(&ps, "collmem")} // remember obstacles you have walked past
      if rl.IsKeyPressed(.H) {panel_enqueue(&ps, "hillshade")} // toggle terrain relief (deferred like jump)
      if rl.IsKeyPressed(.N) {panel_enqueue(&ps, "nowalk")} // toggle the no-walk overlay (same, deferred)
      if rl.IsKeyPressed(.P) {panel_enqueue(&ps, "route")} // bring the behaviour's route up to full strength
      if rl.IsKeyPressed(.T) {panel_enqueue(&ps, "mobtint leash")} // leash tint on/off (re-issue = off)
      if rl.IsKeyPressed(.G) {panel_enqueue(&ps, "hold toggle")} // hold region + gather sites (deferred)
      if rl.IsKeyPressed(.SPACE) && mode != .Fence {panel_enqueue(&ps, "jump")} // jump (deferred like every UI action)
      if mode != .Waypoint {
        waypoint_grab = -1 // leaving the mode mid-drag must not leave a flag stuck to the cursor
      }
    }

    // --- input: fence editor (Fence mode) ---
    if mode == .Fence {
      if rl.IsKeyPressed(.ONE) {tool = .Circle}
      if rl.IsKeyPressed(.TWO) {tool = .Rect}
      if rl.IsKeyPressed(.THREE) {tool = .Polygon}
      if rl.IsKeyPressed(.FOUR) {tool = .Eraser}
      if rl.IsKeyPressed(.TAB) {tag_i = (tag_i + 1) % 3} // cycle + / - / !
      e_include, e_avoid, _ := radar_fence_tag(tag_i)
      if rl.IsKeyPressed(.A) {session.fence.active = !session.fence.active}
      if rl.IsKeyPressed(.DELETE) {
        fence_reset(&session.fence)
        clear(&poly_wip)
        drag_active = false
      }
      if tool != .Circle && tool != .Rect {
        drag_active = false // no drag for polygon/eraser (avoids a stuck drag when switching tool mid-drag)
      }
      switch tool {
      case .Polygon:
        if rl.IsMouseButtonPressed(.LEFT) {
          append(&poly_wip, mw)
        }
        if rl.IsKeyPressed(.ENTER) && len(poly_wip) >= 3 {
          s := Fence_Shape{kind = .Polygon, include = e_include, avoid = e_avoid}
          append(&s.verts, ..poly_wip[:])
          append(&session.fence.shapes, s)
          clear(&poly_wip)
          session.fence.active = true
        }
        if rl.IsKeyPressed(.BACKSPACE) {
          if len(poly_wip) > 0 {
            pop(&poly_wip)
          } else {
            fence_pop_shape(&session.fence)
          }
        }
      case .Eraser:
        if rl.IsMouseButtonPressed(.LEFT) {
          fence_erase_at(&session.fence, mw[0], mw[1]) // deletes the shape under the cursor (no-op if none)
        }
        if rl.IsKeyPressed(.BACKSPACE) {
          fence_pop_shape(&session.fence)
        }
      case .Circle, .Rect:
        if rl.IsMouseButtonPressed(.LEFT) {
          drag_start = mw
          drag_active = true
        }
        if drag_active && rl.IsMouseButtonReleased(.LEFT) {
          drag_active = false
          if tool == .Circle {
            dx := mw[0] - drag_start[0]
            dz := mw[1] - drag_start[1]
            r := math.sqrt(dx * dx + dz * dz)
            if r > 0.5 {
              append(&session.fence.shapes, Fence_Shape{kind = .Circle, include = e_include, avoid = e_avoid, cx = drag_start[0], cz = drag_start[1], r = r})
              session.fence.active = true
            }
          } else {
            minx := min(drag_start[0], mw[0])
            maxx := max(drag_start[0], mw[0])
            minz := min(drag_start[1], mw[1])
            maxz := max(drag_start[1], mw[1])
            if (maxx - minx) > 0.5 && (maxz - minz) > 0.5 {
              append(&session.fence.shapes, Fence_Shape{kind = .Rect, include = e_include, avoid = e_avoid, minx = minx, minz = minz, maxx = maxx, maxz = maxz})
              session.fence.active = true
            }
          }
        }
        if rl.IsKeyPressed(.BACKSPACE) {
          fence_pop_shape(&session.fence)
        }
      }
    }

    // --- input: waypoint flag editor (Waypoint mode; see waypoints.odin) ---
    //
    // A left PRESS places and grabs in the same motion: press on empty ground appends a flag there and
    // picks it up, press on an existing flag just picks that one up, and either way the drag that may
    // follow nudges it. Placing on the press rather than the release is what makes it feel snappy - the
    // flag is under the cursor the instant the button goes down - and grabbing what you just placed
    // means a click that landed slightly off is fixed by continuing the same gesture rather than by
    // undoing. One snapshot per press, so one Ctrl+Z takes back one flag.
    if mode == .Waypoint {
      grab_radius := WAYPOINT_GRAB_PX / scale // a constant SCREEN size: zoomed out, flags are still grabbable
      waypoint_hover, _ = waypoint_pick_at(session.waypoint_set, mw[0], mw[1], grab_radius)
      if rl.IsMouseButtonPressed(.LEFT) {
        if waypoint_hover >= 0 {
          waypoint_snapshot(session) // the drag about to start is one edit
          waypoint_grab = waypoint_hover
        } else {
          waypoint_grab = waypoint_place(session, mw)
          waypoint_hover = waypoint_grab
        }
      }
      if waypoint_grab >= 0 {
        if rl.IsMouseButtonDown(.LEFT) {
          // snapshot = false: the press above already took one, and a drag is one edit, not one per frame.
          waypoint_reposition(session, waypoint_grab, mw, snapshot = false)
          waypoint_hover = waypoint_grab
        } else {
          waypoint_grab = -1
        }
      }
      // Right-click latches WHICH flag the context menu is about. It has to be latched rather than read
      // from the live hover, because the popup draws on later frames and by then the cursor has moved
      // off the flag and onto the menu - the same reason the node editor keeps ctx_edge_from.
      if rl.IsMouseButtonPressed(.RIGHT) && waypoint_hover >= 0 {
        ps.waypoint_context = waypoint_hover
        ps.waypoint_context_open = true
        ps.waypoint_context_seeded = false
      }
      if rl.IsKeyPressed(.BACKSPACE) && len(session.waypoint_set.waypoints) > 0 {
        waypoint_delete(session, len(session.waypoint_set.waypoints) - 1)
      }
      ctrl_down := rl.IsKeyDown(.LEFT_CONTROL) || rl.IsKeyDown(.RIGHT_CONTROL)
      if ctrl_down && rl.IsKeyPressed(.Z) {
        waypoint_undo(session)
      }
      if ctrl_down && rl.IsKeyPressed(.Y) {
        waypoint_redo(session)
      }
    } else {
      waypoint_hover = -1
    }
    } // end input gate (the UI has the cursor / keyboard)

    // Camera-lock: keep the player centred by pinning the view to its live position every frame (the world
    // scrolls under a stationary dot instead of the dot drifting off-centre). Applied after input so it
    // overrides any stray pan; zoom still works.
    if cam_lock {
      cam = {ppos[0], ppos[2]}
    }

    // --- live data (snapshot shared state before releasing the lock) ---
    w := live ? read_ptr_at(handle, base + L.world_rva, pt) : 0
    mobs := make([dynamic]Radar_Blip, context.temp_allocator)
    obbs: []Obb
    focus: uintptr // currently selected target (m_pObjFocus); 0 = nothing selected
    focus_pos: [3]f32
    focus_pos_ok := false
    // The aggro/leash gauge, recomputed from this frame's blips (see the count below the gather).
    aggro_on_me := 0
    aggro_have := false
    leash_budget: f32
    leash_fraction: f32
    leash_have := false
    now_frame := time.now()._nsec
    if w != 0 {
      propbase, player_ai := radar_prop_ctx(session, player)
      radar_gather_movers(session, w, player, propbase, player_ai, ppos[0], ppos[2], view_r + 20, &mobs, session.auto_names[:], &name_cache, now_frame)
      if show_reach {
        radar_reach_pass(session, w, ppos, mobs[:]) // fade monsters the collision check can't reach
      }
      // The HUD's "N on you" gauge. Free: the gather already resolved blip.aggro (m_idDest == our
      // OBJID) for every monster it returned, so this is a count, not a second pass over the process.
      // The leash half is layered on top of the same walk - it only needs the anchors already in hand.
      if L.objid_off != 0 && L.iddest_off != 0 {
        aggro_have = true
        aggro_on_me = 0
        leash_fraction = 0
        for m in mobs {
          if (m.kind != .Monster && m.kind != .Unclassified) || !m.aggro {
            continue
          }
          aggro_on_me += 1
          if state, seen := session.leash[m.obj]; seen {
            // The RATIO stays measured at each monster's OWN position: "is this one about to break" is
            // about where it is standing, and the client's position for it is the best answer we have.
            if ratio, known := leash_ratio(state, m.pos); known {
              leash_fraction = max(leash_fraction, ratio)
            }
          }
        }
      } else {
        aggro_have = false // no objid/iddest pin: the gauge is absent rather than reporting a fake 0
      }
      // The hold region. Throttled (see the declarations); the constraints are cloned so the draw phase,
      // which runs after the unlock, never reaches back into session.leash.
      if aggro_have && now_frame - hold_at >= HOLD_DRAW_NS {
        hold_at = now_frame
        clear(&hold_dropped)
        kept, sol := hold_prune(hold_constraints(session.leash, mobs[:]), &hold_dropped)
        clear(&hold_cons)
        append(&hold_cons, ..kept)
        hold_sol = sol
        if sol.known {
          hold_region(hold_cons[:], sol.center, hold_ring[:])
        }
      }
      if !aggro_have {
        hold_sol = Hold_Solution{}
      }
      // THE number the gauge shows, and the only part recomputed every frame: how far you could move in
      // the worst direction from where you are standing right now. This supersedes the per-monster
      // minimum it used to show, which read as "how much further can I go" but was not - you can be 20
      // units from losing one monster in one direction and have 90 in another. The two agree whenever a
      // single monster binds, which is the common case.
      leash_have = hold_sol.known
      leash_budget = 0
      if hold_sol.known {
        excess, _ := hold_worst(hold_cons[:], ppos)
        hold_sol.here = max(-excess, 0)
        leash_budget = hold_sol.here
      }
      // Map-wide giant overlay: throttled full-tile scan (giants can spawn far beyond the vision window).
      if now_frame - giants_at >= GIANT_SCAN_NS {
        radar_scan_giants(session, w, player, &giants)
        giants_at = now_frame
      }
      // Ranked gather sites, over the spawn ground the store has learned. Cubic in the anchor count, so
      // it runs on its own slow throttle and the overlay draws the cache in between.
      if L.hold_on && now_frame - session.gather_at >= GATHER_NS {
        session.gather_at = now_frame
        gather_sites(gather_window_anchors(session, ppos), gather_live_anchors(session, mobs[:]), GATHER_WANT, &session.gather_cache)
      }
      // Keep the collider sets fresh. allow_async keeps the frame off the ~200ms rebuild: a stale cache
      // kicks the background collider_scan_worker and serves the current one meanwhile. We drop the
      // returned live-window slice on the floor and DRAW from the persistent memory store instead, so
      // props stay on the map once seen instead of popping out at COLLIDER_RADIUS (collmem off falls back
      // to that same live window). Both are republished by the worker under exec_mutex, so the visible
      // subset is copied out here - drawing runs after we unlock.
      collect_area_colliders(session, w, ppos[0], ppos[2], allow_async = true)
      draw_obbs := make([dynamic]Obb, 0, 512, context.temp_allocator)
      collider_memory_visible(session, cam, scale, fw, fh, &draw_obbs)
      obbs = draw_obbs[:]
      // Terrain hillshade: rebuild the relief cells only when the view changed (static terrain). Reads
      // game memory, so it must run here (locked). Gated on the toggle + terrain offsets being pinned.
      if L.hillshade_on && terrain_ready(session) {
        if terrain_layer_stale(hill_cache, cam, scale, fw, fh) {
          radar_gather_hillshade(session, w, cam, scale, center, fw, fh, L.hillshade_z, L.hillshade_light, &hill_cells)
          terrain_layer_mark(&hill_cache, cam, scale, fw, fh)
        }
      } else if hill_cache.valid {
        clear(&hill_cells)
        hill_cache.valid = false
      }
      // No-walk overlay: same deal (static terrain, view-keyed rebuild), reading the attribute half of
      // the very same heightmap cells.
      if L.nowalk_on && terrain_ready(session) {
        if terrain_layer_stale(nowalk_cache, cam, scale, fw, fh) {
          radar_gather_nowalk(session, w, cam, scale, center, fw, fh, &nowalk_cells)
          terrain_layer_mark(&nowalk_cache, cam, scale, fw, fh)
        }
      } else if nowalk_cache.valid {
        clear(&nowalk_cells)
        nowalk_cache.valid = false
      }
      // Selected target: read m_pObjFocus + its position so we can ring it (it may sit outside the
      // gathered radius, so we resolve its position directly rather than relying on the mob list).
      focus = read_ptr_at(handle, w + uintptr(L.focus_off), pt)
      if focus != 0 {
        if fvt := read_ptr_at(handle, focus, pt); fvt >= base && fvt < base + uintptr(session.proc_info.module_size) {
          focus_pos, focus_pos_ok = engine.read_vec3(handle, focus + uintptr(L.pos_off))
        } else {
          focus = 0 // stale/freed pointer - don't ring it
        }
      }
    }
    // Per-frame counts, plotted so frame-time spikes can be correlated with a collider rebuild
    // (obbs jumps on the ~16-unit cache miss - the suspected stutter frame).
    tracy.PlotI("Radar_Movers", i64(len(mobs)))
    tracy.PlotI("Radar_Colliders", i64(len(obbs)))
    tracy.PlotI("Radar_Remembered", i64(len(session.collider_memory)))

    // --- Phase 4 click interaction (still locked): plain-click = target the mob under the cursor;
    // Shift+click = walk to the ground point. Only in View mode (the editors own left-click for their
    // own gestures) and not over a widget. focus_set_obj / write_dest_pos need exec_mutex, held here. ---
    shift_down := rl.IsKeyDown(.LEFT_SHIFT) || rl.IsKeyDown(.RIGHT_SHIFT)
    hover_obj = 0
    insp_pick = -1 // reset per-frame like hover_obj so a stale pick can't linger (obbs indices shift each frame)
    insp_lines = nil
    if live && !ui_owns_mouse && !typing && mode == .View {
      best := HIT_R // nearest mob dot under the cursor (hover ring + plain-click target)
      for m in mobs {
        sp := radar_w2s(cam, scale, center, m.pos[0], m.pos[2])
        dx := sp.x - mouse.x
        dy := sp.y - mouse.y
        dd := math.sqrt(dx * dx + dy * dy)
        if dd <= best {
          best = dd
          hover_obj = m.obj
          hover_pos = m.pos
        }
      }
      if rl.IsMouseButtonPressed(.LEFT) {
        if shift_down {
          if moveto_ready(session) { // walk to the world point under the cursor (broadcasts the walk)
            dest := [3]f32{mw[0], ppos[1], mw[1]}
            write_dest_pos(session, ppos, dest)
            remote_send_snapshot(session)
            append(&marks, Move_Mark{pos = dest, t = time.now()._nsec})
          }
        } else if hover_obj != 0 { // select the exact mob under the cursor (guarded write + srvsync)
          focus_set_obj(session, hover_obj, nil)
        }
      }
    }
    // --- sweep stroke sampling (still locked): extend the in-progress lane toward the cursor, resampling
    // every SWEEP_SAMPLE units and reach-validating each new node. It lives HERE rather than up with the
    // gesture because validation needs `w` (the CWorld*, read above) and the collider set. The release is
    // handled UNGATED - a drag that ends over a widget must still arm, or paint_active would stick. ---
    if paint_active {
      if live && rl.IsMouseButtonDown(.RIGHT) && !ui_owns_mouse && !typing {
        sweep_wip_extend(session, w, &paint_wip, mw[0], mw[1], ppos[1])
      }
      if !live { // detached mid-stroke: there is nothing left to validate the lane against
        paint_active = false
        sweep_wip_reset(&paint_wip)
      } else if !rl.IsMouseButtonDown(.RIGHT) {
        paint_active = false
        // Only a real stroke gets armed (or told off for being short). A press that never moved is just
        // a right-click on your own dot - discard it silently instead of nagging.
        if len(paint_wip.nodes) >= 2 {
          sweep_arm(session, &paint_wip) // trims the invalid tail, publishes, and prints the outcome
        }
        sweep_wip_reset(&paint_wip)
      }
    }
    // --- inspect mode (still locked): identify the collider box under the cursor. Read-only - it never
    // touches the reach filter. Pick the box (smallest footprint wins), read its identity live for the
    // tooltip, and on left-click echo the one-liner to the console (a persistent, copyable record). ---
    if mode == .Inspect && !ui_owns_mouse && !typing {
      insp_pick = obb_pick_at(obbs, mw[0], mw[1])
      if insp_pick >= 0 {
        o := obbs[insp_pick]
        insp_lines = collider_inspect_lines(session, o, ppos)
        // Left-click adds this box's KIND (type + m_dwIndex) to the ignore-list - it's dropped from the
        // collider set on the next scan, so every box like it vanishes from reach AND the radar. Persisted.
        // Identity comes off the box (obj_to_obb captured it), not a live re-read: a REMEMBERED box's CObj
        // may already be streamed out, and clicking one of those has to work exactly the same.
        if rl.IsMouseButtonPressed(.LEFT) {
          ty := o.ty
          idx := o.idx
          if added, ok := collider_ignore_toggle(session, ty, idx); !ok {
            fmt.printfln("[ignore] list full (max %d) - 'collignore clear' to reset", FLYFF_MAX_COLLIDER_IGNORE)
          } else if added {
            fmt.printfln("[ignore] added %s(%d) idx=%d - hidden from reach + radar (undo: 'collignore rm %d %d')", ot_name(ty), ty, idx, ty, idx)
          } else {
            fmt.printfln("[ignore] removed %s(%d) idx=%d", ot_name(ty), ty, idx)
          }
        }
      }
    }
    // Selected / hovered entity NAMES (resolved under the lock; read_mover_name is temp-allocated and
    // survives until this frame's free_all after the draw). Drawn beside their rings below.
    sel_name := ""
    if focus != 0 {
      if nm, ok := read_mover_name(session, focus); ok {
        sel_name = nm
      }
    }
    hover_name := ""
    if hover_obj != 0 && hover_obj != focus {
      if nm, ok := read_mover_name(session, hover_obj); ok {
        hover_name = nm
      }
    }
    // Penya + kill juice: penya_tick accrues the total and records gains (it also runs on the watcher,
    // both under this lock, so no double-count). kill_watch_tick records HAND kills (auto off) so the
    // laser/zap fire when farming manually too. Then drain any events newer than when we opened into the
    // "+penya" pops / kill lasers, and fire the chime / zap once per batch of new events.
    if live {
      penya_tick(session)
      kill_watch_tick(session, time.now()._nsec)
    }
    now_ev := time.now()._nsec
    // A whole frame's pops become ONE voice, so a five-corpse pull cannot stack five copies of a 1.2s
    // sample on top of each other. The count and the mean position shape that one voice instead: bigger
    // pull, slightly higher and louder; and it is panned towards where the money actually landed.
    penya_batch := 0
    penya_centre: [3]f32
    for ev in session.penya_events {
      if ev.seq > penya_seen {
        append(&pops, Penya_Pop{amount = ev.amount, t = now_ev, pos = ev.pos})
        penya_seen = ev.seq
        penya_batch += 1
        penya_centre += ev.pos
      }
    }
    if penya_batch > 0 {
      penya_centre /= f32(penya_batch)
    }
    play_zap := false
    for ev in session.kill_events {
      if ev.seq > kill_seen {
        append(&laser_fx, Laser_Fx{to = ev.pos, t = now_ev})
        kill_seen = ev.seq
        play_zap = true
      }
    }
    if audio_ok && L.sfx_on {
      if penya_batch > 0 {
        // Pan from where it landed relative to the view centre, in screen space so it agrees with what
        // you are looking at rather than with the world axes.
        screen := radar_w2s(cam, scale, center, penya_centre[0], penya_centre[2])
        penya_sfx_play(&penya_sfx, penya_batch, (screen.x - center.x) / max(center.x, 1), L.sfx_volume)
      }
      if play_zap {rl.PlaySound(snd_kill)}
    }

    ceye, clook: [3]f32
    cam_ok := false
    if show_cam {
      ceye, clook, cam_ok = read_camera(session)
    }

    // Bag fullness for the gauge. read_inventory_counts is a ~100KB RPM read, so throttle it (~2.5/s);
    // the last result persists across frames. No-op/hidden until 'findinv' has pinned the offsets.
    if live && L.inv_off != 0 && L.item_stride != 0 {
      if rl.GetTime() >= inv_next_read {
        if used, _, cap, ok := read_inventory_counts(session); ok {
          inv_used, inv_cap, inv_have = used, cap, true
        } else {
          inv_have = false
        }
        inv_next_read = rl.GetTime() + 0.4
      }
    } else {
      inv_have = false
    }

    // --- UI snapshot: everything gui_frame needs, captured HERE under the lock. The draw phase must
    // never read `session` (the watcher owns it the moment we unlock), so anything the widgets show has
    // to land in this struct first. Strings are either static or temp-allocated, which outlives the draw.
    gf := Gui_Frame {
      attached      = session.attached,
      ptr_size      = session.ptr_size,
      pid           = session.proc_info.pid,
      proc_name     = session.proc_info.name,
      groups        = setup_groups(session),
      opins         = optional_pins(session),
      setup_running = session.setup_running,
      setup_step    = session.setup_step,
      penya_show    = L.penya_off != 0 && session.penya_seeded, // pinned + read at least once
      penya_cur     = session.penya_last,
      inv_have      = inv_have,
      inv_used      = inv_used,
      inv_cap       = inv_cap,
      aggro_have    = aggro_have,
      aggro_on_me   = aggro_on_me,
      leash_have    = leash_have,
      leash_budget  = leash_budget,
      leash_fraction = leash_fraction,
      sfx_on        = L.sfx_on,
      nowalk_on     = L.nowalk_on,
      hillshade_on  = L.hillshade_on,
      collmem_on    = L.collider_memory_on,
      trail_on      = L.trail_on,
      mob_tint      = L.mob_tint,
      hold_on       = L.hold_on,
      fxlaser_on    = L.fx_laser_on,
      // Same predicate the hillshade draw itself gates on (see the nowalk_on branch above), so the
      // popup's "needs 'worldscan'" note cannot disagree with whether the relief actually renders.
      worldscan_ready = terrain_ready(session),
      attack_range  = L.attack_range,
      settings_yours = settings_snapshot_yours(session),
      fence_active  = session.fence.active,
      fence_shapes  = len(session.fence.shapes),
      fence_name    = strings.clone(session.fence.name, context.temp_allocator),
      player_have   = live && player != 0,
      player_pos    = ppos,
      alert         = session.alert, // POD, copied whole - see gui_alert_overlay
    }
    // Waypoint route. Cheap (a handful of rows), and unconditional rather than mode-gated: the toolbar
    // button carries the count in its tooltip whether or not the editor is open. Names are cloned into
    // temp because the draw phase runs unlocked and a deferred `waypoints delete` frees the real ones.
    {
      rows := make([dynamic]Gui_Waypoint_Row, 0, len(session.waypoint_set.waypoints), context.temp_allocator)
      for point in session.waypoint_set.waypoints {
        append(&rows, Gui_Waypoint_Row {
          name = strings.clone(point.name, context.temp_allocator),
          position = point.position,
          jump = point.move == .Jump,
          dwell = point.dwell,
          section = strings.clone(point.section, context.temp_allocator),
        })
      }
      gf.waypoint_rows = rows[:]
      gf.waypoint_count = len(rows)
      gf.waypoint_set_name = strings.clone(session.waypoint_set.name, context.temp_allocator)
      gf.waypoint_map_known = session.waypoint_set.map_known
      gf.waypoint_map_here = true // "not here" needs a map id to disagree with; absent one, never warn
      if session.waypoint_set.map_known {
        if here, ok := waypoint_current_map(session); ok {
          gf.waypoint_map_here = here == session.waypoint_set.map_id
        }
      }
      gf.waypoint_can_undo = len(session.waypoint_undo) > 0
      gf.waypoint_can_redo = len(session.waypoint_redo) > 0
      gf.waypoint_once = session.waypoint_set.once
      srows := make([dynamic]Gui_Section_Row, 0, len(session.waypoint_set.sections), context.temp_allocator)
      // Every section that HAS stops, not only the ones carrying a repeat: the panel is where you set a
      // repeat, so it has to list the sections that do not have one yet.
      for point in session.waypoint_set.waypoints {
        if point.section == "" {
          continue
        }
        known := false
        for s in srows {
          if s.name == point.section {
            known = true
            break
          }
        }
        if known {
          continue
        }
        append(&srows, Gui_Section_Row {
          name = strings.clone(point.section, context.temp_allocator),
          repeat = waypoint_section_repeat(session.waypoint_set, point.section),
        })
      }
      gf.waypoint_sections = srows[:]
    }
    // THE BEHAVIOUR'S ROUTE, for the overlay. Which one: whatever is RUNNING, else whatever the editor
    // has open - the running behaviour wins because seeing where the bot is actually walking beats
    // seeing where a document you have not started yet would. Reloaded only when the name changes, so
    // the common case is one string compare.
    {
      want := ""
      if session.script.active {
        want = session.script.route
      } else if ps.ed.open {
        want = ps.ed.doc.route
      }
      if want != route_preview_for {
        waypoint_set_free(&route_preview)
        delete(route_preview_for)
        route_preview_for = strings.clone(want)
        if want != "" {
          if set, ok := waypoint_read(want); ok {
            route_preview = set
          }
        }
      }
      gf.route_name = strings.clone(want, context.temp_allocator)
      gf.route_overlay_on = L.route_overlay_on
    }
    // Leaderboards (leaderboard.odin). The scalars are unconditional - the toolbar trophy reports the
    // live run in its tooltip whether or not the dialog is up - and cost nothing (they are already-held
    // fields plus two arithmetic helpers). The allocating four are gated on the dialog: lb_board is
    // mutated by the async fetch worker, so the draw phase must never see the live one.
    // Session farm statistics (stats.odin). Unconditional and cheap: the widget is on screen every
    // frame, and the series is a 120-entry POD array that costs one memcpy to carry. The species rows
    // allocate, so they are page-gated - and sorted HERE, under the lock, because a map has no order
    // and the draw phase must not be the thing that decides one from data it does not own.
    {
      now_stats := time.now()._nsec
      gf.stats_on = L.stats_on
      gf.stats_have = session.stats.started_at != 0
      gf.stats_clock_running = stats_clock_running(session, now_stats)
      gf.stats_kills = session.stats.kills
      gf.stats_penya = session.stats.penya
      gf.stats_elapsed_seconds = int(stats_elapsed(session.stats, now_stats) / 1_000_000_000)
      gf.stats_kills_per_minute = stats_kills_per_minute(session.stats, now_stats)
      gf.stats_penya_per_minute = stats_penya_per_minute(session.stats, now_stats)
      gf.stats_series = stats_series(session.stats, now_stats)
      gf.stats_peak_kills_per_minute = stats_peak_kills_per_minute(gf.stats_series)
      if gf.stats_have {
        gf.stats_since_last_kill_seconds = int(max(now_stats - session.stats.last_kill_at, 0) / 1_000_000_000)
      }
      if ps.stats_open {
        rows := make([dynamic]Gui_Stats_Species_Row, 0, len(session.stats.by_name), context.temp_allocator)
        for name, count in session.stats.by_name {
          append(&rows, Gui_Stats_Species_Row{name = strings.clone(name, context.temp_allocator), kills = count})
        }
        slice.sort_by(rows[:], proc(a, b: Gui_Stats_Species_Row) -> bool {return a.kills > b.kills})
        gf.stats_species = rows[:]
      }
    }

    gf.leaderboard_configured = L.leaderboard_url != ""
    gf.leaderboard_recording = session.lb_run.active
    gf.leaderboard_has_run = session.lb_run.active || session.lb_run.start_ns != 0
    gf.leaderboard_elapsed_sec = lb_elapsed_sec(session)
    gf.leaderboard_kills = session.lb_run.kills
    gf.leaderboard_penya = lb_penya(session)
    gf.leaderboard_kpm = lb_kpm(session)
    gf.leaderboard_peak_density = session.lb_run.max_density
    gf.leaderboard_species = len(session.lb_run.names)
    gf.leaderboard_busy = session.lb_net_busy
    gf.leaderboard_submitted = session.lb_run.submitted
    gf.leaderboard_sort = session.lb_board_sort
    if ps.leaderboard_open {
      gf.leaderboard_status = strings.clone(lb_status_str(session), context.temp_allocator)
      gf.leaderboard_url = strings.clone(L.leaderboard_url, context.temp_allocator)
      gf.leaderboard_rows = slice.clone(session.lb_board[:], context.temp_allocator)
      // The submit box defaults to the character's own name - it is the name everyone else on the board
      // will know you by, and it is right there in memory. One name read per frame, dialog-only.
      if live && player != 0 && L.name_off != 0 {
        if nm, ok := engine.read_obj_name(handle, session.ptr_size, player, L.name_off); ok {
          gf.player_name = strings.clone(nm, context.temp_allocator)
        }
      }
    }
    // Species names on screen, for the editor's mob-name picker. Free: the blips are already gathered
    // and name_cache is already warm from the label pass, so this is a dedupe over what we have.
    // Unclassified counts - it only means the AI gate is not pinned yet, not that it is not a monster.
    {
      names := make([dynamic]string, 0, 16, context.temp_allocator)
      for m in mobs {
        if m.kind != .Monster && m.kind != .Unclassified {
          continue
        }
        nm, nok := radar_name_cached(&name_cache, session, m.obj, now_frame)
        if !nok || nm == "" || name_list_contains(names[:], nm) {
          continue
        }
        append(&names, strings.clone(nm, context.temp_allocator))
      }
      gf.nearby_names = names[:]
    }
    // Behaviour run state. The strings are CLONED into temp: the watcher thread frees and replaces
    // run.name / run.last_line whenever the program moves on, and the draw phase runs unlocked.
    if run := &session.script; run.active {
      gf.script_active = true
      gf.script_paused = run.paused
      // A GLOBAL interrupt has control - the behaviour is suspended mid-step, not advancing. Read off
      // the session rather than the run, because a global outlives any one behaviour.
      gf.script_in_watcher = session.global_active >= 0
      gf.script_name = strings.clone(run.name, context.temp_allocator)
      gf.script_line = strings.clone(run.last_line, context.temp_allocator)
      // Position WITHIN the active rule, which is the only position a rule list has.
      if rule := run.active_rule >= 0 && run.active_rule < len(run.rules) ? &run.rules[run.active_rule] : nil; rule != nil {
        gf.script_pc = min(run.pc + 1, len(rule.steps))
        gf.script_len = len(rule.steps)
      }
      if step := rules_current_step(run); step != nil {
        gf.script_node = step.id
      }
      // The whole rule list, in the order it is read. Same temp-clone rule as the strings above.
      gf.rule_count = min(len(run.rules), GUI_MAX_RULE_ROWS)
      for i in 0 ..< gf.rule_count {
        r := &run.rules[i]
        gf.rules[i] = Gui_Rule_Row {
          label = strings.clone(r.label, context.temp_allocator),
          fires = r.fires,
          live  = run.active_rule == i,
        }
      }
    }
    // The run trace, OUTSIDE the `run.active` block on purpose: the whole point of a session-scoped ring
    // is that the last rows survive the run ending, and that is exactly when the editor is being read.
    // Copied by value - the rows own nothing, so there is no clone and no lifetime to get wrong.
    {
      rows := script_trace_recent(&session.script_trace, GUI_TRACE_ROWS)
      gf.trace_count = len(rows)
      gf.trace_total = min(session.script_trace.written, SCRIPT_TRACE_ROWS)
      for r, i in rows {
        gf.trace[i] = r
      }
    }
    // Armed global interrupts. Cloned into temp for the same reason script_name is: armed_watcher_reload frees
    // and replaces these whenever the enabled set changes, and the draw runs unlocked.
    gf.armed_watcher_count = session.armed_watcher_count
    for i in 0 ..< session.armed_watcher_count {
      g := &session.armed_watchers[i]
      gf.armed[i] = Gui_Armed_Row {
        name    = strings.clone(g.doc, context.temp_allocator),
        trigger = strings.clone(armed_watcher_trigger_text(g^, context.temp_allocator), context.temp_allocator),
        fires   = g.fires,
        ok      = g.ok,
        why     = strings.clone(g.why, context.temp_allocator),
      }
    }
    // Block RUNNABILITY for the node editor's palette + inspector. Evaluated HERE because every
    // def.avail reads the session (attached? which offsets are pinned?), and the draw phase may not.
    // Cheap - a few dozen field comparisons - and going through script_block_gate keeps the palette's
    // dim marks in lockstep with what `script blocks` prints and what `script run` refuses to start.
    //
    // This is NOT what decides whether a block can be PLACED - the editor gates that on def.not_built,
    // which is static and readable from the draw phase directly. A block that only needs an attach or a
    // finder is placeable and merely draws dimmed with its reason.
    for def in ACTIONS {
      gf.action_usable[def.kind], gf.action_why_not[def.kind] =
        script_block_gate(session, def.avail, def.not_built, def.not_built_why)
    }
    for def in EVENTS {
      gf.event_usable[def.kind], gf.event_why_not[def.kind] =
        script_block_gate(session, def.avail, def.not_built, def.not_built_why)
    }
    jump_at_s := session.jump_fired_at // player-dot hop animation (set by cli_jump / look-alive)
    prop_ok_s := live ? prop_gate_ready(session) : false
    // Sweep lane: the node list is CLONED into temp because the watcher's sweep_tick reallocs/mutates the
    // live one (erase marks + a completion clear) and the draw below runs after we unlock - same reason as
    // the obbs clone above. The in-progress stroke needs no clone: paint_wip is radar-local.
    sweep_on_s := session.sweep_on
    sweep_nodes_s: []Sweep_Node
    if sweep_on_s {
      sweep_nodes_s = slice.clone(session.sweep_path[:], context.temp_allocator)
    }
    // aoe_roam's ground zones. CLONED for the same reason as the sweep lane: the watcher thread appends
    // to and rewrites the live array from act_aoe_roam_poll, and the draw below runs after we unlock.
    // Drawing these is the only way to SEE whether the placement is doing its job - the verb's whole
    // claim is that consecutive zones do not overlap, and a picture says that at a glance.
    aoe_zones_s := slice.clone(session.aoe_zones[:], context.temp_allocator)

    // Release exec_mutex for the draw/present so the watcher thread can run auto_tick this frame. All
    // session reads below (session.fence.shapes) have no concurrent writer: the radar's own fence writes
    // are above (locked) and the watcher only reads the fence.
    sync.mutex_unlock(&session.exec_mutex)

    // Composite the lane's swath off-screen (see paint_rt). BEFORE BeginDrawing on purpose: BeginTextureMode
    // rebinds the framebuffer and flushes raylib's batch, and doing that in the middle of the map layer
    // costs two extra flushes a frame for nothing. Reads only the snapshot cloned above and paint_wip,
    // which is radar-local - so the unlock above is not a problem.
    paint_baked := false
    if sweep_on_s || len(paint_wip.nodes) > 1 {
      if radar_ensure_render_texture(&paint_rt, i32(fw), i32(fh)) {
        rl.BeginTextureMode(paint_rt)
        rl.ClearBackground(rl.Color{0, 0, 0, 0})
        if sweep_on_s {
          radar_bake_sweep(sweep_nodes_s, L.attack_range, cam, scale, center, fw, fh, now_frame)
        }
        if len(paint_wip.nodes) > 1 {
          radar_bake_sweep(paint_wip.nodes[:], L.attack_range, cam, scale, center, fw, fh, now_frame)
        }
        rl.EndTextureMode()
        paint_baked = true
      }
    }

    // --- draw --- (bare block so tracy.ZoneN("Radar_Draw") scopes the whole present; inner code
    // keeps its existing indentation - the braces exist only to bound the profiling zone)
    { tracy.ZoneN("Radar_Draw")
    rl.BeginDrawing()
    rl.ClearBackground(rl.Color{12, 16, 22, 255})
    // terrain hillshade relief (bottom layer; colourless, under crosshair/obstacles/fences/dots)
    if L.hillshade_on {
      for c in hill_cells {
        rl.DrawRectangleRec(c.rect, c.col)
      }
    }
    // no-walk overlay: the walk-blocking attribute cells, over the relief (it shades them) and under
    // everything semantic, so a hazard wash never hides a mob dot or a fence edge.
    if L.nowalk_on {
      for c in nowalk_cells {
        rl.DrawRectangleRec(c.rect, c.col)
      }
    }
    // screen-center crosshair (the current camera focus)
    rl.DrawLineV({center.x, 0}, {center.x, fh}, rl.Color{28, 38, 50, 255})
    rl.DrawLineV({0, center.y}, {fw, center.y}, rl.Color{28, 38, 50, 255})

    // obstacles: solid blockers (real collision mesh / OT_CTRL) as a filled purple box + bright outline;
    // walk-through props (GMT_ERROR - the game paths straight through them) as a faint grey outline only.
    // Both are shown so you can see the field, but the fill tells you which actually blocks. Each box is
    // drawn ORIENTED by its own OBB axes (yaw about Y), matching the collision oracle and the tdbg map.
    for o in obbs {
      if o.ext[0] <= 0.01 && o.ext[2] <= 0.01 {
        continue // degenerate / uninitialised OBB (nothing to draw; would be a stray dot at the origin)
      }
      radar_draw_obb(o, cam, scale, center)
    }
    // inspect mode: highlight the box under the cursor (its identity tooltip is drawn later, near the cursor)
    if mode == .Inspect && insp_pick >= 0 && insp_pick < len(obbs) {
      radar_draw_obb_hi(obbs[insp_pick], cam, scale, center)
    }

    // render-camera overlay (F)
    if show_cam && cam_ok {
      radar_draw_camera(ceye, clook, cam, scale, center)
    }

    // committed fence shapes
    for s in session.fence.shapes {
      radar_draw_shape(s, cam, scale, center)
    }
    // The hold overlay: where you can stand and still keep the whole train (leash.odin). Drawn in this
    // layer - over the fence, under the range ring, the trail and every blip - so it can never hide a
    // monster. The per-monster marks (who is leaving, what is safe to add) are in the blip loop below.
    if L.hold_on {
      // Ranked gather sites first, so the live region sits on top of them. Only the best one gets its
      // reach circle: five overlapping 120-unit circles is not a picture anyone can read.
      for site, i in session.gather_cache {
        sp := radar_w2s(cam, scale, center, site.pos[0], site.pos[2])
        col := HOLD_SITE_COL
        if i > 0 {
          col.a = 150
        }
        if i == 0 {
          radar_ring(sp, LEASH_RETURN_TO_BEGIN * scale, rl.Color{col.r, col.g, col.b, 70})
        }
        // a small diamond, so a site never reads as a monster dot
        rl.DrawLineEx({sp.x - 5, sp.y}, {sp.x, sp.y - 5}, 1.5, col)
        rl.DrawLineEx({sp.x, sp.y - 5}, {sp.x + 5, sp.y}, 1.5, col)
        rl.DrawLineEx({sp.x + 5, sp.y}, {sp.x, sp.y + 5}, 1.5, col)
        rl.DrawLineEx({sp.x, sp.y + 5}, {sp.x - 5, sp.y}, 1.5, col)
        radar_label(sp.x + 8, sp.y - 8, fmt.ctprintf("%d live / %d", site.live, site.ground), col)
      }
      if hold_sol.known {
        cs := radar_w2s(cam, scale, center, hold_sol.center[0], hold_sol.center[2])
        // The region. Fan fill first (winding may cull it - see radar_draw_camera), then the outline,
        // which always shows, so the shape is legible either way.
        fill := rl.Color{HOLD_COL.r, HOLD_COL.g, HOLD_COL.b, HOLD_FILL_A}
        for i in 0 ..< len(hold_ring) {
          j := (i + 1) % len(hold_ring)
          a := radar_w2s(cam, scale, center, hold_ring[i][0], hold_ring[i][1])
          b := radar_w2s(cam, scale, center, hold_ring[j][0], hold_ring[j][1])
          rl.DrawTriangle(cs, b, a, fill) // b before a: world CCW is screen CW (radar_w2s flips z)
          rl.DrawLineEx(a, b, 1.5, HOLD_COL)
        }
        // The circle that is actually squeezing you, and only that one.
        for c in hold_cons {
          if c.obj == hold_sol.limiter && c.kind == hold_sol.limiter_kind {
            lc := radar_w2s(cam, scale, center, c.center[0], c.center[2])
            radar_ring(lc, c.radius * scale, rl.Color{HOLD_LIMIT_COL.r, HOLD_LIMIT_COL.g, HOLD_LIMIT_COL.b, 90})
            break
          }
        }
        // The best spot, and how far you are off it.
        pv := radar_w2s(cam, scale, center, ppos[0], ppos[2])
        if engine.dist_horizontal(ppos, hold_sol.center) > 4 {
          rl.DrawLineEx(pv, cs, 1, rl.Color{HOLD_COL.r, HOLD_COL.g, HOLD_COL.b, 110})
        }
        rl.DrawLineEx({cs.x - 6, cs.y}, {cs.x + 6, cs.y}, 1.5, HOLD_COL)
        rl.DrawLineEx({cs.x, cs.y - 6}, {cs.x, cs.y + 6}, 1.5, HOLD_COL)
        label := hold_sol.feasible \
          ? fmt.ctprintf("hold %d  %.0f u", hold_sol.held, hold_sol.slack) \
          : fmt.ctprintf("hold %d  losing %d", hold_sol.held, hold_sol.dropped)
        radar_label(cs.x + 9, cs.y - 8, label, hold_sol.feasible ? HOLD_COL : HOLD_BREAK_COL)
      }
    }
    // sweep lane: the armed route (snapshot) and, over it, the stroke currently being painted. Drawn in
    // this layer - i.e. UNDER the attack-range ring, the trail and every blip - so a lane never hides a
    // mob. Brush width is the live attack_range, so dragging the slider re-widens the paint immediately.
    if paint_baked {
      // The whole swath, its alpha applied once. Flipped source height is raylib's y-convention for a
      // render texture; the WHITE-with-alpha tint is what turns the opaque bake translucent.
      rl.DrawTextureRec(paint_rt.texture, {0, 0, fw, -fh}, {0, 0}, rl.Color{255, 255, 255, PAINT_SWATH_A})
    }
    if sweep_on_s {
      radar_draw_sweep(sweep_nodes_s, L.attack_range, cam, scale, center, fw, fh, now_frame, paint_baked)
    }
    if len(paint_wip.nodes) > 1 {
      radar_draw_sweep(paint_wip.nodes[:], L.attack_range, cam, scale, center, fw, fh, now_frame, paint_baked)
    }
    // eraser hover: highlight the shape a click would delete
    if mode == .Fence && tool == .Eraser {
      if hi := fence_shape_at(session.fence, mw[0], mw[1]); hi >= 0 {
        radar_draw_erase_hover(session.fence.shapes[hi], cam, scale, center)
      }
    }
    // in-progress polygon (Fence mode)
    if mode == .Fence && tool == .Polygon && len(poly_wip) > 0 {
      pinc, pavo, _ := radar_fence_tag(tag_i)
      col := fence_shape_color(pinc, pavo)
      for i in 0 ..< len(poly_wip) {
        a := radar_w2s(cam, scale, center, poly_wip[i][0], poly_wip[i][1])
        rl.DrawCircleV(a, 3, col)
        if i > 0 {
          b := radar_w2s(cam, scale, center, poly_wip[i - 1][0], poly_wip[i - 1][1])
          rl.DrawLineEx(b, a, 1.5, col)
        }
      }
      last := radar_w2s(cam, scale, center, poly_wip[len(poly_wip) - 1][0], poly_wip[len(poly_wip) - 1][1])
      rl.DrawLineEx(last, mouse, 1, rl.Color{col.r, col.g, col.b, 120}) // rubber-band to cursor
    }
    // in-progress circle/rect drag (Fence mode)
    if mode == .Fence && drag_active && (tool == .Circle || tool == .Rect) {
      dinc, davo, _ := radar_fence_tag(tag_i)
      col := fence_shape_color(dinc, davo)
      sp := radar_w2s(cam, scale, center, drag_start[0], drag_start[1])
      if tool == .Circle {
        dx := mw[0] - drag_start[0]
        dz := mw[1] - drag_start[1]
        rl.DrawCircleLinesV(sp, math.sqrt(dx * dx + dz * dz) * scale, col)
      } else {
        rl.DrawRectangleLinesEx({min(sp.x, mouse.x), min(sp.y, mouse.y), abs(mouse.x - sp.x), abs(mouse.y - sp.y)}, 1.5, col)
      }
    }

    // waypoint routes: the ordered flags and the path between them. Drawn in this layer - over the fence
    // and the sweep lane, under the range ring, the trail and every blip - so a route never hides a mob.
    //
    // TWO of them, and in this order. The BEHAVIOUR'S route goes down first, in violet and faint: it is
    // where the bot will walk, which is background while you are doing anything else. The EDITING set
    // goes on top in amber, because those are the flags a click would move and they must never be
    // ambiguous. When they are the same route the editing copy simply covers it.
    //
    // Reading session.waypoint_set unlocked is safe for the same reason session.fence.shapes is: the only
    // writer is this window's own input phase, which ran above the unlock.
    if len(route_preview.waypoints) > 0 {
      radar_draw_waypoints(route_preview, L.route_overlay_on ? .Route_Bright : .Route_Dim, -1, cam, scale, center)
    }
    radar_draw_waypoints(session.waypoint_set, mode == .Waypoint ? .Editing : .Idle, waypoint_hover, cam, scale, center)

    // GROUND ZONES dropped by aoe_roam, newest brightest. Each fades out over its own lifetime, so what
    // you see is what is still burning - and two rings that overlap are the verb failing at the one thing
    // it exists to do. Drawn under the range ring and the blips: this is ground, not a thing.
    if len(aoe_zones_s) > 0 {
      now_ns := time.now()._nsec
      for z in aoe_zones_s {
        age := f32(now_ns - z.t) / f32(AOE_ZONE_DRAW_NS)
        if age >= 1 {
          continue
        }
        c := radar_w2s(cam, scale, center, z.pos[0], z.pos[2])
        fade := u8((1 - age) * 150)
        rl.DrawCircleLinesV(c, AOE_ZONE_DRAW_RADIUS * scale, rl.Color{AOE_ZONE_COL.r, AOE_ZONE_COL.g, AOE_ZONE_COL.b, fade})
      }
    }

    // attack_range ring - your configured reach around the player (drives the picker; 'set attack_range').
    // `live`-gated like the dot below: offline ppos is {0,0,0}, and a reach ring around a character who
    // is not there is a drawing of a fact we do not have.
    if live && L.attack_range > 0 {
      pc := radar_w2s(cam, scale, center, ppos[0], ppos[2])
      rl.DrawCircleLinesV(pc, L.attack_range * scale, RANGE_COL)
    }

    // player-path trail: a faint fading breadcrumb behind the player, anchored at the live player point
    // and walking back through the crumbs. Alpha fades with cumulative distance-from-player (trail_fade
    // exponent). Drawn here (under the density-hue/blip loop below) so mob + player dots render on top.
    if L.trail_on && L.trail_len > 0 && len(trail) >= 1 {
      prev_w := [2]f32{ppos[0], ppos[2]}
      prev_s := radar_w2s(cam, scale, center, prev_w[0], prev_w[1])
      acc: f32 = 0
      for i := len(trail) - 1; i >= 0; i -= 1 {
        cur_w := [2]f32{trail[i][0], trail[i][2]}
        cur_s := radar_w2s(cam, scale, center, cur_w[0], cur_w[1])
        dx := prev_w[0] - cur_w[0]
        dz := prev_w[1] - cur_w[1]
        acc += math.sqrt(dx * dx + dz * dz)
        frac := clamp(acc / L.trail_len, 0, 1)
        col := TRAIL_COL
        col.a = u8(f32(TRAIL_MAX_A) * math.pow(1 - frac, max(L.trail_fade, 0.01)))
        rl.DrawLineEx(prev_s, cur_s, TRAIL_W, col)
        if acc >= L.trail_len {break}
        prev_w = cur_w
        prev_s = cur_s
      }
    }

    // density-hue (display toggle): per-blip local pack size (monster blips within density_radius), so
    // each mob dot can be tinted by how crowded its spot is - the same metric compute_densities feeds the
    // picker, counted over what the radar shows. O(n^2) over tens of blips, only while the mode is on.
    hue_pack: []int
    hue_maxpack := 1 // densest pack in view -> the adaptive hue scale normalises against it
    if L.mob_tint == .Density {
      hr2 := density_radius(L.attack_range)
      hr2 *= hr2
      hp := make([]int, len(mobs), context.temp_allocator)
      for a, i in mobs {
        if a.kind != .Monster && a.kind != .Unclassified {
          continue
        }
        c := 0
        for b in mobs {
          if b.kind != .Monster && b.kind != .Unclassified {
            continue
          }
          dx := a.pos[0] - b.pos[0]
          dz := a.pos[2] - b.pos[2]
          if dx * dx + dz * dz <= hr2 {
            c += 1 // counts itself, so a lone mob is pack 1
          }
        }
        hp[i] = c
        hue_maxpack = max(hue_maxpack, c)
      }
      hue_pack = hp
    }

    // movers: coloured/sized by kind (red mob, azure player w/ facing arrow, grey pet/npc). Gate-eligible
    // mobs (monsters / unclassified) outside the fence are dimmed so the editor previews the target gate;
    // ones the reach check can't reach are drawn faded (R toggles). With density-hue on, a gate-eligible
    // mob's base red is replaced by its pack-size tint before the fence/reach dimming is applied.
    have_fence := len(session.fence.shapes) > 0
    leash_now := time.now()._nsec // once for the whole loop; the return marker is the only reader
    for m, i in mobs {
      p := radar_w2s(cam, scale, center, m.pos[0], m.pos[2])
      col, radius := radar_blip_style(m.kind)
      gate_eligible := m.kind == .Monster || m.kind == .Unclassified
      if gate_eligible && !m.name_match {
        // active name filter, and this monster isn't in it -> dim it (not a target). Skips density hue.
        rl.DrawCircleV(p, radius, FILTER_DIM_COL)
        continue
      }
      // The tint modes all paint this one pixel, so they are a switch, not a stack. .Leash recomputes
      // the ratio from the FRESH blip position rather than using one cached by the tracker: the anchors
      // only move at 10Hz but the monster moves every frame, and the two distance calcs it costs need
      // no process reads at all (the anchors are already in hand).
      leash_state: Leash_State
      if gate_eligible {
        switch L.mob_tint {
        case .Density:
          col = radar_density_color(hue_pack[i], hue_maxpack)
        case .Leash:
          if st, seen := session.leash[m.obj]; seen {
            leash_state = st
            // known == false means neither anchor exists yet. The dot KEEPS ITS BASE COLOUR then, so a
            // monster we know nothing about is never painted a reassuring green.
            if ratio, known := leash_ratio(st, m.pos); known {
              col = radar_leash_color(ratio)
            }
          }
        case .None:
        }
      }
      if have_fence && gate_eligible && !fence_geom_contains(session.fence, m.pos[0], m.pos[2]) {
        col = rl.Color{90, 96, 105, 200} // outside the fence -> dimmed (would be skipped)
      } else if m.reach_tested && !m.reachable {
        col.a = 70 // unreachable per the collision check (terrain/obstacle in the way) -> faded
      }
      rl.DrawCircleV(p, radius, col)
      // Aggro ring: this mob is coming for US, so the picker's rung 1 will take it next. Drawn as a ring
      // rather than a recolour so it composes with the density hue / fence dim / reach fade above, and
      // so the one thing you'd want to eyeball ("is it actually detecting aggro?") is visible at a glance.
      if m.aggro {
        radar_ring(p, radius + 4, AGGRO_COL)
      }
      // Leash-return marker: this monster just gave up and is walking home. Drawn as a fading ring plus
      // a line to the home point, because the line is the whole proof - the destination it is walking to
      // IS the m_vPosBegin the tracker just latched, so watching the line land where the monster stops is
      // how you tell a correct anchor from a guessed one. See leash.odin.
      if L.mob_tint == .Leash && leash_state.returning {
        age := leash_now - leash_state.returning_at
        if age >= 0 && age < LEASH_RETURN_MARK_NS {
          fade := 1 - f32(age) / f32(LEASH_RETURN_MARK_NS)
          mark := LEASH_RETURN_COL
          mark.a = u8(f32(LEASH_RETURN_COL.a) * fade)
          radar_ring(p, radius + 7, mark)
          hp_screen := radar_w2s(cam, scale, center, leash_state.home[0], leash_state.home[2])
          rl.DrawLineEx(p, hp_screen, 1.5, mark)
        }
      }
      // NO PER-MONSTER HOLD MARKS, deliberately. Rings reading "this one would cost you room" answer a
      // question nobody stops to ask: a pull is collect-everything-then-kill at speed, not a sequence of
      // decisions taken while reading a map. The geometry that ranking encoded now lives where it can act
      // without being looked at - pull_best refuses a clump that would cost the pile (script_blocks.odin)
      // - and what stays on screen is the region itself, which is for choosing a spot between runs.
      if m.kind == .Player && m.has_angle {
        radar_draw_arrow(p, m.angle, 11, 4, col) // other players get a facing arrow too
      }
    }

    // Map-wide giant overlay: draw every cached "Giant *" monster (see radar_scan_giants) with a gold ring +
    // name so it stands out. A giant beyond the visible map region is rim-clamped to the window edge with an
    // arrow + distance, so a far hunt target is always locatable no matter the zoom/pan.
    map_rect := rl.Rectangle{0, 0, fw, fh}
    for g in giants {
      gs := radar_w2s(cam, scale, center, g.pos[0], g.pos[2])
      on_screen := gs.x >= map_rect.x && gs.x <= map_rect.x + map_rect.width && gs.y >= 0 && gs.y <= fh
      if on_screen {
        rl.DrawCircleV(gs, 4, GIANT_COL)
        radar_ring(gs, 8, GIANT_COL)
        radar_ring(gs, 10, GIANT_COL)
        radar_label(gs.x + 13, gs.y - 8, fmt.ctprintf("%s", g.name), GIANT_COL)
      } else {
        // Clamp the marker onto the map-region edge along the line from the screen center to the giant.
        mrg := f32(14) // margin so the clamped marker + label stay fully inside the region
        cx := center.x
        cy := center.y
        dx := gs.x - cx
        dy := gs.y - cy
        len2 := math.sqrt(dx * dx + dy * dy)
        if len2 < 0.001 {
          continue
        }
        ux := dx / len2
        uy := dy / len2
        // Parametric clamp to the region rectangle (left region only, [mrg, width-mrg] x [mrg, fh-mrg]).
        tmax := f32(1e30)
        if ux > 0.001 {tmax = min(tmax, (map_rect.width - mrg - cx) / (ux * len2))} else if ux < -0.001 {tmax = min(tmax, (mrg - cx) / (ux * len2))}
        if uy > 0.001 {tmax = min(tmax, (fh - mrg - cy) / (uy * len2))} else if uy < -0.001 {tmax = min(tmax, (mrg - cy) / (uy * len2))}
        tmax = clamp(tmax, 0, 1)
        ep := rl.Vector2{cx + dx * tmax, cy + dy * tmax}
        // radar_draw_arrow takes a game-angle in DEGREES; its tip points along screen dir (sin, cos) of a_deg
        // (north-up projection). Solve for the tip to point outward along (ux, uy): a_deg = deg(atan2(ux, uy)).
        radar_draw_arrow(ep, math.to_degrees(math.atan2(ux, uy)), 12, 6, GIANT_COL)
        radar_ring(ep, 6, GIANT_COL)
        gd := engine.dist_horizontal(g.pos, ppos)
        label := fmt.ctprintf("%s (%.0fu)", g.name, gd)
        lw := radar_text_w(label)
        // Nudge the label inward so it never spills off the region edge.
        lx := clamp(ep.x + 10, map_rect.x + 2, map_rect.width - lw - 2)
        radar_label(lx, clamp(ep.y - 8, 2, fh - 16), label, GIANT_COL)
      }
    }

    // selected target (m_pObjFocus) - a bright yellow ring + its name, so you can see what's locked
    if focus != 0 && focus_pos_ok {
      fp := radar_w2s(cam, scale, center, focus_pos[0], focus_pos[2])
      radar_ring(fp, 9, SEL_COL)
      radar_ring(fp, 11, SEL_COL)
      if sel_name != "" {
        radar_label(fp.x + 13, fp.y - 8, fmt.ctprintf("%s", sel_name), SEL_COL)
      }
    }

    // player dot + facing arrow (m_fAngle; same convention as the tdbg HTML: on-screen dir = angle+180).
    // On a jump (cli_jump / look-alive), lift the dot along a 0.6s sine hump and drop a shrinking ground
    // shadow at the true position, so every confirmed jump reads on the radar.
    //
    // Not drawn at all while offline: ppos falls back to {0,0,0} with no process, and a white dot at the
    // world origin is not "no data", it is a confident claim about where you are standing.
    if live {
      pp := radar_w2s(cam, scale, center, ppos[0], ppos[2])
      if jump_at_s != 0 {
        jage := time.now()._nsec - jump_at_s
        if jage >= 0 && jage <= JUMP_ANIM_NS {
          arc := math.sin(f32(jage) / f32(JUMP_ANIM_NS) * math.PI) // 0 -> 1 -> 0 hump
          rl.DrawCircleV(pp, 5 * (1 - arc * 0.5), rl.Color{0, 0, 0, 90}) // shrinking shadow at the ground
          pp.y -= arc * JUMP_LIFT_PX // lift the dot + arrow drawn just below
        }
      }
      if has_angle {
        radar_draw_arrow(pp, pangle, 17, 6, rl.RAYWHITE)
      }
      rl.DrawCircleV(pp, 5, rl.WHITE)
    }

    // hover ring: the mob a plain left-click would target (view mode) + its name
    if hover_obj != 0 {
      hpv := radar_w2s(cam, scale, center, hover_pos[0], hover_pos[2])
      radar_ring(hpv, 7, HOVER_COL)
      if hover_name != "" {
        radar_label(hpv.x + 10, hpv.y - 8, fmt.ctprintf("%s", hover_name), HOVER_COL)
      }
    }
    // move-destination markers (shift-click) - shrinking cyan crosshair, fades out. Prune expired.
    now_ns := time.now()._nsec
    for i := len(marks) - 1; i >= 0; i -= 1 {
      age := now_ns - marks[i].t
      if age > MARK_TTL {
        ordered_remove(&marks, i)
        continue
      }
      frac := f32(age) / f32(MARK_TTL)
      mp := radar_w2s(cam, scale, center, marks[i].pos[0], marks[i].pos[2])
      col := MARK_COL
      col.a = u8(200 * (1 - frac))
      rl.DrawCircleLinesV(mp, (1 - frac) * 10 + 2, col)
      rl.DrawLineV({mp.x - 5, mp.y}, {mp.x + 5, mp.y}, col)
      rl.DrawLineV({mp.x, mp.y - 5}, {mp.x, mp.y + 5}, col)
    }
    // "+penya" pops - gold text, rises + fades. Prune expired.
    for i := len(pops) - 1; i >= 0; i -= 1 {
      age := now_ns - pops[i].t
      if age > POP_TTL {
        ordered_remove(&pops, i)
        continue
      }
      frac := f32(age) / f32(POP_TTL)
      sp := radar_w2s(cam, scale, center, pops[i].pos[0], pops[i].pos[2])
      col := PENYA_COL
      col.a = u8(255 * (1 - frac))
      txt := fmt.ctprintf("+%s penya", commafy(pops[i].amount))
      radar_label(sp.x - radar_text_w(txt) * 0.5, sp.y - frac * 30 - 22, txt, col)
    }
    // kill laser beams - a magenta line from the player to where each mob died, thinning + fading out.
    // Prune expired regardless; only draw when the Laser FX toggle is on. Origin is the player's ground
    // point (not the jump-lifted dot).
    pg := radar_w2s(cam, scale, center, ppos[0], ppos[2])
    for i := len(laser_fx) - 1; i >= 0; i -= 1 {
      age := now_ns - laser_fx[i].t
      if age > LASER_TTL {
        ordered_remove(&laser_fx, i)
        continue
      }
      if !L.fx_laser_on {
        continue
      }
      frac := f32(age) / f32(LASER_TTL)
      to := radar_w2s(cam, scale, center, laser_fx[i].to[0], laser_fx[i].to[2])
      col := LASER_COL
      col.a = u8(255 * (1 - frac))
      rl.DrawLineEx(pg, to, 2.5 * (1 - frac) + 0.5, col)
    }

    // inspect mode: the active-mode banner. The per-collider identity readout is an ImGui tooltip now
    // (gui_frame does not own it - it is cursor-anchored map data, so it is drawn here).
    if mode == .Inspect {
      radar_label(10, fh - 26, insp_pick >= 0 ? "INSPECT - click to ignore this kind" : "INSPECT - hover a purple box", rl.Color{90, 220, 255, 255})
      if insp_lines != nil {
        imgui.SetNextWindowPos({mouse.x + 16, mouse.y + 12}, .Always)
        if imgui.Begin("##inspect", nil, {.NoTitleBar, .NoResize, .NoMove, .NoScrollbar, .NoSavedSettings, .AlwaysAutoResize, .NoNavInputs, .NoMouseInputs, .NoDocking}) {
          for l in insp_lines {
            imgui.TextUnformatted(l)
          }
        }
        imgui.End()
      }
    }

    // waypoint mode: the active-mode banner, same slot and same job as the inspector's above.
    if mode == .Waypoint {
      radar_label(
        10,
        fh - 26,
        waypoint_hover >= 0 ? "WAYPOINTS - drag to move, right-click for details" : "WAYPOINTS - click to place a flag",
        WAYPOINT_COL,
      )
    }

    // === UI === (see gui.odin). Built here in the UNLOCKED phase from the gf snapshot; every action it
    // wants lands in ps.pending and is drained under exec_mutex below, exactly like a typed REPL line.
    gui_frame(session, &ps, &gf, Gui_View{mode = &mode, cam_lock = &cam_lock, recenter = &recenter_req, tool = &tool, tag = &tag_i})
    // AFTER gui_frame, not inside it: gui_frame returns early for the editor, the browser and every
    // dialog, and an alert that disappears whenever one of those is open is not doing its job. It draws
    // on the foreground list and takes no input, so it cannot swallow a click meant for anything below.
    gui_alert_overlay(&gf, time.now()._nsec, rl.GetTime(), L.alert_scale)
    imgui_rl.end() // renders the ImGui draw data through rlgl - must be inside Begin/EndDrawing

    rl.EndDrawing()
    } // end Radar_Draw zone scope (free_all / relock / drain below run outside the draw zone)

    free_all(context.temp_allocator) // reclaim this frame's mob array + collider snapshot + HUD strings
    sync.mutex_lock(&session.exec_mutex) // re-acquire before the next iteration (and for run_cli to unlock)

    // Drain deferred widget commands now that we hold exec_mutex again (matches REPL discipline). The
    // pending strings are heap-owned, so the free_all above didn't touch them; free each after it runs.
    for cmd in ps.pending {
      if session.exec_line != nil {
        session.exec_line(&session.eng, cmd)
      }
      delete(cmd)
    }
    clear(&ps.pending)
  }
}
