// Offline 2D Canvas renderer. Swift owns authentication, graph semantics and caching.
import ForceGraph from 'force-graph';
import { forceCollide } from 'd3-force-3d';
import { ProgressiveReveal, compareIDs } from './progressive-reveal.mjs';
import { StarHistoryPlayback, starHistoryAspect, starHistoryRootRadius } from './star-history.mjs';

const container = document.getElementById('graph');
let relation = 'following', kind = 'follow';
let session = '', root = '', selected = null, dark = false, reduceMotion = false;
let destroyed = false, active = true, lastDrag = -Infinity;
let lastSequence = 0;
let imageAttempt = 0, lastAvatarRevision = 0;
let pendingView = null;
let pathEdges = new Set(), highlightedNodes = new Set();
let selectedPath = [], animationFrame = null, lastAnimationDraw = -Infinity;
let outgoingPath = [], pathChangedAt = -Infinity;
const reveal = new ProgressiveReveal(), placed = new Set();
let graphRevision = -1, lastProgress = '', overviewStarted = false;
let selectionRevision = 0, visibleLinkCount = 0;
const renderedRelations = new Map();
const incidentLinks = new Map(), visibleNodeIDs = new Set(), visibleEdgeKeys = new Set();
let visibleNodes = [], visibleLinks = [], visibleTopologyDirty = true;
const tagCaptions = [];
let hasAppearance = false, firstNodePainted = false, presented = false;
let adjacentNodes = new Set();
let directionLinks = [], hoveredLink = null;
const nodes = new Map(), links = new Map(), resources = new Map();
const avatarOverrides = new Map();
// Local reads must keep moving even when remote downloads are slow/offline.
const cacheQueue = { pending: [], active: 0, limit: 8, cacheOnly: true };
const downloadQueue = { pending: [], active: 0, limit: 8, cacheOnly: false };
const avatarFades = new Set();
const avatarPulses = new Set(), pulsedAvatars = new Set();
// A soft budget evicts only offscreen, completed resources. Never evict visible
// avatars to hit an arbitrary count: that would create placeholder/cache-read churn.
const avatarBudget = 512;
let viewportBounds = null, nextAvatarTrim = 0;
const isTagGraph = () => kind === 'tags';
const isStarHistory = () => kind === 'stars';
let starHistory = null, starCameraZoom = 0, automaticStarCamera = true;
// 仓库拖动沿用星标回放的定点坐标，只改被拖节点；列表定位接管镜头后不再自动构图。
const starRippleDuration = 720, starRippleInterval = 3_000;
let starRipple = null, lastStarRippleAt = -Infinity, selectedStarID = null;
let locatedStarID = null, starDrag = null;
const starDragSettleFrames = 18;
const starHoverDuration = 150;
const starHoverTransitions = new Map();
let hoveredStarID = null, canvasHoveredStarID = null, listHoveredStarID = null;
const endpoint = value => typeof value === 'object' ? value.id : value;
const edgeKey = (a, b) => `${a}:${b}`;
// Degree describes only the loaded presentation graph. Logarithmic scaling keeps
// a high-degree hub readable without allowing it to cover the surrounding graph.
const radius = node => node.radius ?? 10;
const isPath = link => pathEdges.has(edgeKey(endpoint(link.source), endpoint(link.target)));
const isAdjacent = link => selected != null &&
  (endpoint(link.source) === selected || endpoint(link.target) === selected);
const pathColor = () => dark ? '#53c9b5a0' : '#087f758c';
const linkColor = link => isPath(link) ? pathColor() : isAdjacent(link) ?
  (dark ? '#9aafbf70' : '#526c8068') : (dark ? '#65788b45' : '#8196ab40');
// All loaded memberships have the same stroke. Selection stays local and undirected.
function membershipColor(link) {
  if (isAdjacent(link)) return pathColor();
  if (selected) return dark ? '#65788b18' : '#8196ab18';
  return dark ? '#65788b45' : '#8196ab40';
}
const post = (type, extra = {}) => {
  if (!destroyed) window.webkit?.messageHandlers.followGraph.postMessage({ type, session, ...extra });
};

/** Native SF Symbol PNGs are black and transparent; tint them against each tag color. */
function symbolInk(fillStyle) {
  const [r, g, b] = [1, 3, 5].map(index => parseInt(fillStyle.slice(index, index + 2), 16));
  return r * 299 + g * 587 + b * 114 < 145000 ? '#ffffff' : '#000000';
}

/** Rasterize each avatar once; Canvas drawing never allocates GPU textures or images per frame. */
function paint(resource, node, placeholder = false) {
  const surface = placeholder ? resource.placeholder : resource.canvas;
  if (!surface) return;
  const ctx = surface.getContext('2d');
  ctx.clearRect(0, 0, surface.width, surface.height);
  ctx.save();
  // The app logo stays sharp when zoomed; ordinary avatars keep their small cache.
  ctx.scale(surface.width / 64, surface.height / 64);
  ctx.beginPath();
  ctx.arc(32, 32, 32, 0, Math.PI * 2);
  ctx.clip();
  const tag = node.kind === 'tag';
  const color = tag && /^#[0-9a-f]{6}$/i.test(node.color) ? node.color : null;
  const badge = color || (dark ? '#46586a' : '#cdd9e5');
  ctx.fillStyle = badge;
  ctx.fillRect(0, 0, 64, 64);
  if (resource.loaded && !placeholder) {
    if (tag) {
      const { naturalWidth, naturalHeight } = resource.image;
      const scale = 36 / Math.max(naturalWidth, naturalHeight);
      const width = naturalWidth * scale, height = naturalHeight * scale;
      ctx.filter = symbolInk(badge) === '#ffffff' ? 'brightness(0) invert(1)' : 'brightness(0)';
      ctx.drawImage(resource.image, (64 - width) / 2, (64 - height) / 2, width, height);
      ctx.filter = 'none';
    } else if (node.kind === 'app') {
      ctx.drawImage(resource.image, 0, 0, 64, 64);
    } else ctx.drawImage(resource.image, 0, 0, 64, 64);
  } else {
    ctx.fillStyle = tag ? symbolInk(badge) : dark ? '#ffffff' : '#24374a';
    ctx.font = 'bold 28px -apple-system, sans-serif';
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';
    ctx.fillText((node.login || node.name).slice(0, 1).toUpperCase(), 32, 33);
  }
  ctx.restore();
}

/** Bound avatar requests; removed nodes and teardown release in-flight handlers too. */
function drainImages(queue) {
  while (!destroyed && queue.active < queue.limit && queue.pending.length) {
    const [node, resource] = queue.pending.shift();
    if (resources.get(node.id) !== resource) continue;
    queue.active++;
    const image = new Image();
    resource.image = image;
    let finished = false;
    const finish = () => {
      if (finished) return;
      finished = true;
      image.onload = image.onerror = null;
      resource.cancel = null;
      queue.active--;
      drainImages(queue);
    };
    resource.cancel = () => { finish(); image.src = ''; };
    image.onload = () => {
      if (finished) return;
      if (!destroyed && resources.get(node.id) === resource) {
        if (!reduceMotion && !queue.cacheOnly) {
          // Keep a second surface only for the actual network crossfade.
          resource.placeholder = avatarSurface();
          resource.placeholder.getContext('2d').drawImage(resource.canvas, 0, 0);
        }
        resource.probing = false;
        resource.loaded = true;
        // Disk/memory hits are already available content: never replay a download fade.
        resource.loadedAt = queue.cacheOnly ? -Infinity : performance.now();
        paint(resource, node);
        if (!reduceMotion && !queue.cacheOnly) avatarFades.add(resource);
        // Invalidate one frame even after the force simulation has stopped.
        graph.nodeCanvasObject(drawNode);
        syncAnimation();
      }
      finish();
    };
    image.onerror = () => {
      if (finished) return;
      resource.failed = !queue.cacheOnly;
      finish();
      if (queue.cacheOnly && !destroyed && resources.get(node.id) === resource) {
        resource.probing = false;
        // A local miss releases first-frame presentation immediately, without
        // waiting for the network. Keep the existing placeholder/download fade.
        graph.nodeCanvasObject(drawNode);
        if (node.glyph) return; // Bundled images and native symbols have no network fallback.
        if (node.id === selected) downloadQueue.pending.unshift([node, resource]);
        else downloadQueue.pending.push([node, resource]);
        drainImages(downloadQueue);
      }
    };
    if (node.glyph) image.src = node.glyph;
    else {
      const url = new URL(node.avatar);
      if (!queue.cacheOnly) url.hostname = 'load';
      url.searchParams.set('attempt', String(++imageAttempt));
      image.src = url.href;
    }
  }
}

