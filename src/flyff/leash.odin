package flyff

import "base:builtin"
import "core:fmt"
import "core:math"
import "core:os"

import "../engine"

// ===========================================================================
// Leash tracking: how close is a monster to giving up the chase and going home
// ===========================================================================
//
// THE SERVER RULE (_AIInterface/aimonster.cpp:1668-1701, CAIMonster::MoveProcessRage; identical in
// AIAggroNormal.cpp). Two independent checks run every AI tick while a monster is chasing, and BOTH
// are measured from the MONSTER'S OWN position, XZ only (IsInRange zeroes Y and compares squared
// distance). Neither is the player-to-monster distance - the old RANGE_CANCEL check that WAS that is
// dead code in this build (__VER 18, so the __AI_0509 branch is the live one):
//
//   1. SPAWN LEASH   dist_xz(mob, m_vPosBegin)  > RANGE_RETURN_TO_BEGIN + RANGE_MOVE
//                    = 150 on the ground, 210 flying (RANGE_MOVE *= 3 for IsFlyingNPC).
//                    m_vPosBegin is captured once in InitAI() - the spawn point - EXCEPT that a
//                    patrolling monster reassigns it to each patrol waypoint, so its home moves.
//   2. ENGAGE LEASH  dist_xz(mob, m_vPosDamage) > RANGE_RETURN_TO_BEGIN = 120 flat, no flying bonus.
//                    m_vPosDamage is stamped when the monster enters STATE_RAGE and RE-STAMPED on
//                    every AIMSG_DAMAGE, so every extra hit re-centres that circle on where the
//                    monster is standing now. That is why a mob you keep tagging follows much
//                    further than one you tagged once and ran from.
//
// Either trip calls DoReturnToBegin(): the target is dropped instantly, speed factor goes to 2.66 and
// the monster walks to m_vPosBegin, healing to full and clearing its enemy list on arrival. It is
// INVULNERABLE the whole way - AttackArbiter.cpp:438 forces nDamage 0 and AF_MISS on any defender whose
// IsReturnToBegin() is set - and cannot be re-aggroed, because every base state's AIMSG_DAMAGE handler
// is gated on !m_bReturnToBegin. So a monster that starts walking home is GONE: you cannot tag it back,
// and it arrives at full health. That is what makes a warning worth drawing.
//
// The radii are hardcoded #defines (aimonster.cpp:18-21), NOT propMover.txt fields, so every regular
// monster in the game leashes at the same distance. There is no boss/giant/tutorial exemption (no such
// flag exists in either AI file) and guards are leashed like anything else - the only guard exemption is
// that they will follow you into a safety zone. Instance dungeons skip BOTH checks, and the test is a
// world-id lookup (IsInstanceDungeon(pWorld->GetID())), not a per-monster flag, so it is all-or-nothing
// per map. Monsters flagged AII_AGGRO_NORMAL run CAIAggroNormal instead of CAIMonster: a parallel
// implementation with the same two constants and the same exemption, so none of this changes.
//
// NO CAP ON HOW MANY CAN CHASE YOU. ScanTarget/ScanTargetNext never test how many other monsters are
// already on a player, there is no shared hate or threat table, and m_idEnemies is loot-credit
// bookkeeping that does not gate targeting. The hundredth chaser runs the same leash math as the first,
// which is why "how many can I hold" is a purely geometric question - see the hold section below.
//
// WHY THIS IS AN ESTIMATE. All of the above lives on the CAIMonster object in WORLDSERVER, which is a
// different process on a different machine - aimonster.cpp is not even compiled into Neuz.exe. So
// m_vPosBegin and m_vPosDamage cannot be read. They are RECONSTRUCTED here from what the client IS
// told, which turns out to be almost everything:
//
//   - m_vPosDamage: latched whenever the monster has a target and we hold no anchor for it (the server
//     stamps m_vPosDamage unconditionally on STATE_RAGE entry, aimonster.cpp:2116, and MoveProcessRage
//     has a lazy zero-guard that would do it a tick later anyway) and re-latched on every HP FALL we
//     observe. HP rises are ignored - that is the return heal.
//   - m_vPosBegin: learned EXACTLY when we watch a monster leash. The server's return is a
//     MoveToDst(m_vPosBegin), which reaches us as SNAPSHOTTYPE_DESTPOS -> CDPClient::OnSetDestPos ->
//     CMover::SetDestPos, i.e. it writes the answer straight into the monster's own m_vDestPos.
//     Until then we fall back on where the monster was seen resting.
//
// WHY THE RETURN NEEDS CONFIRMING, which is the subtle part. CMover::SetDestPos CLEARS the destination
// OBJECT (MoverMsg.cpp:103), so "m_idDest went to NULL and a destination appeared" is not the signature
// of a leash return - it is the signature of any position-based MoveToDst, and there are a dozen of
// those. Three of them fire in the middle of a chase and would each teach a home at the monster's
// combat position:
//
//   - AIMSG_COLLISION in STATE_RAGE -> MoveToRandom(STATE_RAGE) -> a random point +-10 per axis
//     (aimonster.cpp:2186, 269). Bumping into things is constant when you are dragging a pile.
//   - a keep-range monster repositioning: MoveToDst(its own position) to hold still, or a strafe away
//     when you close in (aimonster.cpp:1755-1774). Fires over and over during ordinary ranged combat.
//   - STATE_RUNAWAY at low HP: a flee point at attack_range * 1.7 (aimonster.cpp:2320).
//
// Two cheap discriminators separate the real thing from all of them, and both are in leash_fold:
//
//   1. HOW FAR the new destination is. Every impostor above is a short hop: <= ~14 units for a
//      collision nudge, <= ~18 for a kite strafe, <= ~31 for the worst-case ranged flee. A real return
//      walks the monster back from beyond one of the two thresholds. LEASH_RETURN_MIN_WALK sits above
//      the impostors and below the thresholds.
//   2. HOW LONG the target stays dropped. A nudge or a strafe is over in a tick or two - MoveProcessRage
//      re-issues the chase on the very next pass - while a return holds the target at NULL for the whole
//      walk home. The world ticks every 67ms (ThreadMng.cpp:365), so LEASH_RETURN_CONFIRM sweeps at 10Hz
//      is several server ticks of "still not chasing anything".
//
// A patrol leg passes both tests, and that is CORRECT rather than a leak: a patrolling monster's
// m_vPosBegin is reassigned to each waypoint it heads for (aimonster.cpp:751, 798), so the waypoint it
// is walking to genuinely is its current leash anchor.
//
// The residual error is one tick of position lag plus whatever the client's own movement correction
// is doing to a remote mover. Treat the readout as an indicator with a margin, not a fence.

// ===========================================================================
// Constants
// ===========================================================================

LEASH_RETURN_TO_BEGIN :: f32(120) // RANGE_RETURN_TO_BEGIN (aimonster.cpp:21)
LEASH_RANGE_MOVE :: f32(30) // RANGE_MOVE (aimonster.cpp:19)
LEASH_HOME_GROUND :: LEASH_RETURN_TO_BEGIN + LEASH_RANGE_MOVE // 150
LEASH_HOME_FLYING :: LEASH_RETURN_TO_BEGIN + LEASH_RANGE_MOVE * 3 // 210 (fRange *= 3.0F for flying)

OBJTYPE_FLYING :: u32(0x00010000) // _Common/Mover.h:64
// m_dwTypeFlag sits 7 DWORD fields ahead of m_idDest in CMover (_Common/Mover.h:550-562), so it is
// derived rather than found. The delta is stable because nothing between the two is #ifdef'd.
TYPEFLAG_REL :: i64(-0x1C)
NULL_OBJID :: u32(0xFFFFFFFF)

// How far an idle monster can stray from m_vPosBegin: MoveToRandom refuses a wander pick outside
// RANGE_MOVE of it and every base state re-checks the same radius on re-entry (aimonster.cpp:249,
// 504-511, 622-628, 739-745). So a monster seen resting is GUARANTEED within this of its true spawn,
// which is exactly the error bar on a .Resting anchor.
LEASH_WANDER_GROUND :: LEASH_RANGE_MOVE // 30
LEASH_WANDER_FLYING :: LEASH_RANGE_MOVE * 3 // 90

LEASH_TICK_NS :: i64(100_000_000) // 10Hz, the cadence the death watch already proves is affordable
LEASH_RADIUS :: f32(110) // gather radius; a monster chasing you is by definition close to you
LEASH_LOST_NS :: i64(3_000_000_000) // drop an entry unseen this long (it despawned or walked off)
LEASH_RETURN_MARK_NS :: i64(3_000_000_000) // how long the radar flags a monster as freshly-leashed
LEASH_RESTING_EPS :: f32(0.5) // moved less than this since the last sweep => standing still
LEASH_ARRIVED_EPS :: f32(8) // within this of its home => the return finished (StateIdle's is 7, aimonster.cpp:390)
LEASH_WARN_FRACTION :: f32(0.85) // the HUD gauge goes red and pulses past this much of the leash

// The two return discriminators (see the header). Both are deliberately generous: a missed return costs
// us a fallback resting anchor, while a false one plants a confidently wrong home hundreds of units out.
LEASH_RETURN_CONFIRM :: 3 // consecutive sweeps with no target before a destination can be a return
LEASH_RETURN_MIN_WALK :: f32(40) // and it must be walking at least this far - above every impostor hop
LEASH_REST_CONFIRM :: 20 // sweeps (2s) of no target AND not moving before a position counts as home.
// 2s rather than the two sweeps this started as, because a keep-range monster holding station in combat
// reads as "no target, not moving" for as long as it is winning. Over two seconds it strafes or dies.
LEASH_CHASE_RECENT_NS :: i64(2_000_000_000) // "it was chasing something just now", for the return marker

// ===========================================================================
// Types
// ===========================================================================

// How much we actually know about a monster's m_vPosBegin. The distinction matters because a wrong
// home anchor produces a confidently wrong colour, which is worse than no colour: .Unknown is what
// makes the radar leave a monster at its base tint instead of painting it a reassuring green.
Leash_Anchor_Source :: enum {
  Unknown,  // never seen it rest, never seen it return - the spawn cap is invisible for now
  Resting,  // seen standing still with no target; good, and self-correcting for patrollers
  Returned, // watched it leash and read m_vDestPos: this IS m_vPosBegin, exactly
}

