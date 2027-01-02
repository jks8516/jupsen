#!/usr/bin/env bash

# Copyright (c) 2025-2026 jks8516
# License: MIT | https://github.com/jks8516/pve-scripts/raw/main/LICENSE
#
# ══ 새 설치 스크립트 템플릿 ══
# 사용법: 이 파일을 pve-install-<앱이름>.sh로 복사한 아래 TODO를 채우고,
#         README.md 목록 + index.html SCRIPTS에 항목을 추가한 뒤
#         `bash check.sh`로 검사하고 푸시한다 (푸시 시 GitHub Actions도 동일 검사).
#
# 템플릿이 이미 갖고 있는 실전 규약 (check.sh가 강제하는 항목):
#   - LF 개행, SCRIPT_VERSION="연-월-일.번호", set -e
#   - 호스트에서 실행 → LXC 생성 → pct exec으로 스스로 재주입(--inside) 2단계
#   - --rootfs "저장소:용량" 축약 형식 + 저장소 자동 인식 (하드코딩 금지)
#   - pct create 전 umask 022 (027 셸에서 CT /etc가 750으로 오염되는 것 방지)
#   - 컨테이너 이름은 프로그램 이름만 (ct_name_for가 중복일 때만 번호 폴백)
#   - systemctl enable 출력 숨김, whiptail 공식 캐프처 패턴, 요약에 IP 출력
#
# Usage:
#   bash -c "$(wget -qLO - https://jks8516.github.io/pve-scripts/pve-install-myapp.sh)"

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


readonly SCRIPT_VERSION="2027-01-03.4"

# TODO(1): 앱 상수 4개만 바꾼다. APP_SLUG는 소문자 영문 (CT 이름/설명/경로에 쓰인다)
readonly APP_SLUG="myapp"
readonly APP_NAME="MyApp"
readonly APP_PORT="8080"
readonly APP_DIR="/opt/myapp"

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
    # 새고 남은 스피너가 있으면 정리 (msg_info 중복 호출 시 고아 방지)
    local p
    for p in $(jobs -p); do
        kill "$p" 2>/dev/null || true
        wait "$p" 2>/dev/null || true
    done
    echo -ne "$CLEAR_LINE"
}

# 실패 지점을 알려주고 끝낸다. 재실행하면 이어서 설치되는 구조여야 한다.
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

function kill_spinner() {
    if [[ -n "$SPIN_PID" ]]; then
        kill "$SPIN_PID" 2>/dev/null || true
        wait "$SPIN_PID" 2>/dev/null || true
        SPIN_PID=""
    fi
}

function msg_info() {
    kill_spinner
    echo -ne "${YELLOW} i $1 ${RESET}"
    (spinner) 2>/dev/null &
    SPIN_PID=$!
}

function msg_ok() {
    kill_spinner
    echo -e "${CLEAR_LINE}${GREEN} ✔ $1 완료${RESET}"
}

function msg_warn() {
    kill_spinner
    echo -e "${CLEAR_LINE}${YELLOW} ⚠ $1${RESET}"
}

function msg_error() {
    ERROR_SHOWN=1
    kill_spinner
    echo -e "${RED}✖ Error: $1${RESET}"
    exit 1
}

function header_info() {
    echo -e "${GREEN}  ${APP_NAME} installer for Proxmox VE LXC${RESET}"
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
PORT="$APP_PORT"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --inside) INSIDE=1 ;;
        --yes) : ;;
        --port=*) PORT="${1#*=}" ;;
        --disk=*) DISK="${1#*=}" ;;
        --cores=*) CORES="${1#*=}" ;;
        --ram=*) RAM="${1#*=}" ;;
        *) ARG_CTID="$1" ;;
    esac
    shift
done

# 환경변수 프리필 (community-scripts var_* 규약. CLI 인자가 우선)
CTID="${ARG_CTID:-${var_ctid:-}}"
DISK="${var_disk:-$DISK}"
CORES="${var_cpu:-$CORES}"
RAM="${var_ram:-$RAM}"
PORT="${var_port:-$PORT}"

