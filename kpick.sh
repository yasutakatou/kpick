#!/usr/bin/env bash
# kpick - Interactive Kubernetes namespace/pod/command picker.
#
# 動作:
#   1. 全 namespace を取得し fzf でインクリメンタル検索/選択
#   2. 選択した namespace 内の全 pod を取得し fzf で選択
#   3. YAML 設定ファイルに記述された commands リストから fzf で 1 つ選択
#   4. 選択したコマンドを {namespace} / {pod} 置換のうえ kubectl に渡して実行
#
# 使い方:
#   ./kpick.sh                          # ./kpick.yaml を設定として使う
#   ./kpick.sh <namespace>              # namespace 選択をスキップ (位置引数)
#   ./kpick.sh -c /path/to/conf.yaml    # 設定ファイルを指定
#   ./kpick.sh -n <ns>                  # namespace 選択をスキップ (フラグ)
#   ./kpick.sh --kubeconfig <path>      # kubeconfig 指定
#   ./kpick.sh --context <ctx>          # context 指定
#   ./kpick.sh --dry-run                # 実行せずコマンドを表示
#
# 必要なツール: kubectl, fzf, yq (mikefarah Go 版 または Python 版どちらでも可)
#
# シェル対応:
#   - shebang は bash だが、$SHELL が zsh の場合は自動的に zsh で再実行する。
#   - zsh で動作する際は `emulate -LR bash` で bash 互換モードに切替え、
#     bash 専用組み込みの `mapfile` を関数として再現する。
#   - bash / zsh どちらから直接呼び出しても (例: `bash kpick.sh`, `zsh kpick.sh`)
#     正しく動作する。

#-----------------------------------------------------------
# Shell compatibility (bash / zsh)
#-----------------------------------------------------------
# $SHELL が zsh で、いまは bash で動いているなら zsh で再実行する。
# KPICK_REEXECED で多重 exec を防止。
if [ -n "${BASH_VERSION:-}" ] && [ "${KPICK_REEXECED:-0}" != "1" ]; then
    case "${SHELL:-}" in
        */zsh|zsh)
            if command -v zsh >/dev/null 2>&1; then
                export KPICK_REEXECED=1
                exec zsh "$0" "$@"
            fi
            ;;
    esac
fi

# zsh で動いている場合は bash 互換モードへ切替え、bash 専用機能を補う。
if [ -n "${ZSH_VERSION:-}" ]; then
    # 配列を 0 起点にし、単語分割など bash 互換オプションを有効化する。
    emulate -LR bash

    # mapfile は bash の組み込みコマンド。zsh には存在しないため関数で再現する。
    # 対応オプションは `mapfile -t VAR` のみ (このスクリプトで使う形式)。
    mapfile() {
        local _var="" _line
        while [ $# -gt 0 ]; do
            case "$1" in
                -t)  shift ;;
                --)  shift; _var="${1:-}"; shift; break ;;
                -*)  shift ;;   # 他のオプションは無視
                *)   _var="$1"; shift; break ;;
            esac
        done
        [ -z "$_var" ] && _var="MAPFILE"
        eval "$_var=()"
        while IFS= read -r _line || [ -n "$_line" ]; do
            eval "$_var+=(\"\$_line\")"
        done
    }
fi

set -euo pipefail

#-----------------------------------------------------------
# Defaults
#-----------------------------------------------------------
# スクリプト自身のパス取得。bash は ${BASH_SOURCE[0]}, zsh は $0 を使用。
if [ -n "${BASH_SOURCE:-}" ]; then
    _KPICK_SELF="${BASH_SOURCE[0]}"
else
    _KPICK_SELF="$0"
fi
SCRIPT_DIR="$(cd "$(dirname "$_KPICK_SELF")" && pwd)"
CONFIG_FILE="${KPICK_CONFIG:-${SCRIPT_DIR}/kpick.yaml}"
NAMESPACE=""
KUBECONFIG_FLAG=()
CONTEXT_FLAG=()
DRY_RUN=0

#-----------------------------------------------------------
# Helpers
#-----------------------------------------------------------
die()  { echo "[kpick] エラー: $*" >&2; exit 1; }
info() { echo "[kpick] $*" >&2; }
require_cmd() {
    command -v "$1" >/dev/null 2>&1 \
        || die "コマンド '$1' が見つかりません。インストールしてから再実行してください。"
}
usage() { sed -n '2,/^$/p' "$_KPICK_SELF" | sed 's/^# \{0,1\}//'; exit 0; }

