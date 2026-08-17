package flyff

import "base:builtin"
import "core:fmt"
import "core:math"
import "core:math/rand"
import "core:strconv"
import "core:strings"
import "core:time"

import "../engine"

// Auto-farm: the REPL surface (`auto`, `pause`) plus the pieces the farm VERBS are built from - the
// kill/penya event log, the stats line, the commit and skip helpers, and the walk-point randomness.
//
// The farm LOOP itself is not here any more, and neither is the configuration that used to shape it.
// `auto` is a RULE LIST of one row - "always -> kill" (bh_auto_rules, behaviours.odin) - and the
// priority ladder, the approach and the target-drop watches all live inside the `kill` verb. The
// thirty-odd booleans that used to steer this file are gone with it: the ladder IS the policy now, and
// a behaviour that wants a different one says so with a different verb (`kill in_range`, `kill`
// sidestep) rather than by flipping a global. What survives here is what a verb calls into.

// A penya-gain / kill event, appended by the watcher and drained by the radar for its juice (the
// "+penya" pop + chime, the kill laser + zap). Seq-tagged so the radar replays only events newer than
// when its window opened; pruned after the TTL so the lists stay bounded with the radar closed.
Penya_Event :: struct {
  amount: i64,
  pos:    [3]f32,
  t:      i64, // time.now()._nsec
  seq:    i64,
}
Kill_Event :: struct {
  pos:     [3]f32,
  t:       i64,
  seq:     i64,
  claimed: bool, // a penya gain has already been drawn at this corpse (see penya_pair_tick)
}

// A penya rise that has been SEEN but not yet placed. It waits for the kill it belongs to: the gold is
// credited at the instant of death (__AUTO_GOLD_PICKUP), but an untargeted kill is not recorded until
// the corpse has settled, so the money reliably arrives BEFORE the kill it came from exists. Holding it
// briefly is what lets the "+penya" pop appear over the monster that dropped it instead of at our feet.
Pending_Penya :: struct {
  amount: i64,
  at:     i64,
}
PENYA_PAIR_WINDOW_NS :: i64(2_000_000_000) // a kill this close to the gain is a candidate to pair with
PENYA_PAIR_WAIT_NS :: i64(700_000_000) // give up waiting for one and place it at our own feet

EVENT_TTL :: i64(5_000_000_000) // drop penya/kill events older than this (~5s; radar juice is sub-second)

// Watch the live penya field and record gains; prune stale penya/kill events. Called every watcher tick
// (module_tick) AND every radar frame under exec_mutex, so the total accrues whether or not the radar is
// open, and both callers are serialized by the mutex (no double-count). Inert until findpenya pins penya_off.
penya_tick :: proc(session: ^Session) {
  if !session.attached {
    return
  }
  now := time.now()._nsec
  if session.layout.penya_off != 0 {
    handle := session.proc_info.handle
    base := session.proc_info.base
    pt := session.ptr_size == 4 ? engine.Value_Type.U32 : engine.Value_Type.U64
    player := read_ptr_at(handle, base + session.layout.player_rva, pt)
    if player != 0 {
      if pvv, ok := engine.read_value(handle, player + uintptr(session.layout.penya_off), .U32); ok {
        cur := i64(u32(engine.value_as_u64(.U32, pvv)))
        if !session.penya_seeded {
          session.penya_last = cur
          session.penya_seeded = true
        } else if cur > session.penya_last {
          gain := cur - session.penya_last
          session.penya_last = cur // current gold always tracks the real balance (bottom-left HUD readout)
          // QUEUED, not counted: the kill this came from may not be recorded yet (see Pending_Penya).
          // penya_pair_tick below applies the earned gate and places it.
          append(&session.penya_pending, Pending_Penya{amount = gain, at = now})
        } else if cur < session.penya_last {
          session.penya_last = cur // spent penya (repair / buy) - re-baseline, no pop
        }
      }
    }
  }
  penya_pair_tick(session, now)
  // Prune expired events (both lists). ordered_remove keeps chronological order for the radar drain.
  for i := 0; i < len(session.penya_events); {
    if now - session.penya_events[i].t > EVENT_TTL {
      ordered_remove(&session.penya_events, i)
    } else {
      i += 1
    }
  }
  for i := 0; i < len(session.kill_events); {
    if now - session.kill_events[i].t > EVENT_TTL {
      ordered_remove(&session.kill_events, i)
    } else {
      i += 1
    }
  }
}

// One gain's share of a split, for share <index> of <count>. The remainder goes to the first shares one
// unit at a time, so the shares always add back up to <amount> exactly - three mobs and 100 penya is
// 34/33/33, never 33/33/33 with a penya quietly deleted from the session total.
penya_share :: proc(amount: i64, index: int, count: int) -> i64 {
  if count <= 1 {
    return amount
  }
  share := amount / i64(count)
  if i64(index) < amount % i64(count) {
    share += 1
  }
  return share
}

// Place the penya gains that have been queued: decide whether each was farm income, and draw it over
// the corpse that dropped it rather than at our feet.
//
// A gain waits for a kill to pair with. It cannot simply be matched against the newest kill at the
// moment it is seen, because for an untargeted kill the money arrives FIRST - the server credits it as
// the mob dies, while the death watch holds the corpse for DEATH_SETTLE_NS before recording anything.
// Waiting also fixes a smaller bug on the way past: the very first kill of a session used to have its
// penya thrown away, because the earned gate compared against a last_kill_ns that was still zero.
//
// Several mobs dying inside one poll are ONE rise - the balance moves once - so the amount is split
// evenly across the corpses. It is the one figure here that is not exact, and it cannot be: with no
// per-kill message from the server (this build sends none), the client is never told which mob paid
// what. The total, the count and the places are all exact; only the division between them is a guess.
penya_pair_tick :: proc(session: ^Session, now: i64) {
  index := 0
  for index < len(session.penya_pending) {
    pending := session.penya_pending[index]
    // Kills close enough in time to be what this gain came from, still unspoken for.
    corpses := make([dynamic]int, 0, 8, context.temp_allocator)
    for kill, i in session.kill_events {
      if !kill.claimed && abs(kill.t - pending.at) <= PENYA_PAIR_WINDOW_NS {
        append(&corpses, i)
      }
    }
    if len(corpses) == 0 && now - pending.at < PENYA_PAIR_WAIT_NS {
      index += 1 // the kill may still be settling - give it the rest of the window
      continue
    }
    ordered_remove(&session.penya_pending, index)

    // The earned gate, unchanged in meaning but measured symmetrically: the kill can now legitimately
    // land either side of the gain, so an absolute difference is the only form of it that still holds.
    penya_cap := session.layout.lb_penya_cap
    earned :=
      abs(session.last_kill_ns - pending.at) <= LB_PENYA_KILL_WINDOW_NS &&
      (penya_cap <= 0 || pending.amount <= penya_cap)
    if earned {
      session.penya_total += pending.amount
      stats_note_penya(&session.stats, pending.amount, pending.at)
      if len(corpses) == 0 {
        // Nothing to pin it to (a drop we saw but no kill we recorded) - our own feet, as it always was.
        position, _ := read_player_pos(session)
        session.penya_seq += 1
        append(&session.penya_events, Penya_Event{amount = pending.amount, pos = position, t = now, seq = session.penya_seq})
      } else {
        for kill_index, share_index in corpses {
          kill := &session.kill_events[kill_index]
          kill.claimed = true
          share := penya_share(pending.amount, share_index, len(corpses))
          if share <= 0 {
            continue
          }
          session.penya_seq += 1
          append(&session.penya_events, Penya_Event{amount = share, pos = kill.pos, t = now, seq = session.penya_seq})
        }
      }
    }
    lb_note_penya_gain(session, pending.amount, pending.at) // leaderboard span (its own gates)
  }
}

// How long a recorded death keeps its object out of a second recording. Four watchers can now see the
// same corpse - the `kill` verb, pause_resume, the manual focus watch and the death watch - and two of
// them polling at tick rate WILL see the same HP<=0 in the same tick. Longer than the corpse despawn
// delay so a slow watcher can't double-count on a later sweep either.
KILL_DEDUP_NS :: i64(15_000_000_000)

// True if <obj>'s death has already been recorded within the dedup window.
kill_already_recorded :: proc(session: ^Session, obj: uintptr, now: i64) -> bool {
  return recent_list_contains(session.kill_recorded[:], obj, now, KILL_DEDUP_NS)
}

