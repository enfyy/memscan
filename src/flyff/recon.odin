package flyff

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:strconv"
import win "core:sys/windows"
import "../engine"

// findaii -> DIAGNOSTIC (RE only; not the gate - that's `findprop`). With a mover selected it scans
// the OBJECT for per-object AI-region fields that differ between the selection and the nearby crowd,
// and `findaii <off> <off> ...` dumps the selected object's raw u32 at those offsets. Used to prove
// that the client doesn't carry a usable AI type ON the object (only your stat pet gets AII_PET/EGG
// there) - the real classification is per-species via GetProp()->dwAI, which `findprop` reads. Read-only.
cli_findaii :: proc(session: ^Session, args: []string) {
  if !session.attached {
    fmt.eprintln("not attached.")
    return
  }
  handle := session.proc_info.handle
  base := session.proc_info.base
  mod_end := base + uintptr(session.proc_info.module_size)
  ps := session.ptr_size
  pt := ps == 4 ? engine.Value_Type.U32 : engine.Value_Type.U64
  L := session.layout
  LEN :: 0x4000

  wv, wok := engine.read_value(handle, base + L.world_rva, pt)
  pv, pok := engine.read_value(handle, base + L.player_rva, pt)
  if !wok || !pok {
    fmt.eprintln("could not read world/player anchors - run 'setup <name>' first.")
    return
  }
  world := uintptr(engine.value_as_u64(pt, wv))
  player := uintptr(engine.value_as_u64(pt, pv))

  fp, fok := engine.read_value(handle, world + uintptr(L.focus_off), pt)
  if !fok {
    fmt.eprintln("could not read the selection (focus_off) - run 'setup <name>' / 'findfocus' first.")
    return
  }
  focus := uintptr(engine.value_as_u64(pt, fp))
  if focus == 0 || focus == player {
    fmt.eprintln("target your PET (or any known NON-monster) first, then run findaii.")
    return
  }
  fvt, fvtok := engine.read_value(handle, focus, pt)
  if !fvtok || !in_module_range(uintptr(engine.value_as_u64(pt, fvt)), base, mod_end) ||
     engine.read_obj_type(handle, focus, L.pos_off) != L.mover_type {
    fmt.eprintln("the selected object isn't a live mover - target your pet and retry.")
    return
  }
  fnm, _ := engine.read_obj_name(handle, ps, focus, L.name_off)
  ref := make([]byte, LEN, context.temp_allocator)
  engine.read_into(handle, focus, ref)

  // Offset-dump mode: `findaii 0x190 0x3F0C ...` prints the SELECTED object's raw u32 at each given
  // offset. Run it on a pet, then a known monster, then an NPC to compare the same offsets by hand.
  if len(args) > 0 {
    fmt.printfln("findaii dump for selected '%s':", fnm)
    for a in args {
      off, ok := engine.parse_addr(a)
      if !ok {
        fmt.printfln("  %s: bad offset", a)
        continue
      }
      if int(off) + 4 > LEN {
        fmt.printfln("  +0x%X: beyond the %d-byte scan window", off, LEN)
        continue
      }
      v := rd_u32le(ref, int(off))
      fmt.printfln("  +0x%X = %d (0x%X)", off, v, v)
    }
    return
  }

  // Sample nearby movers (the "crowd" - mostly monsters, plus players/NPCs). Exclude self + the ref.
  wval := engine.ptr_to_value(world, ps)
  all := engine.collect_regions(handle, true)
  defer delete(all)
  set := engine.scan_exact_regions(handle, pt, wval, all[:], nil, context.temp_allocator)
  bufs := make([dynamic][]byte, context.temp_allocator)
  for m in set.matches {
    obj := uintptr(i64(m.addr) - L.field_off)
    if obj == player || obj == focus {
      continue
    }
    vt, vok := engine.read_value(handle, obj, pt)
    if !vok || !in_module_range(uintptr(engine.value_as_u64(pt, vt)), base, mod_end) {
      continue
    }
    if engine.read_obj_type(handle, obj, L.pos_off) != L.mover_type {
      continue
    }
    b := make([]byte, LEN, context.temp_allocator)
    engine.read_into(handle, obj, b)
    append(&bufs, b)
    if len(bufs) >= 120 {
      break
    }
  }
  nmov := len(bufs)
  fmt.printfln("findaii: using selected '%s' as the non-monster reference; scanned vs %d nearby movers.", fnm, nmov)
  if nmov < 5 {
    fmt.println("need a few monsters on screen too. Stand where monsters are visible (pet targeted) and retry.")
    return
  }

  // Fallback discriminator report: the pet's species id (m_dwIndex @ pos+0x14) is unique to the pet,
  // so if ~no monster shares it, excluding that species also works.
  sp_off := int(L.pos_off) + 0x14
  ref_sp := rd_u32le(ref, sp_off)
  same_sp := 0
  for b in bufs {
    if rd_u32le(b, sp_off) == ref_sp {
      same_sp += 1
    }
  }
  fmt.printfln("  ref species (m_dwIndex @ +0x%X) = %d; %d/%d crowd movers share it.", sp_off, ref_sp, same_sp, nmov)

  // Find the AI-type field WITHOUT assuming enum numbers (this modded build may have remapped both the
  // offset AND the values). Scan the whole object for the offset where the crowd strongly agrees on one
  // small value (the monster consensus) but the selected pet holds a DIFFERENT small value - AND where
  // almost no monster shares the pet's value (that last part separates the real type field from mere
  // proximity/size flags, which many close monsters share with the pet).
  Cand :: struct {
    off:    int,
    petv:   u32,
    mv:     int, // crowd modal small value (the monster consensus)
    mc:     int, // crowd count sharing mv
    shares: int, // crowd count sharing the pet's value (i.e. other pets)
    big:    int,
  }
  cands := make([dynamic]Cand, context.temp_allocator)
  for off := 0; off + 4 <= LEN; off += 4 {
    petv := rd_u32le(ref, off)
    if petv >= 256 {
      continue // the AI-type value is a small enum, not a pointer/id/float
    }
    cnt: [256]int
    big := 0
    for b in bufs {
      v := rd_u32le(b, off)
      if v < 256 {
        cnt[v] += 1
      } else {
        big += 1
      }
    }
    if big * 5 > nmov {
      continue // mostly pointer/float/id field
    }
    mv, mc := 0, 0
    for c, v in cnt {
      if c > mc {
        mc = c
        mv = v
      }
    }
    if mc * 2 < nmov {
      continue // no strong single-value consensus among the crowd
    }
    if u32(mv) == petv {
      continue // pet agrees with the crowd here - not a discriminator
    }
    append(&cands, Cand{off, petv, mv, mc, cnt[petv], big})
  }
  if len(cands) == 0 {
    fmt.println("no field separates the pet from the monster crowd in the first 0x4000 bytes.")
    fmt.println("Tell me and I'll widen the window or switch to a pet-vs-known-monster capture diff.")
    return
  }
  slice.sort_by(cands[:], proc(a, b: Cand) -> bool {
    if a.shares != b.shares {
      return a.shares < b.shares // fewest monsters sharing the pet's value first = most likely the type field
    }
    return a.mc > b.mc
  })
  fmt.println("fields where the crowd agrees on one value but the pet differs (best candidates first;")
  fmt.println("the AI-type field has crowd-sharing-pet-val ~0 - no monster is a pet):")
  shown := 0
  for c in cands {
    if shown >= 40 {
      fmt.printfln("  ... (%d more)", len(cands) - shown)
      break
    }
    extra := c.big > 0 ? fmt.tprintf("  big=%d", c.big) : ""
    fmt.printfln(
      "  +0x%X  pet=%d  crowd-consensus=%d (x%d/%d)  crowd-sharing-pet-val=%d%s",
      c.off, c.petv, c.mv, c.mc, nmov, c.shares, extra,
    )
    shown += 1
  }
  fmt.println("--> paste this; the top rows (pet differs, ~0 monsters share the pet's value) are m_dwAIInterface.")
}

// Read a mover's species id (m_dwIndex @ pos_off+0x14).
read_species :: proc(session: ^Session, obj: uintptr) -> (u32, bool) {
  v, ok := engine.read_value(session.proc_info.handle, obj + uintptr(session.layout.pos_off + SPECIES_REL), .U32)
  if !ok {
    return 0, false
  }
  return u32(engine.value_as_u64(.U32, v)), true
}

