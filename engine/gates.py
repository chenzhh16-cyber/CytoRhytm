"""Gate membership is always expressed in the source sample's row space."""
import base64
from functools import lru_cache
import numpy as np

from .analysis import Prepared, fields, number, _transform
from .fcs import AnalysisError
from .cache import Masks, Population, config_key
from . import polygon


def _point(point):
    if not isinstance(point, list) or len(point) != 2:
        raise AnalysisError("坐标需要两个数值")
    return tuple(number(v, "坐标") for v in point)


def _polygon(x, y, points):
    if not isinstance(points, list) or len(points) < 3:
        raise AnalysisError("多边形至少需要三个顶点")
    vertices = [_point(p) for p in points]
    coordinates = np.asarray(vertices)
    if np.linalg.matrix_rank(coordinates - coordinates[0]) < 2:
        raise AnalysisError("多边形顶点不能全部共线")
    accelerated = polygon.contains(x, y, coordinates)
    if accelerated is not None:
        return accelerated
    # Keep the portable scan contiguous even with strided FCS columns.
    x, y = np.ascontiguousarray(x), np.ascontiguousarray(y)
    inside = np.zeros(x.shape, dtype=bool)
    boundary = np.zeros_like(inside)
    for i, (x1, y1) in enumerate(vertices):
        x0, y0 = vertices[i - 1]
        # Half-open crossings count shared vertices only once. Include exact edges.
        cross = (x - x0) * (y1 - y0) - (y - y0) * (x1 - x0)
        boundary |= ((cross == 0) & (x >= min(x0, x1)) & (x <= max(x0, x1))
                     & (y >= min(y0, y1)) & (y <= max(y0, y1)))
        inside ^= ((y0 > y) != (y1 > y)) & ((cross < 0) if y1 > y0 else (cross > 0))
    return inside | boundary


@lru_cache(maxsize=64)
def _grid_table(vertices, left, bottom, width, height):
    # Only integer lattice points can occur. The extra false border is the
    # lookup destination for events outside the polygon's bounding box.
    y, x = np.indices((height, width), dtype=float)
    inside = _polygon(x + left, y + bottom, [list(p) for p in vertices])
    return np.pad(inside, 1)


def _grid_polygon(rule, x, y):
    """Reconstruct the saved WSP lattice, not the graph's screen pixels."""
    grid = rule["wspGrid"]
    fields(grid, {"resolution","linear"}, "WSP grid", ["resolution","linear"])
    n = grid["resolution"]
    if type(n) is not int or not 1 <= n <= 65536:
        raise AnalysisError("Invalid WSP gate resolution")
    fields(grid["linear"], {rule["x"],rule["y"]}, "WSP linear axes")
    points = rule["vertices"]
    if not isinstance(points,list) or len(points) < 3:
        raise AnalysisError("Invalid WSP polygon")
    vertices = np.array([_point(p) for p in points])
    columns = []
    for j,(name,values) in enumerate(((rule["x"],x),(rule["y"],y))):
        transform = rule.get("axis_transforms",{}).get(name,{})
        if name in grid["linear"] and transform.get("kind") == "identity":
            lo,hi = _point(grid["linear"][name])
            if hi <= lo:
                raise AnalysisError("Invalid WSP linear range")
            # Half steps go to the higher channel, including exact .5 values.
            offset,span,shift = lo,hi-lo,0.5
        elif transform.get("kind") == "wsp" and transform["key"].startswith("wsp:logicle:"):
            offset,span,shift = 0.,1.,0.
        else:
            raise AnalysisError("WSP grid transform mismatch")
        vertices[:,j] = np.floor((vertices[:,j]-offset)*n/span+shift)
        columns.append(np.floor((values-offset)*n/span+shift))
    # Use exactly the same edge test once per cell for small, dense WSP grids.
    # Never allocate a resolution² bitmap for arbitrary workspace coordinates.
    if len(vertices) <= 512 and np.max(np.abs(vertices)) <= 2**24:
        left, bottom = map(int, vertices.min(axis=0))
        right, top = map(int, vertices.max(axis=0))
        width, height = right - left + 1, top - bottom + 1
        if width * height <= min(len(x), 131072):
            table = _grid_table(tuple(map(tuple, vertices.tolist())), left, bottom, width, height)
            ix = np.clip(columns[0] - left + 1, 0, width + 1).astype(np.intp)
            iy = np.clip(columns[1] - bottom + 1, 0, height + 1).astype(np.intp)
            return table[iy, ix]
    return _polygon(*columns,vertices.tolist())


