# 本机实验环境与协议验收

打开应用内的实验环境，可以用 **Lab Alpha** 模拟断开跳板机或 API 停止应答，同时通过 **Lab Beta** 检查另一条连接。默认每个集群包含 5 个节点、4 个命名空间和 20 个合成 Pod。`default`、`platform`、`system` 分别有 8、8、4 个 Pod，`sandbox` 为空。编号 05 的工作节点已暂停调度，没有 Pod。观察 `api-gateway` 行的重启次数，正常时它约每 5 秒变化一次。

可在 `default` 的 `api-gateway` Pod 中切换 `api-gateway` 与 `proxy` 两个容器。两者都提供当前和上一次运行的合成日志。日志里的时间戳、请求耗时、故障记录均为演示数据。上一次运行的末尾有 `shutdown complete`，当前运行的末尾有 `GET /readyz`。另有专门用于检查遮盖效果的测试字符串，预览时会显示 `[REDACTED]`。

`api-gateway` 的默认快照有 32 行，含启动记录、HTTP 请求、缓存命中、上游超时与恢复、JSON 事件及多行错误。应用输出提供基本色、256 色和 RGB 的 ANSI SGR 示例。时间戳由实验 API 按请求添加。使用 `followLogs` 跟随当前容器时，每隔约 1.3 秒追加一行，返回由尾行数限制的完整滚动快照。切换到 `proxy` 可以检查独立的代理日志。`previous` 只支持快照。

实验 API 提供 Deployment、StatefulSet、DaemonSet、ReplicaSet、Job、CronJob、Service、Ingress 和 Event 的列表与详情。切换到 `platform` 可检查范围筛选，切换到 `sandbox` 可检查空结果。各资源类型使用独立的固定样例。实验服务没有控制器，不能根据副本数推断实际 Pod 数量。

还可查看 ConfigMap、PersistentVolumeClaim、PersistentVolume、StorageClass、Role、RoleBinding、ClusterRole、ClusterRoleBinding 与 CustomResourceDefinition 的列表和单项预览。ConfigMap 包含文本键和二进制键。数据视图按键显示普通文本，YAML 视图显示完整清单，受保护内容在保存时须保持原值。CRD 包含命名空间级和集群级的自定义资源实例及只读 YAML。Pod 指标按容器求和，默认列表中的 api-gateway 约为 75m CPU、96 MiB 内存。指标为合成的 15 秒快照，无单项 YAML。

如需查看 Secret 元数据或 Helm 版本，请打开 `default`。合成的 `demo` 版本 1 已被替代，版本 2 已部署。列表仅支持 Kubernetes `PartialObjectMetadataList`，Helm 记录不存储发布包。普通 Secret `demo-settings` 含 UTF-8 文本与二进制示例。列表不取值，选中 Secret 后可逐键显示，仅当前键会短时显示。管理时引擎读取该对象以核对类型、键名和前置条件，预览与管理响应不包含值。切换到 `platform` 可看到独立的 `image-pull` 和 `ingress` 样例。

在实验集群中可在 `default`、`platform` 或 `sandbox` 创建一个普通 Opaque Secret，尝试添加、修改或移除键，再删除整个对象。请只用无实际用途的测试数据。修改已有 Secret 的键值点一次「保存」，后台校验通过后便会提交。新建和删除整个对象仍需确认。提交后可刷新核对。两个集群各自保存一份内存状态，最多各 64 个 Secret（含初始样例）。重启实验服务即可丢弃所有编辑。Helm、系统命名空间、不可变、控制器管理或带保护标记的 Secret 不允许改动。

测试快捷工作负载操作时，可选择 `default/api-gateway` Deployment，从「变更」菜单进行预演，再按提示输入完整的 `default/api-gateway` 确认。Deployment 与 StatefulSet 支持改副本数。两者和 DaemonSet 均支持变更 YAML、滚动重启及删除。可用 `system/ingress` Deployment 和 `platform/registry` StatefulSet 分别检查删除保护、OnDelete 策略下的重启限制。

也可在 Lab Alpha 或 Lab Beta 选择 `default` 下的 `api-gateway` Pod，在可编辑的 YAML 中把 `team: platform` 改为 `team: console`，或修改第一个容器的 `image`。按 ⌘S 保存，等待提交完成后重新打开检查，随后可以再改回原值。Pod 只开放标签和镜像，容器顺序、端口与受保护的环境变量保持原样。模拟重启次数仍约每 5 秒变化，只有实际保存才会改变可编辑对象的版本。真实 Kubernetes 中的对象版本仍可能随控制器更新而改变。

