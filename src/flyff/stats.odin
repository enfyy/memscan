package flyff

import "core:fmt"
import "core:strings"
import "core:time"

// ===========================================================================
// Farm statistics: what this session has actually killed and earned.
//
// The raygui panel used to draw "kill #412  1h04m22s  6.4/min" and "penya: 18,204,000" every frame,
// and the imgui rebuild dropped both. The counters never went anywhere (auto_count, penya_total),
// they just stopped reaching the screen - the only kill rate on display today is the leaderboard's,
// and only while an explicit `leaderboard start` span is recording.
//
// This is the always-on version, and it differs from that span in three ways that matter:
//
//   - IT COUNTS HAND KILLS, and kills you never targeted at all. It hooks record_kill_event, the one
//     point every kill path goes through (the `kill` verb, pause_resume, kill_watch_tick's manual
//     watch, and the death watch's untargeted AOE kills). lb_record_kill is gated on an active
//     recording, so it is the wrong choke point to copy - it is now called FROM record_kill_event.
//   - THE CLOCK STARTS AT THE FIRST KILL, not at attach and not at `auto on`. Twenty minutes of
//     `setup` before you start farming is not farming time, and averaging over it is a lie that only
//     gets worse the longer you leave the tool open. IT ALSO STOPS WHILE THE BEHAVIOUR IS PAUSED,
//     for exactly the same reason - see the clock section below.
//   - IT KEEPS A TIMELINE, so "is it still going" has an answer that is not one average with an hour
//     of history smeared into it.
//
// Penya is the KILL-PAIRED total, borrowed wholesale from penya_tick's existing `earned` gate: a
// Perin conversion, a sale or a trade moves your gold without being farm income, and this must agree
// with the leaderboard about that or one of them is wrong.
// ===========================================================================

STATS_BUCKET_NS :: i64(15_000_000_000) // one timeline bucket = 15s
STATS_BUCKET_COUNT :: 120 // 120 * 15s = 30 minutes of rolling history
STATS_PEAK_WINDOW :: int(60_000_000_000 / STATS_BUCKET_NS) // buckets spanned by the peak-rate window (4)

// How long hand kills keep the clock running with NO behaviour loaded. See stats_clock_running.
STATS_HAND_KILL_GRACE_NS :: i64(60_000_000_000)

// ===========================================================================
// Types
// ===========================================================================

// One slice of the timeline. Kills and penya together because they are drawn against the same
// x-axis and gathered by the same two hooks - splitting them would be two rings to keep in step.
Stats_Bucket :: struct {
  kills: int,
  penya: i64,
}

// The session's farm statistics. Reset on attach and by `stats reset`; `by_name` is owned (its keys
// are cloned) and freed in on_close.
Farm_Stats :: struct {
  started_at:   i64, // nsec of the FIRST kill since the last reset (0 = nothing killed yet, so no clock)
  last_kill_at: i64, // nsec of the most recent kill, for the page's "last kill 12s ago"
  kills:        int,
  penya:        i64, // kill-paired income since the reset

  // THE FARMING CLOCK, which is the denominator under every /min figure on screen. It is NOT
  // `now - started_at`: a behaviour paused for twenty minutes divided the same kills by twenty extra
  // minutes, so the rate slid down a ramp that described nothing that happened - the numbers only
  // decay while you watch them, which is the opposite of what a statistic is for.
  //
  // Time is BANKED into active_ns when a span closes; the span still open (span_start, 0 = the clock
  // is stopped) is added by the reader rather than accrued by the tick, so the live figure is exact
  // between ticks instead of being as fresh as the last one. stats_tick owns opening and closing.
  active_ns:    i64,
  span_start:   i64,

  // THE RING IS ADDRESSED BY ABSOLUTE BUCKET INDEX (now / STATS_BUCKET_NS), not by a head cursor,
  // and that is the whole reason it needs no tick to decay. After ten silent minutes nothing has
  // written to it: bucket_last is ten minutes stale, and the reader works out that those buckets are
  // empty from index arithmetic rather than from a zeroing pass nobody scheduled. A stale ring
  // replaying a kill from forty minutes ago as if it were recent is the bug this shape prevents, and
  // it has its own assertion in stats_selftest.
  buckets:      [STATS_BUCKET_COUNT]Stats_Bucket,
  bucket_last:  i64, // the absolute index the ring is valid up to; -1 = never written

  // Per-species tally, SESSION-scoped. Script_Run.kills_by_name is per-run and Leaderboard_Run.names
  // is per-span; neither survives the thing that owns it, and "what have I been killing all evening"
  // outlives both.
  by_name:      map[string]int,
}

