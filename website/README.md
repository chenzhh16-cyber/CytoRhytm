# CytoRhytm 网页和 Mac 发布

直接打开 [cytorhytm/index.html](cytorhytm/index.html) 即可预览。上线时只把 `cytorhytm/` 目录下的静态资源放在站点的 `/cytorhytm/` 路径。页面不请求分析接口。支持 `?lang=zh-Hans`、`zh-Hant`、`en` 和 `es`。本地保存语言与外观偏好。

官方版永久免费，永久开源。[config.js](cytorhytm/js/config.js) 中的 `CYTO_REPO` 指向[公开源码仓库](https://github.com/chenzhh16-cyber/CytoRhytm)，首屏主按钮、顶部导航、复测方法和开源区共用该地址。页脚保留 GPLv3 原文和[品牌使用规则](../TRADEMARKS.md)。安装包只在 GitHub Releases 发布，并保留各版本对应的完整源码和构建脚本。

官网使用 [labrhytm-web](https://github.com/chenzhh16-cyber/labrhytm-web) 的 `main` 部署。顶部 LabRhytm 入口在宽屏和手机上均保留当前语言。官网 Worker 和客户端共用 [i18n.js](cytorhytm/js/i18n.js) 及 [metadata.js](cytorhytm/js/metadata.js)。发布后检查默认页和四个语言网址在关闭 JavaScript 时的正文、标题、规范网址和语言互链。检查官网 [站点地图](https://labrhytm.com/sitemap.xml) 中的五个网址和六张产品截图。

## 页面验证

在安装了 Playwright 和 Google Chrome 的环境中运行 `node website/check.cjs`。测试只打开本地文件，检查 16 种屏宽、4 种语言、深浅外观、转盘、图集、放大、键盘、双图联动、本地分析说明、LabRhytm 入口和开放科学原句。

- 首页外圈为装饰性点阵。图集取自原生 Mac 窗口中的合成样本。更新截图时只使用 [示例生成器](../examples/make_workbench.py) 生成的数据。
- 双图来自同一次 10 万事件联合 UMAP 预览。网页每管再抽取 6,000 个事件，显示 6 个信号通道拟合后的坐标、原始 FSC-A 和 SSC-A、K-means 分群及管号。计数只反映当前网页子集。切换样本不重新拟合。网页不包含 FCS 原文件、项目路径或样本标识。
- 用原生应用导出上述示例的 UMAP CSV 后，可从仓库根目录执行 `.cytorhytm/bundle-env/bin/python website/demo.py <合成样本目录> <umap.csv>` 重建数据。脚本校验两管合成 FCS 的摘要与 CSV 中的样本标识。
- GPU 计时来自独立的 [v0.3 公开样本验证](../docs/validation.md)，与网页示例分开。
- LabRhytm 的流式配色图来自官网仓库的 `assets/screenshots/flow-zh.png` 和 `flow-en.png`，使用相同的语言映射。两站跳转保留语言选择。

## GitHub Releases

官网保留 GitHub 仓库入口，移除安装包直链、固定版本链接和下载元数据。应用菜单「前往 GitHub 下载…」在浏览器中打开 [GitHub 最新发布页](https://github.com/chenzhh16-cyber/CytoRhytm/releases/latest)，无需应用内更新服务。

1. 按 [构建说明](../README.md#build-for-macos) 准备环境。确认 [Info.plist](../macos/Info.plist) 版本与构建号，设置 `DEVELOPER_ID_APPLICATION` 为完整证书名称，执行 `bash macos/build.sh --release`。签名产物为 `build/direct/CytoRhytm.app`。Apple 芯片 Mac 共用同一安装包，最低系统为 macOS 14。
2. 确认向 Apple 提交公证后，设置 `NOTARY_PROFILE` 为钥匙串配置名称并运行 `bash macos/notarize.sh`。也可提供 `NOTARY_KEY_PATH`、`NOTARY_KEY_ID` 和 `NOTARY_ISSUER`。脚本检查签名和兼容性，提交公证，附加票据并检查 Gatekeeper，在 `build/direct/<构建号>/` 生成 DMG 和 `SHA256SUMS.txt`。
3. 在 GitHub Releases 发布与源码标签对应的 DMG 和校验文件。构建和公证脚本均不发布文件。历史安装包和旧客户端清单独立保留。
