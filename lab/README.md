# 本机实验环境与协议验收

打开应用内的实验环境，可以用 **Lab Alpha** 模拟断开跳板机或 API 停止应答，同时通过 **Lab Beta** 检查另一条连接。默认每个集群包含 5 个节点、4 个命名空间和 20 个合成 Pod。`default`、`platform`、`system` 分别有 8、8、4 个 Pod，`sandbox` 为空。编号 05 的工作节点已暂停调度，没有 Pod。观察 `api-gateway` 行的重启次数，正常时它约每 5 秒变化一次。

可在 `default` 的 `api-gateway` Pod 中切换 `api-gateway` 与 `proxy` 两个容器。两者都提供当前和上一次运行的合成日志。日志里的时间戳、请求耗时、故障记录均为演示数据。上一次运行的末尾有 `shutdown complete`，当前运行的末尾有 `GET /readyz`。另有专门用于检查遮盖效果的测试字符串，预览时会显示 `[REDACTED]`。

实验 API 提供 Deployment、StatefulSet、DaemonSet、ReplicaSet、Job、CronJob、Service、Ingress 和 Event 的列表与详情。切换到 `platform` 可检查范围筛选，切换到 `sandbox` 可检查空结果。各资源类型使用独立的固定样例。实验服务没有控制器，不能根据副本数推断实际 Pod 数量。

还可查看 ConfigMap、PersistentVolumeClaim、PersistentVolume、StorageClass、Role、RoleBinding、ClusterRole、ClusterRoleBinding 与 CustomResourceDefinition 的列表和单项预览。ConfigMap 包含 3 个文本键和 1 个二进制键，预览仅展示键名并遮盖值。CRD 仅提供定义。Pod 指标按容器求和，默认列表中的 api-gateway 约为 75m CPU、96 MiB 内存。指标为合成的 15 秒快照，无单项 YAML。

选择运行中的 Pod 试用终端。连接后会显示 `Macubernetes Lab`。可输入 `help`、`hello`、`pwd`、`whoami`、`exit`，支持退格、Ctrl+C 和 Ctrl+D。所有回答均固定，既不调用本机 Shell，也不运行用户输入。端口转发选择远端 `8080`、本机自动分配。用浏览器访问界面显示的本机地址可看到 `Macubernetes Lab`，发送四字节 `ping` 可收到 `pong`。实验服务只在流内响应，不会连接其他端口。

两个 HTTPS 服务和一个 SSH 服务均监听随机 IPv4 回环端口。每次运行生成临时证书、SSH 密钥、known_hosts、SSH 配置及 kubeconfig，退出时清理。SSH 服务只接受本次生成的测试密钥，只允许向固定的实验 API 转发，拒绝 Shell、远程转发和其他目标。无需启动系统 sshd，无需读取个人集群。

## 复现

在源码根目录运行。需要 Go 1.26 和 macOS 自带的 OpenSSH。首次构建可能需要联网下载 Go 模块。

```bash
./lab/check.sh
KH_LONG=1 KH_SCALE=1 ./lab/check.sh
```

第一条运行常规回归。第二条额外维持至少 60 秒的 API 无响应，并测试 1,000 和 10,000 个 Pod 的首批快照与后续更新。脚本将普通版与流协议测试版实验服务分别编译到临时目录。引擎测试会启动独立的测试进程，并在崩溃场景中强制结束该进程。

如需手动控制实验服务，在源码根目录执行 `(cd lab && go run . -stdio)`。第一行 JSON 包含生成的文件路径与 SSH 端口。直连使用 `direct-lab` context。SSH 路径使用 `tunnel-lab`、别名 `kh-lab` 和 JSON 中的 `ssh_config`。隧道目标为保留域名 `api.macubernetes.invalid:6443`，仅由本机实验 SSH 服务映射到固定 TLS 端点。切勿把它当作公网服务。可用 `-pods 1000` 改变测试数据量。

在同一终端每次输入一行控制命令。应用只展示其中的常用故障。无 `-stdio` 时，可将命令写入 JSON 中 `mode` 指定的文件，用 Ctrl+C 退出。

