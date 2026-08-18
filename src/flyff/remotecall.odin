package flyff
import "../engine"

import "core:fmt"
import "core:sync"
import win "core:sys/windows"
import "core:time"

put32_le :: proc(b: []byte, v: u32) {
  b[0] = byte(v)
  b[1] = byte(v >> 8)
  b[2] = byte(v >> 16)
  b[3] = byte(v >> 24)
}

// Fixed 32-bit shim that calls SoM's SendSetTarget(idTarget, bClear=2) - a free __stdcall (ret 8), so
// the `mov ecx` is a harmless no-op the callee ignores. The shim is 32-bit on purpose: Neuz is WOW64,
// so a CreateRemoteThread'd thread runs in 32-bit mode even though memscan is x64.
//   B9 00000000   mov ecx, 0          (ignored)
//   68 02000000   push 2              (bClear)
//   68 <objid>    push idTarget       (patched per send; imm at SRV_SHIM_ID_OFF)
//   B8 <fn>       mov eax, SendSetTarget
//   FF D0         call eax
//   C2 04 00      ret 4               (clean the stdcall lpParameter the thread got)
SRV_SHIM_LEN :: 25
SRV_SHIM_ID_OFF :: 11

// Cached hot-path sender. On first use it allocates ONE RWX page in the target and writes the shim;
// every later send only rewrites the 4-byte idTarget and re-runs the thread - no VirtualAllocEx /
// full WriteProcessMemory / VirtualFreeEx per kill (cuts the per-advance AC/alloc churn). Serialized
// by the caller (exec_mutex), so there's no page-reuse race. Returns true if the thread completed.
remote_send_settarget :: proc(session: ^Session, objid: u32) -> bool {
  handle := session.proc_info.handle
  fn := u32(session.proc_info.base + session.layout.sendsettarget_rva)

  if session.srv_shim == 0 {
    shim: [SRV_SHIM_LEN]byte
    shim[0] = 0xB9 // mov ecx, 0
    shim[5] = 0x68 // push 2
    put32_le(shim[6:], 2)
    shim[10] = 0x68 // push <objid> (patched below/per call)
    put32_le(shim[11:], objid)
    shim[15] = 0xB8 // mov eax, fn
    put32_le(shim[16:], fn)
    shim[20] = 0xFF
    shim[21] = 0xD0 // call eax
    shim[22] = 0xC2
    shim[23] = 0x04
    shim[24] = 0x00 // ret 4
    page := win.VirtualAllocEx(handle, nil, SRV_SHIM_LEN, win.MEM_COMMIT | win.MEM_RESERVE, win.PAGE_EXECUTE_READWRITE)
    if page == nil {
      fmt.eprintfln("VirtualAllocEx (shim) failed (error %d)", win.GetLastError())
      return false
    }
    written: uint
    if win.WriteProcessMemory(handle, page, raw_data(shim[:]), SRV_SHIM_LEN, &written) == win.FALSE ||
       written != SRV_SHIM_LEN {
      fmt.eprintfln("WriteProcessMemory (shim) failed (error %d)", win.GetLastError())
      win.VirtualFreeEx(handle, page, 0, win.MEM_RELEASE)
      return false
    }
    session.srv_shim = uintptr(page)
  } else {
    // reuse: just patch the idTarget imm32 in place
    idb: [4]byte
    put32_le(idb[:], objid)
    w: uint
    if win.WriteProcessMemory(handle, rawptr(session.srv_shim + SRV_SHIM_ID_OFF), raw_data(idb[:]), 4, &w) ==
       win.FALSE {
      return false
    }
  }

  th := win.CreateRemoteThread(
    handle,
    nil,
    0,
    transmute(proc "system" (rawptr) -> win.DWORD)rawptr(session.srv_shim),
    nil,
    0,
    nil,
  )
  if th == nil {
    fmt.eprintfln("CreateRemoteThread failed (error %d)", win.GetLastError())
    return false
  }
  wait := win.WaitForSingleObject(th, 5000)
  win.CloseHandle(th)
  if wait != win.WAIT_OBJECT_0 {
    // Thread hung; can't safely reuse/free the page under it, so orphan it (leak) and re-allocate
    // fresh next time rather than risk a reuse race.
    fmt.eprintln("remote send thread did not finish in 5s; re-allocating the shim next send.")
    session.srv_shim = 0
    return false
  }
  return true
}

// Free the cached shim page (call while still attached, handle valid). Idempotent.
remote_free_shim :: proc(session: ^Session) {
  if session.srv_shim != 0 && session.attached {
    win.VirtualFreeEx(session.proc_info.handle, rawptr(session.srv_shim), 0, win.MEM_RELEASE)
  }
  session.srv_shim = 0
}

// --- Mesh-accurate reach via the client's own CWorld::IntersectObjLine -------------------------
// Fixed page layout (allocated once, reused per query): input vectors, a callee-written intersect
// point, our captured return slot, then the shim.
OBJLINE_VPOS_OFF :: 0x00 // D3DXVECTOR3 vPos (input, segment start)
OBJLINE_VEND_OFF :: 0x0C // D3DXVECTOR3 vEnd (input, segment end)
OBJLINE_POUT_OFF :: 0x18 // D3DXVECTOR3 pOut (callee writes the hit point; we don't read it)
OBJLINE_RES_OFF :: 0x24 // u32 result: the BOOL eax (TRUE = segment hit something)
OBJLINE_CODE_OFF :: 0x28 // shim code start
OBJLINE_PAGE_LEN :: 0x80

// Verify the function prologue at intersectobjline_rva before calling it, so a patch-shifted (stale)
// RVA refuses instead of jumping into wrong code and crashing the client. Prologue is
// `55 8B EC 83 E4 F0 B8` (push ebp; mov ebp,esp; and esp,-16; mov eax,imm) - the aligned-frame +
// __chkstk opener; the imm (frame size) is left out since it can shift build-to-build.
intersectobjline_rva_sane :: proc(session: ^Session) -> bool {
  if session.layout.intersectobjline_rva == 0 || session.ptr_size != 4 {
    return false
  }
  want := [?]byte{0x55, 0x8B, 0xEC, 0x83, 0xE4, 0xF0, 0xB8}
  buf: [7]byte
  n, ok := engine.read_into(session.proc_info.handle, session.proc_info.base + session.layout.intersectobjline_rva, buf[:])
  if !ok || int(n) < len(want) {
    return false
  }
  for b, i in want {
    if buf[i] != b {
      return false
    }
  }
  return true
}

