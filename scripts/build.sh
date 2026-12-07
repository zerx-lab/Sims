#!/bin/sh
# 构建 sims-bridge（模拟器画面桥接服务）并安装到插件数据目录：
#   <data>/bin/sims-bridge           插件运行的可执行文件
#   <data>/bin/sims-bridge.version   构建所用 crate 的版本号
#
# 用法：scripts/build.sh [DATA_DIR]
# DATA_DIR 缺省取 $TERN_PLUGIN_DATA（插件自己运行本脚本时会设置），否则用 Tern 在本平台的
# plugin-data 目录。native/ 会先复制到 <data>/src/native 再在那里构建：Tern 一旦发现插件目录
# 有任何变化就会重载所有插件，所以构建产物绝不能写进插件目录。
set -eu

here=$(cd "$(dirname "$0")/.." && pwd)
id=sims
bin=sims-bridge

data=${1:-${TERN_PLUGIN_DATA:-}}
if [ -z "$data" ]; then
	if [ -n "${TERN_CONFIG_DIR:-}" ]; then
		data="$TERN_CONFIG_DIR/plugin-data/$id"
	elif [ "$(uname -s)" = Darwin ]; then
		data="$HOME/Library/Application Support/Tern/plugin-data/$id"
	else
		data="${XDG_STATE_HOME:-$HOME/.local/state}/tern/plugin-data/$id"
	fi
fi

# Tern 的守护进程可能没有登录 shell 的 PATH。
PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
export PATH
if ! command -v cargo >/dev/null 2>&1; then
	echo "未找到 cargo：请先安装 Rust 工具链（https://rustup.rs），再重新构建" >&2
	exit 127
fi
if [ ! -f "$here/native/Cargo.toml" ]; then
	echo "未找到 $here/native/Cargo.toml：插件文件不完整，无法构建 $bin" >&2
	exit 1
fi

# 同步源码到数据目录，保留那里的 target/ 以便增量构建（tar 保留修改时间，未改动的文件不会触发重编）。
src="$data/src/native"
if ! mkdir -p "$src"; then
	echo "无法创建构建目录 $src：请检查数据目录的写入权限" >&2
	exit 1
fi
find "$src" -mindepth 1 -maxdepth 1 ! -name target -exec rm -rf {} +
(cd "$here/native" && tar -cf - --exclude ./target .) | (cd "$src" && tar -xf -)

export CARGO_TARGET_DIR="$data/target"
if ! messages=$(cargo build --release --locked --quiet --message-format=json-render-diagnostics \
	--manifest-path "$src/Cargo.toml"); then
	echo "构建 $bin 失败：请查看上方 cargo 输出" >&2
	exit 1
fi

# 个别 cargo 发行版会忽略 CARGO_TARGET_DIR，所以从构建消息里取成品路径，而不是猜目录。
exe=$(printf '%s\n' "$messages" | grep '"kind":\["bin"\]' | sed -n 's/.*"executable":"\([^"]*\)".*/\1/p' | tail -n 1)
if [ -z "$exe" ] || [ ! -f "$exe" ]; then
	echo "构建 $bin 失败：cargo 没有产出可执行文件" >&2
	exit 1
fi

mkdir -p "$data/bin"
cp "$exe" "$data/bin/$bin.tmp"
mv -f "$data/bin/$bin.tmp" "$data/bin/$bin"
sed -n 's/^version = "\(.*\)"$/\1/p' "$here/native/Cargo.toml" | head -n 1 >"$data/bin/$bin.version"
echo "$data/bin/$bin"
