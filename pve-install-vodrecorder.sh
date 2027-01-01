#!/usr/bin/env bash
# ============================================================================
#  VODRecorder 설치 스크립트 (Proxmox LXC용)
#  https://github.com/PCBiS/VODRecorder — 치지직·유튜브·씨미 녹화기
#
#  Debian 12/13 비특권 LXC 안에서 root로 실행합니다.
#  Docker + Compose로 띄웁니다(허브 + 플랫폼 컨테이너, ghcr 공개 이미지).
#
#  [LXC 준비 — PVE 호스트에서]
#    pct create 200 local:vzt-template/debian-13-standard_13.x-1_amd64.tar.zst \
#      --hostname vodrecorder --unprivileged 1 --features nesting=1 \
#      --cores 2 --memory 2048 --swap 512 \
#      --net0 name=eth0,bridge=vmbr0,ip=dhcp
#    pct start 200
#  (non_privileged + nesting=1 필수. feature 키는 keyctl 필요 없음)
#
#  [설치 — LXC 안에서]
#    curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-vodrecorder.sh | bash
#    bash vodrecorder-lxc-install.sh                 # 기본: 허브+3플랫폼
#    VODR_CHAT=1 bash vodrecorder-lxc-install.sh     # + 치지직 채팅 수집
#    VODR_REENCODE=1 bash ...                        # + 재인코딩 작업기(로컬 빌드)
#    VODR_WATCH=1 bash ...                           # + 자동 시청(통나무, Chrome 빌드)
#
#  [환경변수]
#    VODR_VERSION  설치 버전            (기본 0.5.1)
#    VODR_DIR      설치 폴더            (기본 /opt/vodrecorder)
#    VODR_BIND     웹 바인딩 주소       (기본 0.0.0.0, 내부망만 열려면 127.0.0.1)
#    VODR_CHAT / VODR_REENCODE / VODR_WATCH   1이면 해당 확장 추가
#
#  같은 스크립트를 다시 돌리면 업그레이드/재적용이 됩니다:
#    VODR_VERSION=0.5.2 bash vodrecorder-lxc-install.sh
#  이후 관리:  vodrecorder status|logs|restart|stop|start
# ============================================================================
set -euo pipefail

VERSION="${VODR_VERSION:-0.5.1}"
INSTALL_DIR="${VODR_DIR:-/opt/vodrecorder}"
BIND_ADDR="${VODR_BIND:-0.0.0.0}"
SRC_DIR="$INSTALL_DIR/src"
ENABLE_CHAT="${VODR_CHAT:-0}"
ENABLE_REENCODE="${VODR_REENCODE:-0}"
ENABLE_WATCH="${VODR_WATCH:-0}"

log()  { echo -e "\e[1;32m[vodr]\e[0m $*"; }
warn() { echo -e "\e[1;33m[vodr]\e[0m $*"; }
die()  { echo -e "\e[1;31m[vodr]\e[0m $*" >&2; exit 1; }

# ---------------------------------------------------------------- 사전 점검 -
[ "$(id -u)" -eq 0 ] || die "root로 실행하세요 (LXC 안에서 sudo -i 후 실행)"
grep -qi 'debian' /etc/os-release || die "Debian 12/13 LXC에서만 시험했습니다"
ARCH="$(uname -m)"
[ "$ARCH" = "x86_64" ] || warn "x86_64가 아닙니다($ARCH). 공개 이미지는 amd64이고, 자동 시청(--watch)은 amd64 전용입니다"

# ------------------------------------------------------------ Docker 설치 --
if ! command -v docker >/dev/null 2>&1; then
    log "Docker 설치 중..."
    apt-get update -qq
    apt-get install -y -qq ca-certificates curl gnupg git openssl >/dev/null
    curl -fsSL https://get.docker.com | sh >/dev/null 2>&1 || die "Docker 설치 실패"
else
    log "Docker 이미 설치됨: $(docker --version)"
    apt-get update -qq
    apt-get install -y -qq ca-certificates curl gnupg git openssl >/dev/null
fi
docker compose version >/dev/null 2>&1 || die "docker compose 플러그인이 없습니다"
systemctl enable --now docker >/dev/null 2>&1 || true

# compose가 tmpfs/read_only/seccomp를 쓰려면 문제가 없는지 한 번 확인
if ! grep -q 'capabilities' /proc/self/status 2>/dev/null; then
    warn "/proc/self/status에 capabilities가 없습니다. LXC 기능이 비정상일 수 있습니다(nesting=1 확인)"
