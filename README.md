# Macubernetes

A native macOS Kubernetes client with per-cluster SSH tunnels, isolated kubeconfigs and offline snapshots.

Macubernetes 是一个原生 macOS Kubernetes 客户端。选择实例后，可以筛选 Pod、查看容器和镜像、按节点或命名空间定位工作负载。连接中断时，当前实例保留带时间标记的快照，其他实例继续更新。

[下载 0.1.0 历史预览版](https://github.com/vibecodingworks/macubernetes/releases/tag/v0.1.0) · [断网预览](docs/screenshots/offline.png) · [配置连接](docs/screenshots/add.png) · [实验环境](lab/README.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dark.png">
  <img alt="Macubernetes 实例列表、Pod 表格和检查器" src="docs/screenshots/online.png">
</picture>

## 不用集群也能试

解压后打开包内的 Macubernetes 应用。此包面向 macOS 15 及以上的 Apple Silicon Mac，使用临时签名，未做 Developer ID 签名和 Apple 公证。macOS 可能会阻止下载的应用启动，也可以按下文从源码构建。

1. 首次打开会启动 **Lab Alpha** 和 **Lab Beta** 两个隔离的本机实例。前者通过系统 OpenSSH 连接本机测试跳板，后者直连独立服务。两者使用临时证书和模拟资源。
2. 选择 **Lab Alpha**，打开右上方的烧杯，选 **API 无响应** 或 **SSH 断开**。等离线提示出现，尝试筛选、查看详情，再切换到 **Lab Beta**。正常时 `api-gateway` 的重启次数约每 5 秒变化一次。
3. 切回 **Lab Alpha**，选择 **网络正常**，观察自动重连。按 ⌘J 打开[诊断和资源变化面板](docs/screenshots/console.png)。
4. 从左下角的更多菜单关闭实验环境。应用会记住这个选择。

## 接入集群

按 ⌘N 添加实例。所有实例默认平铺。右键实例选择 **移到文件夹** 可以创建或选择分组。删除文件夹时，实例回到根列表，连接和配置保留。[查看文件夹示例](docs/screenshots/folder.png)

| 来源 | 读取与保存方式 |
| --- | --- |
| 本机文件 | 打开添加窗口时只读识别 `~/.kube` 顶层的常规配置文件，优先检查 `config`，跳过隐藏项、子目录和符号链接。也可手动选文件。应用只保存引用和所选 Context。 |
| 独立配置 | 导入副本或粘贴 YAML，解析并选择 Context。单份上限 2 MiB，使用 AES-GCM 加密保存在应用目录，密钥由 macOS 钥匙串管理。编辑和移除只影响应用内副本。导入时保留相对路径基准，外部证书、私钥和其他引用文件仍需可用。 |

应用不调用 kubectl 切换 Context，不向 `~/.kube` 写入配置。自动发现不会合并 `KUBECONFIG` 指向的文件。只使用可信配置，外部认证程序和 OpenSSH 配置可能执行本机命令。外部认证插件需要本次启动单独授权。连接名称、路径、Context、SSH 主机和其他连接参数以明文保存在 `~/Library/Application Support/Macubernetes/connections.json`。不要在这些字段中输入秘密，也不要分享这个文件。独立配置密文保存在同一目录的 `Configurations` 下。

**需要跳板机时**，在[连接设置](docs/screenshots/settings.png)的网络部分选 **SSH Tunnel**。填写 SSH Host 别名或主机名，可指定用户、端口和私钥文件路径。需预先核对主机指纹并配置 known_hosts，使用 SSH Agent 或其他非交互认证。默认由跳板机访问原 API 地址，也可指定远端目标。TLS 仍校验原始 API 身份。当前不支持关闭 TLS 校验，或同时使用 SSH 和 kubeconfig 的 proxy-url。SSH 配置中的额外端口转发也不受支持。

选择 **测试连接** 或 **保存并连接**。重新打开应用后，保存的真实实例由用户手动启动。点击顶部连接状态可查看 Context、接入方式和最近同步时间。

## 工作区

| 快捷键 | 操作 |
| --- | --- |
| ⌘0 / ⌥⌘0 | 显示或隐藏导航器 / Pod 检查器 |
| ⌘J | 显示或隐藏诊断面板 |
| ⌘1 至 ⌘9 | 按实例顺序切换，包括自定义文件夹中的实例 |
| ⌘F | 筛选当前资源或查找文档内容 |
| ⌘{ / ⌘} | 上一个或下一个标签 |
| ⌘W | 关闭当前文档标签或窗口 |
| ⌘R | 刷新当前列表或文档，Pod 列表会重新连接 |
| ⌘N | 添加集群 |

Pod 表格支持排序和筛选。Overview 根据当前 Pod 范围统计。[Nodes](docs/screenshots/nodes.png) 和 Namespaces 独立查询 API，权限不足时会标明基于已载入 Pod 的有限视图。断网快照只保留在内存中。主订阅认证或授权被拒时会清空对应快照。大型集群建议限定命名空间。

### 0.2.0 只读工作区

工作负载支持 [Deployments](docs/screenshots/deployments.png)、StatefulSets、DaemonSets、ReplicaSets、Jobs、CronJobs。网络支持 Services 和 Ingresses。Events 独立显示事件。资源页按实例和命名空间隔离，按 ⌘R 获取新快照。支持双击资源打开[只读 YAML](docs/screenshots/yaml.png)，预览最多 2 MiB，部分字段已遮盖。请勿将预览直接用于部署。

双击 Pod 打开[日志](docs/screenshots/logs.png)，可切换容器、上一实例、最近行数和自动刷新。自动刷新仅在标签可见时每 5 秒读取一次。每次最多 2,000 行、1 MiB。识别出的敏感内容会遮盖，业务自定义信息仍可能出现在快照里。分享前请检查。断线时可重看[上一次读取的内容](docs/screenshots/frozen.png)。已打开的标签按 UID 识别资源，同名重建后的对象需要重新打开。

每个实例支持 12 个只读文档标签。右键标签可关闭其他或全部标签。正常退出时记住窗口与面板尺寸、资源导航展开状态、当前实例和资源页。日志、资源内容、筛选词和文档标签不会写入布局偏好。

### 0.3.0 排障工作区

在 Pod 检查器中点终端图标，选择容器和 Shell 后手动连接。[终端](docs/screenshots/terminal.png) 使用 SwiftTerm 和 Kubernetes 的 SPDY 协议。输入会在目标容器执行。实验终端仅接受少量模拟命令，输入 `help` 查看。运行时需要容器有对应 Shell，且身份可以创建 `pods/exec`。本地终端历史不写入文件，目标容器仍可能保存历史。

点双向箭头打开[端口转发](docs/screenshots/forward.png)。只监听 127.0.0.1，留空自动分配本地端口，需有创建 `pods/portforward` 的权限。实验环境可用远端 8080，通过本地地址访问模拟 HTTP 服务。其他本地进程也可以访问该端口。

两个窗口固定实例、命名空间和 Pod UID。断开连接、目标被替换或关闭窗口时，客户端停止流，不会自动重发输入。断开后远端进程是否继续工作取决于容器和命令。代理须支持 SPDY 升级。

[Pod Metrics](docs/screenshots/metrics.png) 汇总容器 CPU 和内存，依赖 metrics.k8s.io。配置与存储包括 ConfigMaps、PVC、PV 和 StorageClasses。访问控制包括 Roles、RoleBindings、ClusterRoles、ClusterRoleBindings。CRD 页面显示定义及服务版本。受限命名空间下部分集群范围视图不可用，ConfigMap 内容按键名遮盖。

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
