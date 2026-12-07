#!/usr/bin/env bash
# Self-contained tests for deploy/deploy.sh using a fake `docker` on PATH.
# Usage: bash scripts/test-deploy.sh
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEPLOY_SCRIPT="${REPO_ROOT}/deploy/deploy.sh"
FAILED_CASES=0

# Per-case state, set by new_case.
CASE_DIR=""
DEPLOY_DIR=""
FAKE_BIN=""
DOCKER_LOG=""
FAIL_UPS_FILE=""
DOCKER_ENV_LOG=""
EXIT_CODE=0
RUN_PATH=""
FLOCK_LOG=""

new_case() {
  CASE_DIR="$(mktemp -d)"
  DEPLOY_DIR="${CASE_DIR}/deploy"
  FAKE_BIN="${CASE_DIR}/bin"
  DOCKER_LOG="${CASE_DIR}/docker.log"
  FAIL_UPS_FILE="${CASE_DIR}/fail-ups"
  DOCKER_ENV_LOG="${CASE_DIR}/docker-env.log"
  FLOCK_LOG="${CASE_DIR}/flock.log"
  RUN_PATH="${FAKE_BIN}:${PATH}"
  mkdir -p "${DEPLOY_DIR}" "${FAKE_BIN}"
  : > "${DOCKER_LOG}"
  : > "${DOCKER_ENV_LOG}"
  echo 0 > "${FAIL_UPS_FILE}"
  cat > "${FAKE_BIN}/docker" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "${FAKE_DOCKER_LOG}"
if [ "${1:-}" = "ps" ]; then
  # The project-label lookup: one line per container started from the deploy directory.
  [ -n "${FAKE_PS_PROJECT:-}" ] && echo "${FAKE_PS_PROJECT}"
  exit 0
fi
if [ "${1:-}" = "compose" ] && [ "${2:-}" = "up" ]; then
  # Record the IMAGE_REF* variables docker itself inherits: compose prefers them over .env.
  { echo "up"; env | grep '^IMAGE_REF' || true; } >> "${FAKE_DOCKER_ENV_LOG}"
  remaining="$(cat "${FAKE_FAIL_UPS_FILE}")"
  if [ "${remaining}" -gt 0 ]; then
    echo $((remaining - 1)) > "${FAKE_FAIL_UPS_FILE}"
    exit 1
  fi
fi
exit 0
FAKE
  chmod +x "${FAKE_BIN}/docker"
  cat > "${FAKE_BIN}/flock" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "${FAKE_FLOCK_LOG}"
[ "${FAKE_FLOCK_FAIL:-0}" = 1 ] && exit 1
exit 0
FAKE
  chmod +x "${FAKE_BIN}/flock"
}

# remove_flock_from_path: PATH for the next runs holds only the tools deploy.sh needs, with no flock.
remove_flock_from_path() {
  local tool tool_path
  mkdir -p "${CASE_DIR}/noflock-bin"
  for tool in bash env grep sed tr basename sort rm touch tail cat dirname; do
    tool_path="$(command -v "${tool}")"
    ln -s "${tool_path}" "${CASE_DIR}/noflock-bin/${tool}"
  done
  ln -s "${FAKE_BIN}/docker" "${CASE_DIR}/noflock-bin/docker"
  RUN_PATH="${CASE_DIR}/noflock-bin"
}

# fail_next_ups N: the next N `compose up` calls fail.
fail_next_ups() { echo "$1" > "${FAIL_UPS_FILE}"; }

# run_deploy [VAR=value ...]: runs deploy.sh with a clean ref environment plus the given vars.
run_deploy() {
  EXIT_CODE=0
  env -u IMAGE_REF -u IMAGE_REFS_FILE -u DEPLOY_FILES_SHA -u LOCK_TIMEOUT \
    PATH="${RUN_PATH}" FAKE_FLOCK_LOG="${FLOCK_LOG}" FAKE_DOCKER_LOG="${DOCKER_LOG}" FAKE_DOCKER_ENV_LOG="${DOCKER_ENV_LOG}" FAKE_FAIL_UPS_FILE="${FAIL_UPS_FILE}" \
    DEPLOY_PATH="${DEPLOY_DIR}" WAIT_TIMEOUT=5 "$@" \
    bash "${DEPLOY_SCRIPT}" > "${CASE_DIR}/out.log" 2>&1 || EXIT_CODE=$?
}

