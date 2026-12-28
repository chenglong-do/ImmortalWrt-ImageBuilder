#!/bin/sh
# ============================================================================
# Honk（基于 eBPF 的透明代理）OpenWrt / ImmortalWrt 集成脚本 —— 仅 25.12 稳定通道
# 上游: https://github.com/kenzok8/openwrt-honk
#
# 安装要求（上游 README / docs，务必先确认）：
#   * 通道:  稳定通道要求 Linux 6.12+，对应 OpenWrt / ImmortalWrt 25.12（提供 .apk）。
#            24.10 走内核 6.6 实验通道 .ipk（tag 形如 linux66-*），本脚本不处理。
#   * 架构:  x86_64 / aarch64_cortex-a72 / aarch64_cortex-a76 / aarch64_generic。
#            其它 aarch64_* 会自动回退到 aarch64_generic；其余架构跳过。
#   * BTF:   核心基于 CO-RE eBPF，必须有 BTF。ImmortalWrt 内核自带
#            /sys/kernel/btf/vmlinux（CONFIG_KERNEL_DEBUG_INFO_BTF=y）。
#   * 依赖:  kmod-sched-core/bpf、kmod-veth、kmod-nft-queue 等与内核版本绑定，
#            必须与该 ImageBuilder 的官方源一致（本项目用的就是官方源，满足）。
#
# 本脚本把 honk 与 luci-app-honk 两个 .apk 放进 ImageBuilder 的 packages/，
# 并把需要追加进 PACKAGES 的包名打印到 stdout（日志一律走 stderr）。
# 用法：
#   HONK_PACKAGES="$(sh shell/honk-packages.sh apk)"
#   [ -n "$HONK_PACKAGES" ] && PACKAGES="$PACKAGES $HONK_PACKAGES"
#
# 可选环境变量：
#   HONK_VERSION   指定稳定版 tag（形如 v2026.12.24.1）；默认自动取最新正式版
#   GH_PROXY       GitHub 加速前缀，例如 https://gh-proxy.com/
# ============================================================================
set -u

REPO="kenzok8/openwrt-honk"
API="https://api.github.com/repos/${REPO}"
DEFAULT_TAG="v2026.12.24.1"
DEFAULT_HONK_BASE="honk-2026.12.24-r1"
DEFAULT_LUCI_BASE="luci-app-honk-2026.12.24.1-r1"
GEO_PKGS="v2ray-geoip v2ray-geosite"

log()  { echo "[Honk] $*" >&2; }
warn() { echo "[Honk] 注意：$*" >&2; }

MODE="${1:-apk}"
case "$MODE" in
	apk) ;;
	auto)
		command -v apk >/dev/null 2>&1 || { log "非 apk 环境，跳过 Honk（稳定通道仅支持 25.12）。"; exit 0; }
		;;
	*)
		log "Honk 仅集成 25.12 稳定通道（apk），收到模式 '$MODE'，跳过。"
		exit 0
		;;
esac

# ---------------------------------------------------------------- HTTP 工具
raw_get() {
	if command -v curl >/dev/null 2>&1; then
		curl -fsSL --connect-timeout 10 --max-time 60 "$1" 2>/dev/null
	else
		wget -q -T 40 -O - "$1" 2>/dev/null
	fi
}
raw_dl() { # <url> <dest>  (成功要求文件非空)
	if command -v curl >/dev/null 2>&1; then
		curl -fL --connect-timeout 10 --max-time 300 --retry 3 --retry-delay 2 --retry-all-errors -o "$2" "$1" 2>/dev/null
	else
		wget -q -T 120 -O "$2" "$1" 2>/dev/null
	fi
	[ -s "$2" ]
}

# 仅对 GitHub 域名做镜像回退
github_url() {
	case "$1" in
		https://github.com/*|https://api.github.com/*|https://raw.githubusercontent.com/*) return 0 ;;
		*) return 1 ;;
	esac
}
fetch_text() { # <url> -> stdout
	if ! github_url "$1"; then raw_get "$1" && return 0; return 1; fi
	raw_get "$1" && return 0
	[ -n "${GH_PROXY:-}" ] && raw_get "${GH_PROXY%/}/$1" && return 0
	raw_get "https://gh-proxy.com/$1" && return 0
	raw_get "https://ghfast.top/$1" && return 0
	return 1
}
fetch_file() { # <url> <dest>
	if ! github_url "$1"; then raw_dl "$1" "$2" && return 0; return 1; fi
	raw_dl "$1" "$2" && return 0
	[ -n "${GH_PROXY:-}" ] && raw_dl "${GH_PROXY%/}/$1" "$2" && return 0
	raw_dl "https://gh-proxy.com/$1" "$2" && return 0
	raw_dl "https://ghfast.top/$1" "$2" && return 0
	return 1
}

# apk 包体校验：非空 + 魔数（OpenWrt apk 以 "ADB" 开头，兼容旧版 gzip）
apk_ok() {
	[ -s "$1" ] || return 1
	m="$(dd if="$1" bs=1 count=3 2>/dev/null)"
	[ "$m" = "ADB" ] && return 0
	h="$(dd if="$1" bs=1 count=2 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n')"
	[ "$h" = "1f8b" ]
}

