#!/bin/bash

# インストール用のコマンド
# curl -fsSL https://raw.githubusercontent.com/shuntaaaa247/newfile-quickaction/main/install.sh | bash

set -euo pipefail

# tarball で取得するリポジトリのパスとブランチ
REPO_ARCHIVE="https://github.com/shuntaaaa247/newfile-quickaction/archive"
NFQ_REF="${NFQ_REF:-main}"

# このスクリプトが最後まで通過したかを表す。0なら未通過、1なら通過を表す
DONE=0
# tarball をダウンロードし、展開するディレクトリ。tarball ではなくクローンで走らせる場合はこの変数(パス)は使用されない。
WORK_DIR=""
# generate.sh が出す処理の記録を受けるファイル
TMP_REPORT=""
# pbs のバックアップの置き場所。中身を書くのは generate.sh
SNAPSHOT_DIR=""
# 本スクリプト終了時に、本スクリプトが作成した一時ファイル等を削除する
cleanup() {
  rc=$?
  [ -n "$TMP_REPORT" ] && rm -f "$TMP_REPORT"
  [ -n "$WORK_DIR" ] && rm -rf "$WORK_DIR"
  # バックアップが書かれないまま終わった場合に、空のディレクトリを残さない
  if [ -n "$SNAPSHOT_DIR" ] && [ ! -f "$SNAPSHOT_DIR/pbs.plist" ]; then
    rmdir "$SNAPSHOT_DIR" 2>/dev/null || true
  fi
  # 最後までスクリプトが走らなかった(DONE=0)時、明示的に終了コードを1にする（bash 3.2 では set -u による終了時に trap が終了コードを 0 にするで、trap文内で直前の終了コードが握り潰されることがあるため）
  [ "$DONE" = 1 ] || rc=1
  exit $rc
}
trap cleanup EXIT

# 必要なコマンドが環境に入っているかチェックを行う関数
require_commands() {
  local missing=""
  local c
  for c in "$@"; do
    # ファイル c が存在し、かつ実行権限があるかを確認する
    [ -x "$c" ] || missing="$missing  - $c"$'\n'
  done
  if [ -n "$missing" ]; then
    echo "エラー: 必要なコマンドが見つかりません。" >&2
    printf '%s' "$missing" >&2
    echo "       macOS の標準コマンドです。パスが変わっていないか確認してください。" >&2
    exit 1
  fi
}

# 必要なスクリプトを github のリポジトリから tarball で取得する関数
fetch_source() {
  require_commands /usr/bin/curl /usr/bin/tar

  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/nfq-src.XXXXXX")"
  echo "配布物を取得しています ($NFQ_REF)…"
  if ! curl -fsSL "$REPO_ARCHIVE/$NFQ_REF.tar.gz" -o "$WORK_DIR/src.tar.gz"; then
    echo "エラー: 配布物をダウンロードできませんでした ($REPO_ARCHIVE/$NFQ_REF.tar.gz)" >&2
    exit 1
  fi
  mkdir "$WORK_DIR/src"
  tar -xzf "$WORK_DIR/src.tar.gz" -C "$WORK_DIR/src" --strip-components=1
  REP_DIR="$WORK_DIR/src"
}

# クローンから ./install.sh（または bash install.sh）で実行されたときだけ、すでに手元にある隣のファイルを使う
# この変数パスは、クローンから実行された場合はこの install.sh があるディレクトリ、 tarball 経由で実行された場合はダウンロードされたスクリプトが最初に展開される一時ディレクトリ(WORK_DIR)のパスとなる
REP_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  REP_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
fi
# 手元に必要なスクリプト、ファイルがない(すなわちリポジトリのクローンではない)場合は、curl | bash で取得、展開する。
if [ -z "$REP_DIR" ] || [ ! -f "$REP_DIR/scripts/config.sh" ] || [ ! -d "$REP_DIR/templates" ]; then
  fetch_source
fi

# クローン or tarball 経由で取得した必要なスクリプトが格納されるファイルを読み込む
. "$REP_DIR/scripts/config.sh"

# インストールするスクリプトが実行時に呼ぶコマンドも、ここでまとめて見る。
# 実行時（右クリック時やテンプレート追加時）に落ちるより、インストール時に落ちたほうが原因が分かる。
#   install.sh 自身 … plutil（バックアップの比較）/ mktemp / launchctl（監視の登録）
#   generate.sh    … plutil / defaults / PlistBuddy / pbs / sed(pb_escape) / mktemp / basename /
#                    cp / rm / mkdir / mv / cat / sleep（後ろの4つはロックの取得と解放に使う）
#   make-workflow.sh … md5 / uuidgen / plutil / sed
#   make-launch-agent.sh … plutil（値入れと lint）/ mktemp / dirname / mkdir / cat / chmod / mv / rm
#   new-file.sh    … cp / chmod / stat / mdls / osascript
require_commands /usr/bin/plutil /usr/bin/defaults /usr/libexec/PlistBuddy \
                 /usr/bin/sed /System/Library/CoreServices/pbs \
                 /usr/bin/mktemp /usr/bin/basename \
                 /bin/mkdir /bin/mv /bin/cat /bin/sleep /bin/rm \
                 /bin/launchctl /usr/bin/dirname \
                 /sbin/md5 /usr/bin/uuidgen \
                 /bin/cp /bin/chmod /usr/bin/stat /usr/bin/mdls /usr/bin/osascript

