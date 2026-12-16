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
      "font-size": 10,
      color: "#ddd",
      "text-valign": "bottom",
      "text-margin-y": 3,
      width: (n) => 14 + Math.min(n.data("fan_in") || 0, 40),
      height: (n) => 14 + Math.min(n.data("fan_in") || 0, 40),
      "background-color": (n) => ZONE[n.data("zone")] || ZONE.green,
    },
  },
  { selector: "node[group]", style: { shape: "round-rectangle", width: 46, height: 28 } },
  { selector: "node[?focus]", style: { "border-width": 3, "border-color": "#fff" } },
  { selector: "node.overlay", style: { "border-width": 4, "border-color": "#4c9aff" } },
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
    this.cy.on("tap", "node", (e) => this.pushEvent("select", { id: e.target.id() }));
    this.cy.on("dbltap", "node", (e) => this.pushEvent("expand", { id: e.target.id() }));
    this.handleEvent("graph:patch", (patch) => this.patch(patch));
    this.handleEvent("graph:overlay", ({ ids }) => this.overlay(ids));
  },

  patch({ nodes, edges, remove }) {
    const cy = this.cy;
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
      nodeRepulsion: () => 8000,
      idealEdgeLength: () => 80,
    }).run();
    placed.unlock();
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