Leash_State :: struct {
  objid:            u32, // re-checked every tick, so a recycled CObj* resets the entry instead of lying
  home:             [3]f32,
  home_source:      Leash_Anchor_Source,
  damage_anchor:    [3]f32, // m_vPosDamage estimate
  have_damage:      bool,
  last_pos:         [3]f32, // previous tick's position (the "is it standing still" test)
  last_hitpoints:   i64,
  no_target_sweeps: int, // consecutive sweeps with m_idDest empty - both confirm windows count it
  still_sweeps:     int, // consecutive sweeps with no target AND no movement (the resting test)
  last_target_at:   i64, // when it last had a target, so a patrol leg does not fire the return marker
  returning:        bool,
  returning_at:     i64,
  flying:           bool,
  last_seen:        i64,
}

// One monster as one sweep saw it. Everything leash_fold needs, and nothing that needs a process
// handle - which is what lets the whole anchor state machine be driven from synthetic sweeps in
// leash_selftest instead of only against a live client.
Leash_Sample :: struct {
  objid:       u32,
  pos:         [3]f32,
  hitpoints:   i64,
  has_target:  bool,   // m_idDest is neither NULL_ID nor 0
  destpos:     [3]f32, // m_vDestPos, which is m_vPosBegin while it is walking home
  has_destpos: bool,   // !IsEmptyDestPos
  flying:      bool,   // m_dwTypeFlag & OBJTYPE_FLYING
}

// ===========================================================================
// Pure math (no process reads - this half is what selftest exercises)
// ===========================================================================

leash_home_limit :: proc(flying: bool) -> f32 {
  return flying ? LEASH_HOME_FLYING : LEASH_HOME_GROUND
}

// How far through its leash a monster at <pos> is: 0 = fresh, 1 = about to turn around. The WORSE of
// the two server checks wins, because the server gives up the moment EITHER trips. <known> is false
// when we hold neither anchor, and the caller must then not colour the monster at all.
leash_ratio :: proc(state: Leash_State, pos: [3]f32) -> (ratio: f32, known: bool) {
  if state.home_source != .Unknown {
    ratio = max(ratio, engine.dist_horizontal(pos, state.home) / leash_home_limit(state.flying))
    known = true
  }
  if state.have_damage {
    ratio = max(ratio, engine.dist_horizontal(pos, state.damage_anchor) / LEASH_RETURN_TO_BEGIN)
    known = true
  }
  return clamp(ratio, 0, 1), known
}

// World units of slack left before the FIRST of the two checks trips. This is the number that answers
// "how much further can I drag this one", so it is reported in the same units the map is drawn in
// rather than as the fraction the gauge bar uses.
leash_slack :: proc(state: Leash_State, pos: [3]f32) -> (units: f32, known: bool) {
  units = max(f32)
  if state.home_source != .Unknown {
    units = min(units, leash_home_limit(state.flying) - engine.dist_horizontal(pos, state.home))
    known = true
  }
  if state.have_damage {
    units = min(units, LEASH_RETURN_TO_BEGIN - engine.dist_horizontal(pos, state.damage_anchor))
    known = true
  }
  if !known {
    return 0, false
  }
  return max(units, 0), true
}

// ===========================================================================
// The anchor state machine
// ===========================================================================

// Fold one sweep's view of one monster into its running estimate. Split out of leash_tick so the
// decisions live somewhere a self-test can drive: every branch below is a guess about what the server
// just did, and the two ways it can be wrong (a home anchor in the wrong place, a damage anchor that
// did not follow a hit) are both invisible from outside.
leash_fold :: proc(state: ^Leash_State, sample: Leash_Sample, now: i64) {
  // A freed CObj* gets handed straight back out by the allocator, so an entry whose objid changed is a
  // DIFFERENT monster at the same address. Start over rather than inherit a dead mob's anchors, which
  // would hang a home ring hundreds of units from a monster that was never there.
  // A fresh entry seeds last_pos from the sighting that created it, which means "it has not moved since
  // last time" is trivially true on that first sweep. Standing still has to be OBSERVED over two sweeps
  // or a monster merely walking past gets its home pinned wherever we happened to first see it.
  fresh := state.last_seen == 0 || state.objid != sample.objid
  if fresh {
    state^ = Leash_State{objid = sample.objid, last_hitpoints = sample.hitpoints, last_pos = sample.pos}
  }
  state.flying = sample.flying

  // --- how long has it had nothing to chase, and has it moved -----------------------------------
  // Both confirm windows are counted here, because both false-anchor sources (a mid-chase nudge that
  // clears the destination object for one tick, a keep-range monster holding station) are things that
  // LOOK settled for an instant and are not.
  if sample.has_target {
    state.no_target_sweeps = 0
    state.still_sweeps = 0
    state.last_target_at = now
  } else {
    state.no_target_sweeps += 1
    if !fresh && engine.dist_horizontal(sample.pos, state.last_pos) <= LEASH_RESTING_EPS {
      state.still_sweeps += 1
    } else {
      state.still_sweeps = 0
    }
  }

  // --- m_vPosBegin -----------------------------------------------------------------------------
  if !state.returning &&
     !sample.has_target &&
     sample.has_destpos &&
     state.no_target_sweeps >= LEASH_RETURN_CONFIRM &&
     engine.dist_horizontal(sample.pos, sample.destpos) >= LEASH_RETURN_MIN_WALK {
    // Not chasing anything, has not been for several sweeps, and is walking a long way to somewhere.
    // That is DoReturnToBegin, and the destination it was handed there IS m_vPosBegin - so this is the
    // one moment the exact answer crosses the wire. (Or it is a patrol leg, whose waypoint the server
    // has just made its m_vPosBegin anyway - equally correct.)
    state.home = sample.destpos
    state.home_source = .Returned
    if now - state.last_target_at < LEASH_CHASE_RECENT_NS {
      // It was chasing something moments ago, so this is a monster GIVING UP rather than a patroller
      // going about its round. Only that deserves the radar's return marker.
      state.returning = true
      state.returning_at = now
    }
  }
  if state.no_target_sweeps == LEASH_RETURN_CONFIRM {
    // A confirmed disengagement, not a one-tick blip: the chase is over and the next engagement
    // re-latches from scratch. Clearing this on the raw edge instead would let a collision nudge hand
    // the monster a free re-stamp at its current position, i.e. extra leash it has not earned.
    state.have_damage = false
  }
  if state.still_sweeps >= LEASH_REST_CONFIRM && !state.returning {
    // Standing still with nothing to chase, for long enough that combat is ruled out: it is home, to
    // within the wander radius. REFRESHES a .Returned anchor rather than being refused by it, because a
    // patrolling monster's m_vPosBegin moves - the freshest resting spot is the truer home.
    state.home = sample.pos
    if state.home_source == .Unknown {
      state.home_source = .Resting
    }
  }
  if state.returning && engine.dist_horizontal(sample.pos, state.home) <= LEASH_ARRIVED_EPS {
    state.returning = false // made it back; DoReturnToBegin(FALSE) heals it and clears its enemies
  }
  if sample.has_target {
    state.returning = false // re-acquired something, so it is not walking home any more
  }

  // --- m_vPosDamage ----------------------------------------------------------------------------
  if sample.has_target && !state.have_damage {
    // STATE_RAGE entry: the server stamps m_vPosDamage with the monster's own position there
    // (aimonster.cpp:2116, unconditional under __VIEWPOSFIX) whether the aggro came from a hit, from an
    // active scan, or from a neighbour's help call. Keyed on "we hold no anchor" rather than on the
    // rising edge of the target, so the one-tick target drops listed in the header cannot re-stamp it.
    state.damage_anchor = sample.pos
    state.have_damage = true
  }
  if sample.hitpoints < state.last_hitpoints {
    // AIMSG_DAMAGE re-stamps it, whoever landed the hit. A RISE is ignored on purpose: that is the
    // full heal DoReturnToBegin(FALSE) applies on arrival, not something that happened to the monster
    // while it was being dragged.
    state.damage_anchor = sample.pos
    state.have_damage = true
  }

  state.last_hitpoints = sample.hitpoints
  state.last_pos = sample.pos
  state.last_seen = now
}

// ===========================================================================
// The tracker
// ===========================================================================

// Does the tracker need to be running? The tint wants anchors whenever it is selected, and the HUD
// gauge's leash bar wants them whenever the map is up. Off otherwise, so a headless farm session pays
// nothing for a feature it cannot display.
leash_wanted :: proc(session: ^Session) -> bool {
  return session.layout.mob_tint == .Leash || session.layout.hold_on || session.radar_open
}

leash_offsets_ready :: proc(session: ^Session) -> bool {
  L := session.layout
  return L.iddest_off != 0 && L.objid_off != 0 && L.destpos_off != 0 && L.hp_off != 0 && L.pos_off != 0
}

leash_typeflag_off :: proc(session: ^Session) -> i64 {
  if session.layout.typeflag_off != 0 {
    return session.layout.typeflag_off
  }
  if session.layout.iddest_off == 0 {
    return 0
  }
  return session.layout.iddest_off + TYPEFLAG_REL
}