if [[ -n "$CTID" && ! "$CTID" =~ ^[0-9]+$ ]]; then
    msg_error "CTID는 숫자여야 합니다: '$CTID'"
fi

# ==========================================
# 공용 CT/저장소 헬퍼 (실전 검증됨 — 그냥 쓴다)
# ==========================================

# CT가 클러스터 전체 기준으로 존재하는지 (/etc/pve는 공유되므로 모든 노드에서 보임).
# pct status는 로컬 노드만 보이므로 존재 확인에 쓰면 안 된다.
function ct_exists() {
    [[ -f "/etc/pve/lxc/$1.conf" || -f "/etc/pve/qemu-server/$1.conf" ]]
}

# CT가 속한 노드 이름 (/etc/pve 심링크 실체 경로에서 추출)
function ct_node() {
    basename "$(dirname "$(dirname "$(readlink -f "/etc/pve/lxc/$1.conf")")")"
}

# 이 스크립트가 만든 CT인지: description 마크 또는 설치 흔적.
# 재실행 = 업데이트이므로 이 판별이 틀리면 남의 CT를 덮어쓴다.
function is_app_ct() {
    local conf="/etc/pve/lxc/$1.conf"
    [[ -f "$conf" ]] || return 1
    grep -qi "$APP_SLUG" "$conf" && return 0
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

# CT 루트 볼륨 저장소 자동 선택. 저장소 이름 하드코딩(local-lvm 등)은 그 저장소가
# 없는 노드에서 pct create를 255로 죽인다. 우선순위:
# 이 노드 기존 CT들이 실제 쓰는 저장소 > pvesm(active) > storage.cfg 직접 파싱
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

# 저장소 이름을 ROOTFS_STORE에 담는다. pct에는 "저장소:용량GB" 축약 형식으로
# 넘긴다 (맨 숫자만 주면 dir/nfs에서 볼륨명 파싱 오류).
function pick_rootfs() {
    local name type dir_fallback="" lvm_fallback=""

    ROOTFS_STORE=$(store_from_running_cts 2>/dev/null) || true
    [[ -n "$ROOTFS_STORE" ]] && return 0

    while read -r name type; do
        case "$type" in
            lvmthin | zfs) ROOTFS_STORE="$name"; return 0 ;;
            dir) [[ -z "$dir_fallback" ]] && dir_fallback="$name" ;;
            lvm) [[ -z "$lvm_fallback" ]] && lvm_fallback="$name" ;;
        esac
    done < <(pvesm status -content images 2>/dev/null | awk 'NR>1 && $3 == "active" {print $1, $2}')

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

# Debian 12 표준 템플릿: 캐시 재사용, 없으면 목록에서 standard만 골라 다운로드
function ensure_template() {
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
    echo "$template"
}

