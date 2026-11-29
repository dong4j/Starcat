// Bridge regression tests run without a browser, credentials or GUI automation.
// Only the Canvas component is substituted; the renderer and D3 forces are real.
import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { buildSync } from 'esbuild';
import { fileURLToPath } from 'node:url';
import { ProgressiveReveal } from './progressive-reveal.mjs';
import { StarHistoryPlayback, starHistoryAspect, starHistoryRootRadius } from './star-history.mjs';
import * as forces from 'd3-force-3d';

const bundle = entry => buildSync({
  entryPoints: [fileURLToPath(new URL(entry, import.meta.url))],
  bundle: true, write: false, format: 'cjs', external: ['force-graph', 'd3-force-3d']
}).outputFiles[0].text;

const source = bundle('entry.js');

const starData = () => ({
  kind: 'stars', dark: true,
  nodes: [
    { id: '1', login: 'octocat', name: 'Octocat',
      avatar: 'starcat-follow-avatar://cache/image?url=https%3A%2F%2Favatars.githubusercontent.com%2Fu%2F1%3Fs%3D64' },
    { id: '40', name: 'owner/early', position: 0 },
    { id: '10', name: 'owner/middle', position: 0.75 },
    { id: '11', name: 'owner/late', position: 1 }
  ],
  links: []
});

function starDataWithCount(count) {
  const data = starData();
  data.nodes = [data.nodes[0], ...Array.from({ length: count }, (_, index) => ({
    id: String(index + 100), name: `owner/repo-${index}`, position: index / (count - 1)
  }))];
  return data;
}

function paintStarRoot(renderer) {
  const root = renderer.props.get('graphData').nodes[0];
  renderer.props.get('nodeCanvasObject')(root, renderer.canvasContext, 1);
  renderer.props.get('onRenderFramePost')(renderer.canvasContext, 1);
}

function visibleStarIDs(renderer) {
  return Array.from(renderer.props.get('graphData').nodes
    .filter(renderer.props.get('nodeVisibility')), node => node.id);
}

test('star replay presents the account initial while its avatar is still loading', () => {
  const replay = renderer({ reduced: false });
  replay.update(1, starData());
  assert.equal(replay.images.length, 1);
  assert.ok(replay.calls.some(([name, text]) => name === 'fillText' && text === 'O'));
  paintStarRoot(replay);
  assert.equal(replay.messages.at(-1).type, 'presented');
  replay.frame();
  assert.deepEqual(visibleStarIDs(replay), ['1', '40']);
  replay.images[0].onload();
  assert.ok(replay.calls.some(([name, image]) => name === 'drawImage' && image === replay.images[0]));
  assert.equal(replay.messages.filter(message => message.type === 'presented').length, 1);
  replay.window.followGraph.destroy();
});

test('the star account avatar follows canvas zoom and keeps its picking circle aligned', () => {
  const replay = renderer({ reduced: true });
  replay.update(1, starData());
  const [account, repo] = replay.props.get('graphData').nodes;
  const paint = replay.props.get('nodeCanvasObject');
  const paintHitArea = replay.props.get('nodePointerAreaPaint');
  const lastRadius = () => replay.calls.findLast(([name]) => name === 'arc')[3];

  for (const scale of [0.05, 1, 4, 8]) {
    paint(account, replay.canvasContext, scale);
    const avatarWidth = replay.calls.findLast(([name]) => name === 'drawImage')[4];
    assert.equal(avatarWidth * scale, 2 * starHistoryRootRadius * scale);
    assert.equal(lastRadius(), avatarWidth / 2);
    paintHitArea(account, '#123456', replay.canvasContext, scale);
    assert.equal(lastRadius(), avatarWidth / 2);

    paint(repo, replay.canvasContext, scale);
    assert.equal(lastRadius(), repo.radius);
  }
  replay.window.followGraph.destroy();
});

test('star replay starts at the logo, grows avatars with the shared pop and preserves positions on seek', () => {
  const replay = renderer({ reduced: false });
  replay.update(1, starData());
  replay.frame(500);
  assert.deepEqual(visibleStarIDs(replay), ['1']);
  paintStarRoot(replay);
  replay.frame(34);
  assert.deepEqual(visibleStarIDs(replay), ['1', '40']);

  const first = replay.props.get('graphData').nodes[1];
  const paintWidth = () => {
    replay.props.get('nodeCanvasObject')(first, replay.canvasContext, 1);
    return replay.calls.findLast(([name]) => name === 'drawImage')[4];
  };
  replay.frame(220);
  const overshoot = paintWidth();
  replay.frame(150);
  assert.ok(overshoot > paintWidth(), 'avatar settles after the entrance overshoot');
  replay.update(2, { starSeek: { fraction: 1, revision: 1 } });
  assert.deepEqual(visibleStarIDs(replay), ['1', '40', '10', '11']);
  replay.update(3, { starSeek: { fraction: 0.5, revision: 2 } });
  assert.deepEqual(visibleStarIDs(replay), ['1', '40']);
  replay.frame(3_000);
  const progress = replay.messages.findLast(message => message.type === 'starHistory');
  assert.equal(progress.fraction, 0.5);
  assert.equal(progress.count, 1);
  assert.equal(progress.seekRevision, 2);
  assert.equal(replay.props.get('graphData').nodes[1], first);
  assert.equal(replay.calls.filter(([name]) => name === 'graphData').length, 1);
  replay.props.get('onNodeClick')(replay.props.get('graphData').nodes.at(-1));
  assert.equal(replay.messages.some(message => message.type === 'select'), false);
  replay.props.get('onNodeClick')(first);
  assert.equal(replay.messages.at(-1).id, '40');
  replay.window.followGraph.destroy();
  assert.equal(replay.frames.size, 0);
});

test('star replay reports a blank click to dismiss detail and ignores the account node', () => {
  const replay = renderer({ reduced: true });
  replay.update(1, starData());
  paintStarRoot(replay);
  replay.update(2, { starSeek: { fraction: 1, revision: 1 } });
  const [account, first, second] = replay.props.get('graphData').nodes;
  const clickNode = replay.props.get('onNodeClick');

  clickNode(first);
  clickNode(account);
  clickNode(second);
  replay.props.get('onBackgroundClick')();

  assert.deepEqual(
    replay.messages.filter(message => message.type === 'select').map(message => message.id),
    [first.id, second.id, null]
  );
  replay.window.followGraph.destroy();
});

test('closing the native star detail clears the canvas selection and allows the same node to reopen', () => {
  const replay = renderer({ reduced: true });
  replay.update(1, starData());
  const [, repo] = replay.props.get('graphData').nodes;
  const click = replay.props.get('onNodeClick');
  const showsAvatarWhenZoomedOut = () => {
    const start = replay.calls.length;
    replay.props.get('nodeCanvasObject')(repo, replay.canvasContext, 0.1);
    return replay.calls.slice(start).some(([name]) => name === 'drawImage');
  };

  click(repo);
  replay.update(2, { selected: repo.id, selectionRevision: 1 });
  assert.ok(showsAvatarWhenZoomedOut(), 'the selected repository draws its avatar instead of a dot');
  replay.update(3, { selected: null, selectionRevision: 2 });
  assert.equal(showsAvatarWhenZoomedOut(), false);
  click(repo);
  assert.ok(showsAvatarWhenZoomedOut());
  assert.deepEqual(replay.messages.filter(message => message.type === 'select').map(message => message.id),
    [repo.id, repo.id]);
  replay.window.followGraph.destroy();
});

test('star arrivals start ripples three seconds apart without a cap per replay', () => {
  const replay = renderer({ reduced: false });
  replay.update(1, starDataWithCount(360));
  paintStarRoot(replay);
  const overlay = replay.canvases[0];
  assert.equal(overlay.width, 0);

  replay.frame(34);
  replay.frame(100);
  const outerRadius = () => replay.calls.findLast(([name]) => name === 'createRadialGradient').at(-1);
  const firstRadius = outerRadius();
  assert.equal(overlay.width, 1200);
  const firstCount = visibleStarIDs(replay).length;
  assert.ok(replay.calls.some(([name, offset]) => name === 'addColorStop' && offset > 0 && offset < 1));

  replay.frame(170);
  assert.ok(visibleStarIDs(replay).length > firstCount);
  assert.ok(outerRadius() > firstRadius, 'the next arrival does not restart the expanding ripple');
  replay.frame(500);
  assert.equal(overlay.width, 0, 'a completed ripple releases its backing canvas');

  replay.frame(2_200);
  assert.equal(overlay.width, 0, 'arrivals before the minimum interval do not restart the wave');
  replay.frame(34);
  assert.equal(overlay.width, 1200);
  for (let wave = 3; wave <= 4; wave++) {
    replay.frame(800);
    assert.equal(overlay.width, 0);
    replay.frame(2_200);
    assert.equal(overlay.width, 1200, `wave ${wave} starts on a new arrival`);
  }
  replay.update(2, { starSeek: { fraction: 0.5, revision: 1 } });
  assert.equal(overlay.width, 0);
  replay.frame(1_000);
  assert.equal(overlay.width, 0);
  replay.window.followGraph.destroy();
});

test('star hover eases in and out, reverses from the current size and leaves picking stable', () => {
  const replay = renderer({ reduced: false });
  replay.update(1, starData());
  paintStarRoot(replay);
  replay.update(2, { starSeek: { fraction: 1, revision: 1 } });
  const [, first, second] = replay.props.get('graphData').nodes;
  const hover = replay.props.get('onNodeHover');
  const width = node => {
    replay.props.get('nodeCanvasObject')(node, replay.canvasContext, 1);
    return replay.calls.findLast(([name]) => name === 'drawImage')[4];
  };
  const firstWidth = width(first), secondWidth = width(second);
  hover(first);
  assert.equal(width(first), firstWidth);
  replay.frame(60);
  const growing = width(first);
  assert.ok(growing > firstWidth && growing < firstWidth * 1.15);

  hover(second);
  assert.equal(width(first), growing, 'moving directly between nodes does not snap the old size');
  replay.frame(75);
  assert.ok(width(first) > firstWidth && width(first) < growing);
  assert.ok(width(second) > secondWidth && width(second) < secondWidth * 1.15);
  hover(first);
  replay.frame(150);
  assert.equal(width(first), firstWidth * 1.15);
  assert.equal(width(second), secondWidth);
  replay.props.get('nodePointerAreaPaint')(first, '#123456', replay.canvasContext, 1);
  assert.equal(replay.calls.findLast(([name]) => name === 'arc')[3], first.radius);

  hover(null);
  replay.frame(75);
  assert.ok(width(first) > firstWidth && width(first) < firstWidth * 1.15);
  replay.frame(75);
  assert.equal(width(first), firstWidth);
  assert.equal(replay.frames.size, 0);

  hover(first);
  replay.frame(75);
  replay.update(3, { reduceMotion: true });
  assert.equal(width(first), firstWidth);
  assert.equal(replay.frames.size, 0);
  assert.ok(!replay.messages.some(message => message.type === 'select'));
  replay.window.followGraph.destroy();
});

