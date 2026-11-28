// 星标回放按压缩后的真实日期推进，顺序由当前账户的本地快照确定。
export const starHistoryAspect = 1.7;
export const starHistoryRootRadius = 34;
const spacing = 14;
const maxNodeRadius = 13;
const gap = 4;
const cellSize = 2 * maxNodeRadius + gap;

/** 每个仓库的候选序列固定，重开同一段历史时也能找到相同位置。 */
function randomForNode(id) {
  let state = 2_166_136_261;
  for (const character of id) state = Math.imul(state ^ character.charCodeAt(0), 16_777_619);
  return () => {
    state = (Math.imul(state, 1_664_525) + 1_013_904_223) >>> 0;
    return state / 4_294_967_296;
  };
}

/** 格子宽度覆盖最大碰撞距离，只需检查候选点所在格及相邻格。 */
function hasRoom(columns, horizontal, vertical, radius) {
  if (horizontal ** 2 + vertical ** 2 < (starHistoryRootRadius + radius + gap) ** 2) return false;
  const column = Math.floor(horizontal / cellSize);
  const row = Math.floor(vertical / cellSize);
  for (let nearbyColumn = column - 1; nearbyColumn <= column + 1; nearbyColumn++) {
    const rows = columns.get(nearbyColumn);
    if (!rows) continue;
    for (let nearbyRow = row - 1; nearbyRow <= row + 1; nearbyRow++) {
      const neighbors = rows.get(nearbyRow);
      if (!neighbors) continue;
      for (const other of neighbors) {
        if ((horizontal - other.x) ** 2 + (vertical - other.y) ** 2 < (radius + other.radius + gap) ** 2) {
          return false;
        }
      }
    }
  }
  return true;
}

/** 按收藏顺序填充椭圆周围的空位。遇到拥挤时逐步向外试，已放好的节点无需重排。 */
function packStarNodes(entries) {
  const columns = new Map();
  const extents = [starHistoryRootRadius + gap];
  entries.forEach((node, index) => {
    const random = randomForNode(node.id);
    const radius = maxNodeRadius - Math.floor(random() * 4);
    const frontier = Math.hypot(starHistoryRootRadius, spacing * Math.sqrt(index + 1));
    const inner = Math.max(0, frontier - 32);
    const outer = frontier + 12;
    let horizontal, vertical, distance;
    for (let attempt = 0; ; attempt++) {
      const outward = Math.floor(attempt / 16) * 12;
      const angle = random() * Math.PI * 2;
      const innerSquared = (inner + outward) ** 2;
      distance = Math.sqrt(innerSquared + random() * ((outer + outward) ** 2 - innerSquared));
      horizontal = starHistoryAspect * distance * Math.cos(angle);
      vertical = distance * Math.sin(angle);
      if (hasRoom(columns, horizontal, vertical, radius)) break;
    }
    Object.assign(node, { x: horizontal, y: vertical, fx: horizontal, fy: vertical, radius });
    const column = Math.floor(horizontal / cellSize);
    const row = Math.floor(vertical / cellSize);
    if (!columns.has(column)) columns.set(column, new Map());
    const rows = columns.get(column);
    if (!rows.has(row)) rows.set(row, []);
    rows.get(row).push(node);
    // 镜头和水波都用已入场节点的真实范围，跳转时可以直接读取对应前缀。
    extents.push(Math.max(extents[index], distance + radius + gap));
  });
  return extents;
}

/** 同一仓库在拖动、重播和缩放前后使用同一位置。只有镜头随头像群扩张。 */
export class StarHistoryPlayback {
  fraction = 0;
  count = 0;
  seekRevision = 0;
  #tickAt = null;
  #playing;
  #duration;
  #extents;

  constructor(entries) {
    this.entries = entries;
    this.#playing = entries.length > 0;
    this.#duration = Math.max(1_200, Math.min(32_000, entries.length * 33));
    this.#extents = packStarNodes(entries);
  }

  get playing() { return this.#playing; }
  get extent() { return this.#extents[this.count]; }

  /** 首帧尚未绘出、窗口隐藏或失活时暂停时钟，回来后不补播后台时间。 */
  setRunning(running, now) {
    if (!running) this.#tickAt = null;
    else this.#tickAt ??= now;
  }

  advance(now) {
    if (!this.playing || this.#tickAt === null || now <= this.#tickAt) return false;
    this.#setFraction(Math.min(1, this.fraction + (now - this.#tickAt) / this.#duration));
    this.#tickAt = now;
    this.#playing = this.fraction < 1;
    return true;
  }

  /** 用户拖动后停在选定的日期。减弱动态效果也通过同一路径显示静态末帧。 */
  seek(fraction, revision = this.seekRevision) {
    this.seekRevision = revision;
    this.#playing = false;
    this.#setFraction(Math.max(0, Math.min(1, fraction)));
  }

  /** 相机只看已入场范围，小图用较大的头像，大图仍留出读数和时间轴空间。 */
  zoom(width, height) {
    const extent = this.extent;
    return Math.min(1, width * 0.82 / (2 * starHistoryAspect * extent), height * 0.67 / (2 * extent));
  }

  #setFraction(fraction) {
    this.fraction = fraction;
    let lower = 0, upper = this.entries.length;
    while (lower < upper) {
      const middle = lower + Math.floor((upper - lower) / 2);
      if (this.entries[middle].position <= fraction) lower = middle + 1;
      else upper = middle;
    }
    this.count = lower;
  }
}
