![CytoRhytm · Flow cytometry on Apple silicon. Joint UMAP of two synthetic samples.](docs/screenshots/cytorhytm.svg)

[简体中文](#简体中文) · [Features](#what-it-does) · [Try the demo](#build-for-macos) · [Benchmarks](#benchmarks) · [Validation](#validation) · [Architecture](docs/architecture.md) · [Roadmap](ROADMAP.md) · [Command line](#command-line) · [Contribute](#join-the-project) · [License](#license)

**CytoRhytm is a native macOS app for flow cytometry.** Open FCS files, gate populations, run FlowSOM or K-means clustering, and compute joint UMAPs on the Apple silicon GPU. All data and computation stay offline on your Mac.

**Free and open source, forever.** Every feature in the official app is free for everyone. We’ll publish the source for every release under [GNU GPLv3](#license). No subscriptions or paid editions.

[Download CytoRhytm for Mac on GitHub Releases](https://github.com/chenzhh16-cyber/CytoRhytm/releases/latest) *(Apple silicon, macOS 14+ starting with v0.3.4; v0.3.3 requires macOS 27)*

Unzip the archive and move CytoRhytm to Applications. **CytoRhytm → Download on GitHub…** opens the latest release in your browser.

## What it does

- **Native macOS workbench (Swift + Metal)** — Hardware-accelerated scatter and density plots built for Apple silicon without Rosetta. Name gates immediately after drawing while other tubes recalculate in the background (click a tube with a clock icon to prioritize it).
- **Multi-tube gating & compensation** — Open FCS 3.0/3.1 files, align detectors across tubes with different channel orders, draw shared or per-tube gates, and adjust compensation matrices.
- **GPU-accelerated joint UMAP & clustering (MLX)** — Fit a joint UMAP across multiple tubes on the Apple silicon GPU, run **FlowSOM** or **K-means**, and brush any cluster or region to inspect the exact same events in original scatter/fluorescence channels.
- **Statistics, layouts & cell cycle** — Saved frequency, mean, and median tables exported to multi-sheet **Excel (`.xlsx`)** or **CSV**, publication-ready **PNG** layouts, and exploratory DNA cell-cycle fitting.
- **FlowJo `.wsp` import & Python CLI** — Read-only FlowJo workspace import (reporting unmatched files, unsupported gates, and count differences) plus a standalone [Python CLI](#command-line) sharing the same gating engine for scripted verification.

## Why we built CytoRhytm

**Is that same population in the next tube?** To find out, you switch samples, adjust a gate and check another pair of markers. In the cytometry software we’ve used on the Mac, these everyday interactions often felt sluggish. A brief pause while a plot redraws is easy to overlook. Repeat it dozens of times and it breaks your train of thought.

We built CytoRhytm to make that back-and-forth feel natural on a Mac. The app uses [Metal to draw scatter and density plots](macos/Sources/Raster.swift). Fit a joint UMAP once and you can switch tubes without moving the points, then select a population and inspect the same events in the original channels.

**High-dimensional flow cytometry is becoming routine.** As full-spectrum flow cytometry becomes more widespread, [40- to 50-color panels](https://pubmed.ncbi.nlm.nih.gov/40843630/) are appearing regularly in the literature. Forty fluorescence channels alone give you 780 pairs to plot. CytoRhytm uses MLX and Metal to [fit a joint UMAP on the Apple silicon GPU](#benchmarks) so you can explore many markers together on your own Mac. For spectral data, start with FCS files that have already been unmixed.

**Researchers need to revisit their work years later.** [Apple has announced](https://support.apple.com/en-us/102527) that starting with macOS 28, Rosetta will no longer run Intel-only scientific applications on Apple silicon Macs. Both the CytoRhytm interface and its analysis engine run natively on Apple silicon.

A grant can end long before the last question about the data. We don’t think researchers should have to renew a software subscription to recheck their own data on their own computers. **Local gating, statistics and high-dimensional analysis in CytoRhytm require no subscription.**

We share the [analysis code](engine/) and [validation results](docs/validation.md) so you can trace a number in a figure back to the events behind it. **[Help us decide what to build next.](#join-the-project)**

> **Built on open science. Shared with those who respect it.**

![Two synthetic samples on a joint UMAP and an FSC-A versus SSC-A plot, both colored by the same K-means labels](docs/screenshots/color-clusters.png)

*Two views of the same events. The colors come from clustering six signal channels. The left plot shows the joint UMAP and the right plot shows forward and side scatter.*

## Plan a flow experiment with LabRhytm

[**LabRhytm**](https://labrhytm.com/?lang=en) is an experiment planner and lab notebook for Mac, Windows, iPad and iPhone. Use it to pair antibodies with fluorochromes, lay out samples and controls, and calculate staining mixes by well. For conventional flow panels, it also flags dyes with nearby emission peaks.

![LabRhytm showing a 96-well plate alongside the staining matrix for the same samples and controls](docs/screenshots/labrhytm-en.png)

*In this example, wells B2 and B3 hold the CD4 and CD25 fluorescence-minus-one (FMO) controls, respectively.*

After acquisition, open the FCS files in **CytoRhytm**. Keep the plate layout beside you to match each tube to its control as you review the gates.

## Build for macOS

To build CytoRhytm v0.3.4 from source, use an Apple silicon Mac running macOS 14 or later, arm64 Python 3.11 and the Xcode command line tools. The [MLX dependencies](macos/requirements-mlx.txt) pin the macOS 14 binaries and Metal shaders even on newer Macs. Runtime testing so far covers macOS 27.

Run these commands from the repository root. Installing the dependencies requires internet access. The resulting app bundles its Python worker and can analyze files offline.

```sh
python3.11 -m venv .cytorhytm/bundle-env
.cytorhytm/bundle-env/bin/python -m pip install -r requirements-umap.txt pyinstaller==6.22.3
bash macos/build.sh
.cytorhytm/bundle-env/bin/python examples/make_workbench.py .cytorhytm/demo
open -n build/CytoRhytm.app --args --project "$PWD/.cytorhytm/demo/Two tubes.cytorhytm"
```

If reusing an environment that already has MLX installed for a newer macOS, run `.cytorhytm/bundle-env/bin/python -m pip install --force-reinstall --no-deps -r macos/requirements-mlx.txt` before building.

The [example generator](examples/make_workbench.py) creates a new directory. To reopen the demo, run only the last command. On first launch, CytoRhytm follows the Mac's preferred language order for English and Chinese. A language selected in **⋯** is remembered on this Mac.

## Compare two tubes

The synthetic panel contains six signal channels, two scatter channels and a DNA channel. Tube B deliberately stores them in a different order. CytoRhytm matches channels by detector name and tracks events by sample ID and zero-based source row.

1. **Workspace** — Compare Tube A (52,000 events) and Tube B (64,000). Double-click a plot to inspect the gate. Choose **All** as the parent for the following analyses.
2. **Analysis → Explore** — Choose **Cluster + UMAP**, both tubes and **Signal 1–6** for both analyses. Select **K-means**, **K = 4** and **Training → All** to train on all 116,000 events. Clustering uses the transformed, standardized signal values. You can also run FlowSOM from this panel.
3. **UMAP** — Set **Total N** to **100,000** for UMAP and run the analysis. In the UMAP view choose **Color → Cluster**, then switch **Tube** from **All** to **Tube B**. Drag a box on either plot to inspect the corresponding events on the other.

**Which denominator should you use?** The preview samples 50,000 events from each tube. Selections and UMAP exports cover only those rows. Use the cluster table for frequencies within the full parent gate. In this example the denominators are 52,000 for Tube A and 64,000 for Tube B. Choose **All** for UMAP sampling to include all 116,000 events in the UMAP fit.

<details>
<summary>Gating, statistics and project files</summary>

- The Mac app treats FCS files as compensated or unmixed by default and skips the embedded matrix. For raw data, review the [CLI compensation settings](docs/engine.md) before analysis. Raw spectral unmixing is outside the scope of this version.
- Gates are shared by default. Choose an independent strategy for an individual tube. **Analysis → Compensation** allows matrix adjustments. Use common axis limits for visual comparisons. **Statistics** reports arithmetic means and medians on corrected linear values, independent of display scaling and clipping.
- **Statistics** and **Layout** update after gate edits. Export multiple tables to one Excel workbook or save a layout as PNG. Read-only FlowJo workspace import reports unmatched FCS files, unsupported gates and count discrepancies.
- **Cell cycle** provides an exploratory DNA-content fit for singlets. Its current validation uses synthetic distributions.
- Save the project with **⌘S** and retain the original FCS files at their saved paths. Export CSV tables or PNG figures from the relevant view. Project files and exports may contain sample names or local paths. Use synthetic data for issue reports.

![A rectangular gate drawn on a synthetic FCS sample in the Mac app](docs/screenshots/gating.png)

</details>

## Benchmarks

### How long does a joint UMAP take on a Mac?

On an **M1 Pro with 16 GB of memory running macOS 27.0**, the v0.3.1 worker fitted the two [synthetic demo tubes](examples/make_workbench.py) using six signal channels. Each column reports the median of three fits after one warm-up per session.

| Events fitted | From A + B | Session 1 | Session 2 |
| ---: | ---: | ---: | ---: |
| 10,000 | 5,000 + 5,000 | 1.23 s | 1.26 s |
| 50,000 | 25,000 + 25,000 | 2.38 s | 2.50 s |
| 100,000 | 50,000 + 50,000 | 6.18 s | 5.33 s |
| 116,000 | 52,000 + 64,000 | 6.32 s | 6.03 s |

These measurements cover the fit through GPU synchronization. They do not measure how quickly the interface responds to a gate edit or a tube switch. We used 15 neighbors, 200 epochs, `min_dist = 0.1` and seed 42. [See all runs and timing boundaries](docs/benchmarks.md) or run the same test after [installing dependencies](#build-for-macos).

```sh
.cytorhytm/bundle-env/bin/python -m examples.benchmark_umap
```

**How long until both plots are ready?** In a separate v0.3 test with two public FCS files already open, 100,000 events and eight signal channels, fitting took **8.41 s** and **6.33 s**. The corresponding times from submitting the job to having coordinates, source-row lookups and both bitmaps ready were **9.11 s** and **7.03 s**. These totals include the fit and exclude initial import and display refresh.

### Comparing UMAP implementations

An earlier experiment on the same Mac passed identical 30-dimensional synthetic matrices to the [CytoWeave v0.8.1 JavaScript implementation](https://github.com/robert-mcdermott/cytoweave/blob/v0.8.1/web/lib/dimred.js#L881-L966) in Node.js and to [mlx-vis 0.7.0](https://github.com/hanxiao/mlx-vis) on Metal. Values are medians of three runs per implementation.

| Rows | Epochs | CytoWeave | mlx-vis | Time ratio¹ |
| ---: | ---: | ---: | ---: | ---: |
| 5,000 | 500 | 4.57 s | 0.60 s | 7.57× |
| 50,000 | 200 | 19.61 s | 2.53 s | 7.74× |
| 100,000 | 200 | 40.80 s | 5.74 s | 7.11× |

¹ CytoWeave time divided by mlx-vis time, calculated before rounding. The implementations differ in neighbor search, initialization and optimization. The ratio applies to these two functions on this input. It cannot isolate the GPU’s contribution or predict whole-app performance.

**What did the maps preserve?** At 100,000 rows, the original and projected sets of 15 nearest neighbors overlapped by **6.86% for CytoWeave** and **6.47% for mlx-vis** across 1,024 fixed query points. These low overlaps are one reason to check a population in the original channels. [Methods, inputs and results at all sizes](docs/benchmarks.md#two-umap-implementations)

## Validation

| Check | Data and scope | Observed result |
| --- | --- | --- |
| [Gate membership](tests/compare_flowkit.py) · v0.1 | Two public FCS files, 574,141 events and six gates. Both implementations used the same gates, compensation matrix, FlowIO and FlowUtils. | All 3,444,846 event-by-gate decisions matched FlowKit 1.3.2. |
| [Event mapping](tests/check_umap.py) · v0.3 | 100,000 events sampled from two public FCS files. Checked source rows, scatter values and linked selections. | Zero mismatches in the tested mapping. |
| [Desktop workflow](macos/Tests/Window.swift) · v0.3.1 | Two synthetic tubes with different channel orders. | Cluster labels from the 116,000-event analysis mapped to the 100,000-event preview. Filtering by tube preserved coordinates. |

The event checks test whether each point maps to the right row. Evaluating rare populations requires independent reference labels. See the [validation record](docs/validation.md) for datasets, checks and limitations.

## Join the project

The most useful contribution might be a question from your last analysis. **Which result did you have to check by hand, and how did you check it?** An [issue](https://github.com/chenzhh16-cyber/CytoRhytm/issues/new) with a small example is enough to start.

- **If you use a cytometer**, try the [two-tube walkthrough](#compare-two-tubes). If an interaction feels slow, tell us what you did, how many events were in the sample and which Mac you used. A public file or a synthetic example with an expected gate count is especially helpful.
- **If you evaluate methods**, suggest a reference dataset with rare or continuous populations, or share a [benchmark run](docs/benchmarks.md#repeat-this-test) from another Mac. Include the settings and how you checked the result.
- **If you write code or documentation**, pick a question from the [roadmap](ROADMAP.md) or [open issues](https://github.com/chenzhh16-cyber/CytoRhytm/issues). [Pull requests](https://github.com/chenzhh16-cyber/CytoRhytm/pulls) with a small test, a clearer example or a fix to the Mac interface are welcome.

Please remove sample identifiers and local paths from reports. You can describe a problem without sharing the original FCS files.

## Command line

The Python CLI and Mac app share the gating engine. This small example runs without a GPU or Streamlit. It uses a [known spillover matrix](examples/make_samples.py) and a [three-gate plan](examples/plan.json).

```sh
python3.11 -m venv .venv-engine
.venv-engine/bin/python -m pip install -r requirements-engine.txt
.venv-engine/bin/python examples/make_samples.py .cytorhytm/example-input
.venv-engine/bin/python -m engine inspect .cytorhytm/example-input/*.fcs
.venv-engine/bin/python -m engine analyze .cytorhytm/example-input/*.fcs \
  --plan examples/plan.json --out .cytorhytm/example-result
.venv-engine/bin/python -m unittest discover -s tests -v
```

In `.cytorhytm/example-result/statistics.csv`, both files should give **All = 6, Cells = 5, Subset = 4, Q2 = 2**. Reuse the inputs and choose a fresh output directory for each subsequent run.

## 简体中文

[主要功能](#主要功能) · [本地构建](#build-for-macos) · [计算对比](#计算对比) · [一起参与](#一起参与) · [LabRhytm](#用-labrhytm-设计流式实验) · [工作台指南](docs/macos.md) · [技术架构](docs/architecture.md) · [开发计划](ROADMAP.md)

**CytoRhytm 是一款为 Apple 芯片 Mac 开发的原生流式细胞术分析软件。** 从读取 FCS、圈门、FlowSOM/K-means 分群到用 GPU 做多管联合 UMAP，数据和计算都离线留在本机。

**永久免费，永久开源。** 官方版的所有功能对每个人免费开放，无需订阅，不设付费版。每次发布，我们都会按 [GNU GPLv3](#license) 公开对应版本的源码。

[在 GitHub Releases 下载 Mac 版](https://github.com/chenzhh16-cyber/CytoRhytm/releases/latest) *（Apple 芯片，v0.3.4 起支持 macOS 14 及以上；v0.3.3 需 macOS 27）*

### 主要功能

- **Apple 芯片原生工作台（Swift + Metal）** — 使用 Metal 绘制散点图与密度图，无需 Rosetta。画完门即可命名，当前管出图后可继续圈子门，其余样本在后台计算（点选带小钟的样本可优先计算）。
- **多管圈门与补偿** — 读取 FCS 3.0/3.1 文件，按检测器名称自动对齐通道顺序，支持共用或单管独立门树，以及补偿矩阵微调。
- **GPU 加速联合 UMAP 与分群（MLX）** — 在本机 Apple 芯片 GPU 上对多管样本联合拟合 UMAP，支持 **FlowSOM** 与 **K-means** 分群，框选群体可联动回查原始通道表型。
- **统计、排图与细胞周期** — 每次分析独立保存，改门后保留原结果，支持导出多表 **Excel（`.xlsx`）**、**CSV** 与 **PNG**，内置探索性 DNA 细胞周期拟合。
- **FlowJo `.wsp` 导入与 Python 命令行** — 支持只读导入 FlowJo 工作区（自动列出未匹配样本、不支持的门及计数差异），并提供共用同一圈门引擎的 [Python CLI](#command-line) 方便批量复核。

### 为什么做 CytoRhytm

**这群细胞在下一管里还有吗？** 做流式分析时，为了回答这样一个简单的问题，我们会来回切换样本，微调门的边界，再换一对标记物看一遍。用现有的流式软件在 Mac 上做这些操作时，我们常常遇到卡顿。偶尔等一张图刷新也许没什么，可当这样的等待重复几十次，就很容易打断思路。

我们开发 CytoRhytm，最初就是想让 Mac 上的圈门和逐管比较更流畅。工作台用 [Metal 绘制散点图和密度图](macos/Sources/Raster.swift)。多管样本只需联合拟合一次 UMAP，切换样本时，图上的点留在原处。框选感兴趣的群体，就能在旁边的原始通道图中查看同一批细胞。

**高维流式正在成为常态。** 随着全光谱流式技术的普及，文献中已常见 [40 至 50 色的流式面板](https://pubmed.ncbi.nlm.nih.gov/40843630/)。40 个荧光通道两两作图，就有 780 种组合。我们想把 Apple 芯片的并行计算能力用在这里。CytoRhytm 通过 MLX 和 Metal 调用 GPU，[加速多管样本的联合 UMAP 降维](#计算对比)，让研究者在自己的 Mac 上就能同时探索多个标记物的表达模式。对于全光谱流式，分析从已解混的 FCS 文件开始。

**我们希望几年后，你依然能打开当初的项目，重新核对结果。** 根据 [Apple 公布的计划](https://support.apple.com/zh-cn/102527)，从 macOS 28 开始，搭载 Apple 芯片的 Mac 将无法再通过 Rosetta 运行仅支持 Intel 架构的科研软件。CytoRhytm 的桌面界面和分析引擎都原生运行在 Apple 芯片上，无需 Rosetta 转译。

课题经费有期限，复核数据的需要却可能持续很多年。我们不希望研究者为了在自己的电脑上重新分析自己的数据，还得先续订一款学术软件。**用 CytoRhytm 在本机圈门、做统计和高维分析，无需订阅。**

我们把[分析源码](engine/)和[验证记录](docs/validation.md)放在这里，希望大家能从论文图里的一个数字查回原始事件，弄清它是怎么算出来的。**[欢迎加入我们，一起决定 CytoRhytm 的下一步。](#一起参与)**

> **源于开放科学，与尊重开放科学的人共享。**

### 用 LabRhytm 设计流式实验

[**LabRhytm**](https://labrhytm.com/?lang=zh-Hans) 是一款实验规划和记录工具，支持 Mac、Windows、iPad 和 iPhone。上机前，可以用它搭配抗体与荧光染料、安排样本和对照，再按孔位计算配液量。设计传统流式面板时，它还会提示发射峰相近的染料组合。

![LabRhytm 的 96 孔板布局和染色矩阵，左右两侧显示同一批样本和对照](docs/screenshots/labrhytm-zh.png)

*图中 B2 和 B3 孔分别是 CD4 和 CD25 的缺一色（FMO）对照。*

上机后，在 **CytoRhytm** 中打开仪器导出的 FCS 文件。对照 LabRhytm 里的孔板布局，找到每管样本对应的对照，逐管核对圈门。

### v0.3.4 原生工作台

解压下载的 ZIP 后把 CytoRhytm 移到「应用程序」。选择「CytoRhytm → 前往 GitHub 下载…」可在浏览器中打开最新发布页。

按[构建步骤](#build-for-macos)在仓库根目录运行命令，即可打开两管合成样本。需要 Apple 芯片 Mac、arm64 Python 3.11 和 Xcode 命令行工具。构建时固定使用 macOS 14 版 MLX 和 Metal 着色器，目前仅在 macOS 27 上实测。首次启动按本机偏好选择简体中文或英文，在空白页或右上角 **⋯** 切换后，本机会记住选择。

![在 Mac 工作区并排比较通道顺序不同的两管合成样本](docs/screenshots/board.png)

在 **分析 → 群体探索** 中选择 **分群 + UMAP**，选中两管样本，父门设为全部事件。分群和 UMAP 都只勾选 **Signal 1–6**。分群选择 **K-means**，设置 **K = 4**，训练抽样选全量，UMAP 总 N 设为 100,000。运行后在 UMAP 视图按聚类簇着色。聚类依据变换和标准化后的六个通道计算，颜色通过样本 ID 和原始行号对应到图中的每个点。

**比较群体比例时，用各管父门内的全部事件作分母。** 这里 A 管的分母是 52,000，B 管的分母是 64,000。UMAP 预览每管抽取 50,000 个事件，框选和 UMAP 导出只覆盖抽中的事件。将 UMAP 抽样设为全量，可对全部 116,000 个事件联合降维。

新项目默认按已补偿或已解混处理，跳过内置矩阵。未经补偿的文件请先核对[命令行补偿设置](docs/engine.md)。在 **分析 → 补偿** 中可以微调矩阵。默认共用门树，也可为单管设置独立策略。

在 **群体探索** 中可选择 FlowSOM 或 K-means。编辑门后，统计表与排图同步更新，支持 Excel、CSV 和 PNG 导出。导入 FlowJo WSP 时，工作台会列出未匹配的样本、不支持的门及重算计数差异，保留原工作区文件。

保存项目后请保留原始 FCS 的内容和位置。分享项目或导出文件前，检查其中的样本名和本地路径。

### 计算对比

**日常做一次联合 UMAP 要等多久？** 在 M1 Pro（16 GB，macOS 27.0）上，使用 v0.3.1 的两管合成样本和 6 个信号通道，分两轮测试。每轮先预热一次，每档测三次，表中列出各轮中位数。计时从拟合开始到 GPU 同步完成，未测量拖动圈门或切换样本时的界面响应时间。拟合使用 15 个近邻、200 轮迭代、`min_dist = 0.1` 和种子 42。

| 参与拟合的事件数 | A 管 + B 管 | 第一轮 | 第二轮 |
| ---: | ---: | ---: | ---: |
| 10,000 | 5,000 + 5,000 | 1.23 秒 | 1.26 秒 |
| 50,000 | 25,000 + 25,000 | 2.38 秒 | 2.50 秒 |
| 100,000 | 50,000 + 50,000 | 6.18 秒 | 5.33 秒 |
| 116,000 | 52,000 + 64,000 | 6.32 秒 | 6.03 秒 |

在这个示例中，10 万事件预览会略去 A 管的 2,000 个和 B 管的 14,000 个事件。第一轮中，10 万事件预览和全量拟合的耗时范围有重叠。如果需要每个事件的坐标，可以直接选全量。[查看全部计时与复测命令](docs/benchmarks.md#repeat-this-test)

**从提交任务到两张图都准备好呢？** 另一次 v0.3 工作台测试使用两份已加载的公开 FCS，各抽取 5 万个事件，使用 8 个信号通道。两次拟合分别耗时 8.41 秒和 6.33 秒。算上原始行回查和两张位图的准备时间，总共是 9.11 秒和 7.03 秒，不含首次导入和屏幕刷新。

**不同 UMAP 实现的计算耗时相差多少？** 早期在同一台 Mac 上，将每档相同的 30 维模拟矩阵分别交给 CytoWeave v0.8.1 的 JavaScript 核心（Node.js）和 mlx-vis 0.7.0（Metal）。各测三次，耗时取中位数，比值使用未舍入的中位数计算。

| 输入行数 | 迭代轮数 | CytoWeave | mlx-vis | 耗时比¹ |
| ---: | ---: | ---: | ---: | ---: |
| 5,000 | 500 | 4.57 秒 | 0.60 秒 | 7.57 倍 |
| 50,000 | 200 | 19.61 秒 | 2.53 秒 | 7.74 倍 |
| 100,000 | 200 | 40.80 秒 | 5.74 秒 | 7.11 倍 |

¹ 耗时比为 CytoWeave 耗时除以 mlx-vis 耗时。两套实现的近邻搜索、初始化和优化过程都有差异。**7.11 倍只描述这组输入上两个计算核心的耗时比**，无法从中分离 GPU 的贡献，也无法推算整款软件的速度。

同样在 10 万行输入上，固定抽取 1,024 个查询点，逐点比较降维前后最近的 15 个邻居。两种实现的近邻重合率分别为 6.86% 和 6.47%。这两项都低于 7%。判断真实样本中的稀有群体能否保留，还需要独立标注的数据。[查看输入生成方法和各档结果](docs/benchmarks.md#two-umap-implementations)

### 如何复核结果

[验证记录](docs/validation.md)列出了数据来源、参数和复核脚本。

- **圈门一致性**。v0.1 使用两份公开 FCS，共 574,141 个事件。采用相同的补偿矩阵和门定义，六个门共 3,444,846 次事件归属判断与 FlowKit 1.3.2 一致。双方都使用了 FlowIO 和 FlowUtils。
- **事件回查**。v0.3 检查了 10 万个点与原始事件的对应关系，未发现错配。降维后能否保留局部邻域和稀有群体仍需单独评估。

按照[分析方案](docs/engine.md)复核圈门内核时，可运行上方的[命令行示例](#command-line)，无需 GPU。两份文件各有 6 个事件，Cells、Subset、Q2 三个门应分别得到 5、4、2 个事件。

### 一起参与

**上一次做流式分析时，哪个结果让你停下来手动核对了一遍？你是怎么核对的？** 如果愿意，欢迎在 [Issue](https://github.com/chenzhh16-cyber/CytoRhytm/issues/new) 里讲讲这个过程。一个具体的例子，就能帮我们把这一步做得更好。

- **做实验的朋友**，欢迎试用两管示例，如果遇到卡顿，请告诉我们当时做了什么、样本有多少个事件，以及你用的是哪款 Mac。如果门内计数不一致，可以附上预期计数和一份能复现问题的公开或合成样本。分享前请去掉样本标识和本地路径。
- **关注算法和统计的朋友**，欢迎推荐带独立标注的稀有群体或连续分布数据，也可以在自己的 Mac 上[复测](docs/benchmarks.md#repeat-this-test)，附上芯片、内存、软件版本和每次耗时。
- **愿意写代码或文档的朋友**，可以从[开发计划](ROADMAP.md)或[现有问题](https://github.com/chenzhh16-cyber/CytoRhytm/issues)中挑一个感兴趣的方向。补一项测试、改进圈门交互、写清一个例子，都欢迎提交 [Pull Request](https://github.com/chenzhh16-cyber/CytoRhytm/pulls)。

<details>
<summary>早期 Streamlit 原型与测试</summary>

原型使用四份模拟样本，演示共享门树、组间统计与 CSV 导出。门树保存在 `.cytorhytm/demo-gates.json`。请避免多个窗口同时编辑。原型使用独立的 Python 环境。

```sh
python3.11 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
.venv/bin/python -m unittest -v test_app
.venv/bin/python -m streamlit run app.py --server.address=127.0.0.1 --server.port=8517
```

打开 [本地工作台](http://127.0.0.1:8517/)。选择样本和父门，用矩形、套索或象限工具圈选，再保存为子门。组间比较图中每个点代表一份模拟样本。

</details>

## Scientific software

CytoRhytm uses [FlowIO](https://github.com/whitews/FlowIO) for FCS input, [FlowUtils](https://github.com/whitews/FlowUtils) for compensation and transforms, and [NumPy](https://numpy.org/) and [SciPy](https://scipy.org/) for numerical analysis. [mlx-vis](https://github.com/hanxiao/mlx-vis) runs UMAP through [MLX](https://github.com/ml-explore/mlx) on Metal. See the pinned versions for the [engine](requirements-engine.txt) and [GPU backend](requirements-umap.txt).

The WSP biexponential transform draws on FlowKit 1.3.2. See its [BSD 3-Clause license](third_party/FlowKit-LICENSE.txt).

## License

Copyright © 2026 CytoRhytm contributors · [GPL-3.0-only](LICENSE) · [Notice](NOTICE) · [Brand policy](TRADEMARKS.md)

CytoRhytm’s original code and documentation use the GNU General Public License, version 3 only. Contributors retain their copyrights and submit their work under the same license. Third-party components keep their own licenses.

**The official CytoRhytm app will always be free. Beware of third-party resellers.**

When distributing binaries, provide the corresponding source under the GPL, preserve notices and identify modifications and their dates. The software license grants no trademark rights. Please distinguish unofficial builds from official releases.

CytoRhytm 自有代码和文档采用 [GNU 通用公共许可证第 3 版](LICENSE)（仅限第 3 版）。贡献者保留著作权，提交的贡献适用同一许可。第三方组件沿用各自的许可证。

**CytoRhytm 官方永久免费，谨防第三方倒卖。**

分发二进制版本时，请按 GPL 提供对应源码、保留相关声明，并标明修改及日期。软件许可不授予商标权。发布非官方版本时，请按[品牌使用规则](TRADEMARKS.md#cytorhytm-品牌使用规则)明确区分来源。