# docker_saw_no_ref_variables: at least one `compose up` was recorded and none ran with an
# IMAGE_REF* variable in docker's environment.
docker_saw_no_ref_variables() {
  grep -q '^up$' "${DOCKER_ENV_LOG}" && ! grep -q '^IMAGE_REF' "${DOCKER_ENV_LOG}"
}

up_count() { grep -c '^compose up' "${DOCKER_LOG}" || true; }

# check <description> <condition-exit-status>
check() {
  if [ "$2" -ne 0 ]; then
    echo "  assertion failed: $1"
    CASE_OK=0
  fi
}

# expect <description> <command...>: records a failure unless the command succeeds.
expect() {
  local description="$1"
  shift
  "$@" || {
    echo "  assertion failed: ${description}"
    CASE_OK=0
  }
}

has_line() { grep -qxF -- "$2" "$1"; }
lacks_line() { ! grep -qxF -- "$2" "$1" 2>/dev/null; }

finish_case() {
  if [ "${CASE_OK}" -eq 1 ]; then
    echo "PASS $1"
  else
    echo "FAIL $1"
    sed 's/^/    | /' "${CASE_DIR}/out.log"
    FAILED_CASES=$((FAILED_CASES + 1))
  fi
  rm -rf "${CASE_DIR}"
}

begin_case() { new_case; CASE_OK=1; }

# 1
begin_case
run_deploy IMAGE_REF=reg/app@sha256:aaa APP_ENV=test APP_VERSION=1.0.0
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
has_line "${DEPLOY_DIR}/.env" "IMAGE_REF=reg/app@sha256:aaa"; check ".env has IMAGE_REF" $?
has_line "${DEPLOY_DIR}/.env" "APP_VERSION=1.0.0"; check ".env has APP_VERSION" $?
expect "state is the bare ref" [ "$(cat "${DEPLOY_DIR}/.deployed-image")" = "reg/app@sha256:aaa" ]
expect "docker saw no IMAGE_REF variables" docker_saw_no_ref_variables
finish_case "1 single ref first deploy"

# 2
begin_case
echo "reg/app@sha256:old" > "${DEPLOY_DIR}/.deployed-image"
fail_next_ups 1
run_deploy IMAGE_REF=reg/app@sha256:new
expect "exit 1" [ "${EXIT_CODE}" -eq 1 ]
has_line "${DEPLOY_DIR}/.env" "IMAGE_REF=reg/app@sha256:old"; check ".env restored to legacy ref" $?
expect "second up called" [ "$(up_count)" -eq 2 ]
expect "state unchanged" [ "$(cat "${DEPLOY_DIR}/.deployed-image")" = "reg/app@sha256:old" ]
expect "docker saw no IMAGE_REF variables on either up" docker_saw_no_ref_variables
finish_case "2 legacy state rollback"

# 3
begin_case
printf 'IMAGE_REF_API=reg/api@sha256:a1\nIMAGE_REF_WEB=reg/web@sha256:w1\n' > "${CASE_DIR}/refs"
run_deploy IMAGE_REFS_FILE="${CASE_DIR}/refs"
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
has_line "${DEPLOY_DIR}/.env" "IMAGE_REF_API=reg/api@sha256:a1"; check ".env api" $?
has_line "${DEPLOY_DIR}/.env" "IMAGE_REF_WEB=reg/web@sha256:w1"; check ".env web" $?
has_line "${DEPLOY_DIR}/.deployed-image" "IMAGE_REF_API=reg/api@sha256:a1"; check "state api" $?
has_line "${DEPLOY_DIR}/.deployed-image" "IMAGE_REF_WEB=reg/web@sha256:w1"; check "state web" $?
finish_case "3 refs file success"

