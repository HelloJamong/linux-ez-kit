# Amazon Corretto 21 마이그레이션 / 업데이트 자동화

Rocky Linux 9 환경에서 tar.gz로 수동 설치한 JDK(OpenJDK, Eclipse Temurin 등)를 **Amazon Corretto 21**로 마이그레이션하고, 이후 Corretto 21 마이너 업데이트까지 같은 스크립트로 처리합니다. RPM/DNF로 설치한 Java에는 사용하지 않습니다.

## 동작 모드 (자동 판별)

| 모드 | 판별 조건 | 동작 |
|------|-----------|------|
| `migrate` | `/etc/profile.d/java.sh` 의 `JAVA_HOME` 이 `/usr/lib/jvm/java-21` 이 **아님** | Corretto 설치 → `/usr/lib/jvm/java-21` 링크 생성 → `java.sh` 백업 후 재작성 |
| `update` | `JAVA_HOME=/usr/lib/jvm/java-21` 이고 대상이 Corretto 21 | 신규 Corretto 설치 → `java-21` 링크만 원자적 교체 |

마이그레이션 후 구조:

```
/usr/lib/jvm/
├── jdk-21.0.10+7/                                  # 기존 JDK (--cleanup 실행 시에만 삭제)
├── temurin-21 -> jdk-21.0.10+7                     # 기존 링크 (--cleanup 시 함께 삭제)
├── amazon-corretto-21.0.10.7.1-linux-x64/
└── java-21 -> amazon-corretto-21.0.10.7.1-linux-x64

/etc/profile.d/java.sh
  export JAVA_HOME=/usr/lib/jvm/java-21
  export PATH=$JAVA_HOME/bin:$PATH
```

### 현재 JDK 탐색 순서 (migrate)
1. `/etc/profile.d/java.sh` 의 `JAVA_HOME`
2. 환경변수 `JAVA_HOME` (예: `sudo JAVA_HOME=/opt/jdk-17 ./patch-java.sh ...`)
3. `PATH` 의 `java` 실제 경로

## 주요 기능

- **사전 환경 점검**: 현재 java 경로, JAVA_HOME, RPM 소유 여부, `release` 파일의 벤더/버전 확인
- **아카이브 안전 검증**: gzip/tar 무결성, path traversal(`../`, 절대경로) 차단, `bin/java`·`bin/javac` 존재 확인
- **버전 게이트**: 신규 아카이브가 Corretto 21인지 확인
  - `migrate`: 벤더 공통 필드 `JAVA_VERSION`의 앞 세 자리 기준 비교. 기존보다 낮으면 거부 (예: Temurin 21.0.10 → Corretto 21.0.9 거부, JDK 25 → 21 거부), 메이저 업그레이드(8/11/17 → 21)는 경고. 재빌드판(예: Temurin `21.0.12.1`)은 같은 업데이트(`21.0.12`)로 간주해 Corretto 21.0.12로 전환 가능
  - `update`: Corretto 버전 비교, 다운그레이드 거부 (`--force`로 동일 버전 재설치만 허용)