// Call the client's own CWorld::IntersectObjLine(pOut,&v1,&v2,FALSE,bWithTerrain,bWithObject) from an
// injected thread: ground-truth OBB + triangle-mesh line test, the exact routine the game uses. Returns
// blocked=TRUE when the segment v1->v2 hits terrain/object per the flags. ok=false when disabled/unsafe
// (RVA unset or prologue mismatch) or the thread didn't finish. Serialise via exec_mutex. WARNING: runs
// game code that walks the world linkmaps from another thread - the same small main-thread race as the
// settarget/particle injections.
remote_intersect_objline :: proc(session: ^Session, world: uintptr, v1, v2: [3]f32, with_terrain, with_object: bool) -> (blocked: bool, ok: bool) {
  if world == 0 || !intersectobjline_rva_sane(session) {
    return
  }
  handle := session.proc_info.handle
  fn := u32(session.proc_info.base + session.layout.intersectobjline_rva)

  if session.objline_page == 0 {
    page := win.VirtualAllocEx(handle, nil, OBJLINE_PAGE_LEN, win.MEM_COMMIT | win.MEM_RESERVE, win.PAGE_EXECUTE_READWRITE)
    if page == nil {
      fmt.eprintfln("VirtualAllocEx (objline) failed (error %d)", win.GetLastError())
      return
    }
    session.objline_page = uintptr(page)
  }
  page := session.objline_page
  P := u32(page)

  buf: [OBJLINE_PAGE_LEN]byte
  put32_le(buf[OBJLINE_VPOS_OFF:], transmute(u32)v1[0])
  put32_le(buf[OBJLINE_VPOS_OFF + 4:], transmute(u32)v1[1])
  put32_le(buf[OBJLINE_VPOS_OFF + 8:], transmute(u32)v1[2])
  put32_le(buf[OBJLINE_VEND_OFF:], transmute(u32)v2[0])
  put32_le(buf[OBJLINE_VEND_OFF + 4:], transmute(u32)v2[1])
  put32_le(buf[OBJLINE_VEND_OFF + 8:], transmute(u32)v2[2])
  // OBJLINE_RES_OFF stays 0 (buf is zero-initialised) until the shim stores eax.

  // Args are pushed right-to-left; the callee (ret 0x18) cleans its own 6 args, then our `ret 4` cleans
  // the thread's lpParameter. ecx = CWorld* this.
  c := OBJLINE_CODE_OFF
  buf[c] = 0xB9;put32_le(buf[c + 1:], u32(world));c += 5 // mov ecx, world
  buf[c] = 0x6A;buf[c + 1] = with_object ? 1 : 0;c += 2 // push bWithObject
  buf[c] = 0x6A;buf[c + 1] = with_terrain ? 1 : 0;c += 2 // push bWithTerrain
  buf[c] = 0x6A;buf[c + 1] = 0x00;c += 2 // push bSkipTrans = FALSE
  buf[c] = 0x68;put32_le(buf[c + 1:], P + OBJLINE_VEND_OFF);c += 5 // push &vEnd
  buf[c] = 0x68;put32_le(buf[c + 1:], P + OBJLINE_VPOS_OFF);c += 5 // push &vPos
  buf[c] = 0x68;put32_le(buf[c + 1:], P + OBJLINE_POUT_OFF);c += 5 // push pOut
  buf[c] = 0xB8;put32_le(buf[c + 1:], fn);c += 5 // mov eax, IntersectObjLine
  buf[c] = 0xFF;buf[c + 1] = 0xD0;c += 2 // call eax
  buf[c] = 0xA3;put32_le(buf[c + 1:], P + OBJLINE_RES_OFF);c += 5 // mov [result], eax
  buf[c] = 0xC2;buf[c + 1] = 0x04;buf[c + 2] = 0x00 // ret 4

  written: uint
  if win.WriteProcessMemory(handle, rawptr(page), raw_data(buf[:]), OBJLINE_PAGE_LEN, &written) == win.FALSE ||
     written != OBJLINE_PAGE_LEN {
    fmt.eprintfln("WriteProcessMemory (objline) failed (error %d)", win.GetLastError())
    return
  }
  start := transmute(proc "system" (rawptr) -> win.DWORD)rawptr(page + uintptr(OBJLINE_CODE_OFF))
  th := win.CreateRemoteThread(handle, nil, 0, start, nil, 0, nil)
  if th == nil {
    fmt.eprintfln("CreateRemoteThread (objline) failed (error %d)", win.GetLastError())
    return
  }
  wait := win.WaitForSingleObject(th, 5000)
  win.CloseHandle(th)
  if wait != win.WAIT_OBJECT_0 {
    fmt.eprintln("objline thread did not finish in 5s; leaking its page for safety.")
    session.objline_page = 0
    return
  }
  rv, rok := engine.read_value(handle, page + uintptr(OBJLINE_RES_OFF), .U32)
  if !rok {
    return
  }
  blocked = engine.value_as_u64(.U32, rv) != 0
  ok = true
  return
}

// Free the cached IntersectObjLine page (call while attached, handle valid). Idempotent.
remote_free_objline_page :: proc(session: ^Session) {
  if session.objline_page != 0 && session.attached {
    win.VirtualFreeEx(session.proc_info.handle, rawptr(session.objline_page), 0, win.MEM_RELEASE)
  }
  session.objline_page = 0
}

// --- In-world debug markers via the client's own particle system -------------------------------
// CParticleMng layout (from disasm of CParticleMng::CreateParticle, see flyff-particle-draw.md):
//   m_pd3dDevice at g_ParticleMng+0x0, m_Particles[0] at +0x8, sizeof(CParticles)=0x3C, m_bActive +0x2C.
PARTICLE_CPARTICLES_SIZE :: 0x3C
PARTICLE_MPARTICLES_OFF :: 0x8
PARTICLE_BACTIVE_OFF :: 0x2C
PARTICLE_MAX_TYPE :: 32

// True if particle type `ntype` is already initialised in the client (m_bActive != 0). We only ever
// spawn warm types: a COLD type's first CreateParticle does off-thread D3D texture/VB creation, which
// races the render thread far worse than the (already present) linked-list race. Read-only.
particle_type_active :: proc(session: ^Session, ntype: int) -> bool {
  if ntype < 0 || ntype >= PARTICLE_MAX_TYPE || session.layout.particlemng_rva == 0 {
    return false
  }
  addr :=
    session.proc_info.base +
    session.layout.particlemng_rva +
    uintptr(PARTICLE_MPARTICLES_OFF + ntype * PARTICLE_CPARTICLES_SIZE + PARTICLE_BACTIVE_OFF)
  v, ok := engine.read_value(session.proc_info.handle, addr, .U32)
  return ok && engine.value_as_u64(.U32, v) != 0
}

// Cheap validity check for the particle RVAs, run BEFORE any injected CreateParticle call. A game patch
// shifts particlemng_rva / createparticle_rva, and calling a stale createparticle_rva jumps into a wrong
// address = instant client crash (a real incident). A patch moves both together, so we validate the
// cheap, read-only one, particlemng_rva, two ways (a zeroed stale region passes the m_bActive test alone,
// so the device-pointer check is the real guard). Returns false when unconfigured. Fix: findparticle.
particle_rvas_sane :: proc(session: ^Session) -> bool {
  if session.layout.particlemng_rva == 0 || session.layout.createparticle_rva == 0 {
    return false
  }
  handle := session.proc_info.handle
  base := session.proc_info.base
  mod_end := base + uintptr(session.proc_info.module_size)
  // 1. m_pd3dDevice (g_ParticleMng+0) must be a live heap pointer: non-null, outside the module, and
  //    itself pointing at readable memory. A stale/zeroed particlemng reads 0 here - the reliable tell.
  dv, dok := engine.read_value(handle, base + session.layout.particlemng_rva, .U32)
  if !dok {
    return false
  }
  dev := uintptr(engine.value_as_u64(.U32, dv))
  if dev < 0x10000 || (dev >= base && dev < mod_end) {
    return false
  }
  if _, ok := engine.read_value(handle, dev, .U32); !ok {
    return false // the device pointer doesn't resolve -> particlemng_rva is wrong
  }
  // 2. Every particle type's m_bActive must read as a clean 0/1 boolean; anything else = wrong struct.
  for t in 0 ..< PARTICLE_MAX_TYPE {
    v, ok := engine.read_value(
      handle,
      base + session.layout.particlemng_rva + uintptr(PARTICLE_MPARTICLES_OFF + t * PARTICLE_CPARTICLES_SIZE + PARTICLE_BACTIVE_OFF),
      .U32,
    )
    if !ok || engine.value_as_u64(.U32, v) > 1 {
      return false
    }
  }
  return true
}

// Bytes of shim code emitted per particle (see the unrolled block below).
SPAWN_CODE_PER :: 32
// Minimum cached page size, so typical batches reuse the page instead of realloc'ing every refresh.
SPAWN_PAGE_MIN :: 64 * 1024

// Single-colour convenience wrapper: spawn every position as particle type `ntype`.
remote_spawn_particles :: proc(session: ^Session, ntype: int, positions: [][3]f32) -> bool {
  types := make([]int, len(positions), context.temp_allocator)
  for i in 0 ..< len(positions) {
    types[i] = ntype
  }
  return remote_spawn_particles_typed(session, positions, types)
}