# テンプレート（クイックアクションで作成するファイル）を格納するディレクトリをユーザーの環境に作成する
mkdir -p "$TEMPLATES_DIR"

# ユーザーの環境に本ツールのアンインストールの形跡(UNINSTALL_NOTE)があれば、インストール前にその形跡を削除する
if [ -f "$APP_SUPPORT/$UNINSTALL_NOTE" ]; then
  rm -f "$APP_SUPPORT/$UNINSTALL_NOTE"
fi

# 本ツールに標準内蔵されるテンプレートをユーザーの環境に保存する
if [ ! -f "$TEMPLATES_DIR/New Text Document.txt" ]; then
  cp -p "$REP_DIR/templates/New Text Document.txt" "$TEMPLATES_DIR"
fi
if [ ! -f "$TEMPLATES_DIR/New Markdown.md" ]; then
  cp -p "$REP_DIR/templates/New Markdown.md" "$TEMPLATES_DIR"
fi

# 本ツールの実行に必要なファイル群をユーザー環境に保存する
# 実行に必要なサブのスクリプトをユーザーの環境に保存する（テンプレート追加時にクイックアクションの設定を自動で再設定するスクリプト）
mkdir -p "$BIN_DIR"
# make-launch-agent.sh は install.sh からしか呼ばないが、インストール後のツリーが
# リポジトリ無しで完結するように入れておく。plist を作り直すのに使える
# (ただし監視の登録 launchctl bootstrap は install.sh 側にあるので、これ単体では監視は始まらない)
cp -p "$REP_DIR/scripts/generate.sh" "$REP_DIR/scripts/make-workflow.sh" "$REP_DIR/scripts/config.sh" \
      "$REP_DIR/scripts/pbs-key.sh" "$REP_DIR/scripts/new-file.sh" \
      "$REP_DIR/scripts/make-launch-agent.sh" "$BIN_DIR/"
# 本ツールの実行前の pbs 設定をバックアップとして保存する（実際の保存処理は後述）
mkdir -p "$PBS_BACKUP_DIR"
# 直近のバックアップ（比較用）。1つも無ければ空
# 日時ディレクトリはゼロ埋め固定長なので、名前順=新しい順になる
PREV="$(ls -1 "$PBS_BACKUP_DIR" | tail -1)"

# バックアップの置き場所を先に作り、書き換え前の pbs は generate.sh に写してもらう。
# 自分で export しないのは、generate.sh も作業用に export するため、2回に分けると
# その間に他のプロセスが pbs を書いた場合にバックアップと書き換えの元がずれるから。
# フォルダの命名規則は変更しない。変更すると上の PREV が最新のバックアップである保証がなくなる。
SNAPSHOT_DIR="$PBS_BACKUP_DIR/$(date "+%Y-%m-%d_%H%M%S")"
mkdir -p "$SNAPSHOT_DIR"

# .workflow の生成と pbs への登録は generate.sh に任せる。
# LaunchAgent の WatchPaths からも同じスクリプトを呼ぶので、ここには実装を置かない。
# テンプレートが1つ失敗しても置き場所の案内は出したいので、終了コードを受け取って最後に返す
TMP_REPORT="$(mktemp "${TMPDIR:-/tmp}/nfq-report.XXXXXX")"
GEN_RC=0
NFQ_PBS_PRESNAPSHOT="$SNAPSHOT_DIR/pbs.plist" "$BIN_DIR/generate.sh" > "$TMP_REPORT" || GEN_RC=$?

# 直近のバックアップと中身が同じなら、今作ったものは捨てる
if [ -f "$SNAPSHOT_DIR/pbs.plist" ]; then
  if [ -n "$PREV" ]; then
    PREV_XML="$(plutil -convert xml1 -o - "$PBS_BACKUP_DIR/$PREV/pbs.plist" 2>/dev/null)" || PREV_XML=""
  else
    PREV_XML=""
  fi
  CURR_XML="$(plutil -convert xml1 -o - "$SNAPSHOT_DIR/pbs.plist" 2>/dev/null)" || CURR_XML=""

  if [ -n "$CURR_XML" ] && [ "$PREV_XML" = "$CURR_XML" ]; then
    rm -f "$SNAPSHOT_DIR/pbs.plist"
    rmdir "$SNAPSHOT_DIR"
    echo "pbs は前回のバックアップ ($PREV) から変化していないため、pbsのバックアップ作成をスキップしました。"
  else
    echo "pbs 変更前に既存pbsのバックアップを $SNAPSHOT_DIR/pbs.plist に保存しました。"
  fi