# 4
begin_case
printf 'IMAGE_REF_API=reg/api@sha256:a1\nIMAGE_REF_WEB=reg/web@sha256:w1\n' > "${DEPLOY_DIR}/.deployed-image"
printf 'IMAGE_REF_API=reg/api@sha256:a2\nIMAGE_REF_WEB=reg/web@sha256:w2\n' > "${CASE_DIR}/refs"
fail_next_ups 1
run_deploy IMAGE_REFS_FILE="${CASE_DIR}/refs" IMAGE_REF_API=reg/api@sha256:ambient
expect "exit 1" [ "${EXIT_CODE}" -eq 1 ]
expect "docker saw no IMAGE_REF variables despite an ambient one" docker_saw_no_ref_variables
has_line "${DEPLOY_DIR}/.env" "IMAGE_REF_API=reg/api@sha256:a1"; check "api rolled back" $?
has_line "${DEPLOY_DIR}/.env" "IMAGE_REF_WEB=reg/web@sha256:w1"; check "web rolled back" $?
has_line "${DEPLOY_DIR}/.deployed-image" "IMAGE_REF_API=reg/api@sha256:a1"; check "state unchanged" $?
expect "second up called" [ "$(up_count)" -eq 2 ]
finish_case "4 refs file atomic rollback"

# 5
begin_case
printf 'IMAGE_REF_API=reg/api@sha256:a1\nFOO=bar\n' > "${CASE_DIR}/refs"
run_deploy IMAGE_REFS_FILE="${CASE_DIR}/refs"
expect "exit 2" [ "${EXIT_CODE}" -eq 2 ]
expect ".env absent" [ ! -e "${DEPLOY_DIR}/.env" ]
expect "docker never called" [ ! -s "${DOCKER_LOG}" ]
expect "line number reported" grep -q "line 2" "${CASE_DIR}/out.log"
finish_case "5 invalid line rejected"

# 6
begin_case
run_deploy
expect "nonzero exit" [ "${EXIT_CODE}" -ne 0 ]
expect "docker never called" [ ! -s "${DOCKER_LOG}" ]
finish_case "6 neither variable set"

# 7
begin_case
printf 'IMAGE_REF_API=reg/api@sha256:a1\n' > "${CASE_DIR}/refs"
run_deploy IMAGE_REFS_FILE="${CASE_DIR}/refs" IMAGE_REF=reg/app@sha256:single
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
has_line "${DEPLOY_DIR}/.env" "IMAGE_REF_API=reg/api@sha256:a1"; check ".env has file key" $?
lacks_line "${DEPLOY_DIR}/.env" "IMAGE_REF=reg/app@sha256:single"; check ".env lacks IMAGE_REF value" $?
finish_case "7 file wins over IMAGE_REF"

# 8
begin_case
printf 'IMAGE_REF_API=reg/api@sha256:a1\n' > "${DEPLOY_DIR}/.deployed-image"
printf 'IMAGE_REF_API=reg/api@sha256:a2\nIMAGE_REF_NEW=reg/new@sha256:n1\n' > "${CASE_DIR}/refs"
fail_next_ups 1
run_deploy IMAGE_REFS_FILE="${CASE_DIR}/refs"
expect "exit 1" [ "${EXIT_CODE}" -eq 1 ]
has_line "${DEPLOY_DIR}/.env" "IMAGE_REF_API=reg/api@sha256:a1"; check "api restored" $?
has_line "${DEPLOY_DIR}/.env" "IMAGE_REF_NEW=reg/new@sha256:n1"; check "new key keeps new value" $?
finish_case "8 new key survives rollback"

# 9
begin_case
fail_next_ups 1
run_deploy IMAGE_REF=reg/app@sha256:aaa
expect "exit 1" [ "${EXIT_CODE}" -eq 1 ]
expect "only one up" [ "$(up_count)" -eq 1 ]
expect "no state file" [ ! -e "${DEPLOY_DIR}/.deployed-image" ]
finish_case "9 failure without previous state"

# 10
# shellcheck disable=SC1003 # intended literal backslash
BACKSLASH='\'
for bad_ref in 'reg/a|b' 'reg/a&b' "reg/a${BACKSLASH}b" "reg/a${BACKSLASH}"; do
  begin_case
  printf 'IMAGE_REF_API=%s\n' "${bad_ref}" > "${CASE_DIR}/refs"
  run_deploy IMAGE_REFS_FILE="${CASE_DIR}/refs"
  expect "exit 2" [ "${EXIT_CODE}" -eq 2 ]
  expect ".env absent" [ ! -e "${DEPLOY_DIR}/.env" ]
  expect "docker never called" [ ! -s "${DOCKER_LOG}" ]
  finish_case "10 unsafe ref rejected: ${bad_ref}"
