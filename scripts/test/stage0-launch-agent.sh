#!/bin/bash

# テンプレートフォルダの監視を launchd に登録するための plist が、正しく組み立てられるかを
# 測るテスト。make-launch-agent.sh が作る plist の中身を1項目ずつ検査する。
#
# このツールは ~/Library/Application Support/newfile-quickaction/Templates に置いた
# ファイルが増減したとき、クイックアクションの項目を自動で作り直す。その引き金を引くのが
# LaunchAgent（ログイン中のユーザーの権限で動く launchd のジョブ）で、設定は
# ~/Library/LaunchAgents に置く plist 1枚に入る。plist で決まるのは次の3つ。
#
#   1. Label            launchd に対してこのジョブを指す名前。uninstall.sh が
#                       bootout するときにも使うので、config.sh の値と一致していないと
#                       アンインストールしても監視が止まらない
#   2. ProgramArguments 変化があったときに実行するコマンド。generate.sh 単体
#   3. WatchPaths       監視する場所。Templates だけ。bin/ を入れると generate.sh が
#                       自分で作るロックのディレクトリで自己発火して回り続ける
#
# ■ このテストが実環境を変更しない理由
# 危ないコマンドを偽物に差し替えて封じているのではなく、実環境に触る経路をそもそも
# 通らない作りになっている。
#   - make-launch-agent.sh は出力する plist のパスを第1引数で受け取る。このテストは
#     mktemp で作った一時ディレクトリの中を渡すので、~/Library/LaunchAgents には書かない
#   - その結果、launchd に関わるコマンド（launchctl）を1度も呼ばない。設定を書き換える
#     コマンド（defaults / pbs -flush）も呼ばない
#   - 実環境の ~/Library/LaunchAgents は、変化していないことを確かめるために読むだけ
#
# ■ 使い方
#   bash scripts/test/stage0-launch-agent.sh [--keep]
#     --keep  生成物を消さずにパスを表示して終わる（中身を自分で確かめたいとき）
#
# ■ 出力の読み方
#   検査1件につき OK か NG が1行出て、最後に「合格 N / 不合格 N」が出る。
#   不合格が1件でもあれば終了コードは 1。

# -e は付けない。検査が1件落ちても残りを最後まで数えたいため
set -uo pipefail

KEEP=0
if [ "${1:-}" = "--keep" ]; then
  KEEP=1
fi

# 自分の位置からリポジトリ内のパスを解決する。絶対パスは書かない
# （hooks/pre-commit が /Users/ で始まるパスを含む行を見つけるとコミットを止める）
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
MAKE_AGENT="$SCRIPTS_DIR/make-launch-agent.sh"

. "$SCRIPTS_DIR/config.sh"

WORK="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/nfq-stage0-agent.XXXXXX")"
OUT_DIR="$WORK/LaunchAgents"
OUT="$OUT_DIR/agent.plist"

cleanup() {
  if [ "$KEEP" = 1 ]; then
    printf '\n生成物を残しました: %s\n' "$WORK"
  else
    # 消すのは mktemp -d で作った自分のディレクトリだけ。空のときは何もしない
    [ -n "$WORK" ] && /bin/rm -rf "$WORK"
  fi
}
trap cleanup EXIT

PASS=0
FAIL=0
# 検査1件の結果を1行で出す。$1=判定(0なら合格) $2=項目名 $3=実際の値（不一致のときだけ出す）
judge() {
  if [ "$1" = 0 ]; then
    PASS=$((PASS + 1)); printf '    OK   %s\n' "$2"
  else
    FAIL=$((FAIL + 1)); printf '    NG   %s -- 実際: [%s]\n' "$2" "${3:-}"
  fi
}

# plist からキーの値を読む。無いキーのときは空文字列を返す
extract() {
  /usr/bin/plutil -extract "$1" raw -o - "$2" 2>/dev/null || true
}
# キーが存在しないことを確かめる。plutil の終了コードで見る（空文字列の値と区別するため）
absent() {
  if /usr/bin/plutil -extract "$1" raw -o - "$2" >/dev/null 2>&1; then
    return 1
  fi
  return 0
}
# 出力にホームディレクトリのパスを残さない（test-results に貼れる形にする）
# チルダを変数経由で書くのは、スクリプト中の ~ がチルダ展開されないようにするため
hide_home() {
  local tilde='~'
  printf '%s' "${1//$HOME/$tilde}"
}

