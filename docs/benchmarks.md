# UMAP benchmarks on Apple silicon

[Back to CytoRhytm](../README.md) · [Validation and public files](validation.md) · [Run the demo benchmark](../examples/benchmark_umap.py)

**Historical MLX results.** The current source uses umap-learn 0.6.1 and Adam. Running the commands below on this checkout measures the current backend.

All three tests used an Apple M1 Pro with 16 GB of memory and macOS 27.0. The input, software version and timing boundaries differ between tests. Compare numbers **within** each table. The Mac was in ordinary use. System load, caches and temperature were uncontrolled.

## Two synthetic tubes

**How long does a preview take compared with fitting every event?** The [v0.3.1 worker](../engine/reduction.py) used both [demo tubes](../examples/make_workbench.py), the full parent population and the six signal channels. It matched detectors across tubes, applied Logicle transforms and standardized the selected rows by channel. For previews, the worker sampled equal numbers from the two tubes with seed 42.

We ran two sessions in separate processes. The second used the published [benchmark command](../examples/benchmark_umap.py) to check the first run. All 24 timed fits are listed below.

| Events fitted | Tube A + Tube B | Session 1 runs (s) | Median (s) | Session 2 runs (s) | Median (s) |
| ---: | ---: | --- | ---: | --- | ---: |
| 10,000 | 5,000 + 5,000 | 1.232 / 1.463 / 0.981 | 1.232 | 1.148 / 1.303 / 1.255 | 1.255 |
| 50,000 | 25,000 + 25,000 | 2.744 / 2.379 / 2.337 | 2.379 | 2.486 / 2.501 / 2.533 | 2.501 |
| 100,000 | 50,000 + 50,000 | 6.884 / 5.353 / 6.176 | 6.176 | 5.329 / 4.907 / 5.378 | 5.329 |
| 116,000 | 52,000 + 64,000 | 6.080 / 7.783 / 6.320 | 6.320 | 6.028 / 6.009 / 6.378 | 6.028 |

The 100,000-event preview leaves out 2,000 events from A and 14,000 from B. Its timing range overlaps the full fit in the first session. Choose the full fit if every event needs coordinates. The 50,000-event preview was faster in both sessions.

### Repeat this test