// Drop a soft billboard dot of colour types[i] at positions[i] by calling the client's own
// CParticleMng::CreateParticle(type, &vPos, &vVel=0, fGroundY=y) from ONE injected thread (all spawns
// unrolled), so a whole batch - any mix of colours - is a single injection event. Dots fade over ~1s;
// vVel=0 holds them put. The callee folds &g_ParticleMng as an absolute so ecx is a don't-care (set
// anyway, harmless); it cleans its 4 stack args itself (ret 0x10). Caller MUST verify each type is
// warm (particle_type_active) so this never triggers off-thread device init. Serialise via exec_mutex.
// The RWX page is cached on the Session and reused/grown across calls (no per-refresh alloc churn).
// WARNING: mutates the particle linked list the render thread walks each frame - small race window.
remote_spawn_particles_typed :: proc(session: ^Session, positions: [][3]f32, types: []int) -> bool {
  n := len(positions)
  if n == 0 {
    return true
  }
  if len(types) != n {
    return false
  }
  if session.layout.particlemng_rva == 0 || session.layout.createparticle_rva == 0 || session.ptr_size != 4 {
    return false
  }
  handle := session.proc_info.handle
  base := session.proc_info.base
  g_pm := u32(base + session.layout.particlemng_rva)
  fn := u32(base + session.layout.createparticle_rva)

  // Page layout: [vVel(3xf32=0)] [pos array (n * 3xf32)] [code (n * SPAWN_CODE_PER + ret 4)].
  vvel_off := 0
  pos_arr_off := 12
  code_off := pos_arr_off + n * 12
  code_off = (code_off + 3) &~ 3 // 4-byte align the code
  total := uint(code_off + n * SPAWN_CODE_PER + 3)

  // Reuse the cached page if it's big enough; otherwise (re)allocate, keeping a generous minimum.
  if session.spawn_page == 0 || session.spawn_page_size < total {
    if session.spawn_page != 0 {
      win.VirtualFreeEx(handle, rawptr(session.spawn_page), 0, win.MEM_RELEASE)
      session.spawn_page = 0
      session.spawn_page_size = 0
    }
    want := total
    if want < SPAWN_PAGE_MIN {
      want = SPAWN_PAGE_MIN
    }
    page := win.VirtualAllocEx(handle, nil, want, win.MEM_COMMIT | win.MEM_RESERVE, win.PAGE_EXECUTE_READWRITE)
    if page == nil {
      fmt.eprintfln("VirtualAllocEx (particle) failed (error %d)", win.GetLastError())
      return false
    }
    session.spawn_page = uintptr(page)
    session.spawn_page_size = want
  }
  page := session.spawn_page

  buf := make([]byte, total, context.temp_allocator)
  P := u32(page)
  // vVel stays {0,0,0}. Write the position array.
  for pos, i in positions {
    o := pos_arr_off + i * 12
    put32_le(buf[o:], transmute(u32)pos[0])
    put32_le(buf[o + 4:], transmute(u32)pos[1])
    put32_le(buf[o + 8:], transmute(u32)pos[2])
  }
  // Emit one call block per particle. CreateParticle(type, &vPos, &vVel, fGroundY) - cdecl-style args
  // pushed right-to-left; the callee's `ret 0x10` rebalances the stack after each call.
  c := code_off
  for pos, i in positions {
    pos_addr := P + u32(pos_arr_off + i * 12)
    vvel_addr := P + u32(vvel_off)
    ground := transmute(u32)pos[1]
    buf[c] = 0xB9;put32_le(buf[c + 1:], g_pm);c += 5 // mov ecx, g_ParticleMng
    buf[c] = 0x68;put32_le(buf[c + 1:], ground);c += 5 // push fGroundY
    buf[c] = 0x68;put32_le(buf[c + 1:], vvel_addr);c += 5 // push &vVel
    buf[c] = 0x68;put32_le(buf[c + 1:], pos_addr);c += 5 // push &vPos
    buf[c] = 0x68;put32_le(buf[c + 1:], u32(types[i]));c += 5 // push type
    buf[c] = 0xB8;put32_le(buf[c + 1:], fn);c += 5 // mov eax, CreateParticle
    buf[c] = 0xFF;buf[c + 1] = 0xD0;c += 2 // call eax
  }
  buf[c] = 0xC2;buf[c + 1] = 0x04;buf[c + 2] = 0x00 // ret 4 (clean the thread lpParameter)

  written: uint
  if win.WriteProcessMemory(handle, rawptr(page), raw_data(buf), total, &written) == win.FALSE ||
     written != total {
    fmt.eprintfln("WriteProcessMemory (particle) failed (error %d)", win.GetLastError())
    return false
  }

  start := transmute(proc "system" (rawptr) -> win.DWORD)rawptr(page + uintptr(code_off))
  th := win.CreateRemoteThread(handle, nil, 0, start, nil, 0, nil)
  if th == nil {
    fmt.eprintfln("CreateRemoteThread (particle) failed (error %d)", win.GetLastError())
    return false
  }
  wait := win.WaitForSingleObject(th, 5000)
  win.CloseHandle(th)
  if wait != win.WAIT_OBJECT_0 {
    // Thread still running: the page may be executing. Drop our cache ref (leak it) and realloc next.
    fmt.eprintln("particle spawn thread did not finish in 5s; leaking its page for safety.")
    session.spawn_page = 0
    session.spawn_page_size = 0
    return false
  }
  return true
}

// Free the cached particle-spawn page (call while attached, handle valid). Idempotent.
remote_free_spawn_page :: proc(session: ^Session) {
  if session.spawn_page != 0 && session.attached {
    win.VirtualFreeEx(session.proc_info.handle, rawptr(session.spawn_page), 0, win.MEM_RELEASE)
  }
  session.spawn_page = 0
  session.spawn_page_size = 0
}

// Tell the server which mob we're attacking by making the client emit its OWN SendSetTarget - the
// exact call the click path makes (`push 2; push [pObj+0x2F0]; call SendSetTarget`). idTarget = the
// mover's network id at obj+objid_off (0x2F0 in SoM). The client does framing/CRC/g_DPlay itself, so
// the packet is byte-identical to a real click. No-op until sendsettarget_rva/objid_off are set.
notify_server_target :: proc(session: ^Session, obj: uintptr) -> bool {
  if session.layout.sendsettarget_rva == 0 || session.layout.objid_off == 0 {
    return false
  }
  if session.ptr_size != 4 {
    return false // 32-bit Flyff client only
  }
  idv, idok := engine.read_value(session.proc_info.handle, obj + uintptr(session.layout.objid_off), .U32)
  if !idok {
    return false
  }
  objid := u32(engine.value_as_u64(.U32, idv))
  if objid == 0 {
    return false
  }
  return remote_send_settarget(session, objid)
}

// --- Character control: jump via an injected SendActMsg call -------------------------------------
// jump calls a client thiscall member from a CreateRemoteThread'd 32-bit thread, the same mechanism as
// the settarget/objline injections. (moveto is a pure field-write - no injection - since SetDestPos is
// inlined in this build; see move.odin.) See flyff.odin for the RVA/offset config.

ACTMSG_RES_OFF :: 0x00 // u32 result: SendActMsg's int return (1 = message accepted; else a guard code)
ACTMSG_CODE_OFF :: 0x08 // shim code start
ACTMSG_PAGE_LEN :: 0x40

// Guard for an injected client call: RVA set, client 32-bit, and the bytes at base+rva match an expected
// function prologue - so a patch-shifted (stale) RVA refuses instead of jumping into wrong code and
// crashing the client. Same idea as intersectobjline_rva_sane.
rva_prologue_ok :: proc(session: ^Session, rva: uintptr, want: []byte) -> bool {
  if rva == 0 || session.ptr_size != 4 || len(want) == 0 {
    return false
  }
  buf: [16]byte
  if len(want) > len(buf) {
    return false
  }
  n, ok := engine.read_into(session.proc_info.handle, session.proc_info.base + rva, buf[:len(want)])
  if !ok || int(n) < len(want) {
    return false
  }
  for b, i in want {
    if buf[i] != b {
      return false
    }
  }
  return true
}

// CActionMover::SendActMsg opens with a distinctive 7-byte signature: `push ebp; mov ebp,esp;
// test byte [ecx+8],8` (55 8B EC F6 41 08 08). Checking it (not just the generic 55 8B EC) both guards a
// stale RVA and confirms findmove picked the right vtable slot. Adjust these bytes if a patch recompiles it.
SENDACTMSG_SIG := [?]byte{0x55, 0x8B, 0xEC, 0xF6, 0x41, 0x08, 0x08}

sendactmsg_rva_sane :: proc(session: ^Session) -> bool {
  return rva_prologue_ok(session, session.layout.sendactmsg_rva, SENDACTMSG_SIG[:])
}

