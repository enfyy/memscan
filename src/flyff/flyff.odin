package flyff

// ---------------------------------------------------------------------------
// Flyff (modded Neuz.exe) layout. These are the factory DEFAULTS only: at runtime the live
// values live in Session.layout (a Flyff_Layout), seeded from these and then overridden by
// flyff.cfg / `calibrate`. A game patch shifts them - re-run `calibrate` (no rebuild). RVAs
// are module-base-relative; the live base is always added so a rebase still works.
// ---------------------------------------------------------------------------
FLYFF_WORLD_RVA :: 0x5837CC // static global CWorld* ; m_pObjFocus = [base+RVA] + 0x20
FLYFF_PLAYER_RVA :: 0x571DE8 // static global player CMover*
FLYFF_FOCUS_OFF :: 0x20 // m_pObjFocus offset inside CWorld
FLYFF_FIELD_OFF :: 0x16C // CObj.m_pWorld (every object holds it; our enumeration anchor)
FLYFF_POS_OFF :: 0x160 // CObj.m_vPos (3x f32)
FLYFF_TYPE_REL :: 0x10 // m_dwType, relative to m_vPos (so POS_OFF+0x10)
FLYFF_NAME_OFF :: 0x1DB8 // CMover inline name char buffer
FLYFF_MOVER_TYPE :: 5 // m_dwType for movers (players, pets, NPCs, monsters)
FLYFF_HP_OFF :: 0x814 // CMover current HP (LONG); 0 => dead/despawning (don't target). maxHP is the
// next field (+0x818) and equals currentHP at full health - calibrate_derive steps DOWN to this (lower)
// offset so it never pins maxHP by mistake (maxHP never hits 0, so pets/corpses would misread as alive).
FLYFF_PENYA_OFF :: 0 // player penya/gold (u32, inline in CMover); 0 => unpinned (run 'findpenya')

// EXACT kill credit for a mob you never targeted (see the death watch, autofarm.odin). The client's own
// CDPClient::OnMoverDeath stamps the killer onto the CORPSE - `if (pAttacker->IsPlayer())
// pMover->m_idMurderer = pAttacker->m_idPlayer;` - so a dead mover carries who gets the kill, and our own
// player carries the id it is compared against. Both are 0 until `findmurderer` pins them by pairing the
// value across two corpses we killed, and the watch falls back to the aggro/damage heuristic meanwhile.
//   murderer_off - CMover::m_idMurderer, read off the corpse (0 on a live mob - the constructor value).
//   idplayer_off - CMover::m_idPlayer, read off OUR player. Not the OBJID: that is a per-session world
//                  handle, this is the character id the server attributes kills to.
FLYFF_MURDERER_OFF :: 0
FLYFF_IDPLAYER_OFF :: 0

// CMover::m_dwPetId - the SUMMONED-pet flag. Holds the inventory slot of the pet item while a system
// pet (the loot-collecting kind) is out, and NULL_ID (0xFFFFFFFF) when none is. That is exactly the
// client's own HasActivatedSystemPet() test (Mover.h: `return m_dwPetId != NULL_ID`).
//
// Located by summon/unsummon diffing the player object on this build: it read 0xFFFFFFFF with the pet
// away and 0x89 (slot 137) with a "Baby Cow" out, reproducibly across three toggles. Note this is the
// only reliable link - the player holds NO pointer to the pet object and the pet holds none back
// (verified by scanning all writable memory for both addresses), so the association is by slot/OBJID
// only. Build-specific like every other offset; re-pin by toggling the pet if a patch moves it.
// 0 => the pet_active script event goes inert.
FLYFF_PETID_OFF :: 0x15E0

// The client's "no id / empty" sentinel (ProjectCmn.h). Used for m_idDest in dest-POS mode and as the
// "no pet summoned" value of m_dwPetId. It was already being written as a bare 0xFFFFFFFF in a couple
// of places; named here so the intent reads.
NULL_ID :: u32(0xFFFFFFFF)
// Leaderboard anti-cheat: a single penya gain larger than this is NOT credited to a recording span (it's
// a Perin conversion / big trade / quest reward, not a kill drop). A Perin is 100,000,000 penya, so the
// default sits well below that and above any realistic single-mob drop. Tune per server: `set lb_penya_cap`.
FLYFF_LB_PENYA_CAP :: i64(10_000_000)
// Inventory-full detection. m_Inventory is an embedded CItemContainer<CItemElem> inside CMover; inv_off
// is the offset of its 16-byte header {DWORD* m_apIndex, DWORD m_dwIndexNum, DWORD m_dwItemMax,
// CItemElem* m_apItem}. item_stride is sizeof(CItemElem) (the m_apItem array stride). Both are
// build-dependent and auto-pinned by 'findinv' (0 => unpinned). The header/element sub-offsets below are
// fixed by the 32-bit layout (each is DWORDs after a leading 4-byte ptr, no padding).
FLYFF_INV_OFF :: 0 // offset of m_Inventory (its m_apIndex field) in CMover; 0 => unpinned (run 'findinv')
FLYFF_ITEM_STRIDE :: 0 // sizeof(CItemElem), the m_apItem array stride; 0 => unpinned (run 'findinv')
INV_INDEXNUM_REL :: 0x4 // m_dwIndexNum (bag capacity, e.g. 168) relative to inv_off
INV_ITEMMAX_REL :: 0x8 // m_dwItemMax (indexNum + equip slots) relative to inv_off
INV_APITEM_REL :: 0xC // CItemElem* m_apItem (element array base) relative to inv_off
ITEM_OBJIDX_REL :: 0x8 // m_dwObjIndex (logical slot; < indexNum for a bag item) relative to element start
ITEM_ITEMID_REL :: 0xC // m_dwItemId (0 => empty slot) relative to element start
FLYFF_MODEL_OFF :: 0x178 // CObj.m_pModel; NULL => not rendered/selectable (crashes on select)
FLYFF_ANGLE_OFF :: 0x18 // CObj.m_fAngle (Y-yaw, DEGREES). Obj.cpp: RotationY(-m_fAngle) => forward=(-sin,0,cos)

