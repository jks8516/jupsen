# pve-scripts

개인용 [Proxmox VE](https://www.proxmox.com/) helper script 모음입니다. GitHub Pages로 배포됩니다.

## 목록

| 스크립트 | 설명 |
| --- | --- |
| [pve-install-freellmapi.sh](pve-install-freellmapi.sh) | [FreeLLMAPI](https://github.com/tashfeenahmed/freellmapi)(무료 LLM 통합 게이트웨이)를 LXC + Docker로 설치 (포트 3001) |
| [pve-install-chitube.sh](pve-install-chitube.sh) | [ChiTube](https://github.com/aodrha03/chitube)(유튜브·치지직 자동 다운로더/녹화기)를 LXC + Docker Compose로 설치 (포트 8945) |

## FreeLLMAPI 설치 가이드

[community-scripts.org](https://community-scripts.org) 규약을 따른 원라인 인스톨러입니다.
PVE 호스트에서 실행하면 **LXC 컨테이너를 직접 만들고(whiptail로 사양을 물어서),
만들어진 컨테이너 안에서 스스로 다시 실행**되어 설치 전체를 끝냅니다.

### 설치 (PVE 호스트 셸)

```bash
bash -c "$(curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-freellmapi.sh)"
```

실행하면 로고와 버전(`v2027-01-02.12` 이후)이 출력되고, whiptail 화면이 순서대로 나옵니다:

1. **설치 확인** — Yes = 대화형으로 사양 지정, No = 기본값으로 즉시 설치
2. **Container ID** — 비우면 클러스터 전체에서 안 쓰이는 최소 번호 자동 선택
3. **Root Disk Size (GB)** — 비우면 8
4. **CPU Cores** — 비우면 1
5. **Memory (MB)** — 비우면 1024
6. **FreeLLMAPI Port** — 비우면 3001

저장소는 자동 인식을 우선합니다: 이 노드의 기존 컨테이너가 실제 쓰는 rootfs 저장소
(`/etc/pve/lxc/*.conf` + `storage.cfg` 대조) → `pvesm status` 사용 가능 저장소 →
`storage.cfg` 첫 저장소 순으로 고릅니다. 디스크 크기는 community-scripts와 같은
`--rootfs 저장소:용량` 축약 형식으로 넘기므로 **LVM-thin, ZFS, 디렉터리(NFS 포함)
모든 저장소에서 동작**합니다.

설치가 끝나면 다음이 출력됩니다.

```
FreeLLMAPI 설치 완료!
  API:      http://컨테이너IP:3001/v1
  API Key:  /etc/freellmapi/key (컨테이너 내부)
```

API Key 확인:

```bash
pct exec 컨테이너ID -- cat /etc/freellmapi/key
```

### OpenClaw 연동 예시

`openclaw.json`의 `models.providers.freellmapi`:

```json
{
  "baseUrl": "http://컨테이너IP:3001/v1",
  "apiKey": "위에서 확인한 키",
  "api": "openai-completions",
  "models": []
}
```

### 옵션

설치 값은 대화 화면 대신 환경변수로 고정할 수 있습니다. 명령 앞에 붙이면
해당 항목은 묻지 않고 그 값으로 진행됩니다.

| 환경변수 | 기본값 | 설명 |
| --- | --- | --- |
| `CTID` | 자동 | 컨테이너 ID (지정 시 해당 ID 재사용/재생성) |
| `STORAGE` | 자동 | rootfs 저장소 |
| `BRIDGE` | `vmbr0` | 컨테이너 브리지 |
| `PASSWORD` | 랜덤 | 컨테이너 root 비밀번호 |
| `FLLM_PORT` | `3001` | FreeLLMAPI 포트 |
| `LAN_BIND` | `0.0.0.0` | 바인드 주소 (로만면 `127.0.0.1`) |
| `CT_CORES` / `CT_MEMORY` / `CT_DISK` | `1` / `1024` / `8` | 사양 |
| `ASK` | `0` | `1` = 대화형 (whiptail) |
| `SCRIPT_URL` | GitHub raw | 재주입 시 스크립트를 다시 받아올 URL |

예시:

```bash
# 대화형으로 진행
ASK=1 bash -c "$(curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-freellmapi.sh)"

# 전부 고정으로 무대화 설치
CTID=101 CT_DISK=16 STORAGE=local-lvm bash -c "$(curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-freellmapi.sh)"
```

### 이미 있는 LXC 안에서 설치만

```bash
curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-freellmapi.sh | bash -s -- --inside
```

Debian 12 기반 컨테이너(시스템d + apt)면 됩니다. 호스트 자동 감지 실패 시
`PVE_AUTO_DETECT=0`을 붙이면 저장소/브리지/템플릿을 수동 지정합니다.

### 여러 개 설치

같은 명령을 다시 실행하면 새 CTID로 새 인스턴스가 만들어집니다. 특정 인스턴스를
다시 고르려면 `CTID=번호`를 지정하세요. 이 스크립트가 만든 컨테이너는 설정/재생성되고,
다른 용도의 컨테이너와 번호가 겹치면 자동으로 다음 빈 번호로 밀립니다.

## ChiTube 설치 가이드

[ChiTube](https://github.com/aodrha03/chitube)(유튜브·치지직 자동 다운로더/자동 녹화기)를
FreeLLMAPI와 같은 규약으로 설치합니다. PVE 호스트에서 실행하면 **LXC 컨테이너를 만들고
컨테이너 안에서 스스로 다시 실행**되어 설치 전체를 끝냅니다.

**기본은 네이티브 설치**입니다: 컨테이너 안에 Docker 없이 systemd 서비스로 직접 실행합니다
(pip로 fastapi·uvicorn·yt-dlp + apt로 ffmpeg·chromium·xvfb·novnc, 공식 Dockerfile과 동일한 구성).
Docker Compose로 공식 방식대로 돌리고 싶으면 명령 끝에 `--docker`를 붙이면 됩니다.

### 설치 (PVE 호스트 셸)

```bash
# 네이티브 (기본)
bash -c "$(curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-chitube.sh)"

# Docker Compose 모드 (공식 방식: 이미지 빌드 후 컨테이너 실행)
curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-chitube.sh | bash -s -- --docker
```

기본 사양은 디스크 24GB / CPU 2코어 / RAM 2048MB / 포트 8945이며, 저장소 자동 인식 등
LXC 생성 방식은 FreeLLMAPI 가이드와 동일합니다.

설치가 끝나면 다음이 출력됩니다.

```
ChiTube 설치 완료 (native 모드)
  웹 화면:  http://컨테이너IP:8945
  영상(호스트): /var/lib/vz/chitube-컨테이너ID-downloads
```

브라우저로 `http://컨테이너IP:8945`를 열면 바로 쓸 수 있습니다. 받은 영상은 컨테이너
안 `/opt/chitube/downloads`에 저장되고, 이 폴더는 호스트
`/var/lib/vz/chitube-CTID-downloads`에 바인드 마운트되어 **LXC를 파괴·재설치해도
영상이 남습니다.** 설정·DB·로그인 쿠키는 컨테이너 안 `/opt/chitube/config`에 있습니다.

### 옵션

| 환경변수 | 기본값 | 설명 |
| --- | --- | --- |
| `CTID` | 자동 | 컨테이너 ID (지정 시 해당 컨테이너 재사용/업데이트) |
| `MODE` | `native` | `native` = systemd 직실행, `docker` = 공식 Docker Compose (`--native`/`--docker` 플래그와 동일) |
| `STORAGE` | 자동 | rootfs 저장소 |
| `BRIDGE` | `vmbr0` | 컨테이너 브리지 |
| `CHITUBE_PORT` | `8945` | 웹 포트 (첫 설치 시 컨테이너 `.env`에 기록, 이후엔 `.env`가 우선) |
| `CHITUBE_PASSWORD` | 없음 | 웹 화면 비밀번호 (첫 설치 시 `.env`에 기록. 외부 공개 시 필수) |
| `CT_CORES` / `CT_MEMORY` / `CT_DISK` | `2` / `2048` / `24` | 사양 |
| `ASK` | `0` | `1` = 대화형 (whiptail) |
| `SCRIPT_URL` | GitHub raw | 재주입 시 스크립트를 다시 받아올 URL |

```bash
# 대화형으로 진행
ASK=1 bash -c "$(curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-chitube.sh)"

# 전부 고정으로 무대화 설치
CTID=201 CT_DISK=64 CHITUBE_PASSWORD=비밀번호 \
  bash -c "$(curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-chitube.sh)"
```

### 이미 있는 LXC 안에서 설치만

```bash
curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-chitube.sh | bash -s -- --inside
```

### 운영

```bash
pct enter CTID
journalctl -u chitube -f          # 로그 (docker 모드는 docker logs -f chitube)
systemctl restart chitube         # 재시작 (docker 모드는 docker compose restart)
```

### 업데이트

같은 인스톨러 명령을 다시 실행하면 됩니다. 기존 컨테이너를 재사용하고 `git pull` +
의존성 갱신으로 앱이 갱신되며, `config/`·`downloads/`·`.env`는 그대로 남습니다.
치튜브 웹 화면의 **설정 → 재시작해서 업데이트**(yt-dlp 갱신)도 정상 동작합니다
(systemd `Restart=always`가 재실행을 담당, 매 시작마다 yt-dlp가 자동 갱신됩니다).

> 참고: 치튜브 웹 화면은 기본 비밀번호가 없습니다. 집 안 네트워크에서만 쓰거나
> `CHITUBE_PASSWORD`를 지정하세요.

## 저장소 구조

GitHub Pages는 main 브랜치 루트를 그대로 서빙합니다 (빌드 불필요).

```
index.html                   # 소개 + 명령어 복사 페이지
pve-install-freellmapi.sh    # FreeLLMAPI 스크립트 본체 (Pages에서 서빙 = README의 설치 URL)
pve-install-chitube.sh       # ChiTube 스크립트 본체
README.md
```

### 버전 규칙과 캐시 대책

`SCRIPT_VERSION`은 `연-월-일.번호` 형식이며 스크립트별로 별도로 올립니다. 푸시할 때마다 올립니다. 스크립트 로고
아래에 출력되는 버전으로 실제 받은본이 최신인지 확인할 수 있습니다. GitHub CDN은
몇 분간 구버전을 서빙할 수 있으므로, 최신본이 바로 안 받을 때는 URL에 nano 타임스탬프를
붙이세요:

```bash
bash -c "$(curl -fsSL "https://jks8516.github.io/pve-scripts/pve-install-freellmapi.sh?v=$(date +%s%N)")"
```

## 라이선스

MIT
