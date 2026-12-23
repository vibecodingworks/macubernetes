# <img src="docs/macubernetes.png" width="56" height="56" align="absmiddle" alt=""> Macubernetes

A native macOS Kubernetes client with per-cluster SSH tunnels, isolated kubeconfigs and offline snapshots.

Macubernetes 是一个原生 macOS Kubernetes 客户端。选择实例后，可以筛选 Pod、查看容器和镜像、按节点或命名空间定位工作负载。连接中断时，当前实例保留带时间标记的快照，其他实例继续更新。

[下载 0.1.0 历史预览版](https://github.com/vibecodingworks/macubernetes/releases/tag/v0.1.0) · [断网预览](docs/screenshots/offline.png) · [配置连接](docs/screenshots/add.png) · [实验环境](lab/README.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dark.png">
  <img alt="Macubernetes 实例列表、Pod 表格和检查器" src="docs/screenshots/online.png">
</picture>

## 不用集群也能试

在  菜单的「关于本机」中查看芯片。Apple Silicon 选择 `arm64.dmg`，Intel 选择 `x86_64.dmg`。打开磁盘映像，把 Macubernetes 拖到「应用程序」，然后推出磁盘映像。最低系统版本为 macOS 15。

历史预览版 0.1.0 仅提供 Apple Silicon ZIP，解压后即可打开。当前本地构建使用临时签名，未做 Developer ID 签名和 Apple 公证。macOS 可能会阻止下载的应用启动，也可以按下文从源码构建。

1. 首次打开会启动 **Lab Alpha** 和 **Lab Beta** 两个隔离的本机实例。前者通过系统 OpenSSH 连接本机测试跳板，后者直连独立服务。两者使用临时证书和模拟资源。
2. 选择 **Lab Alpha**，打开右上方的烧杯，选 **API 无响应** 或 **SSH 断开**。等离线提示出现，尝试筛选、查看详情，再切换到 **Lab Beta**。正常时 `api-gateway` 的重启次数约每 5 秒变化一次。
3. 切回 **Lab Alpha**，选择 **网络正常**，观察自动重连。按 ⌘J 打开[诊断和资源变化面板](docs/screenshots/console.png)。
4. 从左下角的更多菜单关闭实验环境。应用会记住这个选择。

## 接入集群

按 ⌘N 添加实例。所有实例默认平铺。右键实例选择 **移到文件夹** 可以创建或选择分组。删除文件夹时，实例回到根列表，连接和配置保留。[查看文件夹示例](docs/screenshots/folder.png)

在[添加集群](docs/screenshots/add.png)中直接粘贴 kubeconfig，或从「从本机导入」菜单选择文件。应用只读识别 `~/.kube` 顶层和 `~/.kube/clusters/` 中的普通配置文件，优先检查 `config`，跳过隐藏项、其他子目录和符号链接。也可手动选择其他文件。

[自动识别 Context](docs/screenshots/add-imported.png) 后，核对服务器和身份，点击「保存并连接」。文件导入和粘贴均生成一份独立副本，单份最多 8 MiB。应用使用 AES-GCM 加密保存，密钥由 macOS 钥匙串管理。源文件更新后需重新导入。原文件不会随编辑或删除而改变。旧版保存的文件引用在下次编辑并保存时转为副本。文件导入保留相对路径基准，外部证书、私钥和其他引用文件仍需可用。

应用不调用 kubectl 切换 Context，不向 `~/.kube` 写入配置。自动发现不会合并 `KUBECONFIG` 指向的文件。只使用可信配置，外部认证程序和 OpenSSH 配置可能执行本机命令。外部认证插件需要本次启动单独授权。连接名称、路径、Context、SSH 主机和其他连接参数以明文保存在 `~/Library/Application Support/Macubernetes/connections.json`。不要在这些字段中输入秘密，也不要分享这个文件。独立配置密文保存在同一目录的 `Configurations` 下。

**需要跳板机时**，在[连接设置](docs/screenshots/settings.png)的网络部分选 **SSH Tunnel**。填写 SSH Host 别名或主机名，可指定用户、端口和私钥文件路径。需预先核对主机指纹并配置 known_hosts，使用 SSH Agent 或其他非交互认证。默认由跳板机访问原 API 地址，也可指定远端目标。TLS 仍校验原始 API 身份。当前不支持关闭 TLS 校验，或同时使用 SSH 和 kubeconfig 的 proxy-url。SSH 配置中的额外端口转发也不受支持。

选择 **测试连接** 或 **保存并连接**。重新打开应用后，保存的真实实例由用户手动启动。点击顶部连接状态可查看 Context、接入方式和最近同步时间。

## 工作区

| 快捷键 | 操作 |
| --- | --- |
| ⌘0 / ⌥⌘0 | 显示或隐藏导航器 / Pod 检查器 |
| ⌘J | 在 Pod YAML 中显示或隐藏日志，其他页面切换诊断面板 |
| ⌘T | 打开当前实例的本机终端 |
| ⌘L | 在 YAML 中跳转到指定行 |
| ⇧⌘E / ⌘S | 打开 YAML 编辑器 / 从编辑器预览保存 |
| ⌘, | 打开 Macubernetes 设置 |
| ⌘1 至 ⌘9 | 按实例顺序切换，包括自定义文件夹中的实例 |
| ⌘F | 筛选当前资源或查找文档内容 |
| ⌘{ / ⌘} | 上一个或下一个标签 |
| ⌘W | 关闭当前文档标签或窗口 |
| ⌘R | 刷新当前列表或文档，Pod 列表会重新连接 |
| ⌘N | 添加集群 |

Pod 表格支持排序和筛选。Overview 根据当前 Pod 范围统计。[Nodes](docs/screenshots/nodes.png) 和 Namespaces 独立查询 API，权限不足时会标明基于已载入 Pod 的有限视图。断网快照只保留在内存中。主订阅认证或授权被拒时会清空对应快照。大型集群建议限定命名空间。

### 0.2.0 只读工作区

工作负载支持 [Deployments](docs/screenshots/deployments.png)、StatefulSets、DaemonSets、ReplicaSets、Jobs、CronJobs。网络支持 Services 和 Ingresses。Events 独立显示事件。资源页按实例和命名空间隔离，按 ⌘R 获取新快照。支持双击资源打开[只读 YAML](docs/screenshots/yaml.png)，预览最多 2 MiB，部分字段已遮盖。请勿将预览直接用于部署。

双击 Pod 打开[日志](docs/screenshots/logs.png)，可切换容器、上一实例、最近行数和实时跟随。日志支持 ANSI 彩色输出、级别筛选和文字查找。选中文字时保持画面稳定。每个日志窗口最多保留 2,000 行、1 MiB。识别出的敏感内容会遮盖，业务自定义信息仍可能出现在快照里。分享前请检查。断线时可重看[上一次读取的内容](docs/screenshots/frozen.png)。已打开的标签按 UID 识别资源，同名重建后的对象需要重新打开。

每个实例支持 12 个只读文档标签。右键标签可关闭其他或全部标签。正常退出时记住窗口与面板尺寸、资源导航展开状态、当前实例和资源页。日志、资源内容、筛选词和文档标签不会写入布局偏好。

### 0.3.0 排障工作区

在 Pod 检查器中点终端图标，选择容器和 Shell 后手动连接。[终端](docs/screenshots/terminal.png) 使用 SwiftTerm 和 Kubernetes 的 SPDY 协议。输入会在目标容器执行。实验终端仅接受少量模拟命令，输入 `help` 查看。运行时需要容器有对应 Shell，且身份可以创建 `pods/exec`。本地终端历史不写入文件，目标容器仍可能保存历史。

点双向箭头打开[端口转发](docs/screenshots/forward.png)。只监听 127.0.0.1，留空自动分配本地端口，需有创建 `pods/portforward` 的权限。实验环境可用远端 8080，通过本地地址访问模拟 HTTP 服务。其他本地进程也可以访问该端口。

两个窗口固定实例、命名空间和 Pod UID。断开连接、目标被替换或关闭窗口时，客户端停止流，不会自动重发输入。断开后远端进程是否继续工作取决于容器和命令。代理须支持 SPDY 升级。

[Pod Metrics](docs/screenshots/metrics.png) 汇总容器 CPU 和内存，依赖 metrics.k8s.io。配置与存储包括 ConfigMaps、Secrets、PVC、PV 和 StorageClasses。访问控制包括 Roles、RoleBindings、ClusterRoles、ClusterRoleBindings。CRD 页面显示定义及服务版本。受限命名空间下部分集群范围视图不可用，ConfigMap 内容按键名遮盖。

### 0.4.0 候选版

选中在线实例，按 ⌘T 打开[本机 zsh 终端](docs/screenshots/context-terminal.png)。终端使用临时 HOME 和专属 kubeconfig，复用当前连接，切换实例不改变已有终端的目标。需自行安装 `kubectl`。关闭或断开后清理临时目录。命令使用当前用户的本机和集群权限，写操作不会经过图形界面的确认流程。

Pod 的 [YAML 与日志](docs/screenshots/pod-workspace-dark.png) 可以同屏查看。Pod 和常用资源的 YAML 页支持直接[编辑](docs/screenshots/pod-edit.png)，⌘S 先预览再确认。Pod 支持修改标签和普通容器、初始化容器的镜像。按 ⌘, 打开[应用设置](docs/screenshots/settings-general.png)。Secrets 列表支持普通可变 Opaque 对象的管理。请阅读[试用指南与操作边界](docs/M3.md)及[验收记录](docs/ACCEPTANCE-M3.md)。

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