// ===========================================================================
// The ring
// ===========================================================================

stats_bucket_of :: #force_inline proc(now: i64) -> i64 {
  return now / STATS_BUCKET_NS
}

// Ring slot for an absolute bucket index. `%%` (modulo, sign follows the divisor) rather than `%`
// (remainder) so a negative index could never index out of bounds.
stats_slot :: #force_inline proc(index: i64) -> int {
  return int(index %% STATS_BUCKET_COUNT)
}

// Advance the ring to the bucket containing `now`, clearing everything it passes over. Called by the
// writers only - a reader must never mutate, because the radar frame and the watcher tick both read
// this and only one of them has a reason to write.
stats_roll :: proc(stats: ^Farm_Stats, now: i64) {
  current := stats_bucket_of(now)
  if stats.bucket_last == current {
    return
  }
  switch {
  case stats.bucket_last < 0 || current - stats.bucket_last >= STATS_BUCKET_COUNT:
    // Nothing already in the ring can still be in range, so wipe it whole rather than walking a gap
    // that may be hours wide one bucket at a time.
    stats.buckets = {}
  case current < stats.bucket_last:
    // Time went BACKWARDS (a wall-clock correction, which time.now() is subject to and tick_now is
    // not). Start over rather than write into a slot the reader would then call stale.
    stats.buckets = {}
  case:
    for index := stats.bucket_last + 1; index <= current; index += 1 {
      stats.buckets[stats_slot(index)] = {}
    }
  }
  stats.bucket_last = current
}

// The timeline as the chart wants it: oldest first, last entry = the bucket containing `now`. PURE -
// a bucket outside the live window reads as zero rather than being cleared in place, which is what
// lets the radar's unlocked draw phase call this without owning the data.
stats_series :: proc(stats: Farm_Stats, now: i64) -> (out: [STATS_BUCKET_COUNT]Stats_Bucket) {
  current := stats_bucket_of(now)
  for i in 0 ..< STATS_BUCKET_COUNT {
    index := current - i64(STATS_BUCKET_COUNT - 1 - i)
    live := stats.bucket_last >= 0 && index <= stats.bucket_last && index > stats.bucket_last - STATS_BUCKET_COUNT
    if live {
      out[i] = stats.buckets[stats_slot(index)]
    }
  }
  return
}

// ===========================================================================
// The clock
// ===========================================================================

// Is farming time accruing right now?
//
// A behaviour that is loaded and not paused is the whole answer while one is running - `script pause`,
// the transport's pause button and an `on inv_full -> pause` rule all land on the same flag, so all
// three stop the clock.
//
// WITH NOTHING LOADED it falls back to the kills themselves, because hand kills count here (that is
// this file's first design claim) and there is no run state to read for them. So the clock keeps
// going for as long as kills keep landing, and a minute after the last one it stops. That is also
// what covers F10, which is `auto off` - a STOP, not a pause - and leaves nothing loaded to read.
//
// The rule is written against the machine's STATE rather than against the Session that holds it, so
// the self-test can drive a pause and a resume with no live run behind it - the same split, and for
// the same reason, as stats_note_bucket_kill.
stats_clock_should_run :: proc(stats: Farm_Stats, run_active: bool, run_paused: bool, now: i64) -> bool {
  if stats.started_at == 0 {
    return false // nothing has died yet, so there is no clock to run
  }
  if run_active {
    return !run_paused
  }
  return now - stats.last_kill_at <= STATS_HAND_KILL_GRACE_NS
}

stats_clock_running :: proc(session: ^Session, now: i64) -> bool {
  return stats_clock_should_run(session.stats, session.script.active, session.script.paused, now)
}