/** Selection promotes queued work without exceeding eight downloads or cancelling
 * unrelated requests. Explicit re-click retries a failed avatar once, never in a render loop.
 */
function prioritizeAvatar(id) {
  const node = nodes.get(id);
  if (!node?.avatar && !node?.glyph) return;
  let resource = resources.get(id);
  if (resource?.failed) {
    discardAvatar(id);
    resource = null;
  }
  resource ??= avatar(node);
  for (const queue of [cacheQueue, downloadQueue]) {
    const index = queue.pending.findIndex(([, value]) => value === resource);
    if (index > 0) queue.pending.unshift(...queue.pending.splice(index, 1));
    drainImages(queue);
  }
}

/** Drop queued work before cancelling: cancellation drains its queue synchronously.
 * Deleting identity first prevents a captured stale callback from reviving the old image.
 */
function discardAvatar(id) {
  const resource = resources.get(id);
  resources.delete(id);
  avatarFades.delete(resource);
  avatarPulses.delete(resource);
  for (const queue of [cacheQueue, downloadQueue]) {
    queue.pending = queue.pending.filter(([node]) => node.id !== id);
  }
  resource?.cancel?.();
  if (resource) {
    if (resource.image) resource.image.src = '';
    resource.image = null;
    resource.canvas.width = resource.canvas.height = 0;
    releasePlaceholder(resource);
  }
}

/** Free the backing pixels explicitly; a detached Canvas can otherwise retain them until GC. */
function releasePlaceholder(resource) {
  if (!resource.placeholder) return;
  resource.placeholder.width = resource.placeholder.height = 0;
  resource.placeholder = null;
}

function avatarSurface(size = 64) {
  const canvas = document.createElement('canvas');
  canvas.width = canvas.height = size;
  return canvas;
}

/** Match current graph coordinates once per base frame, not once per avatar. */
function updateViewportBounds() {
  const center = graph.centerAt(), scale = graph.zoom();
  viewportBounds = { left: center.x - innerWidth / (2 * scale), right: center.x + innerWidth / (2 * scale),
    top: center.y - innerHeight / (2 * scale), bottom: center.y + innerHeight / (2 * scale), scale };
}

function avatarOnscreen(node) {
  if (!viewportBounds || node.id === reveal.root || node.id === selected) return true;
  // Include both entry/pop and avatar pulse overshoot, plus the screen-space stroke.
  const pad = radius(node) * 1.31 +
    (isTagGraph() && node.kind === 'tag' ? 26 : 4) / viewportBounds.scale;
  return node.x + pad >= viewportBounds.left && node.x - pad <= viewportBounds.right &&
    node.y + pad >= viewportBounds.top && node.y - pad <= viewportBounds.bottom;
}

/** Trim at most twice per second; in-flight work, fades and all visible avatars stay pinned.
 * Re-entering the viewport probes native cache first, so eviction is not a network refresh.
 */
function trimAvatars() {
  const now = performance.now();
  if (resources.size <= avatarBudget || now < nextAvatarTrim) return;
  nextAvatarTrim = now + 500;
  const candidates = [...resources].filter(([id, resource]) => {
    const node = nodes.get(id);
    return resource.loaded && !resource.cancel && !avatarFades.has(resource) &&
      !avatarPulses.has(resource) && !avatarOnscreen(node);
  });
  candidates.sort((a, b) => a[1].lastUsed - b[1].lastUsed);
  for (const [id] of candidates) {
    if (resources.size <= avatarBudget) break;
    discardAvatar(id);
  }
}

/** The card has made this avatar available in native cache. Restart only its
 * image probe with a fresh request identity, without rebuilding graphData or camera.
 */
function refreshCardAvatar(event) {
  if (event.revision <= lastAvatarRevision) return;
  lastAvatarRevision = event.revision;
  if (event.id !== selected || !nodes.has(event.id)) return;
  const node = nodes.get(event.id);
  const resource = resources.get(event.id);
  if (resource?.loaded && node.avatar === event.source) return;
  discardAvatar(event.id);
  avatarOverrides.set(event.id, event.source);
  node.avatar = event.source;
  prioritizeAvatar(event.id);
}

function avatar(node) {
  if (!resources.has(node.id)) {
    const probing = Boolean(node.avatar || node.glyph);
    const resource = { canvas: avatarSurface(node.kind === 'app' ? 1024 : 64), placeholder: null, loaded: false, probing };
    resources.set(node.id, resource);
    paint(resource, node);
    if (probing) { cacheQueue.pending.push([node, resource]); drainImages(cacheQueue); }
  }
  const resource = resources.get(node.id);
  resource.lastUsed = performance.now();
  return resource;
}

/** Start on the first visible avatar paint, not its prefetch completion. Keep the
 * session identity after LRU eviction so cache reads and theme changes never replay it.
 * This affects drawing only: force radii and pointer hit areas remain unchanged.
 */
function avatarPulse(node, resource) {
  if (!resource.loaded) return 1;
  if (!pulsedAvatars.has(node.id)) {
    pulsedAvatars.add(node.id);
    if (!reduceMotion) {
      resource.pulseAt = performance.now();
      avatarPulses.add(resource);
      syncAnimation();
    }
  }
  if (reduceMotion || !avatarPulses.has(resource)) return 1;
  const progress = Math.min(1, (performance.now() - resource.pulseAt) / 240);
  const phase = progress < 0.4 ? progress / 0.4 : (1 - progress) / 0.6;
  return 1 + 0.18 * (1 - (1 - phase) ** 3);
}

function starHoverProgress(id, now) {
  const transition = starHoverTransitions.get(id);
  if (!transition) return hoveredStarID === id ? 1 : 0;
  const progress = Math.min(1, (now - transition.startedAt) / starHoverDuration);
  const eased = 1 - (1 - progress) ** 3;
  return transition.from + (transition.to - transition.from) * eased;
}

function hoverStar(node) {
  if (!isStarHistory()) return;
  canvasHoveredStarID = node?.id ?? null;
  updateStarHover();
}