#-----------------------------------------------------------
# Argument parsing
#-----------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        -c|--config)    CONFIG_FILE="$2"; shift 2 ;;
        -n|--namespace) NAMESPACE="$2"; shift 2 ;;
        --kubeconfig)   KUBECONFIG_FLAG=(--kubeconfig "$2"); shift 2 ;;
        --context)      CONTEXT_FLAG=(--context "$2"); shift 2 ;;
        --dry-run)      DRY_RUN=1; shift ;;
        -h|--help)      usage ;;
        -*)             die "不明な引数: $1" ;;
        *)
            [[ -z "$NAMESPACE" ]] || die "namespace は一度しか指定できません: $1"
            NAMESPACE="$1"; shift
            ;;
    esac
done

#-----------------------------------------------------------
# Preconditions
#-----------------------------------------------------------
require_cmd kubectl
require_cmd fzf
require_cmd yq

[[ -f "$CONFIG_FILE" ]] || die "設定ファイルが見つかりません: $CONFIG_FILE"

#-----------------------------------------------------------
# yq variant detection
#   mikefarah yq (Go)   ... `yq` 単独で動く。--arg は非対応。
#                          変数注入は strenv(NAME) / 型判定は `| tag` (=> '!!str', '!!seq')
#   python yq (jq wrap) ... jq の構文で書ける。--arg n "..." と $n、型判定は `| type`
#-----------------------------------------------------------
YQ_VARIANT="py"
if yq --version 2>&1 | grep -qiE 'mikefarah|github\.com/mikefarah'; then
    YQ_VARIANT="go"
fi
info "yq variant: $YQ_VARIANT"

# 名前一覧 (.commands[].name)
yq_get_names() {
    if [[ $YQ_VARIANT == go ]]; then
        yq '.commands[].name' "$CONFIG_FILE"
    else
        yq -r '.commands[].name' "$CONFIG_FILE"
    fi
}

# 指定名の .command の種別を "string" / "array" / "unknown" として返す
yq_command_kind() {
    local name="$1"
    if [[ $YQ_VARIANT == go ]]; then
        local tag
        tag=$(NAME="$name" yq '.commands[] | select(.name == strenv(NAME)) | .command | tag' \
                "$CONFIG_FILE" 2>/dev/null) || tag=""
        case "$tag" in
            "!!seq") echo "array" ;;
            "!!str") echo "string" ;;
            *)       echo "unknown" ;;
        esac
    else
        local t
        t=$(yq -r --arg n "$name" '.commands[] | select(.name == $n) | .command | type' \
              "$CONFIG_FILE" 2>/dev/null) || t=""
        echo "${t:-unknown}"
    fi
}

# 文字列形式の .command を取り出す
yq_command_string() {
    local name="$1"
    if [[ $YQ_VARIANT == go ]]; then
        NAME="$name" yq '.commands[] | select(.name == strenv(NAME)) | .command' "$CONFIG_FILE"
    else
        yq -r --arg n "$name" '.commands[] | select(.name == $n) | .command' "$CONFIG_FILE"
    fi
}

# 配列形式の .command を 1 要素 1 行で出力
yq_command_array() {
    local name="$1"
    if [[ $YQ_VARIANT == go ]]; then
        NAME="$name" yq '.commands[] | select(.name == strenv(NAME)) | .command[]' "$CONFIG_FILE"
    else
        yq -r --arg n "$name" '.commands[] | select(.name == $n) | .command[]' "$CONFIG_FILE"
    fi
}

# 指定名のコマンドを引数配列として標準出力に流す (1 行 1 引数)
load_command_args_for() {
    local name="$1"
    local kind
    kind=$(yq_command_kind "$name")
    case "$kind" in
        array)
            yq_command_array "$name"
            ;;
        string)
            yq_command_string "$name" | tr -s ' \t' '\n' | sed '/^$/d'
            ;;
        *)
            die "command の型を解釈できません (name='$name', kind='$kind')"
            ;;
    esac
}

# 設定の妥当性チェック
NAMES_RAW="$(yq_get_names || true)"
[[ -n "$NAMES_RAW" ]] || die "設定ファイルに commands[] が定義されていません: $CONFIG_FILE"

#-----------------------------------------------------------
# Select namespace
#-----------------------------------------------------------
if [[ -z "$NAMESPACE" ]]; then
    info "namespace 一覧を取得中..."
    NAMESPACES="$(kubectl "${KUBECONFIG_FLAG[@]}" "${CONTEXT_FLAG[@]}" \
        get ns -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')" \
        || die "namespace 取得に失敗しました"

    [[ -n "$NAMESPACES" ]] || die "namespace が 1 件も取得できませんでした"

    NAMESPACE="$(printf '%s\n' "$NAMESPACES" \
        | fzf --prompt='namespace> ' \
              --height=40% --reverse --border \
              --header='[1/3] namespace を選択 (ESC でキャンセル)')" \
        || die "namespace 選択がキャンセルされました"
fi
[[ -n "$NAMESPACE" ]] || die "namespace が選択されていません"
info "選択された namespace: $NAMESPACE"

