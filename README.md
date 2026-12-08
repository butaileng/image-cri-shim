# image-cri-shim 离线一键安装包（集群版）

不依赖 sealos、不联网，一条命令给**整个 Kubernetes 集群的所有节点**补上 `image-cri-shim` 服务。

> 背景：sealos 装集群时会自带 `image-cri-shim`；换成 kubeadm / kubeasz / kubespray / 二进制 等方式装 k8s 之后就没有了，于是 yaml 里的**短镜像名**（`nginx:1.24.0`、`myapp:v1`）不会自动补成私有仓库地址，拉取直接 404。

| 分支 | 架构 | 适用 |
|---|---|---|
| [`x86`](https://github.com/butaileng/image-cri-shim/tree/x86) | linux/amd64 | x86_64 节点（`uname -m` = `x86_64`） |
| [`arm`](https://github.com/butaileng/image-cri-shim/tree/arm) | linux/arm64 | ARM64 节点（`uname -m` = `aarch64`） |

包内带 `ARCH` 标记，装错架构会直接报错并提示换分支。

---

## 它解决什么问题

私有仓库 `sealos.hub:5000` 里只有 `sealos.hub:5000/nginx:1.24.0`：

| 没有 shim | 有 shim |
|---|---|
| yaml 必须写全 `sealos.hub:5000/nginx:1.24.0` | yaml 写 `nginx:1.24.0` 就行，shim 自动补全并注入仓库凭据 |
| 换仓库要改一堆 yaml | 只改 shim 的 `address` |

原理：shim 在 kubelet 与 containerd 之间插一层，只代理 CRI 的 **ImageService**（`ImageStatus`/`PullImage`/`RemoveImage`），把镜像名重写成“私有仓库里存在的那个名字”再交给 containerd。`RuntimeService`（建容器、日志、exec）**不代理**，仍直连 containerd。

⚠️ 边界：shim 只做“**前缀补全 + 仓库里 manifest 存在性校验**”，不做层/digest 匹配。仓库里不存在的名字照样拉不到。

---

## 快速开始（集群一键）

在**任意一台能执行 `kubectl` 的节点**上：

```bash
tar -xzf image-cri-shim-offline-1.1.0-amd64.tar.gz
cd image-cri-shim-offline-1.1.0-amd64

./install.sh
```

执行过程：

1. 自动 `kubectl get nodes` 列出**所有节点 IP**
2. **交互提示输入一次机器密码**（所有节点相同）
3. 自动打包 → scp 分发 → 逐台安装（含本机）
4. 打印汇总表

仓库地址和凭据**已内置**：`http://sealos.hub:5000` / `admin:passw0rd`，无需输入，也**没有二次确认**。

先演练一遍（只打印，不改系统）：

```bash
./install.sh --dry-run
```

不想用 kubectl，或只想装部分节点：

```bash
./install.sh --nodes 10.0.0.11,10.0.0.12
./install.sh --only 10.0.0.12              # 全量发现、只装这一台
./install.sh --ssh-key /root/.ssh/id_rsa    # 免密，不问密码
```

---

## 参数

### 集群入口 `install.sh`

| 参数 | 说明 | 默认 |
|---|---|---|
| （无） | 从 `kubectl get nodes` 取全部节点，交互问密码 | — |
| `--nodes IP1,IP2` | 手工指定节点 | 从 kubectl 取 |
| `--only IP1,IP2` | 只处理其中几台 | 全部 |
| `--ssh-user` / `--ssh-port` | SSH 用户/端口 | `root` / `22` |
| `--ssh-pass PASS` | 直接给密码（不给则交互输入） | 交互 |
| `--ssh-key PATH` | 用密钥免密 | 无 |
| `--dry-run` | 全程演练，节点上不落盘 | 关 |
| `-a` / `-u` | 覆盖仓库地址 / 凭据 | 已内置 |

### 单节点 `install-node.sh`（被自动调用）

| 参数 | 说明 |
|---|---|
| `-y` | 全默认、不交互 |
| `--method flag\|config\|both` | kubelet 挂载方式，默认 `flag` |
| `--cri PATH` | 指定运行时 socket（默认自动探测） |
| `--no-restart-kubelet` | 改完不重启 kubelet |

---

## 安装器改了什么

| 路径 | 动作 |
|---|---|
| `/usr/bin/image-cri-shim` | 安装二进制（0755，SELinux 环境自动 `restorecon`） |
| `/etc/image-cri-shim.yaml` | 生成配置（**0600**，含仓库凭据） |
| `/etc/systemd/system/image-cri-shim.service` | 生成 unit 并 `enable --now` |
| `/etc/systemd/system/kubelet.service.d/99-image-cri-shim.conf` | 新增（`flag`/`both` 方式） |
| `/var/lib/kubelet/config.yaml` | 追加/替换 `imageServiceEndpoint`（`config`/`both`） |
| `/var/lib/image-cri-shim/backup/<时间戳>/` | **改动前自动备份** |
| `/var/lib/image-cri-shim/install.state` | 记录备份路径与方式，供卸载还原 |

幂等：重复执行只补缺失项；`kubeadm upgrade` 后重跑一次即可。

---

## 验证

```bash
./check.sh                 # 当前机器体检（服务/socket/接线/功能/日志）
systemctl status image-cri-shim
journalctl -u image-cri-shim -f
# 期望： image: nginx:1.24.0, newImage: sealos.hub:5000/nginx:1.24.0, action: ImageStatus
```

```bash
S=unix:///var/run/image-cri-shim.sock
crictl -r $S -i $S images | head
crictl -r $S -i $S inspecti nginx:1.24.0
```

---

## 卸载 / 回滚

```bash
./uninstall.sh            # 同样按 kubectl 节点范围逐台回滚
./uninstall.sh --purge    # 连备份目录一起删
```

回滚内容：停服删单元/二进制/配置 → 删除 `99-image-cri-shim.conf` → 还原 `config.yaml` → 重启 kubelet。

---

## 常见问题

**1. 提示 `缺少 sshpass`**
集群分发需要 sshpass：`yum install -y sshpass`（离线包可放本地源）或改用 `--ssh-key` 免密。

**2. 节点密码不一样怎么办？**
分批装：`./install.sh --only 10.0.0.11 --ssh-pass A`，再来一次换 IP 和密码。

**3. 装完 Pod 还是 ErrImagePull？**
先看 `journalctl -u image-cri-shim` 有没有 `newImage:` 记录：没有 → kubelet 没重启或接线没生效；有但仍失败 → 仓库里确实没有该 manifest。

**4. 执行 `kubeadm upgrade` 后失效？**
`99-*.conf` 不会被冲掉，但建议重跑 `./install.sh`（幂等，几秒完成）。

**5. shim 挂了会怎样？**
本节点镜像操作全失败。unit 是 `Restart=always`，且 `force: true` 让它不等 containerd 就绪先启动。建议监控 `systemctl is-active image-cri-shim`。

**6. k3s / rke2？**
它们没有独立 `kubelet.service`，脚本会直接报错退出。请把参数加进它们自己的配置：`kubelet-arg: ["image-service-endpoint=unix:///var/run/image-cri-shim.sock"]`。

**7. arm 分支的二进制哪来的？**
与 x86 同一份 sealos v5.0.1 源码（`cmd/image-cri-shim` + `staging/.../image-cri-shim`），`CGO_ENABLED=0 GOOS=linux GOARCH=arm64` 交叉编译，静态链接、无动态依赖。x86 分支用的是 sealos 官方构建的同版本二进制。

---

## 兼容性

- OS：任何 systemd 的 Linux（UnionTech OS Server 20 / Anolis 8 / CentOS 系已验证）
- Kubernetes：kubelet ≥ 1.20（`config` 方式要求 ≥ 1.24）
- 运行时：containerd（默认）/ CRI-O
- 架构：linux/amd64、linux/arm64（分分支）
- 全程离线

---

## 许可与来源

- 二进制来自 [labring/image-cri-shim](https://github.com/labring/image-cri-shim)（sealos 5.0.1，版本号 `5.0.1-2b74a1281`），**Apache-2.0**。
- 安装/卸载/体检脚本为原创，同样 Apache-2.0。
- 与上游无隶属关系，仅为离线部署封装。
