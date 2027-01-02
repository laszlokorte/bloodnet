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

# WebGPU renderer loads `ui.wgsl` next to render.js; it is the same single-source WGSL as the
# native Linux shader.
got_wgsl=0
if [ -n "$src" ] && git -C "$src" rev-parse --quiet --verify "refs/tags/$ref" >/dev/null 2>&1; then
  if git -C "$src" show "$ref:pkg/ui/linux/shaders.wgsl.inc" > "$tmp_js/ui.wgsl" 2>/dev/null; then got_wgsl=1; fi
fi
if [ "$got_wgsl" -ne 1 ]; then
  if curl -fsSL "https://raw.githubusercontent.com/anomalyco/blood/$ref/pkg/ui/linux/shaders.wgsl.inc" -o "$tmp_js/ui.wgsl" 2>/dev/null; then got_wgsl=1; fi
fi
if [ "$got_wgsl" -ne 1 ]; then
  echo "web/build.sh: could not fetch ui shader (ui.wgsl) for $ref; set BLOOD_SRC to a Blood checkout" >&2
  exit 1
fi

mkdir -p "$out"
"$blood" build bloodnet.web --emit cdylib --target wasm32-unknown-unknown -o "$out/surface.wasm"
"$blood" build bloodnet.sim_web --emit cdylib --target wasm32-unknown-unknown -o "$out/simulation.wasm"
cp "$here/simulation-worker.js" "$here/simulation-transport.js" "$out/"
cp "$tmp_js"/abi.js "$tmp_js"/trap.js "$tmp_js"/host.js "$tmp_js"/window.js "$tmp_js"/render.js "$tmp_js"/editor.js "$tmp_js"/ui.wgsl "$out/"

# The WebGPU renderer is much slower than the Canvas 2D path in current browsers. Keep it
# available behind `?webgpu` but default to Canvas 2D so no shader is fetched at startup.
python3 - "$out/render.js" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "export async function renderer(back, fail, overlay = null) {\n  if (typeof navigator !== 'undefined' && navigator.gpu) {"
new = "export async function renderer(back, fail, overlay = null) {\n  // WebGPU is opt-in (`?webgpu`); Canvas 2D is faster in current browsers.\n  if (typeof navigator !== 'undefined' && navigator.gpu && new URLSearchParams(globalThis.location?.search ?? '').has('webgpu')) {"
if s.count(old) != 1:
    raise SystemExit("Unexpected renderer entry in render.js")
open(p, 'w').write(s.replace(old, new, 1))
PY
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
    if (movePt && !send(ev.move, 0, movePt[0], movePt[1], now, false)) return false
    if (tornDown || ui.dead) return false
    const before = !captureScroll && lastFrame ? frameDigest(lastFrame) : null
    const after = send(ev.scroll, modBits, sx, sy, now)"""
if old_dispatch not in s or s.count(old_dispatch) != 1:
    raise SystemExit("Unexpected scroll dispatch in host.js")
else:
    s = s.replace(old_dispatch, new_dispatch, 1)
old_scroll_result = """    const before = !captureScroll && lastFrame ? frameDigest(lastFrame) : null
    const after = send(ev.scroll, modBits, sx, sy, now)
    if (!after) return false
    return captureScroll || (before !== null && frameDigest(after) !== before)"""
new_scroll_result = """    return !!send(ev.scroll, modBits, sx, sy, now)"""
if s.count(old_scroll_result) != 1:
    raise SystemExit("Unexpected scroll result handling in host.js")
s = s.replace(old_scroll_result, new_scroll_result, 1)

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
      queueWheel(readPoint(e), sx, sy, modBits)
      e.preventDefault()
    }, { passive: false })"""
if s.count(old_listen) != 1:
    raise SystemExit("Unexpected wheel listener in host.js")
else:
    s = s.replace(old_listen, new_listen, 1)
def patch(source, old, new):
    if source.count(old) != 1:
        raise SystemExit(f"Unexpected Blood web host: {old}")
    return source.replace(old, new)

