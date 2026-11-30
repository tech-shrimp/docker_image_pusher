#!/usr/bin/env bash
#
# 镜像转存脚本：把海外镜像仓库（Docker Hub、ghcr.io、k8s.gcr.io 等）的镜像
# 转存到目标仓库（默认阿里云 ACR），供国内服务器直接拉取。
#
# 用法：
#   scripts/sync-images.sh [镜像清单文件] [选项]
#
# 镜像清单每行一个镜像，支持空行与 # 注释：
#   nginx:1.25                       # 默认方式转存（单架构 linux/amd64）
#   --platform=linux/arm64 x/alist   # 只转存 arm64 架构，仓库名自动加 linux_arm64_ 前缀
#   x/alist --platform linux/arm64   # --platform 写在镜像前后都支持
#
# 选项：
#   --registry <地址>            目标仓库地址        默认取环境变量 ALIYUN_REGISTRY
#   --namespace <命名空间>        目标命名空间        默认取环境变量 ALIYUN_NAME_SPACE
#   --user <用户名>              目标仓库用户名      默认取环境变量 ALIYUN_REGISTRY_USER
#   --password <密码>            目标仓库密码        默认取环境变量 ALIYUN_REGISTRY_PASSWORD
#   --mode <auto|multi|single>   转存方式            默认取环境变量 SYNC_MODE，未设置时为 single
#                                    single  只转存当前 runner 架构（GitHub runner 为 linux/amd64）
#                                    multi   用 skopeo / crane / buildx 直传，保留源镜像的全部架构
#                                    auto    先尝试多架构直传，失败自动回退为单架构
#   --only <关键字>              只处理镜像名包含关键字的条目
#   --retries <次数>             单个操作的重试次数  默认 2
#   --timeout <秒>               单个镜像的处理超时  默认 1800
#   --remove-signatures          多架构直传时去掉 attestation 子清单（ACR 不兼容时使用）
#   --transfer <docker|skopeo>   单架构模式的传输方式  默认 docker
#                                    docker  docker pull --platform + docker push --platform
#                                    skopeo  skopeo 直传指定架构（镜像不落盘，流量减半）
#   --format <oci|v2s2>          skopeo 路径的产物格式  默认 oci（保持源格式）
#                                    v2s2    转成 Docker schema2，兼容性最好但 digest 会变
#   --dry-run                    只打印将要执行的动作，不实际执行
#   -h, --help                   显示本帮助
#
# 退出码：0 = 全部成功；1 = 有条目处理失败；2 = 参数或环境错误
#
# 说明：
#   * 默认只转存当前 runner 架构（GitHub 的 ubuntu runner 为 linux/amd64）：
#     docker pull --platform + docker push --platform。Docker 29 起默认使用 containerd 镜像存储，
#     本地只有当前架构的镜像内容，推送多架构索引会因其它架构内容缺失而报 Unavailable，
#     因此推送时必须指定平台；
#   * 需要保留源镜像全部架构时，用 --mode multi（或环境变量 SYNC_MODE=multi），
#     走 skopeo / crane / buildx imagetools 的仓库到仓库直传，镜像不落盘到 runner；
#   * Unavailable 只说明"推送时某个清单在本地或远端找不到"，根因有两类：
#       a) 本地缺其它架构的子清单（containerd 存储的必然结果，靠 --platform 规避）；
#       b) 目标仓库/命名空间/权限问题（如 ACR 未开自动创建仓库、域名或账号不对）。
#     脚本会在推送前探测目标仓库状态，失败时给出针对性排查清单；
#   * 任何模式下单个镜像失败都不会影响其它镜像，最后统一汇总并以非 0 退出码结束。
#
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# ---------------------------------------------------------------------------
# 默认配置
# ---------------------------------------------------------------------------
IMAGES_FILE="${REPO_ROOT}/images.txt"
TARGET_REGISTRY="${ALIYUN_REGISTRY:-}"
TARGET_NAMESPACE="${ALIYUN_NAME_SPACE:-}"
TARGET_USER="${ALIYUN_REGISTRY_USER:-}"
TARGET_PASSWORD="${ALIYUN_REGISTRY_PASSWORD:-}"
TRANSFER_MODE="${SYNC_MODE:-single}"
ONLY_FILTER=""
RETRY_TIMES="${SYNC_RETRIES:-2}"
TIMEOUT_SECONDS="${SYNC_TIMEOUT:-1800}"
DRY_RUN=0
# 运行期探测出来的能力
HAVE_SKOPEO=0
HAVE_CRANE=0
HAVE_BUILDX=0
DOCKER_PUSH_SUPPORTS_PLATFORM=0
RUNNER_PLATFORM=""
MULTI_TRANSPORTS=()
REMOVE_SIGNATURES=0
# single 模式的传输方式：docker | skopeo
# skopeo 路径的产物格式：oci | v2s2（v2s2 = Docker schema2，ACR 控制台统计只认这个）
TRANSFER_TOOL="${SYNC_TRANSFER:-docker}"
TRANSFER_FORMAT="${SYNC_FORMAT:-oci}"