| 命令 | 仅对 Lab Alpha 生效的操作 |
| --- | --- |
| `normal` | 恢复服务，等待下一轮自动重试 |
| `blackhole` | 保持 SSH 和既有连接，不推送 Watch，收到的新请求持续等待客户端超时或取消 |
| `ssh-down` | 断开所有实验 SSH 会话并拒绝后续握手 |
| `target-down` | SSH 可登录，新的转发通道收到目标连接失败 |
| `api-down` | TLS 后关闭 API 请求连接 |
| `unauthorized` / `forbidden` | 分别在 API 返回 401 或在 Pod 请求返回 403 |
| `nodes-forbidden` / `namespaces-forbidden` | 仅让节点或命名空间列表返回 403。其他资源和 Pod 监听继续工作 |
| `catalog-forbidden` | 读取上述资源目录列表时返回 403，Pod 订阅与日志仍可用 |
| `document-forbidden` | 读取单个 Pod 或上述目录对象时返回 403，也会影响读取日志前的 Pod 身份核验 |
| `logs-forbidden` | 仅在读取 Pod 日志时返回 403 |
| `replaced-during-log` | 在读取日志后变更返回的 Pod UID，验证引擎丢弃与原对象不匹配的日志 |
| `metrics-forbidden` / `metrics-unavailable` | 仅让 Pod 指标列表返回 403 或 503 |
| `streams-forbidden` | 建立终端或端口转发时返回 403，仍可查看 Pod |
| `replaced-before-stream` / `replaced-during-stream` | 在初次 GET 或协议升级期间返回不同的 Pod UID，验证引擎拒绝继续建立会话 |
| `large-log` | 返回超长日志，检查 1 MiB 上限及截断提示 |
| `gone` | 下一次 Watch 返回 410，随后恢复正常 |
| `exit` 或 stdin EOF | 在 `-stdio` 模式下停止整个实验服务，清理临时凭据 |

## 协议覆盖

测试环境为 macOS 27.2.1 arm64，Go 1.26.4，系统 OpenSSH 10.5p1，client-go v0.36.0，gRPC-Go v1.79.3。服务端为本目录的本机模拟程序，`/version` 中的 `v1.34.2` 是合成值。

| 测试路径 | 直连 | SSH 隧道 | 检查内容 |
| --- | --- | --- | --- |
| Pods LIST / WATCH | 通过 | 通过 | Go 引擎、真实 gRPC / Unix Socket、初始快照与流式变更 |
| Nodes / Namespaces LIST | 通过 | 通过 | 复用已连接的会话，独立于 Pod 列表读取空闲节点和空命名空间 |
| `catalog` | 通过 | 通过 | 十八类资源和 Pod 指标，含限定范围查询、空列表和无指标服务 |
| `document` | 通过 | 通过 | Pod 和十八类资源的只读 YAML 预览，以及不匹配 UID 的拒绝处理 |
| `podLogs` | 通过 | 通过 | 容器选择、上次运行、指定尾行数、部分敏感文本遮盖与无可用历史记录 |
| Logs follow | 通过 | 通过 | 10 行历史记录和首行实时日志 |
| 终端和转发 · gRPC / Unix Socket | 通过 | 通过 | 输入与回显、HTTP GET、API 超时后自动回收、另一个集群维持可用 |
| Exec · SPDY | 通过 | 通过 | `v4.channel.k8s.io` 固定标准输出和成功状态 |
| Exec · WebSocket | 通过 | 通过 | `v5.channel.k8s.io` 二进制通道 |
| Port Forward · SPDY | 通过 | 通过 | `portforward.k8s.io` 本机随机端口收发 ping / pong |
| Port Forward · WebSocket | 通过 | 通过 | `SPDY/3.1+portforward.k8s.io` 本机随机端口收发 ping / pong |

`catalog_test.go` 使用普通版本的实验服务，验证三类只读请求。额外的拒绝访问、读取期间替换 UID 和大日志测试仅对 Lab Alpha 注入。当前日志接口读取固定行数的快照。下方独立的 follow 协议测试检查持续传输。

`resources_test.go` 验证空闲节点和空命名空间、连接身份变更后的查询隔离，以及单独拒绝某类资源时的权限提示。模拟环境的节点与命名空间支持按需查询和刷新，只有 Pod 使用持续监听。