// Record a confirmed kill of <killed_obj> at <pos>. THE choke point for "something died" - every
// watcher reaches it, and everything a kill means happens here and nowhere else: the tally, the
// leaderboard attribution, the per-species count `kills_of` reads, the pocket/cluster ranking anchor,
// the penya "earned" window, the radar's laser + zap and the session statistics. It used to be the
// choke point for only the last two, with the rest copied into two of the call sites; a fourth
// reporter (the death watch) made that untenable.
//
// <name> names the species when the caller knows it - the death watch reads it off the mob while it is
// still alive, because the committed-pick fallback below belongs to a DIFFERENT mob when the kill was
// an untargeted AOE one. Empty = resolve it the old way.
//
// Returns false when this object's death was already recorded (see KILL_DEDUP_NS) and nothing was done.
record_kill_event :: proc(session: ^Session, killed_obj: uintptr, pos: [3]f32, now: i64, name := "") -> bool {
  if kill_already_recorded(session, killed_obj, now) {
    return false
  }
  i := 0
  for i < len(session.kill_recorded) {
    r := session.kill_recorded[i]
    if now - r.t >= KILL_DEDUP_NS {
      unordered_remove(&session.kill_recorded, i)
    } else {
      i += 1
    }
  }
  append(&session.kill_recorded, TC_Recent{obj = killed_obj, t = now})

  // Queue the corpse for findmurderer. It is fed from HERE and not from the death watch alone because a
  // TARGETED kill is the strongest evidence the tool has - we chose the mob and we killed it, no
  // inference involved - and hanging the sampler off untargeted deaths alone made it unbootstrappable:
  // the obvious way to teach it (target something, press F2) is exactly the path the watch skips, so it
  // sat armed forever learning nothing.
  murderer_note_corpse(session, killed_obj, now)

  session.auto_count += 1
  session.last_kill_pos = pos // the anchor the pocket/cluster rungs rank the next pick from
  session.last_kill_set = true
  session.kill_seq += 1
  session.last_kill_ns = now // opens the penya "earned" window (see penya_tick)
  append(&session.kill_events, Kill_Event{pos = pos, t = now, seq = session.kill_seq})
  lb_record_kill(session, killed_obj, name) // leaderboard span (no-op unless recording)
  script_note_kill(session, killed_obj, name) // per-species tally for `kills_of` (no-op unless running)
  stats_note_kill(session, killed_obj, now, name) // session totals + the rolling timeline (stats.odin)
  return true
}

// The species a kill is tallied under, shared by all three tallies so they can never disagree.
// <override> wins outright (the caller watched the mob die and named it while it was alive); otherwise
// the committed pick's name, which is what covers the usual case of the object being freed before the
// death is confirmed; otherwise a live read; otherwise "" for the caller to default.
kill_species_name :: proc(session: ^Session, killed_obj: uintptr, override: string) -> string {
  if override != "" {
    return override
  }
  name := panel_buf_str(session.lb_cur_name[:])
  if name == "" && session.attached {
    if live, ok := engine.read_obj_name(session.proc_info.handle, session.ptr_size, killed_obj, session.layout.name_off); ok {
      name = live
    }
  }
  return name
}

// Detect a HAND kill (auto off) so the radar laser/zap still fire when you farm manually. Watches the
// player's own m_pObjFocus: when the watched target's HP hits 0 it records ONE kill event at its last
// live position. No-op while auto is on (the chart's count_kill block owns kill detection then -
// running both would double the laser, and the fast re-target would race this). Called from the radar
// laser is drawn); the guard obj/recorded flag lives on the session and resets when the focus changes.
kill_watch_tick :: proc(session: ^Session, now: i64) {
  if session.auto_on {
    session.manual_kill_obj = 0
    session.manual_kill_recorded = false
    return
  }
  focus, ok := read_focus_ptr(session)
  if !ok || focus == 0 || !focus_obj_live(session, focus) {
    session.manual_kill_obj = 0
    session.manual_kill_recorded = false
    return
  }
  if focus != session.manual_kill_obj {
    session.manual_kill_obj = focus // a new target - track it fresh
    session.manual_kill_recorded = false
  }
  if pos, pok := engine.read_vec3(session.proc_info.handle, focus + uintptr(session.layout.pos_off)); pok {
    session.manual_kill_pos = pos // keep the death-spot fresh while it's alive
  }
  if !session.manual_kill_recorded {
    if hp, hok := read_mob_hp(session, focus); hok && hp <= 0 {
      // The mob is still readable here (its HP was just read off it), so the statistics' species
      // lookup gets a live name even with no behaviour running to have committed one.
      record_kill_event(session, focus, session.manual_kill_pos, now) // it just died - one beam + zap
      session.manual_kill_recorded = true
    }
  }
}

// ===========================================================================
// THE DEATH WATCH - kills you never targeted.
//
// Every other kill path identifies the corpse through an object the tool committed to or the player
// selected. Kill something with an AOE skill and no target and nothing sets last_kill_ns, so the penya
// arrives and penya_tick classes it as a wallet event: no "+penya" pop, no session income, no kills/min,
// no species row, no `kills_of` latch, no laser. The whole AOE loop was invisible to every counter.
//
// The missing input is "a monster near me went from alive to dead", so this keeps a roster of nearby
// monsters and diffs it. Three things make that honest:
//
//   - ONLY AN OBSERVED alive -> dead TRANSITION IS A KILL. A mob first seen already dead is a corpse
//     you walked past. A mob that vanishes without ever being seen at HP<=0 despawned, and gets no
//     credit: at a 100ms sweep a real death is always seen first, because the corpse lingers seconds.
//   - CREDIT IS EARNED, NOT ASSUMED. Someone else's kill three metres away is still a death. A mob
//     counts only if it was coming for US (m_idDest, the same signal the picker's rung 1 uses) or it
//     took damage while standing within reach - and once findmurderer has run, only if the corpse's
//     m_idMurderer says so outright, which also correctly declines a kill stolen off us.
//   - IT NEVER TOUCHES A CORPSE THAT ALREADY HAS A REPORTER. The targeted paths own their picks (see
//     death_watch_owned_elsewhere), so this is strictly additive and cannot lose a kill by being
//     stricter than they are. record_kill_event's dedup ring is the backstop, not the plan.
//
// The gold itself needs no attribution: __AUTO_GOLD_PICKUP is defined in this client, so penya is
// credited straight to the killer at the moment of death rather than dropped as a lootable item, and
// nothing here stores per-species penya. Five mobs dying at once produce one honest "+N penya".

DEATH_WATCH_NS :: i64(100_000_000) // sweep period. A corpse lingers ~5s, so 100ms cannot miss a death
DEATH_WATCH_RADIUS :: f32(60) // how far out we watch. Beyond this an AOE skill cannot have been ours
DEATH_WATCH_DAMAGE_RADIUS :: f32(45) // "took damage while within reach of us" - the weaker credit test
DEATH_WATCH_LOST_NS :: i64(2_000_000_000) // drop a roster entry unseen for this long (it despawned)
// How long to let a corpse SETTLE before ruling on it. HP reaching 0 and "who killed it" arrive on two
// different packets: OnDamage brings m_nHitPoint down, and the separate MOVERDEATH snapshot is what
// writes m_idMurderer. Reading the corpse the instant HP hits 0 therefore catches the field about half
// the time, which is exactly what findmurderer's first live run looked like - a handful of candidate
// pairs, never the same ones twice, nothing unanimous. The corpse lingers seconds, the penya window is
// ten, and a kill counted 400ms late is indistinguishable - so there is nothing to trade off here.
DEATH_SETTLE_NS :: i64(400_000_000)
DEATH_WATCH_VERDICTS :: 24 // how many recent deaths `deathwatch` can show

// Why a death was counted as ours. Latched from the strongest observation made while the mob was alive
// (Aggro outranks Damage), and only ever reported - death_watch_is_ours is what decides.
Death_Watch_Credit :: enum {
  None, // nothing ever said this mob was ours
  // It DIED inside our reach and nothing stronger explained it. This rung exists because the two below
  // it both need the mob to survive long enough to be sampled saying so, and an AOE nuke does not leave
  // it alive that long: a mob taken from full HP to 0 between two 100ms sweeps is never seen with HP
  // falling, and one that never got a turn to retaliate is never seen aggro'd either. That is the whole
  // AOE case, so without this the feature declined exactly the kills it was built for. It is the
  // weakest signal here - a kill someone else lands beside you looks identical - which is what
  // findmurderer is for; once pinned, exact evidence overrules all three of these.
  Proximity,
  Damage, // its HP fell while it stood within DEATH_WATCH_DAMAGE_RADIUS of us
  Aggro, // its m_idDest was our OBJID: it was coming for us
}

// What m_idMurderer says, read off the corpse. Unknown until findmurderer has pinned the offsets, which
// is why the heuristic above exists at all; once it has, this overrides it in both directions.
Death_Watch_Exact :: enum {
  Unknown,
  Ours,
  Theirs,
}

Death_Watch_Entry :: struct {
  obj:       uintptr,
  pos:       [3]f32, // last LIVE position - the death spot for the laser + zap
  hitpoints: i64, // last live HP, for the "took damage" test
  name:      [64]u8, // read once while alive; the committed-pick fallback names the WRONG mob here
  seen_at:   i64,
  died_at:   i64, // first sweep that saw HP<=0; the verdict waits DEATH_SETTLE_NS past it. 0 = alive
  credit:    Death_Watch_Credit,
  counted:   bool, // its death has been folded already (guard against re-firing every sweep)
}

// One confirmed death and what was made of it. Kept in a small ring purely so `deathwatch` can answer
// "why was that not counted", which is the only question this feature can be debugged with.
Death_Watch_Verdict :: struct {
  obj:      uintptr,
  pos:      [3]f32,
  name:     [64]u8,
  at:       i64,
  credit:   Death_Watch_Credit,
  exact:    Death_Watch_Exact,
  ours:     bool,
  distance: f32, // how far away it died - the number to look at when a verdict surprises you
  murderer: u32, // the raw m_idMurderer when pinned (0 = unpinned or unread) - who took it instead
}