test('star list hover switches and clears the node without selecting it or moving the camera', () => {
  for (const reduced of [false, true]) {
    const replay = renderer({ reduced });
    replay.update(1, starData());
    paintStarRoot(replay);
    replay.update(2, { starSeek: { fraction: 1, revision: 1 } });
    const [, first, second, third] = replay.props.get('graphData').nodes;
    const hover = replay.props.get('onNodeHover');
    const paintedWidth = (node, scale = 1) => {
      const start = replay.calls.length;
      replay.props.get('nodeCanvasObject')(node, replay.canvasContext, scale);
      return replay.calls.slice(start).findLast(([name]) => name === 'drawImage')?.[4];
    };

    replay.calls.length = 0;
    replay.update(3, { starListHover: first.id });
    hover(second);
    hover(null);
    replay.frame(150);
    assert.ok(paintedWidth(first, 0.1), 'list hover draws the emphasized avatar while zoomed out');
    assert.equal(paintedWidth(first), 2 * first.radius * (reduced ? 1 : 1.15));
    assert.equal(paintedWidth(second, 0.1), undefined);

    replay.update(4, { starListHover: second.id });
    replay.frame(150);
    assert.equal(paintedWidth(first, 0.1), undefined);
    assert.ok(paintedWidth(second, 0.1));
    replay.update(5, { starListHover: null });
    replay.frame(150);
    assert.equal(paintedWidth(second, 0.1), undefined);
    assert.ok(!replay.calls.some(([name]) => ['graphData', 'zoom', 'centerAt'].includes(name)));
    assert.ok(!replay.messages.some(message => message.type === 'select'));

    replay.update(6, { starSeek: { fraction: 0.5, revision: 2 }, starListHover: third.id });
    replay.frame(150);
    assert.equal(paintedWidth(third, 0.1), undefined);
    replay.window.followGraph.destroy();
  }
});

test('star list focus centers an arrived node, keeps a closer zoom and disables auto fit', () => {
  for (const reduced of [false, true]) {
    const replay = renderer({ reduced });
    replay.update(1, starData());
    paintStarRoot(replay);
    replay.frame();
    const first = replay.props.get('graphData').nodes[1];
    const focusZoom = Math.max(16 / first.radius, replay.props.get('zoom'));

    replay.calls.length = 0;
    replay.update(2, { focus: first.id });
    assert.deepEqual(replay.calls.findLast(([name]) => name === 'centerAt'),
      ['centerAt', first.x, first.y, reduced ? 0 : 300]);
    assert.deepEqual(replay.calls.findLast(([name]) => name === 'zoom'),
      ['zoom', focusZoom, reduced ? 0 : 300]);

    replay.frame(1_000);
    assert.equal(replay.calls.findLast(([name]) => name === 'zoom')?.[1], focusZoom);

    replay.update(3, { focus: replay.props.get('graphData').nodes.at(-1).id });
    const focusedX = replay.calls.findLast(([name]) => name === 'centerAt').at(1);
    replay.update(4, { focus: 'hidden' });
    assert.equal(replay.calls.findLast(([name]) => name === 'centerAt').at(1), focusedX);
    replay.window.followGraph.destroy();
  }
});

test('a star search can seek and locate a future repository in the same update', () => {
  const replay = renderer({ reduced: false });
  replay.update(1, starData());
  paintStarRoot(replay);
  const middle = replay.props.get('graphData').nodes[2];
  assert.ok(!visibleStarIDs(replay).includes(middle.id));

  replay.update(2, { starSeek: { fraction: middle.position, revision: 1 }, focus: middle.id });
  assert.deepEqual(visibleStarIDs(replay), ['1', '40', '10']);
  assert.deepEqual(replay.calls.findLast(([name]) => name === 'centerAt'),
    ['centerAt', middle.x, middle.y, 300]);
  replay.frame(2_000);
  assert.deepEqual(visibleStarIDs(replay), ['1', '40', '10']);
  assert.ok(!replay.messages.some(message => message.type === 'select'));
  replay.window.followGraph.destroy();
});

test('the located star paints its full name and avatar above neighbors until cleared', () => {
  const replay = renderer({ reduced: true });
  replay.update(1, starData());
  const [account, first, second, third] = replay.props.get('graphData').nodes;
  const paint = () => {
    const scale = replay.graph.zoom();
    replay.calls.length = 0;
    replay.props.get('onRenderFramePre')(replay.canvasContext, scale);
    const drawNode = replay.props.get('nodeCanvasObject');
    for (const node of [account, first, second, third].filter(replay.props.get('nodeVisibility'))) {
      drawNode(node, replay.canvasContext, scale);
    }
    const overlayStart = replay.calls.length;
    replay.props.get('onRenderFramePost')(replay.canvasContext, scale);
    return replay.calls.slice(overlayStart);
  };
  const repoNames = calls => calls.filter(([call, label]) => call === 'fillText' && label.includes('/'))
    .map(([, label]) => label);

  replay.update(2, { focus: first.id, starListHover: first.id });
  replay.update(3, { starListHover: null });
  replay.props.get('onNodeHover')(second);
  const overlay = paint();
  assert.deepEqual(repoNames(overlay), [first.name]);
  assert.equal(overlay.filter(([call]) => call === 'drawImage').length, 1);
  const avatars = replay.calls.filter(([call]) => call === 'drawImage');
  assert.equal(avatars.length, 4);
  assert.deepEqual(overlay.findLast(([call]) => call === 'arc').slice(1, 3), [first.x, first.y]);
  assert.ok(!replay.messages.some(message => message.type === 'select'));

  replay.update(4, { focus: third.id });
  assert.deepEqual(repoNames(paint()), [third.name]);
  replay.props.get('onBackgroundClick')();
  assert.deepEqual(repoNames(paint()), []);
  replay.update(5, { focus: third.id });
  assert.deepEqual(repoNames(paint()), [third.name]);
  replay.update(6, { starSeek: { fraction: 0.75, revision: 1 } });
  assert.deepEqual(repoNames(paint()), []);
  replay.window.followGraph.destroy();
});

test('star nodes keep dragged positions, the center stays fixed and dragging does not select', () => {
  const replay = renderer({ reduced: true });
  replay.update(1, starData());
  paintStarRoot(replay);
  replay.update(2, { starSeek: { fraction: 1, revision: 1 } });
  const [account, first] = replay.props.get('graphData').nodes;
  const drag = replay.props.get('onNodeDrag');
  const dragEnd = replay.props.get('onNodeDragEnd');

  assert.equal(replay.props.get('enableNodeDrag'), true);
  drag(first);
  first.x += 7;
  first.y -= 4;
  dragEnd(first);
  assert.equal(first.fx, first.x);
  assert.equal(first.fy, first.y);

  drag(account);
  account.x += 3;
  account.y -= 2;
  dragEnd(account);
  assert.equal(account.fx, 0);
  assert.equal(account.fy, 0);
  assert.equal(account.x, 0);
  assert.equal(account.y, 0);

  replay.frame(60);
  replay.props.get('onNodeClick')(first);
  assert.equal(replay.messages.some(message => message.type === 'select'), false);
  replay.window.followGraph.destroy();
});

test('star dragging pushes nearby arrived nodes and leaves the account and other nodes in place', () => {
  for (const reduced of [false, true]) {
    const replay = renderer({ reduced });
    replay.update(1, starDataWithCount(5));
    paintStarRoot(replay);
    replay.update(2, { starSeek: { fraction: 0.75, revision: 1 } });
    const [account, dragged, neighbor, next, distant, hidden] = replay.props.get('graphData').nodes;
    const position = (node, x, y = 100) => Object.assign(node, { x, y, fx: x, fy: y });
    position(dragged, 150);
    position(neighbor, 200);
    position(next, neighbor.x + neighbor.radius + next.radius + 4.25);
    position(distant, 600);
    position(hidden, 199);
    const nextStart = next.x;

    position(dragged, 195);
    replay.props.get('onNodeDrag')(dragged);
    assert.ok(neighbor.x > 200, 'the closest node yields during the gesture');
    replay.props.get('onNodeDragEnd')(dragged);
    const releaseX = neighbor.x;
    for (let frame = 0; frame < 24; frame++) replay.frame();
    assert.ok(reduced || neighbor.x > releaseX, 'overlap continues settling after release');
    assert.ok(next.x > nextStart, 'a second neighbor yields in the dense cluster');
    assert.ok(Math.hypot(dragged.x - neighbor.x, dragged.y - neighbor.y) >
      dragged.radius + neighbor.radius, 'the avatars separate');
    assert.equal(neighbor.fx, neighbor.x);
    assert.equal(next.fx, next.x);
    assert.equal(dragged.x, 195);
    assert.equal(dragged.fx, 195);
    assert.equal(distant.x, 600);
    assert.equal(hidden.x, 199);
    assert.equal(account.x, 0);
    assert.equal(account.y, 0);
    assert.equal(replay.frames.size, 0);
    replay.window.followGraph.destroy();
  }
});

test('star ripples clear when the window deactivates or Reduce Motion is enabled', () => {
  for (const change of [{ active: false }, { reduceMotion: true }]) {
    const replay = renderer({ reduced: false });
    replay.update(1, starData());
    paintStarRoot(replay);
    replay.frame();
    replay.frame();
    const overlay = replay.canvases[0];
    assert.equal(overlay.width, 1200);
    replay.update(2, change);
    assert.equal(overlay.width, 0);
    assert.equal(replay.frames.size, 0);
    replay.window.followGraph.destroy();
  }
});

test('star replay excludes inactive time and Reduce Motion shows the same complete set', () => {
  const replay = renderer({ reduced: false });
  replay.update(1, starData());
  paintStarRoot(replay);
  replay.frame(150);
  const before = replay.messages.at(-1);
  replay.update(2, { active: false });
  replay.frame(10_000);
  assert.equal(replay.messages.at(-1), before);
  replay.update(3, { active: true });
  replay.frame(34);
  assert.deepEqual(visibleStarIDs(replay), ['1', '40']);
  replay.update(4, { reduceMotion: true });
  assert.deepEqual(visibleStarIDs(replay), ['1', '40', '10', '11']);
  assert.equal(replay.messages.at(-1).fraction, 1);
  assert.equal(replay.frames.size, 0);
  replay.window.followGraph.destroy();
});

