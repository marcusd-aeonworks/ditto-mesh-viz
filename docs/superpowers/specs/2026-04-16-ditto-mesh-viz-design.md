# `ditto-mesh-viz` — Design Spec

## Context

Ditto is an offline-first peer-to-peer sync SDK. Developers need a way to see
what the mesh is doing at runtime: which peers are connected over which
transports, what data is flowing, why a document isn't reaching a peer. No
official real-time visualizer exists; the Ditto Portal dashboard is cloud-side
and coarse.

This spec covers **`ditto-mesh-viz`** (the reusable client-side library) **and
`ditto-mesh-ops`** (an MVP self-hostable dashboard that consumes the library).
Both ship in v1. Further glue tiers (recorder/replay, alerting, Go/Rust
server-side agent, SaaS/multi-tenant ops) are out of scope here — each gets
its own spec.

**Success bar for v1**:
1. Library shippable to npm with docs + examples, public API stable enough that
   future ops work doesn't force breaking changes.
2. `ditto-mesh-ops` runs as a self-hosted Docker container against a real
   Ditto app and exercises the library's full feature set (topology, activity,
   timeline scrub, peer inspector, doc-trace, lag heatmap, issue banners).

The project lives at `/Users/marcus/Development/ditto_visualizer`, currently
containing two throwaway sketches (`index.html`, `PresenceGraphView.swift`) that
informed the design. The monorepo described below replaces both.

## Scope (locked-in via brainstorming)

- **Product**: library + MVP ops dashboard in v1. Glue tier (recorder/replay,
  alerting, server-side adapter) and multi-tenant SaaS ops are future work.
- **Primary job of the library**: layered view — topology + activity +
  troubleshooting, all at full depth.
- **Primary job of ops dashboard**: self-hosted, single-tenant monitor for one
  Ditto app. Adds historical retention (SQLite) beyond the library's in-memory
  buffer and serves as the reference consumer of the library.
- **Integration surface**: high-level Ditto adapter, Cloud HTTP adapter,
  **and** a low-level data API. All three ship in v1.
- **Framework**: React component + vanilla JS wrapper (mounts React internally).
- **Rendering**: 3D default (`react-force-graph-3d` / three.js), 2D toggle
  (`react-force-graph-2d`).
- **Mesh count**: single-mesh per component instance; dashboard composes many.
- **Time**: live + internal rolling buffer with timeline scrub.
- **Troubleshooting at full depth**: peer inspector, doc-trace by `_id`,
  replication-lag heatmap, issue banners.
- **License**: MIT.

## Architecture — monorepo of composable packages

pnpm workspace. No package imports up-tree.

```
ditto-mesh-viz/
├─ packages/
│  ├─ core/                @ditto-mesh/core
│  │   └─ Framework-agnostic. Event types, MeshState, timeline buffer,
│  │      MeshEngine, renderer abstractions (3D + 2D). No Ditto, no React.
│  ├─ adapter-sdk/         @ditto-mesh/adapter-sdk
│  │   └─ Ditto JS SDK → core events. Peer-dep on @dittolive/ditto.
│  ├─ adapter-cloud/       @ditto-mesh/adapter-cloud
│  │   └─ Ditto HTTP API + CDC → core events. Doc-trace query method.
│  ├─ react/               @ditto-mesh/react
│  │   └─ <MeshViz /> + hooks. Thin binding on core.
│  ├─ vanilla/             @ditto-mesh/vanilla
│  │   └─ createMeshViz(el, opts). Bundles React internally.
│  └─ ops/                 @ditto-mesh/ops
│      └─ MVP self-hostable Next.js dashboard. Consumes /react + both adapters.
│         Not published to npm; shipped as a Docker image.
├─ apps/storybook/         Examples — one story per layer/feature.
├─ docs/                   Getting-started + per-package READMEs.
├─ .changeset/             Changesets versioning.
└─ .github/workflows/      Lint, typecheck, test, build, publish-on-tag.
```

