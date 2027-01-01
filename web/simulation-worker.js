// One Wasm instance and one manual simulation session per dedicated worker.
const encoder = new TextEncoder()
const decoder = new TextDecoder()
const MAX_REQUEST_BYTES = 16 * 1024 * 1024
let runtime
let failed = false

async function openRuntime() {
  const response = await fetch(new URL('./simulation.wasm', import.meta.url))
  if (!response.ok) throw new Error(`Could not load simulation.wasm (${response.status})`)
  const { instance } = await WebAssembly.instantiate(await response.arrayBuffer(), {})
  const exports = instance.exports
  const handle = exports.open_simulation()
  if (!handle) throw new Error('Could not open simulation')
  return { exports, handle }
}

function exchange({ exports: e, handle }, bytes) {
  const inputSize = Math.max(bytes.length, 1)
  const input = e.blood_alloc(inputSize, 16) >>> 0
  if (!input) throw new Error('Could not allocate request buffer')
  let output = 0
  let size = 0
  try {
    new Uint8Array(e.memory.buffer, input, bytes.length).set(bytes)
    size = e.simulation_request(handle, input, bytes.length) >>> 0
    if (!size) throw new Error('Simulation response unavailable')
    output = e.blood_alloc(size, 16) >>> 0
    if (!output) throw new Error('Could not allocate response buffer')
    if (!e.simulation_response(handle, output, size)) throw new Error('Could not read simulation response')
    return decoder.decode(new Uint8Array(e.memory.buffer, output, size))
  } finally {
    if (output) e.blood_free(output, size)
    e.blood_free(input, inputSize)
  }
}

self.addEventListener('message', async ({ data }) => {
  const id = data?.id
  if (typeof data?.request !== 'string') {
    self.postMessage({ id, error: 'Expected a JSON request string' })
    return
  }
  if (data.request.length > MAX_REQUEST_BYTES) {
    self.postMessage({ id, error: 'Simulation request exceeds the byte limit' })
    return
  }
  const bytes = encoder.encode(data.request)
  if (bytes.length > MAX_REQUEST_BYTES) {
    self.postMessage({ id, error: 'Simulation request exceeds the byte limit' })
    return
  }
  try {
    const instance = await (runtime ??= openRuntime())
    if (failed) throw new Error('Simulation worker must be recreated')
    self.postMessage({ id, response: exchange(instance, bytes) })
  } catch (error) {
    failed = true
    self.postMessage({ id, error: String(error) })
  }
})