/** 列表悬停优先于画布的迟到拾取反馈。两者共用同一缩放过渡和稳定的点击区域。 */
function updateStarHover() {
  const candidate = listHoveredStarID !== root && reveal.visible.has(listHoveredStarID) ?
    listHoveredStarID : canvasHoveredStarID;
  const next = candidate !== root && reveal.visible.has(candidate) ? candidate : null;
  if (next === hoveredStarID) return;
  if (!reduceMotion) {
    const now = performance.now();
    for (const [id, to] of [[hoveredStarID, 0], [next, 1]]) {
      if (id === null) continue;
      const from = starHoverProgress(id, now);
      if (from !== to) starHoverTransitions.set(id, { from, to, startedAt: now });
      else starHoverTransitions.delete(id);
    }
  }
  hoveredStarID = next;
  graph.nodeCanvasObject(drawNode);
  // ForceGraph 在自身绘制回调中报告悬停，这里只安排尺寸动画，避免递归启动画布。
  if (animationFrame === null && starHoverTransitions.size > 0) {
    animationFrame = requestAnimationFrame(animate);
  }
}

/** Avatars keep graph-space geometry; picking additionally guarantees a small screen-space target. */
function drawNode(node, ctx, scale, located = false) {
  const stars = isStarHistory();
  const anchor = node.id === reveal.root;
  if (stars && node.id === locatedStarID && !located) return;
  // Star replay can paint the signed-in user's initial while their avatar loads.
  if (anchor && !stars && avatar(node).probing) return;
  if (!avatarOnscreen(node)) return;
  const now = performance.now();
  const progress = reduceMotion || located || (anchor && kind !== 'follow') ? 1 : reveal.progress(node.id, now);
  if (kind !== 'follow' && progress === 0) return;
  if (anchor) firstNodePainted = true;
  // A short ease-out-back gives a readable pop without a perpetual spring simulation.
  const overshoot = progress - 1;
  const pop = progress === 0 ? 0 : 1 + 2.70158 * overshoot ** 3 + 1.70158 * overshoot ** 2;
  let r = radius(node) * Math.max(0.01, pop);
  const arrivingStar = stars && !anchor && progress < 1;
  const selectedStar = stars && node.id === selectedStarID;
  const hover = stars && !reduceMotion ? starHoverProgress(node.id, now) : 0;
  const hoveredStar = stars && (node.id === hoveredStarID || hover > 0);
  if (selectedStar || located) r = Math.max(r, 6 / scale);
  r *= 1 + hover * 0.15;
  const emphasized = anchor || located || selectedStar || hoveredStar || node.id === selected ||
    highlightedNodes.has(node.id) || adjacentNodes.has(node.id);
  ctx.save();
  const opacity = (!selected || emphasized ? 1 : 0.3) * Math.min(1, progress * 3);
  ctx.globalAlpha = opacity;
  if (r * scale < (stars ? 2 : 3) && !emphasized && !arrivingStar) {
    ctx.beginPath();
    ctx.arc(node.x, node.y, r, 0, Math.PI * 2);
    ctx.fillStyle = dark ? '#92a5b8' : '#687f96';
    ctx.fill();
  } else {
    const resource = avatar(node);
    r *= avatarPulse(node, resource);
    const fade = !resource.loaded || reduceMotion ? 1 :
      Math.min(1, Math.max(0, (now - resource.loadedAt) / 280));
    // Keep the letter beneath the fading image, so a late download never flashes
    // an empty circle. The node's selection/reveal opacity still applies to both.
    if (fade < 1) ctx.drawImage(resource.placeholder, node.x - r, node.y - r, r * 2, r * 2);
    ctx.save();
    ctx.globalAlpha = opacity * fade;
    ctx.drawImage(resource.canvas, node.x - r, node.y - r, r * 2, r * 2);
    ctx.restore();
    ctx.beginPath();
    ctx.arc(node.x, node.y, r, 0, Math.PI * 2);
    ctx.strokeStyle = selectedStar || hoveredStar || arrivingStar ? (dark ? '#0a84ff' : '#007aff') :
      emphasized ? (dark ? '#64d8c6' : '#168f83') : (dark ? '#8b99a8' : '#ffffff');
    ctx.lineWidth = (emphasized ? 2 : stars && !arrivingStar ? 0.5 : 1) / scale;
    ctx.stroke();
  }
  if (isTagGraph()) {
    if (anchor || node.id === selected || node.kind === 'tag') {
      tagCaptions.push({ node, y: node.y + r + 5 / scale, opacity, anchor });
    }
  } else if (kind === 'follow' && (anchor || node.id === selected)) {
    ctx.font = `500 ${12 / scale}px -apple-system, sans-serif`;
    ctx.textAlign = 'center';
    ctx.textBaseline = 'top';
    ctx.fillStyle = dark ? '#f5f5f7' : '#1c1c1e';
    ctx.fillText(`@${node.login}`, node.x, node.y + r + 5 / scale);
  }
  ctx.restore();
  return r;
}

/** 定位标记在全部节点之后绘制。文字与描边保持屏幕尺寸，避免被密集头像盖住。 */
function drawLocatedStar(ctx, scale) {
  const node = nodes.get(locatedStarID);
  const bounds = viewportBounds;
  if (!bounds || !node || !reveal.visible.has(node.id)) return;
  const avatarRadius = drawNode(node, ctx, scale, true);
  if (avatarRadius === undefined) return;
  const ringRadius = avatarRadius + 4 / scale;
  const margin = 8 / scale;
  const labelHeight = 26 / scale;
  const padding = 8 / scale;
  ctx.save();
  ctx.beginPath();
  ctx.arc(node.x, node.y, ringRadius, 0, Math.PI * 2);
  ctx.strokeStyle = dark ? '#1c1c1e' : '#ffffff';
  ctx.lineWidth = 6 / scale;
  ctx.stroke();
  ctx.strokeStyle = dark ? '#66b5ff' : '#0057d9';
  ctx.lineWidth = 3 / scale;
  ctx.stroke();

  if (innerWidth <= 32 || innerHeight <= 42) {
    ctx.restore();
    return;
  }
  ctx.font = `600 ${13 / scale}px -apple-system, sans-serif`;
  const labelWidth = Math.min(ctx.measureText(node.name).width + 2 * padding,
    bounds.right - bounds.left - 2 * margin);
  const left = Math.max(bounds.left + margin,
    Math.min(node.x - labelWidth / 2, bounds.right - margin - labelWidth));
  const below = node.y + ringRadius + margin;
  const top = below + labelHeight <= bounds.bottom - margin ? below :
    Math.max(bounds.top + margin, node.y - ringRadius - margin - labelHeight);
  ctx.beginPath();
  ctx.roundRect(left, top, labelWidth, labelHeight, 6 / scale);
  ctx.fillStyle = dark ? '#2c2c2e' : '#ffffff';
  ctx.lineWidth = 1.5 / scale;
  ctx.fill();
  ctx.stroke();
  ctx.fillStyle = dark ? '#f5f5f7' : '#1d1d1f';
  ctx.textAlign = 'center';
  ctx.textBaseline = 'middle';
  ctx.fillText(node.name, left + labelWidth / 2, top + labelHeight / 2, labelWidth - 2 * padding);
  ctx.restore();
}

/** Paint names above both dots and lines so a small repo cannot cover a tag caption. */
function drawTagCaptions(ctx, scale) {
  if (!tagCaptions.length) return;
  ctx.save();
  ctx.textAlign = 'center';
  ctx.textBaseline = 'top';
  ctx.lineJoin = 'round';
  ctx.strokeStyle = dark ? '#1c1c1e' : '#f5f5f7';
  ctx.fillStyle = dark ? '#f5f5f7' : '#1c1c1e';
  ctx.lineWidth = 4 / scale;
  for (const { node, y, opacity, anchor } of tagCaptions) {
    ctx.globalAlpha = opacity;
    ctx.font = `600 ${(anchor ? 14 : 12) / scale}px -apple-system, sans-serif`;
    const maxWidth = (node.kind === 'tag' ? 122 : 244) / scale;
    ctx.strokeText(node.name, node.x, y, maxWidth);
    ctx.fillText(node.name, node.x, y, maxWidth);
  }
  ctx.restore();
  tagCaptions.length = 0;
}

