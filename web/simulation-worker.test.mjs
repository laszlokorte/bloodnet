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
assert.equal(await send({ SetBreakpoints: { rules: [
  { id: 1, condition: { Place: { place: 10, event: 'Consumed', value: integer(9) } } },
  { id: 2, condition: { Transition: { transition: 20 } } },
  { id: 3, enabled: false, condition: { Place: { place: 10, event: 'Consumed', value: integer(9) } } },
] } }), 'BreakpointsSet')
const conflict = await send({ Fire: { candidates: [drain.id, competing.id] } })
assert.deepEqual(conflict.SessionError[0].Step[0].CompetingListDrains, { place: 10 })
assert.equal((await send('Snapshot')).Snapshot[0].step, 0)
const checkpoint = (await send('ExportCheckpoint')).Checkpoint[0]
const drained = (await send({ Fire: { candidates: [drain.id, ordinary.id] } })).Fired[0]
assert.equal(drained.step, 1)
assert.deepEqual(drained.breakpoint_hits.map(hit => [hit.breakpoint, hit.token_event, hit.firing]), [[1, 1, null], [2, null, 1]])
assert.deepEqual(drained.events.map(e => [e.transition, e.value.Integer[0]]), [[21, 12], [21, 9], [20, 4]])
assert.deepEqual((await send('Snapshot')).Snapshot[0].tokens, [])

assert.equal(await send({ ImportCheckpoint: { 0: { ...checkpoint, version: 99 } } }), 'InvalidCheckpoint')
assert.equal((await send('Snapshot')).Snapshot[0].step, 1)
assert.equal(await send({ ImportCheckpoint: { 0: checkpoint } }), 'CheckpointRestored')
assert.deepEqual((await send('Snapshot')).Snapshot[0], checkpoint.marking)
assert.deepEqual(await send({ Fire: { candidates: [drain.id] } }), { SessionError: { 0: 'UnknownCandidate' } })
const restoredOrdinary = await candidateFor(20)
const restoredDrain = await candidateFor(21)
const resumed = (await send({ Fire: { candidates: [restoredDrain.id, restoredOrdinary.id] } })).Fired[0]
assert.deepEqual(resumed, drained)

// List-mode matching backtracks over subsets/permutations instead of greedily picking tokens.
const backtrackPackage = {
  version: 1,
  places: [10, 20],
  initial: [1, 2].map(n => ({ place: 10, value: integer(n) })),
  transitions: [{
    id: 30,
    list_inputs: [{ arc: 99, place: 10, pattern: { List: { 0: [literal(2), literal(1)] } } }],
    outputs: [{ place: 20, expression: [literal(42)] }],
  }],
}
assert.equal(await send({ Load: { 0: backtrackPackage } }), 'Loaded')
const backtrackCandidate = (await send({ Query: { transition: 30, budget: 10 } })).Query[0].Found[0]
assert.equal((await send({ Fire: { candidates: [backtrackCandidate.id] } })).Fired[0].step, 1)
const backtrackSnapshot = (await send('Snapshot')).Snapshot[0]
assert.deepEqual(backtrackSnapshot.tokens, [{ occurrence: 3, place: 20, value: integer(42) }])