// Server target-sync (PACKETTYPE_SETTARGET via the client's own SendSetTarget). All three
// are located at runtime in the live modded Neuz.exe - see net-package-targeting.md Phase 0
// (codescan for the code addresses, idscan for the offset). 0 means "not yet found": while
// any is 0, `srvsync`/`srvtest` refuse to run and notify_server_target is a no-op.
FLYFF_SENDSETTARGET_RVA :: 0x0 // entry of CDPClient::SendSetTarget (thiscall(OBJID, BYTE))
FLYFF_GDPLAY_RVA :: 0x58CCC0 // &g_DPlay (global CDPClient object) - a static that SHIFTS on patches
// like the rest; findmove re-derives it from the `mov ecx, offset g_DPlay` at the senders' call sites
// (derive_gdplay_rva), so this seed is only the pre-derivation fallback. Used for moveto/jump server-sync.
FLYFF_OBJID_OFF :: 0x0 // CObj.m_objid (GetId) - value sent as idTarget

// In-world debug markers (see draw.odin / remote_spawn_particles). We call the client's own
// CParticleMng::CreateParticle(nType, &vPos, &vVel, fGroundY) from an injected thread to drop soft
// billboard dots at world positions (colour keyed by nType). Found via the particle texture strings
// (see flyff-particle-draw.md). PATCH-SPECIFIC RVAs - re-derive after a patch. 0 = disabled.
FLYFF_PARTICLEMNG_RVA :: 0x73ABE0 // &g_ParticleMng; m_Particles[0] at +0x8, sizeof(CParticles)=0x3C, m_bActive +0x2C
FLYFF_CREATEPARTICLE_RVA :: 0x422DB0 // CParticleMng::CreateParticle; ret 0x10; folds g_ParticleMng absolute (ecx unused)

// Terrain reachability grid (see terrain.odin). Offsets into CWorld / CLandscape that locate the
// per-cell walkability map (heightmap-encoded attribute). Found at runtime by `worldscan`; 0 means
// "not yet found" and the attr/reach commands stay inert while any of the three structural ones is 0.
FLYFF_LAND_OFF :: 0x0 // CWorld.m_apLand (CLandscape** array base)
FLYFF_LANDWIDTH_OFF :: 0x0 // CWorld.m_nLandWidth (int); m_nLandHeight is +4
FLYFF_MPU_OFF :: 0x0 // CWorld.m_iMPU (int meters-per-unit); 0 => assume MPU_DEFAULT (4)
FLYFF_HMAP_OFF :: 0x0 // CLandscape.m_pHeightMap (float*, 129x129 corner grid)

// Reach-gating tuning (NOT a memory offset): your attack range in world units. `reach`/reach-gated
// target selection only needs the straight path to within this distance of the mob to be walkable
// (you close to range, then attack - ranged has no LOS check on the shot). Per-character; `set
// attack_range <n>`. 0 => test the full path to the mob's cell.
FLYFF_ATTACK_RANGE :: 1.7

// Priority-ladder rung 2 radius (NOT a memory offset): a mob within this many world units of the player
// is "on top of us" and is taken before the pack-stickiness ranking gets a say. Was a compiled-in 1.7,
// which equalled the DEFAULT attack_range - so the melee rung and the pocket rung covered the identical
// radius and rung 2 was a no-op out of the box. 3.0 matches ARRIVE_DIST (what the stuck monitor already
// treats as "arrived / in combat"), so "close enough to be fighting" means one thing across the tool.
// Clamped to the engage range by pick_ranges. `priority melee <range>` or `set melee_range <n>`.
FLYFF_MELEE_RANGE :: f32(3.0)

// Radar display: how far (world units) the radar gathers + draws mob dots around the player. Only the
// mover blips - obstacle/collider gathering is a separate collision-driven radius (COLLIDER_RADIUS) and
// is deliberately NOT tied to this. Clamped to [RADAR_RANGE_MIN, RADAR_RANGE_MAX] at use; a range past
// one landscape tile (~512u) would need the mover tile-window widened, hence the cap. Slider in Options.
FLYFF_RADAR_RANGE :: f32(80)

// Cluster steering: the picker commits to a mob pack until it is wiped (cluster_advance) and only
// detours to a denser pack past a double gate - at least density_min_gain more pack members AND at most
// density_max_detour extra walk distance (world units). density_weight is the RETIRED pre-rework
// continuous weight, kept only so old flyff.cfg files still parse.
//
// density_on IS THE MASTER ENABLE, and it is OFF by default: with it off the ladder is the plain
// aggro/melee/avoid/pocket/nearest cascade, which is what `auto` has always felt like. It is opt-in
// because it is the one part of the picker that will deliberately WALK AWAY from a perfectly good mob
// to reach a better pack, and that reads as the bot jumping around unless you asked for it.
//
// It was lost in the rule-list cutover: the two gate VALUES below survived into flyff.cfg and the
// switch did not, so anyone who had tuned min_gain/max_detour while the feature was inert suddenly had
// those numbers driving live detours. Restoring it is the fix for "the pick order got jumpy".
FLYFF_DENSITY_WEIGHT :: 0
FLYFF_DENSITY_ON :: false
FLYFF_DENSITY_MIN_GAIN :: 3
FLYFF_DENSITY_MAX_DETOUR :: f32(20)
// Radar display only (no picker effect): what the monster dots are coloured BY. One enum rather than a
// bool per mode because the modes all paint the SAME pixel - two of them on at once is not a state the
// map can render, and two independent bools would let you ask for it. Persisted as `mob_tint`.
//
//   .None     flat red (plus the fence/reach/filter dimming, which is orthogonal and always applies)
//   .Density  local pack size: lone = red, denser = green. The metric compute_densities feeds the picker.
//   .Leash    how close each monster is to giving up the chase and running home (leash.odin):
//             fresh = green, about to turn around = red.
Radar_Mob_Tint :: enum {
  None,
  Density,
  Leash,
}
FLYFF_MOB_TINT :: Radar_Mob_Tint.None

// The hold overlay (leash.odin's hold section): the region you can stand in while keeping the whole
// train, the best spot inside it, which monster is costing you room, and - from spawn ground learned as
// you walk - which standing spots on the map reach the most monsters. Off by default because it runs a
// second wide sweep to learn that ground. Persisted as `hold_on`; radar shortcut G.
FLYFF_HOLD_ON :: false