// Send an act-message to the player by calling the client's own
// CActionMover::SendActMsg(dwMsg, 0,0,0,0) from an injected thread, with ecx = CMover.m_pActMover (the
// real callable body - CMover::SendActMsg is an inline forwarder). Used for jump (dwMsg = jump_msg); the
// in-client guards (grounded / not casting/attacking/sitting / not NOMOVE) run as normal and the handler's
// int return is captured (1 = accepted, else the code for the guard that blocked it). ok=false when
// disabled/unsafe, the player/actmover is unresolved, or the thread didn't finish. Serialise via exec_mutex.
remote_send_actmsg :: proc(session: ^Session, msg: u32) -> (ret: i32, ok: bool) {
  if !sendactmsg_rva_sane(session) {
    return
  }
  handle := session.proc_info.handle
  base := session.proc_info.base
  player := read_ptr_at(handle, base + session.layout.player_rva, engine.Value_Type.U32)
  if player == 0 {
    return
  }
  actmover := read_ptr_at(handle, player + uintptr(session.layout.actmover_off), engine.Value_Type.U32)
  if actmover == 0 {
    return
  }
  fn := u32(base + session.layout.sendactmsg_rva)

  if session.actmsg_page == 0 {
    page := win.VirtualAllocEx(handle, nil, ACTMSG_PAGE_LEN, win.MEM_COMMIT | win.MEM_RESERVE, win.PAGE_EXECUTE_READWRITE)
    if page == nil {
      fmt.eprintfln("VirtualAllocEx (actmsg) failed (error %d)", win.GetLastError())
      return
    }
    session.actmsg_page = uintptr(page)
  }
  page := session.actmsg_page
  P := u32(page)

  buf: [ACTMSG_PAGE_LEN]byte
  // ACTMSG_RES_OFF stays 0 (buf is zero-initialised) until the shim stores eax.
  // thiscall: ecx = m_pActMover (CActionMover*); CActionMover::SendActMsg takes SIX stack args
  // (dwMsg + nParam1..nParam5) and cleans them itself (ret 0x18); then our `ret 4` cleans the injected
  // thread's lpParameter. Args pushed right-to-left, so dwMsg is pushed last.
  c := ACTMSG_CODE_OFF
  buf[c] = 0xB9;put32_le(buf[c + 1:], u32(actmover));c += 5 // mov ecx, m_pActMover
  buf[c] = 0x6A;buf[c + 1] = 0x00;c += 2 // push 0  (nParam5)
  buf[c] = 0x6A;buf[c + 1] = 0x00;c += 2 // push 0  (nParam4)
  buf[c] = 0x6A;buf[c + 1] = 0x00;c += 2 // push 0  (nParam3)
  buf[c] = 0x6A;buf[c + 1] = 0x00;c += 2 // push 0  (nParam2)
  buf[c] = 0x6A;buf[c + 1] = 0x00;c += 2 // push 0  (nParam1)
  buf[c] = 0x68;put32_le(buf[c + 1:], msg);c += 5 // push dwMsg
  buf[c] = 0xB8;put32_le(buf[c + 1:], fn);c += 5 // mov eax, SendActMsg
  buf[c] = 0xFF;buf[c + 1] = 0xD0;c += 2 // call eax
  buf[c] = 0xA3;put32_le(buf[c + 1:], P + ACTMSG_RES_OFF);c += 5 // mov [result], eax
  buf[c] = 0xC2;buf[c + 1] = 0x04;buf[c + 2] = 0x00 // ret 4

  written: uint
  if win.WriteProcessMemory(handle, rawptr(page), raw_data(buf[:]), ACTMSG_PAGE_LEN, &written) == win.FALSE ||
     written != ACTMSG_PAGE_LEN {
    fmt.eprintfln("WriteProcessMemory (actmsg) failed (error %d)", win.GetLastError())
    return
  }
  start := transmute(proc "system" (rawptr) -> win.DWORD)rawptr(page + uintptr(ACTMSG_CODE_OFF))
  th := win.CreateRemoteThread(handle, nil, 0, start, nil, 0, nil)
  if th == nil {
    fmt.eprintfln("CreateRemoteThread (actmsg) failed (error %d)", win.GetLastError())
    return
  }
  wait := win.WaitForSingleObject(th, 5000)
  win.CloseHandle(th)
  if wait != win.WAIT_OBJECT_0 {
    fmt.eprintln("actmsg thread did not finish in 5s; leaking its page for safety.")
    session.actmsg_page = 0
    return
  }
  rv, rok := engine.read_value(handle, page + uintptr(ACTMSG_RES_OFF), .U32)
  if !rok {
    return
  }
  ret = i32(u32(engine.value_as_u64(.U32, rv)))
  ok = true
  return
}

// Free the cached actmsg page (call while attached, handle valid). Idempotent.
remote_free_actmsg_page :: proc(session: ^Session) {
  if session.actmsg_page != 0 && session.attached {
    win.VirtualFreeEx(session.proc_info.handle, rawptr(session.actmsg_page), 0, win.MEM_RELEASE)
  }
  session.actmsg_page = 0
}

// --- moveto server-sync: flush the destpos to the server via g_DPlay.SendSnapshot(TRUE) --------------
DPLAY_PAGE_LEN :: 0x40

// SendSnapshot's prologue (push ebp; mov ebp,esp) - checked before the call so a stale RVA no-ops.
sendsnapshot_rva_sane :: proc(session: ^Session) -> bool {
  want := [?]byte{0x55, 0x8B, 0xEC}
  return rva_prologue_ok(session, session.layout.sendsnapshot_rva, want[:])
}

// Inject g_DPlay.SendSnapshot(TRUE) so the destpos moveto wrote into m_ss.playerdestpos is broadcast to
// the server as SNAPSHOTTYPE_DESTPOS - the immediate flush a ground click does (the client's own periodic
// snapshot won't push an externally-set fValid). thiscall: ecx=&g_DPlay (the body folds g_DPlay absolute,
// so ecx is belt-and-suspenders), 1 arg (fUnconditional=TRUE), callee ret 4; our ret 4 cleans lpParameter.
// ok=false when disabled/unsafe or the thread didn't finish. Serialise via exec_mutex.
remote_send_snapshot :: proc(session: ^Session) -> bool {
  if !sendsnapshot_rva_sane(session) || session.layout.gdplay_rva == 0 {
    return false
  }
  handle := session.proc_info.handle
  base := session.proc_info.base
  gd := u32(base + session.layout.gdplay_rva)
  fn := u32(base + session.layout.sendsnapshot_rva)

  if session.dplay_page == 0 {
    page := win.VirtualAllocEx(handle, nil, DPLAY_PAGE_LEN, win.MEM_COMMIT | win.MEM_RESERVE, win.PAGE_EXECUTE_READWRITE)
    if page == nil {
      fmt.eprintfln("VirtualAllocEx (snapshot) failed (error %d)", win.GetLastError())
      return false
    }
    session.dplay_page = uintptr(page)
  }
  page := session.dplay_page

  buf: [DPLAY_PAGE_LEN]byte
  c := 0
  buf[c] = 0xB9;put32_le(buf[c + 1:], gd);c += 5 // mov ecx, g_DPlay
  buf[c] = 0x6A;buf[c + 1] = 0x01;c += 2 // push 1  (fUnconditional = TRUE)
  buf[c] = 0xB8;put32_le(buf[c + 1:], fn);c += 5 // mov eax, SendSnapshot
  buf[c] = 0xFF;buf[c + 1] = 0xD0;c += 2 // call eax
  buf[c] = 0xC2;buf[c + 1] = 0x04;buf[c + 2] = 0x00 // ret 4

  written: uint
  if win.WriteProcessMemory(handle, rawptr(page), raw_data(buf[:]), DPLAY_PAGE_LEN, &written) == win.FALSE ||
     written != DPLAY_PAGE_LEN {
    fmt.eprintfln("WriteProcessMemory (snapshot) failed (error %d)", win.GetLastError())
    return false
  }
  start := transmute(proc "system" (rawptr) -> win.DWORD)rawptr(page)
  th := win.CreateRemoteThread(handle, nil, 0, start, nil, 0, nil)
  if th == nil {
    fmt.eprintfln("CreateRemoteThread (snapshot) failed (error %d)", win.GetLastError())
    return false
  }
  wait := win.WaitForSingleObject(th, 5000)
  win.CloseHandle(th)
  if wait != win.WAIT_OBJECT_0 {
    fmt.eprintln("snapshot thread did not finish in 5s; leaking its page for safety.")
    session.dplay_page = 0
    return false
  }
  return true
}

// SendPlayerMoved's prologue (push ebp; mov ebp,esp) - checked before the call so a stale RVA no-ops.
sendplayermoved_rva_sane :: proc(session: ^Session) -> bool {
  want := [?]byte{0x55, 0x8B, 0xEC}
  return rva_prologue_ok(session, session.layout.sendplayermoved_rva, want[:])
}

