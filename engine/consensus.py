"""FlowSOM node consensus, compatible with R 4.x and ConsensusClusterPlus."""
import numpy as np
from scipy.cluster.hierarchy import linkage
from scipy.spatial.distance import pdist, squareform


class RRandom:
    """Local MT19937 stream with R's set.seed and rejection sample.int."""
    def __init__(self, seed):
        state = []
        for i in range(51 + 624):
            seed = (69069 * seed + 1) & 0xffffffff
            if i >= 51:
                state.append(seed)
        self.rng = np.random.RandomState(0)
        self.rng.set_state(("MT19937", np.array(state, dtype=np.uint32), 624, 0, 0))
        self.words = np.empty(0, dtype=np.uint32)
        self.index = 0

    def _draw(self, size):
        return self.rng.randint(0, 2**32, size, dtype=np.uint32)

    def rows(self, n, size):
        # Consume any unused words from the initialization sample first.
        remain = self.words[self.index:self.index+size]
        self.index += len(remain)
        words = self._draw(size-len(remain))
        if len(remain):
            words = np.concatenate((remain, words))
        return (words * (n / 2**32)).astype(np.intp)

    def sample(self, n, size):
        # Partial shuffle with sparse swaps, even for multi-million-row inputs.
        swaps = {}
        result = np.empty(size, dtype=np.intp)
        for i in range(size):
            left = n-i
            bits = (left-1).bit_length()
            while True:
                pick = 0
                for _ in range(bits//16 + 1):
                    if self.index == len(self.words):
                        self.words = self._draw(4096)
                        self.index = 0
                    pick = (pick << 16) | (int(self.words[self.index]) >> 16)
                    self.index += 1
                pick &= (1 << bits)-1
                if pick < left:
                    break
            result[i] = swaps.get(pick, pick)
            swaps[pick] = swaps.get(left-1, left-1)
        return result


def _cut(distances, k):
    """Cut by merge count, including when several merges have equal heights."""
    n = len(distances)
    tree = linkage(squareform(distances, checks=False), method="average")
    labels = np.arange(2*n-1)
    for i in range(n-k-1, -1, -1):
        a, b = tree[i, :2]
        labels[int(a)] = labels[int(b)] = labels[n+i]
    return labels[:n]


def _average(distances, k):
    # Consensus introduces many ties. Like hclust, keep the lower slot on
    # merge and prefer the first closest pair in original node order.
    n = len(distances)
    labels = np.arange(n)
    counts = np.ones(n, dtype=int)
    np.fill_diagonal(distances, np.inf)
    for _ in range(n-k):
        a, b = divmod(int(distances.argmin()), n)
        row = (counts[a]*distances[a] + counts[b]*distances[b]) / (counts[a]+counts[b])
        distances[a] = distances[:, a] = row
        distances[b] = distances[:, b] = np.inf
        counts[a] += counts[b]
        labels[labels == b] = a
    return np.unique(labels, return_inverse=True)[1]


def consensus(codes, k, seed, progress=None):
    n = len(codes)
    reps = 100
    # For tiny grids R cannot cut a subsample with fewer than K nodes.
    # In that case use the complete grid rather than generating an empty
    # co-membership signal from K singleton clusters on every iteration.
    size = int(n*.9)
    if k > size:
        size = n
    rng = RRandom(seed)
    distances = squareform(pdist(codes))
    # SciPy and hclust break ties differently. Fall back to ordered merges
    # on grids with repeated pair distances (e.g. duplicate prototypes).
    pairs = distances[np.triu_indices(n, 1)]
    cut = _average if np.unique(pairs).size != pairs.size else _cut
    together = np.zeros((n, n), dtype=np.uint16)
    observed = np.zeros_like(together)
    if progress:
        progress("meta", 0, reps)
    for iteration in range(reps):
        nodes = np.sort(rng.sample(n, size))
        block = np.ix_(nodes, nodes)
        sub = distances[block]
        groups = cut(sub, k)
        observed[block] += 1
        together[block] += groups[:, None] == groups
        if progress and iteration+1 < reps:
            progress("meta", iteration+1, reps)
    fractions = np.divide(together, observed, out=np.zeros_like(distances), where=observed != 0)
    labels = _average(1-fractions, k)
    if progress:
        progress("meta", reps, reps)
    return labels