const graph = new ForceGraph(container)
  .minZoom(0.05).maxZoom(8)
  .nodeRelSize(4)
  .nodeVal(node => (radius(node) / 4) ** 2)
  .nodeCanvasObject(drawNode)
  .nodePointerAreaPaint((node, color, ctx, scale = 1) => {
    ctx.fillStyle = color;
    ctx.beginPath();
    // 中心头像不打开详情，命中范围贴合头像，让缩远时的周边空白仍可取消选择。
    const hitRadius = isStarHistory() && node.id === root ? radius(node) :
      Math.max(radius(node), 6 / scale);
    ctx.arc(node.x, node.y, hitRadius, 0, Math.PI * 2);
    ctx.fill();
  })
  .nodeLabel(node => {
    const label = document.createElement('span');
    label.textContent = kind !== 'follow' ? node.name : `${node.name} (@${node.login})`;
    return label;
  })
  .linkWidth(link => isPath(link) ? 1.25 : isAdjacent(link) ? 0.8 : selected ? 0.3 : 0.6)
  .linkColor(link => isTagGraph() ? membershipColor(link) : !isPath(link) && !isAdjacent(link) && selected ?
    (dark ? '#65788b18' : '#8196ab18') : linkColor(link))
  .linkDirectionalArrowColor(linkColor)
  // Native arrow lengths live in graph coordinates and become spikes when zoomed.
  .linkDirectionalArrowLength(() => 0)
  .linkDirectionalArrowRelPos(1)
  .cooldownTicks(120)
  .onRenderFramePre(() => {
    tagCaptions.length = 0;
    updateViewportBounds();
  })
  .onEngineTick(applyPendingView)
  .onEngineStop(applyPendingView)
  .onRenderFramePost((ctx, scale) => {
    if (isTagGraph()) drawTagCaptions(ctx, scale);
    if (isStarHistory() && locatedStarID !== null) drawLocatedStar(ctx, scale);
    drawDirections(ctx, scale);
    // Geometry/zoom changes refresh the overlay in the same frame as the graph.
    // Settled path animation can then leave the base and picking canvases asleep.
    drawFlowOverlay(scale);
    trimAvatars();
    // Script readiness is earlier than the first real Canvas frame. Keep native
    // presentation hidden until the themed graph has actually painted a node.
    if (!presented && hasAppearance && firstNodePainted && session) {
      presented = true;
      post('presented');
      if (kind !== 'follow') syncAnimation();
    }
  })
  .onNodeClick(node => { if (performance.now() - lastDrag > 250) selectNode(node.id); })
  .onNodeHover(hoverStar)
  .onBackgroundClick(() => selectNode(null))
  // Fine edges occupy much of a dense canvas. The library dispatches link hits
  // separately from background hits; both mean deselect in this product.
  .onLinkClick(() => selectNode(null))
  .onLinkHover(link => { if (kind === 'follow') { hoveredLink = link; redrawSelection(); } })
  .onNodeDrag(node => {
    lastDrag = performance.now();
    if (isStarHistory()) {
      pendingView = null;
      automaticStarCamera = false;
      if (node.id === reveal.root) {
        node.x = node.y = node.fx = node.fy = 0;
      } else {
        pushStarNeighbors(node);
      }
    }
  })
  .onNodeDragEnd(node => {
    lastDrag = performance.now();
    if (isStarHistory() && node.id === reveal.root) {
      // ForceGraph may move x/y within the click tolerance. Restore the visual
      // avatar as well as its fixed coordinates so the center cannot drift.
      node.x = node.y = node.fx = node.fy = 0;
    } else {
      node.fx = node.x;
      node.fy = node.y;
      if (isStarHistory()) pushStarNeighbors(node);
    }
  })
  .onZoomEnd(({ x, y, k }) => {
    if (kind === 'follow') post('viewport', { value: [x, y, k] });
  });

// Composite motion above the graph without repainting avatars or the picking canvas.
const flowCanvas = document.createElement('canvas');
flowCanvas.width = flowCanvas.height = 0;
Object.assign(flowCanvas.style, { position: 'absolute', left: '0', top: '0',
  width: '100%', height: '100%', pointerEvents: 'none' });
container.style.position = 'relative';
container.appendChild(flowCanvas);

/** Mirror the library's graph-to-screen transform, including Retina backing size.
 * Resize only when necessary: assigning canvas dimensions also clears its state.
 */
function drawFlowOverlay(scale = graph.zoom(), now = performance.now()) {
  const rippleProgress = starRipple ? (now - starRipple.startedAt) / starRippleDuration : 1;
  const showsRipple = rippleProgress < 1 && active && !document.hidden;
  const showsPath = selectedPath.length > 1 || (outgoingPath.length > 1 && now - pathChangedAt < 180);
  if (reduceMotion || destroyed || (!showsRipple && !showsPath)) {
    // Settled effects release the backing pixels until the next interaction.
    if (flowCanvas.width) flowCanvas.width = flowCanvas.height = 0;
    return;
  }
  const ratio = window.devicePixelRatio || 1;
  const width = Math.round(innerWidth * ratio), height = Math.round(innerHeight * ratio);
  if (flowCanvas.width !== width || flowCanvas.height !== height) {
    flowCanvas.width = width;
    flowCanvas.height = height;
  }
  const ctx = flowCanvas.getContext('2d');
  ctx.setTransform(1, 0, 0, 1, 0, 0);
  ctx.clearRect(0, 0, width, height);
  const origin = graph.graph2ScreenCoords(0, 0);
  ctx.setTransform(ratio * scale, 0, 0, ratio * scale, ratio * origin.x, ratio * origin.y);
  if (showsRipple) drawStarRipple(ctx, scale, starRipple.extent, rippleProgress);
  else drawPathFlow(ctx, scale);
}

/** 用与星标排布相同的椭圆比例扫过头像，只画一条透明光带，不重绘节点。 */
function drawStarRipple(ctx, scale, extent, progress) {
  const radius = extent * progress;
  const halfWidth = Math.max(12 / scale, extent * 0.12);
  const outer = radius + halfWidth;
  const strength = (dark ? 0.28 : 0.5) * Math.min(1, progress * 8) * (1 - progress) ** 0.75;
  const tint = dark ? '202, 228, 255' : '255, 255, 255';
  ctx.save();
  ctx.scale(starHistoryAspect, 1);
  const band = ctx.createRadialGradient(0, 0, Math.max(0, radius - halfWidth), 0, 0, outer);
  band.addColorStop(0, `rgba(${tint}, 0)`);
  band.addColorStop(0.35, `rgba(${tint}, ${strength * 0.25})`);
  band.addColorStop(0.62, `rgba(${tint}, ${strength})`);
  band.addColorStop(1, `rgba(${tint}, 0)`);
  ctx.fillStyle = band;
  ctx.fillRect(-outer, -outer, outer * 2, outer * 2);
  ctx.restore();
}

/** Give immediate visual feedback before Swift's next update pass. The native side still
 * owns loading and receives selection even if the card is already showing this user.
 */
