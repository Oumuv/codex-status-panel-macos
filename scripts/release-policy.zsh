#!/bin/zsh
# Shared by the build, package and local installation entry points.
set -euo pipefail

release_error() {
    print -u2 -r -- "release: $*"
    exit 1
}

require_release_workspace() {
    local root=${1:A} common current changes
    [[ -z "${GIT_DIR:-}" && -z "${GIT_WORK_TREE:-}" && -z "${GIT_INDEX_FILE:-}" ]] ||
        release_error '请清除覆盖 Git 工作区或索引的环境变量。'
    current=$(git rev-parse --show-toplevel) || release_error '请从主工作区执行。'
    common=$(git -C "$root" rev-parse --path-format=absolute --git-common-dir)
    [[ ${current:A} == "$root" && ${common:A} == "$root/.git" ]] ||
        release_error '只能在主工作区调用本工作区的交付脚本。'
    [[ "$(git -C "$root" symbolic-ref -q HEAD)" == refs/heads/release ]] ||
        release_error '请先在主工作区切换到 release。'
    changes=$(git -C "$root" status --porcelain=v1 --untracked-files=normal)
    [[ -z "$changes" ]] || release_error 'release 工作区有未提交改动。'
    RELEASE_ROOT=$root
    RELEASE_SHA=$(git -C "$root" rev-parse --verify HEAD)
    [[ ! -L "$root/build" && ! -L "$root/dist" ]] || release_error 'build 和 dist 必须位于主工作区。'
}

require_release_commit() {
    [[ -f "$1" && "$(<"$1")" == "$RELEASE_SHA" ]] ||
        release_error '来源提交与当前 release 不一致。'
}

require_release_source() {
    local source_dir=${1:A} record
    [[ "$source_dir" == "$RELEASE_ROOT" ]] && return 0
    record="${source_dir:h}/source-commit.txt"
    [[ ${source_dir:h:h} == "$RELEASE_ROOT/build" && ${source_dir:h:t} == package.* &&
       ${source_dir:t} == source ]] ||
        release_error '只能使用当前 release 的隔离源码快照。'
    require_release_commit "$record"
}

enable_release_hooks() {
    local hooks="$RELEASE_ROOT/.git/hooks" hook source_file="$RELEASE_ROOT/scripts/release-hook.zsh"
    if git config --get core.hooksPath >/dev/null || [[ -L "$hooks" ]]; then
        release_error '已有自定义 hooks 路径，请先检查兼容性。'
    fi
    for hook in pre-push reference-transaction; do
        if [[ -L "$hooks/$hook" ]] || { [[ -e "$hooks/$hook" ]] && ! cmp -s "$source_file" "$hooks/$hook"; }; then
            release_error "已有 $hook，未覆盖。"
        fi
    done
    mkdir -p "$hooks"
    for hook in pre-push reference-transaction; do
        /usr/bin/install -m 755 "$source_file" "$hooks/$hook"
    done
}

if [[ $ZSH_EVAL_CONTEXT == toplevel ]]; then
    require_release_workspace "${0:A:h:h}"
    case "${1:-}" in
        check) print -r -- "release $RELEASE_SHA" ;;
        enable-hooks) enable_release_hooks ;;
        merge-main)
            [[ "$(git config --local --get panel.acceptedRelease || true)" == "$RELEASE_SHA" ]] ||
                release_error '当前 release 尚未验收，保留在 release 分支。'
            git merge-base --is-ancestor refs/heads/main "$RELEASE_SHA" ||
                release_error 'main 已分叉，请先在 release 集成 main 并重新验收。'
            git switch main
            git merge --ff-only "$RELEASE_SHA"
            ;;
        accept)
            [[ $# == 2 && "$2" == "$RELEASE_SHA" ]] ||
                release_error '请在验收通过后指定当前 release 完整提交 SHA。'
            git config --local panel.acceptedRelease "$RELEASE_SHA"
            print -r -- "已记录本地验收 $RELEASE_SHA"
            ;;
        *) release_error '用法：zsh scripts/release-policy.zsh check | enable-hooks | accept <完整 SHA> | merge-main' ;;
    esac
fi
