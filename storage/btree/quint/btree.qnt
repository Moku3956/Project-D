// -*- mode: Bluespec; -*-
//
// B+Tree の挿入・更新・削除と分割のモデル。
//
// storage/btree/btree.go と storage/page/page.go の処理を、ページのバイト数まで含めて写している。
// スロットのバイト配置は page パッケージの責任なので扱わず、各ページが何バイト使っているかだけを持つ。
//
// 設計の切り替えは const で行う。
//   SPLIT_BY_BYTES   false: セル数で半分に分ける（現在の実装） / true: バイト数で分ける
//   LIMIT_CELL_SIZE  false: セルの大きさに上限なし（現在の実装） / true: 上限を超えたらエラー
//   CHECK_DUPLICATE  false: 重複キーを確認しない（現在の実装） / true: 重複したらエラー
//   COMPACT_BEFORE_SPLIT
//                    false: 葉に入らなければすぐ分割する（現在の実装）
//                    true: 論理削除済みのバイトを詰め直して入るなら、分割しない
//
// ファイル末尾の `current` が現在の実装、`fixed` が修正後の設計にあたる。
module btree {

  // ---------------------------------------------------------------------------
  // パラメータ
  // ---------------------------------------------------------------------------

  const PAGE_SIZE: int
  const TABLE_IDS: Set[int]
  const PKS: Set[int]
  // 葉セルのうち、キー以外の部分（NULL ビットマップ・オフセット配列・カラムデータ）のバイト数
  const PAYLOADS: Set[int]
  const SPLIT_BY_BYTES: bool
  const LIMIT_CELL_SIZE: bool
  const CHECK_DUPLICATE: bool
  const COMPACT_BEFORE_SPLIT: bool

  pure val HEADER_SIZE = 24
  pure val SLOT_SIZE = 4
  // 複合キー: tableID(4) + type_tag(1) + INT の pk(8)
  pure val KEY_SIZE = 13
  // 内部セル: 複合キー + 子ページID(4)
  pure val INTERNAL_CELL_SIZE = KEY_SIZE + 4
  pure val USABLE = PAGE_SIZE - HEADER_SIZE
  // セル1つ（スロット込み）の上限。これ以下なら、バイト数で分けた分割後は両側とも必ず1ページに収まる。
  pure val MAX_CELL_WITH_SLOT = USABLE / 2
  // page.NoPageID にあたる
  pure val NO_PAGE = -1
  // 木をたどるループの上限。Quint は再帰を書けないので、ループは固定回数の fold で表す。
  pure val MAX_DEPTH = 8
  pure val MAX_LEAF_WALK = 256

  pure val KEYS: Set[Key] = TABLE_IDS.map(t => PKS.map(p => { tid: t, pk: p })).flatten()

  // ---------------------------------------------------------------------------
  // 型
  // ---------------------------------------------------------------------------

  type Key = { tid: int, pk: int }

  // 葉セル: key と size を使う。child は使わない。
  // 内部セル: (Key_i, Child_(i-1)) の組。child は Key_i より小さいキーを受け持つ子。
  type Cell = { key: Key, size: int, child: int }

  // right は内部ノードでは RightmostChild、葉では次の葉。page ヘッダの同じフィールドを共有している。
  // dead は DeleteCell で論理削除されたまま残っているセルのバイト数。分割でページを作り直すまで回収されない。
  type Page = { leaf: bool, cells: List[Cell], right: int, dead: int }

  // dropped は、分割で AddCell が失敗して書き込まれなかったセル。実装ではエラーにならずに消える。
  type Tree = { pages: int -> Page, root: int, nextId: int, dropped: List[Cell] }

  // 子の処理結果。split が true なら、key 以上を受け持つ新しい右ページ newId ができた。
  type Up = { split: bool, key: Key, newId: int }
  type Result = { tree: Tree, up: Up }
  type Outcome = { tree: Tree, status: str }
  type Filled = { page: Page, dropped: List[Cell] }

  pure val NO_SPLIT: Up = { split: false, key: { tid: 0, pk: 0 }, newId: 0 }

