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

## 仓库是 HTTPS / Pod 拉不动镜像怎么办

**关键事实**：`nerdctl pull --insecure-registry` 只是 nerdctl 自己的命令行开关。
kubelet 拉镜像是走 CRI 调 containerd，**没有这个参数可用**，它只认 containerd 的配置。
所以“手动 pull 能成功、Pod 一直 ImagePullBackOff”是必然的——必须把“走 HTTP / 跳过校验 / 信任 CA”
写进 containerd 配置，并且**每台 node 都要写**。

三种情况对应三种写法（都在 `/etc/containerd/certs.d/<host:port>/hosts.toml`）：

```toml
# ① 仓库是明文 HTTP
server = "http://sealos.hub:5000"
[host."http://sealos.hub:5000"]
  capabilities = ["pull", "resolve", "push"]

# ② 仓库是自签名 HTTPS（推荐装 CA，而不是跳过校验）
server = "https://sealos.hub:5000"
[host."https://sealos.hub:5000"]
  capabilities = ["pull", "resolve", "push"]
  ca = "/etc/containerd/certs.d/sealos.hub:5000/ca.crt"

# ③ 仓库是 HTTPS 但拿不到 CA / 证书缺 IP SAN，只能跳过校验
server = "https://sealos.hub:5000"
[host."https://sealos.hub:5000"]
  capabilities = ["pull", "resolve", "push"]
  skip_verify = true
```

`certs.d` 是**拉取时动态读取**的，改完通常不用重启 containerd（脚本会实测，必要时才重启）。

⚠️ **前提**：containerd 必须开启 `config_path`，否则上面这些文件**根本不会被读取**——这是最常见的“写了没效果”：

```toml
# /etc/containerd/config.toml
[plugins."io.containerd.grpc.v1.cri".registry]
  config_path = "/etc/containerd/certs.d"     # ← 空字符串等于关闭
```

改这一行**必须重启 containerd**（脚本会自动检查、修改、重启）。

### 自动搞定：`fix-registry.sh`

包内自带，会自己判断该用上面哪一种：

```bash
./fix-registry.sh                       # 自动探测 + 写入 + 实测
./fix-registry.sh --dry-run             # 只看结论和将写入的内容
./fix-registry.sh --registry 10.0.0.1:5000
./fix-registry.sh --mode ca --ca /path/to/ca.crt   # 指定 CA
./fix-registry.sh --mode skip           # 强制跳过校验
./fix-registry.sh --mode off            # 什么都不做
./fix-registry.sh --host-ip 10.0.0.1    # 手动指定仓库 IP（不指定则自动从 /etc/hosts 推断）
./fix-registry.sh --auth admin:passw0rd # 顺带把仓库凭据写进 containerd
```

其中“仓库 IP”的推断规则：先看 `/etc/hosts` 里别名为 `registry` 的行，其次 `git`、`master*`、`nfs`
（这几行是平台部署模板写进去的，例如 `172.17.100.241 master01 git registry`），
`sealos.hub` 解析不到时自动补一行；也可以用 `--host-ip` 覆盖。

它会：先确认 `config_path`、主机名解析、仓库凭据 → 探测 http/https（可信/自签名/明文/不通）→ 写 `hosts.toml`（必要时自动从服务端抓取 CA）
→ 用“拉一个不存在的镜像”实测传输层（报 `not found` 就算通了）→ 装 CA 仍失败则自动回退 `skip_verify`。

**已经内置到安装流程**：`install.sh` / `install-node.sh` 默认会跑一遍（`--registry-tls auto`），
不想让它动 containerd 配置就加 `--no-registry-fix`。

### 更彻底的做法：把 CA 装进系统信任库

这样 nerdctl / crictl / docker / 其它工具全都信任，不依赖 certs.d：

```bash
# RHEL / CentOS / 麒麟 / UOS
cp ca.crt /etc/pki/ca-trust/source/anchors/sealos.hub.crt && update-ca-trust
# Debian / Ubuntu
cp ca.crt /usr/local/share/ca-certificates/sealos.hub.crt && update-ca-certificates
```

### 验证

```bash
# 报 not found / manifest unknown 就说明 TLS/HTTP 已通（只是镜像名不存在）
nerdctl -n k8s.io pull sealos.hub:5000/probe-nonexistent:v0
# 真机端到端
kubectl run t --image=sealos.hub:5000/<某个真实镜像>:<tag> --restart=Never
```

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
| `--ssh-pass PASS` | SSH 密码 | **`Edu@9527`**（内置默认，无需交互） |
| `--ssh-key PATH` | 用密钥免密 | 无 |
| `--registry-tls M` | 节点仓库连通修复：`auto`/`http`/`ca`/`skip`/`off` | `auto` |
| `--registry-ip IP` | 仓库 IP；节点上 `sealos.hub` 解析不到时自动写 `/etc/hosts` | 不写 |
| `--no-registry-fix` | 不碰 containerd 的仓库配置 | 关 |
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

**3.5 `certs.d/*/hosts.toml` 写了却没用？**
九成是 containerd 的 `config_path` 为空（等于没开 certs.d）。执行：

```bash
containerd config dump | grep -A2 'cri"\.registry'
#   config_path = ""            ← 有问题，应为 /etc/containerd/certs.d
```

修完要重启 containerd。`fix-registry.sh` 已经会自动检测并处理这一点。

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