// Persisted runtime toggles (NOT memory offsets). bgkeys mirrors its Session bool so it survives a
// restart: session.X stays authoritative at runtime, layout.X exists only for the flyff.cfg round-trip
// (loaded into the session on attach - see on_attach). sfx_on / fx_laser_on are radar-only juice toggles
// with the layout as their single source of truth (cli_sfx / cli_fxlaser).
// Combat watch: hold off the target-drop watches (stuck-plateau + reach re-check) for as long as the
// locked mob's HP is actually falling. Those watches assume mobs die in a hit or two, so "we are not
// closing in" means "we are jammed"; against a tanky mob you legitimately stand still for 10+ seconds
// and they mis-read that as blocked. HP dropping is proof the fight is real. Must comfortably exceed
// your slowest hit interval (cast time / attack speed).
FLYFF_COMBAT_GRACE :: f32(4.0) // seconds since the last HP drop that still count as "in a fight"

// THE FOUR FARM TOGGLES. Session-authoritative at runtime; the layout mirror exists only for the
// flyff.cfg round-trip and is loaded back into the Session on attach (see on_attach). Each has a
// command of its own - `density`, `preselect`, `reachgate`, `stuck` - because each answers a question
// you want to be able to change while farming and have stick across restarts.
//
// preselect - enumerate the NEXT batch of candidates during the current fight, so the pick after a
//             kill is instant instead of waiting on a full process scan. On: it is free (the scan runs
//             on a worker with no lock held) and worth ~100-200ms per kill. Off is for diagnosing.
// reachgate - proactively skip candidates the collision oracle says you cannot walk to. Off makes the
//             picker take them anyway and rely on the stuck watch to notice, which is the right trade
//             on maps whose props do not really block. (A behaviour can also declare this per-chart
//             with `ignore_collision`, and `hunt` relaxes it by side-stepping - see reach_gate_active.)
// stuck     - the distance-plateau watch that gives up on a mob you have stopped closing on. Off holds
//             the target no matter what, which is what ranged play wants.
FLYFF_PRESELECT_ON :: true
FLYFF_REACH_GATE_ON :: true
FLYFF_STUCK_ON :: true

// How fast `kill` re-presses its attack key, in milliseconds, press-to-press.
//
// This used to be a hardcoded 1.2s - about one swing - on the reasoning that the client keeps swinging
// on its own and a re-press only needs to recover an interrupted one. That is true for the SWING and
// false for everything else the key does: pressing attack is also what makes the client path to the
// target, so a slow cadence is a slow walk-in, and it made the tool's own pressing worse than the
// in-game macro it was meant to replace. ~10/sec matches a macro.
//
// Clamped at use to no less than KEY_HOLD_NS (the 45ms dwell a press needs to be sampled at all), so a
// silly value cannot turn the cadence into a permanently held key.
FLYFF_ATTACK_RATE_MS :: 100

// --- Priority ladder (see tc_pick_one) -------------------------------------------------------------
// The pick cascade is an ordered ladder: each rung answers "is there a mob I should take before even
// considering the next rung". Rung order:
//   1 aggro  - it is coming for ME (m_idDest == my objid), any distance
//   2 melee  - within melee_range of me ("on top of us")
//   3 avoid  - one-shot post-stuck steer (part of stuck recovery; armed by a jam, spent by the next
//              pick - NOT a mode, and a caller that pins it on breaks the two rungs under it)
//   4 pocket - within attack_range, ranked nearest-to-last-kill (pack stickiness)
//   5/6      - cluster + density detour (owned by `density on|off`, off by default)
//   7 nearest- the always-on fallback
// Only rungs 5/6 have a switch. Rungs 1/2/4 were briefly switchable via a `priority` command with
// aggro_first_on / melee_first_on / pocket_on config keys; all of that is gone and they are
// unconditional now.
FLYFF_SFX_ON :: true
FLYFF_FX_LASER_ON :: true
// How loud the "+penya" sound is (0..1). A supplied sample is far more likely to be the wrong loudness
// than the 230ms blip it replaced, and `sfx off` is a blunt answer to "a bit much". Only this sound
// reads it: the kill zap is synthesized at a level that was chosen against it.
FLYFF_SFX_VOLUME :: f32(0.8)

// Radar player-path trail (display-only juice; layout is the single source of truth, like sfx/fxlaser).
// Off by default - a subtle fading breadcrumb behind the player dot. Two knobs: trail_len is how far
// back (world units) crumbs are kept, trail_fade is the opacity falloff exponent (1 = linear, >1 fades
// faster near the player, <1 stays visible further out). Peak opacity is a fixed const (TRAIL_MAX_A).
FLYFF_ROUTE_OVERLAY_ON :: false // the behaviour's route at full strength (it is drawn faintly regardless)
FLYFF_TRAIL_ON :: false      // radar player-path trail (off by default; subtle, fades over distance)
FLYFF_TRAIL_LEN :: f32(60.0) // trail length: crumbs kept up to this many world units back
FLYFF_TRAIL_FADE :: f32(1.0) // fade exponent: >1 fades faster near the player, <1 stays visible further
// Global multiplier on the alert border's opacity (see alert.odin). The one knob for "this is too much
// for me" that does not mean editing every chart that raises one; 0 hides the border but keeps the banner.
FLYFF_ALERT_SCALE :: f32(1.0)

// The bottom-left farm-statistics widget (see stats.odin / gui_stats.odin). ON by default, unlike
// every other display toggle here: it is not a diagnostic overlay, it is the kill counter and rate
// line the raygui panel used to draw unconditionally, and the imgui rebuild dropping it is the whole
// reason this exists. `stats off` for a clean map.
FLYFF_STATS_ON :: true

// Radar terrain hillshade (display-only relief; colourless, off by default). hillshade_z is the vertical
// exaggeration (higher = more dramatic slopes); hillshade_light is the light azimuth in degrees CW from
// north (315 = NW, the cartographic convention). See radar.odin HILL_* + radar_hillshade_color.
FLYFF_HILLSHADE_ON :: false
FLYFF_HILLSHADE_Z :: f32(4.0)
FLYFF_HILLSHADE_LIGHT :: f32(315.0)