  // ---------------------------------------------------------------------------
  // 汎用の補助関数
  // ---------------------------------------------------------------------------

  pure def max2(a: int, b: int): int = if (a > b) a else b

  pure def listAll(l: List[a], pred: a => bool): bool =
    l.foldl(true, (ok, x) => ok and pred(x))

  // pred を満たす最初の位置。なければ l.length()。
  pure def firstIndex(l: List[Cell], pred: Cell => bool): int =
    range(0, l.length()).foldl(l.length(), (acc, i) =>
      if (acc == l.length() and pred(l[i])) i else acc
    )

  pure def insertAt(l: List[Cell], i: int, c: Cell): List[Cell] =
    l.slice(0, i).append(c).concat(l.slice(i, l.length()))

  pure def removeAt(l: List[Cell], i: int): List[Cell] =
    l.slice(0, i).concat(l.slice(i + 1, l.length()))

  // compareCompositeKeys(a, b) < 0
  pure def keyLt(a: Key, b: Key): bool =
    a.tid < b.tid or (a.tid == b.tid and a.pk < b.pk)

  pure def strictlySorted(cs: List[Cell]): bool =
    if (cs.length() <= 1) true
    else listAll(range(0, cs.length() - 1), i => keyLt(cs[i].key, cs[i + 1].key))

  // ---------------------------------------------------------------------------
  // page パッケージ
  // ---------------------------------------------------------------------------

  pure def emptyPage(leaf: bool): Page = { leaf: leaf, cells: List(), right: NO_PAGE, dead: 0 }

  // ヘッダを除いた使用バイト数。スロット + 生きているセル + 論理削除済みのセル。
  pure def usedBytes(p: Page): int =
    p.cells.foldl(0, (acc, c) => acc + c.size + SLOT_SIZE) + p.dead

  // InsertCellAt が成功する条件: FreeSpace() >= len(cell) + SlotSize
  pure def fits(p: Page, sz: int): bool = USABLE - usedBytes(p) >= sz + SLOT_SIZE

  // 分割後のページに AddCell を順に呼ぶ。入らないセルは戻り値 false が無視され、そのまま消える。
  pure def addAll(p: Page, cs: List[Cell]): Filled =
    cs.foldl({ page: p, dropped: List() }, (acc, c) =>
      if (fits(acc.page, c.size))
        { page: { ...acc.page, cells: acc.page.cells.append(c) }, dropped: acc.dropped }
      else
        { page: acc.page, dropped: acc.dropped.append(c) }
    )

  // ---------------------------------------------------------------------------
  // 探索（findInsertPos / findChildPageID / searchInLeaf / findLeaf）
  // ---------------------------------------------------------------------------

  // findInsertPos と findChildPageID は、どちらも「k より大きい最初のセル」を探す。
  pure def upperBound(p: Page, k: Key): int = firstIndex(p.cells, c => keyLt(k, c.key))

  pure def childAt(p: Page, i: int): int =
    if (i < p.cells.length()) p.cells[i].child else p.right

  // 見つかればその位置、なければ -1。
  pure def searchInPage(p: Page, k: Key): int =
    range(0, p.cells.length()).foldl({ idx: -1, stop: false }, (acc, i) =>
      if (acc.stop) acc
      else if (p.cells[i].key == k) { idx: i, stop: true }
      else if (keyLt(k, p.cells[i].key)) { idx: -1, stop: true }
      else acc
    ).idx

  // ルートから k の葉までのページID。最後の要素が葉。
  pure def pathTo(t: Tree, k: Key): List[int] =
    range(0, MAX_DEPTH).foldl({ cur: t.root, path: List(), done: false }, (acc, d) =>
      if (acc.done) acc
      else {
        val p = t.pages.get(acc.cur)
        if (p.leaf) { cur: acc.cur, path: acc.path.append(acc.cur), done: true }
        else { cur: childAt(p, upperBound(p, k)), path: acc.path.append(acc.cur), done: false }
      }
    ).path

