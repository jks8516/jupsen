#!/usr/bin/env bash

# ----------------------------------------------------------------------------------
# Proxmox VE LXC Installer
#
# Description: buckclips 설치 스크립트 (Debian 리눅스 컨테이너에 네이티브 설치)
#     버크클립스 — 게임 방송·유튜브·치지직 VOD를 AI로 숏클립으로 만들어 주는 로컬
#     클립 공장. 웹 UI(한글/영문)에서 링크만 붙여넣으면 편집본까지 만들어 준다.
#     LLM API 키가 있어야 동작한다 (OpenRouter 등).
# Version: v1.0.0 (stable)
# Date: 2027-01-03
# Credits: community-scripts.org 스크립트 구조 참고, jks8516
# ----------------------------------------------------------------------------------

{ # THIS IS THE START! DO NOT REMOVE THIS LINE AND THE LOWEST # DO NOT REMOVE THIS LINE AND THE LOWEST

set -o errtrace
set -eo pipefail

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


APP_NAME="buckclips"
SCRIPT_VERSION="2027-01-03.5"
CT_DESCRIPTION="buckclips - 한글 AI 클립 공장 (유튜브·치지직)"

# 설치 소스 (한글 UI + 치지직 지원 포크). --repo/--branch나 환경변수로 교체 가능.
REPO="${BUCKCLIPS_REPO:-https://github.com/jks8516/buckclips.git}"
BRANCH="${BUCKCLIPS_BRANCH:-feat/ko-i18n-chzzk}"
APP_DIR="/opt/buckclips"
APP_PORT="${BUCKCLIPS_PORT:-8765}"
CTID="${CTID:-}"
DISK=24
CORES=4
RAM=4096
INSIDE=0
ASK=1
NO_BIND=0
MP_CHANGED=0

HEADER_INFO="\e[1m buckclips Installer\e[0m
 버전: ${SCRIPT_VERSION} · 소스: ${REPO} (${BRANCH})
"

# Color codes
readonly CLEAR_LINE='\r\033[K'
GREEN="\e[32m"; YELLOW="\e[33m"; RED="\e[31m"; CYAN="\e[36m"; RESET="\e[0m"
SPINNER_PID=""

function header_info() {
    echo -e "${HEADER_INFO}"
}

function kill_spinner() {
    if [[ -n "$SPINNER_PID" ]]; then
        kill "$SPINNER_PID" &>/dev/null || true
        wait "$SPINNER_PID" 2>/dev/null || true
        SPINNER_PID=""
    fi
}

function msg_error() {
    local message="$1"
    kill_spinner
    echo -e "${CLEAR_LINE}  ${RED}[XX]${RESET} ${message}"
    exit 1
}

function msg_ok() {
    local message="$1"
    kill_spinner
    echo -e "${CLEAR_LINE}  ${GREEN}[OK]${RESET} ${message}"
}

function msg_info() {
    local message="$1"
    # 이전 메시지가 아직 열려 있으면 먼저 확정 (고아 스피너 + 줄 오염 방지)
    kill_spinner
    echo -ne "  ${CYAN}[..]${RESET} ${message}"
    local spin='-\|/' i=0
    (
        while true; do
            printf "\\b%c" "${spin:$((i++ % 4)):1}"
            sleep 0.1
        done
    ) &
    SPINNER_PID=$!
    disown "$SPINNER_PID" 2>/dev/null || true
}

# 메시지 경고등
function msg_warn() {
    local message="$1"
    kill_spinner
    echo -e "${CLEAR_LINE}  ${YELLOW}[!!]${RESET} ${message}"
}

# 에러 트랩
function catch_errors() {
    local EXIT_CODE=$?
    local LINE=$1
    if [[ $EXIT_CODE -ne 0 ]]; then
        echo -e "${RED}buckclips 설치 중 오류가 발생했습니다 (스크립트 ${LINE}행).
https://github.com/jks8516/pve-scripts/issues 에 제보해 주세요.${RESET}"
    fi
    exit $EXIT_CODE
}

# 스크립트 종료시 백그라운드 스피너 종료
trap 'if [[ -n "$SPINNER_PID" ]]; then
    kill "$SPINNER_PID" &>/dev/null || true
    disown "$SPINNER_PID" 2>/dev/null || true
fi' EXIT
trap 'catch_errors $LINENO' ERR

# 인자 파싱: -y 는 대화형 없이 기본값으로 바로 설치.
# --no-bind 는 호스트 바인드 폴더 없이 CT 디스크에만 데이터 저장.
while [[ $# -gt 0 ]]; do
    case "$1" in
        --inside) INSIDE=1 ;;
        --yes | -y) ASK=0 ;;
        --no-bind) NO_BIND=1 ;;
        -p | --port)
            shift
            APP_PORT="$1"
            ;;
        -a | --cores)
            shift
            CORES="$1"
            ;;
        -c | --ram)
            shift
            RAM="$1"
            ;;
        -d | --disk)
            shift
            DISK="$1"
            ;;
        --repo)
            shift
            REPO="$1"
            ;;
        --branch)
            shift
            BRANCH="$1"
            ;;
        -s | --storage)
            shift
            STORAGE="$1"
            ;;
        -i | --ctid)
            shift
            CTID="$1"
            ;;
        --) break ;;
        *) ;;
    esac
    shift