# ---------------------------------------------------------------------------
# 输出函数
# ---------------------------------------------------------------------------
log()  { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
warn() { printf '[%s] 警告: %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
err()  { printf '[%s] 错误: %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }

on_error() {
    local code=$?
    err "脚本在第 ${BASH_LINENO[0]} 行意外退出（退出码 ${code}，命令：${BASH_COMMAND}）"
    exit "${code}"
}
trap on_error ERR

usage() {
    # 打印文件顶部的注释块作为帮助信息（跳过空行，遇到第一行代码结束）
    awk 'NR > 1 {
        if ($0 ~ /^[[:space:]]*$/) { next }
        if ($0 ~ /^#/) { sub(/^# ?/, ""); print; next }
        exit
    }' "${BASH_SOURCE[0]}"
}

die() {
    err "$*"
    exit 2
}

# ---------------------------------------------------------------------------
# 参数解析
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --registry)   TARGET_REGISTRY="${2:-}"; shift 2 ;;
        --namespace)  TARGET_NAMESPACE="${2:-}"; shift 2 ;;
        --user)       TARGET_USER="${2:-}"; shift 2 ;;
        --password)   TARGET_PASSWORD="${2:-}"; shift 2 ;;
        --mode)       TRANSFER_MODE="${2:-}"; shift 2 ;;
        --only)       ONLY_FILTER="${2:-}"; shift 2 ;;
        --retries)    RETRY_TIMES="${2:-}"; shift 2 ;;
        --timeout)    TIMEOUT_SECONDS="${2:-}"; shift 2 ;;
        --remove-signatures) REMOVE_SIGNATURES=1; shift ;;
        --transfer)    TRANSFER_TOOL="${2:-}"; shift 2 ;;
        --format)      TRANSFER_FORMAT="${2:-}"; shift 2 ;;
        --dry-run)    DRY_RUN=1; shift ;;
        -h|--help)    usage; exit 0 ;;
        --)           shift; break ;;
        -*)           die "未知选项：$1（用 --help 查看用法）" ;;
        *)
            if [[ -z "${IMAGES_FILE_IS_SET:-}" ]]; then
                IMAGES_FILE="$1"
                IMAGES_FILE_IS_SET=1
                shift
            else
                die "多余的位置参数：$1"
            fi
            ;;
    esac
done

case "${TRANSFER_MODE}" in
    auto|multi|single) ;;
    *) die "--mode 只能是 auto、multi 或 single，当前为：${TRANSFER_MODE}" ;;
esac

case "${TRANSFER_TOOL}" in
    docker|skopeo) ;;
    *) die "--transfer 只能是 docker 或 skopeo，当前为：${TRANSFER_TOOL}" ;;
esac

case "${TRANSFER_FORMAT}" in
    oci|v2s2) ;;
    *) die "--format 只能是 oci 或 v2s2，当前为：${TRANSFER_FORMAT}" ;;
esac

[[ "${RETRY_TIMES}" =~ ^[0-9]+$ ]] || die "--retries 必须是整数，当前为：${RETRY_TIMES}"
[[ "${TIMEOUT_SECONDS}" =~ ^[0-9]+$ ]] || die "--timeout 必须是整数秒，当前为：${TIMEOUT_SECONDS}"
[[ "${TIMEOUT_SECONDS}" -gt 0 ]] || die "--timeout 必须大于 0"

[[ -f "${IMAGES_FILE}" ]] || die "找不到镜像清单文件：${IMAGES_FILE}"

if [[ "${DRY_RUN}" -eq 0 ]]; then
    [[ -n "${TARGET_REGISTRY}" ]] || die "缺少目标仓库地址（--registry 或环境变量 ALIYUN_REGISTRY）"
    [[ -n "${TARGET_NAMESPACE}" ]] || die "缺少目标命名空间（--namespace 或环境变量 ALIYUN_NAME_SPACE）"
    [[ -n "${TARGET_USER}" ]] || die "缺少目标仓库用户名（--user 或环境变量 ALIYUN_REGISTRY_USER）"
    [[ -n "${TARGET_PASSWORD}" ]] || die "缺少目标仓库密码（--password 或环境变量 ALIYUN_REGISTRY_PASSWORD）"
fi

