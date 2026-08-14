package flyff

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:time"

import "../engine"

// ============================================================================
// The client's own UI object tree (CWndBase), read out of the target and driven without the mouse.
//
// WHY THIS EXISTS: NPC interaction. A private-server window ("Fast weapon dust" and friends) is a
// compiled CWndBase subclass we have no source for, so nothing about it can be read off a header. But
// CWndBase is the ROOT of the whole hierarchy, so every window in the game - stock or custom - shares
// the same prefix: parent pointer, child array, id, title, rect. Walking that tree enumerates windows
// we know nothing about, by construction.
//
// WHY NOT SYNTHETIC MOUSE MESSAGES: the client re-derives the click point from the REAL cursor.
// GET_CLIENT_POINT (WndBase.h:33) is `::GetCursorPos(); ::ScreenToClient()`, and CWndBase::WindowProc
// uses it and then gates dispatch on `m_pCurFocus == this`. A posted WM_LBUTTONDOWN lands wherever the
// physical mouse happens to be, so it is useless to us. The press is synthesized one layer up instead,
// at the notify calls a real button makes on its parent (see wnd_press).
//
// Everything here except the injected press is read-only.
// ============================================================================

// --- CWndBase prefix layout ---------------------------------------------------------------------
// Defaults derived from _Interface/WndBase.h (x86, MSVC, MFC, MultiByte) and confirmed live. Every
// field below is declared BEFORE the first #ifdef in the class, so build flags cannot shift them -
// but findwnd still validates them structurally rather than trusting them, and can re-derive the two
// that matter (parent, children) if a future build disagrees.
//
//   +0x00 vtable      +0x08 m_bPush     +0x18 m_pParentWnd   +0x20 m_wndArray.m_pData
//   +0x24 m_wndArray.m_nSize            +0x30 m_nIdWnd       +0x34 m_bVisible
//   +0x40 m_dwStyle   +0x4C m_strTitle  +0x78 m_rectWindow
//
// The child COUNT is not a separate pin: m_wndArray is an MFC CPtrArray, whose m_nSize always sits
// directly after m_pData, so it is children_off + 4 by construction.

WND_COUNT_DELTA :: 4 // CPtrArray: m_nSize immediately follows m_pData
WND_MAX_CHILDREN :: 512
WND_MAX_DEPTH :: 8
WND_MAX_NODES :: 8192
WND_TITLE_MAX :: 1024

// CWndButton::OnLButtonUp fires this on the parent (WndControl.h:21, WndControl.cpp:855).
WNM_CLICKED :: 6
WM_LBUTTONUP :: 0x0202

// CWndListBox::OnLButtonUp fires this on the parent instead (WndControl.h:16, WndControl.cpp:2865).
// A selection is not a click: the parent reads the child's CURRENT selection back, which is why
// replaying one needs a state write before the notify rather than the notify alone.
WNM_SELCHANGE :: 1

// --- selection-carrying controls ----------------------------------------------------------------
// CWndListBox declares { CPtrArray m_listItemArray; LPLISTITEM m_pFocusItem; int m_nCurSelect; } in
// that order (WndControl.h:768-770), and CWndListBox::SetCurSel (WndControl.cpp:3167) is nothing but a
// write to the last two. So a selection can be replayed: write the pair, then fire the same
// OnChildNotify(WNM_SELCHANGE, id, pListItem) that a real mouse-up does.
//
// The offsets are found STRUCTURALLY at use time rather than pinned, which is why nothing here reaches
// flyff.cfg or `setup`. Three reasons: the search is a few hundred bytes and costs nothing, it survives
// a client patch with no re-run of anything, and it works on a server-custom SUBCLASS of a list box,
// where matching the RTTI class name would not.
//
// Everything is anchored on m_pData, not on the start of the CPtrArray, so the array's own leading
// vptr does not have to be accounted for: m_nSize/m_nMaxSize/m_nGrowBy follow m_pData, and the next
// declared member starts 16 bytes after it.
WND_LISTBOX_SCAN_FROM :: 0x88 // past the CWndBase prefix - m_rectWindow ends here, m_wndArray is below
WND_LISTBOX_SCAN_TO :: 0x400
WND_LISTBOX_FOCUS_DELTA :: 0x10 // m_pFocusItem, from m_pData
WND_LISTBOX_SELECT_DELTA :: 0x14 // m_nCurSelect, from m_pData
WND_LISTBOX_MAX_ITEMS :: 4096

// Every CWndMenu is created with this id: CWndMenu::CreateMenu passes 10 to CWndBase::Create
// (WndControl.cpp:4338-4342). It is a class constant, not a resource id, so it holds for the
// server-custom menus too - which is what makes the NPC menu findable without ResData.h.
WND_MENU_ID :: 10

// A sanity ceiling on an NPC menu id, NOT the real bound. The id indexes a fixed array in the client
// (Character::m_abMoverMenu[MAX_MOVER_MENU], Project.h:448) - sized 6 in the stock source, clearly far
// larger here (247 seen live). That size is not readable from outside, so this only has to be big
// enough to never reject a real entry and small enough to catch a typo: an out-of-range id is an
// out-of-bounds read INSIDE the client, which crashes the game rather than returning an error.
WND_MENU_ID_MAX :: 4096

// `BOOL CWndBase::OnChildNotify(...) { return TRUE; }` and its three identically-shaped siblings
// compile to this. Four consecutive vtable slots hold it (folded to one address by /OPT:ICF), which
// is how the slot indices are derived instead of hardcoded.
WND_NOTIFY_STUB := [8]byte{0xB8, 0x01, 0x00, 0x00, 0x00, 0xC2, 0x0C, 0x00}
WND_VTABLE_SLOTS :: 80 // how far into a vtable to look for the run of four

// Offsets findwnd will try, in order, when the pinned/default pair fails to produce a valid tree.
WND_OFFSET_SWEEP := [?]i64{0x18, 0x1C, 0x14, 0x10, 0x20, 0x24, 0x28, 0x2C, 0x0C, 0x08, 0x30, 0x34}

// --- class identity (MSVC RTTI) -----------------------------------------------------------------
// The x86 RTTICompleteObjectLocator, which sits at vtable[-1]. `signature` is 0 on x86 (1 is the x64
// form, whose pointers are image-relative rather than absolute), and pTypeDescriptor is an absolute VA.
WND_COL_SIGNATURE_OFF :: 0x00
WND_COL_TYPE_DESC_OFF :: 0x0C
// TypeDescriptor: { void* pVFTable; void* spare; char name[]; } - the decorated name is inline.
WND_TYPE_DESC_NAME_OFF :: 0x08
WND_CLASS_NAME_MAX :: 128

// ============================================================================
// Types
// ============================================================================

Wnd_Node :: struct {
  address:    uintptr,
  parent:     uintptr,
  vtable_rva: uintptr,
  // The client's own class name for this window ("CWndButton", "CWndListBox"), or "" when the vtable
  // carries no readable RTTI. Owned by the session's cache, NOT by this node - see wnd_class_name.
  class:      string,
  id:         u32,
  style:      u32,
  visible:    bool, // this window's own m_bVisible
  on_screen:  bool, // visible AND every ancestor visible - a child of a hidden window is not shown
  pushed:     bool,
  title:      string, // temp_allocator; "" when empty or unreadable
  rect:       [4]i32, // left, top, right, bottom
  depth:      int,
  path:       string, // "[3][1]" - temp_allocator
}

// A list box located inside a live window (wnd_listbox_at). Everything is read at locate time and goes
// stale the moment the client rebuilds the list, so this is produced and consumed in one command.
Wnd_Listbox :: struct {
  window:   uintptr, // the control the array was found in - NOT always the one the user named (a combo)
  data_at:  uintptr, // absolute address of m_listItemArray.m_pData; the anchor for the two writes
  items:    []uintptr, // temp_allocator; the LISTITEMs, in row order
  focus:    uintptr, // m_pFocusItem as it stands
  selected: int, // m_nCurSelect as it stands
}

// ============================================================================
// Reading the tree
// ============================================================================

// The root window (g_WndMng), via the static CWndBase::m_pWndRoot slot. NULL before the UI has
// initialised, which is a real state (loading screen), not an error.
wnd_root :: proc(session: ^Session) -> (uintptr, bool) {
  if !session.attached || session.layout.wndroot_rva == 0 {
    return 0, false
  }
  root := read_ptr_at(session.proc_info.handle, session.proc_info.base + session.layout.wndroot_rva, .U32)
  return root, root >= 0x10000
}

// MFC CString: the field holds a char*, with { pStringMgr, nDataLength, nAllocLength, nRefs } in the
// 16 bytes behind it. Returns "" for empty OR unreadable - a caller cannot act on the difference, and
// the header check is what keeps a garbage pointer from printing garbage.
wnd_read_title :: proc(handle: win.HANDLE, slot: uintptr) -> string {
  p := read_ptr_at(handle, slot, .U32)
  if p < 0x10000 {
    return ""
  }
  header: [8]byte
  if _, ok := engine.read_into(handle, p - 12, header[:]); !ok {
    return ""
  }
  length := i32(rd_u32le(header[:], 0)) // nDataLength
  capacity := i32(rd_u32le(header[:], 4)) // nAllocLength
  if length <= 0 || length > WND_TITLE_MAX || capacity < length {
    return ""
  }
  buf := make([]byte, int(length), context.temp_allocator)
  if _, ok := engine.read_into(handle, p, buf); !ok {
    return ""
  }
  for c in buf {
    if c == 0 {
      return "" // an embedded NUL means this was not a CString
    }
  }
  return string(buf)
}

// ============================================================================
// Class identity - what a window actually IS
// ============================================================================
//
// Every window's class name is already in the image, and we were stepping over it: the RTTI Complete
// Object Locator lives at vtable[-1]. The trampoline already depends on it being real - it copies the
// locator along with the table precisely because dynamic_cast and typeid read it (remotecall.odin) -
// so following it to the TypeDescriptor costs two small reads and yields the decorated name.
//
// This is the difference between "a window" and "a LIST BOX, whose selection can be written". But
// NOTHING here is load-bearing: every caller treats a missing name as "unknown" and falls back to a
// structural test, because a client built with /GR- would carry no locator at all, and because a
// server-custom subclass of a list box reports its own name rather than the base's.

// Undecorate ".?AVCWndListBox@@" -> "CWndListBox". The prefix is ".?AV" for a class and ".?AU" for a
// struct; what follows is the name itself, then '@'-separated enclosing scopes innermost-first - so the
// FIRST segment is the class and the scopes can be dropped.
wnd_undecorate :: proc(decorated: string) -> (string, bool) {
  if len(decorated) < 6 || !strings.has_prefix(decorated, ".?A") {
    return "", false
  }
  if decorated[3] != 'V' && decorated[3] != 'U' {
    return "", false
  }
  rest := decorated[4:]
  end := strings.index_byte(rest, '@')
  if end <= 0 {
    return "", false
  }
  return rest[:end], true
}

// Read and undecorate one vtable's class name. Returns a HEAP-owned string, or "" when any link in the
// chain fails to validate - which is a normal answer, not an error worth printing.
@(private = "file")
wnd_read_class_name :: proc(session: ^Session, vtable: uintptr) -> string {
  handle := session.proc_info.handle
  base := session.proc_info.base
  mod_end := base + uintptr(session.proc_info.module_size)

  locator := read_ptr_at(handle, vtable - 4, .U32)
  if !in_module_range(locator, base, mod_end) {
    return ""
  }
  // A non-zero signature means this is not the x86 layout, and every offset below would be wrong.
  if signature, ok := read_u32_at(handle, locator + WND_COL_SIGNATURE_OFF); !ok || signature != 0 {
    return ""
  }
  descriptor := read_ptr_at(handle, locator + WND_COL_TYPE_DESC_OFF, .U32)
  if !in_module_range(descriptor, base, mod_end) {
    return ""
  }
  raw := make([]byte, WND_CLASS_NAME_MAX, context.temp_allocator)
  // Partial: a type descriptor near the end of its section is a short read, not a failure, and the
  // name is NUL-terminated well inside whatever we get.
  got := engine.read_into_partial(handle, descriptor + WND_TYPE_DESC_NAME_OFF, raw)
  if got < 6 {
    return ""
  }
  decorated := string(raw[:got])
  if end := strings.index_byte(decorated, 0); end >= 0 {
    decorated = decorated[:end]
  }
  name, ok := wnd_undecorate(decorated)
  if !ok {
    return ""
  }
  return strings.clone(name)
}

// The class name for a vtable, cached. ok=false means "no readable RTTI", and the caller should fall
// back to a structural test rather than refuse.
//
// The cache is keyed by the ABSOLUTE vtable address and is therefore per-process (reset on detach). A
// "" value is a real entry rather than a miss: caching the failures is what stops a 30ms `wnd watch`
// tick from re-walking the same dead chain for every node, forever.
wnd_class_name :: proc(session: ^Session, vtable: uintptr) -> (string, bool) {
  if !session.attached || vtable < 0x10000 {
    return "", false
  }
  if cached, seen := session.wnd_class_cache[vtable]; seen {
    return cached, cached != ""
  }
  name := wnd_read_class_name(session, vtable)
  session.wnd_class_cache[vtable] = name
  return name, name != ""
}

// Drop the per-process class cache. The values are heap-owned; the "" failures are not.
wnd_class_cache_reset :: proc(session: ^Session) {
  for _, name in session.wnd_class_cache {
    if len(name) > 0 {
      delete(name)
    }
  }
  clear(&session.wnd_class_cache)
}

