#!/bin/sh
# ============================================================================
# MaoFan（猫点饭）OpenWrt / ImmortalWrt 主题与家庭网络仪表盘 —— 集成脚本
# 上游项目: https://github.com/huladabang/luci-theme-maofan
#
# 背景：MaoFan 官方 Releases 只提供 opkg(.ipk) 安装包，没有 apk 包；
#       且按 CPU 架构分发的 maofan-stun 是裸二进制（不是 ipk）。
#       因此本脚本按固件包管理器走两条路：
#         opkg (23.05 / 24.10)：把三件套 ipk 放入 ImageBuilder 的 packages/，
#                               最终是否安装取决于 make image 的 PACKAGES 字段。
#         apk  (25.12+)       ：把三件套直接解包合并进 files/ 覆盖层（文件级集成）。
#       两种方式都会附带：
#         * 按目标架构下载零依赖的 maofan-stun 到 files/usr/libexec/maofan-stun
#         * 注入首次启动脚本，自动把 LuCI 主题切换为 Maofan（见 MAOFAN_ACTIVATE）
#
# 用法（在 imagebuilder 容器内，cwd 为 imagebuilder 根目录，即含 shell/ packages/ 的地方）：
#   sh shell/maofan-packages.sh opkg     # 23.05 / 24.10 opkg 固件
#   sh shell/maofan-packages.sh apk      # 25.12+ apk 固件
#   sh shell/maofan-packages.sh auto     # 有 opkg 用 opkg，否则用 apk
#
# 可用环境变量（一般无需设置）：
#   MAOFAN_VERSION   指定版本号，默认自动读取最新版，失败回退 1.2.0
#   MAOFAN_REL       指定修订号，默认 r1
#   MAOFAN_ACTIVATE  1=首次启动自动启用主题（默认），0=仅安装不切换主题
#   MIRROR           GitHub 下载加速前缀，例如 https://ghfast.top/
# ============================================================================
set -eu

REPO="huladabang/luci-theme-maofan"
DEFAULT_VERSION="1.2.0"
DEFAULT_REL="r1"
MF_PKGS="maofan-data luci-app-maofan luci-theme-maofan"

MODE="${1:-opkg}"
MF_REL="${MAOFAN_REL:-$DEFAULT_REL}"
MF_ACTIVATE="${MAOFAN_ACTIVATE:-1}"

log()  { echo "[MaoFan] $*"; }
warn() { echo "[MaoFan] 注意：$*" >&2; }
die()  { echo "[MaoFan] 错误：$*" >&2; exit 1; }

case "$MODE" in
	opkg|apk) ;;
	auto)
		if command -v opkg >/dev/null 2>&1; then MODE="opkg"; else MODE="apk"; fi
		;;
	-h|--help)
		sed -n '2,32p' "$0"; exit 0
		;;
	*)
		die "未知模式：${MODE}（应为 opkg / apk / auto）"
		;;
esac

# ---------------------------------------------------------------- HTTP 工具
if command -v curl >/dev/null 2>&1; then
	fetch_file() { curl -fsSL --connect-timeout 10 --max-time 180 -o "$2" "$1"; }
	fetch_text() { curl -fsSL --connect-timeout 8 --max-time 20 "$1" 2>/dev/null; }
elif command -v wget >/dev/null 2>&1; then
	fetch_file() { wget -q -T 90 -O "$2" "$1"; }
	fetch_text() { wget -q -T 20 -O - "$1" 2>/dev/null; }
else
	die "未找到 curl 或 wget，无法下载 MaoFan 安装包"
fi

# ---------------------------------------------------------------- 版本解析
detect_version() {
	v="$(fetch_text https://mao.fan/openwrt/theme/latest.json \
		| sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"v\{0,1\}\([0-9][0-9.]*\)".*/\1/p' \
		| head -n1)" || true
	if [ -z "$v" ]; then
		v="$(fetch_text "https://api.github.com/repos/${REPO}/releases/latest" \
			| sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v\{0,1\}\([0-9][0-9.]*\)".*/\1/p' \
			| head -n1)" || true
	fi
	printf '%s' "$v"
}

MF_VERSION="${MAOFAN_VERSION:-}"
if [ -z "$MF_VERSION" ]; then
	log "正在检测 MaoFan 最新版本..."
	MF_VERSION="$(detect_version || true)"
fi
[ -n "$MF_VERSION" ] || MF_VERSION="$DEFAULT_VERSION"

REL_URL="https://github.com/${REPO}/releases/download/v${MF_VERSION}"

download() { # <资产文件名> <保存路径>
	fname="$1"; dest="$2"
	urls="$REL_URL/$fname"
	[ -n "${MIRROR:-}" ] && urls="${MIRROR%/}/$urls $urls"
	urls="$urls https://ghfast.top/$REL_URL/$fname https://gh-proxy.com/$REL_URL/$fname"
	for u in $urls; do
		if fetch_file "$u" "$dest" 2>/dev/null; then
			return 0
		fi
	done
	return 1
}