# 找一个可用的 apk 二进制（ImageBuilder 内置的在 staging_dir/host/bin）
find_apk() {
	for c in apk /sbin/apk /usr/bin/apk /usr/local/bin/apk staging_dir/host/bin/apk; do
		if command -v "$c" >/dev/null 2>&1 && "$c" --version >/dev/null 2>&1; then
			printf '%s' "$c"; return 0
		fi
	done
	return 1
}
# 从 .apk 元数据读取 "name version"（apk adbdump）
apk_name_version() {
	A="$(find_apk)" || return 1
	md="$("$A" --allow-untrusted adbdump "$1" 2>/dev/null)" || return 1
	pn="$(printf '%s\n' "$md" | sed -n 's/^  name: //p' | head -n1 | tr -d '\r')"
	pv="$(printf '%s\n' "$md" | sed -n 's/^  version: //p' | head -n1 | tr -d '\r')"
	[ -n "$pn" ] && [ -n "$pv" ] || return 1
	printf '%s %s' "$pn" "$pv"
}
# 计算放入 packages/ 的文件名：apk 取包按 "${name}-${version}.apk" 拼名，
# 而 release 资产名带 "-<arch>" 后缀，必须改名否则报 INDEX_STALE。
apk_target_name() { # <apk 文件> <cand 架构>
	nv="$(apk_name_version "$1" || true)"
	if [ -n "$nv" ]; then
		printf '%s-%s.apk' "${nv% *}" "${nv##* }"
		return 0
	fi
	b="$(basename "$1")"; b="${b%.apk}"
	case "$b" in
		*-x86_64)     b="${b%-x86_64}" ;;
		*-aarch64_*)  b="${b%-aarch64_*}" ;;
	esac
	printf '%s.apk' "$b"
}

# ---------------------------------------------------------------- 目标架构
detect_arch() {
	a=""
	if [ -f .config ]; then
		a="$(sed -n 's/^CONFIG_TARGET_ARCH_PACKAGES="\([^"]*\)".*/\1/p' .config | head -n1)"
	fi
	if [ -z "$a" ]; then
		for f in repositories repositories.conf; do
			[ -f "$f" ] || continue
			a="$(grep -oE '/packages/[a-z0-9_]+/' "$f" | sed -E 's#/packages/([^/]+)/#\1#' | head -n1)"
			[ -n "$a" ] && break
		done
	fi
	if [ -z "$a" ] && command -v apk >/dev/null 2>&1; then
		a="$(apk --print-arch 2>/dev/null | head -n1)"
	fi
	if [ -z "$a" ] && command -v opkg >/dev/null 2>&1; then
		a="$(opkg print-architecture 2>/dev/null | awk '$1=="arch"&&$2!="all"&&$2!="noarch"{print $2}' | tail -n1)"
	fi
	printf '%s' "$a"
}

ARCH="$(detect_arch)"
case "$ARCH" in
	x86_64|aarch64_generic|aarch64_cortex-a72|aarch64_cortex-a76) ;;
	aarch64_*) ;;   # 其它 aarch64_* 若官方无独立包，会在下面按 aarch64_generic 回退
	*) warn "架构 '$ARCH' 不在 Honk 稳定通道支持范围内，跳过。"; exit 0 ;;
esac