// Read one window's prefix. ok=false when the object is unreadable or has no in-module vtable.
wnd_read_node :: proc(session: ^Session, address: uintptr) -> (node: Wnd_Node, ok: bool) {
  handle := session.proc_info.handle
  base := session.proc_info.base
  mod_end := base + uintptr(session.proc_info.module_size)
  L := session.layout
  if address < 0x10000 {
    return
  }
  vtable := read_ptr_at(handle, address, .U32)
  if !in_module_range(vtable, base, mod_end) {
    return
  }
  node.address = address
  node.vtable_rva = vtable - base
  node.class, _ = wnd_class_name(session, vtable)
  node.parent = read_ptr_at(handle, address + uintptr(L.wnd_parent_off), .U32)
  node.id, _ = read_u32_at(handle, address + uintptr(L.wnd_id_off))
  node.style, _ = read_u32_at(handle, address + uintptr(L.wnd_style_off))
  if v, vok := read_u32_at(handle, address + uintptr(L.wnd_visible_off)); vok {
    node.visible = (v & 0xFF) != 0
  }
  if v, vok := read_u32_at(handle, address + uintptr(L.wnd_push_off)); vok {
    node.pushed = (v & 0xFF) != 0
  }
  node.title = wnd_read_title(handle, address + uintptr(L.wnd_title_off))
  rect: [16]byte
  if _, rok := engine.read_into(handle, address + uintptr(L.wnd_rect_off), rect[:]); rok {
    for i in 0 ..< 4 {
      node.rect[i] = i32(rd_u32le(rect[:], i * 4))
    }
  }
  ok = true
  return
}

// The child pointers of one window. Uses the passed offsets rather than the layout so findwnd can
// probe candidate offsets with the same code the reader uses.
wnd_children_at :: proc(
  session: ^Session,
  address: uintptr,
  parent_off, children_off: i64,
) -> []uintptr {
  handle := session.proc_info.handle
  data := read_ptr_at(handle, address + uintptr(children_off), .U32)
  count, cok := read_u32_at(handle, address + uintptr(children_off + WND_COUNT_DELTA))
  if !cok || count == 0 || count > WND_MAX_CHILDREN || data < 0x10000 {
    return nil
  }
  raw := make([]byte, int(count) * 4, context.temp_allocator)
  if _, rok := engine.read_into(handle, data, raw); !rok {
    return nil
  }
  out := make([dynamic]uintptr, 0, int(count), context.temp_allocator)
  for i in 0 ..< int(count) {
    append(&out, uintptr(rd_u32le(raw, i * 4)))
  }
  return out[:]
}

wnd_children :: proc(session: ^Session, address: uintptr) -> []uintptr {
  return wnd_children_at(session, address, session.layout.wnd_parent_off, session.layout.wnd_children_off)
}

// Depth-first walk of the whole tree, parents before children. Capped on both depth and total nodes
// so a corrupt array cannot spin forever.
wnd_collect :: proc(
  session: ^Session,
  nodes: ^[dynamic]Wnd_Node,
  address: uintptr,
  depth: int,
  path: string,
  ancestors_visible: bool,
) {
  if depth > WND_MAX_DEPTH || len(nodes) >= WND_MAX_NODES {
    return
  }
  node, ok := wnd_read_node(session, address)
  if !ok {
    return
  }
  node.depth = depth
  node.path = path
  node.on_screen = ancestors_visible && node.visible
  append(nodes, node)
  for child, i in wnd_children(session, address) {
    wnd_collect(session, nodes, child, depth + 1, fmt.tprintf("%s[%d]", path, i), node.on_screen)
  }
}

// The whole live tree, or an empty slice when the UI is not up. temp_allocator.
wnd_tree :: proc(session: ^Session) -> []Wnd_Node {
  nodes := make([dynamic]Wnd_Node, 0, 128, context.temp_allocator)
  root, ok := wnd_root(session)
  if !ok {
    return nodes[:]
  }
  wnd_collect(session, &nodes, root, 0, "", true)
  return nodes[:]
}

// --- "is this window up?", cheaply enough to ask every tick --------------------------------------

// How stale an answer the `window_open` condition may serve. A window opening is a human-scale event
// and a server round trip either way, so a quarter second of latency is invisible - while the walk it
// saves is the whole client UI, which the behaviour tick would otherwise re-read fifty times a second
// for as long as a chart with such a rule is running. See Session.wnd_titles.
WND_TITLES_MEMO_MS :: 250

// Refresh the memo if it has gone stale. <now> is the tick's clock (ctx.now), so every row asked within
// one tick shares one answer even at the moment the memo does expire.
@(private = "file")
wnd_titles_refresh :: proc(session: ^Session, now: i64) {
  if session.wnd_titles_at != 0 && now - session.wnd_titles_at < i64(WND_TITLES_MEMO_MS) * 1_000_000 {
    return
  }
  session.wnd_titles_at = now
  for title in session.wnd_titles {
    delete(title)
  }
  clear(&session.wnd_titles)
  // ON SCREEN, not merely alive. A child of a hidden window is not shown, and the NPC mover menu is the
  // standing example of an object that stays allocated across its whole life and only toggles
  // m_bVisible - so "does it exist" would report it open for ever.
  for node in wnd_tree(session) {
    if node.on_screen && node.title != "" {
      append(&session.wnd_titles, strings.clone(node.title))
    }
  }
}

// Is a window whose title CONTAINS <fragment> on screen? Case-insensitive, the same way `wnd find`
// matches - what a person has to go on is what the window says on it, not its id.
wnd_title_on_screen :: proc(session: ^Session, fragment: string, now: i64) -> bool {
  if !session.attached || session.layout.wndroot_rva == 0 {
    return false
  }
  wnd_titles_refresh(session, now)
  needle := strings.to_lower(fragment, context.temp_allocator)
  for title in session.wnd_titles {
    if strings.contains(strings.to_lower(title, context.temp_allocator), needle) {
      return true
    }
  }
  return false
}

// Drop the memo. The titles belong to one process, so this is called on attach the way the collider
// and class caches are. Nothing else needs to invalidate it: an interaction's own waits read the tree
// live (interaction_wait_satisfied), so only a rule condition ever serves a stale quarter second.
wnd_titles_reset :: proc(session: ^Session) {
  for title in session.wnd_titles {
    delete(title)
  }
  clear(&session.wnd_titles)
  session.wnd_titles_at = 0
}

// ============================================================================
// findwnd - pin the window root and the notify slots
// ============================================================================

// Does `address` satisfy the root shape for these offsets? The test that carries the weight is the
// back-pointer round trip: an array of pointers whose every element points back at us. Effectively
// nothing but a real window tree does that, which is why the whole finder can rest on it.
//
// The root is its OWN parent, not NULL: CWndMgr::Initialize calls Create(..., this, 100) and Create
// assigns m_pParentWnd = pParentWnd before noticing it is the root (WndBase.cpp:322-324).
wnd_root_validates :: proc(
  session: ^Session,
  address: uintptr,
  parent_off, children_off: i64,
) -> (
  children: int,
  ok: bool,
) {
  handle := session.proc_info.handle
  base := session.proc_info.base
  mod_end := base + uintptr(session.proc_info.module_size)
  if !in_module_range(read_ptr_at(handle, address, .U32), base, mod_end) {
    return // no vtable in the image
  }
  parent := read_ptr_at(handle, address + uintptr(parent_off), .U32)
  if parent != address && parent != 0 {
    return
  }
  kids := wnd_children_at(session, address, parent_off, children_off)
  if len(kids) == 0 {
    return
  }
  for child in kids {
    if read_ptr_at(handle, child + uintptr(parent_off), .U32) != address {
      return
    }
  }
  return len(kids), true
}

// Page-by-page image slurp; a single unmapped page must not lose the whole read.
wnd_read_image :: proc(session: ^Session) -> (image: []byte, mapped: []bool) {
  handle := session.proc_info.handle
  base := session.proc_info.base
  size := int(session.proc_info.module_size)
  image = make([]byte, size)
  mapped = make([]bool, size / 0x1000 + 1)
  for offset := 0; offset < size; offset += 0x1000 {
    n := min(0x1000, size - offset)
    if _, ok := engine.read_into(handle, base + uintptr(offset), image[offset:offset + n]); ok {
      mapped[offset / 0x1000] = true
    }
  }
  return
}

// Is this address in an executable page? Used to throw away the hundreds of `mov ecx, offset g_WndMng`
// immediates in .text when looking for the one DATA slot that holds the root pointer.
wnd_addr_executable :: proc(regions: []engine.Region, address: uintptr) -> bool {
  for r in regions {
    if address >= r.base && address < r.base + uintptr(r.size) {
      return r.protect & 0xF0 != 0
    }
  }
  return false
}

// Derive the OnChildNotify / OnCommand vtable indices by fingerprint rather than by counting headers.
// OnSystemNotify, OnParentNotify, OnChildNotify and OnCommand all have the body `return TRUE` and all
// take three args, so all four compile to `mov eax,1; ret 0Ch` and sit in four consecutive slots. A
// subclass that overrides one breaks the run for itself, so this votes across the whole tree.
wnd_derive_notify_slots :: proc(session: ^Session, nodes: []Wnd_Node) -> (notify, command: i64, votes: int) {
  handle := session.proc_info.handle
  base := session.proc_info.base
  mod_end := base + uintptr(session.proc_info.module_size)
  tally: map[int]int
  defer delete(tally)

  for node in nodes {
    vtable := base + node.vtable_rva
    raw := make([]byte, WND_VTABLE_SLOTS * 4, context.temp_allocator)
    if _, ok := engine.read_into(handle, vtable, raw); !ok {
      continue
    }
    for start in 0 ..< WND_VTABLE_SLOTS - 3 {
      run := true
      for k in 0 ..< 4 {
        fn := uintptr(rd_u32le(raw, (start + k) * 4))
        if !in_module_range(fn, base, mod_end) {
          run = false
          break
        }
        code: [8]byte
        if _, ok := engine.read_into(handle, fn, code[:]); !ok || code != WND_NOTIFY_STUB {
          run = false
          break
        }
      }
      if run {
        tally[start] += 1
      }
    }
  }

  best := -1
  for start, n in tally {
    if n > votes {
      votes = n
      best = start
    }
  }
  if best < 0 {
    return 0, 0, 0
  }
  return i64(best + 2), i64(best + 3), votes
}

cli_findwnd :: proc(session: ^Session, args: []string) {
  if !session.attached {
    fmt.eprintln("not attached. attach the DUNDERDONNER Neuz first.")
    return
  }
  if session.ptr_size != 4 {
    fmt.eprintln("findwnd: the UI tree lives in the 32-bit Neuz.exe.")
    return
  }
  handle := session.proc_info.handle
  base := session.proc_info.base
  size := session.proc_info.module_size

  image, mapped := wnd_read_image(session)
  defer delete(image)
  defer delete(mapped)

  // --- locate the root: an image object whose parent pointer points at itself -------------------
  parent_off := session.layout.wnd_parent_off
  children_off := session.layout.wnd_children_off
  root: uintptr = 0
  child_count := 0

  find_root :: proc(
    session: ^Session,
    image: []byte,
    mapped: []bool,
    parent_off, children_off: i64,
  ) -> (
    root: uintptr,
    children: int,
  ) {
    base := session.proc_info.base
    limit := len(image) - 0x80
    for offset := 0; offset < limit; offset += 4 {
      if !mapped[offset / 0x1000] {
        continue
      }
      address := base + uintptr(offset)
      if uintptr(rd_u32le(image, offset + int(parent_off))) != address {
        continue
      }
      if n, ok := wnd_root_validates(session, address, parent_off, children_off); ok {
        return address, n
      }
    }
    return 0, 0
  }

  root, child_count = find_root(session, image, mapped, parent_off, children_off)

  // Self-calibrate only if the known-good pair fails - a future build that shifts the prefix.
  if root == 0 {
    fmt.println("findwnd: default offsets found no tree; sweeping for the parent/children pair...")
    sweep: for po in WND_OFFSET_SWEEP {
      for co in WND_OFFSET_SWEEP {
        if co == po {
          continue
        }
        if r, n := find_root(session, image, mapped, po, co); r != 0 && n >= 2 {
          root, child_count, parent_off, children_off = r, n, po, co
          fmt.printfln("  -> parent_off=0x%X children_off=0x%X", po, co)
          break sweep
        }
      }
    }
  }
  if root == 0 {
    fmt.eprintln("findwnd: no window tree found. Are you fully in-game (past the loading screen)?")
    return
  }

  // --- the static slot holding it => CWndBase::m_pWndRoot ---------------------------------------
  // &g_WndMng is a link-time constant, so it appears as an imm32 all over .text. Keep only DATA
  // slots, and drop the root's own m_pParentWnd field (which trivially holds the same value).
  regions := engine.collect_regions(handle, false)
  defer delete(regions)
  hits := engine.scan_image_for_ptr(handle, base, size, root, 4, context.temp_allocator)
  root_slot: uintptr = 0
  extra := 0
  for h in hits {
    if wnd_addr_executable(regions[:], h) {
      continue
    }
    if h == root + uintptr(parent_off) {
      continue // the root's own parent field
    }
    if root_slot == 0 {
      root_slot = h
    } else {
      extra += 1
    }
  }
  if root_slot == 0 {
    fmt.eprintfln("findwnd: found the root at 0x%X but no static pointer to it in the image.", root)
    return
  }

  // --- notify slots ------------------------------------------------------------------------------
  session.layout.wndroot_rva = root_slot - base
  session.layout.wnd_parent_off = parent_off
  session.layout.wnd_children_off = children_off
  nodes := wnd_tree(session)
  notify, command, votes := wnd_derive_notify_slots(session, nodes)
  if votes == 0 {
    fmt.eprintln("findwnd: could not derive the notify vtable slots (no run of four stubs).")
    fmt.eprintln("  the tree is still pinned - `wnd tree` works, `wnd click` will refuse.")
  } else {
    session.layout.wnd_notify_slot = notify
    session.layout.wnd_command_slot = command
  }

  fmt.printfln("findwnd: root=0x%X (id %d, %d children)", root, nodes[0].id if len(nodes) > 0 else 0, child_count)
  fmt.printfln("  wndroot_rva      0x%X%s", session.layout.wndroot_rva, extra > 0 ? fmt.tprintf("  (%d other data slots also hold it)", extra) : "")
  fmt.printfln("  parent/children  0x%X / 0x%X", parent_off, children_off)
  if votes > 0 {
    predicted := notify == 43 && command == 44 ? "" : "  <- differs from the source-predicted 43/44"
    fmt.printfln("  OnChildNotify    slot %d   (agreed by %d of %d windows)%s", notify, votes, len(nodes), predicted)
    fmt.printfln("  OnCommand        slot %d", command)
  }
  fmt.printfln("  windows live     %d", len(nodes))
  if flyff_save_cfg(session.layout, flyff_cfg_path()) {
    fmt.println("  saved to flyff.cfg.")
  }
}

