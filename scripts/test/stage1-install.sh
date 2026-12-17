#!/bin/bash

# install.sh と uninstall.sh が、テンプレートフォルダの監視をどう登録・解除するかを
# 隔離環境で測るテスト。段階0（stage0-launch-agent.sh）が plist の中身だけを見るのに対し、
# こちらは install.sh を実際に走らせて、launchctl に何をどの順で渡すかを見る。
#
# ■ なぜ隔離環境が必要か（段階0では足りない理由）
# config.sh のパスはすべて $HOME から始まるので、HOME を差し替えれば Templates / bin /
# PBS_BACKUP / Library/Services / Library/LaunchAgents はサンドボックスに逸れる。
# しかし次の2つは HOME では曲がらない。
#   1. launchctl bootstrap gui/<UID> <plist> … 本物の launchd に、サンドボックスを指す
#      ジョブが本当に登録される。これは実環境の変更
#   2. defaults / pbs … 設定は cfprefsd が持っており HOME を見ない。defaults import は
#      ドメイン全体を置き換えるので、開発機のクイックアクションの設定が本当に書き換わる
# そこでこの2つを偽のコマンド（シム）に差し替える。段階0がシムを要らなかったのは、
# 出力先を引数で逸らすだけで実環境に触る経路を通らなかったため。
#
# ■ 安全が担保される仕組み（4層で確かめる）
#   層1 置換漏れの静的検査 … 複製したスクリプトに、シムに向いていない defaults /
#        pbs / launchctl の呼び出しが残っていないかを、実行前に grep で列挙する。
#        1件でもあればテストを始めずに中止する
#   層2 到達の証明 … シムは呼ばれた引数を1行ずつログに書く。期待する呼び出しと照合する
#   層3 番兵 … 開始時にシム経由で1回呼んでログに出ることを確かめる（PATH の設定ミスの検出）。
#        また launchctl が呼ばれるはずのケースでログが空なら、「呼ばれなかった」ではなく
#        「本物に行った可能性がある」として専用の NG を出す
#   層4 実環境との照合 … 各群の前後で、本物の ~/Library/LaunchAgents、本物の pbs、
#        本物の ~/Library/Services、本ツールのジョブの登録状況を記録して比べる。
#        ここで本物の launchctl を読み取り専用で1回だけ使う（print は状態を変えない）
#
# 万一漏れた場合の戻し方（この行はテストが失敗したときのために残している）:
#   /bin/launchctl bootout gui/$(id -u)/<ラベル>
#   rm -f ~/Library/LaunchAgents/<ラベル>.plist
#
# ■ 使い方
#   bash scripts/test/stage1-install.sh [--keep]
#     --keep  サンドボックスを消さずにパスを表示して終わる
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

# 自分の位置からリポジトリを解決する。絶対パスは書かない
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

# 実環境の値を知るために読む（照合に使う。ここで読んだ $HOME 由来の値は書き込みには使わない）
. "$REPO_DIR/scripts/config.sh"
REAL_LAUNCH_AGENT_PLIST="$LAUNCH_AGENT_PLIST"
REAL_AGENT_DIR="$HOME/Library/LaunchAgents"
REAL_SERVICES_DIR="$SERVICES_DIR"
REAL_LABEL="$LAUNCH_AGENT_LABEL"
REAL_HOME="$HOME"

SANDBOX="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/nfq-stage1.XXXXXX")"
REPO="$SANDBOX/repo"
SHIM="$SANDBOX/shim"
CALLS="$SANDBOX/calls.log"
FAKE_PBS="$SANDBOX/fake-pbs.plist"

cleanup() {
  if [ "$KEEP" = 1 ]; then
    printf '\nサンドボックスを残しました: %s\n' "$SANDBOX"
  else
    # 消すのは mktemp -d で作った自分のディレクトリだけ。空のときは何もしない
    [ -n "$SANDBOX" ] && /bin/rm -rf "$SANDBOX"
  fi
}
trap cleanup EXIT

PASS=0
FAIL=0
judge() {
  if [ "$1" = 0 ]; then
    PASS=$((PASS + 1)); printf '    OK   %s\n' "$2"
  else
    FAIL=$((FAIL + 1)); printf '    NG   %s -- 実際: [%s]\n' "$2" "${3:-}"
  fi
}
# 出力にホームディレクトリのパスを残さない
hide_home() {
  local tilde='~'
  local s="${1//$SANDBOX/<sandbox>}"
  printf '%s' "${s//$REAL_HOME/$tilde}"
}

