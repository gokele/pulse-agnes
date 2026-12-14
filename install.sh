#!/usr/bin/env bash
# pulse-agent 一键安装 / 卸载脚本
#
#   curl -fsSL https://raw.githubusercontent.com/gokele/pulse-agnes/main/install.sh \
#     | sudo bash -s -- --server <面板地址> --id <节点ID> --token <该节点的密钥>
#
#   curl -fsSL https://raw.githubusercontent.com/gokele/pulse-agnes/main/install.sh \
#     | sudo bash -s -- --uninstall
#
# 重复执行即为升级：换掉二进制并重启服务，节点 ID、密钥、分盘与网卡设置照旧。
#
# 二进制与校验和都从 Agent 的发布仓库取，面板只负责接收上报，不分发任何文件。
# Agent 与服务端各自发版，所以这里是 pulse-agnes 而不是 pulse-releases。
set -euo pipefail

REPO="${PULSE_REPO:-gokele/pulse-agnes}"
RELEASE="${PULSE_RELEASE:-latest}"
SERVER="${PULSE_SERVER:-}"
TOKEN="${PULSE_TOKEN:-}"
NODE_ID="${PULSE_NODE_ID:-}"
NODE_NAME="${PULSE_NODE_NAME:-}"
DISK="${PULSE_DISK:-}"
IFACE="${PULSE_IFACE:-}"
DOCKER="${PULSE_DOCKER:-}"
BINARY_URL=""
INSECURE="${PULSE_INSECURE:-0}"
# NO_INSECURE 表示用户显式传了 --no-insecure：沿用旧配置时不再继承 PULSE_INSECURE。
# 必须给默认值——set -u 下引用未赋值变量会让整个脚本在升级路径上直接炸掉。
NO_INSECURE=0
ACTION="install"

INSTALL_DIR="/opt/pulse-agent"
CONF_DIR="/etc/pulse-agent"
SERVICE="pulse-agent"
SMART_SERVICE="pulse-agent-smart"
SMART_HELPER="${CONF_DIR}/collect-smart"
UNIT_DIR="/etc/systemd/system"

usage() {
  cat <<USAGE
用法：curl -fsSL <脚本地址> | sudo bash -s -- --server URL --id ID --token TOKEN

参数：
  --server URL      面板地址（必填），如 https://pulse.example.com
  --token TOKEN     该节点的密钥（必填），在后台「安装命令」里复制
  --id ID           节点 ID，默认主机名
  --name NAME       节点显示名，默认同 ID
  --disk MOUNTS     只统计这些挂载点，逗号分隔，如 /,/data；默认自动找出全部本地盘
  --iface NAMES     只统计这些网卡的流量，逗号分隔，如 eth0；默认自动判断
  --docker          上报容器情况（只读）。会把服务账号加进 docker 组，
                    那等于给了它在本机以 root 起容器的能力，自行权衡
  --no-docker       关掉容器上报（升级时用来撤掉之前开的）
  --release TAG     指定版本，默认 latest
  --repo OWNER/NAME Agent 发布仓库，默认 ${REPO}
  --binary-url URL  直接指定二进制地址（跳过 GitHub 查询与校验和比对）
  --insecure        跳过面板 TLS 证书校验（自签证书的面板用；不影响 GitHub 下载）
  --no-insecure     关掉上面的跳过（升级时用来撤掉之前开的）
  --uninstall       卸载

仅在确认是 Linux 物理机且 systemd 版本不低于 235 时，自动补装缺少的
smartmontools 7+、coreutils（timeout），由独立的 root 定时任务每 5 分钟
读取一次物理盘 SMART。Agent 只读结果。虚拟机、容器和未知环境跳过。
USAGE
}

need_value() {
  if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
    echo "选项 $1 缺少取值" >&2
    exit 2
  fi
}

