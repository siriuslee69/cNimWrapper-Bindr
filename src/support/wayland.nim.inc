# ---------------------------------------------------------------------------
# Bindr support: a Wayland connection
#
#   libwayland-client is opened when the program starts to use it. A program
#   built with this still starts where there is no Wayland: loadWayland()
#   answers false.
#
#   request   surface.commit()          -> wl_proxy_marshal_array_flags
#   event     listener.configure(...)   <- one C callback per event
#
# An exception cannot travel through C. A listener that raises has its
# exception kept, and `raiseWaylandErrors()` raises it after the dispatch.
# ---------------------------------------------------------------------------
import std/dynlib

type
  WlRaw = pointer
  WlMessage = object
    name, signature: cstring
    types: ptr UncheckedArray[ptr WlInterface]
  WlInterface* = object
    name: cstring
    version, methodCount: cint
    methods: ptr UncheckedArray[WlMessage]
    eventCount: cint
    events: ptr UncheckedArray[WlMessage]
  WlArray = object
    size, alloc: csize_t
    data: pointer
  WlDisplayConn* = object
    ## The connection. Closed when it goes out of scope; cannot be copied.
    raw: WlRaw

var
  wlLib: LibHandle = nil
  wlConnect: proc(name: cstring): WlRaw {.cdecl, gcsafe, raises: [].}
  wlDisconnect: proc(d: WlRaw) {.cdecl, gcsafe, raises: [].}
  wlDispatch, wlDispatchPending, wlRoundtrip, wlFlush, wlGetFd, wlGetError, wlPrepareRead,
    wlReadEvents: proc(d: WlRaw): cint {.cdecl, gcsafe, raises: [].}
  wlCancelRead: proc(d: WlRaw) {.cdecl, gcsafe, raises: [].}
  wlMarshal: proc(p: WlRaw; op: uint32; i: ptr WlInterface; version, flags: uint32; args: ptr uint64): WlRaw {.
    cdecl, gcsafe, raises: [].}
  wlAddListener: proc(p: WlRaw; table, data: pointer): cint {.cdecl, gcsafe, raises: [].}
  wlDestroyProxy: proc(p: WlRaw) {.cdecl, gcsafe, raises: [].}
  wlVersion: proc(p: WlRaw): uint32 {.cdecl, gcsafe, raises: [].}
  wlUserData: proc(p: WlRaw): pointer {.cdecl, gcsafe, raises: [].}
  wlPending: ref Exception = nil

proc `=destroy`*(d: WlDisplayConn) =
  if d.raw != nil: wlDisconnect(d.raw)
proc `=copy`*(a: var WlDisplayConn, b: WlDisplayConn) {.error.}
proc `=wasMoved`*(d: var WlDisplayConn) = d.raw = nil

proc loadWayland*(): bool =
  ## Opens libwayland-client. WAYLAND_CLIENT_LIB names another place.
  if wlLib != nil: return true
  for n in [getEnv("WAYLAND_CLIENT_LIB"), "libwayland-client.so.0", "libwayland-client.so"]:
    if n.len > 0 and wlLib == nil: wlLib = loadLib(n)
  if wlLib == nil: return false
  template take(slot: untyped, name: string) =
    slot = cast[typeof(slot)](wlLib.symAddr(name))
    if slot == nil:
      wlLib = nil
      return false
  take(wlConnect, "wl_display_connect")
  take(wlDisconnect, "wl_display_disconnect")
  take(wlDispatch, "wl_display_dispatch")
  take(wlDispatchPending, "wl_display_dispatch_pending")
  take(wlRoundtrip, "wl_display_roundtrip")
  take(wlFlush, "wl_display_flush")
  take(wlGetFd, "wl_display_get_fd")
  take(wlGetError, "wl_display_get_error")
  take(wlPrepareRead, "wl_display_prepare_read")
  take(wlReadEvents, "wl_display_read_events")
  take(wlCancelRead, "wl_display_cancel_read")
  take(wlMarshal, "wl_proxy_marshal_array_flags")
  take(wlAddListener, "wl_proxy_add_listener")
  take(wlDestroyProxy, "wl_proxy_destroy")
  take(wlVersion, "wl_proxy_get_version")
  take(wlUserData, "wl_proxy_get_user_data")
  result = true

proc connectWayland*(name: string = ""): WlDisplayConn =
  ## An empty connection (isNil) when there is no compositor to talk to.
  if loadWayland(): result.raw = wlConnect(if name.len == 0: nil else: cstring(name))

proc isNil*(d: WlDisplayConn): bool = d.raw == nil
proc unsafeHandle*(d: WlDisplayConn): pointer = d.raw
  ## For eglGetDisplay and vkCreateWaylandSurfaceKHR.

proc raiseWaylandErrors*() =
  if wlPending != nil:
    let e = wlPending
    wlPending = nil
    raise e

template wlGuard(body: untyped) =
  try: body
  except Exception as e:
    if wlPending == nil: wlPending = e

proc roundtrip*(d: WlDisplayConn): bool =
  ## Sends everything and waits until the compositor has answered it.
  result = wlRoundtrip(d.raw) >= 0
  raiseWaylandErrors()
proc dispatch*(d: WlDisplayConn): bool =
  ## Waits for events and hands them to the listeners.
  result = wlDispatch(d.raw) >= 0
  raiseWaylandErrors()
proc dispatchPending*(d: WlDisplayConn): bool =
  result = wlDispatchPending(d.raw) >= 0
  raiseWaylandErrors()
proc flush*(d: WlDisplayConn): bool = wlFlush(d.raw) >= 0
proc fileDescriptor*(d: WlDisplayConn): int = int(wlGetFd(d.raw))
proc errorCode*(d: WlDisplayConn): int = int(wlGetError(d.raw))
proc prepareRead*(d: WlDisplayConn): bool = wlPrepareRead(d.raw) == 0
proc readEvents*(d: WlDisplayConn): bool = wlReadEvents(d.raw) >= 0
proc cancelRead*(d: WlDisplayConn) = wlCancelRead(d.raw)

func wlBits(v: int32): uint64 {.inline.} = uint64(cast[uint32](v))
func wlBits(v: uint32): uint64 {.inline.} = uint64(v)
func wlBits(v: pointer): uint64 {.inline.} = cast[uint64](v)
func wlFixed(v: float64): int32 {.inline.} = int32(clamp(v, -8388607.0, 8388607.0) * 256.0)
func wlFloat(v: int32): float64 {.inline.} = float64(v) / 256.0
proc wlBytes(a: ptr WlArray): seq[byte] =
  if a != nil and a.size > 0 and a.data != nil:
    result = newSeq[byte](int(a.size))
    copyMem(addr result[0], a.data, result.len)
proc wlText(s: cstring): string = (if s == nil: "" else: $s)
