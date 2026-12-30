# 用 MCP 探索 CytoRhytm 项目

在 Mac 上打开项目，选择 **CytoRhytm → 设置（⌘,）→ MCP 连接**，打开共享。服务只监听本机，默认地址为 `http://127.0.0.1:48639/mcp`。关闭共享、切换项目或退出应用都会停止服务并清空临时建议。应用启动时默认关闭。

关闭共享后可修改端口（1024–65535），本机会记住有效端口。点击 **恢复默认** 可切回 48639。若端口被其他工具占用，请换一个端口再开启共享。改端口后请重新复制 Codex 配置，或在客户端更新地址中的端口号。

## 连接客户端

- **Codex**　点击 **复制 Codex 配置**，把复制的配置加入个人 `~/.codex/config.toml`。已有 `[mcp_servers.cytorhytm]` 时替换该段，避免重复。重启客户端后用 `/mcp` 检查连接。配置含密钥，请勿放进项目或提交到版本库。
- **其他本机客户端**　选择 Streamable HTTP，填写共享开启后面板显示的地址。点击 **复制 Authorization**，把完整内容粘贴到 `Authorization` 请求头。客户端仅接受令牌时去掉开头的 `Bearer `。
- 密钥保存在 Mac 钥匙串。**重置密钥** 后重新复制配置，旧密钥失效。保持应用打开。网页或远程执行环境通常无法直接访问这台 Mac 的回环地址。

## 可以直接试的请求

> 先列出当前 FlowSOM 分群。给出每群的数量、占父门比例、各管差异和特征标记。结合当前 UMAP，逐群提出候选细胞类型，把支持依据、矛盾证据和缺少的标记发回分群页。证据不足的群标为未定。

> 检查我在 UMAP 上框选的区域覆盖了哪些群，分别列出框选事件数、图上事件数和完整父门中的群大小。将最可能混合的两个群单独高亮，并用面板中的相关标记逐个着色检查。

> 读取样本名，按我的实验设计拟一份分组清单，先列出不确定的对应关系。确认后写入分组和重复编号，统计各管指定门的占比和荧光中位数，按生物学重复比较并导出 Excel。

通过 **分群 → AI 候选** 查看客户端发回的临时建议。点击某个候选高亮群体，核对热图和原始通道。临时建议不写入项目。创建固定子门时使用该群实际归属的全部事件，UMAP 抽样不改变分群计数。没有可用的标记名称时，需要先明确检测器对应的抗体、物种和组织。单列颜色、群中位数及二维坐标都不能单独证明阳性、共表达或细胞身份。

## 权限和工具

| 权限 | 工具 |
| --- | --- |
| 共享当前项目 | `explore_project`、`list_samples`、`gate_tree`、`list_tables`、`read_table` |
| 查看分析和临时建议 | `cluster_profiles`、`cluster_frequencies`、`umap_view`、`suggest_cell_types`、`task_status` |
| 运行分析 | `run_analysis`、`refine_clusters`、`highlight_clusters`、`show_marker_umap`、`run_statistics`、`compare_groups`、`cancel_task`、`export_results` |
| 修改项目，逐次在应用内确认 | `assign_groups`、`create_cluster_gate`、`edit_gate`、`adjust_compensation`、`delete_table`、`save_project` |

- 样本名、分组名和生物学重复编号需要单独开启。默认用 T1、T2 代表样本，G1、G2 代表分组。分组更新后重新查询对应关系。原始 FCS、文件路径、指纹、逐事件坐标及归群数组不会作为工具结果提供。门名、通道标签和图片仍可能包含敏感信息，外部客户端可以把结果发送至其模型服务商。
- 分群和 UMAP 通过独立的运行 ID 关联。历史结果会标示为非当前结果。已保存的统计表是快照，改门后应新算一张。跨管汇总的表型和分组内独立的生物学重复使用不同权重。
- 长任务返回任务 ID。用 `task_status` 核对完成、取消和失败。待确认不代表已经执行。重切 SOM、合并分群或增加表型标记均保留原分析。合并或重切前先选中来源分群。
- CSV 导出指定统计表或分群摘要，Excel 汇集全部已计算统计表，PNG 导出当前支持的图。由用户在系统对话框选择目标，导出文件中可能包含样本名。
- 单管门编辑支持创建、替换矩形和删除门分支。补偿微调以百分数修改一个非对角系数。没有任意路径读写或执行脚本的接口。

## 删除 UMAP

在 **UMAP** 页选择记录，点击上方废纸篓。确认框显示该次分析的点数和关联排图数量。确认后移除这次坐标、框选及引用这张图的排图项，其他 UMAP、已生成的成员子门、分群和源文件保留。保存项目后更改持久化。磁盘上可能还有其他项目共用的结果文件，可通过 **文件 → 管理本机数据** 核对并清理。MCP 没有删除 UMAP 的接口。

## 开发验证

生成一次性合成样本，构建测试包后调用内置的 MCP 联调。需要 macOS 图形会话时加 `--sheets`，验证本机 GPU 时加 `--gpu`。测试在样本目录写入临时项目和工作簿。

```sh
.venv-engine/bin/python -c 'from examples.make_workbench import create; create("build/mcp-demo",sizes=(1000,1000),with_time=True)'
bash macos/build-worker.sh
bash macos/build.sh --mcp-test
build/MCPTest.app/Contents/MacOS/CytoRhytm "build/mcp-demo/Two tubes.cytorhytm" --gpu --sheets
```