# ---------------------------------------------------------------- 版本 / 资产
TAG="${HONK_VERSION:-}"
if [ -z "$TAG" ]; then
	log "正在检测 Honk 最新稳定版..."
	LIST="$(fetch_text "$API/releases?per_page=15" || true)"
	TAG="$(printf '%s' "$LIST" | awk '
		{ buf = buf $0 "\n" }
		END {
			pos = 1
			while (match(substr(buf, pos), /"tag_name"[ \t]*:[ \t]*"/) > 0) {
				pos += RSTART + RLENGTH - 1
				tail = substr(buf, pos)
				tag = substr(tail, 1, index(tail, "\"") - 1)
				if (tag !~ /^v[0-9][0-9][0-9][0-9]\./) continue
				flag = (match(tail, /"prerelease"[ \t]*:[ \t]*[a-z]+/) > 0) ? substr(tail, RSTART, RLENGTH) : ""
				if (flag !~ /false$/) continue
				print tag
				exit
			}
		}')"
fi
[ -n "$TAG" ] || TAG="$DEFAULT_TAG"
log "使用稳定版本 ${TAG}（目标架构 ${ARCH}）"

JSON="$(fetch_text "$API/releases/tags/$TAG" || true)"
if [ -z "$JSON" ]; then
	if [ -n "${HONK_VERSION:-}" ] && [ "$TAG" != "$DEFAULT_TAG" ]; then
		warn "无法获取 $TAG 的 release 信息，跳过。"
		exit 0
	fi
	warn "无法获取 release 信息（可能被限流），改用内置默认版本 ${DEFAULT_TAG} 拼接直链。"
	TAG="$DEFAULT_TAG"
fi
REL_BASE="https://github.com/${REPO}/releases/download/${TAG}"

# 从 release JSON 中取第一个匹配的下载直链
pick_url() { printf '%s' "$1" | grep -oE "\"browser_download_url\": *\"[^\"]*$2\"" | sed -E 's/.*"([^"]+)".*/\1/' | head -n1; }

from_json() { # <kind: honk|luci> <arch> -> url
	if [ "$1" = "honk" ]; then
		printf '%s' "$JSON" \
			| grep -oE "\"browser_download_url\": *\"[^\"]*-r1-$2\.apk\"" \
			| sed -E 's/.*"([^"]+)".*/\1/' \
			| grep -v 'luci-app-honk' | head -n1
	else
		u="$(pick_url "$JSON" "luci-app-honk[^\"]*-r1-$2\.apk")"
		[ -z "$u" ] && u="$(pick_url "$JSON" "luci-app-honk[^\"]*\.apk")"
		printf '%s' "$u"
	fi
}

HONK_URL=""; LUCI_URL=""; USED_ARCH=""
if [ -n "$JSON" ]; then
	CANDS="$ARCH"
	case "$ARCH" in
		aarch64_*) [ "$ARCH" != "aarch64_generic" ] && CANDS="$ARCH aarch64_generic" ;;
	esac
	for cand in $CANDS; do
		hu="$(from_json honk "$cand")"
		[ -n "$hu" ] || continue
		lu="$(from_json luci "$cand")"
		HONK_URL="$hu"; LUCI_URL="$lu"; USED_ARCH="$cand"
		[ "$cand" != "$ARCH" ] && log "架构 ${ARCH} 无独立包，回退到 ${cand}。"
		break
	done
else
	case "$ARCH" in
		x86_64|aarch64_cortex-a72|aarch64_cortex-a76|aarch64_generic) cand="$ARCH" ;;
		aarch64_*) cand="aarch64_generic" ;;
	esac
	HONK_URL="$REL_BASE/${DEFAULT_HONK_BASE}-${cand}.apk"
	LUCI_URL="$REL_BASE/${DEFAULT_LUCI_BASE}-${cand}.apk"
	USED_ARCH="$cand"
fi

if [ -z "$HONK_URL" ]; then
	warn "未找到架构 $ARCH 的 Honk 安装包，跳过。"
	exit 0
fi
[ -n "$LUCI_URL" ] || LUCI_URL="$HONK_URL"

# ---------------------------------------------------------------- 下载
TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT INT TERM

HONK_ASSET="$(basename "$HONK_URL")"
LUCI_ASSET="$(basename "$LUCI_URL")"

# 下载并对 apk 包体做基本校验（非空 + 魔数），任何一步失败都优雅跳过 Honk
log "下载 $HONK_ASSET"
if ! fetch_file "$HONK_URL" "$TMPD/$HONK_ASSET" || ! apk_ok "$TMPD/$HONK_ASSET"; then
	warn "honk 下载失败或包体异常，已跳过 Honk。"
	exit 0
fi
log "下载 $LUCI_ASSET"
if ! fetch_file "$LUCI_URL" "$TMPD/$LUCI_ASSET" || ! apk_ok "$TMPD/$LUCI_ASSET"; then
	warn "luci-app-honk 下载失败或包体异常，已跳过 Honk。"
	exit 0
fi

# SHA256 校验（拿到官方 SHA256SUMS 且包含对应条目时，校验失败即跳过）
if command -v sha256sum >/dev/null 2>&1 && fetch_file "$REL_BASE/SHA256SUMS" "$TMPD/SHA256SUMS"; then
	if grep -q "  ${HONK_ASSET}\$" "$TMPD/SHA256SUMS" && grep -q "  ${LUCI_ASSET}\$" "$TMPD/SHA256SUMS"; then
		if ( cd "$TMPD" \
			&& grep -E "  (${HONK_ASSET}|${LUCI_ASSET})\$" SHA256SUMS > verify.sums \
			&& sha256sum -c verify.sums >/dev/null 2>&1 ); then
			log "SHA256 校验通过"
		else
			warn "SHA256 校验未通过，已跳过 Honk。"
			exit 0
		fi
	fi
fi

mkdir -p packages
# apk 取包按 "${name}-${version}.apk" 拼文件名，需把 release 资产名里的 "-<arch>" 去掉
HONK_DEST="$(apk_target_name "$TMPD/$HONK_ASSET" "$USED_ARCH")"
LUCI_DEST="$(apk_target_name "$TMPD/$LUCI_ASSET" "$USED_ARCH")"
cp -f "$TMPD/$HONK_ASSET" "packages/$HONK_DEST"
cp -f "$TMPD/$LUCI_ASSET" "packages/$LUCI_DEST"
log "已放入 packages/：$HONK_DEST / $LUCI_DEST"

# stdout: 追加进 PACKAGES 的包名（honk 会自动带上 kmod 等依赖，geo 数据来自官方源）
printf 'honk luci-app-honk %s\n' "$GEO_PKGS"