fi

# テンプレートフォルダの監視を launchd に登録する。
# 生成物(bin/ と Templates/)を置き終えた後に監視を始める。uninstall.sh が
# 「監視を止めてから生成物を消す」のと逆順にして、監視が指す先が常に実在する形を保つ。
# bootstrap した直後に launchd が1回発火することがある。そのとき別の generate.sh が
# 走っていると、ロック(bin/.generate.lock)を取り合って、取れなかった側は最長30秒
# 待った後に終了コード 3 で諦める。これが「衝突」。
# 上の generate.sh は同期で呼んでいるのでここに来た時点で終了済みで、ロックも解放
# されている。だから発火しても取り合いにならない。この2つの順序は入れ替えられない
WATCHER_OK=0
BOOT_ERR=""
if "$BIN_DIR/make-launch-agent.sh" "$LAUNCH_AGENT_PLIST"; then
  # ラベルが空のまま渡すと gui/<UID>/ になり、これは「このユーザーの GUI ドメイン全体」を
  # 指す。ドメインごと bootout するとログアウト相当になるので、空なら必ず止める。
  # 既に登録されている状態で bootstrap すると失敗するため、毎回 bootout してから入れ直す
  # (未登録のときの bootout は失敗するので || true で流す)
  launchctl bootout "gui/$UID/${LAUNCH_AGENT_LABEL:?LAUNCH_AGENT_LABEL is not set}" 2>/dev/null || true
  # 失敗の理由を利用者に見せたいので出力を捕まえる。
  # if の条件部に置くのは、素で書くと set -e で install.sh ごと落ちるため
  if BOOT_ERR="$(launchctl bootstrap "gui/$UID" "$LAUNCH_AGENT_PLIST" 2>&1)"; then
    WATCHER_OK=1
  fi
fi

# generate.sh の記録を読む。レコードは NUL 区切りなのでコマンド置換では受け取れない
# （$( ) は NUL を落とす）。パイプで渡すとサブシェルになって配列が親に残らないため、ファイルから読む
created=()
removed=()
failed=()
while IFS= read -r -d '' rec; do
  case "${rec%%$'\t'*}" in
    created) created+=("${rec#*$'\t'}") ;;
    removed) removed+=("${rec#*$'\t'}") ;;
    failed)  failed+=("${rec#*$'\t'}") ;;
  esac
done < "$TMP_REPORT"

if [ "$GEN_RC" = 2 ]; then
  echo "エラー: .workflow は作成しましたが、pbs への反映を中止したため項目は増えていません。" >&2
  echo "       install.sh をもう一度実行してください。" >&2
fi

echo "Finder で右クリック →「クイックアクション」に、次の項目を追加しました:"
for c in ${created[@]+"${created[@]}"}; do
  echo "  - $c"
done

# 置き場所の案内は、監視が効いているかで変える。
# 効いていないときに「数秒で増えます」と書くと、増えないものを待たせることになる
if [ "$WATCHER_OK" = 1 ]; then
  WATCH_NOTE="ここにファイルを置くと、数秒でメニューの項目が増えます"
else
  WATCH_NOTE="ここにファイルを置いてから install.sh を再実行すると、メニューの項目が増えます"
fi

cat << EOS

テンプレートの置き場所: ${TEMPLATES_DIR}（${WATCH_NOTE}）

macOS $(sw_vers -productVersion) で実行しました（検証済み: 26.6.2 / 12.6.1）。
おかしな挙動があれば、Issue にこの出力全体を貼ってください。
EOS

if [ "$WATCHER_OK" != 1 ]; then
  echo >&2
  echo "警告: テンプレートフォルダの自動監視を登録できませんでした。" >&2
  echo "      クイックアクションの項目は追加されています(上記のとおり)。" >&2
  echo "      テンプレートを足したときは install.sh をもう一度実行してください。" >&2
  if [ -n "$BOOT_ERR" ]; then
    echo "      launchctl の出力: $BOOT_ERR" >&2
  fi
  echo "      設定ファイルは残してあります: $LAUNCH_AGENT_PLIST" >&2
fi

if [ ${#removed[@]} -gt 0 ]; then
  echo "次の古い項目を削除しました:"
  printf '  - %s\n' "${removed[@]}"
fi

DONE=1
if [ ${#failed[@]} -gt 0 ]; then
  echo >&2
  echo "次のテンプレートは追加できませんでした:" >&2
  printf '  - %s\n' "${failed[@]}" >&2
fi
# generate.sh の 1(一部失敗) / 2(反映を中止) / 4(置き場所が無い) は、利用者から見ると
# どれも失敗なので、終了コードは 1 にまとめて返す
[ "$GEN_RC" = 0 ] || exit 1