# ==========================================
# 내부 실행: 컨테이너 안에서 앱 설치
# ==========================================
run_inside() {
    # 배너는 진입점에서만 출력한다 (호스트 → pct exec 재주입 시 두 번 찍히지 않게)

    if ! command -v apt-get &>/dev/null; then
        msg_error "Debian 계열(LXC) 컨테이너 안에서만 설치할 수 있습니다"
    fi
    if ! ping -c1 -W3 deb.debian.org &>/dev/null; then
        msg_error "인터넷 연결이 없습니다 (deb.debian.org ping 실패)"
    fi

    export DEBIAN_FRONTEND=noninteractive
    msg_info "패키지 목록 갱신 중"
    apt-get update &>/dev/null
    apt-get dist-upgrade -y -o Dpkg::Options::="--force-confold" &>/dev/null
    msg_ok "시스템 갱신"

    # TODO(2): 앱이 필요한 패키지 설치
    msg_info "필수 패키지 설치 중"
    apt-get install -y ca-certificates curl cron openssl iputils-ping &>/dev/null
    msg_ok "필수 패키지"

    # TODO(3): 앱 코드 배치 (있으면 갱신 = 재실행이 업데이트가 되도록 만든다)
    # 실전 경험: apt는 되는데 git 통신만 실패하는 노드가 있어 tarball 폴백을 둔다.
    #             재설치 시 보존할 데이터가 APP_DIR 안에 있으면 clear할 때 살려둔다.
    msg_info "${APP_NAME} 코드 배치 중"
    mkdir -p "$APP_DIR"
    msg_ok "${APP_NAME} 코드"

    # TODO(4): systemd 유닛. docker의 restart 정책 상당으로 Restart=always를 준다.
    # 설정은 EnvironmentFile로 분리하고, 재실행(업데이트) 때는 enable --now가
    # 이미 떠 있는 서비스를 재시작하지 않으므로 restart를 명시한다.
    cat >/etc/systemd/system/"$APP_SLUG".service <<EOF
[Unit]
Description=${APP_NAME}
After=network-online.target

[Service]
Type=simple
WorkingDirectory=${APP_DIR}
Environment=PORT=${PORT}
ExecStart=/bin/true
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload

    msg_info "${APP_NAME} 서비스 시작 중"
    if ! systemctl restart "$APP_SLUG" &>/dev/null; then
        journalctl -u "$APP_SLUG" --no-pager | tail -n 20
        msg_error "${APP_NAME} 서비스 시작 실패 (위 journal 로그 참고)"
    fi
    systemctl enable "$APP_SLUG" &>/dev/null || true
    msg_ok "${APP_NAME} 서비스 시작 (systemd)"

    # 헬스체크가 있으면 여기서 대기. 실패 시 로그를 보여주고 끝낸다.
    # for _ in $(seq 1 30); do curl -fsS -m 3 "http://127.0.0.1:${PORT}/healthz" && break; sleep 2; done

    # 최종 요약: IP 없이 끝내면 설치하고도 접속을 못 찾는다
    local ip
    ip=$(hostname -I | awk '{print $1}')
    echo ""
    echo -e "${GREEN}✔ ${APP_NAME} 설치 완료${RESET}"
    echo -e "  ${YELLOW}접속:${RESET} http://${ip}:${PORT}"
    echo -e "  ${YELLOW}로그:${RESET} journalctl -u ${APP_SLUG} -f"
    echo ""
}