// One monster as seen by one sweep. The tick fills these from memory; death_watch_fold is a pure
// function of them, which is what lets the selftest drive the transition machine over synthetic sweeps.
Death_Watch_Sample :: struct {
  obj:       uintptr,
  pos:       [3]f32,
  hitpoints: i64,
  name:      string,
  dead:      bool,
  aggro:     bool, // its m_idDest is us, this sweep
  near:      bool, // within DEATH_WATCH_DAMAGE_RADIUS, this sweep
  distance:  f32,
  exact:     Death_Watch_Exact, // only meaningful on a dead sample (m_idMurderer)
  murderer:  u32,
}

// The verdict. Exact evidence wins outright in BOTH directions - a corpse that names someone else is
// not ours however hard it was chasing us a second ago.
death_watch_is_ours :: proc(credit: Death_Watch_Credit, exact: Death_Watch_Exact) -> bool {
  switch exact {
  case .Ours:
    return true
  case .Theirs:
    return false
  case .Unknown:
    return credit != .None
  }
  return false
}

// Fold one sweep into the roster, appending a verdict per confirmed death. PURE - no session, no memory
// reads, no clock but the <now> handed in. Returns the index into <deaths> where this sweep's verdicts
// start, so the caller can record the ones that were ours without re-scanning the ring.
death_watch_fold :: proc(roster: ^[dynamic]Death_Watch_Entry, samples: []Death_Watch_Sample, now: i64, deaths: ^[dynamic]Death_Watch_Verdict) -> int {
  start := len(deaths)
  for sample in samples {
    index := -1
    for entry, i in roster {
      if entry.obj == sample.obj {
        index = i
        break
      }
    }
    if index < 0 {
      if sample.dead {
        continue // first sighting, already a corpse: we never saw it alive, so nothing died in front of us
      }
      fresh := Death_Watch_Entry{obj = sample.obj, pos = sample.pos, hitpoints = sample.hitpoints, seen_at = now}
      panel_buf_set(fresh.name[:], sample.name)
      if sample.aggro {
        fresh.credit = .Aggro
      }
      append(roster, fresh)
      continue
    }
    entry := &roster[index]
    entry.seen_at = now
    if sample.aggro && entry.credit < .Aggro {
      entry.credit = .Aggro
    }
    // The death itself, inside our reach, IS the evidence - see Proximity. Checked here rather than in
    // the alive branch because a mob that dies in one sweep never HAS an alive branch worth sampling.
    if sample.dead && sample.near && entry.credit < .Proximity {
      entry.credit = .Proximity
    }
    if !sample.dead {
      // entry.hitpoints > 0 guards the baseline: a live mover always has HP, so a zero can only be a
      // failed read, and treating it as a real value would either invent a damage event or swallow one.
      if sample.near && entry.hitpoints > 0 && sample.hitpoints < entry.hitpoints && entry.credit < .Damage {
        entry.credit = .Damage
      }
      entry.pos = sample.pos // the last LIVE position: a corpse slides/sinks while it plays the animation
      if sample.hitpoints > 0 {
        entry.hitpoints = sample.hitpoints
      }
      if sample.name != "" && panel_buf_str(entry.name[:]) == "" {
        panel_buf_set(entry.name[:], sample.name)
      }
      continue
    }
    if entry.counted {
      continue
    }
    if entry.died_at == 0 {
      entry.died_at = now // the corpse is new - let the death packet land before ruling on it
      continue
    }
    if now - entry.died_at < DEATH_SETTLE_NS {
      continue
    }
    entry.counted = true
    verdict := Death_Watch_Verdict {
      obj      = entry.obj,
      pos      = entry.pos,
      name     = entry.name,
      at       = now,
      credit   = entry.credit,
      exact    = sample.exact,
      ours     = death_watch_is_ours(entry.credit, sample.exact),
      distance = sample.distance,
      murderer = sample.murderer,
    }
    append(deaths, verdict)
  }
  // Anything not seen this sweep for a while walked out of range or despawned. No credit either way:
  // a death is a death we SAW, and at this sweep rate we always see it.
  i := 0
  for i < len(roster) {
    if now - roster[i].seen_at >= DEATH_WATCH_LOST_NS {
      unordered_remove(roster, i)
    } else {
      i += 1
    }
  }
  return start
}

// A corpse the targeted kill paths already own: the `kill` verb's committed pick, the manual focus
// watch, and anything the picker locked in the last TC_RECENT_NS. Skipping those is what makes the
// watch strictly ADDITIVE - it holds a stricter credit test than they do, so racing them could only
// ever lose a kill that used to count.
death_watch_owned_elsewhere :: proc(session: ^Session, obj: uintptr, now: i64) -> bool {
  if session.script.pick.set && session.script.pick.obj == obj {
    return true
  }
  if session.manual_kill_obj == obj {
    return true
  }
  return recent_list_contains(session.tc_recent[:], obj, now, TC_RECENT_NS)
}

// m_idMurderer, read off a corpse and compared with our own m_idPlayer. Unknown until findmurderer has
// pinned both offsets. The client writes the field in CDPClient::OnMoverDeath, so it only means
// anything once the mover is dead - which is the only place this is called from.
death_watch_murderer :: proc(session: ^Session, corpse: uintptr, my_player_id: u32) -> (exact: Death_Watch_Exact, murderer: u32) {
  if session.layout.murderer_off == 0 || my_player_id == 0 {
    return .Unknown, 0
  }
  value, ok := engine.read_value(session.proc_info.handle, corpse + uintptr(session.layout.murderer_off), .U32)
  if !ok {
    return .Unknown, 0
  }
  murderer = u32(engine.value_as_u64(.U32, value))
  if murderer == 0 || murderer == NULL_ID {
    return .Unknown, murderer // killed by a monster, or the death packet has not landed yet
  }
  return murderer == my_player_id ? .Ours : .Theirs, murderer
}

// Our own m_idPlayer (idplayer_off), the value a corpse's m_idMurderer is compared against.
// 0 = unpinned / unreadable, which leaves the exact test Unknown and the heuristic in charge.
read_player_id :: proc(session: ^Session) -> u32 {
  if session.layout.idplayer_off == 0 {
    return 0
  }
  handle := session.proc_info.handle
  pt := session.ptr_size == 4 ? engine.Value_Type.U32 : engine.Value_Type.U64
  player := read_ptr_at(handle, session.proc_info.base + session.layout.player_rva, pt)
  if player == 0 {
    return 0
  }
  if value, ok := engine.read_value(handle, player + uintptr(session.layout.idplayer_off), .U32); ok {
    return u32(engine.value_as_u64(.U32, value))
  }
  return 0
}

// One sweep: sample every nearby monster, fold it into the roster, record the deaths that were ours.
// Called from module_tick just before penya_tick. Inert without hp_off - HP<=0 IS the death signal.
death_watch_tick :: proc(session: ^Session, now: i64) {
  if !session.attached || session.layout.hp_off == 0 {
    return
  }
  if now - session.death_watch_at < DEATH_WATCH_NS {
    return
  }
  session.death_watch_at = now
  murderer_pending_tick(session, now) // settled corpses queued by any kill path (recon.odin)
  world, player, ppos, ok := tc_resolve_anchors(session)
  if !ok {
    return
  }
  my_player_id := read_player_id(session)
  propbase, player_ai := radar_prop_ctx(session, player)
  blips := make([dynamic]Radar_Blip, context.temp_allocator)
  name_cache := make(map[uintptr]Radar_Name_Entry, 16, context.temp_allocator)
  radar_gather_movers(session, world, player, propbase, player_ai, ppos[0], ppos[2], DEATH_WATCH_RADIUS, &blips, nil, &name_cache, now, true)

  samples := make([dynamic]Death_Watch_Sample, 0, len(blips), context.temp_allocator)
  for blip in blips {
    if blip.kind != .Monster && blip.kind != .Unclassified {
      continue
    }
    if death_watch_owned_elsewhere(session, blip.obj, now) {
      continue
    }
    distance := engine.dist_horizontal(blip.pos, ppos)
    sample := Death_Watch_Sample {
      obj       = blip.obj,
      pos       = blip.pos,
      hitpoints = blip.hitpoints,
      dead      = blip.dead,
      aggro     = blip.aggro,
      near      = distance <= DEATH_WATCH_DAMAGE_RADIUS,
      distance  = distance,
    }
    if blip.dead {
      sample.exact, sample.murderer = death_watch_murderer(session, blip.obj, my_player_id)
    } else if !death_watch_named(session, blip.obj) {
      // Name it while it is ALIVE, and only until that succeeds: reading a name off a corpse is
      // unreliable, and the usual committed-pick fallback names whatever the picker last targeted -
      // a different mob entirely, which is how an AOE kill would silently land in the wrong species row.
      if name, nok := read_mover_name(session, blip.obj); nok {
        sample.name = name
      }
    }
    append(&samples, sample)
  }

  start := death_watch_fold(&session.death_watch, samples[:], now, &session.death_watch_deaths)
  for &verdict in session.death_watch_deaths[start:] {
    if !verdict.ours {
      continue
    }
    record_kill_event(session, verdict.obj, verdict.pos, now, panel_buf_str(verdict.name[:]))
  }
  for len(session.death_watch_deaths) > DEATH_WATCH_VERDICTS {
    ordered_remove(&session.death_watch_deaths, 0)
  }
}