# 実環境が変わっていないことを後で照合するための、開始時点の記録
REAL_AGENT_DIR="$HOME/Library/LaunchAgents"
before_real="$(/bin/ls -1 "$REAL_AGENT_DIR" 2>/dev/null || true)"

echo "##### 群1: plist の生成と中身"

printf '\n  --- 生成の成否と構文\n'
err_file="$WORK/err.txt"
out_text="$("$MAKE_AGENT" "$OUT" 2>"$err_file")"
rc=$?
[ "$rc" = 0 ] && judge 0 "終了コードが 0" || judge 1 "終了コードが 0" "$rc"
[ -f "$OUT" ] && judge 0 "plist が作られた" || judge 1 "plist が作られた" "無い"
[ -z "$out_text" ] && judge 0 "stdout に何も出ない（返す値が無いという規約）" || judge 1 "stdout に何も出ない" "$out_text"
[ ! -s "$err_file" ] && judge 0 "成功時の stderr が空" || judge 1 "成功時の stderr が空" "$(/bin/cat "$err_file")"
if /usr/bin/plutil -lint -s "$OUT" >/dev/null 2>&1; then
  judge 0 "plist として妥当（plutil -lint）"
else
  judge 1 "plist として妥当（plutil -lint）" "$(/usr/bin/plutil -lint "$OUT" 2>&1)"
fi
case "$(/bin/cat "$OUT")" in
  *PLACEHOLDER-*) judge 1 "雛形の PLACEHOLDER が残っていない" "残っている" ;;
  *) judge 0 "雛形の PLACEHOLDER が残っていない" ;;
esac
mode="$(/usr/bin/stat -f %Lp "$OUT")"
[ "$mode" = 644 ] && judge 0 "パーミッションが 644（mktemp の 600 のままでない）" || judge 1 "パーミッションが 644" "$mode"

printf '\n  --- Label（uninstall.sh がこの名前で監視を外す）\n'
got="$(extract Label "$OUT")"
[ "$got" = "$LAUNCH_AGENT_LABEL" ] && judge 0 "Label が config.sh の LAUNCH_AGENT_LABEL と一致" || judge 1 "Label が LAUNCH_AGENT_LABEL と一致" "$got"
[ "$LAUNCH_AGENT_LABEL" = "$BUNDLE_PREFIX.watcher" ] && judge 0 "LAUNCH_AGENT_LABEL が <prefix>.watcher の形" || judge 1 "LAUNCH_AGENT_LABEL が <prefix>.watcher の形" "$LAUNCH_AGENT_LABEL"
base="$(/usr/bin/basename "$LAUNCH_AGENT_PLIST")"
[ "$base" = "$LAUNCH_AGENT_LABEL.plist" ] && judge 0 "plist のファイル名が <Label>.plist（uninstall が消せる形）" || judge 1 "plist のファイル名が <Label>.plist" "$base"
dir="$(/usr/bin/dirname "$LAUNCH_AGENT_PLIST")"
[ "$dir" = "$HOME/Library/LaunchAgents" ] && judge 0 "plist の置き場所が ~/Library/LaunchAgents" || judge 1 "plist の置き場所が ~/Library/LaunchAgents" "$(hide_home "$dir")"
# 別の実装でも同じ値が読めることを見る（plutil で書いて plutil で読むだけにしない）
pb_got="$(/usr/libexec/PlistBuddy -c "Print :Label" "$OUT" 2>/dev/null || true)"
[ "$pb_got" = "$LAUNCH_AGENT_LABEL" ] && judge 0 "別のパーサ（PlistBuddy）でも Label が同じ" || judge 1 "別のパーサでも Label が同じ" "$pb_got"

