# Docker Images Pusher

使用Github Action将国外的Docker镜像转存到阿里云私有仓库，供国内服务器使用，免费易用<br>
- 支持DockerHub, gcr.io, k8s.io, ghcr.io等任意仓库<br>
- 支持最大40GB的大型镜像<br>
- 使用阿里云的官方线路，速度快<br>

视频教程：https://www.bilibili.com/video/BV1Zn4y19743/

作者：**[技术爬爬虾](https://github.com/tech-shrimp/me)**<br>
B站，抖音，Youtube全网同名，转载请注明作者<br>

## 使用方式


### 配置阿里云
登录阿里云容器镜像服务<br>
https://cr.console.aliyun.com/<br>
启用个人实例，创建一个命名空间（**ALIYUN_NAME_SPACE**）
![](/doc/命名空间.png)

访问凭证–>获取环境变量<br>
用户名（**ALIYUN_REGISTRY_USER**)<br>
密码（**ALIYUN_REGISTRY_PASSWORD**)<br>
仓库地址（**ALIYUN_REGISTRY**）<br>

![](/doc/用户名密码.png)


### Fork本项目
Fork本项目<br>
#### 启动Action
进入您自己的项目，点击Action，启用Github Action功能<br>
#### 配置环境变量
进入Settings->Secret and variables->Actions->New Repository secret
![](doc/配置环境变量.png)
将上一步的**四个值**<br>
ALIYUN_NAME_SPACE,ALIYUN_REGISTRY_USER，ALIYUN_REGISTRY_PASSWORD，ALIYUN_REGISTRY<br>
配置成环境变量

### 添加镜像
打开images.txt文件，添加你想要的镜像 
可以加tag，也可以不用(默认latest)<br>
可添加 --platform=xxxxx 的参数指定镜像架构<br>
可使用 k8s.gcr.io/kube-state-metrics/kube-state-metrics 格式指定私库<br>
可使用 #开头作为注释<br>
![](doc/images.png)
文件提交后，自动进入Github Action构建

### 使用镜像
回到阿里云，镜像仓库，点击任意镜像，可查看镜像状态。(可以改成公开，拉取镜像免登录)
![](doc/开始使用.png)

在国内服务器pull镜像, 例如：<br>
```
docker pull registry.cn-hangzhou.aliyuncs.com/shrimp-images/alpine
```
registry.cn-hangzhou.aliyuncs.com 即 ALIYUN_REGISTRY(阿里云仓库地址)<br>
shrimp-images 即 ALIYUN_NAME_SPACE(阿里云命名空间)<br>
alpine 即 阿里云中显示的镜像名<br>

### 多架构
需要在images.txt中用 --platform=xxxxx手动指定镜像架构
指定后的架构会以前缀的形式放在镜像名字前面
![](doc/多架构.png)

需要 arm64 等其它架构时，在 images.txt 中单独写一行，例如：
```
--platform=linux/arm64 xiaoyaliu/alist
```
--platform 写在镜像名前面或后面都可以，仓库名会自动加上 `linux_arm64_` 前缀。
转存出来的镜像是该架构的独立镜像，服务器按自己的架构拉取对应那个。

如果希望**保留源镜像的全部架构**（一个镜像同时支持 amd64、arm64 等），
把工作流里的 `SYNC_MODE` 改成 `multi`：
```
SYNC_MODE: "multi"
```
此时用 skopeo 在源仓库与目标仓库之间直传，镜像不落盘到 runner，速度快、不占磁盘。

### 镜像重名
程序自动判断是否存在名称相同, 但是属于不同命名空间的情况。
如果存在，会把命名空间作为前缀加在镜像名称前。
例如:
```
xhofe/alist
xiaoyaliu/alist
```
![](doc/镜像重名.png)

### 定时执行
修改/.github/workflows/docker.yaml文件
添加 schedule即可定时执行(此处cron使用UTC时区)
![](doc/定时执行.png)

## 转存脚本

真正的转存逻辑在 [scripts/sync-images.sh](scripts/sync-images.sh)，可以脱离 GitHub Action 单独使用：

```bash
# 依赖 ALIYUN_REGISTRY / ALIYUN_NAME_SPACE / ALIYUN_REGISTRY_USER / ALIYUN_REGISTRY_PASSWORD 环境变量
bash scripts/sync-images.sh images.txt

# 只看要做什么，不实际执行
bash scripts/sync-images.sh images.txt --dry-run

# 只转存名字里含 mysql 的镜像
bash scripts/sync-images.sh images.txt --only mysql
```

常用参数：

| 参数 | 说明 | 默认值 |
| --- | --- | --- |
| `--mode` | `single` 单架构（当前 runner 架构）<br>`multi` 保留全部架构<br>`auto` 先多架构，失败回退单架构 | `single`（可用环境变量 `SYNC_MODE` 覆盖）|
| `--only` | 只处理镜像名包含该关键字的条目 | 无 |
| `--retries` | 单个操作失败时的重试次数 | 2 |
| `--timeout` | 单个镜像的处理超时（秒） | 1800 |
| `--remove-signatures` | 多架构直传时去掉 attestation 子清单（ACR 不兼容时使用） | 关闭 |
| `--transfer` | 单架构模式的传输方式：`docker`（pull+push）<br>`skopeo`（直传指定架构，不落盘、流量减半，失败自动回退 docker） | `docker` |
| `--format` | skopeo 路径的产物格式：`oci` 保持源格式<br>`v2s2` 转成 Docker schema2（兼容性最好，digest 会变） | `oci` |
| `--dry-run` | 只打印将要执行的动作 | 关闭 |
| `--registry` / `--namespace` / `--user` / `--password` | 目标仓库信息 | 取同名环境变量 |