**Dependency direction**: adapters → core; react/vanilla → core; ops → react +
adapters. Core never imports Ditto or React. That constraint is what keeps the
low-level data API honest.

**Published packages at v1**: core, adapter-sdk, adapter-cloud, react, vanilla.

## Core data model

### Event types — adapter (or consumer) to engine

```ts
type MeshEvent = { at: number } & (
  | { type: "peer.upsert"; peerId: string; data: PeerState }
  | { type: "peer.remove"; peerId: string }
  | { type: "connection.upsert"; from: string; to: string; transport: Transport; meta?: ConnectionMeta }
  | { type: "connection.remove"; from: string; to: string; transport: Transport }
  | { type: "activity.pulse"; from: string; to: string; collection?: string; bytes?: number; msgs?: number }
  | { type: "subscription.change"; peerId: string; subs: Subscription[] }
  | { type: "observer.change"; peerId: string; observers: Observer[] }
  | { type: "doc.event"; docId: string; collection: string; peerId: string; op: "insert" | "update" | "delete" }
  | { type: "lag.update"; peerId: string; lagMs?: number; vsCommit?: number }
  | { type: "issue"; level: "info" | "warn" | "error"; scope: { peerId?: string; edge?: EdgeKey }; code: string; message: string }
  | { type: "source.status"; sourceId: string; state: "connecting" | "connected" | "disconnected" | "error"; detail?: string }
);
```

Discriminated union so consumers get exhaustive-match safety in TS.

### Materialized state — the thing the renderer reads

```ts
type MeshState = {
  localPeerId: string | null;
  peers: Map<PeerId, PeerState>;
  connections: Map<EdgeKey, ConnectionState>; // "from|to|transport"
  subscriptions: Map<PeerId, Subscription[]>;
  observers: Map<PeerId, Observer[]>;         // local peer from SDK; remotes on-demand via cloud
  docTrace: Map<DocId, DocTraceState>;
  lags: Map<PeerId, number>;
  issues: Issue[];                            // dedup by code + scope
  sources: Map<SourceId, SourceStatus>;
};
```

### Timeline buffer

Ring of events + periodic snapshots (default: every 500 events or 10s — whichever fires first).
`seekTo(ts)` finds the nearest snapshot ≤ ts and folds events forward.
`liveState()` always returns the head. Default cap: **10 min or 50k events**,
whichever fills first. Configurable via prop.

Snapshots use structural sharing (Immer) so a full snapshot of ~hundreds of peers
is O(changed slices), not O(state size).

### Engine API (the only contract renderer + bindings consume)

```ts
interface MeshEngine {
  ingest(event: MeshEvent | MeshEvent[]): void;
  subscribe(listener: (state: MeshState, diff: StateDiff) => void): Unsubscribe;
  liveState(): MeshState;
  seekTo(ts: number | "live"): void;
  mode(): "live" | "paused";
  timeline(): { start: number; end: number; events: readonly MeshEvent[] };
  dispose(): void;
}
```

Unidirectional contract: **adapters write, renderer reads**. Renderer never
mutates state; adapters never read state.

## Adapter contract

All adapters implement:

```ts
interface Adapter {
  id: SourceId;
  start(engine: MeshEngine): Promise<void>;
  stop(): Promise<void>;
}
```

Push-based. Lifecycle owned by host (React wrapper, or consumer directly).
Multiple adapters attach to one engine; core dedupes peers by `peerId` and
edges by `EdgeKey`.

### `@ditto-mesh/adapter-sdk`

```ts
sdkAdapter(ditto: Ditto, opts?: {
  activityQueries?: string[];   // DQL to observe for activity.pulse; default []
  inferIssues?: boolean;        // capture log warnings → issue events
}): Adapter;
```

