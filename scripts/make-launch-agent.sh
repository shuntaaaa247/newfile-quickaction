#!/bin/bash

# テンプレートの置き場所を監視する LaunchAgent の plist を1つ作る。
# launchd がこの設定を読み込むと、Templates の中身が変わったときに generate.sh が走り、
# クイックアクションの項目がテンプレートに追従する（手で install.sh を再実行しなくてよい）。
#
# 使い方: make-launch-agent.sh <出力する plist のパス>
#
# 出力先を引数で受け取るのは、テストが実環境の ~/Library/LaunchAgents に書かずに
# 生成内容を検査できるようにするため（make-workflow.sh が出力先を引数で取るのと同じ理由）。
# ディレクトリではなくフルパスを受け取るのは、出力が常に1つで、そのパスが config.sh の
# LAUNCH_AGENT_PLIST として既に決まっているため。ファイル名の決定を2箇所に分けると、
# install 側と uninstall 側で食い違う余地ができる。
#
# stdout には何も出さない（呼び出し元に返す値が無い。出力先は呼び出し元が渡した値そのもの）。
# 診断はすべて stderr に出す。
#
# 外部コマンドは絶対パスで呼ぶ。PATH に依存しない形に揃える。

set -euo pipefail

PLIST="${1:?使い方: make-launch-agent.sh <出力する plist のパス>}"

