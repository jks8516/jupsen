#!/usr/bin/env bash
# ============================================================================
#  VODRecorder 설치 스크립트 (시놀로지 DSM용)
#  https://github.com/PCBiS/VODRecorder — 치지직·유튜브·씨미 녹화기 (Docker Compose)
#
#  DSM 7의 Container Manager(도커) 위에서 실행합니다. SSH로 접속해 실행하세요.
#    ssh admin@NAS_IP
#    sudo bash syno-install-vodrecorder.sh
#
#  [환경변수]
#    VODR_VERSION   설치 버전              (기본 0.5.1)
#    VODR_DIR       설치 폴더              (기본 /volume1/docker/vodrecorder)
#    VODR_PORT      웹 포트                (기본 8080)
#    VODR_CHAT=1    치지직 채팅 수집 작업기 추가 (compose.chat.yaml)
#
#  같은 스크립트를 다시 돌리면 업그레이드/재적용:
#    VODR_VERSION=0.5.2 sudo -E bash syno-install-vodrecorder.sh
#  이후 관리:  vodrecorder-syno status|logs|restart|stop|start
#
#  참고: 자동 시청(통나무 파워, compose.watch.yaml)은 Docker 28+ 기능이 필요해
#        시놀의 구버전 도커에서는 동작하지 않습니다. 채팅·재인코딩은 동작합니다.
# ============================================================================
set -euo pipefail

VERSION="${VODR_VERSION:-0.5.1}"
INSTALL_DIR="${VODR_DIR:-/volume1/docker/vodrecorder}"
PORT="${VODR_PORT:-8080}"
ENABLE_CHAT="${VODR_CHAT:-0}"
RAW="https://raw.githubusercontent.com/PCBiS/VODRecorder/refs/tags/v$VERSION"

log()  { echo -e "\e[1;32m[vodr]\e[0m $*"; }
die()  { echo -e "\e[1;31m[vodr]\e[0m $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "root로 실행하세요: sudo bash $0"
command -v docker >/dev/null 2>&1 || die "도커가 없습니다. 패키지 센터에서 Container Manager를 설치하세요"
docker compose version >/dev/null 2>&1 || docker-compose version >/dev/null 2>&1 \
    || die "docker compose 플러그인이 없습니다 (Container Manager 업데이트 후 재시도)"
dc() { if docker compose version >/dev/null 2>&1; then docker compose "$@"; else docker-compose "$@"; fi; }

# ------------------------------------------------------------ 파일 배치 ----
log "compose 파일 받기 (v$VERSION, 태그 고정)"
mkdir -p "$INSTALL_DIR"
cd "$INSTALL_DIR"
curl -fsSL -o compose.yaml "$RAW/compose.yaml" || die "compose.yaml 받기 실패"
COMPOSE_FILES=(-f compose.yaml)
if [ "$ENABLE_CHAT" = "1" ]; then
    curl -fsSL -o compose.chat.yaml "$RAW/compose.chat.yaml" || die "compose.chat.yaml 받기 실패"
    COMPOSE_FILES+=(-f compose.chat.yaml)
fi
printf '%s\n' "${COMPOSE_FILES[@]}" > .enabled

# 웹 바인딩: 예시는 127.0.0.1만 여는데 NAS 밖에서 쓰려면 열어야 한다
sed -i "s|\"127.0.0.1:8080:8080\"|\"0.0.0.0:${PORT}:8080\"|" compose.yaml

# ------------------------------------------------------------ 폴더와 권한 --
log "데이터 폴더 생성 (컨테이너 실행 사용자 UID 10001)"
mkdir -p "$INSTALL_DIR"/vodrecorder/data/{hub,chzzk,youtube,cime} \
         "$INSTALL_DIR"/vodrecorder/logs/{hub,chzzk,youtube,cime} \
         "$INSTALL_DIR"/recordings/{chzzk,youtube,cime}
CHOWN_DIRS=("$INSTALL_DIR/vodrecorder" "$INSTALL_DIR/recordings")
if [ "$ENABLE_CHAT" = "1" ]; then
    mkdir -m 700 -p "$INSTALL_DIR/chatq" "$INSTALL_DIR/chat"
    CHOWN_DIRS+=("$INSTALL_DIR/chatq" "$INSTALL_DIR/chat")
fi
for d in "${CHOWN_DIRS[@]}"; do chown -R 10001:10001 "$d"; done

# ------------------------------------------------------------------ .env ---
if [ ! -f .env ]; then
    log ".env 생성 (허브↔플랫폼 공유 비밀)"
    (umask 077; for p in CHZZK YOUTUBE CIME; do
        echo "LINK_SECRET_$p=$(openssl rand -hex 32 2>/dev/null || head -c32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    done > .env)
else
    log ".env 이미 존재 — 그대로 유지"
fi

# --------------------------------------------------------------- 관리 래퍼 --
cat > /usr/local/bin/vodrecorder-syno <<WRAP
#!/usr/bin/env bash
set -euo pipefail
cd "$INSTALL_DIR"
mapfile -t FILES < .enabled
dc() { if docker compose version >/dev/null 2>&1; then docker compose "\${FILES[@]}" "\$@"; else docker-compose "\${FILES[@]}" "\$@"; fi; }
case "\${1:-status}" in
    status)   dc ps ;;
    logs)     dc logs --tail=100 -f ;;
    logs-hub) dc logs --tail=200 hub ;;
    start)    dc up -d ;;
    stop)     dc down ;;
    restart)  dc restart ;;
    *)        dc "\$@" ;;
esac
WRAP
chmod +x /usr/local/bin/vodrecorder-syno
cp -f "$0" "$INSTALL_DIR/install.sh" 2>/dev/null || true

# ---------------------------------------------------------------- 띄우기 --
log "이미지 받기 및 컨테이너 시작"
dc up -d

log "허브 첫 로그 대기 중..."
sleep 8
CODES="$(dc logs hub 2>/dev/null | grep -Ei '설정 코드|setup code|코드가' || true)"
IP="$(hostname -I 2>/dev/null | awk '{print $1}')"

echo
echo "================================================================"
echo "  VODRecorder v$VERSION 설치 완료"
echo "  웹 화면 : http://${IP:-NAS_IP}:${PORT}  (방화벽 사용 중이면 ${PORT} 허용)"
[ -n "$CODES" ] && { echo "  ----------------------------------------------------------------"; echo "$CODES"; echo "  (설정 코드는 위 허브 로그에 한 번 찍히고 다시 안 나옵니다)"; }
echo "  ----------------------------------------------------------------"
echo "  관리    : sudo vodrecorder-syno status | logs | logs-hub | restart"
echo "  데이터  : $INSTALL_DIR/recordings"
echo "  업그레이드: VODR_VERSION=<새버전> sudo -E bash $0"
echo "================================================================"