  // ---------------------------------------------------------------------------
  // 分割位置
  // ---------------------------------------------------------------------------

  pure def bytesOf(cs: List[Cell], lo: int, hi: int): int =
    range(lo, hi).foldl(0, (acc, i) => acc + cs[i].size + SLOT_SIZE)

  // [lo, hi) の中で cost が最小の位置。同じなら小さい方。lo < hi が前提。
  pure def bestSplit(lo: int, hi: int, cost: int => int): int =
    range(lo + 1, hi).foldl(lo, (best, m) => if (cost(m) < cost(best)) m else best)

  // 葉: 左が [0, mid)、右が [mid, n)。右の先頭キーを親へコピーする。
  pure def leafSplitPoint(cs: List[Cell]): int = {
    val n = cs.length()
    if (not(SPLIT_BY_BYTES)) n / 2
    else bestSplit(0, n, m => max2(bytesOf(cs, 0, m), bytesOf(cs, m, n)))
  }

  // 内部ノード: 左が [0, mid)、右が [mid+1, n)。cs[mid] のキーは親へ上がる。
  pure def internalSplitPoint(cs: List[Cell]): int = {
    val n = cs.length()
    if (not(SPLIT_BY_BYTES) or n < 3) n / 2
    else bestSplit(1, n - 1, m => max2(bytesOf(cs, 0, m), bytesOf(cs, m + 1, n)))
  }

  // ---------------------------------------------------------------------------
  // 挿入と分割（insertIntoLeaf / splitLeaf / patchInternalAfterChildSplit / splitInternal / createNewRoot）
  // ---------------------------------------------------------------------------

  pure def splitLeaf(t: Tree, pid: int, c: Cell): Result = {
    val p = t.pages.get(pid)
    // 実装は末尾に足してから sortCells で並べ替える。同じ位置に入る。
    val merged = insertAt(p.cells, upperBound(p, c.key), c)
    val mid = leafSplitPoint(merged)
    val newId = t.nextId
    val l = addAll(emptyPage(true), merged.slice(0, mid))
    val r = addAll(emptyPage(true), merged.slice(mid, merged.length()))
    // p → 新しい右ページ → p の元の次の葉、の順につなぎ直す。
    val leftPage = { ...l.page, right: newId }
    val rightPage = { ...r.page, right: p.right }
    {
      tree: {
        ...t,
        pages: t.pages.put(pid, leftPage).put(newId, rightPage),
        nextId: newId + 1,
        dropped: t.dropped.concat(l.dropped).concat(r.dropped)
      },
      up: { split: true, key: merged[mid].key, newId: newId }
    }
  }

  pure def splitInternal(t: Tree, pid: int, c: Cell): Result = {
    val p = t.pages.get(pid)
    val merged = insertAt(p.cells, upperBound(p, c.key), c)
    val mid = internalSplitPoint(merged)
    val newId = t.nextId
    val l = addAll(emptyPage(false), merged.slice(0, mid))
    val r = addAll(emptyPage(false), merged.slice(mid + 1, merged.length()))
    // 中央のセルの子は、左ページの RightmostChild になる。元の RightmostChild は右ページが引き継ぐ。
    val leftPage = { ...l.page, right: merged[mid].child }
    val rightPage = { ...r.page, right: p.right }
    {
      tree: {
        ...t,
        pages: t.pages.put(pid, leftPage).put(newId, rightPage),
        nextId: newId + 1,
        dropped: t.dropped.concat(l.dropped).concat(r.dropped)
      },
      up: { split: true, key: merged[mid].key, newId: newId }
    }
  }

  pure def putIntoLeaf(t: Tree, pid: int, c: Cell): Result = {
    val p = t.pages.get(pid)
    // 論理削除済みのバイトを回収したページ。生きているセルだけで作り直したものにあたる。
    val compacted = { ...p, dead: 0 }
    if (fits(p, c.size))
      {
        tree: { ...t, pages: t.pages.put(pid, { ...p, cells: insertAt(p.cells, upperBound(p, c.key), c) }) },
        up: NO_SPLIT
      }
    else if (COMPACT_BEFORE_SPLIT and fits(compacted, c.size))
      {
        tree: { ...t, pages: t.pages.put(pid, { ...compacted, cells: insertAt(p.cells, upperBound(p, c.key), c) }) },
        up: NO_SPLIT
      }
    else splitLeaf(t, pid, c)
  }

