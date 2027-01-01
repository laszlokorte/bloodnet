// Run after web/build.sh: node web/simulation-worker.test.mjs [dist-directory]
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { resolve } from 'node:path'
import { pathToFileURL } from 'node:url'

const dist = resolve(process.argv[2] ?? 'dist')
let receive
const messages = []
globalThis.self = {
  addEventListener(type, handler) {
    assert.equal(type, 'message')
    receive = handler
  },
  postMessage(message) { messages.push(message) },
}
globalThis.fetch = async url => new Response(await readFile(url))
// Import as a module even on Node versions that default .js files to CommonJS.
const worker = await readFile(resolve(dist, 'simulation-worker.js'), 'utf8')
const base = JSON.stringify(pathToFileURL(resolve(dist, 'simulation-worker.js')).href)
await import(`data:text/javascript,${encodeURIComponent(worker.replace('import.meta.url', base))}`)

let id = 0
async function send(command, version = 1) {
  return sendRaw(JSON.stringify({ version, command }))
}

async function sendRaw(request) {
  await receive({ data: { id: ++id, request } })
  const message = messages.shift()
  assert.equal(message.id, id)
  assert.equal(message.error, undefined)
  const response = JSON.parse(message.response)
  assert.equal(response.version, 1)
  return response.reply
}

assert.equal(await send('Snapshot'), 'NoSession')
assert.equal(await send('Snapshot', 99), 'UnsupportedVersion')
const load = { Load: { 0: {
  version: 1,
  places: [10],
  initial: [],
  transitions: [{ id: 20 }],
} } }
assert.equal(await send(load), 'Loaded')
assert.deepEqual(await send('Transitions'), { Transitions: { 0: [20] } })
assert.equal(await send({ Query: { transition: 20, budget: 10001 } }), 'BudgetExceeded')
assert.deepEqual(await send({ Query: { transition: 20, budget: 0 } }), { Query: { 0: 'Pending' } })
const reply = await send({ Query: { transition: 20, budget: 1 } })
const candidate = reply.Query[0].Found[0]
assert.equal(candidate.transition, 20)
const fired = await send({ Fire: { candidates: [candidate.id] } })
assert.equal(fired.Fired[0].step, 1)
assert.equal((await send('Snapshot')).Snapshot[0].step, 1)
assert.deepEqual(await send({ Fire: { candidates: [candidate.id] } }), { SessionError: { 0: 'UnknownCandidate' } })
assert.equal(await send(load), 'Loaded')
const replacement = (await send({ Query: { transition: 20, budget: 1 } })).Query[0].Found[0]
assert.notEqual(replacement.id, candidate.id)
assert.deepEqual(await send({ Fire: { candidates: [candidate.id] } }), { SessionError: { 0: 'UnknownCandidate' } })
assert.equal((await send('Snapshot')).Snapshot[0].step, 0)
// A deferred list drain and an ordinary claim share a place in one concurrent step.
const integer = n => ({ Integer: { 0: n } })
const literal = n => ({ Literal: { 0: integer(n) } })
const listInput = { arc: 99, place: 10, pattern: { List: { 0: [literal(9)] } } }
assert.equal(await send({ Load: { 0: {
  version: 1,
  places: [10],
  initial: [4, 12, 9].map(n => ({ place: 10, value: integer(n) })),
  transitions: [
    { id: 20, inputs: [{ place: 10, mode: 'Consume', pattern: literal(4) }] },
    { id: 21, list_inputs: [listInput, { ...listInput, pattern: { List: { 0: [literal(12)] } } }] },
    { id: 22, list_inputs: [{ ...listInput, arc: 100 }] },
  ],
} } }), 'Loaded')
async function candidateFor(transition) {
  return (await send({ Query: { transition, budget: 10 } })).Query[0].Found[0]
}
const ordinary = await candidateFor(20)
const drain = await candidateFor(21)
const competing = await candidateFor(22)
assert.equal(drain.deferred_list_input, true)
const conflict = await send({ Fire: { candidates: [drain.id, competing.id] } })
assert.deepEqual(conflict.SessionError[0].Step[0].CompetingListDrains, { place: 10 })
assert.equal((await send('Snapshot')).Snapshot[0].step, 0)
const drained = (await send({ Fire: { candidates: [drain.id, ordinary.id] } })).Fired[0]
assert.equal(drained.step, 1)
assert.deepEqual(drained.events.map(e => [e.transition, e.value.Integer[0]]), [[21, 12], [21, 9], [20, 4]])
assert.deepEqual((await send('Snapshot')).Snapshot[0].tokens, [])