# ==========================================
# 호스트 실행: LXC 생성 후 내부로 재주입
# ==========================================
run_host() {
    header_info

    if ! command -v pvesh &>/dev/null; then
        # 컨테이너 안에서 직접 실행된 경우
        run_inside
        exit 0
    fi

    # 기본 CTID는 클러스터 전 기준 다음 빈 번호
    if [[ -z "$CTID" ]]; then
        CTID=$(pvesh get /cluster/nextid 2>/dev/null || echo "201")
        [[ "$CTID" =~ ^[0-9]+$ ]] || CTID="201"
    fi

    # 번호가 다른 용도의 컨테이너면 다음 빈 번호로 (이 스크립트가 만든 CT면 재사용)
    if ct_exists "$CTID" && ! is_app_ct "$CTID"; then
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
    echo "  CTID: $CTID | 디스크: ${DISK}GB | CPU: $CORES | RAM: ${RAM}MB | 포트: $PORT (v$SCRIPT_VERSION)"
    echo ""

    if ! ct_exists "$CTID"; then
        msg_info "LXC 컨테이너 생성 중 (CT $CTID)"
        local template
        template=$(ensure_template)

        ROOTFS_STORE=""
        pick_rootfs || msg_error "CT 볼륨을 만들 저장소(content=images)가 없습니다. 'pvesm status'로 저장소를 확인하세요"
        msg_info "루트 볼륨 저장소: ${ROOTFS_STORE} (${DISK}GB)"

        # pct create는 호출자 umask로 템플릿을 추출한다. 027 같은 셸에서 돌리면
        # 컨테이너 /etc가 750이 되어 내부 apt가 깨진다 → 생성 동안만 022.
        local create_log="/tmp/${APP_SLUG}-create-$$.log"
        local prev rc CT_NAME
        prev=$(umask)
        rc=0
        umask 022
        CT_NAME=$(ct_name_for "$APP_SLUG" "$CTID")
        run_pct_create "$create_log" "$CTID" "local:vztmpl/${template}" \
            --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$RAM" --swap 512 \
            --name "$CT_NAME" --hostname "$CT_NAME" \
            --rootfs "${ROOTFS_STORE}:${DISK}" \
            --net0 name=eth0,bridge=vmbr0,ip=dhcp --nameserver "$CT_NS" \
            --description "${APP_NAME} - ${APP_SLUG} installer" --onboot 1 \
            >"$create_log" 2>&1 || rc=$?
        umask "$prev"
        if [[ $rc -ne 0 ]]; then
            # 생성 사이에 다른 프로세스가 번호를 채운 경우(TOCTOU) → 빈 번호로 1회 재시도
            if grep -qiE 'already exists|already in use' "$create_log"; then
                CTID=$(next_free_ctid "$((CTID + 1))")
                msg_warn "CTID 선점 발생. CT $CTID 으로 재시도"
                umask 022
                rc=0
                CT_NAME=$(ct_name_for "$APP_SLUG" "$CTID")
                run_pct_create "$create_log" "$CTID" "local:vztmpl/${template}" \
                    --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$RAM" --swap 512 \
                    --name "$CT_NAME" --hostname "$CT_NAME" \
                    --rootfs "${ROOTFS_STORE}:${DISK}" \
                    --net0 name=eth0,bridge=vmbr0,ip=dhcp --nameserver "$CT_NS" \
                    --description "${APP_NAME} - ${APP_SLUG} installer" --onboot 1 \
                    >"$create_log" 2>&1 || rc=$?
                umask "$prev"
            fi
            [[ $rc -ne 0 ]] && {
                echo ""
                cat "$create_log"
                msg_error "LXC 컨테이너 생성 실패 (CT $CTID)"
            }
        fi
        rm -f "$create_log"
        msg_ok "LXC 컨테이너 생성"
    else
        echo -e "  ${YELLOW}이미 컨테이너 CT $CTID 가 존재합니다. 설정을 적용합니다.${RESET}"
    fi

    # 리소스/이름 재적용 (예전에 번호 접미사로 만들어진 CT의 이름도 여기서 고친다)
    pct set "$CTID" --cores "$CORES" --memory "$RAM" --onboot 1 \
        --name "$(ct_name_for "$APP_SLUG" "$CTID")" \
        --hostname "$(ct_name_for "$APP_SLUG" "$CTID")" \
        --description "${APP_NAME} - ${APP_SLUG} installer" 2>/dev/null || true

    msg_info "컨테이너 시작 중"
    pct status "$CTID" | grep -q running || pct start "$CTID"
    for _ in $(seq 1 30); do
        if pct exec "$CTID" -- ping -c1 -W2 deb.debian.org &>/dev/null; then
            break
        fi
        sleep 1
    done
    msg_ok "컨테이너 실행 중"

    # 스스로 컨테이너 안에서 다시 실행.
    # bash -c "$(wget ...)"로 실행되면 $0이 파일이 아니라서 URL에서 다시 받아야 하는데,
    # 캐시/전처리로 깨진 사본이 들어오면 CT 안에서 의미불명 오류가 나므로
    # CR 혼입·구문까지 검사한다.
    local self=""
    if [[ -f "$0" ]]; then
        self="$0"
    else
        self="/tmp/${APP_SLUG}-self.$$"
        local urls=(
            "${SCRIPT_URL:-}"
            "https://raw.githubusercontent.com/jks8516/pve-scripts/main/pve-install-${APP_SLUG}.sh?v=$(date +%s%N)"
            "https://jks8516.github.io/pve-scripts/pve-install-${APP_SLUG}.sh?v=$(date +%s%N)"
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

    echo ""
    echo -e "  ${YELLOW}설치를 컨테이너 안에서 계속합니다...${RESET}"
    echo ""
    local rc=0
    pct exec "$CTID" -- bash -s -- --inside --port "$PORT" <"$self" || rc=$?
    [[ $rc -eq 0 ]] && echo -e "${GREEN}✔ 설치 절차 종료 (CT ${CTID})${RESET}"
    return $rc
}

# ==========================================
# 진입점
# ==========================================
if [[ $INSIDE -eq 1 ]]; then
    run_inside
elif command -v pvesh &>/dev/null; then
    run_host
else
    header_info
    run_inside
fi
