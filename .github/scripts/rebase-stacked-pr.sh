#!/usr/bin/env bash
# PR이 머지되면 그 위에 쌓인 PR을 새 기준 브랜치로 옮긴다.
# 필요한 환경 변수: REPO, PR_NUMBER, HEAD_REF, HEAD_SHA, BASE_REF, GH_TOKEN
set -euo pipefail
shopt -s inherit_errexit

# ── GitHub 조회·수정 ─────────────────────────
# 포크에서 온 PR은 푸시 권한이 없어 제외한다.
list_prs() {
  gh api --paginate -X GET "repos/$REPO/pulls" -f state=open -f base="$1" -f per_page=100 \
    --jq '.[] | select(.head.repo.full_name == .base.repo.full_name) | [.number, .head.ref, .base.ref] | @tsv'
}

retarget() {
  local number=$1 current=$2 new_base=$3
  [ "$current" = "$new_base" ] || gh api -X PATCH "repos/$REPO/pulls/$number" -f base="$new_base" --silent
}

report_failure() {
  local number=$1 ref=$2 cutoff=$3 new_base=$4
  gh pr comment "$number" -R "$REPO" --body "⚠️ 아래 PR이 머지됐지만 이 브랜치를 자동으로 rebase하지 못했습니다. 충돌을 직접 풀어 주세요.

\`\`\`
git fetch origin
git switch \"$ref\"
git pull --rebase
git rebase --onto \"origin/$new_base\" $cutoff
git push --force-with-lease
\`\`\`"
}

# ── rebase와 푸시 ────────────────────────────
# 결과가 3-way 병합과 다르면 내용이 빠졌을 수 있어 푸시하지 않는다.
# 마지막으로 본 커밋(tip)과 원격이 다르면 푸시가 거부된다.
rebase_and_push() {
  local ref=$1 tip=$2 cutoff=$3 new_base=$4 expected
  expected=$(git merge-tree --write-tree --merge-base="$cutoff" "origin/$new_base" "$tip") || return 1
  git checkout -q --detach "$tip" || return 1
  git rebase -q --onto "origin/$new_base" "$cutoff" || { git rebase --abort; return 1; }
  [ "$(git rev-parse 'HEAD^{tree}')" = "$expected" ] || return 1
  git push -q --force-with-lease="refs/heads/$ref:$tip" origin "HEAD:refs/heads/$ref"
}

# ── 위에 쌓인 PR 처리 ────────────────────────
# 옛 부모 커밋(old_sha)까지 잘라내고 나머지만 옮긴다. 그 위의 PR도 차례로 반복한다.
restack() {
  local old_sha=$1 new_base=$2 rows number ref current tip cutoff
  shift 2
  rows=$(for base in "$@"; do list_prs "$base"; done)

  while IFS=$'\t' read -r number ref current <&3; do
    [ -n "$number" ] || continue
    tip=$(git rev-parse "refs/remotes/origin/$ref")
    cutoff=$(git merge-base "$old_sha" "$tip")

    # 옛 부모의 커밋이 섞여 있지 않으면 rebase할 필요가 없다.
    if git merge-base --is-ancestor "$cutoff" "origin/$new_base"; then
      retarget "$number" "$current" "$new_base"
      continue
    fi

    if rebase_and_push "$ref" "$tip" "$cutoff" "$new_base"; then
      echo "#$number $ref: $new_base 위로 rebase 완료"
      retarget "$number" "$current" "$new_base"
      # 기본 토큰의 푸시는 CI를 깨우지 않아 직접 실행한다.
      gh workflow run ci-pull-request.yml -R "$REPO" --ref "$ref"
      restack "$tip" "$ref" "$ref"
    else
      echo "::warning::#$number $ref: 자동 rebase 실패"
      retarget "$number" "$current" "$new_base"
      report_failure "$number" "$ref" "$cutoff" "$new_base"
    fi
  done 3<<<"$rows"
}

# ── 시작 ─────────────────────────────────────
# 머지된 브랜치가 이미 지워졌어도 PR 번호로 커밋을 받는다.
# 브랜치가 지워지면 위 PR의 기준이 BASE_REF로 바뀌므로 둘 다 찾는다.
git fetch -q origin '+refs/heads/*:refs/remotes/origin/*' "refs/pull/$PR_NUMBER/head"
restack "$HEAD_SHA" "$BASE_REF" "$HEAD_REF" "$BASE_REF"