def _time_rectangle(rule, x, y, clock):
    # Compatibility inferred from paired 10.6/10.8/10.10 workspaces. Compare
    # single-precision timestamps to the XML bounds. At the first displayed
    # channel include acquisition start, leaving interior cutoffs continuous.
    bounds = list(rule["bounds"])
    cols = [x,y]
    for j,axis in enumerate(("x","y")):
        if j*2 >= len(bounds) or rule[axis].casefold() != "time" or cols[j] is None or not len(cols[j]):
            continue
        cols[j] = cols[j].astype(np.float32).astype(float)
        if clock and "minimum" in clock:
            lo,hi = clock["minimum"],clock["maximum"]
            half_bin = (hi-lo) / (2*256)
            start = float(np.min(cols[j]))
            lower = number(bounds[2*j],"Time")
            if 0 <= lower-lo < half_bin and abs(start-lo) < half_bin:
                bounds[2*j] = min(lower,start)
    return dict(rule,bounds=bounds), *cols


def _inside(rule, x, y, clock=None):
    kind = rule["kind"]
    common = {"id", "parent", "kind", "x", "y", "axis_transforms"}
    if kind in ("rectangle","rangeX") and "wspTimeEdge" in rule:
        common.add("wspTimeEdge")
        if clock and rule["wspTimeEdge"] is True and isinstance(rule.get("bounds"),list):
            rule,x,y = _time_rectangle(rule,x,y,clock)
    if kind == "rectangle":
        fields(rule, common | {"bounds", "upper_inclusive"}, kind, ["bounds"])
        if not isinstance(rule["bounds"], list) or len(rule["bounds"]) != 4:
            raise AnalysisError("矩形需要 [xmin, xmax, ymin, ymax]")
        x0, x1, y0, y1 = (number(v, "边界") for v in rule["bounds"])
        inclusive = rule.get("upper_inclusive", True)
        if x0 >= x1 or y0 >= y1 or not isinstance(inclusive, bool):
            raise AnalysisError("矩形边界无效")
        upper = np.less_equal if inclusive else np.less
        return (x >= x0) & upper(x, x1) & (y >= y0) & upper(y, y1)
    if kind == "ellipse":
        fields(rule, common | {"bounds"}, kind, ["bounds"])
        if not isinstance(rule["bounds"], list) or len(rule["bounds"]) != 4:
            raise AnalysisError("椭圆需要 [xmin, xmax, ymin, ymax]")
        x0, x1, y0, y1 = (number(v, "边界") for v in rule["bounds"])
        if x0 >= x1 or y0 >= y1:
            raise AnalysisError("椭圆边界无效")
        u = 2 * (x - x0) / (x1 - x0) - 1
        v = 2 * (y - y0) / (y1 - y0) - 1
        return u * u + v * v <= 1
    if kind in ("rangeX", "rangeY"):
        fields(rule, common | {"bounds"}, kind, ["bounds"])
        lo, hi = _point(rule["bounds"])
        if lo >= hi:
            raise AnalysisError("区间边界无效")
        values = x if kind == "rangeX" else y
        return (values >= lo) & (values <= hi)
    if kind in ("polygon", "lasso"):
        if kind == "polygon" and "wspGrid" in rule:
            fields(rule, common | {"vertices","wspGrid"}, kind, ["vertices"])
            return _grid_polygon(rule,x,y)
        fields(rule, common | {"vertices"}, kind, ["vertices"])
        return _polygon(x, y, rule["vertices"])
    if kind == "quadrant":
        fields(rule, common | {"region", "cuts"}, kind, ["region", "cuts"])
        cx, cy = _point(rule["cuts"])
        region = rule["region"]
        if region not in ("Q1", "Q2", "Q3", "Q4"):
            raise AnalysisError("象限范围为 Q1 至 Q4")
        return ((x >= cx) if region in ("Q2", "Q3") else (x < cx)) & (
            (y >= cy) if region in ("Q1", "Q2") else (y < cy))
    raise AnalysisError(f"未知的门类型 {kind}")