done

# 11
begin_case
printf 'IMAGE_REF_API=reg/api@sha256:a1\nIMAGE_REF_WEB=reg/web@sha256:w1\n' > "${DEPLOY_DIR}/.deployed-image"
printf 'IMAGE_REF_WEB=reg/web@sha256:w1\nIMAGE_REF_API=reg/api@sha256:a1\n' > "${CASE_DIR}/refs"
fail_next_ups 1
run_deploy IMAGE_REFS_FILE="${CASE_DIR}/refs"
expect "exit 1" [ "${EXIT_CODE}" -eq 1 ]
expect "equal set in another order triggers no second up" [ "$(up_count)" -eq 1 ]
finish_case "11 equal set failing does not roll back"

# 12
begin_case
printf 'IMAGE_REF_API=reg/api@sha256:first\nIMAGE_REF_API=reg/api@sha256:last\n' > "${CASE_DIR}/refs"
run_deploy IMAGE_REFS_FILE="${CASE_DIR}/refs"
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
has_line "${DEPLOY_DIR}/.env" "IMAGE_REF_API=reg/api@sha256:last"; check "last duplicate wins in .env" $?
lacks_line "${DEPLOY_DIR}/.env" "IMAGE_REF_API=reg/api@sha256:first"; check "first duplicate absent from .env" $?
finish_case "12 duplicate key last wins"

# 13
begin_case
printf 'IMAGE_REF_API=reg/api@sha256:a1\r\n' > "${CASE_DIR}/refs"
run_deploy IMAGE_REFS_FILE="${CASE_DIR}/refs"
expect "exit 2" [ "${EXIT_CODE}" -eq 2 ]
expect ".env absent" [ ! -e "${DEPLOY_DIR}/.env" ]
expect "docker never called" [ ! -s "${DOCKER_LOG}" ]
finish_case "13 CRLF refs file rejected"

# 14
begin_case
printf 'IMAGE_REF_API=reg/api@sha256:a1\n' > "${CASE_DIR}/refs"
run_deploy IMAGE_REFS_FILE="${CASE_DIR}/refs"
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
has_line "${DEPLOY_DIR}/.deployed-image" "IMAGE_REF_API=reg/api@sha256:a1"; check "single named key keeps KEY=ref format" $?
finish_case "14 single named key state format"

# 15
begin_case
run_deploy IMAGE_REFS_FILE=/dev/null
expect "exit 2 for an empty set" [ "${EXIT_CODE}" -eq 2 ]
expect "docker never called" [ ! -s "${DOCKER_LOG}" ]
finish_case "15 empty refs file rejected"

# 16
begin_case
run_deploy IMAGE_REF=reg/app@sha256:aaa IMAGE_REF_OTHER=ambient
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
expect "docker saw no IMAGE_REF variables despite an unrelated ambient one" docker_saw_no_ref_variables
finish_case "16 ambient IMAGE_REF_OTHER unset"

# 17
begin_case
printf 'IMAGE_REF_API=reg/api@sha256:a1\nIMAGE_REF_OLD=reg/old@sha256:o1\n' > "${DEPLOY_DIR}/.deployed-image"
printf 'IMAGE_REF_API=reg/api@sha256:a2\n' > "${CASE_DIR}/refs"
fail_next_ups 1
run_deploy IMAGE_REFS_FILE="${CASE_DIR}/refs" IMAGE_REF_OLD=leak
expect "exit 1" [ "${EXIT_CODE}" -eq 1 ]
expect "second up called" [ "$(up_count)" -eq 2 ]
expect "docker saw no IMAGE_REF variables on either up" docker_saw_no_ref_variables
has_line "${DEPLOY_DIR}/.env" "IMAGE_REF_OLD=reg/old@sha256:o1"; check ".env has previous IMAGE_REF_OLD" $?
finish_case "17 rollback up does not see a leaked key of the previous set"