// Radar no-walk overlay (display-only; paints the walk-blocking terrain attribute cells the reach oracle
// already tests). Off by default - it is a diagnostic wash, not the normal farming view. See radar.odin
// NOWALK_* + radar_gather_nowalk.
FLYFF_NOWALK_ON :: false

// Persistent radar obstacle memory (display-only; see the section after collider_scan_worker in
// terrain.odin). ON by default - it is the fix for props popping in and out of the radar as the live
// 120-unit collider window slides with you. collider_memory_map keeps the WHOLE current map for as long
// as the app runs (opt-in); otherwise boxes evict past collider_memory_range world units.
FLYFF_COLLIDER_MEMORY_ON :: true
FLYFF_COLLIDER_MEMORY_MAP :: false

// Dear ImGui UI scale (see gui.odin). Applied ONCE when the radar window opens - the font atlas is
// rasterized at font_size*ui_scale, so changing it mid-window would mean rebuilding + re-uploading the
// atlas for no real gain. `set ui_scale 1.25` then re-open the window.
FLYFF_UI_SCALE :: f32(1.0)
UI_SCALE_MIN :: f32(0.6)
UI_SCALE_MAX :: f32(3.0)

// Max perpendicular offset (world units) applied to a walk-in waypoint, so an approach path is not
// machine-straight. Used by lookalive_step_point, which every `kill` approach hop goes through.
FLYFF_LA_STEP_SPREAD :: f32(8.0)   // world units: max perpendicular waypoint offset

// Static CObj* CWorld::m_aobjCull[] - the render on-screen display array (World.cpp:69). The object
// reach test reads this (fast, ~on-screen count) instead of scanning all of memory for CObj. Found by
// `findcull` (which saves it here); PATCH-SPECIFIC. 0 => fall back to the slow full-memory scan.
FLYFF_AOBJCULL_RVA :: 0x0

// Static CCamera* CWorld::m_pCamera (World3D.cpp:34) - the active render camera. m_aobjCull (above) is
// exactly what this camera's frustum draws, so the object-reach check is blind to anything off-camera.
// Found by `findcam`; PATCH-SPECIFIC. Camera layout: vtable +0x0, m_vPos(eye) +0x4, m_vLookAt +0x90.
// Frustum: vFOV pi/4 (45deg) at default zoom, far plane 512, near 0.5 (World3D.cpp). 0 => not found.
FLYFF_CAMERA_RVA :: 0x0

// Collision-mesh filter (see terrain.odin collscan / obj_obb_blocks). The pursuit-movement collision
// (CWorld::ProcessCollision) skips static OT_OBJ props whose model has no dedicated collision mesh
// (m_CollObject.m_Type == GMT_ERROR): those are decorative (bushes, grass, butterflies) that you walk
// through. We reproduce that so decoratives stop marking mobs unreachable. Two build-stable struct
// offsets pin the chain CObj.m_pModel -> m_Element[0].m_pObject3D -> m_CollObject.m_Type; re-pin with
// `collscan` after a patch. 0 => not pinned (filter off; every prop with an OBB blocks, as before).
//   coll_obj3d_off - offset in CModelObject of m_Element[0].m_pObject3D (the collision CObject3D*)
//   coll_type_off  - offset in CObject3D of m_CollObject.m_Type (GMTYPE; GMT_ERROR == -1 == no mesh)
FLYFF_COLL_OBJ3D_OFF :: 0xFC
FLYFF_COLL_TYPE_OFF :: 0x104

// Mesh-accurate reach via the client's own CWorld::IntersectObjLine(pOut,&vPos,&vEnd,bSkipTrans,
// bWithTerrain,bWithObject) - thiscall(ecx=CWorld*), 6 stack args, ret 0x18, BOOL in eax (TRUE=hit).
// Called from an injected thread (remote_intersect_objline) for ground-truth OBB+triangle-mesh line
// tests, replacing our loose whole-OBB approximation for GMT_NORMAL props. PATCH-SPECIFIC RVA; a stale
// value would jump into wrong code = client crash, so remote_intersect_objline verifies the function
// prologue bytes before every call. Re-find after a patch (string "CWorld::IntersectObjLine" ->
// codescan -> func prologue). 0 => disabled.
FLYFF_INTERSECTOBJLINE_RVA :: 0x44AA10

// CWndBase prefix (see window.odin for the derivation and the live confirmation). Every one of these
// is declared before the first #ifdef in the class, so they do not move with build flags. The root
// pointer and the two vtable slots DO move per build, so they start unpinned and findwnd fills them.
FLYFF_WNDROOT_RVA :: 0x0
FLYFF_WND_NOTIFY_SLOT :: 0 // derived; the source predicts 43
FLYFF_WND_COMMAND_SLOT :: 0 // derived; the source predicts 44
FLYFF_WND_PARENT_OFF :: 0x18
FLYFF_WND_CHILDREN_OFF :: 0x20
FLYFF_WND_ID_OFF :: 0x30
FLYFF_WND_VISIBLE_OFF :: 0x34
FLYFF_WND_STYLE_OFF :: 0x40
FLYFF_WND_TITLE_OFF :: 0x4C
FLYFF_WND_RECT_OFF :: 0x78
FLYFF_WND_PUSH_OFF :: 0x08

