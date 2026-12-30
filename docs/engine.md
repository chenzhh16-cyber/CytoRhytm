# v0.1 分析内核

用 Python 3.11 在项目根目录运行。首次安装和合成示例见 [README](../README.md)。使用独立的 `.venv-engine` 环境，分析期间无需网络。命令行与 Mac 工作台共用圈门内核。

## 跨平台复核

[Engine CI](../.github/workflows/engine.yml) 在 macOS arm64、Ubuntu 和 Windows 上运行 CPU 测试和同一份 CLI 示例。macOS 还编译并检查多边形和 SOM 两个 C 库。Linux 和 Windows 使用 NumPy/SciPy 路径。CI 不验证桌面界面、Metal 或 MLX UMAP。两项依赖 POSIX 权限和文件映射行为的桌面缓存测试只在 macOS 和 Linux 运行。

在已激活的 Python 3.11 虚拟环境中，以下命令适用于三个系统。要在 Mac 上同时复核原生加速，先运行 `bash macos/build-polygon.sh` 和 `bash macos/build-som.sh`。

```sh
python -m pip install -r requirements-engine.txt
python -m tests.check_cli_parity --out .cytorhytm/cli-report.json
python -X utf8 -m unittest discover -s tests -v
```

脚本用两份通道顺序不同的合成 FCS 调用 `inspect` 和 `analyze`，逐行核对事件键、门归属与计数。两管各有 6 个事件，Cells、Subset 和 Q2 分别为 5、4 和 2。脚本将通道、事件和统计三张表规范化为 JSON，与同一份参考摘要比较。输出路径会被覆盖。该对照只涵盖示例中的分析方案。

## 检查自己的数据

把同面板、已脱敏的 FCS 放在本机。可选用项目内的 `.cytorhytm/samples/` 目录。Git 会忽略 `.cytorhytm/` 和 FCS 文件，但其他同步工具可能备份这些目录。结果含原文件名、通道信息和逐事件归属，请按原始数据的要求保管。

```sh
mkdir -p .cytorhytm/samples
.venv-engine/bin/python -m engine inspect .cytorhytm/samples/*.fcs --out .cytorhytm/check-01
```

省略 `--out` 时只在终端显示 JSON。要单独核对有冲突的样本，把通配符换成该文件路径。每次导出都使用新目录，内核不会覆盖已有结果。

1. 核对 `manifest.json` 中每个样本的文件名、事件总数、探测器名、标记物名和 `spill_keywords`。后者仅表示文件中是否有 SPILL 或 SPILLOVER 字段，不能据此判断仪器是否已补偿。
2. 在 `channels.csv` 查看跨样本通道对照。第一份文件决定面板顺序，列号从 1 开始。按探测器名 `$PnN` 精确对齐，校验 `$PnS` 和单位，保留空标记物。时间、FSC、SSC 单独标记，其他通道标为 `signal`，其中可能有辅助参数。不会从名称猜出抗体。
3. 样本 ID 由文件内容生成。事件键为 `sample_id` 与从 **0** 开始的 `row_index`。改文件名不改身份。字节相同的重复文件、缺列、多列、重名或不一致的面板会阻止批量运行。

## 编写分析方案

复制[示例 JSON](../examples/plan.json)到自己的工作目录，再按实际面板修改。示例门限只对示例数据有已知答案。所有变换和门的通道参数都使用探测器名。允许 `gates` 为空数组，未列入 `transforms` 的通道保持校正后的数值。

桌面端导出的门可包含 `axis_transforms`。每个门按绘制时的标度单独计算，优先使用校正后的通道数据。此字段中的 `identity` 保留原始单位，`log10` 仅接受正值，另支持 Logicle 和 asinh。区间门只使用对应轴的变换。项目使用同一通道绘制不同标度的门时，请保留这些字段。

### 补偿