fi

# ------------------------------------------------------------ 파일 배치 ----
log "VODRecorder v$VERSION 소스 받기"
mkdir -p "$INSTALL_DIR"
if [ -d "$SRC_DIR/.git" ]; then
    git -C "$SRC_DIR" fetch --depth 1 origin "refs/tags/v$VERSION:refs/tags/v$VERSION" 2>/dev/null \
        || git -C "$SRC_DIR" fetch --tags --force
    git -C "$SRC_DIR" checkout -q "v$VERSION"
else
    rm -rf "$SRC_DIR"
    git clone --depth 1 --branch "v$VERSION" https://github.com/PCBiS/VODRecorder "$SRC_DIR"
fi

# compose 예시를 설치 폴더 루트에 둔다(상대 경로 ./vodrecorder, ./recordings를 씀)
for f in compose.yaml compose.chat.yaml compose.reencode.yaml compose.watch.yaml Dockerfile.worker Dockerfile.ssalmuk Dockerfile.ssalmuk-proxy pyproject.toml README.md LICENSE THIRD_PARTY_NOTICES requirements.txt; do
    [ -f "$SRC_DIR/$f" ] && cp -f "$SRC_DIR/$f" "$INSTALL_DIR/$f"
done
[ -d "$INSTALL_DIR/seccomp" ] || cp -r "$SRC_DIR/seccomp" "$INSTALL_DIR/seccomp"
[ -d "$INSTALL_DIR/vendor" ]  || cp -r "$SRC_DIR/vendor"  "$INSTALL_DIR/vendor" 2>/dev/null || true
# 재인코딩/시청 작업기는 Dockerfile.worker 등이 "현재 폴더 = 저장소 루트"를 전제로 빌드한다.
# 저장소 자체를 src에 두므로, 빌드는 src 폴더에서 하고 이미지 이름만 맞춘다(아래 up 단계 참조).

# 웹 바인딩: 기본 compose는 127.0.0.1만 여는데, 컨테이너 안에서 쓰는 LXC라 내부망 기본 개방
sed -i "s|\"127.0.0.1:8080:8080\"|\"${BIND_ADDR}:8080:8080\"|" "$INSTALL_DIR/compose.yaml"

# ------------------------------------------------------------ 폴더와 권한 --
log "데이터 폴더 만들기 (컨테이너 안 실행 사용자 = UID 10001)"
mkdir -p "$INSTALL_DIR"/vodrecorder/data/{hub,chzzk,youtube,cime} \
         "$INSTALL_DIR"/vodrecorder/logs/{hub,chzzk,youtube,cime} \
         "$INSTALL_DIR"/recordings/{chzzk,youtube,cime}
CHOWN_DIRS=("$INSTALL_DIR/vodrecorder" "$INSTALL_DIR/recordings")

if [ "$ENABLE_CHAT" = "1" ]; then
    mkdir -m 700 -p "$INSTALL_DIR/chatq" "$INSTALL_DIR/chat"
    CHOWN_DIRS+=("$INSTALL_DIR/chatq" "$INSTALL_DIR/chat")
fi
if [ "$ENABLE_REENCODE" = "1" ]; then
    mkdir -p "$INSTALL_DIR/reencode-queue" "$INSTALL_DIR/recordings/.reencode-staging"
    CHOWN_DIRS+=("$INSTALL_DIR/reencode-queue")
fi
if [ "$ENABLE_WATCH" = "1" ]; then
    [ "$ARCH" = "x86_64" ] || die "자동 시청(통나무)은 amd64 전용입니다"
    mkdir -m 700 -p "$INSTALL_DIR/watchq" "$INSTALL_DIR/watch-data"
    CHOWN_DIRS+=("$INSTALL_DIR/watchq" "$INSTALL_DIR/watch-data")
fi
for d in "${CHOWN_DIRS[@]}"; do chown -R 10001:10001 "$d"; done

# ------------------------------------------------------------------ .env ---
ENV_FILE="$INSTALL_DIR/.env"
if [ ! -f "$ENV_FILE" ]; then
    log ".env 생성 (허브↔플랫폼 공유 비밀)"
    (umask 077; for p in CHZZK YOUTUBE CIME; do
        echo "LINK_SECRET_$p=$(openssl rand -hex 32)"
    done > "$ENV_FILE")
else
    log ".env 이미 존재 — 그대로 유지"
fi