// One sweep: sample every nearby monster and fold it into the anchor roster. Called from module_tick
// beside death_watch_tick. Deliberately keeps its OWN gather rather than consuming the radar's, so it
// behaves identically whether the map is open or not and cannot be starved by a slow frame.
leash_tick :: proc(session: ^Session, now: i64) {
  if !session.attached || !leash_wanted(session) || !leash_offsets_ready(session) {
    return
  }
  if now - session.leash_at < LEASH_TICK_NS {
    return
  }
  session.leash_at = now
  world, player, ppos, ok := tc_resolve_anchors(session)
  if !ok {
    return
  }
  propbase, player_ai := radar_prop_ctx(session, player)
  handle := session.proc_info.handle
  typeflag_off := leash_typeflag_off(session)

  blips := make([dynamic]Radar_Blip, context.temp_allocator)
  radar_gather_movers(session, world, player, propbase, player_ai, ppos[0], ppos[2], LEASH_RADIUS, &blips, nil, nil, now)

  for blip in blips {
    if blip.kind != .Monster && blip.kind != .Unclassified {
      continue
    }
    sample := Leash_Sample {
      pos       = blip.pos,
      hitpoints = blip.hitpoints,
    }
    if v, vok := engine.read_value(handle, blip.obj + uintptr(session.layout.objid_off), .U32); vok {
      sample.objid = u32(engine.value_as_u64(.U32, v))
    }
    if v, vok := engine.read_value(handle, blip.obj + uintptr(session.layout.iddest_off), .U32); vok {
      iddest := u32(engine.value_as_u64(.U32, v))
      sample.has_target = iddest != NULL_OBJID && iddest != 0
    }
    // m_vDestPos is read EVERY tick rather than only on the de-aggro edge, because the read has to
    // happen in the same sweep the edge is detected in - by the next one the monster may already have
    // been handed a new destination.
    if destpos, dok := engine.read_vec3(handle, blip.obj + uintptr(session.layout.destpos_off)); dok {
      sample.destpos = destpos
      sample.has_destpos = destpos[0] != 0 || destpos[2] != 0 // IsEmptyDestPos tests x and z only
    }
    if typeflag_off != 0 {
      if v, vok := engine.read_value(handle, blip.obj + uintptr(typeflag_off), .U32); vok {
        sample.flying = (u32(engine.value_as_u64(.U32, v)) & OBJTYPE_FLYING) != 0
      }
    }
    state := session.leash[blip.obj]
    leash_fold(&state, sample, now)
    session.leash[blip.obj] = state
  }

  // Collected first: deleting out of a map while ranging over it is not defined behaviour here.
  stale := make([dynamic]uintptr, 0, 8, context.temp_allocator)
  for obj, state in session.leash {
    if now - state.last_seen > LEASH_LOST_NS {
      append(&stale, obj)
    }
  }
  for obj in stale {
    delete_key(&session.leash, obj)
  }
}

leash_reset :: proc(session: ^Session) {
  clear(&session.leash)
  session.leash_at = 0
  clear(&session.spawn_memory)
  clear(&session.spawn_store_pos)
  clear(&session.gather_cache)
  session.spawn_memory_bound = false
  session.spawn_store_at = 0
  session.gather_at = 0
}

// ===========================================================================
// Hold geometry: where can I stand and still keep the whole train
// ===========================================================================
//
// THE QUESTION THIS ANSWERS: you tag monsters one at a time and walk, and each one leaves the moment
// either of its two circles is broken. Since a chasing monster ends up wherever you are, substituting
// YOUR position for the monster's turns the whole thing into one geometric statement - you keep monster
// i only while
//
//     |you - spawn_i|  <= 150 (210 flying)     and     |you - tagged_i| <= 120
//
// so holding N monsters means standing in the INTERSECTION OF 2N DISCS. Four things fall out of that,
// and between them they are the entire technique:
//
//   1. There is a best place to stand, and it is computable: the point furthest inside every disc at
//      once (hold_solve). With one tag each and no re-hitting that is the centre of the smallest circle
//      enclosing the TAG POSITIONS - not the spawn area, and not where the monsters are now.
//   2. It MOVES every time you add a monster, which is why a spot picked by eye stops working three
//      pulls later.
//   3. THE DIAMETER LAW. Two monsters tagged more than 240 apart have disjoint 120-discs: no point on
//      the map holds both, ever, whatever you do afterwards. Dragging a pile from one edge of a field
//      to the other is not a pacing mistake, it is arithmetically impossible.
//   4. The trip is instantaneous on the monster's position, so the whole PATH has to stay inside the
//      region while the train follows - not just where you start and stop. Collect inward, not across.
//
// AND THE LEVER: m_vPosDamage is re-stamped on every hit, so an AOE on the pile re-centres every
// 120-disc on where you are standing now. That converts the binding constraint from "120 from where I
// tagged it" to "150 from its spawn", which is the one limit that never moves - a monster cannot be
// dragged more than 150 from its spawn however many times you re-tag it.
//
// A note on how well "the monster is where you are" holds. A melee monster's destination is your EXACT
// live position - CAIMonster::MoveToDst passes fRange 0 (Mover.h:1759) and ProcessMove re-reads your
// position every 67ms tick (MoverMove.cpp:477) - so it closes to touching distance and the substitution
// is tight. Ranged monsters are the exception: they stand off at their prop's configured distance and
// keep-range ones strafe to hold it (aimonster.cpp:1742-1786), which is up to ~18 units of slop in an
// arbitrary direction. That is what the margin in the readouts is for.

HOLD_SOLVE_ITERATIONS :: 30 // ternary steps per axis: (2/3)^30 of the search box, far below a unit
HOLD_REGION_RAYS :: 96 // boundary samples for the drawn region
HOLD_PRUNE_MAX :: 8 // give up naming who has to be abandoned after this many
HOLD_FREE_EPSILON :: f32(0.5) // within this of costing nothing, call it free
// A ternary search approaches the minimum FROM ABOVE, so a set of circles that meet at exactly one point
// - tags precisely 240 apart, the boundary case - converges to a hair above zero excess and would be
// called impossible. Without this tolerance hold_prune then abandons a monster that is genuinely (if
// barely) holdable, and the region drawn shrinks to match. A quarter of a unit is orders of magnitude
// below the position noise the anchors already carry.
HOLD_FEASIBLE_EPSILON :: f32(0.25)

Hold_Kind :: enum {
  Spawn,  // the 150/210 circle around where it spawned
  Engage, // the 120 circle around where it was last hit
}

// One server check, restated as a disc the player has to stay inside.
Hold_Constraint :: struct {
  obj:    uintptr, // whose check this is, so the limiter can be named and ringed
  center: [3]f32,
  radius: f32,
  kind:   Hold_Kind,
  exact:  bool, // a watched return / a live damage latch, rather than a guessed resting anchor
}

Hold_Solution :: struct {
  center:       [3]f32, // the standing point with the most room to spare
  slack:        f32,    // units of room in the WORST direction from that point
  here:         f32,    // the same, measured where the player is actually standing
  limiter:      uintptr,
  limiter_kind: Hold_Kind,
  held:         int,
  dropped:      int,  // monsters no single point can keep alongside the rest
  feasible:     bool, // false => the train is already impossible to hold intact
  known:        bool, // false => no constraints at all, so every field above is meaningless
}

Hold_Verdict :: enum {
  Free,   // adding it costs no room at all
  Costly, // it becomes the new limiter and the room drops
  Breaks, // it cannot be held from the standing point at all
}

// How far OUTSIDE the tightest constraint <p> is. Negative means room to spare, and its magnitude is
// the distance to the nearest boundary - i.e. how far you could move in the worst direction before
// somebody gives up. The only thing the solver and both readouts ever evaluate.
hold_worst :: proc(cons: []Hold_Constraint, p: [3]f32) -> (excess: f32, which: int) {
  excess, which = -max(f32), -1
  for c, i in cons {
    e := engine.dist_horizontal(p, c.center) - c.radius
    if e > excess {
      excess, which = e, i
    }
  }
  return
}

// How many distinct monsters a constraint list belongs to (each contributes one or two).
hold_distinct :: proc(cons: []Hold_Constraint) -> (n: int) {
  outer: for c, i in cons {
    for j in 0 ..< i {
      if cons[j].obj == c.obj {
        continue outer
      }
    }
    n += 1
  }
  return
}

// The best place to stand: the point minimising hold_worst.
//
// hold_worst is a max of distances-minus-constants, so it is CONVEX, and the partial minimum of a
// convex function over one axis is convex in the other. That makes a ternary search on x whose every
// evaluation is itself a ternary search on z converge on the joint minimum - about 900 evaluations, no
// geometry library, and every case in hold_selftest is checkable against a closed form by hand.
hold_solve :: proc(cons: []Hold_Constraint) -> (sol: Hold_Solution) {
  if len(cons) == 0 {
    return
  }
  sol.known = true
  // The optimum cannot lie outside the centres' bounding box grown by the largest radius: past that
  // edge every distance is increasing, so the worst excess only gets worse.
  low_x, high_x := cons[0].center[0], cons[0].center[0]
  low_z, high_z := cons[0].center[2], cons[0].center[2]
  pad, sum_y := f32(0), f32(0)
  for c in cons {
    low_x, high_x = min(low_x, c.center[0]), max(high_x, c.center[0])
    low_z, high_z = min(low_z, c.center[2]), max(high_z, c.center[2])
    pad = max(pad, c.radius)
    sum_y += c.center[1]
  }
  low_x, high_x = low_x - pad, high_x + pad
  low_z, high_z = low_z - pad, high_z + pad

  best_along_z :: proc(cons: []Hold_Constraint, x, low, high: f32) -> (best, at: f32) {
    a, b := low, high
    for _ in 0 ..< HOLD_SOLVE_ITERATIONS {
      m1 := a + (b - a) / 3
      m2 := b - (b - a) / 3
      e1, _ := hold_worst(cons, {x, 0, m1})
      e2, _ := hold_worst(cons, {x, 0, m2})
      if e1 < e2 {
        b = m2
      } else {
        a = m1
      }
    }
    at = (a + b) * 0.5
    best, _ = hold_worst(cons, {x, 0, at})
    return
  }

  a, b := low_x, high_x
  for _ in 0 ..< HOLD_SOLVE_ITERATIONS {
    m1 := a + (b - a) / 3
    m2 := b - (b - a) / 3
    e1, _ := best_along_z(cons, m1, low_z, high_z)
    e2, _ := best_along_z(cons, m2, low_z, high_z)
    if e1 < e2 {
      b = m2
    } else {
      a = m1
    }
  }
  x := (a + b) * 0.5
  _, z := best_along_z(cons, x, low_z, high_z)
  // Y is carried rather than solved (every check flattens it), but it is carried instead of left at zero
  // so the point stays usable as a world position rather than being a trap for the first caller who
  // hands it to something that walks.
  sol.center = {x, sum_y / f32(len(cons)), z}
  excess, which := hold_worst(cons, sol.center)
  sol.slack = max(-excess, 0)
  sol.feasible = excess <= HOLD_FEASIBLE_EPSILON
  if which >= 0 {
    sol.limiter = cons[which].obj
    sol.limiter_kind = cons[which].kind
  }
  sol.held = hold_distinct(cons)
  return
}