done

if [[ "$EUID" -ne 0 ]]; then
    msg_warn "root 사용자가 아닙니다. 설치가 실패할 수 있습니다."
fi

# ==========================================
# 호스트 공용 헬퍼 (PVE 노드에서 실행)
# ==========================================

# CT가 클러스터 전체 기준으로 존재하는지 (/etc/pve는 공유되므로 모든 노드에서 보임)
function ct_exists() {
    [[ -f "/etc/pve/lxc/$1.conf" || -f "/etc/pve/qemu-server/$1.conf" ]]
}

# CT가 속한 노드 이름 (/etc/pve 심링크 실체 경로에서 추출)
function ct_node() {
    basename "$(dirname "$(dirname "$(readlink -f "/etc/pve/lxc/$1.conf")")")"
}

# CT가 이 스크립트로 만든 buckclips용인지 확인 (description 마크 또는 설치 흔적)
function is_buckclips_ct() {
    local conf="/etc/pve/lxc/$1.conf"
    [[ -f "$conf" ]] || return 1
    grep -qi 'buckclips' "$conf" && return 0
    if [[ "$(ct_node "$1")" == "$(hostname)" ]] && pct status "$1" 2>/dev/null | grep -q running; then
        pct exec "$1" -- test -d "$APP_DIR/.git" 2>/dev/null && return 0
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
    best=""
    count=0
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

    while read -r type name; do
        case "$type" in
            lvmthin | zfs)
                ROOTFS_STORE="$name"
                return 0
                ;;
            dir | nfs) [[ -z "$dir_fallback" ]] && dir_fallback="$name" ;;
            lvm) [[ -z "$lvm_fallback" ]] && lvm_fallback="$name" ;;
        esac
    done < <(pvesm status -content images 2>/dev/null | awk 'NR>1 && $3 == "active" {print $2, $1}')

    # pvesm이 아무것도 못 돌려줬으면 정의 파일을 직접 읽는다
    while read -r type name; do
        case "$type" in
            lvmthin | zfs)
                ROOTFS_STORE="$name"
                return 0
                ;;
            dir | nfs) [[ -z "$dir_fallback" ]] && dir_fallback="$name" ;;
            lvm) [[ -z "$lvm_fallback" ]] && lvm_fallback="$name" ;;
        esac
    done < <(parse_storage_cfg)

    [[ -n "$dir_fallback" ]] && {
        ROOTFS_STORE="$dir_fallback"
        return 0
    }
    [[ -n "$lvm_fallback" ]] && {
        ROOTFS_STORE="$lvm_fallback"
        return 0
    }
    return 1
}