- `ditto.presence.observe(...)` → `peer.upsert/remove` + `connection.upsert/remove`
- Per `activityQueries[i]`: `ditto.store.registerObserver(q, …)` → `activity.pulse`
  (proxy — no real bytes; `bytes` left undefined)
- Local `ditto.sync.subscriptions` polled on each presence tick → `subscription.change`
- Store-observer proxy when inspector layer active → `observer.change` for local peer
- JS SDK log warnings (transport disabled, BLE denied, etc.) → `issue`

### `@ditto-mesh/adapter-cloud`

> **Assumption to validate during implementation:** the exact Ditto HTTP API
> endpoints below are illustrative. Before building this adapter, confirm which
> real endpoints deliver device roster, per-peer sync status, commit counters,
> CDC streaming, and doc history — and adjust shape accordingly. If any
> capability isn't available from the HTTP API today, degrade the corresponding
> feature (e.g., lag heatmap shows neutral) rather than faking data.

```ts
cloudAdapter(opts: {
  apiBaseUrl: string;
  appId: string;
  bearerToken: string | (() => Promise<string>);
  cdc?: { collections: string[] };     // enable CDC stream for these
  pollDevicesMs?: number;              // default 5000
}): Adapter & {
  docTrace(docId: string, collection?: string): Promise<void>;
};
```

- `GET /devices` polled → `peer.upsert` with SmallPeerInfo
- `GET /devices/:id/sync-status` per peer (on-demand when inspector opens) →
  `subscription.change`, `observer.change` for remote peers
- CDC stream (SSE if the API supports; otherwise WebSocket) → `doc.event` +
  `activity.pulse` with real `bytes`
- `GET /devices/:id/commit` polled → `lag.update`
- `docTrace(id, collection?)` runs `GET /cdc/docs/:id/history` → ingests
  synthetic `doc.event`s into the engine; scrubber jumps to earliest and plays
  forward

### Low-level data API

Not an adapter. Consumers call `engine.ingest(...)` directly. This is what
`ditto-mesh-ops` will use for replay, what test fixtures use, and what future
Go/Rust server-side agents feed into.

## React API + rendering

### Component

```tsx
<MeshViz
  // Data source — one high-level or explicit adapters
  ditto={dittoInstance}                            // sugar for sdkAdapter
  cloud={{ apiBaseUrl, appId, bearerToken, cdc }}  // sugar for cloudAdapter
  adapters={[sdkAdapter(…), cloudAdapter(…)]}      // advanced
  engine={existingEngine}                          // advanced: BYO engine

  // Rendering
  renderer="3d" | "2d"                             // default "3d"
  theme={darkTheme}
  layers={{ topology: true, activity: true, troubleshoot: true }}
  focus={{ docId?: string; peerId?: string }}

  // Timeline
  timeline={{ maxEvents?: 50_000; maxAgeMs?: 600_000; showScrub?: true }}

  // Callbacks + refs
  onPeerClick={(peer) => …}
  onEngineReady={(engine) => …}
  ref={meshRef}
/>
```

### Imperative handle

```ts
meshRef.current.seekTo(ts | "live");
meshRef.current.docTrace(docId, collection?);
meshRef.current.snapshot(): Promise<Blob>;   // PNG for demos/docs
meshRef.current.engine: MeshEngine;
```

### Hooks (for composing custom UIs)

```ts
useMeshEngine({ adapters }): MeshEngine
useMeshState(engine): MeshState          // re-renders on diff
useSourceStatus(engine): Map<SourceId, SourceStatus>
```

### Rendering stack

- **3D**: `react-force-graph-3d` — three.js, force sim, particles, drag/orbit
  out of the box. Target 60fps up to ~200 peers; if the main-thread force sim
  becomes the bottleneck, move the sim to a Web Worker as a v1 optimization
  (the library supports injecting custom force code, not a turnkey worker flag).
- **2D**: `react-force-graph-2d` — same API shape. Runtime toggle preserves
  camera where possible.