# 相対パスを受け取ると、どこに書いたかが呼び出し元のカレントディレクトリ次第になる
case "$PLIST" in
  /*) ;;
  *)
    echo "エラー: 出力先は絶対パスで指定してください: $PLIST" >&2
    exit 1
    ;;
esac

# config.sh は自分の隣から読む。リポジトリ内でも展開先でも同じコードで動く
SCRIPT_DIR="$(cd -- "$(/usr/bin/dirname -- "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/config.sh"

# このスクリプトが最後まで通過したかを表す。0なら未通過、1なら通過を表す
DONE=0
# 書きかけの plist。完成してから mv で置くので、途中の状態が出力先に現れない
TMP_PLIST=""
# 本スクリプト終了時に、書きかけのファイルを残さない
cleanup() {
  rc=$?
  [ -n "$TMP_PLIST" ] && /bin/rm -f "$TMP_PLIST"
  # 最後までスクリプトが走らなかった(DONE=0)時、明示的に終了コードを1にする
  # (bash 3.2 では set -u による終了時に trap が終了コードを 0 にすることがあるため)
  [ "$DONE" = 1 ] || rc=1
  exit $rc
}
trap cleanup EXIT

# 出力先が存在していて通常ファイルでない場合は、何も書かずに中止する。
# macOS の mv は既存のディレクトリを置き換えず「その中に」移動するので、
# 出力先と同名のディレクトリがあると、書き込みは成功したのに読めない状態になる
if [ -e "$PLIST" ] && [ ! -f "$PLIST" ]; then
  echo "エラー: 出力先がファイルではありません: $PLIST" >&2
  exit 1
fi

# ~/Library/LaunchAgents は存在しない環境がありうるので、自分で作る
PLIST_DIR="$(/usr/bin/dirname -- "$PLIST")"
/bin/mkdir -p "$PLIST_DIR"

# 一時ファイルは出力先と同じディレクトリに作る。別のボリューム($TMPDIR)に作ると、
# 最後の mv が原子的な置き換えにならない
TMP_PLIST="$(/usr/bin/mktemp "$PLIST_DIR/.nfq-agent.XXXXXX")"

# 固定の値だけをここに書き、$HOME を含む値は後から plutil で入れる。
# plutil は XML のエスケープを自分で行うので、アカウント名に & < > が入っていても壊れない。
# PLACEHOLDER- は必ず置き換わる目印で、残っていた場合は下の検査で中止する。
# 雛形の時点でも妥当な plist であること（plutil -replace が通る形）を保つ
/bin/cat > "$TMP_PLIST" <<'PLIST_TEMPLATE'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>PLACEHOLDER-LABEL</string>
	<key>ProgramArguments</key>
	<array/>
	<key>WatchPaths</key>
	<array/>
	<key>StandardErrorPath</key>
	<string>PLACEHOLDER-ERRLOG</string>
</dict>
</plist>
PLIST_TEMPLATE

# Label は uninstall.sh が bootout するときの名前。config.sh の値と食い違うと、
# アンインストールしても監視が止まらない
/usr/bin/plutil -replace Label -string "$LAUNCH_AGENT_LABEL" "$TMP_PLIST"
# 配列には -insert で足す。-replace に ProgramArguments.0 のような添字を渡すと、
# 既存の要素を置き換えずに「その位置に挿入」するので要素が増える(しかも終了コードは 0)。
# 雛形の配列は空にしてあるので、1回 append して1要素になる。
# 1要素で足りるのは generate.sh が引数なしで動くため
/usr/bin/plutil -insert ProgramArguments -string "$BIN_DIR/generate.sh" -append "$TMP_PLIST"
# 監視するのはテンプレートの置き場所だけ。bin/ を入れると、generate.sh 自身が作る
# ロックのディレクトリで自己発火して回り続ける
/usr/bin/plutil -insert WatchPaths -string "$TEMPLATES_DIR" -append "$TMP_PLIST"
# 失敗したときだけ理由が残るログ。VM で測ったところ、正常に発火したときの stderr は 0 バイト
# だった(lint は成功時に無言で、defaults import と pbs -flush も無言)。launchd はログの
# ローテーションをしないが、正常時に増えないので溜まり続けない。
# stdout は受けない。生成器の stdout は install.sh が読むための記録で、launchd 経由では読む
# 相手がおらず、実測で1回の発火あたり約270バイト溜まるだけだった
/usr/bin/plutil -replace StandardErrorPath -string "$WATCHER_LOG" "$TMP_PLIST"

# 置換漏れの自己検査。grep を増やさずシェルの case で見る。
# 置換に失敗したまま置くと、次のログインで launchd が読んで
# 存在しないパスを監視しに行く(~/Library/LaunchAgents はログイン時に自動で読まれる)
case "$(/bin/cat "$TMP_PLIST")" in
  *PLACEHOLDER-*)
    echo "エラー: plist の値を入れ切れませんでした（PLACEHOLDER が残っています）" >&2
    exit 1
    ;;
esac

# 配列に値が入ったことを読み戻して確かめる。-insert が効かなかった場合、配列は空の
# ままになり、上の PLACEHOLDER の検査には掛からない(雛形に置く文字列が無いため)。
# plutil は引数の文字列をそのまま受け取って raw でそのまま返すので、PlistBuddy の -c の
# ような「書き込みと読み戻しが同じ間違いをして一致する」形にはならない
got="$(/usr/bin/plutil -extract ProgramArguments.0 raw -o - "$TMP_PLIST" 2>/dev/null || true)"
if [ "$got" != "$BIN_DIR/generate.sh" ]; then
  echo "エラー: plist の ProgramArguments を入れられませんでした" >&2
  exit 1
fi
got="$(/usr/bin/plutil -extract WatchPaths.0 raw -o - "$TMP_PLIST" 2>/dev/null || true)"
if [ "$got" != "$TEMPLATES_DIR" ]; then
  echo "エラー: plist の WatchPaths を入れられませんでした" >&2
  exit 1
fi

# 雛形は手で書いているので、編集ミスを launchd に渡す前に捕まえる。
# -s を付けると成功時は何も出さず、失敗時だけ理由が出る。
# その出力は stdout に出るので stderr に回す（stdout は何も出さない規約のため）
if ! /usr/bin/plutil -lint -s "$TMP_PLIST" >&2; then
  echo "エラー: 生成した plist が壊れています。書き込みを中止しました。" >&2
  exit 1
fi

# mktemp は 600 で作る。launchd が読める形に揃える
/bin/chmod 644 "$TMP_PLIST"
/bin/mv "$TMP_PLIST" "$PLIST"
# mv で移動が済んだので、cleanup が消す対象から外す
TMP_PLIST=""

DONE=1
