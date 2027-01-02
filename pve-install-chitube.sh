#!/usr/bin/env bash

# Copyright (c) 2026-2027 jks8516
# License: MIT | https://github.com/jks8516/pve-scripts/raw/main/LICENSE
# Source: https://github.com/jks8516/pve-scripts
# Style: community-scripts.org (https://community-scripts.org) 설치 스크립트 규약
#
# ChiTube(치튜브) — 유튜브·치지직 자동 다운로더/녹화기를 LXC에 설치 (기본: 네이티브
#   systemd 직실행, --docker로 공식 Docker Compose 모드)
#   앱: https://github.com/aodrha03/chitube
#
# Usage:
#   bash -c "$(wget -qLO - https://jks8516.github.io/pve-scripts/pve-install-chitube.sh?v=$(date +%s%N))"
#
# PVE 호스트에서 실행하면 LXC 컨테이너를 만들고 스스로 컨테이너 안에서 다시 실행된다.
# 컨테이너 안에서 직접 실행해도 된다.
#
# 대화형 설정: whiptail --yesno/--inputbox로 CTID/디스크/코어/RAM/포트를 묻는다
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


readonly SCRIPT_VERSION="2027-01-03.8"
readonly APP_DIR="/opt/chitube"
readonly APP_REPO="https://github.com/aodrha03/chitube.git"
readonly APP_TARBALL="https://github.com/aodrha03/chitube/archive/refs/heads/main.tar.gz"

# ==========================================
# Colors & Messages (community-scripts 방식)
# ==========================================
readonly CLEAR_LINE='\r\033[K'
RED="\e[31m"; GREEN="\e[32m"; YELLOW="\e[33m"; CYAN="\e[36m"; RESET="\e[0m"
SPIN_PID=""

function cleanup_traps() {
    if [[ -n "$SPIN_PID" ]]; then
        kill "$SPIN_PID" 2>/dev/null || true
        wait "$SPIN_PID" 2>/dev/null || true
        SPIN_PID=""
    fi
    # SPIN_PID 에 잡히지 않고 새고 남은 스피너가 있으면 정리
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

function stop_spinner() {
    if [[ -n "$SPIN_PID" ]]; then
        kill "$SPIN_PID" 2>/dev/null || true
        wait "$SPIN_PID" 2>/dev/null || true
        SPIN_PID=""
    fi
}

function msg_info() {
    # 이미 도는 스피너가 있으면 먼저 죽인다 (고아 스피너 방지)
    stop_spinner
    echo -ne "${YELLOW} i $1 ${RESET}"
    (spinner) 2>/dev/null &
    SPIN_PID=$!
}

function msg_ok() {
    stop_spinner
    echo -e "${CLEAR_LINE}${GREEN} ✔ $1 완료${RESET}"
}

function msg_warn() {
    stop_spinner
    echo -e "${CLEAR_LINE}${YELLOW} ⚠ $1${RESET}"
}

function msg_error() {
    ERROR_SHOWN=1
    stop_spinner
    echo -e "${RED}✖ Error: $1${RESET}"
    exit 1
}

function header_info() {
    cat <<"EOF"
   ____ _     ___ _____     _
  / ___| |   |_ _|_   _|  _| |_
  \___ \ |    | |  | |   |_   _|
   ___) | |___| |  | |     |_|
  |____/|_____|___| |_|     |_|
EOF
    echo -e "  ${GREEN}ChiTube installer for Proxmox VE LXC${RESET}"
    echo -e "  ${GREEN}v${SCRIPT_VERSION}${RESET}"
    echo ""
}

# ==========================================
# 인자 파싱 (--inside: 컨테이너 내부 재주입용)
# ==========================================
INSIDE=0
CTID=""
ARG_CTID=""
DISK="24"          # 네이티브 설치: Python 의존성 + apt 패키지 + 받은 영상(config/downloads) 고려
CORES="2"
RAM="2048"
CHITUBE_PORT="8945"
CHITUBE_PASSWORD="${CHITUBE_PASSWORD:-}"
MODE="${MODE:-native}"   # native = systemd 직실행(기본), docker = 공식 Docker Compose
ASK=1