// When no point holds everyone, drop the monster whose check binds and try again.
//
// Reporting "impossible" would be useless; naming who is leaving is not. Greedy, so not provably the
// largest keepable subset - the honest version of that is exponential - but it is deterministic and it
// always drops a monster genuinely part of the conflict.
hold_prune :: proc(
  cons: []Hold_Constraint,
  dropped: ^[dynamic]uintptr,
  allocator := context.temp_allocator,
) -> (
  kept: []Hold_Constraint,
  sol: Hold_Solution,
) {
  work := make([dynamic]Hold_Constraint, 0, len(cons), allocator)
  append(&work, ..cons)
  sol = hold_solve(work[:])
  for _ in 0 ..< HOLD_PRUNE_MAX {
    if !sol.known || sol.feasible {
      break
    }
    victim := sol.limiter
    n := 0
    for c in work {
      if c.obj != victim {
        work[n] = c
        n += 1
      }
    }
    if n == len(work) {
      break // nothing removed (constraints share an obj id) - do not spin
    }
    resize(&work, n)
    if dropped != nil {
      append(dropped, victim)
    }
    if n == 0 {
      sol = Hold_Solution{}
      break
    }
    sol = hold_solve(work[:])
  }
  if dropped != nil {
    sol.dropped = len(dropped)
  }
  return work[:], sol
}

// Trace the region's boundary as a fan of rays from an interior point.
//
// Along p = o + t*d each disc bounds t by |o + t*d - c| <= r, i.e. t^2 + 2*b*t + q <= 0 with
// b = dot(d, o - c) and q = |o - c|^2 - r^2. Because <o> is inside every disc, q < 0, so b*b - q > 0
// always: no discriminant test and no degenerate cases. The edge along the ray is the SMALLEST positive
// root over the discs. Exact, and the lens shape it draws is what makes the diameter law obvious.
hold_region :: proc(cons: []Hold_Constraint, interior: [3]f32, out: [][2]f32) {
  for i in 0 ..< len(out) {
    theta := f32(i) * 2 * math.PI / f32(len(out))
    dx, dz := math.cos(theta), math.sin(theta)
    t := max(f32)
    for c in cons {
      ox := interior[0] - c.center[0]
      oz := interior[2] - c.center[2]
      b := dx * ox + dz * oz
      q := ox * ox + oz * oz - c.radius * c.radius
      discriminant := b * b - q
      if discriminant <= 0 {
        t = 0 // <interior> is not actually inside this one: no extent along any ray
        break
      }
      t = min(t, -b + math.sqrt(discriminant))
    }
    if t == max(f32) {
      t = 0
    }
    out[i] = {interior[0] + dx * max(t, 0), interior[2] + dz * max(t, 0)}
  }
}

// What joining the train would cost, measured AT the standing point the solution already chose.
//
// O(1) per candidate, and that is the design rather than a shortcut: the question you can act on is
// "can I add this without giving up the spot I want to be on", not "does some other spot exist where it
// would also fit". The second costs a full re-solve each and answers something you cannot use.
//
// This is also the most trustworthy number in the whole feature, because a not-yet-pulled monster's
// engage disc is centred on WHERE IT IS STANDING RIGHT NOW, which we read directly rather than estimate.
// Only its spawn disc leans on a learned anchor, and that is the looser of the two for a monster resting
// near its spawn.
hold_add_verdict :: proc(
  sol: Hold_Solution,
  tag_pos: [3]f32,
  home: [3]f32,
  home_known: bool,
  flying: bool,
) -> (
  slack_after: f32,
  verdict: Hold_Verdict,
) {
  room := LEASH_RETURN_TO_BEGIN - engine.dist_horizontal(sol.center, tag_pos)
  if home_known {
    room = min(room, leash_home_limit(flying) - engine.dist_horizontal(sol.center, home))
  }
  after := room
  if sol.known {
    after = min(after, sol.slack)
  }
  slack_after = max(after, 0)
  switch {
  case room <= 0:
    verdict = .Breaks
  case !sol.known || room >= sol.slack - HOLD_FREE_EPSILON:
    verdict = .Free
  case:
    verdict = .Costly
  }
  return
}

// One monster's contribution to the region. <measured_only> drops anchors we GUESSED rather than read:
// a .Resting home is a position we watched a monster stand on, which is within its wander radius of the
// spawn the server actually checks, so it can be off by up to LEASH_WANDER_GROUND. That is fine for a
// picture and not fine for something that decides whether the character is allowed to walk somewhere -
// a guess that refuses a good pull costs kills every run, silently.
hold_constraints_add :: proc(
  leash: map[uintptr]Leash_State,
  obj: uintptr,
  out: ^[dynamic]Hold_Constraint,
  measured_only := false,
) {
  state, seen := leash[obj]
  if !seen {
    return
  }
  if state.home_source != .Unknown && (!measured_only || state.home_source == .Returned) {
    append(
      out,
      Hold_Constraint {
        obj = obj,
        center = state.home,
        radius = leash_home_limit(state.flying),
        kind = .Spawn,
        exact = state.home_source == .Returned,
      },
    )
  }
  if state.have_damage {
    // Always measured: this is a position we read off the monster at a moment we watched it be hit.
    append(
      out,
      Hold_Constraint {
        obj = obj,
        center = state.damage_anchor,
        radius = LEASH_RETURN_TO_BEGIN,
        kind = .Engage,
        exact = true,
      },
    )
  }
}

// The live train's constraints, from a radar gather. Reads blip.aggro rather than re-deriving it,
// because the gather that produced these blips already computed that exact fact from the same m_idDest.
hold_constraints :: proc(
  leash: map[uintptr]Leash_State,
  blips: []Radar_Blip,
  allocator := context.temp_allocator,
) -> []Hold_Constraint {
  out := make([dynamic]Hold_Constraint, 0, 16, allocator)
  for blip in blips {
    if blip.kind != .Monster && blip.kind != .Unclassified || !blip.aggro {
      continue
    }
    hold_constraints_add(leash, blip.obj, &out)
  }
  return out[:]
}

// The same, from the picker's own candidate batch, so a behaviour can ask the question without a radar
// gather. measured_only by default: this set is what gates where the character is allowed to walk.
hold_constraints_engaged :: proc(
  leash: map[uintptr]Leash_State,
  cands: []TC_Cand,
  allocator := context.temp_allocator,
) -> []Hold_Constraint {
  out := make([dynamic]Hold_Constraint, 0, 16, allocator)
  for cand in cands {
    if !cand.aggro {
      continue
    }
    hold_constraints_add(leash, cand.obj, &out, true)
  }
  return out[:]
}

// ===========================================================================
// The spawn store: remembered spawn ground, bound to one map
// ===========================================================================
//
// Every anchor the tracker learns is worth more than the moment it was learned in, because spawn ground
// does not move: knowing where monsters live is what lets `gather` answer "where should I stand".
// Session-scoped and map-bound, exactly like the obstacle memory - a resting monster re-teaches its home
// within a couple of seconds of coming into range, so there is nothing here worth persisting.
//
// WHY IT IS A GRID OF TERRITORY AND NOT A LIST OF MONSTERS. An idle monster wanders up to 30 units from
// its spawn (90 flying) and its RESPAWN point is re-randomised inside the whole spawn region every time
// it dies - CRespawnInfo::GetPos picks a random one of up to 100 pre-validated points (Respawn.cpp:137),
// the only exception being single-count STAND/PATROL spawns, which are fixed. So there is no stable
// "this monster's spawn point" to accumulate: what accumulates is GROUND monsters spawn on. Merging on a
// SPAWN_CELL grid measures exactly that, and the number it yields is territory, not a monster count -
// which is why `gather` reports it beside a live count rather than instead of one.

SPAWN_CELL :: LEASH_WANDER_GROUND // 30: one idle monster's whole wander circle is about one cell
SPAWN_MEMORY_MAX :: 4096
HOLD_STORE_RADIUS :: f32(300) // wide sweep: the store is about the map, not about the train
HOLD_STORE_NS :: i64(1_000_000_000) // 1Hz. radar_gather_movers walks landscape tiles, so its cost goes
// with the SQUARE of the radius - 300 units is ~7x the tiles of the tracker's 110 and has no business
// running at the tracker's 10Hz. A resting monster is in no hurry.

Spawn_Anchor :: struct {
  pos:    [3]f32,
  seen:   i64,
  flying: bool,
  exact:  bool, // learned from a watched return rather than from a resting sighting
}

// Fold one learned home into the store. Same cell => refresh it, and let an exact sighting correct a
// guessed one; otherwise a new cell.
spawn_store_merge :: proc(session: ^Session, pos: [3]f32, flying, exact: bool, now: i64) {
  for &anchor in session.spawn_memory {
    if engine.dist_horizontal(anchor.pos, pos) <= SPAWN_CELL {
      anchor.seen = now
      anchor.flying = flying
      if exact && !anchor.exact {
        anchor.pos = pos // the server's own answer outranks where we happened to see it standing
        anchor.exact = true
      }
      return
    }
  }
  if len(session.spawn_memory) >= SPAWN_MEMORY_MAX {
    oldest := 0
    for anchor, i in session.spawn_memory {
      if anchor.seen < session.spawn_memory[oldest].seen {
        oldest = i
      }
    }
    ordered_remove(&session.spawn_memory, oldest)
  }
  append(&session.spawn_memory, Spawn_Anchor{pos = pos, seen = now, flying = flying, exact = exact})
}