Service、Ingress、ReplicaSet、Job、CronJob 和 PersistentVolumeClaim 支持编辑标签与可见的 spec 字段。打开 `default/api-gateway-settings` ConfigMap 的编辑器，可将 `region: local` 改为 `region: staging`，也可增删普通文本键。疑似凭据和 `binaryData` 保持原样。可尝试将 Service 的 `targetPort` 改为 9090 并保存。改为 65536 时，后台服务端校验会拒绝保存。YAML 编辑使用 JSON Merge Patch，在服务端校验 UID 与 resourceVersion。

**写入范围**　实验 API 的变更仅存在于当前实验进程中，支持预置资源和普通 Opaque Secret。预览执行 `dryRun=All`，提交按 UID 和 resourceVersion 进行条件更新，两个集群互不影响。实验服务只模拟部分字段校验，不包含调度、镜像拉取、容器执行、级联删除或控制器调谐。修改副本数不会改变已就绪副本数或示例 Pod 数量。在同一进程中切回 `normal` 不会还原修改，重新启动实验服务会重置所有内容。

选择运行中的 Pod 试用终端。连接后会显示 `Macubernetes Lab`。可输入 `help`、`hello`、`pwd`、`whoami`、`exit`，支持退格、Ctrl+C 和 Ctrl+D。所有回答均固定，既不调用本机 Shell，也不运行用户输入。端口转发选择远端 `8080`、本机自动分配。用浏览器访问界面显示的本机地址可看到 `Macubernetes Lab`，发送四字节 `ping` 可收到 `pong`。实验服务只在流内响应，不会连接其他端口。

两个 HTTPS 服务和一个 SSH 服务均监听随机 IPv4 回环端口。每次运行生成临时证书、SSH 密钥、known_hosts、SSH 配置及 kubeconfig，退出时清理。SSH 服务只接受本次生成的测试密钥。隧道账号只允许向固定的实验 API 转发。节点终端账号只提供模拟交互，使用实验配置中的 `kh-node-lab` 可连接，`kh-node-lab-wrong` 用于验证主机密钥错误被拒绝。无需启动系统 sshd，无需读取个人集群。

## 复现

在源码根目录运行。需要 Go 1.26 和 macOS 自带的 OpenSSH。首次构建可能需要联网下载 Go 模块。

```bash
./lab/check.sh
KH_LONG=1 KH_SCALE=1 ./lab/check.sh
```

第一条运行常规回归。第二条额外维持至少 60 秒的 API 无响应，并测试 1,000 和 10,000 个 Pod 的首批快照与后续更新。脚本将普通版与流协议测试版实验服务分别编译到临时目录。引擎测试会启动独立的测试进程，并在崩溃场景中强制结束该进程。

单独运行 `python3 lab/check_vault.py` 可以验证登录钥匙串的跨进程读写。这个可选检查在临时目录编译 ConfigVault 的隔离副本，使用独立的随机服务名，在登录钥匙串中创建一条测试密钥。新进程验证合成配置可解密、密文文件权限为 0600。随后只删除该服务的测试项，确认缺失密钥时拒绝读取且不自动补建。检查不读取已有连接，不调用 Kubernetes，也不改变默认钥匙串。需要已解锁的登录钥匙串，禁止交互式授权。

已构建应用后，可在 macOS 图形会话单独运行强制退出短测。将下面的路径替换为本次构建的应用路径，避免与其他界面自检同时运行。

```bash
python3 lab/check_crash.py ../Macubernetes-local.app
```

脚本使用独立的 `HOME`、`TMPDIR` 和 `KH_QA_ROOT` 启动内置 Lab 自检。确认两个实例终端、两条端口转发和 HTTP 请求均已就绪后，只向自己启动的 `--self-check` 子进程发送 SIGKILL。随后检查引擎、SSH 守护进程、OpenSSH、Lab 和两个 zsh 都已退出，临时 kubeconfig、终端主目录、Unix socket 和运行目录已删除，并同时重新绑定全部 8 个回环端口。计时从强制退出开始，到端口重新绑定成功为止。

本机终端的上下文测试默认用 Go 客户端检查回环 HTTPS、临时凭据和 Pod 列表与监听。若要同时用本机安装的原生 `kubectl` 验证，请将下例中的路径替换为该程序的绝对路径。

