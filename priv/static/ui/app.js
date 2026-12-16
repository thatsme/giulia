// Monitor interface: LiveView socket and the Graph hook.
//
// The server sends the graph as patches ("graph:patch": nodes and edges to
// add or update, ids to remove) and the overlay as ids ("graph:overlay").
// Nodes already on the canvas keep their position; new ones are placed next
// to a neighbour and laid out around the fixed ones.

const ZONE = { red: "#e5484d", yellow: "#f5a623", green: "#46a758" };

const STYLE = [
  {
    selector: "node",
    style: {
      label: "data(label)",
      "font-size": 9,
      color: "#e4e4e7",
      "text-valign": "bottom",
      "text-margin-y": 3,
      // Readable where labels cross edges or other labels; hidden when the
      // graph is zoomed out too far to read them.
      "text-outline-color": "#101215",
      "text-outline-width": 2,
      "min-zoomed-font-size": 7,
      width: (n) => 14 + Math.min(n.data("fan_in") || 0, 40),
      height: (n) => 14 + Math.min(n.data("fan_in") || 0, 40),
      "background-color": (n) => ZONE[n.data("zone")] || ZONE.green,
    },
  },
  { selector: "node[group]", style: { shape: "round-rectangle", width: 46, height: 28 } },
  { selector: "node[?focus]", style: { "border-width": 3, "border-color": "#fff" } },
  { selector: "node.overlay", style: { "border-width": 4, "border-color": "#4c9aff" } },
  { selector: "node.dimmed", style: { opacity: 0.1 } },
  { selector: "edge.dimmed", style: { opacity: 0.03 } },
  { selector: "edge.highlighted", style: { width: 2, "line-color": "#8ab4f8", "target-arrow-color": "#8ab4f8" } },
  { selector: "node:selected", style: { "border-width": 4, "border-color": "#c084fc" } },
  {
    selector: "edge",
    style: {
      width: 1,
      "line-color": "#555",
      "target-arrow-color": "#555",
      "target-arrow-shape": "triangle",
      "curve-style": "bezier",
      "arrow-scale": 0.7,
    },
  },
];

const Graph = {
  mounted() {
    this.cy = cytoscape({ container: this.el, style: STYLE, wheelSensitivity: 0.2 });
    // The canvas changes size when its panel or a neighbour is folded.
    this.resizer = new ResizeObserver(() => this.cy.resize());
    this.resizer.observe(this.el);
    this.cy.on("tap", "node", (e) => this.tap(e.target));
    this.cy.on("tap", (e) => {
      if (e.target === this.cy) this.release();
    });
    this.cy.on("dbltap", "node", (e) => this.pushEvent("expand", { id: e.target.id() }));
    this.handleEvent("graph:patch", (patch) => this.patch(patch));
    this.handleEvent("graph:overlay", ({ ids }) => this.overlay(ids));
  },

  patch({ nodes, edges, remove }) {
    const cy = this.cy;
    if (remove.length > 0 || nodes.length > 0) this.release();
    const fresh = [];

    cy.batch(() => {
      remove.forEach((id) => cy.getElementById(id).remove());
      nodes.forEach((data) => {
        const el = cy.getElementById(data.id);
        if (el.nonempty()) {
          el.data(data);
        } else {
          fresh.push(cy.add({ group: "nodes", data: data }));
        }
      });
      edges.forEach((data) => {
        if (cy.getElementById(data.id).empty()) cy.add({ group: "edges", data: data });
      });
    });

    if (fresh.length > 0) this.place(cy.collection(fresh));
  },

  // New nodes start next to a neighbour already placed; the layout then
  // moves only them.
  place(fresh) {
    const cy = this.cy;
    const placed = cy.nodes().difference(fresh);

    fresh.forEach((node) => {
      const anchor = node.neighborhood("node").intersection(placed).first();
      const at = anchor.nonempty() ? anchor.position() : { x: 0, y: 0 };
      node.position({ x: at.x + (Math.random() - 0.5) * 80, y: at.y + (Math.random() - 0.5) * 80 });
    });

    placed.lock();
    cy.layout({
      name: "cose",
      animate: false,
      randomize: false,
      fit: placed.empty(),
      // Room for the labels: strong repulsion, long edges, no overlap.
      nodeRepulsion: () => 400000,
      idealEdgeLength: () => 140,
      nodeOverlap: 40,
      componentSpacing: 120,
    }).run();
    placed.unlock();
  },

  destroyed() {
    this.resizer.disconnect();
  },

  // A click on a module spreads its neighbours around it and dims the
  // rest; a second click on it, or on the background, puts them back.
  // A click on a group opens it (on the server).
  tap(node) {
    if (node.data("group")) {
      this.release();
      this.pushEvent("select", { id: node.id() });
      return;
    }

    const again = this.selected && this.selected.id() === node.id();
    this.release();
    if (again) return;

    this.selected = node;
    this.pushEvent("select", { id: node.id() });
    this.spread(node);

    const cy = this.cy;
    cy.elements().addClass("dimmed");
    node.closedNeighborhood().removeClass("dimmed");
    node.connectedEdges().addClass("highlighted");
  },

  release() {
    if (!this.selected) return;
    this.selected = null;

    Object.entries(this.saved || {}).forEach(([id, position]) => {
      const node = this.cy.getElementById(id);
      if (node.nonempty()) node.animate({ position, duration: 400, easing: "ease-out" });
    });
    this.saved = {};
    this.cy.elements().removeClass("dimmed highlighted");
  },

  // Neighbours move out to at least RADIUS from the module, keeping their
  // direction; those sitting on it are spread on a circle.
  spread(node) {
    const RADIUS = 125;
    const center = node.position();
    const neighbours = node.neighborhood("node");
    const step = (2 * Math.PI) / Math.max(neighbours.length, 1);
    this.saved = {};

    neighbours.forEach((n, i) => {
      const at = n.position();
      this.saved[n.id()] = { x: at.x, y: at.y };
      const dx = at.x - center.x;
      const dy = at.y - center.y;
      const dist = Math.sqrt(dx * dx + dy * dy);
      const scale = Math.max(RADIUS / Math.max(dist, 1), 1.25);
      const position =
        dist < 10
          ? { x: center.x + RADIUS * Math.cos(i * step), y: center.y + RADIUS * Math.sin(i * step) }
          : { x: center.x + dx * scale, y: center.y + dy * scale };

      n.animate({ position, duration: 400, easing: "ease-out" });
    });
  },

  overlay(ids) {
    const cy = this.cy;
    cy.nodes().removeClass("overlay");
    ids.forEach((id) => cy.getElementById(id).addClass("overlay"));
  },
};

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content");
const liveSocket = new LiveView.LiveSocket("/live", Phoenix.Socket, {
  params: { _csrf_token: csrfToken },
  hooks: { Graph },
});
liveSocket.connect();
window.liveSocket = liveSocket;
