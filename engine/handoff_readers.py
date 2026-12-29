"""Standalone files bundled with R / Python exports, also in the frozen worker."""

PYTHON = r'''"""Run with Python 3 to verify the export. Only read_bundle() needs pandas."""
import csv
import gzip
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parent


def iter_events(folder=ROOT):
    """Stream CSV rows as strings. An empty field means no value was assigned."""
    with gzip.open(Path(folder) / "events.csv.gz", "rt", encoding="utf-8-sig", newline="") as f:
        yield from csv.DictReader(f)


def read_bundle(folder=ROOT):
    """Load the five tables in memory. Keep literal NA and leading zeros in names."""
    import pandas as pd

    folder = Path(folder)
    tables = {}
    for name, numeric in {
        "samples": ("acquired", "retained"),
        "channels": ("panel_column", "source_column"),
        "statistics": ("count", "parent_count", "pct_parent", "pct_all"),
        "cluster_counts": ("count", "parent_count"),
    }.items():
        table = pd.read_csv(folder / (name + ".csv"), dtype=str, keep_default_na=False)
        for col in numeric:
            table[col] = pd.to_numeric(table[col])
        tables[name] = table
    path = folder / "events.csv.gz"
    flags = {c: "Int8" for c in pd.read_csv(path, nrows=0) if c == "All" or c.startswith("gate:")}
    tables["events"] = pd.read_csv(path, keep_default_na=False, na_values=[""],
        dtype=dict(flags, sample_id="string", row_index="int64", cluster="string",
                   umap_1="float64", umap_2="float64"))
    return tables


def verify(folder=ROOT):
    def rows(name):
        with (Path(folder) / name).open(encoding="utf-8-sig", newline="") as f:
            return list(csv.DictReader(f))

    samples = rows("samples.csv")
    ids = {s["sample_id"] for s in samples}
    if len(ids) != len(samples) or "" in ids:
        raise ValueError("Duplicate or empty sample ID")
    acquired, retained, labels, totals = Counter(), Counter(), Counter(), Counter()
    for e in iter_events(folder):
        sid = e["sample_id"]
        if sid not in ids or int(e["row_index"]) != acquired[sid] or e["All"] not in ("0", "1"):
            raise ValueError(f"Invalid or out-of-order event in {sid}, row {e['row_index']}")
        acquired[sid] += 1
        retained[sid] += int(e["All"])
        if e["cluster"]:
            if e["All"] != "1":
                raise ValueError(f"Excluded event with cluster label in {sid}")
            labels[sid, e["cluster"]] += 1
            totals[sid] += 1

    seen = set()
    for row in rows("cluster_counts.csv"):
        sid = row["sample_id"]
        key = sid, row["cluster"]
        if (key in seen or sid not in ids or not key[1] or labels[key] != int(row["count"])
                or totals[sid] != int(row["parent_count"])):
            raise ValueError(f"Invalid cluster count or denominator for {key}")
        seen.add(key)
    if set(labels) - seen:
        raise ValueError("Missing cluster counts")
    for s in samples:
        sid = s["sample_id"]
        if (acquired[sid], retained[sid]) != (int(s["acquired"]), int(s["retained"])):
            raise ValueError(f"Sample totals differ for {sid}")
    print(f"Verified {len(ids)} samples, {sum(acquired.values())} events, "
          f"{sum(retained.values())} retained, {sum(totals.values())} clustered")


if __name__ == "__main__":
    verify()
'''

