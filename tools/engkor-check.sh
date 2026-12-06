#!/usr/bin/env bash
# engkor-check: 내 작업, GitHub, 실제 사이트 상태를 한 번에 확인한다.
# Mac 터미널에서 실행한다 (Mac 기본 bash로 동작). 파일이나 커밋은 바꾸지 않는다.
#
# 실행:      bash tools/engkor-check.sh
# 짧게 쓰기: git config alias.engkor-check '!bash tools/engkor-check.sh'
#            이후 git engkor-check

LIVE_URL="${ENGKOR_LIVE_URL:-https://engkorkorean.com/}"
DEV_BRANCH="v2"
DEPLOY_BRANCH="main"

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null)

if [ -z "$ROOT" ] || ! cd "$ROOT"; then
  echo "오류 | EngKor 저장소를 찾을 수 없음 (저장소 안의 tools 폴더에서 실행해야 함)"
  exit 2
fi

if [ -t 1 ]; then
  GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RED=$'\033[31m'
  BOLD=$'\033[1m'; DIM=$'\033[2m'; RESET=$'\033[0m'
else
  GREEN=""; YELLOW=""; RED=""; BOLD=""; DIM=""; RESET=""
fi

TMP_DIR=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP_DIR"' EXIT

FINAL_LEVEL=0
SUMMARY=""

add_summary() {
  if [ -z "$SUMMARY" ]; then SUMMARY="$1"; else SUMMARY="$SUMMARY · $1"; fi
}

ok()      { printf '%s정상 |%s %s\n' "$GREEN" "$RESET" "$1"; }
confirm() { printf '%s확인 |%s %s\n' "$YELLOW" "$RESET" "$1"; }
fail()    { printf '%s오류 |%s %s\n' "$RED" "$RESET" "$1"; }
explain() { printf '%s설명 | %s%s\n' "$DIM" "$1" "$RESET"; }

need_confirm() { [ "$FINAL_LEVEL" -lt 1 ] && FINAL_LEVEL=1; add_summary "$1"; }
need_fix()     { FINAL_LEVEL=2; add_summary "$1"; }

# 범위 안의 커밋 제목을 최대 3개까지 한 줄로 만든다.
short_titles() {
  git log --no-merges --format='%s' "$1" 2>/dev/null | awk '
    NF { n++; if (n <= 3) out = out (n > 1 ? ", " : "") "\"" $0 "\"" }
    END { if (n > 3) out = out " 외 " (n - 3) "개"; printf "%s", out }'
}

count_commits() { git rev-list --count "$1" 2>/dev/null || echo 0; }

printf '\n%sEngKor 상태 확인%s\n' "$BOLD" "$RESET"
echo "--------------------------------------------"
echo

# 1. 브랜치
BRANCH=$(git symbolic-ref --quiet --short HEAD)

