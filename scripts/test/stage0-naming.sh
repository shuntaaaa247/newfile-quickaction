#!/bin/bash

# テンプレートの「ファイル名」から何がどう決まるかを測るテスト。
#
# このツールは ~/Library/Application Support/newfile-quickaction/Templates に置いた
# ファイル1つにつき1つの Quick Action（Finder の右クリックに出る項目）を作る。そのとき
# テンプレートのファイル名から次の4つが決まる。このテストは4つを実際に生成して確かめる。
#
#   1. バンドル名     ~/Library/Services に置く <名前>.workflow というディレクトリの名前
#   2. メニュー項目名 右クリックのメニューに出る文字列
#                     （Info.plist の NSServices の NSMenuItem.default）
#   3. バンドルID     他のアプリが作った .workflow と区別するための識別子。
#                     <BUNDLE_PREFIX>.<ファイル名の md5 の先頭12桁> という形
#   4. pbs のキー     macOS が「どの Quick Action を有効にするか」を覚えている設定の
#                     キー文字列。pbs は Services を管理する OS のしくみで、設定は
#                     defaults の pbs ドメインの NSServicesStatus に入っている。
#                     キーは「<バンドルID> - <メニュー項目名> - runWorkflowAsService」
#
# 現行の規則は「4つとも、テンプレートのファイル名を拡張子ごとそのまま使う」。そのため
# New Note.txt と New Note.md はメニューに別々の項目として並ぶ。記号・空白・日本語を
# 含むファイル名でもこの規則が崩れないことを、このテストで固定している。
#
# ■ このテストが実環境を変更しない理由
# 危ないコマンドを偽物に差し替えて封じているのではなく、実環境に触る経路をそもそも
# 通らない作りになっている。
#   - make-workflow.sh は出力先ディレクトリを第2引数で受け取る。このテストは mktemp で
#     作った一時ディレクトリを渡すので、生成物は全部その中に出る（~/Library/Services に
#     は書かない）
#   - pbs-key.sh はキー文字列を組み立てるだけで、何も書き込まない
#   - その結果、設定や Services を書き換えるコマンド（defaults / pbs -flush / launchctl）を
#     このスクリプトは1度も呼ばない
#   - pbs のキーの検査も、本物の設定ではなく、下で手書きする plist に対して行う
#
# ■ 使い方
#   bash scripts/test/stage0-naming.sh [--keep]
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

. "$SCRIPTS_DIR/config.sh"
. "$SCRIPTS_DIR/pbs-key.sh"

# 生成物の置き場所。このテストが作るものは全部この下に入る
WORK="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/nfq-stage0.XXXXXX")"
# 本番の ~/Library/Services の代わりに make-workflow.sh へ渡す出力先
SERVICES="$WORK/services"
/bin/mkdir -p "$SERVICES"

cleanup() {
  if [ "$KEEP" = 1 ]; then
    printf '\n生成物を残しました: %s\n' "$WORK"
  else
    /bin/rm -rf "$WORK"
  fi
}
trap cleanup EXIT

PASS=0
FAIL=0
# 検査1件の結果を1行で出す。$1=判定(0なら合格) $2=項目名 $3=実際の値（不一致のときだけ出す）
judge() {
  if [ "$1" = 0 ]; then
    PASS=$((PASS + 1))
    printf '    OK   %s\n' "$2"
  else
    FAIL=$((FAIL + 1))
    printf '    NG   %s -- 実際: [%s]\n' "$2" "${3:-}"
  fi
}

# 生成されたバンドルIDを順に溜める。全ケースを回したあとで重複の有無を調べる
ALL_IDS=""