// Start a span, if one is not already open. Idempotent - the tick calls it every 20ms.
stats_clock_open :: proc(stats: ^Farm_Stats, now: i64) {
  if stats.span_start == 0 {
    stats.span_start = now
  }
}

// Bank the open span and stop the clock. Idempotent, and never banks a negative span (time.now() is
// wall-clock and can step backwards under an NTP correction; see stats_roll).
stats_clock_close :: proc(stats: ^Farm_Stats, now: i64) {
  if stats.span_start == 0 {
    return
  }
  if now > stats.span_start {
    stats.active_ns += now - stats.span_start
  }
  stats.span_start = 0
}

// Follow the machine: open the span while it farms, close it while it does not.
stats_clock_step :: proc(stats: ^Farm_Stats, run_active: bool, run_paused: bool, now: i64) {
  if stats.started_at == 0 {
    return // the clock has not started; the first kill opens it (stats_note_kill)
  }
  if stats_clock_should_run(stats^, run_active, run_paused, now) {
    stats_clock_open(stats, now)
  } else {
    stats_clock_close(stats, now)
  }
}

// Called from module_tick, so the clock follows the machine at ~20ms whether or not the radar window
// is open - the GUI must never be the thing that keeps a statistic honest, since it is the one part
// that is usually shut.
stats_tick :: proc(session: ^Session, now: i64) {
  stats_clock_step(&session.stats, session.script.active, session.script.paused, now)
}

// ===========================================================================
// Rates
// ===========================================================================

// Farming time on the clock: the banked spans plus the one still open. Zero until something has died
// - a rate measured over a window in which nothing could yet have happened is noise, not a slow
// start - and it does not advance while the behaviour is paused.
stats_elapsed :: proc(stats: Farm_Stats, now: i64) -> i64 {
  elapsed := stats.active_ns
  if stats.span_start != 0 && now > stats.span_start {
    elapsed += now - stats.span_start
  }
  return elapsed < 0 ? 0 : elapsed
}

stats_kills_per_minute :: proc(stats: Farm_Stats, now: i64) -> f64 {
  elapsed := stats_elapsed(stats, now)
  if elapsed <= 0 {
    return 0
  }
  return f64(stats.kills) * 60_000_000_000.0 / f64(elapsed)
}

stats_penya_per_minute :: proc(stats: Farm_Stats, now: i64) -> f64 {
  elapsed := stats_elapsed(stats, now)
  if elapsed <= 0 {
    return 0
  }
  return f64(stats.penya) * 60_000_000_000.0 / f64(elapsed)
}

// The best minute this session had, as kills/min. A ROLLING 60s window over the series rather than
// the busiest single bucket: four quarter-minutes of one kill each is a better minute than one
// quarter-minute of three, and the bucket maximum says the opposite.
stats_peak_kills_per_minute :: proc(series: [STATS_BUCKET_COUNT]Stats_Bucket) -> f64 {
  best := 0
  for start in 0 ..= STATS_BUCKET_COUNT - STATS_PEAK_WINDOW {
    total := 0
    for i in 0 ..< STATS_PEAK_WINDOW {
      total += series[start + i].kills
    }
    if total > best {
      best = total
    }
  }
  return f64(best) // the window IS a minute wide, so its kill count is already a per-minute figure
}

// The tallest bucket in the series, for the chart's y-axis. Returned as the raw bucket totals; the
// chart converts to per-minute itself so the axis label and the bar heights cannot disagree.
stats_series_max :: proc(series: [STATS_BUCKET_COUNT]Stats_Bucket) -> (kills: int, penya: i64) {
  for bucket in series {
    if bucket.kills > kills {
      kills = bucket.kills
    }
    if bucket.penya > penya {
      penya = bucket.penya
    }
  }
  return
}

// ===========================================================================
// Recording
// ===========================================================================

// Zero everything, including the clock. Called on attach (the numbers belong to the process that
// produced them) and by `stats reset`.
stats_reset :: proc(stats: ^Farm_Stats) {
  stats_free_names(stats)
  stats^ = Farm_Stats {
    bucket_last = -1, // "never written", which is not the same as bucket 0
    by_name     = make(map[string]int),
  }
}

