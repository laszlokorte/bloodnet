#!/usr/bin/env sh
# Builds the browser bundle for Bloodnet into ./dist:
#   surface.wasm + the zero-npm ui.web JS host + index.html
# Usage: sh web/build.sh [OUT_DIR]
# Needs: `blood` on PATH (or BLOOD=/path/to/blood), curl, and network access (or a local
# Blood checkout at the pinned ref in BLOOD_SRC).
set -eu

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
blood="${BLOOD:-blood}"
src="${BLOOD_SRC:-}"
out="${1:-$root/dist}"

# The JS host must match the pinned `ui` package: in v0.0.25 the wire encodes text sizes in
# 1/16 pt while newer checkouts decode 1/64 pt, which shrinks every label on the web.
ref="${BLOOD_UI_REF:-v0.0.25}"
if [ -f "$root/package.lock" ]; then
  found="$(awk '/name: "ui"/{f=1} f && /ref:/{gsub(/[",]/,""); print $2; exit}' "$root/package.lock" || true)"
  if [ -n "$found" ]; then ref="${found##*/}"; fi
fi

js_files="abi.js trap.js host.js window.js render.js editor.js"
tmp_js="$(mktemp -d)"
cleanup() { rm -rf "$tmp_js"; }
trap cleanup EXIT

got_js=0
if [ -n "$src" ] && [ -d "$src/pkg/ui/web/js" ] && git -C "$src" rev-parse --quiet --verify "refs/tags/$ref" >/dev/null 2>&1; then
  # A local checkout that has the exact tag: use its JS files from that tag.
  for f in $js_files; do
    git -C "$src" show "$ref:pkg/ui/web/js/$f" > "$tmp_js/$f" 2>/dev/null || { got_js=0; break; }
    got_js=1
  done
fi
if [ "$got_js" -ne 1 ]; then
  got_js=1
  for f in $js_files; do
    if ! curl -fsSL "https://raw.githubusercontent.com/anomalyco/blood/$ref/pkg/ui/web/js/$f" -o "$tmp_js/$f" 2>/dev/null; then
      got_js=0
      break
    fi
  done
fi
if [ "$got_js" -ne 1 ]; then
  echo "web/build.sh: could not fetch ui.web JS host for $ref; set BLOOD_SRC to a Blood checkout" >&2
  exit 1
fi

mkdir -p "$out"
"$blood" build bloodnet.web --emit cdylib --target wasm32-unknown-unknown -o "$out/surface.wasm"
cp "$tmp_js"/abi.js "$tmp_js"/trap.js "$tmp_js"/host.js "$tmp_js"/window.js "$tmp_js"/render.js "$tmp_js"/editor.js "$out/"
cp "$here/index.html" "$out/"
cp "$here/favicon.svg" "$out/"

# Patch the copied web host so modified wheel events reach the app instead of being dropped
# (the stock host ignores Ctrl/Cmd+wheel to leave browser zoom alone, and sends wheel with no
# modifier bits).
python3 - "$out/host.js" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()

old_dispatch = """  function dispatchScroll(movePt, sx, sy) {
    const now = movePt ? performance.now() : lastStepNow
    if (movePt && !send(ev.move, 0, movePt[0], movePt[1], now)) return false
    if (tornDown || ui.dead) return false
    const before = !captureScroll && lastFrame ? frameDigest(lastFrame) : null
    const after = send(ev.scroll, 0, sx, sy, now)"""
new_dispatch = """  function dispatchScroll(movePt, sx, sy, modBits = 0) {
    const now = movePt ? performance.now() : lastStepNow
    if (movePt && !send(ev.move, 0, movePt[0], movePt[1], now)) return false
    if (tornDown || ui.dead) return false
    const before = !captureScroll && lastFrame ? frameDigest(lastFrame) : null
    const after = send(ev.scroll, modBits, sx, sy, now)"""
if old_dispatch not in s or s.count(old_dispatch) != 1:
    raise SystemExit("Unexpected scroll dispatch in host.js")
else:
    s = s.replace(old_dispatch, new_dispatch, 1)