// Bind the store to the map it was collected on, dropping it when the world identity changes. Same
// identity rule as the obstacle memory: the map id when landwidth_off is pinned, the CWorld* otherwise.
spawn_store_bind :: proc(session: ^Session, world: uintptr) {
  id, id_ok := world_map_id(session, world)
  if session.spawn_memory_bound {
    same :=
      id_ok == session.spawn_memory_map_ok &&
      (id_ok ? id == session.spawn_memory_map : world == session.spawn_memory_world)
    if same {
      return
    }
    clear(&session.spawn_memory)
    // Only INVALIDATE the ranked sites, never clear them. This runs on the watcher thread under
    // exec_mutex, and the radar draws gather_cache in its unlocked phase - so the array belongs to the
    // radar, and resetting the throttle makes it rebuild on its next locked pass instead.
    session.gather_at = 0
  }
  session.spawn_memory_bound = true
  session.spawn_memory_map = id
  session.spawn_memory_map_ok = id_ok
  session.spawn_memory_world = world
}

// The wide, slow sweep that fills the store: any monster standing still with nothing to chase is
// standing within its wander radius of its spawn. Deliberately separate from leash_tick rather than
// widening it - see HOLD_STORE_NS for the cost argument, and leash_fold is load-bearing enough that
// giving it a second cadence to reason about is not worth the coupling.
spawn_store_tick :: proc(session: ^Session, now: i64) {
  if !session.attached || !session.layout.hold_on || !leash_offsets_ready(session) {
    return
  }
  if now - session.spawn_store_at < HOLD_STORE_NS {
    return
  }
  session.spawn_store_at = now
  world, player, ppos, ok := tc_resolve_anchors(session)
  if !ok {
    return
  }
  spawn_store_bind(session, world)
  propbase, player_ai := radar_prop_ctx(session, player)
  handle := session.proc_info.handle
  typeflag_off := leash_typeflag_off(session)

  blips := make([dynamic]Radar_Blip, context.temp_allocator)
  radar_gather_movers(session, world, player, propbase, player_ai, ppos[0], ppos[2], HOLD_STORE_RADIUS, &blips, nil, nil, now)

  seen := make(map[uintptr][3]f32, len(blips), context.temp_allocator)
  for blip in blips {
    if blip.kind != .Monster && blip.kind != .Unclassified {
      continue
    }
    seen[blip.obj] = blip.pos
    idle := true
    if v, vok := engine.read_value(handle, blip.obj + uintptr(session.layout.iddest_off), .U32); vok {
      iddest := u32(engine.value_as_u64(.U32, v))
      idle = iddest == NULL_OBJID || iddest == 0
    }
    if !idle {
      continue
    }
    previous, had := session.spawn_store_pos[blip.obj]
    if !had || engine.dist_horizontal(previous, blip.pos) > LEASH_RESTING_EPS {
      continue // moving, or this is the first sighting and there is nothing to compare against
    }
    flying := false
    if typeflag_off != 0 {
      if v, vok := engine.read_value(handle, blip.obj + uintptr(typeflag_off), .U32); vok {
        flying = (u32(engine.value_as_u64(.U32, v)) & OBJTYPE_FLYING) != 0
      }
    }
    spawn_store_merge(session, blip.pos, flying, false, now)
  }
  clear(&session.spawn_store_pos)
  for obj, pos in seen {
    session.spawn_store_pos[obj] = pos
  }
}

// ===========================================================================
// Gather sites: where to stand to reach the most monsters
// ===========================================================================
//
// "The disc of radius R covering the most points" has a standard candidate set: an optimal disc can
// always be slid until its boundary passes through two of the points, or else it covers a single point.
// So the anchors themselves plus every pairwise intersection of the radius-R circles around them is
// guaranteed to contain an optimum. O(n^3), which is why the caller windows and caps the anchor list and
// why the result is cached on a throttle rather than recomputed per frame.

GATHER_WINDOW :: f32(400) // only consider anchors this close to you (the solver is cubic)
GATHER_MAX_ANCHORS :: 120
GATHER_WANT :: 5
GATHER_NS :: i64(2_000_000_000)
GATHER_SEPARATION :: LEASH_RETURN_TO_BEGIN / 2 // two reported sites must be at least this far apart

Gather_Site :: struct {
  pos:    [3]f32,
  ground: int, // remembered spawn CELLS in reach: how much spawn territory this spot covers
  live:   int, // monsters alive right now whose own anchor is in reach: what you could pull today
  slack:  f32, // room to spare at this spot for the ground it covers
}

// Rank standing spots. <live_anchors> is each currently-visible monster's own estimated home, so `live`
// is a real count of monsters you could pull to that spot now, while `ground` is the stable measure of
// the spot itself. Ordered by live first and ground second: within the sweep the live count is the
// answer, and beyond it every live count is zero so territory does the ordering.
gather_sites :: proc(anchors: []Spawn_Anchor, live_anchors: [][3]f32, want: int, out: ^[dynamic]Gather_Site) {
  clear(out)
  if len(anchors) == 0 {
    return
  }
  radius := LEASH_RETURN_TO_BEGIN
  candidates := make([dynamic][3]f32, 0, len(anchors) * 4, context.temp_allocator)
  for anchor in anchors {
    append(&candidates, anchor.pos)
  }
  for i in 0 ..< len(anchors) {
    for j in i + 1 ..< len(anchors) {
      a, b := anchors[i].pos, anchors[j].pos
      dx, dz := b[0] - a[0], b[2] - a[2]
      d := math.sqrt(dx * dx + dz * dz)
      if d <= 0.001 || d > radius * 2 {
        continue
      }
      half := math.sqrt(max(radius * radius - d * d * 0.25, 0))
      mid := [3]f32{(a[0] + b[0]) * 0.5, (a[1] + b[1]) * 0.5, (a[2] + b[2]) * 0.5}
      // unit normal to a->b, scaled to the chord half-height: the two circle intersections
      nx, nz := -dz / d * half, dx / d * half
      append(&candidates, [3]f32{mid[0] + nx, mid[1], mid[2] + nz})
      append(&candidates, [3]f32{mid[0] - nx, mid[1], mid[2] - nz})
    }
  }

  score_at :: proc(pos: [3]f32, anchors: []Spawn_Anchor, live_anchors: [][3]f32, radius: f32) -> Gather_Site {
    site := Gather_Site {
      pos   = pos,
      slack = radius,
    }
    furthest := f32(0)
    for anchor in anchors {
      d := engine.dist_horizontal(pos, anchor.pos)
      if d <= radius {
        site.ground += 1
        furthest = max(furthest, d)
      }
    }
    site.slack = max(radius - furthest, 0)
    for anchor in live_anchors {
      if engine.dist_horizontal(pos, anchor) <= radius {
        site.live += 1
      }
    }
    return site
  }

  scored := make([dynamic]Gather_Site, 0, len(candidates), context.temp_allocator)
  kept_positions := make([dynamic][3]f32, 0, len(candidates), context.temp_allocator)
  for pos in candidates {
    site := score_at(pos, anchors, live_anchors, radius)
    if site.ground == 0 {
      continue
    }
    append(&scored, site)
    append(&kept_positions, pos)
  }

  // Greedy pick, with TWO suppression rules, because a single dense clump throws up dozens of candidates
  // that all reach the same cells from slightly different angles:
  //
  //   - a new site has to add GROUND NOBODY ELSE REACHED. Without this the top five are five views of one
  //     clump, which is the opposite of what a list of places to consider is for.
  //   - and it has to be somewhere else. Belt and braces, so two sites are never drawn on top of one
  //     another even when they do reach different cells.
  covered := make([]bool, len(anchors), context.temp_allocator)
  used := make([]bool, len(scored), context.temp_allocator)
  for len(out) < want {
    best := -1
    for i in 0 ..< len(scored) {
      if used[i] {
        continue
      }
      novel := false
      for anchor, a in anchors {
        if !covered[a] && engine.dist_horizontal(kept_positions[i], anchor.pos) <= radius {
          novel = true
          break
        }
      }
      if !novel {
        used[i] = true // it can never become novel later: coverage only grows
        continue
      }
      site := scored[i]
      if best < 0 ||
         site.live > scored[best].live ||
         (site.live == scored[best].live &&
             (site.ground > scored[best].ground ||
                 (site.ground == scored[best].ground && site.slack > scored[best].slack))) {
        best = i
      }
    }
    if best < 0 {
      break
    }
    // RE-CENTRE it before reporting. The candidate set is built to find the disc that COVERS the most
    // cells, which it does exactly - but the winner is often a placement with those cells right on its
    // rim, and the coordinates we hand the player should be the roomiest spot that still reaches them.
    // That is the same 1-centre problem the live train solves, so it is the same solver.
    mine := make([dynamic]Hold_Constraint, 0, scored[best].ground, context.temp_allocator)
    for anchor in anchors {
      if engine.dist_horizontal(kept_positions[best], anchor.pos) <= radius {
        append(&mine, Hold_Constraint{center = anchor.pos, radius = radius, kind = .Engage})
      }
    }
    site := scored[best]
    if solved := hold_solve(mine[:]); solved.known && solved.feasible {
      site = score_at(solved.center, anchors, live_anchors, radius)
    }
    append(out, site)
    for anchor, a in anchors {
      if engine.dist_horizontal(site.pos, anchor.pos) <= radius {
        covered[a] = true
      }
    }
    for i in 0 ..< len(scored) {
      if !used[i] && engine.dist_horizontal(kept_positions[i], site.pos) <= GATHER_SEPARATION {
        used[i] = true
      }
    }
  }
}

// The anchor list gather_sites should run over: remembered cells near the player, newest first, capped.
gather_window_anchors :: proc(session: ^Session, ppos: [3]f32, allocator := context.temp_allocator) -> []Spawn_Anchor {
  out := make([dynamic]Spawn_Anchor, 0, min(len(session.spawn_memory), GATHER_MAX_ANCHORS), allocator)
  for anchor in session.spawn_memory {
    if engine.dist_horizontal(ppos, anchor.pos) <= GATHER_WINDOW {
      append(&out, anchor)
    }
  }
  // Over the cap, keep the freshest: a cell we saw a monster on a second ago is better evidence than one
  // from the far end of a walk five minutes back.
  for len(out) > GATHER_MAX_ANCHORS {
    oldest := 0
    for anchor, i in out {
      if anchor.seen < out[oldest].seen {
        oldest = i
      }
    }
    ordered_remove(&out, oldest)
  }
  return out[:]
}