function selectNode(id) {
  if (isStarHistory()) {
    if (id !== null && (id === root || !reveal.visible.has(id))) return;
    if (selectedStarID !== id || (id === null && locatedStarID !== null)) {
      selectedStarID = id;
      if (id === null) locatedStarID = null;
      graph.nodeCanvasObject(drawNode);
    }
    post('select', { id });
    return;
  }
  prioritizeAvatar(id);
  if (selected === id) {
    post('select', { id });
    return;
  }
  selected = id;
  // Compute from the same loaded directed graph immediately. Waiting for a SwiftUI
  // representable update left only the final adjacent edge visible after clicks.
  setPath(isTagGraph() ? [] : pathFromRoot(id));
  const oldCount = reveal.visible.size;
  reveal.show(selectedPath, performance.now());
  if (reduceMotion) reveal.finish();
  if (oldCount !== reveal.visible.size) applyVisibleGraph();
  updateAdjacency();
  redrawSelection();
  syncAnimation();
  post('select', { id });
}

/** The reveal queue already builds the same stable BFS tree on each graph revision.
 * Reuse it for selection instead of sorting/scanning the whole graph on every click.
 */
function pathFromRoot(id) {
  if (!id || !nodes.has(id)) return [];
  const parents = reveal.parents;
  if (!parents.has(id)) return [];
  const path = [];
  for (let current = id; current != null; current = parents.get(current)) path.push(current);
  return relation === 'followers' ? path : path.reverse();
}

function setPath(path) {
  if (path.join(':') !== selectedPath.join(':')) {
    // Keep one outgoing path only; fast switching must not accumulate animation layers.
    outgoingPath = selectedPath;
    pathChangedAt = performance.now();
  }
  selectedPath = path;
  highlightedNodes = new Set(path);
  pathEdges = new Set(path.slice(1).map((id, i) => edgeKey(path[i], id)));
}

/** One shared screen-space phase traverses every directed hop, including hidden
 * distances beneath avatars. Bounded segmented tails avoid blur filters per edge.
 */
function drawPathFlow(ctx, scale = 1) {
  if (!ctx || reduceMotion) return;
  const blend = Math.min(1, (performance.now() - pathChangedAt) / 180);
  if (outgoingPath.length > 1 && blend < 1) drawFlow(ctx, scale, outgoingPath, 1 - blend);
  if (selectedPath.length > 1) drawFlow(ctx, scale, selectedPath, blend);
}

function drawFlow(ctx, scale, path, opacity) {
  if (opacity <= 0) return;
  const spacing = 220 / scale, phase = performance.now() * 0.075 / scale;
  let traveled = 0;
  ctx.save();
  ctx.strokeStyle = dark ? '#8cf5dc' : '#098c7e';
  ctx.lineWidth = 1.6 / scale;
  ctx.lineCap = 'round';
  for (let i = 1; i < path.length; i++) {
    const source = nodes.get(path[i - 1]), target = nodes.get(path[i]);
    if (!source || !target || !links.has(edgeKey(source.id, target.id))) continue;
    const dx = target.x - source.x, dy = target.y - source.y, length = Math.hypot(dx, dy);
    if (!Number.isFinite(length) || length <= 0) continue;
    const start = radius(source) + 2 / scale, end = length - radius(target) - 2 / scale;
    for (let d = ((phase - traveled) % spacing + spacing) % spacing; d < end; d += spacing) {
      if (d < start) continue;
      for (let segment = 0; segment < 7; segment++) {
        const head = d - segment * 4 / scale, tail = Math.max(start, head - 4 / scale);
        if (head <= start) break;
        ctx.globalAlpha = opacity * (1 - segment / 7) ** 2;
        ctx.beginPath();
        ctx.moveTo(source.x + dx * tail / length, source.y + dy * tail / length);
        ctx.lineTo(source.x + dx * head / length, source.y + dy * head / length);
        ctx.stroke();
      }
      const x = source.x + dx * d / length, y = source.y + dy * d / length;
      for (const [size, alpha] of [[4.5, 0.12], [2.2, 0.5], [1, 1]]) {
        ctx.globalAlpha = opacity * alpha;
        ctx.fillStyle = dark ? '#c6fff0' : '#08776c';
        ctx.beginPath();
        ctx.arc(x, y, size / scale, 0, Math.PI * 2);
        ctx.fill();
      }
    }
    // A brief rim pulse at arrival echoes the flow without washing out the avatar.
    const arrival = ((phase - traveled - end) % spacing + spacing) % spacing * scale;
    if (arrival < 24) {
      ctx.globalAlpha = opacity * 0.35 * (1 - arrival / 24);
      ctx.beginPath();
      ctx.arc(target.x, target.y, radius(target) + (2 + arrival / 8) / scale, 0, Math.PI * 2);
      ctx.stroke();
    }
    traveled += length;
  }
  ctx.restore();
}

function updateAdjacency() {
  adjacentNodes = new Set();
  const adjacent = incidentLinks.get(selected) || [];
  for (const link of adjacent) {
    adjacentNodes.add(endpoint(link.source));
    adjacentNodes.add(endpoint(link.target));
  }
  if (isTagGraph()) return;
  // Hubs should not acquire a crown of arrows. Keep the full selected path,
  // and reveal a dense hub's other directions only on the hovered relationship.
  directionLinks = [...pathEdges].map(key => links.get(key)).filter(Boolean);
  if (adjacent.length <= 12) directionLinks.push(...adjacent.filter(link => !isPath(link)));
}

/** Small open chevrons stay six screen points long, with tips three points
 * outside the target avatar. Both dimensions remain stable while zooming.
 */
function drawDirections(ctx, scale = 1) {
  if (!ctx || !selected || isTagGraph()) return;
  const candidates = hoveredLink && isAdjacent(hoveredLink) && !directionLinks.includes(hoveredLink) ?
    [...directionLinks, hoveredLink] : directionLinks;
  ctx.save();
  ctx.lineCap = 'round';
  ctx.lineJoin = 'round';
  ctx.lineWidth = 1.1 / scale;
  for (const link of candidates) {
    const source = nodes.get(endpoint(link.source)), target = nodes.get(endpoint(link.target));
    if (!source || !target || !reveal.visible.has(source.id) || !reveal.visible.has(target.id)) continue;
    const dx = target.x - source.x, dy = target.y - source.y, length = Math.hypot(dx, dy);
    const start = radius(source) + 8 / scale, end = length - radius(target) - 3 / scale;
    if (!Number.isFinite(length) || end - start < 16 / scale) continue;
    const d = end, ux = dx / length, uy = dy / length;
    const x = source.x + ux * d, y = source.y + uy * d;
    const size = 6 / scale, wing = 2.5 / scale;
    ctx.strokeStyle = linkColor(link);
    ctx.beginPath();
    ctx.moveTo(x - ux * size - uy * wing, y - uy * size + ux * wing);
    ctx.lineTo(x, y);
    ctx.lineTo(x - ux * size + uy * wing, y - uy * size - ux * wing);
    ctx.stroke();
  }
  ctx.restore();
}

function redrawSelection() {
  graph.nodeCanvasObject(drawNode).linkColor(graph.linkColor()).linkWidth(graph.linkWidth());
  graph.nodePointerAreaPaint(graph.nodePointerAreaPaint())
    .linkDirectionalArrowLength(graph.linkDirectionalArrowLength());
}

// force-graph runs its simulation in two dimensions. The shared D3 extension supplies
// collision detection without bringing back Three.js, a perspective camera or WebGL.
const collision = forceCollide(node => radius(node) + 6).iterations(2);
graph.d3Force('collide', collision);
graph.d3Force('charge').strength(-90);
graph.d3Force('link').distance(65).strength(0.12);

function fit(duration = 0) {
  graph.zoomToFit(duration, Math.min(90, innerWidth / 5, innerHeight / 5));
}

/** The component applies graphData asynchronously and may auto-zoom on that update.
 * Restore the preserved viewport before painting, including zero-tick Reduce Motion.
 */