- **Overlay system**: absolute-positioned HTML layer above the canvas for peer
  cards, issue banners, doc-trace tooltips. Positions tracked frame-by-frame
  from `graph.graph2ScreenCoords(node)`.
- **Layer compositor**: each layer (topology / activity / troubleshoot) is a
  React subtree reading from the engine. Toggling a layer adds/removes overlays;
  the force sim and scene graph persist.

## Troubleshooting features

### Peer inspector — subscriptions + observers

- Trigger: click a peer node.
- Card anchored to projected 2D position, updated on each frame.
- Local peer: adapter-sdk provides subs + observers (adapter wraps
  `store.registerObserver` with a proxy when the inspector layer is enabled,
  unwrapping when disabled, to avoid overhead).
- Remote peer: cloud adapter fetches `sync-status` on demand.
- Content: peer key, device name, transports + signal, DQL subscriptions,
  observer count, metadata JSON, scoped issues.
- Close: Esc, click-outside, or select another peer.

### Doc-trace by `_id`

- Trigger: `⌘K` / toolbar button opens input; `meshRef.current.docTrace(id)`.
- Engine calls cloud adapter's `docTrace(id)`; synthetic `doc.event`s flow back
  through `ingest`.
- Visual: peers holding the doc get a highlight ring; edges pulse in chronological
  mutation order; scrubber jumps to earliest event and plays; side panel lists
  ordered history (ts + peer + op).
- Cleared focus removes highlights; buffered events stay so re-open is instant.

### Replication-lag heatmap

- Requires cloud adapter.
- Node color: lerp red → yellow → green over a configurable `lagMs` range.
- Edge saturation: min of endpoints' lag.
- Peers without lag data render neutral — no false confidence.
- Toggle surfaces a gradient legend.

### Issue banners

- Engine maintains a dedup'd `issues[]` keyed by `code + scope`.
- adapter-sdk emits: transport disabled, BLE permission denied, WS auth failed,
  unsupported query, etc.
- adapter-cloud emits: device offline > threshold, CDC stream dropped, token
  expiring, device last-seen > N minutes.
- Render: top-right stack; click focuses the scoped peer/edge; `info`
  auto-fades after N seconds; `warn`/`error` persist until the condition clears.

### Shared HUD

- Bottom bar: play/pause, timeline scrubber, layer toggles (T/A/I), renderer
  toggle (3D/2D), doc-trace search, snapshot button.
- Top bar: source-status chips (green/amber/red per adapter), issue count badge.

## `@ditto-mesh/ops` — MVP dashboard

Self-hostable Next.js app. **Single-tenant, single Ditto app per deployment.**
Consumes `@ditto-mesh/react` + `@ditto-mesh/adapter-cloud` (primary) and
optionally `@ditto-mesh/adapter-sdk` (if the dashboard is embedded next to a
browser-side Ditto instance). Runs as a Docker container; configured purely
via env vars. Not published to npm.

### Configuration (env vars)

| Var | Required | Description |
|-----|----------|-------------|
| `DITTO_APP_ID` | yes | Target Ditto app identifier |
| `DITTO_PORTAL_TOKEN` | yes | Bearer token with read access to the cloud API |
| `DITTO_API_BASE_URL` | no | Defaults to Ditto cloud production endpoint |
| `OPS_ADMIN_TOKEN` | yes | Shared secret for dashboard login (bearer cookie) |
| `OPS_DB_PATH` | no | SQLite file path; unset disables retention |
| `OPS_CDC_COLLECTIONS` | no | Comma-separated collections to stream via CDC |
| `OPS_RETENTION_DAYS` | no | How long to keep retained events (default 7) |

Startup validates required vars and exits with a readable error if any are
missing.

### Routes

- `/login` — bearer-token entry form; sets an httpOnly cookie.
- `/` — main dashboard. Renders `<MeshViz cloud={…} />` full-screen with an
  extended timeline scrubber that crosses beyond the in-memory buffer window by
  paging historical events from `/api/events`.
