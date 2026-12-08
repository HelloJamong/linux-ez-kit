#!/bin/bash
#
# patch-java.sh
# tar.gz로 수동 설치된 JDK(OpenJDK, Temurin 등)를 Amazon Corretto 21로 마이그레이션하거나,
# 이미 마이그레이션된 Corretto 21을 안전하게 업데이트합니다.
# 대상: Rocky Linux 9 (RHEL 계열)
#
# 동작 모드 (현재 환경에서 자동 판별):
#   update  : /etc/profile.d/java.sh 의 JAVA_HOME 이 /usr/lib/jvm/java-21 (Corretto) -> 링크만 교체
#   migrate : 그 외 tar.gz JDK -> Corretto 설치 + java-21 링크 생성 + java.sh 백업 후 재작성
#
# 사용법:
#   ./patch-java.sh --check
#   ./patch-java.sh --help
#   sudo ./patch-java.sh --update [--dry-run] [--force] [--sha256 <SHA256>] <tar.gz>
#   sudo ./patch-java.sh --restore     # 가장 최근 백업으로 복구
#   sudo ./patch-java.sh --cleanup     # 서비스 재시작 후 기존 JDK 삭제

set -Eeuo pipefail

# ==================== 색상/로그 ====================
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
error_exit(){ log_error "$*"; exit 1; }

trap 'log_error "예상치 못한 오류가 발생했습니다 (line $LINENO)."' ERR

# ==================== 고정 경로 ====================
JVM_DIR="/usr/lib/jvm"
SYMLINK_PATH="${JVM_DIR}/java-21"
PROFILE_SCRIPT="/etc/profile.d/java.sh"
ALT_DIR="/etc/alternatives"
BACKUP_ROOT="/backup/java-update"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)

# ==================== 전역 상태 ====================
MODE="update"
DRY_RUN=0
FORCE=0
SHA256_EXPECTED=""
TARBALL=""

TMP_DIR=""
STAGING_DIR=""
PREV_SYMLINK_TARGET=""
BACKUP_DIR=""

INSTALL_TYPE=""          # update | migrate
CUR_JAVA_HOME=""
CUR_SYMLINK_TARGET=""
CUR_JDK_VENDOR=""
CUR_JDK_VERSION=""
CUR_JDK_MAJOR=""
NEW_JDK_NAME=""
NEW_JDK_SRC=""
NEW_JDK_PATH=""
NEW_JDK_VERSION=""
NEW_JAVA_VERSION=""
NEW_OS_ARCH=""
ALT_NAMES=()             # 자동 전환할 alternatives 이름 (java, javac)
ALT_PREVS=()             # 전환 전 alternatives 대상 (원복용)
PATH_REFS=""             # 기존 JDK 경로를 참조하는 설정 줄 (파일:줄번호:내용)
RESTORE_BODY=""          # migrate restore.sh 본문

cleanup() {
    [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]] && rm -rf "${TMP_DIR}"
    [[ -n "${STAGING_DIR}" && -d "${STAGING_DIR}" ]] && rm -rf "${STAGING_DIR}"
    return 0
}
trap cleanup EXIT

# ==================== 도움말 ====================
print_help() {
    cat <<'EOF'
사용법:
  patch-java.sh --check
  patch-java.sh --help
  sudo patch-java.sh --update [--dry-run] [--force] [--sha256 <SHA256>] <tar.gz>
  sudo patch-java.sh --restore
  sudo patch-java.sh --cleanup

옵션:
  --check           변경 없이 현재 Java 환경만 점검 (update/migrate 모드 판별)
  --update          점검 -> 사전 검증 -> [Y/n] 확인 -> 패치 (기존 JDK는 삭제하지 않음)
  --restore         가장 최근 백업으로 복구 (다시 실행하면 그 이전 백업으로 복구)
  --cleanup         기존 JDK 삭제. Java 서비스를 신규 JDK로 재시작한 뒤 실행
  --dry-run         실제 변경 없이 검증(아카이브/버전/아키텍처)까지만 수행
  --force           신규 버전이 현재와 동일할 때도 재설치 허용 (update 모드, 다운그레이드는 허용하지 않음)
  --sha256 <hash>   설치 전 tar.gz 파일의 SHA-256 값을 검증
  --help            이 도움말 출력

현재 JDK 위치는 /etc/profile.d/java.sh -> 환경변수 JAVA_HOME -> PATH의 java 순서로 찾습니다.
찾지 못하면 JAVA_HOME을 직접 지정하세요: sudo JAVA_HOME=/opt/jdk-17 ./patch-java.sh ...

예:
  ./patch-java.sh --check
  sudo ./patch-java.sh --update --dry-run amazon-corretto-21.0.9.10.1-linux-x64.tar.gz
  sudo ./patch-java.sh --update --sha256 <hash> amazon-corretto-21.0.9.10.1-linux-x64.tar.gz
  sudo ./patch-java.sh --restore
  sudo ./patch-java.sh --cleanup
EOF
}

# ==================== 인자 파싱 ====================
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --check) MODE="check"; shift ;;
            --update) MODE="update"; shift ;;
            --restore) MODE="restore"; shift ;;
            --cleanup) MODE="cleanup"; shift ;;
            --help|-h) MODE="help"; shift ;;
            --dry-run) DRY_RUN=1; shift ;;
            --force) FORCE=1; shift ;;
            --sha256)
                [[ $# -ge 2 ]] || error_exit "--sha256 옵션에는 값이 필요합니다."
                SHA256_EXPECTED="$2"; shift 2 ;;
            --*) error_exit "알 수 없는 옵션: $1" ;;
            *)
                [[ -z "$TARBALL" ]] || error_exit "tar.gz 인자는 하나만 지정할 수 있습니다."
                TARBALL="$1"; shift ;;
        esac
    done
}

require_root() {
    [[ "$EUID" -eq 0 ]] || error_exit "이 작업은 root 권한이 필요합니다. sudo로 실행하세요."
}

get_release_field() {
    local file="$1" key="$2"
    grep -E "^${key}=" "$file" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"' || true
}