// jump SERVER-SYNC: inject the client's own local-player state sender (SendPlayerMoved-style) so the jump
// STATE that SendActMsg set locally is broadcast - otherwise other clients don't see the jump. thiscall:
// ecx=&g_DPlay, 1 arg = the player CMover* (the callee bails unless it == g_pPlayer), callee ret 4; our
// ret 4 cleans lpParameter. Reuses dplay_page (jump/moveto never overlap). ok=false when disabled/unsafe.
remote_send_playermoved :: proc(session: ^Session) -> bool {
  if !sendplayermoved_rva_sane(session) || session.layout.gdplay_rva == 0 {
    return false
  }
  handle := session.proc_info.handle
  base := session.proc_info.base
  player := read_ptr_at(handle, base + session.layout.player_rva, engine.Value_Type.U32)
  if player == 0 {
    return false
  }
  gd := u32(base + session.layout.gdplay_rva)
  fn := u32(base + session.layout.sendplayermoved_rva)

  if session.dplay_page == 0 {
    page := win.VirtualAllocEx(handle, nil, DPLAY_PAGE_LEN, win.MEM_COMMIT | win.MEM_RESERVE, win.PAGE_EXECUTE_READWRITE)
    if page == nil {
      fmt.eprintfln("VirtualAllocEx (playermoved) failed (error %d)", win.GetLastError())
      return false
    }
    session.dplay_page = uintptr(page)
  }
  page := session.dplay_page

  buf: [DPLAY_PAGE_LEN]byte
  c := 0
  buf[c] = 0xB9;put32_le(buf[c + 1:], gd);c += 5 // mov ecx, g_DPlay
  buf[c] = 0x68;put32_le(buf[c + 1:], u32(player));c += 5 // push player (CMover*)
  buf[c] = 0xB8;put32_le(buf[c + 1:], fn);c += 5 // mov eax, SendPlayerMoved
  buf[c] = 0xFF;buf[c + 1] = 0xD0;c += 2 // call eax
  buf[c] = 0xC2;buf[c + 1] = 0x04;buf[c + 2] = 0x00 // ret 4

  written: uint
  if win.WriteProcessMemory(handle, rawptr(page), raw_data(buf[:]), DPLAY_PAGE_LEN, &written) == win.FALSE ||
     written != DPLAY_PAGE_LEN {
    fmt.eprintfln("WriteProcessMemory (playermoved) failed (error %d)", win.GetLastError())
    return false
  }
  start := transmute(proc "system" (rawptr) -> win.DWORD)rawptr(page)
  th := win.CreateRemoteThread(handle, nil, 0, start, nil, 0, nil)
  if th == nil {
    fmt.eprintfln("CreateRemoteThread (playermoved) failed (error %d)", win.GetLastError())
    return false
  }
  wait := win.WaitForSingleObject(th, 5000)
  win.CloseHandle(th)
  if wait != win.WAIT_OBJECT_0 {
    fmt.eprintln("playermoved thread did not finish in 5s; leaking its page for safety.")
    session.dplay_page = 0
    return false
  }
  return true
}

// Free the cached g_DPlay-call page (call while attached, handle valid). Idempotent.
remote_free_dplay_page :: proc(session: ^Session) {
  if session.dplay_page != 0 && session.attached {
    win.VirtualFreeEx(session.proc_info.handle, rawptr(session.dplay_page), 0, win.MEM_RELEASE)
  }
  session.dplay_page = 0
}

// --- UI: synthesize a button press without the mouse -------------------------------------------
// A real press fires TWO calls on the control's PARENT, and which one a window listens on varies -
// CWndButton::OnLButtonUp does OnChildNotify(WNM_CLICKED, id, pButton) (WndControl.cpp:855), while
// CWndBase::DefWindowProc on WM_LBUTTONUP does OnCommand(id, WM_LBUTTONUP, pButton) (WndBase.cpp:1412).
// The NPC mover menu is an OnCommand listener; plenty of dialogs are OnChildNotify listeners. So both
// go in ONE shim, in the client's own order: one injected thread per press, and the result is
// indistinguishable from a real click.
//
// Both are virtual on CWndBase, so the slot indices are fixed for every subclass - including the
// server-custom windows we have no source for. findwnd derives the indices; nothing here assumes them.
//
// WHY THIS DOES NOT USE CreateRemoteThread LIKE EVERY OTHER SHIM IN THIS FILE. It used to, and it took
// the client down - measured 2026-08-12: the press did its job (the NPC's custom window opened, fully
// built) and the client died a moment later. The reason is structural, not timing:
//
//   - Opening a window runs CWndBase::MakeVertexBuffer, which does m_pVB->Lock() / Unlock() on a D3D9
//     vertex buffer (WndBase.cpp:743-773). Any window Create / Move / SetWndRect reaches it.
//   - This client creates its device WITHOUT D3DCREATE_MULTITHREADED - behaviorFlags is only ever one
//     of SOFTWARE / MIXED / HARDWARE_VERTEXPROCESSING (+PUREDEVICE), d3dapp.cpp:995-1005 - so the
//     device has no internal locking at all.
//
// So our thread touched device resources while the render thread drew with them. Calling it less often
// does not fix that. This is also exactly why every OTHER injection here has been stable: SendActMsg,
// SetTarget and SendSnapshot touch game state and the network, never the UI. That is the line -
// injected threads are fine for state, never for anything that draws.
//
// So the press goes through the main-thread trampoline further down instead.

// Is this window's class actually listening on `slot`, or is it still the inherited `return TRUE` stub?
@(private = "file")
wnd_slot_is_stub :: proc(session: ^Session, window: uintptr, slot: i64) -> bool {
  handle := session.proc_info.handle
  vtable := read_ptr_at(handle, window, engine.Value_Type.U32)
  if vtable == 0 {
    return true
  }
  fn := read_ptr_at(handle, vtable + uintptr(slot * 4), engine.Value_Type.U32)
  code: [8]byte
  if _, ok := engine.read_into(handle, fn, code[:]); !ok {
    return true
  }
  return code == WND_NOTIFY_STUB
}

// Every read-only guard a call into the client's UI has to pass: the opt-in, the pinned slots, and a
// parent that is still a live window. Separate from remote_wnd_arm below so that a caller which is
// going to refuse anyway (because the parent listens on neither channel) refuses BEFORE anything is
// written to the client. `what` names the caller in the messages.
@(private = "file")
remote_wnd_allowed :: proc(session: ^Session, parent: uintptr, what: string) -> bool {
  if !session.wnd_press_on {
    fmt.eprintln("driving the client's UI is OFF (default). It works by hooking ONE vtable slot on a live")
    fmt.eprintln("window so the call runs on the client's own main thread - the image is never written to,")
    fmt.eprintln("but a running object is, and that is your call to make. `wndpress on` for this session.")
    fmt.eprintln("Reading the tree (tree/find/info/watch, and `wnd menu` with no id) never writes anything.")
    return false
  }
  L := session.layout
  if L.wnd_notify_slot == 0 || L.wnd_command_slot == 0 {
    fmt.eprintfln("%s: the notify vtable slots are not pinned - run `findwnd`.", what)
    return false
  }
  if parent < 0x10000 {
    fmt.eprintfln("%s: the control has no parent to notify.", what)
    return false
  }
  // The parent must still be a live window with an in-image vtable. A pointer to a freed window is
  // the dangerous failure here, so this is checked at call time rather than at resolve time.
  vtable := read_ptr_at(session.proc_info.handle, parent, engine.Value_Type.U32)
  base := session.proc_info.base
  if !in_module_range(vtable, base, base + uintptr(session.proc_info.module_size)) {
    fmt.eprintfln("%s: parent 0x%X has no module vtable (freed or stale) - re-run `wnd tree`.", what, parent)
    return false
  }
  return true
}