```bash
KH_KUBECTL=/usr/local/bin/kubectl ./lab/check.sh
```

每次调用 `kubectl` 都使用独立的临时 HOME、缓存和 TMPDIR，并将 `KUBECONFIG` 和 `--kubeconfig` 显式设为本次实验引擎生成的单一上下文文件。测试先核对文件权限、回环地址、内嵌 CA 和临时身份。随后检查 `config current-context`、默认命名空间、`get pods` 的表格与 JSON，以及 `get pods --watch-only` 收到的更新。此流程无需启动本机 Shell、系统 sshd 或真实集群。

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
| `logs-eof` | 在下一次推送时结束日志流，Pod 列表与 Watch 保持可用 |
| `logs-deleted` | 从 Lab Alpha 的列表移除 api-gateway，发出 DELETED 事件。切回 normal 时恢复 |
| `replaced-during-log` | 在读取日志后变更返回的 Pod UID，验证引擎丢弃与原对象不匹配的日志 |
| `metrics-forbidden` / `metrics-unavailable` | 仅让 Pod 指标列表返回 403 或 503 |
| `streams-forbidden` | 建立终端或端口转发时返回 403，仍可查看 Pod |
| `replaced-before-stream` / `replaced-during-stream` | 在初次 GET 或协议升级期间返回不同的 Pod UID，验证引擎拒绝继续建立会话 |
| `large-log` | 返回超长日志，检查 1 MiB 上限及截断提示 |
| `secrets-forbidden` / `secrets-no-metadata` | 读取 Secret 和 Helm 元数据返回 403 或 406，不允许退回到完整 Secret 列表 |
| `reveal-forbidden` / `reveal-replaced` | 单项读取时返回 403 或改变 Secret UID |
| `secret-immutable` / `secret-owned` / `secret-managed` | 模拟不可变对象、带 ownerReferences 或由控制器管理的对象 |
| `secret-protected` / `secret-finalizer` / `secret-nonopaque` / `secret-helm` | 模拟受保护标记、finalizer、其他类型及 Helm 归属 |
| `secret-mutated` | 让创建或编辑预览返回未经确认的标签，检查预览被拒绝且没有对象落地 |
| `secret-postflight-unauthorized` | 新建 Secret 正式提交成功后，仅让下一次核对该命名空间的 GET 返回 401。Pod Watch 与 Lab Beta 继续工作 |
| `write-forbidden` | 预览和提交均返回 403 |
| `write-invalid` | 预览和提交均模拟服务端校验失败，返回 422 |
| `write-conflict` / `write-missing` | 提交返回 409 或 404，模拟冲突和目标丢失 |
| `write-stale` | 在预览后注入，让提交前 GET 看到不同的 resourceVersion |
| `write-unknown` | 先让正式变更生效，再丢弃响应。可用只读核对确认结果 |
| `gone` | 下一次 Watch 返回 410，随后恢复正常 |
| `exit` 或 stdin EOF | 在 `-stdio` 模式下停止整个实验服务，清理临时凭据 |

## 身份轮换与权限收回

原生自检会在隔离目录创建 `tokenFile`，使用经过 SSH 的合成连接预演 Pod 标签变更，随后以另一个有效的实验令牌替换文件。自检要求订阅重新在线、旧文档和预演凭据失效、旧提交在引擎侧被拒绝、Pod 标签保持原值、Beta 继续在线。另一个用例在 Pod 的 GET 被拒绝后向旧日志页交付迟到帧，检查同一命名空间的日志不会恢复，并保留其他命名空间和实例可访问的数据。

在 `engine` 目录执行 `go test -race -count=1 -run 'Credential|ExecExpiration|FoundationEscapedJSON' .` 可单测临时凭据、证书握手、插件凭据到期、预演过期与 Foundation JSON 的转义路径。外部文件每秒检查元数据，约每分钟复核文件内容。替换保持同一 inode、大小和时间戳时，检测可能需要等到下一次内容复核。连接会继续使用本次已加载的凭据，任何请求都不会自行切换到另一个文件版本。

## 接收方停止读取时的隔离

`subscription_order_test.go` 使用两个各 10,000 Pod 的实例。让一条 SSH 订阅停止接收快照，分别验证手动替换、旧请求迟到和权限撤销后的隧道回收。`TestStalledFollowersReleaseCapacity` 让 16 个日志接收方保持连接但不读取，撤销 Alpha 权限后验证 Beta 可同时使用日志、终端和转发。