# mp 슬롯에 호스트 디렉터리를 바인드 마운트로 걸어준다 (acl=1, 재적용 멱등)
# 인자: 마운트 포인트, 기본 호스트 디렉터리. 변경 시 MP_CHANGED=1.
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
            pct get "$CTID" "mp${s}" &>/dev/null || {
                mp_slot="mp${s}"
                break
            }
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

# ==========================================
# 내부 실행: 컨테이너 안에서 buckclips 설치
# ==========================================

# 실행 의존성: ffmpeg(자막 합성) + 나눔/노토 CJK 폰트(한글 자막) + deno(유튜브용
# yt-dlp JS 런타임) + node/pnpm(웹 UI 빌드) + uv(Python 환경)
function install_native_pkgs() {
    msg_info "네이티브 의존성 설치 중 (ffmpeg · 한글 폰트 · deno · node)"
    apt-get install -y ffmpeg fonts-noto-cjk &>/dev/null
    msg_ok "ffmpeg · 한글 폰트"

    # yt-dlp 의 유튜브 JS 챌린지 대응용 deno (chiTube 스크립트와 동일 방식)
    if ! command -v deno &>/dev/null; then
        msg_info "deno 설치 중"
        curl -fsSL https://deno.land/install.sh | DENO_INSTALL=/usr/local sh &>/dev/null || \
            msg_warn "deno 설치 실패 — 유튜브가 JS 챌린지를 요구하면 받기가 실패할 수 있습니다"
        msg_ok "deno"
    fi

    # Next.js 웹 UI 빌드용 Node.js LTS + pnpm (Debian 기본 버전이 오래돼 NodeSource 사용)
    if ! node -v &>/dev/null || ! node -v | grep -qE '^v(1[89]|[2-9][0-9])\.'; then
        msg_info "Node.js 설치 중"
        curl -fsSL https://deb.nodesource.com/setup_20.x | bash - &>/dev/null
        apt-get install -y nodejs &>/dev/null || msg_error "Node.js 설치 실패"
    fi
    msg_ok "Node.js $(node -v)"
    if ! command -v pnpm &>/dev/null; then
        msg_info "pnpm 설치 중"
        npm install -g --silent pnpm@10 &>/dev/null || msg_error "pnpm 설치 실패"
    fi
    msg_ok "pnpm"

    # uv (Python 프로젝트 관리 — .venv 와 의존성을 혼자 설치한다)
    if ! command -v uv &>/dev/null; then
        msg_info "uv 설치 중"
        curl -LsSf https://astral.sh/uv/install.sh |
            env UV_INSTALL_DIR=/usr/local/bin INSTALLER_NO_MODIFY_PATH=1 sh &>/dev/null ||
            msg_error "uv 설치 실패 (astral.sh 접속을 확인하세요)"
    fi
    msg_ok "uv $(/usr/local/bin/uv --version | awk '{print $2}')"
}

