# pve-scripts

개인용 [Proxmox VE](https://www.proxmox.com/) helper script 모음입니다. GitHub Pages로 배포됩니다.

## 목록

| 스크립트 | 설명 |
| --- | --- |
| [pve-install-freellmapi.sh](pve-install-freellmapi.sh) | [FreeLLMAPI](https://github.com/tashfeenahmed/freellmapi)(무료 LLM 통합 게이트웨이)를 LXC 네이티브(systemd)로 설치, `--docker`로 컨테이너 모드 (포트 8080) |
| [pve-install-chitube.sh](pve-install-chitube.sh) | [ChiTube](https://github.com/aodrha03/chitube)(유튜브·치지직 자동 다운로더/녹화기)를 LXC 네이티브(systemd)로 설치, `--docker`로 Docker Compose 모드 (포트 8945) |
| [pve-install-buckclips.sh](pve-install-buckclips.sh) | [buckclips](https://github.com/jks8516/buckclips)(오픈소스 AI 클립 생성기, OpusClip 대안)를 LXC 네이티브(systemd)로 설치, `--docker`로 Docker Compose 모드 (포트 8765) |

## FreeLLMAPI 설치 가이드

[community-scripts.org](https://community-scripts.org) 규약을 따른 원라인 인스톨러입니다.
PVE 호스트에서 실행하면 **LXC 컨테이너를 직접 만들고(whiptail로 사양을 물어서),
만들어진 컨테이너 안에서 스스로 다시 실행**되어 설치 전체를 끝냅니다.

**기본은 네이티브 설치**입니다: Docker 없이 컨테이너 안에 리포지토리를 클론하고
npm으로 빌드한 뒤 systemd 서비스(`freellmapi.service`)로 직접 실행합니다
(공식 Dockerfile과 같은 Node 24 실행 구성). 공식 컨테이너 이미지 방식대로
돌리고 싶으면 명령 끝에 `--docker`를 붙이면 됩니다.

### 설치 (PVE 호스트 셸)

```bash
# 네이티브 (기본)
bash -c "$(curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-freellmapi.sh)"

# Docker 모드 (공식 이미지 + 명명 볼륨)
curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-freellmapi.sh | bash -s -- --docker
```

실행하면 로고·버전이 출력되고 whiptail 화면으로 CTID / 디스크 / CPU / RAM /
API 포트를 묻습니다. Enter만 누르면 기본값(디스크 8GB / 2코어 / 2048MB / 포트 8080)으로
진행되고, 저장소 자동 인식 등 LXC 생성 방식은 ChiTube 가이드와 동일합니다.
컨테이너 이름은 `freellmapi`로 붙습니다(다른 CT가 같은 이름을 이미 쓰면
`freellmapi-CTID`로 자동 폴백).

설치가 끝나면 다음이 출력됩니다.

```
FreeLLMAPI 설치 완료 (네이티브)
  대시보드:  http://컨테이너IP:8080
  Base URL :  http://컨테이너IP:8080/v1
  설정 코드: XXXXXXXX (최초 접속 1회용)
```

최초 접속은 브라우저로 `http://컨테이너IP:8080`을 열어 **설정 코드**로 계정을 만들고,
Keys 페이지에서 통합 API 키를 발급받습니다. 암호화 키(ENCRYPTION_KEY)는 컨테이너 안
`/etc/freellmapi/apikey`에 저장되고 인스톨러 재실행 시 그대로 재사용됩니다.

### OpenClaw 연동 예시

`openclaw.json`의 `models.providers.freellmapi`:

```json
{
  "baseUrl": "http://컨테이너IP:8080/v1",
  "apiKey": "위에서 발급한 키",
  "api": "openai-completions",
  "models": []
}
```

### 옵션

| 환경변수 | 기본값 | 설명 |
| --- | --- | --- |
| `CTID` | 자동 | 컨테이너 ID (지정 시 해당 컨테이너 재사용/업데이트) |
| `MODE` | `native` | `native` = systemd 직실행, `docker` = 공식 컨테이너 이미지 (`--native`/`--docker` 플래그와 동일) |
| `var_ctid` / `var_disk` / `var_cpu` / `var_ram` / `var_port` | 자동 / 8 / 2 / 2048 / 8080 | community-scripts 규약 프리필 (`--disk=`/`--cores=`/`--ram=`/`--port=`도 동일) |
| `ASK` | `1` | `0` = 질문 생략·기본값 진행 (`--yes`) |
| `SCRIPT_URL` | GitHub raw | 재주입 시 스크립트를 다시 받아올 URL |

### 이미 있는 LXC 안에서 설치만

```bash
curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-freellmapi.sh | bash -s -- --inside
```

### 운영

```bash
pct enter CTID
journalctl -u freellmapi -f       # 로그 (docker 모드는 docker logs -f freellmapi)
systemctl restart freellmapi      # 재시작 (docker 모드는 docker restart freellmapi)
```

설치 코드를 다시 보려면: `journalctl -u freellmapi | grep -i 'setup code'`
(docker 모드는 `docker logs freellmapi | grep -i 'setup code'`).

### 업데이트

같은 인스톨러 명령을 다시 실행하면 됩니다. 기존 컨테이너를 재사용하고 네이티브 모드는
`git pull` + `npm ci` + 재빌드로 앱이 갱신되며, 서버 데이터(`server/data`)와
암호화 키는 그대로 남습니다. 모드 전환(native ↔ `--docker`)도 같은 컨테이너에
재실행하면 자동으로 뒤를 물려받습니다.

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
LXC 생성 방식은 FreeLLMAPI 가이드와 동일합니다. 컨테이너 이름은 `chitube`로 붙습니다
(다른 CT가 같은 이름을 이미 쓰면 `chitube-CTID`로 자동 폴백).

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

## buckclips 설치 가이드

[buckclips](https://github.com/jks8516/buckclips)(오픈소스 AI 클립 생성기 — 스트림·팟캐스트·긴
영상을 숏츠 클립으로 뽑는 OpusClip 대안)를 FreeLLMAPI와 같은 규약으로 설치합니다. PVE 호스트에서
실행하면 **LXC 컨테이너를 만들고 컨테이너 안에서 스스로 다시 실행**되어 설치 전체를 끝냅니다.

**기본은 네이티브 설치**입니다: 컨테이너 안에 Docker 없이 systemd 서비스(`buckclips.service`)로
직접 실행합니다(uv로 Python 워크스페이스 + apt로 ffmpeg + Node 22로 웹 화면 빌드, 공식
Dockerfile과 동일한 구성). Docker Compose로 공식 방식대로 돌리고 싶으면 명령 끝에 `--docker`를
붙이면 됩니다.

### 설치 (PVE 호스트 셸)

```bash
# 네이티브 (기본)
bash -c "$(curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-buckclips.sh)"

# Docker Compose 모드 (공식 방식: 이미지 빌드 후 컨테이너 실행, 포트 8765 고정)
curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-buckclips.sh | bash -s -- --docker
```

기본 사양은 디스크 24GB / CPU 4코어 / RAM 4096MB / 포트 8765이며(CPU 전사를 쓰는 앱이라
코어·RAM을 넉넉히 잡았습니다), 저장소 자동 인식 등 LXC 생성 방식은 FreeLLMAPI 가이드와
동일합니다.

설치가 끝나면 다음이 출력됩니다.

```
buckclips 설치 완료 (native 모드)
  웹 화면:  http://컨테이너IP:8765
  프로젝트(호스트): /var/lib/vz/buckclips-컨테이너ID-projects
```

브라우저로 `http://컨테이너IP:8765`를 열면 됩니다. 앱에 로그인 기능은 없어서 집 안 네트워크에서
IP로만 접근됩니다(WebAuth: 서버가 자기 IP로 온 요청만 받아줌). 프로젝트(원본 영상·클립)는
컨테이너 안 `/opt/buckclips/projects`에 저장되고, 이 폴더는 호스트
`/var/lib/vz/buckclips-CTID-projects`에 바인드 마운트되어 **LXC를 파괴·재설치해도
영상이 남습니다.**

### AI 키 (클립 생성에 필요)

설치 직후 웹 화면은 열리지만, 클립 추출에는 LLM 키가 하나 필요합니다. 컨테이너 안
`/opt/buckclips/.env`에 키를 넣고 재시작하세요:

```bash
pct exec CTID -- nano /opt/buckclips/.env     # ANTHROPIC_API_KEY=... (또는 OPENAI/GEMINI/GROQ)
pct exec CTID -- systemctl restart buckclips
```

전사(Whisper)는 기본이 컨테이너 CPU 로컬 실행이라 키가 없어도 되고, `GROQ_API_KEY`를
넣으면 서버 전사로 빨라집니다. 로컬 Ollama(`OLLAMA_API_BASE`)도 지원합니다.

### 옵션

| 환경변수 | 기본값 | 설명 |
| --- | --- | --- |
| `CTID` | 자동 | 컨테이너 ID (지정 시 해당 컨테이너 재사용/업데이트) |
| `MODE` | `native` | `native` = systemd 직실행, `docker` = 공식 Docker Compose (`--native`/`--docker` 플래그와 동일) |
| `STORAGE` | 자동 | rootfs 저장소 |
| `BRIDGE` | `vmbr0` | 컨테이너 브리지 |
| `BUCKCLIPS_PORT` | `8765` | 웹 포트 (첫 설치 시 컨테이너 `.env`에 기록, 이후엔 `.env`가 우선. docker 모드는 compose 규약으로 8765 고정) |
| `CT_CORES` / `CT_MEMORY` / `CT_DISK` | `4` / `4096` / `24` | 사양 |
| `ASK` | `1` | `0` = 질문 생략·기본값 진행 (`--yes`) |
| `SCRIPT_URL` | GitHub raw | 재주입 시 스크립트를 다시 받아올 URL |

### 이미 있는 LXC 안에서 설치만

```bash
curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-buckclips.sh | bash -s -- --inside
```

Debian 12 컨테이너 안에서 직접 실행되면 LXC 생성 단계만 건너뛰고 그대로 설치됩니다.

### 운영

```bash
pct enter CTID
journalctl -u buckclips -f        # 로그 (docker 모드는 docker compose logs -f, in /opt/buckclips)
systemctl restart buckclips       # 재시작 (AI 키를 바꾼 뒤에도 이 명령)
```

### 업데이트

같은 인스톨러 명령을 다시 실행하면 됩니다. 기존 컨테이너를 재사용하고 `git pull` +
`uv sync` + 웹 화면 재빌드로 앱이 갱신되며, `projects/`·`cache/`·`models/`(Whisper
모델)·`.env`는 그대로 남습니다.

## 잘 발생하는 실패와 대응

| 증상 | 원인 | 스크립트 대응 |
| --- | --- | --- |
| `400 ... nameserver: invalid format` 으로 `pct create` 실패 (2027-01-03 pve-03 실측) | `pct create`에 존재하지 않는 `--name` 옵션을 보낸 것이 원인. pct CLI는 정확히 일치하지 않는 옵션을 앞줄임으로 해석하므로 `--name <호스트이름>`이 `--nameserver`의 약칭으로 삼켜지고, IP가 아닌 값이라고 거부된다. DNS를 전혀 보내지 않아도, 유효한 `--nameserver`를 같이 보내도(중복 파라미터) 실패했다. `pct create 399 ... --nameserver 8.8.8.8` 손 시험이 통과하는 노드에서 스크립트만 실패하면 이 유형 | 생성 명령에서 `--name`을 제거해 PVE가 실제로 받는 옵션만 보낸다. 안전장치로 ① nameserver 옵션 없이 → ② 호스트 `/etc/resolv.conf`에서 고른 유효 IPv4 명시 → ③ `1.1.1.1` 명의로 재시도하고, 다 실패하면 호스트 `/etc/resolv.conf`를 출력한다 |

## 저장소 구조

GitHub Pages는 main 브랜치 루트를 그대로 서빙합니다 (빌드 불필요).

```
index.html                   # 소개 + 명령어 복사 페이지
pve-install-freellmapi.sh    # FreeLLMAPI 스크립트 본체 (Pages에서 서빙 = README의 설치 URL)
pve-install-chitube.sh       # ChiTube 스크립트 본체
pve-install-buckclips.sh     # buckclips 스크립트 본체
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
