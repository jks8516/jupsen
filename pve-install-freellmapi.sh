#!/usr/bin/env bash

# Copyright (c) 2025-2026 jks8516
# License: MIT | https://github.com/jks8516/pve-scripts/raw/main/LICENSE
# Source: https://github.com/jks8516/pve-scripts
# Style: community-scripts.org (https://community-scripts.org) 설치 스크립트 규약
#
# FreeLLMAPI — 가상 LXC 컨테이너에 OpenAI 호환 무료 LLM API 프록시 설치
#   (기본: 네이티브 systemd 직실행, --docker로 컨테이너 이미지 실행 모드)
#
# Usage:
#   bash -c "$(wget -qLO - https://jks8516.github.io/pve-scripts/pve-install-freellmapi.sh?v=$(date +%s%N))"
#
# PVE 호스트에서 실행하면 LXC 컨테이너를 만들고 스스로 컨테이너 안에서 다시 실행된다.
# 컨테이너 안에서 직접 실행해도 된다.
#
# 대화형 설정(기본): whiptail --yesno/--inputbox로 CTID/디스크/코어/RAM/포트를 묻는다
#   (community-scripts ui/menu.func와 동일 규약). --yes로 건너뛰기,
#   환경변수 var_ctid/var_disk/var_cpu/var_ram/var_port로 프리필.

set -e

# PVE 콘솔은 LANG=C 환경으로 나오는 일이 많다 — 그러면 whiptail이 한글을
# <85><8C> 식으로 깨서 출력하므로 UTF-8 로케일을 강제한다 (C.UTF-8 는 Debian에 항상 있음)
case "$(locale charmap 2>/dev/null)" in
    UTF-8) ;;
    *) export LANG=C.UTF-8 LC_ALL=C.UTF-8 ;;
esac


# PVE 9는 nameserver를 IP 스키마(lxc-ip-with-ll-iface)로만 검증해 'host' 값과
# IP가 아닌 항목을 400으로 거부하고(pve-03 실측), 파라미터를 생략하면 호스트
# /etc/resolv.conf를 자동 주입해 같은 오류가 재현될 수 있다. 호스트에서
# 유효한 IPv4 DNS만 골라 명시하고(없으면 게이트웨이, 그것도 없으면 1.1.1.1),
# 그래도 노드가 create 단에서 거부하면 옵션 없이 만들고 pct set으로 반영한다.
CT_NS=$(awk '/^nameserver/ && $2 ~ /^([0-9]{1,3}\.){3}[0-9]{1,3}$/ {
        split($2, o, ".")
        if (o[1] < 256 && o[2] < 256 && o[3] < 256 && o[4] < 256) { print $2; exit }
    }' /etc/resolv.conf 2>/dev/null) || true
if [[ -z "${CT_NS}" ]]; then
    CT_NS=$(ip -4 route show default 2>/dev/null | awk '/^default/ {print $3; exit}') || true
fi
readonly CT_NS="${CT_NS:-1.1.1.1}"

# pve-03 실측: 유효한 IP로도 --nameserver를 create 단계에서 400으로 거부하는
# PVE 노드가 있다. 그런 경우 옵션을 빼고 다시 만들고 생성 후 pct set으로 반영한다.
function run_pct_create() {
    local log="$1"; shift
    local rc=0
    pct create "$@" >"$log" 2>&1 || rc=$?
    [[ $rc -eq 0 ]] && return 0
    grep -qi 'nameserver' "$log" || return "$rc"
    msg_warn "이 PVE 노드가 create의 --nameserver를 거부했습니다. 옵션 없이 만들고 pct set으로 적용합니다"
    local -a args=()
    local -i skip=0
    local a
    for a in "$@"; do
        if (( skip )); then skip=0; continue; fi
        if [[ "$a" == "--nameserver" ]]; then skip=1; continue; fi
        args+=("$a")
    done
    local -i i=0
    local vmid=""
    while (( i < ${#args[@]} )); do
        if [[ "${args[i]}" == "--vmid" ]]; then vmid="${args[i + 1]}"; break; fi
        if [[ "${args[i]}" =~ ^[0-9]+$ ]]; then vmid="${args[i]}"; break; fi
        (( i++ ))
    done
    pct create "${args[@]}" >"$log" 2>&1 || rc=$?
    if [[ $rc -eq 0 && -n "$vmid" ]]; then
        pct set "$vmid" --nameserver "$CT_NS" 2>/dev/null \
            || echo -e "  ${YELLOW}DNS($CT_NS) 적용 실패 — 컨테이너 내부 DNS를 확인하세요${RESET}"
    fi
    return "$rc"
}


readonly SCRIPT_VERSION="2027-01-03.26"

readonly APP_REPO="https://github.com/tashfeenahmed/freellmapi.git"
readonly APP_TARBALL="https://github.com/tashfeenahmed/freellmapi/archive/refs/heads/main.tar.gz"
readonly APP_DIR="/opt/freellmapi"

# ==========================================
# Colors & Messages (community-scripts 방식)
# ==========================================
readonly CLEAR_LINE='\r\033[K'
RED="\e[31m"; GREEN="\e[32m"; YELLOW="\e[33m"; RESET="\e[0m"
SPIN_PID=""

function cleanup_traps() {
    if [[ -n "$SPIN_PID" ]]; then
        kill "$SPIN_PID" 2>/dev/null || true
        wait "$SPIN_PID" 2>/dev/null || true
        SPIN_PID=""
    fi
    # SPIN_PID 에 잡히지 않고 새고 남은 스피너가 있으면 정리
    # (msg_info 가 중복 호출되면 이전 PID 가 덮어써져 고아가 된다)
    local p
    for p in $(jobs -p); do
        kill "$p" 2>/dev/null || true
        wait "$p" 2>/dev/null || true
    done
    echo -ne "$CLEAR_LINE"
}

# community-scripts의 catch_errors 상당: 실패 지점을 알려주고 끝낸다
function catch_errors() {
    local exit_code=$?
    cleanup_traps
    if [[ $exit_code -ne 0 && -z "${ERROR_SHOWN:-}" ]]; then
        echo -e "${RED}✖ Error: 설치 중 오류가 발생했습니다 (종료 코드 $exit_code, 라인 $1)${RESET}"
        echo -e "${YELLOW}  같은 명령을 다시 실행하면 이어서 설치할 수 있습니다.${RESET}"
    fi
    exit $exit_code
}
trap 'catch_errors $LINENO' EXIT

function spinner() {
    local phaser='|/-\' i=0
    while :; do
        printf '\b%s' "${phaser:i++%${#phaser}:1}"
        sleep 0.1
    done
}

function msg_info() {
    # 이미 도는 스피너가 있으면 먼저 죽인다. 안 그러면 PID 가 덮어써져서
    # 설치 종료 후에도 터미널에 계속 빙글빙글 찍히는 고아 프로세스가 된다.
    if [[ -n "$SPIN_PID" ]]; then
        kill "$SPIN_PID" 2>/dev/null || true
        wait "$SPIN_PID" 2>/dev/null || true
        SPIN_PID=""
    fi
    echo -ne "${YELLOW} i $1 ${RESET}"
    (spinner) 2>/dev/null &
    SPIN_PID=$!
}

function msg_ok() {
    if [[ -n "$SPIN_PID" ]]; then
        kill "$SPIN_PID" 2>/dev/null || true
        wait "$SPIN_PID" 2>/dev/null || true
        SPIN_PID=""
    fi
    echo -e "${CLEAR_LINE}${GREEN} ✔ $1 완료${RESET}"
}

function msg_warn() {
    if [[ -n "$SPIN_PID" ]]; then
        kill "$SPIN_PID" 2>/dev/null || true
        wait "$SPIN_PID" 2>/dev/null || true
        SPIN_PID=""
    fi
    echo -e "${CLEAR_LINE}${YELLOW} ⚠ $1${RESET}"
}

function msg_error() {
    ERROR_SHOWN=1
    echo -e "${RED}✖ Error: $1${RESET}"
    exit 1
}

function header_info() {
    cat <<"EOF"
   ____                _____     _  ___  _
  |  _ \ _ __ ___  ___|___ /| _ |__ _/ _ \| |_
  | |_) | '__/ _ \/ __| |_ \| / |/ _` | |_| | __|
  |  __/| | | (_) \__ \___) | |_| | (_| |  _| |_
  |_|   |_|  \___/|___/____/ \__,_|\__,_|\__|__|

  FreeLLMAPI installer for Proxmox VE LXC
EOF
    echo -e "  ${GREEN}v${SCRIPT_VERSION}${RESET}"
    echo ""
}

# ==========================================
# 인자 파싱 (--inside: 컨테이너 내부 재주입용)
# ==========================================
INSIDE=0
CTID=""
ARG_CTID=""
DISK="8"
CORES="2"
RAM="2048"
FLLM_PORT="8080"
FLLM_KEYFILE=""
MODE="${MODE:-native}"   # native = Node 직실행(기본), docker = 공식 컨테이너 이미지
ASK=1

while [[ $# -gt 0 ]]; do
    case "$1" in
        --inside) INSIDE=1; ASK=0 ;;
        --port) FLLM_PORT="$2"; shift ;;
        --keyfile) FLLM_KEYFILE="$2"; shift ;;
        --yes) ASK=0 ;;
        --docker) MODE="docker" ;;
        --native) MODE="native" ;;
        --port=*) FLLM_PORT="${1#*=}" ;;
        --disk=*) DISK="${1#*=}" ;;
        --cores=*) CORES="${1#*=}" ;;
        --ram=*) RAM="${1#*=}" ;;
        *) ARG_CTID="$1" ;;
    esac
    shift
