#!/usr/bin/env bash
# ============================================================================
#  VODRecorder 설치 스크립트 (Proxmox용)
#  https://github.com/PCBiS/VODRecorder — 치지직·유튜브·씨미 녹화기
#
#  PVE 호스트에서 실행하면 LXC 생성부터 설치까지 한 번에 합니다.
#  (Debian 13 컨테이너 생성 → 안에서 Docker/Compose 설치 → 허브+플랫폼 실행)
#  이미 컨테이너가 있으면 설치/업데이트만 재실행합니다.
#
#  사용법:
#    bash pve-install-vodrecorder.sh                     # CT 생성 + 허브+3플랫폼+채팅
#    bash pve-install-vodrecorder.sh 210                 # CT ID 지정
#    bash pve-install-vodrecorder.sh 210 --recreate-ct   # 기존 CT 파기 후 새로
#    bash pve-install-vodrecorder.sh 210 --no-chat       # 채팅 작업기 제외
#    bash pve-install-vodrecorder.sh --reencode          # + 재인코딩(로컬 빌드)
#    bash pve-install-vodrecorder.sh --watch             # + 자동시청(실험적, Chrome 빌드)
#    bash pve-install-vodrecorder.sh --skip-install      # CT 생성만
#
#  옵션:
#    --ct-storage <저장소>  CT 저장소 (자동 탐지)
#    --bridge <브리지>      네트워크 브리지 (기본: 기본게이트웨이 브리지)
#    --cores <N>            코 수 (기본 2)
#    --memory <MB>          메모리 (기본 2048)
#    --disk <G>             디스크 GB (기본 16)
#    --port <N>             허브 공개 포트 (기본 8080)
#    --no-chat              치지직 채팅 작업기 제외 (기본 포함)
#    --reencode             재인코딩 작업기 추가
#    --watch                자동 시청 작업기 추가 (실험적)
#    --skip-install         LXC 생성만 하고 설치 생략
#    --recreate-ct          이미 있으면 파기 후 재생성
#
#  환경변수:
#    VODR_CHAT=0|VODR_REENCODE=1|VODR_WATCH=1|VODR_PORT|VODR_VERSION|VODR_BRANCH
#    VODR_CT_ID|VODR_CT_STORAGE|VODR_BRIDGE|VODR_CORES|VODR_MEMORY|VODR_DISK_GB
#    VODR_SCRIPT_URL    LXC 안에서 받아올 이 스크립트 URL (기본: GitHub Pages)
#
#  참고: LXC 안에서 직접 실행해도 동작합니다(--inside 자동). 채팅 수집은
#       'VODRecorder' 저장소 폴더를 읽어 로그로 남기므로 해당 폴더 접근이
#       필요한 계정(기본: 스트리머 본인)의 세션 키가 있어야 합니다.
#       자동 시청(--watch)은 Chrome 이미지를 빌드하며 무거워서 기본 제외.
# ============================================================================
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "root로 실행하세요 (curl ... | sudo bash)"; exit 1; }

# ── 설정 (CLI/환경변수) ─────────────────────────────────────────────────────
VMID="${VODR_CT_ID:-}"
CT_STORAGE="${VODR_CT_STORAGE:-}"
BRIDGE="${VODR_BRIDGE:-}"
CORES="${VODR_CORES:-2}"
MEMORY="${VODR_MEMORY:-2048}"
DISK_GB="${VODR_DISK_GB:-16}"
PORT="${VODR_PORT:-8080}"
VERSION="${VODR_VERSION:-latest}"
BRANCH="${VODR_BRANCH:-main}"
CHAT="${VODR_CHAT:-1}"
REENCODE="${VODR_REENCODE:-0}"
WATCH="${VODR_WATCH:-0}"
RECREATE=0
SKIP_INSTALL=0
INSIDE=0
URL_DEFAULT="https://jks8516.github.io/pve-scripts/pve-install-vodrecorder.sh"
SCRIPT_URL="${VODR_SCRIPT_URL:-$URL_DEFAULT}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    [0-9]*)     VMID="$1"; shift ;;
    --ct-storage) CT_STORAGE="$2"; shift 2 ;;
    --bridge)   BRIDGE="$2"; shift 2 ;;
    --cores)    CORES="$2"; shift 2 ;;
    --memory)   MEMORY="$2"; shift 2 ;;
    --disk)     DISK_GB="$2"; shift 2 ;;
    --port)     PORT="$2"; shift 2 ;;
    --no-chat)  CHAT=0; shift ;;
    --reencode) REENCODE=1; shift ;;
    --watch)    WATCH=1; shift ;;
    --skip-install) SKIP_INSTALL=1; shift ;;
    --recreate-ct) RECREATE=1; shift ;;
    --inside)   INSIDE=1; shift ;;
    *) echo "알 수 없는 옵션: $1"; exit 1 ;;
  esac