// ============================================================================
// wnd - inspect and drive
// ============================================================================

wnd_format_node :: proc(node: Wnd_Node) -> string {
  title := node.title == "" ? "" : fmt.tprintf(" \"%s\"", node.title)
  return fmt.tprintf(
    "%*s%s 0x%X %-16s vt=0x%X id=%d %s style=0x%X rect=%d,%d-%d,%d%s%s",
    node.depth * 2,
    "",
    node.path == "" ? "root" : node.path,
    node.address,
    node.class == "" ? "?" : node.class,
    node.vtable_rva,
    node.id,
    node.visible ? "vis" : "---",
    node.style,
    node.rect[0],
    node.rect[1],
    node.rect[2],
    node.rect[3],
    title,
    node.pushed ? "  <PUSHED>" : "",
  )
}

// Resolve a user-typed window spec: 0xADDR | #id | [0][2] path | a title substring (must be unique).
wnd_resolve :: proc(session: ^Session, raw_spec: string, nodes: []Wnd_Node) -> (node: Wnd_Node, ok: bool) {
  // The REPL keeps the quotes on a quoted argument, and a window title is exactly the kind of thing
  // you quote (it has spaces). Same trim cli_setup does.
  spec := strings.trim(raw_spec, "'\"")
  if strings.has_prefix(spec, "0x") || strings.has_prefix(spec, "0X") {
    if v, vok := engine.parse_addr(spec); vok {
      for n in nodes {
        if n.address == uintptr(v) {
          return n, true
        }
      }
      fmt.eprintfln("0x%X is not a window in the live tree.", v)
      return
    }
  }
  if strings.has_prefix(spec, "#") {
    if v, vok := strconv.parse_int(spec[1:]); vok {
      matches := 0
      for n in nodes {
        if n.id == u32(v) {
          node, ok = n, true
          matches += 1
        }
      }
      // Control ids are only unique WITHIN a window - id 326 is "From bags" in one and "Lock XP" in
      // another - so an ambiguous id is normal, not a mistake. Show the candidates and name the fix.
      if matches > 1 {
        fmt.eprintfln("id %d matches %d windows:", v, matches)
        for n in nodes {
          if n.id == u32(v) {
            fmt.eprintfln("  %s", wnd_format_node(n))
          }
        }
        fmt.eprintln("  narrow it with `--in <window>`, or use the [path] / 0xaddress.")
        return node, false
      }
      if matches == 0 {
        fmt.eprintfln("no window with id %d.", v)
      }
      return
    }
  }
  if strings.has_prefix(spec, "[") {
    for n in nodes {
      if n.path == spec {
        return n, true
      }
    }
    fmt.eprintfln("no window at path %s.", spec)
    return
  }
  // Title substring, case-insensitive.
  needle := strings.to_lower(spec, context.temp_allocator)
  // AN EXACT TITLE WINS OUTRIGHT, and it is not a nicety. Substring matching means a short title is a
  // substring of a longer one, so naming a window EXACTLY could still be called ambiguous: the login
  // screen has a window titled "Login" and, inside it, a caption reading "Fast login" - so `--in Login`
  // refused to resolve the very window it names. Whenever exactly one window's whole title is what was
  // typed, that is the answer, and no substring hit can outrank it.
  exact_count := 0
  exact: Wnd_Node
  for n in nodes {
    if n.title != "" && strings.equal_fold(n.title, spec) {
      exact = n
      exact_count += 1
    }
  }
  if exact_count == 1 {
    return exact, true
  }
  matches := 0
  for n in nodes {
    if n.title == "" {
      continue
    }
    if strings.contains(strings.to_lower(n.title, context.temp_allocator), needle) {
      node, ok = n, true
      matches += 1
    }
  }
  if matches > 1 {
    fmt.eprintfln("'%s' matches %d windows:", spec, matches)
    for n in nodes {
      if n.title != "" && strings.contains(strings.to_lower(n.title, context.temp_allocator), needle) {
        fmt.eprintfln("  %s", wnd_format_node(n))
      }
    }
    return node, false
  }
  if matches == 0 {
    fmt.eprintfln("no window whose title contains '%s'. Try `wnd tree --all`.", spec)
  }
  return
}

// The top-level window (a direct child of the root) that `address` sits under. That is the window a
// person would NAME, and the unit a dialog's state belongs to - a confirm button and the grid it reads
// are siblings under one of these, never under the button's immediate parent.
// The window a control BELONGS to: the nearest ancestor above it that carries a title.
//
// NOT the outermost one, and that distinction is load-bearing. A dialog is not necessarily top-level -
// this server's "Quicksell" opens as a CHILD of the shop it was opened from, at [14][11] - so walking
// all the way up names the shop instead. That is not merely imprecise: the shop has its own "By Gender"
// tick-box with id 699 and Quicksell's "Mana" is ALSO id 699, so the outermost answer resolves a
// recorded step onto the wrong control in a different dialog. Measured, in the first interaction that
// had nested windows.
//
// The search starts at the control's PARENT, because a control has a title of its own ("Ok") and is
// never its own scope.
wnd_owning_window :: proc(nodes: []Wnd_Node, address: uintptr) -> (node: Wnd_Node, ok: bool) {
  current := address
  for candidate in nodes {
    if candidate.address == address {
      current = candidate.parent
      break
    }
  }
  for _ in 0 ..< WND_MAX_DEPTH + 1 {
    if current < 0x10000 {
      break
    }
    stepped := false
    for candidate in nodes {
      if candidate.address != current {
        continue
      }
      if candidate.title != "" {
        return candidate, true
      }
      current = candidate.parent
      stepped = true
      break
    }
    if !stepped {
      break
    }
  }
  return
}

// Restrict resolution to one window's subtree. Paths are hierarchical ("[15][3]") and every segment
// ends in ']', so a plain prefix test cannot confuse [1] with [15].
wnd_scope :: proc(nodes: []Wnd_Node, scope: Wnd_Node) -> []Wnd_Node {
  out := make([dynamic]Wnd_Node, 0, len(nodes), context.temp_allocator)
  for n in nodes {
    if strings.has_prefix(n.path, scope.path) {
      append(&out, n)
    }
  }
  return out[:]
}

// Shared argument shape for the two commands that address a single control: flags, an optional
// `--in <window>` scope, and the spec itself (which may be several words for a title with spaces).
@(private = "file")
Wnd_Target_Args :: struct {
  spec:         string,
  scope_spec:   string,
  notify_only:  bool,
  command_only: bool,
  force:        bool,
}

@(private = "file")
wnd_parse_target_args :: proc(args: []string) -> Wnd_Target_Args {
  out: Wnd_Target_Args
  parts := make([dynamic]string, 0, len(args), context.temp_allocator)
  i := 0
  for i < len(args) {
    switch args[i] {
    case "--notify-only":
      out.notify_only = true
    case "--command-only":
      out.command_only = true
    case "--force":
      out.force = true
    case "--in":
      if i + 1 < len(args) {
        out.scope_spec, i = wnd_flag_value(args, i + 1)
      }
    case:
      append(&parts, args[i])
    }
    i += 1
  }
  out.spec = strings.join(parts[:], " ", context.temp_allocator)
  return out
}

// Resolve `spec`, optionally inside `scope_spec`'s subtree.
@(private = "file")
wnd_resolve_scoped :: proc(
  session: ^Session,
  nodes: []Wnd_Node,
  spec, scope_spec: string,
) -> (
  Wnd_Node,
  bool,
) {
  scoped := nodes
  if scope_spec != "" {
    scope_node, sok := wnd_resolve(session, scope_spec, nodes)
    if !sok {
      return {}, false
    }
    scoped = wnd_scope(nodes, scope_node)
  }
  return wnd_resolve(session, spec, scoped)
}

// The "can we even look at the UI right now" guard every wnd subcommand runs first. Package-level
// rather than file-private because replaying an interaction (interaction.odin) needs exactly the same
// three answers, and a second copy of them would be a second set of messages to keep true.
wnd_require_tree :: proc(session: ^Session) -> ([]Wnd_Node, bool) {
  if !session.attached {
    fmt.eprintln("not attached.")
    return nil, false
  }
  if session.layout.wndroot_rva == 0 {
    fmt.eprintln("the UI tree is not pinned yet - run `findwnd` (or `setup <name>`).")
    return nil, false
  }
  nodes := wnd_tree(session)
  if len(nodes) == 0 {
    fmt.eprintln("no windows - the client is not past the loading screen, or wndroot_rva is stale (re-run findwnd).")
    return nil, false
  }
  return nodes, true
}

cli_wnd :: proc(session: ^Session, args: []string) {
  sub := len(args) > 0 ? args[0] : "tree"
  rest := len(args) > 1 ? args[1:] : []string{}
  switch sub {
  case "tree", "--all":
    show_all := sub == "--all"
    for a in args {
      if a == "--all" {
        show_all = true
      }
    }
    nodes, ok := wnd_require_tree(session)
    if !ok {
      return
    }
    shown := 0
    for n in nodes {
      if !show_all && !n.on_screen {
        continue
      }
      fmt.println(wnd_format_node(n))
      shown += 1
    }
    fmt.printfln("%d of %d windows%s.", shown, len(nodes), show_all ? "" : " (visible only; --all for the rest)")
  case "find":
    if len(rest) == 0 {
      fmt.eprintln("usage: wnd find <text>")
      return
    }
    nodes, ok := wnd_require_tree(session)
    if !ok {
      return
    }
    joined := strings.trim(strings.join(rest, " ", context.temp_allocator), "'\"")
    needle := strings.to_lower(joined, context.temp_allocator)
    hits := 0
    for n in nodes {
      if n.title == "" {
        continue
      }
      if strings.contains(strings.to_lower(n.title, context.temp_allocator), needle) {
        fmt.println(wnd_format_node(n))
        hits += 1
      }
    }
    fmt.printfln("%d match(es).", hits)
  case "info":
    if len(rest) == 0 {
      fmt.eprintln("usage: wnd info <title|#id|[path]|0xaddr> [--in <window>]")
      return
    }
    cli_wnd_info(session, rest)
  case "watch":
    seconds := 20
    if len(rest) > 0 {
      if v, ok := strconv.parse_int(rest[0]); ok && v > 0 {
        seconds = v
      }
    }
    cli_wnd_watch(session, seconds)
  case "click":
    if len(rest) == 0 {
      fmt.eprintln("usage: wnd click <title|#id|[path]|0xaddr> [--notify-only|--command-only]")
      return
    }
    cli_wnd_click(session, rest)
  case "select":
    cli_wnd_select(session, rest)
  case "check":
    cli_wnd_check(session, rest)
  case "diff":
    cli_wnd_diff(session, rest)
  case "menu":
    cli_wnd_menu(session, rest)
  case "record":
    cli_wnd_record(session, rest)
  case "play":
    cli_wnd_play(session, rest)
  case "interactions":
    cli_wnd_interactions()
  case "show":
    cli_wnd_show(rest)
  case:
    fmt.eprintln("usage: wnd <subcommand>")
    fmt.eprintln("  read:   tree [--all] | find <text> | info <spec> | watch [secs] | diff <spec> [secs]")
    fmt.eprintln("  drive:  click <spec> | select <spec> <row> | menu [id|title]")
    fmt.eprintln("  record: record <name> [secs] | play <name> [--dry] | interactions | show <name>")
  }
}