// All addresses in writable memory whose 4-byte value == <val>. Used by findprop to anchor the
// MoverProp array (record[i].dwID == i). Temp-allocated.
scan_u32_addrs :: proc(session: ^Session, val: u32) -> [dynamic]uintptr {
  handle := session.proc_info.handle
  regions := engine.collect_regions(handle, true)
  defer delete(regions)
  set := engine.scan_exact_regions(handle, .U32, engine.ptr_to_value(uintptr(val), 4), regions[:], nil, context.temp_allocator)
  out := make([dynamic]uintptr, context.temp_allocator)
  for m in set.matches {
    append(&out, uintptr(m.addr))
  }
  return out
}

// Read GetProp()->dwAI for a species id off an already-resolved prop-array base (uses the layout's
// current stride/ai_off). -1 on read failure.
read_prop_ai :: proc(session: ^Session, propbase: uintptr, id: u32) -> i64 {
  addr := propbase + uintptr(i64(id) * session.layout.moverprop_stride + session.layout.moverprop_ai_off)
  if v, ok := engine.read_value(session.proc_info.handle, addr, .U32); ok {
    return i64(u32(engine.value_as_u64(.U32, v)))
  }
  return -1
}

// Score a candidate dwAI column in the located MoverProp array. Returns (monster_count, richness, ok).
// ok = every live species reads a valid AII enum (small: <=14, or the 100 sentinel) AND at least one
// reads AII_MONSTER(2). richness = how many species read an AII-distinctive value (MONSTER 2 / PET 5 /
// EGG 9); the real dwAI column is the only one that MIXES monsters with pets/eggs, so richness picks it
// out from other small-enum fields (dwType, dwGender, dwBelligerence, ...) in the fallback scan. We do
// NOT key off the focused pet's own AII value (some summon species carry dwAI=AII_NONE(0) in the prop
// table), and we do NOT test the neighbouring dwHP: this server's prop table leaves dwHP zero-filled,
// so a "dwHP follows" discriminator wrongly rejected the true column.
prop_ai_col_score :: proc(session: ^Session, propbase: uintptr, stride: i64, ids: []u32, off: i64) -> (mon: int, richness: int, ok: bool) {
  handle := session.proc_info.handle
  two := 0
  rich := 0
  for id in ids {
    v, r := engine.read_value(handle, propbase + uintptr(i64(id) * stride + off), .U32)
    if !r {
      return 0, 0, false
    }
    vv := u32(engine.value_as_u64(.U32, v))
    if !(vv <= 14 || vv == 100) {
      return 0, 0, false
    }
    if vv == 2 {
      two += 1
    }
    if vv == 2 || vv == 5 || vv == 9 {
      rich += 1
    }
  }
  if two < 1 {
    return 0, 0, false
  }
  return two, rich, true
}

// Human-readable verdict for a species' GetProp()->dwAI under the any-monster gate.
aii_verdict :: proc(ai: i64) -> string {
  switch ai {
  case 2:
    return "AII_MONSTER -> TARGETED by auto any"
  case 5:
    return "AII_PET -> excluded"
  case 9:
    return "AII_EGG -> excluded"
  case 0:
    return "AII_NONE (NPC) -> excluded"
  case 1:
    return "AII_MOVER (player/mover) -> excluded"
  }
  return "excluded (not AII_MONSTER)"
}