  // 子 childId が分割されたとき、親 pid を直す。
  pure def patchInternal(t: Tree, pid: int, childId: int, up: Up): Result =
    if (not(up.split)) { tree: t, up: NO_SPLIT }
    else {
      val p = t.pages.get(pid)
      // childId を指していたポインタを新しい右ページに差し替える。
      val j = firstIndex(p.cells, c => c.child == childId)
      val p2 =
        if (j < p.cells.length()) { ...p, cells: p.cells.replaceAt(j, { ...p.cells[j], child: up.newId }) }
        else { ...p, right: up.newId }
      // childId は up.key より小さいキーだけを受け持つようになる。
      val c = { key: up.key, size: INTERNAL_CELL_SIZE, child: childId }
      val t2 = { ...t, pages: t.pages.put(pid, p2) }
      if (fits(p2, c.size))
        {
          tree: { ...t2, pages: t2.pages.put(pid, { ...p2, cells: insertAt(p2.cells, upperBound(p2, c.key), c) }) },
          up: NO_SPLIT
        }
      else splitInternal(t2, pid, c)
    }

  // 葉での結果を、path を逆にたどって親へ伝える。Go 実装の再帰からの戻りにあたる。
  pure def propagate(path: List[int], leafResult: Result): Result = {
    val n = path.length()
    range(0, n - 1).foldl(leafResult, (r, j) => {
      val i = n - 2 - j
      patchInternal(r.tree, path[i], path[i + 1], r.up)
    })
  }

  // ルートが分割されたら、新しいルートを作る。
  pure def growRoot(r: Result): Tree =
    if (not(r.up.split)) r.tree
    else {
      val newId = r.tree.nextId
      val newRoot = {
        leaf: false,
        cells: List({ key: r.up.key, size: INTERNAL_CELL_SIZE, child: r.tree.root }),
        right: r.up.newId,
        dead: 0
      }
      { ...r.tree, pages: r.tree.pages.put(newId, newRoot), nextId: newId + 1, root: newId }
    }

  // ---------------------------------------------------------------------------
  // BTree の公開操作
  // ---------------------------------------------------------------------------

  pure def tooLarge(sz: int): bool = LIMIT_CELL_SIZE and sz + SLOT_SIZE > MAX_CELL_WITH_SLOT

  pure def implInsert(t: Tree, k: Key, sz: int): Outcome = {
    val path = pathTo(t, k)
    val leafId = path[path.length() - 1]
    if (tooLarge(sz)) { tree: t, status: "tooLarge" }
    else if (CHECK_DUPLICATE and searchInPage(t.pages.get(leafId), k) >= 0) { tree: t, status: "duplicate" }
    else {
      val r = putIntoLeaf(t, leafId, { key: k, size: sz, child: NO_PAGE })
      { tree: growRoot(propagate(path, r)), status: "ok" }
    }
  }

  // updateLeaf: 古いセルを論理削除してから新しいセルを入れる。入らなければ splitLeaf に任せる。
  pure def implUpdate(t: Tree, k: Key, sz: int): Outcome = {
    val path = pathTo(t, k)
    val leafId = path[path.length() - 1]
    val leaf = t.pages.get(leafId)
    val idx = searchInPage(leaf, k)
    if (tooLarge(sz)) { tree: t, status: "tooLarge" }
    else if (idx < 0) { tree: t, status: "notFound" }
    else {
      val p1 = { ...leaf, cells: removeAt(leaf.cells, idx), dead: leaf.dead + leaf.cells[idx].size }
      val t1 = { ...t, pages: t.pages.put(leafId, p1) }
      val r = putIntoLeaf(t1, leafId, { key: k, size: sz, child: NO_PAGE })
      { tree: growRoot(propagate(path, r)), status: "ok" }
    }
  }