test('a large star snapshot fits as it grows and reaches the final count without reloading the graph', () => {
  const total = 2_109;
  const replay = renderer({ reduced: false });
  replay.update(1, starDataWithCount(total));
  paintStarRoot(replay);
  const initialZoom = replay.props.get('zoom');
  replay.frame(16_000);
  assert.ok(replay.props.get('zoom') < initialZoom);
  assert.equal(visibleStarIDs(replay).length, Math.floor((total - 1) / 2) + 2);
  replay.frame(16_000);
  assert.equal(visibleStarIDs(replay).length, total + 1);
  assert.equal(replay.messages.findLast(message => message.type === 'starHistory').count, total);
  assert.equal(replay.calls.filter(([name]) => name === 'graphData').length, 1);
  replay.window.followGraph.destroy();
});

test('star positions are repeatable, irregular and spaced around the account', () => {
  const entries = starDataWithCount(700).nodes.slice(1);
  const playback = new StarHistoryPlayback(entries);
  const opening = starDataWithCount(30).nodes.slice(1);
  new StarHistoryPlayback(opening);
  const positions = nodes => nodes.map(node => [node.x, node.y, node.radius]);
  assert.deepEqual(positions(entries.slice(0, opening.length)), positions(opening));
  const angles = opening.map(node => Math.atan2(node.y, node.x / starHistoryAspect));
  const angularSteps = angles.slice(1).map((angle, index) =>
    ((angle - angles[index] + 2 * Math.PI) % (2 * Math.PI)).toFixed(2));
  assert.ok(new Set(angularSteps).size > 15);
  assert.ok(Math.min(...opening.map(node => Math.hypot(node.x, node.y))) < 60);

  playback.seek(1);
  let smallestGap = Infinity;
  for (const [index, node] of entries.entries()) {
    assert.ok(Math.hypot(node.x / starHistoryAspect, node.y) + node.radius <= playback.extent);
    assert.ok(Math.hypot(node.x, node.y) >= starHistoryRootRadius + node.radius);
    for (let otherIndex = 0; otherIndex < index; otherIndex++) {
      const other = entries[otherIndex];
      const distance = Math.hypot(node.x - other.x, node.y - other.y);
      smallestGap = Math.min(smallestGap, distance - node.radius - other.radius);
    }
  }
  assert.ok(smallestGap >= 4 - 1e-9);
  const halfWidth = Math.max(...entries.map(node => Math.abs(node.x) + node.radius));
  const halfHeight = Math.max(...entries.map(node => Math.abs(node.y) + node.radius));
  assert.ok(halfWidth / halfHeight > 1.5 && halfWidth / halfHeight < 1.9);
});

/** Record the public component API so tests can drive the same callbacks as WebKit. */
function renderer({ reduced = true, width = 1200, height = 800 } = {}) {
  const props = new Map(), calls = [], messages = [], images = [], canvases = [], timers = new Map(), frames = new Map();
  let nextTimer = 0;
  let clock = 1000;
  let onResize;
  const target = () => ({
    listeners: new Map(),
    style: {}, children: [],
    appendChild(child) { this.children.push(child); },
    addEventListener(name, fn) { this.listeners.set(name, fn); },
    removeEventListener(name) { this.listeners.delete(name); }
  });
  const canvasContext = new Proxy({}, { get: (_, key) => (...args) => {
    calls.push([key, ...args]);
    if (key === 'measureText') return { width: args[0].length * 8 };
    if (key === 'createRadialGradient') {
      return { addColorStop: (...stops) => calls.push(['addColorStop', ...stops]) };
    }
  } });
  const container = target(), document = { ...target(), hidden: false,
    getElementById: () => container,
    createElement: () => {
      const canvas = {
        style: {}, getContext: () => canvasContext, remove() {},
        getBoundingClientRect: () => ({ left: 0, top: 0 })
      };
      canvases.push(canvas);
      return canvas;
    }
  };
  let center = { x: 0, y: 0 }, zoom = 1;
  const force = { strength() { return this; }, distance() { return this; } };
  const graph = new Proxy({}, {
    get(_, name) {
      return (...args) => {
        if (name === 'd3Force') return args.length === 1 ? force : graph;
        if (name === 'centerAt' && !args.length) return center;
        if (name === 'zoom' && !args.length) return zoom;
        if (name === 'graph2ScreenCoords') return {
          x: width / 2 + (args[0] - center.x) * zoom, y: height / 2 + (args[1] - center.y) * zoom
        };
        if (name === 'screen2GraphCoords') return {
          x: (args[0] - width / 2) / zoom + center.x, y: (args[1] - height / 2) / zoom + center.y
        };
        if (!args.length && ['nodeCanvasObject', 'nodePointerAreaPaint', 'linkColor',
          'linkWidth', 'linkDirectionalArrowLength'].includes(name)) return props.get(name);
        if (name === 'centerAt') center = { x: args[0], y: args[1] };
        if (name === 'zoom') zoom = args[0];
        calls.push([name, ...args]);
        props.set(name, args[0]);
        return graph;
      };
    }
  });
  const window = { ...target(), webkit: { messageHandlers: {
    followGraph: { postMessage: value => messages.push(value) }
  } } };
  vm.runInNewContext(source, {
    require: name => name === 'force-graph' ? function () { return graph; } : forces,
    window, document, innerWidth: width, innerHeight: height, URL, performance: { now: () => clock },
    requestAnimationFrame: fn => { frames.set(++nextTimer, fn); return nextTimer; },
    cancelAnimationFrame: id => frames.delete(id),
    setTimeout: fn => { timers.set(++nextTimer, fn); return nextTimer; },
    clearTimeout: id => timers.delete(id),
    Image: class { constructor() { images.push(this); } },
    ResizeObserver: class { constructor(fn) { onResize = fn; } observe() {} disconnect() {} }
  });
  const update = (sequence, extra = {}) => window.followGraph.update({
    session: 'test', root: '1', sequence, revision: sequence,
    ...(sequence === 1 ? { reduceMotion: reduced } : {}), ...extra
  });
  const data = count => ({
    nodes: Array.from({ length: count }, (_, i) => ({
      id: String(i + 1), login: `user${i + 1}`, name: `User ${i + 1}`,
      avatar: `starcat-follow-avatar://cache/image?url=${encodeURIComponent(`https://avatars.githubusercontent.com/u/${i + 1}?s=64`)}`
    })),
    links: Array.from({ length: count - 1 }, (_, i) => ({ source: '1', target: String(i + 2) }))
  });
  return { props, calls, messages, images, canvases, timers, frames, container, document, window, graph, update, data, canvasContext,
    resize() { onResize(); },
    frame(ms = 34) { clock += ms; const pending = [...frames.values()]; frames.clear(); pending.forEach(fn => fn(clock)); },
    tick() { const pending = [...timers.values()]; timers.clear(); pending.forEach(fn => fn()); } };
}

test('unchanged or profile-only batches preserve simulation, positions and latest progress revision', () => {
  const r = renderer();
  r.update(1, r.data(4));
  const original = r.props.get('graphData').nodes[1];
  original.x = 123;
  original.y = -45;
  original.vx = 0;
  r.calls.length = 0;
  const unchanged = r.data(4);
  unchanged.nodes.reverse();
  unchanged.links.reverse();
  r.update(2, unchanged);
  assert.ok(!r.calls.some(([name]) => name === 'graphData'));
  assert.equal(original.x, 123);
  assert.equal(original.y, -45);
  assert.equal(r.messages.findLast(m => m.type === 'progress').revision, 2);
  const metadata = r.data(4);
  metadata.nodes[1].name = 'Updated profile';
  r.update(3, metadata);
  assert.equal(original.name, 'Updated profile');
  assert.ok(!r.calls.some(([name]) => name === 'graphData'));
  r.update(4, { ...r.data(4), links: [
    { source: '1', target: '2' }, { source: '1', target: '3' }, { source: '2', target: '4' }
  ] });
  assert.equal(r.calls.filter(([name]) => name === 'graphData').length, 1);
  r.window.followGraph.destroy();
});

test('unchanged refresh does not restart a pending progressive reveal', () => {
  const r = renderer({ reduced: false }), data = r.data(8);
  r.update(1, data);
  r.frame(50);
  const visible = r.props.get('graphData').nodes.length;
  r.calls.length = 0;
  r.update(2, data);
  assert.equal(r.props.get('graphData').nodes.length, visible);
  assert.ok(!r.calls.some(([name]) => name === 'graphData'));
  for (let i = 0; i < 60; i++) r.frame();
  assert.equal(r.props.get('graphData').nodes.length, 8);
  assert.equal(r.messages.findLast(m => m.type === 'progress').revision, 2);
  r.window.followGraph.destroy();
});

test('2D viewport survives batches without auto-fit and stale batches are ignored', () => {
  const r = renderer();
  r.update(1, r.data(3));
  r.props.get('onEngineTick')();
  assert.ok(!r.calls.some(([name]) => name === 'zoomToFit'));
  assert.equal(r.props.get('zoom'), 0.8);
  const original = r.props.get('graphData').nodes[1];
  original.x = 200;
  r.container.listeners.get('wheel')();
  r.calls.length = 0;
  r.update(2, r.data(4));
  assert.equal(r.props.get('graphData').nodes[1], original);
  assert.equal(original.x, 200);
  assert.ok(!r.calls.some(([name]) => name === 'zoomToFit'));
  r.props.get('onEngineTick')();
  r.update(1, r.data(1));
  assert.equal(r.props.get('graphData').nodes.length, 4);
  r.update(3, { viewport: [120, -80, 1.5] });
  assert.deepEqual(r.calls.findLast(([name]) => name === 'centerAt'), ['centerAt', 120, -80, 0]);
  r.props.get('onZoomEnd')({ x: 120, y: -80, k: 1.5 });
  assert.equal(JSON.stringify(r.messages.at(-1)),
    JSON.stringify({ type: 'viewport', session: 'test', value: [120, -80, 1.5] }));
  assert.ok(!r.calls.some(([name]) => name === 'cameraPosition'));
  // A remounted Canvas may perform its own initial auto-zoom after graphData.
  // The saved viewport must win once that update reaches the layout callbacks.
  r.update(4, { ...r.data(4), viewport: [25, 40, 1] });
  r.props.get('onEngineStop')();
  assert.deepEqual(r.calls.findLast(([name]) => name === 'centerAt'), ['centerAt', 25, 40, 0]);
});