// findprop -> derive the species MoverProp-array gate for "auto any": propmover_rva / moverprop_stride
// / moverprop_ai_off. Just stand where a few DISTINCT monster species are on screen and run it - NO target
// needed. The client resolves a mob's AI class as GetProp()->dwAI = m_pPropMover[m_dwIndex].dwAI - a flat
// array indexed by species. Since record[i].dwID == i, this locates the array base + stride from the live
// species ids on screen, then pins dwAI's column by its shape (all-enum across species, >=1 monster,
// richest 2/5/9 mix) and the stable global-pointer RVA. (A selected mob's species is folded in as one more
// anchor when present, but isn't required - there's no in-game way to target your own pet.) Saves flyff.cfg.
cli_findprop :: proc(session: ^Session, args: []string) {
  if !session.attached {
    fmt.eprintln("not attached.")
    return
  }
  handle := session.proc_info.handle
  base := session.proc_info.base
  size := session.proc_info.module_size
  mod_end := base + uintptr(size)
  ps := session.ptr_size
  pt := ps == 4 ? engine.Value_Type.U32 : engine.Value_Type.U64
  L := session.layout

  wv, wok := engine.read_value(handle, base + L.world_rva, pt)
  pv, pok := engine.read_value(handle, base + L.player_rva, pt)
  if !wok || !pok {
    fmt.eprintln("could not read world/player anchors - run 'setup <name>' first.")
    return
  }
  world := uintptr(engine.value_as_u64(pt, wv))
  player := uintptr(engine.value_as_u64(pt, pv))

  // `findprop check <species_id>` -> look up a species' prop dwAI + szName directly (no target needed).
  if len(args) >= 2 && args[0] == "check" {
    if idv, idok := engine.parse_addr(args[1]); idok {
      if !prop_gate_ready(session) {
        fmt.eprintln("prop gate not configured - run findprop (monsters on screen) first.")
        return
      }
      pb, pbok := engine.read_value(handle, base + L.propmover_rva, pt)
      if !pbok {
        fmt.eprintln("couldn't resolve the prop-array pointer.")
        return
      }
      propbase := uintptr(engine.value_as_u64(pt, pb))
      sp := u32(idv)
      ai := read_prop_ai(session, propbase, sp)
      nb: [24]byte
      engine.read_into(handle, propbase + uintptr(i64(sp) * L.moverprop_stride + 4), nb[:])
      end := 0
      for end < len(nb) && nb[end] >= 0x20 && nb[end] < 0x7F {
        end += 1
      }
      fmt.printfln("findprop check: species=%d szName='%s' dwAI=%d  %s", sp, string(nb[:end]), ai, aii_verdict(ai))
      return
    }
  }

  // Optional selected target: if a mob/pet is selected we fold its species into the anchor pool (it's a
  // trusted, rare id), but findprop no longer REQUIRES a selection. There's no in-game way to target your
  // own pet, so the old "target your PET" ritual was a dead end - the on-screen monster species are equally
  // valid array anchors (see the derivation below). A read failure just means nothing is selected.
  focus: uintptr = 0
  focus_id: u32 = 0
  have_focus := false
  if fp, fok := engine.read_value(handle, world + uintptr(L.focus_off), pt); fok {
    focus = uintptr(engine.value_as_u64(pt, fp))
    if focus != 0 && focus != player {
      if fid, fidok := read_species(session, focus); fidok && fid != 0 && fid <= 0xFFFF {
        focus_id = fid
        have_focus = true
      }
    }
  }
  fnm := ""
  if have_focus {
    fnm, _ = engine.read_obj_name(handle, ps, focus, L.name_off)
  }

  // `findprop check` -> classify the currently-targeted mob via the configured prop gate (verify).
  if len(args) >= 1 && args[0] == "check" {
    if !have_focus {
      fmt.eprintln("findprop check: select a mob first - this classifies the SELECTED target's species.")
      return
    }
    if !prop_gate_ready(session) {
      fmt.eprintln("prop gate not configured - run findprop (monsters on screen) first.")
      return
    }
    pb, pbok := engine.read_value(handle, base + L.propmover_rva, pt)
    if !pbok {
      fmt.eprintln("couldn't resolve the prop-array pointer.")
      return
    }
    ai := read_prop_ai(session, uintptr(engine.value_as_u64(pt, pb)), focus_id)
    fmt.printfln("findprop check: '%s' species=%d dwAI=%d  %s", fnm, focus_id, ai, aii_verdict(ai))
    return
  }

  // Gather distinct live species ids (anchors for the array-identity solve).
  wval := engine.ptr_to_value(world, ps)
  regions0 := engine.collect_regions(handle, true)
  set0 := engine.scan_exact_regions(handle, pt, wval, regions0[:], nil, context.temp_allocator)
  delete(regions0)
  ids := make([dynamic]u32, context.temp_allocator)
  for m in set0.matches {
    obj := uintptr(i64(m.addr) - L.field_off)
    if obj == player {
      continue
    }
    vt, vok := engine.read_value(handle, obj, pt)
    if !vok || !in_module_range(uintptr(engine.value_as_u64(pt, vt)), base, mod_end) {
      continue
    }
    if engine.read_obj_type(handle, obj, L.pos_off) != L.mover_type {
      continue
    }
    if id, ok := read_species(session, obj); ok && id != 0 && id <= 0xFFFF {
      dup := false
      for x in ids {
        if x == id {
          dup = true
          break
        }
      }
      if !dup {
        append(&ids, id)
      }
    }
  }
  if have_focus {
    // Fold the selected target's species into the pool (dedup) - one more trusted, rare anchor.
    dup := false
    for x in ids {
      if x == focus_id {
        dup = true
        break
      }
    }
    if !dup {
      append(&ids, focus_id)
    }
  }
  if len(ids) < 4 {
    fmt.println("need more species variety on screen (a few different monsters). Move and retry.")
    return
  }

  // Locate the array by identity: record[i].dwID == i, so for the right (r0, stride) we get
  // u32(r0 + i*stride) == i for every real species id. We anchor on the ON-SCREEN monster species - no
  // target needs to be selected. (findprop used to require your PET selected as a "trusted" anchor, but
  // there's no in-game way to target your own pet; the exact-match scoring below IS the trust - a wrong
  // (r0,stride) matching several distinct ids exactly is astronomically unlikely, see the floor.) A common
  // id (a player job) appears millions of times in memory and can't pair efficiently, so we scan each
  // candidate once, keep only the RARE ones (small hit list), and try their address pairs rarest-first.
  Anchor :: struct {
    id:   u32,
    hits: [dynamic]uintptr,
  }
  cand_ids := make([dynamic]u32, context.temp_allocator) // distinct plausible species (monster-range)
  for id in ids {
    if id == 0 || id > 5000 {
      continue // 0 = unset; >5000 tend to be non-species garbage from coincidental scan hits
    }
    seen := false
    for x in cand_ids {
      if x == id {
        seen = true
        break
      }
    }
    if !seen {
      append(&cand_ids, id)
    }
  }
  slice.sort(cand_ids[:])
  slice.reverse(cand_ids[:]) // largest ids first (rarer in memory -> more likely to pair cheaply)
  pool := make([dynamic]Anchor, context.temp_allocator)
  for id in cand_ids {
    if len(pool) >= 6 {
      break // enough anchors; each is a full memory scan
    }
    h := scan_u32_addrs(session, id)
    if len(h) == 0 || len(h) > 40000 {
      continue // not found, or too common to pair efficiently
    }
    append(&pool, Anchor{id = id, hits = h})
  }
  if len(pool) < 2 {
    fmt.println("need a few DISTINCT monster species on screen (couldn't find two rare array anchors). Move and retry.")
    return
  }
  slice.sort_by(pool[:], proc(a, b: Anchor) -> bool {return len(a.hits) < len(b.hits)}) // rarest-first = cheapest pairs
  fmt.printfln("findprop: %d live species, %d rare anchors; locating array...", len(ids), len(pool))

  best_r0 := i64(0)
  best_stride := i64(0)
  best_score := 0
  good := max(12, len(ids) / 3)
  tried := 0
  anchors: for ai in 0 ..< len(pool) {
    anchor1 := pool[ai].id
    hitsA := pool[ai].hits
    for aj in 0 ..< len(pool) {
      if aj == ai {
        continue
      }
      if tried >= 12 {
        break anchors
      }
      tried += 1
      anchor2 := pool[aj].id
      hitsB := pool[aj].hits
      span := i64(anchor1) - i64(anchor2)
      if span == 0 {
        continue
      }
      pre_id := u32(0)
      for id in ids {
        if id != anchor1 && id != anchor2 {
          pre_id = id
          break
        }
      }
      for a in hitsA {
        aa := i64(a)
        for b in hitsB {
          d := aa - i64(b)
          if d > 0x8000000 || d < -0x8000000 {
            continue // records of one array are within ~128MB
          }
          if d % span != 0 {
            continue
          }
          stride := d / span
          if stride < 0x80 || stride > 0x20000 || stride % 4 != 0 {
            continue
          }
          r0 := aa - i64(anchor1) * stride
          if r0 <= 0 {
            continue
          }
          // Cheap pre-check on a third id before the full validation (skips coincidental strides fast).
          if pre_id != 0 {
            if v, ok := engine.read_value(handle, uintptr(r0 + i64(pre_id) * stride), .U32);
               !ok || u32(engine.value_as_u64(.U32, v)) != pre_id {
              continue
            }
          }
          score := 0
          for id in ids {
            if v, ok := engine.read_value(handle, uintptr(r0 + i64(id) * stride), .U32); ok &&
               u32(engine.value_as_u64(.U32, v)) == id {
              score += 1
            }
          }
          if score > best_score {
            best_score = score
            best_r0 = r0
            best_stride = stride
          }
        }
      }
      if best_score >= good {
        break anchors
      }
    }
  }
  // Acceptance floor. Each match is an EXACT record[i].dwID == i at a computed offset, and the (r0,stride)
  // already forces 2 anchors + a pre-checked third to match, so 4 total is a confident lock - a wrong
  // stride matching 4 distinct ids exactly is astronomically unlikely. Only scale the floor up for large
  // id sets (where the real array scores far higher anyway); farm spots often have just 4-6 species.
  min_score := max(4, len(ids) / 4)
  if best_score < min_score {
    fmt.printfln(
      "couldn't lock the prop array (best %d/%d species matched; need >=%d). Get a few more DISTINCT monster species on screen and retry.",
      best_score, len(ids), min_score,
    )
    return
  }
  r0 := best_r0
  stride := best_stride
  fmt.printfln("  array located: record[i].dwID matched %d/%d live species; stride 0x%X.", best_score, len(ids), stride)

  // propbase (record[0] start) + stable global-pointer RVA. m_pPropMover points at record[0]; dwID is
  // usually the first record field, but allow a small lead-in offset.
  propbase := uintptr(0)
  propmover_rva := uintptr(0)
  for doff := i64(0); doff <= 0x40; doff += 4 {
    cand := uintptr(r0 - doff)
    hits := engine.scan_image_for_ptr(handle, base, size, cand, ps, context.temp_allocator)
    if len(hits) > 0 {
      propbase = cand
      propmover_rva = hits[0] - base
      break
    }
  }
  if propbase == 0 {
    fmt.printfln("  located the array (record[0].dwID @ 0x%X, stride 0x%X) but couldn't find the global", r0, stride)
    fmt.println("  m_pPropMover pointer in the module image - paste this and I'll widen the pointer search.")
    return
  }

  // dwAI column. In the client's MoverProp (struct ObjProp -> CtrlProp -> MoverProp) dwAI sits right
  // after szName[64] + dwType, i.e. a fixed struct offset (0x48 in every build seen so far). We pin it by
  // SHAPE across the already-dwID-verified live species (see prop_ai_col_score: all-enum, >=1 AII_MONSTER,
  // richest 2/5/9 mix) - NOT by the focused pet's own AII value, because some summon species (and the
  // Infopeng NPC) carry dwAI=AII_NONE(0) in the prop table (that broke the old "selection must read 5/9"
  // anchor: findprop rejected the real column and failed even with a mob/pet correctly targeted). Try the
  // canonical 0x48 first, then fall back to a full scan (future-proof against a real struct move).
  ai_off := i64(-1)
  best_two := 0
  best_rich := -1
  if m, _, mok := prop_ai_col_score(session, propbase, stride, ids[:], 0x48); mok {
    ai_off = 0x48
    best_two = m
  } else {
    lim := stride < 0x600 ? stride : 0x600
    for off := i64(0); off + 4 <= lim; off += 4 {
      if cm, cr, cok := prop_ai_col_score(session, propbase, stride, ids[:], off); cok && cr > best_rich {
        best_rich = cr
        best_two = cm
        ai_off = off
      }
    }
  }
  if ai_off < 0 {
    // Dump a real species' record so the column can be picked by eye: the selected target if any, else
    // the first live species id.
    sample_id := focus_id
    if !have_focus && len(ids) > 0 {
      sample_id = ids[0]
    }
    fmt.printfln("  found the array (propbase 0x%X rva 0x%X stride 0x%X) but not a clean dwAI column.", propbase, propmover_rva, stride)
    fmt.printf("  record[%d] dump (+off=value):", sample_id)
    for o := i64(0); o < 0x180; o += 4 {
      if v, ok := engine.read_value(handle, propbase + uintptr(i64(sample_id) * stride + o), .U32); ok {
        fmt.printf(" +0x%X=%d", o, u32(engine.value_as_u64(.U32, v)))
      }
    }
    fmt.println("")
    return
  }

  session.layout.propmover_rva = propmover_rva
  session.layout.moverprop_stride = stride
  session.layout.moverprop_ai_off = ai_off
  fmt.printfln("  propmover_rva=0x%X moverprop_stride=0x%X moverprop_ai_off=0x%X", propmover_rva, stride, ai_off)
  if have_focus {
    sel_ai := read_prop_ai(session, propbase, focus_id)
    fmt.printfln("  validation: selected '%s' (species %d) dwAI=%d; %d/%d live species read AII_MONSTER(2).", fnm, focus_id, sel_ai, best_two, len(ids))
  } else {
    fmt.printfln("  validation: %d/%d live species read AII_MONSTER(2).", best_two, len(ids))
  }
  if flyff_save_cfg(session.layout, flyff_cfg_path()) {
    fmt.println("saved to flyff.cfg. run 'auto off' then 'auto any' - it now skips pets / eggs / NPCs / players by species.")
  }
}

