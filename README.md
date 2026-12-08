# image-cri-shim 离线一键安装包

把 [labring/image-cri-shim](https://github.com/labring/image-cri-shim) 做成**不依赖 sealos、不联网**的一键部署包，用于给**已经用其它工具（kubeadm / kubeasz / kubespray / 二进制 / k3s 等）装好的 Kubernetes 节点**补上 `image-cri-shim` 服务。

> 背景：sealos 安装集群时会自动带上 `image-cri-shim`（`sealos run kubernetes:...` 的 `init-shim.sh`）。换成别的工具装 k8s 之后，`kubelet --image-service-endpoint` 直接指向 containerd，于是 yaml 里的**短镜像名**（`nginx:1.24.0`、`myapp:v1`）不会自动补成私有仓库地址，拉取就会 404。这个包就是干这件事的。

---

## 它解决什么问题

假设私有仓库是 `sealos.hub:5000`，里面只有 `sealos.hub:5000/nginx:1.24.0`。

| 没有 shim | 有 shim |
|---|---|
| yaml 必须写全 `sealos.hub:5000/nginx:1.24.0`，写 `nginx:1.24.0` 会 `ErrImagePull` | yaml 写 `nginx:1.24.0` 也行，shim 自动补成 `sealos.hub:5000/nginx:1.24.0` 并注入仓库凭据 |
| 换仓库要改一堆 yaml | 只改 shim 的 `address` |

原理：shim 在 kubelet 与 containerd 之间插一层，只代理 CRI 的 **ImageService**（`ImageStatus` / `PullImage` / `RemoveImage`），把镜像名重写成“私有仓库里存在的那个名字”再交给 containerd；`RuntimeService`（创建/启动容器、日志、exec）**不代理**，仍然直连 containerd。

⚠️ 重要边界：shim 只做“**前缀补全 + 仓库里 manifest 存在性校验**”，**不做层/digest 匹配**。仓库里不存在的名字，照样拉不到。想让新名字复用已有层，正确做法是在仓库里给同一 manifest 加个 tag（`crane copy` / `nerdctl tag && nerdctl push`，层不会重传）。

---

## 包内容

```
image-cri-shim-offline/
├── install.sh                        # 一键安装（交互 / -y 无人值守 / --dry-run）
├── uninstall.sh                      # 卸载 + 还原 kubelet
├── check.sh                          # 体检（只读）
├── make-package.sh                   # 重新打 tar.gz
├── VERSION
├── bin/image-cri-shim                # 静态二进制，linux/amd64，5.0.1-2b74a1281
└── conf/image-cri-shim.yaml.example  # 配置参考（install.sh 会自动生成正式配置）
```

`bin/image-cri-shim` 是 Go 静态编译的单文件（17 MB，无动态依赖），支持 CRI API v1 与 v1alpha2。

---

## 快速开始

```bash
tar -xzf image-cri-shim-offline-1.0.0-amd64.tar.gz
cd image-cri-shim-offline-1.0.0-amd64
chmod +x install.sh uninstall.sh check.sh

# 1) 先看一眼要做什么（不落盘）
./install.sh --dry-run

# 2) 交互安装
./install.sh
#   私有仓库地址 [http://sealos.hub:5000]: http://sealos.hub:5000
#   仓库账号密码 user:pass（留空不注入）: admin:passw0rd
#   容器运行时 socket（留空自动探测）:
#   挂载方式 flag|config|both|auto: auto
#   确认开始安装? [y/N]: y

# 3) 体检
./check.sh
```

无人值守（Ansible / 批量脚本）：

```bash
./install.sh -a http://sealos.hub:5000 -u admin:passw0rd -y
```

---

## 参数

| 参数 | 说明 | 默认 |
|---|---|---|
| `-a, --address URL` | 私有镜像仓库地址 | `http://sealos.hub:5000` |
| `-u, --auth USER:PASS` | 仓库凭据，留空则不注入 | 空 |
| `--cri PATH` | 容器运行时 socket | 自动探测 containerd / k3s / rke2 / crio |
| `--shim-sock PATH` | shim 监听 socket | `/var/run/image-cri-shim.sock` |
| `--timeout DUR` | 镜像操作超时 | `15m` |
| `--debug BOOL` | shim 调试日志 | `false` |
| `--method M` | 怎么挂到 kubelet：`flag` / `config` / `both` / `auto` | `auto`（= `flag`） |
| `--no-restart-kubelet` | 改完不重启 kubelet（维护窗口用） | 关 |
| `-y, --yes` | 全部默认值，不交互 | 关 |
| `--dry-run` | 只打印动作，不改系统 | 关 |
| `--rollback` | 回滚（等价 `uninstall.sh`） | 关 |

也支持环境变量：`ADDRESS` `AUTH` `CRI_SOCK` `SHIM_SOCK` `METHOD` `TIMEOUT` `DEBUG` `FORCE`。

### 两种挂载方式怎么选

- `flag`（默认）：新增 `/etc/systemd/system/kubelet.service.d/99-image-cri-shim.conf`，**覆盖 ExecStart 并追加** `--image-service-endpoint`。不动任何已有 dropin，`kubeadm upgrade` 重写 `10-kubeadm.conf` 也不会把它冲掉。
- `config`：改 `/var/lib/kubelet/config.yaml` 的 `imageServiceEndpoint`（kubelet ≥ 1.24 支持）。
- `both`：两处都写，双保险（sealos 装出来的机器就是这种状态）。

---

## 安装器到底改了什么

| 路径 | 动作 |
|---|---|
| `/usr/bin/image-cri-shim` | 安装二进制（0755，SELinux 环境自动 `restorecon`） |
| `/etc/image-cri-shim.yaml` | 生成配置（**0600**，含仓库凭据） |
| `/etc/systemd/system/image-cri-shim.service` | 生成 unit 并 `enable --now` |
| `/etc/systemd/system/kubelet.service.d/99-image-cri-shim.conf` | 新增（`flag`/`both` 方式） |
| `/var/lib/kubelet/config.yaml` | 追加/替换 `imageServiceEndpoint`（`config`/`both` 方式） |
| `/var/lib/image-cri-shim/backup/<时间戳>/` | **改动前自动备份**（原配置、原 unit、kubelet dropin 目录、config.yaml、旧二进制） |
| `/var/lib/image-cri-shim/install.state` | 记录备份路径与安装方式，供卸载还原 |

幂等：重复执行只会补齐缺失项，不会重复追加。

---

## 验证

```bash
./check.sh                 # 一次性体检
systemctl status image-cri-shim
journalctl -u image-cri-shim -f
# 期望看到： image: nginx:1.24.0, newImage: sealos.hub:5000/nginx:1.24.0, action: ImageStatus
```

手工验证：

```bash
S=unix:///var/run/image-cri-shim.sock
crictl -r $S -i $S images | head            # 能列出来说明代理通了
crictl -r $S -i $S inspecti nginx:1.24.0    # 短名能被解析
kubectl run t --image=nginx:1.24.0 --restart=Never
```

---

## 卸载 / 回滚

```bash
./uninstall.sh          # 停止并删除 shim，删除 99-*.conf，还原 config.yaml，重启 kubelet
./uninstall.sh --purge  # 连 /var/lib/image-cri-shim 备份一起删
```

卸载后 kubelet 恢复成“镜像服务直连 containerd”，行为与安装前一致。

---

## 多节点批量

**每个 node 都要装**（master 如果也跑 Pod 也要装）：

```bash
for h in 172.16.100.14 172.16.100.15 172.16.100.17; do
  scp -r image-cri-shim-offline-1.0.0-amd64 root@$h:/root/
  ssh root@$h 'cd /root/image-cri-shim-offline-1.0.0-amd64 && ./install.sh -a http://sealos.hub:5000 -u admin:passw0rd -y'
done
```

建议逐台滚动执行（会重启 kubelet，约 10~30 秒）。

---

## 常见问题

**1. 装完 Pod 还是 ErrImagePull？**
先看 `journalctl -u image-cri-shim` 有没有 `newImage:` 记录：
- 没有 → 说明请求没经过 shim，检查 `--image-service-endpoint` 是否生效（`systemctl cat kubelet | grep image-service`），以及 kubelet 是否重启过。
- 有 `newImage` 但仍失败 → 仓库里确实没有这个 manifest（shim 只能重写，不能造镜像）。用 `curl -u admin:passw0rd https://sealos.hub:5000/v2/<repo>/manifests/<tag>` 验证。

**2. 执行 `kubeadm upgrade` 后失效？**
`99-*.conf` 不会被冲掉，但 `kubeadm` 可能重写 `10-kubeadm.conf`。重新跑一次 `./install.sh -y` 即可（幂等）。

**3. shim 挂了会怎样？**
本节点所有镜像操作（拉取/查询）都会失败，Pod 起不来。所以 unit 里是 `Restart=always`，且 `force: true` 让它在 containerd 没起来时也能先启动。建议把 `systemctl is-active image-cri-shim` 纳入监控。

**4. `crictl` 直连 containerd 查不到短名？**
正常。`crictl` 默认直连 containerd，不走 shim。要测 shim 就显式指定 `-r/-i unix:///var/run/image-cri-shim.sock`。

**5. 支持 CRI-O / 其它运行时吗？**
支持（shim 是 CRI 协议层代理），用 `--cri /var/run/crio/crio.sock` 指定即可。但 `containerRuntimeEndpoint` 仍指向运行时本身。

**6. 非 amd64？**
包里只有 linux/amd64 二进制。arm64 请自行替换 `bin/image-cri-shim`（从 sealos 集群镜像 `rootfs/cri/image-cri-shim` 或对应 release 取），脚本会校验架构并提示。

**7. k3s / rke2 能用吗？**
它们的 kubelet 内嵌在 `k3s`/`rke2-server` 进程里，**没有独立的 `kubelet.service`**，本脚本会直接报错退出。这类发行版请手动把参数加进它们自己的配置：

```yaml
# /etc/rancher/k3s/config.yaml
kubelet-arg:
  - "image-service-endpoint=unix:///var/run/image-cri-shim.sock"
```
然后用 `--cri /run/k3s/containerd/containerd.sock` 只装 shim 本体（或手动按 README 的文件清单部署）。

---

## 兼容性

- OS：任何 systemd 的 Linux 发行版（已在 UnionTech OS Server 20 / Anolis 8 / CentOS 系验证形态）
- Kubernetes：kubelet ≥ 1.20（`config` 方式要求 ≥ 1.24）
- 运行时：containerd（默认）/ CRI-O
- 架构：linux/amd64
- 全程离线：不下载任何东西

---

## 许可与来源

- `bin/image-cri-shim` 来自 [labring/image-cri-shim](https://github.com/labring/image-cri-shim)（sealos 5.0.1 内置版本 `5.0.1-2b74a1281`），遵循 **Apache-2.0**。
- 本仓库的安装/卸载/体检脚本为原创，同样以 Apache-2.0 发布。
- 与上游无隶属关系，仅为离线部署封装。