// Character control - `moveto` (field-write) + `jump` (client-call). See move.odin / remotecall.odin.
//
// moveto is CLIENT-AUTHORITATIVE and needs NO code call: a ground click just sets CMover's dest fields
// and the client's own ProcessMove walks there each tick, re-reporting position continuously (so no
// anti-DC concern). CMover::SetDestPos is INLINED into its callers in this build (no standalone function
// to call), so moveto writes the same fields directly via WriteProcessMemory. These are DATA offsets and
// stayed stable across the fork's code re-patches (unlike RVAs). Found/validated by `findmove`.
//   destpos_off - m_vDestPos (3x f32). Non-zero (IsEmptyDestPos false) is what makes ProcessMove walk.
//   iddest_off  - m_idDest (OBJID). Set to NULL_ID (0xFFFFFFFF) so it's dest-POS mode, not dest-object.
//   forward_off - m_bForward (byte, =1 to walk toward the dest). m_bPositiveX = +1, m_bPositiveZ = +2
//                 (consecutive bytes): the arrival-sign bits ProcessMove compares against each tick -
//                 must equal (m_vPos.x - dest.x)>0 / (m_vPos.z - dest.z)>0 at write time or it insta-arrives.
//
// jump DOES call the client: CActionMover::SendActMsg(jump_msg, 0,0,0,0,0) from an injected thread, so
// every in-client guard (grounded / not casting/attacking/sitting) applies. SendActMsg is VIRTUAL
// (vtable[1] on m_pActMover), thiscall(ecx=m_pActMover), takes SIX stack args -> ret 0x18. findmove
// auto-derives its RVA from the vtable (robust across code re-patches) and verifies the prologue before
// each call (a stale RVA would jump into wrong code = client crash). 0 => jump stays inert.
//   sendactmsg_rva - RVA of CActionMover::SendActMsg (derived from actmover vtable[1]).
//   actmover_off   - CMover.m_pActMover offset (the CActionMover* jump needs as `this`; CAction::m_pObj,
//                    the backref to the owning CMover, sits at +0xC inside it - how findmove pins it).
//   jump_msg       - OBJMSG_JUMP enum value. The base source has 0x11, but THIS fork shifted the enum
//                    +1 (0x11 plays a stun) so it's 0x12 here. findmove auto-derives it from the
//                    SendActMsg switch (the case that writes OBJSTA_SJUMP1) so an enum renumber is handled.
FLYFF_SENDACTMSG_RVA :: 0x0
FLYFF_ACTMOVER_OFF :: 0x0
FLYFF_JUMP_MSG :: u32(0x12)
FLYFF_DESTPOS_OFF :: 0x38C
FLYFF_IDDEST_OFF :: 0x388
FLYFF_FORWARD_OFF :: 0x39C

// moveto SERVER-SYNC. The field-write above only makes OUR client walk; other clients see a teleport
// unless the client tells the SERVER its destination. The click-path does that via
// g_DPlay.PutPlayerDestPos + SendSnapshot, which just set m_ss.playerdestpos {fValid, vPos, fForward} and
// let the client's per-frame SendSnapshot broadcast SNAPSHOTTYPE_DESTPOS. So we write that struct directly
// (in g_DPlay = base+gdplay_rva) and rely on the client's own periodic snapshot - no injected call.
//   dplay_destpos_off - offset of m_ss.playerdestpos.vPos inside g_DPlay (found by findpos after a real
//                       click-to-move). fForward (byte) sits at +0xC, fValid (BOOL) at +0x10 (verified
//                       against the inlined PutPlayerDestPos). 0 => sync off.
//   sendsnapshot_rva  - CDPClient::SendSnapshot(BOOL fUnconditional); thiscall(ecx=&g_DPlay), 1 arg,
//                       ret 4. Writing playerdestpos.fValid alone does NOT broadcast (the client's own
//                       periodic snapshot won't flush an externally-set flag), so moveto injects
//                       SendSnapshot(TRUE) to flush it immediately - exactly what a ground click does.
//                       Code RVA (re-patches per launch); derived by findmove (codescan the destpos.vPos
//                       absolute -> the reader that builds the packet). 0 => sync off.
FLYFF_DPLAY_DESTPOS_OFF :: 0x2C
FLYFF_SENDSNAPSHOT_RVA :: 0x0

// jump SERVER-SYNC. SendActMsg(OBJMSG_JUMP) only sets the jump STATE locally; other clients don't see it
// until the client sends its state. The periodic sync driver does this via the local-player state sender
// (a SendPlayerMoved-style fn: thiscall ecx=&g_DPlay, 1 arg = the player CMover*, bails unless arg ==
// g_pPlayer, sends pos/velocity/GetState/motion, ret 4). jump injects it right after SendActMsg so the
// jump state broadcasts. Code RVA (re-patches per launch); prologue-guarded. 0 => jump stays local-only.
FLYFF_SENDPLAYERMOVED_RVA :: 0x0

// Camera-INDEPENDENT obstacle source (see terrain.odin collect_area_colliders). Each CLandscape tile
// keeps a flat array of every object on it, unlike m_aobjCull which only holds what the render frustum
// draws (measured: the cull list hides ~47% of nearby colliders). Layout (landscape.h, __MOD_OBJARR):
//   CObj*  m_apObject[MAX_OBJARRAY=8]   @ CLandscape+landobj_off   (index by OT type: OBJ=0, CTRL=3)
//   DWORD  m_adwObjNum[MAX_OBJARRAY=8]  @ CLandscape+landobj_off+0x20  (per-type live count)
// Reach walks the player's tile + neighbours' OBJ/CTRL arrays instead of the cull list. Build-stable
// struct offset; 0 => disabled (reach falls back to the camera-culled cull walk).
FLYFF_LANDOBJ_OFF :: 0x80C
LANDOBJ_MAX_ARRAY :: 8 // MAX_OBJARRAY (ProjectCmn.h); m_adwObjNum follows m_apObject at +MAX_ARRAY*4