退出码：`0` 全部成功，`1` 有镜像转存失败，`2` 参数或环境配置错误。

脚本的行为约定：
- 清单里每行一个镜像，支持空行、`#` 注释、`@sha256:` 摘要引用、带端口的仓库地址；
- 单个镜像失败不会影响其它镜像，全部处理完后统一输出结果表格（也写入 Action 的运行摘要）；
- 密码通过标准输入传给 `docker login --password-stdin`，不会出现在命令行和日志里；
- Docker 29 起默认使用 containerd 镜像存储，本地只有当前架构的镜像内容，
  直接推送多架构镜像清单会因为其它架构内容缺失而全部显示 `Unavailable` 并失败，
  所以脚本推送时始终带上 `--platform` 指定平台。

## 常见问题

**推送时每一层都显示 `Unavailable`？**
`Unavailable` 只说明"推送时某个清单在本地或远端找不到"，根因有两类：

- **本地缺内容**：Docker 29 起默认使用 containerd 镜像存储，本地只有当前架构的镜像内容，
  推送多架构索引会因为其它架构的子清单不在本地而失败。本项目默认以单架构方式推送（带 `--platform`），
  不会出现这个问题；
- **目标仓库侧问题**：目标仓库未创建（阿里云未开启"自动创建仓库"）、命名空间或仓库地址不匹配、
  账号没有 push 权限。这与单/多架构无关，**切架构不会自动好**。

脚本为此做了两件事：推送前先探测目标仓库状态（不存在 / 无权限会提前告警），
失败时在日志里打印一份 ACR 排查清单；启动时还会检查仓库地址是否可达。

**控制台里镜像大小显示为 `-`、镜像ID 为空？**
Docker Hub 已经把官方镜像迁移到 **OCI 媒体类型**（`application/vnd.oci.image.manifest.v1+json`），
而阿里云 ACR 个人版的镜像统计只认 **Docker schema2**，遇到 OCI 清单就统计不出来，
控制台会一直显示为空——**镜像本身是完整的，可以正常 pull**。

本项目默认用 `SYNC_TRANSFER=skopeo` + `SYNC_FORMAT=v2s2` 转存：把 OCI 产物转成 Docker schema2
再推给 ACR，控制台的大小与镜像ID 即可正常显示。
（层的字节内容不变，config 与层的 digest 也不变，所以 ACR 里已有的 blob 会直接复用，推送很快。）

转存后脚本会读回目标清单做自检，日志里会明确写出来：
```
目标清单自检：registry.cn-.../redis:8.10 mediaType=application/vnd.docker.distribution.manifest.v2+json 条目数=8
  -> Docker schema2 清单，ACR 控制台可正常显示大小与镜像ID
```
如果看到的是 OCI 媒体类型，就说明这次推的是 OCI 产物，控制台显示为空属预期。

**怎么确认多架构链路在 ACR 上可用？**
拿一个镜像先单独试，脚本外的等价命令如下（不落本地，保留 index 与 attestation）：

```bash
skopeo copy --all \
  docker://registry-1.docker.io/library/alpine:3.20 \
  docker://registry.cn-hangzhou.aliyuncs.com/<你的命名空间>/alpine:3.20 \
  --dest-username "$ALIYUN_REGISTRY_USER" \
  --dest-password "$ALIYUN_REGISTRY_PASSWORD"

# 推送完检查：能列出 amd64 + arm64 且没有 attestation 相关报错，说明 ACR 接受 OCI index
docker buildx imagetools inspect registry.cn-hangzhou.aliyuncs.com/<你的命名空间>/alpine:3.20
```

若报 `unknown manifest class` 之类的错误，说明 ACR 不接受 attestation 子清单，
此时在脚本上加 `--remove-signatures` 去掉 attestation 再试；
或改用 `--transfer skopeo --format v2s2` 走单架构 v2s2 产物（最兼容，代价是 digest 会变）。
多架构直传共支持三种方式，脚本会按顺序自动降级：`skopeo` → `crane` → `buildx imagetools`。

**官方镜像的 attestation 会不会导致推送失败？**
实测 `mysql:8.4`、`mysql:8.4.10`、`mysql:8.4.13`、`mysql:8` 在 Docker Hub 上的对象形态**完全同构**：
都是 OCI index，含 amd64 + arm64/v8 两个真实架构，以及 2 个 `unknown/unknown` 的
attestation 子清单（config 媒体类型 `application/vnd.oci.image.config.v1+json`，层是
`application/vnd.in-toto+json`）。也就是说 attestation 的有无不是这些 tag 之间的差异来源。

单架构转存推的是**纯 manifest**（不含 index、不含 attestation），不触发这个问题；
多架构直传（`--mode multi`）才会把 attestation 一起推给 ACR，这时才可能遇到兼容问题。

**某个镜像转存失败了，其它镜像会受影响吗？**
不会。脚本会继续处理后面的镜像，最后在运行摘要里列出每个镜像的结果，
只要有失败，任务最终会以非 0 退出码结束，方便在 Action 页面发现问题。

**切换单/多架构会让 digest 变化吗？**
会。同一个 tag 从 index 变成单 manifest（或反过来）时 digest 会变，
`image@sha256:...` 这种固定摘要的部署引用会被打破，`image:tag` 不受影响。


