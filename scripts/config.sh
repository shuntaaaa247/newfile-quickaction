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