test('selected relationship count follows admitted nodes, never the incoming page size', () => {
  for (const relation of ['following', 'followers']) {
    const r = renderer({ reduced: false });
    const data = count => {
      const value = r.data(count);
      if (relation === 'followers') value.links = value.links.map(({ source, target }) => ({ source: target, target: source }));
      return value;
    };
    r.update(1, { ...data(4), relation, selected: '1', selectionRevision: 1 });
    for (let i = 0; i < 30; i++) r.frame();
    assert.equal(r.messages.filter(m => m.type === 'progress').at(-1).selectedCount, 3);
    r.update(2, { ...data(54), selected: '1', selectionRevision: 1 });
    const initial = r.messages.filter(m => m.type === 'progress').at(-1);
    assert.equal(initial.selectedCount, 3);
    const values = [];
    for (let i = 0; i < 100; i++) {
      r.frame();
      const progress = r.messages.filter(m => m.type === 'progress').at(-1);
      const visible = r.props.get('graphData');
      assert.equal(progress.selectedCount, visible.links.length);
      assert.equal(progress.revision, 2);
      assert.equal(progress.selectionRevision, 1);
      values.push(progress.selectedCount);
    }
    assert.ok(values.some(count => count > 3 && count < 53));
    assert.equal(values.at(-1), 53);
    r.window.followGraph.destroy();
  }
});

test('incremental visible indexes preserve cross-edges, cycles, self-loops and topology deletion in both directions', () => {
  for (const relation of ['following', 'followers']) {
    const r = renderer({ reduced: false }), data = r.data(20);
    data.links.push({ source: '2', target: '4' }, { source: '4', target: '2' },
      { source: '3', target: '4' }, { source: '4', target: '4' });
    if (relation === 'followers') {
      data.links = data.links.map(({ source, target }) => ({ source: target, target: source }));
    }
    r.update(1, { ...data, relation, selected: '4', selectionRevision: 1 });
    const check = () => {
      const visible = r.props.get('graphData'), ids = new Set(visible.nodes.map(node => node.id));
      const edges = data.links.filter(link => ids.has(link.source) && ids.has(link.target));
      const keys = values => Array.from(values, link => `${link.source}:${link.target}`).sort();
      assert.equal(ids.size, visible.nodes.length);
      assert.deepEqual(keys(visible.links), keys(edges));
      const expected = edges.filter(link => link[relation === 'followers' ? 'target' : 'source'] === '4').length;
      assert.equal(r.messages.findLast(message => message.type === 'progress').selectedCount, expected);
    };
    for (let i = 0; i < 20; i++) { r.frame(); check(); }
    data.nodes = data.nodes.filter(node => node.id !== '2');
    data.links = data.links.filter(link => link.source !== '2' && link.target !== '2');
    r.update(2, data);
    check();
    r.update(3, { reduceMotion: true });
    check();
    assert.equal(r.props.get('graphData').nodes.length, 19);
    r.window.followGraph.destroy();
  }
});

test('selection acknowledgement reports the right direction without rebuilding the graph', () => {
  for (const relation of ['following', 'followers']) {
    const r = renderer();
    const data = r.data(4);
    data.links = [{ source: '1', target: '2' }, { source: '2', target: '3' }, { source: '4', target: '2' }];
    r.update(1, { ...data, relation });
    const rebuilds = r.calls.filter(([name]) => name === 'graphData').length;
    for (const [sequence, selected, version] of [[2, '2', 1], [3, '1', 2], [4, '2', 3], [5, null, 4]]) {
      r.update(sequence, { selected, selectionRevision: version });
      const progress = r.messages.filter(m => m.type === 'progress').at(-1);
      assert.equal(progress.selected, selected);
      assert.equal(progress.selectionRevision, version);
      assert.equal(progress.selectedCount, selected === null ? 0 : selected === '1' ?
        (relation === 'followers' ? 0 : 1) : (relation === 'followers' ? 2 : 1));
    }
    assert.equal(r.calls.filter(([name]) => name === 'graphData').length, rebuilds);
    r.window.followGraph.destroy();
  }
});

test('completion, avatars, new batches and resizing never fit; explicit reset still fits', () => {
  for (const reduced of [false, true]) {
    const r = renderer({ reduced });
    r.update(1, r.data(20));
    r.props.get('onEngineTick')();
    const initialZoom = r.props.get('zoom'), initialCenter = r.props.get('centerAt');
    r.calls.length = 0;
    for (let i = 0; i < 100; i++) {
      r.frame();
      r.props.get('onEngineTick')();
    }
    r.props.get('onEngineStop')();
    assert.equal(r.props.get('graphData').nodes.length, 20);
    assert.equal(r.props.get('zoom'), initialZoom);
    assert.equal(JSON.stringify(r.props.get('centerAt')), JSON.stringify(initialCenter));
    const node = r.props.get('graphData').nodes[0];
    r.props.get('nodeCanvasObject')(node, r.canvasContext, 1);
    r.images[0].onload();
    r.frame(300);
    r.update(2, r.data(21));
    r.props.get('onEngineStop')();
    r.resize();
    assert.ok(!r.calls.some(([name]) => name === 'zoomToFit'));
    assert.ok(!r.calls.some(([name]) => name === 'zoom' || name === 'centerAt'));
    r.update(3, { focus: null });
    assert.equal(r.calls.filter(([name]) => name === 'zoomToFit').length, 1);
    r.window.followGraph.destroy();
  }
});

test('preserve exact 1x camera against library auto-zoom before drawing; explicit focus wins', () => {
  const r = renderer();
  r.update(1, r.data(3));
  r.props.get('onEngineStop')();
  r.update(2, { viewport: [50, -30, 1] });
  r.update(3, r.data(4));
  // Simulate force-graph's onFinishUpdate default-scale auto-zoom, which precedes engine callbacks.
  r.graph.zoom(0.25, 0).centerAt(0, 0, 0);
  r.props.get('onEngineTick')();
  assert.equal(r.props.get('zoom'), 1);
  assert.deepEqual(r.calls.findLast(([name]) => name === 'centerAt'), ['centerAt', 50, -30, 0]);
  r.update(4, { ...r.data(5), focus: '2' });
  r.props.get('onEngineStop')();
  const target = r.props.get('graphData').nodes[1];
  assert.deepEqual(r.calls.findLast(([name]) => name === 'centerAt'), ['centerAt', target.x, target.y, 0]);
  assert.ok(!r.calls.some(([name]) => name === 'zoomToFit'));
});

test('native presentation waits for a themed root paint and is sent once per renderer', () => {
  for (const reduced of [false, true]) {
    const r = renderer({ reduced });
    const presented = () => r.messages.filter(message => message.type === 'presented');
    r.props.get('onRenderFramePost')(r.canvasContext, 1);
    assert.equal(presented().length, 0);
    r.update(1, { ...r.data(3), dark: true });
    // Script readiness and data admission alone must not expose an empty WebView.
    r.props.get('onRenderFramePost')(r.canvasContext, 1);
    assert.equal(presented().length, 0);
    r.props.get('nodeCanvasObject')(r.props.get('graphData').nodes[0], r.canvasContext, 1);
    assert.equal(presented().length, 0);
    r.props.get('onRenderFramePost')(r.canvasContext, 1);
    assert.equal(presented().length, 0);
    // First frame waits only for local probing, never a network request.
    if (reduced) r.images[0].onerror();
    else r.images[0].onload();
    r.props.get('nodeCanvasObject')(r.props.get('graphData').nodes[0], r.canvasContext, 1);
    r.props.get('onRenderFramePost')(r.canvasContext, 1);
    assert.equal(presented().length, 1);
    assert.equal(presented()[0].session, 'test');
    r.update(2, { dark: false });
    r.props.get('onRenderFramePost')(r.canvasContext, 1);
    assert.equal(presented().length, 1);
    r.window.followGraph.destroy();
  }
});

test('avatar hit areas, directed path highlight and image redraw survive settled simulation', () => {
  const r = renderer();
  r.update(1, { ...r.data(3), selected: '2', path: ['1', '2'] });
  const { nodes, links } = r.props.get('graphData');
  assert.equal(r.props.get('linkDirectionalArrowLength')(links[0]), 0);
  assert.equal(r.props.get('linkDirectionalArrowLength')({ source: '2', target: '1' }), 0);
  r.props.get('nodeCanvasObject')(nodes[1], r.canvasContext, 1);
  assert.equal(r.images.length, 2); // Root is prefetched; the selected node loads on draw.
  r.calls.length = 0;
  r.images[0].onload();
  assert.ok(r.calls.some(([name]) => name === 'nodeCanvasObject'));
  r.props.get('nodePointerAreaPaint')(nodes[1], '#123456', r.canvasContext);
  assert.equal(r.calls.findLast(([name]) => name === 'arc')[3], nodes[1].radius);
  r.props.get('nodePointerAreaPaint')(nodes[1], '#123456', r.canvasContext, 0.1);
  assert.equal(r.calls.findLast(([name]) => name === 'arc')[3], 60);
  r.props.get('onNodeClick')(nodes[1]);
  assert.equal(r.messages.at(-1).id, '2');
  r.props.get('onNodeDragEnd')(nodes[1]);
  assert.equal(nodes[1].fx, nodes[1].x);
  assert.equal(nodes[1].fy, nodes[1].y);
  assert.equal(nodes[1].fz, undefined);
});

test('selection emphasizes every incoming/outgoing edge, keeps path distinct, and clears on deselect', () => {
  const r = renderer(), data = r.data(5);
  data.links.push({ source: '2', target: '3' }, { source: '4', target: '2' });
  r.update(1, { ...data, selected: '2', path: ['1', '2'] });
  const width = r.props.get('linkWidth'), color = r.props.get('linkColor');
  const arrow = r.props.get('linkDirectionalArrowLength');
  const path = { source: { id: '1' }, target: { id: '2' } };
  const incoming = { source: { id: '4' }, target: { id: '2' } };
  const outgoing = { source: { id: '2' }, target: { id: '3' } };
  const unrelated = { source: '1', target: '5' };
  assert.ok(width(incoming) > width(unrelated));
  assert.equal(width(incoming), width(outgoing));
  assert.equal(color(path), '#087f758c');
  assert.notEqual(color(incoming), color(path));
  assert.equal(arrow(incoming), 0);
  assert.equal(arrow(unrelated), 0);
  const ctx = new Proxy({}, { get: () => () => {}, set: (obj, key, value) => { obj[key] = value; return true; } });
  const alpha = [];
  const recording = new Proxy(ctx, { set: (obj, key, value) => {
    if (key === 'globalAlpha') alpha.push(value);
    obj[key] = value; return true;
  } });
  r.props.get('nodeCanvasObject')(r.props.get('graphData').nodes[3], recording, 1);
  r.props.get('nodeCanvasObject')(r.props.get('graphData').nodes[4], recording, 1);
  assert.deepEqual(alpha, [1, 1, 0.3, 0.3]);
  r.update(2, { selected: null, path: [] });
  assert.equal(width(incoming), 0.6);
  assert.equal(arrow(incoming), 0);
});