// Attackable-monster gate - the SOLE target filter for any-monster ("auto any") mode. The client
// doesn't store a usable AI type on the mover OBJECT (per-object m_dwAIInterface is only set for
// things the client runs AI for, e.g. your stat pet). The game's real classification lives in the
// SPECIES property: CMover::GetProp()->dwAI, where GetProp() = prj.GetMoverProp(m_dwIndex) =
// m_pPropMover + m_dwIndex (a flat MoverProp array indexed by species id). So the gate reads the
// mover's species (m_dwIndex @ pos_off+0x14), indexes the prop array, and keeps only dwAI==AII_MONSTER
// - which excludes pets(5)/eggs(9)/NPCs(AII_NONE)/players and special-AI bosses, generically.
//
// Three runtime-found values wire it (see `findprop`); all patch-specific, 0 = disabled:
//   propmover_rva   - RVA of the global pointer prj.m_pPropMover (points at MoverProp record[0]).
//                     propbase = [module_base + propmover_rva]; record[i] = propbase + i*stride.
//   moverprop_stride- sizeof(MoverProp) (the per-record byte stride). Derived, not from the header.
//   moverprop_ai_off- dwAI's byte offset inside a MoverProp record.
FLYFF_PROPMOVER_RVA :: 0x0
FLYFF_MOVERPROP_STRIDE :: 0x0
FLYFF_MOVERPROP_AI_OFF :: 0x0
AII_MONSTER :: u32(2) // Resource/defineNeuz.h: AII_MONSTER (pets=5, eggs=9, none/NPC=0)
// Other GetProp()->dwAI classes we reference to colour the radar (players draw as AII_MOVER). We don't
// hard-code the player value: the local player's own species AI is read live and matched, so it stays
// correct across builds. These are only used to sanity-gate that computed value (a player AI must not
// collide with a pet/egg/NPC/monster class). See recon.odin aii_verdict.
AII_NONE :: u32(0) // NPC
AII_MOVER :: u32(1) // player / generic mover
AII_PET :: u32(5)
AII_EGG :: u32(9)
SPECIES_REL :: 0x14   // m_dwIndex (species id) offset relative to pos_off (m_vPos)
MOVERPROP_NAME_OFF :: 4 // MoverProp.szName sits right after the 4-byte dwID at record start

// Live, patch-tunable Flyff layout. Held in Session.layout; seeded by flyff_layout_default(),
// overwritten by flyff.cfg on attach, re-derived by `calibrate`, and persisted back to the cfg.
// Offsets are i64 (cast to uintptr at address sites); RVAs are uintptr; read_obj_type still
// assumes m_dwType sits at pos_off+0x10 (TYPE_REL).
// One entry in the collider ignore-list: an object "kind" (its m_dwType + m_dwIndex) the reach/radar
// collider filter drops entirely. Curated by clicking phantom boxes in the radar inspect mode - keyed on
// the kind (not an address) so it survives respawns. See collider_denied / collider_ignore_toggle.
Collider_Kind :: struct {
  ty:  u32, // m_dwType (OT_OBJ=0 / OT_CTRL=3 - the only collidable types)
  idx: u32, // m_dwIndex (the object "kind" id, e.g. a ctrl effect id like 1726)
}

FLYFF_MAX_COLLIDER_IGNORE :: 32 // hand-curated list; fixed size so Flyff_Layout copies cleanly into snapshots

// Globally armed behaviours. TWO caps, because one document can hold several watchers:
//
//   FLYFF_MAX_INTERRUPTS      how many DOCUMENTS may be enabled. It sizes the persisted, POD,
//                             copied-by-value name array below, so it cannot be a dynamic list.
//   FLYFF_MAX_ARMED_WATCHERS    how many WATCHER ROWS those documents may flatten into (Session.irq).
//
// Both stay under SCRIPT_MAX_WATCHERS (16), because a running chart's own `on` nodes are hoisted into
// the SAME watcher array - the headroom is what stops arming things from silently dropping a chart's
// own watchers off the end of it.
FLYFF_MAX_INTERRUPTS :: 8
FLYFF_MAX_ARMED_WATCHERS :: 12
FLYFF_IRQ_NAME_MAX :: 64 // matches bhv_name_ok's length limit