while [[ $# -gt 0 ]]; do
    case "$1" in
        --inside) INSIDE=1; ASK=0 ;;
        --port) CHITUBE_PORT="$2"; shift ;;
        --yes) ASK=0 ;;
        --docker) MODE="docker" ;;
        --native) MODE="native" ;;
        --port=*) CHITUBE_PORT="${1#*=}" ;;
        --disk=*) DISK="${1#*=}" ;;
        --cores=*) CORES="${1#*=}" ;;
        --ram=*) RAM="${1#*=}" ;;
        *) ARG_CTID="$1" ;;
    esac
    shift
done

# 환경변수 프리필 (community-scripts의 var_cpu/var_disk 규약 + 이 저장소식 별칭.
# CLI 인자가 우선)
CTID="${ARG_CTID:-${var_ctid:-${CTID:-}}}"
DISK="${var_disk:-${CT_DISK:-$DISK}}"
CORES="${var_cpu:-${CT_CORES:-$CORES}}"
RAM="${var_ram:-${CT_MEMORY:-$RAM}}"
CHITUBE_PORT="${var_port:-${CHITUBE_PORT:-$CHITUBE_PORT}}"
case "${MODE,,}" in
    docker | compose) MODE="docker" ;;
    *) MODE="native" ;;
esac

if [[ -n "$CTID" && ! "$CTID" =~ ^[0-9]+$ ]]; then
    msg_error "CTID는 숫자여야 합니다: '$CTID'"
fi

# CT가 클러스터 전체 기준으로 존재하는지 (/etc/pve는 공유되므로 모든 노드에서 보임)
function ct_exists() {
    [[ -f "/etc/pve/lxc/$1.conf" || -f "/etc/pve/qemu-server/$1.conf" ]]
}

# CT가 속한 노드 이름 (/etc/pve 심링크 실체 경로에서 추출)
function ct_node() {
    basename "$(dirname "$(dirname "$(readlink -f "/etc/pve/lxc/$1.conf")")")"
}