  // マージはしない。セルを論理削除するだけ。
  pure def implDelete(t: Tree, k: Key): Outcome = {
    val path = pathTo(t, k)
    val leafId = path[path.length() - 1]
    val leaf = t.pages.get(leafId)
    val idx = searchInPage(leaf, k)
    if (idx < 0) { tree: t, status: "notFound" }
    else {
      val p1 = { ...leaf, cells: removeAt(leaf.cells, idx), dead: leaf.dead + leaf.cells[idx].size }
      { tree: { ...t, pages: t.pages.put(leafId, p1) }, status: "ok" }
    }
  }

  pure def implSearch(t: Tree, k: Key): { found: bool, size: int } = {
    val path = pathTo(t, k)
    val leaf = t.pages.get(path[path.length() - 1])
    val idx = searchInPage(leaf, k)
    if (idx < 0) { found: false, size: 0 } else { found: true, size: leaf.cells[idx].size }
  }

  // findLeftmostLeaf: 葉か、セルが0個のページに着いたら止まる。
  pure def leftmostLeaf(t: Tree): int =
    range(0, MAX_DEPTH).foldl({ cur: t.root, done: false }, (acc, d) =>
      if (acc.done) acc
      else {
        val p = t.pages.get(acc.cur)
        if (p.leaf or p.cells.length() == 0) { cur: acc.cur, done: true }
        else { cur: p.cells[0].child, done: false }
      }
    ).cur

  // Scan: 先頭の葉から次の葉へたどり、tid より大きいキーが出たら打ち切る。
  // finished が false なら、MAX_LEAF_WALK 回たどっても終わらなかった（連結リストの循環など）。
  pure def implScan(t: Tree, tid: int): { cells: List[Cell], finished: bool } = {
    val res = range(0, MAX_LEAF_WALK).foldl({ cur: leftmostLeaf(t), out: List(), finished: false }, (acc, i) =>
      if (acc.finished) acc
      else if (acc.cur == NO_PAGE) { cur: acc.cur, out: acc.out, finished: true }
      else {
        val p = t.pages.get(acc.cur)
        val r = p.cells.foldl({ out: acc.out, done: false }, (a, c) =>
          if (a.done) a
          else if (c.key.tid < tid) a
          else if (c.key.tid > tid) { out: a.out, done: true }
          else { out: a.out.append(c), done: false }
        )
        if (r.done) { cur: acc.cur, out: r.out, finished: true }
        else { cur: p.right, out: r.out, finished: false }
      }
    )
    { cells: res.out, finished: res.finished }
  }

  // ---------------------------------------------------------------------------
  // 状態
  // ---------------------------------------------------------------------------

  var pages: int -> Page
  var root: int
  var nextId: int
  var dropped: List[Cell]
  // ghost 変数: これまで成功した操作から見て、木に入っているべきキーとセルの大きさ。
  var expected: Key -> int
  var lastResult: str

  val tree: Tree = { pages: pages, root: root, nextId: nextId, dropped: dropped }

  // ---------------------------------------------------------------------------
  // 遷移
  // ---------------------------------------------------------------------------

  // NewBTree: ページ0を空の葉として確保し、ルートにする。
  action init = all {
    pages' = Map(0 -> emptyPage(true)),
    root' = 0,
    nextId' = 1,
    dropped' = List(),
    expected' = Map(),
    lastResult' = "init"
  }

  action apply(o: Outcome, nextExpected: Key -> int): bool = all {
    pages' = o.tree.pages,
    root' = o.tree.root,
    nextId' = o.tree.nextId,
    dropped' = o.tree.dropped,
    expected' = if (o.status == "ok") nextExpected else expected,
    lastResult' = o.status
  }

  action insertKey(k: Key, payload: int): bool = {
    val sz = KEY_SIZE + payload
    apply(implInsert(tree, k, sz), expected.put(k, sz))
  }