test('a real click callback highlights and selects before any native selection echo', () => {
  const r = renderer();
  r.update(1, r.data(4));
  const { nodes, links } = r.props.get('graphData');
  r.messages.length = 0;
  r.props.get('onNodeClick')(nodes[1]);
  assert.equal(r.messages[0].type, 'select');
  assert.equal(r.messages[0].id, '2');
  assert.equal(r.messages.length, 1);
  assert.equal(r.props.get('linkDirectionalArrowLength')(links[0]), 0);
  assert.ok(r.props.get('linkWidth')(links[0]) > r.props.get('linkWidth')(links[1]));
  r.update(2, { selected: '2', path: ['1', '2'] });
  r.props.get('onNodeClick')(nodes[1]);
  assert.equal(r.props.get('linkColor')(links[0]), '#087f758c');
  r.props.get('onBackgroundClick')();
  assert.equal(r.props.get('linkWidth')(links[0]), 0.6);
  r.props.get('onNodeClick')(nodes[1]);
  r.props.get('onLinkClick')(links[1]);
  assert.equal(r.messages.at(-1).id, null);
  assert.equal(r.props.get('linkWidth')(links[0]), 0.6);
  assert.equal(r.props.get('linkDirectionalArrowLength')(links[0]), 0);
});

test('clicking a second-level node highlights every directed hop from root and runs a continuous flow', () => {
  const r = renderer(), data = r.data(4);
  data.links = [{ source: '1', target: '2' }, { source: '2', target: '3' }, { source: '4', target: '3' }];
  r.update(1, data);
  r.update(2, { reduceMotion: false });
  const { nodes, links } = r.props.get('graphData');
  nodes.forEach((node, i) => { node.x = i * 250; node.y = 0; });
  // Match force-graph's mutation of string endpoints into shared node objects.
  links.forEach(link => {
    link.source = nodes.find(node => node.id === link.source);
    link.target = nodes.find(node => node.id === link.target);
  });
  r.props.get('onNodeClick')(nodes[2]);
  assert.equal(r.props.get('linkColor')(links[0]), '#087f758c');
  assert.equal(r.props.get('linkColor')(links[1]), '#087f758c');
  assert.notEqual(r.props.get('linkColor')(links[2]), '#087f758c');
  assert.equal(r.props.get('linkDirectionalArrowLength')(links[0]), 0);
  assert.equal(r.frames.size, 1);
  r.frame(200);
  r.calls.length = 0;
  r.props.get('onRenderFramePost')(r.canvasContext, 1);
  const initial = r.calls.filter(([name]) => name === 'lineTo');
  assert.ok(initial.some(([, x]) => x > 20 && x < 239));
  assert.ok(initial.some(([, x]) => x > 261 && x < 483));
  r.frame(100);
  r.calls.length = 0;
  r.props.get('onRenderFramePost')(r.canvasContext, 1);
  assert.notDeepEqual(r.calls.filter(([name]) => name === 'lineTo'), initial);
  r.update(3, { reduceMotion: true });
  assert.equal(r.frames.size, 0);
  r.calls.length = 0;
  r.props.get('onRenderFramePost')(r.canvasContext, 1);
  assert.ok(r.calls.some(([name]) => name === 'lineTo')); // Static direction markers remain.
  assert.equal(r.props.get('linkColor')(links[0]), '#087f758c');
  r.update(4, { reduceMotion: false, active: true });
  assert.equal(r.frames.size, 1);
  r.document.hidden = true;
  r.document.listeners.get('visibilitychange')();
  assert.equal(r.frames.size, 0);
  r.document.hidden = false;
  r.document.listeners.get('visibilitychange')();
  r.props.get('onBackgroundClick')();
  assert.equal(r.frames.size, 1); // Brief fade-out, then no idle animation pump.
  r.frame(200);
  assert.equal(r.frames.size, 0);
  r.props.get('onNodeClick')(nodes[2]);
  r.window.followGraph.destroy();
  assert.equal(r.frames.size, 0);
});

test('cached snapshots visibly reveal root then children, reuse objects and report actual canvas counts', () => {
  const r = renderer({ reduced: false }), data = r.data(20);
  data.links = data.links.filter(link => link.target !== '3');
  data.links.push({ source: '2', target: '3' });
  r.update(1, data);
  assert.equal(r.props.get('graphData').nodes.length, 1);
  assert.equal(r.props.get('graphData').links.length, 0);
  assert.equal(r.messages.findLast(m => m.type === 'progress').nodes, 1);
  const root = r.props.get('graphData').nodes[0];
  r.frame(50);
  let displayed = r.props.get('graphData');
  assert.equal(displayed.nodes.length, 2);
  assert.equal(displayed.nodes[0], root);
  assert.equal(displayed.nodes[1].id, '2');
  assert.ok(Math.hypot(displayed.nodes[1].x - root.x, displayed.nodes[1].y - root.y) <= root.radius + 24.001);
  r.calls.length = 0;
  r.props.get('nodeCanvasObject')(displayed.nodes[1], r.canvasContext, 1);
  const initialSize = r.calls.findLast(([name]) => name === 'arc')[3];
  r.frame(150);
  r.calls.length = 0;
  r.props.get('nodeCanvasObject')(displayed.nodes[1], r.canvasContext, 1);
  assert.ok(r.calls.findLast(([name]) => name === 'arc')[3] > initialSize);
  for (let i = 0; i < 80; i++) r.frame(34);
  displayed = r.props.get('graphData');
  assert.equal(displayed.nodes.length, 20);
  assert.equal(displayed.links.length, data.links.length);
  assert.equal(r.messages.findLast(m => m.type === 'progress').nodes, 20);
  assert.equal(r.frames.size, 0);
  // Already-visible avatars survive a new batch; no replay of the original animation.
  r.update(2, { ...r.data(21), revision: 2 });
  assert.equal(r.props.get('graphData').nodes.length, 20);
  assert.equal(r.props.get('graphData').nodes[0], root);
  r.props.get('onEngineStop')();
  assert.ok(!r.calls.some(([name]) => name === 'zoomToFit'));
  r.frame(50);
  assert.equal(r.props.get('graphData').nodes.length, 21);
  r.window.followGraph.destroy();
  assert.equal(r.frames.size, 0);
});

test('restored and initialized canvases replay cached nodes without fitting at completion', () => {
  // Native restoration and initialization both replace the WebView identity.
  // Reusing data must not reuse the previous canvas reveal queue.
  for (const relation of ['following', 'followers']) {
    for (const count of [24, 12]) {
      const r = renderer({ reduced: false }), data = r.data(count);
      data.relation = relation;
      if (relation === 'followers') data.links = data.links.map(({ source, target }) => ({ source: target, target: source }));
      r.update(1, data);
      assert.equal(r.props.get('graphData').nodes.length, 1);
      assert.equal(r.props.get('graphData').nodes[0].id, '1');
      r.frame(50);
      assert.equal(r.props.get('graphData').nodes.length, 2);
      for (let i = 0; i < 100; i++) r.frame(34);
      assert.equal(r.props.get('graphData').nodes.length, count);
      r.props.get('onEngineStop')();
      assert.ok(!r.calls.some(([name]) => name === 'zoomToFit'));
      r.window.followGraph.destroy();
      assert.equal(r.frames.size, 0);
    }
  }
});

test('reveal queue preserves BFS order and pause time; removed pending nodes never resurrect', () => {
  const q = new ProgressiveReveal();
  const nodes = new Map(['1', '2', '3', '4'].map(id => [id, { id }]));
  const links = new Map([
    ['a', { source: '1', target: '2' }], ['b', { source: '2', target: '3' }],
    ['c', { source: '1', target: '4' }]
  ]);
  q.sync(nodes, links, '1', 0, false);
  assert.deepEqual([...q.visible], ['1']);
  q.advance(50);
  assert.deepEqual([...q.visible], ['1', '2']);
  q.setRunning(false, 50);
  q.advance(10_000);
  assert.equal(q.visible.size, 2);
  q.setRunning(true, 10_050);
  assert.equal(q.progress('2', 10_050), 0);
  assert.equal(q.advance(10_050), false);
  q.advance(10_100);
  assert.deepEqual([...q.visible], ['1', '2', '4']);
  nodes.delete('3');
  q.sync(nodes, new Map([...links].filter(([id]) => id !== 'b')), '1', 10_100, false);
  q.advance(20_000);
  assert.equal(q.visible.has('3'), false);
  q.sync(nodes, links, '1', 20_000, true);
  assert.equal(q.animating, false);
  assert.equal(q.visible.size, 3);
});

test('large cached graphs accelerate to completion without a minute-long serial wait', () => {
  const q = new ProgressiveReveal();
  const nodes = new Map(Array.from({ length: 10_000 }, (_, i) => [String(i + 1), { id: String(i + 1) }]));
  const links = new Map([...nodes.keys()].slice(1).map(id => [id, { source: '1', target: id }]));
  q.sync(nodes, links, '1', 0, false);
  let time = 0;
  while (q.animating && time < 15_000) { time += 34; q.advance(time); }
  assert.equal(q.visible.size, 10_000);
  assert.equal(q.animating, false);
  assert.ok(time < 15_000);
});

test('selection stays native while pan/zoom and rendering send no card coordinates', () => {
  const r = renderer();
  r.update(1, { ...r.data(3), selected: '2', path: ['1', '2'] });
  r.update(2, { viewport: [100, -50, 2] });
  const before = r.messages.length;
  const node = r.props.get('graphData').nodes[1];
  node.x = 150; node.y = -30;
  for (let i = 0; i < 20; i++) r.props.get('onRenderFramePost')();
  r.tick();
  assert.equal(r.messages.length, before);
  assert.ok(r.messages.every(message => message.type !== 'anchor'));
  r.props.get('onBackgroundClick')();
  assert.equal(r.messages.at(-1).type, 'select');
  assert.equal(r.messages.at(-1).id, null);
  r.window.followGraph.destroy();
  assert.equal(r.timers.size, 0);
});

test('hidden/inactive canvas stays paused; teardown releases avatar loads and listeners', () => {
  const r = renderer();
  r.update(1, { ...r.data(6), reduceMotion: true, active: false });
  assert.equal(r.props.get('cooldownTicks'), 0);
  for (const node of r.props.get('graphData').nodes) {
    r.props.get('nodeCanvasObject')(node, r.canvasContext, 1);
  }
  assert.equal(r.images.length, 6); // Cache probes have their own eight-request budget.
  r.document.listeners.get('visibilitychange')();
  assert.equal(r.calls.at(-1)[0], 'pauseAnimation');
  r.window.followGraph.destroy();
  assert.ok(r.images.every(image => image.onload === null && image.onerror === null && image.src === ''));
  assert.equal(r.container.listeners.size, 0);
  const before = r.messages.length;
  r.update(2, r.data(3));
  assert.equal(r.messages.length, before);
});