- `/api/events?from=&to=&cursor=` — returns retained events in chronological
  pages; used by the dashboard when scrubbing outside the live buffer.
- `/api/doc-trace/:id` — proxies the cloud adapter's doc-trace query
  server-side (keeps the portal token off the browser).
- `/api/health` — liveness check for the container runtime.

### Retention

The ops server runs its own `MeshEngine` instance (same library, server-side),
subscribes to all cloud adapter events, and writes them to SQLite in batches
(WAL mode, 200-event flushes). A background job trims rows older than
`OPS_RETENTION_DAYS`. The browser dashboard runs a second `MeshEngine`
in-browser; when the user scrubs past the in-memory buffer, the React wrapper
requests pages from `/api/events` and ingests them into the browser engine.

### Auth model

Bearer-token login only at v1 — no user accounts, no OAuth. The single
`OPS_ADMIN_TOKEN` protects both the dashboard and its API routes. Explicitly
documented as "internal tool hardening" rather than SaaS-grade auth; SSO / RBAC
is deferred to a full-ops follow-on spec.

### Deployment

- `packages/ops/Dockerfile` — multi-stage Node build, final stage on `node:20-alpine`.
- `packages/ops/docker-compose.example.yml` — reference stack with a named volume
  for the SQLite file.
- `packages/ops/README.md` — run-locally, run-in-docker, env-var reference.

### Out of scope for ops v1

- Multi-tenant / multi-Ditto-app support.
- User accounts, OAuth/SSO, RBAC.
- Alerting, webhooks, on-call integrations.
- Postgres / managed DB (SQLite covers the single-tenant retention need).
- Hosted service (run-it-yourself only at v1).

## Error handling

- **Adapter**: catches its own exceptions and translates to `issue` or
  `source.status` events. Never throws synchronously into React.
- **Engine**: `ingest` is idempotent; out-of-order events tolerated via `at`
  timestamps. Unknown event types logged and dropped, not thrown.
- **React**: error boundary around `<MeshViz />` — render crashes show a
  diagnostic card with "copy state as JSON" rather than unmounting the host app.
- **Cloud adapter reconnect**: exponential backoff with jitter; UI reflects
  `source.status` so users see "cloud: reconnecting…"; last known state cached
  so nodes don't blink out during reconnect.

## Testing

- **Unit** (Vitest): engine reducers, timeline scrub correctness, adapter event
  translation with stub Ditto + stub HTTP.
- **Component** (Vitest + `@testing-library/react`): hooks, overlay positioning,
  HUD interactions.
- **Integration** (Node): two Ditto peers in the same test process, adapter-sdk
  attached, assert expected event sequence on join/leave/sync.
- **Visual** (Storybook + Playwright screenshot diff): one story per layer, per
  renderer mode, per troubleshoot feature.
- **Performance harness**: synthetic fixture with 500 peers via low-level API;
  asserts ≥30 fps.
- **Not in CI**: live Ditto cloud. Cloud adapter tests use a recorded CDC
  fixture replayed through the low-level data API.

## Build & publish

- **Per-package build**: Vite library mode + `vite-plugin-dts` for types.
  TypeScript is source-of-truth.
- **Versioning**: Changesets. Packages version together pre-1.0; independent
  afterward.
- **Registry**: npm under `@ditto-mesh/*`. Alphas until the API settles.
- **Docs**: hosted Storybook = primary reference; README per package; one
  getting-started guide at repo root; TypeDoc-generated API docs.
- **CI**: GitHub Actions — lint (ESLint + Prettier), typecheck, Vitest, Playwright,
  build all packages, publish on tag.

## Roadmap

- **v1** (this spec):
  - Library: core, adapter-sdk, adapter-cloud, react, vanilla; topology +
    activity + troubleshooting full depth; timeline scrub.
  - Ops: MVP self-hostable Next.js dashboard, SQLite retention, Docker image,
    bearer-token auth.