###############################################################################
# 複製を作る
###############################################################################
# git archive ではなく作業ツリーからコピーする。コミット前の変更を測るため
/bin/mkdir -p "$REPO/scripts/test" "$SHIM"
/bin/cp "$REPO_DIR/install.sh" "$REPO_DIR/uninstall.sh" "$REPO/"
/bin/cp "$REPO_DIR"/scripts/*.sh "$REPO/scripts/"
/bin/cp -R "$REPO_DIR/templates" "$REPO/templates"

###############################################################################
# シムを作る
###############################################################################
# 呼ばれた引数を記録する共通部分。引数ごとに [] で囲むのは、空白を含む引数と
# 引数の個数の違いを見分けられるようにするため
/bin/cat > "$SHIM/_log.sh" <<'SHIM_LOG'
log_call() {
  local name="$1"; shift
  local line="$name"
  local a
  for a in "$@"; do
    line="$line	[$a]"
  done
  printf '%s\n' "$line" >> "$NFQ_CALLS_LOG"
}
SHIM_LOG

/bin/cat > "$SHIM/launchctl" <<'SHIM_LAUNCHCTL'
#!/bin/bash
# 本物の launchctl は呼ばない。引数を記録して、指定された終了コードを返すだけ
. "$(dirname -- "${BASH_SOURCE[0]}")/_log.sh"
log_call launchctl "$@"
case "${1:-}" in
  bootout)   exit "${NFQ_SHIM_BOOTOUT_RC:-0}" ;;
  bootstrap) 
    if [ -n "${NFQ_SHIM_BOOTSTRAP_MSG:-}" ]; then
      echo "$NFQ_SHIM_BOOTSTRAP_MSG" >&2
    fi
    exit "${NFQ_SHIM_BOOTSTRAP_RC:-0}"
    ;;
  *) exit 0 ;;
esac
SHIM_LAUNCHCTL

/bin/cat > "$SHIM/defaults" <<'SHIM_DEFAULTS'
#!/bin/bash
# 本物の設定(cfprefsd)には触らない。偽の plist を読み書きするだけ
. "$(dirname -- "${BASH_SOURCE[0]}")/_log.sh"
log_call defaults "$@"
case "${1:-}" in
  export)
    # defaults export <ドメイン> <ファイル>
    /bin/cp "$NFQ_FAKE_PBS" "$3"
    ;;
  import)
    # defaults import <ドメイン> <ファイル>
    /bin/cp "$3" "$NFQ_FAKE_PBS"
    ;;
  *)
    echo "シムが知らない defaults の使い方: $*" >&2
    exit 1
    ;;
esac
SHIM_DEFAULTS

/bin/cat > "$SHIM/pbs" <<'SHIM_PBS'
#!/bin/bash
# Services のキャッシュ更新。記録するだけで何もしない
. "$(dirname -- "${BASH_SOURCE[0]}")/_log.sh"
log_call pbs "$@"
exit 0
SHIM_PBS

/bin/chmod 755 "$SHIM/launchctl" "$SHIM/defaults" "$SHIM/pbs"

###############################################################################
# 複製側の絶対パス呼びをシムに向ける
###############################################################################
# generate.sh と uninstall.sh は defaults と pbs を絶対パスで呼ぶので、PATH を
# 変えただけでは捕まらない。複製側のファイルだけを書き換える
for f in "$REPO/install.sh" "$REPO/uninstall.sh" "$REPO"/scripts/*.sh; do
  /usr/bin/sed -i '' \
    -e "s|/usr/bin/defaults|$SHIM/defaults|g" \
    -e "s|/System/Library/CoreServices/pbs|$SHIM/pbs|g" \
    -e "s|/bin/launchctl|$SHIM/launchctl|g" \
    "$f"
done

###############################################################################
# 偽の pbs（手書きのフィクスチャ）
###############################################################################
# 実環境のコピーではなく手で書く。他のアプリのキーと、NSServicesStatus の外にある
# キーを入れておき、本ツールの書き込みがそれらを巻き込まないことを見る
/bin/cat > "$FAKE_PBS" <<'FIXTURE'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>NSServicesStatus</key>
	<dict>
		<key>com.example.other - Do Something - runWorkflowAsService</key>
		<dict>
			<key>enabled_context_menu</key>
			<true/>
		</dict>
	</dict>
	<key>NSUnrelatedTopLevelKey</key>
	<string>keep me</string>
</dict>
</plist>
FIXTURE

###############################################################################
# 層1: 置換漏れの静的検査（ここで落ちたら何も実行しない）
###############################################################################
echo "##### 層1: 置換漏れの静的検査"
leak=""
for f in "$REPO/install.sh" "$REPO/uninstall.sh" "$REPO"/scripts/*.sh; do
  # シムに向いていない呼び出しが残っていないか。裸呼びは PATH で捕まるので対象外
  hits="$(/usr/bin/grep -n '/usr/bin/defaults\|/System/Library/CoreServices/pbs\|/bin/launchctl' "$f" || true)"
  if [ -n "$hits" ]; then
    leak="$leak$f:"$'\n'"$hits"$'\n'
  fi
done
if [ -n "$leak" ]; then
  judge 1 "複製側に本物のコマンドへの絶対パスが残っていない" "$(hide_home "$leak")"
  printf '\n##### 結果: 置換漏れがあるためテストを中止しました\n'
  exit 1
fi
judge 0 "複製側に本物のコマンドへの絶対パスが残っていない"

###############################################################################
# 層3: 番兵（シムが PATH で拾われることの自己テスト）
###############################################################################
export NFQ_CALLS_LOG="$CALLS"
export NFQ_FAKE_PBS="$FAKE_PBS"
export PATH="$SHIM:$PATH"
: > "$CALLS"
launchctl selftest-marker >/dev/null 2>&1
if /usr/bin/grep -q 'selftest-marker' "$CALLS"; then
  judge 0 "シムが PATH で拾われている（番兵）"
else
  judge 1 "シムが PATH で拾われている（番兵）" "ログに出ない"
  printf '\n##### 結果: シムに到達できないためテストを中止しました\n'
  exit 1
fi

###############################################################################
# 層4: 実環境の事前記録
###############################################################################
before_agents="$(/bin/ls -1 "$REAL_AGENT_DIR" 2>/dev/null || true)"
before_services="$(/bin/ls -1 "$REAL_SERVICES_DIR" 2>/dev/null || true)"
before_pbs="$(/usr/bin/defaults export pbs - 2>/dev/null | /sbin/md5 -q || true)"
# 本物の launchctl を読み取り専用で1回だけ使う。print は状態を変えない
if /bin/launchctl print "gui/$(/usr/bin/id -u)/$REAL_LABEL" >/dev/null 2>&1; then
  before_job="registered"
else
  before_job="not-registered"
fi

###############################################################################
# install.sh を1回走らせる
###############################################################################
# $1 = このケース用の HOME
run_install() {
  local home="$1"
  /bin/mkdir -p "$home"
  : > "$CALLS"
  ( cd "$REPO" && HOME="$home" /bin/bash ./install.sh >"$SANDBOX/out.txt" 2>"$SANDBOX/err.txt" )
  echo $?
}
run_uninstall() {
  local home="$1"
  : > "$CALLS"
  ( cd "$REPO" && HOME="$home" /bin/bash ./uninstall.sh >"$SANDBOX/out.txt" 2>"$SANDBOX/err.txt" )
  echo $?
}
# シムのログから、あるコマンドの n 番目の呼び出し行を取る
nth_call() {
  /usr/bin/grep "^$1	" "$CALLS" 2>/dev/null | /usr/bin/sed -n "$2p"
}

echo ""
echo "##### 群A: install.sh の正常系"
H1="$SANDBOX/home1"
rc="$(run_install "$H1")"
[ "$rc" = 0 ] && judge 0 "install.sh が終了コード 0" || judge 1 "install.sh が終了コード 0" "$rc  stderr=$(hide_home "$(/bin/cat "$SANDBOX/err.txt")")"
AGENT_PLIST="$H1/Library/LaunchAgents/$REAL_LABEL.plist"
[ -f "$AGENT_PLIST" ] && judge 0 "サンドボックスに plist が作られた" || judge 1 "サンドボックスに plist が作られた" "無い"

# plist の中身がサンドボックスを指しているか（本物の HOME を指していないか）
got="$(/usr/bin/plutil -extract WatchPaths.0 raw -o - "$AGENT_PLIST" 2>/dev/null || true)"
[ "$got" = "$H1/Library/Application Support/newfile-quickaction/Templates" ] && judge 0 "WatchPaths がサンドボックスの Templates を指す" || judge 1 "WatchPaths がサンドボックスの Templates を指す" "$(hide_home "$got")"
case "$got" in
  "$REAL_HOME"/*) judge 1 "plist が本物の HOME を指していない" "$(hide_home "$got")" ;;
  *) judge 0 "plist が本物の HOME を指していない" ;;
esac
got="$(/usr/bin/plutil -extract ProgramArguments.0 raw -o - "$AGENT_PLIST" 2>/dev/null || true)"
[ -x "$got" ] && judge 0 "ProgramArguments が指す generate.sh が実在して実行可能（置く順序が正しい）" || judge 1 "ProgramArguments が指す generate.sh が実在して実行可能" "$(hide_home "$got")"

# bin/ に入るスクリプト。install.sh が終わった後に呼ばれるものと、plist を作り直すための1本
BIN1="$H1/Library/Application Support/newfile-quickaction/bin"
for f in generate.sh make-workflow.sh config.sh pbs-key.sh new-file.sh make-launch-agent.sh; do
  [ -f "$BIN1/$f" ] && judge 0 "bin/ に $f がある" || judge 1 "bin/ に $f がある" "無い"
done
[ -x "$BIN1/make-launch-agent.sh" ] && judge 0 "bin/make-launch-agent.sh に実行権限がある（cp -p で引き継がれる）" || judge 1 "bin/make-launch-agent.sh に実行権限がある" "無い"

# bin/ のコピーが単体で動くか。install.sh はこのコピーを呼ぶので、動かなければ監視が登録できない
if HOME="$H1" "$BIN1/make-launch-agent.sh" "$SANDBOX/standalone.plist" 2>"$SANDBOX/sa-err.txt"; then
  judge 0 "bin/ のコピーを単体で実行できる（config.sh が隣にあるので自立している）"
  /usr/bin/cmp -s "$SANDBOX/standalone.plist" "$AGENT_PLIST" && judge 0 "単体で作った plist が install.sh が作ったものと同一" || judge 1 "単体で作った plist が install.sh が作ったものと同一" "違う"
else
  judge 1 "bin/ のコピーを単体で実行できる" "$(hide_home "$(/bin/cat "$SANDBOX/sa-err.txt")")"
  judge 1 "単体で作った plist が install.sh が作ったものと同一" "作れなかった"
fi

# 呼び出しの順序
n_launchctl="$(/usr/bin/grep -c '^launchctl	' "$CALLS" || true)"
[ "$n_launchctl" = 2 ] && judge 0 "launchctl の呼び出しがちょうど2回" || judge 1 "launchctl の呼び出しがちょうど2回" "$n_launchctl"
first="$(nth_call launchctl 1)"
second="$(nth_call launchctl 2)"
case "$first" in
  *"[bootout]"*) judge 0 "1回目が bootout（既に登録されていても入れ直せる形）" ;;
  *) judge 1 "1回目が bootout" "$(hide_home "$first")" ;;
esac
case "$second" in
  *"[bootstrap]"*) judge 0 "2回目が bootstrap" ;;
  *) judge 1 "2回目が bootstrap" "$(hide_home "$second")" ;;
esac
# ドメイン丸ごとの操作になっていないか（サービス名が空の形を出していないか）
case "$first" in
  *"[gui/$(/usr/bin/id -u)/$REAL_LABEL]"*) judge 0 "bootout の対象がラベル付き（ドメイン丸ごとでない）" ;;
  *) judge 1 "bootout の対象がラベル付き" "$(hide_home "$first")" ;;
esac
case "$second" in
  *"[gui/$(/usr/bin/id -u)]"*"[$AGENT_PLIST]"*) judge 0 "bootstrap にドメインと plist のパスが渡る" ;;
  *) judge 1 "bootstrap にドメインと plist のパスが渡る" "$(hide_home "$second")" ;;
esac
# 案内文
if /usr/bin/grep -q '数秒でメニューの項目が増えます' "$SANDBOX/out.txt"; then
  judge 0 "置き場所の案内が自動反映の文面になっている"
else
  judge 1 "置き場所の案内が自動反映の文面になっている" "$(hide_home "$(/usr/bin/grep '置き場所' "$SANDBOX/out.txt" || true)")"
fi
[ ! -s "$SANDBOX/err.txt" ] && judge 0 "正常時は stderr に何も出ない" || judge 1 "正常時は stderr に何も出ない" "$(hide_home "$(/bin/cat "$SANDBOX/err.txt")")"

printf '\n  --- 同梱する初期テンプレート（install.sh 直後に2つだけ）\n'
TPL1="$H1/Library/Application Support/newfile-quickaction/Templates"
# 隠しファイルも数える。install.sh 直後は Finder が関与しないので .DS_Store は作られない前提
n_tpl="$(/bin/ls -1a "$TPL1" 2>/dev/null | /usr/bin/grep -vc '^\.\{1,2\}$' || true)"
[ "$n_tpl" = 2 ] && judge 0 "Templates の中身がちょうど2つ" || judge 1 "Templates の中身がちょうど2つ" "${n_tpl}個: $(/bin/ls -1a "$TPL1" 2>/dev/null | /usr/bin/grep -v '^\.\{1,2\}$' | /usr/bin/tr '\n' ' ')"
for f in "New Text Document.txt" "New Markdown.md"; do
  [ -f "$TPL1/$f" ] && judge 0 "Templates に $f がある" || judge 1 "Templates に $f がある" "無い"
done
# ディレクトリを置かれると generate.sh が黙って無視するので、通常のファイルであることまで見る
for f in "New Text Document.txt" "New Markdown.md"; do
  [ -d "$TPL1/$f" ] && judge 1 "$f が通常のファイル" "ディレクトリになっている" || judge 0 "$f が通常のファイル"
done
# 同梱側が増えると完了判定が崩れるので、リポジトリの templates/ も数える
n_repo="$(/bin/ls -1a "$REPO/templates" 2>/dev/null | /usr/bin/grep -vc '^\.\{1,2\}$' || true)"
[ "$n_repo" = 2 ] && judge 0 "リポジトリの templates/ も2つだけ（同梱が増えていない）" || judge 1 "リポジトリの templates/ も2つだけ" "${n_repo}個"

printf '\n  --- ドット始まりのテンプレートは登録されない（generate.sh の走査）\n'
# ここが段階0（stage0-naming.sh）では測れない部分。あちらは make-workflow.sh に名前を
# 1つ渡す形なので、走査そのものを通らない。install.sh から generate.sh を走らせて確かめる
DOT_H="$SANDBOX/home-dot"
DOT_TPL="$DOT_H/Library/Application Support/newfile-quickaction/Templates"
/bin/mkdir -p "$DOT_TPL"
# install.sh は初期テンプレートを「その名前が無ければ置く」ので、先に作っておいても邪魔しない
printf 'x\n' > "$DOT_TPL/.gitignore"
printf 'x\n' > "$DOT_TPL/.DS_Store"
rc="$(run_install "$DOT_H")"
[ "$rc" = 0 ] && judge 0 "ドット始まりがあっても install.sh は終了コード 0" || judge 1 "ドット始まりがあっても install.sh は終了コード 0" "$rc  stderr=$(hide_home "$(/bin/cat "$SANDBOX/err.txt")")"

DOT_SRV="$DOT_H/Library/Services"
for f in .gitignore .DS_Store; do
  [ ! -e "$DOT_SRV/$f.workflow" ] && judge 0 "$f のバンドルが作られていない" || judge 1 "$f のバンドルが作られていない" "ある"
done
# 走査が走ったこと自体の確認。これが無いと「何も登録されていないから通った」になりうる
[ -d "$DOT_SRV/New Markdown.md.workflow" ] && judge 0 "通常のテンプレートは登録されている（検査が空振りでない）" || judge 1 "通常のテンプレートは登録されている" "$(/bin/ls -1a "$DOT_SRV" 2>/dev/null | /usr/bin/tr '\n' ' ')"
# -a を付けるのは、ドット始まりのバンドルができていたら数に出すため
n_bundles="$(/bin/ls -1ad "$DOT_SRV"/*.workflow "$DOT_SRV"/.*.workflow 2>/dev/null | /usr/bin/wc -l | /usr/bin/tr -d ' ')"
[ "$n_bundles" = 2 ] && judge 0 "バンドルは初期テンプレートの2つだけ" || judge 1 "バンドルは初期テンプレートの2つだけ" "$n_bundles 個"
# pbs にもキーが増えていないこと。ドット始まりのキーが残ると uninstall で消えない
if /usr/bin/grep -q 'gitignore\|DS_Store' "$FAKE_PBS"; then
  judge 1 "pbs にドット始まりのキーが無い" "$(/usr/bin/grep -o '[^<>]*\(gitignore\|DS_Store\)[^<>]*' "$FAKE_PBS" | head -2 | /usr/bin/tr '\n' ' ')"
else
  judge 0 "pbs にドット始まりのキーが無い"
fi
# テンプレート自体は消されない（走査が無視するだけで、掃除の対象にはしない）
[ -f "$DOT_TPL/.gitignore" ] && judge 0 "ドット始まりのテンプレートは消されない（無視するだけ）" || judge 1 "ドット始まりのテンプレートは消されない" "消えた"

printf '\n  --- 2回目の実行（冪等性）\n'
/bin/cp "$AGENT_PLIST" "$SANDBOX/agent-first.plist"
rc="$(run_install "$H1")"
[ "$rc" = 0 ] && judge 0 "2回目も終了コード 0" || judge 1 "2回目も終了コード 0" "$rc"
/usr/bin/cmp -s "$SANDBOX/agent-first.plist" "$AGENT_PLIST" && judge 0 "plist の内容が変わらない" || judge 1 "plist の内容が変わらない" "変わった"
n_launchctl="$(/usr/bin/grep -c '^launchctl	' "$CALLS" || true)"
[ "$n_launchctl" = 2 ] && judge 0 "2回目も bootout と bootstrap の2回（無条件に入れ直す）" || judge 1 "2回目も bootout と bootstrap の2回" "$n_launchctl"
n_tpl="$(/bin/ls -1a "$TPL1" 2>/dev/null | /usr/bin/grep -vc '^\.\{1,2\}$' || true)"
[ "$n_tpl" = 2 ] && judge 0 "2回目でもテンプレートは2つのまま（重複して増えない）" || judge 1 "2回目でもテンプレートは2つのまま" "${n_tpl}個"

# 「無ければ置く、あれば触らない」規則。利用者が初期テンプレートを編集しても上書きしない
printf 'edited by user\n' > "$TPL1/New Markdown.md"
rc="$(run_install "$H1")"
[ "$rc" = 0 ] && judge 0 "テンプレートを編集した状態でも終了コード 0" || judge 1 "テンプレートを編集した状態でも終了コード 0" "$rc"
[ "$(/bin/cat "$TPL1/New Markdown.md")" = "edited by user" ] && judge 0 "編集した初期テンプレートが上書きされない" || judge 1 "編集した初期テンプレートが上書きされない" "中身が戻された"
n_tpl="$(/bin/ls -1a "$TPL1" 2>/dev/null | /usr/bin/grep -vc '^\.\{1,2\}$' || true)"
[ "$n_tpl" = 2 ] && judge 0 "編集後も2つのまま（別名で増えない）" || judge 1 "編集後も2つのまま" "${n_tpl}個"

echo ""
echo "##### 群B: 監視を登録できないとき"
printf '\n  --- bootout が失敗しても bootstrap に進む（初回は未登録で必ず失敗する）\n'
H2="$SANDBOX/home2"
rc="$(NFQ_SHIM_BOOTOUT_RC=3 run_install "$H2")"
[ "$rc" = 0 ] && judge 0 "install.sh は終了コード 0" || judge 1 "install.sh は終了コード 0" "$rc"
second="$(nth_call launchctl 2)"
case "$second" in
  *"[bootstrap]"*) judge 0 "bootout の失敗で止まらず bootstrap が呼ばれる" ;;
  *) judge 1 "bootout の失敗で止まらず bootstrap が呼ばれる" "$(hide_home "$second")" ;;
esac

printf '\n  --- bootstrap が失敗したとき\n'
H3="$SANDBOX/home3"
rc="$(NFQ_SHIM_BOOTSTRAP_RC=5 NFQ_SHIM_BOOTSTRAP_MSG="Bootstrap failed: 5: Input/output error" run_install "$H3")"
[ "$rc" = 0 ] && judge 0 "install.sh は終了コード 0（主機能は使えるので失敗にしない）" || judge 1 "install.sh は終了コード 0" "$rc"
err="$(/bin/cat "$SANDBOX/err.txt")"
case "$err" in
  *"自動監視を登録できませんでした"*) judge 0 "stderr に警告が出る" ;;
  *) judge 1 "stderr に警告が出る" "$(hide_home "$err")" ;;
esac
case "$err" in
  *"項目は追加されています"*) judge 0 "できたことが残っていると伝える" ;;
  *) judge 1 "できたことが残っていると伝える" "$(hide_home "$err")" ;;
esac
case "$err" in
  *"Input/output error"*) judge 0 "launchctl の出力をそのまま見せる（Issue に貼れる形）" ;;
  *) judge 1 "launchctl の出力をそのまま見せる" "$(hide_home "$err")" ;;
esac
[ -f "$H3/Library/LaunchAgents/$REAL_LABEL.plist" ] && judge 0 "plist は残す（手で bootstrap し直せる）" || judge 1 "plist は残す" "消えている"
if /usr/bin/grep -q 'install.sh を再実行すると、メニューの項目が増えます' "$SANDBOX/out.txt"; then
  judge 0 "置き場所の案内が再実行を促す文面に変わる"
else
  judge 1 "置き場所の案内が再実行を促す文面に変わる" "$(hide_home "$(/usr/bin/grep '置き場所' "$SANDBOX/out.txt" || true)")"
fi
if /usr/bin/grep -q 'クイックアクション' "$SANDBOX/out.txt"; then
  judge 0 "追加した項目の一覧は通常どおり出る（成功部分が隠れない）"
else
  judge 1 "追加した項目の一覧は通常どおり出る" "出ていない"
fi

printf '\n  --- plist を作れないとき（親ディレクトリが書けない）\n'
H4="$SANDBOX/home4"
/bin/mkdir -p "$H4/Library/LaunchAgents"
/bin/chmod 500 "$H4/Library/LaunchAgents"
rc="$(run_install "$H4")"
/bin/chmod 755 "$H4/Library/LaunchAgents"
[ "$rc" = 0 ] && judge 0 "install.sh は終了コード 0" || judge 1 "install.sh は終了コード 0" "$rc"
n_bootstrap="$(/usr/bin/grep -c '\[bootstrap\]' "$CALLS" || true)"
[ "$n_bootstrap" = 0 ] && judge 0 "plist を作れなかったときは bootstrap を呼ばない" || judge 1 "plist を作れなかったときは bootstrap を呼ばない" "$n_bootstrap 回呼んだ"
n_bootout="$(/usr/bin/grep -c '\[bootout\]' "$CALLS" || true)"
[ "$n_bootout" = 0 ] && judge 0 "bootout も呼ばない（条件の入れ子が正しい）" || judge 1 "bootout も呼ばない" "$n_bootout 回呼んだ"

echo ""
echo "##### 群C: ラベルが空のときの事故ガード"
# ラベルが空のまま bootout すると gui/<UID>/ になり、ドメイン丸ごとの bootout になる
# （ログアウト相当）。config.sh の編集ミスでこれが起きないことを確かめる
H5="$SANDBOX/home5"
/usr/bin/sed -i '' 's|^LAUNCH_AGENT_LABEL=.*|LAUNCH_AGENT_LABEL=""|' "$REPO/scripts/config.sh"
rc="$(run_install "$H5")"
dangerous="$(/usr/bin/grep "\[gui/$(/usr/bin/id -u)/\]" "$CALLS" || true)"
[ -z "$dangerous" ] && judge 0 "ドメイン丸ごとを指す bootout を出さない" || judge 1 "ドメイン丸ごとを指す bootout を出さない" "$(hide_home "$dangerous")"
[ "$rc" != 0 ] && judge 0 "ラベルが空なら install.sh が失敗する" || judge 1 "ラベルが空なら install.sh が失敗する" "0 で終わった"
# uninstall.sh 側の既存のガードも同じことを確かめる（退行テスト）
rc="$(run_uninstall "$H5")"
dangerous="$(/usr/bin/grep "\[gui/$(/usr/bin/id -u)/\]" "$CALLS" || true)"
[ -z "$dangerous" ] && judge 0 "uninstall.sh もドメイン丸ごとを指す bootout を出さない" || judge 1 "uninstall.sh もドメイン丸ごとを指す bootout を出さない" "$(hide_home "$dangerous")"
# config.sh を戻す
/bin/cp "$REPO_DIR/scripts/config.sh" "$REPO/scripts/config.sh"
/usr/bin/sed -i '' \
  -e "s|/usr/bin/defaults|$SHIM/defaults|g" \
  -e "s|/System/Library/CoreServices/pbs|$SHIM/pbs|g" \
  -e "s|/bin/launchctl|$SHIM/launchctl|g" \
  "$REPO/scripts/config.sh"

echo ""
echo "##### 群D: uninstall.sh で監視が止まるか"
H6="$SANDBOX/home6"
run_install "$H6" >/dev/null
rc="$(run_uninstall "$H6")"
[ "$rc" = 0 ] && judge 0 "uninstall.sh が終了コード 0" || judge 1 "uninstall.sh が終了コード 0" "$rc  stderr=$(hide_home "$(/bin/cat "$SANDBOX/err.txt")")"
boot="$(/usr/bin/grep '\[bootout\]' "$CALLS" || true)"
case "$boot" in
  *"[gui/$(/usr/bin/id -u)/$REAL_LABEL]"*) judge 0 "install が登録したラベルと同じラベルで bootout する" ;;
  *) judge 1 "install が登録したラベルと同じラベルで bootout する" "$(hide_home "$boot")" ;;
esac
[ ! -f "$H6/Library/LaunchAgents/$REAL_LABEL.plist" ] && judge 0 "plist が消えている" || judge 1 "plist が消えている" "残っている"
[ ! -e "$H6/Library/Application Support/newfile-quickaction/bin/make-launch-agent.sh" ] && judge 0 "bin/make-launch-agent.sh も消えている（bin/ ごと消すので残骸にならない）" || judge 1 "bin/make-launch-agent.sh も消えている" "残っている"
printf '\n  --- install → uninstall → install\n'
rc="$(run_install "$H6")"
[ "$rc" = 0 ] && judge 0 "再インストールが終了コード 0" || judge 1 "再インストールが終了コード 0" "$rc"
[ -f "$H6/Library/LaunchAgents/$REAL_LABEL.plist" ] && judge 0 "plist が復活する" || judge 1 "plist が復活する" "無い"

echo ""
echo "##### 群E: 実環境が変わっていないか（層4）"
after_agents="$(/bin/ls -1 "$REAL_AGENT_DIR" 2>/dev/null || true)"
[ "$before_agents" = "$after_agents" ] && judge 0 "本物の ~/Library/LaunchAgents が変わっていない" || judge 1 "本物の ~/Library/LaunchAgents が変わっていない" "変わった"
[ ! -f "$REAL_LAUNCH_AGENT_PLIST" ] && judge 0 "本物の HOME に本ツールの plist が無い" || judge 1 "本物の HOME に本ツールの plist が無い" "ある"
after_services="$(/bin/ls -1 "$REAL_SERVICES_DIR" 2>/dev/null || true)"
[ "$before_services" = "$after_services" ] && judge 0 "本物の ~/Library/Services が変わっていない" || judge 1 "本物の ~/Library/Services が変わっていない" "変わった"
after_pbs="$(/usr/bin/defaults export pbs - 2>/dev/null | /sbin/md5 -q || true)"
[ "$before_pbs" = "$after_pbs" ] && judge 0 "本物の pbs の設定が変わっていない" || judge 1 "本物の pbs の設定が変わっていない" "変わった"
if /bin/launchctl print "gui/$(/usr/bin/id -u)/$REAL_LABEL" >/dev/null 2>&1; then
  after_job="registered"
else
  after_job="not-registered"
fi
[ "$before_job" = "$after_job" ] && judge 0 "本ツールのジョブの登録状況が変わっていない（${after_job}）" || judge 1 "本ツールのジョブの登録状況が変わっていない" "$before_job -> $after_job"

printf '\n  --- 偽の pbs が巻き込み事故を起こしていないか\n'
if /usr/bin/grep -q 'com.example.other' "$FAKE_PBS"; then
  judge 0 "他のアプリのキーが残っている"
else
  judge 1 "他のアプリのキーが残っている" "消えた"
fi
if /usr/bin/grep -q 'keep me' "$FAKE_PBS"; then
  judge 0 "NSServicesStatus の外のキーが残っている"
else
  judge 1 "NSServicesStatus の外のキーが残っている" "消えた"
fi

printf '\n##### 結果: 合格 %s / 不合格 %s\n' "$PASS" "$FAIL"
if [ "$FAIL" != 0 ]; then
  exit 1
fi