case "$BRANCH" in
  "$DEV_BRANCH")
    ok "현재 브랜치: $BRANCH (개발 통합)"
    ;;
  work/*)
    ok "현재 브랜치: $BRANCH (개인 작업)"
    ;;
  "$DEPLOY_BRANCH")
    confirm "현재 브랜치: $BRANCH (배포용)"
    explain "개발은 $DEV_BRANCH 에서 딴 work/ 브랜치에서 해야 함"
    need_confirm "배포용 브랜치에 있음"
    ;;
  archive/*)
    fail "현재 브랜치: $BRANCH (보관본)"
    explain "보관본에는 커밋하지 않음. git switch $DEV_BRANCH 로 이동해야 함"
    need_fix "보관본 브랜치에 있음"
    ;;
  "")
    confirm "현재 브랜치: 어느 브랜치에도 연결되지 않은 상태"
    explain "git switch $DEV_BRANCH 로 이동한 뒤 작업해야 함"
    need_confirm "브랜치에 연결되지 않음"
    ;;
  *)
    confirm "현재 브랜치: $BRANCH"
    explain "작업 브랜치 이름은 work/이름-작업 형식을 씀"
    need_confirm "브랜치 이름이 규칙과 다름"
    ;;
esac
echo

# 2. 커밋하지 않은 변경
CHANGES=$(git -c core.quotepath=false status --porcelain --untracked-files=all)

if [ -z "$CHANGES" ]; then
  ok "작업 커밋: 커밋되지 않은 변경사항 없음"
else
  FILES=$(printf '%s\n' "$CHANGES" | cut -c4- | awk '
    NF { n++; if (n <= 3) out = out (n > 1 ? ", " : "") $0 }
    END { if (n > 3) out = out " 외 " (n - 3) "개"; printf "%s", out }')
  confirm "작업 커밋: 아직 커밋되지 않은 변경사항 있음"
  explain "$FILES"
  need_confirm "커밋되지 않은 변경사항이 있음"
fi
echo

# 3. GitHub와 비교
FETCH_OK=false
if git fetch origin --prune --quiet 2>"$TMP_DIR/fetch.log"; then
  FETCH_OK=true
else
  fail "GitHub: 상태를 확인하지 못함"
  explain "인터넷 연결이나 GitHub 로그인 상태를 확인해야 함"
  need_fix "GitHub 상태를 불러오지 못함"
fi

if [ "$FETCH_OK" = true ] && [ -n "$BRANCH" ]; then
  REMOTE="origin/$BRANCH"

  if ! git rev-parse --quiet --verify "refs/remotes/$REMOTE" >/dev/null; then
    confirm "GitHub 푸시: 이 브랜치는 아직 GitHub에 없음"
    explain "처음 올릴 때: git push -u origin $BRANCH"
    need_confirm "브랜치를 아직 올리지 않음"
  else
    AHEAD=$(count_commits "$REMOTE..HEAD")
    BEHIND=$(count_commits "HEAD..$REMOTE")

    if [ "$AHEAD" -eq 0 ] && [ "$BEHIND" -eq 0 ]; then
      ok "GitHub 푸시: 내 컴퓨터와 GitHub가 동일함"
    elif [ "$BEHIND" -eq 0 ]; then
      confirm "GitHub 푸시: 아직 올리지 않은 커밋 ${AHEAD}개"
      explain "$(short_titles "$REMOTE..HEAD")"
      need_confirm "올리지 않은 커밋 ${AHEAD}개"
    elif [ "$AHEAD" -eq 0 ]; then
      confirm "GitHub 푸시: 아직 받지 않은 커밋 ${BEHIND}개"
      explain "$(short_titles "HEAD..$REMOTE")"
      need_confirm "받지 않은 커밋 ${BEHIND}개"
    else
      fail "GitHub 푸시: 내 컴퓨터와 GitHub의 작업 이력이 갈라짐 (올릴 것 ${AHEAD}개, 받을 것 ${BEHIND}개)"
      explain "강제 푸시하지 말고 팀에 먼저 알려야 함"
      need_fix "작업 이력이 갈라짐"
    fi
  fi

  case "$BRANCH" in
    work/*)
      MISSING=$(count_commits "HEAD..origin/$DEV_BRANCH")
      if [ "$MISSING" -gt 0 ]; then
        confirm "$DEV_BRANCH 반영: $DEV_BRANCH 의 새 커밋 ${MISSING}개가 내 브랜치에 없음"
        explain "$(short_titles "HEAD..origin/$DEV_BRANCH")"
        need_confirm "$DEV_BRANCH 의 새 작업을 가져와야 함"
      else
        ok "$DEV_BRANCH 반영: $DEV_BRANCH 의 최신 작업이 모두 들어 있음"
      fi
      ;;
  esac
fi
echo

# 4. 실제 사이트 (배포용 브랜치 기준)
if [ "$FETCH_OK" = true ]; then
  MAINTENANCE=false
  if git show "origin/$DEPLOY_BRANCH:functions/_middleware.js" 2>/dev/null |
    grep -Eq '^const MAINTENANCE_ON = true'; then
    MAINTENANCE=true
  fi

  HTTP=$(curl -sSL --max-time 20 -H "Cache-Control: no-cache" \
    -o "$TMP_DIR/live.html" -w '%{http_code}' \
    "${LIVE_URL}?engkor_check=$(date +%s)-$RANDOM" 2>"$TMP_DIR/curl.log")

  if [ "$HTTP" = "503" ] && [ "$MAINTENANCE" = true ]; then
    ok "실제 사이트: 점검 화면이 켜져 있음 (의도된 상태)"
    explain "점검 중에는 배포된 파일을 GitHub와 비교할 수 없음"
  elif [ "$HTTP" != "200" ]; then
    fail "실제 사이트: 불러오지 못함 (응답 코드 $HTTP)"
    need_fix "실제 사이트가 정상 응답하지 않음"
  elif [ "$MAINTENANCE" = true ]; then
    confirm "실제 사이트: 코드에는 점검 모드가 켜져 있는데 사이트는 열려 있음"
    need_confirm "점검 모드가 사이트에 적용되지 않음"
  elif ! git show "origin/$DEPLOY_BRANCH:index.html" >"$TMP_DIR/main.html" 2>/dev/null; then
    fail "실제 사이트: GitHub의 배포 파일을 읽지 못함"
    need_fix "배포 기준 파일을 읽지 못함"
  elif cmp -s "$TMP_DIR/main.html" "$TMP_DIR/live.html"; then
    ok "실제 사이트: $DEPLOY_BRANCH 의 최신 코드가 반영됨"
  else
    MATCHED=""
    for COMMIT in $(git rev-list --first-parent -100 "origin/$DEPLOY_BRANCH"); do
      if git show "$COMMIT:index.html" >"$TMP_DIR/old.html" 2>/dev/null &&
        cmp -s "$TMP_DIR/old.html" "$TMP_DIR/live.html"; then
        MATCHED="$COMMIT"
        break
      fi
    done

    if [ -n "$MATCHED" ]; then
      confirm "실제 사이트: $DEPLOY_BRANCH 의 최신 코드가 아직 반영되지 않음"
      explain "$(short_titles "$MATCHED..origin/$DEPLOY_BRANCH")"
      need_confirm "사이트 반영 대기"
    else
      fail "실제 사이트: 최근 배포 기록 어느 것과도 일치하지 않음"
      need_fix "사이트가 GitHub 기록과 다름"
    fi
  fi
else
  confirm "실제 사이트: GitHub 상태를 몰라 비교를 건너뜀"
fi

# 5. 최근 변경
printf '\n%s최근 변경%s\n' "$BOLD" "$RESET"
git log --no-merges -1 --date=format:'%Y-%m-%d %H:%M' \
  --format="${DIM}%h | %ad | %an${RESET}%n%s" HEAD
BODY=$(git log --no-merges -1 --format='%b' HEAD |
  grep -Eiv '^(co-authored-by|signed-off-by):')
[ -n "$BODY" ] && printf '\n%s\n' "$BODY"

echo
echo "--------------------------------------------"
case "$FINAL_LEVEL" in
  0) printf '%s%s완료 | 확인할 것이 없음%s\n\n' "$GREEN" "$BOLD" "$RESET" ;;
  1) printf '%s%s확인 | %s%s\n\n' "$YELLOW" "$BOLD" "$SUMMARY" "$RESET" ;;
  *) printf '%s%s오류 | %s%s\n\n' "$RED" "$BOLD" "$SUMMARY" "$RESET" ;;
esac

[ "$FINAL_LEVEL" -lt 2 ]