  action updateKey(k: Key, payload: int): bool = {
    val sz = KEY_SIZE + payload
    apply(implUpdate(tree, k, sz), expected.put(k, sz))
  }

  action deleteKey(k: Key): bool =
    apply(implDelete(tree, k), expected.keys().exclude(Set(k)).mapBy(x => expected.get(x)))

  action step = {
    nondet k = KEYS.oneOf()
    nondet payload = PAYLOADS.oneOf()
    any {
      insertKey(k, payload),
      updateKey(k, payload),
      deleteKey(k)
    }
  }

  // ---------------------------------------------------------------------------
  // 木をたどるための補助
  // ---------------------------------------------------------------------------

  // ノードが受け持つキーの範囲 [lo, hi)。hasLo / hasHi が false の側は上限・下限なし。
  type Bound = { hasLo: bool, lo: Key, hasHi: bool, hi: Key }
  type Node = { id: int, depth: int, bound: Bound }

  pure val UNBOUNDED: Bound = { hasLo: false, lo: { tid: 0, pk: 0 }, hasHi: false, hi: { tid: 0, pk: 0 } }

  pure def childrenOf(p: Page): List[int] =
    if (p.leaf) List()
    else p.cells.foldl(List(), (acc, c) => acc.append(c.child)).append(p.right)

  // left-child 規約: Child_(i-1) は Key_i 未満、RightmostChild は最後のキー以上を受け持つ。
  pure def childNodes(p: Page, nd: Node): List[Node] =
    if (p.leaf) List()
    else range(0, p.cells.length() + 1).foldl(List(), (acc, i) => acc.append({
      id: childAt(p, i),
      depth: nd.depth + 1,
      bound: {
        hasLo: if (i == 0) nd.bound.hasLo else true,
        lo: if (i == 0) nd.bound.lo else p.cells[i - 1].key,
        hasHi: if (i < p.cells.length()) true else nd.bound.hasHi,
        hi: if (i < p.cells.length()) p.cells[i].key else nd.bound.hi
      }
    }))

  // ルートから幅優先でたどる。同じ深さのノードは左から右の順に並ぶ。
  pure def traverse(t: Tree): { nodes: List[Node], rest: List[Node] } =
    range(0, MAX_DEPTH).foldl(
      { nodes: List(), rest: List({ id: t.root, depth: 0, bound: UNBOUNDED }) },
      (acc, d) => {
        val nextLevel = acc.rest.foldl(List(), (nx, nd) => nx.concat(childNodes(t.pages.get(nd.id), nd)))
        { nodes: acc.nodes.concat(acc.rest), rest: nextLevel }
      }
    )

  val nodes: List[Node] = traverse(tree).nodes
  val leafNodes: List[Node] = nodes.select(nd => pages.get(nd.id).leaf)
  // S2 が成り立つとき、左から右の順に並んだ葉になる。
  val leafIds: List[int] = leafNodes.foldl(List(), (acc, nd) => acc.append(nd.id))
  val leafCells: List[Cell] = leafIds.foldl(List(), (acc, id) => acc.concat(pages.get(id).cells))

  // ---------------------------------------------------------------------------
  // 不変条件
  // ---------------------------------------------------------------------------

  // モデルのループ上限の中で木をたどりきれている。これが崩れたら MAX_DEPTH を増やす。
  val withinModelBounds: bool = traverse(tree).rest.length() == 0

  // S1: ルートから子ポインタをたどると、すべてのページにちょうど1回ずつ届く。
  val S1_isTree: bool = {
    val refs = pages.keys().fold(List(), (acc, id) => acc.concat(childrenOf(pages.get(id))))
    val reachable = nodes.foldl(Set(), (s, nd) => s.union(Set(nd.id)))
    and {
      listAll(refs, id => pages.keys().contains(id)),
      pages.keys().forall(id => refs.select(x => x == id).length() == (if (id == root) 0 else 1)),
      reachable == pages.keys()
    }
  }