// Is <obj> on the roster WITH a name? False also for a known mob whose name read failed, so the next
// sweep tries again rather than tallying it as "?" forever.
death_watch_named :: proc(session: ^Session, obj: uintptr) -> bool {
  for &entry in session.death_watch {
    if entry.obj == obj {
      return panel_buf_str(entry.name[:]) != ""
    }
  }
  return false
}

death_watch_reset :: proc(session: ^Session) {
  clear(&session.death_watch)
  clear(&session.death_watch_deaths)
  session.death_watch_at = 0
}

death_watch_credit_label :: proc(credit: Death_Watch_Credit, exact: Death_Watch_Exact, murderer: u32) -> string {
  switch exact {
  case .Ours:
    return "murderer is us"
  case .Theirs:
    return fmt.tprintf("murderer is %d, not us", murderer)
  case .Unknown:
  }
  switch credit {
  case .Aggro:
    return "it was coming for us"
  case .Damage:
    return "took damage in reach of us"
  case .Proximity:
    return "died in reach of us"
  case .None:
    return "nothing said it was ours"
  }
  return "?"
}

// `deathwatch` - the roster and the recent verdicts. The only instrument this feature has: everything
// else it does is invisible by design (a number that goes up somewhere else).
cli_deathwatch :: proc(session: ^Session, args: []string) {
  if !session.attached {
    fmt.println("deathwatch: attach first.")
    return
  }
  if session.layout.hp_off == 0 {
    fmt.println("deathwatch: OFF - hp_off is not pinned, and HP<=0 is the death signal. fix: run 'setup <name>'.")
    return
  }
  mode := session.layout.murderer_off != 0 && session.layout.idplayer_off != 0 ? "EXACT (m_idMurderer)" : "heuristic (aggro / damage seen)"
  fmt.printfln("deathwatch: credit mode %s%s", mode, session.layout.murderer_off == 0 ? "   - 'findmurderer' upgrades it" : "")
  ppos, _ := read_player_pos(session)
  fmt.printfln("  watching %d monster(s) within %.0f:", len(session.death_watch), DEATH_WATCH_RADIUS)
  for &entry in session.death_watch {
    name := panel_buf_str(entry.name[:])
    fmt.printfln(
      "    %-24s hp %-8d %5.1f away  %s",
      name == "" ? "?" : name,
      entry.hitpoints,
      engine.dist_horizontal(entry.pos, ppos),
      entry.credit == .None ? "-" : death_watch_credit_label(entry.credit, .Unknown, 0),
    )
  }
  if len(session.death_watch_deaths) == 0 {
    fmt.println("  no deaths seen yet (targeted kills are owned by the kill verb and never appear here).")
    return
  }
  now := time.now()._nsec
  uncredited := 0
  fmt.println("  recent deaths (newest last):")
  for &verdict in session.death_watch_deaths {
    name := panel_buf_str(verdict.name[:])
    if !verdict.ours {
      uncredited += 1
    }
    fmt.printfln(
      "    %-24s %5.1fs ago  %5.1f away  %s  (%s)",
      name == "" ? "?" : name,
      f64(now - verdict.at) / 1e9,
      verdict.distance,
      verdict.ours ? "COUNTED" : "not ours",
      death_watch_credit_label(verdict.credit, verdict.exact, verdict.murderer),
    )
  }
  if uncredited > 0 && session.layout.murderer_off == 0 {
    fmt.printfln("  %d of those were declined on a GUESS. If they were yours, 'findmurderer' replaces the", uncredited)
    fmt.println("  guess with the client's own answer (it pins itself after a few kills, targeted ones count).")
  }
}

// The death watch's transition machine, over synthetic sweeps. death_watch_fold is deliberately pure so
// this can exist: everything the feature does live is a number going up somewhere else, and the two ways
// it can be wrong - counting a death that was not ours, and missing one that was - are both invisible
// from outside. Run by `script selftest`.
@(private = "file")
death_watch_fail :: proc(fails: ^int, format: string, args: ..builtin.any) {
  fmt.eprintfln("  FAIL: %s", fmt.tprintf(format, ..args))
  fails^ += 1
}

death_watch_selftest :: proc() {
  fmt.println("  --- death watch ---")
  fails := 0
  base := i64(1_700_000_000_000_000_000)

  // 1. A mob first seen as a corpse is something we walked past, not something that died in front of
  //    us. Nothing else in the machine can tell those apart, so this is the load-bearing one.
  {
    roster := make([dynamic]Death_Watch_Entry, context.temp_allocator)
    deaths := make([dynamic]Death_Watch_Verdict, context.temp_allocator)
    death_watch_fold(&roster, {{obj = 1, hitpoints = 0, dead = true, aggro = true}}, base, &deaths)
    if len(deaths) != 0 {
      death_watch_fail(&fails, "a mob first seen already dead counted as a kill")
    }
    if len(roster) != 0 {
      death_watch_fail(&fails, "a corpse we never saw alive was put on the roster")
    }
  }

  // 2. alive -> dead is exactly ONE death, at the last LIVE position (a corpse slides while it plays
  //    the death animation) and under the name read while it was alive.
  {
    roster := make([dynamic]Death_Watch_Entry, context.temp_allocator)
    deaths := make([dynamic]Death_Watch_Verdict, context.temp_allocator)
    death_watch_fold(&roster, {{obj = 1, pos = {10, 0, 20}, hitpoints = 500, name = "Aibatt", aggro = true}}, base, &deaths)
    // The first dead sighting only starts the settle clock - "who killed it" arrives on a later packet
    // than the zeroed HP, so a verdict taken here would be ruling on a field that is not written yet.
    death_watch_fold(&roster, {{obj = 1, pos = {99, 0, 99}, hitpoints = 0, dead = true}}, base + 100_000_000, &deaths)
    if len(deaths) != 0 {
      death_watch_fail(&fails, "a corpse was ruled on before the death packet could land")
    }
    death_watch_fold(&roster, {{obj = 1, pos = {99, 0, 99}, hitpoints = 0, dead = true}}, base + 100_000_000 + DEATH_SETTLE_NS, &deaths)
    if len(deaths) != 1 {
      death_watch_fail(&fails, "alive -> dead produced %d deaths, wanted 1", len(deaths))
    } else {
      if !deaths[0].ours {
        death_watch_fail(&fails, "a mob that was coming for us was not credited")
      }
      if death_pos := deaths[0].pos; death_pos != ([3]f32{10, 0, 20}) {
        death_watch_fail(&fails, "the death was recorded at the corpse's position, not its last live one")
      }
      if panel_buf_str(deaths[0].name[:]) != "Aibatt" {
        death_watch_fail(&fails, "the death lost the name read while the mob was alive (got '%s')", panel_buf_str(deaths[0].name[:]))
      }
    }
    // 3. And the corpse is still there on the next sweep. It must not count again.
    death_watch_fold(&roster, {{obj = 1, pos = {99, 0, 99}, hitpoints = 0, dead = true}}, base + 200_000_000 + DEATH_SETTLE_NS, &deaths)
    if len(deaths) != 1 {
      death_watch_fail(&fails, "the same corpse counted twice (%d deaths)", len(deaths))
    }
  }

  // 4. A mob that stops being seen without ever reading dead walked away or despawned. No credit, and
  //    no roster leak either - the entry has to go, or every mob the map ever had accumulates.
  {
    roster := make([dynamic]Death_Watch_Entry, context.temp_allocator)
    deaths := make([dynamic]Death_Watch_Verdict, context.temp_allocator)
    death_watch_fold(&roster, {{obj = 1, hitpoints = 500, aggro = true}}, base, &deaths)
    death_watch_fold(&roster, nil, base + DEATH_WATCH_LOST_NS + 1, &deaths)
    if len(deaths) != 0 {
      death_watch_fail(&fails, "a mob that vanished without dying was counted as a kill")
    }
    if len(roster) != 0 {
      death_watch_fail(&fails, "a mob unseen for %.0fs stayed on the roster", f64(DEATH_WATCH_LOST_NS) / 1e9)
    }
  }

  // 5. Credit is EARNED. Someone else's kill three metres away is still a death.
  {
    roster := make([dynamic]Death_Watch_Entry, context.temp_allocator)
    deaths := make([dynamic]Death_Watch_Verdict, context.temp_allocator)
    death_watch_fold(&roster, {{obj = 1, hitpoints = 500}, {obj = 2, hitpoints = 500}, {obj = 3, hitpoints = 500}}, base, &deaths)
    death_watch_fold(
      &roster,
      { // 1 was never ours; 2 came for us; 3 took damage while standing in reach
        {obj = 1, hitpoints = 400, near = false},
        {obj = 2, hitpoints = 500, aggro = true},
        {obj = 3, hitpoints = 400, near = true},
      },
      base + 100_000_000,
      &deaths,
    )
    death_watch_fold(
      &roster,
      {{obj = 1, dead = true}, {obj = 2, dead = true}, {obj = 3, dead = true}},
      base + 200_000_000,
      &deaths,
    )
    death_watch_fold( // past the settle, so the verdicts are taken
      &roster,
      {{obj = 1, dead = true}, {obj = 2, dead = true}, {obj = 3, dead = true}},
      base + 200_000_000 + DEATH_SETTLE_NS,
      &deaths,
    )
    if len(deaths) != 3 {
      death_watch_fail(&fails, "three mobs died, %d deaths recorded", len(deaths))
    } else {
      if deaths[0].ours {
        death_watch_fail(&fails, "a mob that never touched us was credited to us")
      }
      if !deaths[1].ours || deaths[1].credit != .Aggro {
        death_watch_fail(&fails, "aggro did not credit the kill (credit=%v ours=%v)", deaths[1].credit, deaths[1].ours)
      }
      if !deaths[2].ours || deaths[2].credit != .Damage {
        death_watch_fail(&fails, "damage in reach did not credit the kill (credit=%v ours=%v)", deaths[2].credit, deaths[2].ours)
      }
    }
  }

  // 5b. THE AOE CASE, and the one the first live run got wrong: a mob taken from full HP to 0 between
  //     two sweeps is never seen with its HP falling, and one that never got a turn is never seen
  //     aggro'd. Dying inside our reach has to be enough on its own, or the feature declines exactly
  //     the kills it exists for. A death at the same instant but OUT of reach still must not count.
  {
    roster := make([dynamic]Death_Watch_Entry, context.temp_allocator)
    deaths := make([dynamic]Death_Watch_Verdict, context.temp_allocator)
    death_watch_fold(&roster, {{obj = 1, hitpoints = 500}, {obj = 2, hitpoints = 500}}, base, &deaths)
    for at in ([2]i64{base + 100_000_000, base + 100_000_000 + DEATH_SETTLE_NS}) {
      death_watch_fold(&roster, {{obj = 1, hitpoints = 0, dead = true, near = true}, {obj = 2, hitpoints = 0, dead = true}}, at, &deaths)
    }
    if len(deaths) != 2 {
      death_watch_fail(&fails, "two one-shot deaths produced %d verdicts", len(deaths))
    } else {
      if !deaths[0].ours || deaths[0].credit != .Proximity {
        death_watch_fail(&fails, "a mob one-shot inside our reach was not credited (credit=%v)", deaths[0].credit)
      }
      if deaths[1].ours {
        death_watch_fail(&fails, "a mob that died OUT of reach was credited to us anyway")
      }
    }
  }

  // 6. Exact evidence (m_idMurderer) overrides the heuristic in BOTH directions. Declining a kill
  //    stolen off something that was chasing us is the half that only this test covers.
  {
    if death_watch_is_ours(.Aggro, .Theirs) {
      death_watch_fail(&fails, "a corpse naming someone else was still counted as ours")
    }
    if !death_watch_is_ours(.None, .Ours) {
      death_watch_fail(&fails, "a corpse naming US was not counted (nothing else had said it was ours)")
    }
    if death_watch_is_ours(.None, .Unknown) {
      death_watch_fail(&fails, "a death with no evidence at all was counted as ours")
    }
  }

  // 7. Splitting one gain across several corpses must not lose or invent penya. The pops are the only
  //    approximate thing in this feature; the session total is not allowed to become approximate with
  //    them, and integer division silently drops the remainder unless someone is handing it out.
  {
    for amount in ([5]i64{0, 1, 100, 1_000_003, 7}) {
      for count in 1 ..= 6 {
        total := i64(0)
        for index in 0 ..< count {
          share := penya_share(amount, index, count)
          if share < 0 {
            death_watch_fail(&fails, "penya_share(%d, %d/%d) was negative", amount, index, count)
          }
          total += share
        }
        if total != amount {
          death_watch_fail(&fails, "%d penya split %d ways added back up to %d", amount, count, total)
        }
      }
    }
  }

  if fails == 0 {
    fmt.println(
      "  PASS: only an observed alive -> dead transition counts, once, at its last live position, under its live name and never before the death packet has had time to land; a mob that merely vanished does not count and does not leak; credit needs aggro, damage or a death inside our reach (the AOE one-shot case) and never a death outside it; and m_idMurderer overrides all of them both ways; and a gain split across corpses always adds back up to itself",
    )
  } else {
    fmt.eprintfln("  FAILED: %d death-watch check(s)", fails)
  }
}

