# <img src="docs/macubernetes.png" width="56" height="56" align="absmiddle" alt=""> Macubernetes

[English](README.md) · **简体中文**

**精美的 macOS 原生界面，响应迅速，操作丝滑。** 支持 macOS 15 及以上版本。

Macubernetes 用 SwiftUI 和 AppKit 打造。这是 K8s 驾驶员在 Mac 上最好用的可视化工具，**没有之一。**

发版前，按 ⌘1、⌘2 在测试和生产之间切换，把两边的 Deployment 放在一起对比。镜像要换，生产的副本数要留。直接在原标签页改 YAML，按 ⌘S 保存。上线后，在同一个窗口里查事件、看节点状态、开终端验证服务。

**0.4.5 · Build 19** · [官网与截图](https://vibecodingworks.github.io/macubernetes/) · [发行说明](https://github.com/vibecodingworks/macubernetes/releases/tag/v0.4.5) · [使用指南](docs/M3.md) · [验收记录与 SHA-256](docs/ACCEPTANCE-M3.md)

[下载 Apple Silicon 版（arm64）](https://github.com/vibecodingworks/macubernetes/releases/download/v0.4.5/Macubernetes-0.4.5-macOS-arm64.dmg)　·　[下载 Intel 版（x86_64）](https://github.com/vibecodingworks/macubernetes/releases/download/v0.4.5/Macubernetes-0.4.5-macOS-x86_64.dmg)

[![Lab Alpha 的 Pods 列表用彩色图标区分状态，同时显示容器就绪数、重启次数和 CPU、内存用量](docs/screenshots/m3-build-19/pods.png)](https://vibecodingworks.github.io/macubernetes/#preview)

在这张 [Lab Alpha 概览](docs/screenshots/m3-build-19/overview.png)中，20 个 Pod 里有 16 个处于 `Running` 阶段，13 个已就绪。点[「需关注」](docs/screenshots/m3-build-19/attention.png)即可查看 3 个故障 Pod 和 1 个未就绪 Pod。

## [原生 Mac 体验](https://vibecodingworks.github.io/macubernetes/#native)

- **切换集群，手不用离开键盘。** 每个集群都记得自己的命名空间。按 ⌘T 打开的终端始终指向原集群，切到别处核对配置也不会改动它的目标。
- **找到哪一行，就在哪一行改。** 按 ⌘F 找字段，⌘L 跳行，折叠大段 YAML。切换主题时，[YAML 草稿](docs/screenshots/m3-build-19/yaml-themed-draft.png)保留选区、折叠和撤销记录。编辑器可跟随工作区主题，也可独立设置配色和外观。
- **分享一套配色。** 从[四套内置主题](docs/screenshots/m3-build-19/theme.png)开始，分别调整工作区、资源状态、YAML 和日志的深浅配色。可以[导出主题](docs/THEMES.md)发给同事。
- **[0.4.2 正式版实测](https://vibecodingworks.github.io/macubernetes/notes/kubernetes-rollout-on-mac/#memory)**中，M1 Pro 同时连接两个各有一万个 Pod 的模拟集群，150 秒内客户端进程合计的物理内存占用中位数为 **311 MiB**，模拟服务单独统计。[另一轮 30 次切换测试](docs/ACCEPTANCE-M3.md#发行安装包)中，从 ⌘2 进入应用事件队列到捕获目标在线集群的首个完整窗口画面，P95 为 **98.4 毫秒**。

## 用 Macubernetes 管理 Kubernetes

| 日常工作 | 在 Mac 上怎么做 |
| --- | --- |
| [跨集群发布应用](https://vibecodingworks.github.io/macubernetes/notes/kubernetes-rollout-on-mac/) | 对比两个集群已读取的同类 YAML 快照。在原标签页编辑并保存 Deployment，应用会在后台完成服务端校验。 |
| [修改服务配置](https://vibecodingworks.github.io/macubernetes/#configmap) | 从 ConfigMap 里挑出要改的键，原地编辑多行文本。可编辑的 Opaque Secret 也能逐键打开，改好后点一次「保存」。 |
| [排查发布进度](https://vibecodingworks.github.io/macubernetes/notes/kubernetes-rollout-on-mac/#verify) | [跨命名空间核对就绪副本](docs/screenshots/m3-build-19/deployment-namespace-selection.png)，再查 Events 和 Nodes。集群提供 Metrics API 时，结合 CPU、内存用量和实时日志定位问题。 |
| [核对服务入口](#编辑与保存) | 从 Ingress 的路由找到对应的 Service，对照端口和选择器。需要改动时，分别打开对应资源编辑和保存。 |
| [查 Helm 发布历史](https://vibecodingworks.github.io/macubernetes/#helm) | 对于以 Secret 存储的 Helm 发布，按命名空间核对状态和修订记录。 |
| [固定常用的自定义资源](https://vibecodingworks.github.io/macubernetes/#custom-resources) | 把常用的自定义资源固定到当前集群的侧栏，下次直接打开实例列表。 |
| [访问内网集群](https://vibecodingworks.github.io/macubernetes/#jump-host) | 通过 SSH 跳板机接入，保留 TLS 校验。原始 kubeconfig 和本机 kubectl 的当前 Context 保持不变。 |

## 安装与试用

在  菜单的「关于本机」中查看芯片。下载对应架构的 DMG，打开后把 Macubernetes 拖进「应用程序」，再推出磁盘映像。两个安装包均采用临时签名，未做 Developer ID 签名和 Apple 公证。macOS 可能会拦截下载的应用，也可以[从源码构建](#从源码构建)。

**从 0.4.3 或更早版本升级时，请先手动安装一次 0.4.5。** 此后应用默认每天从 GitHub 检查更新，后台下载与当前安装包架构匹配的新版本，通常在退出时安装。可在「设置 → 通用」分别关闭自动检查和自动安装，或从「Macubernetes → 检查更新…」手动检查。

本版支持修改集群资源。初次体验时，建议先在内置实验环境中练习编辑和保存。

**[用两个本机实验集群试一次配置变更](https://vibecodingworks.github.io/macubernetes/#lab)。** 实验环境默认关闭。首次启动时点击「打开实验环境」即可体验，无需导入 kubeconfig。Lab Alpha 通过本机 SSH 跳板连接，Lab Beta 直连。两边都使用模拟资源。

1. 依次在两个集群的 Deployments 打开 `default/api-gateway` 的 YAML。点「对比」，选取另一边的快照。两边默认都是一个副本。
2. 回到其中一边，将 `spec.replicas` 从 `1` 改为 `2`，按 ⌘S。确认编辑器显示「已保存」且副本数为 `2`。再改回 `1` 并保存。
3. 打开 ConfigMaps 中的 [api-gateway-settings](docs/screenshots/m3-build-19/configmap-keys.png)，展开一个键。再到 Nodes 查看节点状态，到 Events 查看事件。

[实验环境](lab/README.md)使用固定样例，不会执行真实的滚动发布。在左下角的更多菜单可关闭实验环境，应用会记住这个选择。

## 接入集群

图形界面直接访问 Kubernetes API，无需安装 kubectl。配置引用的外部认证插件仍需另行安装。

按 ⌘N 打开[添加集群](docs/screenshots/m3-build-19/add.png)。直接粘贴 kubeconfig，或点「从本机导入」选择文件。应用只读扫描 `~/.kube` 顶层和 `~/.kube/clusters/`，优先检查 `config`，跳过隐藏项、符号链接和其他子目录。也可以手动选择其他文件。应用不会合并 `KUBECONFIG` 环境变量中列出的文件。

![导入 kubeconfig 后选择 Context，核对服务器、身份和命名空间](docs/screenshots/m3-build-19/add-imported.png)

**通过跳板机连接**时，在[网络设置](docs/screenshots/m3-build-19/settings.png)选择 **SSH Tunnel**，填写 SSH Host 别名或主机名，可指定用户、端口和私钥文件路径。请提前核对主机指纹、配置 `known_hosts` 并准备 SSH Agent 或其他非交互认证。应用会自行启动和回收隧道。

默认由跳板机访问原 API 地址。如果原配置指向手动转发的本机端口，请将「远端目标」设为跳板机能访问的 API 地址和端口，保留证书要求的 TLS 名称。当前不支持关闭 TLS 校验、同时使用 SSH 和 kubeconfig 的 `proxy-url`，或使用 SSH 配置中的额外端口转发。

核对 Context、API Server、身份和命名空间。点「测试连接」检查访问，点「保存并连接」才会保存。重新打开应用后，真实实例需要手动连接。右键实例选择「移到文件夹」即可[分组管理](docs/screenshots/m3-build-19/folder.png)。删除文件夹时，实例会回到根列表。

### 配置如何保存

- 每份 kubeconfig 最多 8 MiB。应用使用 AES-GCM 加密独立副本，密钥由 macOS 钥匙串管理。原文件更新后需重新导入。旧版文件引用可继续使用，编辑并保存后转为副本。应用不会修改原文件、写入 `~/.kube` 或切换本机 kubectl 的当前 Context。
- 从文件导入会保留相对路径的基准目录。整份粘贴时请使用绝对路径或内嵌证书。外部引用的证书、私钥和认证程序仍需可用。只导入可信配置，外部认证程序和 OpenSSH 配置都可能执行本机命令。外部认证插件每次启动应用后需要重新授权。
- 连接名称、路径、Context 和 SSH 主机等参数以明文保存在 `~/Library/Application Support/Macubernetes/connections.json`。不要在这些字段中输入秘密，也不要分享这个文件。配置密文保存在同一目录下的 `Configurations`。

## 工作区

双击窗口顶部空白处或集群名，窗口会铺满当前屏幕的可用区域。再次双击恢复原来的大小和位置。若在 macOS 中选择双击标题栏时最小化或不执行操作，应用会沿用该设置。

在 [Pods 列表](docs/screenshots/m3-build-19/pods.png)点「需关注」，只看当前范围内故障、未就绪或状态未知的 Pod。悬停在 Ready 上查看各容器状态，或直接搜索 `CrashLoopBackOff`、`OOMKilled` 等原因。右侧检查器会在展示状态与 Kubernetes Phase 不同时列出两者。

Pod 表格支持排序和筛选。Overview 根据当前 Pod 范围统计。[Nodes](docs/screenshots/m3-build-19/nodes.png) 和 Namespaces 独立查询 API，权限不足时会标明基于已载入 Pod 的有限视图。各命名空间级资源表使用同一多选器，选择按连接保存。清空选择会尝试列出所有命名空间，固定命名空间的连接始终保留原范围。离线快照仅保留在内存，主订阅认证或授权被拒时会清空对应快照。

### 同屏查看 YAML 和日志

选中 Pod，在右侧检查器点「YAML」，按 ⌘J 展开同一 Pod 的日志。用 ⌘F 查找、⌘L 跳行，点击行号旁的箭头折叠代码。点击「对比」可与其他实例已打开的同类资源快照比较。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/m3-build-19/pod-workspace-dark.png">
  <img alt="Pod 工作区上方显示 YAML 行号、折叠和字段路径，下方实时显示容器日志" src="docs/screenshots/m3-build-19/pod-workspace.png">
</picture>

双击 Pod 打开[独立日志标签](docs/screenshots/m3-build-19/logs.png)。两个视图都默认流式接收当前容器的日志，暂时中断后会自动续接。上一实例的日志以快照显示。可以切换容器、暂停实时接收，或[按级别和文字筛选](docs/screenshots/m3-build-19/logs-filter.png)。日志保留 ANSI 颜色，选中文字时画面保持稳定。每个日志视图最多保留 2,000 行或 1 MiB，以先达到的限制为准。断线时可回看[已读取的内容](docs/screenshots/m3-build-19/frozen.png)。断线或高流量时可能缺行，分享前请检查敏感信息。

每个实例最多打开 12 个文档标签。标签按 UID 识别资源，同名重建后需重新打开。正常退出时记住窗口与面板尺寸、资源导航展开状态、当前实例和资源页。日志、资源内容、筛选词和文档标签不会写入布局偏好。

### 编辑与保存

打开受支持的资源后，可直接在同一个 [YAML 编辑器](docs/screenshots/m3-build-19/deployment-save.png)里查看和修改。编辑时仍能折叠、查找和跳行。键入只改本地草稿，编辑器会检查语法。服务端管理字段和受保护字段需保留原值。**按 ⌘S 或点击「保存」即可提交**。应用在后台请求服务端预演，通过后直接写入当前标签页绑定的实例和资源。遇到版本冲突时请先核对草稿，再重新读取最新资源。若提交结果未知，先只读核对，避免重复操作。

| 已有资源 | 可编辑内容 |
| --- | --- |
| Pod | 标签、普通容器和初始化容器的镜像。控制器重建 Pod 后可能还原改动，长期调整请修改工作负载模板。 |
| [Deployment](docs/screenshots/m3-build-19/deployments.png)、StatefulSet、DaemonSet | 标签和支持修改的 `spec` 字段，包括副本数和镜像。受保护字段保留原值，包含受保护字段的容器组需保留容器名称、数量和顺序。 |
| Service、Ingress、ReplicaSet、Job、CronJob、PVC | 标签和支持修改的 `spec` 字段。不可变字段由 Kubernetes API 校验。 |
| ConfigMap | 标签和 `data` 中的普通文本。疑似凭据和 `binaryData` 保持原样。不可变的 ConfigMap 只能编辑标签。 |

打开 ConfigMap 就能看到键名和值的预览。展开可查看多行全文，点键旁的铅笔可原地修改。添加和移除键也在同一份列表完成，改好后点「保存」。切到「YAML」可编辑资源标签。

资源 YAML 显示当前身份从 API 读取的原始字段值，和 kubectl 的默认行为一样省略 `metadata.managedFields`。Secret 引用保持为引用，内联值原样显示，分享前请检查。只读预览最多 2 MiB，编辑内容最多 512 KiB。权限、版本和准入策略仍由 API Server 校验。

### 实例终端、容器终端和节点终端

- **在 Mac 上运行命令**时，选中在线实例，按 ⌘T 打开[本机 zsh](docs/screenshots/m3-build-19/context-terminal.png)。需要自行安装 `kubectl`。终端使用临时 HOME 和单独的 kubeconfig，复用当前直连或 SSH 隧道。切换侧栏不会改变已有终端的目标。关闭或断线后清理临时目录，要保留的文件请另存。命令使用本机用户及当前集群身份的权限，终端命令独立执行，不经过编辑器保存时的目标与版本校验。
- **在容器内运行命令**时，点击 Pod 检查器的终端图标打开[容器终端](docs/screenshots/m3-build-19/pod-shell-ash.png)，或使用 Pod 行右键菜单，即可进入默认运行容器。旁边的菜单可选其他容器。确认某种 Shell 未安装时，应用会继续尝试其他 Shell。需要创建 `pods/exec` 的权限。实验容器终端支持 `help`。
- **打开 Linux 节点 Shell**时，在 Nodes 页面选择「节点 Shell」。应用复用当前 Kubernetes 身份，在目标节点启动临时特权调试 Pod 并连接宿主机 Shell，无需节点 SSH 凭据。当前身份须有读取 Node、创建、读取和删除 Pod、使用 `pods/exec` 的权限，命名空间的准入策略也须允许该 Pod。
- **通过 SSH 登录节点**时，在节点菜单中选择「节点 SSH」，填写已获授权的 OpenSSH Host 别名，并事先将核验过的主机密钥加入 `known_hosts`。应用核对节点 UID，OpenSSH 严格校验主机密钥。更新并保存集群配置后需重新确认节点的 SSH 目标。
- **转发端口**时，点双向箭头打开[端口转发](docs/screenshots/m3-build-19/forward.png)，本地端口留空可自动分配。实验环境可试远端端口 8080。需要创建 `pods/portforward` 的权限。只监听 `127.0.0.1`，其他本地进程也能访问该端口。

容器终端和两种节点终端都在主窗口以标签页打开。容器终端和端口转发绑定实例、命名空间和 Pod UID，代理须支持 SPDY 升级。断线、目标被替换或关闭会话时客户端停止流，不会自动重发输入。远端进程能否继续运行取决于容器和命令。

### 指标、配置与权限

Pods 表格可以按 CPU 和内存用量排序。[Pod Metrics](docs/screenshots/m3-build-19/metrics.png) 同样展示容器用量总和，需要 `metrics.k8s.io`。右键单击 CRD 定义行，或在实例列表顶部选择「固定到扩展」。以后单击左栏「扩展」下的 Kind 名即可打开实例列表。还可查看 Events、PVC、PV、StorageClasses、角色和角色绑定及服务版本。[Helm](docs/screenshots/m3-build-19/helm.png) 支持查看基于 Secret 存储的发布状态与修订历史。

[Secrets 列表](docs/screenshots/m3-build-19/metadata.png)初始只请求元数据。选中普通 Secret 后会列出键名，点击行内眼睛只显示当前键的值，15 秒后隐藏。切换选择、失焦或断线也会隐藏。可编辑的 Opaque Secret 也用行内铅笔修改对应键，编辑框默认留空，可手动载入当前值。键值改动点一次「保存」即可完成校验和提交。新建或删除整个 Secret 仍需确认。具体限制见[试用指南](docs/M3.md)。

### 快捷键与设置

按 ⌘, 可调整[应用外观](docs/screenshots/m3-build-19/general.png)、[主题](docs/screenshots/m3-build-19/theme.png)、[YAML 编辑器](docs/screenshots/m3-build-19/editor.png)和[日志控制台](docs/screenshots/m3-build-19/console.png)。

| 快捷键 | 操作 |
| --- | --- |
| ⌘0 / ⌥⌘0 | 显示或隐藏导航器 / Pod 检查器 |
| ⌘J | 在 Pod YAML 中显示或隐藏日志，其他页面切换诊断面板 |
| ⌘T | 打开当前实例的本机终端 |
| ⌘L | 在 YAML 中跳转到指定行 |
| ⌘S | 保存当前 YAML 改动 |
| ⌘, | 打开 Macubernetes 设置 |
| ⌘1 至 ⌘9 | 按实例顺序切换，包括自定义文件夹中的实例 |
| ⌘F | 筛选当前资源或查找文档内容 |
| ⌘{ / ⌘} | 上一个或下一个标签 |
| ⌘W | 关闭当前文档标签或窗口 |
| ⌘R | 刷新当前列表或文档，Pod 列表会重新连接 |
| ⌘N | 添加集群 |

## 从源码构建

SwiftUI 和 AppKit 负责窗口与表格。独立 Go 进程通过本机 Unix Domain Socket 提供 gRPC 服务，负责 SSH 转发、Kubernetes 请求、监听和重试。每个实例维护独立的会话。应用随包附带本机实验服务。

使用支持 Swift 6.2 及以上的工具链、macOS 26 或更新的 SDK 和 Go 1.26。首次构建需要下载依赖。在仓库根目录运行以下命令。

```bash
./packaging/build.sh "$PWD/../Macubernetes-local.app"
"$PWD/../Macubernetes-local.app/Contents/MacOS/Macubernetes" --self-check
KH_QA_PODS=10000 "$PWD/../Macubernetes-local.app/Contents/MacOS/Macubernetes" --self-check
./lab/check.sh
```

自检使用临时 HOME、临时配置和内存密钥。更多测试步骤见[本机实验说明](lab/README.md)。发行包包含[第三方许可声明](THIRD_PARTY_NOTICES.txt)。

## 构建安装包

运行 `./packaging/release.py` 可在 `dist/` 生成 Apple Silicon 和 Intel 各一份 DMG，以及一份本机架构的应用。需要 Python 3.9 或更高版本。两份映像都会只读挂载，检查应用签名、三个可执行文件的架构和「应用程序」快捷方式。默认运行本机架构自检，在已安装 Rosetta 的 Apple Silicon Mac 上加 `--test-both` 即可同时验证 Intel 包。

用 `--output` 指定专用交付目录。两份映像均通过验证后，脚本替换该目录中的旧版 Macubernetes 应用和安装包。若应用仍在运行，请正常退出后再打包。脚本只生成本地文件，不创建 GitHub Release。

正式发布时，先运行 `swift package resolve`，再运行 `./packaging/release.py --sign-updates .build/artifacts/macubernetes/Sparkle/bin`。签名机的钥匙串需有与 `SUPublicEDKey` 匹配的 Sparkle 密钥，账户为 `com.vibecodingworks.macubernetes`。将两个 DMG、对应的 `appcast-arm64.xml` 和 `appcast-x86_64.xml` 原样上传到同一个 GitHub Release，确认附件齐全后再设为 Latest。勿修改已签名的 XML。