cli_wnd_info :: proc(session: ^Session, args: []string) {
  nodes, ok := wnd_require_tree(session)
  if !ok {
    return
  }
  target := wnd_parse_target_args(args)
  node, found := wnd_resolve_scoped(session, nodes, target.spec, target.scope_spec)
  if !found {
    return
  }
  handle := session.proc_info.handle
  base := session.proc_info.base
  fmt.println(wnd_format_node(node))
  if node.class != "" {
    fmt.printfln("  class       %s", node.class)
  } else {
    fmt.println("  class       (no readable RTTI on this vtable)")
  }
  fmt.printfln("  parent      0x%X", node.parent)
  fmt.printfln("  vtable      0x%X (rva 0x%X)", base + node.vtable_rva, node.vtable_rva)
  kids := wnd_children(session, node.address)
  fmt.printfln("  children    %d", len(kids))

  // Pressing THIS control notifies its PARENT, so the parent's vtable is what decides whether a click
  // does anything. A slot still pointing at the inherited `return TRUE` stub means that channel is
  // ignored - which is exactly what a silent no-op click looks like from the outside.
  if session.layout.wnd_notify_slot != 0 {
    parent_vtable := read_ptr_at(handle, node.parent, .U32)
    if parent_vtable == 0 {
      fmt.println("  (no parent - nothing to notify; this is a top-level window)")
    } else {
      fmt.println("  pressing this notifies the parent:")
      channels := [2]struct {
        label: string,
        slot:  i64,
      } {
        {"OnChildNotify", session.layout.wnd_notify_slot},
        {"OnCommand", session.layout.wnd_command_slot},
      }
      handled := 0
      for channel in channels {
        fn := read_ptr_at(handle, parent_vtable + uintptr(channel.slot * 4), .U32)
        code: [8]byte
        _, cok := engine.read_into(handle, fn, code[:])
        stub := cok && code == WND_NOTIFY_STUB
        if !stub {
          handled += 1
        }
        fmt.printfln("    %-14s 0x%X  %s", channel.label, fn, stub ? "(base stub - IGNORED)" : "overridden")
      }
      if handled == 0 {
        fmt.println("    -> the parent handles neither, so `wnd click` on this would do nothing and will refuse.")
      }
    }
  }

  // What this control's SELECTION looks like, when it has one. The empty case is the one worth saying
  // out loud: it is the state in which pressing a dialog's confirm crashes the client.
  if view, located := wnd_item_selection(session, node.address); located {
    fmt.printfln("  item grid    %d row(s) selected, m_nCurSelect=%d, focus item 0x%X",
      view.count, view.current, view.focus)
    if wnd_item_selection_empty(view) {
      fmt.println("    -> NOTHING is selected. A confirm button read through this indexes a NULL array")
      fmt.println("       inside the client. Pick a row before pressing anything that consumes it.")
    }
  }
  if view, located := wnd_listbox_at(session, node.address); located {
    fmt.printfln("  list rows    %d, row %d selected (m_pData @ 0x%X)", len(view.items), view.selected, view.data_at)
  }

  // The bytes past the CWndBase prefix are where a server-custom window keeps its own state. This is
  // the groundwork for replaying controls that carry a selection rather than firing a plain click.
  tail_at := node.address + 0x100
  tail := make([]byte, 128, context.temp_allocator)
  if n, tok := engine.read_into(handle, tail_at, tail); tok && n > 0 {
    fmt.printfln("  subclass tail @ +0x100:")
    for row := 0; row < 128; row += 16 {
      line := strings.builder_make(context.temp_allocator)
      fmt.sbprintf(&line, "    +0x%03X ", 0x100 + row)
      for i in 0 ..< 16 {
        fmt.sbprintf(&line, "%02X ", tail[row + i])
      }
      fmt.println(strings.to_string(line))
    }
  }
}

// ============================================================================
// wnd watch - the recon instrument, and the recorder's front half
// ============================================================================
//
// Poll the tree and report what changed. A human click holds m_bPush for ~80-150ms, so at this cadence
// a real press lands in several consecutive samples - which is how the recorder learns what was pressed
// without hooking anything.
//
// This is a loop with a handler rather than a command with prints, because there are two consumers and
// only one diff worth writing: `wnd watch` prints the transitions, `wnd record` turns them into steps.

Wnd_Watch_Kind :: enum {
  Open,
  Close,
  Show,
  Hide,
  Push,
  Text,
  Text_Muted, // this window's title changes every tick; reported once, then silenced
  Select,
  Check, // a tick-box changed state; `row` carries 1 for on, 0 for off
}

// After this many title changes, a window is a clock and not an event. Live: a farm-timer window
// rewrote "Farming 25:08" once a second and buried a 90s watch under 60 lines of it, which is fatal
// for the one instrument you read by eye. Anything a replay could act on changes once or twice, so
// the threshold only ever catches counters.
WND_WATCH_TEXT_MUTE :: 5

Wnd_Watch_Event :: struct {
  kind:           Wnd_Watch_Kind,
  address:        uintptr,
  id:             u32,
  title:          string, // the current title; for .Close, the last one seen
  previous_title: string, // .Text only
  path:           string,
  depth:          int,
  row:            int, // .Select: the row now selected
  previous_row:   int, // .Select
}

// `nodes` is the tree as of this tick, so a handler can look an ancestor up. A .Close event's address
// is already gone from it, which is what the event's own fields are for.
Wnd_Watch_Handler :: #type proc(session: ^Session, event: Wnd_Watch_Event, nodes: []Wnd_Node, user: rawptr)

// Where one control keeps its selection, found once so the per-tick cost is a single dword read.
//
// TWO SHAPES, because there are two. A CWndListBox keeps an index next to its item array; a
// CWndItemCtrl keeps m_nCurSelect in its own member block. Missing the second is what made a recording
// of the dust dialog come out with no selection step at all, which is what then crashed a client.
@(private = "file")
Wnd_Selection_Kind :: enum {
  List_Box,
  Item_Grid,
}

@(private = "file")
Wnd_Selection_Watch :: struct {
  kind:    Wnd_Selection_Kind,
  at:      uintptr, // List_Box: m_pData. Item_Grid: the member block (see wnd_item_selection)
  row:     int,
}

// Read the row this watch is on, whichever shape it is.
@(private = "file")
wnd_selection_watch_row :: proc(session: ^Session, watch: Wnd_Selection_Watch) -> (int, bool) {
  offset := watch.kind == .List_Box ? uintptr(WND_LISTBOX_SELECT_DELTA) : uintptr(WND_ITEM_CUR_SELECT_DELTA)
  raw, ok := read_u32_at(session.proc_info.handle, watch.at + offset)
  if !ok {
    return 0, false
  }
  return int(i32(raw)), true
}

// Is this class worth scanning for rows? wnd_listbox_at is a few hundred reads, which is nothing once
// and far too much for every window on every 30ms tick - so it is aimed by name. A custom class whose
// name says none of these is missed here on purpose; `wnd diff` is the way in for one of those, and a
// client with no readable RTTI misses all of them.
@(private = "file")
wnd_class_may_hold_rows :: proc(class: string) -> bool {
  if class == "" {
    return false
  }
  lower := strings.to_lower(class, context.temp_allocator)
  return strings.contains(lower, "list") || strings.contains(lower, "combo") || strings.contains(lower, "itemctrl")
}

// Returns how many times the tree was sampled. A press is only visible while the button holds
// m_bPush - between its down and its up - so the sample PERIOD is the shortest click this loop can
// see, and the caller is expected to say so out loud.
wnd_watch_run :: proc(session: ^Session, seconds: int, handler: Wnd_Watch_Handler, user: rawptr) -> (ticks: int, ok: bool) {
  if _, tree_ok := wnd_require_tree(session); !tree_ok {
    return 0, false
  }
  // The snapshot outlives the temp arena (which is reset every iteration, exactly like the radar's
  // frame loop does), so its strings are heap-owned and freed on the swap.
  Snapshot :: struct {
    title:   string,
    visible: bool,
    pushed:  bool,
    id:      u32,
    path:    string,
    depth:   int,
  }
  snapshot_drop :: proc(m: ^map[uintptr]Snapshot) {
    for _, entry in m {
      delete(entry.title)
      delete(entry.path)
    }
    delete(m^)
  }
  previous: map[uintptr]Snapshot
  defer snapshot_drop(&previous)
  // Located on first sight and then only re-read, so a list that appears mid-run is picked up when its
  // window opens rather than needing a re-scan of everything.
  selections: map[uintptr]Wnd_Selection_Watch
  defer delete(selections)
  // Counted per window, so one chatty clock cannot silence another window's real rename.
  text_changes: map[uintptr]int
  defer delete(text_changes)
  // Tick-boxes, by address, holding the state last seen. One dword read each per tick, and only for
  // windows whose style actually carries WBS_CHECK, so the cost is bounded by how many boxes are open.
  checks: map[uintptr]bool
  defer delete(checks)

  deadline := time.Duration(seconds) * time.Second
  start := time.tick_now()
  first := true

  for time.tick_since(start) < deadline {
    current: map[uintptr]Snapshot
    nodes := wnd_tree(session)
    for node in nodes {
      current[node.address] = Snapshot {
        title   = strings.clone(node.title),
        visible = node.visible,
        pushed  = node.pushed,
        id      = node.id,
        path    = strings.clone(node.path),
        depth   = node.depth,
      }
      event := Wnd_Watch_Event {
        address = node.address,
        id      = node.id,
        title   = node.title,
        path    = node.path,
        depth   = node.depth,
      }
      old, seen := previous[node.address]
      if !seen {
        if checked, is_box := wnd_button_check(session, node); is_box {
          checks[node.address] = checked
        }
        if wnd_class_may_hold_rows(node.class) {
          if grid, found := wnd_item_selection(session, node.address); found {
            selections[node.address] = Wnd_Selection_Watch{kind = .Item_Grid, at = grid.block, row = grid.current}
          } else if view, list_found := wnd_listbox_at(session, node.address); list_found {
            selections[node.address] = Wnd_Selection_Watch{kind = .List_Box, at = view.data_at, row = view.selected}
          }
        }
        if !first {
          event.kind = .Open
          handler(session, event, nodes, user)
        }
        continue
      }
      if first {
        continue
      }
      if old.visible != node.visible {
        event.kind = node.visible ? .Show : .Hide
        handler(session, event, nodes, user)
      }
      if old.title != node.title {
        changes := text_changes[node.address] + 1
        text_changes[node.address] = changes
        if changes <= WND_WATCH_TEXT_MUTE {
          event.kind = changes < WND_WATCH_TEXT_MUTE ? .Text : .Text_Muted
          event.previous_title = old.title
          handler(session, event, nodes, user)
        }
      }
      if !old.pushed && node.pushed {
        event.kind = .Push
        handler(session, event, nodes, user)
      }
      if was, tracked := checks[node.address]; tracked {
        if now, still_box := wnd_button_check(session, node); still_box && now != was {
          checks[node.address] = now
          event.kind = .Check
          event.row = now ? 1 : 0
          event.previous_row = was ? 1 : 0
          handler(session, event, nodes, user)
        }
      }
      if watch, tracked := selections[node.address]; tracked {
        // A row of -1 is "nothing selected", which is a real transition worth seeing but not one a
        // replay can reproduce, so it is reported and not recorded as a step (see record_event).
        if now, row_ok := wnd_selection_watch_row(session, watch); row_ok && now != watch.row {
          selections[node.address] = Wnd_Selection_Watch{kind = watch.kind, at = watch.at, row = now}
          event.kind = .Select
          event.row = now
          event.previous_row = watch.row
          handler(session, event, nodes, user)
        }
      }
    }
    if !first {
      for address, old in previous {
        if _, still := current[address]; !still {
          handler(
            session,
            Wnd_Watch_Event {
              kind = .Close,
              address = address,
              id = old.id,
              title = old.title,
              path = old.path,
              depth = old.depth,
            },
            nodes,
            user,
          )
        }
      }
    }
    // A control that went away must not keep a stale probe address alive - the next window allocated
    // there would be read as if it were still that list. Collected first and deleted after: removing
    // entries while iterating a map is not something Odin defines.
    dead := make([dynamic]uintptr, 0, 4, context.temp_allocator)
    for address in selections {
      if _, still := current[address]; !still {
        append(&dead, address)
      }
    }
    for address in dead {
      delete_key(&selections, address)
    }
    // Same reasoning for the mute counter: a reopened window is a new window and starts unmuted.
    clear(&dead)
    for address in text_changes {
      if _, still := current[address]; !still {
        append(&dead, address)
      }
    }
    for address in dead {
      delete_key(&text_changes, address)
    }
    clear(&dead)
    for address in checks {
      if _, still := current[address]; !still {
        append(&dead, address)
      }
    }
    for address in dead {
      delete_key(&checks, address)
    }
    snapshot_drop(&previous)
    previous = current
    first = false
    ticks += 1

    // Reclaim this poll's tree (nodes, titles, child arrays) - a 30s watch is ~1000 iterations, so
    // without this the arena grows for the whole run. Nothing temp survives the swap above.
    free_all(context.temp_allocator)

    // Let the watcher tick / an open radar have the lock while we idle.
    sync.mutex_unlock(&session.exec_mutex)
    time.sleep(30 * time.Millisecond)
    sync.mutex_lock(&session.exec_mutex)
  }
  return ticks, true
}

// The shortest button hold this sampler can see, and what to say about it. Split out because both
// `wnd watch` and `wnd record` have to report it: a recording that silently dropped a press is the
// failure this whole feature is most exposed to, and it looks exactly like a correct recording.
wnd_watch_report_fidelity :: proc(ticks, seconds: int) {
  if ticks <= 0 {
    return
  }
  period := f64(seconds) * 1000.0 / f64(ticks)
  fmt.printfln("  sampled %d times in %ds - one look every %.0fms.", ticks, seconds, period)
  if period > 50 {
    fmt.printfln(
      "  A button is only marked pushed between its down and its up, so a click shorter than\n" +
      "  ~%.0fms can fall between two looks and never be recorded. If a step is missing, that is why.",
      period,
    )
  }
}

@(private = "file")
wnd_watch_print :: proc(session: ^Session, event: Wnd_Watch_Event, nodes: []Wnd_Node, user: rawptr) {
  switch event.kind {
  case .Open:
    fmt.printfln("  + OPEN    %s id=%d \"%s\" 0x%X", event.path, event.id, event.title, event.address)
  case .Close:
    fmt.printfln("  - CLOSE   %s id=%d \"%s\" 0x%X", event.path, event.id, event.title, event.address)
  case .Show:
    fmt.printfln("  ~ SHOW    %s id=%d \"%s\"", event.path, event.id, event.title)
  case .Hide:
    fmt.printfln("  ~ HIDE    %s id=%d \"%s\"", event.path, event.id, event.title)
  case .Text:
    fmt.printfln("  ~ TEXT    %s id=%d \"%s\" -> \"%s\"", event.path, event.id, event.previous_title, event.title)
  case .Text_Muted:
    fmt.printfln(
      "  ~ TEXT    %s id=%d \"%s\" -> \"%s\" (retitles every tick - muted for the rest of this watch)",
      event.path,
      event.id,
      event.previous_title,
      event.title,
    )
  case .Push:
    fmt.printfln("  * PUSH    %s id=%d \"%s\" 0x%X", event.path, event.id, event.title, event.address)
  case .Select:
    fmt.printfln("  > SELECT  %s id=%d \"%s\" row %d -> %d", event.path, event.id, event.title, event.previous_row, event.row)
  case .Check:
    fmt.printfln("  [x] CHECK %s id=%d \"%s\" -> %s", event.path, event.id, event.title, event.row == 1 ? "ON" : "OFF")
  }
}