while [ $# -gt 0 ]; do
  case "$1" in
    --server) need_value "$@"; SERVER="$2"; shift 2 ;;
    --token) need_value "$@"; TOKEN="$2"; shift 2 ;;
    --id) need_value "$@"; NODE_ID="$2"; shift 2 ;;
    --name) need_value "$@"; NODE_NAME="$2"; shift 2 ;;
    --disk) need_value "$@"; DISK="$2"; shift 2 ;;
    --iface) need_value "$@"; IFACE="$2"; shift 2 ;;
    --docker) DOCKER=1; shift ;;
    --no-docker) DOCKER=0; shift ;;
    --release) need_value "$@"; RELEASE="$2"; shift 2 ;;
    --repo) need_value "$@"; REPO="$2"; shift 2 ;;
    --binary-url) need_value "$@"; BINARY_URL="$2"; shift 2 ;;
    --insecure) INSECURE=1; shift ;;
    --no-insecure) INSECURE=0; NO_INSECURE=1; shift ;;
    --uninstall) ACTION="uninstall"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage; exit 2 ;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  echo "请用 root 运行（sudo）" >&2
  exit 1
fi

if ! command -v systemctl >/dev/null 2>&1; then
  echo "当前系统没有 systemd，请手动运行 pulse-agent" >&2
  exit 1
fi

remove_smart() {
  # 没装过采集器的机器无需操作 systemd 或 /run。
  if [ ! -f "$UNIT_DIR/$SMART_SERVICE.timer" ] && [ ! -f "$UNIT_DIR/$SMART_SERVICE.service" ] && [ ! -e "$SMART_HELPER" ]; then
    return 0
  fi
  if [ -f "$UNIT_DIR/$SMART_SERVICE.timer" ]; then
    systemctl disable --now "$SMART_SERVICE.timer"
  fi
  if [ -f "$UNIT_DIR/$SMART_SERVICE.service" ]; then
    systemctl stop "$SMART_SERVICE.service"
  fi
  rm -f "$UNIT_DIR/$SMART_SERVICE.timer" "$UNIT_DIR/$SMART_SERVICE.service"
  [ -L "$CONF_DIR" ] || rm -f "$SMART_HELPER"
  rm -rf "/run/$SMART_SERVICE"
}