# 18
begin_case
printf 'IMAGE_REF=reg/a@sha256:1\nIMAGE_REF_WEB=reg/w@sha256:2\n' > "${CASE_DIR}/refs"
run_deploy IMAGE_REFS_FILE="${CASE_DIR}/refs"
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
expect "state is exactly the two KEY=ref lines" [ "$(sort "${DEPLOY_DIR}/.deployed-image")" = "$(printf 'IMAGE_REF=reg/a@sha256:1\nIMAGE_REF_WEB=reg/w@sha256:2')" ]
finish_case "18 mixed set keeps KEY=ref state format"

# 19
for foreign_line in 'WAIT_TIMEOUT=5' 'PATH=/x'; do
  begin_case
  printf '%s\nIMAGE_REF=reg/app@sha256:old\n' "${foreign_line}" > "${DEPLOY_DIR}/.deployed-image"
  fail_next_ups 1
  run_deploy IMAGE_REF=reg/app@sha256:new
  expect "exit 1" [ "${EXIT_CODE}" -eq 1 ]
  expect "warning on stderr" grep -q 'WARNING: ignoring invalid state file' "${CASE_DIR}/out.log"
  expect "exactly one up" [ "$(up_count)" -eq 1 ]
  expect ".env has no WAIT_TIMEOUT key" [ -z "$(grep '^WAIT_TIMEOUT=' "${DEPLOY_DIR}/.env" || true)" ]
  expect ".env has no PATH key" [ -z "$(grep '^PATH=' "${DEPLOY_DIR}/.env" || true)" ]
  finish_case "19 invalid state file ignored on failure: ${foreign_line}"

  begin_case
  printf '%s\nIMAGE_REF=reg/app@sha256:old\n' "${foreign_line}" > "${DEPLOY_DIR}/.deployed-image"
  run_deploy IMAGE_REF=reg/app@sha256:new
  expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
  expect "state overwritten" [ "$(cat "${DEPLOY_DIR}/.deployed-image")" = "reg/app@sha256:new" ]
  finish_case "19 invalid state file ignored on success: ${foreign_line}"
done

# 20
SHA_VALID="$(printf 'ab%.0s' $(seq 1 32))"
begin_case
run_deploy IMAGE_REF=reg/app@sha256:aaa DEPLOY_FILES_SHA="${SHA_VALID}"
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
has_line "${DEPLOY_DIR}/.env" "DEPLOY_FILES_SHA=${SHA_VALID}"; check ".env has DEPLOY_FILES_SHA" $?
finish_case "20 valid deploy files sha upserted"

begin_case
run_deploy IMAGE_REF=reg/app@sha256:aaa
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
expect ".env has no DEPLOY_FILES_SHA key" [ -z "$(grep '^DEPLOY_FILES_SHA=' "${DEPLOY_DIR}/.env" || true)" ]
finish_case "20 no sha leaves .env untouched"

for bad_sha in xyz "${SHA_VALID}0" "$(printf 'AB%.0s' $(seq 1 32))"; do
  begin_case
  run_deploy IMAGE_REF=reg/app@sha256:aaa DEPLOY_FILES_SHA="${bad_sha}"
  expect "exit 2" [ "${EXIT_CODE}" -eq 2 ]
  expect ".env absent" [ ! -e "${DEPLOY_DIR}/.env" ]
  expect "docker never called" [ ! -s "${DOCKER_LOG}" ]
  finish_case "20 invalid sha rejected: ${bad_sha}"
done

# 21
begin_case
MIXED_DIR="${CASE_DIR}/My App_dir"
mkdir -p "${MIXED_DIR}"
DEPLOY_DIR="${MIXED_DIR}"
run_deploy IMAGE_REF=reg/app@sha256:aaa APP_ENV=prod
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
has_line "${DEPLOY_DIR}/.env" "COMPOSE_PROJECT_NAME=my-app_dir-prod"; check ".env has the derived project name" $?
expect "log line" grep -qF '[deploy:prod] Compose project name set to my-app_dir-prod' "${CASE_DIR}/out.log"
finish_case "21 first deploy sets the project name"