向应用交付单次快照或流事件阻塞超过 3 秒时，引擎取消对应的上游连接或流。gRPC 的发送调用仍需接收方恢复读取或取消才能返回。每个引擎最多允许 16 条活动的日志、容器终端和转发流，包含正在结束的调用在内最多 32 条此类 RPC。达到总上限时新请求会明确报错，避免持续堆积。

## 协议覆盖

测试环境为 macOS 27.2.1 arm64，Go 1.26.4，系统 OpenSSH 10.5p1，client-go v0.36.0，gRPC-Go v1.79.3。服务端为本目录的本机模拟程序，`/version` 中的 `v1.34.2` 是合成值。

| 测试路径 | 直连 | SSH 隧道 | 检查内容 |
| --- | --- | --- | --- |
| Pods LIST / WATCH | 通过 | 通过 | Go 引擎、真实 gRPC / Unix Socket、初始快照与流式变更 |
| 本机终端上下文 | 通过 | 通过 | 独立回环 TLS 端口、单一上下文、短期凭据、LIST / WATCH 与关闭失效 |
| Nodes / Namespaces LIST | 通过 | 通过 | 复用已连接的会话，独立于 Pod 列表读取空闲节点和空命名空间 |
| `catalog` | 通过 | 通过 | 十八类资源和 Pod 指标，含限定范围查询、空列表和无指标服务 |
| `document` | 通过 | 通过 | Pod 和十八类资源的只读 YAML 预览，以及不匹配 UID 的拒绝处理 |
| Secret 与 Helm | 通过 | 通过 | 列表仅取元数据，确认后显示选定的普通 Secret，拒绝显示 Helm 内容 |
| Opaque Secret 管理 | 通过 | 通过 | 新建、只列键名、增删改键和删除对象，检查预览无副作用 |
| 工作负载变更 | 通过 | 通过 | 三类工作负载的服务端预览、确认提交、读回和删除 |
| YAML 编辑 | 通过 | 通过 | Pod 等八类资源的条件更新、回显和隐藏字段保留 |
| `podLogs` | 通过 | 通过 | 容器选择、上次运行、指定尾行数、部分敏感文本遮盖与无可用历史记录 |
| `followLogs` · gRPC / Unix Socket | 通过 | 通过 | 实时滚动快照、颜色与遮盖、取消订阅、连接隔离和手动重开 |
| Logs follow · client-go | 通过 | 通过 | 未指定尾行数的兼容测试从 10 行历史开始，再接收首行实时日志 |
| 终端和转发 · gRPC / Unix Socket | 通过 | 通过 | 输入与回显、HTTP GET、API 超时后自动回收、另一个集群维持可用 |
| Exec · SPDY | 通过 | 通过 | `v4.channel.k8s.io` 固定标准输出和成功状态 |
| Exec · WebSocket | 通过 | 通过 | `v5.channel.k8s.io` 二进制通道 |
| Port Forward · SPDY | 通过 | 通过 | `portforward.k8s.io` 本机随机端口收发 ping / pong |
| Port Forward · WebSocket | 通过 | 通过 | `SPDY/3.1+portforward.k8s.io` 本机随机端口收发 ping / pong |

`catalog_test.go` 使用普通版本的实验服务，验证三类只读请求。额外的拒绝访问、读取期间替换 UID 和大日志测试仅对 Lab Alpha 注入。`podLogs` 读取固定行数的快照，`followLogs` 订阅实时日志。

`log_samples_test.go` 检查记录类型、时间戳、SGR 颜色、尾行、推送节奏和取消时的 HTTP 请求回收。`follow_test.go` 经独立引擎进程和私有 Unix Socket 同时跟随两个容器。Lab Alpha 额外检查读取前后身份核验、运行中 UID 改变、Pod 删除、流提前结束和隧道断开。检查旧流结束后，测试显式重新订阅。

`resources_test.go` 验证空闲节点和空命名空间、连接身份变更后的查询隔离，以及单独拒绝某类资源时的权限提示。模拟环境的节点与命名空间支持按需查询和刷新，只有 Pod 使用持续监听。