# root 定时任务和配置不能由 Agent 改写。升级时也要检查已有目录及文件，
# 防止沿软链接写入或运行服务账号可改写的脚本。
check_root_paths() {
  local path attrs
  for path in "$@"; do
    if [ ! -L "$path" ]; then
      [ -e "$path" ] || continue
      attrs="$(stat -c '%u:%a' "$path")"
      if [ "${attrs%:*}" = 0 ] && (( (8#${attrs#*:} & 022) == 0 )); then
        continue
      fi
    fi
    echo "不安全的路径：$path，必须由 root 持有、不可由组或其他用户写入，且不能是软链接" >&2
    exit 1
  done
}

if [ "$ACTION" = "uninstall" ]; then
  remove_smart
  systemctl stop "$SERVICE" 2>/dev/null || true
  systemctl disable "$SERVICE" 2>/dev/null || true
  rm -f "$UNIT_DIR/${SERVICE}.service"
  rm -rf "$INSTALL_DIR" "$CONF_DIR"
  systemctl daemon-reload
  # --docker 装的时候把服务账号加进了 docker 组，那等于本机 root 的能力，
  # 卸载必须一并撤掉；用户和组留着，别的部署可能还在用这个名字
  if id -u pulse-agent >/dev/null 2>&1; then
    gpasswd -d pulse-agent docker >/dev/null 2>&1 || true
    userdel pulse-agent >/dev/null 2>&1 || true
  fi
  echo "pulse-agent 已卸载"
  exit 0
fi

# 重复执行是升级：没显式传的项沿用上次安装写下的值 —— 面板地址、节点 ID、密钥、名称，
# 以及 --disk / --iface / --docker。不然升一次级就把分盘、网卡的配置抹掉了，
# 不带参数重跑也会把节点 ID 换成主机名、上报不上。--insecure 同样沿用（面板用自签
# 证书的节点，升级后不该突然连不上）；想关掉用 --no-insecure 显式覆盖。
if [ -f "${CONF_DIR}/agent.env" ]; then
  [ -n "$SERVER" ] || SERVER="$(sed -n 's/^PULSE_SERVER=//p' "${CONF_DIR}/agent.env" | head -n 1)"
  [ -n "$TOKEN" ] || TOKEN="$(sed -n 's/^PULSE_TOKEN=//p' "${CONF_DIR}/agent.env" | head -n 1)"
  [ -n "$NODE_ID" ] || NODE_ID="$(sed -n 's/^PULSE_NODE_ID=//p' "${CONF_DIR}/agent.env" | head -n 1)"
  [ -n "$NODE_NAME" ] || NODE_NAME="$(sed -n 's/^PULSE_NODE_NAME=//p' "${CONF_DIR}/agent.env" | head -n 1)"
  [ -n "$DISK" ] || DISK="$(sed -n 's/^PULSE_DISK=//p' "${CONF_DIR}/agent.env" | head -n 1)"
  [ -n "$IFACE" ] || IFACE="$(sed -n 's/^PULSE_IFACE=//p' "${CONF_DIR}/agent.env" | head -n 1)"
  [ -n "$DOCKER" ] || DOCKER="$(sed -n 's/^PULSE_DOCKER=//p' "${CONF_DIR}/agent.env" | head -n 1)"
  if [ "$INSECURE" != "1" ] && [ "$NO_INSECURE" != "1" ]; then
    [ "$(sed -n 's/^PULSE_INSECURE=//p' "${CONF_DIR}/agent.env" | head -n 1)" = "1" ] && INSECURE=1
  fi
fi

[ -n "$NODE_ID" ] || NODE_ID="$(hostname -s 2>/dev/null || hostname || true)"
if [ -z "$TOKEN" ] || [ -z "$NODE_ID" ]; then
  echo "缺少 --id 或 --token，请从后台的「安装命令」复制完整命令" >&2
  exit 2
fi
if [ -z "$SERVER" ]; then
  echo "缺少 --server，请填面板地址，如 --server https://pulse.example.com" >&2
  exit 2
fi
SERVER="${SERVER%/}"
[ -n "$NODE_NAME" ] || NODE_NAME="$NODE_ID"


# 这些值要写进 systemd 的 EnvironmentFile，混入换行会被当成新的环境变量
for pair in "TOKEN:$TOKEN" "NODE_ID:$NODE_ID" "NODE_NAME:$NODE_NAME" "SERVER:$SERVER" "DISK:$DISK" "IFACE:$IFACE" "DOCKER:$DOCKER" "INSECURE:$INSECURE"; do
  name="${pair%%:*}"; value="${pair#*:}"
  case "$value" in
    *[$'\n\r']*) echo "${name} 里不能包含换行" >&2; exit 2 ;;
  esac
done

# 只有 systemd 未检测到虚拟化，且未发现相反证据时，才允许安装软件或读盘。
smart_available() (
  export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
  local status=0 virt
  virt="$(systemd-detect-virt 2>/dev/null)" || status=$?
  if [ "$status" != 1 ] || [ "$virt" != none ] || [ "$(uname -s)" != Linux ]; then
    echo "未确认是 Linux 物理机，跳过 SMART 依赖安装和采集" >&2
    return 1
  fi
  if ! command -v grep >/dev/null || [ ! -r /proc/cpuinfo ]; then
    echo "无法核对 CPU 信息，跳过 SMART 依赖安装和采集" >&2
    return 1
  fi
  # 部分 VPS 的虚拟化标识不完整。只把额外信号用作否决条件。
  if [ -e /.dockerenv ] || [ -e /run/.containerenv ] || [ -e /run/systemd/container ] ||
     grep -Eiq '(^|[[:space:]])hypervisor([[:space:]]|$)' /proc/cpuinfo 2>/dev/null ||
     grep -Eiq 'kvm|qemu|vmware|virtualbox|virtual machine|hyper-v|xen|bochs|openstack|parallels|bhyve|openvz|hvm domu|amazon ec2|google compute engine|alibaba cloud|tencent cloud|digitalocean|vultr|linode' \
       /sys/class/dmi/id/{product_name,sys_vendor,board_vendor} 2>/dev/null; then
    echo "检测到虚拟机或容器特征，跳过 SMART 依赖安装和采集" >&2
    return 1
  fi
  if [ ! -d /run/systemd/system ] || ! [[ $(systemctl --version) =~ ^systemd[[:space:]]+([0-9]+) ]] ||
     (( BASH_REMATCH[1] < 235 )); then
    echo "SMART 采集需要 systemd 235+，本次跳过，Agent 仍会安装" >&2
    return 1
  fi

  smartctl_ready() {
    local version
    version="$(smartctl --version 2>/dev/null)" &&
      [[ $version =~ ^smartctl[[:space:]]+([0-9]+)\. ]] && (( BASH_REMATCH[1] >= 7 ))
  }

  # 只请求缺少的包，使用系统已经配置的软件源，不执行全系统升级。
  install_smart_packages() {
    if command -v apt-get >/dev/null; then
      export DEBIAN_FRONTEND=noninteractive
      apt-get -q -o Acquire::Retries=1 update &&
        apt-get -y --no-install-recommends --no-remove install "$@"
    elif command -v dnf >/dev/null; then
      dnf -y --setopt=install_weak_deps=False install "$@"
    elif command -v yum >/dev/null; then
      yum -y install "$@"
    elif command -v zypper >/dev/null; then
      zypper --non-interactive install --no-recommends "$@"
    elif command -v pacman >/dev/null; then
      pacman -S --needed --noconfirm "$@"
    else
      echo "未找到支持的包管理器" >&2
      return 1
    fi
  }

  local -a missing=()
  smartctl_ready || missing+=(smartmontools)
  command -v timeout >/dev/null || missing+=(coreutils)
  if (( ${#missing[@]} == 0 )); then return 0; fi

  echo "已确认 Linux 物理机，正在安装或更新 SMART 依赖：${missing[*]}"
  # 安装命令常通过 curl | bash 执行，不能让包管理器读走后续脚本。
  if ! install_smart_packages "${missing[@]}" </dev/null; then
    echo "安装 ${missing[*]} 失败，跳过 SMART，继续安装 Agent" >&2
    return 1
  fi
  hash -r
  if ! smartctl_ready || ! command -v timeout >/dev/null; then
    echo "安装后仍缺少 smartmontools 7+ 或 timeout，跳过 SMART，继续安装 Agent" >&2
    return 1
  fi
)

case "$(uname -m)" in
  x86_64|amd64) ARCH="amd64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  armv7l|armv7) ARCH="armv7" ;;
  *) echo "不支持的架构: $(uname -m)" >&2; exit 1 ;;
esac
ASSET="pulse-agent-linux-${ARCH}"

# 这里下载的只有 GitHub 上的二进制与校验和，证书必须照常校验。
# --insecure 是给「面板用自签证书」用的，只写进 PULSE_INSECURE 交给 Agent；
# 给这里的 curl 加 -k 的话，中间人可以连二进制带校验和一起换，
# SHA-256 比对的就是攻击者的哈希了。
CURL_OPTS=(-fsSL --retry 3 --connect-timeout 15 --max-time 300)

mkdir -p "$INSTALL_DIR"
[ -d "$CONF_DIR" ] || mkdir -m 0755 "$CONF_DIR"
TMP="$(mktemp)"
SUMS="$(mktemp)"
trap 'rm -f "$TMP" "$SUMS"' EXIT

# --- 解析下载地址 ---------------------------------------------------------
# 不带 --binary-url 时走 GitHub Release，并强制校验 SHA-256。
if [ -n "$BINARY_URL" ]; then
  echo "下载 ${BINARY_URL}（已指定直链，跳过校验和比对）"
  if ! curl "${CURL_OPTS[@]}" -o "$TMP" "$BINARY_URL"; then
    echo "下载失败：${BINARY_URL}" >&2
    exit 1
  fi
else
  if [ "$RELEASE" = "latest" ]; then
    BASE="https://github.com/${REPO}/releases/latest/download"
  else
    BASE="https://github.com/${REPO}/releases/download/${RELEASE}"
  fi

  echo "下载 ${BASE}/${ASSET}"
  if ! curl "${CURL_OPTS[@]}" -o "$TMP" "${BASE}/${ASSET}"; then
    echo "下载失败：${BASE}/${ASSET}" >&2
    echo "请确认这台机器能访问 GitHub；若网络受限，可用 --binary-url 指定一个可达的镜像地址" >&2
    exit 1
  fi
  if ! curl "${CURL_OPTS[@]}" -o "$SUMS" "${BASE}/checksums.txt"; then
    echo "下载 checksums.txt 失败，无法校验二进制，已放弃安装" >&2
    exit 1
  fi

  WANT="$(awk -v f="$ASSET" '$2 == f || $2 == "*" f { print $1; exit }' "$SUMS")"
  if [ -z "$WANT" ]; then
    echo "checksums.txt 里没有 ${ASSET} 的校验和，已放弃安装" >&2
    exit 1
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    GOT="$(sha256sum "$TMP" | awk '{print $1}')"
  elif command -v shasum >/dev/null 2>&1; then
    GOT="$(shasum -a 256 "$TMP" | awk '{print $1}')"
  else
    echo "系统里没有 sha256sum / shasum，无法校验，已放弃安装" >&2
    exit 1
  fi
  if [ "$GOT" != "$WANT" ]; then
    echo "校验和不匹配，已丢弃下载内容" >&2
    echo "  期望 ${WANT}" >&2
    echo "  实际 ${GOT}" >&2
    exit 1
  fi
  echo "校验和通过 (${GOT:0:16}…)"
fi

if [ ! -s "$TMP" ]; then
  echo "下载到的文件是空的" >&2
  exit 1
fi

# Agent 下载和校验成功后再补装依赖。
SMART_ENABLED=0
if smart_available; then
  check_root_paths / /etc "$CONF_DIR" "$CONF_DIR/agent.env" "$SMART_HELPER" /run "/run/$SMART_SERVICE" \
    /etc/systemd "$UNIT_DIR" "$UNIT_DIR/$SMART_SERVICE.timer" "$UNIT_DIR/$SMART_SERVICE.service"
  SMART_ENABLED=1
fi

install -m 0755 "$TMP" "${INSTALL_DIR}/pulse-agent"

# 清掉旧版本留下的自动更新残迹：.bak 是上一版二进制的备份、.badver 是「起不来
# 的版本」标记。新装上的这份是运营者亲手验证过的，残留的备份会让它一启动就被
# 误判成「更新失败」当场回滚，标记则会让它永远等不到本该更新的版本。
rm -f "${INSTALL_DIR}/pulse-agent.bak" "${INSTALL_DIR}/pulse-agent.badver" "${INSTALL_DIR}/pulse-agent.update-status"

# 先建一个 0600 的空文件再写：直接 cat > 会按默认 umask 建出 0644，
# chmod 之前的那一小段时间里，节点密钥对本机其他用户是可读的
( umask 077 && : > "${CONF_DIR}/agent.env" )
chmod 0600 "${CONF_DIR}/agent.env"
cat > "${CONF_DIR}/agent.env" <<ENV
PULSE_SERVER=${SERVER}
PULSE_TOKEN=${TOKEN}
PULSE_NODE_ID=${NODE_ID}
PULSE_NODE_NAME=${NODE_NAME}
PULSE_INSECURE=${INSECURE}
PULSE_DISK=${DISK}
PULSE_IFACE=${IFACE}
PULSE_DOCKER=${DOCKER}
ENV
chmod 0600 "${CONF_DIR}/agent.env"

if ! id -u pulse-agent >/dev/null 2>&1; then
  useradd --system --no-create-home --shell /usr/sbin/nologin pulse-agent 2>/dev/null || true
fi
if ! id -u pulse-agent >/dev/null 2>&1; then
  echo "无法创建 pulse-agent 用户，请先手动创建后重试" >&2
  exit 1
fi

# 自动更新需要 Agent 能在自己的目录里写临时文件并改名覆盖旧二进制。
# 改名要的是目录写权限，所以把目录（连同二进制）交给服务账号。
# 代价：Agent 一旦被攻破，就能改写自己的二进制获得持久化。
# 不想要这个能力的话，删掉下面两行并去掉 unit 里的 ReadWritePaths。
chown -R pulse-agent:pulse-agent "$INSTALL_DIR" 2>/dev/null || chown -R pulse-agent "$INSTALL_DIR" 2>/dev/null || true
chmod 0755 "$INSTALL_DIR"

# 容器上报要能读 /var/run/docker.sock，而那个套接字属于 docker 组。
# 加进这个组等于给了服务账号在本机以 root 起容器的能力 —— 所以默认不做，
# 只有显式 --docker 才加，并且当面说清楚。
# 套接字不用列进 ReadWritePaths：连接 Unix 套接字只看文件权限（docker 组），只读挂载挡不住。
# 列进去反而有害 —— 套接字不在（Docker 卸了、开机时 dockerd 还没建好）时整个单元报
# 226/NAMESPACE 起不来；在的话绑的是旧 inode，Docker 重启重建套接字后就连不上了。
if [ "$DOCKER" = "1" ]; then
  if ! getent group docker >/dev/null 2>&1; then
    echo "这台机器上没有 docker 组，--docker 不会生效（是不是没装 Docker？）" >&2
  elif usermod -aG docker pulse-agent 2>/dev/null; then
    echo "已把 pulse-agent 加进 docker 组：它现在能读容器列表，也能在本机起容器"
  else
    echo "把 pulse-agent 加进 docker 组失败，--docker 不会生效" >&2
  fi
else
  # 之前用 --docker 装过、这次没带：把组员资格一并撤掉。
  # 加组的入口是显式的，撤掉也该跟着显式的「没带 --docker」走，
  # 不能留着一个等于本机 root 的权限没人记得。
  gpasswd -d pulse-agent docker >/dev/null 2>&1 || true
fi

# 部分系统的 useradd 默认把系统账号放在共享组里，快照必须用专属组。
SMART_GROUP=""
if [ "$SMART_ENABLED" = 1 ] && ! getent group pulse-agent >/dev/null && ! groupadd --system pulse-agent; then
  echo "无法创建 pulse-agent 专属组，跳过 SMART 采集" >&2
  SMART_ENABLED=0
fi
if [ "$SMART_ENABLED" = 1 ]; then
  SMART_GROUP="SupplementaryGroups=pulse-agent"

  # 安装脚本可单独通过 curl 运行。root 只执行这份固定脚本，绝不运行
  # /opt/pulse-agent 下能被服务账号替换的文件，也不读取 agent.env。
  helper_tmp="$(mktemp "$CONF_DIR/.collect-smart.XXXXXXXX")"
  cat > "$helper_tmp" <<'COLLECT_SMART'
#!/bin/bash -p
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 027
# 防止物理机镜像迁移到虚拟机后继续读盘，探测工具失效也跳过。
status=0
virt="$(systemd-detect-virt 2>/dev/null)" || status=$?
if [ "$status" != 1 ] || [ "$virt" != none ]; then exit 0; fi

out=/run/pulse-agent-smart
tmp="$out/.sample"
trap 'rm -f "$tmp"' EXIT

sample() {
  local name="$1" status=0 seq="" old
  shift
  # 设备名可能在热插拔后复用。支持 diskseq 的内核按设备实例保存，
  # 序号只用于本机文件名，不读取或上报硬盘序列号。
  if [ -e "/sys/block/$name/diskseq" ]; then
    read -r seq < "/sys/block/$name/diskseq" || return 0
    [[ $seq =~ ^[0-9]+$ ]] || return 0
  fi
  local dest="$out/$name${seq:+.$seq}.json"
  timeout -k 1s 5s smartctl -j -q noserial -H -A "$@" "/dev/$name" > "$tmp" || status=$?
  # smartctl 的退出码是位掩码。低两位表示参数或打开失败（含待机），
  # 124 为 timeout 超时。其余位可能恰好在报告故障，不能按失败丢弃。
  if (( (status & 3) == 0 && status != 124 )) &&
     grep -Eq '"(smart_status|ata_smart_attributes|nvme_smart_health_information_log|temperature|power_on_time|power_cycle_count)"[[:space:]]*:' "$tmp" &&
     [[ $(tail -c 2 "$tmp") == *'}' ]]; then
    mv -f "$tmp" "$dest"
    for old in "$out/$name".[0-9]*.json; do
      if [ -f "$old" ] && [ "$old" != "$dest" ]; then rm -f "$old"; fi
    done
  fi
}

# 与 Agent 一致，跳过小于 1 GiB 的配置盘、已知虚拟盘和分区。
count=0
for disk in /sys/block/nvme* /sys/block/sd*; do
  name=${disk##*/}
  [[ $name =~ ^(sd[a-z]+|nvme[0-9]+n[0-9]+)$ ]] || continue
  [[ -b /dev/$name && ! -L /dev/$name ]] || continue
  read -r removable < "$disk/removable" || continue
  [ "$removable" = 0 ] || continue
  read -r sectors < "$disk/size" || continue
  [[ $sectors =~ ^[0-9]+$ ]] || continue
  (( sectors >= 2097152 )) || continue
  if grep -Eiq 'qemu|vmware|virtual|vbox|msft|xen|amazon elastic block|persistentdisk|google|blockvolume' \
       "$disk/device/vendor" "$disk/device/model" 2>/dev/null; then
    continue
  fi
  (( ++count <= 16 )) || break
  case "$name" in
    sd*) sample "$name" -n standby ;;
    nvme*) sample "$name" ;;
  esac
done
COLLECT_SMART
  chmod 0700 "$helper_tmp"
  mv -f "$helper_tmp" "$SMART_HELPER"

  cat > "$UNIT_DIR/$SMART_SERVICE.service" <<UNIT
[Unit]
Description=Read physical disk SMART for pulse-agent
ConditionVirtualization=no

[Service]
Type=oneshot
User=root
Group=pulse-agent
ExecStart=$SMART_HELPER
TimeoutStartSec=110s
RuntimeDirectory=$SMART_SERVICE
RuntimeDirectoryMode=0750
RuntimeDirectoryPreserve=yes
UMask=0027
LimitFSIZE=128K
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
PrivateNetwork=true
PrivateTmp=true
UNIT
  cat > "$UNIT_DIR/$SMART_SERVICE.timer" <<UNIT
[Unit]
Description=Refresh pulse-agent SMART snapshots every five minutes

[Timer]
OnActiveSec=1s
OnUnitActiveSec=5min
AccuracySec=1s

[Install]
WantedBy=timers.target
UNIT
  chmod 0644 "$UNIT_DIR/$SMART_SERVICE.service" "$UNIT_DIR/$SMART_SERVICE.timer"
else
  remove_smart
fi

cat > "$UNIT_DIR/${SERVICE}.service" <<UNIT
[Unit]
Description=pulse-agent (极简探针)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=pulse-agent
${SMART_GROUP}
EnvironmentFile=${CONF_DIR}/agent.env
ExecStart=${INSTALL_DIR}/pulse-agent
Restart=always
RestartSec=5
# ICMP 只需要 CAP_NET_RAW，不用 root
AmbientCapabilities=CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_RAW
NoNewPrivileges=true
ProtectSystem=strict
# read-only 而不是完全遮蔽：不少机器的数据盘挂在 /home 下，遮死了这些盘
# 会从「硬盘」里消失、statfs 也读不到。只读足够挡住写入。
ProtectHome=read-only
PrivateTmp=true
# 保留显卡设备节点，用设备访问策略限制可读写范围。
PrivateDevices=false
DevicePolicy=closed
DeviceAllow=char-nvidia* rw
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
ProtectClock=true
RestrictSUIDSGID=true
RestrictRealtime=true
LockPersonality=true
# 探测与上报只要 IPv4/IPv6，容器上报再要一个 Unix 套接字
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
ReadOnlyPaths=/
# 自动更新时 Agent 要替换 ${INSTALL_DIR}/pulse-agent，这个目录必须可写
ReadWritePaths=${INSTALL_DIR}

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
if [ "$SMART_ENABLED" = 1 ]; then
  if systemctl enable "$SMART_SERVICE.timer" && systemctl restart "$SMART_SERVICE.timer"; then
    echo "已启用 SMART 采集，每 5 分钟运行一次。查看日志：journalctl -u $SMART_SERVICE.service"
  else
    echo "未能启动 SMART 定时任务，Agent 仍会安装。查看日志：journalctl -u $SMART_SERVICE.timer" >&2
  fi
fi
systemctl enable "$SERVICE" >/dev/null 2>&1 || true
# 必须是 restart 而不是 enable --now：重复执行脚本就是「升级」，
# 服务已经在跑的话 --now 什么都不做，新二进制躺在磁盘上、跑的还是旧进程。
systemctl restart "$SERVICE"
sleep 1
if systemctl is-active --quiet "$SERVICE"; then
  echo "pulse-agent 已启动：节点 ${NODE_ID}（${NODE_NAME}） → ${SERVER}"
  echo "查看日志：journalctl -u ${SERVICE} -f"
else
  echo "pulse-agent 启动失败，查看：journalctl -u ${SERVICE} -n 50" >&2
  exit 1
fi