done

# 환경변수 프리필 (community-scripts의 var_cpu/var_disk 규약. CLI 인자가 우선)
CTID="${ARG_CTID:-${var_ctid:-}}"
DISK="${var_disk:-$DISK}"
CORES="${var_cpu:-$CORES}"
RAM="${var_ram:-$RAM}"
FLLM_PORT="${var_port:-$FLLM_PORT}"
case "${MODE,,}" in
    docker | compose) MODE="docker" ;;
    *) MODE="native" ;;
esac

if [[ -n "$CTID" && ! "$CTID" =~ ^[0-9]+$ ]]; then
    msg_error "CTID는 숫자여야 합니다: '$CTID'"
fi

# CT가 클러스터 전체 기준으로 존재하는지 (/etc/pve는 공유되므로 모든 노드에서 보임).
# pct status는 로컬 노드만 보기 때문에 클러스터 환경에선 존재 확인에 쓰면 안 된다.
function ct_exists() {
    [[ -f "/etc/pve/lxc/$1.conf" || -f "/etc/pve/qemu-server/$1.conf" ]]
}

# CT가 속한 노드 이름 (/etc/pve 심링크 실체 경로에서 추출)
function ct_node() {
    basename "$(dirname "$(dirname "$(readlink -f "/etc/pve/lxc/$1.conf")")")"
}

# CT가 이 스크립트로 만든 FreeLLMAPI용인지 확인 (description/mp 마크 또는 설치 흔적)
function is_freellmapi_ct() {
    local conf="/etc/pve/lxc/$1.conf"
    [[ -f "$conf" ]] || return 1
    grep -qi 'freellmapi' "$conf" && return 0
    if [[ "$(ct_node "$1")" == "$(hostname)" ]] && pct status "$1" 2>/dev/null | grep -q running; then
        pct exec "$1" -- test -d /etc/freellmapi 2>/dev/null && return 0
    fi
    return 1
}

# 그 번호부터 비어 있는 다음 CTID 찾기 (클러스터 기준, VM ID도 피함)
function next_free_ctid() {
    local id="$1"
    while ct_exists "$id" || [[ -f "/etc/pve/qemu-server/$id.conf" ]]; do
        id=$((id + 1))
    done
    echo "$id"
}