// Put the main-thread hook in place. Everything after this runs on the CLIENT's main thread.
// CALL_CHILD_WND dispatches the frame slot on every window in the tree, so ANY window can carry the
// hook - and it deliberately is not the parent being notified, which can be a dialog that the call
// itself closes.
//
// PAIR EVERY ARM WITH A DISARM (remote_wnd_disarm below). The hook used to be installed on the first
// press and left in place for the rest of the session, which made "the host window is destroyed" a
// session-long hazard rather than a momentary one - and this server destroys top-level windows around
// NPC dialogs, exactly when presses are happening. Keeping it armed only for the call itself does not
// make the host choice unimportant (see wnd_trampoline_host), it makes the exposure milliseconds
// instead of minutes.
@(private = "file")
remote_wnd_arm :: proc(session: ^Session) -> bool {
  if session.layout.wnd_frame_slot == 0 {
    fmt.eprintln("no per-frame vtable slot is pinned, so there is nowhere safe to make this call.")
    fmt.eprintln("Run `wndprobe` once - it measures which slot the client calls per frame and saves it.")
    return false
  }
  host, host_ok := wnd_trampoline_host(session)
  if !host_ok {
    fmt.eprintln("the root window has no top-level child to host the hook - is the UI up?")
    return false
  }
  return remote_wnd_trampoline_install(session, host, session.layout.wnd_frame_slot)
}

// Take the hook back off as soon as the call has been made.
//
// Safe to do the instant remote_wnd_main_thread_call returns, even though the client may still be
// executing inside the stub: the stub tailcalls the original and never re-reads the vptr, and the page
// it lives on is deliberately never freed. So restoring the pointer cannot pull the ground out from
// under a call in flight - it only stops the NEXT frame from coming through us.
@(private = "file")
remote_wnd_disarm :: proc(session: ^Session) {
  remote_wnd_trampoline_uninstall(session)
}

// Fire ONE OnChildNotify on `parent` with a message and pLResult of the caller's choosing. This is the
// general form of the press's notify half: a button press is (WNM_CLICKED, the control), a list-row
// selection is (WNM_SELCHANGE, the item that was selected). The transport is identical, and the parent
// is what reads the child's state back either way.
remote_wnd_notify :: proc(
  session: ^Session,
  parent: uintptr,
  message: u32,
  id: u32,
  lresult: uintptr,
  what: string,
) -> bool {
  if !remote_wnd_allowed(session, parent, what) {
    return false
  }
  slot := session.layout.wnd_notify_slot
  if wnd_slot_is_stub(session, parent, slot) {
    fmt.eprintfln("%s: parent 0x%X does not implement OnChildNotify, so it would never", what, parent)
    fmt.eprintln("  see this - nothing was sent. `wnd info` on the control shows both notify slots.")
    return false
  }
  if !remote_wnd_arm(session) {
    return false
  }
  defer remote_wnd_disarm(session)
  return remote_wnd_main_thread_call(session, parent, message, id, u32(lresult), slot)
}

// Deliver a left-button-down TO A CONTROL ITSELF, with a point we choose.
//
// Unlike a press, this is not a synthesized notification to a parent - it is the control's own
// OnLButtonDown, which is where a class that owns a complex selection keeps the code that sets it.
// That matters for CWndItemCtrl, whose selection is a CDWordArray it allocates: there is no field to
// write, but its own handler will do the whole job (see wnd_item_select_row).
//
// On x86 thiscall the arguments land exactly as the shim already passes them: `this` in ecx, then
// nFlags and the two halves of the by-value CPoint as three consecutive dwords. So no new transport is
// needed, only a different slot. nFlags is passed as 0 - CWndItemCtrl never reads it, and a modifier
// state we did not mean would change what a click does.
remote_wnd_mouse_button :: proc(session: ^Session, control: uintptr, x, y: i32, slot: i64, what: string) -> bool {
  if !remote_wnd_allowed(session, control, what) {
    return false
  }
  if session.layout.wnd_frame_slot == 0 {
    fmt.eprintln("no per-frame vtable slot is pinned - run `wndprobe` once.")
    return false
  }
  if !remote_wnd_arm(session) {
    return false
  }
  defer remote_wnd_disarm(session)
  return remote_wnd_main_thread_call(session, control, 0, u32(x), u32(y), slot)
}

// A WHOLE click: down, then up, at the same point - because half a click leaves state behind.
// CWndItemCtrl::OnLButtonDown sets m_bDrag on every successful pick and only OnLButtonUp clears it,
// so a down on its own hands the client back in a state no real mouse can produce. If the up fails
// after the down landed, that is said out loud rather than returned as a quiet false: the selection
// did happen, and the drag flag is the thing the caller now has to care about.
remote_wnd_mouse_click :: proc(session: ^Session, control: uintptr, x, y: i32, what: string) -> bool {
  if !remote_wnd_mouse_button(session, control, x, y, WND_LBUTTONDOWN_SLOT, what) {
    return false
  }
  if !remote_wnd_mouse_button(session, control, x, y, WND_LBUTTONUP_SLOT, what) {
    fmt.eprintln("  the button-DOWN landed but the button-UP did not.")
    fmt.eprintln("  The client may still think a drag is in progress - click once in its window to settle it.")
    return false
  }
  return true
}

remote_wnd_press :: proc(session: ^Session, parent, control: uintptr, id: u32, notify, command: bool) -> bool {
  if !remote_wnd_allowed(session, parent, "wnd click") {
    return false
  }
  if control < 0x10000 {
    fmt.eprintln("wnd click: the control has no parent to notify.")
    return false
  }
  L := session.layout
  do_notify := notify && !wnd_slot_is_stub(session, parent, L.wnd_notify_slot)
  do_command := command && !wnd_slot_is_stub(session, parent, L.wnd_command_slot)
  if !do_notify && !do_command {
    fmt.eprintfln("wnd click: parent 0x%X implements neither OnChildNotify nor OnCommand -", parent)
    fmt.eprintln("  pressing it would do nothing, so nothing was sent. `wnd info` shows both slots.")
    return false
  }
  // ONE CHANNEL WHEN BOTH EXIST, AND IT COST TWO CLIENTS TO LEARN WHY.
  //
  // A real click runs both notifications inside ONE DefWindowProc, in a single frame: CWndButton::
  // OnLButtonUp calls the parent's OnChildNotify, and DefWindowProc then calls OnCommand right after
  // it (WndBase.cpp:1409-1412). We cannot do that. remote_wnd_main_thread_call queues a request and
  // waits for the hooked per-frame slot to run it, so our two calls land on DIFFERENT FRAMES.
  //
  // For any button that destroys its own window - a confirm - the gap is fatal. Frame N runs the
  // handler, which does the work and tears the dialog down. Frame N+1 then calls OnCommand on freed
  // memory. Measured twice on CWndRarityMultiExtraction ("Fast Weapon Dust"): all four replay steps
  // ran, the dialog closed, the client died a moment later, and its log ends on a flood of
  // "GetDlgItem : nID=889 not Found." - a window being driven after its contents were gone. The
  // buttons that destroy nothing ("From bags") took the same double-send without complaint.
  //
  // So when the parent answers on both, send only OnChildNotify: it is the one CWndButton itself
  // raises, and it runs FIRST in the real order. OnCommand stays the fallback for a parent that
  // implements only that - which is exactly the NPC mover menu, and `wnd menu` asks for it by name.
  // The cost of being wrong this way is a press that does nothing, and --command-only says otherwise.
  if do_notify && do_command {
    do_command = false
  }
  if !remote_wnd_arm(session) {
    return false
  }
  // Both channels are one press, so they share one arm/disarm rather than re-hooking between them.
  defer remote_wnd_disarm(session)
  if do_notify {
    // OnChildNotify(message = WNM_CLICKED, nID = id, pLResult = the control)
    if !remote_wnd_main_thread_call(session, parent, WNM_CLICKED, id, u32(control), L.wnd_notify_slot) {
      return false
    }
  }
  if do_command {
    // OnCommand(nID = id, dwMessage = WM_LBUTTONUP, pWndBase = the control)
    if !remote_wnd_main_thread_call(session, parent, id, WM_LBUTTONUP, u32(control), L.wnd_command_slot) {
      return false
    }
  }
  return true
}

