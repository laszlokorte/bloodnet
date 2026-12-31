# Bloodnet

A Petri net editor on an infinite canvas, written in [Blood](https://github.com/anomalyco/blood).
It runs natively on Linux and in the browser through WebAssembly from the same UI code.

## Features

- **Infinite canvas** — pan, zoom and rotate the document without fixed bounds.
- **Navigation**
  - **Middle-drag** pans in any tool. **Shift+drag** box-selects from any tool.
  - **Ctrl/Cmd+wheel** zooms about the cursor; **Alt+wheel** rotates about the cursor.
  - Plain **wheel** scrolls vertically; **Shift+wheel** scrolls horizontally.
  - Scrollbars represent the camera-aligned document bounds plus half a viewport of padding on every side. Panning remains unrestricted.
  - Drag the lower-right minimap to move the camera relative to its current position; a click alone does not jump. Double-click it to refit the document. The minimap is translucent until hovered.
  - Arrow keys pan, `+`/`-` zoom, `0` resets, and the inspector has Fit and zoom controls.
- **Places and transitions**
  - Places are ellipses (circles by default); transitions are near-square rectangles. Places carry no built-in token counters — use inscriptions for marking text.
  - **Place** / **Transition** tools click to create default-sized nodes or drag to size them. Both tools keep the proposed default node until the pointer leaves its footprint; past that, sizing pivots on the press point as a corner, producing an ellipse (places) or rectangle (transitions) spanning the press point and pointer. Escape cancels.
  - Drag Place or Transition from the toolbar onto the canvas for a faded preview and a default-sized node at the drop point.
- **Arcs**
  - With the **Arc** tool, click to select or drag from a node to create a directed arc. Release over a compatible node to snap; release over empty space to create the matching node and arc together, with the new target sized like the dragged source node. Hold Alt to reverse direction. Hold Ctrl/Cmd while dragging to bypass snapping and force a new node. Parallel and reverse arcs are allowed; a new edge between already-connected nodes is previewed and created as a smooth curved arc with an offset waypoint. While dragging, Tab toggles between the dragged source and all selected sources of the same kind; once snapped to a target, Tab toggles between that target and all selected targets of the matching kind. The faded preview shows every arc that will be created. In single-source/single-target mode, right-click the canvas mid-drag to place waypoints for the edge; the faded draft routes through them, and they are reversed automatically when Alt reverses the arc. After dropping, every newly created arc is selected; when a new target node is created it is selected together with all of the new arcs.
  - Arc styles: **Linear**, **Smooth** and **Step** (axis-aligned horizontal/vertical).
  - Linear and Smooth edges show a **+** midpoint handle per segment; drag it to insert a waypoint. Step edges show grips on interior straight segments; drag one perpendicular to its own direction to move that segment parallel while preserving the orthogonal route. Drag existing waypoints to move them; double-click a waypoint to remove it. Handles appear for every selected edge.
  - Arc endpoints respect node sizes, waypoints, zoom and rotation.
- **Selection and editing**
  - Drag empty space in Select to box-select node centers; Shift-drag also box-selects from any tool. Ctrl/Cmd or Shift adds or removes elements; Ctrl/Cmd/Shift-drag toggles nodes in a box.
  - Ctrl/Cmd+A selects all nodes and arcs.
  - Cut/copy/paste: the top-bar Cut, Copy and Paste buttons or Ctrl/Cmd+X, Ctrl/Cmd+C, Ctrl/Cmd+V, and Ctrl/Cmd+Shift+V. Cutting copies then removes the selection. Copying includes inscriptions and automatically pulls in endpoints of selected arcs. Ctrl/Cmd+V pastes with fresh non-duplicate node labels; Ctrl/Cmd+Shift+V keeps the original labels.
  - The top bar's graph-selection buttons replace the selection with its undirected transitive hull, or add/replace with one-step neighbors (all, forward along arcs, or backward along arcs). Neighbors are the bipartite incidence neighbors: edges of selected nodes and endpoint nodes of selected edges.
  - **Layer order**: the inspector's Layer order actions (To back, Backward, Forward, To front) reorder the current selection in a unified bottom-to-top stack across places, transitions and arcs. The relative order of selected elements never changes; single-step moves cross one unselected element, or compact the selection next to the topmost/bottommost selected element when no unselected element remains in that direction. Drawing and hit-testing follow this order, and each change is undoable.
  - Drag a selection to move nodes as a group, preserving spacing; snapping applies per drag. Selected edges whose two endpoints are also selected move their waypoints with the group.
  - A singly selected node shows nine handles: eight resize handles offset slightly outside its bounds plus a center handle for moving. Shift locks aspect ratio while resizing; Ctrl/Cmd pivots around the node center instead of the opposite side. Places and transitions resize width and height independently; places can be made elliptical.
  - Delete/Backspace removes the selection. Group edits, waypoint edits and style changes are undoable.
  - Double-click a node or its label to rename it in an inline input at its canvas label position. Labels use the same monospace typography and size as rendered labels.
  - Every node and arc can carry any number of **inscriptions**: left-aligned free-floating text labels positioned relative to their owner. New inscriptions are placed below the label, or below the lowest existing inscription. Type in the inspector's new-inscription field and press Enter or click **Add**, or right-click an element to create one and start editing; drag its text to move it, right-click it to edit inline, and press Escape to cancel or Delete to remove the selected inscription(s). Ctrl/Cmd- or Shift-click inscriptions to select several and drag them together; while editing an inscription inline, Tab/Shift+Tab moves to the next/previous highlighted inscription. In Select, clicking a label or inscription hits its owning element (including Ctrl/Cmd/Shift toggling); right-clicking any label or inscription edits it on the canvas. Inscriptions left empty when editing ends are removed automatically. Inscriptions follow their node or arc route, are included in document bounds, and are undoable.
  - Undo/redo: Ctrl/Cmd+Z and Ctrl/Cmd+Shift+Z or Ctrl/Cmd+Y.
  - **Auto layout**: the top-bar layout button runs a simple parameter-free force-directed layout over the nodes and existing arc waypoints (repulsion, spring edges, weak centering, then waypoint relaxation that preserves edge shapes and parallel-arc separation). When the selection is non-empty, only selected nodes and the waypoints of selected arcs move; unselected elements stay fixed and the camera does not refit. It is undoable.
- **View controls**
  - The left rail holds icon tools for Select, Place, Transition, Arc, Magnifier, Polar zoom and Polar rotate. The floating top bar holds the grid visibility, snap-to-grid and minimap toggles plus Auto layout, graph-selection actions, copy/paste and Undo/Redo, all with tooltips.
  - Grid visibility is independent of snapping. Snapping uses a 20-unit world grid.
  - The inspector shows document counts, selection details, layer-order actions, arc style and actions, node deletion and view controls. A selected node's label and every inscription on the selected node or arc are editable directly in the inspector.
  - Large nets are split across stacked canvas batches so all geometry renders beyond the per-canvas stroke limit.
  - **Persistence**: the browser build saves the current drawing in `localStorage` as versioned JSON and restores it on reload when the stored format version matches.
- **Theme** — follows the blood-lang palette: warm near-black ground, hairline rules, red accent and monospace ink.

## Run

Desktop (Linux):

```sh
blood run bloodnet.main
```

Native build:

```sh
blood build bloodnet.main -o ./bloodnet
```

Browser build:

```sh
BLOOD="$HOME/.blood/bin/blood" sh web/build.sh
```

The build stages `dist/surface.wasm`, the matching pinned Blood UI web host and `index.html`.
Serve `dist/` with any local HTTP server and open it in a browser. `BLOOD_SRC` may point at a Blood
checkout containing the pinned UI ref if network fetching is unavailable.

## Validate

```sh
blood check .
blood test
blood lint
```

## Layout

| File                                                     | Responsibility                                                                              |
| -------------------------------------------------------- | ------------------------------------------------------------------------------------------- |
| `model.blood`                                            | Graph model, node sizes, arc waypoints/styles, bounds, hit testing, camera transforms       |
| `layout.blood`                                           | Parameter-free force-directed layout for nodes and arc waypoints                            |
| `view.blood`                                             | Node boundary geometry, arc routing for Linear/Smooth/Step, prototypes, arc hit testing     |
| `app.blood`                                              | Editor state, messages, pointer/keyboard handling, selection, waypoints, undo/redo          |
| `draw.blood`                                             | Batched canvas painter: grid, arcs, places, transitions, overlays, waypoint handles         |
| `scroll.blood`                                           | Camera-aligned scrollbar bounds, thumbs and dragging                                        |
| `minimap.blood`                                          | Fixed-size document overview, viewport overlay and navigation                               |
| `toolbar.blood`                                          | Icon toolbar, tooltips and toolbar-drag creation                                            |
| `theme.blood`                                            | Blood-lang colors, fonts and shared UI styles                                               |
| `main.blood`                                             | Shared view layout: toolbar, canvas batches, labels/inline editor, inspector, desktop entry |
| `web.blood`                                              | Wasm exports for `ui.web.Surface`                                                           |
| `keys.blood`                                             | Keyboard shortcut constants                                                                 |
| `model_tests.blood`, `app_tests.blood`, `ui_tests.blood` | Model, editor logic and headless UI tests                                                   |

`web/build.sh` patches the pinned JavaScript host for app-specific behavior: modifier-aware wheel,
pointer and shortcut forwarding, natural-width browser text without horizontal squishing, compact
monospace platform fields, and top-level shader compatibility where needed.