// One SendSetTarget call-target candidate (see rank_settarget_cands).
Settarget_Cand :: struct {
  target:  uintptr, // absolute call target; rva = target - base
  disp:    i64, // objid_off (displacement in `push [reg+disp]`)
  set_cnt: int, // push-2 (set) call sites
  clr_cnt: int, // push-1 (clear) call sites
  ret8:    bool, // target ends in `ret 8` (stdcall, 2 args) - matches SendSetTarget
}

settarget_score :: proc(c: Settarget_Cand) -> int {
  return c.set_cnt * 4 + (c.clr_cnt > 0 ? 3 : 0) + (c.ret8 ? 2 : 0)
}

// Scan exec pages for the click-path `push 2; push [reg+objid_off]; call SendSetTarget` signature
// and return the call-target candidates, best-first (see net-package-targeting.md). Both srvsync
// fields fall out of one match: the call target is SendSetTarget, the disp is objid_off. Shared by
// `findsettarget` and `calibrate`. 32-bit only (returns empty otherwise). Read-only.
rank_settarget_cands :: proc(session: ^Session) -> [dynamic]Settarget_Cand {
  handle := session.proc_info.handle
  base := session.proc_info.base
  mod_end := base + uintptr(session.proc_info.module_size)
  cands := make([dynamic]Settarget_Cand, context.temp_allocator)
  if session.ptr_size != 4 {
    return cands
  }
  hits := engine.scan_settarget_sig(handle, context.temp_allocator)
  for h in hits {
    if h.target < base || h.target >= mod_end {
      continue // call target outside the module - not our function
    }
    if h.disp < 0x40 || h.disp > 0x8000 || (h.disp & 3) != 0 {
      continue // implausible object-field offset
    }
    idx := -1
    for c, k in cands {
      if c.target == h.target {
        idx = k
        break
      }
    }
    if idx < 0 {
      append(&cands, Settarget_Cand{target = h.target, disp = h.disp})
      idx = len(cands) - 1
    }
    if h.bclear == 2 {
      cands[idx].set_cnt += 1
      cands[idx].disp = h.disp // the set-target call carries the authoritative idTarget offset
    } else {
      cands[idx].clr_cnt += 1
      if cands[idx].disp == 0 {
        cands[idx].disp = h.disp
      }
    }
  }
  // Validate each target looks like SendSetTarget: a `ret 8` followed by int3 padding within the
  // function body (same function-end heuristic as `func`).
  for &c in cands {
    fnbuf := make([]byte, 0x800, context.temp_allocator)
    fn_n, _ := engine.read_into(handle, c.target, fnbuf)
    m := 0
    for m + 4 <= int(fn_n) {
      if fnbuf[m] == 0xC2 && fnbuf[m + 1] == 0x08 && fnbuf[m + 2] == 0x00 && fnbuf[m + 3] == 0xCC {
        c.ret8 = true
        break
      }
      m += 1
    }
  }
  slice.sort_by(cands[:], proc(a, b: Settarget_Cand) -> bool {return settarget_score(a) > settarget_score(b)})
  return cands
}

// True if the best candidate is a confident single winner: called by the set path (push 2), a
// `ret 8` stdcall, and strictly ahead of the runner-up. calibrate/findsettarget only auto-apply
// when this holds (matches the validated real-data case: set x1, clear x1, ret 8).
settarget_confident :: proc(cands: []Settarget_Cand) -> bool {
  if len(cands) == 0 {
    return false
  }
  if cands[0].set_cnt < 1 || !cands[0].ret8 {
    return false
  }
  if len(cands) >= 2 && settarget_score(cands[1]) >= settarget_score(cands[0]) {
    return false // tie at the top - not confident
  }
  return true
}

// findsettarget -> auto-derive the two srvsync fields (sendsettarget_rva + objid_off) by signature,
// instead of the manual codescan/disasm hunt after a patch. Ranks candidates (rank_settarget_cands)
// and, on a confident single winner, applies + saves flyff.cfg; otherwise prints the 'set' lines.
// `calibrate` runs the same derivation, so normally you don't need this separately.
cli_findsettarget :: proc(session: ^Session, args: []string) {
  if !session.attached {
    fmt.eprintln("not attached.")
    return
  }
  if session.ptr_size != 4 {
    fmt.eprintln("SendSetTarget lives in the 32-bit Flyff client; attach the WOW64 Neuz.exe.")
    return
  }
  base := session.proc_info.base
  cands := rank_settarget_cands(session)
  if len(cands) == 0 {
    fmt.eprintln(
      "no SendSetTarget-shaped call found (push 2; push [reg+disp]; call). The click path may be inlined/changed - fall back to the manual disasm route.",
    )
    fmt.eprintfln("  try: codescan xref 0x%X   (world_rva), then disasm the select handler by hand.", session.layout.world_rva)
    return
  }

  fmt.printfln("findsettarget: %d candidate call target(s) (* = best):", len(cands))
  for c, k in cands {
    fmt.printfln(
      "  %s SendSetTarget=Neuz.exe+0x%X  objid_off=0x%X  (set x%d, clear x%d%s)",
      k == 0 ? "*" : " ",
      c.target - base,
      c.disp,
      c.set_cnt,
      c.clr_cnt,
      c.ret8 ? ", ret 8" : "",
    )
  }

  bc := cands[0]
  new_rva := bc.target - base
  L := session.layout
  fmt.println("")
  if uintptr(L.sendsettarget_rva) == new_rva && L.objid_off == bc.disp {
    fmt.printfln("matches current flyff.cfg (sendsettarget_rva=0x%X objid_off=0x%X) - no change needed.", new_rva, bc.disp)
  } else if settarget_confident(cands[:]) {
    session.layout.sendsettarget_rva = new_rva
    session.layout.objid_off = bc.disp
    fmt.printfln("high confidence -> applied sendsettarget_rva=0x%X objid_off=0x%X (was 0x%X / 0x%X).", new_rva, bc.disp, L.sendsettarget_rva, L.objid_off)
    if flyff_save_cfg(session.layout, flyff_cfg_path()) {
      fmt.println("saved to flyff.cfg. srvsync is now live; 'srvtest' to confirm.")
    }
  } else {
    fmt.printfln("current:  sendsettarget_rva=0x%X  objid_off=0x%X", L.sendsettarget_rva, L.objid_off)
    fmt.printfln("proposed: sendsettarget_rva=0x%X  objid_off=0x%X", new_rva, bc.disp)
    fmt.println("low confidence - not auto-applied. If srvtest works, apply with:")
    fmt.printfln("  set sendsettarget_rva 0x%X", new_rva)
    fmt.printfln("  set objid_off 0x%X", bc.disp)
    if bc.set_cnt == 0 {
      fmt.printfln("  (no set-path push-2 site - disasm to be sure: func +0x%X)", new_rva)
    }
  }
}