cli_wnd_watch :: proc(session: ^Session, seconds: int) {
  fmt.printfln("wnd watch: %ds. Do the interaction now - opens, closes, pushes and row changes print.", seconds)
  ticks, ok := wnd_watch_run(session, seconds, wnd_watch_print, nil)
  if !ok {
    return
  }
  fmt.println("wnd watch: done.")
  wnd_watch_report_fidelity(ticks, seconds)
}

cli_wnd_click :: proc(session: ^Session, args: []string) {
  target := wnd_parse_target_args(args)
  if target.spec == "" {
    fmt.eprintln("usage: wnd click <title|#id|[path]|0xaddr> [--in <window>] [--notify-only|--command-only]")
    return
  }
  nodes, ok := wnd_require_tree(session)
  if !ok {
    return
  }
  node, found := wnd_resolve_scoped(session, nodes, target.spec, target.scope_spec)
  if !found {
    return
  }

  // The same refusal a replay makes, for the same measured reason: a confirm button in a dialog whose
  // item grid has nothing picked reads a NULL array inside the client and takes the game down. This is
  // the deliberate, by-hand command though, so --force is offered - `wnd menu` sets that precedent for
  // exactly this kind of "I know what I am doing" case.
  // Said, not vetoed - see interaction_note_empty_selection for why this stopped being a refusal. It
  // was blocking "From bags", the button whose whole job is to FILL the grid it was being judged on.
  if !target.force {
    if window, in_window := wnd_owning_window(nodes, node.address); in_window {
      if grid, empty := wnd_empty_selection_under(session, nodes, window); empty && grid.address != node.address {
        fmt.eprintfln("wnd click: note - nothing is picked in \"%s\" (%s id=%d, m_nCurSelect -1).", window.title, grid.class, grid.id)
        fmt.eprintln("  Harmless unless this control reads that grid; --force silences this.")
      }
    }
  }

  before := len(nodes)
  if !remote_wnd_press(session, node.parent, node.address, node.id, !target.command_only, !target.notify_only) {
    return
  }
  fmt.printfln("pressed %s id=%d \"%s\" (parent 0x%X)", node.path, node.id, node.title, node.parent)

  // Give the client a frame or two to act on it, then say what changed.
  sync.mutex_unlock(&session.exec_mutex)
  time.sleep(150 * time.Millisecond)
  sync.mutex_lock(&session.exec_mutex)
  after := wnd_tree(session)
  fmt.printfln("  windows %d -> %d", before, len(after))
  known: map[uintptr]bool
  defer delete(known)
  for n in nodes {
    known[n.address] = true
  }
  opened := 0
  for n in after {
    if !known[n.address] {
      fmt.printfln("  + OPEN  %s", wnd_format_node(n))
      opened += 1
    }
  }
  if opened == 0 {
    fmt.println("  no new window. If nothing happened at all, try `wnd info` on it - the parent may")
    fmt.println("  not implement either notify channel, or the control may carry a selection instead.")
  }
}

// ============================================================================
// wnd select - drive a control that carries a SELECTION rather than a click
// ============================================================================
//
// A button says everything it has to say by being pressed. A list row does not: the row that was hit is
// recorded in the control, and the parent reads it back out when the notify arrives (see
// CWndQuest::OnChildNotify, WndQuest.cpp:1264, which answers WNM_SELCHANGE by calling GetCurSel on the
// child). So replaying one is two steps, in this order: write the state, then fire the notify. Firing
// the notify alone re-delivers whatever was already selected, which is the silent wrong answer.

// Find a list box inside `window` by shape. See the WND_LISTBOX_* block for why this is a search and
// not a pinned offset. The acceptance test is a CONSISTENCY check between three fields rather than a
// pattern in any one of them, in the same spirit as wnd_root_validates: an array of plausible pointers,
// an index inside it, and a focus pointer that is either null or one of the array's own entries.
// Effectively nothing but a real list box satisfies all three at once.
// Read the value of a `--flag <value>` option, where the value may be a QUOTED, MULTI-WORD window title.
//
// The REPL splits a line with strings.fields, which is whitespace-only and leaves the quote characters
// in the tokens. So `--in "Enter Forsaken Tower"` arrives as three arguments - `"Enter`, `Forsaken`,
// `Tower"` - and every site that did `value = args[i+1]` silently took `"Enter` and let the other two
// fall through into the positional arguments. That is not a corner case: `wnd click #1334 --in "Fast
// Weapon Dust"` is the example in the command's own help, and it could not work as written. Every
// window whose title is more than one word was unreachable from the command line, while the SAME title
// worked from a .npc file (bhv_tokens is quote-aware).
//
// So the joining happens here rather than in the REPL's splitter: the splitter is shared by every
// command in the tool and changing it would re-tokenize lines that already work. Returns the value and
// the index of the last argument it consumed.
wnd_flag_value :: proc(args: []string, at: int) -> (value: string, last: int) {
  if at >= len(args) {
    return "", at
  }
  first := args[at]
  quote: byte = 0
  if len(first) > 0 && (first[0] == '"' || first[0] == '\'') {
    quote = first[0]
  }
  if quote == 0 {
    return first, at
  }
  // A single token that both opens and closes ("Shop") - strip and go.
  if len(first) >= 2 && first[len(first) - 1] == quote {
    return first[1:len(first) - 1], at
  }
  parts := make([dynamic]string, 0, 4, context.temp_allocator)
  append(&parts, first[1:])
  for i := at + 1; i < len(args); i += 1 {
    token := args[i]
    if len(token) > 0 && token[len(token) - 1] == quote {
      append(&parts, token[:len(token) - 1])
      return strings.join(parts[:], " ", context.temp_allocator), i
    }
    append(&parts, token)
  }
  // Unterminated quote: take what there was rather than refusing - the resolver's own "no window whose
  // title contains X" is a better message than a parse error about punctuation.
  return strings.join(parts[:], " ", context.temp_allocator), len(args) - 1
}

wnd_listbox_at :: proc(session: ^Session, window: uintptr) -> (view: Wnd_Listbox, ok: bool) {
  if !session.attached || window < 0x10000 {
    return
  }
  handle := session.proc_info.handle
  // Lowest offset first, which is what keeps a nested control's own array from winning: m_listItemArray
  // is the first member CWndListBox declares, so the real one is always found before the scroll bar's.
  for offset := uintptr(WND_LISTBOX_SCAN_FROM); offset < WND_LISTBOX_SCAN_TO; offset += 4 {
    at := window + offset
    data := read_ptr_at(handle, at, .U32)
    if data < 0x10000 {
      continue
    }
    count, count_ok := read_u32_at(handle, at + 4) // m_nSize
    if !count_ok || count == 0 || count > WND_LISTBOX_MAX_ITEMS {
      continue
    }
    capacity, capacity_ok := read_u32_at(handle, at + 8) // m_nMaxSize
    if !capacity_ok || capacity < count || capacity > WND_LISTBOX_MAX_ITEMS {
      continue
    }
    raw := make([]byte, int(count) * 4, context.temp_allocator)
    if _, read_ok := engine.read_into(handle, data, raw); !read_ok {
      continue
    }
    items := make([dynamic]uintptr, 0, int(count), context.temp_allocator)
    plausible := true
    for i in 0 ..< int(count) {
      item := uintptr(rd_u32le(raw, i * 4))
      if item < 0x10000 {
        plausible = false
        break
      }
      append(&items, item)
    }
    if !plausible {
      continue
    }
    selected_raw, selected_ok := read_u32_at(handle, at + WND_LISTBOX_SELECT_DELTA)
    if !selected_ok {
      continue
    }
    // -1 IS A VALID SELECTION, and rejecting it cost us a whole interaction. It is the client's own
    // "nothing picked": CWndListBox::GetCurSel returns it, and every parent that reads a list tests for
    // it by name (`if (nCurSel != -1)` in CWndHeavenTower::OnChildNotify). A window that has just been
    // opened therefore ALWAYS reads -1 - which is exactly the state a replay finds it in, because the
    // interaction is what opened it. Requiring an in-range value made the search skip the real array and
    // report "this control does not keep its selection in the shape CWndListBox does", pointing at a
    // stock CWndListBox. The bound still does its job: garbage rejects, one specific negative does not.
    selected := int(i32(selected_raw))
    if selected != -1 && (selected < 0 || selected >= int(count)) {
      continue
    }
    // Nothing selected yet is a real state, so a null focus passes. A non-null one has to be an entry
    // of this very array, and that is the check doing most of the work.
    focus := read_ptr_at(handle, at + WND_LISTBOX_FOCUS_DELTA, .U32)
    if focus != 0 {
      matched := false
      for item in items {
        if item == focus {
          matched = true
          break
        }
      }
      if !matched {
        continue
      }
    }
    return Wnd_Listbox{
        window = window,
        data_at = at,
        items = items[:],
        focus = focus,
        selected = selected,
      }, true
  }
  return
}

// The control the selection actually lives in. A plain list box IS the control; a combo box keeps its
// rows in an embedded CWndComboListBox that is a child window in its own right, and the client's
// CWndComboBox::GetCurSel just forwards to it (WndControl.cpp:6115). So: try the named window, then its
// direct children. `owner` is the window whose id and parent the notify has to be addressed with, which
// stays the NAMED one - a combo's parent listens for the combo's id, not the inner list's.
wnd_selection_target :: proc(
  session: ^Session,
  node: Wnd_Node,
) -> (
  view: Wnd_Listbox,
  indirect: bool,
  ok: bool,
) {
  if v, found := wnd_listbox_at(session, node.address); found {
    return v, false, true
  }
  for child in wnd_children(session, node.address) {
    if v, found := wnd_listbox_at(session, child); found {
      return v, true, true
    }
  }
  return
}

// `wnd check <spec> [--in <window>] [on|off]` - report a tick-box, or make sure it is on/off.
//
// With no on/off it only READS, which is the safe thing to type first and the way to find out what a
// window's defaults are before recording anything against them.
cli_wnd_check :: proc(session: ^Session, args: []string) {
  want: bool
  have_want := false
  parts := make([dynamic]string, 0, len(args), context.temp_allocator)
  for arg in args {
    switch arg {
    case "on", "yes", "1":
      want, have_want = true, true
    case "off", "no", "0":
      want, have_want = false, true
    case:
      append(&parts, arg)
    }
  }
  target := wnd_parse_target_args(parts[:])
  if target.spec == "" {
    fmt.eprintln("usage: wnd check <title|#id|[path]|0xaddr> [--in <window>] [on|off]")
    fmt.eprintln("  with no on/off it just reports the state.")
    return
  }
  nodes, ok := wnd_require_tree(session)
  if !ok {
    return
  }
  node, found := wnd_resolve_scoped(session, nodes, target.spec, target.scope_spec)
  if !found {
    return
  }
  checked, readable := wnd_button_check(session, node)
  if !readable {
    fmt.eprintfln("wnd check: %s is not a tick-box (style 0x%X has no WBS_CHECK bit).", wnd_format_node(node), node.style)
    return
  }
  if !have_want {
    fmt.printfln("%s is %s", wnd_format_node(node), checked ? "ON" : "OFF")
    return
  }
  changed, done := wnd_button_set_check(session, node, want)
  if !done {
    return
  }
  if changed {
    fmt.printfln("turned %s id=%d \"%s\" %s", node.class, node.id, node.title, want ? "ON" : "OFF")
  } else {
    fmt.printfln("%s id=%d \"%s\" was already %s - left alone", node.class, node.id, node.title, want ? "ON" : "OFF")
  }
}

