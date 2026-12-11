# 定数置き場。source 専用（実行しない・何も出力しない）
BUNDLE_PREFIX="com.github.shuntaaaa247.newfile-quickaction"
APP_SUPPORT="$HOME/Library/Application Support/newfile-quickaction"
TEMPLATES_DIR="$APP_SUPPORT/Templates"
BIN_DIR="$APP_SUPPORT/bin"
PBS_BACKUP_DIR="$APP_SUPPORT/PBS_BACKUP"
SERVICES_DIR="$HOME/Library/Services"
UNINSTALL_NOTE="UNINSTALLED.txt"
LAUNCH_AGENT_LABEL="$BUNDLE_PREFIX.watcher"
LAUNCH_AGENT_PLIST="$HOME/Library/LaunchAgents/$LAUNCH_AGENT_LABEL.plist"
# generate.sh の多重起動を防ぐロック。mkdir の原子性を使うのでファイルではなくディレクトリ。
# bin/ の下に置くのは、uninstall.sh が bin/ ごと消すときに一緒に片付くため
GENERATE_LOCK_DIR="$BIN_DIR/.generate.lock"
# 監視ジョブ(LaunchAgent)の stderr を受けるログ。正常時は1バイトも増えず、生成器が失敗した
# ときだけ理由が1行増える。bin/ の下に置くのは、uninstall.sh が bin/ ごと消すときに一緒に
# 片付くため。監視対象(Templates)の下に置くと、書き込みが次の発火を招いて止まらなくなる
WATCHER_LOG="$BIN_DIR/watcher.log"