// srvsync           -> status
// srvsync on|off    -> toggle: after each focus select, also fire the client's own
//                      SendSetTarget(objid, 2) so the server registers our target.
cli_mobs :: proc(session: ^Session, args: []string) {
  if !session.attached {
    fmt.eprintln("not attached.")
    return
  }
  if len(args) < 1 {
    fmt.eprintln("usage: mobs <name>")
    return
  }
  name := strings.trim(strings.join(args, " ", context.temp_allocator), "'\"")
  handle := session.proc_info.handle
  base := session.proc_info.base
  mod_end := base + uintptr(session.proc_info.module_size)
  pt := engine.Value_Type.U64
  if session.ptr_size == 4 {
    pt = .U32
  }
  wv, wok := engine.read_value(handle, base + session.layout.world_rva, pt)
  pv, pok := engine.read_value(handle, base + session.layout.player_rva, pt)
  if !wok || !pok {
    fmt.eprintln("could not read world/player anchors.")
    return
  }
  world := uintptr(engine.value_as_u64(pt, wv))
  player := uintptr(engine.value_as_u64(pt, pv))
  player_pos, _ := engine.read_vec3(handle, player + uintptr(session.layout.pos_off))
  wval := engine.ptr_to_value(world, session.ptr_size)
  all := engine.collect_regions(handle, true)
  defer delete(all)
  set := engine.scan_exact_regions(handle, pt, wval, all[:], nil, context.temp_allocator)

  Row :: struct {
    obj:      uintptr,
    d:        f32,
    hp:       i32,
    model:    uintptr,
    model_ok: bool,
  }
  rows := make([dynamic]Row, context.temp_allocator)
  for m in set.matches {
    obj := uintptr(i64(m.addr) - session.layout.field_off)
    vt, vok := engine.read_value(handle, obj, pt)
    if !vok {
      continue
    }
    vtable := uintptr(engine.value_as_u64(pt, vt))
    if vtable < base || vtable >= mod_end {
      continue
    }
    if engine.read_obj_type(handle, obj, session.layout.pos_off) != session.layout.mover_type {
      continue
    }
    nm, nok := engine.read_obj_name(handle, session.ptr_size, obj, session.layout.name_off)
    if !nok || !strings.contains(nm, name) {
      continue
    }
    pos, posok := engine.read_vec3(handle, obj + uintptr(session.layout.pos_off))
    if !posok {
      continue
    }
    hp: i32 = -1
    if hv, hok := engine.read_value(handle, obj + uintptr(session.layout.hp_off), .U32); hok {
      hp = i32(u32(engine.value_as_u64(.U32, hv)))
    }
    model: uintptr = 0
    if mv, mok := engine.read_value(handle, obj + uintptr(session.layout.model_off), pt); mok {
      model = uintptr(engine.value_as_u64(pt, mv))
    }
    model_ok := false
    if model >= 0x10000 {
      if _, r := engine.read_value(handle, model, pt); r {
        model_ok = true
      }
    }
    append(&rows, Row{obj = obj, d = engine.dist_3d(pos, player_pos), hp = hp, model = model, model_ok = model_ok})
  }
  slice.sort_by(rows[:], proc(a, b: Row) -> bool {return a.d < b.d})
  ok_count := 0
  for r in rows {
    if r.model_ok {
      ok_count += 1
    }
  }
  fmt.printfln("%d '%s' movers (%d selectable), by distance:", len(rows), name, ok_count)
  for r, i in rows {
    if i >= 30 {
      break
    }
    fmt.printfln(
      "  #%d d=%.1f obj=0x%X hp=%d model=0x%X %s",
      i + 1,
      r.d,
      r.obj,
      r.hp,
      r.model,
      r.model_ok ? "OK" : "BAD",
    )
  }
}

// findpenya <current-penya> [span] - pin penya_off (the player's inline gold field) by its known
// value, so the radar can pop the REAL '+N penya' on each loot pickup. Read your penya off the game
// UI and pass it in (the "ask the tool a fact the game shows" flow). Scans the player CMover for a
// 4-byte field == <value>; a distinct penya value is essentially unique in the object, so a single
// match auto-pins. On multiple matches it lists them and does NOT guess - kill a mob and re-run with
// the NEW penya (a fresh unique value resolves to one), or 'set penya_off 0x..'. span defaults to
// 0x4000 (the stat block reaches ~0x2900). Read as u32 (classic Flyff DWORD gold).
cli_findpenya :: proc(session: ^Session, args: []string) {
  if !session.attached {
    fmt.eprintln("not attached.")
    return
  }
  if session.ptr_size != 4 {
    fmt.eprintln("findpenya: targets the 32-bit Neuz.exe.")
    return
  }
  if len(args) < 1 {
    fmt.eprintln("usage: findpenya <current-penya> [span]   (read your penya off the game UI)")
    return
  }
  val, vok := strconv.parse_i64(args[0])
  if !vok || val < 0 {
    fmt.eprintfln("bad penya value: %s (want a non-negative number)", args[0])
    return
  }
  span := 0x4000
  if len(args) >= 2 {
    if s, sok := strconv.parse_i64(args[1]); sok && s > 0 {
      span = int(s)
    }
  }
  handle := session.proc_info.handle
  base := session.proc_info.base
  pt := engine.Value_Type.U32
  pv, pok := engine.read_value(handle, base + session.layout.player_rva, pt)
  if !pok {
    fmt.eprintln("could not read the player anchor - are you in-game? (else run 'setup <name>' first).")
    return
  }
  player := uintptr(engine.value_as_u64(pt, pv))
  if player == 0 {
    fmt.eprintln("player anchor is null - be fully in-game, then re-run.")
    return
  }
  target := u32(val)
  buf := make([]byte, span, context.temp_allocator)
  n, rok := engine.read_into(handle, player, buf)
  if !rok || n < 4 {
    fmt.eprintln("could not read the player object.")
    return
  }
  // collect every 4-aligned offset holding the value
  cands := make([dynamic]i64, context.temp_allocator)
  o := 0
  for o + 4 <= int(n) {
    v := u32(buf[o]) | u32(buf[o + 1]) << 8 | u32(buf[o + 2]) << 16 | u32(buf[o + 3]) << 24
    if v == target {
      append(&cands, i64(o))
    }
    o += 4
  }
  switch len(cands) {
  case 0:
    fmt.printfln("findpenya: no field == %d in the player object (first 0x%X bytes).", val, span)
    fmt.println("  is the value exact (current, not max)? penya over ~4.29e9 is 64-bit - not handled yet.")
    fmt.println("  try a wider span, e.g.: findpenya <penya> 0x8000")
  case 1:
    session.layout.penya_off = cands[0]
    fmt.printfln("penya_off = 0x%X (unique match for %d).", cands[0], val)
    if flyff_save_cfg(session.layout, flyff_cfg_path()) {
      fmt.printfln("saved -> %s", flyff_cfg_path())
    }
  case:
    fmt.printfln("findpenya: %d fields hold %d - ambiguous, NOT pinned:", len(cands), val)
    for c in cands {
      fmt.printfln("  +0x%X", c)
    }
    fmt.println("  disambiguate: kill a mob and re-run 'findpenya <new-penya>' (a fresh unique value")
    fmt.println("  resolves to one), or pick from the list: 'set penya_off 0x<off>'.")
  }
}