old_listen = """    listen(surface, 'wheel', e => {
      if (tornDown || ui.dead || e.defaultPrevented || e.ctrlKey || e.metaKey) return
      if (!Number.isFinite(e.deltaX) || !Number.isFinite(e.deltaY)) return
      const mult = e.deltaMode === 1 ? 24 : e.deltaMode === 2 ? (height || 600) : 1
      // EV_SCROLL uses content-motion sign (+a content right, +b content down); DOM wheel is viewport-offset.
      const dx = -e.deltaX * mult
      const dy = -e.deltaY * mult
      if (!Number.isFinite(dx) || !Number.isFinite(dy)) return
      const sx = clampI32(dx * 16)
      const sy = clampI32(dy * 16)
      if ((dx === 0 && dy === 0) || (sx === 0 && sy === 0)) return
      if (dispatchScroll(readPoint(e), sx, sy)) e.preventDefault()
    }, { passive: false })"""
new_listen = """    listen(surface, 'wheel', e => {
      if (tornDown || ui.dead || e.defaultPrevented) return
      if (!Number.isFinite(e.deltaX) || !Number.isFinite(e.deltaY)) return
      const mult = e.deltaMode === 1 ? 24 : e.deltaMode === 2 ? (height || 600) : 1
      // EV_SCROLL uses content-motion sign (+a content right, +b content down); DOM wheel is viewport-offset.
      // Modifier bits: 1 Cmd, 2 Shift, 4 Alt, 8 Ctrl (so Ctrl+wheel zooms and Alt+wheel rotates).
      const modBits = (e.metaKey ? 1 : 0) | (e.shiftKey ? 2 : 0) | (e.altKey ? 4 : 0) | (e.ctrlKey ? 8 : 0)
      const dx = -e.deltaX * mult
      const dy = -e.deltaY * mult
      if (!Number.isFinite(dx) || !Number.isFinite(dy)) return
      const sx = clampI32(dx * 16)
      const sy = clampI32(dy * 16)
      if ((dx === 0 && dy === 0) || (sx === 0 && sy === 0)) return
      if (dispatchScroll(readPoint(e), sx, sy, modBits)) e.preventDefault()
      else if (modBits !== 0) e.preventDefault()
    }, { passive: false })"""
if s.count(old_listen) != 1:
    raise SystemExit("Unexpected wheel listener in host.js")
else:
    s = s.replace(old_listen, new_listen, 1)
def patch(source, old, new):
    if source.count(old) != 1:
        raise SystemExit(f"Unexpected Blood web host: {old}")
    return source.replace(old, new)

s = patch(s, '  function point(type, e) {', """  function modifiers(e) {
    return (e.metaKey ? 1 : 0) | (e.shiftKey ? 2 : 0) | (e.altKey ? 4 : 0) | (e.ctrlKey ? 8 : 0)
  }
  function pointerMods(e) {
    const button = e.button === 2 ? 1 : e.button === 1 ? 2 : 0
    return modifiers(e) | (button << 16)
  }
  function point(type, e) {""")
for event in ('type', 'ev.down'):
    s = patch(s, f'send({event}, 0, pt[0], pt[1])', f'send({event}, pointerMods(e), pt[0], pt[1])')
anchor = '      const noMod = !e.metaKey && !e.ctrlKey && !e.altKey'
s = patch(s, anchor, """      if ((e.ctrlKey || e.metaKey) && !e.altKey && !e.isComposing && !e.defaultPrevented &&
          !isTextTarget(e.target) && (inSurface(e.target) || isRootTarget(e.target)) && /^[zyacxv]$/i.test(e.key)) {
        e.preventDefault()
        send(ev.key, modifiers(e), e.key.codePointAt(0))
        return
      }
""" + anchor)
# Platform fields are DOM inputs on the web; match the Blood UI monospace typography and
# compact inline field padding instead of the host's 13px system-ui default.
s = patch(s,
    "background: transparent; border: 0; padding: 0 10px; font: 13px system-ui; color: #efeff1; caret-color: #b9d5ff; border-radius: 6px;",
    "background: transparent; border: 0; padding: 0 4px; font: 14px ui-monospace, SFMono-Regular, Menlo, monospace; color: #f4f2ee; caret-color: #ff4258; border-radius: 4px;")