// ===========================================================================
// Readouts (the HUD gauge and the `leash` command read the same two procs)
// ===========================================================================

// The train summary: how many monsters are currently coming for us, how much slack the NEAREST-TO-
// LEASHING of them has left, and how far through its leash that one is. <have_leash> is false when
// none of them has a usable anchor yet, and the gauge then shows the count with an empty bar rather
// than inventing a budget.
leash_census :: proc(session: ^Session) -> (on_me: int, budget: f32, fraction: f32, have_leash: bool) {
  if !session.attached || !leash_offsets_ready(session) {
    return
  }
  my_objid, ok := read_player_objid(session)
  if !ok || my_objid == 0 {
    return
  }
  world, player, ppos, aok := tc_resolve_anchors(session)
  if !aok {
    return
  }
  propbase, player_ai := radar_prop_ctx(session, player)
  blips := make([dynamic]Radar_Blip, context.temp_allocator)
  radar_gather_movers(session, world, player, propbase, player_ai, ppos[0], ppos[2], LEASH_RADIUS, &blips, nil, nil, 0)
  budget = max(f32)
  for blip in blips {
    if blip.kind != .Monster && blip.kind != .Unclassified {
      continue
    }
    if !mob_targets_player(session, blip.obj, my_objid) {
      continue
    }
    on_me += 1
    state, seen := session.leash[blip.obj]
    if !seen {
      continue
    }
    if units, known := leash_slack(state, blip.pos); known {
      if units < budget {
        budget = units
      }
      have_leash = true
    }
    if ratio, known := leash_ratio(state, blip.pos); known {
      fraction = max(fraction, ratio)
    }
  }
  if !have_leash {
    budget = 0
  }
  return
}

// The whole hold picture from a standing start: gather, build the constraints, set aside whoever cannot
// be kept, and solve. Used by `hold` and `status full`. The radar does not call this - it already has a
// gather of its own and builds the constraints straight from those blips.
hold_census :: proc(
  session: ^Session,
  allocator := context.temp_allocator,
) -> (
  sol: Hold_Solution,
  cons: []Hold_Constraint,
  dropped: []uintptr,
  blips: []Radar_Blip,
  player_pos: [3]f32,
  ok: bool,
) {
  if !session.attached || !leash_offsets_ready(session) {
    return
  }
  world, player, ppos, anchors_ok := tc_resolve_anchors(session)
  if !anchors_ok {
    return
  }
  player_pos = ppos
  propbase, player_ai := radar_prop_ctx(session, player)
  gathered := make([dynamic]Radar_Blip, 0, 64, allocator)
  radar_gather_movers(session, world, player, propbase, player_ai, ppos[0], ppos[2], HOLD_STORE_RADIUS, &gathered, nil, nil, 0)
  blips = gathered[:]
  gone := make([dynamic]uintptr, 0, 4, allocator)
  cons, sol = hold_prune(hold_constraints(session.leash, blips, allocator), &gone, allocator)
  dropped = gone[:]
  if sol.known {
    excess, _ := hold_worst(cons, ppos)
    sol.here = max(-excess, 0)
  }
  ok = true
  return
}

// Each visible monster's best-known home, for gather_sites' live count. An idle monster is within its
// wander radius of its spawn by construction, so its current position is a usable stand-in when we have
// learned nothing about it yet - which is what makes `gather` useful on a map you just walked onto.
gather_live_anchors :: proc(
  session: ^Session,
  blips: []Radar_Blip,
  allocator := context.temp_allocator,
) -> [][3]f32 {
  out := make([dynamic][3]f32, 0, len(blips), allocator)
  for blip in blips {
    if blip.kind != .Monster && blip.kind != .Unclassified {
      continue
    }
    if state, seen := session.leash[blip.obj]; seen && state.home_source != .Unknown {
      append(&out, state.home)
      continue
    }
    if blip.aggro {
      continue // being dragged around: its position says nothing about where it lives
    }
    append(&out, blip.pos)
  }
  return out[:]
}

// ===========================================================================
// Self-test (run by `script selftest`)
// ===========================================================================
//
// Everything this feature shows is a reconstruction of two fields on a machine we cannot read, so the
// only place its correctness can be pinned down is here: synthetic sweeps in, anchors out. A live run
// tells you the colours moved, not that they moved for the right reason.

@(private = "file")
leash_fail :: proc(fails: ^int, format: string, args: ..builtin.any) {
  fmt.eprintfln("  FAIL: %s", fmt.tprintf(format, ..args))
  fails^ += 1
}