def gate_column(prepared, name, transform, *, rows=slice(None)):
    """An explicit gate transform starts from the compensated, untransformed column."""
    i = prepared.sample.detectors.index(name)
    if transform is None:
        return prepared.values[rows, i], None
    col = prepared.corrected[rows, i]
    if transform == {"kind": "log10"}:
        valid = col > 0
        return np.log10(col, where=valid, out=np.zeros_like(col, dtype=float)), valid
    if transform == {"kind": "identity"}:
        return col, None
    result = _transform(col, transform)
    if not np.isfinite(result).all():
        raise AnalysisError(f"{name} 变换产生非有限数值")
    return result, None


def populations(prepared: Prepared, gates, *, column=None, subset=None, exclusion=None, packed=False,
                previous=None, snapshot=None, axis_pool=None, focused_rows=None):
    if not isinstance(gates, list):
        raise AnalysisError("gates 需要按父门在前排列的数组")
    channels = prepared.sample.detectors
    from .cleaning import retained
    if packed:
        masks = Masks(len(prepared.values))
        root = previous.records["All"] if previous is not None else snapshot.get("All") if snapshot else None
        if root is None:
            masks.add("All", retained(prepared, exclusion))
        else:
            masks.records["All"] = root
    else:
        masks = {"All": retained(prepared, exclusion)}
    absent = set()

    @lru_cache(maxsize=4)
    def parent_rows(parent):
        if packed and masks.records[parent].count >= .75 * masks.n:
            return None
        if packed and focused_rows is not None and focused_rows[0] is masks.records[parent].token:
            return focused_rows[1]
        mask = masks[parent]
        return np.flatnonzero(mask) if packed or np.count_nonzero(mask) < .75 * len(mask) else None

    # Scoped arrays live for this evaluation only. Share them across siblings,
    # including quadrants, but never key the full-column cache by a row subset.
    scoped = {}
    def load(axis, transform, rows):
        # NumPy error state is thread-local.
        with np.errstate(over="raise", invalid="raise"):
            if rows is None:
                return column(axis, transform) if column else gate_column(prepared, axis, transform)
            cached = subset(axis, transform, rows) if subset else None
            return cached if cached is not None else gate_column(prepared, axis, transform, rows=rows)

    def pair(axes, transforms, parent, rows, kind):
        # Only the tube owner mutates scoped and masks. A spare worker may
        # transform the second independent axis while we compute the first.
        args = [(a, transforms.get(a), rows) for a in axes]
        keys = [(parent, a, config_key(t)) for a, t, _ in args] if rows is not None else [None, None]
        future = None
        if (axis_pool is not None and (rows is None or len(rows) >= 4096)
                and all(k not in scoped for k in keys)
                and all(isinstance(t, dict) and t.get("kind") in ("logicle", "wsp") for _, t, _ in args)):
            future = axis_pool.submit(load, *args[1])
        for j, key in enumerate(keys):
            # Desktop range gates leave the unused axis untransformed. Still
            # evaluate any explicit transform supplied by an imported plan.
            if args[j][1] is None and kind == ("rangeY", "rangeX")[j]:
                yield None, None
                continue
            if key in scoped:
                yield scoped[key]
                continue
            result = future.result() if j and future is not None else load(*args[j])
            if key is not None:
                if len(scoped) >= 8:
                    scoped.pop(next(iter(scoped)))
                scoped[key] = result
            yield result

    for rule in gates:
        if not isinstance(rule, dict) or not all(isinstance(rule.get(k), str)
                                                 for k in ("id", "kind", "x", "y")):
            raise AnalysisError("门定义需要 id、kind、x 和 y")
        name = rule["id"]
        parent = rule.get("parent", "All")
        if (not name.strip() or name != name.strip() or name.startswith(("=", "+", "-", "@"))
                or name.casefold() in {k.casefold() for k in (*masks, "sample_id", "row_index")}):
            raise AnalysisError(f"门 ID 无效或重复 {name!r}")
        if name in absent:
            raise AnalysisError("重复的群体名称")
        if isinstance(parent, str) and parent in absent:
            absent.add(name)
            continue
        if not isinstance(parent, str) or parent not in masks:
            raise AnalysisError(f"{name} 的父门 {parent} 未定义")
        axes = (rule["x"], rule["y"])
        if axes[0] == axes[1] or any(a not in channels for a in axes):
            raise AnalysisError(f"{name} 的通道无效 {axes}")
        if packed:
            key = masks.reuse(name, parent, rule, previous)
            if name in masks:
                continue
            if snapshot is not None:
                record = snapshot.get(name)
                if record is not None:
                    masks.records[name] = masks.by_rule[key] = record
                    continue
        if rule["kind"] == "membership":
            # A frozen set can be absent from a tube, e.g. one appended after the fit.
            # Never count such a set (or its descendants) as an observed zero.
            fields(rule, {"id","kind","parent","x","y","axis_transforms","members","origin"},
                   "membership", ["members"])
            if not isinstance(rule["members"], dict):
                raise AnalysisError("Invalid population members")
            sha = prepared.sample.fingerprint
            if sha not in rule["members"]:
                absent.add(name)
                continue
            n = len(prepared.corrected)
            try:
                payload = base64.b64decode(rule["members"][sha], validate=True)
            except (ValueError,TypeError) as exc:
                raise AnalysisError("Invalid population membership") from exc
            if len(payload) != (n+7)//8 or n%8 and payload[-1] >> (n%8):
                raise AnalysisError("Invalid population length")
            bits = np.frombuffer(payload, dtype=np.uint8)
            if packed:
                # Both masks already have matching little-endian row order and
                # zero padding. Intersect before counting, without an N-row copy.
                selected = bits & masks.records[parent].bits
                selected.setflags(write=False)
                record = Population(selected, int(np.bitwise_count(selected).sum()))
                masks.records[name] = masks.by_rule[key] = record
            else:
                flags = np.unpackbits(bits, bitorder="little", count=n).view(bool)
                masks[name] = masks[parent] & flags
            continue
        transforms = rule.get("axis_transforms", {})
        fields(transforms, axes, "门坐标变换")
        try:
            with np.errstate(over="raise", invalid="raise"):
                # The WSP acquisition-start correction needs the entire tube.
                rows = parent_rows(parent) if parent != "All" and not rule.get("wspTimeEdge") else None
                (x, vx), (y, vy) = pair(axes, transforms, parent, rows, rule["kind"])
                inside = _inside(rule, x, y, prepared.time_axis)
                if vx is not None and rule["kind"] != "rangeY":
                    inside &= vx
                if vy is not None and rule["kind"] != "rangeX":
                    inside &= vy
                if packed:
                    if rows is not None:
                        full = np.zeros(masks.n, dtype=bool)
                        full[rows] = inside
                        inside = full
                    masks.add(name, inside, parent, key)
                elif rows is None:
                    masks[name] = masks[parent] & inside
                else:
                    masks[name] = np.zeros_like(masks[parent])
                    masks[name][rows] = inside
        except (ValueError, FloatingPointError, OverflowError) as exc:
            raise AnalysisError(f"门 {name} 无法计算，{exc}") from exc
    return masks


def statistics(masks, gates):
    parents = {g["id"]: g.get("parent", "All") for g in gates}
    counts = ({k:r.count for k,r in masks.records.items()} if isinstance(masks, Masks)
              else {k: int(v.sum()) for k, v in masks.items()})
    for name, count in counts.items():
        parent = parents.get(name)
        total = counts[parent or "All"]
        yield {"gate_id": name, "parent_id": parent, "count": count, "parent_count": total,
               "pct_parent": 100 * count / total if total else None,
               "pct_all": 100 * count / counts["All"] if counts["All"] else None}
