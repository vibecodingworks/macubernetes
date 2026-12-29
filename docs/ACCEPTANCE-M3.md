# Macubernetes · M3 验收记录

## 0.4.5 · 构建 19

构建源码为 `98ef0647291026188b76b5a45db016bdd62aae09`。从只读挂载的两份 DMG 运行完整自检，Apple Silicon 原生版和 Intel 版（Rosetta）均通过。开发过程中曾遇到 YAML 快捷键失焦和 CRD 返回操作超时。自检在发送 ⌘S 前会重新核对窗口焦点，最终两版均通过实际 AppKit 快捷键和辅助功能操作检查。

| 项目 | 验收结果 |
| --- | --- |
| 主窗口 | 检查双击命中区域，排除工具按钮、单击与内容区。另在本机实验窗口向标题栏发送 AppKit 双击事件，核对铺满与恢复原位置和尺寸。 |
| [Pods](screenshots/m3-build-19/pods.png) | 核对状态、颜色、容器就绪、原因搜索、排序和[需关注筛选](screenshots/m3-build-19/attention.png)。[概览](screenshots/m3-build-19/overview.png)对照快照和命名空间统计，分开显示 Running 和已就绪。 |
| [主题](screenshots/m3-build-19/theme.png) | 验证四套内置主题、调色板引用、浅深色独立修改、JSON 文件往返、持久化、删除和无效输入拒绝。另在隔离偏好域用两个进程写入和读取自定义主题，核对 YAML 独立选择及配色。参见[主题格式和示例](THEMES.md)。 |
| [YAML 编辑器](screenshots/m3-build-19/editor.png) | 在[未保存的文档](screenshots/m3-build-19/yaml-themed-draft.png)切换主题，核对原编辑器、正文、选区与折叠。覆盖撤销、⌘S、工具栏保存、冲突保护和跨实例隔离。 |
| 引擎与 Lab | Go 测试和 `go vet` 通过。另以 Intel 引擎运行 1,000 和 10,000 个 Pod 的模拟快照测试。完整应用自检同时覆盖终端、日志、CRD、连接恢复和写入保护。 |
| 更新 | 两份磁盘映像均校验 Applications 链接、应用签名和三个可执行文件架构。核对 Sparkle 清单的版本、架构、下载地址、长度及清单和 DMG 的 EdDSA 签名。 |

本轮使用隔离的本机实验集群。未在真实集群、Intel 实机或多显示器上验证，也未在用户现有安装上执行自动升级。应用采用临时签名，未做 Apple 公证。

```text
fe38e167d5882df48bc0d5029710e0b7eae620afbc9e950b627f4e33c2dc9c4f  Macubernetes-0.4.5-macOS-arm64.dmg
c2cd46910b2707538b59ccf790823e4c929ad3477d330f60854b1b8356ec68a0  Macubernetes-0.4.5-macOS-x86_64.dmg
1fbe417f5fb11bc5e76606f9d572d21c794c621971fffb8ec5e758cdfe1ec252  appcast-arm64.xml
ec23a6f2597eae1a4dc54543e6114da9caa5c6300cd510882855a640da63737e  appcast-x86_64.xml
```

## 0.4.4 · 构建 18

构建源码为 `72a72f94f0c09cef54834ade10359d1a103368d5`。Apple Silicon 原生版和 Intel 版（Rosetta）均从只读挂载的 DMG 运行完整自检并通过。初次运行时出现过窗口焦点和 Secret 编辑器等待超时，分别复测通过。未在 Intel 实机或真实集群测试。

- [固定 CRD 后的实例列表](screenshots/m3-build-18/crd-pin.png)显示「扩展」下的 Widget 入口。自检通过辅助功能操作定义页、侧栏和实例页，覆盖固定、跨连接隔离、按名称重新解析、命名空间限制与取消固定。
- 两份 DMG 已校验磁盘映像、应用签名、Applications 链接与主程序及两个助手的架构。应用采用临时签名，未做 Apple 公证。
- Sparkle 分架构生成并验签更新清单与 DMG。使用独立测试应用、临时密钥和本地更新源验证了后台下载及退出安装，构建号从 18 变为 19。0.4.3 没有内置更新器，需手动安装本版。

```text
f790f4a0fdbbcef7c27039cab7dabe70abf800e188a90e0a0d37121a65b7b10e  Macubernetes-0.4.4-macOS-arm64.dmg
994d411bab0c5a06f0e879e66df715e3618d331b1ba243184f05964e69cc7c8d  Macubernetes-0.4.4-macOS-x86_64.dmg
81c1771a5608f7a421b8eed09477bb80d81f5f45f76e89d319577a207faf2a0f  appcast-arm64.xml
4281b38f8534175091b564bebf20ca52d12be660f6aacdb9065ebd197c2535a9  appcast-x86_64.xml
```

## 0.4.3 · 构建 17

应用构建源码为 `54d845a7a13cc1b29f993be979eb222900275fc4`。Apple Silicon 版从只读挂载的 DMG 运行完整原生自检，两个本机实验集群各有 10,000 个 Pod。截图来自同一轮实验。未使用真实集群进行本次保存回归。

| 项目 | 验收结果 |
| --- | --- |
| YAML 一次保存 | 在 Deployment 编辑器发出实际 AppKit ⌘S 事件或点击工具栏「保存」，校验及写入在原标签页内完成，[显示已保存](screenshots/m3-build-17/deployment-save.png)。确认未弹出新窗口或确认页，[编辑时可折叠字段](screenshots/m3-build-17/yaml-direct-folded.png)。验证了连续触发保存、读取并恢复测试数据、保留另一集群的原版本、冲突保留草稿和回到列表后的筛选保留。Pod 通过 SSH 验证。 |
| ConfigMap | 在数据页多行编辑并[直接保存](screenshots/m3-build-17/configmap-save.png)，读回后恢复原值。完整 YAML 和逐键数据页都适用。 |
| Opaque Secret | 通过铅笔修改一个键，点一次保存后[回到键列表](screenshots/m3-build-17/secret-inline-saved.png)。验证当前值按需读取、UTF-8 多行写入读回、15 秒隐藏、失焦清空、取消或服务端预演拒绝时无写入。 |
| 保存保护 | 断线、回执丢失和权限撤销由隔离 Lab 覆盖。状态不明时只能先核对，应用不会自动重发写入。整对象新增、删除和快捷工作负载操作保留确认。 |
| 其他回归 | 引擎和 Lab Go 测试及 `go vet` 通过。完整原生回归同时覆盖命名空间多选、节点和容器终端、Pod 流式日志、实例隔离和断线恢复。 |