# 컨테이너 이름은 프로그램 이름 그대로 쓴다. 다른 CT가 그 이름(또는 hostname)을
# 이미 쓰이고 있을 때만 이름-번호로 폴백한다 (PVE는 name 중복을 거부한다)
function ct_name_for() {
    local base="$1" id="$2" f
    for f in /etc/pve/lxc/*.conf; do
        [[ -f "$f" ]] || continue
        [[ "$(basename "$f" .conf)" == "$id" ]] && continue
        if grep -qE "^(name|hostname): ${base}( |$)" "$f"; then
            echo "${base}-${id}"
            return 0
        fi
    done
    echo "$base"
}

# CT 루트 볼륨을 만들 저장소를 자동 고른다.
# 노드마다 저장소 이름이 다를 수 있어(local-lvm/local-zfs 등) 하드코딩하지 않는다.
# 우선순위: LVM-thin > ZFS > dir/nfs > LVM
# 1차로 pvesm(API)을 쓰지만 저장소 하나만 탐색 실패해도 출력이 비어버릴 수 있어,
# 실패하면 정의 파일 /etc/pve/storage.cfg를 직접 파싱해 재시도한다.
function parse_storage_cfg() {
    # "type name" 형식으로 content에 images를 가진 저장소만 출력한다.
    # content 라인이 없으면 타입 기본값(dir/nfs/lvm/lvmthin/zfs는 images 포함, pbs는 제외)을 쓴다.
    awk '
        /^[[:alpha:]]+:/ {
            if (name != "" && has) print type, name
            type = $1; sub(/:$/, "", type); name = $2
            has = (type == "pbs") ? 0 : 1
        }
        /^[[:space:]]+content/ { has = ($0 ~ /(^|[ ,])images([ ,]|$)/) ? 1 : 0 }
        END { if (name != "" && has) print type, name }
    ' /etc/pve/storage.cfg 2>/dev/null
}

# 저장소 정의가 아니라 "실제로 이 노드에서 돌고 있는 CT"의 rootfs를 참고해
# 저장소를 고른다. 그 저장소는 이 노드에서 볼륨 생성이 확실히 가능하다는 뜻이고
# (GUI로 만든 기존 CT들이 모두 거기 있다) pvesm이 망가져도 동작한다.
function store_from_running_cts() {
    local self f node store best count
    self=$(hostname)
    declare -A seen=()
    for f in /etc/pve/lxc/*.conf; do
        [[ -f "$f" ]] || continue
        node=$(sed -n 's/^node: //p' "$f" | head -n1)
        [[ "$node" == "$self" ]] || continue
        store=$(sed -n 's/^rootfs: \(volume=\)\{0,1\}\([A-Za-z0-9._-]\+\):.*/\2/p' "$f" | head -n1)
        [[ -n "$store" ]] || continue
        # 저장소 정의가 아직 살아 있어야 한다
        grep -qE "^[a-z]+: ${store}( |$)" /etc/pve/storage.cfg 2>/dev/null || continue
        seen[$store]=$(( ${seen[$store]:-0} + 1 ))
    done
    best=""; count=0
    for store in "${!seen[@]}"; do
        (( ${seen[$store]} > count )) && { best="$store"; count=${seen[$store]}; }
    done
    [[ -n "$best" ]] && { echo "$best"; return 0; }
    return 1
}

# 저장소 이름만 ROOTFS_STORE에 담는다. pct에는 community-scripts가 쓰는 "저장소:용량GB"
# 축약 형식("--rootfs nas:8")으로 넘긴다. 맨 숫자만 주면 기본 저장소에서 볼륨명을
# 파싱하려 해 dir/nfs에서 오류가 나므로 저장소 접두사를 반드시 붙인다.
function pick_rootfs() {
    local name type dir_fallback="" lvm_fallback=""

    # 0차: 이 노드 기존 CT들이 이미 쓰는 저장소 (가장 확실한 선택)
    ROOTFS_STORE=$(store_from_running_cts 2>/dev/null) || true
    [[ -n "$ROOTFS_STORE" ]] && return 0

    while read -r name type; do
        case "$type" in
            lvmthin | zfs) ROOTFS_STORE="$name"; return 0 ;;
            dir) [[ -z "$dir_fallback" ]] && dir_fallback="$name" ;;
            lvm) [[ -z "$lvm_fallback" ]] && lvm_fallback="$name" ;;
        esac
    done < <(pvesm status -content images 2>/dev/null | awk 'NR>1 && $3 == "active" {print $1, $2}')

    # pvesm이 아무것도 못 돌려줬으면 정의 파일을 직접 읽는다
    while read -r type name; do
        case "$type" in
            lvmthin | zfs) ROOTFS_STORE="$name"; return 0 ;;
            dir | nfs) [[ -z "$dir_fallback" ]] && dir_fallback="$name" ;;
            lvm) [[ -z "$lvm_fallback" ]] && lvm_fallback="$name" ;;
        esac
    done < <(parse_storage_cfg)

    [[ -n "$dir_fallback" ]] && { ROOTFS_STORE="$dir_fallback"; return 0; }
    [[ -n "$lvm_fallback" ]] && { ROOTFS_STORE="$lvm_fallback"; return 0; }
    return 1
}

# ==========================================
# 내부 실행: 컨테이너 안에서 FreeLLMAPI 설치
# ==========================================

# setup_docker 상당: Docker CE 저장소 + compose 플러그인 (--docker 모드용)
function install_docker_ce() {
    msg_info "Docker CE 설치 중"
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] \
https://download.docker.com/linux/debian bookworm stable" \
        >/etc/apt/sources.list.d/docker.list
    apt-get update &>/dev/null
    apt-get install -y docker-ce docker-ce-cli containerd.io \
        docker-compose-plugin docker-buildx-plugin &>/dev/null

    # NFS-backed rootfs에서는 overlay2가 동작하지 않는다 (docker 미지원 backing fs).
    # 그런 저장소(dir/NFS)에 놓인 CT는 vfs 드라이버로 시작한다.
    # /var/lib/docker가 로컬 디스크 바인드 마운트면 overlay2를 쓴다.
    local docker_fs
    docker_fs=$(stat -f -c %T /var/lib/docker 2>/dev/null || stat -f -c %T /)
    if [[ "$docker_fs" == nfs* ]]; then
        msg_info "NFS 볼륨 감지: Docker 저장소 드라이버 vfs로 설정"
        mkdir -p /etc/docker
        printf '{ "storage-driver": "vfs" }\n' >/etc/docker/daemon.json
    elif grep -q '"vfs"' /etc/docker/daemon.json 2>/dev/null; then
        # 이전에 vfs로 설정했던 이력(실패 재시도 등)이 있으면 overlay2로 되돌린다
        msg_info "Docker 저장소 드라이버 overlay2로 복구"
        rm -f /etc/docker/daemon.json
    fi
    systemctl reset-failed docker 2>/dev/null || true
    # systemctl enable의 sysv-sync 잡출력("Synchronizing state...")이
    # msg_info 라인을 오염시키므로 전부 숨긴다.
    if ! systemctl enable --now docker &>/dev/null; then
        msg_info "Docker 시작 실패 — vfs 드라이버로 재시도"
        mkdir -p /etc/docker
        printf '{ "storage-driver": "vfs" }\n' >/etc/docker/daemon.json
        systemctl restart docker &>/dev/null || {
            journalctl -u docker --no-pager | tail -n 20
            msg_error "Docker 서비스 시작 실패 (위 journal 로그 참고)"
        }
    fi
    msg_ok "Docker CE"

    # Docker-in-LXC용 cgroup v2 확인 (community-scripts docker 스크립트와 동일한 요구사항)
    if ! grep -q '^0::/' /proc/self/cgroup 2>/dev/null; then
        msg_error "컨테이너에 cgroup v2가 없습니다. CT 옵션에 nesting=1 (unprivileged) 인지 확인하세요"
    fi
}