// ---------------------------------------------------------------------------
// findmurderer - EXACT credit for a kill you never targeted
//
// The death watch (autofarm.odin) can see any monster near you die, but not who killed it, so it falls
// back to inferring ownership from aggro and damage. The client itself knows: CDPClient::OnMoverDeath
// stamps the killer onto the corpse -
//
//     if (pAttacker->IsPlayer()) pMover->m_idMurderer = pAttacker->m_idPlayer;
//
// so a dead mover carries the id of whoever gets the kill, and our own CMover carries the id it should
// equal. Pinning both turns a heuristic into a fact, and correctly DECLINES a kill stolen off us.
//
// It is the one finder that cannot be measured from a standing start: the evidence only exists on a
// corpse. So it ARMS, and the death watch hands it each mob that dies near you until the answer stops
// moving. Per corpse:
//
//   1. Candidate offsets A: `corpse[A] != 0` and reads ZERO on the live monsters standing around us.
//      That single test is what kills the false pairs - m_pWorld, the map id, the level and every other
//      field a mob shares with the player are non-zero while it is alive; m_idMurderer is the
//      constructor's 0 until the death packet lands.
//   2. Pair each survivor with every offset B where `player[B] == corpse[A]`.
//   3. Tally (A, B, value) across corpses. Our own id is the same every time, so the true pair is the
//      one that keeps agreeing; a corpse someone else killed contributes nothing that matches at all.
//
// Pins at MURDERER_CONFIRM agreeing corpses, provided exactly one pair is that good.
// ---------------------------------------------------------------------------

MURDERER_SPAN :: 0x4000 // how much of a CMover to compare (past hp/name, like findpenya's default)
MURDERER_CONFIRM :: 4 // corpses that must UNANIMOUSLY agree on a pair before it is pinned
MURDERER_MAX_SAMPLES :: 20 // give up after this many corpses and report the finalists instead
MURDERER_PAIRS_MAX :: 4096 // bound on the candidate set
MURDERER_LIVE_PROBES :: 8 // live monsters that must read 0 at BOTH offsets of a candidate pair
// An id, not a float and not a pointer. The first pass without this drowned in IEEE constants: the two
// pairs that led the tally were 0x40000000 and 0x3F800000, which are 2.0f and 1.0f - a death-animation
// timer that is genuinely zero on a living mob and genuinely constant across corpses, and therefore
// passes every other test this has. Character ids on this server are nowhere near 268M.
MURDERER_ID_MAX :: u32(0x1000_0000)

// One surviving (corpse offset, player offset) candidate and how many corpses have agreed on it.
Murderer_Pair :: struct {
  corpse_off: i64,
  player_off: i64,
  value:      u32,
  hits:       int,
}

// Read <span> bytes of an object, tolerating an unmapped tail. nil when nothing came back.
@(private = "file")
murderer_read_object :: proc(session: ^Session, obj: uintptr) -> []byte {
  buf := make([]byte, MURDERER_SPAN, context.temp_allocator)
  n := engine.read_into_partial(session.proc_info.handle, obj, buf)
  if n < 0x100 {
    return nil
  }
  return buf[:(int(n) / 4) * 4]
}

// Queue a corpse for sampling. Called from record_kill_event, so EVERY confirmed kill feeds it.
//
// It queues rather than samples because "who killed it" and "its HP is 0" arrive on two different
// packets: the kill verb records the moment HP reads 0, which is before MOVERDEATH has written
// m_idMurderer. Sampling there caught the field about half the time and nothing was ever unanimous.
// See DEATH_SETTLE_NS (autofarm.odin) - the death watch's own verdict waits for the same reason.
murderer_note_corpse :: proc(session: ^Session, corpse: uintptr, now: i64) {
  if !session.murderer_scan_on {
    return
  }
  append(&session.murderer_pending, TC_Recent{obj = corpse, t = now})
}

// Sample every queued corpse that has had time to settle. Runs on the death-watch sweep (100ms), and
// the corpse lingers seconds before despawning, so nothing is ever missed by waiting.
murderer_pending_tick :: proc(session: ^Session, now: i64) {
  i := 0
  for i < len(session.murderer_pending) {
    pending := session.murderer_pending[i]
    if now - pending.t < DEATH_SETTLE_NS {
      i += 1
      continue
    }
    ordered_remove(&session.murderer_pending, i)
    if session.murderer_scan_on {
      murderer_sample_corpse(session, pending.obj)
    }
  }
}

// Fold one settled corpse into the candidate set, pinning if the answer has stopped moving.
@(private = "file")
murderer_sample_corpse :: proc(session: ^Session, corpse: uintptr) {
  corpse_buf := murderer_read_object(session, corpse)
  if corpse_buf == nil {
    return
  }
  player, pok := read_player_ptr(session)
  if !pok {
    return
  }
  player_buf := murderer_read_object(session, player)
  if player_buf == nil {
    return
  }
  // Live monsters to prove a candidate offset is zero while its owner is alive. Without at least one
  // the sample is worthless (every shared field would survive), so skip rather than pollute the tally.
  live_bufs := make([dynamic][]byte, 0, MURDERER_LIVE_PROBES, context.temp_allocator)
  for entry in session.death_watch {
    if entry.counted || entry.obj == corpse {
      continue
    }
    if hp, ok := read_mob_hp(session, entry.obj); !ok || hp <= 0 {
      continue
    }
    if buf := murderer_read_object(session, entry.obj); buf != nil {
      append(&live_bufs, buf)
    }
    if len(live_bufs) >= MURDERER_LIVE_PROBES {
      break
    }
  }
  if len(live_bufs) == 0 {
    return
  }
  session.murderer_samples += 1

  // A field that is EMPTY on every living monster around us. Empty means 0 **or NULL_ID** - and that
  // second half is the whole finder: m_idMurderer is an OBJID-shaped field, so the client initialises
  // it to 0xFFFFFFFF exactly like m_idDest beside it, and a zero-only test rejected the one offset it
  // was looking for on every single corpse. Applied to the CORPSE side only: whether a monster's own
  // m_idPlayer is empty is an assumption about a field we have not identified, and using it as a filter
  // would silently discard the true pair if it is wrong.
  empty_on_live := proc(live_bufs: [][]byte, off: int) -> bool {
    for buf in live_bufs {
      if off + 4 > len(buf) {
        return false
      }
      if value := rd_u32le(buf, off); value != 0 && value != NULL_ID {
        return false
      }
    }
    return true
  }

  // value -> the player offsets holding it, so the pairing below is a lookup rather than a second scan.
  player_by_value := make(map[u32][dynamic]i64, 256, context.temp_allocator)
  for off := 0; off + 4 <= len(player_buf); off += 4 {
    value := rd_u32le(player_buf, off)
    if value == 0 || value >= MURDERER_ID_MAX {
      continue
    }
    list, seen := player_by_value[value]
    if !seen {
      list = make([dynamic]i64, context.temp_allocator)
    }
    if len(list) < 8 { // a value repeated all over the object cannot be identifying anyway
      append(&list, i64(off))
    }
    player_by_value[value] = list
  }

  for off := 0; off + 4 <= len(corpse_buf); off += 4 {
    value := rd_u32le(corpse_buf, off)
    if value == 0 || value >= MURDERER_ID_MAX {
      continue
    }
    if !empty_on_live(live_bufs[:], off) {
      continue // the field is populated on a living mob, so it is not "who killed this"
    }
    player_offs, seen := player_by_value[value]
    if !seen {
      continue
    }
    for player_off in player_offs {
      found := false
      for &pair in session.murderer_pairs {
        if pair.corpse_off == i64(off) && pair.player_off == player_off && pair.value == value {
          pair.hits += 1
          found = true
          break
        }
      }
      if !found && len(session.murderer_pairs) < MURDERER_PAIRS_MAX {
        append(&session.murderer_pairs, Murderer_Pair{corpse_off = i64(off), player_off = player_off, value = value, hits = 1})
      }
    }
  }

  // UNANIMOUS, not just "enough": the true pair is present on every corpse we killed, so one corpse
  // that fails to show it is proof the pair is something else. Requiring hits >= n instead let a
  // coincidence that happened to land 3 times outlive the evidence against it.
  best := make([dynamic]Murderer_Pair, context.temp_allocator)
  for pair in session.murderer_pairs {
    if pair.hits >= MURDERER_CONFIRM && pair.hits == session.murderer_samples {
      append(&best, pair)
    }
  }
  // Our id can sit in the player object more than once (this character reads it at two offsets), which
  // is not an ambiguity worth reporting: the comparison is what matters, not which copy is read. Two
  // survivors that agree on the corpse offset and the value are ONE answer, and the lowest player
  // offset is taken - the earliest field is the member itself rather than a copy cached beside it.
  if len(best) > 1 {
    same := true
    lowest := 0
    for pair, i in best {
      if pair.corpse_off != best[0].corpse_off || pair.value != best[0].value {
        same = false
        break
      }
      if pair.player_off < best[lowest].player_off {
        lowest = i
      }
    }
    if same {
      only := best[lowest]
      clear(&best)
      append(&best, only)
    }
  }
  if len(best) == 1 {
    session.layout.murderer_off = best[0].corpse_off
    session.layout.idplayer_off = best[0].player_off
    session.murderer_scan_on = false
    fmt.printfln(
      "\nfindmurderer: PINNED after %d corpse(s). murderer_off=0x%X idplayer_off=0x%X (your m_idPlayer = %d)",
      session.murderer_samples, best[0].corpse_off, best[0].player_off, best[0].value,
    )
    fmt.println("  untargeted (AOE) kills are now credited exactly - a kill stolen off you no longer counts.")
    if flyff_save_cfg(session.layout, flyff_cfg_path()) {
      fmt.printfln("  saved -> %s", flyff_cfg_path())
    }
    fmt.print("memscan> ")
    return
  }
  if session.murderer_samples >= MURDERER_MAX_SAMPLES {
    session.murderer_scan_on = false
    fmt.printfln("\nfindmurderer: gave up after %d corpses - %d candidate pair(s) still agree:", session.murderer_samples, len(best))
    for pair, i in best {
      if i >= 12 {
        fmt.printfln("  ... and %d more", len(best) - 12)
        break
      }
      fmt.printfln("  murderer_off=0x%X idplayer_off=0x%X value=%d (%d hits)", pair.corpse_off, pair.player_off, pair.value, pair.hits)
    }
    if len(best) == 0 {
      fmt.println("  nothing survived. Were those kills yours? Re-arm with 'findmurderer' and kill a few solo.")
    } else {
      fmt.println("  pick one: 'set murderer_off 0x<a>' + 'set idplayer_off 0x<b>'. Re-arm with 'findmurderer'.")
    }
    fmt.print("memscan> ")
    return
  }
  fmt.printfln("\nfindmurderer: corpse %d/%d sampled, %d candidate pair(s) alive. Keep killing.", session.murderer_samples, MURDERER_MAX_SAMPLES, len(session.murderer_pairs))
  fmt.print("memscan> ")
}