function applyPendingView() {
  const action = pendingView;
  pendingView = null;
  action?.();
}

/** Keep the same camera across graphData. The library can otherwise auto-zoom
 * whenever scale returns to exactly 1, even after the initial view was set.
 */
function preserveView() {
  const { x, y } = graph.centerAt(), zoom = graph.zoom();
  return () => {
    // Most batches do not move the camera. Avoid generating redundant zoom-end
    // messages and native observation updates on every reveal frame.
    if (graph.zoom() !== zoom) graph.zoom(zoom, 0);
    const center = graph.centerAt();
    if (center.x !== x || center.y !== y) graph.centerAt(x, y, 0);
  };
}

function syncAnimation() {
  const running = active && !document.hidden;
  // Tags and stars start only after the shared canvas has painted its center.
  const canReveal = kind === 'follow' || presented;
  const now = performance.now();
  reveal.setRunning(running && canReveal, now);
  starHistory?.setRunning(running && canReveal, now);
  if (starRipple && (!running || reduceMotion || now - starRipple.startedAt >= starRippleDuration)) {
    starRipple = null;
    drawFlowOverlay();
  }
  if (!running || reduceMotion) {
    const needsRedraw = starHoverTransitions.size > 0 || (!running && hoveredStarID !== null);
    starHoverTransitions.clear();
    if (!running) hoveredStarID = null;
    if (needsRedraw) graph.nodeCanvasObject(drawNode);
  }
  if (!running) starDrag = null;
  if (running) graph.resumeAnimation();
  else graph.pauseAnimation();
  for (const resource of avatarFades) {
    if (reduceMotion || performance.now() - resource.loadedAt >= 280) {
      avatarFades.delete(resource);
      releasePlaceholder(resource);
    }
  }
  for (const resource of avatarPulses) {
    if (reduceMotion || performance.now() - resource.pulseAt >= 240) avatarPulses.delete(resource);
  }
  if (destroyed || !running || reduceMotion ||
      (selectedPath.length < 2 && !(outgoingPath.length > 1 && performance.now() - pathChangedAt < 180) &&
        !(canReveal && (reveal.animating || starHistory?.playing)) && !starRipple &&
        !avatarFades.size && !avatarPulses.size && !starHoverTransitions.size && !starDrag)) {
    if (animationFrame !== null) cancelAnimationFrame(animationFrame);
    animationFrame = null;
  } else if (animationFrame === null) animationFrame = requestAnimationFrame(animate);
}

/** Invalidate at most 30 frames/sec; no extra pump survives deselection, backgrounding or teardown. */
function animate() {
  animationFrame = null;
  const now = performance.now();
  if (now - lastAnimationDraw >= 32) {
    lastAnimationDraw = now;
    const needsBaseFrame = reveal.animating || avatarFades.size > 0 || avatarPulses.size > 0 ||
      starHoverTransitions.size > 0;
    for (const [id, transition] of starHoverTransitions) {
      if (now - transition.startedAt >= starHoverDuration) starHoverTransitions.delete(id);
    }
    if (starHistory) {
      if (starDrag) {
        const moved = starHistory.pushNeighbors(starDrag.node, nodes.get(root));
        if (moved) graph.nodeCanvasObject(drawNode);
        if (!moved || --starDrag.frames === 0) starDrag = null;
      }
      reveal.prune(now);
      const previousCount = starHistory.count;
      if (starHistory.advance(now)) {
        if (starHistory.count !== previousCount) showStarHistory(previousCount, now);
        reportStarHistory();
      }
      if (needsBaseFrame) graph.nodeCanvasObject(drawNode);
    } else if (reveal.advance(now)) applyVisibleGraph();
    else if (needsBaseFrame) graph.nodeCanvasObject(drawNode);
    drawFlowOverlay();
  }
  syncAnimation();
}

/** Only revealed objects enter the graph. New nodes start near their revealed parent. */
function applyVisibleGraph() {
  // Decode a bounded lookahead before these nodes pop in. Do not allocate avatar
  // canvases for the entire graph (10,000 nodes would cost hundreds of MB).
  if (nodes.has(reveal.root)) avatar(nodes.get(reveal.root));
  for (const id of reveal.pending.slice(0, 16)) {
    const node = nodes.get(id);
    if (node) avatar(node);
  }
  const added = reveal.takeAdded();
  for (const id of added) {
    if (placed.has(id)) continue;
    const node = nodes.get(id), parent = nodes.get(reveal.parents.get(id));
    if (!node) continue;
    if (parent && !reduceMotion) {
      const angle = placed.size * 2.39996323, distance = radius(parent) + 24;
      node.x = parent.x + Math.cos(angle) * distance;
      node.y = parent.y + Math.sin(angle) * distance;
    }
    placed.add(id);
  }
  if (visibleTopologyDirty) {
    // Reconcile deletions/changed edges once per actual topology revision.
    visibleNodes = [...nodes.values()].filter(node => reveal.visible.has(node.id));
    visibleLinks = [];
    visibleNodeIDs.clear();
    visibleEdgeKeys.clear();
    renderedRelations.clear();
    for (const node of visibleNodes) visibleNodeIDs.add(node.id);
    for (const link of links.values()) admitVisibleLink(link);
    visibleTopologyDirty = false;
  } else {
    for (const id of added) {
      if (!visibleNodeIDs.has(id) && nodes.has(id)) {
        visibleNodes.push(nodes.get(id));
        visibleNodeIDs.add(id);
      }
    }
    // Both endpoints are now registered. A cross-edge or self-loop is counted
    // once, regardless of which endpoint appeared first or exploration direction.
    for (const id of added) {
      for (const link of incidentLinks.get(id) || []) admitVisibleLink(link);
    }
  }
  visibleLinkCount = visibleLinks.length;
  // Retain an already queued explicit focus/restore command over this neutral preservation.
  if (!pendingView) pendingView = preserveView();
  graph.graphData({
    nodes: [...visibleNodes], links: [...visibleLinks]
  });
  reportProgress();
}

function admitVisibleLink(link) {
  const source = endpoint(link.source), target = endpoint(link.target), key = edgeKey(source, target);
  if (visibleEdgeKeys.has(key) || !visibleNodeIDs.has(source) || !visibleNodeIDs.has(target)) return;
  visibleEdgeKeys.add(key);
  visibleLinks.push(link);
  // The synthetic app-to-tag edge does not count as a repository on the tag card.
  if (isTagGraph() && nodes.get(source)?.kind !== 'tag') return;
  const owner = relation === 'followers' ? target : source;
  renderedRelations.set(owner, (renderedRelations.get(owner) || 0) + 1);
}

/** Bridge only real reveal changes (at most 30/sec) and selection acknowledgements.
 * The native selection version rejects delayed counts even after A -> B -> A.
 */
function reportProgress() {
  const selectedCount = renderedRelations.get(selected) || 0;
  const identity = `${graphRevision}:${reveal.visible.size}:${visibleLinkCount}:${selected}:${selectionRevision}:${selectedCount}`;
  if (lastProgress !== identity) {
    lastProgress = identity;
    post('progress', { revision: graphRevision, nodes: reveal.visible.size, edges: visibleLinkCount,
      selected, selectionRevision, selectedCount });
  }
}