每次从只读原件开始。先保留解码后的原值，再按 [FlowIO 的采集预处理](https://flowio.readthedocs.io/en/latest/api.html)处理增益、采集标度和时间，之后才补偿、变换和圈门。分析方案必须显式给出 `compensation`。

| 输入状态与操作 | `compensation` 值 |
|---|---|
| 已补偿，跳过基础补偿 | `{"state":"compensated"}` |
| 未补偿，使用文件自带的矩阵 | `{"state":"uncompensated","source":"embedded"}` |
| 未补偿，本次明确跳过补偿 | `{"state":"uncompensated","source":"none"}` |
| 未补偿，提供外部溢出矩阵 | `{"state":"uncompensated","source":"explicit","detectors":["PE-A","FITC-A"],"matrix":[[1,0.25],[0.125,1]]}` |
| 待确认，阻止继续计算 | `{"state":"unknown"}` |

外部矩阵行列均按 `detectors` 排列。使用原始溢出矩阵，内核按名称找到对应列后求解，其他列保持不变。若不同样本状态不同，可在方案顶层给出 `per_sample` 对象，键用检查结果中的样本 ID，值为该样本完整的补偿设置。内核无法自动识别已被其他软件处理但未标明的数据。

桌面端新项目默认使用 `auto`，将逐管判断的结果写入导出方案的 `per_sample`。命令行仍要求显式设置补偿状态。可选的 `compensation.residual` 含 `detectors` 和 `matrix`，用于基础处理之后的额外微调，单位矩阵表示无变化。文件里系数为比例，界面以百分数显示。项目重算时始终从原件开始。

### 变换与门

变换作用于指定通道，保留负值，不做截断。每个通道在一次分析中使用一种变换，所有门均引用此坐标空间。

| `transforms` 中某通道的配置示例 | 计算方式 |
|---|---|
| `{"kind":"logicle","t":262144,"m":4.5,"w":0.5,"a":0}` | 调用 [FlowUtils Logicle](https://flowutils.readthedocs.io/en/latest/transforms.html) |
| `{"kind":"asinh","cofactor":5}` | `arcsinh(x / cofactor)`，要求 cofactor 大于零 |
| `{"kind":"linear","t":262144,"a":0}` | `(x + a) / (t + a)` |

在 `gates` 中按父门在前的顺序填写共享门。顶层可选 `sample_gates` 按样本 ID 指定完整的独立门树，替代该管的共享门。每个门需要唯一的 `id`、`kind`、`x`、`y`。省略 `parent` 时使用根门 All，子门成员始终限于父门。

- `rectangle` 使用 `bounds: [xmin, xmax, ymin, ymax]`，默认包含边界。设置 `upper_inclusive` 为 `false` 时不含两个上界。
- `ellipse` 使用同样的四个边界定义与坐标轴对齐的外接矩形，包含椭圆边界。
- `rangeX` 和 `rangeY` 使用 `bounds: [min, max]`，仅对所选轴判断闭区间。另一轴用于重现当时的二维视图。
- `lasso` 保存自由绘制的轮廓顶点，采用与 `polygon` 相同的成员判断规则。
- `polygon` 使用 `vertices` 存放至少三个不共线的二维顶点，按奇偶规则计算，包含恰好落在边上的点。
- `quadrant` 使用 `cuts: [x0, y0]` 和 `region`。Q1、Q2、Q3、Q4 分别为左上、右上、右下、左下，等于阈值归入右侧或上侧。

## 运行与导出

把按自己样本填写的方案保存为 `.cytorhytm/my-plan.json`，然后执行

```sh
.venv-engine/bin/python -m engine analyze .cytorhytm/samples/*.fcs --plan .cytorhytm/my-plan.json --out .cytorhytm/run-01
```

| 输出 | 核对方式 |
|---|---|
| `manifest.json` | 文件 SHA-256、通道来源列、采集参数、引擎与依赖版本、完整方案、实际补偿矩阵及统计 |
| `channels.csv` | 面板列号对应每个文件的原始列号 |
| `statistics.csv` | 每样本每个门的计数、父门分母、占父门和占全部百分比。分母为零时 CSV 留空，JSON 为 null |
| `events.csv` | 每个原始事件一行，按样本 ID 和原始行号定位。每个门一列，1 表示在门内，0 表示在门外，空白表示此管未定义该门 |

前两项也可通过 `inspect --out` 生成，此时尚未应用分析方案。遇到错误时查看终端信息，批次不会交付部分样本的结果。支持 FCS 2.0、3.0、3.1 和 3.2 的单数据集列表模式。异常偏移、多数据集、非有限读数会被拒绝。v0.1 不读取 FlowJo 工作区、自动推导补偿矩阵或执行 UMAP。

### FCS 版本与读数

- 3.0 和 3.1 继续使用原有的 FlowIO 和浮点快速读取路径。2.0 和 3.2 单独解析文件布局，纯单精度面板复用同一快速路径。各版本共用读数换算、补偿、圈门和统计。
- 2.0 采用 HEADER 定位数据区。缺少 `$TOT` 时，只按完整的定长记录推算事件数。旧式 `$DFCiTOj` 或 `$COMP` 会触发 `import_review=legacy`。非时间整数通道缺少 `$PnE` 时不推测对数放大，记录 `import_review=unscaled`。两种情况均跳过自动补偿，分析前请核对采集设置。
- [3.2](https://doi.org/10.1002/cyto.a.24225) 允许省略 `$MODE`，按 `$PnDATATYPE` 和 `$PnB` 解码每列，保留整数和双精度。浮点读数不再除以增益。通道键仍用 `$PnN`，缺少 `$PnS` 时采用 `$PnANALYTE`。多个特征可共享标记名称，跨管仍要求逐个通道的标记、单位匹配。
- 新增版本支持 32/64 位浮点与 8/16/32/64 位无符号整数，按大端或小端读取。超过 2⁵³ 的整数、非支持位宽、压缩数据、直方图和冲突的偏移会报错。