- **링크 충돌 방지**: `/usr/lib/jvm/java-21` 이 이미 있으면(예: `java-21-openjdk` RPM의 alternatives 링크) 덮어쓰지 않고 중단
- **선택적 SHA-256 검증**: `--sha256` 제공 시 불일치하면 즉시 중단, 미제공 시 경고만
- **백업/복구 (`--restore`)**: 패치할 때마다(migrate/update 모두) `/backup/java-update/backup_YYYYMMDD_HHMMSS/` 에 `restore.sh`, `backup_info.txt`, migrate 시 기존 `java.sh`·참조 줄 원본 파일 백업. `--restore` 는 가장 최근 백업으로 복구하고 그 백업을 사용 처리(`restore.sh.used_*`)하므로, 다시 실행하면 한 단계 더 이전 상태로 복구
- **자동 롤백**: 전환 후 검증 실패 시 이전 상태로 즉시 복구 (`migrate`는 `restore.sh` 실행, `update`는 이전 링크로 복원). 롤백에 쓴 백업은 사용 처리
- **alternatives 자동 전환 (migrate)**: `/usr/bin/java`·`/usr/bin/javac` (alternatives)가 기존 JDK 실제 경로를 가리키면 `/usr/lib/jvm/java-21/bin/*` 로 등록·전환하고, `restore.sh` 에 원복 명령을 기록. RPM Java 8 등 다른 JDK를 가리키거나 alternatives가 없으면 건드리지 않음. `java-21` 링크로 등록하므로 이후 update 모드에서는 alternatives 변경이 필요 없음
- **기존 경로 참조 자동 정리 (migrate)**: systemd unit, `/etc/sysconfig`, `/etc/profile*`, 사용자 `.bashrc` 등에서 기존 JDK 경로를 직접 참조하는 줄을 점검 단계에서 `파일:줄번호:내용` 으로 표시하고, 업데이트 확인(Y) 후 원래 줄은 `# [patch-java <타임스탬프>]` 주석으로 남긴 채 바로 아래에 `/usr/lib/jvm/java-21` 로 치환한 줄을 추가. 원본은 백업되어 `--restore` 로 원복되며, systemd unit 이 바뀌면 `daemon-reload` 실행. 치환 후 재검색해 참조가 남으면 롤백
- **기존 JDK 정리 (`--cleanup`)**: 패치 시에는 기존 JDK를 삭제하지 않고, 기존 JDK를 쓰는 Java 프로세스(PID/systemd unit)와 정리 절차를 안내. 서비스를 재시작한 뒤 `--cleanup` 을 실행하면 최근 백업의 `backup_info.txt` 기준으로 기존 JDK 디렉터리, 기존 JAVA_HOME 링크(migrate), 기존 JDK의 alternatives 후보를 `[y/N]` 확인 후 삭제. 기존 JDK로 실행 중인 JVM(`/proc/<PID>/exe` 기준)이 있거나 기존 JDK가 아직 활성 상태(java-21 링크, java.sh, /usr/bin/java)면 삭제하지 않음. 삭제 후에는 `--restore` 로 기존 JDK 복귀 불가
- **실행 중 프로세스 경고**: `pgrep -ax java`로 조회만 하고 kill/재시작은 하지 않음

## 사용법

```bash
./patch-java.sh --check                                    # 현재 환경 점검 + 모드 판별 (읽기 전용, root 불필요)
./patch-java.sh --help                                      # 도움말
sudo ./patch-java.sh --update --dry-run <corretto.tar.gz>             # 검증까지만 수행, 변경 없음
sudo ./patch-java.sh --update --sha256 <SHA256> <corretto.tar.gz>     # 패치: 점검 → 사전 검증 → [Y/n] → 전환·참조 정리·재확인
sudo ./patch-java.sh --restore                                        # 가장 최근 백업으로 복구 ([y/N])
sudo ./patch-java.sh --cleanup                                        # 서비스 재시작 후 기존 JDK 삭제 ([y/N])
sudo JAVA_HOME=/opt/jdk-17 ./patch-java.sh --update <corretto.tar.gz> # java.sh 없는 환경에서 현재 JDK 지정
sudo ./patch-java.sh --update --force <corretto.tar.gz>               # (update) 동일 버전 재설치 허용
```