test('downloaded avatars crossfade after layout settles and stop scheduling after completion', () => {
  const r = renderer();
  r.update(1, r.data(2));
  r.update(2, { reduceMotion: false });
  const node = r.props.get('graphData').nodes[1];
  const alphas = [];
  const ctx = new Proxy({}, {
    get: () => () => {},
    set: (_, key, value) => { if (key === 'globalAlpha') alphas.push(value); return true; }
  });
  const draw = () => { alphas.length = 0; r.props.get('nodeCanvasObject')(node, ctx, 1); return alphas.at(-1); };
  draw();
  const cached = r.images.find(image => decodeURIComponent(image.src).includes('/u/2?'));
  cached.onerror();
  r.images.at(-1).onload();
  assert.equal(draw(), 0);
  assert.equal(r.frames.size, 1);
  r.frame(140);
  assert.equal(draw(), 0.5);
  r.frame(140);
  assert.equal(draw(), 1);
  assert.equal(r.frames.size, 0);
  r.update(3, { reduceMotion: true });
  assert.equal(draw(), 1);
});

test('cached avatars display immediately without replaying download fades', () => {
  const r = renderer();
  r.update(1, r.data(1));
  r.update(2, { reduceMotion: false });
  r.images[0].onload();
  const alphas = [];
  const ctx = new Proxy({}, {
    get: () => () => {},
    set: (_, key, value) => { if (key === 'globalAlpha') alphas.push(value); return true; }
  });
  r.props.get('nodeCanvasObject')(r.props.get('graphData').nodes[0], ctx, 1);
  assert.equal(alphas.at(-1), 1);
  assert.equal(r.frames.size, 1); // Cached content skips fading but still pulses once.
  r.frame(240);
  assert.equal(r.frames.size, 0);
  assert.ok(r.images.every(image => new URL(image.src).hostname === 'cache'));
});

test('cached and downloaded avatars pulse once without changing layout or hit geometry', () => {
  for (const network of [false, true]) {
    const r = renderer();
    r.update(1, r.data(2));
    r.images[0].onload();
    r.update(2, { reduceMotion: false });
    const node = r.props.get('graphData').nodes[1];
    node.x = 200; node.y = 0;
    const initial = { radius: node.radius, x: node.x, y: node.y };
    r.calls.length = 0;
    const draw = () => {
      r.props.get('nodeCanvasObject')(node, r.canvasContext, 1);
      return r.calls.findLast(([name]) => name === 'drawImage')[4] / 2;
    };
    const normal = draw();
    if (network) r.images.at(-1).onerror();
    r.images.at(-1).onload();
    assert.equal(draw(), normal);
    r.frame(96);
    assert.ok(Math.abs(draw() / normal - 1.18) < 0.00001);
    const pulseCalls = [...r.calls];
    r.frame(144);
    assert.equal(draw(), normal);
    assert.deepEqual({ radius: node.radius, x: node.x, y: node.y }, initial);
    r.props.get('nodePointerAreaPaint')(node, '#123456', r.canvasContext, 1);
    assert.equal(r.calls.findLast(([name]) => name === 'arc')[3], Math.max(node.radius, 6));
    r.update(3, { dark: true });
    assert.equal(draw(), normal);
    r.frame(96);
    assert.equal(draw(), normal);
    assert.equal(r.frames.size, 0);
    assert.ok(!pulseCalls.some(([name]) => ['graphData', 'zoom', 'centerAt'].includes(name)));
    r.frame(300);
    assert.equal(r.frames.size, 0);
    // Native card completion may replace a resource after it was discarded.
    // A new image request for the same visible user must not replay the pulse.
    r.update(4, { selected: '2' });
    const source = `${node.avatar}&version=2`;
    r.update(5, { avatarReady: { id: '2', source, revision: 1 } });
    r.images.at(-1).onload();
    assert.equal(draw(), normal);
    r.frame(96);
    assert.equal(draw(), normal);
    r.window.followGraph.destroy();
  }
});

test('reducing motion cancels an avatar pulse and backgrounding stops its frame pump', () => {
  const r = renderer();
  r.update(1, r.data(2));
  r.images[0].onload();
  r.update(2, { reduceMotion: false });
  const node = r.props.get('graphData').nodes[1];
  const draw = () => {
    r.props.get('nodeCanvasObject')(node, r.canvasContext, 1);
    return r.calls.findLast(([name]) => name === 'drawImage')[4] / 2;
  };
  draw();
  r.images.at(-1).onload();
  draw();
  r.frame(96);
  assert.ok(draw() > node.radius);
  r.document.hidden = true;
  r.document.listeners.get('visibilitychange')();
  assert.equal(r.frames.size, 0);
  r.document.hidden = false;
  r.document.listeners.get('visibilitychange')();
  r.update(3, { reduceMotion: true });
  assert.equal(draw(), node.radius);
  assert.equal(r.frames.size, 0);
  r.update(4, { reduceMotion: false });
  assert.equal(draw(), node.radius);
  r.window.followGraph.destroy();
  assert.equal(r.frames.size, 0);
});

test('only network fades allocate a placeholder surface and release its pixels on completion', () => {
  const r = renderer();
  r.update(1, r.data(2));
  r.images[0].onload();
  assert.equal(r.canvases.filter(canvas => canvas.width === 64).length, 1);
  r.update(2, { reduceMotion: false });
  r.props.get('nodeCanvasObject')(r.props.get('graphData').nodes[1], r.canvasContext, 1);
  r.images.at(-1).onerror();
  r.images.at(-1).onload();
  assert.equal(r.canvases.filter(canvas => canvas.width === 64).length, 3);
  const placeholder = r.canvases.at(-1);
  r.frame(280);
  assert.equal(placeholder.width, 0);
  assert.equal(r.canvases.filter(canvas => canvas.width === 64).length, 2);
  r.window.followGraph.destroy();
  assert.ok(r.canvases.every(canvas => canvas.width === 0));
});

test('avatar LRU retains all visible users, evicts only offscreen pixels and reuses cache on return', () => {
  const r = renderer();
  r.update(1, { ...r.data(700), selected: '700' });
  const nodes = r.props.get('graphData').nodes;
  for (const node of nodes) {
    node.x = node.y = 0;
    r.props.get('nodeCanvasObject')(node, r.canvasContext, 1);
  }
  while (true) {
    const image = r.images.find(value => value.onload);
    if (!image) break;
    image.onload();
  }
  r.props.get('onRenderFramePre')();
  r.props.get('onRenderFramePost')(r.canvasContext, 1);
  // The budget is soft: retaining a fully visible graph prevents image churn.
  assert.equal(r.canvases.filter(canvas => canvas.width === 64).length, 700);
  for (const node of nodes.slice(100)) node.x = 5000;
  r.frame(500);
  r.calls.length = 0;
  r.props.get('onRenderFramePre')();
  r.props.get('onRenderFramePost')(r.canvasContext, 1);
  assert.equal(r.canvases.filter(canvas => canvas.width === 64).length, 512);
  const before = r.images.length;
  r.props.get('nodeCanvasObject')(nodes[699], r.canvasContext, 1);
  assert.equal(r.images.length, before); // Selected user remains pinned, even offscreen.
  nodes[149].x = 0;
  r.props.get('nodeCanvasObject')(nodes[149], r.canvasContext, 1);
  assert.equal(r.images.length, before + 1);
  assert.equal(new URL(r.images.at(-1).src).hostname, 'cache');
  r.images.at(-1).onload();
  assert.ok(!r.calls.some(([name]) => ['graphData', 'zoom', 'centerAt'].includes(name)));
  r.window.followGraph.destroy();
  assert.ok(r.canvases.every(canvas => canvas.width === 0));
});

test('offscreen avatars skip surface allocation while selection can still load them', () => {
  const r = renderer();
  r.update(1, r.data(2));
  const node = r.props.get('graphData').nodes[1];
  node.x = 2000;
  r.props.get('onRenderFramePre')();
  r.props.get('nodeCanvasObject')(node, r.canvasContext, 1);
  assert.equal(r.images.length, 1);
  r.props.get('onNodeClick')(node);
  assert.equal(r.images.length, 2);
  r.window.followGraph.destroy();
});

test('bounded lookahead probes cache independently of slow downloads', () => {
  const r = renderer({ reduced: false });
  r.update(1, r.data(10_000));
  assert.equal(r.images.length, 8);
  // Cache misses fill eight remote slots; remaining local hits keep flowing.
  for (let i = 0; i < 8; i++) r.images.filter(image => new URL(image.src).hostname === 'cache')[i].onerror();
  assert.equal(r.images.filter(image => new URL(image.src).hostname === 'load').length, 8);
  while (true) {
    const next = r.images.find(image => image.onload && new URL(image.src).hostname === 'cache');
    if (!next) break;
    next.onload();
  }
  // Only root plus sixteen future nodes have allocated resources, not the whole graph.
  assert.equal(r.images.filter(image => new URL(image.src).hostname === 'cache').length, 17);
  assert.equal(r.images.filter(image => image.onload && new URL(image.src).hostname === 'load').length, 8);
  r.window.followGraph.destroy();
  assert.ok(r.images.every(image => image.onload === null && image.onerror === null));
});

/** Finish local probes without completing remote loads, creating a deterministic backlog. */
function missLocalProbes(r) {
  while (true) {
    const image = r.images.find(value => value.onerror && new URL(value.src).hostname === 'cache');
    if (!image) break;
    image.onerror();
  }
}

const imageUser = image => /\/u\/(\d+)/.exec(new URL(image.src).searchParams.get('url'))?.[1];

test('eight downloads stay bounded and selected queued avatar starts before background work', () => {
  const r = renderer();
  r.update(1, r.data(20));
  const nodes = r.props.get('graphData').nodes;
  for (const node of nodes) r.props.get('nodeCanvasObject')(node, r.canvasContext, 1);
  missLocalProbes(r);
  let active = r.images.filter(image => image.onload && new URL(image.src).hostname === 'load');
  assert.equal(active.length, 8);
  const selected = nodes[19];
  r.props.get('onNodeClick')(selected);
  active[0].onload();
  assert.equal(imageUser(r.images.at(-1)), selected.id);
  let waves = 1, completed = 1;
  while ((active = r.images.filter(image => image.onload && new URL(image.src).hostname === 'load')).length) {
    assert.ok(active.length <= 8);
    const batch = [...active];
    batch.forEach(image => image.onload());
    completed += batch.length;
    waves++;
  }
  assert.equal(completed, 20);
  assert.equal(waves, 4); // One selected completion, then three bounded batches.
  r.window.followGraph.destroy();
});