# JAVA_VERSION 값에서 메이저 버전 추출 (1.8.0_392 -> 8, 17.0.9 -> 17)
major_of() {
    local v="$1"
    [[ "$v" == 1.* ]] && v="${v#1.}"
    echo "${v%%[._+-]*}"
}

read_profile_java_home() {
    [[ -f "$PROFILE_SCRIPT" ]] || return 0
    grep -E '^export[[:space:]]+JAVA_HOME=' "$PROFILE_SCRIPT" | head -1 | sed -E 's/^export[[:space:]]+JAVA_HOME=//' | tr -d '"'"'"'' || true
}

# 인자로 받은 JDK 디렉터리의 bin/java 로 실행 중인 PID 목록 (삭제된 바이너리 "... (deleted)" 포함)
old_jdk_pids() {
    local pid
    for pid in $(pgrep -x java || true); do
        [[ "$(readlink -f "/proc/${pid}/exe" 2>/dev/null)" != "$1/"* ]] || echo "$pid"
    done
}

print_pids() {
    local pid
    for pid in "$@"; do
        log_warn "  PID=${pid} UNIT=$(ps -o unit= -p "$pid" 2>/dev/null || echo -) CMD=$(ps -o args= -p "$pid" 2>/dev/null | cut -c1-100 || true)"
    done
}

# ==================== 현재 환경 점검 ====================
inspect_current_env() {
    log_info "=== 현재 Java 환경 점검 ==="

    if command -v java &>/dev/null; then
        log_info "command -v java: $(command -v java)"
        log_info "readlink -f: $(readlink -f "$(command -v java)")"
    else
        log_warn "PATH에서 java 명령어를 찾을 수 없습니다 (sudo 환경에서는 정상일 수 있음)."
    fi

    local profile_java_home=""
    if [[ -f "$PROFILE_SCRIPT" ]]; then
        profile_java_home=$(read_profile_java_home)
        log_info "JAVA_HOME (${PROFILE_SCRIPT}): ${profile_java_home:-(없음)}"
    else
        log_info "${PROFILE_SCRIPT} 파일이 없습니다 (migrate 시 새로 생성)."
    fi

    if [[ "$profile_java_home" == "$SYMLINK_PATH" ]]; then
        INSTALL_TYPE="update"
        [[ -L "$SYMLINK_PATH" ]] || error_exit "${SYMLINK_PATH} 가 심볼릭 링크가 아닙니다. 예상하지 못한 구조입니다."
        CUR_JAVA_HOME="$SYMLINK_PATH"
    else
        INSTALL_TYPE="migrate"
        CUR_JAVA_HOME="${profile_java_home:-${JAVA_HOME:-}}"
        if [[ -z "$CUR_JAVA_HOME" ]] && command -v java &>/dev/null; then
            CUR_JAVA_HOME=$(dirname "$(dirname "$(readlink -f "$(command -v java)")")")
        fi
        [[ -n "$CUR_JAVA_HOME" ]] || \
            error_exit "현재 JDK 위치를 찾을 수 없습니다. JAVA_HOME을 지정해 실행하세요: sudo JAVA_HOME=/path/to/jdk $0 ..."
        # RHEL의 java-21-openjdk RPM도 /usr/lib/jvm/java-21 을 alternatives 링크로 사용하므로 덮어쓰지 않는다
        [[ ! -e "$SYMLINK_PATH" && ! -L "$SYMLINK_PATH" ]] || \
            error_exit "${SYMLINK_PATH} 가 이미 존재합니다 (RPM alternatives 등). 덮어쓰지 않습니다: $(ls -ld "$SYMLINK_PATH")"
    fi
    log_info "동작 모드: ${INSTALL_TYPE}"

    CUR_SYMLINK_TARGET=$(readlink -f "$CUR_JAVA_HOME")
    log_info "${CUR_JAVA_HOME} -> ${CUR_SYMLINK_TARGET}"
    [[ -d "$CUR_SYMLINK_TARGET" && -x "${CUR_SYMLINK_TARGET}/bin/java" ]] || \
        error_exit "현재 JDK 디렉터리에 bin/java가 없습니다: ${CUR_SYMLINK_TARGET}"

    if rpm -qf "$CUR_SYMLINK_TARGET" &>/dev/null; then
        error_exit "현재 JDK가 RPM 패키지로 관리되고 있습니다. 이 스크립트는 tar.gz 수동 설치 환경만 지원합니다."
    fi
    log_ok "RPM 비관리 설치 확인됨 (tar.gz 수동 설치)"

    local release_file="${CUR_SYMLINK_TARGET}/release"
    [[ -f "$release_file" ]] || error_exit "release 파일을 찾을 수 없습니다: ${release_file}"
    local implementor implementor_version java_version
    implementor=$(get_release_field "$release_file" IMPLEMENTOR)
    implementor_version=$(get_release_field "$release_file" IMPLEMENTOR_VERSION)
    java_version=$(get_release_field "$release_file" JAVA_VERSION)
    [[ -n "$java_version" ]] || error_exit "release 파일에 JAVA_VERSION 이 없습니다: ${release_file}"
    CUR_JDK_VENDOR="${implementor:-unknown}"
    CUR_JDK_MAJOR=$(major_of "$java_version")

    if [[ "$INSTALL_TYPE" == "update" ]]; then
        [[ "$implementor" == *"Amazon"* && "$implementor_version" == Corretto-21.* ]] || \
            error_exit "${SYMLINK_PATH} 의 JDK가 Corretto 21이 아닙니다 (IMPLEMENTOR=${implementor}, IMPLEMENTOR_VERSION=${implementor_version})."
        CUR_JDK_VERSION="${implementor_version#Corretto-}"
    else
        CUR_JDK_VERSION="$java_version"
    fi

    log_info "Current JDK: ${CUR_SYMLINK_TARGET}"
    log_info "Current Java: ${CUR_JDK_VENDOR} ${CUR_JDK_VERSION} (major ${CUR_JDK_MAJOR})"
    log_ok "현재 Java 환경 검증 완료"
}