Flyff_Layout :: struct {
  world_rva:         uintptr,
  player_rva:        uintptr,
  focus_off:         i64,
  pos_off:           i64,
  field_off:         i64,
  name_off:          i64,
  hp_off:            i64,
  penya_off:         i64,
  murderer_off:      i64, // CMover::m_idMurderer on a corpse - exact kill credit (findmurderer)
  idplayer_off:      i64, // CMover::m_idPlayer on our player - what m_idMurderer is compared against
  petid_off:         i64, // CMover::m_dwPetId - != NULL_ID means a system pet is summoned
  inv_off:           i64,
  item_stride:       i64,
  model_off:         i64,
  angle_off:         i64,
  mover_type:        u32,
  objid_off:         i64,
  propmover_rva:     uintptr,
  moverprop_stride:  i64,
  moverprop_ai_off:  i64,
  sendsettarget_rva: uintptr,
  gdplay_rva:        uintptr,
  particlemng_rva:    uintptr,
  createparticle_rva: uintptr,
  land_off:          i64,
  landwidth_off:     i64,
  mpu_off:           i64,
  hmap_off:          i64,
  attack_range:      f32,
  radar_range:       f32, // radar display: mob-dot gather/draw radius (world units); slider in Options
  density_weight:    f32, // retired (pre-rework continuous weight); kept so old cfgs parse + migrate
  density_on:        bool, // MASTER enable for the cluster/density rungs; off = the plain cascade
  density_min_gain:  int,
  density_max_detour: f32,
  mob_tint:          Radar_Mob_Tint, // radar display: what the monster dots are coloured BY (no picker effect)
  hold_on:           bool, // the hold-region / gather overlay (leash.odin); also arms the spawn store
  // cfg mirrors of the Session farm toggles (see the FLYFF_* block above for what each one does).
  preselect_on:      bool,
  reach_gate_on:     bool,
  stuck_on:          bool,
  attack_rate_ms:    int, // `kill` attack-key cadence, press-to-press milliseconds
  la_step_spread:    f32,  // look-alive: max perpendicular waypoint offset (world units)
  // cfg mirror of Session.bgkeys_on. Defaults ON, which is safe because it is INERT until activeflag_rva is
  // pinned: with no RVA there is nothing to write. Once you HAVE pinned it, "movement keys work" is the
  // state you were after, and needing to type 'bgkeys on' every session reads as the feature being broken.
  bgkeys_on:         bool,
  melee_range:       f32,  // rung 2 radius in world units (was the compiled-in MELEE_RANGE)
  sfx_on:            bool, // radar sound effects (penya sound + kill zap)
  sfx_volume:        f32,  // level of the "+penya" sound, 0..1 (`set sfx_volume`)
  fx_laser_on:       bool, // radar kill laser-beam effect
  // Radar display: the OPEN OR RUNNING BEHAVIOUR'S route at full strength. It is drawn faintly either
  // way - where the bot walks is worth seeing while you farm - so this is a brightness, not a
  // visibility. See radar_draw_waypoints / Waypoint_Draw.
  route_overlay_on:  bool,
  trail_on:          bool, // radar display: fading player-path trail
  trail_len:         f32,  // player-path trail length (world units)
  trail_fade:        f32,  // player-path trail fade exponent (how fast opacity falls off)
  alert_scale:       f32,  // multiplier on the alert border's opacity (0 = banner only, no border)
  stats_on:          bool, // bottom-left farm-statistics widget (kills + penya, totals and per-minute)
  hillshade_on:      bool, // radar display: colourless terrain shaded-relief backdrop
  hillshade_z:       f32,  // hillshade vertical exaggeration (relief depth)
  hillshade_light:   f32,  // hillshade light azimuth (degrees CW from north; 315 = NW)
  nowalk_on:         bool, // radar display: paint walk-blocking terrain cells (NOWALK/NOMOVE/DIE)
  collider_memory_on:    bool, // radar display: remember obstacles once seen (DRAW-ONLY; never gates reach)
  collider_memory_map:   bool, // remember the WHOLE current map for the session instead of evicting by distance
  collider_memory_range: f32,  // eviction radius in world units when collider_memory_map is off
  ui_scale:          f32,  // Dear ImGui UI scale; read when the radar window opens (see gui.odin)
  aobjcull_rva:      uintptr,
  camera_rva:        uintptr,
  coll_obj3d_off:    i64,
  coll_type_off:     i64,
  intersectobjline_rva: uintptr,
  landobj_off:       i64,
  sendactmsg_rva:    uintptr,
  actmover_off:      i64,
  jump_msg:          u32,
  // RVA of CNeuz::m_bActiveNeuz inside g_Neuz - the flag gating the client's own input pass. Pinned by
  // findactive (a differential scan across a focus change); 0 = not pinned, so bgkeys stays inert.
  activeflag_rva:    uintptr,
  // The client's UI object tree (window.odin). wndroot_rva is the static CWndBase::m_pWndRoot slot;
  // the two slot indices are vtable positions, not byte offsets. All pinned by findwnd; 0 = not
  // pinned, so `wnd` refuses. The prefix offsets have defaults that are correct for every build seen
  // so far - findwnd re-derives parent/children if a future one disagrees.
  wndroot_rva:       uintptr,
  wnd_notify_slot:   i64, // CWndBase::OnChildNotify
  wnd_command_slot:  i64, // CWndBase::OnCommand
  wnd_frame_slot:    i64, // a CWndBase virtual the client calls once per frame - the trampoline's hook
  wnd_parent_off:    i64,
  wnd_children_off:  i64,
  wnd_id_off:        i64,
  wnd_visible_off:   i64,
  wnd_style_off:     i64,
  wnd_title_off:     i64,
  wnd_rect_off:      i64,
  wnd_push_off:      i64,
  destpos_off:       i64,
  iddest_off:        i64,
  forward_off:       i64,
  // CMover.m_dwTypeFlag - only OBJTYPE_FLYING is read off it, to tell the leash tracker whether a
  // monster's spawn tether is 150 or 210. DERIVED from iddest_off (see leash_typeflag_off) rather
  // than found, because it is a fixed 7 fields ahead of m_idDest with nothing #ifdef'd in between;
  // this slot exists so `set typeflag_off` can override the derivation if a build ever moves it.
  typeflag_off:      i64,
  dplay_destpos_off: i64,
  sendsnapshot_rva:  uintptr,
  sendplayermoved_rva: uintptr,

  // Leaderboard backend URL (base, e.g. https://host:port). The only STRING config key; everything
  // else is numeric/hex/float. Empty = the feature is off (the radar's "Leaderboards..." button is
  // hidden). Set with `set leaderboard_url <url>`; persisted verbatim. Allocated once from the process
  // heap and never freed - Flyff_Layout is copied by value in several spots, so an owned/freed string
  // would dangle; the immutable bytes are safe to share across copies. See leaderboard.odin.
  leaderboard_url:   string,
  // Anti-cheat cap: the max single penya gain (in one tick) a recording span will credit. Larger jumps
  // (a Perin = 100M, a trade, a sale) are ignored so the board's penya reflects kill drops. See
  // FLYFF_LB_PENYA_CAP + lb_note_penya_gain (leaderboard.odin). `set lb_penya_cap <n>`.
  lb_penya_cap:      i64,

  // Collider ignore-list: object kinds (type+index) the collider filter drops, so a mis-collected effect
  // (e.g. a player-following OT_CTRL aura) never becomes a phantom wall or a radar box. Curated by clicking
  // boxes in the radar inspect mode (key I). A FIXED array (not a slice) so the whole struct copies by value
  // into the collider worker's Session snapshot without aliasing. collider_ignore_n = live count.
  collider_ignore:   [FLYFF_MAX_COLLIDER_IGNORE]Collider_Kind,
  collider_ignore_n: i32,

  // Enabled GLOBAL interrupts, by behaviour name (see cli_interrupt / armed_watcher_reload in script_run.odin).
  // These are armed whatever the machine is doing - idle, farming under `auto`, or running a chart -
  // which is the whole point: an escape hatch you have to remember to paste into every chart is not
  // an escape hatch. Fixed NUL-padded name buffers rather than strings for the same reason
  // collider_ignore is a fixed array: Flyff_Layout is copied BY VALUE into worker snapshots, so it
  // has to stay POD - a heap string here would be aliased across threads.
  interrupts:        [FLYFF_MAX_INTERRUPTS][FLYFF_IRQ_NAME_MAX]u8,
  interrupts_n:      i32,
}

// Read one enabled-interrupt name back out of its NUL-padded buffer. BORROWED - it points into the
// layout, so clone it if it has to outlive the caller.
armed_watcher_layout_name :: proc(L: ^Flyff_Layout, i: int) -> string {
  if i < 0 || i >= int(L.interrupts_n) {
    return ""
  }
  buf := L.interrupts[i][:]
  for b, k in buf {
    if b == 0 {
      return string(buf[:k])
    }
  }
  return string(buf)
}