# Docker 모드 구동: 공식 이미지 + 명명 볼륨 (데이터는 freellmapi-data:/app/server/data)
function run_docker_app() {
    local key="$1"
    # 이전 설치(네이티브 모드)가 포트를 물고 있으면 먼저 내린다
    systemctl disable --now freellmapi &>/dev/null || true
    rm -f /etc/systemd/system/freellmapi.service
    systemctl daemon-reload 2>/dev/null || true
    msg_info "FreeLLMAPI 컨테이너 시작 중"
    if docker inspect freellmapi &>/dev/null; then
        docker rm -f freellmapi &>/dev/null
    fi
    docker pull ghcr.io/tashfeenahmed/freellmapi:latest &>/dev/null
    docker run -d \
        --name freellmapi \
        --restart unless-stopped \
        -p "${FLLM_PORT}:3001" \
        -v freellmapi-data:/app/server/data \
        -e ENCRYPTION_KEY="$key" \
        -e NODE_ENV=production \
        -e PORT=3001 \
        -e HOST_BIND=0.0.0.0 \
        -e FREELLMAPI_HOST_BIND=0.0.0.0 \
        -e TZ=Asia/Seoul \
        --health-cmd 'node -e "fetch(\"http://127.0.0.1:3001/api/ping\").then((r)=>{if(!r.ok)process.exit(1)}).catch(()=>process.exit(1));"' \
        --health-interval 30s \
        --health-timeout 5s \
        --health-retries 3 \
        ghcr.io/tashfeenahmed/freellmapi:latest &>/dev/null
    msg_ok "컨테이너 시작"

    # cron: 재부팅 후에도 자동 시작되도록 (restart: unless-stopped 보조)
    msg_info "자동 시작 등록 중"
    echo '@reboot root docker start freellmapi' >/etc/cron.d/freellmapi-boot
    chmod 0644 /etc/cron.d/freellmapi-boot
    msg_ok "자동 시작"
}

# 네이티브: Node.js 24 (공식 Dockerfile과 동일 메이저) + 네이티브 모듈 빌드 도구류
function install_native_node() {
    msg_info "Node.js 24 설치 중 (NodeSource)"
    apt-get install -y git python3 make g++ &>/dev/null
    curl -fsSL https://deb.nodesource.com/setup_24.x | bash - &>/dev/null &&
        apt-get install -y nodejs &>/dev/null
    command -v node &>/dev/null ||
        msg_error "Node.js 설치 실패 (deb.nodesource.com 접속을 확인하세요)"
    msg_ok "Node.js $(node -v)"
}

# 클론/추출 전에 앱 코드가 있던 자리만 비운다. 서버 데이터(server/data)는 그 자리에 둔다
function clear_app_dir() {
    [[ -d "$APP_DIR" ]] || { mkdir -p "$APP_DIR"; return 0; }
    mkdir -p "$APP_DIR/server/data"
    find "$APP_DIR" -mindepth 1 -maxdepth 1 ! -name server \
        -exec rm -rf {} + 2>/dev/null || true
    find "$APP_DIR/server" -mindepth 1 -maxdepth 1 ! -name data \
        -exec rm -rf {} + 2>/dev/null || true
}

# FreeLLMAPI 코드 배치: 없으면 클론, 이미 있으면 갱신 (재실행 = 업데이트).
# apt는 되는데 github.com의 git 통신만 실패하는 노드가 있어 tarball을 폴백으로 둔다.
function fetch_app_code() {
    msg_info "FreeLLMAPI 코드 받는 중"
    local clone_log="/tmp/freellmapi-clone.log"
    if [[ -d "$APP_DIR/.git" ]]; then
        git -C "$APP_DIR" pull --ff-only >"$clone_log" 2>&1 ||
            msg_warn "git pull 실패 — 현재 버전으로 계속합니다 ($(tail -n1 "$clone_log" 2>/dev/null))"
        msg_ok "FreeLLMAPI 코드 갱신 (git pull)"
    elif [[ -f "$APP_DIR/.tarball-install" ]]; then
        curl -fsSL --retry 3 --connect-timeout 10 "$APP_TARBALL" \
            | tar xz --strip-components=1 -C "$APP_DIR" 2>/dev/null ||
            msg_warn "tarball 갱신 실패 — 현재 버전으로 계속합니다"
        msg_ok "FreeLLMAPI 코드 갱신 (tarball)"
    else
        local cloned=0 try
        for try in 1 2 3; do
            clear_app_dir
            if GIT_TERMINAL_PROMPT=0 git clone --depth 1 "$APP_REPO" "$APP_DIR" \
                    >"$clone_log" 2>&1; then
                cloned=1
                break
            fi
            sleep 3
        done
        if [[ $cloned -eq 1 ]]; then
            msg_ok "FreeLLMAPI 클론"
        else
            msg_warn "git clone 실패 — tarball로 재시도: $(tail -n1 "$clone_log" 2>/dev/null)"
            clear_app_dir
            if curl -fsSL --retry 3 --connect-timeout 10 "$APP_TARBALL" \
                    | tar xz --strip-components=1 -C "$APP_DIR"; then
                touch "$APP_DIR/.tarball-install"
                msg_ok "FreeLLMAPI 코드 수신 (tarball)"
            else
                msg_error "FreeLLMAPI 코드를 받지 못했습니다 (git/tarball 모두 실패). 컨테이너에서 github.com 접속을 확인하세요"
            fi
        fi
    fi
}