  // S2: すべての葉が同じ深さにある。
  val S2_sameLeafDepth: bool =
    leafNodes.foldl(Set(), (s, nd) => s.union(Set(nd.depth))).size() == 1

  // S3: 内部ノードはセルを1つ以上持つ。子の数はセル数 + 1。
  val S3_internalHasCell: bool =
    pages.keys().forall(id => {
      val p = pages.get(id)
      p.leaf or p.cells.length() >= 1
    })

  // O1: 各ページの中でキーが厳密に昇順。
  val O1_sortedInPage: bool =
    pages.keys().forall(id => strictlySorted(pages.get(id).cells))

  // O2: 葉のキーは、ルートからの区切りキーで決まる範囲 [lo, hi) に入っている。
  // listAll を入れ子で呼ぶと、評価器が内側のラムダに外側の要素を渡してしまうので、foldl で書く。
  val O2_separators: bool =
    leafNodes.foldl(true, (okNode, nd) =>
      okNode and pages.get(nd.id).cells.foldl(true, (okCell, c) => and {
        okCell,
        not(nd.bound.hasLo) or not(keyLt(c.key, nd.bound.lo)),
        not(nd.bound.hasHi) or keyLt(c.key, nd.bound.hi)
      })
    )

  // O3: 木全体でキーが一意。
  val O3_uniqueKeys: bool =
    leafCells.foldl(Set(), (s, c) => s.union(Set(c.key))).size() == leafCells.length()

  // L1: 先頭の葉から次の葉へたどると、すべての葉を左から右の順に1回ずつ通り、NO_PAGE で終わる。
  val L1_leafChain: bool =
    listAll(range(0, leafIds.length()), i =>
      pages.get(leafIds[i]).right == (if (i + 1 < leafIds.length()) leafIds[i + 1] else NO_PAGE)
    )

  // C1: どのページもページサイズに収まっている。
  val C1_fitsInPage: bool =
    pages.keys().forall(id => usedBytes(pages.get(id)) <= USABLE)

  // 分割で消えたセルがない。D1 の原因を特定しやすくするために分けている。
  val noDroppedCells: bool = dropped.length() == 0

  // D1: 葉にあるキーと大きさの組が、ghost 変数と一致する。
  val D1_contents: bool = and {
    leafCells.length() == expected.keys().size(),
    listAll(leafCells, c =>
      if (expected.keys().contains(c.key)) expected.get(c.key) == c.size else false
    )
  }

  // D2: どのキーで Search しても、結果が ghost 変数と一致する。
  val D2_search: bool =
    KEYS.forall(k => {
      val r = implSearch(tree, k)
      if (expected.keys().contains(k)) r.found and r.size == expected.get(k)
      else not(r.found)
    })

  // D3: どの tableID で Scan しても、そのテーブルのキーを昇順に全部並べたものと一致する。
  val D3_scan: bool =
    TABLE_IDS.forall(tid => {
      val s = implScan(tree, tid)
      val want = expected.keys().filter(k => k.tid == tid)
      and {
        s.finished,
        strictlySorted(s.cells),
        s.cells.length() == want.size(),
        listAll(s.cells, c =>
          c.key.tid == tid and (if (expected.keys().contains(c.key)) expected.get(c.key) == c.size else false)
        )
      }
    })

  val structureInvariants: bool = and {
    withinModelBounds,
    S1_isTree,
    S2_sameLeafDepth,
    S3_internalHasCell,
    O1_sortedInPage,
    O2_separators,
    L1_leafChain,
    C1_fitsInPage
  }

  val contentInvariants: bool = and {
    O3_uniqueKeys,
    noDroppedCells,
    D1_contents,
    D2_search,
    D3_scan
  }

  val allInvariants: bool = structureInvariants and contentInvariants
}

// 現在の実装。セル数で半分に分け、セルの大きさの上限も重複キーの確認もない。
// 使える領域は 96 バイト。小さいセル（payload 5）はスロット込み 22 バイトで、4つまで入る。
module current {
  import btree(
    PAGE_SIZE = 120,
    TABLE_IDS = Set(1, 2),
    PKS = Set(1, 2, 3, 4, 5, 6),
    PAYLOADS = Set(5, 20, 50),
    SPLIT_BY_BYTES = false,
    LIMIT_CELL_SIZE = false,
    CHECK_DUPLICATE = false,
    COMPACT_BEFORE_SPLIT = false
  ).*