cli_wnd_select :: proc(session: ^Session, args: []string) {
  // `--at <offset>` is the escape hatch for a control the structural search cannot recognise: write the
  // row straight to that offset and notify, with no array to bounds-check it against. `wnd diff` is how
  // the offset is found in the first place.
  at_offset: i64 = -1
  parts := make([dynamic]string, 0, len(args), context.temp_allocator)
  scope_spec: string
  i := 0
  for i < len(args) {
    switch {
    case args[i] == "--at" && i + 1 < len(args):
      i += 1
      if v, ok := engine.parse_addr(args[i]); ok {
        at_offset = i64(v)
      } else {
        fmt.eprintfln("wnd select: --at %s is not a number.", args[i])
        return
      }
    case args[i] == "--in" && i + 1 < len(args):
      scope_spec, i = wnd_flag_value(args, i + 1)
    case:
      append(&parts, args[i])
    }
    i += 1
  }
  // The row is the LAST positional, so a title with spaces still works as the spec before it.
  if len(parts) < 2 {
    fmt.eprintln("usage: wnd select <title|#id|[path]|0xaddr> <row> [--in <window>] [--at <offset>]")
    fmt.eprintln("  row is 0-based, exactly as the client stores it.")
    return
  }
  row, row_ok := strconv.parse_int(parts[len(parts) - 1])
  if !row_ok || row < 0 {
    fmt.eprintfln("wnd select: '%s' is not a row number (0-based).", parts[len(parts) - 1])
    return
  }
  spec := strings.join(parts[:len(parts) - 1], " ", context.temp_allocator)

  nodes, tree_ok := wnd_require_tree(session)
  if !tree_ok {
    return
  }
  node, found := wnd_resolve_scoped(session, nodes, spec, scope_spec)
  if !found {
    return
  }

  // Two classes are refused rather than half-driven, because for them a field write is NOT what the
  // client's own setter does. Saying so is also recon: it tells us whether they ever turn up here.
  switch node.class {
  case "CWndTabCtrl":
    fmt.eprintln("wnd select: this is a tab control, and writing its index would desynchronise the UI.")
    fmt.eprintln("  CWndTabCtrl::SetCurSel hides the old tab's page, shows the new one, re-lays out every")
    fmt.eprintln("  page and moves the focus - so after a bare write the visible page and the stored index")
    fmt.eprintln("  disagree, and a later `wnd click` would be aimed into a hidden page. Not supported.")
    return
  case "CWndTreeCtrl":
    fmt.eprintln("wnd select: this is a tree control - its selection is a POINTER to an element")
    fmt.eprintln("  (m_pFocusElem), not a row index, so there is no row to write. Not supported.")
    return
  }

  handle := session.proc_info.handle

  if at_offset >= 0 {
    target := node.address + uintptr(at_offset)
    fmt.printfln(
      "wnd select: writing row %d to 0x%X (+0x%X) UNCHECKED - --at trusts you, not the object.",
      row,
      target,
      at_offset,
    )
    if !write_u32_at(handle, target, u32(row)) {
      fmt.eprintfln("wnd select: the write to 0x%X failed (error %d).", target, win.GetLastError())
      return
    }
    if remote_wnd_notify(session, node.parent, WNM_SELCHANGE, node.id, node.address, "wnd select") {
      fmt.printfln("sent WNM_SELCHANGE id=%d to 0x%X", node.id, node.parent)
    }
    return
  }

  // An item grid is driven through the client's own OnLButtonDown rather than by writing fields - its
  // selection is an array it allocates, so there is nothing to poke. See wnd_item_select_row.
  //
  // A REAL LIST BOX IS NEVER DRIVEN THIS WAY, and the class gate is what keeps the two apart. Both
  // readers are structural searches over the same object, so they can BOTH match one control - and on
  // the Forsaken Tower floor list they did. The grid path won by being first and then did the wrong
  // thing twice over: it synthesized a click at a point computed for a 10-wide icon grid (a list box
  // has one column and its own row height), and it was reading a dword that is not the selection at all
  // - it reported m_nCurSelect=1 while the field the CLIENT reads, confirmed in the disassembly of
  // CWndHeavenTower::OnChildNotify as [listbox + 0x140], held -1.
  //
  // RTTI already answers this, so ask it rather than letting search order decide. `wnd info` prints
  // both readings for exactly this kind of diagnosis; only the write has to commit to one.
  if node.class != "CWndListBox" {
    if _, is_grid := wnd_item_selection(session, node.address); is_grid {
      if wnd_item_select_row(session, node, row) {
        view, _ := wnd_item_selection(session, node.address)
        fmt.printfln("selected row %d in %s (m_nCurSelect=%d, %d row(s) in the selection array)",
          row, node.class, view.current, view.count)
      }
      return
    }
  }

  view, indirect, located := wnd_selection_target(session, node)
  if !located {
    fmt.eprintfln("wnd select: no list of rows was found in %s (or its children).", wnd_format_node(node))
    fmt.eprintln("  This control does not keep its selection in the shape CWndListBox does. Use")
    fmt.eprintln("  `wnd diff` on it, change the selection by hand, and re-run with --at <the offset>.")
    return
  }
  if row >= len(view.items) {
    // Hard refusal: this number ends up as an index into the client's own array.
    fmt.eprintfln("wnd select: row %d is out of range - the list holds %d row(s), so 0..%d.",
      row, len(view.items), len(view.items) - 1)
    return
  }
  if indirect {
    fmt.printfln("  (the rows live in a child at 0x%X - notifying for %s's own id)", view.window, node.class == "" ? "the control" : node.class)
  }

  // m_pFocusItem FIRST: the pair is only ever read together, and this order means a frame landing
  // between the two writes sees the OLD index with the NEW focus, which draws the old row - rather than
  // the new index with a stale focus, which is the combination CWndListBox::OnLButtonUp tests on.
  if !write_u32_at(handle, view.data_at + WND_LISTBOX_FOCUS_DELTA, u32(view.items[row])) {
    fmt.eprintfln("wnd select: the m_pFocusItem write failed (error %d).", win.GetLastError())
    return
  }
  if !write_u32_at(handle, view.data_at + WND_LISTBOX_SELECT_DELTA, u32(row)) {
    fmt.eprintfln("wnd select: the m_nCurSelect write failed (error %d).", win.GetLastError())
    return
  }
  fmt.printfln("selected row %d of %d in 0x%X (was %d)", row, len(view.items), view.window, view.selected)

  // The parent is what reads the selection back, and it wants the NAMED control's id - for a combo that
  // is the combo, not the inner list. pLResult is the LISTITEM, exactly as OnLButtonUp passes it.
  if !remote_wnd_notify(session, node.parent, WNM_SELCHANGE, node.id, view.items[row], "wnd select") {
    return
  }
  fmt.printfln("sent WNM_SELCHANGE id=%d to 0x%X", node.id, node.parent)
  if indirect {
    fmt.println("  note: a combo's own text label only repaints while its drop-down is open (the client")
    fmt.println("  gates that on m_bOpen), so the label may still read the old row. The value the parent")
    fmt.println("  reads back is the new one.")
  }
}

// ============================================================================
// CWndItemCtrl - the OTHER selection shape, and the one that crashed a client
// ============================================================================
//
// A CWndItemCtrl (the item grid in a shop / dust / exchange dialog) does not keep its selection the way
// CWndListBox does. It carries THREE things, all of which read "nothing" independently:
//
//     CDWordArray m_dwSelectAry;   // the selected INDICES. GetSelectedCount() is its size
//     CItemElem*  m_pFocusItem;    // NULL when nothing is focused
//     int         m_nCurSelect;    // -1 when nothing is selected
//
// This matters because pressing a dialog's confirm button while all three are empty is not a no-op:
// GetSelectedItem(0) is m_dwSelectAry.GetAt(0), which on an empty CDWordArray indexes a NULL m_pData.
// MEASURED 2026-08-12 - a replayed interaction whose recording contained no selection step pressed the
// confirm, the dialog closed, and the client died with SIGSEGV a moment later.
//
// THE OFFSETS ARE DERIVED, NOT PINNED. m_wndScrollBar is both a MEMBER of CWndItemCtrl and a child
// window in the tree, so its address gives away where the class's own members start: it sits 56 bytes
// past m_dwFrame (m_dwFrame, then the 20-byte CDWordArray, then m_bDrag, m_bVisibleCount, m_pFocusItem,
// m_nCurSelect, m_nFontHeight and three colours). Everything else is counted back from that, so this
// survives a rebuild that changes sizeof(CWndBase) - which is 0x26C here, nowhere near the 0x88 the
// CWndBase prefix ends at.
WND_ITEM_SCROLLBAR_DELTA :: 56 // m_wndScrollBar, from the start of the protected block
WND_ITEM_SELECT_ARY_DELTA :: 4 // m_dwSelectAry, same origin (its m_pData is 4 further on)
WND_ITEM_FOCUS_DELTA :: 32 // m_pFocusItem
WND_ITEM_CUR_SELECT_DELTA :: 36 // m_nCurSelect

Wnd_Item_Selection :: struct {
  control:  uintptr,
  block:    uintptr, // absolute address of m_dwFrame - everything above is measured from here
  count:    int, // m_dwSelectAry.m_nSize: how many rows are selected
  current:  int, // m_nCurSelect; -1 means none
  focus:    uintptr, // m_pFocusItem; 0 means none
}

// Read a CWndItemCtrl's selection, locating its members off its own scroll bar child. ok=false when the
// window is not one / has no scroll bar / the numbers do not read as a selection.
wnd_item_selection :: proc(session: ^Session, control: uintptr) -> (out: Wnd_Item_Selection, ok: bool) {
  if !session.attached || control < 0x10000 {
    return
  }
  handle := session.proc_info.handle
  for child in wnd_children(session, control) {
    node, valid := wnd_read_node(session, child)
    if !valid || node.class != "CWndScrollBar" {
      continue
    }
    if child <= control + WND_ITEM_SCROLLBAR_DELTA {
      continue // a scroll bar that is not this object's own member
    }
    block := child - WND_ITEM_SCROLLBAR_DELTA
    count, count_ok := read_u32_at(handle, block + WND_ITEM_SELECT_ARY_DELTA + 8) // m_nSize
    current, current_ok := read_u32_at(handle, block + WND_ITEM_CUR_SELECT_DELTA)
    if !count_ok || !current_ok {
      continue
    }
    selected := int(i32(count))
    cursor := int(i32(current))
    // The shape check: a plausible count, and an index that is either a real row or the -1 sentinel.
    if selected < 0 || selected > WND_LISTBOX_MAX_ITEMS || cursor < -1 {
      continue
    }
    return Wnd_Item_Selection {
        control = control,
        block = block,
        count = selected,
        current = cursor,
        focus = read_ptr_at(handle, block + WND_ITEM_FOCUS_DELTA, .U32),
      }, true
  }
  return
}

// Is anything at all selected? All three fields have to be empty for this to be false, because which of
// them a server-custom handler reads is not knowable from outside - so "safe to press" means none of
// them can produce an out-of-bounds read.
wnd_item_selection_empty :: proc(view: Wnd_Item_Selection) -> bool {
  return view.count == 0 && view.current < 0 && view.focus == 0
}

// --- selecting a row in an item grid --------------------------------------------------------------
//
// A CWndListBox selection is two field writes. An item grid's is NOT: the rows live in a CDWordArray
// whose RemoveAll frees its buffer, so there is no field to poke and no way to hand the client memory
// it will later delete[]. What there IS, though, is the client's own selection code - and it is virtual:
//
//     void CWndItemCtrl::OnLButtonDown( UINT nFlags, CPoint point )   // WndItemCtrl.h:134
//     { ... nItem = HitTest( point ); ...
//       m_dwSelectAry.RemoveAll(); m_dwSelectAry.Add( nItem );
//       m_nCurSelect = nItem; m_pFocusItem = pItemElem; ... notifies the parent }
//
// So we call THAT, through the same main-thread trampoline a press uses, with a synthesized point. The
// client allocates its own array, sets all four fields consistently and notifies the parent - which is
// the same "use the client's own path" trick `wnd menu` uses. nFlags is never read; `point` is
// everything. A point that hits no cell makes HitTest return -1 and the handler return, so a miss is a
// no-op rather than a hazard.
//
// SLOT 17, and it is PROVEN rather than counted. Counting CWndBase's virtuals in declaration order
// reproduces both known anchors exactly - Process at 9 and OnChildNotify/OnCommand at 43/44, which
// wndprobe and findwnd measured independently - and puts OnLButtonDown at 17. It was then confirmed
// live against three falsifiable predictions: CWndTitleBar and CWndMgr do not override it in the source
// and both read the same pointer (CWndBase::OnLButtonDown), while every class that does override it
// reads its own distinct one.
WND_LBUTTONDOWN_SLOT :: 17

// OnLButtonUp is declared immediately BEFORE OnLButtonDown in CWndBase, so it is the slot below.
// Also proven rather than counted: slot 16 of CWndItemCtrl's vtable disassembles to the exact opening
// of CWndItemCtrl::OnLButtonUp - the m_pItemContainer null-check, then `mov [this+0x284], 0` which is
// m_bDrag = FALSE at the member offset the rest of this file's arithmetic independently predicts, then
// HitTest and the -1 bail.
//
// It is not optional. OnLButtonDown SETS m_bDrag on any successful pick, and only OnLButtonUp clears
// it, so sending the down alone leaves the client believing a drag is in progress - and the next real
// mouse-up the user makes would finish a drag they never started. A click is a PAIR here.
WND_LBUTTONUP_SLOT :: 16
WND_ITEM_CELL :: 32 // the icon grid's cell size, from CWndItemCtrl::HitTest

// A CHECKBOX, read straight out of CWndButton::OnLButtonUp rather than guessed:
//
//   test byte [this+0x40], 0x8    <- m_dwStyle & WBS_CHECK   (0x40 IS the pinned wnd_style_off)
//   je   skip
//   xor  eax, eax
//   cmp  [this+0x130], eax
//   sete al
//   mov  [this+0x130], eax        <- m_bCheck = !m_bCheck
//   call [vtable+0xAC]            <- parent->OnChildNotify   (0xAC/4 = 43 = the pinned notify slot)
//
// Confirmed live on five controls against a screenshot of their real states, and every offset the
// disassembly names agrees with what findwnd already pinned.
//
// TWO THINGS FOLLOW, and both matter. The toggle is in the BUTTON's handler, before the notify - so
// synthesizing OnChildNotify on the parent (what `wnd click` does) notifies without ever flipping the
// box. And it is a TOGGLE, not a set: replaying a click on an already-ticked box turns it OFF. That is
// why "make sure it is on" cannot be expressed as a press, and needs its own verb.
WND_STYLE_CHECK :: 0x8
WND_BUTTON_CHECK_OFF :: 0x130

// How many cells across the grid is. GetClientRect() returns m_rectClient normalised to the origin
// (WndBase.cpp), and m_rectClient sits one CRect past m_rectWindow by the member order - the same
// derivation the rest of the prefix uses.
wnd_item_grid_width :: proc(session: ^Session, control: uintptr) -> (int, bool) {
  rect: [16]byte
  at := control + uintptr(session.layout.wnd_rect_off) + 0x10
  if _, ok := engine.read_into(session.proc_info.handle, at, rect[:]); !ok {
    return 0, false
  }
  left := int(i32(rd_u32le(rect[:], 0)))
  right := int(i32(rd_u32le(rect[:], 8)))
  width := (right - left) / WND_ITEM_CELL
  if width <= 0 || width > 64 {
    return 0, false
  }
  return width, true
}

// Put a row where the client's own HitTest will find it: the centre of its cell.
wnd_item_cell_point :: proc(grid_width, row: int) -> (x: i32, y: i32) {
  column := row % grid_width
  line := row / grid_width
  return i32(column * WND_ITEM_CELL + WND_ITEM_CELL / 2), i32(line * WND_ITEM_CELL + WND_ITEM_CELL / 2)
}