# ---------------------------------------------------------------------------
# 环境与能力探测
# ---------------------------------------------------------------------------
detect_capabilities() {
    if command -v skopeo >/dev/null 2>&1; then
        HAVE_SKOPEO=1
        MULTI_TRANSPORTS+=("skopeo")
        log "检测到 skopeo：$(skopeo --version 2>/dev/null | head -n1 || echo '版本未知')"
    else
        warn "未检测到 skopeo"
    fi
    if command -v crane >/dev/null 2>&1; then
        HAVE_CRANE=1
        MULTI_TRANSPORTS+=("crane")
        log "检测到 crane：$(crane version 2>/dev/null | head -n1 || echo '版本未知')"
    fi
    if docker buildx version >/dev/null 2>&1; then
        HAVE_BUILDX=1
        MULTI_TRANSPORTS+=("buildx")
        log "检测到 buildx：$(docker buildx version 2>/dev/null | head -n1 || echo '版本未知')"
    fi
    if [[ "${#MULTI_TRANSPORTS[@]}" -eq 0 ]]; then
        warn "没有可用的多架构直传工具，多架构模式不可用，将只使用 docker 单架构方式转存"
    else
        log "可用的多架构直传方式：${MULTI_TRANSPORTS[*]}"
    fi

    if ! command -v docker >/dev/null 2>&1; then
        if [[ "${DRY_RUN}" -eq 1 ]]; then
            warn "未找到 docker 命令（dry-run 模式继续，平台按 linux/amd64 处理）"
            RUNNER_PLATFORM="linux/amd64"
            return 0
        fi
        die "未找到 docker 命令"
    fi

    # docker push --platform 需要 Docker CLI 25+（API 1.46），老版本自动降级
    if docker push --help 2>&1 | grep -q -- '--platform'; then
        DOCKER_PUSH_SUPPORTS_PLATFORM=1
    else
        warn "当前 docker 版本不支持 push --platform，将退化为不带平台的推送"
    fi

    # runner 平台。docker info 报告的是 uname 架构名（x86_64/aarch64），
    # 需要转换成 OCI 平台写法（amd64/arm64），否则无法匹配镜像清单
    local os arch
    os="$(docker info --format '{{.OSType}}' 2>/dev/null || echo linux)"
    arch="$(docker info --format '{{.Architecture}}' 2>/dev/null || echo x86_64)"
    case "${arch}" in
        x86_64|amd64)  arch=amd64 ;;
        aarch64|arm64) arch=arm64 ;;
        i386|i686)     arch=386 ;;
    esac
    RUNNER_PLATFORM="${os}/${arch}"
    log "runner 平台：${RUNNER_PLATFORM}"
}

login_registry() {
    log "登录目标仓库 ${TARGET_REGISTRY}"
    # 密码通过标准输入传递，避免出现在进程命令行与日志中
    printf '%s' "${TARGET_PASSWORD}" | docker login -u "${TARGET_USER}" --password-stdin "${TARGET_REGISTRY}"
}

# 目标仓库预检：先确认仓库地址可达、凭据被接受，
# 避免把"域名写错 / 凭据无效"这类问题拖到逐个镜像推送时才暴露
preflight_registry() {
    local code
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "https://${TARGET_REGISTRY}/v2/" 2>/dev/null || echo 000)"
    case "${code}" in
        200|401|403)
            log "目标仓库 ${TARGET_REGISTRY} 可访问（HTTP ${code}）"
            ;;
        000)
            err "无法连接目标仓库 ${TARGET_REGISTRY}"
            err "请核对 ALIYUN_REGISTRY：应为 registry.cn-<区域>.aliyuncs.com（不带 https:// 与路径）"
            return 1
            ;;
        *)
            warn "目标仓库返回 HTTP ${code}，继续尝试登录"
            ;;
    esac
    return 0
}

# 探测目标仓库在目标仓库侧是否存在/可访问。
# 返回 ok / not_found / denied / unknown
declare -A REPO_PROBE=()
probe_target_repo() {
    local repo="$1"
    if [[ -n "${REPO_PROBE[${repo}]+x}" ]]; then
        echo "${REPO_PROBE[${repo}]}"
        return 0
    fi
    local state="unknown"
    local out
    if out="$(docker manifest inspect "${repo}" 2>&1)"; then
        state="ok"
    elif grep -qi "unauthorized\|authentication required\|denied\|forbidden\|requested access" <<<"${out}"; then
        state="denied"
    elif grep -qi "not found\|manifest unknown\|name unknown\|no such\|does not exist" <<<"${out}"; then
        state="not_found"
    fi
    REPO_PROBE["${repo}"]="${state}"
    echo "${state}"
}