// `findmurderer [off|clear]` - arm the sampler (or disarm / unpin it).
cli_findmurderer :: proc(session: ^Session, args: []string) {
  sub := len(args) >= 1 ? strings.to_lower(args[0], context.temp_allocator) : ""
  switch sub {
  case "off", "stop":
    session.murderer_scan_on = false
    clear(&session.murderer_pairs)
    session.murderer_samples = 0
    fmt.println("findmurderer: disarmed.")
    return
  case "clear", "reset":
    session.murderer_scan_on = false
    clear(&session.murderer_pairs)
    session.murderer_samples = 0
    session.layout.murderer_off = 0
    session.layout.idplayer_off = 0
    flyff_save_cfg(session.layout, flyff_cfg_path())
    fmt.println("findmurderer: unpinned - untargeted kills are credited by aggro/damage again.")
    return
  }
  if !session.attached {
    fmt.eprintln("findmurderer: attach first.")
    return
  }
  if session.layout.hp_off == 0 {
    fmt.eprintln("findmurderer: needs hp_off (the death watch has no death signal without it). fix: setup <name>")
    return
  }
  if session.layout.murderer_off != 0 && session.layout.idplayer_off != 0 {
    fmt.printfln("findmurderer: already pinned - murderer_off=0x%X idplayer_off=0x%X (m_idPlayer reads %d).", session.layout.murderer_off, session.layout.idplayer_off, read_player_id(session))
    fmt.println("  're-pin with 'findmurderer clear' then 'findmurderer' (needed after a game patch).")
    return
  }
  if session.murderer_scan_on {
    fmt.printfln("findmurderer: already armed - %d corpse(s) sampled, %d candidate pair(s).", session.murderer_samples, len(session.murderer_pairs))
    return
  }
  session.murderer_scan_on = true
  clear(&session.murderer_pairs)
  session.murderer_samples = 0
  fmt.println("findmurderer: armed. NOTHING TO TYPE - go and kill a few monsters with other live monsters")
  fmt.printfln("  standing nearby (it needs them to tell a corpse-only field from a shared one), and it pins")
  fmt.printfln("  itself after %d agreeing corpses. Kill them SOLO - a kill someone else lands teaches it nothing.", MURDERER_CONFIRM)
  fmt.println("  'findmurderer off' disarms it; 'deathwatch' shows what it is working from.")
}

// ---------------------------------------------------------------------------
// Inventory-full detection
//
// The player's carried items live in an embedded CItemContainer<CItemElem> m_Inventory inside CMover.
// Header (16 bytes on the 32-bit client): {DWORD* m_apIndex, DWORD m_dwIndexNum, DWORD m_dwItemMax,
// CItemElem* m_apItem}. m_dwIndexNum is the bag capacity (168 on this build), m_dwItemMax = capacity +
// equip slots, and m_apItem points at a dense CItemElem[m_dwItemMax] array. A bag slot is USED iff its
// element's m_dwItemId != 0; equipped items share the array but carry m_dwObjIndex >= m_dwIndexNum, so we
// skip them - matching the client's own CItemContainer::GetCount. findinv auto-derives inv_off (the
// header offset in CMover) and item_stride (sizeof CItemElem); `inv` and `status full` report the count.
// ---------------------------------------------------------------------------

// Resolve the local player CMover* off the player_rva anchor. ok=false at a loading screen (null anchor).
read_player_ptr :: proc(session: ^Session) -> (player: uintptr, ok: bool) {
  handle := session.proc_info.handle
  base := session.proc_info.base
  pt := engine.Value_Type.U32
  pv, pok := engine.read_value(handle, base + session.layout.player_rva, pt)
  if !pok {
    return 0, false
  }
  player = uintptr(engine.value_as_u64(pt, pv))
  return player, player != 0
}

// Count used/free bag slots, replicating CItemContainer::GetCount. Requires inv_off + item_stride pinned.
// Reads the whole element array once (page-partial-tolerant) and counts locally.
read_inventory_counts :: proc(session: ^Session) -> (used: int, free: int, cap: int, ok: bool) {
  L := session.layout
  if L.inv_off == 0 || L.item_stride == 0 {
    return 0, 0, 0, false
  }
  handle := session.proc_info.handle
  pt := engine.Value_Type.U32
  player, pok := read_player_ptr(session)
  if !pok {
    return 0, 0, 0, false
  }
  inv := player + uintptr(L.inv_off)
  in_v, in_ok := engine.read_value(handle, inv + INV_INDEXNUM_REL, pt)
  im_v, im_ok := engine.read_value(handle, inv + INV_ITEMMAX_REL, pt)
  apitem := read_ptr_at(handle, inv + INV_APITEM_REL, pt)
  if !in_ok || !im_ok {
    return 0, 0, 0, false
  }
  index_num := u32(engine.value_as_u64(pt, in_v))
  item_max := u32(engine.value_as_u64(pt, im_v))
  // Sanity-gate against a stale/corrupt pin so we never allocate a wild buffer.
  if apitem == 0 || index_num == 0 || item_max < index_num || item_max > 4096 {
    return 0, 0, 0, false
  }
  stride := uint(L.item_stride)
  n := uint(item_max)
  buf := make([]byte, n * stride, context.temp_allocator)
  got := engine.read_into_partial(handle, apitem, buf)
  cnt := 0
  for i: uint = 0; i < n; i += 1 {
    eb := i * stride
    if eb + ITEM_ITEMID_REL + 4 > got {
      break // ran past the mapped tail of the array
    }
    obj_idx := rd_u32le(buf, int(eb) + ITEM_OBJIDX_REL)
    item_id := rd_u32le(buf, int(eb) + ITEM_ITEMID_REL)
    if item_id != 0 && obj_idx < index_num {
      cnt += 1
    }
  }
  cap = int(index_num)
  used = cnt
  free = cap - used
  if free < 0 {
    free = 0
  }
  return used, free, cap, true
}

