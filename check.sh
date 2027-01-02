#!/usr/bin/env bash

# 이 저장소의 설치 스크립트 전체(pve-install-*.sh, template.sh)와 정적 문서을
# 점검하는 검사기. 로컬과 GitHub Actions(.github/workflows/check.yml)에서 돌린다.
#
# 아래 각 항목은 개발 중에 실제로 겪고 고친 실패 사례다.
# 새 스크립트를 만들 때는 template.sh에서 시작하면 대부분 자동으로 통과한다.

set -uo pipefail
cd "$(dirname "$0")"

fail=0
ok() { printf '  \033[32m✔\033[0m %s\n' "$1"; }
bad() {
    printf '  \033[31m✘\033[0m %s\n' "$1"
    fail=1
}

files=(pve-install-*.sh template.sh)

for f in "${files[@]}"; do
    [[ -e "$f" ]] || continue
    echo "── $f"

    # 1) CRLF가 한 줄이라도 섞이면 pct exec 재주입/원라인 설치에서 bash가 깨진다.
    #    (.gitattributes가 eol=lf를 강제하지만 autocrlf=true 환경의 로컬 저장을 막진 못한다)
    if grep -q $'\r' "$f"; then
        bad "CRLF 발견 (LF로 저장하세요)"
    else
        ok "개행 LF"
    fi

    # 2) 구문 검사. 재주입 경로가 원본 URL에서 다시 받을 때도 같은 검사를 한다.
    if bash -n "$f" 2>/dev/null; then
        ok "bash -n"
    else
        bad "구문 오류: $(bash -n "$f" 2>&1 | head -n 1)"
    fi

    # 3) 버전은 연-월-일.번호 고정 형식 (배너에 찍어서 받은 버전임을 확인)
    if grep -qE '^(readonly )?SCRIPT_VERSION="[0-9]{4}-[0-9]{2}-[0-9]{2}\.[0-9]+"' "$f"; then
        ok "SCRIPT_VERSION 형식"
    else
        bad 'SCRIPT_VERSION="연-월-일.번호" 없음/불일치'
    fi

    # 4) set -e: 실패한 채로 설치를 계속 진행하지 않는다
    if grep -qE '^set -e' "$f"; then
        ok "set -e"
    else
        bad "set -e 없음 (부분 설치 방지를 위해 필수)"
    fi

    # 5) --rootfs는 "저장소:용량" 축약 형식만 쓴다. 맨 용량만 주면 볼륨명 파싱
    #    오류로 pct create가 255로 죽는다(v.10 실제 실패). 하드코딩된 local-lvm은
    #    그 저장소가 없는 노드에서도 똑같이 255.
    if grep -qE -- '--rootfs' "$f"; then
        if grep -qE -- '--rootfs +("|\$\{)?(local-lvm|local):' "$f"; then
            bad "--rootfs 저장소 하드코딩 (pick_rootfs로 자동 선택하세요)"
        elif grep -qE -- '--rootfs "\$\{?[A-Za-z_]+\}?:\$\{?[A-Za-z_]+\}?"' "$f"; then
            ok "--rootfs 저장소:용량 형식"
        else
            bad '--rootfs가 "저장소:용량" 축약 형식이 아닙니다'
        fi
    fi

    # 6) pct create는 호출자 umask로 템플릿을 푼다. umask 027 셸에서 돌리면
    #    컨테이너 /etc가 750이 되어 내부 apt가 깨진다. 생성 전 umask 022가 있어야 한다.
    if grep -q 'pct create' "$f"; then
        if grep -q 'umask 022' "$f"; then
            ok "pct create 전 umask 022 가드"
        else
            bad "pct create 앞에 umask 022 가드 없음 (/etc 750 오염 위험)"
        fi
        # 재실행/재주입 시 "이 스크립트가 만든 CT"인지 판별하는 근거가 description이다.
        if grep -qE -- '--description' "$f"; then
            ok "pct create에 --description (재실행 판별 근거)"
        else
            bad "pct create에 --description 없음 (is_*_ct 판별 불가)"
        fi
        # PVE 9는 nameserver를 IP 스키마로만 검증해서 'host' 값이 400으로
        # 거부되고, 파라미터를 생략하면 호스트 resolv.conf가 자동 주입돼 같은
        # 오류가 날 수 있다 (pve-03 실측). 검증한 IP 변수를 명시하고, create 단
        # 자체에서 거부하는 노드는 run_pct_create 헬퍼가 pct set으로 폴백한다.
        if grep -qE -- '--nameserver "\$\{?CT_NS' "$f"; then
            ok "pct create에 --nameserver IP 명시 (PVE 9 스키마/자동주입 방지)"
        else
            bad 'pct create에 --nameserver "$CT_NS" 형태의 IP 명시 필요 (host/생략 시 PVE 9에서 400)'
        fi
        if grep -q 'function run_pct_create' "$f"; then
            ok "run_pct_create 폴백 정의 (노드가 create의 nameserver를 거부해도 계속 진행)"
        else
            bad 'run_pct_create 헬퍼 없음 (create 단계 nameserver 400 노드에서 설치 중단됨)'
        fi
    fi

    # 7) systemctl enable은 sysv-sync 잡출력("Synchronizing state...")이
    #    msg_info 라인을 오염시키므로 반드시 리다이렉트한다. (주석 제외)
    if grep -Eq '^[[:space:]]*[^#[:space:]].*systemctl enable' "$f"; then
        n=$(grep -E '^[[:space:]]*[^#[:space:]].*systemctl enable' "$f" | wc -l)
        n2=$(grep -E '^[[:space:]]*[^#[:space:]].*systemctl enable' "$f" | grep -c 'dev/null')
        if [[ $n -eq $n2 ]]; then
            ok "systemctl enable 출력 숨김 ($n/$n)"
        else
            bad "출력 안 숨긴 systemctl enable $((n - n2))곳 (msg 라인 오염)"
        fi
    fi

    # 8) whiptail은 community-scripts 공식 캐프처 패턴으로 입력을 받는다.
    #    방향을 틀면 그리기가 먹히거나 입력값이 에러에 묻힌다. (주석 제외)
    if grep -Eq '^[[:space:]]*[^#[:space:]].*whiptail' "$f"; then
        if grep -q '3>&1 1>&2 2>&3' "$f"; then
            ok "whiptail 캐프처 패턴 (3>&1 1>&2 2>&3)"
        else
            bad "whiptail에 공식 캐프처 패턴 없음"
        fi
        # PVE 콘솔은 LANG=C인 채로 붙는 일이 많다. 로케일 가드 없이 한글 whiptail을
        # 띄우면 화면이 <85><8C> 문자열로 깨진다 (pve-03 실측).
        if grep -q 'LANG=C.UTF-8' "$f"; then
            ok "whiptail 한글 로케일 가드 (C.UTF-8 강제)"
        else
            bad "UTF-8 로케일 가드 없음 — LANG=C 콘솔에서 whiptail 한글이 깨진다"
        fi
    fi

    # 9) 컨테이너 이름은 프로그램 이름 그대로. --name/--hostname 인자에 CTID를
    #    직접 박으면 이름이 program-번호로 붙는다 (ct_name_for로 중복 폴백만 허용).
    if grep -qE -- '--(name|hostname)[= ]+"[^"]*\$\{?CTID' "$f"; then
        bad '--name/--hostname에 $CTID를 직접 박았습니다 (ct_name_for를 쓰세요)'
    else
        ok "컨테이너 이름에 CTID 접미 없음"
    fi

    # 10) 최종 요약에 컨테이너 IP를 반드시 출력한다 (IP 없으면 설치하고도 못 찾는다)
    if grep -q 'hostname -I' "$f"; then
        ok "최종 요약에 IP 출력 (hostname -I)"
    else
        bad "hostname -I 없음 — 설치 요약에 컨테이너 IP를 출력하세요"
    fi

    # 11) 호스트→CT 재주입은 스크립트를 다시 받아 쓸 수 있다(배너 중복 방지).
    if grep -q 'run_inside' "$f"; then
        if grep -q 'INSIDE' "$f"; then
            ok "호스트/내부 2단계 구조 (--inside)"
        else
            bad "run_inside 있는데 --inside 분기 없음 (배너 두 번 찍힘)"
        fi
    fi
done

# 12) 문서 동기화: 스크립트를 추가/삭제하면 README 목록과 index.html SCRIPTS도 같이 간다.
for f in pve-install-*.sh; do
    [[ -e "$f" ]] || continue
    grep -q "$f" README.md || bad "README.md에 $f 항목 없음"
    grep -q "$f" index.html || bad "index.html SCRIPTS에 $f 항목 없음"
done
grep -q 'eol=lf' .gitattributes && ok ".gitattributes eol=lf" || bad ".gitattributes에 eol=lf 없음"

echo ""
if [[ $fail -eq 0 ]]; then
    echo "모든 검사 통과"
else
    echo "실패한 검사가 있습니다" >&2
    exit 1
fi