# Forward right/middle mouse buttons and suppress the canvas context menu.
s = patch(s,
    "if (pointer !== null || e.button !== 0 || !e.isPrimary) return",
    "if (pointer !== null || !e.isPrimary || e.button < 0 || e.button > 2) return")
s = patch(s,
    "listen(surface, 'pointerleave', () => { if (pointer === null) send(ev.move, 0, -16, -16) })",
    "listen(surface, 'pointerleave', () => { if (pointer === null) send(ev.move, 0, -16, -16) })\n    listen(surface, 'contextmenu', e => e.preventDefault())")
# Forward Delete/Backspace (mapped to the Blood host key codes) both from focused
# controls and from the canvas so the app can delete the current selection.
s = patch(s,
    """const keyCode = key => key === 'Enter' ? 13
  : key === 'Escape' ? 27
  : typeof key === 'string' && key.length === 1 ? key.codePointAt(0)
  : 0""",
    """const keyCode = key => key === 'Enter' ? 13
  : key === 'Escape' ? 27
  : key === 'Backspace' ? 127
  : key === 'Delete' ? 63272
  : typeof key === 'string' && key.length === 1 ? key.codePointAt(0)
  : 0""")
s = patch(s,
    """      if (e.key === 'Escape') {
        e.preventDefault()
        if (!e.repeat) send(ev.key, e.shiftKey ? 2 : 0, 27)
        else syncKeyMode()
      } else if (typeof e.key === 'string' && e.key.length === 1) {""",
    """      if (e.key === 'Delete' || e.key === 'Backspace') {
        e.preventDefault()
        if (!e.repeat) send(ev.key, e.shiftKey ? 2 : 0, e.key === 'Delete' ? 63272 : 127)
        else syncKeyMode()
      } else if (e.key === 'Escape') {
        e.preventDefault()
        if (!e.repeat) send(ev.key, e.shiftKey ? 2 : 0, 27)
        else syncKeyMode()
      } else if (typeof e.key === 'string' && e.key.length === 1) {""")
# Clicking inside an inline text field must keep its focus: let the native input handle
# pointer focus and caret placement instead of forwarding a canvas press/cancel.
s = patch(s,
    """      if (isInputElement(e.target)) {
        if (point(ev.down, e)) send(ev.cancel)
        return
      }
""",
    """      if (isInputElement(e.target)) {
        return
      }
""")
# Forward Enter from a focused platform text field so the app can confirm inline edits.
s = patch(s,
    """      if (e.key === 'Tab') {
        setClass('pointer-focus', false)
        if (wasPointer) send(ev.key, 0, 0)
      }
""",
    """      if (e.key === 'Enter') {
        e.preventDefault()
        if (!e.repeat) send(ev.key, e.shiftKey ? 2 : 0, 13)
        return
      }
      if (e.key === 'Tab' && e.target?.ariaLabel === 'Edit inscription') {
        e.preventDefault()
        setClass('pointer-focus', false)
        if (!e.repeat) send(ev.key, e.shiftKey ? 2 : 0, 9)
        return
      }
      if (e.key === 'Tab') {
        setClass('pointer-focus', false)
        if (wasPointer) send(ev.key, 0, 0)
      }
""")
# Forward Tab while a pointer drag is held so the app can toggle edge creation modes
# instead of letting the browser move focus away from the canvas.
s = patch(s,
    """    listen(window, 'keydown', e => {
      if (tornDown || ui.dead) return
""",
    """    listen(window, 'keydown', e => {
      if (tornDown || ui.dead) return
      if (pointer !== null && e.key === 'Tab' && !e.metaKey && !e.ctrlKey && !e.altKey && !e.isComposing && !e.defaultPrevented) {
        e.preventDefault()
        if (!e.repeat) send(ev.key, e.shiftKey ? 2 : 0, 9)
        return
      }
""")
open(p, "w").write(s)