# 네이티브 실행 환경: npm 빌드 + 환경파일 + systemd 유닛 (docker의 restart 정책 상당)
function run_native_app() {
    local key="$1"
    msg_info "의존성 설치 + 빌드 중 (npm ci · npm run build, 첫 설치는 몇 분 걸림)"
    local build_log="/tmp/freellmapi-build.log"
    npm --prefix "$APP_DIR" ci --no-audit --no-fund >"$build_log" 2>&1 || {
        tail -n 20 "$build_log"
        msg_error "npm ci 실패 (위 로그 참고)"
    }
    npm --prefix "$APP_DIR" run build >>"$build_log" 2>&1 || {
        tail -n 20 "$build_log"
        msg_error "npm run build 실패 (위 로그 참고)"
    }
    msg_ok "빌드 완료"

    # 환경파일: PORT를 직접 바인딩(매핑 없음). 키는 Docker 버전과 같은 apikey 사용
    install -d -m 700 /etc/freellmapi
    cat >/etc/freellmapi/native.env <<EOF
NODE_ENV=production
PORT=$FLLM_PORT
HOST_BIND=0.0.0.0
FREELLMAPI_HOST_BIND=0.0.0.0
TZ=Asia/Seoul
FREELLMAPI_INSTALL_METHOD=native
ENCRYPTION_KEY=$key
EOF
    chmod 600 /etc/freellmapi/native.env
    mkdir -p "$APP_DIR/server/data"

    # 이전 설치(Docker 모드)가 남아 있으면 포트를 물려주고 내린다
    docker rm -f freellmapi &>/dev/null || true
    rm -f /etc/cron.d/freellmapi-boot

    cat >/etc/systemd/system/freellmapi.service <<'EOF'
[Unit]
Description=FreeLLMAPI - OpenAI compatible free LLM API proxy
After=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/freellmapi
EnvironmentFile=/etc/freellmapi/native.env
ExecStart=/usr/bin/node server/dist/index.js
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload

    msg_info "FreeLLMAPI 서비스 시작 중"
    # 재실행(업데이트)이면 이미 떠 있는 서비스라도 재시작해야 새 빌드가 반영된다
    if ! systemctl restart freellmapi &>/dev/null; then
        journalctl -u freellmapi --no-pager | tail -n 20
        msg_error "FreeLLMAPI 서비스 시작 실패 (위 journal 로그 참고)"
    fi
    systemctl enable freellmapi &>/dev/null || true
    msg_ok "FreeLLMAPI 서비스 시작 (systemd)"
}

run_inside() {
    # 배너는 진입점에서만 출력한다 (호스트 → pct exec 재주입 시 두 번 찍히지 않게)

    # setting_up_container / network_check 상당
    if ! command -v apt-get &>/dev/null; then
        msg_error "Debian 계열(LXC) 컨테이너 안에서만 설치할 수 있습니다"
    fi
    if ! ping -c1 -W3 deb.debian.org &>/dev/null; then
        msg_error "인터넷 연결이 없습니다 (deb.debian.org ping 실패)"
    fi

    # update_os 상당
    msg_info "패키지 목록 갱신 중"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update &>/dev/null
    apt-get dist-upgrade -y -o Dpkg::Options::="--force-confold" &>/dev/null
    msg_ok "시스템 갱신"

    msg_info "필수 패키지 설치 중"
    apt-get install -y ca-certificates curl gnupg cron openssl iputils-ping &>/dev/null
    msg_ok "필수 패키지"

    # 암호화 키 파일 (ENCRYPTION_KEY): 이미 있으면 재사용, 없으면 새로 생성
    msg_info "암호화 키 준비 중"
    local key=""
    if [[ -n "$FLLM_KEYFILE" && -s "$FLLM_KEYFILE" ]]; then
        key=$(head -c 64 "$FLLM_KEYFILE")
        msg_ok "기존 암호화 키 재사용 ($(basename "$FLLM_KEYFILE"))"
    elif [[ -f /etc/freellmapi/apikey && -s /etc/freellmapi/apikey ]]; then
        key=$(head -c 64 /etc/freellmapi/apikey)
        msg_ok "기존 암호화 키 재사용 (/etc/freellmapi/apikey)"
    else
        key=$(openssl rand -hex 32)
        install -d -m 700 /etc/freellmapi
        echo -n "$key" >/etc/freellmapi/apikey
        chmod 600 /etc/freellmapi/apikey
        msg_ok "새 암호화 키 생성"
    fi

    # 모드 분기: native = Node 직실행(systemd), docker = 공식 이미지 컨테이너
    local app_log_cmd=""
    if [[ "$MODE" == "docker" ]]; then
        install_docker_ce
        run_docker_app "$key"
        app_log_cmd="docker logs -f freellmapi"
    else
        install_native_node
        fetch_app_code
        run_native_app "$key"
        app_log_cmd="journalctl -u freellmapi -f"
    fi

    # 헬스체크: /api/ping 은 인증이 없다 (60초 대기)
    msg_info "헬스체크 대기 중"
    local ok=0
    for _ in $(seq 1 30); do
        if curl -fsS -m 3 "http://127.0.0.1:${FLLM_PORT}/api/ping" &>/dev/null; then
            ok=1
            break
        fi
        sleep 2
    done
    if [[ $ok -eq 1 ]]; then
        msg_ok "헬스체크 통과 (/api/ping)"
    else
        if [[ "$MODE" == "docker" ]]; then
            echo -e "${CYAN}--- docker ps / 로그 마지막 20행 ---${RESET}"
            docker ps -a --filter name=freellmapi 2>&1 | head -n 5
            docker logs --tail 20 freellmapi 2>&1 | tail -n 20
        else
            echo -e "${CYAN}--- systemd freellmapi 상태 / 로그 마지막 20행 ---${RESET}"
            systemctl status freellmapi --no-pager 2>&1 | head -n 12
            journalctl -u freellmapi --no-pager -n 20
        fi
        msg_error "FreeLLMAPI가 응답하지 않습니다 (위 로그 참고)"
    fi

    # 최초 접속 설정 코드: 서버가 부팅 시 "First-run setup code: <code>" 형태로
    # 로그에 찍는다 (매 부팅 새로 생성, 계정 생성 후 소멸). 대소문자 무관 파싱.
    local setup_code=""
    if [[ $ok -eq 1 ]]; then
        for _ in $(seq 1 10); do
            if [[ "$MODE" == "docker" ]]; then
                setup_code=$(docker logs freellmapi 2>&1 | grep -i 'first-run setup code' | tail -n 1 |
                    sed -E 's/.*[Cc][Oo][Dd][Ee]:[[:space:]]*//; s/[[:space:]]*$//')
            else
                setup_code=$(journalctl -u freellmapi --no-pager 2>/dev/null |
                    grep -i 'first-run setup code' | tail -n 1 |
                    sed -E 's/.*[Cc][Oo][Dd][Ee]:[[:space:]]*//; s/[[:space:]]*$//')
            fi
            [[ -n "$setup_code" ]] && break
            sleep 2
        done
    fi

    # motd 상당: 접속 정보 요약
    local ip
    ip=$(hostname -I | awk '{print $1}')
    echo ""
    echo -e "${GREEN}══════════════════════════════════════════════════${RESET}"
    echo -e "${GREEN}  ✔ FreeLLMAPI 설치 완료 ($([[ $MODE == docker ]] && echo "Docker" || echo "네이티브"))${RESET}"
    echo -e "${GREEN}══════════════════════════════════════════════════${RESET}"
    echo -e "  ${YELLOW}대시보드:${RESET}  http://${ip}:${FLLM_PORT}"
    echo -e "  ${YELLOW}Base URL :${RESET}  http://${ip}:${FLLM_PORT}/v1"
    if [[ -n "$setup_code" ]]; then
        echo -e "  ${YELLOW}설정 코드:${RESET}  ${setup_code} ${CYAN}(최초 접속 1회용)${RESET}"
    else
        echo -e "  ${CYAN}설정 코드가 필요하면: ${app_log_cmd} | grep -i code${RESET}"
    fi
    echo ""
    echo -e "  ${CYAN}최초 접속 시 계정을 만들고 Keys 페이지에서 통합 API 키를 발급받으세요.${RESET}"
    echo -e "  ${CYAN}그 키로 테스트: curl http://${ip}:${FLLM_PORT}/v1/models -H 'Authorization: Bearer <키>'${RESET}"
    echo -e "  ${YELLOW}로그:${RESET}   ${app_log_cmd}"
    echo ""
}