test('failed selected avatar retries only on a deliberate click with a fresh request identity', () => {
  const r = renderer();
  r.update(1, r.data(2));
  const node = r.props.get('graphData').nodes[1];
  r.props.get('onNodeClick')(node);
  missLocalProbes(r);
  const failed = r.images.find(image => image.onerror && new URL(image.src).hostname === 'load' && imageUser(image) === '2');
  failed.onerror();
  const count = r.images.length;
  for (let i = 0; i < 10; i++) r.props.get('nodeCanvasObject')(node, r.canvasContext, 1);
  r.update(2, { selected: '2' }); // Native echo must not repeatedly retry a failure.
  assert.equal(r.images.length, count);
  r.props.get('onNodeClick')(node);
  assert.equal(r.images.length, count + 1);
  assert.notEqual(r.images.at(-1).src, failed.src);
  assert.equal(new URL(r.images.at(-1).src).hostname, 'cache');
  r.images.at(-1).onload();
  const done = r.images.length;
  r.props.get('onNodeClick')(node);
  assert.equal(r.images.length, done);
  r.window.followGraph.destroy();
});

test('card completion cancels stale node load and reads cache without layout or camera changes', () => {
  const r = renderer();
  r.update(1, { ...r.data(3), selected: '2' });
  missLocalProbes(r);
  const old = r.images.find(image => image.onload && new URL(image.src).hostname === 'load' && imageUser(image) === '2');
  const stale = old.onload;
  r.calls.length = 0;
  const source = r.data(3).nodes[1].avatar;
  r.update(2, { avatarReady: { id: '2', source, revision: 1 } });
  assert.equal(old.onload, null);
  assert.equal(old.src, '');
  const fresh = r.images.at(-1);
  assert.equal(new URL(fresh.src).hostname, 'cache');
  stale();
  fresh.onload();
  assert.ok(!r.calls.some(([name]) => ['graphData', 'zoom', 'centerAt', 'zoomToFit'].includes(name)));
  const count = r.images.length;
  r.update(3, { avatarReady: { id: '2', source, revision: 1 } });
  assert.equal(r.images.length, count);
  const user2Count = r.images.filter(image => image.src && imageUser(image) === '2').length;
  r.update(4, { selected: '3', avatarReady: { id: '2', source, revision: 2 } });
  assert.equal(r.images.filter(image => image.src && imageUser(image) === '2').length, user2Count);
  r.window.followGraph.destroy();
});

test('new card avatar source survives older relationship batches without another image load', () => {
  const r = renderer();
  r.update(1, { ...r.data(3), selected: '2' });
  const node = r.props.get('graphData').nodes[1];
  const updated = new URL(node.avatar);
  updated.searchParams.set('url', 'https://avatars.githubusercontent.com/u/2?v=5&s=64');
  r.update(2, { avatarReady: { id: '2', source: updated.href, revision: 1 } });
  r.images.at(-1).onload();
  const count = r.images.length;
  r.update(3, r.data(3));
  assert.equal(r.props.get('graphData').nodes[1], node);
  assert.equal(node.avatar, updated.href);
  assert.equal(r.images.length, count);
  r.window.followGraph.destroy();
});

test('removed avatar requests cannot resurrect or enqueue a download', () => {
  const r = renderer();
  r.update(1, r.data(1));
  const stale = r.images[0].onerror;
  r.update(2, { nodes: [], links: [] });
  stale();
  assert.equal(r.images.length, 1);
  r.window.followGraph.destroy();
  assert.equal(r.frames.size, 0);
});

test('degree sizes count incoming/outgoing loaded edges and selection never changes geometry', () => {
  const r = renderer(), data = r.data(6);
  data.links = [
    { source: '1', target: '2' },
    ...['3', '4', '5', '6'].map(target => ({ source: '2', target }))
  ];
  r.update(1, data);
  const nodes = r.props.get('graphData').nodes;
  assert.ok(nodes[1].radius > nodes[0].radius);
  assert.equal(nodes[0].radius, nodes[2].radius);
  const radius = nodes[1].radius;
  r.props.get('onNodeClick')(nodes[1]);
  assert.equal(nodes[1].radius, radius);
  r.update(2, { ...data, links: [{ source: '1', target: '2' }] });
  assert.ok(nodes[1].radius < radius);
  assert.equal(nodes[2].radius, 10);
  r.update(3, r.data(10_000));
  assert.ok(r.props.get('graphData').nodes.every(node => node.radius >= 10 && node.radius <= 26));
});

test('cached BFS respects numeric tie breaks, cycles and edge removal on the next revision', () => {
  const r = renderer(), data = r.data(10);
  data.links = [
    { source: '1', target: '10' }, { source: '10', target: '3' },
    { source: '1', target: '2' }, { source: '2', target: '3' },
    { source: '3', target: '1' }
  ];
  r.update(1, data);
  r.props.get('onNodeClick')(r.props.get('graphData').nodes.find(node => node.id === '3'));
  const color = r.props.get('linkColor');
  assert.equal(color(data.links[2]), '#087f758c');
  assert.equal(color(data.links[3]), '#087f758c');
  assert.notEqual(color(data.links[0]), '#087f758c');
  r.update(2, { ...data, links: data.links.filter(link => link.source !== '2') });
  assert.equal(color(data.links[0]), '#087f758c');
  assert.equal(color(data.links[1]), '#087f758c');
  r.update(3, { ...data, links: [] });
  assert.notEqual(color(data.links[0]), '#087f758c');
});

// Followers changes traversal only; native payloads and Canvas arrows retain real direction.
test('followers reveal traverses incoming edges and keeps parents stable across cycles', () => {
  const reveal = new ProgressiveReveal();
  const nodes = new Map(['1', '2', '3', '10'].map(id => [id, { id }]));
  const links = new Map([
    ['2:1', { source: '2', target: '1' }], ['10:1', { source: '10', target: '1' }],
    ['3:2', { source: '3', target: '2' }], ['3:10', { source: '3', target: '10' }],
    ['2:3', { source: '2', target: '3' }]
  ]);
  reveal.sync(nodes, links, '1', 1000, false, 'followers');
  assert.deepEqual([...reveal.visible], ['1']);
  assert.deepEqual(reveal.pending, ['2', '10', '3']);
  assert.equal(reveal.parents.get('3'), '2');
  assert.equal(links.get('2:1').source, '2');
});

test('followers selection highlights and animates selected user to root, never the reciprocal edge', () => {
  const r = renderer(), data = r.data(3);
  data.links = [{ source: '2', target: '1' }, { source: '3', target: '2' },
    { source: '1', target: '2' }];
  r.update(1, { ...data, relation: 'followers' });
  r.update(2, { reduceMotion: false });
  const { nodes, links } = r.props.get('graphData');
  nodes.forEach((node, i) => { node.x = i * 250; node.y = 0; });
  r.props.get('onNodeClick')(nodes.find(node => node.id === '3'));
  assert.equal(r.props.get('linkColor')(links[0]), '#087f758c');
  assert.equal(r.props.get('linkColor')(links[1]), '#087f758c');
  assert.notEqual(r.props.get('linkColor')(links[2]), '#087f758c');
  r.frame(200);
  r.calls.length = 0;
  r.props.get('onRenderFramePost')(r.canvasContext, 1);
  // Flow strokes have one segment; open direction markers have two.
  const segments = r.calls.filter((call, i) => call[0] === 'moveTo' &&
    r.calls[i + 1]?.[0] === 'lineTo' && r.calls[i + 2]?.[0] === 'stroke');
  const starts = segments;
  const ends = segments.map(call => r.calls[r.calls.indexOf(call) + 1]);
  assert.ok(ends.length > 0);
  assert.ok(ends.every(([, x], i) => x < starts[i][1]));
  assert.ok(ends.some(([, x]) => x > 20 && x < 239));
  assert.ok(ends.some(([, x]) => x > 261 && x < 483));
  r.update(3, { selected: '3', path: ['3', '2', '1'] });
  assert.equal(r.props.get('linkColor')(links[0]), '#087f758c');
  r.props.get('onBackgroundClick')();
  assert.equal(r.props.get('linkWidth')(links[0]), 0.6);
});


test('open direction marks stay screen-sized at target rims and suppress dense hub arrows', () => {
  const r = renderer();
  r.update(1, r.data(30));
  const { nodes, links } = r.props.get('graphData');
  nodes.forEach((node, i) => { node.x = i * 300; node.y = 0; });
  r.props.get('onNodeClick')(nodes[0]);
  r.calls.length = 0;
  r.props.get('onRenderFramePost')(r.canvasContext, 1);
  assert.equal(r.calls.filter(([name]) => name === 'lineTo').length, 0);
  r.props.get('onLinkHover')(links[0]);
  for (const scale of [0.5, 1, 8]) {
    r.calls.length = 0;
    r.props.get('onRenderFramePost')(r.canvasContext, scale);
    const points = r.calls.filter(([name]) => name === 'lineTo');
    assert.equal(points.length, 2);
    assert.ok(Math.abs((points[0][1] - points[1][1]) * scale - 6) < 1e-8);
    assert.ok(points[0][1] > nodes[0].radius && points[0][1] < nodes[1].x - nodes[1].radius);
    assert.ok(Math.abs((nodes[1].x - points[0][1] - nodes[1].radius) * scale - 3) < 1e-8);
  }
  r.props.get('onLinkHover')(null);
  r.props.get('onNodeClick')(nodes[1]);
  r.calls.length = 0;
  r.props.get('onRenderFramePost')(r.canvasContext, 1);
  assert.equal(r.calls.filter(([name]) => name === 'lineTo').length, 2);
});

test('direction tips follow the real target rim in both graph modes, including diagonal edges', () => {
  for (const relation of ['following', 'followers']) {
    const r = renderer(), data = r.data(2);
    if (relation === 'followers') data.links = [{ source: '2', target: '1' }];
    r.update(1, { ...data, relation });
    const { nodes } = r.props.get('graphData');
    nodes[0].x = nodes[0].y = 0;
    nodes[1].x = 300; nodes[1].y = 200;
    r.props.get('onNodeClick')(nodes[1]);
    const source = nodes[relation === 'following' ? 0 : 1];
    const target = nodes[relation === 'following' ? 1 : 0];
    for (const scale of [0.5, 1, 8]) {
      r.calls.length = 0;
      r.props.get('onRenderFramePost')(r.canvasContext, scale);
      const points = r.calls.filter(([name]) => name === 'lineTo');
      assert.equal(points.length, 2);
      const [, x, y] = points[0];
      assert.ok(Math.abs((Math.hypot(x - target.x, y - target.y) - target.radius) * scale - 3) < 1e-8);
      // The open wings point back toward the source, regardless of exploration direction.
      const length = Math.hypot(target.x - source.x, target.y - source.y);
      const projection = ((x - points[1][1]) * (target.x - source.x) +
        (y - points[1][2]) * (target.y - source.y)) / length;
      assert.ok(Math.abs(projection * scale - 6) < 1e-8);
    }
  }
});