function run_inside() {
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
    apt-get install -y ca-certificates curl git gnupg openssl iputils-ping unzip &>/dev/null
    msg_ok "필수 패키지"

    install_native_pkgs

    # buckclips 코드 배치: 없으면 클론, 이미 있으면 갱신 (재실행 = 업데이트).
    # apt는 되는데 github.com의 git 통신만 실패하는 노드가 있어 tarball 폴백을 둔다.
    # 바인드 마운트된 호스트 폴더에 놓이므로 CT를 지워도 프로젝트/클립이 남는다.
    msg_info "buckclips 코드 받는 중"
    local clone_log="/tmp/buckclips-clone.log"
    local owner_repo
    owner_repo=$(echo "$REPO" | sed -E 's#https://github\.com/##; s#\.git$##')
    local tarball="https://codeload.github.com/${owner_repo}/tar.gz/refs/heads/${BRANCH}"
    mkdir -p "$APP_DIR"
    if [[ -d "$APP_DIR/.git" ]]; then
        git -C "$APP_DIR" remote set-url origin "$REPO" 2>/dev/null || true
        git -C "$APP_DIR" pull --ff-only >"$clone_log" 2>&1 || \
            msg_warn "git pull 실패 — 현재 버전으로 계속합니다 ($(tail -n1 "$clone_log" 2>/dev/null))"
        msg_ok "buckclips 코드 갱신 (git pull)"
    elif [[ -f "$APP_DIR/.tarball-install" ]]; then
        curl -fsSL --retry 3 --connect-timeout 10 "$tarball" \
            | tar xz --strip-components=1 -C "$APP_DIR" 2>/dev/null \
            || msg_warn "tarball 갱신 실패 — 현재 버전으로 계속합니다"
        msg_ok "buckclips 코드 갱신 (tarball)"
    else
        local cloned=0 try
        for try in 1 2 3; do
            if GIT_TERMINAL_PROMPT=0 git clone --depth 1 --branch "$BRANCH" "$REPO" "$APP_DIR" \
                    >"$clone_log" 2>&1; then
                cloned=1
                break
            fi
            rmdir "$APP_DIR" 2>/dev/null || true
            sleep 3
        done
        if [[ $cloned -eq 1 ]]; then
            msg_ok "buckclips 클론 (${BRANCH} 브랜치)"
        else
            msg_warn "git clone 실패 — tarball로 재시도: $(tail -n1 "$clone_log" 2>/dev/null)"
            mkdir -p "$APP_DIR"
            if curl -fsSL --retry 3 --connect-timeout 10 "$tarball" \
                    | tar xz --strip-components=1 -C "$APP_DIR"; then
                touch "$APP_DIR/.tarball-install"
                msg_ok "buckclips 코드 수신 (tarball)"
            else
                msg_error "buckclips 코드를 받지 못했습니다 (git/tarball 모두 실패). 컨테이너에서 github.com 접속을 확인하세요"
            fi
        fi
    fi
    cd "$APP_DIR"

    # .env: 첫 설치 때만 예제 사본 (API 키는 웹 UI 설정이나 .env 직접 편집으로 넣는다)
    if [[ ! -f "$APP_DIR/.env" ]]; then
        cp .env.example .env 2>/dev/null || : >.env
        msg_ok ".env 생성 (API 키는 웹 UI ⚙️ 설정에서 등록 가능)"
    else
        msg_warn ".env가 이미 있습니다 — 기존 설정을 유지합니다"
    fi

    msg_info "Python 의존성 설치 중 (첫 설치는 몇 분 걸림)"
    # --extra cpu: 리눅스에서 로컬 Whisper(faster-whisper/CTranslate2)는 이 extra에 있다.
    # 이걸 빼면 전사 단계에서 "faster-whisper가 없다"며 막히므로 반드시 넣는다.
    /usr/local/bin/uv sync --extra cpu &>/dev/null || msg_error "uv sync 실패 (PyPI 접속을 확인하세요)"
    msg_ok "Python 환경 준비"

    msg_info "환경 점검 중"
    if /usr/local/bin/uv run buckclips doctor &>/dev/null; then
        msg_ok "환경 점검 통과"
    else
        msg_warn "doctor가 일부 항목을 경고했습니다 (웹 UI에서 설정을 마친 뒤 확인: uv run buckclips doctor)"
    fi

    # 실행 래퍼: 0.0.0.0에 바인드하고 이 CT의 IP를 Host 허용 목록에 넣는다.
    # buckclips는 로그인이 없어서 LAN 아무나 쓸 수 있고, Host 헤더 검사로
    # IP가 아닌 이름 접근은 막는다 → 시작할 때마다 현재 IP를 직접 넘긴다.
    cat >"$APP_DIR/run-server.sh" <<EOF
#!/bin/bash
cd "$APP_DIR"
ARGS=()
for ip in \$(hostname -I); do ARGS+=(--allow-host "\$ip"); done
exec /usr/local/bin/uv run buckclips serve --host 0.0.0.0 --port ${APP_PORT} --no-open "\${ARGS[@]}"
EOF
    chmod 755 "$APP_DIR/run-server.sh"

    cat >/etc/systemd/system/buckclips.service <<'EOF'
[Unit]
Description=buckclips - AI clip factory
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/buckclips
# Whisper 모델을 CT 루트가 아니라 바인드 폴더(호스트)에 받아 CT를 날려도 다시 안 받는다
Environment=HF_HOME=/opt/buckclips/.hf-cache
ExecStart=/opt/buckclips/run-server.sh
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload

    msg_info "buckclips 서비스 시작 중 (첫 기동은 웹 UI 빌드로 몇 분 걸림)"
    systemctl enable --now buckclips &>/dev/null || \
        systemctl restart buckclips &>/dev/null || true

    # 헬스체크: 첫 기동마다 웹 UI를 그 자리에서 빌드하므로 넉넉히 기다린다
    msg_info "웹 화면 응답 대기 중 (첫 빌드는 몇 분)"
    local ok=0 code
    # serve가 첫 기동 때 UI를 pnpm install + next build로 직접 빌드한다 (max 10분 대기)
    for _ in $(seq 1 300); do
        code=$(curl -s -o /dev/null -m 3 -w '%{http_code}' "http://127.0.0.1:${APP_PORT}/" || true)
        if [[ "$code" =~ ^[0-9]{3}$ && "$code" != "000" ]]; then
            ok=1
            break
        fi
        sleep 2
    done
    if [[ $ok -eq 1 ]]; then
        msg_ok "웹 화면 응답 확인 (HTTP $code)"
    else
        echo -e "${CYAN}--- buckclips.service 상태 / journal 마지막 30행 ---${RESET}"
        systemctl status buckclips --no-pager 2>&1 | head -n 12
        journalctl -u buckclips --no-pager -n 30
        msg_error "buckclips가 응답하지 않습니다 (위 로그 참고)"
    fi

    # 설치 요약 (CT 안에서 직접 실행한 경우용 — 호스트 푸터가 별도로 출력)
    local ip
    ip=$(hostname -I | awk '{print $1}')
    echo ""
    echo -e "${GREEN}══════════════════════════════════════════════════${RESET}"
    echo -e "${GREEN}  ✔ buckclips 설치 완료${RESET}"
    echo -e "${GREEN}══════════════════════════════════════════════════${RESET}"
    echo -e "  ${YELLOW}웹 화면:${RESET}  http://${ip}:${APP_PORT}"
    echo ""
    echo -e "  ${CYAN}데이터:${RESET}    ${APP_DIR}/buckclips-projects (프로젝트·클립, 기본값 기준)"
    echo -e "  ${CYAN}API 키:${RESET}    웹 UI ⚙️ 설정, 또는 ${APP_DIR}/.env 편집 후 재시작"
    echo -e "  ${YELLOW}⚠ 로그인이 없습니다. 집 안 네트워크에서만 쓰세요.${RESET}"
    echo ""
    echo -e "  ${CYAN}로그:    journalctl -u buckclips -f${RESET}"
    echo -e "  ${CYAN}재시작:  systemctl restart buckclips${RESET}"
    echo -e "  ${CYAN}업데이트: 인스톨러 재실행 (git pull + uv sync)${RESET}"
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
    if ! ans=$("$ui" --backtitle "buckclips Installer v${SCRIPT_VERSION}" \
        --title " buckclips Setup " --inputbox "$prompt" 10 60 "$cur" 3>&1 1>&2 2>&3); then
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
        if ! "$ui" --backtitle "buckclips Installer v${SCRIPT_VERSION}" \
            --title " buckclips Setup " \
            --yesno "컨테이너 설정을 직접 지정하시겠습니까?\n\n아니오를 누르면 기본값(디스크 24GB · 4코어 · 4GB · 포트 8765)으로 설치합니다." 10 60; then
            return 0
        fi
        ask_field_ui "$ui" "LXC Container ID\n(이미 설치된 번호를 입력하면 업데이트)" CTID
        ask_field_ui "$ui" "디스크 크기 (GB)\n(첫 전사 때 Whisper 모델 약 1.6GB 다운로드)" DISK
        ask_field_ui "$ui" "CPU 코어\n(전사·렌더링은 CPU로 동작)" CORES
        ask_field_ui "$ui" "메모리 (MB)" RAM
        ask_field_ui "$ui" "buckclips 웹 포트" APP_PORT
    else
        echo ""
        msg_info "whiptail/dialog이 없어 텍스트로 설정을 묻습니다 (Enter만 누르면 기본값)"
        ask_field "CTID" CTID
        ask_field "디스크 GB" DISK
        ask_field "CPU 코어" CORES
        ask_field "RAM MB" RAM
        ask_field "웹 포트" APP_PORT
    fi

    if [[ -z "$CTID" ]]; then
        CTID=$(pvesh get /cluster/nextid 2>/dev/null || echo "201")
        [[ "$CTID" =~ ^[0-9]+$ ]] || CTID="201"
    fi

    local v
    for v in "$DISK" "$CORES" "$RAM" "$APP_PORT"; do
        [[ "$v" =~ ^[0-9]+$ ]] || msg_error "숫자를 입력해야 합니다: '$v'"
    done
}