leash_selftest :: proc() {
  fmt.println("  --- leash anchors ---")
  fails := 0
  base := i64(1_700_000_000_000_000_000)
  tick := i64(100_000_000)

  // 1. The thresholds themselves. These are transcribed server constants, so a typo here is a silently
  //    wrong colour on every dot - worth asserting even though nothing computes them.
  if LEASH_HOME_GROUND != 150 {
    leash_fail(&fails, "ground spawn leash is %.0f, expected 150 (RANGE_RETURN_TO_BEGIN + RANGE_MOVE)", LEASH_HOME_GROUND)
  }
  if LEASH_HOME_FLYING != 210 {
    leash_fail(&fails, "flying spawn leash is %.0f, expected 210 (RANGE_MOVE *= 3)", LEASH_HOME_FLYING)
  }

  // 2. With no anchors at all the ratio is UNKNOWN, not zero. The radar leans on this to leave a
  //    monster at its base colour instead of painting it a reassuring green it has not earned.
  {
    state := Leash_State{}
    if _, known := leash_ratio(state, {0, 0, 0}); known {
      leash_fail(&fails, "a monster with no anchors reported a known leash ratio")
    }
    if _, known := leash_slack(state, {0, 0, 0}); known {
      leash_fail(&fails, "a monster with no anchors reported a known slack")
    }
  }

  // 3. The WORSE of the two checks wins, because the server gives up the moment either trips. Home is
  //    75/150 = 0.5 away, damage is 96/120 = 0.8 - so 0.8 is the answer and the slack is 24, not 75.
  {
    state := Leash_State {
      home = {0, 0, 0}, home_source = .Resting,
      damage_anchor = {0, 0, 21}, have_damage = true,
    }
    ratio, known := leash_ratio(state, {0, 0, 117})
    if !known || abs(ratio - 0.8) > 0.001 {
      leash_fail(&fails, "combined ratio was %.3f (known %v), expected 0.800", ratio, known)
    }
    units, uknown := leash_slack(state, {0, 0, 117})
    if !uknown || abs(units - 24) > 0.01 {
      leash_fail(&fails, "combined slack was %.2f, expected 24 (the damage check binds, not the spawn one)", units)
    }
  }

  // 4. Y IS IGNORED. IsInRange zeroes it before measuring, so a monster 500 units below its spawn is
  //    not leashed at all - which is exactly the dungeon-floor case the reach gate already had to learn.
  {
    state := Leash_State{home = {0, 0, 0}, home_source = .Resting}
    ratio, _ := leash_ratio(state, {0, 500, 0})
    if ratio != 0 {
      leash_fail(&fails, "vertical distance moved the ratio to %.3f; the server flattens Y", ratio)
    }
  }

  // 5. Flying monsters get the wider spawn tether. Same 180 units, two different verdicts.
  {
    ground := Leash_State{home = {0, 0, 0}, home_source = .Resting}
    flying := Leash_State{home = {0, 0, 0}, home_source = .Resting, flying = true}
    if r, _ := leash_ratio(ground, {0, 0, 180}); r != 1 {
      leash_fail(&fails, "a ground monster 180 from home rated %.3f, expected a maxed 1.0", r)
    }
    if r, _ := leash_ratio(flying, {0, 0, 180}); abs(r - 180.0 / 210.0) > 0.001 {
      leash_fail(&fails, "a flying monster 180 from home rated %.3f, expected %.3f", r, 180.0 / 210.0)
    }
  }

  // 6. THE LOAD-BEARING ONE: the full engagement, as a sequence of sweeps.
  //    rest -> aggro -> dragged + hit -> dragged further -> de-aggro with a destination -> home.
  {
    state := Leash_State{}
    now := base
    step :: proc(state: ^Leash_State, now: ^i64, tick: i64, sample: Leash_Sample) {
      now^ += tick
      leash_fold(state, sample, now^)
    }
    // Standing still has to be WATCHED, not glimpsed: the first sweep only seeds last_pos, and the window
    // has to close before the position is believed. A keep-range monster holding station in a fight reads
    // as "no target, not moving" for a moment, and calling that home plants an anchor in the middle of
    // wherever the fight was happening.
    rest := Leash_Sample{objid = 7, pos = {100, 0, 100}, hitpoints = 500}
    for _ in 0 ..< LEASH_REST_CONFIRM {
      step(&state, &now, tick, rest)
    }
    if state.home_source != .Unknown {
      leash_fail(&fails, "a home was claimed %d sweeps in, before the %d-sweep resting window closed", LEASH_REST_CONFIRM, LEASH_REST_CONFIRM)
    }
    step(&state, &now, tick, rest)
    if state.home_source != .Resting || state.home != {100, 0, 100} {
      leash_fail(&fails, "a monster that stood still through the whole window was not recorded as home (source %v, home %v)", state.home_source, state.home)
    }
    // Aggro. m_vPosDamage is stamped where it was standing when it engaged.
    step(&state, &now, tick, {objid = 7, pos = {100, 0, 100}, hitpoints = 500, has_target = true})
    if !state.have_damage || state.damage_anchor != {100, 0, 100} {
      leash_fail(&fails, "the aggro edge did not latch a damage anchor (%v)", state.damage_anchor)
    }
    // Dragged 40 units and hit there: every hit re-centres the 120 circle on where it is standing NOW.
    step(&state, &now, tick, {objid = 7, pos = {140, 0, 100}, hitpoints = 400, has_target = true})
    if state.damage_anchor != {140, 0, 100} {
      leash_fail(&fails, "an HP fall did not re-stamp the damage anchor (%v)", state.damage_anchor)
    }
    // Dragged 100 further with no hits. Home says 140/150, the damage anchor says 100/120 - so the
    // SPAWN check is the binding one here, and that is the whole point of tracking both.
    step(&state, &now, tick, {objid = 7, pos = {240, 0, 100}, hitpoints = 400, has_target = true})
    if ratio, _ := leash_ratio(state, {240, 0, 100}); abs(ratio - 140.0 / 150.0) > 0.001 {
      leash_fail(&fails, "the spawn check should bind at this range; ratio was %.3f", ratio)
    }
    // It gives up: target gone, and a long walk to a destination it did not have before. That destination
    // is the server's own m_vPosBegin, so the home anchor must become EXACT and move to it - but only once
    // the drop has held. ONE sweep of this is what a collision nudge mid-chase looks like.
    give_up := Leash_Sample{objid = 7, pos = {240, 0, 100}, hitpoints = 400, destpos = {100, 0, 100}, has_destpos = true}
    step(&state, &now, tick, give_up)
    if state.home_source == .Returned {
      leash_fail(&fails, "a single sweep with no target was read as a leash return - that is what a collision nudge looks like")
    }
    for _ in 1 ..< LEASH_RETURN_CONFIRM {
      step(&state, &now, tick, give_up)
    }
    if state.home_source != .Returned {
      leash_fail(&fails, "the de-aggro-with-a-destination edge did not learn an exact home (source %v)", state.home_source)
    }
    if state.home != {100, 0, 100} {
      leash_fail(&fails, "the exact home was %v, expected the destination it was handed", state.home)
    }
    if !state.returning {
      leash_fail(&fails, "the monster was not flagged as returning, so the radar marker never fires")
    }
    if state.have_damage {
      leash_fail(&fails, "the damage anchor survived the de-aggro; the next pull would start pre-spent")
    }
    // It walks home and is healed to full on arrival. The HP RISE must not be read as damage - doing so
    // would re-anchor the monster at its spawn and quietly hand the next pull a free extra 120 units.
    step(&state, &now, tick, {objid = 7, pos = {100, 0, 100}, hitpoints = 500, destpos = {100, 0, 100}, has_destpos = true})
    if state.have_damage {
      leash_fail(&fails, "the arrival heal was mistaken for damage and latched an anchor")
    }
    if state.returning {
      leash_fail(&fails, "the monster arrived home but is still flagged as returning")
    }
  }

  // 7. A recycled CObj*: same address, different monster. Inheriting the old anchors would put a home
  //    ring somewhere the new monster has never been, which is the failure mode you would never spot.
  {
    state := Leash_State{}
    leash_fold(&state, {objid = 7, pos = {100, 0, 100}, hitpoints = 500}, base)
    leash_fold(&state, {objid = 9, pos = {800, 0, 800}, hitpoints = 300}, base + tick)
    if state.objid != 9 || state.home_source != .Unknown {
      leash_fail(&fails, "a recycled object kept the previous monster's anchors (objid %d, source %v)", state.objid, state.home_source)
    }
  }

  // 8. The tint mode round-trips through flyff.cfg, and a cfg written by an older build still opens in
  //    the mode its owner left it in. density_hue_on was a bool before the leash mode joined it and made
  //    the setting an enum; dropping that key on the floor would silently turn the density tint off for
  //    everyone who had it on. Written to a temp file rather than the real cfg, which is live config.
  {
    path := fmt.tprintf("%s/leash_selftest.cfg", os.temp_dir(context.temp_allocator))
    defer os.remove(path)
    for want in ([]Radar_Mob_Tint{.None, .Density, .Leash}) {
      saved := flyff_layout_default()
      saved.mob_tint = want
      if !flyff_save_cfg(saved, path) {
        leash_fail(&fails, "could not write the round-trip cfg to %s", path)
        break
      }
      loaded := flyff_layout_default()
      loaded.mob_tint = .Density // deliberately not the default, so a no-op load cannot pass by luck
      if !flyff_load_cfg(&loaded, path) {
        leash_fail(&fails, "could not read back the round-trip cfg")
        break
      }
      if loaded.mob_tint != want {
        leash_fail(&fails, "mob_tint %v round-tripped as %v", want, loaded.mob_tint)
      }
    }
    legacy := flyff_layout_default()
    if werr := os.write_entire_file(path, transmute([]byte)string("density_hue_on=1\n")); werr == nil {
      if flyff_load_cfg(&legacy, path) && legacy.mob_tint != .Density {
        leash_fail(&fails, "a pre-enum cfg with density_hue_on=1 opened as %v, not density", legacy.mob_tint)
      }
    }
  }

  // 9. THE THREE IMPOSTORS. Each of these clears the destination OBJECT and hands over a short
  //    destination, which is byte-for-byte what a leash return looks like from here - so if either
  //    discriminator regresses, every one of them plants a confident home in the middle of a fight.
  {
    // A collision nudge in STATE_RAGE: one sweep with no target, a destination a few units away, then
    // straight back to chasing. It must cost the monster neither a home nor its damage anchor - losing
    // the anchor would hand it a free re-stamp at its current position, i.e. leash it has not earned.
    nudge := Leash_State{}
    leash_fold(&nudge, {objid = 3, pos = {500, 0, 500}, hitpoints = 900, has_target = true}, base)
    leash_fold(&nudge, {objid = 3, pos = {500, 0, 500}, hitpoints = 900, destpos = {508, 0, 500}, has_destpos = true}, base + tick)
    leash_fold(&nudge, {objid = 3, pos = {502, 0, 500}, hitpoints = 900, has_target = true}, base + tick * 2)
    if nudge.home_source != .Unknown {
      leash_fail(&fails, "a collision nudge mid-chase was read as a home (%v at %v)", nudge.home_source, nudge.home)
    }
    if !nudge.have_damage || nudge.damage_anchor != {500, 0, 500} {
      leash_fail(&fails, "a collision nudge moved the damage anchor to %v, which is free leash", nudge.damage_anchor)
    }
    // A keep-range monster holding station: no target for a long time and not moving, so the DWELL test
    // passes - only the walk test rejects it, because its destination is its own feet.
    kite := Leash_State{}
    for i in 0 ..< LEASH_REST_CONFIRM + 4 {
      leash_fold(&kite, {objid = 4, pos = {700, 0, 700}, hitpoints = 800, destpos = {700, 0, 700}, has_destpos = true}, base + tick * i64(i))
    }
    if kite.home_source == .Returned {
      leash_fail(&fails, "a monster standing on its own destination was read as having walked home")
    }
    // A low-HP flee: the longest of the three hops (attack_range * 1.7, so ~31 units at the ranged
    // extreme) and the one the walk floor exists to clear.
    flee := Leash_State{}
    leash_fold(&flee, {objid = 5, pos = {900, 0, 900}, hitpoints = 90, has_target = true}, base)
    for i in 1 ..< 6 {
      leash_fold(&flee, {objid = 5, pos = {900, 0, 900}, hitpoints = 90, destpos = {931, 0, 900}, has_destpos = true}, base + tick * i64(i))
    }
    if flee.home_source == .Returned {
      leash_fail(&fails, "a 31-unit flee hop was read as a leash return; the walk floor is %.0f", LEASH_RETURN_MIN_WALK)
    }
  }

  if fails == 0 {
    fmt.println(
      "  PASS: the thresholds are the server's (150/210 spawn, 120 engage), the worse of the two checks wins, Y is ignored, no anchor means no colour; over a full engagement every HP fall re-stamps the damage anchor, a CONFIRMED de-aggro walking a long way learns the EXACT home, the arrival heal is not read as damage, and a recycled object never inherits the last monster's anchors; and none of the three mid-chase impostors (collision nudge, keep-range hold, low-HP flee) can plant a home",
    )
  } else {
    fmt.eprintfln("  leash anchors: %d FAILURE(S)", fails)
  }
}

// ===========================================================================
// Hold self-test (run by `script selftest`)
// ===========================================================================
//
// All of this is arithmetic whose failure mode is a confidently wrong picture: a region drawn slightly
// too big loses you a train and looks exactly like a region drawn right. So every case below is built so
// that one answer is correct and computable by hand, and the numbers in the failure messages are the ones
// you would work out on paper.