// Human-readable run timer: "45s", "4m12s", "1h04m22s".
fmt_elapsed :: proc(ns: i64) -> string {
  s := ns / 1_000_000_000
  if s < 0 {
    s = 0
  }
  h := s / 3600
  m := (s % 3600) / 60
  sec := s % 60
  if h > 0 {
    return fmt.tprintf("%dh%02dm%02ds", h, m, sec)
  }
  if m > 0 {
    return fmt.tprintf("%dm%02ds", m, sec)
  }
  return fmt.tprintf("%ds", sec)
}

// One-line auto-farm stats since toggle-on: kill counter, run timer, kills/min.
auto_stats :: proc(session: ^Session, now: i64) -> string {
  el := now - session.auto_start
  if el < 0 {
    el = 0
  }
  mins := f64(el) / 60_000_000_000.0
  kpm := mins > 0 ? f64(session.auto_count) / mins : 0
  ppos, ppos_ok := read_player_pos(session)
  if !ppos_ok {
    return fmt.tprintf("kill #%d  %s  %.1f/min", session.auto_count, fmt_elapsed(el), kpm)
  }
  return fmt.tprintf("kill #%d  %s  %.1f/min dist_3d: %.1f", session.auto_count, fmt_elapsed(el), kpm, engine.dist_3d(session.last_kill_pos, ppos))
}


// Is the RUNNING BEHAVIOUR one that commits to its target and steps around jams? That is what has to
// relax the reach gate: hunt deliberately picks mobs it cannot currently walk to, because side-stepping
// in is the whole point, and gating them out would leave it nothing to commit to.
//
// It used to be `session.hunt_on`, a mode you toggled. There is no mode any more - "hunt" is a rule -
// so the question is asked of the PROGRAM: does it contain a `kill` that side-steps? The run answers it
// once at start (script_run.sidestep_chart) rather than re-scanning the steps per pick.
// A live sweep still suppresses it: the lane owns the route, and stepping off it to reach something is
// exactly what sweep must not do.
hunt_steering_on :: proc(session: ^Session) -> bool {
  return session.script.sidestep_chart && !session.sweep_on
}

// THE question every collision check asks: should the proactive reach gate run at all right now?
//
// Three ways it can be off, and they are genuinely different things:
//   - the `reach_gate` SETTING   - turned off either for the session (`reachgate off`, persisted in
//                                  flyff.cfg) or by the behaviour, which states it because on this map
//                                  the gate is simply wrong: props a character walks straight over
//                                  still produce collider boxes, compute_reach cannot tell those from a
//                                  wall, and a floor full of them excludes the room and starves the
//                                  ladder. The behaviour's word wins while it runs - see settings.odin.
//                                  (This is the setting a `.bhv` still spells `ignore_collision`.)
//   - hunt_steering_on           - INFERRED from the behaviour: it side-steps, so it must be allowed to
//                                  pick mobs it cannot currently walk to
//
// Every collision check goes through here, so the two cannot disagree and a new consumer cannot
// accidentally honour only one of them. Inert with no behaviour running: the behaviour tier is all-zero
// whenever session.script is not a live run, so the resolve falls through to your own setting.
//
// What this does NOT touch: the stuck monitor (a distance plateau is measured, not predicted, so it
// still catches a real jam), the `target_reachable` block (asking the question explicitly deserves the
// honest answer), and the radar's reach fade, which is a view toggle of its own.
reach_gate_active :: proc(session: ^Session) -> bool {
  return setting_on_session(session, .Reach_Gate) && !hunt_steering_on(session)
}

// Blacklist <focus> and clear m_pObjFocus so the next tick advances to a different mob. Shared by the
// distance-plateau stuck monitor (auto_monitor) and the locked-target reach re-watch (auto_reach_watch).
// <reason> feeds the log line; <steer> arms the one-shot opposite-side avoid hint (the stuck case - a
// reach-loss skip keeps picking freely, since a blocked sightline is not a jam direction).
auto_skip_blocked :: proc(session: ^Session, focus: uintptr, ppos, tpos: [3]f32, reason: string, steer: bool, now: i64) {
  name, _ := read_mover_name(session, focus)
  mark_blocked(session, focus, now)
  if steer {
    // We jammed trying to reach this mob, so the obstacle is roughly in its direction. Hint the next
    // pick to steer to the opposite side of us (see rung_avoid).
    session.auto_avoid_dir = {tpos[0] - ppos[0], tpos[2] - ppos[2]}
    session.auto_avoid_on = true
  }
  // Clear m_pObjFocus so the next tick advances; reset tracking + throttle so it fires promptly.
  clear_focus(session)
  session.auto_last = 0
  fmt.printf("\n[auto] '%s' %s - skipping\n", name, reason)
  fmt.print("memscan> ")
}

// Disarm the one-shot opposite-side steer, BOTH halves of it.
//
// The flag and the direction are one fact and have to be cleared together. They were not, and it cost
// `auto` its whole pick order: script_pick_ctx forced avoid_on true, so the flag stopped being read,
// and auto_avoid_dir - which nothing has ever cleared - kept a stale direction alive for the rest of
// the session. rung_avoid sits ABOVE the in-range rung and is distance-unbounded, so one jam early in
// a run left the picker preferring an entire half of the field forever, walking past mobs at its feet.
//
// Clearing the vector as well is what makes that failure mode impossible rather than merely fixed: a
// zero avoid_dir yields dot 0 in cand_is_opposite, which is "not opposite", so the rung goes inert on
// its own if the enable is ever mis-wired again.
auto_avoid_clear :: proc(session: ^Session) {
  session.auto_avoid_on = false
  session.auto_avoid_dir = {}
}