/** 星标位置只装载一次。播放改变可见前缀，复用画布的命中、头像缓存和入场曲线。 */
function updateStarHistory(payload) {
  if (payload.nodes) {
    const anchor = payload.nodes.find(node => node.id === root);
    if (!anchor) return;
    locatedStarID = null;
    starDrag = null;
    Object.assign(anchor, { x: 0, y: 0, fx: 0, fy: 0, radius: starHistoryRootRadius });
    starHistory = new StarHistoryPlayback(payload.nodes.filter(node => node.id !== root));
    for (const node of payload.nodes) nodes.set(node.id, node);
    reveal.root = root;
    reveal.visible.add(root);
    avatar(anchor);
    // 少量起始连线让早期入场围绕中心，后续由头像密度表达积累。
    const spokes = starHistory.entries.slice(0, 24).map(node => ({ source: root, target: node.id }));
    // 引擎保持静止，只有拖拽手势触发局部碰撞。
    graph.cooldownTicks(0).enableNodeDrag(true)
      .nodeVisibility(starNodeVisible)
      .linkVisibility(link => reveal.visible.has(endpoint(link.target)))
      .linkColor(() => dark ? '#ffffff12' : '#00000012')
      .zoom(0.9, 0).centerAt(0, 0, 0)
      .graphData({ nodes: payload.nodes, links: spokes });
  }
  if (!starHistory) return;
  // 画布点击即时反馈，原生面板关闭也能通过同一个选中状态收回描边。
  if ('selected' in payload && selectedStarID !== payload.selected) {
    selectedStarID = payload.selected;
    graph.nodeCanvasObject(drawNode);
  }
  const seek = payload.starSeek;
  if (seek) {
    selectedStarID = null;
    hoveredStarID = null;
    canvasHoveredStarID = null;
    starHoverTransitions.clear();
    starRipple = null;
    starDrag = null;
    drawFlowOverlay();
    starHistory.seek(seek.fraction, seek.revision);
    showStarHistory(null, performance.now());
    reportStarHistory();
  } else if (reduceMotion && starHistory.playing) {
    starHistory.seek(1);
    showStarHistory(null, performance.now());
    reportStarHistory();
  } else if (payload.nodes) {
    fitStarHistory(0);
    reportStarHistory();
  }
  if ('starListHover' in payload) listHoveredStarID = payload.starListHover;
  if (seek || 'starListHover' in payload) updateStarHover();
  if ('focus' in payload) focusStarHistory(payload.focus);
  if ('reduceMotion' in payload && reduceMotion && starDrag) pushStarNeighbors(starDrag.node);
  if ('reduceMotion' in payload && hoveredStarID !== null) graph.nodeCanvasObject(drawNode);
  syncAnimation();
}

const starNodeVisible = node => reveal.visible.has(node.id);

/** 手势每次移动先推动邻居，短暂续算让松手后仍贴住的节点自然分开。 */
function pushStarNeighbors(node) {
  if (!starHistory || !reveal.visible.has(node.id)) return;
  const moved = starHistory.pushNeighbors(node, nodes.get(root), reduceMotion ? starDragSettleFrames : 1);
  starDrag = moved && !reduceMotion ? { node, frames: starDragSettleFrames } : null;
  graph.nodeCanvasObject(drawNode);
  syncAnimation();
}

/** 精确跳转重建可见集合，顺播只追加本批并沿用现有的 ease-out-back 入场。 */
function showStarHistory(previousCount, now) {
  const { count, entries } = starHistory;
  if (previousCount === null) {
    reveal.visible = new Set([root, ...entries.slice(0, count).map(node => node.id)]);
    if (!reveal.visible.has(locatedStarID)) locatedStarID = null;
    reveal.births.clear();
  } else {
    reveal.show(entries.slice(previousCount, count).map(node => node.id), now);
    reveal.takeAdded();
    for (const node of entries.slice(count, count + 12)) avatar(node);
    // 从上次起波时间判断间隔，光带消退后仍留出一段静止时间。
    if (!reduceMotion && now - lastStarRippleAt >= starRippleInterval) {
      lastStarRippleAt = now;
      starRipple = { startedAt: now, extent: starHistory.extent };
    }
  }
  graph.nodeVisibility(starNodeVisible).nodeCanvasObject(drawNode);
  fitStarHistory(previousCount === null ? 0 : 220);
}

function fitStarHistory(duration) {
  if (!starHistory || !automaticStarCamera) return;
  const zoom = starHistory.zoom(innerWidth, innerHeight);
  if (duration && Math.abs(zoom - starCameraZoom) < starCameraZoom * 0.05) return;
  starCameraZoom = zoom;
  graph.zoom(zoom, duration);
}

/** 列表定位只解释已入场仓库。屏幕直径至少 32pt，但用户已放大得更近时不拉远。 */
function focusStarHistory(id) {
  if (!id || id === root) return;
  const node = nodes.get(id);
  if (!node || !reveal.visible.has(id)) return;
  locatedStarID = id;
  automaticStarCamera = false;
  pendingView = null;
  const duration = reduceMotion ? 0 : 300;
  graph.centerAt(node.x, node.y, duration)
    .zoom(Math.max(16 / radius(node), graph.zoom()), duration)
    .nodeCanvasObject(drawNode);
}

function reportStarHistory() {
  const { fraction, count, seekRevision } = starHistory;
  post('starHistory', { fraction, count, seekRevision });
}