// inv - report the player's bag fill (used/free/capacity, and whether it's FULL). Needs 'findinv' pinned.
cli_inv :: proc(session: ^Session, args: []string) {
  if !session.attached {
    fmt.eprintln("not attached.")
    return
  }
  if session.layout.inv_off == 0 || session.layout.item_stride == 0 {
    fmt.eprintln("inventory offsets not pinned. run 'findinv' (in-game) or 'setup <name>'.")
    return
  }
  used, free, cap, ok := read_inventory_counts(session)
  if !ok {
    fmt.eprintln("inv: could not read the inventory - be fully in-game, or re-run 'findinv' after a patch.")
    return
  }
  if free == 0 {
    fmt.printfln("inventory: %d/%d - FULL", used, cap)
  } else {
    fmt.printfln("inventory: %d/%d used, %d free", used, cap, free)
  }
}

// derive_item_stride - each CItemElem starts with the same in-module vtable pointer (CItemBase is
// polymorphic), so the byte delta to the vtable's first repeat is sizeof(CItemElem). Validates the vtable
// repeats at every k*delta within the read window and that m_dwObjIndex at each element base is a sane
// slot index (< item_max). Returns ok=false rather than guess if the pattern doesn't hold cleanly.
derive_item_stride :: proc(session: ^Session, apitem: uintptr, item_max: u32) -> (stride: uint, ok: bool) {
  handle := session.proc_info.handle
  base := session.proc_info.base
  mod_end := base + uintptr(session.proc_info.module_size)
  vt0 := read_ptr_at(handle, apitem, engine.Value_Type.U32)
  if !in_module_range(vt0, base, mod_end) {
    return 0, false
  }
  SCAN :: 2048 // spans ~15 elements at ~130 B each - plenty of repeats to confirm the stride
  buf := make([]byte, SCAN, context.temp_allocator)
  got := engine.read_into_partial(handle, apitem, buf)
  if got < 0x40 {
    return 0, false
  }
  vt0_u := u32(vt0)
  // First 4-aligned repeat of the vtable after offset 0 = candidate stride.
  cand: uint = 0
  for p := 4; p + 4 <= int(got); p += 4 {
    if rd_u32le(buf, p) == vt0_u {
      cand = uint(p)
      break
    }
  }
  if cand < 0x20 || cand > 0x400 {
    return 0, false
  }
  // element 0's own objIdx should be a sane slot index.
  if ITEM_OBJIDX_REL + 4 <= int(got) && rd_u32le(buf, ITEM_OBJIDX_REL) >= item_max {
    return 0, false
  }
  // Every k*cand boundary within the window must hold the vtable and a sane objIdx.
  reps := 0
  for k: uint = 1; int(k * cand) + 4 <= int(got); k += 1 {
    p := int(k * cand)
    if rd_u32le(buf, p) != vt0_u {
      return 0, false // a boundary that should hold the vtable doesn't - stride is wrong
    }
    if p + ITEM_OBJIDX_REL + 4 <= int(got) && rd_u32le(buf, p + ITEM_OBJIDX_REL) >= item_max {
      return 0, false
    }
    reps += 1
  }
  if reps < 2 {
    return 0, false // need at least two confirmed repeats
  }
  return cand, true
}

// findinv [slots] - auto-pin inv_off + item_stride so 'inv'/'status' report bag fullness. Scans the
// player CMover for the CItemContainer header {heap ptr, indexNum, itemMax, heap ptr}; the second ptr
// leads to the CItemElem array whose first DWORD is the shared in-module vtable (strong confirmation).
// The three embedded bank tabs also match (at indexNum 42), so the inventory is the candidate with the
// LARGEST indexNum (168); pass [slots] to demand an exact indexNum. item_stride (sizeof CItemElem) is
// derived from the array via derive_item_stride. Read-only; no user-supplied value needed.
cli_findinv :: proc(session: ^Session, args: []string) {
  if !session.attached {
    fmt.eprintln("not attached.")
    return
  }
  if session.ptr_size != 4 {
    fmt.eprintln("findinv: targets the 32-bit Neuz.exe.")
    return
  }
  want_slots := 0
  if len(args) >= 1 {
    if s, sok := strconv.parse_i64(args[0]); sok && s > 0 {
      want_slots = int(s)
    }
  }
  handle := session.proc_info.handle
  base := session.proc_info.base
  mod_end := base + uintptr(session.proc_info.module_size)
  pt := engine.Value_Type.U32
  player, pok := read_player_ptr(session)
  if !pok {
    fmt.eprintln("could not read the player anchor - are you in-game? (else run 'setup <name>' first).")
    return
  }

  // Read a generous window off the player object; the inventory header sits deep in CMover.
  SPAN :: 0x8000
  buf := make([]byte, SPAN, context.temp_allocator)
  got := engine.read_into_partial(handle, player, buf)
  if got < 0x20 {
    fmt.eprintln("findinv: could not read the player object.")
    return
  }

  // Scan for the CItemContainer header signature.
  Cand :: struct {
    off:       int,
    index_num: u32,
    item_max:  u32,
    apitem:    uintptr,
  }
  cands := make([dynamic]Cand, context.temp_allocator)
  o := 0
  for o + 0x10 <= int(got) {
    apindex := uintptr(rd_u32le(buf, o)) // m_apIndex
    index_num := rd_u32le(buf, o + INV_INDEXNUM_REL) // m_dwIndexNum
    item_max := rd_u32le(buf, o + INV_ITEMMAX_REL) // m_dwItemMax
    apitem := uintptr(rd_u32le(buf, o + INV_APITEM_REL)) // m_apItem
    plausible :=
      index_num >= 8 && index_num <= 512 &&
      item_max >= index_num && (item_max - index_num) >= 1 && (item_max - index_num) <= 64 &&
      apindex != 0 && !in_module_range(apindex, base, mod_end) &&
      apitem != 0 && !in_module_range(apitem, base, mod_end)
    if plausible {
      // Confirm apitem leads to a CItemElem array: its first DWORD must be an in-module vtable.
      vt := read_ptr_at(handle, apitem, pt)
      if in_module_range(vt, base, mod_end) {
        append(&cands, Cand{o, index_num, item_max, apitem})
      }
    }
    o += 4
  }

  if len(cands) == 0 {
    fmt.println("findinv: no CItemContainer header found in the player object.")
    fmt.println("  be FULLY in-game (not at a loading screen); if it persists, re-check player_rva ('setup <name>').")
    return
  }

  // Pick the inventory: exact indexNum if [slots] was given, else the largest indexNum (168 > bank 42).
  pick := -1
  for c, i in cands {
    if want_slots > 0 {
      if int(c.index_num) == want_slots {
        pick = i
        break
      }
    } else if pick < 0 || c.index_num > cands[pick].index_num {
      pick = i
    }
  }
  if pick < 0 {
    fmt.printfln("findinv: no container with exactly %d slots (found %d candidate(s)):", want_slots, len(cands))
    for c in cands {
      fmt.printfln("  +0x%X  indexNum=%d itemMax=%d", c.off, c.index_num, c.item_max)
    }
    return
  }
  chosen := cands[pick]

  stride, sok := derive_item_stride(session, chosen.apitem, chosen.item_max)
  if !sok {
    fmt.printfln("findinv: found the inventory header at +0x%X (capacity %d) but could NOT derive the element stride.", chosen.off, chosen.index_num)
    fmt.println("  be in-game with the character fully loaded, then re-run 'findinv'.")
    return
  }

  session.layout.inv_off = i64(chosen.off)
  session.layout.item_stride = i64(stride)
  fmt.printfln("findinv: inv_off=0x%X item_stride=0x%X (capacity %d, %d header candidate(s))", chosen.off, stride, chosen.index_num, len(cands))
  if flyff_save_cfg(session.layout, flyff_cfg_path()) {
    fmt.printfln("saved -> %s", flyff_cfg_path())
  }
  // Live sanity readout so the user can eyeball it against the game (full vs partial).
  if used, free, cap, ok := read_inventory_counts(session); ok {
    if free == 0 {
      fmt.printfln("  live: %d/%d - FULL", used, cap)
    } else {
      fmt.printfln("  live: %d/%d used, %d free", used, cap, free)
    }
  }
}

// ---------------------------------------------------------------------------
// Parsing helpers
// ---------------------------------------------------------------------------

// Resolve a command operand to an absolute address. `[i]` refers to match #i (like
// 'peek'); anything else is parsed as an address (decimal or 0x-hex).