`integration_test.go` 通过私有 Unix Socket 驱动独立引擎，验证身份校验、故障、并发订阅、子进程退出和重建。`jump_test.go` 另启一个只转发到第二跳的回环 SSH 服务，通过专用内存 SSH Agent 签名登录两跳，校验 ProxyJump 下的 Pod 列表与两条连接的回收。

`platform_test.go` 验证 ConfigMap 内容遮盖、存储、RBAC、CRD 定义和多容器指标，另有 403 及不可用分支。`stream_rpc_test.go` 在跨进程测试中同时打开两个终端及两条端口转发。Lab Alpha 不再应答 API 时，Lab Beta 的终端和 HTTP 请求仍能响应。确认 API 超时后，Lab Alpha 的终端报错，本地端口停止监听。

流式协议测试位于 `../engine/streams_test.go`，直接调用引擎的连接配置与 OpenSSH 隧道，分别检查 TLS、原始 HTTP Host 和 Bearer 认证。SPDY 使用显式升级传输，WebSocket 在回环转发时保留原始 Host 与服务器证书验证名。

**测试边界**　普通实验服务提供 SPDY 终端与转发，`streamtest` 构建标签额外启用 WebSocket 协议测试端点。`../engine/podstream_test.go` 使用进程内 gRPC 连接测试输入、调整尺寸、退出、端口冲突、主动取消和连接失效。上述协议测试未覆盖真实 kubelet、真实容器、硬件密钥、用户的 SSH Agent、企业跳板策略或 Swift 终端渲染。大列表耗时从发送订阅到 Go 测试端解码完成，不含 Swift 渲染。

## 可选的真实 Kubernetes 控制面测试

`real_controlplane_test.go` 在本机并行启动两套独立的 kube-apiserver 和 etcd。它们仅监听随机回环端口，各用独立的临时目录、证书和测试凭据。测试程序只操作自己启动的 API，普通测试和应用都不会触发这个流程。运行时无需个人 kubeconfig、个人 SSH 密钥或系统 sshd。

已在 kube-apiserver v1.23.5 和 etcd v3.5.5 上验证。两套独立引擎分别经直连和 OpenSSH 隧道同步 Pod，测试程序通过 gRPC 与 Unix Socket 读取引擎事件。两边均收到空的初始列表以及创建、修改镜像、删除 Pod 的变更。测试还向临时 API 注册一个模拟工作节点并写入就绪状态，创建一个空命名空间。即使将 Pod 订阅限制在 `default`，仍然能在相同会话上查询完整的节点和命名空间列表。SSH 测试中，程序还在切断隧道之后向临时 API 创建 Pod，确认自动重连后重新列举能看到新对象，并能继续接收删除事件、查询节点和命名空间。

测试程序还向两个临时 API 分别提交上述十八类对象，验证列表、单个对象的 YAML 预览、UID 不匹配及 Pod 详情读取。独立 API 没有部署 metrics-server，验证指标服务不可用的提示。未调度的 Pod 没有关联的 kubelet，因此真实控制面在此处只验证读取日志的失败处理。

复现时请在源码根目录运行，先把 `KH_REAL_ASSETS` 换成已安装的可信 envtest 二进制目录。其中应包含 `kube-apiserver` 和 `etcd`。临时目录应使用较短的本地路径，以免超过 Unix Socket 路径长度限制。

```bash
(
  set -eu
  export KH_REAL_ASSETS="/path/to/envtest/binaries"
  KH_REAL_TMP="$(mktemp -d /tmp/kh-real.XXXXXXXX)"
  export KH_REAL_TMP
  trap 'rm -rf "$KH_REAL_TMP"' EXIT
  export KH_ENGINE="$KH_REAL_TMP/kube-engine"
  (cd engine && go build -o "$KH_ENGINE" .)
  (cd lab && go test -race -count=1 -v -run '^TestRealControlPlane$' .)
)
```

此项测试只启动 API Server 与存储，没有调度器、实际工作节点或 kubelet。节点及其状态由测试代码写入，测试不会拉取镜像或运行容器。成功获取日志、终端与端口转发的协议结果仍来自模拟服务。