// Free the owned species keys and the map itself. Session teardown calls this; stats_reset calls it
// before replacing the struct.
stats_free_names :: proc(stats: ^Farm_Stats) {
  for name in stats.by_name {
    delete(name)
  }
  delete(stats.by_name)
  stats.by_name = nil
}

// Roll the ring and add one kill to the current bucket. Split out from stats_note_kill so the
// self-test can exercise the ring without a Session - the species tally is the only part that needs one.
stats_note_bucket_kill :: proc(stats: ^Farm_Stats, now: i64) {
  stats_roll(stats, now)
  stats.buckets[stats_slot(stats.bucket_last)].kills += 1
}

// One confirmed kill. Called from record_kill_event, which is the single point the `kill` verb,
// pause_resume and the manual-kill watch all reach - hooking anywhere else silently loses hand kills.
stats_note_kill :: proc(session: ^Session, killed_obj: uintptr, now: i64, name_override := "") {
  stats := &session.stats
  if stats.started_at == 0 {
    stats.started_at = now // the clock starts here and never moves again until a reset
  }
  stats.last_kill_at = now
  // Here rather than on the next tick, so the FIRST kill's span begins at the kill and not up to 20ms
  // after it, and so a hand kill with nothing loaded starts counting from the kill itself. A kill that
  // lands while the machine is paused opens a span the very next tick closes again, which costs one
  // tick of clock and keeps this to one rule.
  stats_clock_open(stats, now)
  stats.kills += 1
  stats_note_bucket_kill(stats, now)
  stats_note_species(session, killed_obj, name_override)
}

// Attribute the kill to a monster name via kill_species_name (shared with the other two tallies),
// falling back to "?" so a species that cannot be named still shows up as a row rather than vanishing.
@(private = "file")
stats_note_species :: proc(session: ^Session, killed_obj: uintptr, name_override: string) {
  stats := &session.stats
  name := kill_species_name(session, killed_obj, name_override)
  if name == "" {
    name = "?"
  }
  if stats.by_name == nil {
    stats.by_name = make(map[string]int)
  }
  if _, ok := stats.by_name[name]; ok {
    stats.by_name[name] += 1
  } else {
    stats.by_name[strings.clone(name)] = 1 // own the key (name may be temp or a stack buffer)
  }
}

// One kill-paired penya gain. Called from penya_tick's `earned` branch, so it inherits that gate
// (within LB_PENYA_KILL_WINDOW_NS of a kill, and under lb_penya_cap) rather than re-deriving it.
stats_note_penya :: proc(stats: ^Farm_Stats, gain: i64, now: i64) {
  if gain <= 0 {
    return
  }
  stats.penya += gain
  stats_roll(stats, now)
  stats.buckets[stats_slot(stats.bucket_last)].penya += gain
}

// ===========================================================================
// Formatting
// ===========================================================================

// A penya figure short enough to sit on one line of the bottom-left widget: 283k, 1.2M, 18.2M.
// Under 10,000 it stays exact - at that size the digits are the interesting part.
stats_short_penya :: proc(value: f64) -> string {
  magnitude := value < 0 ? -value : value
  sign := value < 0 ? "-" : ""
  switch {
  case magnitude >= 1_000_000_000:
    return fmt.tprintf("%s%.1fB", sign, magnitude / 1_000_000_000)
  case magnitude >= 1_000_000:
    return fmt.tprintf("%s%.1fM", sign, magnitude / 1_000_000)
  case magnitude >= 10_000:
    return fmt.tprintf("%s%.0fk", sign, magnitude / 1_000)
  case:
    return fmt.tprintf("%s%.0f", sign, magnitude)
  }
}

// ===========================================================================
// CLI
// ===========================================================================

cli_stats :: proc(session: ^Session, args: []string) {
  switch {
  case len(args) == 0:
    stats_print(session)
    return
  case len(args) == 1 && args[0] == "reset":
    stats_reset(&session.stats)
    fmt.println("farm statistics reset - the clock restarts at the next kill.")
    return
  case len(args) == 1 && args[0] == "on":
    session.layout.stats_on = true
  case len(args) == 1 && args[0] == "off":
    session.layout.stats_on = false
  case:
    fmt.eprintln("usage: stats [on|off|reset]   (bare 'stats' prints the session line)")
    return
  }
  if session.attached {
    flyff_save_cfg(session.layout, flyff_cfg_path())
  }
  fmt.printfln("farm statistics widget %s.", session.layout.stats_on ? "ON" : "OFF")
}

