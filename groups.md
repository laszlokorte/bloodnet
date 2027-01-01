groups are axis aligned reactangles.
the geomtrically capture all nodes that are fully enclosed by them.
dragging a group draggs all captured elements.
groups are on their own z-layer separate from the canvas content so can not be in front of other elements.
groups can be nested by being fully inclosed inside each other.
Partially overlapping groups remain marked with a warning but can capture elements.
When an element is fully enclosed by partially overlapping groups, only the topmost group captures it. Smaller groups are above larger groups, and newer groups are above older groups of the same size.
Nested and coincident groups can all capture the same enclosed nodes. Coincident groups do not capture one another.
groups may also have labels like nodes.
group may be resized.

the user facing name for groups
