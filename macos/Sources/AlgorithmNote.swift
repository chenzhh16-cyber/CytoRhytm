import Foundation

struct AlgorithmNote {
    let title, detail:String
    let source:URL
    let paper:URL?
    let library:(name:String,url:URL)?

    private init(_ title:String, _ detail:String, _ path:String,
                 paper:String? = nil, library:(String,String)? = nil) {
        self.title = title
        self.detail = detail
        source = GitHubUpdate.repository.appendingPathComponent("blob/main/\(path)")
        self.paper = paper.flatMap(URL.init(string:))
        self.library = library.flatMap { name, address in URL(string:address).map { (name,$0) } }
    }

    static func catalog(_ m:Workspace) -> [Self] {
        let tr = m.tr
        return [
            Self(tr("Joint UMAP","联合 UMAP"),tr(
                "umap-learn builds a neighbor graph, initializes the map recursively and optimizes the 2D coordinates with Adam on the CPU. Sampled maps show only the selected events.",
                "umap-learn 构建近邻图，递归初始化二维坐标，再用 Adam 在 CPU 上优化。抽样绘图时，图中只包含抽中的事件。"),
                "engine/reduction.py",paper:"https://joss.theoj.org/papers/10.21105/joss.00861",
                library:("umap-learn","https://github.com/lmcinnes/umap")),
            Self("FlowSOM",tr(
                "An online self-organizing map learns prototypes from marker channels. Standard mode uses 100 rounds of consensus clustering. Fast mode groups prototypes directly by average linkage.",
                "用所选标记通道训练在线自组织映射。标准模式对节点做 100 轮共识聚类，快速模式直接按平均连接法对节点做层次聚类。"),
                "engine/clustering.py",paper:"https://doi.org/10.1002/cyto.a.22625"),
            Self("K-means",tr(
                "K-means++ seeds the centers in marker space. Lloyd’s algorithm alternates between assigning events to the nearest center and updating each center to its cluster mean.",
                "在标记通道空间中用 K-means++ 选取初始中心。Lloyd 算法将事件分配给最近的中心，再用各簇均值更新中心，反复迭代。"),
                "engine/clustering.py",paper:"https://research.google/pubs/k-means-the-advantages-of-careful-seeding/"),
            Self(tr("Cluster profiles and stability","分群表型与稳定性"),tr(
                "Counts and marker medians include all assigned events in the parent gate, even after sampled training. Optional stability checks compare three seeds using the adjusted Rand index (ARI).",
                "即使抽样训练，计数和标记中位数也覆盖父门内全部已分配的事件。可用三个随机种子重复训练，通过调整兰德指数（ARI）比较分群结果。"),
                "engine/clustering.py"),
            Self(tr("Compensation and scaling","补偿与坐标变换"),tr(
                "FlowUtils applies the spillover matrix and the Logicle transform. Other scales include linear, log₁₀, asinh and wide Logicle. Already unmixed data skip compensation.",
                "FlowUtils 用溢出矩阵进行补偿，并提供 Logicle 变换。还可选线性、log₁₀、反双曲正弦（asinh）或宽 Logicle 标度。已解混数据跳过补偿。"),
                "engine/analysis.py",library:("FlowUtils","https://github.com/whitews/FlowUtils")),
            Self(tr("Gating","圈门"),tr(
                "Geometric tests identify events inside rectangles, ellipses, polygons, quadrants and ranges. Sample identifiers and original row numbers link each selection to its source.",
                "通过几何判定筛选落在矩形、椭圆、多边形、象限或指定区间内的事件。按样本标识和原始行号追溯每个事件。"),
                "engine/gates.py"),
            Self(tr("Scatter and density plots","散点图与密度图"),tr(
                "Events are binned by pixel. Point coverage sets opacity. Density colors use a Gaussian-weighted neighborhood on a logarithmic scale. Metal renders the plot with a CPU fallback.",
                "将事件按像素分箱，以点的覆盖程度决定透明度。密度图对邻近像素的计数做高斯加权，再按对数标度着色。优先使用 Metal 绘图，也支持 CPU。"),
                "macos/Sources/Raster.swift"),
            Self(tr("UMAP sampling","UMAP 抽样"),tr(
                "A total sample size is split evenly across tubes, redistributing unused slots from smaller tubes. Per-tube limits are also supported. Sampling uses a random seed and draws without replacement.",
                "按总数抽样时，各管平分名额，小样本用不完的名额再分给其他管。也可指定各管的抽样量。按随机种子做不放回抽样。"),
                "engine/reduction.py"),
            Self(tr("Acquisition quality","采集质控"),tr(
                "With valid timestamps, binned counts reveal gaps and rate changes. Bin medians, median absolute deviation (MAD) and interquartile ranges help flag signal shifts.",
                "时间有效时，按时间分箱检查采集中断和速率变化。结合各箱中位数、中位数绝对偏差（MAD）和四分位距标记信号漂移。"),
                "engine/quality.py"),
            Self(tr("Population statistics","群体统计"),tr(
                "Gate counts determine frequencies and overlap. Channel summaries include means, medians, percentiles and coefficients of variation. Mode and graph geometric mean use 1,024 bins on the plot scale.",
                "按门内计数计算频率和重叠比例。通道统计包括均值、中位数、百分位数和变异系数。众数与图形几何均值按图轴标度划分为 1,024 个区间计算。"),
                "engine/statistics.py"),
            Self(tr("Cell assays","专项统计"),tr(
                "Boolean operations combine gates. Fluorescence differences and ratios use a control mean or median. A control percentile sets the positivity threshold. Absolute counts use volume or beads. Apoptosis uses four quadrants.",
                "布尔运算组合多个门。按对照的均值或中位数计算荧光差值和比值，按对照百分位数确定阳性阈值。按体积或计数微球计算绝对数量，按四象限统计凋亡。"),
                "engine/assay.py"),
            Self(tr("Group comparisons","组间比较"),tr(
                "Options include Welch or paired t-tests, Welch or repeated-measures ANOVA, Mann–Whitney, Wilcoxon signed-rank, Kruskal–Wallis and Friedman tests. Multiple pairwise comparisons use Holm correction.",
                "根据组数、配对和分析选项，使用 Welch 或配对 t 检验、Welch 或重复测量方差分析、Mann–Whitney、Wilcoxon 符号秩、Kruskal–Wallis 或 Friedman 检验。多组两两比较采用 Holm 校正。"),
                "engine/group_comparison.py"),
            Self(tr("Cluster differences","分群差异"),tr(
                "Two-sided Welch t-tests compare biological samples. Benjamini–Hochberg correction controls the false discovery rate across tests.",
                "以生物学样本为单位做双侧 Welch t 检验，使用 Benjamini–Hochberg 方法校正多重检验，控制错误发现率。"),
                "engine/differential.py"),
            Self(tr("Correlations and PCA","相关性与主成分分析"),tr(
                "Pearson correlation measures linear association and Spearman correlation compares ranks. PCA uses singular value decomposition (SVD) of standardized features.",
                "Pearson 相关衡量线性关联，Spearman 相关比较秩次。对标准化特征矩阵做奇异值分解（SVD），得到主成分（PCA）。"),
                "engine/quality.py"),
            Self(tr("Cell cycle","细胞周期"),tr(
                "Exploratory fitting uses bounded, weighted least squares. Two Gaussian peaks model G0/G1 and G2/M, with a Gaussian-smoothed uniform component for S phase.",
                "用带边界约束的加权最小二乘法探索性拟合 DNA 直方图。两个高斯峰分别表示 G0/G1 和 G2/M 期，高斯平滑后的均匀分布表示 S 期。"),
                "engine/explore.py"),
            Self(tr("Cell proliferation","细胞增殖"),tr(
                "Dye dilution peaks are separated at midpoints on a log₂ scale. Precursor estimates assume binary division and equal recovery across generations.",
                "在 log₂ 标度上，以相邻染料稀释峰的中点划分代次。假定细胞每次一分为二且各代回收率相同，反推起始细胞数。"),
                "engine/proliferation.py")
        ]
    }
}