# 이미 buckclips가 설치된 CT에 새로 바인드 마운트를 걸면 CT 디스크의 기존
# 설치가 빈 호스트 폴더에 가려진다. 그런 경우엔 바인드를 건너뛴다.
function ensure_app_bind() {
    local def_dir="/var/lib/vz/${APP_NAME}-${CTID}-data"
    if pct config "$CTID" | grep -q "mp=${APP_DIR}\b"; then
        ensure_bind_mp "$APP_DIR" "$def_dir"
        return 0
    fi
    if pct exec "$CTID" -- test -d "$APP_DIR/.git" 2>/dev/null; then
        msg_warn "컨테이너 디스크에 이미 buckclips가 설치되어 있습니다 — 데이터 보존을 위해 바인드 마운트를 건너뜁니다 (--no-bind 설치물이 그대로 유지됨)"
        return 0
    fi
    ensure_bind_mp "$APP_DIR" "$def_dir"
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
    if ct_exists "$CTID" && ! is_buckclips_ct "$CTID"; then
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
    echo "  CTID: $CTID | 디스크: ${DISK}GB | CPU: $CORES | RAM: ${RAM}MB | 포트: $APP_PORT (v$SCRIPT_VERSION)"
    echo ""

    # --- LXC 생성 (없을 때만) ---
    if ! ct_exists "$CTID"; then
        msg_info "LXC 컨테이너 생성 중 (CT $CTID)"

        # buckclips는 uv가 Python을 직접 받으므로 12/13 모두 동작. 13 우선, 없으면 12.
        local template
        template=$(ls -1 /var/lib/vz/template/cache/debian-13-standard_*.tar.* 2>/dev/null | tail -n1)
        template="${template#/var/lib/vz/template/cache/}"
        if [[ -z "$template" ]]; then
            msg_info "Debian 13 템플릿 다운로드 중"
            template=$(pveam available 2>/dev/null | awk '$2 ~ /^debian-13-standard/ {print $2}' | tail -n1)
            if [[ -z "$template" ]]; then
                pveam update >/dev/null 2>&1 || true
                template=$(pveam available 2>/dev/null | awk '$2 ~ /^debian-13-standard/ {print $2}' | tail -n1)
            fi
            if [[ -z "$template" ]]; then
                msg_warn "Debian 13 템플릿이 없어 Debian 12로 대체합니다 (buckclips는 동일하게 동작)"
                template=$(ls -1 /var/lib/vz/template/cache/debian-12-standard_*.tar.* 2>/dev/null | tail -n1)
                template="${template#/var/lib/vz/template/cache/}"
                template="${template:-$(pveam available 2>/dev/null | awk '$2 ~ /^debian-12-standard/ {print $2}' | tail -n1)}"
                [[ -n "$template" ]] || msg_error "Debian 템플릿 목록을 받지 못했습니다. 'pveam update' 후 다시 실행하세요"
            fi
            pveam download local "$template" >/dev/null 2>&1 || true
        fi

        ROOTFS_STORE=""
        pick_rootfs || {
            echo -e "${CYAN}--- pvesm status 실제 출력 ---${RESET}"
            pvesm status 2>&1 | head -n 8
            msg_error "CT 볼륨을 만들 저장소(content=images)가 없습니다. GUI에서 저장소를 확인하세요"
        }
        msg_info "루트 볼륨 저장소: ${ROOTFS_STORE} (${DISK}GB)"

        # pct create의 umask 오염 방지 + "저장소:용량" 축약 형식 (chitube 스크립트와 동일)
        local create_log="/tmp/buckclips-create-$$.log"
        local prev rc CT_NAME
        prev=$(umask)
        rc=0
        umask 022
        CT_NAME=$(ct_name_for buckclips "$CTID")
        run_pct_create "$create_log" "$CTID" "local:vztmpl/${template}" \
            --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$RAM" --swap 512 \
            --name "$CT_NAME" --hostname "$CT_NAME" \
            --rootfs "${ROOTFS_STORE}:${DISK}" \
            --net0 name=eth0,bridge=${BRIDGE:-vmbr0},ip=dhcp --nameserver "$CT_NS" \
            --description "$CT_DESCRIPTION" --onboot 1 \
            >"$create_log" 2>&1 || rc=$?
        umask "$prev"
        if [[ $rc -ne 0 ]]; then
            if grep -qiE 'already exists|already in use' "$create_log"; then
                local old_ctid="$CTID"
                CTID=$(next_free_ctid "$((CTID + 1))")
                msg_warn "CT $old_ctid 를 다른 프로세스가 선점했습니다. CT $CTID 으로 재시도"
                CT_NAME=$(ct_name_for buckclips "$CTID")
                umask 022
                rc=0
                run_pct_create "$create_log" "$CTID" "local:vztmpl/${template}" \
                    --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$RAM" --swap 512 \
                    --name "$CT_NAME" --hostname "$CT_NAME" \
                    --rootfs "${ROOTFS_STORE}:${DISK}" \
                    --net0 name=eth0,bridge=${BRIDGE:-vmbr0},ip=dhcp --nameserver "$CT_NS" \
                    --description "$CT_DESCRIPTION" --onboot 1 \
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
        echo -e "  ${YELLOW}이미 컨테이너 CT $CTID 가 존재합니다. 코드만 업데이트합니다.${RESET}"
    fi

    # 리소스 설정 재적용 (생성된 컨테이너에도). 이름이 바뀌지 않은 기존 CT도 여기서 바꾼다
    msg_info "리소스 설정 적용 중"
    local CT_NAME
    CT_NAME=$(ct_name_for buckclips "$CTID")
    pct set "$CTID" --cores "$CORES" --memory "$RAM" --onboot 1 \
        --name "$CT_NAME" --hostname "$CT_NAME" \
        --description "$CT_DESCRIPTION" 2>/dev/null || true

    msg_info "컨테이너 시작 중"
    pct status "$CTID" | grep -q running || pct start "$CTID"
    # 네트워크 대기
    for _ in $(seq 1 30); do
        if pct exec "$CTID" -- ping -c1 -W2 deb.debian.org &>/dev/null; then
            break
        fi
        sleep 1
    done
    msg_ok "컨테이너 실행 중"

    # 코드·데이터 전체를 호스트 디렉터리에 둔다 (CT 파괴/재설치로부터 보호).
    # 비특권 CT uid 매핑 대응으로 acl=1 + 호스트 측 chown (chitube 스크립트와 동일 방식).
    if [[ $NO_BIND -eq 0 ]]; then
        ensure_app_bind
        if [[ $MP_CHANGED -eq 1 ]]; then
            msg_info "마운트 적용을 위해 컨테이너를 재시작합니다"
            pct restart "$CTID"
            for _ in $(seq 1 30); do
                if pct exec "$CTID" -- ping -c1 -W2 deb.debian.org &>/dev/null; then
                    break
                fi
                sleep 1
            done
        fi
        if pct config "$CTID" | grep -q "mp=${APP_DIR}\b"; then
            BOUND=1
            msg_ok "바인드 마운트: ${APP_DIR} ← 호스트 /var/lib/vz/${APP_NAME}-${CTID}-data"
        fi
    else
        msg_warn "--no-bind: 데이터를 CT 디스크에만 저장합니다"
    fi

    # 스스로 컨테이너 안에서 다시 실행
    echo ""
    echo -e "  ${YELLOW}설치를 컨테이너 안에서 계속합니다...${RESET}"
    echo ""
    # bash -s -- "$(wget ...)" 로 실행된 경우 $0 이 파일이 아니므로 원본 URL에서 받아온다
    local self=""
    if [[ -f "$0" ]]; then
        self="$0"
    else
        self="/tmp/buckclips-self.$$"
        local urls=(
            "${SCRIPT_URL:-}"
            "https://raw.githubusercontent.com/jks8516/pve-scripts/main/pve-install-buckclips.sh?v=$(date +%s%N)"
            "https://jks8516.github.io/pve-scripts/pve-install-buckclips.sh?v=$(date +%s%N)"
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
    local inject=(--inside --port "$APP_PORT" --repo "$REPO" --branch "$BRANCH")
    [[ $ASK -eq 0 ]] && inject+=(--yes)
    local rc=0
    pct exec "$CTID" -- bash -s -- "${inject[@]}" <"$self" || rc=$?
    if [[ $rc -eq 0 ]]; then
        # IP를 호스트에서 직접 조회
        local ip=""
        ip=$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}') || true
        if [[ -z "$ip" ]]; then
            ip=$(pct exec "$CTID" -- ip -4 -o addr show scope global 2>/dev/null \
                | awk '{print $4}' | cut -d/ -f1 | grep -v '^127\.' | head -n1) || true
        fi
        echo ""
        echo -e "${GREEN}══════════════════════════════════════════════════${RESET}"
        echo -e "${GREEN}  ✔ buckclips 설치 완료 (CT ${CTID} ${CT_NAME})${RESET}"
        echo -e "${GREEN}══════════════════════════════════════════════════${RESET}"
        if [[ -n "$ip" ]]; then
            echo -e "  ${YELLOW}웹 화면:${RESET}  http://${ip}:${APP_PORT}"
        else
            echo -e "  ${YELLOW}웹 화면:${RESET}  http://CT-IP:${APP_PORT} ${YELLOW}(IP 조회 실패 — GUI 요약 탭에서 확인)${RESET}"
        fi
        if [[ "${BOUND:-0}" == "1" ]]; then
            echo -e "  ${CYAN}데이터(호스트):  /var/lib/vz/${APP_NAME}-${CTID}-data${RESET}"
        else
            echo -e "  ${CYAN}데이터(CT 안):  ${APP_DIR}/buckclips-projects${RESET}"
        fi
        echo -e "  ${CYAN}API 키:        웹 UI ⚙️ 설정 (OpenRouter 등 1개면 충분)"
        echo -e "  ${YELLOW}⚠ 로그인 없음 — 집 안 네트워크에서만 사용하세요."
        echo -e "  ${CYAN}업데이트:      같은 명령 재실행 (git pull + uv sync)"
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

} # MUST BE THE LAST LINE OF THE FILE. DON NOT REMOVE THE BOTTOM LINE # MUST BE THE LAST LINE OF THE FILE. DON NOT REMOVE THE BOTTOM LINE
