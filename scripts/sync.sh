#!/usr/bin/env bash
set -euo pipefail

# 把 fork 的 main 严格对齐上游(upstream/main), 再把工作分支对齐到最新 main 并保留其独有提交。
#
# SYNC_MODE 两种取值:
#   merge  (默认) git merge main  -> 原提交 SHA 不变、不重写历史、普通推送; 多一个 merge commit
#   rebase        git rebase main -> 历史线性; 但 SHA 重写、需 --force-with-lease
# 两种都不丢工作分支的独有提交。绝不用 squash。
#
# 安全边界: 上游只读、从不 push; 所有写操作只落自己的 fork; main 严格等于上游;
#          工作分支的处理只在 DOCS_BRANCH 上做; WIP 只 stash, 不 commit 不 push。
#
# ./scripts/sync.sh --dry-run                              # 先看将做什么
# ./scripts/sync.sh                                        # 默认 merge
# SYNC_MODE=rebase ./scripts/sync.sh                       # 切 rebase
# UPSTREAM_URL=git@github.com:x/y.git ./scripts/sync.sh    # 换上游
# DOCS_BRANCH=other ./scripts/sync.sh                      # 换工作分支

# ── 可配置项(按项目改这里) ──────────────────────────────────────
UPSTREAM_REMOTE="${UPSTREAM_REMOTE:-upstream}"
UPSTREAM_URL="${UPSTREAM_URL:-git@github.adrian9778:0xPlaygrounds/rig.git}"
MAIN_REMOTE="${MAIN_REMOTE:-origin}"
MAIN_BRANCH="${MAIN_BRANCH:-main}"
DOCS_BRANCH="${DOCS_BRANCH:-adrian}"
SYNC_MODE="${SYNC_MODE:-merge}"
CODEGRAPH_INDEX="${CODEGRAPH_INDEX:-auto}"
IGNORE_DIRS=(".codegraph" ".progress")
# ──────────────────────────────────────────────────────────────

DRY_RUN=0
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1

log()  { printf '\033[1;34m[sync]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[sync]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[sync]\033[0m %s\n' "$*" >&2; exit 1; }

run() {
  if (( DRY_RUN )); then log "(dry-run) $*"; else log "$*"; "$@"; fi
}

case "$SYNC_MODE" in
  merge|rebase) ;;
  *) die "SYNC_MODE 只能是 merge 或 rebase, 当前: $SYNC_MODE" ;;
esac
case "$CODEGRAPH_INDEX" in
  auto|on|off) ;;
  *) die "CODEGRAPH_INDEX 只能是 auto|on|off, 当前: $CODEGRAPH_INDEX" ;;
esac

cd_to_git_root() {
  local toplevel
  toplevel="$(git rev-parse --show-toplevel 2>/dev/null)" || die "不在 git 仓库里"
  cd "$toplevel"
}

ensure_upstream_remote() {
  if git remote | grep -qx "$UPSTREAM_REMOTE"; then return 0; fi
  if [[ -z "$UPSTREAM_URL" ]]; then
    die "未配置 remote '$UPSTREAM_REMOTE', 请在脚本顶部设置 UPSTREAM_URL"
  fi
  run git remote add "$UPSTREAM_REMOTE" "$UPSTREAM_URL"
}

STASHED=0
STASH_SHA=""
stash_workdir() {
  if [[ -z "$(git status --porcelain)" ]]; then STASHED=0; return 0; fi
  if (( DRY_RUN )); then log "(dry-run) git stash push --include-untracked -m 'sync.sh auto-stash'"; STASHED=0; return 0; fi
  local out
  out="$(git stash push --include-untracked -m "sync.sh auto-stash $(date '+%F %T')")" || die "stash 失败"
  log "$out"
  STASHED=1
  STASH_SHA="$(git rev-parse 'stash@{0}' 2>/dev/null || true)"
}

restore_one_stash() {
  if (( ! STASHED )); then return 0; fi
  if [[ -z "$STASH_SHA" ]]; then
    warn "未记录到本次 stash 的 SHA, 跳过自动还原, 请手动 git stash list 检查"
    return 1
  fi
  local match
  match="$(git stash list --format='%H %gd' | awk -v s="$STASH_SHA" '$1==s{print $2; exit}')"
  if [[ -z "$match" ]]; then warn "本次 stash 已不在栈中, 跳过还原"; STASHED=0; return 0; fi
  if git stash apply --index "$match"; then
    git stash drop "$match" >/dev/null 2>&1 || true
    STASHED=0
    return 0
  fi
  warn "stash 还原有冲突, 本次改动仍完整保留在 $match, 请手动处理(不要 git stash clear)"
  return 1
}

restore_stash() { restore_one_stash; }

BACKUP_BRANCH=""
cleanup_backup() {
  if [[ -n "$BACKUP_BRANCH" ]] && git show-ref --verify -q "refs/heads/$BACKUP_BRANCH"; then
    run git branch -D "$BACKUP_BRANCH"
  fi
  BACKUP_BRANCH=""
}