R = r'''# Base R. Use source("import.R") followed by x <- read_bundle().
read_bundle <- function(folder = ".") {
  metadata <- function(file, numeric_columns) {
    d <- read.csv(file.path(folder, file), fileEncoding = "UTF-8", check.names = FALSE,
                  colClasses = "character", na.strings = character())
    d[numeric_columns] <- lapply(d[numeric_columns], as.numeric)
    d
  }
  path <- file.path(folder, "events.csv.gz")
  header <- names(read.csv(path, nrows = 0, fileEncoding = "UTF-8", check.names = FALSE))
  types <- rep("integer", length(header))
  types[header %in% c("sample_id", "cluster")] <- "character"
  types[header %in% c("row_index", "umap_1", "umap_2")] <- "numeric"
  list(
    events = read.csv(path, fileEncoding = "UTF-8", check.names = FALSE,
                      colClasses = types, na.strings = ""),
    samples = metadata("samples.csv", c("acquired", "retained")),
    channels = metadata("channels.csv", c("panel_column", "source_column")),
    statistics = metadata("statistics.csv", c("count", "parent_count", "pct_parent", "pct_all")),
    cluster_counts = metadata("cluster_counts.csv", c("count", "parent_count"))
  )
}

verify_bundle <- function(x) {
  s <- x$samples
  e <- x$events
  counts <- x$cluster_counts
  stopifnot(!anyDuplicated(s$sample_id), all(nzchar(s$sample_id)),
            sum(s$acquired) == nrow(e), all(e$All %in% 0:1),
            all(is.na(e$cluster) | e$All == 1L),
            all(counts$sample_id %in% s$sample_id), all(nzchar(counts$cluster)),
            !anyDuplicated(counts[c("sample_id", "cluster")]))
  offset <- 0
  for (i in seq_len(nrow(s))) {
    id <- s$sample_id[i]
    n <- s$acquired[i]
    rows <- offset + seq_len(n)
    stopifnot(all(e$sample_id[rows] == id), all(e$row_index[rows] == seq_len(n) - 1),
              sum(e$All[rows]) == s$retained[i])
    labels <- e$cluster[rows]
    labels <- labels[!is.na(labels)]
    ref <- counts[counts$sample_id == id, ]
    indices <- match(labels, ref$cluster)
    stopifnot(!anyNA(indices), all(tabulate(indices, nbins = nrow(ref)) == ref$count),
              all(ref$parent_count == length(labels)))
    offset <- offset + n
  }
  cat("Verified", nrow(s), "samples,", nrow(e), "events,", sum(s$retained),
      "retained,", sum(counts$count), "clustered\n")
}

if (sys.nframe() == 0L) {
  script <- sub("^--file=", "", grep("^--file=", commandArgs(FALSE), value = TRUE)[1])
  # Rscript on Unix may encode spaces in --file.
  if (!file.exists(script)) script <- gsub("~+~", " ", script, fixed = TRUE)
  verify_bundle(read_bundle(dirname(normalizePath(script))))
}
'''

README = r"""# CytoRhytm · R / Python

Run either command inside this folder to verify sample totals, original event keys
and cluster counts. Python streams the events. Base R loads the tables in memory.

在导出目录中运行任一命令，核对样本总数、原始事件键和分群计数。
Python 逐行读取，R 使用基础包将表读入内存。

```sh
python3 import.py
Rscript import.R
```

## R

```r
source("import.R")
x <- read_bundle()
verify_bundle(x)
head(x$events)
x$cluster_counts
```

## Python

```python
import runpy
reader = runpy.run_path("import.py")
rows = reader["iter_events"]()  # standard library, CSV fields as strings
print(next(rows, None))
x = reader["read_bundle"]()     # optional, requires pandas
print(x["cluster_counts"])
```

## Tables / 数据表

- `samples.csv` links sample IDs, file names, groups and acquired/retained counts.
  Optional `biological_id` identifies the biological sample across tubes.
  样本表保留文件名、分组、采集及保留事件数。若填写了生物学样本 ID，
  可通过 `biological_id` 识别同一生物学样本的多管数据。
- `events.csv.gz` includes every acquired event. Join on **(sample_id, row_index)**.
  The original FCS row starts at 0. Add 1 only when indexing an R matrix.
  事件表含全部原始事件。请按样本 ID 和从 0 开始的原始行号联合匹配。
- `All` marks retained events. `gate:` columns use 1 for members, 0 for nonmembers
  and blank for a gate undefined in that sample. Missing UMAP coordinates or
  cluster labels are unassigned, never zeros. A UMAP preview covers only sampled rows.
  All 标记清洗后保留的事件。门列 1 表示门内，0 表示门外，空值表示该样本未定义此门。
  未映射的坐标和未分群的标签留空，预览坐标只覆盖抽样事件。
- `cluster_counts.csv` gives counts per sample and cluster. Divide by `parent_count`
  only when positive. Do not use the number of UMAP points as the denominator.
  分群丰度用该样本的父门总数作分母。父门为空时比例未定义，不能用 UMAP 点数替代。
- `statistics.csv` records gate counts and percentages. `channels.csv` maps panel
  channels to source columns. See `manifest.json` and `plan.json` for provenance.
  门统计与通道对应关系分别见上述两张表。来源和分析方案见两个 JSON 文件。
"""
