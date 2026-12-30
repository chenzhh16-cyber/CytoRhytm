![CytoRhytm · Flow cytometry on Apple silicon. Joint UMAP of two synthetic samples.](docs/screenshots/cytorhytm.svg)

[简体中文](#简体中文) · [Features](#what-it-does) · [Try the demo](#build-for-macos) · [Core algorithms](#core-algorithms) · [Validation](#validation) · [Architecture](docs/architecture.md) · [Roadmap](ROADMAP.md) · [Command line](#command-line) · [Contribute](#join-the-project) · [License](#license)

**CytoRhytm is a native macOS app for flow cytometry.** Open FCS files, gate populations, run FlowSOM or K-means clustering, and fit joint UMAPs with umap-learn on Apple silicon. Analysis runs locally. Optional [MCP sharing](docs/mcp.md) lets a connected AI client inspect summaries and plots. Clients may forward results to their model providers.

**Free and open source, forever.** Every feature in the official app is free for everyone. We’ll publish the source for every release under [GNU GPLv3](#license). No subscriptions or paid editions.

[Download CytoRhytm for Mac on GitHub Releases](https://github.com/chenzhh16-cyber/CytoRhytm/releases/latest) *(Apple silicon, macOS 14+ starting with v0.3.4; v0.3.3 requires macOS 27)*

Open the downloaded `.dmg`, drag **CytoRhytm** onto **Applications** in the same window, then eject the disk image. On launch or activation, the app checks GitHub Releases at most once every 24 hours. If a newer version is available, a link appears in the status bar. Downloads and installation are manual. In the **CytoRhytm** menu, turn off **Automatically Check for Updates** or choose **Check for Updates…** at any time.

## What it does

- **Native macOS workbench (Swift + Metal)** — Hardware-accelerated scatter and density plots built for Apple silicon without Rosetta. Name gates immediately after drawing while other tubes recalculate in the background (click a tube with a clock icon to prioritize it).
- **Multi-tube gating & compensation** — Open single-dataset list-mode FCS 2.0, 3.0, 3.1 and 3.2 files, align detectors across tubes with different channel orders, draw shared or per-tube gates, and adjust compensation matrices.
- **Group names** — Rename sample groups without changing membership or colors. Add optional names to FlowSOM groups in figure legends while retaining the original IDs.
- **Joint UMAP and clustering** — Fit a joint UMAP across multiple tubes with umap-learn and Adam, run **FlowSOM** or **K-means**, and brush any cluster or region to inspect the exact same events in original scatter/fluorescence channels.
- **Statistics, layouts & cell cycle** — Saved frequency, mean, and median tables exported to multi-sheet **Excel (`.xlsx`)** or **CSV**, publication-ready **PNG** layouts, and exploratory DNA cell-cycle fitting.
- **FlowJo `.wsp` import & Python CLI** — Read-only FlowJo workspace import (reporting unmatched files, unsupported gates, and count differences) plus a standalone [Python CLI](#command-line) sharing the same gating engine for scripted verification.

## Core algorithms

Search these 16 methods in **⋯ → Settings → About the algorithms**. Each name below links to the code. Clustering uses the selected marker channels, even when you view the clusters on a two-dimensional UMAP.

| Analysis and source code | Method and implementation |
| --- | --- |
| [Joint UMAP](engine/reduction.py) | For [UMAP](https://joss.theoj.org/papers/10.21105/joss.00861), [umap-learn 0.6.1](https://github.com/lmcinnes/umap) builds the graph, initializes coordinates recursively and fits the two-dimensional map with Adam on the CPU. |
| [FlowSOM](engine/clustering.py) | Our [FlowSOM](https://doi.org/10.1002/cyto.a.22625) implementation offers two modes. **Standard** (default) trains an online self-organizing map and applies [consensus clustering](engine/consensus.py) following [R FlowSOM](https://rdrr.io/bioc/FlowSOM/src/R/4_metaClustering.R). Each of 100 rounds samples 90% of the nodes without replacement and groups them by average linkage. If the subsample has fewer nodes than the requested number of groups, all nodes are used. The final groups use how often two nodes clustered together when both were sampled. **Fast** preserves the earlier trainer and clusters the prototypes directly by average linkage. |
| [K-means](engine/clustering.py) | [K-means++](https://research.google/pubs/k-means-the-advantages-of-careful-seeding/) initializes the centers. Lloyd iterations alternate between nearest-center assignment and updating each center to the mean of its assigned events. |
| [Cluster profiles and stability](engine/clustering.py) | Counts and marker medians include every assigned event in the parent gate, even after sampled training. The [exact median](engine/marker_ranks.py) is the middle value, or the mean of the two middle values for an even count. Optional three-seed stability checks use the adjusted Rand index (ARI). |
| [Compensation and scaling](engine/analysis.py) | [FlowUtils](https://github.com/whitews/FlowUtils) applies the spillover matrix and Logicle transform. Other [scales](engine/desktop.py) include wide Logicle, linear, log₁₀ and asinh. Unmix spectral data before importing. CytoRhytm skips compensation for data marked as unmixed. |
| [Gating](engine/gates.py) | Geometric tests identify events inside rectangles, ellipses, polygons, quadrants and ranges. Sample identifiers and original row numbers link selections to the FCS files. |
| [Scatter and density plots](macos/Sources/Raster.swift) | Events are binned by pixel. Point coverage sets opacity. Density colors use a Gaussian-weighted neighborhood on a logarithmic scale. Metal renders the plot with a CPU fallback. |
| [UMAP sampling](engine/reduction.py) | The sampler divides a total quota evenly across tubes and redistributes unused slots from smaller tubes. It also supports per-tube limits. Seeded sampling draws without replacement. Only sampled events appear on the map. |
| [Acquisition quality](engine/quality.py) | With valid timestamps, binned counts reveal gaps and rate changes. Bin medians, median absolute deviation (MAD) and interquartile ranges help flag signal shifts. |
| [Population statistics](engine/statistics.py) | Gate counts determine frequencies and overlap. Channel summaries include means, medians, percentiles and coefficients of variation. Mode and graph geometric mean use 1,024 bins on the plot scale. |
| [Cell assays](engine/assay.py) | Boolean operations combine gates. Fluorescence comparisons use the mean or median and report the difference and ratio relative to a control. The positivity threshold is a selected percentile of the control. Absolute counts use acquired volume or a reference bead count, with dilution correction. Apoptosis uses four quadrants. |
| [Group comparisons](engine/group_comparison.py) | Depending on pairing and group count, tests include Welch and paired t-tests, Welch and repeated-measures ANOVA, Mann–Whitney, Wilcoxon signed-rank, Kruskal–Wallis and Friedman tests. Pairwise comparisons use Holm correction. |
| [Cluster differences](engine/differential.py) | Two-sided Welch t-tests compare biological samples. Benjamini–Hochberg correction controls the false discovery rate across tests. |
| [Correlations and PCA](engine/quality.py) | Pearson correlation measures linear association and Spearman correlation compares ranks. PCA uses singular value decomposition (SVD) of standardized features. |
| [Cell cycle](engine/explore.py) | Exploratory DNA fitting uses bounded, weighted least squares. Two Gaussian peaks model G0/G1 and G2/M, with a Gaussian-smoothed uniform component for S phase. |
| [Cell proliferation](engine/proliferation.py) | Dye dilution peaks are separated at midpoints on a log₂ scale. Precursor estimates assume binary division and equal recovery across generations. Review peak positions before interpreting results. |

See the [analysis guide](docs/macos.md) for settings, small-grid exceptions and model limitations. The [validation record](docs/validation.md#flowsom-reference) describes the reference software, test inputs and reproducible comparisons.

## Why we built CytoRhytm

**Is that same population in the next tube?** To find out, you switch samples, adjust a gate and check another pair of markers. In the cytometry software we’ve used on the Mac, these everyday interactions often felt sluggish. A brief pause while a plot redraws is easy to overlook. Repeat it dozens of times and it breaks your train of thought.

We built CytoRhytm to make that back-and-forth feel natural on a Mac. The app uses [Metal to draw scatter and density plots](macos/Sources/Raster.swift). Fit a joint UMAP once and you can switch tubes without moving the points, then select a population and inspect the same events in the original channels.

**High-dimensional flow cytometry is becoming routine.** As full-spectrum flow cytometry becomes more widespread, [40- to 50-color panels](https://pubmed.ncbi.nlm.nih.gov/40843630/) are appearing regularly in the literature. Forty fluorescence channels alone give you 780 pairs to plot. CytoRhytm [fits a joint UMAP](#core-algorithms) locally so you can explore many markers together on your own Mac. For spectral data, start with FCS files that have already been unmixed.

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

To build CytoRhytm from source, use an Apple silicon Mac running macOS 14 or later, arm64 Python 3.11 and the Xcode command line tools. The [MLX dependencies](macos/requirements-mlx.txt) pin the macOS 14 binaries and Metal shaders even on newer Macs. Runtime testing so far covers macOS 27.

Run these commands from the repository root. Installing the dependencies requires internet access. The resulting app bundles its Python worker and can analyze files offline.

```sh
python3.11 -m venv .cytorhytm/bundle-env
.cytorhytm/bundle-env/bin/python -m pip install -r requirements-umap.txt pyinstaller==6.22.3
bash macos/build.sh
.cytorhytm/bundle-env/bin/python examples/make_workbench.py .cytorhytm/demo
open -n build/CytoRhytm.app --args --project "$PWD/.cytorhytm/demo/Two tubes.cytorhytm"
```

If reusing an environment that already has MLX installed for a newer macOS, run `.cytorhytm/bundle-env/bin/python -m pip install --force-reinstall --no-deps -r macos/requirements-mlx.txt` before building.

The [example generator](examples/make_workbench.py) creates a new directory. To reopen the demo, run only the last command. On first launch, CytoRhytm follows the Mac's preferred language order for English and Chinese. Open **⋯ → Settings** (⌘,) to switch languages, choose System, Light or Dark appearance, or check for updates. Preferences stay on this Mac. Exported figures keep their white background.

## Compare two tubes

The synthetic panel contains six signal channels, two scatter channels and a DNA channel. Tube B deliberately stores them in a different order. CytoRhytm matches channels by detector name and tracks events by sample ID and zero-based source row.

1. **Workspace** — Compare Tube A (52,000 events) and Tube B (64,000). Double-click a plot to inspect the gate. Choose **All** as the parent for the following analyses.
2. **Analysis → Populations** — Choose **Cluster + UMAP**, both tubes and **Signal 1–6** for both analyses. Select **K-means**, **K = 4** and **Training → All** to train on all 116,000 events. Clustering uses the transformed, standardized signal values. You can also run FlowSOM from this panel.
3. **UMAP** — Set **Total N** to **100,000** for UMAP and run the analysis. In the UMAP view choose **Color → Cluster**, then switch **Tube** from **All** to **Tube B**. Drag a box on either plot to inspect the corresponding events on the other.

Before the first new UMAP fit, choose **Start compilation**. Local setup usually takes 1–3 minutes and uses synthetic data. Interface-only updates reuse the files saved on this Mac. Existing maps keep their coordinates. A new Adam fit can produce different coordinates from older MLX versions, even with the same seed.

**Which denominator should you use?** The preview samples 50,000 events from each tube. Selections and UMAP exports cover only those rows. Use the cluster table for frequencies within the full parent gate. In this example the denominators are 52,000 for Tube A and 64,000 for Tube B. Choose **All** for UMAP sampling to include all 116,000 events in the UMAP fit.

<details>
<summary>Gating, statistics and project files</summary>

- **Export → Export to R / Python…** creates a folder with a compressed event table, sample and channel metadata, gate statistics, cluster counts and standalone readers. It retains all acquired events. Only mapped rows carry UMAP coordinates. Run `Rscript import.R` or `python3 import.py` inside the folder to verify the export.
- New Mac projects check each FCS file and apply a valid embedded spillover matrix unless the file indicates prior compensation, spectral processing or disabled compensation. Look for `Comp-` on corrected detectors. Check the status in Gating and use **Skip embedded matrix** for unmarked files you know are already processed. Spectral files must already be unmixed. See [compensation settings](docs/engine.md).
- Gates are shared by default. Choose an independent strategy for an individual tube. **Analysis → Compensation** allows matrix adjustments. Scatter and fluorescence axes share an automatic range across tubes and child gates. Offscreen events retain their gate membership and do not contribute to edge bins. Choose **Full range** to check for rare events, or **Logicle** to include nonpositive values. **Statistics** reports arithmetic means and medians on corrected linear values, independent of display scaling and clipping.
- Saved statistics retain their original values. Recalculate a table after gate edits. Ordinary layout plots update with the gates. Export multiple tables to one Excel workbook or save a layout as PNG. Read-only FlowJo workspace import reports unmatched FCS files, unsupported gates and count discrepancies.
- **Cell cycle** provides an exploratory DNA-content fit for singlets. Its current validation uses synthetic distributions.
- Save the project with **⌘S** and retain the original FCS files at their saved paths. Export CSV tables or PNG figures from the relevant view. Project files and exports may contain sample names or local paths. Use synthetic data for issue reports.
- UMAP coordinates, cluster assignments and frozen gate members are stored on this Mac, separately from the disposable [plot and gate cache](docs/architecture.md#项目重开缓存). **File → Package Project and Results** creates a folder for backup or transfer. Include the original FCS files separately. Projects with external results require a reader supporting format 8. Use **File → Manage Local Data** to inspect disk usage, register project copies and move unneeded results to Trash.

![A rectangular gate drawn on a synthetic FCS sample in the Mac app](docs/screenshots/gating.png)

</details>

## Validation

| Check | Data and scope | Observed result |
| --- | --- | --- |
| [FlowSOM Standard](docs/validation.md#flowsom-reference) · v0.4.0 | Six public PBMC files, 29 markers, an identical preprocessed training matrix of 30,000 events and seed 42. | SOM node and cluster assignments matched R FlowSOM 2.14.0 for all 2,947,438 events. |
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

[主要功能](#主要功能) · [本地构建](#build-for-macos) · [核心算法](#核心算法) · [一起参与](#一起参与) · [LabRhytm](#用-labrhytm-设计流式实验) · [工作台指南](docs/macos.md) · [技术架构](docs/architecture.md) · [开发计划](ROADMAP.md)

**CytoRhytm 是一款为 Apple 芯片 Mac 开发的原生流式细胞术分析软件。** 从读取 FCS、圈门、FlowSOM/K-means 分群到用 umap-learn 做多管联合 UMAP，分析在本机完成。手动开启 [MCP 共享](docs/mcp.md) 后，外部 AI 客户端可以读取摘要和图像，并可能将结果发送给模型服务商。

**永久免费，永久开源。** 官方版的所有功能对每个人免费开放，无需订阅，不设付费版。每次发布，我们都会按 [GNU GPLv3](#license) 公开对应版本的源码。

[在 GitHub Releases 下载 Mac 版](https://github.com/chenzhh16-cyber/CytoRhytm/releases/latest) *（Apple 芯片，v0.3.4 起支持 macOS 14 及以上；v0.3.3 需 macOS 27）*

### 主要功能

- **Apple 芯片原生工作台（Swift + Metal）** — 使用 Metal 绘制散点图与密度图，无需 Rosetta。画完门即可命名，当前管出图后可继续圈子门，其余样本在后台计算（点选带小钟的样本可优先计算）。
- **多管圈门与补偿** — 读取 FCS 2.0、3.0、3.1 和 3.2 单数据集列表模式文件，按检测器名称自动对齐通道顺序，支持共用或单管独立门树，以及补偿矩阵微调。
- **分组与群名称** — 样本分组可改名并保留成员与颜色。FlowSOM 群可另加名称，导出图例保留原编号。
- **联合 UMAP 与分群** — 用 umap-learn 和 Adam 对多管样本联合拟合 UMAP，支持 **FlowSOM** 与 **K-means** 分群，框选群体可联动回查原始通道表型。
- **统计、排图与细胞周期** — 每次分析独立保存，改门后保留原结果，支持导出多表 **Excel（`.xlsx`）**、**CSV** 与 **PNG**，内置探索性 DNA 细胞周期拟合。
- **FlowJo `.wsp` 导入与 Python 命令行** — 支持只读导入 FlowJo 工作区（自动列出未匹配样本、不支持的门及计数差异），并提供共用同一圈门引擎的 [Python CLI](#command-line) 方便批量复核。

### 核心算法

在 **⋯ → 设置 → 关于算法** 中可按名称或说明搜索下列 16 项方法。点击表格第一列可查看对应源码。分群使用所选标记通道的表达值，UMAP 用于显示这些事件在二维空间中的位置。

| 分析项目与源码 | 算法与实现 |
| --- | --- |
| [联合 UMAP](engine/reduction.py) | [UMAP](https://joss.theoj.org/papers/10.21105/joss.00861) 采用 [umap-learn 0.6.1](https://github.com/lmcinnes/umap)，在 CPU 上构建近邻图，递归初始化坐标，再用 Adam 优化二维布局。 |
| [FlowSOM](engine/clustering.py) | [FlowSOM](https://doi.org/10.1002/cyto.a.22625) 默认使用**标准模式**。参照 [R FlowSOM](https://rdrr.io/bioc/FlowSOM/src/R/4_metaClustering.R) 自主实现在线自组织映射（SOM）和[共识聚类](engine/consensus.py)。每轮无放回抽取 90% 的节点（若不足以分出指定群数则使用全部节点），以平均连接法分群，重复 100 次。对每对节点，计算它们在共同入选时被分到同一群的比例，据此划分最终群体。**快速模式**保留原训练方法，直接对原型做平均连接层次聚类。 |
| [K-means](engine/clustering.py) | 用 [K-means++](https://research.google/pubs/k-means-the-advantages-of-careful-seeding/) 初始化中心，再用 Lloyd 算法交替完成最近中心分配和簇内均值更新。 |
| [分群表型与稳定性](engine/clustering.py) | 即使采用抽样训练，计数和标记中位数仍覆盖父门内全部归群事件。[精确中位数](engine/marker_ranks.py)取排序后居中的值，偶数个事件取中间两值的平均数。可用三个随机种子重复训练，以调整兰德指数（ARI）衡量分群稳定性。 |
| [补偿与坐标变换](engine/analysis.py) | 使用 [FlowUtils](https://github.com/whitews/FlowUtils) 按溢出矩阵做荧光补偿和 Logicle 变换。[坐标标度](engine/desktop.py)还包括宽 Logicle、线性、log₁₀ 和反双曲正弦（asinh）。全光谱数据须先解混，已解混数据跳过补偿。 |
| [圈门](engine/gates.py) | 按矩形、椭圆、多边形、象限或区间判断门内事件。根据样本标识和原始行号回查 FCS 中的同一事件。 |
| [散点图与密度图](macos/Sources/Raster.swift) | 将事件按像素分箱，以点的覆盖程度决定透明度。密度图对邻近像素的计数做高斯加权，再按对数标度着色。优先使用 Metal 绘图，也支持 CPU。 |
| [UMAP 抽样](engine/reduction.py) | 按总数抽样时各管平分名额，小样本未用完的名额再分给其他管。也可指定各管抽样量。按随机种子做不放回抽样，图中只包含抽中的事件。 |
| [采集质控](engine/quality.py) | 时间有效时按时间分箱，检查采集中断和速率变化。结合各箱中位数、中位数绝对偏差（MAD）和四分位距标记信号漂移。 |
| [群体统计](engine/statistics.py) | 由门内计数计算频率和重叠比例。通道统计包括均值、中位数、百分位数和变异系数。众数和图形几何均值按图轴标度划分为 1,024 个区间计算。 |
| [专项统计](engine/assay.py) | 用布尔运算组合门。用荧光强度均值或中位数计算样本与对照的差值和比值。以对照管指定分位数为阳性阈值。绝对计数采用采集体积法或计数微球法，并校正稀释倍数。按四象限统计凋亡。 |
| [组间比较](engine/group_comparison.py) | 根据配对关系与组数选择统计检验，包括 Welch 或配对 t 检验、Welch 或重复测量方差分析、Mann–Whitney、Wilcoxon 符号秩、Kruskal–Wallis 和 Friedman 检验。两两比较采用 Holm 校正。 |
| [分群差异](engine/differential.py) | 以生物学样本为单位做双侧 Welch t 检验，使用 Benjamini–Hochberg 方法校正多重检验，控制错误发现率。 |
| [相关性与主成分分析](engine/quality.py) | Pearson 相关衡量线性关联，Spearman 相关比较秩次。对标准化特征矩阵做奇异值分解（SVD），得到主成分（PCA）。 |
| [细胞周期](engine/explore.py) | 用带边界约束的加权最小二乘法探索性拟合 DNA 直方图。两个高斯峰分别表示 G0/G1 和 G2/M 期，高斯平滑后的均匀分布表示 S 期。 |
| [细胞增殖](engine/proliferation.py) | 在 log₂ 标度上，以相邻染料稀释峰的中点划分代次。假定细胞每次一分为二且各代回收率相同，反推起始细胞数。解释结果前需核对峰位。 |

参数、网格较小时的处理和模型适用范围见[分析指南](docs/macos.md)。[验证记录](docs/validation.md#flowsom-reference)提供对照软件版本、输入数据及复测方法。

### 为什么做 CytoRhytm

**这群细胞在下一管里还有吗？** 做流式分析时，为了回答这样一个简单的问题，我们会来回切换样本，微调门的边界，再换一对标记物看一遍。用现有的流式软件在 Mac 上做这些操作时，我们常常遇到卡顿。偶尔等一张图刷新也许没什么，可当这样的等待重复几十次，就很容易打断思路。

我们开发 CytoRhytm，最初就是想让 Mac 上的圈门和逐管比较更流畅。工作台用 [Metal 绘制散点图和密度图](macos/Sources/Raster.swift)。多管样本只需联合拟合一次 UMAP，切换样本时，图上的点留在原处。框选感兴趣的群体，就能在旁边的原始通道图中查看同一批细胞。

**高维流式正在成为常态。** 随着全光谱流式技术的普及，文献中已常见 [40 至 50 色的流式面板](https://pubmed.ncbi.nlm.nih.gov/40843630/)。40 个荧光通道两两作图，就有 780 种组合。我们想把 Apple 芯片的并行计算能力用在这里。CytoRhytm 在本机[对多管样本联合拟合 UMAP](#核心算法)，让研究者在自己的 Mac 上就能同时探索多个标记物的表达模式。对于全光谱流式，分析从已解混的 FCS 文件开始。

**我们希望几年后，你依然能打开当初的项目，重新核对结果。** 根据 [Apple 公布的计划](https://support.apple.com/zh-cn/102527)，从 macOS 28 开始，搭载 Apple 芯片的 Mac 将无法再通过 Rosetta 运行仅支持 Intel 架构的科研软件。CytoRhytm 的桌面界面和分析引擎都原生运行在 Apple 芯片上，无需 Rosetta 转译。

课题经费有期限，复核数据的需要却可能持续很多年。我们不希望研究者为了在自己的电脑上重新分析自己的数据，还得先续订一款学术软件。**用 CytoRhytm 在本机圈门、做统计和高维分析，无需订阅。**

我们把[分析源码](engine/)和[验证记录](docs/validation.md)放在这里，希望大家能从论文图里的一个数字查回原始事件，弄清它是怎么算出来的。**[欢迎加入我们，一起决定 CytoRhytm 的下一步。](#一起参与)**

> **源于开放科学，与尊重开放科学的人共享。**

### 用 LabRhytm 设计流式实验

[**LabRhytm**](https://labrhytm.com/?lang=zh-Hans) 是一款实验规划和记录工具，支持 Mac、Windows、iPad 和 iPhone。上机前，可以用它搭配抗体与荧光染料、安排样本和对照，再按孔位计算配液量。设计传统流式面板时，它还会提示发射峰相近的染料组合。

![LabRhytm 的 96 孔板布局和染色矩阵，左右两侧显示同一批样本和对照](docs/screenshots/labrhytm-zh.png)

*图中 B2 和 B3 孔分别是 CD4 和 CD25 的缺一色（FMO）对照。*

上机后，在 **CytoRhytm** 中打开仪器导出的 FCS 文件。对照 LabRhytm 里的孔板布局，找到每管样本对应的对照，逐管核对圈门。

### 安装与使用

双击下载的 `.dmg`，把 **CytoRhytm** 拖到同一窗口中的「应用程序」，然后推出磁盘映像。启动或切回应用时，软件会在后台检查 GitHub 正式版，每 24 小时最多自动检查一次。发现新版时，底部状态栏会显示下载入口，下载与安装由你决定。在 **CytoRhytm** 菜单可关闭 **自动检查更新**，也可手动选择 **检查更新…**。

按[构建步骤](#build-for-macos)在仓库根目录运行命令，即可打开两管合成样本。需要 Apple 芯片 Mac、arm64 Python 3.11 和 Xcode 命令行工具。构建时固定使用 macOS 14 版 MLX 和 Metal 着色器，目前仅在 macOS 27 上实测。首次启动按本机偏好选择简体中文或英文，在右上角 **⋯ → 设置**（⌘,）可切换语言，选择跟随系统、浅色或深色外观，并检查更新。偏好保存在本机，导出图片保持白底。

![在 Mac 工作区并排比较通道顺序不同的两管合成样本](docs/screenshots/board.png)

在 **分析 → 分群** 中选择 **分群 + UMAP**，选中两管样本，父门设为全部事件。分群和 UMAP 都只勾选 **Signal 1–6**。分群选择 **K-means**，设置 **K = 4**，训练抽样选全量，UMAP 总 N 设为 100,000。运行后在 UMAP 视图按聚类簇着色。聚类依据变换和标准化后的六个通道计算，颜色通过样本 ID 和原始行号对应到图中的每个点。

首次新建 UMAP 时，点击「开始编译」。本机准备预计需要 1–3 分钟，只使用合成数据。仅更新界面时可继续使用本机保存的编译文件。旧项目保留原坐标。即使种子相同，Adam 重新拟合的结果也可能与旧版 MLX 坐标不同。

**比较群体比例时，用各管父门内的全部事件作分母。** 这里 A 管的分母是 52,000，B 管的分母是 64,000。UMAP 预览每管抽取 50,000 个事件，框选和 UMAP 导出只覆盖抽中的事件。将 UMAP 抽样设为全量，可对全部 116,000 个事件联合降维。

新项目逐管识别并应用有效的文件内补偿矩阵，补偿后的通道显示 `Comp-`。检测到已补偿、已解混、光谱数据或文件明确禁用补偿时会跳过。若已处理的文件缺少识别标记，可在圈门页底部选择 **跳过文件内矩阵**。在 **分析 → 补偿** 中可微调残余溢出。详见[补偿设置](docs/macos.md)。默认共用门树，也可为单管设置独立策略。

在 **分析 → 分群** 中可选择 FlowSOM 或 K-means。编辑门后，原统计表保留历史结果，可另算新表。普通排图随门更新，支持 Excel、CSV 和 PNG 导出。导入 FlowJo WSP 时，工作台会列出未匹配的样本、不支持的门及重算计数差异，保留原工作区文件。

通过 **导出 → [导出到 R / Python…](docs/macos.md#导出到-r--python)** 保存所有样本的事件表、门归属、所选 UMAP 坐标和聚类标签。文件夹内附 R 和 Python 读取脚本，支持核对样本和分群计数。

保存项目后请保留原始 FCS 的内容和位置。分享项目或导出文件前，检查其中的样本名和本地路径。

保存后，UMAP 坐标、逐事件分群和固定子门成员在本机长期保留，与[可清理的门和绘图缓存](docs/architecture.md#项目重开缓存)分开。备份或跨电脑迁移请选择 **文件 → 打包项目和分析结果**，另行复制原始 FCS。含外部结果的项目需要支持格式 8 的版本。可在 **文件 → 管理本机数据** 中查看占用、关联已有项目并手动将不再需要的结果移到废纸篓。

### 如何复核结果

[验证记录](docs/validation.md)列出了数据来源、参数和复核脚本。

- **FlowSOM 标准模式**。v0.4.0 使用 6 管公开 PBMC 数据、29 个标记，以相同的 3 万事件预处理矩阵和种子 42 独立训练。全部 2,947,438 个事件的节点及分群编号与 R FlowSOM 2.14.0 一致。这项验证衡量软件实现的一致性，细胞类型判定仍需独立标注。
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

CytoRhytm uses [FlowIO](https://github.com/whitews/FlowIO) for FCS input, [FlowUtils](https://github.com/whitews/FlowUtils) for compensation and transforms, and [NumPy](https://numpy.org/) and [SciPy](https://scipy.org/) for numerical analysis. [umap-learn](https://github.com/lmcinnes/umap) fits the embedding. [MLX](https://github.com/ml-explore/mlx) accelerates clustering on Metal. See the pinned versions for the [engine](requirements-engine.txt) and [desktop worker](requirements-umap.txt).

The WSP biexponential transform draws on FlowKit 1.3.2. See its [BSD 3-Clause license](third_party/FlowKit-LICENSE.txt).

## License

Copyright © 2026 CytoRhytm contributors · [GPL-3.0-only](LICENSE) · [Notice](NOTICE) · [Brand policy](TRADEMARKS.md)

CytoRhytm’s original code and documentation use the GNU General Public License, version 3 only. Contributors retain their copyrights and submit their work under the same license. Third-party components keep their own licenses.

**The official CytoRhytm app will always be free. Beware of third-party resellers.**

When distributing binaries, provide the corresponding source under the GPL, preserve notices and identify modifications and their dates. The software license grants no trademark rights. Please distinguish unofficial builds from official releases.

CytoRhytm 自有代码和文档采用 [GNU 通用公共许可证第 3 版](LICENSE)（仅限第 3 版）。贡献者保留著作权，提交的贡献适用同一许可。第三方组件沿用各自的许可证。

**CytoRhytm 官方永久免费，谨防第三方倒卖。**

分发二进制版本时，请按 GPL 提供对应源码、保留相关声明，并标明修改及日期。软件许可不授予商标权。发布非官方版本时，请按[品牌使用规则](TRADEMARKS.md#cytorhytm-品牌使用规则)明确区分来源。