#############################################################
# 群1: バンドル名・メニュー項目名・バンドルID
#   make-workflow.sh を実際に走らせて、作られた .workflow の中身を読む
#############################################################
# テンプレートのファイル名を1つ渡し、生成物が期待どおりかを検査する。$1=ファイル名 $2=ケースの説明
check_name() {
  local name="$1"
  local label="$2"
  printf '\n  --- %s : [%s]\n' "$label" "$name"

  local out rc
  # 第2引数が出力先。ここを一時ディレクトリにしているので ~/Library/Services は触らない。
  # make-workflow.sh は作ったバンドルIDを stdout に1行返す
  out="$("$SCRIPTS_DIR/make-workflow.sh" "$name" "$SERVICES" 2>&1)"
  rc=$?
  if [ "$rc" != 0 ]; then
    judge 1 "make-workflow.sh の終了コードが 0" "rc=$rc / $out"
    return
  fi
  judge 0 "make-workflow.sh の終了コードが 0"

  # バンドル名はファイル名そのまま + .workflow。ハッシュなどには置き換えない
  local bundle="$SERVICES/$name.workflow"
  if [ -d "$bundle" ]; then
    judge 0 "バンドル名が [$name.workflow]"
  else
    judge 1 "バンドル名が [$name.workflow]" "$(/bin/ls -1 "$SERVICES" | /usr/bin/tr '\n' ' ')"
    return
  fi

  local info="$bundle/Contents/Info.plist"
  local wflow="$bundle/Contents/document.wflow"

  # メニュー項目名もファイル名そのもの。拡張子を落とさない
  # （落とすと New Note.txt と New Note.md がメニュー上で見分けられなくなる）
  local menu
  menu="$(/usr/bin/plutil -extract NSServices.0.NSMenuItem.default raw "$info" 2>&1)"
  if [ "$menu" = "$name" ]; then judge 0 "NSMenuItem.default がファイル名と一致"
  else judge 1 "NSMenuItem.default がファイル名と一致" "$menu"; fi

  # generate.sh は make-workflow.sh が stdout に返したIDを、そのまま pbs のキーの組み立てと
  # 不要になったバンドルの掃除に使う。plist に書かれたIDとずれると、どちらも対象を取り違える
  local id
  id="$(/usr/bin/plutil -extract CFBundleIdentifier raw "$info" 2>&1)"
  if [ "$id" = "$out" ]; then judge 0 "CFBundleIdentifier が stdout のIDと一致"
  else judge 1 "CFBundleIdentifier が stdout のIDと一致" "plist=$id / stdout=$out"; fi

  # IDの形は <BUNDLE_PREFIX>.<md5 の先頭12桁>。桁数をこの検査で固定している
  # （桁数を変えると、既にインストールされている .workflow が全部別IDの作り直しになる）
  case "$id" in
    "$BUNDLE_PREFIX".????????????) judge 0 "IDの形が prefix + 12桁" ;;
    *) judge 1 "IDの形が prefix + 12桁" "$id" ;;
  esac

  # .workflow が実行するコマンド（COMMAND_STRING）に渡るのは、メニューの表示名ではなく
  # テンプレートの実ファイル名。ここがずれると new-file.sh がテンプレートを見つけられない。
  #
  # COMMAND_STRING の中身は
  #   '<bin>/new-file.sh' '<テンプレート名>' "$@"
  # という形で、名前は make-workflow.sh の shell_quote がクォートで囲んだ状態で入っている。
  # 文字列として名前を探す形では検査にならない。' を含む名前は shell_quote が
  # 'it'\''s a note.txt' の形に展開するので、「'名前' がそのまま現れるか」では掛からず、
  # 例外を作ると結局「名前が入っているか」を見ないで通してしまう。
  #
  # そこで、Quick Action がこの文字列を渡す相手と同じ bash に解釈させ、2番目の引数として
  # 何が渡るのかを取り出して比べる。set -- は位置パラメータへの代入だけなので、
  # new-file.sh は実行されない。末尾の "$@" は、bash -c に追加の引数を渡していないので
  # 何も増やさない。渡しているのは外部の入力ではなく、このテストが直前に生成した plist の中身
  local cmd passed_name
  cmd="$(/usr/bin/plutil -extract actions.0.action.ActionParameters.COMMAND_STRING raw "$wflow" 2>&1)"
  passed_name="$(/bin/bash -c 'set -- '"$cmd"'; printf %s "${2:-}"' 2>/dev/null)"
  if [ "$passed_name" = "$name" ]; then judge 0 "COMMAND_STRING の第2引数がファイル名と一致"
  else judge 1 "COMMAND_STRING の第2引数がファイル名と一致" "$passed_name"; fi
  # COMMAND_STRING にはホームディレクトリのパスが入る。テスト結果を記録や issue に
  # 貼ったときにアカウント名が残らないよう、HOME の部分だけ ~ に置き換えて表示する。
  # 置換する側の文字列は、クォートもバックスラッシュも解除されずそのまま使われる。
  # \~ と書けば \~ が、'~' と書けば '~' が出力に残ってしまう。記号1文字をわざわざ
  # 変数に入れているのは、この2つの書き方を避けるため（裸の ~ でも同じ結果になるが、
  # チルダ展開されるように見えるので変数にしている）
  local tilde='~'
  printf '         COMMAND_STRING: %s\n' "${cmd//$HOME/$tilde}"

  ALL_IDS="$ALL_IDS$id"$'\n'
}