`integration_test.go` 通过私有 Unix Socket 驱动独立引擎，验证身份校验、故障、并发订阅、子进程退出和重建。`jump_test.go` 另启一个只转发到第二跳的回环 SSH 服务，通过专用内存 SSH Agent 签名登录两跳。移除实验私钥文件后，使用别名和 ProxyJump 验证列表、Watch、容器日志、终端及端口转发。模拟第二跳掉线，验证旧流关闭、直连持续可用、两跳重新认证、恢复后新开流及连接回收。逐阶段复查实验 kubeconfig 的内容、文件标识、修改时间、权限与 current-context。

`context_test.go` 验证 `openContext` 与 `closeContext`。直连和 SSH 路径分别保留原 context 名称。实例指定的命名空间优先于原 context，未指定时继承原值，两者都为空时使用 `default`。测试还包括跨上下文凭据拒绝、SSH 掉线后直连继续可用、重连需新凭据，以及关闭或切换实例后临时文件、监听端口和既有 Watch 的回收。源配置始终为未改动的合成文件。这里检查的是本机终端所用的连接，未覆盖终端界面的键盘交互。

`secret_test.go` 对比默认和限定命名空间的元数据，验证 Helm 历史、禁止无确认读取、旧 UID、读取期间对象替换、无权限及缺少元数据接口等分支。模拟记录成功返回内容的请求数，检查单次确认只发起一次成功的内容读取。

`opaque_test.go` 仅连接进程内的模拟 API。测试值随机生成，RPC 管理响应和测试日志在内存中检查是否包含原文或编码后的值，错误消息不输出请求和响应体。模拟同名重建、竞争写入、权限不足以及确认后断连。新建响应丢失时，无法证明新对象的 UID，因此核对结果仍不确定。编辑和删除可对原有身份做只读核对。上述模拟写入没有连接外部集群。

另有 `opaque_controlplane_test.go` 通过临时 kube-apiserver v1.23.5 和 etcd，分别走直连和 SSH 回环隧道。已验证服务端预览无持久化、新建、键名读取、增删改与空值、删除和同名重建。替换对象后，先前预览被拒绝。以旧 UID 和 resourceVersion 向两套临时 API 发出 PATCH 或 DELETE 均返回 HTTP 409，新对象不变。

`../engine/mutation_identity_test.go` 验证明示的目标身份。创建 Secret 时拒绝无权读取、正在终止或已被替换的命名空间。核对删除结果时，网关返回的 HTML 404 及错误对象的 NotFound 都不能确认目标消失。HTTP/2 丢失响应并更换连接后，仍只允许原来的一次写入。

`workload_test.go` 对三种工作负载分别验证预览前后版本、提交后读回、删除与再次列举。模拟服务端记录写请求数量，检查两个预览竞争、预览重复使用及写请求失败。另行在 Lab Alpha 对四种写操作分别模拟提交后丢失响应，每次仅有一次正式写请求，随后调用 `checkMutation` 只读核对结果。

`yaml_edit_test.go` 通过直连和 SSH 两条链路验证八类资源的 YAML 预览、提交、重新读取与只读核对。测试会检查 Pod 双容器、隐藏的环境变量，以及 ConfigMap 的普通文本改动和受保护的文本、二进制和注解，并验证 Watch 收到镜像变化及恢复。Lab Alpha 还覆盖无权限、服务端拒绝、版本冲突、旧身份、预览竞争以及提交后的响应丢失。设置 `KH_LONG=1` 时，先打开 Pod 编辑内容并等到三次周期性 Watch 更新，再以原版本预览并提交。

`platform_test.go` 验证 ConfigMap 清单、存储、RBAC、CRD 定义和多容器指标，另有 403 及不可用分支。`stream_rpc_test.go` 在跨进程测试中同时打开两个终端及两条端口转发。Lab Alpha 不再应答 API 时，Lab Beta 的终端和 HTTP 请求仍能响应。确认 API 超时后，Lab Alpha 的终端报错，本地端口停止监听。

流式协议测试位于 `../engine/streams_test.go`，直接调用引擎的连接配置与 OpenSSH 隧道，分别检查 TLS、原始 HTTP Host 和 Bearer 认证。SPDY 使用显式升级传输，WebSocket 在回环转发时保留原始 Host 与服务器证书验证名。