# CT가 이 스크립트로 만든 ChiTube용인지 확인 (description 마크 또는 설치 흔적)
function is_chitube_ct() {
    local conf="/etc/pve/lxc/$1.conf"
    [[ -f "$conf" ]] || return 1
    grep -qi 'chitube' "$conf" && return 0
    if [[ "$(ct_node "$1")" == "$(hostname)" ]] && pct status "$1" 2>/dev/null | grep -q running; then
        pct exec "$1" -- test -d "$APP_DIR" 2>/dev/null && return 0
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

# 저장소 정의 파싱 (/etc/pve/storage.cfg에서 content=images 가진 것만)
function parse_storage_cfg() {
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

# "실제로 이 노드에서 돌고 있는 CT"의 rootfs를 참고해 저장소를 고른다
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

# 저장소 이름만 ROOTFS_STORE에 담는다 (STORAGE 환경변수 지정 시 그것을 우선).
# pct에는 "저장소:용량GB" 축약 형식으로 넘긴다 (dir/nfs에서 볼륨명 파싱 오류 방지).
function pick_rootfs() {
    local name type dir_fallback="" lvm_fallback=""

    # -1차: STORAGE 환경변수로 고정
    if [[ -n "${STORAGE:-}" ]]; then
        ROOTFS_STORE="$STORAGE"
        return 0
    fi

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
# 내부 실행: 컨테이너 안에서 ChiTube 설치
# ==========================================

# 클론/추출 전에 앱 코드가 있던 자리만 비운다. 사용자 자료(downloads/config/.env)와
# 네이티브 설치물(venv, 실행 래퍼, systemd 유닛)은 그 자리에 둔 채 나머지만 지운다
function clear_app_dir() {
    [[ -d "$APP_DIR" ]] || { mkdir -p "$APP_DIR"; return 0; }
    find "$APP_DIR" -mindepth 1 -maxdepth 1 \
        ! -name downloads ! -name config ! -name '.env' \
        ! -name venv ! -name run.sh ! -name '.update-backup' \
        ! -name '.tarball-install' \
        -exec rm -rf {} + 2>/dev/null || true
}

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

    # NFS-backed rootfs에서는 overlay2가 동작하지 않는다 → vfs로 시작
    local docker_fs
    docker_fs=$(stat -f -c %T /var/lib/docker 2>/dev/null || stat -f -c %T /)
    if [[ "$docker_fs" == nfs* ]]; then
        msg_info "NFS 볼륨 감지: Docker 저장소 드라이버 vfs로 설정"
        mkdir -p /etc/docker
        printf '{ "storage-driver": "vfs" }\n' >/etc/docker/daemon.json
    elif grep -q '"vfs"' /etc/docker/daemon.json 2>/dev/null; then
        msg_info "Docker 저장소 드라이버 overlay2로 복구"
        rm -f /etc/docker/daemon.json
    fi
    systemctl reset-failed docker 2>/dev/null || true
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

    # Docker-in-LXC용 cgroup v2 확인
    if ! grep -q '^0::/' /proc/self/cgroup 2>/dev/null; then
        msg_error "컨테이너에 cgroup v2가 없습니다. CT 옵션에 nesting=1 (unprivileged) 인지 확인하세요"
    fi
}

# 네이티브 모드 의존성: Dockerfile이 담고 있던 것을 그대로 (ffmpeg/aria2/나눔글꼴 +
# "브라우저로 로그인"용 chromium·xvfb·x11vnc·novnc + yt-dlp 의 JS 런타임 deno)
function install_native_pkgs() {
    msg_info "네이티브 의존성 설치 중 (ffmpeg · chromium · novnc 등)"
    apt-get install -y ffmpeg aria2 fonts-nanum unzip &>/dev/null
    # 웹 화면의 "브라우저로 로그인" 기능용 (없어도 앱 자체는 동작)
    apt-get install -y chromium xvfb x11vnc novnc websockify &>/dev/null || \
        msg_warn "chromium/xvfb 설치가 일부 실패했습니다 — '브라우저로 로그인'만 제한될 수 있습니다"
    msg_ok "네이티브 의존성"

    # yt-dlp 의 유튜브 JS 챌린지 대응용 deno (Dockerfile 의 denoland/deno:bin 과 동일 역할)
    if ! command -v deno &>/dev/null; then
        msg_info "deno 설치 중"
        curl -fsSL https://deno.land/install.sh | DENO_INSTALL=/usr/local sh &>/dev/null || \
            msg_warn "deno 설치 실패 — 유튜브가 JS 챌린지를 요구하면 받기가 실패할 수 있습니다"
        msg_ok "deno"
    fi
}

# 네이티브 실행 환경: venv + Python 의존성 + systemd 유닛 + 실행 래퍼
function install_native_app() {
    msg_info "Python 가상환경 + 의존성 설치 중"
    apt-get install -y python3 python3-venv python3-pip &>/dev/null
    [[ -x "$APP_DIR/venv/bin/python" ]] || python3 -m venv "$APP_DIR/venv"
    "$APP_DIR/venv/bin/pip" install -q --no-cache-dir --disable-pip-version-check \
        fastapi "uvicorn[standard]" "yt-dlp[default]" &>/dev/null \
        || msg_error "pip 설치 실패 (PyPI 접속을 확인하세요)"
    msg_ok "Python 의존성 (fastapi · uvicorn · yt-dlp)"

    # 실행 래퍼: .env 를 읽어 uvicorn 을 띄운다. Dockerfile 의 entrypoint 상당으로,
    # 시작마다 yt-dlp 를 최신화한다 (유튜브가 자주 바뀜 — 공식 컨테이너와 같은 동작.
    # 단, 공식 entrypoint 의 버전 자동 롤백까지는 하지 않고 실패해도 그냥 계속함)
    cat >"$APP_DIR/run.sh" <<EOF
#!/bin/bash
cd "$APP_DIR"
set -a; . ./.env 2>/dev/null; set +a
export CONFIG_DIR="$APP_DIR/config" HOST_ROOT=/ \\
    XDG_CACHE_HOME="$APP_DIR/config/cache" DENO_DIR="$APP_DIR/config/cache/deno"
# DOWNLOAD_DIR 는 절대경로만 인정 (기본은 앱 폴더 안 downloads)
case "\${DOWNLOAD_DIR:-}" in
    /*) ;;
    *) export DOWNLOAD_DIR="$APP_DIR/downloads" ;;
esac
mkdir -p "\$CONFIG_DIR" "\$DOWNLOAD_DIR"
# yt-dlp 최신화 (없어도 되는 단계 — 네트워크 문제면 지금 버전으로 계속)
"$APP_DIR/venv/bin/pip" install -q --no-cache-dir --disable-pip-version-check -U 'yt-dlp[default]' || true
cd app
exec "$APP_DIR/venv/bin/uvicorn" main:app --host 0.0.0.0 --port "\${PORT:-8945}" --no-access-log
EOF
    chmod 755 "$APP_DIR/run.sh"

    # systemd 유닛: docker 의 restart 정책 + guard.py 상당 (Restart=always)
    cat >/etc/systemd/system/chitube.service <<'EOF'
[Unit]
Description=ChiTube - YouTube/CHZZK auto downloader
After=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/chitube/app
ExecStart=/opt/chitube/run.sh
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    mkdir -p "$APP_DIR/config" "$APP_DIR/downloads"

    # 이전 설치(Docker 모드)가 남아 있으면 포트를 물려주고 내린다
    if docker ps -q -f name=chitube 2>/dev/null | grep -q .; then
        msg_info "이전 Docker 설치 종료 중"
        docker compose -f "$APP_DIR/docker-compose.yml" --project-directory "$APP_DIR" down &>/dev/null || true
    fi

    msg_info "ChiTube 서비스 시작 중"
    systemctl enable --now chitube &>/dev/null || \
        systemctl restart chitube &>/dev/null || true
    msg_ok "ChiTube 서비스 시작 (systemd)"
}

run_inside() {
    if ! command -v apt-get &>/dev/null; then
        msg_error "Debian 계열(LXC) 컨테이너 안에서만 설치할 수 있습니다"
    fi
    if ! ping -c1 -W3 deb.debian.org &>/dev/null; then
        msg_error "인터넷 연결이 없습니다 (deb.debian.org ping 실패)"
    fi

    msg_info "패키지 목록 갱신 중"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update &>/dev/null
    apt-get dist-upgrade -y -o Dpkg::Options::="--force-confold" &>/dev/null
    msg_ok "시스템 갱신"

    msg_info "필수 패키지 설치 중"
    apt-get install -y ca-certificates curl git gnupg cron openssl iputils-ping unzip &>/dev/null
    msg_ok "필수 패키지"

    if [[ "$MODE" == "docker" ]]; then
        install_docker_ce
    else
        install_native_pkgs
    fi

    # ChiTube 코드 배치: 없으면 클론, 이미 있으면 갱신 (재실행 = 업데이트).
    # apt는 되는데 github.com의 git 통신만 실패하는 노드가 있어(443 제한·프록시 등)
    # tarball 직접 다운로드를 폴백으로 둔다. tarball은 기존 파일 위에 덮어쓰므로
    # config/ · downloads/ · .env 는 보존된다.
    msg_info "ChiTube 코드 받는 중"
    local clone_log="/tmp/chitube-clone.log"
    if [[ -d "$APP_DIR/.git" ]]; then
        git -C "$APP_DIR" pull --ff-only >"$clone_log" 2>&1 || \
            msg_warn "git pull 실패 — 현재 버전으로 계속합니다 ($(tail -n1 "$clone_log" 2>/dev/null))"
        msg_ok "ChiTube 코드 갱신 (git pull)"
    elif [[ -f "$APP_DIR/.tarball-install" ]]; then
        curl -fsSL --retry 3 --connect-timeout 10 "$APP_TARBALL" \
            | tar xz --strip-components=1 -C "$APP_DIR" 2>/dev/null \
            || msg_warn "tarball 갱신 실패 — 현재 버전으로 계속합니다"
        msg_ok "ChiTube 코드 갱신 (tarball)"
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
            msg_ok "ChiTube 클론"
        else
            msg_warn "git clone 실패 — tarball로 재시도: $(tail -n1 "$clone_log" 2>/dev/null)"
            clear_app_dir
            if curl -fsSL --retry 3 --connect-timeout 10 "$APP_TARBALL" \
                    | tar xz --strip-components=1 -C "$APP_DIR"; then
                touch "$APP_DIR/.tarball-install"
                msg_ok "ChiTube 코드 수신 (tarball)"
            else
                msg_error "ChiTube 코드를 받지 못했습니다 (git/tarball 모두 실패). 컨테이너에서 github.com 접속을 확인하세요"
            fi
        fi
    fi

    # .env: 첫 설치 때만 생성 (PORT/TZ, 비밀번호 지정 시 포함). 재실행 시 사용자 수정 보존
    if [[ ! -f "$APP_DIR/.env" ]]; then
        {
            echo "PORT=$CHITUBE_PORT"
            echo "TZ=Asia/Seoul"
            [[ "$MODE" == "native" ]] && echo "DOWNLOAD_DIR=$APP_DIR/downloads"
            [[ -n "$CHITUBE_PASSWORD" ]] && echo "CHITUBE_PASSWORD=$CHITUBE_PASSWORD"
        } >"$APP_DIR/.env"
        msg_ok ".env 생성 (PORT=$CHITUBE_PORT)"
    else
        msg_warn ".env가 이미 있습니다 — PORT는 기존 값을 유지합니다 ($(grep -s '^PORT=' "$APP_DIR/.env" || echo '기본 8945'))"
    fi

    # 모드별 실행
    if [[ "$MODE" == "docker" ]]; then
        # 네이티브 설치물이 남아 있었으면 포트를 물려주고 내린다
        if systemctl is-active -q chitube 2>/dev/null; then
            msg_info "이전 네이티브 설치(chitube.service) 정지 중"
            systemctl disable --now chitube &>/dev/null || true
        fi
        msg_info "ChiTube 이미지 빌드/시작 중 (첫 빌드는 몇 분 걸림)"
        docker compose -f "$APP_DIR/docker-compose.yml" --project-directory "$APP_DIR" \
            up -d --build &>/dev/null || {
            docker compose -f "$APP_DIR/docker-compose.yml" --project-directory "$APP_DIR" \
                logs --tail 30 2>&1 | tail -n 30
            msg_error "ChiTube 빌드/시작 실패 (위 로그 참고)"
        }
        msg_ok "ChiTube 컨테이너 시작"
    else
        install_native_app
    fi

    # 헬스체크: 웹 화면이 응답하면 성공 (비밀번호 설정 시에도 응답 코드만 확인)
    msg_info "웹 화면 응답 대기 중"
    local ok=0 code
    for _ in $(seq 1 60); do
        code=$(curl -s -o /dev/null -m 3 -w '%{http_code}' "http://127.0.0.1:${CHITUBE_PORT}/" || true)
        if [[ "$code" =~ ^[0-9]{3}$ && "$code" != "000" ]]; then
            ok=1
            break
        fi
        sleep 2
    done
    if [[ $ok -eq 1 ]]; then
        msg_ok "웹 화면 응답 확인 (HTTP $code)"
    else
        if [[ "$MODE" == "docker" ]]; then
            echo -e "${CYAN}--- docker compose ps / 로그 마지막 30행 ---${RESET}"
            docker compose -f "$APP_DIR/docker-compose.yml" --project-directory "$APP_DIR" ps 2>&1 | head -n 5
            docker logs --tail 30 chitube 2>&1 | tail -n 30
        else
            echo -e "${CYAN}--- chitube.service 상태 / journal 마지막 30행 ---${RESET}"
            systemctl status chitube --no-pager 2>&1 | head -n 12
            journalctl -u chitube --no-pager -n 30
        fi
        msg_error "ChiTube가 응답하지 않습니다 (위 로그 참고)"
    fi

    # motd 상당: 접속 정보 요약
    local ip
    ip=$(hostname -I | awk '{print $1}')
    echo ""
    echo -e "${GREEN}══════════════════════════════════════════════════${RESET}"
    echo -e "${GREEN}  ✔ ChiTube 설치 완료 (${MODE} 모드)${RESET}"
    echo -e "${GREEN}══════════════════════════════════════════════════${RESET}"
    echo -e "  ${YELLOW}웹 화면:${RESET}  http://${ip}:${CHITUBE_PORT}"
    echo ""
    echo -e "  ${CYAN}영상 저장:${RESET}  ${APP_DIR}/downloads (Plex·Jellyfin 바로 등록 가능)"
    echo -e "  ${CYAN}설정·DB:${RESET}   ${APP_DIR}/config (로그인 쿠키 포함, 외부 유출 주의)"
    if [[ -z "$CHITUBE_PASSWORD" ]] && ! grep -qs '^CHITUBE_PASSWORD=..*' "$APP_DIR/.env"; then
        echo -e "  ${YELLOW}⚠ 비밀번호가 없습니다. 집 안 네트워크에서만 쓰세요.${RESET}"
        echo -e "  ${YELLOW}  외부 공개 시: ${APP_DIR}/.env 에 CHITUBE_PASSWORD 설정 후 재시작${RESET}"
    fi
    echo ""
    if [[ "$MODE" == "docker" ]]; then
        echo -e "  ${CYAN}로그:    docker logs -f chitube (또는 docker compose logs -f)${RESET}"
        echo -e "  ${CYAN}업데이트: sh update.sh  또는  git pull && docker compose up -d --build${RESET}"
    else
        echo -e "  ${CYAN}로그:    journalctl -u chitube -f${RESET}"
        echo -e "  ${CYAN}재시작:  systemctl restart chitube${RESET}"
        echo -e "  ${CYAN}업데이트: 인스톨러 재실행 (git pull + pip 갱신)${RESET}"
    fi
    echo ""
}

# ==========================================
# 호스트 실행: LXC 생성 후 내부로 재주입
# ==========================================

# 대화형 설정 폼 (community-scripts ui/menu.func 규약: whiptail 기본, 없으면 평문)
function ask_field() {
    local prompt="$1" varname="$2" ans
    printf '  %s [%s]: ' "$prompt" "${!varname}"
    IFS= read -r ans </dev/tty || true
    if [[ -n "$ans" ]]; then
        printf -v "$varname" '%s' "$ans"
    fi
}

function ask_field_ui() {
    local ui="$1" prompt="$2" varname="$3" cur ans
    cur="${!varname}"
    if ! ans=$("$ui" --backtitle "ChiTube Installer v${SCRIPT_VERSION}" \
        --title " ChiTube Setup " --inputbox "$prompt" 10 60 "$cur" 3>&1 1>&2 2>&3); then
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
        if ! "$ui" --backtitle "ChiTube Installer v${SCRIPT_VERSION}" \
            --title " ChiTube Setup " \
            --yesno "Do you wish to set the container settings manually?\n\nSelect No to install with defaults." 10 60; then
            return 0
        fi
        ask_field_ui "$ui" "LXC Container ID\n(enter an existing CTID to re-apply settings to it)" CTID
        ask_field_ui "$ui" "rootfs disk size (GB)\n(downloads are saved inside the container)" DISK
        ask_field_ui "$ui" "CPU cores" CORES
        ask_field_ui "$ui" "RAM (MB)" RAM
        ask_field_ui "$ui" "ChiTube web port" CHITUBE_PORT
    else
        echo ""
        msg_info "whiptail/dialog이 없어 텍스트로 설정을 묻습니다 (Enter만 누르면 기본값)"
        ask_field "CTID" CTID
        ask_field "디스크 GB" DISK
        ask_field "CPU 코어" CORES
        ask_field "RAM MB" RAM
        ask_field "웹 포트" CHITUBE_PORT
    fi

    if [[ -z "$CTID" ]]; then
        CTID=$(pvesh get /cluster/nextid 2>/dev/null || echo "201")
        [[ "$CTID" =~ ^[0-9]+$ ]] || CTID="201"
    fi

    local v
    for v in "$DISK" "$CORES" "$RAM" "$CHITUBE_PORT"; do
        [[ "$v" =~ ^[0-9]+$ ]] || msg_error "숫자를 입력해야 합니다: '$v'"
    done
}

# mp 슬롯에 호스트 디렉터리를 바인드 마운트로 걸어준다 (acl=1, 재적용 멱등)
# 인자: 마운트 포인트, 기본 호스트 디렉터리. 변경 시 1을 돌려준다.
MP_CHANGED=0
function ensure_bind_mp() {
    local mnt="$1" def_dir="$2"
    local mp_line mp_slot="" mp_dir="" s
    mp_line=$(pct config "$CTID" | grep "mp=${mnt}\b" | head -n1 || true)
    if [[ $mp_line == *acl=1* ]]; then
        return 0
    fi
    if [[ $mp_line =~ ^(mp[0-9]):[[:space:]]*(.+),mp=${mnt}(,|$) ]]; then
        mp_slot="${BASH_REMATCH[1]}"
        mp_dir="${BASH_REMATCH[2]}"
    else
        for s in 0 1 2 3 4 5 6 7 8 9; do
            pct get "$CTID" "mp${s}" &>/dev/null || { mp_slot="mp${s}"; break; }
        done
        [[ -n "$mp_slot" ]] || {
            msg_warn "빈 마운트 슬롯이 없어 ${mnt}를 별도 디렉터리에 붙이지 못합니다"
            return 0
        }
    fi
    mp_dir="${mp_dir:-$def_dir}"
    mkdir -p "$mp_dir"
    # 비특권 CT의 내부 root는 호스트에서 map_uid다 → 호스트 측 소유권 + acl 부여
    local map_uid
    map_uid=$(pct config "$CTID" | awk '/^lxc.idmap: u 0 /{print $4; exit}')
    map_uid=${map_uid:-100000}
    chown "$map_uid:$map_uid" "$mp_dir" 2>/dev/null || true
    pct set "$CTID" --"$mp_slot" "${mp_dir},mp=${mnt},acl=1,backup=0" || true
    MP_CHANGED=1
    return 0
}

run_host() {
    header_info

    if ! command -v pvesh &>/dev/null; then
        # 컨테이너 안에서 직접 실행된 경우
        run_inside
        exit 0
    fi

    if [[ -z "$CTID" ]]; then
        CTID=$(pvesh get /cluster/nextid 2>/dev/null || echo "201")
        [[ "$CTID" =~ ^[0-9]+$ ]] || CTID="201"
    fi

    ask_settings

    # 다른 용도의 컨테이너와 번호가 겹치면 다음 빈 번호로 (이 스크립트가 만든 CT면 재사용)
    if ct_exists "$CTID" && ! is_chitube_ct "$CTID"; then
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
    echo "  CTID: $CTID | 디스크: ${DISK}GB | CPU: $CORES | RAM: ${RAM}MB | 포트: $CHITUBE_PORT | 방식: $MODE (v$SCRIPT_VERSION)"
    echo ""

    # --- LXC 생성 (없을 때만) ---
    if ! ct_exists "$CTID"; then
        msg_info "LXC 컨테이너 생성 중 (CT $CTID)"

        local template
        template=$(ls -1 /var/lib/vz/template/cache/debian-12-standard_*.tar.* 2>/dev/null | tail -n1)
        template="${template#/var/lib/vz/template/cache/}"
        if [[ -z "$template" ]]; then
            msg_info "Debian 12 템플릿 다운로드 중"
            template=$(pveam available 2>/dev/null | awk '$2 ~ /^debian-12-standard/ {print $2}' | tail -n1)
            if [[ -z "$template" ]]; then
                pveam update >/dev/null 2>&1 || true
                template=$(pveam available 2>/dev/null | awk '$2 ~ /^debian-12-standard/ {print $2}' | tail -n1)
            fi
            [[ -n "$template" ]] || msg_error "Debian 12 템플릿 목록을 받지 못했습니다. 'pveam update' 후 다시 실행하세요"
            pveam download local "$template" >/dev/null 2>&1 \
                || msg_error "템플릿 다운로드 실패: $template (수동: pveam download local $template)"
        fi

        ROOTFS_STORE=""
        pick_rootfs || {
            echo -e "${CYAN}--- pvesm status 실제 출력 ---${RESET}"
            pvesm status 2>&1 | head -n 8
            echo -e "${CYAN}--- /etc/pve/storage.cfg 저장소 정의 ---${RESET}"
            grep -E '^[a-z]+: ' /etc/pve/storage.cfg 2>/dev/null || echo "(/etc/pve/storage.cfg 없음)"
            msg_error "CT 볼륨을 만들 저장소(content=images)가 없습니다. 위 출력 참고 후 GUI 저장소를 확인하세요"
        }
        msg_info "루트 볼륨 저장소: ${ROOTFS_STORE} (${DISK}GB)"

        # pct create의 umask 오염 방지 + "저장소:용량" 축약 형식 (freellmapi 스크립트와 동일)
        local create_log="/tmp/chitube-create-$$.log"
        local prev rc
        prev=$(umask)

        rc=0
        umask 022
        CT_NAME=$(ct_name_for chitube "$CTID")
        run_pct_create "$create_log" "$CTID" "local:vztmpl/${template}" \
            --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$RAM" --swap 512 \
            --name "$CT_NAME" --hostname "$CT_NAME" \
            --rootfs "${ROOTFS_STORE}:${DISK}" \
            --net0 name=eth0,bridge=${BRIDGE:-vmbr0},ip=dhcp --nameserver "$CT_NS" \
            --description "ChiTube - 유튜브·치지직 자동 다운로더" --onboot 1 \
            >"$create_log" 2>&1 || rc=$?
        umask "$prev"
        if [[ $rc -ne 0 ]]; then
            if grep -qiE 'already exists|already in use' "$create_log"; then
                local old_ctid="$CTID"
                CTID=$(next_free_ctid "$((CTID + 1))")
                msg_warn "CT $old_ctid 를 다른 프로세스가 선점했습니다. CT $CTID 으로 재시도"
                umask 022
                rc=0
                CT_NAME=$(ct_name_for chitube "$CTID")
                run_pct_create "$create_log" "$CTID" "local:vztmpl/${template}" \
                    --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$RAM" --swap 512 \
                    --name "$CT_NAME" --hostname "$CT_NAME" \
                    --rootfs "${ROOTFS_STORE}:${DISK}" \
                    --net0 name=eth0,bridge=${BRIDGE:-vmbr0},ip=dhcp --nameserver "$CT_NS" \
                    --description "ChiTube - 유튜브·치지직 자동 다운로더" --onboot 1 \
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
    CT_NAME=$(ct_name_for chitube "$CTID")
    pct set "$CTID" --cores "$CORES" --memory "$RAM" --onboot 1 \
        --name "$CT_NAME" --hostname "$CT_NAME" \
        --description "ChiTube - 유튜브·치지직 자동 다운로더" 2>/dev/null || true

    # Docker 데이터와 받은 영상을 호스트 디렉터리에 둔다 (CT 파괴/재설치로부터 보호).
    # 비특권 CT uid 매핑 대응으로 acl=1 + 호스트 측 chown (freellmapi 스크립트와 동일 방식).
    # 네이티브 모드는 Docker 자체가 없으므로 docker 볼륨은 걸지 않는다.
    [[ "$MODE" == "docker" ]] && ensure_bind_mp /var/lib/docker "/var/lib/vz/chitube-${CTID}-docker"
    ensure_bind_mp "$APP_DIR/downloads" "/var/lib/vz/chitube-${CTID}-downloads"
    msg_ok "리소스 설정"

    msg_info "컨테이너 시작 중"
    if pct status "$CTID" | grep -q running; then
        if [[ $MP_CHANGED -eq 1 ]]; then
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

    # 스스로 컨테이너 안에서 다시 실행
    echo ""
    echo -e "  ${YELLOW}설치를 컨테이너 안에서 계속합니다...${RESET}"
    echo ""
    # bash -c "$(wget ...)" 로 실행된 경우 $0 이 파일이 아니므로 원본 URL에서 받아온다
    local self=""
    if [[ -f "$0" ]]; then
        self="$0"
    else
        self="/tmp/chitube-self.$$"
        local urls=(
            "${SCRIPT_URL:-}"
            "https://raw.githubusercontent.com/jks8516/pve-scripts/main/pve-install-chitube.sh?v=$(date +%s%N)"
            "https://jks8516.github.io/pve-scripts/pve-install-chitube.sh?v=$(date +%s%N)"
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
    local inject=(--inside --port "$CHITUBE_PORT")
    [[ "$MODE" == "docker" ]] && inject+=(--docker)
    local rc=0
    pct exec "$CTID" -- bash -s -- "${inject[@]}" <"$self" || rc=$?
    if [[ $rc -eq 0 ]]; then
        # IP를 호스트에서 직접 조회 (dnsmasq → 실패 시 CT 안 ip 명령)
        local ip=""
        ip=$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}') || true
        if [[ -z "$ip" ]]; then
            ip=$(pct exec "$CTID" -- ip -4 -o addr show scope global 2>/dev/null \
                | awk '{print $4}' | cut -d/ -f1 | grep -v '^127\.' | head -n1) || true
        fi
        echo ""
        echo -e "${GREEN}══════════════════════════════════════════════════${RESET}"
        echo -e "${GREEN}  ✔ ChiTube 설치 완료 (CT ${CTID} chitube-${CTID})${RESET}"
        echo -e "${GREEN}══════════════════════════════════════════════════${RESET}"
        if [[ -n "$ip" ]]; then
            echo -e "  ${YELLOW}웹 화면:${RESET}  http://${ip}:${CHITUBE_PORT}"
        else
            echo -e "  ${YELLOW}웹 화면:${RESET}  http://CT-IP:${CHITUBE_PORT} ${YELLOW}(IP 조회 실패 — GUI 요약 탭에서 확인)${RESET}"
        fi
        echo -e "  ${CYAN}영상(호스트):  /var/lib/vz/chitube-${CTID}-downloads${RESET}"
        echo -e "  ${CYAN}업데이트:     같은 명령 재실행 (git pull + 재빌드)${RESET}"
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