echo "##### 群1: バンドル名・メニュー項目名・バンドルID"
check_name "My Note.md"      "完了判定の本体"
check_name "New Note.txt"    "同名別拡張子(1)"
check_name "New Note.md"     "同名別拡張子(2)"
check_name "Makefile"        "拡張子なし"
check_name "a:b.txt"         "コロンを含む"
check_name "it's a note.txt" "シングルクォートを含む"
check_name 'say "hi".txt'    "ダブルクォートを含む"
check_name 'back\slash.txt'  "バックスラッシュを含む"
check_name "A&B<C>D.txt"     "XMLの特殊文字を含む"
check_name "日本語ノート.md"  "日本語"
check_name "sp ace  double.txt" "連続した空白"
check_name "a.b.txt"         "名前の途中のドット（先頭でなければ通る）"

# IDの材料は「ファイル名そのもの」なので、拡張子だけが違う2つは別IDになるはず。
# 材料から拡張子を落とす作りに戻すと、New Note.txt と New Note.md が同じIDになり、
# 片方がもう片方を上書きしてメニューから消える。それが起きていないことを重複で見る
printf '\n  --- バンドルIDの一意性\n'
dup="$(printf '%s' "$ALL_IDS" | /usr/bin/sort | /usr/bin/uniq -d)"
if [ -z "$dup" ]; then judge 0 "全ケースのバンドルIDが一意"
else judge 1 "全ケースのバンドルIDが一意" "$dup"; fi

#############################################################
# 群2: pbs の NSServicesStatus のキー
#   generate.sh と同じ手順（PlistBuddy で書く → plutil で読み戻す → PlistBuddy で消す）を、
#   本物の pbs ではなく、ここで手書きする plist に対して再現する
#############################################################
# 検査に使う plist。他のアプリが登録したキーと、Services と無関係なキーを1つずつ入れて
# おき、このツールの書き込み・削除がそれらを巻き込まないことを確かめられるようにする
FIX="$WORK/pbs-fixture.plist"
/bin/cat > "$FIX" <<'PLIST'
{
  "NSServicesStatus" = {
    "com.example.other - Other Service - runWorkflowAsService" = {
      "presentation_modes" = { "ContextMenu" = 1; };
    };
  };
  "NSUnrelatedTopLevelKey" = "keep me";
}
PLIST
# 本物の pbs の設定は XML 形式で読み書きされるので、形式を揃えておく
/usr/bin/plutil -convert xml1 "$FIX"

# ファイル名1つについて、キーの書き込み・検証・削除を測る。$1=ファイル名
check_key() {
  local name="$1"
  local work="$WORK/pbs-work.plist"
  # 1ケースごとに書き込み前の状態から始める
  /bin/cp "$FIX" "$work"

  # IDの導出は群1と同じ（ファイル名の md5 の先頭12桁）。ここで見たいのはIDの値ではなく、
  # IDとファイル名から作ったキー文字列が plist に正しく出し入れできるか
  local id key pb_key got
  id="$BUNDLE_PREFIX.$(/sbin/md5 -q -s "$name" | /usr/bin/cut -c1-12)"
  key="$(pbs_key "$id" "$name")"
  # pb_escape は PlistBuddy 用の退避（エスケープ）。PlistBuddy は -c に渡した文字列を
  # 再解釈するので、キーに含まれる ' " \ : をそのまま渡すと別の意味に取られる
  pb_key="$(pb_escape "$key")"

  printf '\n  --- [%s]\n' "$name"
  printf '         退避後のキー: [%s]\n' "$pb_key"

  /usr/libexec/PlistBuddy \
    -c "Delete :NSServicesStatus:\"$pb_key\"" \
    -c "Add :NSServicesStatus:\"$pb_key\":presentation_modes:ContextMenu bool true" \
    "$work" >/dev/null 2>&1 || true

  # 検証は書き込みと同じ PlistBuddy ではなく plutil で行う。同じパーサで読み戻すと、
  # 書き込み側の引用符の取りこぼしを読み戻し側も同じように間違えるため、キーが壊れていても
  # 一致してしまう。これが「エラーが出ないのにメニューに出てこない」原因だった。
  # plutil_escape は plutil 用の退避で、キーパスの区切りである . を逃がす
  got="$(/usr/bin/plutil -extract "NSServicesStatus.$(plutil_escape "$key").presentation_modes.ContextMenu" raw -o - "$work" 2>&1)"
  if [ "$got" = true ]; then judge 0 "キーの書き込みが別パーサで読み戻せる"
  else judge 1 "キーの書き込みが別パーサで読み戻せる" "$got"; fi

  # 削除は、テンプレートを消したときの掃除と uninstall.sh が通る経路。消し残すと、
  # 実体の無い項目の設定が pbs に残り続ける
  /usr/libexec/PlistBuddy -c "Delete :NSServicesStatus:\"$pb_key\"" "$work" >/dev/null 2>&1 || true
  got="$(/usr/bin/plutil -extract "NSServicesStatus.$(plutil_escape "$key").presentation_modes.ContextMenu" raw -o - "$work" 2>&1)"
  if [ "$got" = true ]; then judge 1 "キーが削除できる" "まだ true が読める"
  else judge 0 "キーが削除できる"; fi

  # 他のアプリのキーを巻き添えにしていないこと。キーパスに書いた \. は plutil への退避
  got="$(/usr/bin/plutil -extract "NSServicesStatus.com\.example\.other - Other Service - runWorkflowAsService.presentation_modes.ContextMenu" raw -o - "$work" 2>&1)"
  if [ "$got" = 1 ]; then judge 0 "他人のキーが残っている"
  else judge 1 "他人のキーが残っている" "$got"; fi

  # NSServicesStatus の外にある無関係な設定も壊していないこと
  got="$(/usr/bin/plutil -extract NSUnrelatedTopLevelKey raw -o - "$work" 2>&1)"
  if [ "$got" = "keep me" ]; then judge 0 "無関係なトップレベルキーが残っている"
  else judge 1 "無関係なトップレベルキーが残っている" "$got"; fi
}