s = patch(s, "  function resize() {", """  let wheelRaf = 0
  let pendingWheel = null
  function flushWheel() {
    if (wheelRaf) cancelAnimationFrame(wheelRaf)
    wheelRaf = 0
    const pending = pendingWheel
    pendingWheel = null
    if (pending && (pending.dx !== 0 || pending.dy !== 0)) {
      dispatchScroll(pending.point, pending.dx, pending.dy, pending.mods)
    }
  }
  function queueWheel(point, dx, dy, mods) {
    if (pendingWheel && pendingWheel.mods !== mods) flushWheel()
    if (pendingWheel) {
      pendingWheel.point = point
      pendingWheel.dx = clampI32(pendingWheel.dx + dx)
      pendingWheel.dy = clampI32(pendingWheel.dy + dy)
    } else {
      pendingWheel = { point, dx, dy, mods }
    }
    if (!wheelRaf) {
      wheelRaf = requestAnimationFrame(() => {
        wheelRaf = 0
        const pending = pendingWheel
        pendingWheel = null
        if (pending && (pending.dx !== 0 || pending.dy !== 0)) {
          dispatchScroll(pending.point, pending.dx, pending.dy, pending.mods)
        }
      })
    }
  }

  function resize() {""")
s = patch(s, "function send(type = 0, mods = 0, a = 0, b = 0, now = performance.now()) {",  "function send(type = 0, mods = 0, a = 0, b = 0, now = performance.now(), paintFrame = true) {")
s = patch(s, "      paint(frame)\n      sync(frame, type === ev.down)", "      if (paintFrame) {\n        paint(frame)\n        sync(frame, type === ev.down)\n      }")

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
          (inSurface(e.target) || isRootTarget(e.target)) && /^[fp]$/i.test(e.key)) {
        e.preventDefault()
        send(ev.key, modifiers(e), e.key.codePointAt(0))
        return
      }
      if ((e.ctrlKey || e.metaKey) && !e.altKey && !e.isComposing && !e.defaultPrevented &&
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
# Inline canvas editors encode their display font size in the field height (font * 1.7);
# sync the DOM input font so styled-mode edits match the rendered canvas text size.
s = patch(s,
    """        const [x, y, w, h] = c.rect
        b.style.transform = `translate3d(${x}px,${y}px,0)`
        b.style.width = `${w}px`
        b.style.height = `${h}px`
""",
    """        const [x, y, w, h] = c.rect
        const transform = `translate3d(${x}px,${y}px,0)`
        const width = `${w}px`
        const height = `${h}px`
        if (b.style.transform !== transform) b.style.transform = transform
        if (b.style.width !== width) b.style.width = width
        if (b.style.height !== height) b.style.height = height
        if (input) {
          const fieldName = c.name ?? ''
          const inlineCanvas = fieldName === 'Edit label' || fieldName === 'Edit inscription'
          const fontSize = inlineCanvas ? `${Math.max(1, h / 1.7)}px` : '14px'
          const fontWeight = fieldName === 'Edit label' || fieldName === 'Label' ? '700' : '400'
          const fontFamily = fieldName === 'Edit label' ? 'system-ui, sans-serif' : 'ui-monospace, SFMono-Regular, Menlo, monospace'
          const padding = inlineCanvas ? '0px 4px' : '0px 8px'
          if (b.style.fontSize !== fontSize) b.style.fontSize = fontSize
          if (b.style.fontWeight !== fontWeight) b.style.fontWeight = fontWeight
          if (b.style.fontFamily !== fontFamily) b.style.fontFamily = fontFamily
          // Sidebar fields use 8pt insets; inline canvas editors use 4pt.
          if (b.style.padding !== padding) b.style.padding = padding
        }
""")
# Inline editors have accessible names for typography and keyboard routing, not placeholders.
s = patch(s,
    "const placeholder = readOnly ? '' : (c.name ?? '')",
    "const placeholder = readOnly || c.name === 'Edit label' || c.name === 'Edit inscription' ? '' : (c.name ?? '')")
# Forward right/middle mouse buttons and suppress the canvas context menu.
s = patch(s,
    "if (pointer !== null || e.button !== 0 || !e.isPrimary) return",
    "if (pointer !== null || !e.isPrimary || e.button < 0 || e.button > 2) return")
s = patch(s,
    "listen(surface, 'pointerleave', () => { if (pointer === null) send(ev.move, 0, -16, -16) })",
    """listen(surface, 'pointerleave', () => { if (pointer === null) send(ev.move, 0, -16, -16) })
    listen(surface, 'contextmenu', e => e.preventDefault())
    listen(surface, 'dragover', e => {
      if (tornDown || ui.dead || !e.dataTransfer?.types.includes('Files')) return
      e.preventDefault()
      e.dataTransfer.dropEffect = 'copy'
    })
    listen(surface, 'drop', e => {
      if (tornDown || ui.dead || !e.dataTransfer?.types.includes('Files')) return
      e.preventDefault()
      const file = e.dataTransfer.files[0]
      if (file) void ui.importFile(file)
    })""")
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
# Forward Tab from inline inscriptions and unmodified Up/Down from the search and frame-picker fields.
# Blood 0.0.28 routes focused text-input keys through the accessibility mirror's onKeyDown.
s = patch(s,
    """      const forward = inAccess(e.target) && (
        (e.key === 'Escape' && isEditableTarget(e.target)) ||
        (e.key === 'Enter' && isInputElement(e.target))
      )
""",
    """      const forward = inAccess(e.target) && (
        (e.key === 'Escape' && isEditableTarget(e.target)) ||
        (e.key === 'Enter' && isInputElement(e.target)) ||
        (e.key === 'Tab' && e.target?.ariaLabel === 'Edit inscription') ||
        (!e.shiftKey && (e.key === 'ArrowUp' || e.key === 'ArrowDown') &&
          (e.target?.ariaLabel === 'Search labels and inscriptions' ||
           e.target?.ariaLabel === 'Filter labeled frames'))
      )
""")
s = patch(s,
    "if (!e.repeat) send(ev.key, e.shiftKey ? 2 : 0, keyCode(e.key))",
    """// The host ABI uses 0xF700 and 0xF701 for Up and Down.
        const code = e.key === 'Tab' ? 9 : e.key === 'ArrowUp' ? 0xF700
          : e.key === 'ArrowDown' ? 0xF701 : keyCode(e.key)
        if (!e.repeat || code === 0xF700 || code === 0xF701) send(ev.key, e.shiftKey ? 2 : 0, code)""")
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
s = patch(s,
    """  runtimeReady = true

  function clearSchedule() {""",
    """  runtimeReady = true
  if (ui && typeof ui.setRefresh === 'function') ui.setRefresh(() => { if (!tornDown && !ui.dead) send() })

  function clearSchedule() {""")
# App-issued focus commands (such as Ctrl+F autofocusing the search field) must also take
# effect while the page itself owns focus (fresh load, or after clicking the canvas).
s = patch(s,
    "if (targetUsable && syncedFocus !== nextFocus && activeWasOwned) {",
    "const activeIsIdle = !active || active === document.body || active === document.documentElement\n        if (targetUsable && syncedFocus !== nextFocus && (activeWasOwned || activeIsIdle)) {")

open(p, "w").write(s)

# Draw at the platform font's natural width. Keep the enclosing panel clip, not
# the estimated text-run width, which can be narrower than the browser font.
from pathlib import Path
renderer = Path(p).with_name('render.js')
r = renderer.read_text()
start = r.index('    // Intersect with the shifted screen-space run box', r.index('function paintRun('))
end = r.index('    ink.font =', start)
r = r[:start] + r[end:]

# The stock Canvas 2D renderer ignores the canvas triangle pass, which made the app fall
# back to thousands of scanline strokes for ellipse fills. Draw triangles as batched path
# fills in each draw band before strokes, matching the GPU rank order.
tri_helpers = """const TRI_META_CLIP = 48
const TRI_META_FLAGS = 52

function scanTris(frame) {
  const count = validCount(frame.tris, frame.triCount, STRIDE.tri)
  const info = { base: 0, overlay: 0, maxBase: 0, maxOverlay: 0, baseBands: [], overlayBands: [] }
  if (!count) return info
  const data = new DataView(frame.tris.buffer, frame.tris.byteOffset, count * STRIDE.tri)
  for (let i = 0; i < count; i++) {
    const p = i * STRIDE.tri
    const flags = data.getUint32(p + TRI_META_FLAGS, true)
    const band = (flags >>> 8) & 0xff
    if ((flags & QUAD_OVERLAY) !== 0) {
      info.overlay++
      if (band > info.maxOverlay) info.maxOverlay = band
      if (!info.overlayBands[band]) info.overlayBands[band] = []
      info.overlayBands[band].push(i)
    } else {
      info.base++
      if (band > info.maxBase) info.maxBase = band
      if (!info.baseBands[band]) info.baseBands[band] = []
      info.baseBands[band].push(i)
    }
  }
  return info
}

function drawTris2d(ctx, frame, indices) {
  if (!indices || !indices.length) return
  const count = validCount(frame.tris, frame.triCount, STRIDE.tri)
  const data = new DataView(frame.tris.buffer, frame.tris.byteOffset, count * STRIDE.tri)
  ctx.save()
  try {
    reset2dPaintState(ctx)
    let open = false
    let fillStyle = null
    const flush = () => { if (open) { ctx.fill(); open = false } }
    for (const i of indices) {
      const p = i * STRIDE.tri
      const ax = data.getFloat32(p, true)
      const ay = data.getFloat32(p + 4, true)
      const bx = data.getFloat32(p + 8, true)
      const by = data.getFloat32(p + 12, true)
      const cx = data.getFloat32(p + 16, true)
      const cy = data.getFloat32(p + 20, true)
      if (!Number.isFinite(ax + ay + bx + by + cx + cy)) continue
      const color = decodePremulColor(data, p + 24)
      if (color === 'transparent') continue
      if (!open || color !== fillStyle) {
        flush()
        ctx.beginPath()
        ctx.fillStyle = color
        fillStyle = color
        open = true
      }
      ctx.moveTo(ax, ay)
      ctx.lineTo(bx, by)
      ctx.lineTo(cx, cy)
      ctx.closePath()
    }
    flush()
  } finally {
    ctx.restore()
  }
}

"""
anchor = 'export async function renderer(back, fail, overlay = null) {'
if r.count(anchor) != 1:
    raise SystemExit('Unexpected render.js renderer anchor')
r = r.replace(anchor, tri_helpers + anchor, 1)

old_counts = """    const baseShapeCount = part.baseCount + strokePart.baseCount
    const ovShapeCount = part.overlayCount + strokePart.overlayCount
    const baseBandMax = Math.max(part.baseMaxBand, strokePart.baseMaxBand)
    const ovBandMax = Math.max(part.ovMaxBand, strokePart.ovMaxBand)"""
new_counts = """    const triInfo = scanTris(frame)
    const baseShapeCount = part.baseCount + strokePart.baseCount + triInfo.base
    const ovShapeCount = part.overlayCount + strokePart.overlayCount + triInfo.overlay
    const baseBandMax = Math.max(part.baseMaxBand, strokePart.baseMaxBand, triInfo.maxBase)
    const ovBandMax = Math.max(part.ovMaxBand, strokePart.ovMaxBand, triInfo.maxOverlay)"""
if r.count(old_counts) != 1:
    raise SystemExit('Unexpected render.js shape counts')
r = r.replace(old_counts, new_counts, 1)

old_comp = """    const composite2dLayer = (target, wantOverlay, runsInfo = null, runBuckets = null) => {
      const qTotal = wantOverlay ? part.overlayCount : part.baseCount
      const sTotal = wantOverlay ? strokePart.overlayCount : strokePart.baseCount
      const hasRuns = !!(runsInfo && runsInfo.count > 0)
      if (!qTotal && !sTotal && !hasRuns) return"""
new_comp = """    const composite2dLayer = (target, wantOverlay, runsInfo = null, runBuckets = null) => {
      const qTotal = wantOverlay ? part.overlayCount : part.baseCount
      const sTotal = wantOverlay ? strokePart.overlayCount : strokePart.baseCount
      const triTotal = wantOverlay ? triInfo.overlay : triInfo.base
      const hasRuns = !!(runsInfo && runsInfo.count > 0)
      if (!qTotal && !sTotal && !triTotal && !hasRuns) return"""
if r.count(old_comp) != 1:
    raise SystemExit('Unexpected render.js composite header')
r = r.replace(old_comp, new_comp, 1)

r = r.replace("""      if (!sTotal && !hasRuns) {""", """      if (!sTotal && !triTotal && !hasRuns) {""", 1)
r = r.replace("""      if (!qTotal && !hasRuns) {""", """      if (!qTotal && !triTotal && !hasRuns) {""", 1)

old_top = """      const qMax = qTotal ? (wantOverlay ? part.ovMaxBand : part.baseMaxBand) : 0
      const sMax = sTotal ? (wantOverlay ? strokePart.ovMaxBand : strokePart.baseMaxBand) : 0
      const top = Math.max(qMax, sMax, hasRuns ? runsInfo.maxBand : 0)
      for (let b = 0; b <= top; b++) {
        const qn = bandCount(qCounts, qTotal, b)
        if (qn > 0) emitQuads(qOrder, qFirst ? qFirst[b] : qBase, qn)
        const sn = bandCount(sCounts, sTotal, b)
        if (sn > 0) emitStrokes(sOrder, sFirst ? sFirst[b] : sBase, sn)"""
new_top = """      const qMax = qTotal ? (wantOverlay ? part.ovMaxBand : part.baseMaxBand) : 0
      const sMax = sTotal ? (wantOverlay ? strokePart.ovMaxBand : strokePart.baseMaxBand) : 0
      const tMax = triTotal ? (wantOverlay ? triInfo.maxOverlay : triInfo.maxBase) : 0
      const top = Math.max(qMax, sMax, tMax, hasRuns ? runsInfo.maxBand : 0)
      for (let b = 0; b <= top; b++) {
        const qn = bandCount(qCounts, qTotal, b)
        if (qn > 0) emitQuads(qOrder, qFirst ? qFirst[b] : qBase, qn)
        if (triTotal > 0) drawTris2d(target, frame, wantOverlay ? triInfo.overlayBands[b] : triInfo.baseBands[b])
        const sn = bandCount(sCounts, sTotal, b)
        if (sn > 0) emitStrokes(sOrder, sFirst ? sFirst[b] : sBase, sn)"""
if r.count(old_top) != 1:
    raise SystemExit('Unexpected render.js draw band loop')
r = r.replace(old_top, new_top, 1)

# The stock Canvas 2D renderer draws every text run with one fillText call, so UI text
# that the layout engine wrapped into a taller run box (warnings, hints, labels) is drawn
# as a single overflowing line on the web. Preserve the trim-cap flag and draw wrapped
# runs line by line using the browser's own glyph metrics.
old_run_flag = "      align: rawAlign & 3,\n      overlay: (rawAlign & RUN_OVERLAY) !== 0,"
new_run_flag = "      align: rawAlign & 3,\n      trimCap: (rawAlign & 4) !== 0,\n      overlay: (rawAlign & RUN_OVERLAY) !== 0,"
if r.count(old_run_flag) != 1:
    raise SystemExit('Unexpected render.js run decode fields')
r = r.replace(old_run_flag, new_run_flag, 1)

old_paint_run = """function paintRun(ink, r, scale) {
  if (!hasRunBox(r)) return
  const { text, face, size, scaleY = 1, align, ink: fill, x, y, w, h, bounds, radii } = r
  ink.save()
  try {
    reset2dPaintState(ink)
    const clipState = clip(ink, bounds, radii)
    if (clipState === 'empty') return
    ink.font = (FACES[face] ?? FACES[0]).replace('{s}', String(size))
    ink.textAlign = ['left', 'center', 'right'][align] ?? 'left'
    ink.fillStyle = fill
    const tx = x + (align & 3) * w / 2
    const cy = Math.round((y + h / 2) * scale) / scale
    if (scaleY !== 1) {
      ink.translate(0, cy)
      ink.scale(1, scaleY)
      ink.fillText(text, tx, 0)
    } else {
      ink.fillText(text, tx, cy)
    }
  } finally {
    ink.restore()
  }
}"""
new_paint_run = """const RUN_WRAP_HEIGHT_RATIO = 2.2

function wrappedRunLines(ink, text, maxWidth) {
  const lines = []
  const paragraphs = String(text).split(/\\r\\n|\\r|\\n/)
  const limit = maxWidth > 0 ? maxWidth : Infinity
  const spaceW = ink.measureText(' ').width
  for (const para of paragraphs) {
    if (para.length === 0) {
      lines.push('')
      continue
    }
    let line = ''
    let lineW = 0
    const flush = () => {
      lines.push(line)
      line = ''
      lineW = 0
    }
    const appendWord = word => {
      const wordW = ink.measureText(word).width
      if (line.length === 0) {
        if (wordW <= limit) {
          line = word
          lineW = wordW
          return
        }
        let cur = ''
        let curW = 0
        for (const ch of Array.from(word)) {
          const cw = ink.measureText(ch).width
          if (cur.length > 0 && curW + cw > limit) {
            lines.push(cur)
            cur = ''
            curW = 0
          }
          cur += ch
          curW += cw
        }
        line = cur
        lineW = curW
        return
      }
      if (lineW + spaceW + wordW <= limit) {
        line += ' ' + word
        lineW += spaceW + wordW
        return
      }
      flush()
      appendWord(word)
    }
    for (const word of para.split(' ')) {
      if (word.length === 0) continue
      appendWord(word)
    }
    flush()
  }
  return lines
}

function paintRun(ink, r, scale) {
  if (!hasRunBox(r)) return
  const { text, face, size, scaleY = 1, align, ink: fill, x, y, w, h, bounds, radii } = r
  ink.save()
  try {
    reset2dPaintState(ink)
    const clipState = clip(ink, bounds, radii)
    if (clipState === 'empty') return
    ink.font = (FACES[face] ?? FACES[0]).replace('{s}', String(size))
    ink.textAlign = ['left', 'center', 'right'][align] ?? 'left'
    ink.textBaseline = 'middle'
    ink.fillStyle = fill
    const tx = x + (align & 3) * w / 2
    const wrapped = !r.trimCap && (h > size * RUN_WRAP_HEIGHT_RATIO || String(text).includes('\\n') || String(text).includes('\\r'))
    if (wrapped) {
      const lines = wrappedRunLines(ink, text, w)
      const count = Math.max(1, lines.length)
      const pitch = h / count
      for (let i = 0; i < lines.length; i++) {
        const cy = Math.round((y + (i + 0.5) * pitch) * scale) / scale
        if (scaleY !== 1) {
          ink.save()
          ink.translate(0, cy)
          ink.scale(1, scaleY)
          ink.fillText(lines[i], tx, 0)
          ink.restore()
        } else {
          ink.fillText(lines[i], tx, cy)
        }
      }
    } else {
      const cy = Math.round((y + h / 2) * scale) / scale
      if (scaleY !== 1) {
        ink.translate(0, cy)
        ink.scale(1, scaleY)
        ink.fillText(text, tx, 0)
      } else {
        ink.fillText(text, tx, cy)
      }
    }
  } finally {
    ink.restore()
  }
}"""
if r.count(old_paint_run) != 1:
    raise SystemExit('Unexpected render.js paintRun body')
r = r.replace(old_paint_run, new_paint_run, 1)
renderer.write_text(r)

# Persist the current drawing in browser localStorage; the Wasm side validates the
# serialized version before loading it back.
window_path = Path(p).with_name('window.js')
w = window_path.read_text()
w = patch(w, "  return {\n    get dead() { return dead },", """  const PERSIST_KEY = 'bloodnet.drawing'
  const TOOL_KEY = 'bloodnet.tool'
  let persistTimer = 0
  let lastPersisted = null
  let lastTool = null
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
  function persistTool() {
    if (dead) return
    try {
      if (typeof sessionStorage === 'undefined' || typeof e.surface_tool !== 'function') return
      const code = e.surface_tool(handle) >>> 0
      if (code !== lastTool) {
        sessionStorage.setItem(TOOL_KEY, String(code))
        lastTool = code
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
    persistTool()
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
  try {
    if (typeof sessionStorage !== 'undefined' && typeof e.set_surface_tool === 'function') {
      const savedTool = sessionStorage.getItem(TOOL_KEY)
      if (savedTool !== null) {
        const code = Number(savedTool)
        if (Number.isInteger(code) && code >= 0 && e.set_surface_tool(handle, code)) lastTool = code
      }
    }
  } catch {}

  return {
    get dead() { return dead },""")
w = patch(w, "      const nowNs = msToNs(now)\n      return guard(() => {\n        const ok = callExport(() => e.step_surface(", "      const nowNs = msToNs(now)\n      const frame = guard(() => {\n        const ok = callExport(() => e.step_surface(")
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
      if (kind !== 0) persistTool()
      schedulePersist()
      handleFileRequest()
      if (kind === EV.down || kind === EV.up || kind === EV.key || kind === EV.a11yAction) simulation.pump()
      return frame
    },
  }
}
""")
w = patch(w, """    close() {
      if (dead) return
      dead = true""", """    close() {
      if (dead) return
      simulation.stop()
      flushPersist()
      if (typeof window !== 'undefined' && typeof window.removeEventListener === 'function') {
        window.removeEventListener('pagehide', onPageHide)
        window.removeEventListener('beforeunload', onPageHide)
      }
      if (typeof document !== 'undefined' && typeof document.removeEventListener === 'function') {
        document.removeEventListener('visibilitychange', onVisibility)
      }
      dead = true""")
w = patch(w, """  return {
    get dead() { return dead },
    edit(now, id, command, anchor, caret, data = '', basis = undefined) {""", """  let refresh = null
  function readExportText(fn) {
    if (typeof fn !== 'function') return null
    let cap = 1024
    let ptr = alloc(cap)
    try {
      let n = fn(handle, ptr, cap) >>> 0
      if (n > cap) {
        e.blood_free(ptr, cap)
        ptr = 0
        cap = n
        ptr = alloc(cap)
        n = fn(handle, ptr, cap) >>> 0
      }
      if (n > 0 && n <= cap) return decoder.decode(new Uint8Array(e.memory.buffer, ptr, n))
      return null
    } finally {
      if (ptr) e.blood_free(ptr, cap)
    }
  }
  function downloadText(filename, mime, text) {
    if (typeof document === 'undefined' || typeof Blob === 'undefined' || typeof URL === 'undefined') return
    try {
      const blob = new Blob([text], { type: mime })
      const url = URL.createObjectURL(blob)
      const a = document.createElement('a')
      a.href = url
      a.download = filename
      a.style.display = 'none'
      document.body.appendChild(a)
      a.click()
      a.remove()
      if (typeof setTimeout === 'function') setTimeout(() => URL.revokeObjectURL(url), 0)
    } catch {}
  }
  let importInput = null
  function pickImportFile() {
    if (typeof document === 'undefined') return
    if (!importInput) {
      importInput = document.createElement('input')
      importInput.type = 'file'
      importInput.accept = '.json,.pnml,.xml,application/json,application/xml,text/xml'
      importInput.style.display = 'none'
      document.body.appendChild(importInput)
      importInput.addEventListener('change', () => {
        const file = importInput.files && importInput.files[0]
        importInput.value = ''
        if (file) void importFile(file)
      })
    }
    importInput.click()
  }
  async function importFile(file) {
    if (dead) return
    let ok = false
    try {
      const bytes = encoder.encode(await file.text())
      if (dead) return
      if (bytes.length) {
        const ptr = alloc(bytes.length)
        try {
          new Uint8Array(e.memory.buffer, ptr, bytes.length).set(bytes)
          ok = !!e.load_surface_json(handle, ptr, bytes.length) || !!e.load_surface_pnml(handle, ptr, bytes.length)
        } finally {
          e.blood_free(ptr, bytes.length)
        }
      }
    } catch {}
    if (dead) return
    if (!ok) {
      window.alert('Could not open drawing. Expected Bloodnet JSON or place/transition PNML.')
      return
    }
    lastPersisted = null
    schedulePersist()
    if (refresh) refresh()
  }
  let checkpointInput = null
  function pickCheckpointFile() {
    if (typeof document === 'undefined') return
    if (!checkpointInput) {
      checkpointInput = document.createElement('input')
      checkpointInput.type = 'file'
      checkpointInput.accept = '.json,application/json'
      checkpointInput.style.display = 'none'
      document.body.appendChild(checkpointInput)
      checkpointInput.addEventListener('change', () => {
        const file = checkpointInput.files && checkpointInput.files[0]
        checkpointInput.value = ''
        if (file) void openCheckpointFile(file)
      })
    }
    checkpointInput.click()
  }
  async function openCheckpointFile(file) {
    if (dead) return
    let bytes = null
    try { bytes = encoder.encode(await file.text()) } catch {}
    if (dead || !bytes || !bytes.length) return
    const ptr = alloc(bytes.length)
    let ok = false
    try {
      new Uint8Array(e.memory.buffer, ptr, bytes.length).set(bytes)
      ok = !!e.open_surface_checkpoint(handle, ptr, bytes.length)
    } finally {
      e.blood_free(ptr, bytes.length)
    }
    if (!ok) {
      window.alert('Could not open simulation checkpoint. Expected a Bloodnet checkpoint JSON file.')
      return
    }
    refresh?.()
    simulation.pump()
  }
  function handleFileRequest() {
    if (dead || typeof e.take_surface_file_request !== 'function') return
    const action = e.take_surface_file_request(handle) >>> 0
    if (!action) return
    if (action === 1) {
      const text = readExportText(e.save_surface_json)
      if (text !== null) downloadText('bloodnet.json', 'application/json', text)
      return
    }
    if (action === 2) {
      pickImportFile()
      return
    }
    if (action === 3) {
      const svg = readExportText(e.export_surface_svg)
      if (svg !== null) downloadText('bloodnet.svg', 'image/svg+xml', svg)
    } else if (action === 4) {
      const pnml = readExportText(e.export_surface_pnml)
      if (pnml !== null) downloadText('bloodnet.pnml', 'application/xml', pnml)
    } else if (action === 5) {
      const text = readExportText(e.take_surface_checkpoint_text)
      if (text !== null) downloadText('bloodnet.checkpoint.json', 'application/json', text)
    } else if (action === 6) {
      pickCheckpointFile()
    }
  }

  const simulation = simulationTransport(() => {
    if (dead || !callExport(() => e.take_surface_simulation_request(handle, 0, 0))) return null
    return callExport(() => readExportText(e.take_surface_simulation_request))
  }, (text, error) => {
    if (dead) return
    const bytes = encoder.encode(text)
    const cap = Math.max(bytes.length, 1)
    const ptr = alloc(cap)
    try {
      new Uint8Array(e.memory.buffer, ptr, bytes.length).set(bytes)
      callExport(() => e.accept_surface_simulation_reply(handle, ptr, bytes.length, error ? 1 : 0))
    } finally {
      e.blood_free(ptr, cap)
    }
    refresh?.()
  })

  return {
    get dead() { return dead },
    importFile,
    setRefresh(fn) { refresh = fn },
    edit(now, id, command, anchor, caret, data = '', basis = undefined) {""")
w = patch(w, """      return guard(() => {
        ensurePlane(planes.input, Math.max(payload.length, 1))
        if (payload.length > 0) new Uint8Array(e.memory.buffer, planes.input.ptr, payload.length).set(payload)
        return !!callExport(() => e.edit_surface(
          handle, id, nowNs, basisRev, command, anchor, caret,
          planes.input.ptr, payload.length,
        ))
      })
    },""", """      const ok = guard(() => {
        ensurePlane(planes.input, Math.max(payload.length, 1))
        if (payload.length > 0) new Uint8Array(e.memory.buffer, planes.input.ptr, payload.length).set(payload)
        return !!callExport(() => e.edit_surface(
          handle, id, nowNs, basisRev, command, anchor, caret,
          planes.input.ptr, payload.length,
        ))
      })
      simulation.pump()
      return ok
    },""")
w = "import { EV } from './abi.js'\nimport { simulationTransport } from './simulation-transport.js'\n" + w
window_path.write_text(w)
PY

echo "built $out (serve it on http://localhost and open index.html)"