// Write 0 into m_pObjFocus (deselect the current target) and clear the progress-monitor anchor. Shared by
// auto_skip_blocked (blacklist + drop) and hunt_on_stuck (unlock so a moveto side-step isn't overridden by
// the held-attack walk-in). Does NOT touch the advance/precompute bookkeeping - the caller owns that.
clear_focus :: proc(session: ^Session) {
  handle := session.proc_info.handle
  base := session.proc_info.base
  pt := engine.Value_Type.U64
  if session.ptr_size == 4 {
    pt = .U32
  }
  if wv, wok := engine.read_value(handle, base + session.layout.world_rva, pt); wok {
    world := uintptr(engine.value_as_u64(pt, wv))
    if world != 0 {
      engine.write_value(handle, world + uintptr(session.layout.focus_off), pt, engine.ptr_to_value(0, session.ptr_size))
    }
  }
  // Drop the combat-watch anchor too: the allocator can hand the same CObj* back for a later mob, and a
  // stale "damage landed" stamp would grant that fresh target an unearned grace window.
}

// Read a mover's current HP (hp_off). ok=false when hp_off isn't configured or the read fails.
read_mob_hp :: proc(session: ^Session, obj: uintptr) -> (hp: i64, ok: bool) {
  if session.layout.hp_off == 0 {
    return 0, false
  }
  if v, rok := engine.read_value(session.proc_info.handle, obj + uintptr(session.layout.hp_off), .U32); rok {
    return i64(u32(engine.value_as_u64(.U32, v))), true
  }
  return 0, false
}

// Leave the paused state and let auto resume advancing. Seeds the bow-range anchor from where the mob
// died so the first pick after resuming stays on that spot's pack.
pause_resume :: proc(session: ^Session, killed_obj: uintptr, now: i64) {
  pos, ok := engine.read_vec3(session.proc_info.handle, killed_obj + uintptr(session.layout.pos_off))
  if !ok {
    pos, _ = read_player_pos(session) // the corpse is already gone - our own feet is the best anchor left
  }
  record_kill_event(session, killed_obj, pos, now) // tally + leaderboard + kills_of + laser + statistics
  session.auto_last = 0 // advance promptly on the next tick
  fmt.printf("\n[auto] resumed (kill).  %s\n", auto_stats(session, now))
  fmt.print("memscan> ")
}

// Parse a raw target argument into a list of names. Semicolon-separated; each name may be wrapped
// in single/double quotes and may contain spaces. Empty input (or only whitespace) yields an
// empty list, meaning "any monster". Allocated in the temp allocator. Examples:
//   ""                                        -> []            (any monster)
//   "Aibatt"                                  -> ["Aibatt"]
//   "Mutant Yetti"                            -> ["Mutant Yetti"]
//   "'Club-tailed Reptillion'; 'Captain ...'" -> ["Club-tailed Reptillion", "Captain ..."]
parse_target_names :: proc(raw: string) -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	for part in strings.split(raw, ";", context.temp_allocator) {
		n := strings.trim_space(part)
		n = strings.trim(n, "'\"") // strip one layer of surrounding quotes
		n = strings.trim_space(n)
		if len(n) > 0 {
			append(&out, n)
		}
	}
	return out
}

// Human-readable description of a target-name list, for status/log lines.
//   []            -> "any monster"
//   ["A"]         -> "'A'"
//   ["A","B"]     -> "'A', 'B'"
auto_target_desc :: proc(names: []string) -> string {
  if len(names) == 0 {
    return "any monster"
  }
  sb := strings.builder_make(context.temp_allocator)
  for n, i in names {
    if i > 0 {
      fmt.sbprint(&sb, ", ")
    }
    fmt.sbprintf(&sb, "'%s'", n)
  }
  return strings.to_string(sb)
}

// Set-equality of two name lists (order-insensitive, case-insensitive). Two empty lists are
// equal (both "any monster"), so re-issuing the same request toggles auto off.
names_equal :: proc(a, b: []string) -> bool {
  if len(a) != len(b) {
    return false
  }
  for x in a {
    if !name_matches(x, b) {
      return false
    }
  }
  return true
}

// Free the cloned auto_names list (each string + the backing array). Idempotent.
auto_free_names :: proc(session: ^Session) {
  for n in session.auto_names {
    delete(n)
  }
  delete(session.auto_names)
  session.auto_names = nil
}

// Replace auto_names with persistent clones of <names> (default allocator, so they survive
// across REPL/watcher calls). Frees the previous list first.
auto_set_names :: proc(session: ^Session, names: []string) {
  auto_free_names(session)
  session.auto_names = make([dynamic]string)
  for n in names {
    append(&session.auto_names, strings.clone(n))
  }
}

// Remember the target spec of this auto run so the F10 hotkey can re-arm the same hunt after an
// 'auto off' (see module_tick / auto_rearm_command). Survives auto_stop; freed on session close.
auto_remember_spec :: proc(session: ^Session, names: []string) {
  for n in session.last_auto_names {
    delete(n)
  }
  clear(&session.last_auto_names)
  if session.last_auto_names == nil {
    session.last_auto_names = make([dynamic]string)
  }
  for n in names {
    append(&session.last_auto_names, strings.clone(n))
  }
  session.last_auto_set = true
}

// The command line F10 re-arms auto with: the remembered spec in the same quoted-comma form the
// panel's Start button builds, or any-monster when nothing was remembered. Temp-allocated.
auto_rearm_command :: proc(session: ^Session) -> string {
  if !session.last_auto_set || len(session.last_auto_names) == 0 {
    return "auto any"
  }
  sb := strings.builder_make(context.temp_allocator)
  fmt.sbprint(&sb, "auto ")
  for n, i in session.last_auto_names {
    if i > 0 {
      fmt.sbprint(&sb, ", ")
    }
    fmt.sbprintf(&sb, "'%s'", n)
  }
  return strings.to_string(sb)
}

// If auto is in any-monster mode (empty name list) but the species prop-table gate isn't configured
// yet, warn that pets / other players / NPCs will also be targeted, and point at the one-time fix.
auto_warn_mobgate :: proc(session: ^Session) {
  if len(session.auto_names) == 0 && !prop_gate_ready(session) {
    fmt.println("  note: any-monster mode will also target pets / players / NPCs until you run 'findprop' once (a few distinct monsters on screen; no target needed).")
  }
}

// Turn auto-farm off and clear all its run state - timers, kill quota, progress/anchor tracking, the
// stuck blacklist, and pause. Shared by 'auto off'/'auto stop', the same-request toggle, and detach.
auto_stop :: proc(session: ^Session) {
  session.auto_on = false
  // `auto` IS the chart, so stopping one stops the other. script_stop runs the in-flight step's Exit,
  // which is what halts a walk that was in progress instead of letting it stroll to its waypoint.
  if session.script.active && session.script.name == "auto" {
    script_stop(session)
  }
  auto_avoid_clear(session)
  session.auto_sel_set = false
  session.auto_start = 0
  session.auto_count = 0
  session.last_kill_set = false
  session.cluster_committed = false
  session.cluster_origin_pos = {}
  session.hunt_side_flip = false // side-step state is per-run
  // Sweep: reset the WALK bookkeeping but KEEP the path + cursor, so an F10 pause/resume continues the
  // lane exactly where it left off. Only completing it, 'sweep off', or a radar right-click drops it.
  // The kill baseline is re-zeroed because auto_count is (above), so the tally counts the resumed run.
  if session.sweep_walking {
    move_stop(session) // don't leave a hop running after the farm has been told to stop
  }
  session.sweep_walking = false
  session.sweep_best = 1e30
  session.sweep_progress_at = 0
  session.sweep_clear_since = 0
  session.sweep_kills_start = 0
  clear(&session.auto_blocked)
  tc_scan_invalidate(session) // orphan any in-flight background scan; its publish will discard
}

