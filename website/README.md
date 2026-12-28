# CytoRhytm 网页和 Mac 更新

直接打开 [cytorhytm/index.html](cytorhytm/index.html) 即可预览。上线时只把 `cytorhytm/` 目录下的静态资源放在站点的 `/cytorhytm/` 路径。页面不请求分析接口。支持 `?lang=zh-Hans`、`zh-Hant`、`en` 和 `es`。本地保存语言与外观偏好。

官方版永久免费，永久开源。[config.js](cytorhytm/js/config.js) 中的 `CYTO_REPO` 指向[公开源码仓库](https://github.com/chenzhh16-cyber/CytoRhytm)，顶部导航、复测方法和开源区共用该地址。页脚保留 GPLv3 原文和[品牌使用规则](../TRADEMARKS.md)。每次提供安装包下载时，在同一下载位置标出该构建对应的完整源码和构建脚本，保留旧版本对应的源码。

官网使用 [labrhytm-web](https://github.com/chenzhh16-cyber/labrhytm-web) 的 `main` 部署。顶部 LabRhytm 入口在宽屏和手机上均保留当前语言。官网 Worker 和客户端共用 [i18n.js](cytorhytm/js/i18n.js) 及 [metadata.js](cytorhytm/js/metadata.js)。发布后检查默认页和四个语言网址在关闭 JavaScript 时的正文、标题、规范网址和语言互链。检查官网 [站点地图](https://labrhytm.com/sitemap.xml) 中的五个网址和六张产品截图。

## 页面验证

在安装了 Playwright 和 Google Chrome 的环境中运行 `node website/check.cjs`。测试只打开本地文件，检查 16 种屏宽、4 种语言、深浅外观、转盘、图集、放大、键盘、双图联动、本地分析说明、LabRhytm 入口和开放科学原句。

- 首页外圈为装饰性点阵。图集取自原生 Mac 窗口中的合成样本。更新截图时只使用 [示例生成器](../examples/make_workbench.py) 生成的数据。
- 双图来自同一次 10 万事件联合 UMAP 预览。网页每管再抽取 6,000 个事件，显示 6 个信号通道拟合后的坐标、原始 FSC-A 和 SSC-A、K-means 分群及管号。计数只反映当前网页子集。切换样本不重新拟合。网页不包含 FCS 原文件、项目路径或样本标识。
- 用原生应用导出上述示例的 UMAP CSV 后，可从仓库根目录执行 `.cytorhytm/bundle-env/bin/python website/demo.py <合成样本目录> <umap.csv>` 重建数据。脚本校验两管合成 FCS 的摘要与 CSV 中的样本标识。
- GPU 计时来自独立的 [v0.3 公开样本验证](../docs/validation.md)，与网页示例分开。
- LabRhytm 的流式配色图来自官网仓库的 `assets/screenshots/flow-zh.png` 和 `flow-en.png`，使用相同的语言映射。两站跳转保留语言选择。

## 官网直发版

普通 `bash macos/build.sh` 保留离线开发流程。直发版单独构建，使用 [Sparkle 2](https://sparkle-project.org/documentation/)。首次需要下载框架，构建脚本会核对固定版本和 SHA-256。官网和 GitHub 更新均由用户在 CytoRhytm 菜单手动检查。启动时会关闭旧版保留的自动检查设置。官网更新安装前由用户确认。应用不向更新服务发送实验数据。

在已有本地分析进程归档 `.cytorhytm/worker.tar` 的情况下，执行 `bash macos/Tests/Updates.sh`。测试在临时目录内使用一次性密钥，生成并验签更新清单和 ZIP。随后用 Sparkle 客户端通过回环地址检测新版本和相同版本，不下载安装。

首次直发前准备 [Developer ID Application 证书](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/)、notarytool 的钥匙串配置和独立的 Sparkle 密钥。使用 [updates.sh](../macos/updates.sh) 对应版本的官方 `bin/generate_keys --account org.cytorhytm.desktop` 在钥匙串中生成一次并安全备份。后续发布沿用相同密钥。私钥不放入仓库或发布物。

1. 递增 [Info.plist](../macos/Info.plist) 的 `CFBundleVersion`。设置环境变量 `DEVELOPER_ID_APPLICATION` 为完整证书名称，执行 `bash macos/build.sh --release`。输出为 `build/direct/CytoRhytm.app`。当前直发版按内置 MLX 二进制的最低系统版本要求 macOS 27.0、Apple 芯片。
2. 确认要向 Apple 提交公证后，设置 `NOTARY_PROFILE` 为本机配置名称并运行 `bash macos/notarize.sh`。也可从环境变量提供团队密钥路径 `NOTARY_KEY_PATH`、密钥 ID `NOTARY_KEY_ID` 和签发者 ID `NOTARY_ISSUER`。脚本将已签名的应用交给 Apple 公证，附加公证票据、检查 Gatekeeper 并生成 Sparkle 更新文件，保存在 `build/direct/<构建号>/`。
3. 发布时先将 ZIP 放到 `https://downloads.labrhytm.com/cytorhytm/<构建号>/`，核对下载文件的 SHA-256，再把原样签名的 `appcast.xml` 放到 `https://labrhytm.com/cytorhytm/appcast.xml`。保留原有版本安装包。更新网页静态文件时保留该清单，不对 XML 做内容重写。可把相同的 ZIP 同步到 GitHub Releases 作为手动下载备份。
4. 用上一版和当前版分别验证更新提示，实际走完一次升级、重启与离线打开项目。构建和公证脚本均不向网站、对象存储或 GitHub 发布。