# ------------------------------------------------------ 활성 확장 목록 저장 -
COMPOSE_FILES=(-f compose.yaml)
BUILD_ARGS=()
[ "$ENABLE_CHAT" = "1"    ] && COMPOSE_FILES+=(-f compose.chat.yaml)
[ "$ENABLE_REENCODE" = "1" ] && COMPOSE_FILES+=(-f compose.reencode.yaml)
[ "$ENABLE_WATCH" = "1"   ] && COMPOSE_FILES+=(-f compose.watch.yaml)
printf '%s\n' "${COMPOSE_FILES[@]}" > "$INSTALL_DIR/.enabled"

# --------------------------------------------------------------- 관리 래퍼 --
cat > /usr/local/bin/vodrecorder <<'WRAP'
#!/usr/bin/env bash
# VODRecorder 관리: vodrecorder {status|logs|logs-hub|start|stop|restart|update}
set -euo pipefail
DIR="${VODR_DIR:-/opt/vodrecorder}"
cd "$DIR"
mapfile -t FILES < .enabled
dc() { docker compose "${FILES[@]}" "$@"; }
case "${1:-status}" in
    status)  dc ps ;;
    logs)    dc logs --tail=100 -f ;;
    logs-hub)dc logs --tail=200 hub ;;
    start)   dc up -d ;;
    stop)    dc down ;;
    restart) dc restart ;;
    update)
        V="${2:?예: vodrecorder update 0.5.2}"
        git -C "$DIR/src" fetch --depth 1 origin "refs/tags/v${V}:refs/tags/v${V}" 2>/dev/null \
            || git -C "$DIR/src" fetch --tags --force
        git -C "$DIR/src" checkout -q "v${V}"
        VODR_VERSION="$V" bash "$DIR/install.sh"
        ;;
    *) dc "$@" ;;
esac
WRAP
chmod +x /usr/local/bin/vodrecorder
cp -f "$0" "$INSTALL_DIR/install.sh" 2>/dev/null || true

# ---------------------------------------------------------------- 띄우기 --
cd "$INSTALL_DIR"
log "이미지 받기 및 컨테이너 시작"
# 로컬 빌드 확장: 저장소 루트(src)에서 빌드하되 이미지를 compose가 기대하는 이름으로 만든다
if [ "$ENABLE_REENCODE" = "1" ]; then
    log "재인코딩 작업기 이미지 빌드"
    docker build -f "$SRC_DIR/Dockerfile.worker" -t vodrecorder-reencode:local "$SRC_DIR" >/dev/null
fi
if [ "$ENABLE_WATCH" = "1" ]; then
    log "자동 시청 작업기+프록시 이미지 빌드 (Chrome 포함, 몇 분 걸림)"
    docker build -f "$SRC_DIR/Dockerfile.ssalmuk-proxy" -t vodrecorder-watch-proxy:local "$SRC_DIR" >/dev/null
    docker build -f "$SRC_DIR/Dockerfile.ssalmuk" -t vodrecorder-watch:local \
        --build-arg "REFRESH=$(date +%Y%m%d)" "$SRC_DIR" >/dev/null
fi
# compose의 build: 블록은 이미지를 그냥 통과시키므로 pull_policy: never와 함께 위 태그로 실행된다
docker compose "${COMPOSE_FILES[@]}" up -d

# --------------------------------------------------------- 설정 코드 안내 --
log "허브 첫 로그 대기 중..."
sleep 8
CODES="$(docker compose "${COMPOSE_FILES[@]}" logs hub 2>/dev/null | grep -Ei '설정 코드|setup code|코드가' || true)"
IP="$(hostname -I 2>/dev/null | awk '{print $1}')"

echo
echo "================================================================"
echo "  VODRecorder v$VERSION 설치 완료"
if [ "$BIND_ADDR" = "0.0.0.0" ]; then
    echo "  웹 화면 : http://${IP}:8080   (모든 내부망 개방)"
else
    echo "  웹 화면 : http://127.0.0.1:8080 (이 컨테이너 안에서만. 리버스 프록시 사용 권장)"
fi
[ -n "$CODES" ] && { echo "  ----------------------------------------------------------------"; echo "$CODES"; echo "  (설정 코드는 위 허브 로그에 한 번 찍히고 다시 안 나옵니다)"; }
echo "  ----------------------------------------------------------------"
echo "  관리    : vodrecorder status | logs | logs-hub | restart | stop"
echo "  데이터  : $INSTALL_DIR/recordings"
echo "  업그레이드: 설치 폴더에서 VODR_VERSION=<새버전> bash install.sh"
echo "================================================================"