hold_selftest :: proc() {
  fmt.println("  --- hold geometry: where to stand ---")
  fails := 0

  engage :: proc(obj: uintptr, x, z: f32) -> Hold_Constraint {
    return {obj = obj, center = {x, 0, z}, radius = LEASH_RETURN_TO_BEGIN, kind = .Engage, exact = true}
  }
  spawn_at :: proc(obj: uintptr, x, z: f32, flying := false) -> Hold_Constraint {
    return {obj = obj, center = {x, 0, z}, radius = leash_home_limit(flying), kind = .Spawn}
  }

  // 1. One monster: the region is its whole circle, so the best spot is its anchor and the room is the
  //    radius. If this is wrong nothing else can be right.
  {
    sol := hold_solve([]Hold_Constraint{engage(1, 0, 0)})
    if !sol.known || !sol.feasible || abs(sol.slack - LEASH_RETURN_TO_BEGIN) > 0.5 {
      leash_fail(&fails, "one monster gave %.2f units of room, expected %.0f", sol.slack, LEASH_RETURN_TO_BEGIN)
    }
    if engine.dist_horizontal(sol.center, {0, 0, 0}) > 0.5 {
      leash_fail(&fails, "one monster's best spot was %v, expected its own anchor", sol.center)
    }
    if sol.held != 1 {
      leash_fail(&fails, "one monster counted as %d held", sol.held)
    }
  }

  // 2. Two tagged 200 apart: the midpoint, 20 units to spare. This is the number that tells you a
  //    200-unit-wide pull is nearly maxed out, and it is the one a player can check with their own eyes.
  {
    sol := hold_solve([]Hold_Constraint{engage(1, 0, 0), engage(2, 0, 200)})
    if abs(sol.slack - 20) > 0.5 {
      leash_fail(&fails, "two monsters 200 apart left %.2f units of room, expected 20", sol.slack)
    }
    if engine.dist_horizontal(sol.center, {0, 0, 100}) > 0.5 {
      leash_fail(&fails, "the best spot between them was %v, expected the midpoint", sol.center)
    }
    if sol.held != 2 {
      leash_fail(&fails, "two monsters counted as %d held", sol.held)
    }
  }

  // 3. THE DIAMETER LAW, at its exact boundary. 240 apart is the last spacing that works at all, and it
  //    works from precisely one point with zero room to move; a little more and the pile is arithmetically
  //    impossible. This is the failure the whole feature exists to explain.
  {
    tight := hold_solve([]Hold_Constraint{engage(1, 0, 0), engage(2, 0, 240)})
    if !tight.feasible || tight.slack > 0.5 {
      leash_fail(&fails, "tags exactly 240 apart gave feasible=%v with %.2f units of room, expected just barely holdable with none", tight.feasible, tight.slack)
    }
    if wide := hold_solve([]Hold_Constraint{engage(1, 0, 0), engage(2, 0, 260)}); wide.feasible {
      leash_fail(&fails, "tags 260 apart were reported as holdable; no point on the map holds both")
    }
  }

  // 4. ...and what the readout does about it: name who has to be abandoned, rather than saying impossible.
  {
    dropped := make([dynamic]uintptr, context.temp_allocator)
    kept, sol := hold_prune([]Hold_Constraint{engage(1, 0, 0), engage(2, 0, 260)}, &dropped)
    if !sol.feasible || len(kept) != 1 {
      leash_fail(&fails, "pruning an impossible pair left %d constraint(s) and feasible=%v", len(kept), sol.feasible)
    }
    if len(dropped) != 1 || sol.dropped != 1 {
      leash_fail(&fails, "pruning named %d monster(s) as unkeepable, expected 1", len(dropped))
    }
  }

  // 5. MIXED RADII, which is the case a plain smallest-enclosing-circle gets wrong. A spawn tether at the
  //    origin and a tag point 200 away: the best spot is not the midpoint but where the two excesses are
  //    equal - t - 150 == (200 - t) - 120, so t = 115 with 35 units to spare.
  {
    sol := hold_solve([]Hold_Constraint{spawn_at(1, 0, 0), engage(2, 0, 200)})
    if abs(sol.slack - 35) > 0.5 {
      leash_fail(&fails, "a 150 tether against a 120 tag left %.2f units, expected 35", sol.slack)
    }
    if engine.dist_horizontal(sol.center, {0, 0, 115}) > 1 {
      leash_fail(&fails, "the weighted centre was %v, expected 115 along the segment (NOT the midpoint)", sol.center)
    }
  }

  // 6. Y is ignored by the solver as well as by the ratio: the two checks flatten it, so a monster on a
  //    dungeon floor far below its spawn is not being pulled away from it.
  {
    sol := hold_solve(
      []Hold_Constraint {
        {obj = 1, center = {0, 500, 0}, radius = LEASH_RETURN_TO_BEGIN, kind = .Engage},
        {obj = 2, center = {0, -500, 200}, radius = LEASH_RETURN_TO_BEGIN, kind = .Engage},
      },
    )
    if abs(sol.slack - 20) > 0.5 {
      leash_fail(&fails, "1000 units of vertical separation changed the room to %.2f; the server flattens Y", sol.slack)
    }
  }

  // 7. A flying monster's tether is the wider one, in the solver too.
  {
    if sol := hold_solve([]Hold_Constraint{spawn_at(1, 0, 0, true)}); abs(sol.slack - LEASH_HOME_FLYING) > 0.5 {
      leash_fail(&fails, "a flying monster's region was %.0f wide, expected %.0f", sol.slack, LEASH_HOME_FLYING)
    }
  }

  // 8. The traced region: no point on the boundary may be OUTSIDE any circle (that would be a region
  //    drawn bigger than reality, which is the dangerous direction), and the lens across two overlapping
  //    circles must be as long as the closed form says - 120 and 120 centred 200 apart overlap over
  //    z in [80, 120], so 20 units either side of the midpoint.
  {
    cons := []Hold_Constraint{engage(1, 0, 0), engage(2, 0, 200)}
    sol := hold_solve(cons)
    ring := make([][2]f32, HOLD_REGION_RAYS, context.temp_allocator)
    hold_region(cons, sol.center, ring)
    worst, span := f32(0), f32(0)
    for p in ring {
      excess, _ := hold_worst(cons, {p[0], 0, p[1]})
      worst = max(worst, excess)
      span = max(span, abs(p[1] - 100))
    }
    if worst > 0.5 {
      leash_fail(&fails, "a traced boundary point was %.2f units OUTSIDE the region - the drawn region is too big", worst)
    }
    if abs(span - 20) > 0.5 {
      leash_fail(&fails, "the traced lens reaches %.1f units from the midpoint, expected 20", span)
    }
  }

  // 9. What adding one more costs, measured at the best spot. Free / costly with the right number / cannot
  //    be held at all - the three verdicts the radar rings and the `hold` list are built on.
  {
    sol := hold_solve([]Hold_Constraint{engage(1, 0, 0)}) // room 120, best spot the origin
    if _, verdict := hold_add_verdict(sol, {0, 0, 0}, {}, false, false); verdict != .Free {
      leash_fail(&fails, "a monster standing on the best spot was not free to add (%v)", verdict)
    }
    after, verdict := hold_add_verdict(sol, {0, 0, 30}, {}, false, false)
    if verdict != .Costly || abs(after - 90) > 0.5 {
      leash_fail(&fails, "a monster 30 units out was %v leaving %.1f, expected costly leaving 90", verdict, after)
    }
    if _, verdict2 := hold_add_verdict(sol, {0, 0, 130}, {}, false, false); verdict2 != .Breaks {
      leash_fail(&fails, "a monster past the tag radius was %v, expected it to break the pile", verdict2)
    }
    // A known spawn anchor can bind instead of the tag point, and then it is the one that decides.
    if _, verdict3 := hold_add_verdict(sol, {0, 0, 10}, {0, 0, 200}, true, false); verdict3 != .Breaks {
      leash_fail(&fails, "a monster within tag range but 200 from its own spawn was %v, expected it to break the pile", verdict3)
    }
  }

  // 10. Gather sites: the coverage is optimal, each reported site reaches ground the others do not, and a
  //     site's coordinates are the roomiest spot that still reaches its own cells.
  {
    now := i64(1)
    anchors := []Spawn_Anchor {
      {pos = {0, 0, 0}, seen = now},
      {pos = {40, 0, 0}, seen = now},
      {pos = {0, 0, 40}, seen = now},
      {pos = {40, 0, 40}, seen = now},
      {pos = {600, 0, 600}, seen = now}, // a straggler no disc can reach alongside the clump
    }
    sites := make([dynamic]Gather_Site, context.temp_allocator)
    gather_sites(anchors, nil, 3, &sites)
    if len(sites) < 2 {
      leash_fail(&fails, "gather returned %d site(s) for two separate clusters", len(sites))
    } else {
      if sites[0].ground != 4 {
        leash_fail(&fails, "the best site reached %d cells, expected all 4 of the clump", sites[0].ground)
      }
      // Re-centred: the 1-centre of a 40x40 square is its middle, 28.3 from each corner, so 91.7 to spare.
      // Every raw candidate has at least one corner on its rim, which would report 63 or less.
      if abs(sites[0].slack - (LEASH_RETURN_TO_BEGIN - 28.28)) > 1.5 {
        leash_fail(&fails, "the best site reported %.1f units of room, expected %.1f - it was not re-centred", sites[0].slack, LEASH_RETURN_TO_BEGIN - 28.28)
      }
      if engine.dist_horizontal(sites[1].pos, {600, 0, 600}) > LEASH_RETURN_TO_BEGIN {
        leash_fail(&fails, "the second site was at %v, another view of the same clump rather than the straggler", sites[1].pos)
      }
    }
    // The live count comes from the live list, not from the store: they are different questions.
    gather_sites(anchors, [][3]f32{{20, 0, 20}, {21, 0, 21}}, 2, &sites)
    if len(sites) > 0 && sites[0].live != 2 {
      leash_fail(&fails, "the best site counted %d live monster(s), expected 2", sites[0].live)
    }
  }

  // 11. The store merges a re-sighting of the same ground and keeps genuinely separate ground apart. A cell
  //     is one idle monster's whole wander circle, which is why the epsilon is the wander radius and not
  //     something tighter - see the spawn store's header.
  {
    session := Session{}
    defer {delete(session.spawn_memory)}
    spawn_store_merge(&session, {10, 0, 10}, false, false, 1)
    spawn_store_merge(&session, {12, 0, 11}, false, false, 2)
    if len(session.spawn_memory) != 1 {
      leash_fail(&fails, "two sightings %.0f units apart made %d cells, expected 1", f32(2.2), len(session.spawn_memory))
    }
    spawn_store_merge(&session, {200, 0, 200}, false, false, 3)
    if len(session.spawn_memory) != 2 {
      leash_fail(&fails, "ground 200 units away merged into an existing cell (%d total)", len(session.spawn_memory))
    }
    // An exact sighting corrects a guessed one rather than sitting beside it.
    spawn_store_merge(&session, {14, 0, 12}, false, true, 4)
    if len(session.spawn_memory) != 2 || !session.spawn_memory[0].exact || session.spawn_memory[0].pos != {14, 0, 12} {
      leash_fail(&fails, "a measured home did not correct the guessed cell it landed in (%v)", session.spawn_memory[0])
    }
  }

  if fails == 0 {
    fmt.println(
      "  PASS: one monster's region is its own circle, two tagged 200 apart meet at the midpoint with 20 to spare, 240 apart is the last spacing that works and 260 is named as unkeepable rather than called impossible, mixed radii land at 115 and not the midpoint, Y is flattened, the traced boundary is never outside the real region, the three add verdicts are right, and gather covers optimally, re-centres what it reports and never reports one clump twice",
    )
  } else {
    fmt.eprintfln("  hold geometry: %d FAILURE(S)", fails)
  }
}