// Autoplay: one deterministic firing per AutoStep, pausing on breakpoint hits.
const autoPackage = {
  version: 1,
  places: [10],
  initial: [],
  transitions: [
    { id: 20, outputs: [{ place: 10, expression: [{ Literal: { 0: integer(7) } }] }] },
    { id: 21, outputs: [{ place: 10, expression: [{ Literal: { 0: integer(8) } }] }] },
  ],
}
assert.equal(await send({ Load: { 0: autoPackage } }), 'Loaded')
assert.equal(await send({ SetBreakpoints: { rules: [{ id: 10, condition: { Place: { place: 10, event: 'Produced', value: integer(7) } } }] } }), 'BreakpointsSet')
const autoBreak = await send({ AutoStep: { budget: 100 } })
assert.equal(autoBreak.Auto[0].Breakpoint[0].step, 1)
assert.equal(autoBreak.Auto[0].Breakpoint[0].breakpoint_hits.length, 1)
assert.equal(autoBreak.Auto[0].Breakpoint[0].firings[0].transition, 20)
assert.equal(await send({ SetBreakpoints: { rules: [{ id: 10, enabled: false, condition: { Place: { place: 10 } } }] } }), 'BreakpointsSet')
const autoSecond = await send({ AutoStep: { budget: 100 } })
assert.equal(autoSecond.Auto[0].Fired[0].step, 2)
assert.equal(autoSecond.Auto[0].Fired[0].firings[0].transition, 21)
const autoThird = await send({ AutoStep: { budget: 100 } })
assert.equal(autoThird.Auto[0].Fired[0].step, 3)
assert.equal(autoThird.Auto[0].Fired[0].firings[0].transition, 20)
// Reset restores the initial marking and keeps breakpoint rules and program order.
assert.equal(await send({ SetBreakpoints: { rules: [{ id: 10, condition: { Place: { place: 10, event: 'Produced', value: integer(7) } } }] } }), 'BreakpointsSet')
assert.equal(await send('Reset'), 'ResetDone')
const resetSnapshot = (await send('Snapshot')).Snapshot[0]
assert.equal(resetSnapshot.step, 0)
assert.deepEqual(resetSnapshot.tokens, [])
const afterReset = await send({ AutoStep: { budget: 100 } })
assert.equal(afterReset.Auto[0].Breakpoint[0].step, 1)
assert.equal(afterReset.Auto[0].Breakpoint[0].firings[0].transition, 20)
assert.equal(await send({ Load: { 0: {
  version: 1,
  places: [30],
  initial: [],
  transitions: [{ id: 40, inputs: [{ place: 30, mode: 'Consume', pattern: literal(1) }] }],
} } }), 'Loaded')
assert.equal((await send({ AutoStep: { budget: 100 } })).Auto[0], 'Idle')

// Manual trial bindings pre-constrain candidate matching.
const trialPackage = {
  version: 1,
  places: [10, 20],
  initial: [1, 2].map(n => ({ place: 10, value: integer(n) })),
  transitions: [{
    id: 30,
    inputs: [{ place: 10, mode: 'Consume', pattern: { Bind: { 0: 'x' } } }],
    outputs: [{ place: 20, expression: [{ Variable: { 0: 'x' } }] }],
  }],
}
assert.equal(await send({ Load: { 0: trialPackage } }), 'Loaded')
const trialCandidate = (await send({
  Query: { transition: 30, budget: 10, bindings: [{ name: 'x', value: integer(2) }] },
})).Query[0].Found[0]
assert.equal(trialCandidate.binding_values[0], 'x = 2')
assert.equal((await send({ Fire: { candidates: [trialCandidate.id] } })).Fired[0].step, 1)
assert.deepEqual((await send('Snapshot')).Snapshot[0].tokens, [
  { occurrence: 1, place: 10, value: integer(1) },
  { occurrence: 3, place: 20, value: integer(2) },
])
const randomFire = await send({ FireRandom: { transition: 30, budget: 10 } })
assert.equal(randomFire.Fired[0].step, 2)
assert.equal((await send({ FireRandom: { transition: 30, budget: 10 } })).SessionError[0], 'NoEnabledBinding')