// Select `row` by clicking it, then CHECK it took. The check is the point: the grid geometry is not
// fully knowable from outside (a scrolled grid shifts every index), so rather than trust the arithmetic
// this reports what actually ended up selected and lets the caller refuse to carry on.
wnd_item_select_row :: proc(session: ^Session, control: Wnd_Node, row: int) -> bool {
  before, located := wnd_item_selection(session, control.address)
  if !located {
    fmt.eprintfln("  0x%X does not read as an item grid.", control.address)
    return false
  }
  grid_width, width_ok := wnd_item_grid_width(session, control.address)
  if !width_ok {
    fmt.eprintln("  the grid's client rect does not read as a usable width.")
    return false
  }
  x, y := wnd_item_cell_point(grid_width, row)
  if !remote_wnd_mouse_click(session, control.address, x, y, "item grid") {
    return false
  }
  after, still := wnd_item_selection(session, control.address)
  if !still {
    fmt.eprintln("  the grid went away while selecting.")
    return false
  }
  if after.current == row {
    return true
  }
  fmt.eprintfln("  selecting row %d did not take: m_nCurSelect is %d (was %d).", row, after.current, before.current)
  fmt.eprintfln("  The click landed at (%d,%d) in a %d-wide grid. If the grid is SCROLLED, every index", x, y, grid_width)
  fmt.eprintln("  shifts by the scroll position and the recorded row no longer names the same item.")
  return false
}

// The [x] in a window's own title bar.
//
// CWndTitleBar::OnChildNotify does nothing but forward to its parent (WndNeuz.cpp:214-218), so pressing
// this notifies the WINDOW with id 10000 and the window closes itself - the same path a person's click
// takes. Every titled window in this client carries one; verified by closing three different dialogs.
//
// The parent chain is checked rather than just the id, because a window that contains another dialog
// contains that dialog's [x] too - `wnd scope` alone would find two, and closing the wrong one is a
// silent and confusing failure. The button must hang off a CWndTitleBar that is THIS window's child.
WND_CLOSE_BUTTON_ID :: 10000

wnd_node_at :: proc(nodes: []Wnd_Node, address: uintptr) -> (node: Wnd_Node, ok: bool) {
  for candidate in nodes {
    if candidate.address == address {
      return candidate, true
    }
  }
  return
}

wnd_close_button_of :: proc(nodes: []Wnd_Node, window: Wnd_Node) -> (node: Wnd_Node, ok: bool) {
  for candidate in wnd_scope(nodes, window) {
    if candidate.id != WND_CLOSE_BUTTON_ID || candidate.class != "CWndButton" {
      continue
    }
    bar, found := wnd_node_at(nodes, candidate.parent)
    if !found || bar.class != "CWndTitleBar" || bar.parent != window.address {
      continue
    }
    return candidate, true
  }
  return
}

// Given a button, the window it would close - so a recorded click on an [x] can be written down as
// "close that window" instead of "press #10000", whose scope would be the title bar (titled "fuck" on
// this client) rather than anything a person would recognise.
wnd_window_closed_by :: proc(nodes: []Wnd_Node, address: uintptr) -> (node: Wnd_Node, ok: bool) {
  button, found := wnd_node_at(nodes, address)
  if !found || button.id != WND_CLOSE_BUTTON_ID {
    return
  }
  bar, bar_found := wnd_node_at(nodes, button.parent)
  if !bar_found || bar.class != "CWndTitleBar" {
    return
  }
  return wnd_node_at(nodes, bar.parent)
}

// Is this a tick-box, and is it ticked?
//
// `ok` is false for anything that is not a check-style button, and ALSO when m_bCheck reads as
// something other than 0 or 1. It is a BOOL the client only ever writes through the `sete` above, so a
// third value means WND_BUTTON_CHECK_OFF is pointing at the wrong member - which is exactly what a
// client patch would do, and is worth refusing over rather than toggling something unknown.
wnd_button_check :: proc(session: ^Session, node: Wnd_Node) -> (checked: bool, ok: bool) {
  if node.style & WND_STYLE_CHECK == 0 {
    return false, false
  }
  raw, read_ok := read_u32_at(session.proc_info.handle, node.address + WND_BUTTON_CHECK_OFF)
  if !read_ok || raw > 1 {
    return false, false
  }
  return raw == 1, true
}

// Make sure a tick-box is `want`, and do NOTHING if it already is. `changed` says which happened.
//
// The tick is applied by running the client's OWN CWndButton::OnLButtonUp, not by writing m_bCheck: the
// handler toggles the box, notifies the parent, and runs the radio-group logic as one indivisible thing
// in ONE frame, so the window's own idea of its state can never drift from the box being drawn. Writing
// the field would tick it visually and tell nobody.
//
// OnLButtonUp opens with `if (!IsPush()) return;`, and m_bPush is only true between a real down and up,
// so it is set first and PUT BACK afterwards - the same "leave no state behind" rule the drag flag
// taught us. Nothing else is touched.
wnd_button_set_check :: proc(session: ^Session, node: Wnd_Node, want: bool) -> (changed: bool, ok: bool) {
  now, readable := wnd_button_check(session, node)
  if !readable {
    fmt.eprintfln("  %s id=%d is not a tick-box (style 0x%X has no WBS_CHECK bit).", node.class, node.id, node.style)
    return false, false
  }
  if now == want {
    return false, true
  }
  handle := session.proc_info.handle
  push_at := node.address + uintptr(session.layout.wnd_push_off)
  before, _ := read_u32_at(handle, push_at)
  if !write_u32_at(handle, push_at, (before & 0xFFFFFF00) | 1) {
    fmt.eprintln("  could not mark the button pushed, so its handler would refuse to run.")
    return false, false
  }
  called := remote_wnd_mouse_button(session, node.address, 0, 0, WND_LBUTTONUP_SLOT, "tick-box")
  write_u32_at(handle, push_at, before)
  if !called {
    return false, false
  }
  after, still := wnd_button_check(session, node)
  if !still {
    fmt.eprintln("  the tick-box stopped reading as one while ticking it.")
    return false, false
  }
  if after != want {
    fmt.eprintfln("  ticking %s id=%d did not take: it is still %s.", node.class, node.id, after ? "ON" : "OFF")
    return false, false
  }
  return true, true
}

// The first descendant of `window` that carries an EMPTY item selection, if any. This is the check that
// stands between a replay and the crash above: a confirm button in a dialog whose grid has nothing
// picked is the one press that is known to take the client down.
wnd_empty_selection_under :: proc(
  session: ^Session,
  nodes: []Wnd_Node,
  window: Wnd_Node,
) -> (
  node: Wnd_Node,
  found: bool,
) {
  for candidate in wnd_scope(nodes, window) {
    if candidate.class != "CWndItemCtrl" {
      continue
    }
    view, located := wnd_item_selection(session, candidate.address)
    if located && wnd_item_selection_empty(view) {
      return candidate, true
    }
  }
  return
}

// ============================================================================
// wnd diff - watch one window's own bytes change
// ============================================================================
//
// `wnd info` dumps the bytes past the CWndBase prefix; this is the instrument that dump exists for.
// Change a selection by hand while it runs and the offset that carries it names itself, which is the
// way in for a server-custom control that wnd_listbox_at does not recognise.

WND_DIFF_LEN :: 0x400

cli_wnd_diff :: proc(session: ^Session, args: []string) {
  seconds := 15
  parts := make([dynamic]string, 0, len(args), context.temp_allocator)
  scope_spec: string
  i := 0
  for i < len(args) {
    switch {
    case args[i] == "--in" && i + 1 < len(args):
      scope_spec, i = wnd_flag_value(args, i + 1)
    case:
      append(&parts, args[i])
    }
    i += 1
  }
  // A trailing integer is the duration; anything else belongs to the spec.
  words := parts[:]
  if len(words) > 1 {
    if v, ok := strconv.parse_int(words[len(words) - 1]); ok && v > 0 {
      seconds = v
      words = words[:len(words) - 1]
    }
  }
  if len(words) == 0 {
    fmt.eprintln("usage: wnd diff <title|#id|[path]|0xaddr> [secs] [--in <window>]")
    return
  }
  nodes, tree_ok := wnd_require_tree(session)
  if !tree_ok {
    return
  }
  node, found := wnd_resolve_scoped(session, nodes, strings.join(words, " ", context.temp_allocator), scope_spec)
  if !found {
    return
  }

  previous := make([]byte, WND_DIFF_LEN)
  defer delete(previous)
  current := make([]byte, WND_DIFF_LEN)
  defer delete(current)
  // Partial, not whole: an object shorter than the window ends on an unmapped page, and the prefix we
  // do get is still the part worth watching.
  have := engine.read_into_partial(session.proc_info.handle, node.address, previous)
  if have == 0 {
    fmt.eprintfln("wnd diff: cannot read 0x%X.", node.address)
    return
  }
  fmt.printfln("wnd diff: %s", wnd_format_node(node))
  fmt.printfln("  watching %d bytes at 0x%X for %ds - change the selection now.", have, node.address, seconds)

  deadline := time.Duration(seconds) * time.Second
  start := time.tick_now()
  changes := 0
  for time.tick_since(start) < deadline {
    sync.mutex_unlock(&session.exec_mutex)
    time.sleep(30 * time.Millisecond)
    sync.mutex_lock(&session.exec_mutex)
    got := engine.read_into_partial(session.proc_info.handle, node.address, current)
    if got == 0 {
      fmt.println("  the window is gone.")
      return
    }
    // Report by DWORD rather than by byte: everything in a CWndBase subclass that a click moves is an
    // int, a BOOL or a pointer, so a byte-level report is three quarters noise.
    limit := min(int(have), int(got))
    for offset := 0; offset + 4 <= limit; offset += 4 {
      was := rd_u32le(previous, offset)
      now := rd_u32le(current, offset)
      if was == now {
        continue
      }
      fmt.printfln("  +0x%03X  %d -> %d   (0x%X -> 0x%X)", offset, i32(was), i32(now), was, now)
      changes += 1
    }
    copy(previous, current[:got])
    have = got
  }
  fmt.printfln("wnd diff: done, %d change(s).", changes)
  if changes == 0 {
    fmt.println("  nothing moved. The selection may live in a CHILD control - `wnd tree` under this one.")
  }
}

// The window that carries the main-thread hook: the first direct child of the root. Top-level windows
// are created with the UI and live as long as it does, so the hook can never outlive its host - which
// matters because uninstalling writes to that object. Every window in the tree gets the frame slot
// dispatched on it (CALL_CHILD_WND recurses), so the choice is about lifetime, nothing else.
wnd_trampoline_host :: proc(session: ^Session) -> (uintptr, bool) {
  root, ok := wnd_root(session)
  if !ok {
    return 0, false
  }
  children := wnd_children(session, root)

  // PREFER THE WORLD WINDOW, and take the first valid child only as a fallback.
  //
  // "The first direct child of the root" was chosen on the reasoning that a top-level window is created
  // with the UI and lives as long as it does. That does not hold here: on this server the first child is
  // CWndTaskBarExtended, a class that is not in the base source at all, and the root's child array was
  // MEASURED shifting under us - CWndWorld sat at index 5 in one walk of a live client and index 4 in
  // the next, which means a top-level window below it had been destroyed in between.
  //
  // A destroyed host is not a small problem: the hook is a vptr we wrote into that object, so the client
  // goes on dispatching through freed memory and dies on the next frame, nowhere near anything we did.
  // CWndWorld is the one window the client itself guarantees for the whole in-game session, and it is
  // stock rather than server-custom, so it is the honest choice. It is found the same structural way the
  // NPC menu is: the menu is a CWndMenu member of CWndWorld, so the menu's owner IS the world window.
  nodes := wnd_tree(session)
  if menu, found := wnd_find_mover_menu(nodes); found && menu.parent >= 0x10000 {
    if _, valid := wnd_read_node(session, menu.parent); valid {
      return menu.parent, true
    }
  }
  for child in children {
    if _, valid := wnd_read_node(session, child); valid {
      return child, true
    }
  }
  return 0, false
}