flyff_layout_default :: proc() -> Flyff_Layout {
  return Flyff_Layout {
    world_rva         = FLYFF_WORLD_RVA,
    player_rva        = FLYFF_PLAYER_RVA,
    focus_off         = FLYFF_FOCUS_OFF,
    pos_off           = FLYFF_POS_OFF,
    field_off         = FLYFF_FIELD_OFF,
    name_off          = FLYFF_NAME_OFF,
    hp_off            = FLYFF_HP_OFF,
    penya_off         = FLYFF_PENYA_OFF,
    murderer_off      = FLYFF_MURDERER_OFF,
    idplayer_off      = FLYFF_IDPLAYER_OFF,
    petid_off         = FLYFF_PETID_OFF,
    inv_off           = FLYFF_INV_OFF,
    item_stride       = FLYFF_ITEM_STRIDE,
    model_off         = FLYFF_MODEL_OFF,
    angle_off         = FLYFF_ANGLE_OFF,
    mover_type        = FLYFF_MOVER_TYPE,
    objid_off         = FLYFF_OBJID_OFF,
    propmover_rva     = FLYFF_PROPMOVER_RVA,
    moverprop_stride  = FLYFF_MOVERPROP_STRIDE,
    moverprop_ai_off  = FLYFF_MOVERPROP_AI_OFF,
    sendsettarget_rva = FLYFF_SENDSETTARGET_RVA,
    gdplay_rva        = FLYFF_GDPLAY_RVA,
    particlemng_rva    = FLYFF_PARTICLEMNG_RVA,
    createparticle_rva = FLYFF_CREATEPARTICLE_RVA,
    land_off          = FLYFF_LAND_OFF,
    landwidth_off     = FLYFF_LANDWIDTH_OFF,
    mpu_off           = FLYFF_MPU_OFF,
    hmap_off          = FLYFF_HMAP_OFF,
    attack_range      = FLYFF_ATTACK_RANGE,
    radar_range       = FLYFF_RADAR_RANGE,
    density_weight    = FLYFF_DENSITY_WEIGHT,
    density_on        = FLYFF_DENSITY_ON,
    preselect_on      = FLYFF_PRESELECT_ON,
    reach_gate_on     = FLYFF_REACH_GATE_ON,
    stuck_on          = FLYFF_STUCK_ON,
    attack_rate_ms    = FLYFF_ATTACK_RATE_MS,
    density_min_gain  = FLYFF_DENSITY_MIN_GAIN,
    density_max_detour = FLYFF_DENSITY_MAX_DETOUR,
    mob_tint          = FLYFF_MOB_TINT,
    hold_on           = FLYFF_HOLD_ON,
    la_step_spread    = FLYFF_LA_STEP_SPREAD,
    bgkeys_on         = true,
    melee_range       = FLYFF_MELEE_RANGE,
    sfx_on            = FLYFF_SFX_ON,
    sfx_volume        = FLYFF_SFX_VOLUME,
    fx_laser_on       = FLYFF_FX_LASER_ON,
    route_overlay_on  = FLYFF_ROUTE_OVERLAY_ON,
    trail_on          = FLYFF_TRAIL_ON,
    trail_len         = FLYFF_TRAIL_LEN,
    trail_fade        = FLYFF_TRAIL_FADE,
    alert_scale       = FLYFF_ALERT_SCALE,
    stats_on          = FLYFF_STATS_ON,
    hillshade_on      = FLYFF_HILLSHADE_ON,
    hillshade_z       = FLYFF_HILLSHADE_Z,
    hillshade_light   = FLYFF_HILLSHADE_LIGHT,
    nowalk_on         = FLYFF_NOWALK_ON,
    collider_memory_on = FLYFF_COLLIDER_MEMORY_ON,
    collider_memory_map = FLYFF_COLLIDER_MEMORY_MAP,
    collider_memory_range = COLLIDER_MEM_RANGE,
    ui_scale          = FLYFF_UI_SCALE,
    aobjcull_rva      = FLYFF_AOBJCULL_RVA,
    camera_rva        = FLYFF_CAMERA_RVA,
    coll_obj3d_off    = FLYFF_COLL_OBJ3D_OFF,
    coll_type_off     = FLYFF_COLL_TYPE_OFF,
    intersectobjline_rva = FLYFF_INTERSECTOBJLINE_RVA,
    wndroot_rva       = FLYFF_WNDROOT_RVA,
    wnd_notify_slot   = FLYFF_WND_NOTIFY_SLOT,
    wnd_command_slot  = FLYFF_WND_COMMAND_SLOT,
    wnd_frame_slot    = 0, // derived by `wndprobe` - it is measured live, never guessed
    wnd_parent_off    = FLYFF_WND_PARENT_OFF,
    wnd_children_off  = FLYFF_WND_CHILDREN_OFF,
    wnd_id_off        = FLYFF_WND_ID_OFF,
    wnd_visible_off   = FLYFF_WND_VISIBLE_OFF,
    wnd_style_off     = FLYFF_WND_STYLE_OFF,
    wnd_title_off     = FLYFF_WND_TITLE_OFF,
    wnd_rect_off      = FLYFF_WND_RECT_OFF,
    wnd_push_off      = FLYFF_WND_PUSH_OFF,
    landobj_off       = FLYFF_LANDOBJ_OFF,
    sendactmsg_rva    = FLYFF_SENDACTMSG_RVA,
    actmover_off      = FLYFF_ACTMOVER_OFF,
    jump_msg          = FLYFF_JUMP_MSG,
    destpos_off       = FLYFF_DESTPOS_OFF,
    iddest_off        = FLYFF_IDDEST_OFF,
    forward_off       = FLYFF_FORWARD_OFF,
    dplay_destpos_off = FLYFF_DPLAY_DESTPOS_OFF,
    sendsnapshot_rva  = FLYFF_SENDSNAPSHOT_RVA,
    sendplayermoved_rva = FLYFF_SENDPLAYERMOVED_RVA,
    leaderboard_url   = "", // off by default; `set leaderboard_url <url>` enables the feature
    lb_penya_cap      = FLYFF_LB_PENYA_CAP,
  }
}