# 推送失败时的排查清单：把最常见的 ACR 侧问题一次说清
print_troubleshoot_hint() {
    local target="$1"
    {
        echo "------------------------------------------------------------"
        echo "排查建议（目标镜像：${target}）"
        echo "  1) 目标仓库是否存在：阿里云控制台 -> 容器镜像服务 -> 镜像仓库，"
        echo "     确认命名空间「${TARGET_NAMESPACE}」与仓库名一致"
        echo "  2) 是否开启「自动创建仓库」：个人实例未开启时，推送不存在的仓库会直接失败，"
        echo "     需要先在控制台手动创建该仓库"
        echo "  3) 账号是否有 push 权限：确认访问凭证（ALIYUN_REGISTRY_USER / ALIYUN_REGISTRY_PASSWORD）"
        echo "  4) 仓库地址是否正确：ALIYUN_REGISTRY 应为 registry.cn-<区域>.aliyuncs.com"
        echo "  5) 镜像名与标签是否合法：只允许小写字母、数字与 . _ - 分隔符"
        echo "------------------------------------------------------------"
    } >&2
}

# ---------------------------------------------------------------------------
# 通用工具
# ---------------------------------------------------------------------------

# 带重试地执行命令：retry <次数> <命令...>
retry() {
    local attempts="$1"; shift
    local delay=5
    local n=1
    while true; do
        if "$@"; then
            return 0
        fi
        if [[ "${n}" -ge "${attempts}" ]]; then
            return 1
        fi
        warn "第 ${n}/${attempts} 次尝试失败，${delay}s 后重试：$*"
        sleep "${delay}"
        n=$((n + 1))
        delay=$((delay * 2))
    done
}

# 校验 ACR/Docker 仓库名：小写字母、数字，之间可用 . _ -
is_valid_repo_name() {
    [[ "$1" =~ ^[a-z0-9]+([._-]+[a-z0-9]+)*$ ]]
}

# 校验镜像标签
is_valid_tag() {
    [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]]
}

# ---------------------------------------------------------------------------
# 镜像清单解析
# ---------------------------------------------------------------------------
declare -a ENT_SRC=()       # 完整源引用（路径 + 可选标签 + 可选摘要）
declare -a ENT_PATH=()      # 源镜像路径（不含标签与摘要）
declare -a ENT_NAMESPACE=() # 源镜像命名空间
declare -a ENT_PLATFORM=()  # 指定的平台，未指定为空
declare -a ENT_REPO=()      # 目标仓库名（不含命名空间）
declare -a ENT_TAG=()       # 目标标签
declare -a ENT_TARGET=()    # 完整目标引用

PARSED_PLATFORM=""
PARSED_IMAGE=""
REF_PATH=""
REF_TAG=""
REF_DIGEST=""
REF_HAS_TAG=0

# 解析清单的一行，抽取 --platform 参数与镜像引用
parse_line() {
    local line="$1"
    PARSED_PLATFORM=""
    PARSED_IMAGE=""

    line="${line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "${line}" ]] && return 1

    local -a words=()
    read -r -a words <<<"${line}"
    local -a image_words=()
    local i=0
    local count=${#words[@]}
    while (( i < count )); do
        local word="${words[i]}"
        case "${word}" in
            --platform=*)
                PARSED_PLATFORM="${word#--platform=}"
                ;;
            --platform)
                if (( i + 1 >= count )); then
                    warn "--platform 缺少参数值：${line}"
                    return 2
                fi
                i=$(( i + 1 ))
                PARSED_PLATFORM="${words[i]}"
                ;;
            *)
                image_words+=("${word}")
                ;;
        esac
        i=$(( i + 1 ))
    done

    if [[ "${#image_words[@]}" -eq 0 ]]; then
        warn "该行没有镜像名：${line}"
        return 2
    fi
    if [[ "${#image_words[@]}" -gt 1 ]]; then
        warn "该行包含多个无法识别的字段（只允许一个镜像名 + 可选的 --platform）：${line}"
        return 2
    fi
    PARSED_IMAGE="${image_words[0]}"
    return 0
}

# 解析镜像引用，拆出路径、标签、摘要
parse_ref() {
    local ref="$1"
    REF_PATH=""
    REF_TAG=""
    REF_DIGEST=""
    REF_HAS_TAG=0

    if [[ "${ref}" == *"@sha256:"* ]]; then
        REF_DIGEST="${ref##*@}"
        ref="${ref%@*}"
    fi

    # 只有最后一段里的冒号才是标签分隔符，registry:5000/org/img 不能被误切
    local last="${ref##*/}"
    if [[ "${last}" == *:* ]]; then
        REF_TAG="${last##*:}"
        ref="${ref%:*}"
        REF_HAS_TAG=1
    fi
    REF_PATH="${ref}"
}