  // 22 バイトのセルが4つ入った葉に 67 バイトのセルを足すと、セル数で分けた右側が
  // 22 + 22 + 67 = 111 バイトになり、最後のセルが入らずに消える。
  run countSplitDropsCellTest =
    init
      .then(insertKey({ tid: 1, pk: 1 }, 5))
      .then(insertKey({ tid: 1, pk: 2 }, 5))
      .then(insertKey({ tid: 1, pk: 3 }, 5))
      .then(insertKey({ tid: 1, pk: 4 }, 5))
      .then(insertKey({ tid: 1, pk: 5 }, 50))
      .expect(and {
        lastResult == "ok",
        dropped.length() == 1,
        not(D1_contents)
      })

  // 重複キーの確認がないので、同じキーのセルが2つできる。
  run duplicateKeyIsStoredTwiceTest =
    init
      .then(insertKey({ tid: 1, pk: 1 }, 5))
      .then(insertKey({ tid: 1, pk: 1 }, 20))
      .expect(and {
        lastResult == "ok",
        not(O3_uniqueKeys)
      })
}

// 修正後の設計。バイト数で分け、セルの大きさに上限を設け、重複キーはエラーにする。
// セル1つの上限はスロット込み 48 バイトなので、payload 50（67 バイト）はエラーになる。
module fixed {
  import btree(
    PAGE_SIZE = 120,
    TABLE_IDS = Set(1, 2),
    PKS = Set(1, 2, 3, 4, 5, 6),
    PAYLOADS = Set(5, 20, 30, 50),
    SPLIT_BY_BYTES = true,
    LIMIT_CELL_SIZE = true,
    CHECK_DUPLICATE = true,
    COMPACT_BEFORE_SPLIT = true
  ).*

  // 同じキーを何度 UPDATE しても、論理削除済みのバイトは詰め直されるので、分割は起きない。
  run repeatedUpdateDoesNotSplitTest =
    init
      .then(insertKey({ tid: 2, pk: 4 }, 30))
      .then(updateKey({ tid: 2, pk: 4 }, 30))
      .then(updateKey({ tid: 2, pk: 4 }, 30))
      .then(updateKey({ tid: 2, pk: 4 }, 30))
      .expect(and {
        lastResult == "ok",
        root == 0,
        pages.keys().size() == 1,
        allInvariants
      })

  run tooLargeCellIsRejectedTest =
    init
      .then(insertKey({ tid: 1, pk: 1 }, 50))
      .expect(and {
        lastResult == "tooLarge",
        expected.keys().size() == 0,
        allInvariants
      })

  run duplicateKeyIsRejectedTest =
    init
      .then(insertKey({ tid: 1, pk: 1 }, 5))
      .then(insertKey({ tid: 1, pk: 1 }, 20))
      .expect(and {
        lastResult == "duplicate",
        expected.get({ tid: 1, pk: 1 }) == KEY_SIZE + 5,
        allInvariants
      })

  // 22 × 4 + 47 を分けると、セル数なら左 2 / 右 3（44 / 91 バイト）、
  // バイト数なら左 3 / 右 2（66 / 69 バイト）になる。
  run byteSplitBalancesTest =
    init
      .then(insertKey({ tid: 1, pk: 1 }, 5))
      .then(insertKey({ tid: 1, pk: 2 }, 5))
      .then(insertKey({ tid: 1, pk: 3 }, 5))
      .then(insertKey({ tid: 1, pk: 4 }, 5))
      .then(insertKey({ tid: 1, pk: 5 }, 30))
      .expect(and {
        lastResult == "ok",
        pages.get(0).cells.length() == 3,
        pages.get(1).cells.length() == 2,
        allInvariants
      })
}