done

# LXC 안에서 스스로 도는 경우(--inside)는 호스트 로직 건너뜀
if [[ $INSIDE -eq 0 ]] && ! command -v pct &>/dev/null; then
  echo "'pct'가 없습니다 — PVE 호스트에서 실행 중이 아닌 것 같습니다."
  echo "LXC 안에서 직접 실행하는 경우: curl -fsSL $URL_DEFAULT | VODR_CHAT=$CHAT bash"
  exit 1
fi

C_GREEN='\033[0;32m'; C_YELLOW='\033[1;33m'; C_BLUE='\033[0;34m'; C_RESET='\033[0m'
ok()   { echo -e "${C_GREEN}[OK]${C_RESET} $*"; }
warn() { echo -e "${C_YELLOW}[!]${C_RESET} $*"; }
info() { echo -e "${C_BLUE}[*]${C_RESET} $*"; }
section() { echo; echo -e "${C_BLUE}══ $* ══${C_RESET}"; }

# ============================================================================
#  [호스트] LXC 생성 + 안에서 재실행
# ============================================================================
host_mode() {
  local CT_NAME="vodrecorder"

  section "VODRecorder — PVE 설치"
  [[ -n "$VMID" ]] || { VMID=210; info "CT ID 미지정 → 기본 $VMID 사용 (첫 인자로 변경 가능)"; }

  # CT ID 처리
  if pct status "$VMID" &>/dev/null; then
    if [[ $RECREATE -eq 1 ]]; then
      warn "CT $VMID 존재 → --recreate-ct: 파기 후 재생성"
      pct stop "$VMID" 2>/dev/null || true
      sleep 2
      pct destroy "$VMID" --purge 1
    else
      info "CT $VMID 이미 존재 → 설치/업데이트만 실행 (재생성은 --recreate-ct)"
      SKIP_INSTALL=0
    fi
  else
    section "LXC 생성 (CT $VMID)"
    # CT 디스크 저장소 탐지 — 컨테이너 디스크(images/rootdir)를 담을 수 있는 것만
    if [[ -z "$CT_STORAGE" ]]; then
      local DISK_CANDS
      DISK_CANDS=$( { pvesm status -content images 2>/dev/null; pvesm status -content rootdir 2>/dev/null; } \
        | awk 'NR>1 && $3=="active"{print $1}' | sort -u)
      for s in local-lvm local-zfs $DISK_CANDS; do
        if grep -qx "$s" <<<"$DISK_CANDS"; then CT_STORAGE="$s"; break; fi
      done
    fi
    [[ -n "$CT_STORAGE" ]] || { echo "컨테이너 디스크를 담을 수 있는 저장소가 없습니다 (--ct-storage 지정)"; exit 1; }
    # 템플릿(vztmpl) 저장소 탐지 — 보통 local (CT 디스크 저장소와 달라도 됨)
    local TPL_CANDS TPL_STORAGE
    TPL_CANDS=$(pvesm status -content vztmpl 2>/dev/null | awk 'NR>1 && $3=="active"{print $1}')
    if grep -qx local <<<"$TPL_CANDS"; then TPL_STORAGE=local; else TPL_STORAGE=$(head -1 <<<"$TPL_CANDS"); fi
    [[ -n "$TPL_STORAGE" ]] || { echo "vztmpl(템플릿) 저장소가 없습니다"; exit 1; }
    # Debian 템플릿 탐지(12/3 standard, 최신) — 없으면 pveam으로 receive
    find_tpl() {
      pvesm list "$TPL_STORAGE" --content vztmpl 2>/dev/null \
        | grep -oE "${TPL_STORAGE}:vztmpl/[^[:space:]]*debian-1[23]-standard[^[:space:]]*" | sort | tail -1
    }
    local TPL_VOL
    TPL_VOL=$(find_tpl || true)
    if [[ -z "$TPL_VOL" ]]; then
      info "Debian 템플릿 없음 — pveam에서 받아옵니다"
      command -v pveam &>/dev/null || { echo "pveam 없음 — 수동으로 Debian 템플릿을 받아주세요"; exit 1; }
      pveam update
      local AVAIL
      AVAIL=$(pveam available --section system | awk '$2 ~ /^debian-1[23]-standard/{v=$2} END{print v}')
      [[ -n "$AVAIL" ]] || { echo "pveam 목록에 Debian 이미지가 없습니다"; exit 1; }
      pveam download "$TPL_STORAGE" "$AVAIL"
      TPL_VOL=$(find_tpl || true)
      [[ -n "$TPL_VOL" ]] || { echo "받은 템플릿 경로를 찾지 못했습니다: $AVAIL"; exit 1; }
    fi
    # 브리지 탐지
    [[ -n "$BRIDGE" ]] || BRIDGE=$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    [[ -n "$BRIDGE" ]] || { echo "브리지를 찾지 못했습니다 (--bridge 지정)"; exit 1; }

    info "ct $VMID 생성: 템플릿=$(basename "$TPL_VOL")($TPL_STORAGE), 디스크저장소=$CT_STORAGE, 브리지=$BRIDGE, ${CORES}코어/${MEMORY}MB/${DISK_GB}G (비특권+nesting)"
    pct create "$VMID" "$TPL_VOL" \
      --hostname "$CT_NAME" \
      --unprivileged 1 --features nesting=1 \
      --cores "$CORES" --memory "$MEMORY" --swap 512 \
      --net0 "name=eth0,bridge=$BRIDGE,ip=dhcp" \
      --storage "$CT_STORAGE" --rootfs "${CT_STORAGE}:${DISK_GB}" \
      --onboot 1
    pct start "$VMID"
    info "네트워크 대기..."
    local i
    for i in $(seq 1 30); do
      pct exec "$VMID" -- bash -c 'ping -c1 -W2 1.1.1.1 &>/dev/null || getent hosts debian.org' &>/dev/null && break
      sleep 2
    done
    [[ $i -le 30 ]] || { warn "LXC 네트워크 확인 실패 — 설치를 건너뜁니다. 확인 후 재실행하세요"; exit 1; }
    ok "LXC $VMID 준비 완료"
  fi

  if [[ $SKIP_INSTALL -eq 1 ]]; then
    echo
    info "--skip-install: 설치 생략. 설치할 때 이 스크립트를 다시 실행하세요."
    exit 0
  fi

  section "LXC 안에서 설치 실행"
  local ENVSTR="VODR_CT_ID=$VMID VODR_CHAT=$CHAT VODR_REENCODE=$REENCODE VODR_WATCH=$WATCH VODR_PORT=$PORT VODR_VERSION=$VERSION VODR_BRANCH=$BRANCH VODR_SCRIPT_URL=$SCRIPT_URL"
  # 스크립트 자체를 pipe로 컨테이너에 주입 (curl|bash로 실행돼 $0가 파일이 아닐 수 있음 —
  # 호스트에서 자체 복사본을 만들어 씀. 신규 컨테이너엔 curl이 없어 컨테이너 내 재다운로드는 실패한다)
  local SELF_FILE="$0"
  if [[ ! -f "$SELF_FILE" || "$SELF_FILE" == "bash" ]]; then
    SELF_FILE=$(mktemp /tmp/vodrecorder-install.XXXXXX.sh)
    curl -fsSL "$SCRIPT_URL" -o "$SELF_FILE" \
      || { echo "스크립트 자체 다운로드 실패: $SCRIPT_URL — 파일을 받아 실행하세요"; exit 1; }
  fi
  if ! pct exec "$VMID" -- env $ENVSTR bash -s -- --inside < "$SELF_FILE"; then
    echo
    echo "컨테이너 내 설치가 실패했습니다. 로그: pct exec $VMID -- tail -60 /opt/vodrecorder/install.log"
    exit 1
  fi

  local ip
  ip=$(pct exec "$VMID" -- hostname -I 2>/dev/null | awk '{print $1}')
  echo
  ok "설치 완료"
  echo
  echo "  대시보드:    http://${ip:-<컨테이너 IP>}:$PORT"
  echo "  설정 코드:   pct exec $VMID -- tail -40 /opt/vodrecorder/install.log"
  echo
  echo "  관리:        pct exec $VMID -- vodrecorder status   (restart/logs/update)"
  echo "  LXC 관리:    pct start|stop|restart $VMID"
}

