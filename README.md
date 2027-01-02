# pve-scripts

개인용 [Proxmox VE](https://www.proxmox.com/) helper script 모음입니다. GitHub Pages로 배포됩니다.

## 목록

| 스크립트 | 설명 |
| --- | --- |
| [pve-install-freellmapi.sh](pve-install-freellmapi.sh) | [FreeLLMAPI](https://github.com/tashfeenahmed/freellmapi)(무료 LLM 통합 게이트웨이)를 LXC 네이티브(systemd)로 설치, `--docker`로 컨테이너 모드 (포트 8080) |
| [pve-install-chitube.sh](pve-install-chitube.sh) | [ChiTube](https://github.com/aodrha03/chitube)(유튜브·치지직 자동 다운로더/녹화기)를 LXC 네이티브(systemd)로 설치, `--docker`로 Docker Compose 모드 (포트 8945) |
| [pve-install-buckclips.sh](pve-install-buckclips.sh) | [buckclips](https://github.com/jks8516/buckclips)(한글 AI 숏클립 공장 — 유튜브·치지직 VOD)를 LXC 네이티브(systemd)로 설치 (포트 8765) |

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

[buckclips](https://github.com/jks8516/buckclips)(게임 방송·유튜브·치지직 VOD를 AI로
숏클립으로 만들어 주는 로컬 클립 공장)를 같은 규약으로 설치합니다. PVE 호스트에서
실행하면 **LXC 컨테이너를 만들고 컨테이너 안에서 스스로 다시 실행**되어 설치 전체를
끝냅니다. 기본 설치 소스는 한글 UI + 치지직 지원이 들어간 포크
(`jks8516/buckclips`, `feat/ko-i18n-chzzk` 브랜치)입니다.

### 설치 (PVE 호스트 셸)

```bash
bash -c "$(curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-buckclips.sh)"
```

실행하면 whiptail 화면으로 CTID / 디스크 / CPU / RAM / 웹 포트를 묻습니다.
Enter만 누르면 기본값(디스크 24GB / 4코어 / 4096MB / 포트 8765)으로 진행되고,
저장소 자동 인식 등 LXC 생성 방식은 ChiTube 가이드와 동일합니다. 컨테이너 이름은
`buckclips`로 붙습니다(다른 CT가 같은 이름을 이미 쓰면 `buckclips-CTID`로 자동 폴백).
질문 없이 바로 설치하려면 `--yes`를 붙이세요.

설치가 끝나면 다음이 출력됩니다.

```
buckclips 설치 완료
  웹 화면:       http://컨테이너IP:8765
  데이터(호스트): /var/lib/vz/buckclips-컨테이너ID-data
```

브라우저로 `http://컨테이너IP:8765`를 열고 ⚙️ 설정에서 LLM API 키(OpenRouter 등
1개면 충분)를 등록하면 바로 쓸 수 있습니다. 코드·데이터 전체(`.venv`·`.env`·
`buckclips-data` 프로젝트 폴더 포함)는 호스트 `/var/lib/vz/buckclips-CTID-data`에
바인드 마운트되어 **LXC를 파괴·재설치해도 프로젝트와 클립이 남습니다.**
`--no-bind`를 붙이면 CT 디스크 안에만 저장합니다.

처음 전사를 돌리면 Whisper 모델(약 1.6GB)이 내려받고, 첫 웹 화면 접속 시 UI 빌드로
몇 분 걸릴 수 있습니다. GPU(NVIDIA)를 붙이려면 CT에 GPU를 패스스루한 뒤
`pct enter CTID && cd /opt/buckclips && uv sync --extra cuda`를 하세요.

### 옵션

| 환경변수 | 기본값 | 설명 |
| --- | --- | --- |
| `CTID` | 자동 | 컨테이너 ID (지정 시 해당 컨테이너 재사용/업데이트) |
| `BUCKCLIPS_REPO` / `--repo` | `jks8516/buckclips.git` | 설치 소스 리포지토리 |
| `BUCKCLIPS_BRANCH` / `--branch` | `feat/ko-i18n-chzzk` | 브랜치 |
| `BUCKCLIPS_PORT` / `--port` | `8765` | 웹 포트 |
| `STORAGE` | 자동 | rootfs 저장소 |
| `BRIDGE` | `vmbr0` | 컨테이너 브리지 |
| `--disk` / `--cores` / `--ram` | `24` / `4` / `4096` | 사양 |
| `ASK` | `1` | `0` = 질문 생략·기본값 진행 (`--yes`) |
| `SCRIPT_URL` | GitHub raw | 재주입 시 스크립트를 다시 받아올 URL |

```bash
# 무대화 설치 (CT 201, 디스크 48GB)
CTID=201 bash -c "$(curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-buckclips.sh)" -- --yes --disk 48
```

### 이미 있는 LXC 안에서 설치만

```bash
curl -fsSL https://jks8516.github.io/pve-scripts/pve-install-buckclips.sh | bash -s -- --inside
```

### 운영

```bash
pct enter CTID
journalctl -u buckclips -f        # 로그
systemctl restart buckclips       # 재시작
uv run buckclips doctor           # 환경 점검
```

### 업데이트

같은 인스톨러 명령을 다시 실행하면 됩니다. 기존 컨테이너를 재사용하고 `git reset`
+ `uv sync`로 앱이 갱신되며, `.env`와 `buckclips-data`(프로젝트·클립·모델)는 그대로
남습니다. 웹 UI 우측 위의 **한글/EN 토글**로 언어를 바꿀 수 있습니다.

> 참고: buckclips에는 로그인이 없습니다. 같은 네트워크 사용자는 모두 클립 공장을
> 쓸 수 있으니 집 안 네트워크에서만 공개하세요.

## 새 설치 스크립트 만들기

1. [template.sh](template.sh)를 `pve-install-<앱이름>.sh`로 복사 → `TODO(1)~(4)`만 채운다.
   템플릿이 이미 품고 있는 것: 메시지/스피너, CTID 자동 채번·충돌 시 다음 빈 번호,
   저장소 자동 인식(`local-lvm` 하드코딩 금지), `pct create` 전 `umask 022`,
   컨테이너 이름은 프로그램 이름만(중복일 때만 번호 폴백), 템플릿 캐시/다운로드,
   스스로 `pct exec` 재주입(원본 URL 재다운로드 + CR/구문 무결성 검사),
   재실행=업데이트 구조(`systemctl restart` 명시), 실패 시 journal 요약, 최종 요약에 IP 출력.
2. `README.md`와 `index.html`의 `SCRIPTS` 목록에 항목을 추가한다.
3. 검사기를 돌린다: `bash check.sh`
   (푸시하면 GitHub Actions가 같은 검사를 자동 수행)

### check.sh가 검사하는 항목 = 실제로 겪고 고친 실패 목록

| 검사 | 실제로 겪은 실패 |
|---|---|
| LF 개행 강제 | 저장/경유 경로에 CR이 섞이면 `pct exec` 재주입에서 bash가 의미불명 오류로 죽음 |
| `bash -n` | 재주입되고서야 구문 오류가 드러나 반쯤 설치된 CT가 남음 |
| `SCRIPT_VERSION` 형식 | 버전 배너를 안 찍으면 캐시된 구버전을 실행하고도 모름 |
| `--rootfs` 축약형·저장소 자동 인식 | `local-lvm` 하드코딩 → 그 저장소 없는 노드에서 `pct create` 255. 용량만 전달 → dir/nfs 저장소에서 "volume name '100' does not follow format" |
| `pct create` 전 `umask 022` | umask 027 셸에서 만든 CT의 `/etc`가 750 → 컨테이너 내부 apt가 group 권한 오류로 깨짐 |
| `--description` 마크 | 재실행 시 "이 스크립트가 만든 CT"인지 판별 못 해 남의 CT를 덮어씀 |
| `pct create`에 `--nameserver` IP | PVE 9는 nameserver를 IP 스키마로만 받고 `host`나 비IP 항목을 거부한다 — pve-03에서 `nameserver: invalid format` 400. 스크립트가 호스트 resolv.conf에서 유효 IPv4만 골라 명시하고(없으면 게이트웨이→1.1.1.1), 노드가 create 단계에서 여전히 거부하면 옵션 없이 만들고 `pct set`으로 DNS를 반영한다 |
| `systemctl enable` 출력 숨김 | sysv 링크 동기화 잡출력(`Synchronizing state...`)이 메시지 라인을 오염 |
| whiptail `3>&1 1>&2 2>&3` | 캐프처 방향을 틀면 입력값이 에러에 묻히거나 화면이 안 그려짐 |
| whiptail 전 UTF-8 로케일 가드 | PVE 웹 콘솔은 LANG=C로 붙는다 → 한글 메뉴가 `<85><8C>` 바이트 더미로 깨짐 (pve-03 실측) |
| `--name/--hostname`에 CTID 금지 | 이름은 `myapp`만 쓰고, 다른 CT가 이름을 쓴 경우에만 `-CTID` 폴백 |
| 요약에 `hostname -I` | IP 없이 끝나면 설치 성공하고도 접속 URL을 못 찾음 |
| `run_inside`+`--inside` 분기 | 배너/설치가 호스트와 컨테이너에서 두 번 실행됨 |
| README/index 동기화 | 스크립트만 넣고 목록에 안 넣으면 Pages에서 안 보임 |

`bash check.sh`가 통과되면 commit & push. 컨벤션이 궁금하면
[community-scripts](https://github.com/community-scripts/ProxmoxVE)의 `install/<app>.sh`를 기준으로 삼는다.

## 저장소 구조

GitHub Pages는 main 브랜치 루트를 그대로 서빙합니다 (빌드 불필요).

```
index.html                   # 소개 + 명령어 복사 페이지
pve-install-freellmapi.sh    # FreeLLMAPI 스크립트 본체 (Pages에서 서빙 = README의 설치 URL)
pve-install-chitube.sh       # ChiTube 스크립트 본체
pve-install-buckclips.sh     # buckclips 스크립트 본체
template.sh                  # 새 스크립트 뼈대 (규약 검증됨, TODO만 채우면 됨)
check.sh                     # 정적 검사기 (로컬 + GitHub Actions)
.github/workflows/check.yml  # 푸시 시 check.sh 자동 실행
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