restore_on_failure() {
  local rc=$?
  trap - EXIT
  git checkout -f "$DOCS_BRANCH" >/dev/null 2>&1 || true
  git rebase --abort >/dev/null 2>&1 || true
  git merge --abort >/dev/null 2>&1 || true
  if [[ -n "$BACKUP_BRANCH" ]] && git show-ref --verify -q "refs/heads/$BACKUP_BRANCH"; then
    if [[ "$(git branch --show-current)" == "$DOCS_BRANCH" ]]; then
      git reset --hard "$BACKUP_BRANCH" >/dev/null 2>&1 || true
    else
      git reset --hard >/dev/null 2>&1 || true
      git branch -f "$DOCS_BRANCH" "$BACKUP_BRANCH" >/dev/null 2>&1 || true
      git checkout -f "$DOCS_BRANCH" >/dev/null 2>&1 || true
    fi
  else
    git reset --hard >/dev/null 2>&1 || true
  fi
  if (( STASHED )); then
    warn "中途失败(rc=$rc), 恢复现场与 stash 改动"
    restore_one_stash
  fi
  if [[ -n "$BACKUP_BRANCH" ]]; then
    warn "$DOCS_BRANCH 已恢复到同步前状态, $BACKUP_BRANCH 保留作回滚锚点, 确认后 git branch -D $BACKUP_BRANCH"
  fi
  exit "$rc"
}

sync_main() {
  run git fetch --no-tags "$UPSTREAM_REMOTE" --prune
  run git fetch "$MAIN_REMOTE" --prune
  if (( DRY_RUN )); then
    log "(dry-run) 跳过 main 与上游比对/硬重置(需要真实 fetch 后的新 ref)"
    run git push --force-with-lease "$MAIN_REMOTE" "$MAIN_BRANCH"
    return 0
  fi
  local local_main upstream_main
  local_main="$(git rev-parse "$MAIN_BRANCH")"
  upstream_main="$(git rev-parse "$UPSTREAM_REMOTE/$MAIN_BRANCH")"
  if [[ "$local_main" == "$upstream_main" ]]; then
    log "$MAIN_BRANCH 已与上游一致"
  else
    local ahead
    ahead="$(git rev-list --count "${UPSTREAM_REMOTE}/${MAIN_BRANCH}..${MAIN_BRANCH}")"
    if [[ "$ahead" -gt 0 ]]; then
      warn "本地 $MAIN_BRANCH 有 $ahead 个 fork 独有提交, 将被 reset --hard 丢弃(reflog 可找回)"
    fi
    run git checkout "$MAIN_BRANCH"
    run git reset --hard "$UPSTREAM_REMOTE/$MAIN_BRANCH"
  fi
  run git push --force-with-lease "$MAIN_REMOTE" "$MAIN_BRANCH"
}

sync_work() {
  if ! git show-ref --verify -q "refs/heads/$DOCS_BRANCH"; then
    if git ls-remote --exit-code --heads "$MAIN_REMOTE" "$DOCS_BRANCH" >/dev/null 2>&1; then
      run git fetch "$MAIN_REMOTE" --prune
      run git checkout -b "$DOCS_BRANCH" "$MAIN_REMOTE/$DOCS_BRANCH"
    else
      run git checkout -b "$DOCS_BRANCH"
      run git push -u "$MAIN_REMOTE" "$DOCS_BRANCH"
    fi
    return 0
  fi

  run git checkout "$DOCS_BRANCH"
  run git fetch "$MAIN_REMOTE" --prune

  if (( DRY_RUN )); then
    log "(dry-run) 跳过 $DOCS_BRANCH 与 $MAIN_REMOTE/$DOCS_BRANCH 的一致性校验/对齐/推送(需要真实 fetch 后的新 ref)"
    return 0
  fi

  if git ls-remote --exit-code --heads "$MAIN_REMOTE" "$DOCS_BRANCH" >/dev/null 2>&1; then
    if [[ "$(git rev-parse "$DOCS_BRANCH")" != "$(git rev-parse "$MAIN_REMOTE/$DOCS_BRANCH")" ]]; then
      die "本地 $DOCS_BRANCH 与 $MAIN_REMOTE/$DOCS_BRANCH 不一致, 先手动处理再同步"
    fi
  else
    run git push -u "$MAIN_REMOTE" "$DOCS_BRANCH"
  fi

  if [[ "$(git rev-parse "$MAIN_REMOTE/$DOCS_BRANCH")" == "$(git rev-parse "$MAIN_BRANCH")" ]]; then
    log "$DOCS_BRANCH 已与 $MAIN_BRANCH 一致"
    return 0
  fi

  local backup="${DOCS_BRANCH}-backup"
  run git branch -f "$backup" "$DOCS_BRANCH"
  BACKUP_BRANCH="$backup"

  local base unique
  base="$(git merge-base "$DOCS_BRANCH" "$MAIN_BRANCH")"
  unique="$(git rev-list --count "$base..$DOCS_BRANCH")"
  if [[ "$unique" -eq 0 ]]; then
    log "无独有提交, 快进到 $MAIN_BRANCH"
    run git reset --hard "$MAIN_BRANCH"
    run git push "$MAIN_REMOTE" "$DOCS_BRANCH"
    cleanup_backup
    return 0
  fi

  if [[ "$SYNC_MODE" == "rebase" ]]; then
    log "$DOCS_BRANCH 有 $unique 个独有提交, [rebase] 重放到 $MAIN_BRANCH 之后(逐个保留, 历史重写, 需强推)"
    run git rebase "$MAIN_BRANCH"
    run git push --force-with-lease "$MAIN_REMOTE" "$DOCS_BRANCH"
    run git reset --hard "$MAIN_REMOTE/$DOCS_BRANCH"
  else
    log "$DOCS_BRANCH 有 $unique 个独有提交, [merge] 把 $MAIN_BRANCH 合并进来(原提交 SHA 不变, 不重写历史, 普通推送)"
    if git merge-base --is-ancestor "$MAIN_BRANCH" "$DOCS_BRANCH"; then
      log "$MAIN_BRANCH 已包含在 $DOCS_BRANCH 中, 无需合并"
    else
      run git merge "$MAIN_BRANCH" --no-edit -m "merge: 同步 $MAIN_BRANCH 到 $DOCS_BRANCH"
    fi
    run git push "$MAIN_REMOTE" "$DOCS_BRANCH"
  fi
  cleanup_backup
}

