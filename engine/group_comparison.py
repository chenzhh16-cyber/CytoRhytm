"""Inference on biological replicates only. No access to events or project files."""
from itertools import combinations
import warnings

import numpy as np
from scipy import stats


def _summary(x):
    n = len(x)
    if not n:
        return dict(n=0)
    q1, median, q3 = np.quantile(x, [.25, .5, .75])
    iqr = q3 - q1
    inside = x[(x >= q1 - 1.5 * iqr) & (x <= q3 + 1.5 * iqr)]
    mean = x.mean()
    item = dict(n=n, mean=mean, median=median, q1=q1, q3=q3,
                lower=inside.min(), upper=inside.max())
    if n >= 2:
        sd = x.std(ddof=1)
        sem = sd / np.sqrt(n)
        margin = stats.t.ppf(.975, n - 1) * sem
        item.update(sd=sd, sem=sem, low=mean - margin, high=mean + margin)
    return item


def _repeated(groups):
    # One within-subject factor. Rows are conditions, columns are matched IDs.
    x = np.stack(groups)
    k, n = x.shape
    means = x.mean(axis=1, keepdims=True)
    residual = x - means
    error = np.sum((residual - residual.mean(axis=0)) ** 2)
    df1, df2 = k - 1, (k - 1) * (n - 1)
    if error == 0:
        return np.nan, np.nan
    f = (n * np.sum((means - x.mean()) ** 2) / df1) / (error / df2)
    return f, stats.f.sf(f, df1, df2)


def _test(groups, paired, rank, pair=None):
    multi = pair is None
    if multi:
        method = (("friedman" if paired else "kruskal") if rank else
                  ("repeated" if paired else "welchANOVA"))
        row = dict(method=method)
    else:
        method = (("wilcoxon" if paired else "mannWhitney") if rank else
                  ("pairedT" if paired else "welchT"))
        row = dict(method=method, left=pair[0], right=pair[1])
    if min(map(len, groups)) < 2:
        return dict(row, issue="small")
    with np.errstate(all="ignore"), warnings.catch_warnings():
        warnings.simplefilter("ignore", RuntimeWarning)
        if multi:
            if method == "friedman":
                result = stats.friedmanchisquare(*groups)
            elif method == "kruskal":
                if np.ptp(np.concatenate(groups)) == 0:
                    return dict(row, issue="constant")
                result = stats.kruskal(*groups)
            elif method == "repeated":
                result = _repeated(groups)
            else:
                result = stats.f_oneway(*groups, equal_var=False)
        else:
            a, b = groups
            if method == "wilcoxon":
                d = a - b
                d = d[d != 0]
                row["nonzero"] = len(d)
                if not len(d):
                    return dict(row, issue="constant")
                result = stats.wilcoxon(d, alternative="two-sided", method="auto")
            elif method == "mannWhitney":
                # Bound the memory cost of exact inference for very unbalanced groups.
                mode = "asymptotic" if max(len(a), len(b)) > 500 else "auto"
                result = stats.mannwhitneyu(a, b, alternative="two-sided", method=mode)
            elif method == "pairedT":
                result = stats.ttest_rel(a, b)
            else:
                result = stats.ttest_ind(a, b, equal_var=False)
        statistic, p = result
        if not np.isfinite(statistic) or not np.isfinite(p):
            return dict(row, issue="constant")
        return dict(row, statistic=float(statistic), p=float(p))


def compare(request):
    groups = [np.asarray(g, dtype=float) for g in request["groups"]]
    paired, rank = request["paired"], request["rank"]
    if not groups or any(x.ndim != 1 or not np.isfinite(x).all() for x in groups):
        raise ValueError("Invalid replicate values")
    if paired and len(set(map(len, groups))) != 1:
        raise ValueError("Unmatched biological replicates")
    summaries = [_summary(g) for g in groups]
    tests = []
    if len(groups) > 2:
        tests.append(_test(groups, paired, rank))
    pairs = [_test([groups[i], groups[j]], paired, rank, (i, j))
             for i, j in combinations(range(len(groups)), 2)]
    # Holm family includes every planned pair, even when a test is undefined.
    if len(pairs) > 1:
        previous = 0.
        for i, row in enumerate(sorted(pairs, key=lambda r: r.get("p", 1.))):
            if "p" in row:
                previous = max(previous, min(1., row["p"] * (len(pairs) - i)))
                row["adjusted"] = previous
    return dict(summaries=summaries, tests=tests + pairs)