// auto                     -> off: start farming ANY nearby monster;  on: show status
// auto off | auto stop     -> turn auto-farm off
// auto any                 -> explicitly farm any monster (same as bare 'auto' when off)
// auto <name>              -> farm <name> (re-issuing the same request toggles off)
// auto 'A', 'B', ...       -> farm any of the listed names (comma-separated; quote names that
//                             contain spaces). A different request while on switches target.
// Good to bind to a single hotkey (re-issue toggles).
cli_auto :: proc(session: ^Session, args: []string) {
  // Stop.
  if len(args) == 1 && (args[0] == "off" || args[0] == "stop") {
    if session.auto_on {
      // Stats BEFORE the stop: auto_stop zeroes auto_count and auto_start, so reading them afterwards
      // reported "kill #0" and an elapsed measured from the epoch.
      summary := auto_stats(session, time.now()._nsec)
      auto_stop(session)
      fmt.printfln("auto-farm OFF.  %s", summary)
    } else {
      fmt.println("auto-farm already off.")
    }
    return
  }

  // Bare 'auto' while running -> status peek (don't disturb the run). When off it falls through
  // and starts any-monster mode.
  if len(args) == 0 && session.auto_on {
    // The ladder and the tunables used to be printed here, read off a dozen session flags. They are the
    // CHART now, so the honest answer is "open it" - and `script` already says which node is executing.
    state := session.script.paused ? "PAUSED" : "ON"
    fmt.printfln("auto-farm %s: %s.  %s", state, auto_target_desc(session.auto_names[:]), auto_stats(session, time.now()._nsec))
    melee_r, engage_r := pick_ranges(session)
    fmt.printfln("  ranges: melee<%.1f  in-range<%.1f   ('set melee_range' / 'set attack_range')", melee_r, engage_r)
    fmt.println("  the ladder, the walk-in and the give-up rules are nodes: 'script show auto', or the radar's chart editor.")
    return
  }

  // Resolve the requested targets. No args, or the alias any/anything/*, means "any monster".
  names := parse_target_names(strings.join(args, " ", context.temp_allocator))
  if len(names) == 1 &&
     (strings.equal_fold(names[0], "any") || strings.equal_fold(names[0], "anything") || names[0] == "*") {
    clear(&names)
  }

  // Already running -> the same request toggles off; a different one switches target.
  if session.auto_on {
    if names_equal(names[:], session.auto_names[:]) {
      summary := auto_stats(session, time.now()._nsec) // before the stop - see the note above
      auto_stop(session)
      fmt.printfln("auto-farm OFF.  %s", summary)
      return
    }
    auto_set_names(session, names[:])
    auto_remember_spec(session, names[:])
    tc_scan_invalidate(session) // any in-flight/pending batch was collected for the old names
    session.auto_last = 0
    fmt.printfln("auto-farm target -> %s.", auto_target_desc(session.auto_names[:]))
    auto_warn_mobgate(session)
    return
  }

  // Start.
  if !session.attached {
    fmt.eprintln("not attached.")
    return
  }
  // Preflight: warn (don't block) if required setup is missing, so a broken config doesn't silently farm
  // nothing. Non-fatal - auto still ARMs (you engage the first mob yourself). See `setup` / `status`.
  {
    miss := make([dynamic]string, context.temp_allocator)
    for g in setup_groups(session) {
      if g.required && !g.ok {append(&miss, g.label)}
    }
    if len(miss) > 0 {
      fmt.eprintfln("[!] setup incomplete: %s - run `setup <name>` for reliable farming (`status` for detail).", strings.join(miss[:], ", ", context.temp_allocator))
    }
  }
  auto_set_names(session, names[:])
  auto_remember_spec(session, names[:])
  session.auto_last = 0
  session.auto_count = 0
  session.auto_start = time.now()._nsec
  auto_avoid_clear(session)
  session.auto_sel_set = false
  session.last_kill_set = false
  session.cluster_committed = false // a new run starts uncommitted; the first pick decides
  session.cluster_origin_pos = {}
  clear(&session.auto_blocked)
  session.auto_on = true
  engine.ensure_hotkey_thread(&session.eng)
  if !auto_start_chart(session) {
    session.auto_on = false
    return
  }
  fmt.printfln(
    "auto-farm ON: %s.  F10 stops/starts, 'pause' pauses, 'script' shows the chart driving it.",
    auto_target_desc(session.auto_names[:]),
  )
  auto_warn_mobgate(session)
}

// Start the farm behaviour. `auto` is no longer a tick function reading thirty booleans, nor the
// nineteen-node chart that first replaced it - it is one rule, `always -> kill`, and the priority
// ladder lives inside that verb (see bh_auto in behaviours.odin).
//
// Goes through bhv_open rather than straight to the builder, so a saved `auto.bhv` shadows the built-in
// exactly like every other behaviour: duplicating it in the editor is how you get an editable farm loop,
// and deleting the file restores the original.
auto_start_chart :: proc(session: ^Session) -> bool {
  doc, ok := bhv_open("auto")
  if !ok {
    fmt.eprintln("auto: the 'auto' behaviour would not build - 'script show auto' says why.")
    return false
  }
  if problems := rules_check_avail(session, doc.rules[:]); len(problems) > 0 {
    fmt.eprintfln("auto: %d block(s) it needs aren't available:", len(problems))
    for p in problems {
      fmt.eprintfln("  %s", p)
    }
    fmt.eprintln("  run `setup <name>` (see `status`), then try again.")
    behaviour_doc_free(&doc)
    return false
  }
  rules := doc.rules
  doc.rules = nil // handed to the run; behaviour_doc_free must not take it too
  route := strings.clone(doc.route, context.temp_allocator)
  fence := strings.clone(doc.fence, context.temp_allocator)
  settings := doc.settings // POD, so it survives the free below by value
  behaviour_doc_free(&doc)
  rules_begin(session, "auto", rules, route, settings, fence)
  return true
}

// ===========================================================================
// Look-alive mode: opt-in human-like farming for low-spawn quest grinds.
// ===========================================================================

// Look-alive tuning. The post-kill hesitation before engaging the next target (delayed lock-on), the
// interval between travel-jumps, and whether any given jump window fires are each randomized per event so
// the cadence never reads as robotic. The delay ranges + jump chance are USER-TUNABLE and persisted in
// flyff.cfg (Flyff_Layout.la_*; defaults FLYFF_LA_* in flyff.odin) - edit them via the radar Options
// "look-alive" section or 'lookalive hold|jump|chance'. Only the fixed cutoffs below stay constants.
LA_JUMP_MIN_DIST :: f32(8.0) // only jump while still this far from the target (travelling, not in melee)
LA_STEP_MIN_DIST :: f32(12.0) // don't bother with a single intermediate detour for mobs nearer than this
LA_WP_ARRIVE :: f32(3.5) // horizontal distance at/under which an approach waypoint counts as reached

// Hunt mode side-step (hunt_on_stuck): how far to the side to step around an obstacle, and how many
// consecutive stalls before flipping to the other side (so a repeatedly-jammed hunt sweeps both ways).
HUNT_SIDESTEP_DIST :: f32(10.0)
HUNT_SIDESTEP_FLIP :: 3

lookalive_seeded: bool // one-time seed guard for the look-alive RNG (see lookalive_seed)

// Seed the context random generator once from the wall clock (on the watcher thread, which owns a valid
// default context) so look-alive runs don't repeat the same delay/jump pattern across restarts.
lookalive_seed :: proc() {
  if !lookalive_seeded {
    rand.reset_u64(u64(time.now()._nsec))
    lookalive_seeded = true
  }
}

// Seconds (a tunable la_* field) -> nanoseconds for the look-alive scheduler. Negatives clamp to 0.
la_secs_ns :: proc(secs: f32) -> i64 {
  if secs <= 0 {
    return 0
  }
  return i64(f64(secs) * 1e9)
}

// Uniform random duration in [lo, hi) nanoseconds for look-alive's jitter. Returns lo when the range is
// empty/inverted (also the natural result of a min==max range, e.g. a fixed delay).
lookalive_rand_ns :: proc(lo, hi: i64) -> i64 {
  lookalive_seed()
  if hi <= lo {
    return lo
  }
  return rand.int64_range(lo, hi)
}

// Uniform random f32 in [lo, hi] for the approach waypoint jitter (perpendicular offset, along-vector
// fraction). Returns lo when the range is empty/inverted.
lookalive_rand_f32 :: proc(lo, hi: f32) -> f32 {
  lookalive_seed()
  if hi <= lo {
    return lo
  }
  return lo + rand.float32() * (hi - lo)
}

// True if a scheduled travel-jump should actually fire this window. pct is the 0-100 la_jump_chance:
// <=0 never jumps, >=100 always jumps, in between rolls the seeded RNG. Skipping windows makes the jump

// Silent check that the jump primitive is fully configured (mirrors jump_ready without its eprintln
// output), so the look-alive hot loop can skip jumps quietly when char-control ('findmove') isn't set up.
jump_configured :: proc(session: ^Session) -> bool {
  if !session.attached || session.ptr_size != 4 {
    return false
  }
  return sendactmsg_rva_sane(session) && session.layout.actmover_off != 0 && session.layout.jump_msg != 0
}



// Silent check that moveto (the CMover dest-field walk) is fully configured - mirrors moveto_ready without
// its eprintln output, so the look-alive approach can skip walking quietly when 'findmove' isn't set up.
moveto_configured :: proc(session: ^Session) -> bool {
  if !session.attached || session.ptr_size != 4 {
    return false
  }
  L := session.layout
  return L.destpos_off != 0 && L.iddest_off != 0 && L.forward_off != 0
}

// Lock <obj> as the active target (m_pObjFocus) and set auto's kill-anchor + density cluster bookkeeping,
// exactly like tc_finish_select's post-pick tail. <live_pos> is the mob's live position (keeps the kill
// anchor honest); <stage>/<pack> feed the cluster commitment. Returns false when the focus write is refused
// (freed / model-less / HP<=0) so the caller can fall back. Shared by the pre-select fast-commit and the
// look-alive approach's arrival-lock.
auto_commit_pick :: proc(session: ^Session, obj: uintptr, live_pos: [3]f32, stage: TC_Stage, pack: int) -> bool {
  if focus_set_obj(session, obj, session.auto_names[:]) != .Picked {
    return false
  }
  session.auto_sel_pos = live_pos
  session.auto_sel_obj = obj
  session.auto_sel_set = true
  lb_note_commit(session, obj, pack) // carry name + pack to the kill site (leaderboard + the species tally)
  _, engage := pick_ranges(session)
  session.cluster_committed, session.cluster_origin_pos = cluster_advance(
    session.cluster_committed, session.cluster_origin_pos, stage, live_pos, pack, density_radius(engage),
  )
  return true
}