- **Future sub-projects** (each gets its own spec):
  - Full-ops: multi-tenant, OAuth/SSO, Postgres, hosted mode.
  - Recorder/replay module.
  - Alerting and webhook layer.
  - Go/Rust server-side adapter.
  - Community plugin API if demand materializes.

## Critical files

This design assumes the repo is re-scaffolded from scratch — the current
sketches are informational only. Implementation will touch:

- `pnpm-workspace.yaml`, root `package.json`, `tsconfig.base.json`
- `packages/core/**` — engine, event types, timeline, renderer abstractions
- `packages/adapter-sdk/**` — Ditto JS SDK observer pipeline
- `packages/adapter-cloud/**` — HTTP + CDC pipeline, doc-trace
- `packages/react/**` — `<MeshViz>`, hooks, overlay system
- `packages/vanilla/**` — `createMeshViz`
- `packages/ops/**` — Next.js app, SQLite retention, Docker image, auth
- `apps/storybook/**` — examples per feature
- `.github/workflows/ci.yml`, `.changeset/config.json`

## Verification

1. **Unit + component tests** pass under `pnpm test`.
2. **Integration**: `pnpm test:integration` spins up two in-process Ditto peers
   and asserts presence + activity events flow into a `MeshEngine`.
3. **Storybook**: `pnpm storybook` runs; every story renders cleanly in 3D and
   2D, with and without each layer toggled.
4. **Manual E2E**: local Ditto app with `<MeshViz ditto={…} />` — peer appears
   in graph, transports colored correctly, click shows inspector, pulses on
   document changes.
5. **Cloud E2E**: a real Ditto Cloud app with `<MeshViz cloud={…} />` — device
   roster populates, `docTrace("somedocid")` highlights correct peers, lag
   heatmap colors stale devices red, issue banner appears when token rotates.
6. **Perf**: `pnpm test:perf` — 500-peer synthetic fixture holds ≥30 fps.
7. **Ops dashboard**: `docker compose up` in `packages/ops` starts the
   container with sample env vars; `/login` accepts the admin token; `/` loads
   the dashboard against the configured Ditto app; scrubbing past the in-memory
   buffer fetches `/api/events` pages; doc-trace via `/api/doc-trace/:id`
   works end-to-end.
8. **Retention**: after running ops for longer than the in-memory buffer, the
   SQLite file holds retained events, and restarting the container replays
   recent history into the dashboard on load.

## Out of scope (will decline)

- Fleet-federated mesh rendering inside this component (dashboard's job).
- Built-in persistence / recording beyond the in-memory ring buffer.
- Alerting / webhook integration (future sub-project).
- Non-Ditto mesh sources (consumers feed via low-level API if they want).
- Mobile-native (iOS/Android) renderers — library is web-only.
- 4.x vs 5.x SDK divergence — target the latest (v4) per skill guidance;
  add v5 support reactively when it reaches GA.

## Next step

Once this spec is approved, invoke `superpowers:writing-plans` to produce an
implementation plan broken into milestones:

1. Scaffold monorepo (git + pnpm workspace + tsconfig + CI skeleton).
2. Core event/state/engine + timeline buffer + unit tests.
3. adapter-sdk + React `<MeshViz>` at the "current sketch but typed" fidelity.
4. Scrub UI + layer compositor + HUD chrome.
5. adapter-cloud (endpoint validation → roster → CDC → lag) + remote peer inspector.
6. Doc-trace end-to-end.
7. Issue banners + error surface.
8. Storybook, Playwright visuals, perf harness.
9. Library docs + v1 alpha publish to npm.
10. Ops scaffold (Next.js app, env-var config, login, health).
11. Ops retention (SQLite + `/api/events` paging + restart-replay).
12. Ops doc-trace proxy route + end-to-end wiring.
13. Ops Dockerfile + docker-compose example + ops README.
14. End-to-end validation against a real Ditto app + cloud token.