# 读取清单并生成待转存条目
load_entries() {
    local line_no=0
    local line
    while IFS= read -r line || [[ -n "${line}" ]]; do
        line_no=$(( line_no + 1 ))
        local rc=0
        parse_line "${line}" || rc=$?
        if [[ "${rc}" -eq 1 ]]; then
            continue    # 空行或注释
        fi
        if [[ "${rc}" -ne 0 ]]; then
            warn "跳过第 ${line_no} 行：${line}"
            continue
        fi

        local src="${PARSED_IMAGE}"
        local platform="${PARSED_PLATFORM}"

        if [[ -n "${ONLY_FILTER}" && "${src}" != *"${ONLY_FILTER}"* ]]; then
            continue
        fi

        parse_ref "${src}"
        local path="${REF_PATH}"
        local tag="${REF_TAG}"
        local digest="${REF_DIGEST}"

        if [[ -z "${path}" ]]; then
            warn "跳过第 ${line_no} 行：镜像引用为空"
            continue
        fi

        # 命名空间取路径倒数第二段（docker.io/library/mysql -> library，
        # org/img -> org，单段镜像无命名空间），与旧版规则保持一致
        local namespace=""
        if [[ "${path}" == */* ]]; then
            namespace="${path%/*}"
            namespace="${namespace##*/}"
        fi

        # 镜像名取路径最后一段
        local base="${path##*/}"
        local image_name="${base%%:*}"
        if [[ -z "${image_name}" ]]; then
            warn "跳过第 ${line_no} 行：无法解析镜像名（${src}）"
            continue
        fi

        # 源引用要保留标签与摘要，否则会拉错镜像
        local full_src="${path}"
        [[ "${REF_HAS_TAG}" -eq 1 ]] && full_src="${full_src}:${tag}"
        [[ -n "${digest}" ]] && full_src="${full_src}@${digest}"

        if [[ -z "${tag}" ]]; then
            tag="latest"
        fi
        if [[ -n "${digest}" ]]; then
            log "提示：${src} 使用摘要引用，转存后标签为 ${tag}（多个摘要会互相覆盖）"
        fi

        ENT_SRC+=("${full_src}")
        ENT_PATH+=("${path}")
        ENT_NAMESPACE+=("${namespace}")
        ENT_PLATFORM+=("${platform}")
        ENT_REPO+=("${image_name}")
        ENT_TAG+=("${tag}")
    done < "${IMAGES_FILE}"

    if [[ "${#ENT_SRC[@]}" -eq 0 ]]; then
        warn "镜像清单 ${IMAGES_FILE} 中没有可处理的条目"
    fi
}

# 同一镜像名出现在不同命名空间时，给仓库名加上命名空间前缀，避免互相覆盖
declare -A SEEN_NAMESPACE=()
declare -A DUPLICATE_NAMES=()

resolve_repo_names() {
    local i
    for (( i = 0; i < ${#ENT_SRC[@]}; i++ )); do
        local namespace="${ENT_NAMESPACE[i]}"
        local name="${ENT_REPO[i]}"
        if [[ -n "${SEEN_NAMESPACE[${name}]+x}" ]]; then
            if [[ "${SEEN_NAMESPACE[${name}]}" != "${namespace}" ]]; then
                warn "镜像名 ${name} 出现在不同命名空间（${SEEN_NAMESPACE[${name}]} / ${namespace}），将加命名空间前缀"
                DUPLICATE_NAMES["${name}"]=1
            fi
        else
            SEEN_NAMESPACE["${name}"]="${namespace}"
        fi
    done

    for (( i = 0; i < ${#ENT_SRC[@]}; i++ )); do
        local namespace="${ENT_NAMESPACE[i]}"
        local prefix=""
        if [[ -n "${DUPLICATE_NAMES[${ENT_REPO[i]}]+x}" && -n "${namespace}" ]]; then
            prefix="${namespace}_"
        fi
        # 指定平台时加上平台前缀，避免不同架构互相覆盖
        local platform_prefix=""
        if [[ -n "${ENT_PLATFORM[i]}" ]]; then
            platform_prefix="${ENT_PLATFORM[i]//\//_}_"
        fi
        local repo="${platform_prefix}${prefix}${ENT_REPO[i]}"
        if ! is_valid_repo_name "${repo}"; then
            err "目标仓库名不合法：${repo}（只允许小写字母、数字与 . _ - 分隔符）"
            exit 2
        fi
        if ! is_valid_tag "${ENT_TAG[i]}"; then
            err "目标标签不合法：${ENT_TAG[i]}"
            exit 2
        fi
        ENT_REPO[i]="${repo}"
        ENT_TARGET[i]="${TARGET_REGISTRY}/${TARGET_NAMESPACE}/${repo}:${ENT_TAG[i]}"
    done
}

# ---------------------------------------------------------------------------
# 转存实现
# ---------------------------------------------------------------------------

# 单架构直传：skopeo 仓库到仓库复制，只取指定架构的 manifest，镜像不落盘到 runner。
# --format v2s2 会把 OCI 产物转成 Docker schema2（丢弃 attestation、媒体类型改为 Docker 系），
# 对 ACR 这类对 OCI 兼容性不完整的仓库最稳，代价是目标 digest 与源 digest 不同。
single_transport_skopeo() {
    local src="$1" dst="$2" platform="$3"
    local os arch variant=""
    IFS='/' read -r os arch variant <<<"${platform}"
    local -a cmd=(timeout "${TIMEOUT_SECONDS}" skopeo copy --retry-times "${RETRY_TIMES}"
        --dest-creds "${TARGET_USER}:${TARGET_PASSWORD}"
        --override-os "${os}" --override-arch "${arch}")
    if [[ -n "${variant}" ]]; then
        cmd+=(--override-variant "${variant}")
    fi
    if [[ "${TRANSFER_FORMAT}" == "v2s2" ]]; then
        cmd+=(--format v2s2)
    fi
    cmd+=("docker://${src}" "docker://${dst}")
    "${cmd[@]}"
}

# 多架构直传：源仓库 -> 目标仓库，镜像不落盘
# 三种传输方式按可用性依次尝试：
#   skopeo            最忠实保留 OCI index 与 attestation 子清单
#   crane             同样支持整索引复制（需自行安装）
#   buildx imagetools GitHub runner 预装 buildx，索引复制与合并
multi_transport_skopeo() {
    local src="$1" dst="$2"
    local -a cmd=(timeout "${TIMEOUT_SECONDS}" skopeo copy --all --retry-times "${RETRY_TIMES}"
        --dest-creds "${TARGET_USER}:${TARGET_PASSWORD}")
    if [[ "${REMOVE_SIGNATURES}" -eq 1 ]]; then
        cmd+=(--remove-signatures)
    fi
    cmd+=("docker://${src}" "docker://${dst}")
    "${cmd[@]}"
}

multi_transport_crane() {
    local src="$1" dst="$2"
    # crane 读取 docker 的凭据配置（docker login 已写入 ~/.docker/config.json）
    timeout "${TIMEOUT_SECONDS}" crane copy "docker://${src}" "docker://${dst}"
}

multi_transport_buildx() {
    local src="$1" dst="$2"
    timeout "${TIMEOUT_SECONDS}" docker buildx imagetools create --tag "${dst}" "${src}"
}

transfer_multi() {
    local src="$1" dst="$2"
    if [[ "${#MULTI_TRANSPORTS[@]}" -eq 0 ]]; then
        return 2
    fi
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        local transport
        for transport in "${MULTI_TRANSPORTS[@]}"; do
            log "  [dry-run] ${transport}：docker://${src} -> docker://${dst}"
        done
        return 0
    fi
    local transport
    for transport in "${MULTI_TRANSPORTS[@]}"; do
        log "尝试多架构直传方式：${transport}"
        if retry "${RETRY_TIMES}" "multi_transport_${transport}" "${src}" "${dst}"; then
            return 0
        fi
        warn "多架构直传方式 ${transport} 失败"
    done
    return 1
}

# 执行 docker push 并过滤掉 "Waiting"/"Preparing" 这类高频中间态。
# containerd 镜像存储下每个 blob 会反复打印 Waiting，几十层能刷出几百行噪声，
# 只保留 Pushed / Layer already exists / digest / 错误行，日志才有可读性。
push_with_filter() {
    local rc=0
    set +e
    timeout "${TIMEOUT_SECONDS}" "$@" 2>&1 | grep --line-buffered -vE ': (Waiting|Preparing|Extracting|Already exists)$'
    rc="${PIPESTATUS[0]}"
    set -e
    return "${rc}"
}

# 单架构转存：docker pull + tag + push
transfer_single() {
    local src="$1" dst="$2" platform="$3"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        local pull_cmd="docker pull"
        local push_cmd="docker push"
        [[ -n "${platform}" ]] && { pull_cmd+=" --platform ${platform}"; push_cmd+=" --platform ${platform}"; }
        log "  [dry-run] ${pull_cmd} ${src}"
        log "  [dry-run] docker tag ${src} ${dst}"
        log "  [dry-run] ${push_cmd} ${dst}"
        if [[ "${TRANSFER_TOOL}" == "skopeo" && "${HAVE_SKOPEO}" -eq 1 ]]; then
            log "  [dry-run] skopeo copy --override-os/--override-arch${TRANSFER_FORMAT:+ --format ${TRANSFER_FORMAT}} docker://${src} docker://${dst}"
        fi
        return 0
    fi

    # 优先走 skopeo 直传（不落盘、流量减半），失败再回退 docker pull/push
    if [[ "${TRANSFER_TOOL}" != "docker" && "${HAVE_SKOPEO}" -eq 1 && -n "${platform}" ]]; then
        log "使用 skopeo 直传单架构（不落盘到 runner）"
        if single_transport_skopeo "${src}" "${dst}" "${platform}"; then
            return 0
        fi
        warn "skopeo 直传失败，回退为 docker pull + docker push"
    fi

    local -a pull_cmd=(docker pull)
    local -a push_cmd=(docker push)
    if [[ -n "${platform}" ]]; then
        pull_cmd+=(--platform "${platform}")
        if [[ "${DOCKER_PUSH_SUPPORTS_PLATFORM}" -eq 1 ]]; then
            push_cmd+=(--platform "${platform}")
        fi
    fi

    retry "${RETRY_TIMES}" timeout "${TIMEOUT_SECONDS}" "${pull_cmd[@]}" "${src}" || return 1
    docker tag "${src}" "${dst}" || return 1
    retry "${RETRY_TIMES}" push_with_filter "${push_cmd[@]}" "${dst}" || return 1
    return 0
}

# 推送后自检：确认目标仓库里的清单类型与层是否齐全。
# ACR 控制台的"镜像大小 / 镜像ID"是异步统计的，遇到它认不出的媒体类型就会一直显示为空，
# 这里直接读回清单，把真实情况打印出来，避免只能靠控制台猜。
verify_pushed_manifest() {
    local target="$1"
    local out
    if ! out="$(docker manifest inspect "${target}" 2>&1)"; then
        warn "无法读取目标清单 ${target}：$(head -n1 <<<"${out}")"
        return 1
    fi
    local media layers
    media="$(sed -n 's/.*"mediaType"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' <<<"${out}" | head -n1)"
    layers="$(grep -o '"digest"' <<<"${out}" | wc -l | tr -d ' ')"
    log "目标清单自检：${target} mediaType=${media:-未知} 条目数=${layers}"
    case "${media}" in
        application/vnd.docker.distribution.manifest.v2+json)
            log "  -> Docker schema2 清单，ACR 控制台可正常显示大小与镜像ID" ;;
        application/vnd.oci.image.manifest.v1+json)
            warn "  -> OCI 清单：ACR 个人版的镜像统计不认这个媒体类型，控制台的镜像大小/镜像ID 会显示为空"
            warn "     需要控制台正常显示时，改用 --transfer skopeo --format v2s2 重新转存" ;;
        application/vnd.docker.distribution.manifest.list.v2+json|application/vnd.oci.image.index.v1+json)
            log "  -> 多架构清单（index）" ;;
    esac
    return 0
}

cleanup_local_images() {
    [[ "${DRY_RUN}" -eq 1 ]] && return 0
    local ref
    for ref in "$@"; do
        [[ -n "${ref}" ]] || continue
        docker rmi -f "${ref}" >/dev/null 2>&1 || true
    done
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------
declare -a RES_SRC=() RES_TARGET=() RES_MODE=() RES_STATUS=() RES_COST=() RES_NOTE=()
FAILED_COUNT=0

record_result() {
    RES_SRC+=("$1"); RES_TARGET+=("$2"); RES_MODE+=("$3")
    RES_STATUS+=("$4"); RES_COST+=("$5"); RES_NOTE+=("$6")
}

write_summary() {
    local -a lines=()
    local i
    lines+=("| 源镜像 | 目标镜像 | 方式 | 结果 | 耗时 | 说明 |")
    lines+=("| --- | --- | --- | --- | --- | --- |")
    for (( i = 0; i < ${#RES_SRC[@]}; i++ )); do
        # 说明里可能含有竖线，会破坏 markdown 表格，需要转义
        local note="${RES_NOTE[i]//|/\\|}"
        lines+=("| \`${RES_SRC[i]}\` | \`${RES_TARGET[i]}\` | ${RES_MODE[i]} | ${RES_STATUS[i]} | ${RES_COST[i]} | ${note} |")
    done

    log "==================== 处理结果汇总 ===================="
    for (( i = 0; i < ${#RES_SRC[@]}; i++ )); do
        printf '%-6s %-40s -> %s (%s)\n' "${RES_STATUS[i]}" "${RES_SRC[i]}" "${RES_TARGET[i]}" "${RES_COST[i]}"
        [[ -n "${RES_NOTE[i]}" ]] && printf '       说明: %s\n' "${RES_NOTE[i]}"
    done

    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
        {
            echo "## 镜像转存结果"
            echo
            printf '处理条目：%s，失败：%s\n' "${#RES_SRC[@]}" "${FAILED_COUNT}"
            echo
            printf '%s\n' "${lines[@]}"
        } >> "${GITHUB_STEP_SUMMARY}"
    fi
}

sync_all() {
    local i
    for (( i = 0; i < ${#ENT_SRC[@]}; i++ )); do
        local src="${ENT_SRC[i]}"
        local dst="${ENT_TARGET[i]}"
        local platform="${ENT_PLATFORM[i]}"
        local started ended cost mode status note

        log "----------------------------------------------------------------"
        log "处理镜像 ${src} -> ${dst}"

        # 推送前先探测目标仓库。首次推送某个新仓库时它必然"不存在"，
        # 只要 ACR 开启了「自动创建仓库」就会在推送时自动建好，所以这里只是中性提示。
        local repo_ref="${dst%:*}"
        if [[ "${DRY_RUN}" -eq 0 ]]; then
            case "$(probe_target_repo "${repo_ref}")" in
                ok)        log "目标仓库 ${repo_ref} 可访问" ;;
                not_found) log "目标仓库 ${repo_ref} 尚不存在，将在推送时创建（若命名空间未开启「自动创建仓库」则需先手动创建）" ;;
                denied)    warn "目标仓库 ${repo_ref} 拒绝访问，请检查账号权限与访问凭证" ;;
                *)         log "目标仓库 ${repo_ref} 状态未知，继续尝试推送" ;;
            esac
        fi

        started="$(date +%s)"
        mode="单架构"
        status="失败"
        note=""
        local ok=0

        if [[ -n "${platform}" ]]; then
            # 用户显式指定平台：只转存该架构，仓库名带平台前缀
            mode="单架构(${platform})"
            if transfer_single "${src}" "${dst}" "${platform}"; then
                ok=1
            else
                note="指定平台转存失败"
            fi
        elif [[ "${TRANSFER_MODE}" != "single" ]] && [[ "${#MULTI_TRANSPORTS[@]}" -gt 0 ]]; then
            # 默认：多架构直传，保留源镜像的全部架构
            mode="多架构"
            if transfer_multi "${src}" "${dst}"; then
                ok=1
            else
                note="多架构直传失败"
                if [[ "${TRANSFER_MODE}" == "multi" ]]; then
                    warn "多架构直传失败且模式为 multi，不再回退"
                else
                    warn "多架构直传失败，回退为 ${RUNNER_PLATFORM} 单架构转存"
                    mode="多架构->单架构(${RUNNER_PLATFORM})"
                    note=""
                    if transfer_single "${src}" "${dst}" "${RUNNER_PLATFORM}"; then
                        ok=1
                        note="已回退为单架构转存"
                    else
                        note="多架构与单架构转存均失败"
                    fi
                fi
            fi
        else
            # 无 skopeo 或指定 single：按当前 runner 架构转存
            mode="单架构(${RUNNER_PLATFORM})"
            if transfer_single "${src}" "${dst}" "${RUNNER_PLATFORM}"; then
                ok=1
            else
                note="单架构转存失败"
            fi
        fi

        ended="$(date +%s)"
        cost="$(( ended - started ))s"

        if [[ "${ok}" -eq 1 && "${DRY_RUN}" -eq 0 ]]; then
            verify_pushed_manifest "${dst}" || true
        fi

        cleanup_local_images "${src}" "${dst}"
        docker image prune -f >/dev/null 2>&1 || true

        if [[ "${ok}" -eq 1 ]]; then
            status="成功"
            log "完成：${src} -> ${dst}（${mode}，耗时 ${cost}）"
        else
            status="失败"
            FAILED_COUNT=$(( FAILED_COUNT + 1 ))
            err "失败：${src} -> ${dst}（${mode}，耗时 ${cost}）${note:+，${note}}"
            print_troubleshoot_hint "${dst}"
        fi
        record_result "${src}" "${dst}" "${mode}" "${status}" "${cost}" "${note}"
    done
}

main() {
    detect_capabilities
    if [[ "${DRY_RUN}" -eq 0 ]]; then
        preflight_registry
        login_registry
    fi
    load_entries
    resolve_repo_names

    log "共 ${#ENT_SRC[@]} 个待转存镜像，目标仓库 ${TARGET_REGISTRY}/${TARGET_NAMESPACE}"
    sync_all
    write_summary

    if [[ "${FAILED_COUNT}" -gt 0 ]]; then
        err "有 ${FAILED_COUNT} 个镜像转存失败"
        exit 1
    fi
    log "全部镜像转存完成"
}

main "$@"