// ============================================================================
// wndprobe - measure which vtable slot the client calls every frame
// ============================================================================
//
// The trampoline needs one virtual that the main thread dispatches per frame THROUGH A POINTER.
// CWndBase::Process is the expected answer - CALL_CHILD_WND (WndBase.cpp:12) expands to
// `((CWndBase*)m_wndArray.GetAt(i))->Process()`, so it is a real vtable dispatch on every window in the
// tree, once a frame. But counting virtuals in a header to get its index is exactly the kind of guess
// that breaks on a rebuild, so this measures instead: hook EVERY slot with a stub that bumps a counter
// and jumps straight on to the original, watch for a moment, then put the vtable back.
//
// What comes out is better than "which slot is Process" - it is "which slots actually fire per frame",
// which is the property the trampoline needs. A slot ticking at roughly the frame rate is the answer.
cli_wndprobe :: proc(session: ^Session, args: []string) {
  nodes, ok := wnd_require_tree(session)
  if !ok {
    return
  }
  if !session.wnd_press_on {
    fmt.eprintln("wndprobe swaps a live window's vtable pointer for a moment, so it needs the same")
    fmt.eprintln("opt-in as the press itself: `wndpress on`. It restores the vtable before it returns.")
    return
  }
  millis := 400
  spec := ""
  i := 0
  for i < len(args) {
    if v, vok := strconv.parse_int(args[i]); vok && v >= 100 && v <= 5000 {
      millis = v
    } else {
      spec = args[i]
    }
    i += 1
  }

  // Probe a HIDDEN window by preference. That is not incidental - it is what makes the answer clean.
  // CWndBase::Process recurses through CALL_CHILD_WND with no visibility test, so it fires on a hidden
  // window; every paint/render virtual is gated on IsVisible and does not. So on a hidden window the
  // only slots that tick are the update-phase ones, which are exactly the ones it is safe to open a
  // window from. Probing a visible window would also light up the render-phase slots, and picking one
  // of those would mean creating UI in the middle of a D3D scene.
  target: Wnd_Node
  found := false
  hidden := false
  switch {
  case spec != "":
    target, found = wnd_resolve(session, spec, nodes)
    hidden = found && !target.on_screen
  case:
    // Top-level first: it is hooked for only a few hundred ms, but a window destroyed mid-probe is one
    // more thing that can go wrong, and top-level windows live as long as the UI.
    for want_top_level in ([2]bool{true, false}) {
      for n in nodes {
        if n.on_screen || n.depth < 1 {
          continue
        }
        if want_top_level && n.depth != 1 {
          continue
        }
        target, found, hidden = n, true, true
        break
      }
      if found {
        break
      }
    }
    if !found {
      host, hok := wnd_trampoline_host(session)
      if !hok {
        fmt.eprintln("the root has no child window to probe.")
        return
      }
      target, found = wnd_read_node(session, host)
      fmt.println("note: every window is on screen, so render-phase slots will show up too.")
    }
  }
  if !found {
    return
  }
  if !hidden {
    fmt.println("      prefer a run with something hidden (open then close a UI panel) for a clean read.")
  }

  fmt.printfln(
    "probing %d vtable slots of %s 0x%X (%s) for %dms ...",
    WND_VTABLE_SLOTS,
    target.path,
    target.address,
    hidden ? "hidden - update-phase slots only" : "on screen",
    millis,
  )
  counts, pok := remote_wnd_probe_slots(session, target.address, millis)
  if !pok {
    fmt.eprintln("the probe could not read its counters back - nothing was left hooked.")
    return
  }

  // A per-frame slot ticks tens of times in a few hundred ms. Anything called once (construction-ish)
  // or not at all is no use to us, so the bar is "fired repeatedly".
  best := -1
  hits := 0
  for slot in 0 ..< WND_VTABLE_SLOTS {
    if counts[slot] < 3 {
      continue
    }
    hits += 1
    fmt.printfln("  slot % -4d %d calls  (%.0f/s)", slot, counts[slot], f64(counts[slot]) * 1000.0 / f64(millis))
    // Prefer the LOWEST such slot: the render-side virtuals sit higher and can be called many times a
    // frame, while the update-side ones (Process) fire exactly once, which is what we want.
    if best < 0 {
      best = slot
    }
  }
  if hits == 0 {
    fmt.eprintln("no slot fired. The client is probably minimised, loading, or paused - it has to be")
    fmt.eprintln("rendering for this to measure anything. Try again in-game.")
    return
  }
  session.layout.wnd_frame_slot = i64(best)
  flyff_save_cfg(session.layout, flyff_cfg_path())
  fmt.printfln("wnd_frame_slot = %d  (saved to flyff.cfg)", best)
}

// wndpress | wndpress on|off -> opt in to `wnd click` / `wnd menu` actually injecting. Off by default
// and session-scoped (never saved), because the press can take the client down: it runs the client's UI
// code on our thread, and that code drives a D3D9 device created without D3DCREATE_MULTITHREADED. The
// full reasoning is on remote_wnd_press. Everything that only READS the tree ignores this.
cli_wndpress :: proc(session: ^Session, args: []string) {
  switch {
  case len(args) == 0:
    session.wnd_press_on = !session.wnd_press_on
  case len(args) == 1 && args[0] == "on":
    session.wnd_press_on = true
  case len(args) == 1 && args[0] == "off":
    session.wnd_press_on = false
  case:
    fmt.eprintln("usage: wndpress [on|off]")
    return
  }
  fmt.printfln("window press %s.", session.wnd_press_on ? "ON" : "OFF")
  if session.wnd_press_on {
    fmt.println("  The call runs on the CLIENT's main thread, via one hooked vtable slot on a live")
    fmt.println("  window (`wndprobe` pins which). Nothing in the image is written; the hook is one")
    fmt.println("  pointer in a heap object and is restored on detach.")
    if session.layout.wnd_frame_slot == 0 {
      fmt.println("  Run `wndprobe` first - no per-frame slot is pinned yet, so a press would refuse.")
    }
  } else {
    remote_wnd_trampoline_uninstall(session)
  }
}

// ============================================================================
// wnd menu - the NPC context menu, without opening it
// ============================================================================
//
// The menu that a left click on an NPC raises is CWndWorld::m_wndMenuMover, a real CWndMenu. Clicking
// one of its items walks CWndButton -> CWndMenu::OnCommand -> `m_pParentWnd->OnCommand(nID, dwMessage,
// this)` (WndControl.cpp:4636), landing in CWndWorld::OnCommand (WndWorld.cpp:4471). That handler gates
// on only two things:
//
//     if( pWndBase == &m_wndMenuMover && pFocusObj )
//
// - who sent it, and whether something is selected. There is NO visibility check, so the menu never has
// to be opened at all. The client itself relies on that: when an NPC has exactly one menu entry it skips
// the menu entirely and calls `OnCommand( nMenu, 0, &m_wndMenuMover )` directly (WndWorld.cpp:7413).
// That line is this command, verbatim - we are using the client's own shortcut, so `dwMessage` provably
// does not matter (it is unread in the whole handler; the client passes 0, a real click passes
// WM_LBUTTONUP, and we pass WM_LBUTTONUP to stay faithful to the click).
//
// This needs no new RVA: the sender is the menu object (already in the tree), `this` is its parent, and
// OnCommand is the vtable slot findwnd already derives.
//
// The item ids are stable constants, not pointers: the menu is built with
// `AppendMenu( 0, i, ... )` where `i` indexes m_abMoverMenu[], loaded from the server's character.txt
// `AddMenu <n>` lines (WndWorld.cpp:7388, 7403). So an id like 192 can be written into a script.

// Locate m_wndMenuMover structurally. CWndWorld has exactly one CWndMenu member, and every CWndMenu
// carries id 10, so "a menu whose parent is a top-level window" pins it without knowing any APP_* id.
//
// Package-level, and NOT to be re-derived anywhere: id 10 at depth 2 is only a candidate filter, and a
// live tree really does hold several. The tie-break on the owner being the World window is what makes
// this the mover menu rather than some other window's - a replay that skipped it picked a menu whose
// owner implements neither notify channel, and refused at the first step.
wnd_find_mover_menu :: proc(nodes: []Wnd_Node) -> (menu: Wnd_Node, ok: bool) {
  candidates := make([dynamic]Wnd_Node, 0, 4, context.temp_allocator)
  for n in nodes {
    if n.id == WND_MENU_ID && n.depth == 2 {
      append(&candidates, n)
    }
  }
  if len(candidates) == 1 {
    return candidates[0], true
  }
  if len(candidates) > 1 {
    // More than one top-level window owns a menu - name the one whose owner is the world window.
    for c in candidates {
      for n in nodes {
        if n.address == c.parent && strings.equal_fold(n.title, "World") {
          return c, true
        }
      }
    }
    fmt.eprintfln("%d menus are attached to a top-level window - pass the right one with --menu:", len(candidates))
    for c in candidates {
      fmt.eprintfln("  %s", wnd_format_node(c))
    }
    return
  }
  fmt.eprintln("no NPC menu (a CWndMenu, id 10, under a top-level window) in the tree.")
  fmt.eprintln("  The UI may not be up yet; `wnd tree --all` shows everything. --menu <spec> overrides.")
  return
}

// Is something selected? CWndWorld::OnCommand returns without doing anything when GetObjFocus() is
// NULL, and a silent no-op is the worst failure mode this command has, so it is checked up front.
// Also read by a replay (interaction.odin), which has the same no-op to avoid.
wnd_menu_focus :: proc(session: ^Session) -> (focus: uintptr, known: bool) {
  L := session.layout
  if L.world_rva == 0 || L.focus_off == 0 {
    return 0, false
  }
  world := read_ptr_at(session.proc_info.handle, session.proc_info.base + L.world_rva, .U32)
  if world < 0x10000 {
    return 0, false
  }
  return read_ptr_at(session.proc_info.handle, world + uintptr(L.focus_off), .U32), true
}

cli_wnd_menu :: proc(session: ^Session, args: []string) {
  // `--menu <spec>` overrides the structural search; everything else is the item (an id or a title).
  menu_spec: string
  force := false
  parts := make([dynamic]string, 0, len(args), context.temp_allocator)
  i := 0
  for i < len(args) {
    switch {
    case args[i] == "--menu" && i + 1 < len(args):
      menu_spec, i = wnd_flag_value(args, i + 1)
    case args[i] == "--force":
      force = true
    case:
      append(&parts, args[i])
    }
    i += 1
  }
  item_spec := strings.trim(strings.join(parts[:], " ", context.temp_allocator), "'\"")

  nodes, ok := wnd_require_tree(session)
  if !ok {
    return
  }
  menu: Wnd_Node
  found: bool
  if menu_spec != "" {
    menu, found = wnd_resolve(session, menu_spec, nodes)
  } else {
    menu, found = wnd_find_mover_menu(nodes)
  }
  if !found {
    return
  }
  // The menu's entries. They survive the menu closing - DeleteAllMenu runs when the NEXT one is built
  // (WndWorld.cpp:7248), not on hide - so this still lists the last NPC's list while it is shut.
  entries := make([dynamic]Wnd_Node, 0, 16, context.temp_allocator)
  for n in wnd_scope(nodes, menu) {
    if n.address != menu.address {
      append(&entries, n)
    }
  }

  // No item given: list what the menu holds. This is how the ids get discovered in the first place.
  if item_spec == "" {
    fmt.printfln("NPC menu %s 0x%X (owner 0x%X)  %s", menu.path, menu.address, menu.parent, menu.visible ? "OPEN" : "closed")
    for n in entries {
      fmt.printfln("  id=% -6d %s\"%s\"", n.id, n.pushed ? "<PUSHED> " : "", n.title)
    }
    if len(entries) == 0 {
      fmt.println("  (empty - the menu is built the first time it is opened, so open it once on the NPC")
      fmt.println("   you care about and re-run.)")
    } else {
      fmt.println("  fire one with `wnd menu <id>` - the ids come from the server's character.txt and")
      fmt.println("  are stable, the titles are not (the item objects are pooled and rewritten).")
      if !menu.visible {
        fmt.println("  NOTE: the menu is closed, so this is the list of whichever NPC opened it last.")
      }
    }
    return
  }

  // An integer is the menu id itself. Anything else is a title, resolved against whatever the menu
  // currently holds - which only works while the entries are the ones this NPC was built with.
  id: u32
  if v, vok := strconv.parse_int(item_spec); vok && v >= 0 {
    id = u32(v)
  } else {
    node, nok := wnd_resolve(session, item_spec, entries[:])
    if !nok {
      fmt.eprintln("  (the menu has to have been opened on this NPC at least once for a title to")
      fmt.eprintln("   resolve. `wnd menu` with no argument lists what is there now.)")
      return
    }
    id = node.id
    fmt.printfln("resolved \"%s\" -> id %d (hardcode the id; the titles are pooled and get rewritten)", node.title, id)
  }

  // Guard the id HARD. This is the only command that hands a raw number to client code which uses it
  // as an array index, so a wrong number is an out-of-bounds read inside the client: it takes the game
  // down instead of returning an error. Both checks below have to be got past.
  if id > WND_MENU_ID_MAX {
    fmt.eprintfln("id %d is not a menu index - refusing.", id)
    fmt.eprintln("  The client indexes a fixed array with it (Character::m_abMoverMenu, Project.h:448),")
    fmt.eprintln("  so an out-of-range id crashes the game rather than failing. Real ids are small;")
    fmt.eprintln("  `wnd menu` with no argument lists the ones this NPC actually offers.")
    return
  }
  if len(entries) > 0 && !force {
    match := false
    for n in entries {
      if n.id == id {
        match = true
        break
      }
    }
    if !match {
      fmt.eprintfln("id %d is not in the menu as it stands - refusing (--force sends it anyway).", id)
      for n in entries {
        fmt.eprintfln("  id=% -6d \"%s\"", n.id, n.title)
      }
      if !menu.visible {
        fmt.eprintln("  (the menu is closed, so that is the last NPC's list - --force if you know better.)")
      }
      return
    }
  }

  if focus, known := wnd_menu_focus(session); known && focus == 0 {
    fmt.eprintln("nothing is selected. CWndWorld::OnCommand returns immediately when GetObjFocus() is")
    fmt.eprintln("NULL, so this would do nothing - target the NPC first, then re-run.")
    return
  } else if !known {
    fmt.eprintln("warning: world_rva/focus_off are not pinned, so the selection could not be checked.")
    fmt.eprintln("  If nothing happens, the NPC was probably not selected (run `setup <name>`).")
  }

  before := len(nodes)
  // The menu is the SENDER, its owner is the receiver - exactly CWndMenu::OnCommand's own forward.
  if !remote_wnd_press(session, menu.parent, menu.address, id, false, true) {
    return
  }
  fmt.printfln("sent menu id %d to 0x%X (from menu 0x%X)", id, menu.parent, menu.address)

  sync.mutex_unlock(&session.exec_mutex)
  time.sleep(250 * time.Millisecond)
  sync.mutex_lock(&session.exec_mutex)
  after := wnd_tree(session)
  fmt.printfln("  windows %d -> %d", before, len(after))
  known_addresses: map[uintptr]bool
  defer delete(known_addresses)
  for n in nodes {
    known_addresses[n.address] = true
  }
  opened := 0
  for n in after {
    if !known_addresses[n.address] {
      fmt.printfln("  + OPEN  %s", wnd_format_node(n))
      opened += 1
    }
  }
  if opened == 0 {
    fmt.println("  no new window. Either this id is not in the NPC's menu, or the entry only sends a")
    fmt.println("  packet. `wnd menu` with the menu open shows the ids this NPC actually offers.")
  }
}