ensure_ignored() {
  local name="$1"
  local cur
  cur="$(git branch --show-current)"
  if [[ "$cur" == "$MAIN_BRANCH" ]]; then
    git check-ignore -q "$name/" 2>/dev/null || \
      warn "$name/ 未被 gitignore 覆盖, 但当前分支是 $MAIN_BRANCH(reset --hard 会抹掉它): 请在 $DOCS_BRANCH 的 .gitignore 里加 $name/"
    return 0
  fi
  local -a paths=()
  while IFS= read -r p; do paths+=("$p"); done < <(find . -type d -name "$name" -not -path './.git/*' 2>/dev/null)
  if (( ${#paths[@]} == 0 )); then paths=("$name"); fi
  local p missing=0
  for p in "${paths[@]}"; do
    git check-ignore -q "$p/" 2>/dev/null || missing=1
  done
  if (( missing == 0 )); then return 0; fi
  p="${paths[0]}"
  if [[ ! -e "$p" ]]; then return 0; fi
  if (( DRY_RUN )); then
    warn "(dry-run) $name/ 未被 gitignore 覆盖, 将追加 $name/ 到 $cur 的 .gitignore"
    return 0
  fi
  local gi="$PWD/.gitignore"
  if [[ ! -e "$gi" || ! -s "$gi" ]]; then
    printf '%s/\n' "$name" >> "$gi"
  else
    printf '\n%s/\n' "$name" >> "$gi"
  fi
  warn "$name/ 未被 gitignore 覆盖, 已在 $cur 的 .gitignore 追加 $name/(未提交)"
}

finalize_codegraph() {
  if [[ "$CODEGRAPH_INDEX" == "off" ]]; then return 0; fi
  local d
  for d in "${IGNORE_DIRS[@]}"; do ensure_ignored "$d"; done
  if ! command -v codegraph >/dev/null 2>&1; then
    if [[ "$CODEGRAPH_INDEX" == "on" ]]; then die "CODEGRAPH_INDEX=on 但 PATH 上没有 codegraph"; fi
    warn "PATH 上没有 codegraph, 跳过索引刷新"
    return 0
  fi
  run codegraph status || warn "codegraph status 失败, 忽略"
  if [[ -d .codegraph ]]; then
    run codegraph sync || warn "codegraph sync 失败, 忽略(同步本身已成功)"
  else
    run codegraph init -y || warn "codegraph init 失败, 忽略(同步本身已成功)"
  fi
}

main() {
  cd_to_git_root
  log "git 根: $PWD"
  [[ -n "$(git branch --show-current)" ]] || die "detached HEAD, 先切到分支"
  log "模式: SYNC_MODE=$SYNC_MODE  CODEGRAPH_INDEX=$CODEGRAPH_INDEX  DOCS_BRANCH=$DOCS_BRANCH"

  ensure_upstream_remote
  trap restore_on_failure EXIT
  stash_workdir

  sync_main
  sync_work

  trap - EXIT
  local restore_rc=0
  restore_one_stash || restore_rc=$?
  finalize_codegraph
  if (( restore_rc != 0 )); then
    die "分支已同步, 但工作区改动未能自动还原(仍在 stash 里), 未算作完整成功"
  fi
  log "完成: $MAIN_BRANCH == $UPSTREAM_REMOTE/$MAIN_BRANCH, $DOCS_BRANCH 已对齐($SYNC_MODE), 停在工作分支 $(git branch --show-current)"
}

main "$@"