// ============================================================================
// The main-thread trampoline
// ============================================================================
//
// The fix for the crash above: stop calling UI code on our own thread and get the CLIENT's main thread
// to make the call for us, at a point of its own choosing.
//
// There is no channel for that in the client as shipped - CNeuzApp::MsgProc only handles WM_KEYDOWN and
// WM_CLOSE, and CWndBase::PostMessage's queue nodes are safe_delete'd by the drain, so they would have
// to come from the client's own heap. So we make one: hook a single vtable slot that the main thread
// calls every frame, and have the hook run whatever we have queued.
//
// The hook does NOT touch the image. We copy the class vtable into our own page, redirect one slot in
// the COPY, and write the copy's address into the object's vptr field - one aligned 4-byte write, in
// the heap. Nothing in .text or .rdata changes, so an image checksum still passes.
//
//   object +0x00  vptr ------> [our page]  -0x04 RTTI locator (copied: dynamic_cast/typeid read it)
//                                          +0x00 slot 0 ... unchanged ...
//                                          +N*4  slot N   -> our stub
//                                          ...   unchanged ...
//
// The stub is entered as the original method, checks a request flag, makes the queued call if one is
// pending, then TAILCALLS the original through the untouched vtable - so the client's own behaviour is
// bit-identical whether or not anything is queued.
//
// WHICH slot is measured, never guessed: `wndprobe` installs a counting stub on every slot for a few
// hundred milliseconds and reports which ones actually fire per frame. CWndBase::Process is the
// expected answer (CALL_CHILD_WND at WndBase.cpp:12 dispatches it through a CWndBase*, once per frame
// per window), but the probe confirms the property we need rather than trusting a header.
//
// The page is NEVER freed. The client can be executing inside a stub at any instant, and leaving it
// mapped means a memscan that dies without uninstalling still leaves a working client.

WND_TRAMPOLINE_PAGE_LEN :: 0x1000
WND_VTABLE_COPY_SLOTS :: 256 // generous - the copy must cover every slot the class can dispatch

// Control block, at the head of the page.
TRAMPOLINE_REQUEST :: 0x00 // 0 = idle, 1 = a call is queued. Written LAST, so the stub never sees half a request.
TRAMPOLINE_THIS :: 0x04
TRAMPOLINE_ARG1 :: 0x08
TRAMPOLINE_ARG2 :: 0x0C
TRAMPOLINE_ARG3 :: 0x10
TRAMPOLINE_SLOT_BYTES :: 0x14 // the callee's slot index * 4
TRAMPOLINE_DONE :: 0x18 // bumped after each completed call - how we know it ran
TRAMPOLINE_COUNTERS :: 0x40 // WND_VTABLE_SLOTS u32 hit counters (probe only)
TRAMPOLINE_ACTION :: 0x180 // the action stub
TRAMPOLINE_PROBES :: 0x200 // WND_VTABLE_SLOTS probe stubs, 12 bytes each
TRAMPOLINE_PROBE_STUB :: 12
TRAMPOLINE_VTABLE :: 0x600 // RTTI locator lands here; slot 0 at +4

// Package-level, unlike its neighbours: `wnd select` writes a control's selection fields with it, and a
// 4-byte aligned poke is a primitive rather than anything to do with remote calls.
write_u32_at :: proc(handle: win.HANDLE, addr: uintptr, v: u32) -> bool {
  b: [4]byte
  put32_le(b[:], v)
  written: uint
  return win.WriteProcessMemory(handle, rawptr(addr), raw_data(b[:]), 4, &written) != win.FALSE && written == 4
}

@(private = "file")
write_bytes_at :: proc(handle: win.HANDLE, addr: uintptr, b: []byte) -> bool {
  written: uint
  return(
    win.WriteProcessMemory(handle, rawptr(addr), raw_data(b), uint(len(b)), &written) != win.FALSE &&
    written == uint(len(b)) \
  )
}

// One probe stub: bump a counter, then jump through the UNTOUCHED original vtable. `inc [mem]` clobbers
// only EFLAGS, which nothing carries across a call, so this is register-transparent - the hooked method
// cannot tell it ran.
@(private = "file")
emit_probe_stub :: proc(buf: []byte, at: int, counter, original_slot: u32) -> int {
  c := at
  buf[c] = 0xFF;buf[c + 1] = 0x05;put32_le(buf[c + 2:], counter);c += 6 // inc dword [counter]
  buf[c] = 0xFF;buf[c + 1] = 0x25;put32_le(buf[c + 2:], original_slot);c += 6 // jmp dword [orig vtable slot]
  return c
}

// The action stub. Entered as the hooked method, so it must leave every register and the stack exactly
// as it found them before tailcalling the original.
@(private = "file")
emit_action_stub :: proc(buf: []byte, at: int, page, original_slot: u32) -> int {
  c := at
  buf[c] = 0x60;c += 1 // pushad
  buf[c] = 0x9C;c += 1 // pushfd
  buf[c] = 0xA1;put32_le(buf[c + 1:], page + TRAMPOLINE_REQUEST);c += 5 // mov eax, [request]
  buf[c] = 0x85;buf[c + 1] = 0xC0;c += 2 // test eax, eax
  jump_at := c
  buf[c] = 0x74;buf[c + 1] = 0;c += 2 // jz skip (patched once the body length is known)

  // Clear the request BEFORE making the call. If the call faults, it faults once - a stub that cleared
  // afterwards would re-run the same crashing call every single frame.
  buf[c] = 0xC7;buf[c + 1] = 0x05;put32_le(buf[c + 2:], page + TRAMPOLINE_REQUEST);put32_le(buf[c + 6:], 0);c += 10
  buf[c] = 0x8B;buf[c + 1] = 0x0D;put32_le(buf[c + 2:], page + TRAMPOLINE_THIS);c += 6 // mov ecx, [this]
  for arg in ([3]u32{TRAMPOLINE_ARG3, TRAMPOLINE_ARG2, TRAMPOLINE_ARG1}) { // right-to-left
    buf[c] = 0xFF;buf[c + 1] = 0x35;put32_le(buf[c + 2:], page + arg);c += 6 // push dword [arg]
  }
  buf[c] = 0x8B;buf[c + 1] = 0x01;c += 2 // mov eax, [ecx]  (the callee's vtable)
  buf[c] = 0x03;buf[c + 1] = 0x05;put32_le(buf[c + 2:], page + TRAMPOLINE_SLOT_BYTES);c += 6 // add eax, [slot*4]
  buf[c] = 0xFF;buf[c + 1] = 0x10;c += 2 // call dword [eax]
  buf[c] = 0xFF;buf[c + 1] = 0x05;put32_le(buf[c + 2:], page + TRAMPOLINE_DONE);c += 6 // inc dword [done]

  buf[jump_at + 1] = byte(c - (jump_at + 2)) // skip:
  buf[c] = 0x9D;c += 1 // popfd
  buf[c] = 0x61;c += 1 // popad  (restores ecx = the hooked object, for the tailcall)
  buf[c] = 0xFF;buf[c + 1] = 0x25;put32_le(buf[c + 2:], original_slot);c += 6 // jmp dword [orig vtable slot]
  return c
}

@(private = "file")
trampoline_page :: proc(session: ^Session) -> (uintptr, bool) {
  if session.wnd_trampoline_page != 0 {
    return session.wnd_trampoline_page, true
  }
  page := win.VirtualAllocEx(
    session.proc_info.handle,
    nil,
    WND_TRAMPOLINE_PAGE_LEN,
    win.MEM_COMMIT | win.MEM_RESERVE,
    win.PAGE_EXECUTE_READWRITE,
  )
  if page == nil {
    fmt.eprintfln("VirtualAllocEx (wnd trampoline) failed (error %d)", win.GetLastError())
    return 0, false
  }
  session.wnd_trampoline_page = uintptr(page)
  return session.wnd_trampoline_page, true
}