// Compute a walk-first waypoint from player <p> toward target <t>: a point ~halfway along the p->t vector
// (fraction jittered 0.4-0.6 so it never reads as exactly halfway), pushed sideways by a random amount
// within la_step_spread perpendicular to that vector. Ground-plane (x/z); Y is taken from p (the client
// ground-clamps the walk). Degenerate (p == t) returns p.
// <spread> negative = use the configured la_step_spread; a caller (the `approach` block) may name its
// own so the jitter is a property of the node rather than a global.
lookalive_step_point :: proc(session: ^Session, p, t: [3]f32, spread: f32 = -1) -> [3]f32 {
  dx := t[0] - p[0]
  dz := t[2] - p[2]
  length := math.sqrt(dx * dx + dz * dz)
  if length < 0.001 {
    return p
  }
  frac := lookalive_rand_f32(0.4, 0.6)
  ax := p[0] + dx * frac
  az := p[2] + dz * frac
  sp := spread >= 0 ? spread : f32(setting_num_session(session, .Step_Spread))
  // Perpendicular unit vector in the ground plane is (-dz, dx)/length; offset a random signed amount.
  off := lookalive_rand_f32(-sp, sp)
  return {ax + (-dz / length) * off, p[1], az + (dx / length) * off}
}

// A hunt side-step waypoint: HUNT_SIDESTEP_DIST to one side of the player (perpendicular to player->target),
// plus a little forward toward the target, so a jammed hunt walks AROUND the obstacle rather than purely
// sideways. <left> picks the side (flipped across repeated stalls). Ground plane (x/z); Y from the player.
hunt_sidestep_point :: proc(session: ^Session, p, t: [3]f32, left: bool) -> [3]f32 {
  dx := t[0] - p[0]
  dz := t[2] - p[2]
  length := math.sqrt(dx * dx + dz * dz)
  if length < 0.001 {
    return p
  }
  ux := dx / length // unit toward the target
  uz := dz / length
  side: f32 = left ? 1 : -1
  // Perpendicular (-uz, ux); step to the side and ~half that distance forward.
  fwd := HUNT_SIDESTEP_DIST * 0.5
  return {p[0] + (-uz) * HUNT_SIDESTEP_DIST * side + ux * fwd, p[1], p[2] + ux * HUNT_SIDESTEP_DIST * side + uz * fwd}
}


// Parse an on/off token. ok=false for anything else (so callers can distinguish a toggle from a value).
la_parse_onoff :: proc(s: string) -> (val: bool, ok: bool) {
  switch s {
  case "on":
    return true, true
  case "off":
    return false, true
  }
  return false, false
}

// ===========================================================================
// THE FARM TOGGLES
//
// Three on/off switches over how hard the picker tries, restored after the rule-list cutover deleted
// the whole configuration layer along with the graph. Deleting them was defensible for the things that
// really are properties of a BEHAVIOUR (which mobs, which key, whether to side-step) - those became
// arguments on `kill`. It was wrong for these, because they are properties of the MAP AND THE MOMENT:
// you turn the reach gate off because this dungeon's floor props do not really block, and you turn the
// stuck watch off because you are playing ranged today. Neither is a fact about the behaviour you are
// running, and pinning all three ON is what made `auto` stop feeling like `auto`.
//
// Same shape each: the Session bool is authoritative, the layout mirror is the flyff.cfg round-trip,
// and on_attach copies it back. The save is attach-gated because a pre-attach layout is all defaults
// and writing it would clobber a calibrated cfg.
// ===========================================================================

// Persist a toggle - but ONLY once attached. A pre-attach layout is all built-in defaults, so writing
// it out would overwrite a calibrated flyff.cfg with zeroed offsets and quietly un-configure the tool.
// Package-scope rather than file-private because `density` lives over in target.odin, beside the ladder
// it switches, and both need the identical rule.
farm_toggle_save :: proc(session: ^Session) {
  if session.attached {
    flyff_save_cfg(session.layout, flyff_cfg_path())
  }
}

// preselect | preselect on|off -> while fighting a mob, enumerate the NEXT batch of candidates in the
// background so the pick after the kill is instant instead of waiting on a full process scan. ON by
// default and effectively free - the scan runs on a worker thread with no lock held. Turning it off
// reverts to scan-after-kill, which is worth ~100-200ms per kill and is only useful for diagnosing.
cli_preselect :: proc(session: ^Session, args: []string) {
  switch {
  case len(args) == 0:
    session.preselect_on = !session.preselect_on
  case len(args) == 1 && args[0] == "on":
    session.preselect_on = true
  case len(args) == 1 && args[0] == "off":
    session.preselect_on = false
  case:
    fmt.eprintln("usage: preselect [on|off]")
    return
  }
  if !session.preselect_on {
    tc_scan_invalidate(session) // drop an unconsumed batch so a re-enable starts fresh
  }
  session.layout.preselect_on = session.preselect_on
  farm_toggle_save(session)
  fmt.printfln("pre-select %s.", session.preselect_on ? "ON" : "OFF")
}

// reachgate | reachgate on|off -> proactively skip candidates the collision oracle says you cannot walk
// to. ON by default. Off takes them anyway and lets the stuck watch notice the hard way, which is the
// right trade on maps whose props do not really block. A behaviour can also declare this per-chart with
// `ignore_collision`, and a side-stepping `kill` relaxes it on its own - see reach_gate_active, which
// is the one place all three ways of being off are resolved.
cli_reachgate :: proc(session: ^Session, args: []string) {
  switch {
  case len(args) == 0:
    session.reach_gate_on = !session.reach_gate_on
  case len(args) == 1 && args[0] == "on":
    session.reach_gate_on = true
  case len(args) == 1 && args[0] == "off":
    session.reach_gate_on = false
  case:
    fmt.eprintln("usage: reachgate [on|off]")
    return
  }
  session.layout.reach_gate_on = session.reach_gate_on
  farm_toggle_save(session)
  fmt.printfln("reach-gate %s.", session.reach_gate_on ? "ON" : "OFF")
  // The behaviour's own word outranks this one while it runs, so say so rather than letting the line
  // above look like it took effect.
  if session.script.active && session.script.settings.reach_gate != .Inherit {
    stated := session.script.settings.reach_gate == .On
    if stated != session.reach_gate_on {
      fmt.printfln(
        "  note: the running behaviour states reach_gate %s, so the gate stays %s until it ends.",
        stated ? "on" : "off",
        stated ? "ON" : "OFF",
      )
    }
  }
}

// stuck | stuck on|off -> the distance-plateau watch that gives up on a mob you have stopped closing on
// (STUCK_NS of no progress while still far). ON by default. Off holds the target no matter what, which
// is what ranged play wants - you legitimately stand still for a whole fight.
cli_stuck :: proc(session: ^Session, args: []string) {
  switch {
  case len(args) == 0:
    session.auto_stuck_on = !session.auto_stuck_on
  case len(args) == 1 && args[0] == "on":
    session.auto_stuck_on = true
  case len(args) == 1 && args[0] == "off":
    session.auto_stuck_on = false
  case:
    fmt.eprintln("usage: stuck [on|off]")
    return
  }
  session.layout.stuck_on = session.auto_stuck_on
  farm_toggle_save(session)
  fmt.printfln("stuck-detection %s.", session.auto_stuck_on ? "ON" : "OFF")
}

// meshreach | meshreach on|off -> toggle the mesh-accurate reach confirm. When on, a candidate our loose
// OBB marks blocked is re-tested with the client's own IntersectObjLine (OBB + triangle mesh) and kept if
// the client can reach it - recovers mobs the whole-silhouette OBB false-blocks. Injects a game-code
// thread per OBB-blocked candidate. Off by default (opt-in); inert until 'findobjline' pins intersectobjline_rva.
cli_meshreach :: proc(session: ^Session, args: []string) {
  switch {
  case len(args) == 0:
    session.mesh_reach_on = !session.mesh_reach_on
  case len(args) == 1 && args[0] == "on":
    session.mesh_reach_on = true
  case len(args) == 1 && args[0] == "off":
    session.mesh_reach_on = false
  case:
    fmt.eprintln("usage: meshreach [on|off]")
    return
  }
  inert := !intersectobjline_rva_sane(session)
  hint := (session.mesh_reach_on && inert) ? "  (inert: intersectobjline_rva unset or prologue mismatch)" : ""
  fmt.printfln("mesh-reach confirm %s.%s", session.mesh_reach_on ? "ON" : "OFF", hint)
  if session.mesh_reach_on && !inert {
    fmt.println("  WARNING: this injects a game-code thread per OBB-blocked pick (walks the live collision lists).")
    fmt.println("           it recovers loose-OBB false blocks but has correlated with more client crashes under")
    fmt.println("           sustained farming. The decorative filter (collscan) is the safe, no-injection win.")
  }
}