// Exercise the actual editor export, not just a hand-authored runtime package.
const { instance: { exports: surface } } = await WebAssembly.instantiate(
  await readFile(resolve(dist, 'surface.wasm')), {},
)
const handle = surface.open_surface(800, 600, false)
const encoder = new TextEncoder()
const decoder = new TextDecoder()
const cap = 1024 * 1024
const ptr = surface.blood_alloc(cap, 16)
function readSurface(fn) {
  const size = fn(handle, ptr, cap)
  assert.ok(size > 0 && size <= cap)
  return decoder.decode(new Uint8Array(surface.memory.buffer, ptr, size))
}
try {
  const drawing = JSON.parse(readSurface(surface.save_surface_json))
  const edge = drawing.net.arcs[0]
  const place = drawing.net.places.find(p => p.id.raw === edge.from.raw)
  place.inscriptions = [{ text: '{}', dx: 0, dy: 0 }]
  const bytes = encoder.encode(JSON.stringify(drawing))
  new Uint8Array(surface.memory.buffer, ptr, bytes.length).set(bytes)
  assert.ok(surface.load_surface_json(handle, ptr, bytes.length))
  const before = readSurface(surface.save_surface_json)
  assert.equal(await sendRaw(readSurface(surface.export_surface_simulation)), 'Loaded')
  const result = await send({ Query: { transition: edge.to.raw, budget: 10 } })
  const selected = result.Query[0].Found[0]
  const step = (await send({ Fire: { candidates: [selected.id] } })).Fired[0]
  assert.equal(step.step, 1)
  const snapshot = (await send('Snapshot')).Snapshot[0]
  const panel = await readFile(resolve(dist, 'simulation-panel.js'), 'utf8')
  const { placePreview } = await import(`data:text/javascript,${encodeURIComponent(panel)}`)
  const rows = placePreview(snapshot, step.events)
  assert.deepEqual(rows.find(row => row.place === place.id.raw), { place: place.id.raw, count: 0, consumed: true, produced: false })
  const target = step.events.find(event => event.kind === 'Produced').place
  assert.deepEqual(rows.find(row => row.place === target), { place: target, count: 1, consumed: false, produced: true })
  for (const preview of [rows, []]) {
    const data = encoder.encode(JSON.stringify(preview))
    new Uint8Array(surface.memory.buffer, ptr, data.length).set(data)
    assert.ok(surface.set_surface_simulation_preview(handle, ptr, data.length))
    assert.equal(readSurface(surface.save_surface_json), before)
  }
  edge.tip_to = 'Double'
  edge.inscriptions = [{ text: '[]', dx: 0, dy: 0 }]
  const listDrawing = encoder.encode(JSON.stringify(drawing))
  new Uint8Array(surface.memory.buffer, ptr, listDrawing.length).set(listDrawing)
  assert.ok(surface.load_surface_json(handle, ptr, listDrawing.length))
  assert.equal(await sendRaw(readSurface(surface.export_surface_simulation)), 'Loaded')
  const listCandidate = await candidateFor(edge.to.raw)
  assert.equal(listCandidate.deferred_list_input, true)
  const listStep = (await send({ Fire: { candidates: [listCandidate.id] } })).Fired[0]
  assert.equal(listStep.events.find(event => event.kind === 'Consumed').place, place.id.raw)
} finally {
  surface.blood_free(ptr, cap)
  surface.close_surface(handle)
}
console.log('Simulation worker smoke test passed')