// Higher-order net instance tokens can be queried and fired explicitly.
const workerNet = {
  Net: { template: 'Worker', places: [{ place: 100, tokens: [integer(1)] }] },
}
const templatePackage = {
  version: 1,
  places: [10],
  initial: [{ place: 10, value: workerNet }],
  transitions: [],
  templates: [{
    name: 'Worker',
    places: [100],
    initial: [{ place: 100, value: integer(1) }],
    transitions: [{
      id: 200,
      inputs: [{ place: 100, mode: 'Consume', pattern: { Bind: { 0: 'x' } } }],
      outputs: [{
        place: 100,
        expression: [{ Variable: { 0: 'x' } }, literal(1), 'Add'],
      }],
    }],
  }],
}
assert.equal(await send({ Load: { 0: templatePackage } }), 'Loaded')
let innerSnapshot = (await send('Snapshot')).Snapshot[0]
const outerOccurrence = innerSnapshot.tokens[0].occurrence
assert.equal(outerOccurrence, 1)
assert.deepEqual(await send({ InnerTransitions: { occurrence: outerOccurrence } }), { InnerTransitions: { 0: [200] } })
const innerCandidate = (await send({
  QueryInner: { occurrence: outerOccurrence, transition: 200, budget: 10, bindings: [] },
})).InnerQuery[0].Found[0]
assert.equal(innerCandidate.binding_values[0], 'x = 1')
assert.equal((await send({ FireInner: { candidates: [innerCandidate.id] } })).Fired[0].step, 1)
innerSnapshot = (await send('Snapshot')).Snapshot[0]
assert.deepEqual(innerSnapshot.tokens[0].value, {
  Net: { template: 'Worker', places: [{ place: 100, tokens: [integer(2)] }] },
})
const secondInner = (await send({
  QueryInner: { occurrence: innerSnapshot.tokens[0].occurrence, transition: 200, budget: 10, bindings: [] },
})).InnerQuery[0].Found[0]
assert.equal(secondInner.binding_values[0], 'x = 2')
assert.equal((await send({ FireInner: { candidates: [secondInner.id] } })).Fired[0].step, 2)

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
  assert.equal(surface.take_surface_file_request(handle), 0)
  assert.equal(surface.take_surface_checkpoint_text(handle, ptr, cap), 0)
  assert.ok(surface.set_surface_simulation_mode(handle, 1))
  const required = surface.take_surface_simulation_request(handle, ptr, 1)
  assert.ok(required > 1)
  const loadRequest = readSurface(surface.take_surface_simulation_request)
  assert.equal(encoder.encode(loadRequest).length, required)
  assert.equal(surface.take_surface_simulation_request(handle, ptr, cap), 0)
  function deliver(reply) {
    const bytes = encoder.encode(JSON.stringify({ version: 1, reply }))
    new Uint8Array(surface.memory.buffer, ptr, bytes.length).set(bytes)
    assert.ok(surface.accept_surface_simulation_reply(handle, ptr, bytes.length, 0))
  }
  const loaded = await sendRaw(loadRequest)
  assert.equal(loaded, 'Loaded')
  deliver(loaded)
  const snapshotRequest = readSurface(surface.take_surface_simulation_request)
  assert.equal(JSON.parse(snapshotRequest).command, 'Snapshot')
  deliver(await sendRaw(snapshotRequest))
  const result = await send({ Query: { transition: edge.to.raw, budget: 10 } })
  const selected = result.Query[0].Found[0]
  const step = (await send({ Fire: { candidates: [selected.id] } })).Fired[0]
  assert.equal(step.step, 1)

  assert.deepEqual((await send({ PlaceMarking: { place: place.id.raw } })).PlaceMarking[0], [])
  const produced = step.events.find(event => event.kind === 'Produced')
  assert.deepEqual((await send({ PlaceMarking: { place: produced.place } })).PlaceMarking[0].map(JSON.parse), [produced.value])
  const replacementBytes = encoder.encode(before)
  new Uint8Array(surface.memory.buffer, ptr, replacementBytes.length).set(replacementBytes)
  assert.equal(surface.load_surface_json(handle, ptr, replacementBytes.length), 0)
  assert.equal(readSurface(surface.save_surface_json), before)
  assert.ok(surface.set_surface_simulation_mode(handle, 0))
  assert.equal(readSurface(surface.take_surface_simulation_request), 'null')
  edge.tip_to = 'Double'
  edge.inscriptions = [{ text: '[]', dx: 0, dy: 0 }]
  const listDrawing = encoder.encode(JSON.stringify(drawing))
  new Uint8Array(surface.memory.buffer, ptr, listDrawing.length).set(listDrawing)
  assert.ok(surface.load_surface_json(handle, ptr, listDrawing.length))
  assert.ok(surface.set_surface_simulation_mode(handle, 1))
  assert.equal(await sendRaw(readSurface(surface.take_surface_simulation_request)), 'Loaded')
  const listCandidate = await candidateFor(edge.to.raw)
  assert.equal(listCandidate.deferred_list_input, true)
  const listStep = (await send({ Fire: { candidates: [listCandidate.id] } })).Fired[0]
  assert.equal(listStep.events.find(event => event.kind === 'Consumed').place, place.id.raw)

  // Compile a template frame from an editor drawing and fire inside the resulting net token.
  assert.ok(surface.set_surface_simulation_mode(handle, 0))
  const templateDrawing = JSON.parse(before)
  templateDrawing.net.places = [
    { id: { raw: 1 }, pos: { x: -300.0, y: 0.0 }, half_w: 28.0, half_h: 28.0, label: 'holder', inscriptions: [{ text: '%Worker{}', dx: 0.0, dy: 0.0 }] },
    { id: { raw: 2 }, pos: { x: 300.0, y: 0.0 }, half_w: 28.0, half_h: 28.0, label: 'state', inscriptions: [{ text: '1', dx: 0.0, dy: 0.0 }] },
  ]
  templateDrawing.net.transitions = [
    { id: { raw: 3 }, pos: { x: 420.0, y: 0.0 }, half_w: 22.0, half_h: 20.0, label: 'step', inscriptions: [] },
  ]
  templateDrawing.net.arcs = [
    { id: { raw: 4 }, from: { raw: 3 }, to: { raw: 2 }, inscriptions: [{ text: 'x', dx: 0.0, dy: 0.0 }], tip_from: 'Single', tip_to: 'NoTip' },
    { id: { raw: 5 }, from: { raw: 3 }, to: { raw: 2 }, inscriptions: [{ text: 'x + 1', dx: 0.0, dy: 0.0 }], tip_from: 'NoTip', tip_to: 'Single' },
  ]
  templateDrawing.net.frames = [{
    id: { raw: 6 }, pos: { x: 350.0, y: 0.0 }, half_w: 150.0, half_h: 100.0, label: 'Worker',
    color: 0, stroke_w: 2.0, stroke_pattern: 'Solid', stroke_opacity: 1.0, fill: 0, fill_opacity: 1.0,
    locked: false, net_template: true,
  }]
  templateDrawing.net.z_order = [1, 2, 3, 4, 5].map(raw => ({ raw }))
  templateDrawing.net.next_id = 7
  const templateBytes = encoder.encode(JSON.stringify(templateDrawing))
  new Uint8Array(surface.memory.buffer, ptr, templateBytes.length).set(templateBytes)
  assert.ok(surface.load_surface_json(handle, ptr, templateBytes.length))
  assert.ok(surface.set_surface_simulation_mode(handle, 1))
  const templateLoad = readSurface(surface.take_surface_simulation_request)
  assert.equal(await sendRaw(templateLoad), 'Loaded')
  deliver('Loaded')
  const templateSnapshotRequest = readSurface(surface.take_surface_simulation_request)
  const templateSnapshot = await sendRaw(templateSnapshotRequest)
  deliver(templateSnapshot)
  const templateToken = templateSnapshot.Snapshot[0].tokens[0]
  assert.deepEqual(templateToken.value, {
    Net: { template: 'Worker', places: [{ place: 2, tokens: [integer(1)] }] },
  })
  assert.deepEqual(await send({ InnerTransitions: { occurrence: templateToken.occurrence } }), { InnerTransitions: { 0: [3] } })
  const templateInner = (await send({
    QueryInner: { occurrence: templateToken.occurrence, transition: 3, budget: 10, bindings: [] },
  })).InnerQuery[0].Found[0]
  assert.equal(templateInner.binding_values[0], 'x = 1')
  assert.equal((await send({ FireInner: { candidates: [templateInner.id] } })).Fired[0].step, 1)
  const templateAfter = (await send('Snapshot')).Snapshot[0]
  assert.deepEqual(templateAfter.tokens[0].value, {
    Net: { template: 'Worker', places: [{ place: 2, tokens: [integer(2)] }] },
  })
  assert.ok(surface.set_surface_simulation_mode(handle, 0))
} finally {
  surface.blood_free(ptr, cap)
  surface.close_surface(handle)
}
console.log('Simulation worker smoke test passed')