# 22
begin_case
echo "reg/app@sha256:old" > "${DEPLOY_DIR}/.deployed-image"
run_deploy IMAGE_REF=reg/app@sha256:new APP_ENV=prod
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
expect ".env has no COMPOSE_PROJECT_NAME" [ -z "$(grep '^COMPOSE_PROJECT_NAME=' "${DEPLOY_DIR}/.env" || true)" ]
expect "NOTICE printed" grep -q 'NOTICE: the compose project name follows the directory name' "${CASE_DIR}/out.log"
finish_case "22 existing deployment is never renamed"

# 23
begin_case
printf 'COMPOSE_PROJECT_NAME=chosen\n' > "${DEPLOY_DIR}/.env"
run_deploy IMAGE_REF=reg/app@sha256:aaa APP_ENV=prod
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
has_line "${DEPLOY_DIR}/.env" "COMPOSE_PROJECT_NAME=chosen"; check "project name unchanged" $?
expect "no NOTICE" [ -z "$(grep 'NOTICE' "${CASE_DIR}/out.log" || true)" ]
expect "no set log line" [ -z "$(grep 'Compose project name set' "${CASE_DIR}/out.log" || true)" ]
finish_case "23 existing .env project name kept"

# 24
begin_case
printf 'name: x\nservices: {}\n' > "${DEPLOY_DIR}/compose.yml"
run_deploy IMAGE_REF=reg/app@sha256:aaa APP_ENV=prod
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
expect ".env has no COMPOSE_PROJECT_NAME" [ -z "$(grep '^COMPOSE_PROJECT_NAME=' "${DEPLOY_DIR}/.env" || true)" ]
printf 'reg/app@sha256:old\n' > "${DEPLOY_DIR}/.deployed-image"
run_deploy IMAGE_REF=reg/app@sha256:bbb APP_ENV=prod
expect "existing deployment with name: gets no NOTICE" [ -z "$(grep 'NOTICE' "${CASE_DIR}/out.log" || true)" ]
finish_case "24 compose file name: respected"

# 25
for bad_input in 'APP_VERSION=1.0|x' 'APP_VERSION=a&b' 'APP_ENV=a b' 'APP_ENV=a/b' 'LOCK_TIMEOUT=0' 'LOCK_TIMEOUT=-5' 'LOCK_TIMEOUT=abc'; do
  begin_case
  run_deploy IMAGE_REF=reg/app@sha256:aaa "${bad_input}"
  expect "exit 2" [ "${EXIT_CODE}" -eq 2 ]
  expect "error names the variable" grep -q "ERROR: ${bad_input%%=*} must match" "${CASE_DIR}/out.log"
  expect ".env absent" [ ! -e "${DEPLOY_DIR}/.env" ]
  expect "docker never called" [ ! -s "${DOCKER_LOG}" ]
  expect "lock never taken" [ ! -e "${DEPLOY_DIR}/.deploy.lock" ]
  finish_case "25 unsafe input rejected: ${bad_input}"
done

begin_case
run_deploy IMAGE_REF=reg/app@sha256:aaa APP_VERSION=v1.2.3+build.4
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
has_line "${DEPLOY_DIR}/.env" "APP_VERSION=v1.2.3+build.4"; check ".env has APP_VERSION" $?
finish_case "25 APP_VERSION with plus accepted"

# 26
begin_case
run_deploy IMAGE_REF=reg/app@sha256:aaa
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
expect "lock taken with the default timeout" [ "$(cat "${FLOCK_LOG}")" = "-w 300 9" ]
expect "lock file kept" [ -e "${DEPLOY_DIR}/.deploy.lock" ]
run_deploy IMAGE_REF=reg/app@sha256:aaa LOCK_TIMEOUT=7
expect "custom timeout used" grep -qx -- '-w 7 9' "${FLOCK_LOG}"
finish_case "26 deploy lock taken"