@(private = "file")
stats_print :: proc(session: ^Session) {
  stats := session.stats
  now := time.now()._nsec
  if stats.started_at == 0 {
    fmt.println("farm statistics: nothing killed yet (the clock starts at the first kill).")
    fmt.printfln("  widget: %s.  'stats on|off' to change it, 'stats reset' to re-zero.", session.layout.stats_on ? "on" : "off")
    return
  }
  series := stats_series(stats, now)
  fmt.printfln(
    "kills: %d   %s   %.1f/min   (peak %.0f/min)",
    stats.kills,
    fmt_elapsed(stats_elapsed(stats, now)),
    stats_kills_per_minute(stats, now),
    stats_peak_kills_per_minute(series),
  )
  fmt.printfln(
    "penya: %s   %s/min   (kill-paired only)",
    commafy(stats.penya),
    stats_short_penya(stats_penya_per_minute(stats, now)),
  )
  fmt.printfln("last kill: %s ago", fmt_elapsed(now - stats.last_kill_at))
  if !stats_clock_running(session, now) {
    fmt.printfln(
      "clock: STOPPED (%s) - the rates above are frozen; only farming time is in the denominator.",
      session.script.active ? "the behaviour is paused" : "nothing running",
    )
  }
  if len(stats.by_name) > 0 {
    fmt.println("by species:")
    for name, count in stats.by_name {
      fmt.printfln("  %-28s %d", name, count)
    }
  }
}

// ===========================================================================
// Self-test (script selftest)
// ===========================================================================

