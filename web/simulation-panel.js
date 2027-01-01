// Only safe editor IDs, counts, and event flags cross into the canvas renderer.
export function placePreview(snapshot, events = []) {
  const rows = new Map(snapshot.places.map(place => {
    if (!Number.isSafeInteger(place)) throw new Error('Place ID exceeds the panel’s supported range')
    return [place, { place, count: 0, consumed: false, produced: false }]
  }))
  for (const token of snapshot.tokens) {
    const row = rows.get(token.place)
    if (row) row.count++
  }
  for (const event of events) {
    const row = rows.get(event.place)
    if (!row) continue
    if (event.kind === 'Consumed') row.consumed = true
    if (event.kind === 'Produced') row.produced = true
  }
  return [...rows.values()]
}

// The panel edits only the selection of candidates; the worker owns the marking.
export function attachSimulationPanel(ui) {
  const get = name => document.getElementById(`simulation-${name}`)
  const open = document.getElementById('open-simulation')
  const dialog = get('panel')
  const status = get('status')
  const transitions = get('transition')
  const list = get('candidates')
  const next = get('next')
  const fire = get('fire')
  const reload = get('reload')
  const binding = get('binding').querySelector('pre')
  const marking = get('marking').querySelector('pre')
  let worker, pending, loaded = false, busy = false, sequence = 0
  const exhausted = new Set()

  function updateControls() {
    transitions.disabled = busy || !loaded || !transitions.options.length
    next.disabled = transitions.disabled || exhausted.has(transitions.value)
    fire.disabled = busy || !loaded || !list.querySelector(':checked')
    reload.disabled = busy
  }

  function send(request) {
    if (!worker) {
      worker = new Worker(new URL('./simulation-worker.js', import.meta.url), { type: 'module' })
      worker.onmessage = ({ data }) => {
        if (data.id !== pending?.id) return
        const { resolve, reject } = pending
        pending = null
        if (data.error) reject(new Error(data.error))
        else resolve(data.response)
      }
      worker.onerror = event => {
        pending?.reject(new Error(event.message || 'Simulation worker failed to start'))
        pending = null
      }
    }
    return new Promise((resolve, reject) => {
      const id = ++sequence
      pending = { id, resolve, reject }
      worker.postMessage({ id, request })
    })
  }

  async function command(command) {
    const raw = await send(JSON.stringify({ version: 1, command }))
    return { raw, reply: JSON.parse(raw).reply }
  }

  async function refreshMarking(events = []) {
    const { raw, reply } = await command('Snapshot')
    if (!reply?.Snapshot) throw new Error(raw)
    marking.textContent = raw
    ui.setSimulationPreview(placePreview(reply.Snapshot[0], events))
  }

  function clearCandidates() {
    exhausted.clear()
    list.replaceChildren()
    binding.textContent = ''
  }

  async function load() {
    loaded = false
    transitions.replaceChildren()
    clearCandidates()
    marking.textContent = ''
    ui.setSimulationPreview([])
    status.textContent = 'Compiling drawing…'
    const request = ui.exportSimulation()
    if (!request) throw new Error('Could not export the drawing for simulation')
    if (request.startsWith('"')) throw new Error(JSON.parse(request))
    // Forward the original string so token integers are never rounded by JavaScript.
    const raw = await send(request)
    if (JSON.parse(raw).reply !== 'Loaded') throw new Error(raw)
    const drawing = JSON.parse(ui.exportDrawing() ?? '{}')
    const labels = new Map((drawing.net?.transitions ?? []).map(t => [t.id.raw, t.label]))
    const result = await command('Transitions')
    if (!result.reply?.Transitions) throw new Error(result.raw)
    for (const id of result.reply.Transitions[0]) {
      if (!Number.isSafeInteger(id)) throw new Error('Transition ID exceeds the panel’s supported range')
      transitions.add(new Option(labels.get(id) || `Transition ${id}`, String(id)))
    }
    await refreshMarking()
    loaded = true
    status.textContent = transitions.options.length ? 'Ready. Choose a transition and find a binding.' : 'This drawing has no transitions.'
  }

  async function run(action) {
    if (busy) return
    busy = true
    updateControls()
    try { await action() }
    catch (error) { if (dialog.open) status.textContent = error.message }
    finally { busy = false; updateControls() }
  }

  open.onclick = () => {
    if (dialog.open) { transitions.focus(); return }
    dialog.show()
    run(load)
  }
  reload.onclick = () => run(load)
  next.onclick = () => run(async () => {
    const transition = transitions.value
    const { raw, reply } = await command({ Query: { transition: Number(transition), budget: 1000 } })
    const result = reply?.Query?.[0]
    if (result === 'Pending') { status.textContent = 'More assignments remain. Find again to continue.'; return }
    if (result === 'Exhausted') {
      exhausted.add(transition)
      status.textContent = 'No more bindings for this transition at the current marking.'
      return
    }
    const candidate = result?.Found?.[0]
    if (!candidate) throw new Error(raw)
    if (!Number.isSafeInteger(candidate.id)) throw new Error('Candidate ID exceeds the panel’s supported range')
    binding.textContent = raw
    const row = document.createElement('li')
    const label = document.createElement('label')
    const check = document.createElement('input')
    check.type = 'checkbox'
    check.value = String(candidate.id)
    check.checked = true
    const summary = candidate.bindings.map(item => item.name).join(', ')
    label.append(check, ` ${transitions.selectedOptions[0].text} · binding ${candidate.id}${summary ? ` (${summary})` : ''}${candidate.deferred_list_input ? ' · list input resolved at firing' : ''}`)
    row.append(label)
    list.append(row)
    status.textContent = 'Binding selected. Find more, or fire the selected bindings together.'
  })
  fire.onclick = () => run(async () => {
    const candidates = Array.from(list.querySelectorAll(':checked'), el => Number(el.value))
    const { raw, reply } = await command({ Fire: { candidates } })
    const result = reply?.Fired?.[0]
    if (!result) throw new Error(`Step rejected: ${raw}`)
    clearCandidates()
    status.textContent = `Step ${result.step} committed.`
    await refreshMarking(result.events)
  })
  transitions.onchange = updateControls
  list.onchange = updateControls
  dialog.addEventListener('keydown', event => {
    if (event.key === 'Escape') { event.preventDefault(); dialog.close() }
  })
  dialog.onclose = () => {
    worker?.terminate()
    worker = null
    pending?.reject(new Error('Simulation closed'))
    pending = null
    loaded = false
    ui.setSimulationPreview([])
    updateControls()
  }
  open.disabled = false
  updateControls()
}