// Stage the page for `window`: zero the control block, copy the class vtable in, and emit stubs. Does
// NOT arm anything - the vptr write is separate and is the only step that changes the client.
@(private = "file")
trampoline_stage :: proc(
  session: ^Session,
  window: uintptr,
  probe: bool,
  hook_slot: i64,
) -> (
  page: uintptr,
  original_vtable: uintptr,
  ok: bool,
) {
  handle := session.proc_info.handle
  base := session.proc_info.base
  mod_end := base + uintptr(session.proc_info.module_size)

  original_vtable = read_ptr_at(handle, window, engine.Value_Type.U32)
  if !in_module_range(original_vtable, base, mod_end) {
    fmt.eprintfln("0x%X has no module vtable - it is not a live window.", window)
    return
  }
  page = trampoline_page(session) or_return

  // The RTTI Complete Object Locator lives at vtable[-1]; dynamic_cast and typeid read it, so it has to
  // come along or a cast on this object would read our stub bytes as a type descriptor.
  // read_into_partial, not _tail: we want the valid PREFIX starting at the RTTI locator, and its return
  // is a byte count (the _tail variant returns the index where a valid tail begins, where 0 means the
  // whole range was fine - the opposite reading).
  //
  // A short read here is SAFE, not a truncation: it only stops at an unmapped page, and a vtable cannot
  // extend into memory the client itself could not dispatch through. So whatever we get always covers
  // the whole real table, and the slots past it are dead either way.
  span := make([]byte, 4 + WND_VTABLE_COPY_SLOTS * 4, context.temp_allocator)
  got := engine.read_into_partial(handle, original_vtable - 4, span)
  if got < 4 + uint(WND_VTABLE_SLOTS) * 4 {
    fmt.eprintfln("could only read %d bytes of the vtable at 0x%X - refusing to copy a partial one.", got, original_vtable)
    return
  }

  buf: [WND_TRAMPOLINE_PAGE_LEN]byte // zeroed: clears the control block and every counter
  copy(buf[TRAMPOLINE_VTABLE:], span[:got])

  if probe {
    for slot in 0 ..< WND_VTABLE_SLOTS {
      at := TRAMPOLINE_PROBES + slot * TRAMPOLINE_PROBE_STUB
      emit_probe_stub(
        buf[:],
        at,
        u32(page + TRAMPOLINE_COUNTERS + uintptr(slot * 4)),
        u32(original_vtable + uintptr(slot * 4)),
      )
      put32_le(buf[TRAMPOLINE_VTABLE + 4 + slot * 4:], u32(page + uintptr(at)))
    }
  } else {
    emit_action_stub(buf[:], TRAMPOLINE_ACTION, u32(page), u32(original_vtable + uintptr(hook_slot * 4)))
    put32_le(buf[TRAMPOLINE_VTABLE + 4 + int(hook_slot) * 4:], u32(page + TRAMPOLINE_ACTION))
  }
  if !write_bytes_at(handle, page, buf[:]) {
    fmt.eprintfln("WriteProcessMemory (wnd trampoline page) failed (error %d)", win.GetLastError())
    return
  }
  ok = true
  return
}

// Where slot 0 of our copied vtable lives inside the client.
@(private = "file")
trampoline_copied_vtable :: proc(page: uintptr) -> uintptr {
  return page + TRAMPOLINE_VTABLE + 4
}

// Arm the hook: point the object's vptr at our copy. One aligned 4-byte write - the client either sees
// the old table or the new one, never a mixture.
@(private = "file")
trampoline_arm :: proc(session: ^Session, window: uintptr, page: uintptr) -> bool {
  return write_u32_at(session.proc_info.handle, window, u32(trampoline_copied_vtable(page)))
}

// Install the trampoline on `window`, hooking `slot`. Idempotent for the same window+slot.
remote_wnd_trampoline_install :: proc(session: ^Session, window: uintptr, slot: i64) -> bool {
  if session.wnd_trampoline_window == window {
    return true
  }
  if session.wnd_trampoline_window != 0 {
    remote_wnd_trampoline_uninstall(session)
  }
  if slot <= 0 || slot >= WND_VTABLE_SLOTS {
    fmt.eprintln("no per-frame vtable slot is pinned - run `wndprobe`.")
    return false
  }
  page, original_vtable, ok := trampoline_stage(session, window, false, slot)
  if !ok {
    return false
  }
  if !trampoline_arm(session, window, page) {
    fmt.eprintfln("could not write the vptr of 0x%X (error %d)", window, win.GetLastError())
    return false
  }
  session.wnd_trampoline_window = window
  session.wnd_trampoline_vtable = original_vtable
  return true
}

// Restore the hooked object's own vtable. The PAGE is deliberately kept mapped forever - the client may
// be inside a stub right now, and a freed page would be an instant crash.
remote_wnd_trampoline_uninstall :: proc(session: ^Session) {
  if session.wnd_trampoline_window == 0 {
    return
  }
  if session.attached && session.wnd_trampoline_vtable != 0 {
    // Only restore if the object still carries OUR vtable. If the window was destroyed and its memory
    // recycled, that slot now belongs to something else, and writing a stale vtable pointer into an
    // unrelated object is far worse than leaving the hook in place.
    handle := session.proc_info.handle
    if read_ptr_at(handle, session.wnd_trampoline_window, engine.Value_Type.U32) ==
       trampoline_copied_vtable(session.wnd_trampoline_page) {
      write_u32_at(handle, session.wnd_trampoline_window, u32(session.wnd_trampoline_vtable))
    }
  }
  session.wnd_trampoline_window = 0
  session.wnd_trampoline_vtable = 0
}

// Hook every slot with a counting stub for `millis`, then restore and report the hit counts. This is
// how the per-frame slot is found: it measures the property we actually need instead of naming a method.
remote_wnd_probe_slots :: proc(
  session: ^Session,
  window: uintptr,
  millis: int,
) -> (
  counts: [WND_VTABLE_SLOTS]u32,
  ok: bool,
) {
  if session.wnd_trampoline_window != 0 {
    remote_wnd_trampoline_uninstall(session)
  }
  page, original_vtable, staged := trampoline_stage(session, window, true, 0)
  if !staged {
    return
  }
  if !trampoline_arm(session, window, page) {
    fmt.eprintfln("could not write the vptr of 0x%X (error %d)", window, win.GetLastError())
    return
  }
  // Let the client run while we hold nothing - the watcher and an open radar keep working.
  sync.mutex_unlock(&session.exec_mutex)
  time.sleep(time.Duration(millis) * time.Millisecond)
  sync.mutex_lock(&session.exec_mutex)

  raw := make([]byte, WND_VTABLE_SLOTS * 4, context.temp_allocator)
  read_ok := false
  if _, rok := engine.read_into(session.proc_info.handle, page + TRAMPOLINE_COUNTERS, raw); rok {
    for slot in 0 ..< WND_VTABLE_SLOTS {
      counts[slot] = rd_u32le(raw, slot * 4)
    }
    read_ok = true
  }
  // Same guard as the uninstall: only give the vtable back if the object still carries ours. If it was
  // destroyed during the probe, that memory belongs to something else now.
  if read_ptr_at(session.proc_info.handle, window, engine.Value_Type.U32) == trampoline_copied_vtable(page) {
    write_u32_at(session.proc_info.handle, window, u32(original_vtable))
  } else {
    fmt.eprintln("warning: the probed window was replaced while hooked - its vtable was left alone.")
  }
  ok = read_ok
  return
}

// Queue a call for the client's main thread and wait for the stub to report it done.
remote_wnd_main_thread_call :: proc(session: ^Session, this: uintptr, arg1, arg2, arg3: u32, slot: i64) -> bool {
  handle := session.proc_info.handle
  page := session.wnd_trampoline_page
  if page == 0 || session.wnd_trampoline_window == 0 {
    fmt.eprintln("the main-thread trampoline is not installed.")
    return false
  }
  before, _ := read_u32_at(handle, page + TRAMPOLINE_DONE)
  write_u32_at(handle, page + TRAMPOLINE_THIS, u32(this))
  write_u32_at(handle, page + TRAMPOLINE_ARG1, arg1)
  write_u32_at(handle, page + TRAMPOLINE_ARG2, arg2)
  write_u32_at(handle, page + TRAMPOLINE_ARG3, arg3)
  write_u32_at(handle, page + TRAMPOLINE_SLOT_BYTES, u32(slot * 4))
  // Last, and on its own: this is what makes the request visible to the stub.
  if !write_u32_at(handle, page + TRAMPOLINE_REQUEST, 1) {
    fmt.eprintfln("could not queue the call (error %d)", win.GetLastError())
    return false
  }

  // Wait for a frame to pick it up. Released lock, so the client is free to run.
  for attempt in 0 ..< 100 {
    sync.mutex_unlock(&session.exec_mutex)
    time.sleep(20 * time.Millisecond)
    sync.mutex_lock(&session.exec_mutex)
    if now, _ := read_u32_at(handle, page + TRAMPOLINE_DONE); now != before {
      return true
    }
    _ = attempt
  }
  // The request is still sitting there unclaimed - clear it so it cannot fire much later, out of
  // context, when whatever stalled the hook clears.
  write_u32_at(handle, page + TRAMPOLINE_REQUEST, 0)
  fmt.eprintln("the hooked slot did not run within 2s - the client may be minimised, loading, or the")
  fmt.eprintln("pinned frame slot may not actually be per-frame. Re-run `wndprobe`.")
  return false
}