# ==========================================
# 호스트 실행: LXC 생성 후 내부로 재주입
# ==========================================

# 대화형 설정 폼. community-scripts는 ui/menu.func 전체가 whiptail 기반이고
# (PVE/Debian에 기본 설치), whiptail이 없는 배포판은 평문 질문으로 대체한다.
# dialog는 대안 프론트엔드, 둘 다 없어도 질문 자체는 건너뛰지 않는다.
function ask_field() {
    local prompt="$1" varname="$2" ans
    printf '  %s [%s]: ' "$prompt" "${!varname}"
    IFS= read -r ans </dev/tty || true
    if [[ -n "$ans" ]]; then
        printf -v "$varname" '%s' "$ans"
    fi
}

# whiptail/dialog 순차 입력 질문. community-scripts ui/menu.func의 공식
# 캐프처 패턴(3>&1 1>&2 2>&3)을 그대로 쓴다: 입력값은 fd1로 받고,
# 그리기는 /dev/tty, 에러·usage는 터미널에 그대로 보인다.
function ask_field_ui() {
    local ui="$1" prompt="$2" varname="$3" cur ans
    cur="${!varname}"
    if ! ans=$("$ui" --backtitle "FreeLLMAPI Installer v${SCRIPT_VERSION}" \
        --title " FreeLLMAPI Setup " --inputbox "$prompt" 10 60 "$cur" 3>&1 1>&2 2>&3); then
        echo "취소되었습니다."
        exit 0
    fi
    if [[ -n "$ans" ]]; then
        printf -v "$varname" '%s' "$ans"
    fi
}

function ask_settings() {
    [[ "$ASK" -eq 1 && -t 1 ]] || return 0

    local ui=""
    command -v whiptail &>/dev/null && ui="whiptail"
    if [[ -z "$ui" ]] && command -v dialog &>/dev/null; then ui="dialog"; fi

    if [[ -n "$ui" ]]; then
        # whiptail(newt)은 로케일이 UTF-8이 아니면 한글을 <XX>로 렌더한다.
        # 이 때문에 community-scripts도 다이얼로그 문구를 전부 영어로 쓴다.
        # 콘솔 출력(msg_info 등)은 셸이 직접 출력하므로 한글을 유지한다.
        if ! "$ui" --backtitle "FreeLLMAPI Installer v${SCRIPT_VERSION}" \
            --title " FreeLLMAPI Setup " \
            --yesno "Do you wish to set the container settings manually?\n\nSelect No to install with defaults." 10 60; then
            return 0
        fi
        ask_field_ui "$ui" "LXC Container ID\n(enter an existing CTID to re-apply settings to it)" CTID
        ask_field_ui "$ui" "rootfs disk size (GB)" DISK
        ask_field_ui "$ui" "CPU cores" CORES
        ask_field_ui "$ui" "RAM (MB)" RAM
        ask_field_ui "$ui" "FreeLLMAPI API port" FLLM_PORT
    else
        echo ""
        msg_info "whiptail/dialog이 없어 텍스트로 설정을 묻습니다 (Enter만 누르면 기본값)"
        ask_field "CTID" CTID
        ask_field "디스크 GB" DISK
        ask_field "CPU 코어" CORES
        ask_field "RAM MB" RAM
        ask_field "API 포트" FLLM_PORT
    fi

    # 질문에서 CTID를 비우면 다시 다음 빈 번호로
    if [[ -z "$CTID" ]]; then
        CTID=$(pvesh get /cluster/nextid 2>/dev/null || echo "201")
        [[ "$CTID" =~ ^[0-9]+$ ]] || CTID="201"
    fi

    local v
    for v in "$DISK" "$CORES" "$RAM" "$FLLM_PORT"; do
        [[ "$v" =~ ^[0-9]+$ ]] || msg_error "숫자를 입력해야 합니다: '$v'"
    done
}