After [installing the Python dependencies](../README.md#build-for-macos), run the following from the repository root. The script creates its own synthetic FCS files in a temporary directory. It needs no project file or running app.

```sh
.cytorhytm/bundle-env/bin/python -m examples.benchmark_umap
```

- **Environment** — arm64 Python 3.11.6, NumPy 2.2.6, MLX and mlx-metal 0.32.5, mlx-vis 0.7.0.
- **Model** — 2 components, 15 neighbors, 200 epochs, `min_dist = 0.1`, seed 42.
- **Schedule** — Each session has one unreported 10,000-event warm-up, then three rounds in a single process. Each round rotates the first size. The worker clears the MLX cache after each fit.
- **Clock** — Wall time from `fit_transform` through conversion to a float32 array and GPU synchronization. Excludes FCS input, sampling, preprocessing, writing files and plotting.

To contribute a run, include your chip, memory, macOS version, commit and the complete console table in an [issue](https://github.com/chenzhh16-cyber/CytoRhytm/issues/new). Run on AC power if possible and mention any other heavy workloads.

## Public FCS files

**How much time elapsed in the workbench?** In v0.3, two public LSRII files were already open. Each contributed 50,000 events across eight signal channels, with the same UMAP settings as above. Each column is one run. The second row includes the first.

| Time measured | Run 1 | Run 2 |
| --- | ---: | ---: |
| UMAP fit through GPU synchronization | 8.41 s | 6.33 s |
| Submit to coordinates, source-row lookup and both plot bitmaps ready | 9.11 s | 7.03 s |

Neither interval includes initial import, user input or display refresh. The [validation record](validation.md) identifies the files and the [round-trip check](../tests/check_umap.py) tests whether selections point back to the right events.

## Two UMAP implementations

**What changed when we tried a different implementation?** This earlier standalone test passed the same 30-column float32 input at each size to [CytoWeave v0.8.1](https://github.com/robert-mcdermott/cytoweave/blob/v0.8.1/web/lib/dimred.js#L881-L966) in Node.js 24.14.0 and [mlx-vis 0.7.0](https://github.com/hanxiao/mlx-vis) on the Metal GPU. It measured the two UMAP functions independently of either application.

| Rows | Epochs | Implementation | Three runs (s) | Median (s) | 15-neighbor overlap |
| ---: | ---: | --- | --- | ---: | ---: |
| 5,000 | 500 | CytoWeave | 4.792 / 4.556 / 4.567 | 4.57 | 36.10% |
| 5,000 | 500 | mlx-vis | 1.347 / 0.604 / 0.590 | 0.60 | 36.75% |
| 50,000 | 200 | CytoWeave | 19.615 / 19.672 / 19.568 | 19.61 | 10.56% |
| 50,000 | 200 | mlx-vis | 2.534 / 3.091 / 2.417 | 2.53 | 9.98% |
| 100,000 | 200 | CytoWeave | 41.680 / 40.799 / 40.600 | 40.80 | 6.86% |
| 100,000 | 200 | mlx-vis | 6.350 / 5.688 / 5.741 | 5.74 | 6.47% |

- **Input** — Twenty simulated groups in 30 dimensions with shared latent factors and independent noise. The labels were withheld during fitting. Both implementations received identical bytes at each size.
- **Settings** — Two output dimensions, 15 neighbors, `min_dist = 0.1`, seed 42. CytoWeave fell back to PCA initialization on these inputs. mlx-vis used its spectral initialization routine. Neighbor search and optimization also differ.
- **Clock** — In-memory input through the returned embedding, including graph construction, initialization, optimization and GPU synchronization where applicable. Startup, data generation, file I/O and rendering were excluded. The runs mix first and subsequent calls. The Python environment used arm64 Python 3.11.6, NumPy 1.26.4 and MLX 0.32.5.
- **Local structure** — For each of 1,024 fixed query rows, find its 15 nearest neighbors among all other rows in the original space and in 2D. Divide the size of the intersection by 15, average over queries and report the median across three fits. The query indices came from `np.random.default_rng(550).choice(n, 1024, replace=False)`.

At 100,000 rows the ratio of median times was **7.11×**. This comparison combines differences in software and hardware execution. It cannot isolate the effect of the GPU or predict a whole-app speedup. Both embeddings retained fewer than 7% of the exact 15 nearest neighbors on this input. Well-separated simulated groups tell us little about the preservation of rare or continuous populations in experimental samples.

<details>
<summary>Generate the 30-dimensional input matrices</summary>

This is separate from the two-tube benchmark. Use NumPy 1.26.4 and set `VECLIB_MAXIMUM_THREADS=1` before starting Python to match the original environment. The recorded SHA-256 prefixes for 5,000, 50,000 and 100,000 rows were `51d9f4db45872cf2`, `182287e281807e4b` and `48728bf45f8452a6`. Floating-point libraries can affect the last bits.

```python
import hashlib
import numpy as np

def matrix(n):
    rng = np.random.default_rng(8461)
    centers = rng.normal(size=(20, 30)).astype("f")
    weights = rng.normal(size=(5, 30)).astype("f") * 0.26
    group = np.random.default_rng(26).integers(0, 20, size=n)
    x = np.empty((n, 30), dtype=np.float32)
    for start in range(0, n, 20000):
        ids = group[start:start + 20000]
        factors = rng.standard_normal((len(ids), 5), dtype="f")
        noise = rng.standard_normal((len(ids), 30), dtype="f")
        x[start:start + len(ids)] = centers[ids] + factors @ weights + 0.40 * noise
    return x

for n in (5000, 50000, 100000):
    print(n, hashlib.sha256(matrix(n)).hexdigest()[:16])
```

</details>

## 中文复测说明

按 [README](../README.md#build-for-macos) 安装依赖后，在仓库根目录运行 `.cytorhytm/bundle-env/bin/python -m examples.benchmark_umap` 可用当前的 umap-learn Adam 后端运行相同规模的演示，表中旧版 MLX 数据仅供历史参考。脚本自动生成两管合成样本，预热一次，每档测三次。当前计时覆盖官方拟合并返回坐标的过程，读文件、抽样、变换和绘图均在计时范围外。

第二张表记录两份公开 FCS 已加载后，从提交任务到两张图的位图就绪所需的时间，其中已包含拟合。第三张表单独比较两个 UMAP 实现，使用另一组 30 维模拟矩阵。最后一列是降维前后 15 个最近邻的平均重合率。比较速度时，也应检查邻域保留情况和目标群体在原始通道中的表现。