begin_case
run_deploy IMAGE_REF=reg/app@sha256:aaa FAKE_FLOCK_FAIL=1 LOCK_TIMEOUT=3
expect "exit 1" [ "${EXIT_CODE}" -eq 1 ]
expect "error names the lock and wait" grep -q "ERROR: another deploy holds .*/.deploy.lock (waited 3s)" "${CASE_DIR}/out.log"
expect "docker compose never called" [ ! -s "${DOCKER_LOG}" ]
expect ".env absent" [ ! -e "${DEPLOY_DIR}/.env" ]
finish_case "26 lock timeout exits 1"

begin_case
remove_flock_from_path
run_deploy IMAGE_REF=reg/app@sha256:aaa
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
expect "warning printed" grep -q 'WARNING: flock not found; deploying without a lock' "${CASE_DIR}/out.log"
expect "up called" [ "$(up_count)" -eq 1 ]
finish_case "26 flock absent warns and deploys"

# 27
begin_case
run_deploy IMAGE_REF=reg/app@sha256:aaa APP_ENV=prod FAKE_PS_PROJECT=handmade
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
expect ".env has no COMPOSE_PROJECT_NAME" [ -z "$(grep '^COMPOSE_PROJECT_NAME=' "${DEPLOY_DIR}/.env" || true)" ]
expect "NOTICE names the label's project" grep -qF 'add COMPOSE_PROJECT_NAME=handmade to .env' "${CASE_DIR}/out.log"
expect "NOTICE warns about volumes" grep -qF 'Renaming a project starts it with new, empty named volumes' "${CASE_DIR}/out.log"
expect "lookup filtered on the working directory" grep -q '^ps -a --filter label=com.docker.compose.project.working_dir=' "${DOCKER_LOG}"
finish_case "27 no state file but an existing container is not renamed"

begin_case
echo "reg/app@sha256:old" > "${DEPLOY_DIR}/.deployed-image"
run_deploy IMAGE_REF=reg/app@sha256:new
expect "NOTICE falls back to the directory name placeholder" grep -qF 'add COMPOSE_PROJECT_NAME=<directory name> to .env' "${CASE_DIR}/out.log"
finish_case "27 state file without a container"

# 28
begin_case
HIDDEN_DIR="${CASE_DIR}/.hidden-app"
mkdir -p "${HIDDEN_DIR}"
DEPLOY_DIR="${HIDDEN_DIR}"
run_deploy IMAGE_REF=reg/app@sha256:aaa APP_ENV=dev
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
has_line "${DEPLOY_DIR}/.env" "COMPOSE_PROJECT_NAME=hidden-app-dev"; check "leading dot stripped" $?
finish_case "28 leading characters stripped from the project name"

begin_case
UNDERSCORE_DIR="${CASE_DIR}/___"
mkdir -p "${UNDERSCORE_DIR}"
DEPLOY_DIR="${UNDERSCORE_DIR}"
run_deploy IMAGE_REF=reg/app@sha256:aaa APP_ENV=dev
expect "exit 0" [ "${EXIT_CODE}" -eq 0 ]
expect ".env has no COMPOSE_PROJECT_NAME" [ -z "$(grep '^COMPOSE_PROJECT_NAME=' "${DEPLOY_DIR}/.env" || true)" ]
expect "NOTICE says it cannot derive" grep -qF 'NOTICE: cannot derive a compose project name from ___; set COMPOSE_PROJECT_NAME in .env' "${CASE_DIR}/out.log"
finish_case "28 unusable directory name writes no key"

# 29
begin_case
printf 'APP_VERSION=1.0.0\nIMAGE_REF=reg/app@sha256:old\n' > "${DEPLOY_DIR}/.env"
echo "reg/app@sha256:old" > "${DEPLOY_DIR}/.deployed-image"
fail_next_ups 1
run_deploy IMAGE_REF=reg/app@sha256:new APP_VERSION=2.0.0
expect "exit 1" [ "${EXIT_CODE}" -eq 1 ]
expect "second up called" [ "$(up_count)" -eq 2 ]
has_line "${DEPLOY_DIR}/.env" "APP_VERSION=1.0.0"; check ".env has the previous APP_VERSION" $?
finish_case "29 failed deploy restores APP_VERSION"

if [ "${FAILED_CASES}" -ne 0 ]; then
  echo "${FAILED_CASES} case(s) failed"
  exit 1
fi
echo "all cases passed"