run_host() {
    header_info

    if ! command -v pvesh &>/dev/null; then
        # 컨테이너 안에서 직접 실행된 경우
        run_inside
        exit 0
    fi

    # 기본 CTID는 클러스터 전 기준 다음 빈 번호 (community-scripts와 동일).
    # pvesh는 공유되는 /etc/pve를 보므로 다른 노드의 CT/VM까지 피한다.
    if [[ -z "$CTID" ]]; then
        CTID=$(pvesh get /cluster/nextid 2>/dev/null || echo "201")
        [[ "$CTID" =~ ^[0-9]+$ ]] || CTID="201"
    fi

    ask_settings

    # 그 번호가 다른 용도의 컨테이너면 다음 빈 번호를 쓴다 (community-scripts 규약:
    # "already in use. Using next available ID"). 이 스크립트로 만든 CT면
    # 재실행으로 보고 그대로 재사용한다.
    if ct_exists "$CTID" && ! is_freellmapi_ct "$CTID"; then
        local new_id
        new_id=$(next_free_ctid "$((CTID + 1))")
        msg_warn "CT $CTID 은(는) 이미 사용 중입니다. 빈 번호 ${new_id} 을(를) 사용합니다"
        CTID="$new_id"
    fi

    # 재사용하는 컨테이너는 이 노드에 있어야 한다 (pct exec/pct start는 로컬 실행)
    if ct_exists "$CTID" && [[ "$(ct_node "$CTID")" != "$(hostname)" ]]; then
        msg_error "CT $CTID 은 $(ct_node "$CTID") 노드의 컨테이너입니다. 그 노드에서 스크립트를 실행하세요"
    fi

    echo ""
    echo "  CTID: $CTID | 디스크: ${DISK}GB | CPU: $CORES | RAM: ${RAM}MB | 포트: $FLLM_PORT | 모드: $([[ $MODE == docker ]] && echo "Docker" || echo "네이티브") (v$SCRIPT_VERSION)"
    echo ""

    # --- LXC 생성 (없을 때만) ---
    if ! ct_exists "$CTID"; then
        msg_info "LXC 컨테이너 생성 중 (CT $CTID)"

        # Debian 12 표준 템플릿: 이미 캐시에 있으면 재사용, 없으면 받는 목록에서
        # debian-12-standard만 고른다 (turnkey 등 변형 템플릿 오선택 방지).
        local template
        template=$(ls -1 /var/lib/vz/template/cache/debian-12-standard_*.tar.* 2>/dev/null | tail -n1)
        template="${template#/var/lib/vz/template/cache/}"
        if [[ -z "$template" ]]; then
            msg_info "Debian 12 템플릿 다운로드 중"
            template=$(pveam available 2>/dev/null | awk '$2 ~ /^debian-12-standard/ {print $2}' | tail -n1)
            if [[ -z "$template" ]]; then
                # 목록 인덱스가 없으면 한 번 갱신 후 재시도
                pveam update >/dev/null 2>&1 || true
                template=$(pveam available 2>/dev/null | awk '$2 ~ /^debian-12-standard/ {print $2}' | tail -n1)
            fi
            [[ -n "$template" ]] || msg_error "Debian 12 템플릿 목록을 받지 못했습니다. 'pveam update' 후 다시 실행하세요"
            pveam download local "$template" >/dev/null 2>&1 \
                || msg_error "템플릿 다운로드 실패: $template (수동: pveam download local $template)"
        fi

        # 루트 볼륨 저장소 자동 선택 (local-lvm 하드코딩 시 없는 노드에서 255로 실패)
        ROOTFS_STORE=""
        pick_rootfs || {
            echo -e "${CYAN}--- pvesm status 실제 출력 ---${RESET}"
            pvesm status 2>&1 | head -n 8
            echo -e "${CYAN}--- /etc/pve/storage.cfg 저장소 정의 ---${RESET}"
            grep -E '^[a-z]+: ' /etc/pve/storage.cfg 2>/dev/null || echo "(/etc/pve/storage.cfg 없음)"
            msg_error "CT 볼륨을 만들 저장소(content=images)가 없습니다. 위 출력 참고 후 GUI 저장소를 확인하세요"
        }
        msg_info "루트 볼륨 저장소: ${ROOTFS_STORE} (${DISK}GB)"

        # pct create는 호출자 umask로 템플릿을 추출한다. umask가 까다로운(027) 셸에서
        # 실행하면 컨테이너 /etc가 750이 되어 컨테이너 내부 apt가 깨진다.
        # 호출 동안만 022로 되돌린다 (community-scripts의 _pct_create와 동일).
        # rootfs는 community-scripts가 수천 대의 노드(dir/nfs 포함)에서 써 온
        # "저장소:용량" 축약 형식. 맨 용량만 주면 볼륨명 파싱 오류가 난다(v.10 실패 원인).
        local create_log="/tmp/freellmapi-create-$$.log"
        local prev rc
        prev=$(umask)

        rc=0
        umask 022
        CT_NAME=$(ct_name_for freellmapi "$CTID")
        run_pct_create "$create_log" "$CTID" "local:vztmpl/${template}" \
            --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$RAM" --swap 512 \
            --name "$CT_NAME" --hostname "$CT_NAME" \
            --rootfs "${ROOTFS_STORE}:${DISK}" \
            --net0 name=eth0,bridge=vmbr0,ip=dhcp --nameserver "$CT_NS" \
            --description "FreeLLMAPI - OpenAI 호환 무료 LLM API 프록시" --onboot 1 \
            >"$create_log" 2>&1 || rc=$?
        umask "$prev"
        if [[ $rc -ne 0 ]]; then
            if grep -qiE 'already exists|already in use' "$create_log"; then
                # 생성하는 사이에 다른 프로세스가 번호를 채운 경우(TOCTOU) → 빈 번호로 1회 재시도
                local old_ctid="$CTID"
                CTID=$(next_free_ctid "$((CTID + 1))")
                msg_warn "CT $old_ctid 를 다른 프로세스가 선점했습니다. CT $CTID 으로 재시도"
                umask 022
                rc=0
                CT_NAME=$(ct_name_for freellmapi "$CTID")
                run_pct_create "$create_log" "$CTID" "local:vztmpl/${template}" \
                    --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$RAM" --swap 512 \
                    --name "$CT_NAME" --hostname "$CT_NAME" \
                    --rootfs "${ROOTFS_STORE}:${DISK}" \
                    --net0 name=eth0,bridge=vmbr0,ip=dhcp --nameserver "$CT_NS" \
                    --description "FreeLLMAPI - OpenAI 호환 무료 LLM API 프록시" --onboot 1 \
                    >"$create_log" 2>&1 || rc=$?
                umask "$prev"
                [[ $rc -ne 0 ]] && {
                    echo ""
                    cat "$create_log"
                    msg_error "컨테이너 생성 실패 (CT $CTID)"
                }
            else
                echo ""
                cat "$create_log"
                msg_error "LXC 컨테이너 생성 실패 (CT $CTID, pct 종료 코드 $rc)"
            fi
        fi
        rm -f "$create_log"
        msg_ok "LXC 컨테이너 생성"
    else
        echo -e "  ${YELLOW}이미 컨테이너 CT $CTID 가 존재합니다. 설정을 적용합니다.${RESET}"
    fi

    # 리소스 설정 재적용 (생성된 컨테이너에도). 이름이 바뀌지 않은 기존 CT도 여기서 바꾼다
    msg_info "리소스 설정 적용 중"
    CT_NAME=$(ct_name_for freellmapi "$CTID")
    pct set "$CTID" --cores "$CORES" --memory "$RAM" --onboot 1 \
        --name "$CT_NAME" --hostname "$CT_NAME" \
        --description "FreeLLMAPI - OpenAI 호환 무료 LLM API 프록시" 2>/dev/null || true

    # Docker 데이터용 바인드 마운트: /var/lib/docker를 로컬 디스크 디렉터리로 덮는다.
    # 비특권 CT는 호스트 root(uid 0) 소유 디렉터리에 접근할 수 없어(dockerd가
    # "chmod /var/lib/docker: operation not permitted"로 죽는다) CT에 대응하는
    # 호스트 uid로 chown하고 acl=1을 준다 (community-scripts와 동일 방식).
    # 네이티브 모드는 Docker를 쓰지 않으므로 바인드를 걸지 않고, 기존 것이 있으면 걷는다.
    local mp_changed=0 mp_line="" mp_slot="" mp_dir="/var/lib/vz/freellmapi-${CTID}"
    mp_line=$(pct config "$CTID" | grep 'mp=/var/lib/docker' | head -n1 || true)
    if [[ "$MODE" == "native" && -n "$mp_line" ]]; then
        mp_slot="${mp_line%%:*}"
        msg_info "네이티브 모드: 기존 Docker 바인드(${mp_slot}) 제거 중"
        pct set "$CTID" --delete "$mp_slot" 2>/dev/null || true
        mp_line=""
        mp_changed=1
    fi
    if [[ "$MODE" == "docker" ]] && [[ $mp_line != *acl=1* ]]; then
        if [[ $mp_line =~ ^(mp[0-9]):[[:space:]]*(.+),mp=/var/lib/docker ]]; then
            mp_slot="${BASH_REMATCH[1]}"
            mp_dir="${BASH_REMATCH[2]}"
        else
            local s
            for s in 0 1 2 3 4 5 6 7 8 9; do
                pct get "$CTID" "mp${s}" &>/dev/null || { mp_slot="mp${s}"; break; }
            done
        fi
        if [[ -n "$mp_slot" ]]; then
            mkdir -p "$mp_dir"
            local map_uid
            map_uid=$(pct config "$CTID" | awk '/^lxc.idmap: u 0 /{print $4; exit}')
            map_uid=${map_uid:-100000}
            chown "$map_uid:$map_uid" "$mp_dir" 2>/dev/null || true
            pct set "$CTID" --"$mp_slot" "${mp_dir},mp=/var/lib/docker,acl=1,backup=0" || true
            mp_changed=1
        else
            msg_warn "빈 마운트 슬롯이 없어 /var/lib/docker를 별도 저장소에 붙이지 못합니다"
        fi
    fi
    msg_ok "리소스 설정"

    msg_info "컨테이너 시작 중"
    if pct status "$CTID" | grep -q running; then
        # 실행 중에 마운트를 추가/수정하면 재시작해야 컨테이너 안에 걸린다
        if [[ $mp_changed -eq 1 ]]; then
            msg_info "마운트 적용을 위해 컨테이너를 재시작합니다"
            pct restart "$CTID"
        fi
    else
        pct start "$CTID"
    fi
    # 네트워크 대기
    for _ in $(seq 1 30); do
        if pct exec "$CTID" -- ping -c1 -W2 deb.debian.org &>/dev/null; then
            break
        fi
        sleep 1
    done
    msg_ok "컨테이너 실행 중"

    # 기존 API 키가 있으면 그대로 재사용 (openclaw 설정 유지)
    local keyfile=""
    keyfile=$(pct exec "$CTID" -- bash -c 'test -s /etc/freellmapi/apikey && echo /etc/freellmapi/apikey' 2>/dev/null || true)

    # 스스로 컨테이너 안에서 다시 실행
    echo ""
    echo -e "  ${YELLOW}설치를 컨테이너 안에서 계속합니다...${RESET}"
    echo ""
    # bash -c "$(wget ...)" 로 실행된 경우 $0 이 파일이 아니므로 원본 URL에서 받아온다.
    # 스크립트가 깨진 채로 재다운로드되면(캐시/전처리) pct exec 안에서 의미불명
    # 라인 에러가 나므로, 여기서 직접 실행 가능한지까지 검사한다.
    local self=""
    if [[ -f "$0" ]]; then
        self="$0"
    else
        self="/tmp/freellmapi-self.$$"
        local urls=(
            "${SCRIPT_URL:-}"
            "https://raw.githubusercontent.com/jks8516/pve-scripts/main/pve-install-freellmapi.sh?v=$(date +%s%N)"
            "https://jks8516.github.io/pve-scripts/pve-install-freellmapi.sh?v=$(date +%s%N)"
            "https://jks8516.github.io/jupsen/pve-install-freellmapi.sh?v=$(date +%s%N)"   # 리네임 이전 구 이름 폴백
        )
        local u
        for u in "${urls[@]}"; do
            [[ -z "$u" ]] && continue
            if wget -qO "$self" "$u" && LC_ALL=C grep -q "SCRIPT_VERSION=" "$self" \
                && ! LC_ALL=C grep -q $'\r' "$self" && bash -n "$self" 2>/dev/null; then
                break
            fi
            msg_warn "재다운로드한 스크립트가 온전하지 않습니다: $u (다음 소스 시도)"
            rm -f "$self"
        done
        [[ -f "$self" ]] || msg_error "스크립트 재다운로드 실패 (pct exec 주입용)"
    fi
    local inject=(--inside --port "$FLLM_PORT")
    if [[ "$MODE" == "docker" ]]; then
        inject+=(--docker)
    fi
    if [[ -n "$keyfile" ]]; then
        inject+=(--keyfile "$keyfile")
    fi
    local rc=0
    pct exec "$CTID" -- bash -s -- "${inject[@]}" <"$self" || rc=$?
    if [[ $rc -eq 0 ]]; then
        echo ""
        echo -e "${GREEN}✔ 설치 절차 종료 (CT ${CTID})${RESET}"
    fi
    return $rc
}

# ==========================================
# 진입점
# ==========================================
if [[ $INSIDE -eq 1 ]]; then
    # 호스트에서 재주입된 실행: 배너는 호스트 단계에서 이미 출력됨
    run_inside
elif command -v pvesh &>/dev/null; then
    run_host
else
    # 컨테이너 안에서 직접 실행 (wget | bash)
    header_info
    run_inside
fi