#-----------------------------------------------------------
# Select pod
#-----------------------------------------------------------
info "pod 一覧を取得中..."
PODS="$(kubectl "${KUBECONFIG_FLAG[@]}" "${CONTEXT_FLAG[@]}" -n "$NAMESPACE" \
    get pods -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.phase}{"\t"}{.spec.containers[0].name}{"\n"}{end}')" \
    || die "pod 取得に失敗しました"
[[ -n "$PODS" ]] || die "namespace '$NAMESPACE' に pod が存在しません"

POD_LINE="$(printf 'POD\tSTATUS\tCONTAINER\n%s\n' "$PODS" \
    | column -t -s $'\t' \
    | fzf --prompt='pod> ' \
          --height=60% --reverse --border \
          --header-lines=1 \
          --header="[2/3] namespace=${NAMESPACE} / pod を選択 (ESC でキャンセル)")" \
    || die "pod 選択がキャンセルされました"

POD="$(awk '{print $1}' <<<"$POD_LINE")"
[[ -n "$POD" ]] || die "pod 名のパースに失敗しました"
info "選択された pod: $POD"

#-----------------------------------------------------------
# Select command
#   起動時に "name <TAB> resolved-shell-quoted-command" の TSV を生成して fzf へ流す。
#   fzf 側では --with-nth=1 で name のみを表示し、preview には {2} を渡すだけにする
#   (preview 内で yq を呼ばないので、yq 構文非互換による事故を回避)。
#-----------------------------------------------------------
build_picker_lines() {
    local name
    while IFS= read -r name; do
        [[ -z "$name" ]] && continue
        local -a args=()
        mapfile -t args < <(load_command_args_for "$name")

        local -a resolved=()
        local a
        for a in "${args[@]}"; do
            a="${a//\{namespace\}/$NAMESPACE}"
            a="${a//\{pod\}/$POD}"
            resolved+=("$a")
        done

        # %q で各要素をシェルクォート → 単一行の表示文字列にする
        local display
        display="$(printf '%q ' "${resolved[@]}")"
        display="${display% }"
        display="${display//$'\t'/ }"   # 念のため TAB を除去 (TSV を壊さないため)

        printf '%s\t%s\n' "$name" "$display"
    done <<< "$NAMES_RAW"
}

PICKER_INPUT="$(build_picker_lines)" || die "コマンド一覧の構築に失敗しました"

# preview は事前計算した {2} を表示するだけ (yq を呼ばない)
PREVIEW_TMPL=$'Resolved kubectl command:\n  kubectl -n %s %s\n'

PICKED="$(printf '%s\n' "$PICKER_INPUT" \
    | fzf --delimiter=$'\t' --with-nth=1 \
          --prompt='command> ' \
          --height=70% --reverse --border \
          --header="[3/3] namespace=${NAMESPACE} pod=${POD} / コマンドを選択 (ESC でキャンセル)" \
          --preview "printf '$PREVIEW_TMPL' '$NAMESPACE' {2}" \
          --preview-window=down:5:wrap)" \
    || die "コマンド選択がキャンセルされました"

CMD_NAME="$(printf '%s' "$PICKED" | cut -f1)"
[[ -n "$CMD_NAME" ]] || die "コマンドが選択されていません"
info "選択されたコマンド: $CMD_NAME"

#-----------------------------------------------------------
# Resolve placeholders and run
#-----------------------------------------------------------
mapfile -t CMD_ARGS < <(load_command_args_for "$CMD_NAME")
[[ ${#CMD_ARGS[@]} -gt 0 ]] || die "選択したコマンドの引数が空です"

FINAL_ARGS=()
for arg in "${CMD_ARGS[@]}"; do
    arg="${arg//\{namespace\}/$NAMESPACE}"
    arg="${arg//\{pod\}/$POD}"
    FINAL_ARGS+=("$arg")
done

# namespace フラグが含まれていなければ自動付与
HAS_NS=0
for a in "${FINAL_ARGS[@]}"; do
    if [[ "$a" == "-n" || "$a" == "--namespace" || "$a" == --namespace=* ]]; then
        HAS_NS=1; break
    fi
done

KUBECTL_CMD=(kubectl "${KUBECONFIG_FLAG[@]}" "${CONTEXT_FLAG[@]}")
if [[ $HAS_NS -eq 0 ]]; then
    KUBECTL_CMD+=(-n "$NAMESPACE")
fi
KUBECTL_CMD+=("${FINAL_ARGS[@]}")

info "実行: ${KUBECTL_CMD[*]}"

if [[ $DRY_RUN -eq 1 ]]; then
    info "--dry-run のため実行しません"
    exit 0
fi

exec "${KUBECTL_CMD[@]}"
