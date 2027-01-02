// The Blood editor owns all UI state. This adapter only relays opaque messages.
export function simulationTransport(readRequest, deliver) {
  let worker, sequence = 0

  function stop() {
    worker?.terminate()
    worker = null
  }

  function pump() {
    const request = readRequest()
    if (!request) return
    if (request === 'null') { stop(); return }
    try {
      if (!worker) {
        const source = new Worker(new URL('./simulation-worker.js', import.meta.url), { type: 'module' })
        worker = source
        source.onmessage = ({ data }) => {
          if (worker !== source || data.id !== sequence) return
          if (data.error !== undefined) {
            stop()
            deliver(data.error, true)
          } else {
            deliver(data.response, false)
            pump()
          }
        }
        source.onerror = event => {
          if (worker !== source) return
          stop()
          deliver(event.message || 'Simulation worker failed to start.', true)
        }
      }
      worker.postMessage({ id: ++sequence, request })
    } catch (error) {
      stop()
      deliver(String(error), true)
    }
  }

  return { pump, stop }
}