echo ""
echo "##### 群2: pbs の NSServicesStatus のキー"
check_key "My Note.md"
check_key "a:b.txt"
check_key "it's a note.txt"
check_key 'say "hi".txt'
check_key 'back\slash.txt'
check_key "日本語ノート.md"

#############################################################
# 群3: 受け付けない名前
#   make-workflow.sh が止まること、残骸を作らないこと、理由が出ることを見る。
#   ドット始まりを止める理由は「作ると消せなくなる」ため: uninstall.sh と install.sh の
#   孤児掃除はどちらも "$SERVICES_DIR"/*.workflow で走査するので、.gitignore.workflow は
#   一覧に出てこず、アンインストールしても残る。
#   generate.sh の走査は "$TEMPLATES_DIR"/* なので通常ここには届かないが、それは bash の
#   * が既定でドットファイルに当たらないという一点に頼っている。走査を find に替える、
#   dotglob を有効にする、手で呼ぶ、のいずれでも届くようになる
#############################################################
# $1=名前 $2=ケースの説明 $3=stderr に含まれるべき語
check_rejected() {
  local name="$1"
  local label="$2"
  local expect="$3"
  printf '\n  --- %s : [%s]\n' "$label" "$name"

  # ドット始まりのバンドルも数えたいので -a を付ける
  local before after out rc
  before="$(/bin/ls -1a "$SERVICES" | /usr/bin/wc -l | /usr/bin/tr -d ' ')"
  out="$("$SCRIPTS_DIR/make-workflow.sh" "$name" "$SERVICES" 2>&1)"
  rc=$?

  if [ "$rc" != 0 ]; then judge 0 "終了コードが 0 でない（rc=${rc}）"
  else judge 1 "終了コードが 0 でない" "0 で終わった"; fi

  case "$out" in
    *"$expect"*) judge 0 "理由が読める（${expect}）" ;;
    *) judge 1 "理由が読める（${expect}）" "$out" ;;
  esac

  if [ ! -e "$SERVICES/$name.workflow" ]; then judge 0 "バンドルが作られていない"
  else judge 1 "バンドルが作られていない" "$name.workflow がある"; fi

  after="$(/bin/ls -1a "$SERVICES" | /usr/bin/wc -l | /usr/bin/tr -d ' ')"
  if [ "$before" = "$after" ]; then judge 0 "出力先の中身が増えていない（別名の残骸も無い）"
  else judge 1 "出力先の中身が増えていない" "$before -> $after"; fi
}

echo ""
echo "##### 群3: 受け付けない名前"
check_rejected ".gitignore"   "ドット始まり（非対応と決めた形）"   "ドットで始まる名前は使えません"
check_rejected ".DS_Store"    "ドット始まり（Finder が作る）"      "ドットで始まる名前は使えません"
check_rejected ".env.example" "ドット始まり（ドットが2つ）"        "ドットで始まる名前は使えません"
check_rejected "a/b.txt"      "スラッシュを含む（既存のガード）"   "名前に / は使えません"

#############################################################
# 結果
#############################################################
printf '\n##### 結果: 合格 %s / 不合格 %s\n' "$PASS" "$FAIL"
if [ "$FAIL" != 0 ]; then
  exit 1
fi