tar.gz와 SHA-256 값은 [Corretto 21 다운로드 페이지](https://docs.aws.amazon.com/corretto/latest/corretto-21-ug/downloads-list.html)에서 받습니다 (예: `amazon-corretto-21.0.10.7.1-linux-x64.tar.gz`).

## 운영 서버 마이그레이션 가이드

운영 중인 서버에서 기존 tar.gz JDK를 Corretto 21로 전환하는 표준 절차입니다. **서비스 중단은 2단계(재시작)에서만** 발생하며, 1단계는 서비스 운영 중에 진행합니다.

| 단계 | 작업 | 서비스 상태 |
|------|------|-------------|
| 사전 | 파일 준비, 호환성 확인 | 운영 중 |
| 0 | (선택) 환경 점검 `--check`, 사전 검증 `--dry-run` | 운영 중 |
| 1 | 마이그레이션 실행 `--update` (점검 → 사전 검증 → `[Y/n]` → 전환·참조 정리·재확인) | 운영 중 |
| 2 | 서비스 재시작 | **중단 (재시작 시간만큼)** |
| 3 | 검증 | 운영 중 |
| 4 | 기존 JDK 정리 `--cleanup` | 운영 중 |

### 사전 준비

- **호환성 확인**: JDK 8/11/17 → 21 메이저 업그레이드라면 테스트 서버에서 애플리케이션 동작을 먼저 확인합니다. 같은 21 버전의 벤더 전환(Temurin 21 → Corretto 21)은 위험이 낮습니다.
- **파일 준비**: `patch-java.sh` 와 Corretto 21 tar.gz를 서버에 복사합니다.
  ```bash
  curl -LO https://corretto.aws/downloads/latest/amazon-corretto-21-x64-linux-jdk.tar.gz
  curl -sL https://corretto.aws/downloads/latest_sha256/amazon-corretto-21-x64-linux-jdk.tar.gz; echo   # 공식 SHA-256
  sha256sum amazon-corretto-21-x64-linux-jdk.tar.gz                                                 # 값 비교
  ```
  인터넷이 안 되는 서버는 다른 PC에서 받아 `scp` 로 옮깁니다. `--sha256` 옵션은 선택이며, 생략 시 경고만 출력됩니다.
- **서비스 기동 방식 확인**: 재시작 방법과, 서비스가 java를 어떻게 실행하는지(경로 없는 `java`, 절대경로, `JAVA_HOME`) 확인해 둡니다.
  ```bash
  pgrep -ax java                       # 실행 중인 Java 프로세스
  systemctl status <PID> | head -3     # systemd 서비스라면 unit 이름 확인
  ```

### 0. (선택) 환경 점검 / 사전 검증

1단계 실행 시 아래 내용이 모두 자동으로 수행되므로 생략할 수 있습니다. 변경 없이 미리 결과만 보고 싶을 때 사용합니다.

```bash
sudo ./patch-java.sh --check                                   # 모드 판별, 기존 경로 참조 줄, alternatives
sudo ./patch-java.sh --update --dry-run [--sha256 <hash>] <corretto.tar.gz>  # 아카이브/버전 검증까지, 변경 없음
```

현재 JDK를 찾지 못하면 `sudo JAVA_HOME=/path/to/jdk ./patch-java.sh ...` 처럼 직접 지정합니다. 이후 모든 단계에서 동일하게 지정하세요.

### 1. 마이그레이션 실행

```bash
sudo ./patch-java.sh --update [--sha256 <hash>] <corretto.tar.gz>
```

스크립트가 다음 순서로 진행합니다.

1. **환경 점검**: 동작 모드, 현재 JDK 벤더/버전, 기존 JDK 경로를 직접 참조하는 설정 줄(`파일:줄번호:내용`), alternatives 표시
2. **사전 검증(dry-run)**: 아카이브·SHA-256·아키텍처·버전 게이트 검증 후 변경 예정 내용 요약
3. **`업데이트를 진행하시겠습니까? [Y/n]`**: Enter 또는 y면 진행, n이면 변경 없이 종료
4. **전환** (실패 시 자동 롤백)
   - `/usr/lib/jvm/amazon-corretto-<버전>-linux-x64` 설치, `/usr/lib/jvm/java-21` 링크 생성
   - `/etc/profile.d/java.sh` 재작성, `java`/`javac` alternatives 전환 (기존 JDK를 가리킬 때만)
   - **참조 줄 정리**: 원래 줄은 주석으로 남기고 바로 아래에 `/usr/lib/jvm/java-21` 경로로 치환한 줄 추가. systemd unit 이 바뀌면 `systemctl daemon-reload`
     ```
     # [patch-java 20261207_101500] Environment=JAVA_HOME=/usr/lib/jvm/temurin-21
     Environment=JAVA_HOME=/usr/lib/jvm/java-21
     ```
   - **재확인**: 참조 줄을 다시 검색해 남아 있으면 롤백
   - `/backup/java-update/backup_<타임스탬프>/` 에 백업 생성 (`--restore` 로 복구)
5. **정리 안내**: 기존 JDK는 삭제하지 않고, 기존 JDK를 사용 중인 Java 프로세스와 다음 절차를 출력합니다.
   ```
   [WARN] 기존 JDK(/usr/lib/jvm/jdk-21.0.10+7)는 실행 중인 서비스 보호를 위해 삭제하지 않았습니다.
   [WARN] 기존 JDK를 사용 중인 Java 프로세스:
   [WARN]   PID=12345 UNIT=app.service CMD=/usr/lib/jvm/jdk-21.0.10+7/bin/java -jar app.jar
   [WARN]   1) 기존 JDK를 사용 중인 Java 서비스를 재시작(또는 종료)해 신규 JDK로 전환
   [WARN]   2) 서비스 동작 검증
   [WARN]   3) 기존 JDK 정리: sudo ./patch-java.sh --cleanup
   [INFO] 문제가 있으면 복구: sudo ./patch-java.sh --restore
   ```

- `export PATH=$JAVA_HOME/bin:$PATH` 처럼 **경로 없이 변수만 쓰는 줄**은 대상이 아닙니다. 남겨도 동작에는 문제없습니다.
- 운영 중인 서비스는 계속 기존 JDK로 동작합니다 (새 로그인 쉘/재시작부터 적용).

### 2. 서비스 재시작

```bash
systemctl restart <서비스>     # systemd 서비스
```

systemd가 아닌 스크립트로 기동하는 서비스는 **새로 SSH 접속한 쉘**에서 기존 방식대로 재기동합니다. (기존 쉘은 PATH/command 캐시에 이전 JDK가 남아 있을 수 있음)

### 3. 검증

```bash
# 실행 중인 Java 프로세스가 Corretto 바이너리를 사용하는지 (가장 확실한 확인)
for p in $(pgrep -x java); do echo "$p $(readlink -f /proc/$p/exe)"; done
# → /usr/lib/jvm/amazon-corretto-<버전>-linux-x64/bin/java

readlink -f /usr/bin/java      # alternatives → amazon-corretto-...
systemctl status <서비스> | head -5
```

새로 SSH 접속한 쉘에서:
```bash
java -version                  # Corretto-21.x
echo $JAVA_HOME                # /usr/lib/jvm/java-21
```

`ps -ef` 의 명령줄만으로는 어떤 JDK로 실행됐는지 알 수 없으므로 반드시 `/proc/<PID>/exe` 로 확인합니다. 프로세스가 기존 JDK 경로로 나오면 서비스 설정(unit 파일, 기동 스크립트)에 경로가 하드코딩되어 있는지 확인하세요 (`systemctl cat <서비스>`).

### 4. 기존 JDK 정리

충분히 운영 검증한 뒤 실행합니다. 원복 가능성이 있는 동안은 미뤄 두세요.

```bash
sudo ./patch-java.sh --cleanup
# 삭제 대상(디렉터리, 기존 링크, alternatives 후보) 확인 → "기존 Java 관련 데이터를 삭제하시겠습니까? [y/N]" → y
```

기존 JDK로 실행 중인 프로세스가 남아 있으면 PID/unit 을 출력하고 삭제하지 않습니다. 해당 서비스를 재시작한 뒤 다시 실행하세요.

### 원복

```bash
systemctl stop <서비스>
sudo ./patch-java.sh --restore     # 최근 백업 내용 확인 → [y/N] → java.sh, java-21 링크, 참조 줄 수정 파일, alternatives 원복
systemctl start <서비스>
```

- update 를 여러 번 했다면 `--restore` 를 반복 실행할 때마다 한 단계씩 이전 상태로 돌아갑니다 (예: 21.0.11 → 21.0.10 → 기존 Temurin).
- 설치된 Corretto 디렉터리는 원복 후에도 남아 있습니다.
- `--cleanup` 으로 기존 JDK를 삭제했다면 원복할 수 없습니다 (변경 없이 오류로 종료).

### 이후 작업

- **Corretto 업데이트**: 새 tar.gz로 `sudo ./patch-java.sh --update <tar.gz>` 실행 → update 모드로 `java-21` 링크만 교체됩니다. alternatives도 링크를 따라가므로 추가 작업 없이 서비스 재시작만 하면 됩니다. 이후 `--cleanup` 으로 이전 Corretto를 정리합니다.

## 실행 예시

### migrate (`--update --dry-run`)
```
[INFO] 동작 모드: migrate
[INFO] Current Java: Eclipse Adoptium 21.0.10 (major 21)
[INFO] New Java version: Corretto 21.0.10.7.1 (x86_64)
[INFO] 동일 메이저 버전의 벤더 전환입니다 (Eclipse Adoptium 21.0.10 -> Corretto 21.0.10.7.1).
[WARN] 아래 설정이 기존 JDK 경로(/usr/lib/jvm/temurin-21)를 직접 참조합니다. 업데이트 진행 시 원래 줄은 주석으로 남기고 /usr/lib/jvm/java-21 로 치환합니다 (--restore 로 원복):
[WARN]   /etc/systemd/system/app.service:7:Environment=JAVA_HOME=/usr/lib/jvm/temurin-21
[INFO] alternatives java: /usr/lib/jvm/jdk-21.0.10+7/bin/java -> /usr/lib/jvm/java-21/bin/java (전환 시 자동 변경)
[INFO] === 사전 검증(DRY-RUN) 요약 (아직 변경 없음) ===
[INFO] 설치 예정 경로: /usr/lib/jvm/amazon-corretto-21.0.10.7.1-linux-x64
[INFO] 변경 예정 심볼릭 링크: /usr/lib/jvm/java-21 -> /usr/lib/jvm/amazon-corretto-21.0.10.7.1-linux-x64
[INFO] 재작성 예정: /etc/profile.d/java.sh (JAVA_HOME=/usr/lib/jvm/java-21, 기존 파일은 /backup/java-update/backup_<타임스탬프>/ 에 백업)
[INFO] alternatives 전환 예정: java -> /usr/lib/jvm/java-21/bin/
[INFO] 참조 줄 치환 예정: /etc/systemd/system/app.service (원래 줄은 주석으로 보존)
[OK] 사전 검증 통과.
[OK] DRY-RUN 완료. 실제 변경 사항 없음.
```

### migrate 실패 시 자동 롤백
```
[OK] 백업 완료: /backup/java-update/backup_20261026_122811 (복구: ./patch-java.sh --restore)
[ERROR] Corretto 전환 또는 전환 후 검증에 실패했습니다.
[WARN] 마이그레이션을 롤백합니다: /backup/java-update/backup_20261026_122811/restore.sh
[OK] 롤백 성공: /etc/profile.d/java.sh, alternatives(java javac) 복원, /usr/lib/jvm/java-21 제거 (신규 JDK ... 는 남아 있음)
```
롤백 자체가 실패하면 `[ERROR] 롤백 실패. 수동 조치가 필요합니다.`를 출력하고 exit code 2로 종료합니다. 마이그레이션 성공 후 원복이 필요하면 `sudo ./patch-java.sh --restore` 를 실행하세요.

### update (이미 Corretto 21로 마이그레이션된 서버)
```
[INFO] 동작 모드: update
[INFO] 신규 버전(21.0.11.9.1)이 현재 버전(21.0.10.7.1)보다 최신입니다.
[OK] /usr/lib/jvm/java-21 -> /usr/lib/jvm/amazon-corretto-21.0.11.9.1-linux-x64
[OK] Java update completed successfully.
```

## 주의사항

- **systemd 서비스는 `/etc/profile.d` 를 읽지 않습니다.** 경로 없이 `java` 로 실행하면 `/usr/bin/java` (alternatives)를 사용하며, 이는 스크립트가 자동 전환합니다. unit 파일에 하드코딩된 기존 JDK 경로는 마이그레이션 시 `/usr/lib/jvm/java-21` 로 자동 치환됩니다 (`/etc/systemd/system` 하위만, `/usr/lib/systemd` 의 패키지 unit 은 대상 아님).
- `/etc/profile.d/java.sh` 는 JAVA_HOME/PATH 두 줄로 **재작성**됩니다. 기존 파일에 다른 설정(CLASSPATH 등)이 있었다면 백업본에서 옮겨 넣으세요.
- `java-21-openjdk` 등 RPM Java가 함께 설치되어 `/usr/bin/java` (alternatives)가 존재해도 로그인 쉘에서는 `$JAVA_HOME/bin` 이 PATH 앞에 오므로 Corretto가 우선합니다. 절대경로 `/usr/bin/java` 를 쓰는 스크립트는 영향을 받지 않습니다.
- `command -v java` 결과는 현재 쉘의 command hash 캐시에 의해 즉시 반영되지 않을 수 있습니다. 변경 후 `hash -r` 또는 재접속을 권장합니다.
- 실행 중인 Java 프로세스는 링크를 바꿔도 자동으로 새 버전을 쓰지 않습니다. 스크립트는 kill/재시작 없이 경고만 출력하므로, 필요한 서비스는 직접 재시작하세요.
- 스크립트는 URL을 다운로드하지 않습니다. tar.gz 파일은 사용자가 직접 준비해야 합니다.

## 지원 환경

- Rocky Linux 9.x (RHEL 계열)
- 기존: tar.gz로 수동 설치한 JDK (OpenJDK, Temurin 등, `release` 파일 필요) — JDK 21 이하
- 신규: Amazon Corretto 21 tar.gz (`linux-x64` / `linux-aarch64`)

## 변경 이력

### 2026-12-07
- **스크립트 이름 변경**: `update-java.sh` → `patch-java.sh`. 백업 경로(`/backup/java-update/`)는 그대로이므로 이전 버전에서 만든 백업도 `--restore` 로 복구 가능
- **옵션 체계 정리**: `--update`(패치) / `--restore`(복구) / `--cleanup`(기존 JDK 정리) 추가. `--update` 없이 tar.gz만 지정해도 패치로 동작 (하위 호환)
- **패치 흐름 자동화**: 점검 → 사전 검증(dry-run) → `업데이트를 진행하시겠습니까? [Y/n]` → 전환까지 한 번에 진행
- **기존 경로 참조 자동 정리 (migrate)**: 수동 주석 처리 단계 제거. 참조 줄을 주석으로 보존하고 `/usr/lib/jvm/java-21` 로 치환한 뒤 재확인 (원본 백업, `--restore` 로 원복)
- **백업 확대**: update 모드도 패치마다 백업 생성. `--restore` 반복 실행 시 한 단계씩 이전 상태로 복구
- **기존 JDK 삭제 분리**: 패치 시에는 삭제하지 않고 기존 JDK 사용 프로세스(PID/unit)와 정리 절차를 안내. 서비스 재시작 후 `--cleanup` 으로 `[y/N]` 확인 후 삭제하며, 기존 JDK로 실행 중인 JVM이 있으면 삭제하지 않음
- 이전 버전에서 만든 백업에는 `backup_info.txt` 가 없어 `--cleanup` 대상이 되지 않음 (수동 삭제 안내)