# Draw at the platform font's natural width. Keep the enclosing panel clip, not
# the estimated text-run width, which can be narrower than the browser font.
from pathlib import Path
renderer = Path(p).with_name('render.js')
r = renderer.read_text()
start = r.index('    // Intersect with the shifted screen-space run box', r.index('function paintRun('))
end = r.index('    ink.font =', start)
renderer.write_text(r[:start] + r[end:])

# Persist the current drawing in browser localStorage; the Wasm side validates the
# serialized version before loading it back.
window_path = Path(p).with_name('window.js')
w = window_path.read_text()
w = patch(w, "  return {\n    get dead() { return dead },", """  const PERSIST_KEY = 'bloodnet.drawing'
  let persistTimer = 0
  let lastPersisted = null
  function persistSaveNow() {
    if (dead) return
    try {
      if (typeof localStorage === 'undefined' || typeof e.save_surface_json !== 'function') return
      let cap = 1024
      let ptr = alloc(cap)
      try {
        let n = e.save_surface_json(handle, ptr, cap) >>> 0
        if (n > cap) {
          e.blood_free(ptr, cap)
          ptr = 0
          cap = n
          ptr = alloc(cap)
          n = e.save_surface_json(handle, ptr, cap) >>> 0
        }
        if (n > 0 && n <= cap) {
          const text = decoder.decode(new Uint8Array(e.memory.buffer, ptr, n))
          if (text !== lastPersisted) {
            localStorage.setItem(PERSIST_KEY, text)
            lastPersisted = text
          }
        }
      } finally {
        if (ptr) e.blood_free(ptr, cap)
      }
    } catch {}
  }
  function schedulePersist() {
    if (persistTimer || typeof setTimeout !== 'function') return
    persistTimer = setTimeout(() => { persistTimer = 0; persistSaveNow() }, 200)
  }
  function flushPersist() {
    if (persistTimer) {
      if (typeof clearTimeout === 'function') clearTimeout(persistTimer)
      persistTimer = 0
    }
    persistSaveNow()
  }
  const onPageHide = () => flushPersist()
  const onVisibility = () => {
    if (typeof document !== 'undefined' && document.visibilityState === 'hidden') flushPersist()
  }
  if (typeof window !== 'undefined' && typeof window.addEventListener === 'function') {
    window.addEventListener('pagehide', onPageHide)
    window.addEventListener('beforeunload', onPageHide)
  }
  if (typeof document !== 'undefined' && typeof document.addEventListener === 'function') {
    document.addEventListener('visibilitychange', onVisibility)
  }
  try {
    if (typeof localStorage !== 'undefined' && typeof e.load_surface_json === 'function') {
      const saved = localStorage.getItem(PERSIST_KEY)
      if (saved) {
        const bytes = encoder.encode(saved)
        if (bytes.length) {
          const ptr = alloc(bytes.length)
          let ok = false
          try {
            new Uint8Array(e.memory.buffer, ptr, bytes.length).set(bytes)
            ok = !!e.load_surface_json(handle, ptr, bytes.length)
          } finally {
            e.blood_free(ptr, bytes.length)
          }
          if (ok) lastPersisted = saved
        }
      }
    }
  } catch {}

  return {
    get dead() { return dead },""")
w = patch(w, "      return guard(() => {\n        const ok = e.step_surface(", "      const frame = guard(() => {\n        const ok = e.step_surface(")
w = patch(w, """          runBytes: viewBytes(planes.runs, nr),
          runs,
        }
      })
    },
  }
}
""", """          runBytes: viewBytes(planes.runs, nr),
          runs,
        }
      })
      schedulePersist()
      return frame
    },
  }
}
""")
w = patch(w, """    close() {
      if (dead) return
      dead = true""", """    close() {
      if (dead) return
      flushPersist()
      if (typeof window !== 'undefined' && typeof window.removeEventListener === 'function') {
        window.removeEventListener('pagehide', onPageHide)
        window.removeEventListener('beforeunload', onPageHide)
      }
      if (typeof document !== 'undefined' && typeof document.removeEventListener === 'function') {
        document.removeEventListener('visibilitychange', onVisibility)
      }
      dead = true""")
window_path.write_text(w)
PY

echo "built $out (serve it on http://localhost and open index.html)"
