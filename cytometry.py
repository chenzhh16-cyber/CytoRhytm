"""Simulated cytometry events and sample-independent gate definitions."""
from dataclasses import asdict, dataclass
import json
from pathlib import Path
from tempfile import NamedTemporaryFile

import numpy as np
import pandas as pd

SAMPLES = ("PBMC-01", "PBMC-02", "PBMC-03", "PBMC-04")
SAMPLE_GROUPS = dict(zip(SAMPLES, ("Control", "Control", "Treated", "Treated")))
GROUPS = ("Control", "Treated")
TOTALS = dict(zip(SAMPLES, (12500, 15000, 10000, 13500)))
GATES = ("All", "Cells", "Singlets", "Live")
CHANNELS = {"CD4": "FITC-A", "CD8": "PE-A", "CD3": "APC-A", "CD19": "BV421-A",
            "FSC-A": "", "SSC-A": ""}
QUADS = ("Q1", "Q2", "Q3", "Q4")
GATE_FILE = Path(__file__).parent / ".cytorhytm" / "demo-gates.json"


def demo_events(sample: str) -> pd.DataFrame:
    """Channel values stored in log10 units. Depth encodes simulated basal gates."""
    index = SAMPLES.index(sample)
    rng = np.random.default_rng(1729 + index)
    n = TOTALS[sample]
    depth = rng.choice(4, n, p=[.104, .056, .072, .768])
    weights = ([.43, .27, .025, .16, .115], [.46, .24, .04, .14, .12],
               [.29, .45, .03, .12, .11], [.32, .41, .04, .12, .11])[index]
    group = rng.choice(5, n, p=weights)
    positive = np.array([[1, 0, 1, 0], [0, 1, 1, 0], [1, 1, 1, 0],
                         [0, 0, 0, 1], [0, 0, 0, 0]])[group]
    positive[depth == 0] = 0
    centers = np.where(positive, [3.69, 3.80, 3.51, 3.63], [1.29, 1.18, 1.36, 1.17])
    spread = np.where(positive, .34, .39) + (depth < 3)[:, None] * .12
    signal = centers + rng.normal(0, spread) + rng.normal(0, .18, (n, 1))
    events = pd.DataFrame(signal.clip(0, 5), columns=list(CHANNELS)[:4])
    size = rng.normal(0, 1, n)
    fsc = 45000 + 8200 * size + (group == 4)*16000 + (depth == 1)*24000
    ssc = 25000 + 5200 * size + rng.normal(0, 5200, n) + (group == 4)*25000
    for channel, values in (("FSC-A", fsc), ("SSC-A", ssc)):
        events[channel] = np.log10(np.clip(np.where(depth == 0, values * .18, values), 1, 1e5))
    events["depth"] = depth
    return events


def values(data, channel, scale):
    series = data[channel].to_numpy()
    return series if scale == "Log" else 10.0 ** series


def quadrants(x, y, cut_x, cut_y):
    """Clockwise from upper left. Threshold ties count as positive."""
    xp, yp = x >= cut_x, y >= cut_y
    return dict(zip(QUADS, (~xp & yp, xp & yp, xp & ~yp, ~xp & ~yp)))


def polygon_mask(x, y, xs, ys):
    """Even-odd crossing test in the display coordinates used when drawing."""
    inside = np.zeros(len(x), dtype=bool)
    for i in range(len(xs)):
        x0, x1, y0, y1 = xs[i-1], xs[i], ys[i-1], ys[i]
        if y1 != y0:
            inside ^= ((y0 > y) != (y1 > y)) & (x < x0 + (y-y0)*(x1-x0)/(y1-y0))
    return inside


@dataclass(frozen=True)
class Rule:
    x: str
    y: str
    sx: str
    sy: str
    kind: str
    bounds: list

    def mask(self, data):
        x, y = values(data, self.x, self.sx), values(data, self.y, self.sy)
        if self.kind in QUADS:
            return quadrants(x, y, *self.bounds)[self.kind]
        selected = np.zeros(len(data), dtype=bool)
        for xs, ys in self.bounds:
            if self.kind == "box":
                selected |= (x >= min(xs)) & (x <= max(xs)) & (y >= min(ys)) & (y <= max(ys))
            else:
                selected |= polygon_mask(x, y, xs, ys)
        return selected


def selection_rule(axes, kind, selection):
    minimum = 2 if kind == "box" else 3
    regions = []
    for region in selection.get(kind, []):
        xs, ys = region["x"], region["y"]
        if len(xs) == len(ys) and len(xs) >= minimum and np.isfinite([xs, ys]).all():
            regions.append([list(xs), list(ys)])
    return Rule(*axes, kind, regions) if regions else None


@dataclass(frozen=True)
class Gate:
    name: str
    parent: str
    rule: Rule


def load_gates(path=GATE_FILE):
    if not path.exists():
        return []
    gates = []
    known = set(GATES)
    for item in json.loads(path.read_text(encoding="utf-8")):
        rule = Rule(**item["rule"])
        if (item["parent"] not in known or item["name"] in known or
                rule.x not in CHANNELS or rule.y not in CHANNELS or
                rule.kind not in (*QUADS, "box", "lasso")):
            raise ValueError("无效的门定义")
        gates.append(Gate(item["name"], item["parent"], rule))
        known.add(item["name"])
    return gates


def store_gates(gates, path=GATE_FILE):
    path.parent.mkdir(exist_ok=True)
    payload = json.dumps([asdict(g) for g in gates], ensure_ascii=False, indent=2)
    with NamedTemporaryFile("w", dir=path.parent, encoding="utf-8", delete=False) as tmp:
        tmp.write(payload)
    Path(tmp.name).replace(path)


def remove_branch(gates, name):
    if name in GATES:
        raise ValueError("不能删除预设门")
    removed = {name}
    for gate in gates:
        if gate.parent in removed:
            removed.add(gate.name)
    return [g for g in gates if g.name not in removed]


def hierarchy(gates):
    """Preorder traversal; stored rules are always parent-first."""
    parents = dict(zip(GATES, (None, *GATES[:-1])))
    parents.update({g.name: g.parent for g in gates})
    pending = [("All", 0)]
    while pending:
        name, level = pending.pop()
        yield name, parents[name], level
        pending.extend((k, level+1) for k, p in reversed(parents.items()) if p == name)


def populations(events, gates):
    groups = {name: events[events.depth >= level] for level, name in enumerate(GATES)}
    for g in gates:
        parent = groups[g.parent]
        groups[g.name] = parent.loc[g.rule.mask(parent)]
    return groups


def gate_stats(groups, gates):
    rows = []
    for name, parent, depth in hierarchy(gates):
        count = len(groups[name])
        total = len(groups[parent or "All"])
        rows.append((name, parent, depth, count, 100*count/total if total else np.nan,
                     100*count/len(groups["All"])))
    return pd.DataFrame(rows, columns=["门", "父门", "层级", "事件数", "占父门 (%)", "占全部 (%)"]).set_index("门")


def compare(cohorts, name, channel):
    rows = []
    for sample, (groups, stats) in cohorts.items():
        row = stats.loc[name]
        signal = values(groups[name], channel, "Linear")
        rows.append((SAMPLE_GROUPS[sample], sample, name, row["事件数"], row["占父门 (%)"],
                     row["占全部 (%)"], float(np.median(signal)) if len(signal) else np.nan))
    return pd.DataFrame(rows, columns=["组别", "样本", "门", "事件数", "占父门 (%)", "占全部 (%)",
                                       f"{channel} 中位数"])