test('flow has bounded fading tails and fades out without animating reduced-motion paths', () => {
  const r = renderer();
  r.update(1, r.data(3));
  const { nodes } = r.props.get('graphData');
  nodes.forEach((node, i) => { node.x = i * 400; node.y = 0; });
  r.update(2, { reduceMotion: false });
  r.props.get('onNodeClick')(nodes[1]);
  r.frame(200);
  const alpha = [], radii = [];
  const ctx = new Proxy({}, {
    get: (_, key) => (...args) => { if (key === 'arc') radii.push(args[2]); },
    set: (_, key, value) => { if (key === 'globalAlpha') alpha.push(value); return true; }
  });
  r.container.children[0].getContext = () => ctx;
  r.props.get('onRenderFramePost')(ctx, 1);
  assert.ok(alpha.some(value => value > 0 && value < 0.1));
  assert.ok(radii.includes(4.5) && radii.includes(1));
  r.props.get('onBackgroundClick')();
  r.frame(90);
  alpha.length = 0;
  r.props.get('onRenderFramePost')(ctx, 1);
  assert.ok(alpha.length && alpha.every(value => value <= 0.5));
  r.frame(100);
  assert.equal(r.frames.size, 0);
  r.update(3, { reduceMotion: true, selected: '2', path: ['1', '2'] });
  alpha.length = 0;
  r.props.get('onRenderFramePost')(ctx, 1);
  assert.equal(alpha.length, 0);
  assert.equal(r.frames.size, 0);
});

test('settled flow redraws only its transparent overlay and follows Retina zoom transforms', () => {
  const r = renderer();
  r.update(1, r.data(1000));
  const data = r.props.get('graphData');
  data.nodes[1].x = 400;
  data.nodes[1].y = 0;
  r.update(2, { reduceMotion: false, selected: '2', path: ['1', '2'] });
  r.graph.zoom(2).centerAt(25, -30);
  r.window.devicePixelRatio = 2;
  r.calls.length = 0;
  for (let i = 0; i < 30; i++) r.frame();
  assert.ok(!r.calls.some(([name]) => ['graphData', 'nodeCanvasObject', 'nodePointerAreaPaint'].includes(name)));
  assert.ok(r.calls.some(([name]) => name === 'stroke'));
  const canvas = r.container.children[0];
  assert.equal(canvas.style.pointerEvents, 'none');
  assert.equal(canvas.width, 2400);
  assert.equal(canvas.height, 1600);
  assert.ok(r.calls.some(call => JSON.stringify(call) === JSON.stringify(['setTransform', 4, 0, 0, 4, 1100, 920])));
  r.update(3, { active: false });
  assert.equal(r.frames.size, 0);
  r.window.followGraph.destroy();
  assert.equal(canvas.width, 0);
  assert.equal(canvas.height, 0);
});

const bundledLogo = 'file:///Starcat.app/Contents/Resources/starcat-appstore-r.png';
const membershipGraph = {
  root: 'app:starcat', kind: 'tags', dark: true,
  nodes: [
    { id: 'app:starcat', kind: 'app', name: 'Starcat', glyph: bundledLogo },
    { id: 'tag:a', kind: 'tag', name: 'Agent', color: '#0088aa', glyph: 'data:image/png;base64,AA==' },
    { id: 'tag:b', kind: 'tag', name: 'RAG' },
    { id: 'tag:z', kind: 'tag', name: '资料' },
    { id: 'repo:1', kind: 'repo', name: 'example/project',
      avatar: 'starcat-follow-avatar://cache/image?url=https%3A%2F%2Favatars.githubusercontent.com%2Fu%2F1' },
    { id: 'repo:2', kind: 'repo', name: 'example/related' }
  ],
  links: [
    ...['tag:a', 'tag:b', 'tag:z'].map(target => ({ source: 'app:starcat', target })),
    { source: 'tag:a', target: 'repo:1' },
    { source: 'tag:b', target: 'repo:1' },
    { source: 'tag:b', target: 'repo:2' }
  ]
};
const visible = r => r.props.get('graphData');
const ids = r => Array.from(visible(r).nodes, node => node.id);
const paintVisible = r => {
  for (const node of visible(r).nodes) r.props.get('nodeCanvasObject')(node, r.canvasContext, 1);
  r.props.get('onRenderFramePost')(r.canvasContext, 1);
};

test('app icon paints alone before tags enter with the same cadence and parent placement as followers', () => {
  const r = renderer({ reduced: false });
  r.update(1, structuredClone(membershipGraph));
  assert.deepEqual(ids(r), ['app:starcat']);
  r.frame(600);
  paintVisible(r);
  assert.ok(!r.messages.some(message => message.type === 'presented'));
  assert.deepEqual(ids(r), ['app:starcat']);
  const [anchor] = visible(r).nodes;
  assert.deepEqual([anchor.x, anchor.y, anchor.fx, anchor.fy], [0, 0, 0, 0]);
  const [logo] = r.images;
  assert.equal(logo.src, bundledLogo);
  logo.onload();
  paintVisible(r);
  assert.ok(r.messages.some(message => message.type === 'presented'));
  const [, surface, , , diameter] = r.calls.findLast(([name]) => name === 'drawImage');
  assert.ok(surface.width >= diameter * r.props.get('maxZoom') * 2,
    'the bundled logo retains enough pixels for maximum zoom on a Retina display');
  assert.ok(r.calls.some(([name, value]) => name === 'fillText' && value === 'Starcat'));
  assert.ok(!r.calls.some(([name, ticks]) => name === 'cooldownTicks' && ticks === 0));

  const follow = renderer({ reduced: false });
  follow.update(1, r.data(4));
  for (const interval of [44, 34, 34, 34, 34]) {
    r.frame(interval);
    follow.frame(interval);
    assert.equal(ids(r).filter(id => !id.startsWith('repo:')).length, ids(follow).length);
  }
  const tag = visible(r).nodes.find(node => node.id === 'tag:a');
  assert.ok(Math.abs(Math.hypot(tag.x, tag.y) - (anchor.radius + 24)) < 0.0001);
  assert.notEqual(tag.x, tag.fx);
  assert.deepEqual(ids(r).slice(0, 4), ['app:starcat', 'tag:a', 'tag:b', 'tag:z']);
  r.update(2, { root: membershipGraph.root, reduceMotion: true });
  assert.equal(visible(r).nodes.length, 6);
  assert.equal(visible(r).links.length, 6);
  assert.equal(r.frames.size, 0);
  r.window.followGraph.destroy();
  follow.window.followGraph.destroy();
});

test('more uses the shared reveal pump, retains the camera and reports only admitted tag memberships', () => {
  const r = renderer({ reduced: false });
  r.update(1, structuredClone(membershipGraph));
  r.images[0].onload();
  paintVisible(r);
  for (let frame = 0; frame < 30; frame++) r.frame();
  r.props.get('onEngineTick')();
  const [root, tag] = visible(r).nodes;
  const count = () => r.messages.findLast(message => message.type === 'progress').selectedCount;
  r.update(2, { root: membershipGraph.root, selected: 'tag:a', selectionRevision: 1 });
  assert.equal(count(), 1);
  r.graph.centerAt(19, 20).zoom(1.7);
  const expanded = structuredClone(membershipGraph);
  expanded.links.push({ source: 'tag:a', target: 'repo:2' }); // already visible under tag:b
  for (let index = 3; index <= 51; index++) {
    const id = `repo:${index}`;
    expanded.nodes.push({ id, kind: 'repo', name: `sample/${index}` });
    expanded.links.push({ source: 'tag:a', target: id });
  }
  r.update(3, expanded);
  assert.equal(count(), 2);
  assert.equal(ids(r).length, 6);
  r.frame(46);
  assert.ok(count() > 2 && count() < 51);
  assert.equal(visible(r).nodes[0], root);
  assert.equal(visible(r).nodes.find(node => node.id === tag.id), tag);
  const child = visible(r).nodes.find(node => node.id === 'repo:3');
  assert.ok(Math.abs(Math.hypot(child.x - tag.x, child.y - tag.y) - (tag.radius + 24)) < 0.0001);
  r.props.get('onEngineTick')();
  assert.deepEqual([r.graph.centerAt().x, r.graph.centerAt().y, r.graph.zoom()], [19, 20, 1.7]);
  for (let frame = 0; frame < 110; frame++) r.frame();
  assert.equal(count(), 51);
  assert.equal(r.frames.size, 0);
  r.window.followGraph.destroy();
});

test('click reports selection, emphasizes only direct memberships, and deselection clears it', () => {
  const r = renderer();
  r.update(1, structuredClone(membershipGraph));
  const data = visible(r), repo = data.nodes.find(node => node.id === 'repo:1');
  const [appToA,,, aToOne, bToOne, bToTwo] = data.links;
  const color = r.props.get('linkColor');
  r.calls.length = 0;
  r.props.get('onNodeClick')(repo);
  assert.equal(color(aToOne), color(bToOne));
  assert.notEqual(color(aToOne), color(bToTwo));
  assert.equal(color(appToA), color(bToTwo));
  assert.ok(!r.calls.some(([name]) => name === 'graphData' || name === 'centerAt'));
  assert.equal(r.messages.findLast(message => message.type === 'select').id, 'repo:1');
  r.props.get('onBackgroundClick')();
  assert.equal(color(aToOne), color(bToTwo));
  assert.equal(r.messages.findLast(message => message.type === 'select').id, null);
  r.window.followGraph.destroy();
});

test('tag search can select and locate a queued repository together with its parent', () => {
  const r = renderer({ reduced: false });
  r.update(1, structuredClone(membershipGraph));
  r.update(2, { root: membershipGraph.root, selected: 'repo:2', focus: 'repo:2' });
  r.props.get('onEngineTick')();
  assert.deepEqual(ids(r), ['app:starcat', 'tag:b', 'repo:2']);
  const target = visible(r).nodes.find(node => node.id === 'repo:2');
  assert.deepEqual([r.graph.centerAt().x, r.graph.centerAt().y], [target.x, target.y]);
  r.window.followGraph.destroy();
});