# ============================================================================
#  [인사이드] Docker + 스택 설치 (LXC 안에서 root)
# ============================================================================
inside_mode() {
  export DEBIAN_FRONTEND=noninteractive
  BASE=/opt/vodrecorder

  section "필수 도구"
  apt-get update -qq
  apt-get install -y -qq curl ca-certificates git jq openssl passwd >/dev/null

  section "Docker + Compose 확인"
  if ! command -v docker &>/dev/null; then
    info "Docker CE 설치 중..."
    curl -fsSL https://get.docker.com | bash
  fi
  systemctl enable --now docker >/dev/null 2>&1 || true
  docker compose version >/dev/null 2>&1 || { echo "docker compose 플러그인이 없습니다"; exit 1; }
  ok "Docker 준비됨"

  section "VODRecorder 소스 준비 ($VERSION)"
  mkdir -p "$BASE"
  # latest → GitHub Releases/latest로 실제 태그 해석 후 클론
  # (shallow 클론엔 태그가 없어서 로컬 git tag 탐색은 동작하지 않는다)
  if [[ "$VERSION" == "latest" ]]; then
    VER_TAG=$(curl -fsSL https://api.github.com/repos/PCBiS/VODRecorder/releases/latest 2>/dev/null | jq -r '.tag_name // empty')
    if [[ -z "$VER_TAG" ]]; then
      VER_TAG=$(git ls-remote --tags https://github.com/PCBiS/VODRecorder.git 2>/dev/null \
        | awk -F/ '{print $NF}' | grep -v '\^{}$' | sort -V | tail -1)
    fi
    VER_TAG=${VER_TAG:-"$BRANCH"}
  else
    VER_TAG="$VERSION"
  fi
  if [[ ! -d "$BASE/repo/.git" ]]; then
    git clone --depth 1 --branch "$VER_TAG" "https://github.com/PCBiS/VODRecorder.git" "$BASE/repo"
  else
    cd "$BASE/repo"
    if [[ "$VER_TAG" == "$BRANCH" ]]; then
      git fetch --depth 1 origin "$BRANCH" >/dev/null 2>&1 || true
      git checkout -q FETCH_HEAD 2>/dev/null || true
    else
      git fetch --depth 1 origin "refs/tags/$VER_TAG:refs/tags/$VER_TAG" >/dev/null 2>&1 || true
      git checkout -q "$VER_TAG" 2>/dev/null || git checkout -q "origin/$BRANCH" 2>/dev/null || true
    fi
  fi
  cd "$BASE/repo"
  ok "체크아웃: $(git describe --tags --always 2>/dev/null || echo "$VER_TAG")"

  # latest였고 훅에서 다시 확인할 수 있게 저장소 기본 브랜치로 리모트 남겨둠
  REMOTE_DEFAULT=$(git remote show origin 2>/dev/null | sed -n 's/.*HEAD branch: //p')
  REMOTE_DEFAULT=${REMOTE_DEFAULT:-"$BRANCH"}

  section "폴더 + 권한 (컨테이너 UID 10001)"
  PLATFORMS="chzzk youtube soop"
  for p in $PLATFORMS; do
    mkdir -p "$BASE/data/$p" "$BASE/tmp/$p"
  done
  [[ $CHAT -eq 1 ]] && { mkdir -p "$BASE/chatq" "$BASE/chat"; chmod 700 "$BASE/chatq" "$BASE/chat"; }
  chown -R 10001:10001 "$BASE/data" "$BASE/tmp" "$BASE/chatq" "$BASE/chat" 2>/dev/null || true
  ok "폴더 준비 완료"

  section ".env — 시크릿 생성"
  if [[ -f "$BASE/repo/.env" ]] && grep -q '^LINK_SECRET_KEY=' "$BASE/repo/.env" 2>/dev/null; then
    ok "이미 .env 존재 → 유지"
  else
    umask 077
    {
      echo "LINK_SECRET_KEY=$(openssl rand -hex 32)"
      echo "LINK_SECRET_FINGERPRINT=$(openssl rand -hex 16)"
    } > "$BASE/repo/.env"
    umask 022
    ok ".env 생성"
  fi

  section "compose — 포트 열기"
  COMPOSE="$BASE/repo/compose.yaml"
  # 기본 127.0.0.1 바인딩(또는 열린 기본값 0.0.0.0:8080) → 지정한 포트로 개방
  sed -i "s/\"127\.0\.0\.1:8080:8080\"/\"0.0.0.0:${PORT}:8080\"/; s/\"0\.0\.0\.0:8080:8080\"/\"0.0.0.0:${PORT}:8080\"/" "$COMPOSE"
  grep -q "\"0.0.0.0:${PORT}:8080\"" "$COMPOSE" || \
    warn "포트 바인딩 치환 실패 — compose.yaml의 hub 'ports'를 직접 확인하세요 (원하는 값: 0.0.0.0:${PORT}:8080)"

  section "스택 구성 선택"
  OV="-f compose.yaml"
  [[ $CHAT -eq 1 ]]     && OV="$OV -f compose.chat.yaml"
  [[ $REENCODE -eq 1 ]] && OV="$OV -f compose.reencode.yaml"
  [[ $WATCH -eq 1 ]]    && OV="$OV -f compose.watch.yaml"
  [[ $CHAT -eq 1 ]] && info "채팅 작업기 포함 — 녹화된 저장소 폴더의 채팅로그를 보관합니다 (허브에서 '채팅 수집' 토글 필요)"
  [[ $WATCH -eq 1 ]] && warn "자동 시청 작업기 포함 — Chrome 이미지를 로컬 빌드합니다 (최초 수 분)"
  [[ $REENCODE -eq 1 ]] && warn "재인코딩 작업기 포함 — 이미지에 빌드 단계가 있어 최초 수 분"
  info "컨테이너: hub $PLATFORMS ($OV)"

  section "컨테이너 이미지 자동 시작 (systemd 부트 훅)"
  cat > /etc/apt/apt.conf.d/99vodrecorder-enable <<'APTCONF'
DPkg::Post-Invoke {"test -x /usr/local/bin/vodrecorder && (/usr/local/bin/vodrecorder enable >/dev/null 2>&1 &) || true";};
APTCONF
  cat > /etc/cron.@hourly-vodrecorder <<'CRONPKG'
#!/bin/sh
command -v vodrecorder >/dev/null 2>&1 && vodrecorder enable >/dev/null 2>&1
exit 0
CRONPKG
  chmod +x /etc/cron.@hourly-vodrecorder
  ok "이미지 제거/커널 업그레이드 시 자동 복구 훅 설치"

  section "실행 (허브 + 워커)"
  export COMPOSE_PROJECT_NAME=vodrecorder
  # shellcheck disable=SC2086
  docker compose $OV pull
  # shellcheck disable=SC2086
  docker compose $OV up -d --build
  ok "실행 중... (컨테이너 'hub'가 'setup required' 상태일 수 있음)"

  section "vodrecorder 관리 커맨드 설치"
  cat > /usr/local/bin/vodrecorder <<EOF
#!/usr/bin/env bash
# VODRecorder 관리 커맨드 (pve-install-vodrecorder.sh)
BASE="$BASE"
OV="$OV"
export COMPOSE_PROJECT_NAME=vodrecorder
case "\${1:-status}" in
  enable)
    # 이미지 풀/빌드 제거 복구: 볼륨·환경 그대로 재적용 (실행 중이 아니면 무시)
    running=\$(cd "\$BASE/repo" && docker compose \$OV ps -q hub 2>/dev/null | wc -l)
    [ "\$running" = "1" ] || exit 0
    cd "\$BASE/repo" && docker compose \$OV up -d --remove-orphans >/dev/null 2>&1
    exit 0 ;;
  update)
    cd "\$BASE/repo"
    git fetch --tags --depth 1 origin >/dev/null 2>&1
    git fetch --depth 1 origin $REMOTE_DEFAULT >/dev/null 2>&1
    T=\$(git tag --sort=-v:refname | head -1)
    [ -n "\$T" ] || T="origin/$REMOTE_DEFAULT"
    git checkout -f "\$T" >/dev/null 2>&1
    # 포트 바인딩 재적용 (업스트림이 127.0.0.1로 되돌릴 수 있음)
    sed -i 's/- "127\\.0\\.0\\.1:8080:8080"/- "0.0.0.0:$PORT:8080"/' compose.yaml
    sed -i 's/- "0\\.0\\.0\\.0:8080:8080"/- "0.0.0.0:$PORT:8080"/' compose.yaml
    docker compose \$OV pull
    docker compose \$OV up -d --build
    echo "갱신 완료: \$T" ;;
  *)
    cd "\$BASE/repo" && docker compose \$OV \${1:-ps} \${2:-} ;;