printf '\n  --- ProgramArguments（変化したときに走らせるもの）\n'
got="$(extract ProgramArguments.0 "$OUT")"
[ "$got" = "$BIN_DIR/generate.sh" ] && judge 0 "ProgramArguments.0 が bin/generate.sh" || judge 1 "ProgramArguments.0 が bin/generate.sh" "$(hide_home "$got")"
case "$got" in
  /*) judge 0 "ProgramArguments.0 が絶対パス（launchd の PATH に依存しない）" ;;
  *) judge 1 "ProgramArguments.0 が絶対パス" "$(hide_home "$got")" ;;
esac
absent ProgramArguments.1 "$OUT" && judge 0 "ProgramArguments がちょうど1要素" || judge 1 "ProgramArguments がちょうど1要素" "2要素以上ある"
[ -x "$SCRIPTS_DIR/generate.sh" ] && judge 0 "指している generate.sh がリポジトリに実行可能な形で在る" || judge 1 "指している generate.sh が在る" "無い or 実行権が無い"

printf '\n  --- WatchPaths（監視する場所）\n'
got="$(extract WatchPaths.0 "$OUT")"
[ "$got" = "$TEMPLATES_DIR" ] && judge 0 "WatchPaths.0 が Templates" || judge 1 "WatchPaths.0 が Templates" "$(hide_home "$got")"
[ "$got" != "$BIN_DIR" ] && judge 0 "WatchPaths.0 が bin/ でない（ロックで自己発火しない）" || judge 1 "WatchPaths.0 が bin/ でない" "$(hide_home "$got")"
[ "$got" != "$APP_SUPPORT" ] && judge 0 "WatchPaths.0 が親フォルダでない（余計な発火を招かない）" || judge 1 "WatchPaths.0 が親フォルダでない" "$(hide_home "$got")"
absent WatchPaths.1 "$OUT" && judge 0 "WatchPaths がちょうど1要素" || judge 1 "WatchPaths がちょうど1要素" "2要素以上ある"

printf '\n  --- StandardErrorPath（失敗したときだけ行が増えるログ）\n'
got="$(extract StandardErrorPath "$OUT")"
[ "$got" = "$WATCHER_LOG" ] && judge 0 "StandardErrorPath が config.sh の WATCHER_LOG と一致" || judge 1 "StandardErrorPath が config.sh の WATCHER_LOG と一致" "$(hide_home "$got")"
case "$got" in
  "$BIN_DIR"/*) judge 0 "ログが bin/ の下にある（uninstall が bin/ ごと消すので残骸にならない）" ;;
  *) judge 1 "ログが bin/ の下にある" "$(hide_home "$got")" ;;
esac
# ここに置くと、ログを書くこと自体が次の発火を招いて止まらなくなる
case "$got" in
  "$TEMPLATES_DIR"/*) judge 1 "ログが監視対象の下にない（書き込みが自己発火を招かない）" "$(hide_home "$got")" ;;
  *) judge 0 "ログが監視対象の下にない（書き込みが自己発火を招かない）" ;;
esac

printf '\n  --- 入れないと決めたキー\n'
keycount="$(/usr/bin/plutil -p "$OUT" | /usr/bin/grep -c '^  "')"
[ "$keycount" = 4 ] && judge 0 "トップレベルのキーが4つだけ" || judge 1 "トップレベルのキーが4つだけ" "$keycount"
# StandardOutPath は入れない（生成器の stdout は install.sh が読むための記録で、
# launchd 経由では読む相手がいない）
for k in RunAtLoad ThrottleInterval EnvironmentVariables KeepAlive Disabled StandardOutPath; do
  absent "$k" "$OUT" && judge 0 "$k が入っていない" || judge 1 "$k が入っていない" "$(extract "$k" "$OUT")"
done

echo ""
echo "##### 群2: 作り直しと異常系"

printf '\n  --- 同じパスに2回\n'
/bin/cp "$OUT" "$WORK/first.plist"
"$MAKE_AGENT" "$OUT" >/dev/null 2>&1
if /usr/bin/cmp -s "$WORK/first.plist" "$OUT"; then
  judge 0 "2回実行してもバイト列が同じ（値に揺れが混ざっていない）"
else
  judge 1 "2回実行してもバイト列が同じ" "変わった"
fi

printf '\n  --- 別の内容が先にある場合は上書きする（所有者の検査はしない）\n'
alien="$WORK/alien.plist"
/bin/cat > "$alien" <<'ALIEN'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>com.example.someone-else</string>
</dict>
</plist>
ALIEN
/bin/cp "$alien" "$OUT"
if "$MAKE_AGENT" "$OUT" >/dev/null 2>&1; then
  got="$(extract Label "$OUT")"
  [ "$got" = "$LAUNCH_AGENT_LABEL" ] && judge 0 "別の Label の plist があっても置き換える" || judge 1 "別の Label の plist があっても置き換える" "$got"
else
  judge 1 "別の Label の plist があっても置き換える" "終了コードが非ゼロ"
fi
printf '      plist でないテキストが先にある場合\n'
printf 'これは plist ではありません\n' > "$OUT"
"$MAKE_AGENT" "$OUT" >/dev/null 2>&1
if /usr/bin/plutil -lint -s "$OUT" >/dev/null 2>&1; then
  judge 0 "plist でないファイルがあっても置き換える"
else
  judge 1 "plist でないファイルがあっても置き換える" "plist になっていない"
fi

printf '\n  --- 出力先が同名のディレクトリ（macOS の mv は中に移動してしまう）\n'
dir_out="$WORK/LaunchAgents/asdir.plist"
/bin/mkdir -p "$dir_out"
"$MAKE_AGENT" "$dir_out" >"$WORK/d_out.txt" 2>"$WORK/d_err.txt"
rc=$?
[ "$rc" = 1 ] && judge 0 "終了コードが 1" || judge 1 "終了コードが 1" "$rc"
[ -s "$WORK/d_err.txt" ] && judge 0 "stderr に理由が出る" || judge 1 "stderr に理由が出る" "空"
inside="$(/bin/ls -1 "$dir_out" 2>/dev/null || true)"
[ -z "$inside" ] && judge 0 "そのディレクトリの中に何も作られていない" || judge 1 "そのディレクトリの中に何も作られていない" "$inside"

printf '\n  --- 親ディレクトリが無いパス\n'
deep="$WORK/not-yet/LaunchAgents/agent.plist"
if "$MAKE_AGENT" "$deep" >/dev/null 2>&1; then
  [ -f "$deep" ] && judge 0 "親を作って書き込む" || judge 1 "親を作って書き込む" "ファイルが無い"
else
  judge 1 "親を作って書き込む" "終了コードが非ゼロ"
fi

printf '\n  --- 引数\n'
"$MAKE_AGENT" >/dev/null 2>"$WORK/a_err.txt"
rc=$?
[ "$rc" != 0 ] && judge 0 "引数なしは失敗する" || judge 1 "引数なしは失敗する" "0 で終わった"
[ -s "$WORK/a_err.txt" ] && judge 0 "引数なしのとき stderr に使い方が出る" || judge 1 "引数なしのとき stderr に使い方が出る" "空"
(cd "$WORK" && "$MAKE_AGENT" "relative.plist" >/dev/null 2>&1)
rc=$?
[ "$rc" = 1 ] && judge 0 "相対パスは失敗する（どこに書いたか呼び出し元次第になるため）" || judge 1 "相対パスは失敗する" "$rc"
[ ! -f "$WORK/relative.plist" ] && judge 0 "相対パスのとき何も書かれない" || judge 1 "相対パスのとき何も書かれない" "書かれた"

echo ""
echo "##### 群3: 後片付けと実環境"

leftover="$(/bin/ls -1a "$OUT_DIR" 2>/dev/null | /usr/bin/grep '^\.nfq-agent\.' || true)"
[ -z "$leftover" ] && judge 0 "書きかけの一時ファイルが残っていない" || judge 1 "書きかけの一時ファイルが残っていない" "$leftover"
after_real="$(/bin/ls -1 "$REAL_AGENT_DIR" 2>/dev/null || true)"
[ "$before_real" = "$after_real" ] && judge 0 "実環境の ~/Library/LaunchAgents が変わっていない" || judge 1 "実環境の ~/Library/LaunchAgents が変わっていない" "変わった"
if [ -f "$LAUNCH_AGENT_PLIST" ]; then
  judge 1 "実環境に本ツールの plist を作っていない" "存在する"
else
  judge 0 "実環境に本ツールの plist を作っていない"
fi

printf '\n##### 結果: 合格 %s / 不合格 %s\n' "$PASS" "$FAIL"
if [ "$FAIL" != 0 ]; then
  exit 1
fi