# ------------------------------------------------ 目标架构 -> maofan-stun 资产
detect_stun_arch() {
	a=""
	if [ -f .config ]; then
		a="$(sed -n 's/^CONFIG_TARGET_ARCH_PACKAGES="\([^"]*\)".*/\1/p' .config | head -n1)"
	fi
	if [ -z "$a" ] && command -v opkg >/dev/null 2>&1; then
		a="$(opkg print-architecture 2>/dev/null \
			| awk '$1=="arch" && $2!="all" && $2!="noarch" {print $2}' | tail -n1)"
	fi
	if [ -z "$a" ] && command -v apk >/dev/null 2>&1; then
		a="$(apk --print-arch 2>/dev/null | head -n1)"
	fi
	case "$a" in
		x86_64)                    echo linux-amd64 ;;
		i386*|i686*)               echo linux-386 ;;
		aarch64*)                  echo linux-arm64 ;;
		arm_cortex-a5*|arm_cortex-a7*|arm_cortex-a9*|arm_cortex-a15*|arm_cortex-a17*) echo linux-armv7 ;;
		mipsel*)                   echo linux-mipsel ;;
		mips*)                     echo linux-mips ;;
		riscv64*)                  echo linux-riscv64 ;;
		*)                         echo "" ;;
	esac
}

# ---------------------------------------------------------------- 主流程
TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT INT TERM

log "MaoFan v${MF_VERSION}-${MF_REL} 集成模式：$MODE"

# 1) 下载三件套
for p in $MF_PKGS; do
	f="${p}_${MF_VERSION}-${MF_REL}_all.ipk"
	log "下载 $f"
	download "$f" "$TMPD/$f" || die "下载 $f 失败（可尝试 MIRROR=https://ghfast.top/ sh ...）"
done

# 2) 安装到固件
mkdir -p files
if [ "$MODE" = "opkg" ]; then
	mkdir -p packages
	for p in $MF_PKGS; do
		cp -f "$TMPD/${p}_${MF_VERSION}-${MF_REL}_all.ipk" packages/
	done
	log "三件套 ipk 已放入 packages/（由 make image 的 PACKAGES 字段决定安装）"
else
	for p in $MF_PKGS; do
		f="$TMPD/${p}_${MF_VERSION}-${MF_REL}_all.ipk"
		ex="$TMPD/ex-$p"
		rm -rf "$ex"; mkdir -p "$ex"
		tar -xzf "$f" -C "$ex" || die "解包 $f 失败"
		[ -f "$ex/data.tar.gz" ] || die "$f 缺少 data.tar.gz，格式异常"
		tar -xzf "$ex/data.tar.gz" -C files || die "释放 $f 到 files/ 失败"
	done
	log "三件套已解包合并到 files/ 覆盖层（apk 固件文件级集成）"
fi

# 3) 下载并放置零依赖 STUN 探测工具（按目标架构）
STUN_ARCH="$(detect_stun_arch)"
if [ -n "$STUN_ARCH" ]; then
	log "下载 maofan-stun（${STUN_ARCH}）"
	if download "maofan-stun-${STUN_ARCH}" "$TMPD/maofan-stun"; then
		mkdir -p files/usr/libexec
		cp -f "$TMPD/maofan-stun" files/usr/libexec/maofan-stun
		chmod 0755 files/usr/libexec/maofan-stun
		log "已加入 files/usr/libexec/maofan-stun"
	else
		warn "maofan-stun 下载失败，NAT 探测将回退到 ucode-mod-socket（如有）"
	fi
else
	warn "未能识别目标 CPU 架构，已跳过 maofan-stun（NAT 探测将回退到 ucode-mod-socket）"
fi

# 4) 首次启动自动启用 MaoFan 主题
if [ "$MF_ACTIVATE" = "1" ]; then
	mkdir -p files/etc/uci-defaults
	cat > files/etc/uci-defaults/40-luci-theme-maofan-enable <<'EOF'
#!/bin/sh
# 由 ImmortalWrt-ImageBuilder 的 shell/maofan-packages.sh 注入
# 首次启动自动把 LuCI 主题切换为 MaoFan（可通过 MAOFAN_ACTIVATE=0 关闭注入）
if [ -d /www/luci-static/maofan ] && [ -f /usr/share/ucode/luci/template/themes/maofan/header.ut ]; then
	uci -q set luci.themes.Maofan='/luci-static/maofan'
	uci -q set luci.main.mediaurlbase='/luci-static/maofan'
	uci -q commit luci
fi
exit 0
EOF
	chmod 0755 files/etc/uci-defaults/40-luci-theme-maofan-enable
	log "已注入首次启动主题激活脚本（MAOFAN_ACTIVATE=0 可关闭）"
fi

log "MaoFan 集成完成 ✅"