esac
EOF
  chmod +x /usr/local/bin/vodrecorder
  vodrecorder enable || true
  ok "vodrecorder 설치: status|logs|restart|update|enable"

  section "설치 보고서"
  sleep 8
  local CODE
  CODE=$(docker compose $OV logs hub 2>/dev/null | grep -oE 'Setup code: .*|[A-Z0-9]{5}-[A-Z0-9]{5}-[A-Z0-9]{5}' | head -1 || true)
  cat > "$BASE/install.log" <<EOF
=== VODRecorder 설치 보고서 ===
버전:            $VER_TAG
컨테이너:        hub $PLATFORMS$([[ $CHAT -eq 1 ]] && echo ' chat(worker)')$([[ $REENCODE -eq 1 ]] && echo ' reencode')$([[ $WATCH -eq 1 ]] && echo ' watch')
데이터:          $BASE/data/{chzzk,youtube,soop} (채팅: $BASE/chat)
대시보드:        http://$(hostname -I 2>/dev/null | awk '{print $1}'):$PORT
EOF
  if [[ -n "$CODE" ]]; then
    echo "설정 코드:      ${CODE#Setup code: }" >> "$BASE/install.log"
  else
    echo "설정 코드:      확인 불가 — 허브 로그 참고" >> "$BASE/install.log"
  fi
  cat "$BASE/install.log"

  echo
  echo "┌──────────────────────────────────────────────────────────────────┐"
  echo "│  다음 단계                                                          │"
  echo "│  1. 위 대시보드 주소로 접속                                         │"
  echo "│  2. 'Setup required' 표시 시 설정 코드로 최초 로그인                │"
  echo "│     pct exec ${VMID:-<CT>} -- vodrecorder logs hub | grep -i setup   │"
  echo "│  3. 설정 → 플랫폼에서 치지직/씨미 세션 키 등록                      │"
  echo "│     (채팅 수집은 'VODRecorder' 폴더 소유 계정 기준으로 읽기)        │"
  echo "│  4. 채널 등록 → 자동 녹화 시작                                      │"
  echo "│                                                                     │"
  echo "│  관리: vodrecorder status | logs hub | restart | update             │"
  echo "└──────────────────────────────────────────────────────────────────┘"
}

if [[ $INSIDE -eq 1 ]]; then inside_mode; else host_mode; fi