/** Apply ordered native batches and retain node identities across expansion and metadata changes. */
function update(payload) {
  if (destroyed || payload.sequence <= lastSequence) return;
  const previousRoot = root, previousRelation = relation, previousVisibleCount = reveal.visible.size;
  let topologyChanged = false, graphApplied = false;
  lastSequence = payload.sequence;
  session = payload.session;
  root = payload.root;
  kind = payload.kind ?? kind;
  if ('relation' in payload) relation = payload.relation;
  if ('dark' in payload) {
    hasAppearance = true;
    dark = payload.dark;
    graph.backgroundColor(dark ? '#1c1c1e' : '#f5f5f7');
    for (const [id, resource] of resources) {
      paint(resource, nodes.get(id));
      paint(resource, nodes.get(id), true);
    }
  }
  if ('reduceMotion' in payload) {
    reduceMotion = payload.reduceMotion;
    graph.cooldownTicks(reduceMotion || isStarHistory() ? 0 : 120);
    if (reduceMotion) reveal.finish();
  }
  if (isStarHistory()) {
    if ('active' in payload) active = payload.active;
    updateStarHistory(payload);
    return;
  }
  const oldSelection = selected;
  if ('selectionRevision' in payload) selectionRevision = payload.selectionRevision;
  if ('selected' in payload) selected = payload.selected;
  if (payload.path) setPath(payload.path);
  if (payload.nodes) {
    const incoming = new Set(payload.nodes.map(node => node.id));
    // A new bridge revision can contain only profile changes. graphData() reheats
    // D3 even with identical objects; compare identity sets, independent of order.
    topologyChanged = previousRoot !== root || previousRelation !== relation ||
      incoming.size !== nodes.size || [...incoming].some(id => !nodes.has(id)) ||
      payload.links.length !== links.size ||
      payload.links.some(link => !links.has(edgeKey(link.source, link.target)));
    for (const id of nodes.keys()) {
      if (!incoming.has(id)) {
        nodes.delete(id);
        avatarOverrides.delete(id);
        placed.delete(id);
        discardAvatar(id);
      }
    }
    // Sorted phyllotaxis is deterministic on reopen and valid even with Reduce Motion.
    const sorted = [...payload.nodes].sort((a, b) =>
      a.id === b.id ? 0 : a.id === root ? -1 : b.id === root ? 1 : compareIDs(a.id, b.id));
    sorted.forEach((value, index) => {
      // A later relationship batch may still carry the older snapshot avatar URL.
      // Keep the selected card's newer profile source for this Canvas session.
      if (avatarOverrides.has(value.id)) value = { ...value, avatar: avatarOverrides.get(value.id) };
      if (nodes.has(value.id)) {
        const node = nodes.get(value.id);
        if (node.avatar !== value.avatar || node.login !== value.login ||
            node.glyph !== value.glyph || node.color !== value.color) {
          discardAvatar(value.id);
        }
        Object.assign(node, value);
      } else {
        const theta = index * 2.39996323, distance = 34 * Math.sqrt(index);
        nodes.set(value.id, { ...value, x: distance * Math.cos(theta), y: distance * Math.sin(theta) });
      }
      if (value.id === root) Object.assign(nodes.get(value.id), { x: 0, y: 0, fx: 0, fy: 0 });
    });
    const newLinks = new Map();
    payload.links.forEach(value => {
      const key = edgeKey(value.source, value.target);
      newLinks.set(key, links.get(key) || value);
    });
    links.clear(); for (const [key, link] of newLinks) links.set(key, link);
    if (topologyChanged) {
      const degrees = new Map();
      incidentLinks.clear();
      for (const link of links.values()) {
        for (const id of new Set([endpoint(link.source), endpoint(link.target)])) {
          degrees.set(id, (degrees.get(id) || 0) + 1);
          if (!incidentLinks.has(id)) incidentLinks.set(id, []);
          incidentLinks.get(id).push(link);
        }
      }
      reveal.sync(nodes, links, root, performance.now(), reduceMotion, relation);
      for (const node of nodes.values()) {
        // Keep the logo and tags legible without making a tag grow when a page arrives.
        node.radius = node.kind === 'app' ? 26 : node.kind === 'tag' ? 17 :
          Math.min(26, 10 + 2 * Math.log2(1 + (degrees.get(node.id) || 0)));
      }
      collision.radius(node => radius(node) + 6);
      visibleTopologyDirty = true;
    }
    graphRevision = payload.revision;
    if (!overviewStarted) {
      overviewStarted = true;
      // Fix the camera once before the first root frame, independent of arrival count
      // or Reduce Motion. New nodes animate into this view; completion never fits it.
      graph.zoom(0.8, 0).centerAt(0, 0, 0);
    }
    if (topologyChanged) { applyVisibleGraph(); graphApplied = true; }
    if (isTagGraph() && !nodes.has(selected)) selected = null;
    setPath(isTagGraph() ? [] : pathFromRoot(selected));
  }
  if (selected && (!isTagGraph() || !reveal.visible.has(selected))) {
    const oldCount = reveal.visible.size;
    reveal.show(isTagGraph() ? pathFromRoot(selected) : selectedPath, performance.now());
    if (reduceMotion) reveal.finish();
    if (oldCount !== reveal.visible.size) { applyVisibleGraph(); graphApplied = true; }
  }
  // Reducing motion can admit the rest of a pending queue even without new topology.
  if (!graphApplied && reveal.visible.size !== previousVisibleCount) applyVisibleGraph();
  if ('selected' in payload || payload.nodes) {
    updateAdjacency();
  }
  if (selected !== oldSelection) prioritizeAvatar(selected);
  if (payload.avatarReady) refreshCardAvatar(payload.avatarReady);
  // Request redraws for selection/avatars without keeping a settled canvas rendering forever.
  redrawSelection();
  const applyView = () => {
    if (payload.viewport) {
      const [x, y, zoom] = payload.viewport;
      graph.zoom(zoom, 0).centerAt(x, y, 0);
    } else if ('focus' in payload) {
      const node = nodes.get(payload.focus);
      // While nodes are still arriving the next batch preserves the camera.
      // Finish a search jump immediately in that case so it cannot be interrupted.
      const duration = reduceMotion || (isTagGraph() && reveal.animating) ? 0 : 300;
      if (node) graph.centerAt(node.x, node.y, duration).zoom(Math.max(1, graph.zoom()), duration);
      else fit(duration);
    }
  };
  if (payload.viewport || 'focus' in payload) {
    if (pendingView) pendingView = applyView;
    else applyView();
  }
  if ('active' in payload) active = payload.active;
  reportProgress();
  syncAnimation();
}

// A real gesture takes precedence over a viewport captured before that gesture.
// Library zoom callbacks also fire for automatic transforms, so use DOM input here.
const touchViewport = () => {
  pendingView = null;
  if (isStarHistory()) automaticStarCamera = false;
  // 用零时长变换中断仍在进行的列表定位镜头，让滚轮和拖动画布立刻接管。
  if (isStarHistory()) graph.zoom(graph.zoom(), 0);
};
container.addEventListener('pointerdown', touchViewport);
container.addEventListener('wheel', touchViewport, { passive: true });
/** ForceGraph 在拖动阈值内仍会改写中心节点的 fx/fy。捕获阶段直接排除中心，
 * 因此中心头像从手势开始就固定，也不会触发“点空白取消详情”。 */
const excludeStarRootDrag = event => {
  if (!isStarHistory() || destroyed || event.button !== 0) return;
  const canvas = container.querySelector('canvas');
  const rootNode = nodes.get(root);
  if (!canvas || !rootNode || !reveal.visible.has(root)) return;
  const bounds = canvas.getBoundingClientRect();
  const point = graph.screen2GraphCoords(
    event.clientX - bounds.left, event.clientY - bounds.top
  );
  if (Math.hypot(point.x - rootNode.x, point.y - rootNode.y) <= radius(rootNode)) {
    event.preventDefault();
    event.stopPropagation();
  }
};
container.addEventListener('pointerdown', excludeStarRootDrag, true);
const resize = new ResizeObserver(() => {
  graph.width(innerWidth).height(innerHeight);
  fitStarHistory(0);
});
resize.observe(container);
document.addEventListener('visibilitychange', syncAnimation);
const onError = () => post('error');
window.addEventListener('error', onError);
window.followGraph = {
  update,
  // 全窗覆盖层由原生跟踪移动，再沿用 ForceGraph 的拾取与悬停过渡。
  movePointer(location) {
    if (destroyed || !isStarHistory()) return;
    const canvas = container.querySelector('canvas');
    if (!canvas) return;
    const { left, top } = canvas.getBoundingClientRect();
    canvas.dispatchEvent(new PointerEvent('pointermove', {
      bubbles: true, pointerType: 'mouse', isPrimary: true,
      clientX: left + (location?.[0] ?? -1), clientY: top + (location?.[1] ?? -1)
    }));
  },
  destroy() {
    destroyed = true;
    starHistory = null;
    starDrag = null;
    starRipple = null;
    starHoverTransitions.clear();
    reveal.clear();
    placed.clear();
    tagCaptions.length = 0;
    incidentLinks.clear();
    visibleNodeIDs.clear();
    visibleEdgeKeys.clear();
    renderedRelations.clear();
    visibleNodes = [];
    visibleLinks = [];
    if (animationFrame !== null) cancelAnimationFrame(animationFrame);
    animationFrame = null;
    pendingView = null;
    resize.disconnect();
    container.removeEventListener('pointerdown', touchViewport);
    container.removeEventListener('wheel', touchViewport);
    container.removeEventListener('pointerdown', excludeStarRootDrag, true);
    document.removeEventListener('visibilitychange', syncAnimation);
    window.removeEventListener('error', onError);
    for (const id of resources.keys()) discardAvatar(id);
    avatarOverrides.clear();
    cacheQueue.pending.length = downloadQueue.pending.length = 0;
    avatarFades.clear();
    avatarPulses.clear();
    pulsedAvatars.clear();
    flowCanvas.width = flowCanvas.height = 0;
    flowCanvas.remove();
    graph._destructor();
  }
};
post('ready');