双架构 DMG 均通过磁盘映像校验、只读挂载、Applications 链接、签名和包内三个可执行文件架构检查。两个包均使用临时签名，未经过 Apple 公证。Intel 版未在 Intel 或 Rosetta 下运行。

| 安装包 | SHA-256 |
| --- | --- |
| Macubernetes-0.4.3-macOS-arm64.dmg | `f2aa0b9792890c5b0c9f116cf3f5b2156b1e0981336f680603829485f2ff55cc` |
| Macubernetes-0.4.3-macOS-x86_64.dmg | `44d6b4470b789ec341c89010761a1841944dcda6add21f27245c91f3cb00f6ea` |

[发行说明与下载](https://github.com/vibecodingworks/macubernetes/releases/tag/v0.4.3) · [SHA-256 校验值](https://github.com/vibecodingworks/macubernetes/releases/download/v0.4.3/SHA256SUMS)

## 0.4.2 · 构建 16

发行包源码为 `169210fc9b910072bafceceae433a5bbaba8ec15`。截图来自 Apple Silicon 应用运行本机 Lab 的实际界面。

| 项目 | 验收结果 |
| --- | --- |
| 命名空间多选 | [Deployment 原生选择器](screenshots/m3-build-16/deployment-namespace-selection.png)可勾选多个命名空间。回归覆盖 Pods、14 类命名空间级内置资源、命名空间级 CRD、选择跨资源共享、连接间隔离、固定范围与部分权限拒绝。 |
| 原位 YAML | 打开 [Deployment YAML](screenshots/m3-build-16/yaml-direct-open.png)即可编辑。首个按键保留原 AppKit 编辑器和光标，编辑中仍可[折叠](screenshots/m3-build-16/yaml-direct-folded.png)。刷新、关闭和切换连接保持草稿与写入目标。⌘S 触发[预演](screenshots/m3-build-16/yaml-direct-preview.png)。确认后提交，在 Lab 中读取结果并恢复。SSH 实例的 Pod 也通过原标签内的编辑、预演、确认和恢复。 |
| ConfigMap | 默认展示[键和值预览](screenshots/m3-build-16/configmap-keys.png)。验证了逐键铅笔可[在原列表打开编辑](screenshots/m3-build-16/configmap-inline-open.png)、[多行输入](screenshots/m3-build-16/configmap-data-edit.png)、保存预演、读回和恢复。完整 YAML 保留原值，保护字段的写入会被拒绝。 |
| Opaque Secret | 键旁的铅笔在同一面板打开[编辑框](screenshots/m3-build-16/secret-inline-edit.png)。核对默认空白、显式载入、多行输入、[只显示键名的预演](screenshots/m3-build-16/secret-inline-preview.png)、取消和失焦清空。连接断开和结果不明的保护通过隔离回归。 |
| Pod 日志 | [Pod 工作区](screenshots/m3-build-16/pod-workspace.png)和[独立日志标签](screenshots/m3-build-16/logs.png)默认流式接收当前容器的日志。原生回归中断日志流，验证同一 Pod UID 自动继续接收，无需刷新资源或重连 Pod Watch。上一实例仍以快照显示。 |

Go 引擎的竞态检查、Go vet 和 Lab 协议回归通过。本机隔离 Kubernetes 1.23.5 与 1.36.2 均通过直连和 SSH 的读写回归，覆盖 Pod、Service、ConfigMap 与带受保护字段的 Deployment。写入与故障测试仅在 Lab 或隔离控制面进行。

在明确授权的真实集群上，经 SSH 只读验证 Pod 订阅、Pod YAML、最近 10 行日志、日志跟随、编辑器完整 YAML、Deployment 列表与 API 版本。核对了本机及远端原配置保持不变，临时文件已清理。真实集群未做预演、写入、Pod 或节点 Shell、故障注入。

### 发行安装包

Apple Silicon 应用从只读挂载的 DMG 内通过完整原生自检。Lab Alpha 经 SSH，Lab Beta 直连，各有 10,000 个 Pod。API 停止响应后，Alpha 在 5.643 秒标记快照过期，Beta 的订阅、终端和转发维持可用。缓存切换与布局测得 P95 为 41 毫秒，未测键盘到屏幕首帧。另验证了 SSH 恢复、旧终端与转发回收、快照保留和引擎自恢复。未运行长耐久或定时测试。

在同一 Build 16 的 Apple Silicon 发行应用上另跑了一轮带首帧测量的完整短回归。本机为 Apple M1 Pro，macOS 27.2.1。两个隔离实例各有 10,000 个 Pod，Alpha 的 API 保持连接但停止响应 60 秒。Alpha 在 3.218 秒标记快照过期，Beta 保持可用。

| 应用内快捷键至目标实例首个完整窗口画面 | 样本 | P95 |
| --- | ---: | ---: |
| ⌘1 切至离线 Alpha | 30 | 119.3 毫秒 |
| ⌘2 切至在线 Beta | 30 | 98.4 毫秒 |

两个方向均达到 P95 不超过 150 毫秒的目标。测量起点为 AppKit 快捷键入队，终点为 ScreenCaptureKit 捕获的首个标题与 Pod 表格都匹配的 WindowServer 画面。用时不含键盘硬件和屏幕扫描延迟。

双架构 DMG 均完成磁盘映像校验、只读挂载、Applications 链接、签名和包内三个可执行文件架构检查。两个包均采用临时签名，未经过 Apple 公证。Intel 版未在 Intel 或 Rosetta 下运行。

| 安装包 | SHA-256 |
| --- | --- |
| Macubernetes-0.4.2-macOS-arm64.dmg | `63742d28f981f2bb277785390bd4af6adaeda7898ef3fe7ce56c8e287eee1956` |
| Macubernetes-0.4.2-macOS-x86_64.dmg | `3f882a03a4f0657e6ad565944d2c1668c705e9af127bf03320248950659dea52` |

[发行说明与下载](https://github.com/vibecodingworks/macubernetes/releases/tag/v0.4.2) · [SHA-256 校验值](https://github.com/vibecodingworks/macubernetes/releases/download/v0.4.2/SHA256SUMS)

## 0.4.1 · 构建 15

本轮构建源码 `d7ab213`。截图来自 Apple Silicon 应用运行本机 Lab 的实际界面。

| 项目 | 验收结果 |
| --- | --- |
| 命名空间多选 | 用原生选择器在 [Deployment 列表](screenshots/m3-build-15/deployment-namespace-selection.png)选中两个命名空间，核对 14 类命名空间级资源表、Pods、命名空间级 CRD、固定范围、实例间隔离和部分权限拒绝。 |
| 原位 YAML | [Deployment 原位编辑](screenshots/m3-build-15/deployment-edit.png)显示原始字段。比较结果仅显示允许的改动。通过 [服务端预演和保存确认](screenshots/m3-build-15/deployment-save.png)、UID 与版本校验、草稿关闭保护、失联回执和跨实例隔离。 |
| 配置和 Secret | [ConfigMap 数据](screenshots/m3-build-15/configmap-data-edit.png)验证普通文本逐键增删改、多行读回以及 YAML 对照。验证 Secret 单键按需显示、15 秒清空、符合条件的 Opaque 键写入以及拒绝权限后的清理。 |
| 主窗口 Shell | [Pod Shell](screenshots/m3-build-15/pod-shell-ash.png)从右键或终端按钮一次打开。验证 Bash、sh 与 ash 回退、交互和断线隔离。[节点 Shell](screenshots/m3-build-15/node-shell.png)验证活动标签、目标 UID、交互、关闭及准入拒绝，另验证节点 SSH 的主机密钥校验和关闭回收。 |
| CRD | 从定义打开 [CRD 实例](screenshots/m3-build-15/crd-widget-instances.png)，验证命名空间级与集群级列表、完整只读 YAML、按连接固定和取消、固定范围及同名对象 UID。 |

Go 引擎的竞态检查、Lab 协议回归，以及 Kubernetes 1.23.5 与 1.36.2 的本机隔离控制面回归通过。控制面同时验证直连和 SSH。节点 Shell 的引擎另在隔离 K3s 1.33.9 上验证宿主机命令交互、PTY、Restricted Pod Security 拒绝及调试 Pod 回收。

在明确授权的真实集群，经 SSH 只读验证 Pod 订阅、YAML、最近 10 行日志、日志跟随、编辑器完整 YAML、Deployment 列表和 API 版本。核对了本机及远端配置保持原样。真实集群未做预演、写入、Pod 或节点 Shell、故障注入。

### 发行安装包

Apple Silicon 应用从只读挂载的 DMG 内完成完整原生自检，Lab Alpha 经 SSH、Lab Beta 直连，各有 10,000 个 Pod。API 无响应后，Alpha 在 7.204 秒标记快照过期，Beta 的订阅、终端和端口转发保持可用。缓存切换与布局测得 P95 为 47 毫秒，不含按键到首帧。未运行长耐久或定时测试。

双架构 DMG 均完成磁盘映像校验、只读挂载、Applications 链接、签名和包内三个可执行文件架构检查。两个包均采用临时签名，未经过 Apple 公证。Intel 版未在 Intel 或 Rosetta 下运行。

| 安装包 | SHA-256 |
| --- | --- |
| Macubernetes-0.4.1-macOS-arm64.dmg | `5bce30c606c92d3c196589ddd62d4f5267ed2afa4d162b93d4e5f84ffb8ca9ea` |
| Macubernetes-0.4.1-macOS-x86_64.dmg | `1517d8ab8ca6ff3db3c9fe5364bd2cc1b0b2f86d0521de89f9a8d1ec6a7f6f30` |


[发行说明与下载](https://github.com/vibecodingworks/macubernetes/releases/tag/v0.4.1) · [SHA-256 校验值](https://github.com/vibecodingworks/macubernetes/releases/download/v0.4.1/SHA256SUMS)

## 构建 14 · 用户反馈验收

- [x] **Deployment YAML。** 在带环境变量、启动命令及受保护注解的 Deployment 上使用[编辑器](screenshots/m3-build-14/deployment-edit.png)修改副本、标签、镜像和 `minReadySeconds`。通过直连及 SSH 隧道检查预演无持久化、完整读回、UID 与版本冲突及拒绝重放。
- [x] **ConfigMap 正文。** 用[编辑器](screenshots/m3-build-14/configmap-edit.png)增删改普通 `data` 键，保留疑似凭据、注解和 `binaryData`。已验证 immutable、双实例窗口隔离、补丁被拒后保留草稿和保存后读回。
- [x] **Pods 命名空间多选。** 在[原生选择器](screenshots/m3-build-14/pod-namespace-picker.png)勾选两个命名空间，核对过滤结果、空命名空间、清空选择、固定实例范围及两实例选择互不影响。
- [x] **资源行原生右键。** 用 AppKit 鼠标事件打开未选中的 [Pod 行菜单](screenshots/m3-build-14/pod-context-menu.png)，核对 YAML 目标、操作启用状态、空白区与切换实例或替换对象后的旧动作。资源表按当前行的可用操作启用菜单项。
- [x] **Pod Shell。** 默认运行中容器通过一次动作进入 Bash，另选 sidecar 验证依次尝试 Bash、sh 与 [ash](screenshots/m3-build-14/pod-shell-ash.png)，终端可输入。已验证普通退出、鉴权拒绝或连接中断后会话关闭。临时 Linux 虚拟机的真实 kubelet 另经直连和 SSH 验证 Bash、回退到 sh、终端尺寸和输入回显、退出及端口转发回收。ash 由 Lab 模拟服务覆盖。
- [x] **Pods CPU 和内存。** 用 Lab Metrics API 核对[用量列](screenshots/m3-build-14/pod-usage.png)的多容器合计、数字排序、指标缺失或权限拒绝时的占位、离线清除和实例隔离。应用读取 Metrics API 的采样值，验收数据由 Lab 生成。
- [x] **CRD 实例与 YAML。** 从定义列表和详情打开命名空间级与集群级[实例表](screenshots/m3-build-14/crd-widget-instances.png)，读取[只读 YAML](screenshots/m3-build-14/crd-widget-yaml.png)。通过 Kubernetes 1.23.5 和 1.36.2 两代隔离控制面验证 RBAC、命名空间范围、served 版本选择及定义与实例 UID。
- [x] **节点 SSH 终端。** 用显式配置的回环 SSH 别名建立[原生终端](screenshots/m3-build-14/node-ssh.png)，核对节点 UID、真实 OpenSSH 主机密钥变更拒绝、交互输入与实例切换。连接配置副本更换时需要重新确认别名。

原生界面和两代隔离控制面专项使用源码提交 `2e185a6` 的应用。Go 竞态检查、登录钥匙串独立读回、强制退出后的进程和端口回收均通过。包内 Go 引擎另在 K3s 1.33.9 上经直连和 SSH 隧道测试真实 kubelet。截图全部使用 Lab 数据。

通过明确指定的真实连接完成 Pod 订阅、YAML、近 10 行日志与实时跟随、可编辑字段只读查询、Deployment 列表与 API 版本查询。核对了本机及远端 kubeconfig 保持原样，并清理了临时文件。

写入、容器执行和断线测试仅使用 Lab 或隔离控制面。节点 SSH 仅连接回环测试服务。交付应用在 Apple Silicon 上验证，采用本地临时签名。此次未覆盖 Intel 真机、生产节点登录、实际企业认证、真实换网、物理休眠或长时间耐久测试。

### 双集群断线回归

发行应用源码为 `2a3f1c6`。首次万 Pod 自检修正了按固定首行核对用量的断言，并补充了测量窗口的激活诊断。两项改动只影响自检，Go 引擎和 Lab 程序与专项验收通过的构建逐字节一致。窗口没有焦点的尝试没有计入首帧结果。

Lab Alpha 经 SSH、Lab Beta 直连，各有 10,000 个 Pod。Alpha 的 API 保持连接并停止响应 60 秒，3.717 秒后前台标记快照过期。Beta 的订阅、终端与端口转发继续可用。Alpha 的终端与转发停止，恢复后旧操作被拒绝。

| 观测项目 | 构建 14 |
| --- | ---: |
| ⌘1 切至离线 Alpha，30 次窗口首帧 P95 | 113.5 毫秒 |
| ⌘2 切至在线 Beta，30 次窗口首帧 P95 | 97.8 毫秒 |
| API 恢复响应至自动在线 | 22.294 秒 |
| SSH 恢复至自动在线 | 1.086 秒 |
| 手动重连 | 0.585 秒 |

首帧用 ScreenCaptureKit 根据 WindowServer 的显示时间戳定位，从 AppKit 快捷键入队开始计时。两个方向均达到 P95 不超过 150 毫秒的目标。该值不包含键盘硬件和屏幕扫描延迟。自动恢复耗时受重试周期、退避和抖动影响。

### 发行安装包

两份 DMG 均完成磁盘映像校验、只读挂载、Applications 链接、应用签名及三个可执行文件架构检查。Apple Silicon 版从挂载的 DMG 内通过完整自检。当前 Mac 无可用的 Rosetta，Intel 版仅验证构建和包结构。两个包均使用临时签名，未做 Apple 公证。

| 安装包 | SHA-256 |
| --- | --- |
| Macubernetes-0.4.0-macOS-arm64.dmg | `dfa7724ec32a54b4139400b1ca409a6449dec0870c33576f7f900e112b4abff2` |
| Macubernetes-0.4.0-macOS-x86_64.dmg | `846be05dfba9e324d3ca01183c2d0ad167743ee8c0ae85ec84733483de90be34` |

[下载安装包与校验表](https://github.com/vibecodingworks/macubernetes/releases/tag/v0.4.0)。

## 构建 13 · 2026-12-23

**Apple Silicon 本机日用范围的短回归通过。** 应用源码 `aaaff22`，前一里程碑为构建 12（`f027b39`），基于 `9603e16`。本记录只描述本机验收，公开下载仍为 RC5。操作方式见[本地试用指南](M3.md)，复测命令和隔离条件见[实验环境说明](../lab/README.md)。

测试机运行 macOS 27.2.1 arm64，使用 Swift 6.4.2、macOS SDK 27.2、Go 1.26.4、Python 3.10.18、OpenSSH 10.5p1 和 kubectl 1.33.9。下列画面均为应用加载 Lab 合成数据后的截图。

### API 无响应时切换实例

Alpha 经应用托管的 OpenSSH 隧道连接，Beta 直连，各有 10,000 个 Pod。让 Alpha 的 API 保持连接但停止响应 60 秒。Alpha 显示[离线快照](screenshots/m3-build-13/offline.png)，可筛选、回看日志和打开连接设置。Beta 的订阅仍有更新，终端和端口转发可用。Alpha 的终端与转发停止，恢复后旧操作被拒绝。同一 UID 的实时日志恢复跟随，选中文字保持不变，上一实例的历史日志不会自行启动跟随。

| 观测项目 | 构建 12 | 构建 13 |
| --- | ---: | ---: |
| 标记快照过期，目标 15 秒内 | 5.637 秒 | 4.130 秒 |
| ⌘1 切至离线 Alpha，30 次窗口首帧 P95 | 91.9 毫秒 | 93.2 毫秒 |
| ⌘2 切至在线 Beta，30 次窗口首帧 P95 | 82.6 毫秒 | 82.2 毫秒 |
| 另测 30 次缓存切换与布局 P95 | 35 毫秒 | 36 毫秒 |
| API 恢复响应至自动在线 | 1.090 秒 | 22.085 秒 |
| SSH 恢复至自动在线 | 0.924 秒 | 1.005 秒 |
| 手动重连 | 0.557 秒 | 0.553 秒 |
| 强制结束引擎至双实例在线 | 2.843 秒 | 1.735 秒 |
| 暂停引擎至双实例在线 | 4.857 秒 | 4.998 秒 |

首帧从 AppKit 本地快捷键入队计时，用 ScreenCaptureKit 的 WindowServer 显示时间戳定位实例标题与 Pod 表格同时变为目标内容的首个完整窗口帧。两个方向均达到 P95 不超过 150 毫秒的目标。该值不包含键盘硬件和屏幕扫描延迟。构建 13 首轮因窗口失焦终止，表中使用保持前台、连续完成 60 次切换的整轮数据。自动恢复耗时受退避和抖动影响，单次结果不能预测下一次重试时间。

构建 13 关闭连接设置时启动的主线程调度探针共 431 个样本，P95 为 0.093 毫秒。首个样本延迟 308.1 毫秒，首秒后最大 0.785 毫秒。关闭面板时仍有可感知延迟，采样没有定位到具体调用栈。整个万 Pod 自检用时 141.26 秒，应用进程的峰值内存占用（footprint）约 267 MiB，最大常驻集约 386 MiB，不包括独立引擎和实验服务。

### 连接、身份与权限

- [导入具名配置](screenshots/m3-build-13/add-imported.png)后重新导入，保留原 Context、命名空间和文件相对路径基准。原 Context 缺失时要求手动选择。校验不通过或另一进程已保存新版本时拒绝覆盖原连接。已验证超大粘贴、取消、并发保存、符号链接及过期删除请求。
- 构建 12 能把省略的用户匹配到空名称账户，也能把空集群引用解析为目标。构建 13 在离线检查和实际解析时都拒绝这类映射。[身份提示](screenshots/m3-build-13/unnamed-user.png)出现时无法测试或保存。五个歧义用例先复现再通过，正常匿名访问和同文件中的具名账户仍可使用。原生自检另确认拒绝保存后旧加密副本和在线订阅保持不变。
- 使用隔离的登录钥匙串测试项和合成配置，验证密文文件权限为 `0600`，新进程可以解密。移除测试密钥后拒绝读取，不自动补建。真实连接没有参与这项跨进程测试。
- 轮换外部令牌后重新建立 Watch、清理旧快照和预览，旧确认无法提交，Pod 标签和 Beta 保持不变。外部文件元数据每秒检查，保留大小、时间戳和 inode 的改写可能等到约一分钟的内容复核才被识别。期间本次连接仍使用原凭据。
- [认证失效](screenshots/m3-build-13/auth-expired.png)后清除该实例受限数据。单独撤销日志权限保留可读 YAML，撤销 Pod 读取权限一并清除对应日志和编辑内容。旧请求和迟到日志不能恢复受限内容。验证了多次重试、Watch 失效、订阅被替换、慢接收端、SSH 中断、ProxyJump 和模拟 Agent。

### 原生界面与变更保护

- 实际运行并检查浅色表格、滚动位置和选中行、[深色 YAML 与日志同屏](screenshots/m3-build-13/pod-workspace-dark.png)、原生设置及导入窗口。日志测试覆盖 2,000 行高密度 ANSI 和搜索结果、连续窗口重叠的 1,800 行、暂停与恢复、选择稳定性。
- 分别打开两个实例的编辑器，切换侧栏后按原实例、Context、资源、UID 和版本核对预演与提交。⌘S 只请求预演。测试覆盖 409、同名对象重建、提交响应丢失、手动只读核对、断线、回执失效和退出保护。发生[结果待确认](screenshots/m3-build-13/manual-check.png)时不自动重放。Secret 提交成功后核对收到 401 的用例单独验证。
- 构建 12 的[写入确认](screenshots/m3-build-12/pod-save.png)、[凭据轮换](screenshots/m3-build-12/credential-rotation.png)、[重连前草稿保护](screenshots/m3-build-12/reconnect-draft.png)和[表格恢复](screenshots/m3-build-12/grid-restored.png)截图与构建 13 本轮输出逐字节一致。

### 真实连接与隔离控制面

**真实连接只读。** 从明确指定的 SSH 主机读取当前 Context 对应的单一配置，通过 `--check-kubeconfig` 使用临时加密副本，严格校验 SSH 主机和 TLS。成功建立 Pod 订阅，读取 YAML、最近 10 行日志、跟随流首批数据、可编辑字段及命名空间 Deployment 列表。实例终端调用本机 kubectl 查询 API 版本。核对本机默认配置和远端原配置均未改变，临时文件已移除。未持久导入真实连接，未对真实集群预演、提交、执行容器命令或注入故障。

**写入只在本机隔离环境进行。** 用交付应用内的引擎分别连接 kube-apiserver 1.23.5 与 etcd 3.5.5、kube-apiserver 1.36.2 与 etcd 3.6.8。每个版本分别启动直连与 SSH 两套独立控制面。验证 List、Watch、断线重列举、工作负载预演与提交、Pod、Service、ConfigMap、Opaque Secret、冲突、UID、同名重建、隐藏字段保留、读回和禁止重放。控制面没有部署 kubelet。

### 资源回收与本地安装包

- Go 竞态检查通过，常规套件中引擎 97 项和 Lab 34 项顶层测试通过，另行运行大列表和两代隔离控制面。原生 kubectl 直连和 SSH 的独立 Context、List 和 Watch 通过。Swift 格式、Go vet、第三方声明与应用签名检查通过。
- 连续开关 50 个容器终端和 50 条端口转发。竞态检查中协程数保持 25，文件描述符保持 12，活动流回到零。强制退出专用 Lab 自检进程后，21.6 毫秒内确认 6 个子孙进程退出、两个终端主目录和临时配置、Unix 套接字及运行目录回收，8 个端口均可重新绑定。
- 两个 DMG 均完成映像校验、只读挂载、Applications 链接、签名和三个可执行文件架构检查。Apple Silicon 版完成挂载应用自检。当前机器无法运行 Rosetta，Intel 版仅验证构建和包结构。本地临时签名，未用 Developer ID 签名或公证，未公开发布。

| 构建 13 本地安装包 | SHA-256 |
| --- | --- |
| Macubernetes-0.4.0-macOS-arm64.dmg | `c298afe72e3ca9832e600a647d15112092f1300d017e122c63978669de00f511` |
| Macubernetes-0.4.0-macOS-x86_64.dmg | `f42ea7dfcf16e480b5bef6b79723d8b343f4d73ac1be0bc449695d5ec8e4c159` |

**本轮未覆盖** Intel 真机、真实 kubelet 的容器终端和端口转发、企业认证插件、真实换网、物理休眠唤醒及 Instruments 帧率。未执行半小时静置或八小时混合负载。以下 RC 记录保留各自的环境与结论。

---

## Macubernetes 0.4.0 RC5 验收记录

构建 8，对应应用源码 `3edaca2`。此记录区分真实集群只读检查、隔离控制面写入测试和模拟故障演练。操作步骤与编辑范围见[试用指南](M3.md)。

### 真实集群只读检查

在真实测试集群中，原配置指向本机转发端口。测试前后该端口均无外部监听。Macubernetes 使用 SSH Tunnel 与远端 API 目标建立连接，沿用配置中的 CA 和 TLS 名称校验证书。

使用 Apple Silicon 正式候选应用进行导入，预检后保存加密副本。另起同一应用的新进程，从磁盘重新加载连接和加密内容，完成以下检查。

- 成功建立应用管理的 SSH 隧道、Pod 列表和订阅，确认收到实际资源数据。
- 读取 Pod 的 YAML 快照与可编辑字段。读取同命名空间的 Deployment 列表。
- 首次尝试读取日志返回 HTTP 406，已修复过窄的 Accept 请求头。重测取得最近 10 行日志和实时流首批内容。模拟服务增加同类拒绝条件。
- 实例终端运行本机 kubectl，只读请求 API 版本。命令结束后关闭临时终端和连接。
- 原始文件与默认 kubeconfig 的内容、inode、修改时间、权限不变。应用连接清单只存储加密副本引用和连接参数，密文文件权限 `0600`。本记录不包含真实业务对象名、地址、密钥或日志正文。

未向该集群提交变更、触发服务端 dry-run、执行容器命令或制造网络故障。上述检查不能替代业务集群的实际写入或长时间跟随测试。真实连接回归须单独指定，见[测试说明](../lab/README.md)。

### 原生设置与 YAML 保存

- 通过菜单的 ⌘, 动作验证设置窗口复用及三个原生工具栏页面。检查 YAML 缩进和反向缩进。测试使用单独的偏好域。
- 使用实验 Pod 的原生编辑器更改标签，触发 ⌘S 对应的预览动作。未确认前再次读取仍是原值。侧栏切到另一个实例，原窗口仍然提交到正确目标。读回确认后恢复标签，测试了未保存草稿提示条件。
- 八类新增资源均在直连及 SSH 模拟服务测试。真实控制面另用两套隔离 kube-apiserver v1.23.5 和 etcd v3.5.5，直连及 SSH 分别验证 Pod、Service、ConfigMap。包括 dry-run 不写入、制造并发冲突、重新预览后提交、只读核对、拒绝重放。直接读取验证了隐藏的环境变量、其他容器、初始化容器、注解和配置数据按预期保留。
- 原有工作负载、普通 Opaque Secret 和元数据保护回归通过。Go vet、竞态检测、原生 UI 自检、第三方声明检查均通过。50 次容器终端和 50 次端口转发开关后，Go 协程仍为 23、文件描述符为 12、活动流为零。

### 断线与恢复

两个模拟实例各加载 10,000 个 Pod。SSH 一侧 API 停止响应 60 秒，另一侧终端、订阅和转发可用。受影响的终端及转发停止，保留可筛选的旧快照和日志。

| 本次观测 | 用时 |
| --- | ---: |
| 标记数据过期 | 4.414 秒 |
| 30 次切换已缓存实例并布局，P95 | 48 毫秒 |
| API 恢复响应至自动重新在线 | 22.907 秒 |
| 单独中断 SSH，恢复 SSH 至重新在线 | 0.788 秒 |
| 单独测试手动重连 | 0.419 秒 |
| 强制结束引擎后恢复 | 1.711 秒 |
| 暂停引擎后恢复 | 4.865 秒 |

自动重连采用带随机抖动的退避，长故障后可能仍需等待下一次重试。主线程探测 487 个样本，P95 为 0.063 毫秒，最大 290.6 毫秒，出现在关闭设置窗口的开始时刻。首秒后最大 16.94 毫秒。布局与排队耗时不能代表实际屏幕出帧时间。

两个实例终端、一个容器终端和两条端口转发开启期间，强制结束专用测试应用。53.4 毫秒后观测到所有子进程退出，临时 kubeconfig、运行目录和 Unix 套接字已清理，全部端口可重新绑定。

### 候选版与长期测试

RC3 与 RC4 的一次性耐久测试提前结束，不合并其时长。RC5 的首次启动在日志颜色检查中失败。用固定毫秒数 `.201` 复现了测试错误匹配时间戳和 HTTP 状态码的情况。候选包保留原自检，源码中的测试已改为匹配完整日志片段。该改动不涉及应用渲染。RC5 重新自检通过后，在静置阶段主动停止了耐久测试。未完成半小时静置和八小时混合负载，不对长期运行表现作结论。

Apple Silicon 与 Intel 两个安装包均已验证磁盘映像、代码签名、主程序与两个辅助程序架构、Applications 链接，以及从只读挂载的应用启动完整自检。Intel 版通过 Rosetta 自检。候选应用采用本地临时签名，未做 Apple 公证。未验证 Intel 真机、真实容器 exec、企业认证插件、物理休眠唤醒和 Instruments 屏幕帧率。

| 安装包 | SHA-256 |
| --- | --- |
| Macubernetes-0.4.0-rc.5-macOS-arm64.dmg | `af0f517272b821ab39d4c47c98dd2a7010b8a0abda2efd4706dc5a5bf7c9520a` |
| Macubernetes-0.4.0-rc.5-macOS-x86_64.dmg | `d81b00814f5db998fc4e4a1908fa90e4eea2f4f744ce9bcda312459c5de9833f` |

---

## RC4 历史验收记录

构建 7，应用源码提交 `3f9b6d1`。在 Apple Silicon Mac 上使用隔离配置、临时认证信息和本机回环地址测试。安装包使用工作区现有的打包脚本和图标。没有连接个人或生产集群。界面和操作限制见[试用指南](M3.md)。

### 连接配置与终端

- [添加集群](screenshots/add.png)只有一套保存行为。原生文本框接收整份配置后自动识别两个 Context，选择配置声明的当前项并收起正文。文件导入读取相同配置。编辑旧连接时保留原 Context、命名空间和相对路径基准。取消未写入连接。
- 加密副本经写入、读取、替换和移除后，原文件内容未改变。测试使用隔离的临时密钥，不涉及真实登录钥匙串授权。连接清单通过权限为 `0600` 的临时文件原子替换。引擎另用 8 MiB 边界样本验证原文件移除后导入和粘贴仍可独立解析。
- [实例终端](screenshots/context-terminal.png)的本机 zsh 通过 PTY 启动、改变尺寸、执行命令和退出。在 Lab Alpha 打开后切至 Lab Beta，终端内运行原生 kubectl 查询当前 Context 和 Pod 列表，仍返回 Alpha 的数据。临时 kubeconfig 只包含单一 Context、回环地址和会话凭据。关闭后清理临时 HOME 与配置。
- 通过实际构建的引擎，分别在直连及 SSH 上使用 kubectl 1.33.9 测试 LIST 和 Watch，验证实例覆盖及继承命名空间。原始测试 kubeconfig 的字节、inode、修改时间、权限和当前 Context 均未改变。两跳 SSH 使用隔离的内存 Agent 验证。
- 让两个实例终端、一个容器终端和两个转发窗口同时工作，再强制结束专用测试应用。40.8 毫秒后观测到六个子进程均退出，相关端口全部可重新绑定，两个临时终端配置、Unix 套接字和本次运行目录均已清理。强制退出不会撤销集群已接受的操作。

### 断线与恢复

两个实例各加载 10,000 个 Pod。让 Alpha 的 API 停止响应 60 秒，保留底层连接。已打开的 Alpha 终端和转发停止，Beta 终端仍能执行命令，Beta 订阅和转发保持可用。离线实例可继续筛选、打开连接设置和回看日志。

| 本次观测 | 用时 |
| --- | ---: |
| 标记数据过期 | 3.560 秒 |
| 30 次切换已缓存实例并布局，P95 | 35 毫秒 |
| API 恢复响应至自动重新在线 | 21.496 秒 |
| 另行中断 SSH，恢复 SSH 至重新在线 | 0.835 秒 |
| 单独测试手动重连 | 0.351 秒 |
| 强制结束引擎后恢复 | 1.107 秒 |
| 暂停引擎后恢复 | 4.912 秒 |

自动重连采用带随机抖动的退避。接口已恢复时，可能仍需等到下一次重试。主线程探测共 502 个样本，P95 为 0.052 毫秒，最大 284.6 毫秒，出现在关闭设置的开始时刻。首秒之后最大 4.61 毫秒。布局与主线程排队耗时不能代替真实屏幕首帧测量。

在独立 gRPC 客户端中，从发起订阅到解码 1,000 和 10,000 个 Pod 的首个快照分别用时 139 和 370 毫秒。模拟 API 持续故障 64.803 秒期间，另一个实例持续接收更新，健康检查用时 146 微秒。50 次容器终端和 50 次转发开关后，Go 协程仍为 23，文件描述符仍为 12，活动流为零。

### 日志、YAML 与变更保护

- 实际原生文本视图验证 ANSI 颜色和 RGB 值、实时跟随、选择稳定性、按级别与文字筛选、暂停和继续。验证 UID 变化、旧响应、切换容器和上一实例日志。日志测试使用模拟容器端。
- [Pod YAML 与控制台](screenshots/pod-workspace-dark.png)复用相同 Pod 的日志标签。测试了 YAML 行号跳转、折叠还原、语法高亮、重复键和本地诊断。Pod YAML 保持只读。
- 服务端变更测试另起两套独立的 kube-apiserver v1.23.5 和 etcd v3.5.5，分别经直连和 SSH 验证工作负载与普通 Opaque Secret 的预览、提交、冲突、删除与同名重建保护。桌面自检覆盖丢失响应后的只读核对、禁止自动重放、退出提醒和 Secret 显示 15 秒后清空。
- 回归包含 Swift 格式检查、Go vet、引擎竞态检测、隔离协议测试、第三方声明检查。未验证真实 kubelet、企业认证链、生产代理、物理网络切换和休眠唤醒。尚未使用 Instruments 进行真机帧率测量。

### 安装包与耐久测试

两个架构的安装包均已验证镜像、代码签名、主程序及两个辅助程序的架构、应用程序目录链接，并在只读挂载后从包内启动完整自检。Intel 版本通过 Rosetta 测试，未使用 Intel 真机。应用为本地临时签名，未做 Apple 公证。

| 安装包 | SHA-256 |
| --- | --- |
| Macubernetes-0.4.0-rc.4-macOS-arm64.dmg | `a56ebb5b85ded3c25ea455927c06bdb5713975c68d3ec998310c3123807ab4be` |
| Macubernetes-0.4.0-rc.4-macOS-x86_64.dmg | `4dc065515fe5af72fd2b3233940f6979e0876042c85fce7327e2cb2e10f6b3a6` |

RC4 的独立耐久测试提前结束，未计入新版结果。

---

## RC3 历史验收记录

本次记录对应构建 6，应用源码提交 `8db2517`。操作步骤和限制见[试用指南](M3.md)。测试系统为 Apple Silicon Mac，macOS 27.2.1、Swift 6.4、Go 1.26.4、OpenSSH 10.5p1。测试均使用隔离配置和回环地址。没有读取用户的个人凭据、连接用户集群或执行线上变更。

### 断连时能否继续操作

在两个实例各加载 10,000 个 Pod。让经 SSH 的 Lab Alpha 保持 TCP 连接并停止响应 60 秒，直连的 Lab Beta 继续订阅。离线实例可查看旧日志和筛选快照，可以打开设置、关闭标签和切到另一实例。断线一侧的终端、端口转发会结束。恢复后只重建只读订阅。

| 实测项目 | 长故障自检 | 加开系统采样复测 |
| --- | ---: | ---: |
| 前台标记数据过期 | 7.891 秒 | 7.463 秒 |
| 30 次切换到已缓存实例并强制布局，P95 | 40 毫秒 | 73 毫秒 |
| 恢复 API 响应至重新在线 | 2.808 秒 | 2.264 秒 |
| 另行切断 SSH 后，恢复 SSH 至重新在线 | 1.448 秒 | 0.932 秒 |
| 手动重连 | 0.830 秒 | 0.500 秒 |
| 强制结束引擎后自动恢复 | 2.526 秒 | 1.439 秒 |
| 暂停引擎后自动恢复 | 4.870 秒 | 5.103 秒 |

以上记录为两次具体观测。自动重连使用有抖动的退避，恢复时长取决于当时所处的重试周期，长故障后可能等到下一轮重试。应用收到网络恢复或 Mac 唤醒信号时会优先检查当前实例，再错开其他可重试的连接。自动检查的资格判断已测试，未实际切换电脑网络或触发休眠。

两次测试在关闭设置时开始从后台每约 100 毫秒向主线程发一次探测，直至 API 恢复。首轮共 463 个样本，P95 为 0.058 毫秒，最大 288 毫秒。复测共 451 个样本，最大 337 毫秒。两次最大值均为关闭设置时的第一次探测。系统采样显示 AppKit 在 `NSSheetMoveHelper.closeSheet` 中运行窗口动画。首秒后两次观测的最大延迟分别为 5.9 和 10.2 毫秒。测量包含关闭面板的峰值，不能当作真实按键至屏幕首帧的结果。

### 故障恢复和配置隔离

另用 Apple Silicon 应用包中的引擎，通过 gRPC 与独立测试客户端复测。分别在 1,000 和 10,000 个 Pod 下，从发起订阅到解码首个快照耗时 374 毫秒和 1.772 秒，不包含 Swift 渲染。模拟 API 故障持续 64.937 秒，另一侧持续接收更新，本地引擎健康检查耗时 561 微秒。独立流测试开关 50 次终端和 50 次 TCP 转发后，文件描述符数量仍为 12，Go 协程仍为 23，活动流回到零。
- 使用私有测试 Agent 和两个本机 SSH 服务。移除临时身份文件后，经别名与 ProxyJump 认证两跳，另一连接同时直连。测试覆盖列表、Watch、日志、终端与端口转发。关闭第二跳后，旧终端和本地监听结束，直连继续收发。恢复后再次认证两跳，重新打开的流正常工作，两跳最终会话数都回到零。
- 分阶段检查合成 kubeconfig 的文件内容、文件标识、修改时间、权限及 current-context。独立配置副本的导入、编辑、删除均未更改来源。自检使用隔离密钥，不覆盖个人钥匙串的解锁行为。
- 强退独立测试客户端时，正运行一个终端和两个回环转发。约 42 毫秒后，六个占用过的端口均可重新绑定，未发现本次启动的辅助进程、SSH、Socket 或运行目录残留。
- 模拟 API 服务覆盖连接暂停、断流、HTTP 410、403、401、证书不匹配和同名重建。协议测试使用模拟容器端。两个临时控制面运行 kube-apiserver v1.23.5 与 etcd v3.5.5，分别走直连和 OpenSSH，验证真实 API 的 List、Watch、版本冲突和受控变更。

### 写入和 Secret

- Deployment、StatefulSet、DaemonSet 预览、提交及删除在两套控制面通过。旧 UID 和 resourceVersion 的 Apply 返回 409。HTTP/2 丢响应并切换连接的测试中，四类工作负载操作均只发送一次写请求。
- 在两套控制面验证 Opaque Secret 预览、新建、列键、编辑和删除。同名重建后的旧 PATCH、DELETE 都返回 409，读回确认新对象未被修改。新建前后核验命名空间 UID 与状态。父命名空间读取和创建子对象之间无法建立原子条件，详见[变更注意事项](M3.md)。
- 网关普通 404 及错误对象的 NotFound 保持未核实。仅在确认服务端返回目标对象的标准 Kubernetes 状态时，才判断该对象已不存在。结果不明时保留只读核对入口，避免自动重发。
- Secret 正常显示后经过 15 秒清空，取消时立即清空。访问资格失效后到达的旧响应不会显示。自检直接调用面板所用的异步显示逻辑。退出保护验证了提交中和结果不明时应提示、核对成功后正常退出，未代替人工验证系统弹窗。

### 交付与适用范围

版本暂保留 RC 标记。Helm 仅查看基于 Secret 的发布状态和修订历史。Secret 修改限普通可变的 Opaque 对象。工作负载编辑限已有的三类资源。尚待实际环境验证的有真实容器和 kubelet、企业认证及代理、物理唤醒和网络切换、Intel 真机与屏幕首帧。当前机器只有 Command Line Tools，未安装可用的 Instruments。安装包使用临时签名，未做 Apple 公证。

两份磁盘映像均通过只读挂载、Applications 链接、架构和代码签名检查，再从映像内启动完整自检。Intel 版经 Rosetta 运行。主程序、kube-engine 与 kube-lab 都只包含该安装包指定的架构。

| 安装包 | SHA-256 |
| --- | --- |
| Macubernetes-0.4.0-rc.3-macOS-arm64.dmg | `76c8e18aee37befd0da7c86ae2457d5380370a9e04e9aa94aa151cc8097cf7c8` |
| Macubernetes-0.4.0-rc.3-macOS-x86_64.dmg | `b9f8870b3df7fa163e2354fa21b66613bc779ba4cecf7cff6ff2c5866045d141` |