stats_selftest :: proc() {
  fmt.println("  --- farm statistics ---")
  fails := 0

  // One second INTO a bucket: off the boundary, so nothing below can pass by accident just because
  // the arithmetic lined up on zero, but at a known offset, so "+3s is the same bucket, +20s is the
  // next one" is a fact about the code rather than about where an arbitrary epoch happened to fall.
  // (An arbitrary epoch put base 10s into its bucket, which made +20s land two buckets on.)
  base := (i64(1_700_000_000_000_000_000) / STATS_BUCKET_NS) * STATS_BUCKET_NS + 1_000_000_000

  // 1. A fresh struct has no clock, no rates and an empty series.
  {
    stats := Farm_Stats{bucket_last = -1}
    if stats_elapsed(stats, base) != 0 || stats_kills_per_minute(stats, base) != 0 || stats_penya_per_minute(stats, base) != 0 {
      fmt.eprintln("  FAIL: a fresh Farm_Stats reported a non-zero clock or rate")
      fails += 1
    }
    series := stats_series(stats, base)
    for bucket, i in series {
      if bucket.kills != 0 || bucket.penya != 0 {
        fmt.eprintfln("  FAIL: a fresh series had content at bucket %d", i)
        fails += 1
        break
      }
    }
    if stats_peak_kills_per_minute(series) != 0 {
      fmt.eprintln("  FAIL: a fresh series had a non-zero peak")
      fails += 1
    }
  }

  // 2. The clock latches on the FIRST kill; two kills 3s apart share a bucket, one 20s later opens
  //    the next. 3. And the same ring read a long time later must be EMPTY - a ring addressed by a
  //    head cursor would replay these three kills as if they were seconds old, which is the whole
  //    reason the buckets carry an absolute index.
  {
    stats := Farm_Stats{bucket_last = -1}
    for at in ([3]i64{base, base + 3_000_000_000, base + 20_000_000_000}) {
      if stats.started_at == 0 {
        stats.started_at = at
      }
      stats.last_kill_at = at
      stats.kills += 1
      stats_note_bucket_kill(&stats, at)
    }
    if stats.started_at != base {
      fmt.eprintfln("  FAIL: the clock moved off the first kill (got %d, wanted %d)", stats.started_at, base)
      fails += 1
    }
    if stats.kills != 3 {
      fmt.eprintfln("  FAIL: 3 kills counted as %d", stats.kills)
      fails += 1
    }
    series := stats_series(stats, base + 20_000_000_000)
    if newest := series[STATS_BUCKET_COUNT - 1].kills; newest != 1 {
      fmt.eprintfln("  FAIL: the newest bucket held %d kills, wanted 1", newest)
      fails += 1
    }
    if before := series[STATS_BUCKET_COUNT - 2].kills; before != 2 {
      fmt.eprintfln("  FAIL: the bucket before it held %d kills, wanted 2 (two kills 3s apart share one)", before)
      fails += 1
    }
    stale := stats_series(stats, base + 40 * 60_000_000_000)
    for bucket, i in stale {
      if bucket.kills != 0 || bucket.penya != 0 {
        fmt.eprintfln("  FAIL: a kill from 40 minutes ago still appeared in the series at bucket %d", i)
        fails += 1
        break
      }
    }
  }

  // 4. The series is chronological and ends on the bucket containing `now`.
  {
    stats := Farm_Stats{bucket_last = -1}
    stats_note_bucket_kill(&stats, base) // oldest
    now := base + STATS_BUCKET_NS * 3
    stats_note_bucket_kill(&stats, now) // newest
    series := stats_series(stats, now)
    if series[STATS_BUCKET_COUNT - 1].kills != 1 {
      fmt.eprintln("  FAIL: the last series entry was not the bucket containing now")
      fails += 1
    }
    if series[STATS_BUCKET_COUNT - 4].kills != 1 {
      fmt.eprintln("  FAIL: the older kill was not 3 buckets back (the series is not chronological)")
      fails += 1
    }
  }

  // 5. Rates over a known window. The denominator is the CLOCK (a span open since base), not
  //    now - started_at, so this is also the check that the two agree while nothing has paused.
  {
    stats := Farm_Stats {
      started_at  = base,
      span_start  = base,
      kills       = 10,
      penya       = 1_000_000,
      bucket_last = -1,
    }
    now := base + 120_000_000_000 // exactly two minutes
    if kills_per_minute := stats_kills_per_minute(stats, now); kills_per_minute < 4.999 || kills_per_minute > 5.001 {
      fmt.eprintfln("  FAIL: 10 kills over 120s = %.3f/min, wanted 5.0", kills_per_minute)
      fails += 1
    }
    if penya_per_minute := stats_penya_per_minute(stats, now); penya_per_minute < 499_999 || penya_per_minute > 500_001 {
      fmt.eprintfln("  FAIL: 1,000,000 penya over 120s = %.0f/min, wanted 500,000", penya_per_minute)
      fails += 1
    }
    // Banked time counts the same as an open span, and a closed clock does not move with `now`.
    banked := Farm_Stats{started_at = base, active_ns = 120_000_000_000, kills = 10, bucket_last = -1}
    if kills_per_minute := stats_kills_per_minute(banked, now + 60 * 60_000_000_000); kills_per_minute < 4.999 || kills_per_minute > 5.001 {
      fmt.eprintfln("  FAIL: a STOPPED clock still drifted - 10 kills read as %.3f/min an hour later", kills_per_minute)
      fails += 1
    }
  }

  // 5b. THE PAUSE. A behaviour paused for an hour must not put an hour in the denominator: this is the
  //     bug this clock exists for, and "the rate falls while you watch it" is exactly how it showed up.
  {
    stats := Farm_Stats{bucket_last = -1}
    stats.started_at = base // the first kill, which is what opens the clock
    stats.last_kill_at = base
    stats.kills = 10
    stats_clock_open(&stats, base)

    minute :: i64(60_000_000_000)
    stats_clock_step(&stats, true, false, base + minute) // one minute of running
    if elapsed := stats_elapsed(stats, base + minute); elapsed != minute {
      fmt.eprintfln("  FAIL: one minute of running banked %dns, wanted %dns", elapsed, minute)
      fails += 1
    }
    stats_clock_step(&stats, true, true, base + minute) // pause
    for at := base + 2 * minute; at <= base + 60 * minute; at += minute {
      stats_clock_step(&stats, true, true, at) // ... and stay paused for an hour
    }
    if elapsed := stats_elapsed(stats, base + 60 * minute); elapsed != minute {
      fmt.eprintfln("  FAIL: an hour of PAUSE moved the clock to %dns, wanted it frozen at %dns", elapsed, minute)
      fails += 1
    }
    if rate := stats_kills_per_minute(stats, base + 60 * minute); rate < 9.999 || rate > 10.001 {
      fmt.eprintfln("  FAIL: 10 kills in one farmed minute read as %.3f/min after an hour paused, wanted 10.0", rate)
      fails += 1
    }
    stats_clock_step(&stats, true, false, base + 60 * minute) // resume; the clock picks up where it stopped
    if elapsed := stats_elapsed(stats, base + 61 * minute); elapsed != 2 * minute {
      fmt.eprintfln("  FAIL: a minute after the resume the clock read %dns, wanted %dns", elapsed, 2 * minute)
      fails += 1
    }

    // With NOTHING loaded the kills themselves carry the clock, and it stops a grace period after the
    // last one - otherwise a stopped bot left running overnight is farming all night.
    if !stats_clock_should_run(stats, false, false, stats.last_kill_at + STATS_HAND_KILL_GRACE_NS / 2) {
      fmt.eprintln("  FAIL: a hand kill inside the grace window did not keep the clock running")
      fails += 1
    }
    if stats_clock_should_run(stats, false, false, stats.last_kill_at + 2 * STATS_HAND_KILL_GRACE_NS) {
      fmt.eprintln("  FAIL: the clock kept running with nothing loaded long after the last kill")
      fails += 1
    }
    // ... and before the first kill there is no clock at all, whatever the machine is doing.
    fresh := Farm_Stats{bucket_last = -1}
    if stats_clock_should_run(fresh, true, false, base) {
      fmt.eprintln("  FAIL: the clock ran before anything had died")
      fails += 1
    }
  }

  // 6. The peak is a rolling MINUTE, not the busiest bucket.
  {
    spread: [STATS_BUCKET_COUNT]Stats_Bucket
    for i in 0 ..< STATS_PEAK_WINDOW { // four adjacent quarter-minutes of 1 kill = 4/min
      spread[10 + i].kills = 1
    }
    spread[60].kills = 3 // one quarter-minute of 3, alone = 3/min
    if peak := stats_peak_kills_per_minute(spread); peak != 4 {
      fmt.eprintfln("  FAIL: peak was %.0f/min, wanted 4 (a spread minute beats one busy bucket)", peak)
      fails += 1
    }
  }

  // 7. Reset clears the clock too. A reset that kept started_at would report an hour of farming the
  //    instant it killed something again.
  {
    stats := Farm_Stats {
      started_at   = base,
      last_kill_at = base,
      kills        = 42,
      penya        = 999,
      active_ns    = 999,
      span_start   = base,
      bucket_last  = stats_bucket_of(base),
    }
    stats.buckets[stats_slot(stats.bucket_last)].kills = 42
    stats_reset(&stats)
    defer stats_free_names(&stats)
    if stats.kills != 0 || stats.penya != 0 || stats.started_at != 0 {
      fmt.eprintfln("  FAIL: stats_reset left counters behind (kills %d, penya %d, started_at %d)", stats.kills, stats.penya, stats.started_at)
      fails += 1
    }
    if stats.active_ns != 0 || stats.span_start != 0 || stats_elapsed(stats, base + 60_000_000_000) != 0 {
      fmt.eprintfln("  FAIL: stats_reset left the clock running (banked %d, span %d)", stats.active_ns, stats.span_start)
      fails += 1
    }
    if stats.bucket_last != -1 {
      fmt.eprintfln("  FAIL: stats_reset left bucket_last at %d, wanted -1", stats.bucket_last)
      fails += 1
    }
    for bucket, i in stats_series(stats, base) {
      if bucket.kills != 0 {
        fmt.eprintfln("  FAIL: stats_reset left the ring populated at bucket %d", i)
        fails += 1
        break
      }
    }
  }

  if fails == 0 {
    fmt.printfln(
      "  PASS: clock latches on the first kill and stops while paused, %d x %ds ring decays by absolute index, rates, peak minute, reset",
      STATS_BUCKET_COUNT,
      STATS_BUCKET_NS / 1_000_000_000,
    )
  } else {
    fmt.eprintfln("  %d farm-statistics check(s) failed", fails)
  }
}