**测试边界**　普通实验服务提供 SPDY 终端与转发，`streamtest` 构建标签额外启用 WebSocket 协议测试端点。`../engine/podstream_test.go` 使用进程内 gRPC 连接测试输入、调整尺寸、退出、端口冲突、主动取消和连接失效。上述协议测试未覆盖真实 kubelet、真实容器、硬件密钥、用户的 SSH Agent、企业跳板策略或 Swift 终端渲染。大列表耗时从发送订阅到 Go 测试端解码完成，不含 Swift 渲染。

## 可选的真实 Kubernetes 控制面测试

`real_controlplane_test.go` 在本机并行启动两套独立的 kube-apiserver 和 etcd。它们仅监听随机回环端口，各用独立的临时目录、证书和测试凭据。测试程序只操作自己启动的 API，普通测试和应用都不会触发这个流程。运行时无需个人 kubeconfig、个人 SSH 密钥或系统 sshd。

控制面测试可分别使用 kube-apiserver v1.23.5 与 etcd v3.5.5，或 kube-apiserver v1.36.2 与 etcd v3.6.8。两套独立引擎分别经直连和 OpenSSH 隧道同步 Pod，测试程序通过 gRPC 与 Unix Socket 读取引擎事件。两边均收到空的初始列表以及创建、修改镜像、删除 Pod 的变更。测试还向临时 API 注册一个模拟工作节点并写入就绪状态，创建一个空命名空间。即使将 Pod 订阅限制在 `default`，仍然能在相同会话上查询完整的节点和命名空间列表。SSH 测试中，程序还在切断隧道之后向临时 API 创建 Pod，确认自动重连后重新列举能看到新对象，并能继续接收删除事件、查询节点和命名空间。

测试程序还向两个临时 API 分别提交上述十八类对象，验证列表、单个对象的 YAML 预览、UID 不匹配及 Pod 详情读取。独立 API 没有部署 metrics-server，验证指标服务不可用的提示。未调度的 Pod 没有关联的 kubelet，因此真实控制面在此处只验证读取日志的失败处理。

控制面测试也会写入三个合成 Secret，验证元数据协商、Helm 版本顺序和确认后读取一个普通对象。读写测试只使用已启动的两套临时 API 中由测试代码创建的对象，未连接任何外部集群。

在每套 API 上，先以 `macubernetes` 字段管理器通过 Server-Side Apply 创建测试工作负载，随后从引擎修改镜像、调整副本数（DaemonSet 除外）、触发滚动重启并删除。每条链路各有 11 次预览和 11 次提交，检查预览不改变版本，确认后重新读取。Kubernetes 1.23.5 会在 DaemonSet 模板改变时自动递增 `deprecated.daemonset.template.generation` 计数。另行模拟最后一次读取后工作负载刚被删除或已同名重建，两次持旧 UID 和 resourceVersion 的 Apply 均返回 409，再次 GET 可确认对象未被意外重建或覆盖。这些结果仅适用于此测试版本。其他控制器管理的字段可能产生所有权冲突。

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

## 使用明确指定的真实连接做只读回归

内置 `--self-check` 只使用合成数据。真实集群验证在独立进程中显式运行。选择有权读取的已存连接，命令通过应用的 Go 引擎建立连接，使用配置中的直连或 SSH 隧道。不会自动信任外部认证程序。

```sh
"$APP/Contents/MacOS/Macubernetes" --check-connection "$PROFILE_NAME" --sample
```

不带 `--sample` 时检查 Pod 列表和连接状态。带上该参数会选取一个运行中的非系统命名空间 Pod，读取 YAML、最近 10 行日志和跟随流、编辑器的完整 YAML、该命名空间的 Deployment 列表，并在绑定该实例的临时终端中运行本机 kubectl 读取版本。要求已安装 kubectl。只输出阶段和数量。没有适用样本、权限不足或超时会失败。不会在真实集群上触发 dry-run、提交、容器 exec、删除或故障注入。

如需先测试一个自包含的配置文件，使用以下命令。最后两个 SSH 参数可以一起省略，省略时直连。`--check-kubeconfig` 使用临时加密副本。将它改为 `--import-kubeconfig` 会在预检通过后保存独立配置，同名时拒绝覆盖。两者均要求调用方提供可信的文件和 SSH 配置。导入前请退出正在编辑连接的 Macubernetes 窗口。

```sh
"$APP/Contents/MacOS/Macubernetes" --check-kubeconfig "$ABS_CONFIG_PATH" "$PROFILE_NAME" "$CONTEXT" "$SSH_HOST" "$API_TARGET"
```