# 기존 JDK 경로를 직접 참조하는 설정 줄 탐색 -> PATH_REFS (파일:줄번호:내용)
# 주석 처리된 줄(#...)과 이 스크립트가 관리하는 java.sh 는 제외한다
# ponytail: 문자열 포함 검색이라 /opt/java 가 /opt/javafx 에도 걸린다. 치환 전 목록을 보여 주고 Y 확인을 받는 것으로 대응
find_path_references() {
    local -a targets=(/etc/systemd/system /etc/sysconfig /etc/default /etc/environment
                      /etc/profile /etc/bashrc /etc/profile.d
                      /root/.bash_profile /root/.bashrc /home/*/.bash_profile /home/*/.bashrc /home/*/.profile)
    PATH_REFS=$(grep -rnsF -e "$CUR_JAVA_HOME" -e "$CUR_SYMLINK_TARGET" -- "${targets[@]}" 2>/dev/null \
           | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' | grep -vF "${PROFILE_SCRIPT}:" || true)
}

warn_path_references() {
    find_path_references
    [[ -n "$PATH_REFS" ]] || { log_ok "기존 JDK 경로를 직접 참조하는 설정 파일 없음"; return 0; }

    log_warn "아래 설정이 기존 JDK 경로(${CUR_JAVA_HOME})를 직접 참조합니다. 업데이트 진행 시 원래 줄은 주석으로 남기고 ${SYMLINK_PATH} 로 치환합니다 (--restore 로 원복):"
    while read -r f; do log_warn "  ${f}"; done <<< "$PATH_REFS"
}

# PATH_REFS 의 각 파일에서 참조 줄을 "# [patch-java <타임스탬프>] 원래 줄" + 치환된 줄로 바꾼 뒤 재확인
# 원본은 create_backup 에서 백업되고 --restore 로 원복된다. if 문맥에서 호출되므로 실패를 명시적으로 반환한다
rewrite_path_references() {
    [[ -n "$PATH_REFS" ]] || return 0
    local f tmp reload=0 a="$CUR_JAVA_HOME" b="$CUR_SYMLINK_TARGET"
    (( ${#a} >= ${#b} )) || { a="$CUR_SYMLINK_TARGET"; b="$CUR_JAVA_HOME"; }   # 긴 경로부터 치환 (한쪽이 다른 쪽의 접두어일 때 대비)

    while read -r f; do
        tmp=$(mktemp) || return 1
        # 내용만 덮어써(cat >) 소유자/권한/SELinux 컨텍스트를 유지한다
        if ! awk -v a="$a" -v b="$b" -v n="$SYMLINK_PATH" -v tag="# [patch-java ${TIMESTAMP}] " '
                function rep(s, o,   r, i) { r = ""; while ((i = index(s, o)) > 0) { r = r substr(s, 1, i - 1) n; s = substr(s, i + length(o)) } return r s }
                !/^[[:space:]]*#/ && (index($0, a) || index($0, b)) { print tag $0; $0 = rep(rep($0, a), b) }
                { print }' "$f" > "$tmp" || ! cat "$tmp" > "$f"; then
            rm -f "$tmp"; return 1
        fi
        rm -f "$tmp"
        log_ok "참조 경로 치환: ${f}"
        if [[ "$f" == /etc/systemd/* ]]; then reload=1; fi
    done < <(cut -d: -f1 <<< "$PATH_REFS" | sort -u)
    if (( reload )); then systemctl daemon-reload || return 1; fi

    log_info "재확인: 기존 JDK 경로 참조 줄 재검색"
    find_path_references
    if [[ -n "$PATH_REFS" ]]; then
        log_error "치환 후에도 기존 JDK 경로 참조가 남아 있습니다:"
        while read -r f; do log_error "  ${f}"; done <<< "$PATH_REFS"
        return 1
    fi
    log_ok "재확인 완료: 기존 JDK 경로를 직접 참조하는 설정 없음"
}

# alternatives(java, javac)가 기존 JDK 실제 경로를 가리키는지 확인해 ALT_NAMES/ALT_PREVS 에 기록
# 다른 JDK(RPM Java 8 등)를 가리키거나 이미 java-21 링크를 가리키면 무관하므로 넘어간다
# migrate: 전환 시 자동 변경 (restore.sh 로 원복) / update: 경고만
detect_alternatives() {
    local name prev i
    ALT_NAMES=(); ALT_PREVS=()
    for name in java javac; do
        prev=$(readlink "${ALT_DIR}/${name}" 2>/dev/null || true)
        [[ -n "$prev" && "$prev" != "${SYMLINK_PATH}/bin/${name}" ]] || continue
        [[ "$(readlink -f "$prev")" == "${CUR_SYMLINK_TARGET}/bin/${name}" ]] || continue
        ALT_NAMES+=("$name"); ALT_PREVS+=("$prev")
    done

    for i in "${!ALT_NAMES[@]}"; do
        if [[ "$INSTALL_TYPE" == "migrate" ]]; then
            log_info "alternatives ${ALT_NAMES[i]}: ${ALT_PREVS[i]} -> ${SYMLINK_PATH}/bin/${ALT_NAMES[i]} (전환 시 자동 변경)"
        else
            log_warn "/usr/bin/${ALT_NAMES[i]} (alternatives) 가 JDK 실제 경로를 직접 가리켜 링크 교체를 따라오지 않습니다: ${ALT_PREVS[i]}"
            log_warn "  alternatives --install /usr/bin/${ALT_NAMES[i]} ${ALT_NAMES[i]} ${SYMLINK_PATH}/bin/${ALT_NAMES[i]} 2100"
            log_warn "  alternatives --set ${ALT_NAMES[i]} ${SYMLINK_PATH}/bin/${ALT_NAMES[i]}"
        fi
    done
}

# ==================== 아카이브 검증 ====================
validate_archive() {
    local file="$1"
    [[ -e "$file" ]] || error_exit "파일이 존재하지 않습니다: ${file}"
    [[ -f "$file" ]] || error_exit "일반 파일이 아닙니다: ${file}"
    case "$file" in
        *.tar.gz|*.tgz) ;;
        *) error_exit "파일은 .tar.gz 또는 .tgz 이어야 합니다: ${file}" ;;
    esac

    gzip -t "$file" 2>/dev/null || error_exit "손상된 gzip 아카이브입니다: ${file}"

    local entries
    entries=$(tar -tzf "$file" 2>/dev/null) || error_exit "손상되었거나 읽을 수 없는 tar 아카이브입니다: ${file}"

    # grep -q 는 첫 일치에서 바로 종료하므로 'echo | grep -q' 는 pipefail 하에서 echo 가
    # SIGPIPE(141)로 실패해 결과가 뒤집힐 수 있다. 파이프 대신 here-string 으로 전달한다.
    if grep -Eq '(^/|(^|/)\.\.(/|$))' <<< "$entries"; then
        error_exit "아카이브에 위험한 경로(절대경로 또는 '..')가 포함되어 있습니다: ${file}"
    fi

    local top_count top_name
    top_count=$(echo "$entries" | awk -F/ '{print $1}' | sort -u | wc -l)
    [[ "$top_count" -eq 1 ]] || error_exit "아카이브는 최상위 디렉터리 1개만 포함해야 합니다 (발견: ${top_count}개)."
    top_name=$(echo "$entries" | awk -F/ '{print $1}' | sort -u)

    grep -q "^${top_name}/bin/java$" <<< "$entries" || error_exit "아카이브에 bin/java 가 없습니다."
    grep -q "^${top_name}/bin/javac$" <<< "$entries" || error_exit "아카이브에 bin/javac 가 없습니다 (JDK 아카이브가 아닌 것으로 보임)."

    log_ok "아카이브 구조 검증 완료: ${file}"
}

verify_sha256() {
    local file="$1" expected="$2" actual
    actual=$(sha256sum "$file" | awk '{print $1}')
    [[ "${actual,,}" == "${expected,,}" ]] || \
        error_exit "SHA-256 불일치. expected=${expected} actual=${actual}"
    log_ok "SHA-256 검증 성공: ${actual}"
}

extract_archive() {
    local file="$1"
    TMP_DIR=$(mktemp -d /tmp/patch-java.XXXXXX)
    chmod 700 "$TMP_DIR"
    log_info "임시 디렉터리에 압축 해제: ${TMP_DIR}"
    tar -xzf "$file" -C "$TMP_DIR"

    NEW_JDK_NAME=$(basename "$(find "$TMP_DIR" -mindepth 1 -maxdepth 1 -type d)")
    NEW_JDK_SRC="${TMP_DIR}/${NEW_JDK_NAME}"
    [[ -x "${NEW_JDK_SRC}/bin/java" && -x "${NEW_JDK_SRC}/bin/javac" ]] || \
        error_exit "압축 해제 후 bin/java 또는 bin/javac 실행 파일을 찾을 수 없습니다."
}

identify_new_jdk() {
    local release_file="${NEW_JDK_SRC}/release"
    [[ -f "$release_file" ]] || error_exit "release 파일을 찾을 수 없습니다: ${NEW_JDK_NAME}/release"

    local implementor implementor_version
    implementor=$(get_release_field "$release_file" IMPLEMENTOR)
    implementor_version=$(get_release_field "$release_file" IMPLEMENTOR_VERSION)
    NEW_JAVA_VERSION=$(get_release_field "$release_file" JAVA_VERSION)
    NEW_OS_ARCH=$(get_release_field "$release_file" OS_ARCH)

    [[ "$implementor" == *"Amazon"* ]] || error_exit "Amazon Corretto 빌드가 아닙니다 (IMPLEMENTOR=${implementor})."
    [[ "$implementor_version" == Corretto-21.* ]] || error_exit "Corretto JDK 21 빌드가 아닙니다 (IMPLEMENTOR_VERSION=${implementor_version})."

    NEW_JDK_VERSION="${implementor_version#Corretto-}"
    log_info "New Java version: Corretto ${NEW_JDK_VERSION} (${NEW_OS_ARCH})"
}

check_architecture() {
    local sys_arch
    sys_arch=$(uname -m)
    [[ "$NEW_OS_ARCH" == "$sys_arch" ]] || \
        error_exit "아키텍처 불일치: archive=${NEW_OS_ARCH}, system=${sys_arch}"
}

# 버전 비교: "+" 를 "." 로 바꿔 sort -V 로 비교
version_relation() {
    local old="${1//+/.}" new="${2//+/.}"
    if [[ "$old" == "$new" ]]; then
        echo "same"
    elif [[ "$(printf '%s\n%s\n' "$old" "$new" | sort -V | tail -1)" == "$new" ]]; then
        echo "newer"
    else
        echo "older"
    fi
}

compare_and_gate_version() {
    if [[ "$INSTALL_TYPE" == "migrate" ]]; then
        # 벤더마다 빌드 번호 체계가 달라 공통 필드인 JAVA_VERSION(예: 21.0.9)으로 비교한다
        # 재빌드판(예: Temurin 21.0.12.1)은 같은 업데이트로 보도록 앞 세 자리만 비교한다
        local cur_base new_base
        cur_base=$(cut -d. -f1-3 <<< "$CUR_JDK_VERSION")
        new_base=$(cut -d. -f1-3 <<< "$NEW_JAVA_VERSION")
        [[ "$(version_relation "$cur_base" "$new_base")" != "older" ]] || \
            error_exit "신규 JDK(${NEW_JAVA_VERSION})가 현재 JDK(${CUR_JDK_VERSION})보다 낮습니다. 다운그레이드는 지원하지 않습니다. 더 최신 Corretto를 사용하세요."
        if (( CUR_JDK_MAJOR < 21 )); then
            log_warn "메이저 버전 업그레이드입니다 (${CUR_JDK_MAJOR} -> 21). 애플리케이션 호환성을 테스트 환경에서 먼저 확인하세요."
        else
            log_info "동일 메이저 버전의 벤더 전환입니다 (${CUR_JDK_VENDOR} ${CUR_JDK_VERSION} -> Corretto ${NEW_JDK_VERSION})."
        fi
        return 0
    fi

    local rel
    rel=$(version_relation "$CUR_JDK_VERSION" "$NEW_JDK_VERSION")
    case "$rel" in
        newer)
            log_info "신규 버전(${NEW_JDK_VERSION})이 현재 버전(${CUR_JDK_VERSION})보다 최신입니다." ;;
        same)
            [[ "$FORCE" -eq 1 ]] || \
                error_exit "신규 버전이 현재 버전과 동일합니다 (${NEW_JDK_VERSION}). 재설치하려면 --force를 사용하세요."
            log_warn "동일 버전(${NEW_JDK_VERSION})이지만 --force 옵션으로 계속 진행합니다." ;;
        older)
            error_exit "신규 버전(${NEW_JDK_VERSION})이 현재 버전(${CUR_JDK_VERSION})보다 낮습니다. 다운그레이드는 지원하지 않습니다." ;;
    esac
}

check_running_java_processes() {
    local procs
    # -x: 프로세스 이름이 정확히 java 인 것만 (patch-java.sh 자신 제외)
    procs=$(pgrep -ax java 2>/dev/null || true)
    [[ -n "$procs" ]] || return 0

    log_warn "현재 실행 중인 Java 프로세스가 존재합니다."
    log_warn "실행 중인 JVM은 JDK 링크를 변경해도 자동으로 신규 버전으로 변경되지 않습니다."
    log_warn "관련 서비스를 별도로 재시작해야 합니다."
    while read -r pid cmd; do
        local user
        user=$(ps -o user= -p "$pid" 2>/dev/null || echo "?")
        log_warn "  PID=${pid} USER=${user} CMD=${cmd}"
    done <<< "$procs"
}

print_dry_run_summary() {
    echo
    log_info "=== 사전 검증(DRY-RUN) 요약 (아직 변경 없음) ==="
    log_info "동작 모드: ${INSTALL_TYPE}"
    log_info "현재: ${CUR_JDK_VENDOR} ${CUR_JDK_VERSION} (${CUR_SYMLINK_TARGET})"
    log_info "신규: Corretto ${NEW_JDK_VERSION}"
    log_info "설치 예정 경로: ${JVM_DIR}/${NEW_JDK_NAME}"
    log_info "변경 예정 심볼릭 링크: ${SYMLINK_PATH} -> ${JVM_DIR}/${NEW_JDK_NAME}"
    if [[ "$INSTALL_TYPE" == "migrate" ]]; then
        log_info "재작성 예정: ${PROFILE_SCRIPT} (JAVA_HOME=${SYMLINK_PATH})"
        [[ ${#ALT_NAMES[@]} -eq 0 ]] || log_info "alternatives 전환 예정: ${ALT_NAMES[*]} -> ${SYMLINK_PATH}/bin/"
        [[ -z "$PATH_REFS" ]] || log_info "참조 줄 치환 예정: $(cut -d: -f1 <<< "$PATH_REFS" | sort -u | tr '\n' ' ')(원래 줄은 주석으로 보존)"
    fi
    log_info "백업 예정: ${BACKUP_ROOT}/backup_<타임스탬프>/ (복구: --restore)"
    log_ok "사전 검증 통과."
}

# 기본값 Y. 입력을 읽을 수 없으면(tty 없음) 취소한다
confirm_update() {
    local ans=""
    echo
    log_warn "${CUR_JDK_VENDOR} ${CUR_JDK_VERSION} (${CUR_SYMLINK_TARGET}) 을 Corretto ${NEW_JDK_VERSION} 로 전환합니다."
    read -r -p "업데이트를 진행하시겠습니까? [Y/n] " ans || ans="n"
    [[ -z "$ans" || "$ans" == [yY] ]] || error_exit "사용자가 취소했습니다. 변경 사항 없음."
}

# ==================== 복구 / 정리 ====================
# 아직 사용(복구)되지 않은 restore.sh 가 있는 가장 최근 백업 디렉터리
latest_backup() {
    local -a dirs=("${BACKUP_ROOT}"/backup_*)
    local i
    for (( i=${#dirs[@]}-1; i>=0; i-- )); do
        if [[ -f "${dirs[i]}/restore.sh" ]]; then echo "${dirs[i]}"; return 0; fi
    done
    return 1
}

# 복구에 쓴 restore.sh 는 이름을 바꿔, 다음 --restore 가 그 이전 백업을 고르도록 한다
mark_restored() {
    mv -f "$1/restore.sh" "$1/restore.sh.used_$(date +%Y%m%d_%H%M%S)"
}

restore_backup() {
    local dir ans old
    dir=$(latest_backup) || error_exit "복구할 백업이 없습니다: ${BACKUP_ROOT}/backup_*/restore.sh"
    old=$(get_release_field "${dir}/backup_info.txt" OLD_JDK)
    [[ -z "$old" || -x "${old}/bin/java" ]] || \
        error_exit "복구될 JDK(${old})가 --cleanup 으로 삭제되어 복구할 수 없습니다. 변경 사항 없음."
    log_info "=== 복구 대상 백업: ${dir} ==="
    grep '^# ' "${dir}/restore.sh" | sed 's/^# /  /' || true
    echo
    read -r -p "위 백업으로 복구하시겠습니까? [y/N] " ans || ans=""
    [[ "$ans" == [yY] ]] || error_exit "사용자가 취소했습니다. 변경 사항 없음."

    bash "${dir}/restore.sh" || error_exit "복구에 실패했습니다. 수동 조치가 필요합니다: ${dir}"
    mark_restored "$dir"
    log_ok "복구 완료: ${dir}"
    log_warn "실행 중인 Java 서비스는 재시작해야 복구된 JDK가 적용됩니다."
    log_info "그 이전 상태로 더 되돌리려면 --restore 를 다시 실행하세요."
}

# 최근 백업의 backup_info.txt 에 기록된 기존 JDK 를 삭제한다 (기본값 N)
cleanup_old_jdk() {
    local dir info old new link alts p r e ans pids
    dir=$(latest_backup) || error_exit "정리할 대상 정보가 없습니다 (${BACKUP_ROOT}/backup_*)."
    info="${dir}/backup_info.txt"
    [[ -f "$info" ]] || error_exit "백업에 정리 정보(backup_info.txt)가 없습니다. 기존 JDK는 수동으로 삭제하세요: ${dir}"
    old=$(get_release_field "$info" OLD_JDK)
    new=$(get_release_field "$info" NEW_JDK)
    link=$(get_release_field "$info" OLD_LINK)
    alts=$(get_release_field "$info" OLD_ALTS)

    [[ -d "$old" ]] || { log_ok "기존 JDK가 이미 삭제되었습니다: ${old}"; return 0; }
    # 안전장치: 최소 2단계 깊이의 실제 JDK 디렉터리이고 신규 JDK가 아닐 때만 삭제
    [[ "$old" == /*/* && "$old" != "$new" && -x "${old}/bin/java" ]] || \
        error_exit "삭제 대상이 예상과 다릅니다. 삭제하지 않습니다: ${old}"

    # 기존 JDK 가 다시 활성 상태면(수동 변경 등) 삭제하지 않는다
    for p in "$SYMLINK_PATH" "$(read_profile_java_home)" /usr/bin/java /usr/bin/javac; do
        [[ -n "$p" && -e "$p" ]] || continue
        r=$(readlink -f "$p")
        [[ "$r" != "$old" && "$r" != "${old}/"* ]] || \
            error_exit "기존 JDK가 아직 활성 상태입니다 (${p} -> ${r}). 삭제하지 않습니다."
    done

    pids=$(old_jdk_pids "$old")
    if [[ -n "$pids" ]]; then
        log_error "기존 JDK로 실행 중인 Java 프로세스가 있어 삭제하지 않습니다:"
        # shellcheck disable=SC2086
        print_pids $pids
        error_exit "해당 서비스를 재시작(또는 종료)해 신규 JDK로 전환한 뒤 다시 실행하세요."
    fi

    log_info "=== 기존 JDK 정리 대상 (백업: ${dir}) ==="
    log_info "  디렉터리: ${old}"
    [[ -z "$link" ]] || log_info "  링크: ${link}"
    [[ -z "$alts" ]] || log_info "  alternatives 후보: ${alts}"
    log_warn "삭제하면 --restore 로 기존 JDK에 되돌릴 수 없습니다."
    read -r -p "기존 Java 관련 데이터를 삭제하시겠습니까? [y/N] " ans || ans=""
    [[ "$ans" == [yY] ]] || error_exit "사용자가 취소했습니다. 변경 사항 없음."

    for e in $alts; do
        alternatives --remove "${e%%:*}" "${e#*:}" 2>/dev/null || true
    done
    if [[ -n "$link" && -L "$link" && "$(readlink -f "$link")" == "$old" ]]; then
        rm -f -- "$link"
        log_ok "기존 링크 삭제: ${link}"
    fi
    rm -rf -- "$old"
    log_ok "기존 JDK 삭제: ${old}"
}

print_cleanup_guide() {
    local pids
    echo
    log_warn "기존 JDK(${CUR_SYMLINK_TARGET})는 실행 중인 서비스 보호를 위해 삭제하지 않았습니다."
    pids=$(old_jdk_pids "$CUR_SYMLINK_TARGET")
    if [[ -n "$pids" ]]; then
        log_warn "기존 JDK를 사용 중인 Java 프로세스:"
        # shellcheck disable=SC2086
        print_pids $pids
    fi
    log_warn "  1) 기존 JDK를 사용 중인 Java 서비스를 재시작(또는 종료)해 신규 JDK로 전환"
    log_warn "  2) 서비스 동작 검증"
    log_warn "  3) 기존 JDK 정리: sudo $0 --cleanup"
    log_info "문제가 있으면 복구: sudo $0 --restore"
}

# ==================== 실제 설치 ====================
install_new_jdk() {
    local dest="${JVM_DIR}/${NEW_JDK_NAME}"
    [[ -e "$dest" ]] && error_exit "설치 대상이 이미 존재합니다. 덮어쓰지 않습니다: ${dest}"

    STAGING_DIR="${dest}.installing.$$"
    log_info "신규 JDK 설치 중..."
    cp -a "$NEW_JDK_SRC" "$STAGING_DIR"
    mv -T "$STAGING_DIR" "$dest"
    STAGING_DIR=""
    chown -R root:root "$dest" || error_exit "소유권 변경에 실패했습니다: ${dest}"
    NEW_JDK_PATH="$dest"

    "${dest}/bin/java" -version &>/dev/null || error_exit "신규 JDK 실행에 실패했습니다: ${dest}/bin/java -version"
    "${dest}/bin/javac" -version &>/dev/null || error_exit "신규 JDK 실행에 실패했습니다: ${dest}/bin/javac -version"
    log_ok "New JDK validation successful."
}

# --- update 모드: 링크 교체 ---
switch_symlink() {
    PREV_SYMLINK_TARGET="$CUR_SYMLINK_TARGET"
    log_info "Switching symbolic link..."
    local tmp_link="${SYMLINK_PATH}.new.$$"
    ln -s "$NEW_JDK_PATH" "$tmp_link"
    mv -T "$tmp_link" "$SYMLINK_PATH"
    log_ok "${SYMLINK_PATH} -> ${NEW_JDK_PATH}"
}

verify_after_switch() {
    "${SYMLINK_PATH}/bin/java" -version &>/dev/null || return 1
    "${SYMLINK_PATH}/bin/javac" -version &>/dev/null || return 1
    [[ "$(readlink -f "$SYMLINK_PATH")" == "$NEW_JDK_PATH" ]] || return 1
    return 0
}

rollback_symlink() {
    log_warn "이전 링크로 롤백합니다: ${PREV_SYMLINK_TARGET}"
    local tmp_link="${SYMLINK_PATH}.rollback.$$"
    ln -s "$PREV_SYMLINK_TARGET" "$tmp_link"
    mv -T "$tmp_link" "$SYMLINK_PATH"

    if "${SYMLINK_PATH}/bin/java" -version &>/dev/null; then
        mark_restored "$BACKUP_DIR"
        log_ok "롤백 성공: ${SYMLINK_PATH} -> ${PREV_SYMLINK_TARGET}"
        exit 1
    else
        log_error "롤백 실패. 수동 조치가 필요합니다. 기대 대상: ${PREV_SYMLINK_TARGET}"
        exit 2
    fi
}

# --- 백업: restore.sh(--restore 용) + backup_info.txt(--cleanup 용) ---
create_backup() {
    BACKUP_DIR="${BACKUP_ROOT}/backup_${TIMESTAMP}"
    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"

    local old_link="" old_alts="" body i
    if [[ "$INSTALL_TYPE" == "update" ]]; then
        body="ln -s \"${CUR_SYMLINK_TARGET}\" \"${SYMLINK_PATH}.restore.\$\$\""$'\n'
        body+="mv -T \"${SYMLINK_PATH}.restore.\$\$\" \"${SYMLINK_PATH}\""
    else
        migrate_restore_cmds
        body="$RESTORE_BODY"
        [[ ! -L "$CUR_JAVA_HOME" ]] || old_link="$CUR_JAVA_HOME"
        for i in "${!ALT_NAMES[@]}"; do old_alts+="${ALT_NAMES[i]}:${ALT_PREVS[i]} "; done
    fi

    cat > "${BACKUP_DIR}/restore.sh" <<EOF
#!/bin/bash
# patch-java.sh 복구 스크립트 (${INSTALL_TYPE}, 생성: ${TIMESTAMP}) - 'patch-java.sh --restore' 로 실행
# 복구될 JDK : ${CUR_JAVA_HOME} -> ${CUR_SYMLINK_TARGET} (${CUR_JDK_VENDOR} ${CUR_JDK_VERSION})
# 현재 JDK   : ${NEW_JDK_PATH} (Corretto ${NEW_JDK_VERSION}, 복구 후에도 삭제되지 않음)
set -e
[ -x "${CUR_SYMLINK_TARGET}/bin/java" ] || { echo "기존 JDK(${CUR_SYMLINK_TARGET})가 삭제되어 복구할 수 없습니다." >&2; exit 1; }
${body}
echo "복구 완료. 재접속 또는 'source ${PROFILE_SCRIPT}; hash -r' 후 java -version 으로 확인하세요."
EOF
    chmod 700 "${BACKUP_DIR}/restore.sh"

    cat > "${BACKUP_DIR}/backup_info.txt" <<EOF
MODE=${INSTALL_TYPE}
CREATED=${TIMESTAMP}
OLD_JDK=${CUR_SYMLINK_TARGET}
OLD_VERSION=${CUR_JDK_VENDOR} ${CUR_JDK_VERSION}
OLD_LINK=${old_link}
OLD_ALTS=${old_alts% }
NEW_JDK=${NEW_JDK_PATH}
EOF
    log_ok "백업 완료: ${BACKUP_DIR} (복구: $0 --restore)"
}

# migrate 복구 명령 -> RESTORE_BODY: java.sh -> java-21 링크 -> 참조 줄 파일 -> alternatives 순
# 파일 백업(cp)이 실패하면 set -e 로 중단되도록 $( ) 서브쉘이 아닌 전역 변수로 돌려준다
migrate_restore_cmds() {

    # alternatives 원복: 이전 대상으로 되돌린 뒤 java-21 후보 제거 (전환 전에 실패했으면 제거는 무시)
    # 실패해도 java.sh/링크는 먼저 복원되도록 restore.sh 마지막에 둔다
    local restore_alt_cmds="" i
    for i in "${!ALT_NAMES[@]}"; do
        restore_alt_cmds+="alternatives --set ${ALT_NAMES[i]} \"${ALT_PREVS[i]}\""$'\n'
        restore_alt_cmds+="alternatives --remove ${ALT_NAMES[i]} \"${SYMLINK_PATH}/bin/${ALT_NAMES[i]}\" 2>/dev/null || true"$'\n'
    done

    # 참조 줄 치환 대상 파일 원본 백업 (링크면 실제 내용을 복사하고, 복원도 내용만 덮어쓴다)
    local restore_ref_cmds="" f
    while read -r f; do
        [[ -n "$f" ]] || continue
        mkdir -p "${BACKUP_DIR}/refs$(dirname "$f")"
        cp -pL "$f" "${BACKUP_DIR}/refs${f}"
        restore_ref_cmds+="cat \"${BACKUP_DIR}/refs${f}\" > \"${f}\""$'\n'
    done < <(cut -d: -f1 <<< "$PATH_REFS" | sort -u)
    [[ "$restore_ref_cmds" != *'"/etc/systemd/'* ]] || restore_ref_cmds+="systemctl daemon-reload"$'\n'

    local restore_profile_cmd
    if [[ -f "$PROFILE_SCRIPT" ]]; then
        cp -a "$PROFILE_SCRIPT" "${BACKUP_DIR}/java.sh"
        restore_profile_cmd="cp -a \"${BACKUP_DIR}/java.sh\" \"${PROFILE_SCRIPT}\""
    else
        restore_profile_cmd="rm -f \"${PROFILE_SCRIPT}\""
    fi

    RESTORE_BODY=$(printf '%s\nrm -f "%s"\n%s%s' "$restore_profile_cmd" "$SYMLINK_PATH" "$restore_ref_cmds" "$restore_alt_cmds")
}

# if 문맥에서 호출되어 set -e 가 꺼지므로 각 단계에서 명시적으로 실패를 반환한다
switch_to_corretto() {
    local tmp_link="${SYMLINK_PATH}.new.$$" tmp_profile="${PROFILE_SCRIPT}.new.$$"

    ln -s "$NEW_JDK_PATH" "$tmp_link" || return 1
    mv -T "$tmp_link" "$SYMLINK_PATH" || return 1
    log_ok "${SYMLINK_PATH} -> ${NEW_JDK_PATH}"

    cat > "$tmp_profile" <<EOF || return 1
# Amazon Corretto 21 (patch-java.sh 에서 생성: ${TIMESTAMP})
export JAVA_HOME=${SYMLINK_PATH}
export PATH=\$JAVA_HOME/bin:\$PATH
EOF
    chmod 644 "$tmp_profile" || return 1
    mv -T "$tmp_profile" "$PROFILE_SCRIPT" || return 1
    log_ok "${PROFILE_SCRIPT} 갱신: JAVA_HOME=${SYMLINK_PATH}"

    # java-21 링크를 등록해 두면 이후 update 모드의 링크 교체를 alternatives 도 그대로 따라간다
    local name
    for name in "${ALT_NAMES[@]}"; do
        alternatives --install "/usr/bin/${name}" "$name" "${SYMLINK_PATH}/bin/${name}" 2100 || return 1
        alternatives --set "$name" "${SYMLINK_PATH}/bin/${name}" || return 1
        log_ok "alternatives ${name} -> ${SYMLINK_PATH}/bin/${name}"
    done
}

verify_after_migrate() {
    # shellcheck disable=SC1090
    ( source "$PROFILE_SCRIPT"
      [[ "$JAVA_HOME" == "$SYMLINK_PATH" ]] &&
      [[ "$(readlink -f "$(command -v java)")" == "${NEW_JDK_PATH}/bin/java" ]] &&
      java -version && javac -version ) &>/dev/null || return 1
    [[ "$(readlink -f "$SYMLINK_PATH")" == "$NEW_JDK_PATH" ]] || return 1
    local name
    for name in "${ALT_NAMES[@]}"; do
        [[ "$(readlink -f "${ALT_DIR}/${name}")" == "${NEW_JDK_PATH}/bin/${name}" ]] || return 1
    done
}

rollback_migration() {
    log_warn "마이그레이션을 롤백합니다: ${BACKUP_DIR}/restore.sh"
    if bash "${BACKUP_DIR}/restore.sh" && [[ ! -e "$SYMLINK_PATH" ]]; then
        mark_restored "$BACKUP_DIR"
        log_ok "롤백 성공: ${PROFILE_SCRIPT}${ALT_NAMES[*]:+, alternatives(${ALT_NAMES[*]})} 복원, ${SYMLINK_PATH} 제거 (신규 JDK ${NEW_JDK_PATH} 는 남아 있음)"
        exit 1
    else
        log_error "롤백 실패. 수동 조치가 필요합니다. 백업: ${BACKUP_DIR}"
        exit 2
    fi
}

final_report() {
    echo
    log_ok "Java ${INSTALL_TYPE} completed successfully."
    echo
    echo "Previous JDK:"
    echo "  ${CUR_SYMLINK_TARGET} (${CUR_JDK_VENDOR} ${CUR_JDK_VERSION})"
    echo
    echo "Current JDK:"
    echo "  ${NEW_JDK_PATH} (Corretto ${NEW_JDK_VERSION})"
    echo
    echo "백업: ${BACKUP_DIR} (복구: sudo $0 --restore)"
    echo
    if [[ "$INSTALL_TYPE" == "migrate" ]]; then
        log_warn "JAVA_HOME 변경은 새 로그인 세션부터 적용됩니다. 현재 쉘은 'source ${PROFILE_SCRIPT}; hash -r' 또는 재접속하세요."
        log_warn "systemd 서비스는 /etc/profile.d 를 읽지 않습니다. 경로 없이 'java'로 실행하면 /usr/bin/java (alternatives)를 사용합니다."
        [[ ${#ALT_NAMES[@]} -eq 0 ]] || log_ok "alternatives 전환 완료: ${ALT_NAMES[*]} -> ${SYMLINK_PATH}/bin/"
    else
        log_warn "현재 로그인된 다른 쉘은 command hash 캐시로 인해 변경 사항이 즉시 반영되지 않을 수 있습니다."
        log_warn "필요 시 해당 쉘에서 'hash -r' 실행 또는 재접속하세요."
        detect_alternatives
    fi
    log_warn "실행 중인 Java 서비스는 재시작해야 신규 JDK가 적용됩니다."
    # shellcheck disable=SC1090
    log_info "java -version: $(source "$PROFILE_SCRIPT"; java -version 2>&1 | head -1)"
    log_info "readlink -f: $(source "$PROFILE_SCRIPT"; readlink -f "$(command -v java)")"
}

# ==================== 메인 ====================
main() {
    parse_args "$@"

    case "$MODE" in
        help) print_help; exit 0 ;;
        check)
            [[ -z "$TARBALL" ]] || error_exit "--check 옵션은 tar.gz 인자와 함께 사용할 수 없습니다."
            inspect_current_env
            [[ "$INSTALL_TYPE" == "migrate" ]] && warn_path_references
            detect_alternatives
            exit 0 ;;
        restore|cleanup)
            [[ -z "$TARBALL" ]] || error_exit "--${MODE} 옵션은 tar.gz 인자와 함께 사용할 수 없습니다."
            require_root
            if [[ "$MODE" == "restore" ]]; then restore_backup; else cleanup_old_jdk; fi
            exit 0 ;;
    esac

    [[ -n "$TARBALL" ]] || { print_help; error_exit "tar.gz 파일 경로를 지정하세요."; }

    require_root
    inspect_current_env

    validate_archive "$TARBALL"
    if [[ -n "$SHA256_EXPECTED" ]]; then
        verify_sha256 "$TARBALL" "$SHA256_EXPECTED"
    else
        log_warn "SHA-256 체크섬이 제공되지 않았습니다. 무결성 검증 없이 진행합니다."
    fi

    extract_archive "$TARBALL"
    identify_new_jdk
    check_architecture
    compare_and_gate_version
    check_running_java_processes
    [[ "$INSTALL_TYPE" == "migrate" ]] && warn_path_references
    detect_alternatives

    print_dry_run_summary
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_ok "DRY-RUN 완료. 실제 변경 사항 없음."
        exit 0
    fi

    confirm_update

    install_new_jdk

    if [[ "$INSTALL_TYPE" == "migrate" ]]; then
        create_backup
        if switch_to_corretto && rewrite_path_references && verify_after_migrate; then
            final_report
        else
            log_error "Corretto 전환 또는 전환 후 검증에 실패했습니다."
            rollback_migration
        fi
    else
        create_backup
        switch_symlink
        if verify_after_switch; then
            final_report
        else
            log_error "심볼릭 링크 전환 후 검증에 실패했습니다."
            rollback_symlink
        fi
    fi

    print_cleanup_guide
}

main "$@"
