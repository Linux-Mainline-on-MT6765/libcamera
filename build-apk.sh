#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APKBUILD_TEMPLATE="$REPO_DIR/packaging/apk/APKBUILD"
OUT_DIR="$REPO_DIR/dist/apk/aarch64"
ALPINE_VERSION="edge"
CUSTOM_PKGVER=""
NO_DOCKER=0
ABUILD_KEY=""
USE_CCACHE=1
HOST_CCACHE_DIR="${CCACHE_DIR:-$REPO_DIR/.cache/ccache-aarch64}"

usage() {
	cat <<EOF
Usage: $(basename "$0") [options]

Build libcamera (with MTISP support) as Alpine/postmarketOS ARM64 (.apk).
On x86_64 hosts, cross-compiles natively in an x86_64 Alpine Docker container
using clang/lld -> aarch64-alpine-linux-musl.

Options:
  --alpine VERSION   Alpine image tag for Docker mode (default: edge)
  --out DIR          Output directory for .apk files (default: ./dist/apk/aarch64)
  --pkgver VER       Override Alpine pkgver (default: 99990.8.0_git<commit_count>)
  --key FILE         Path to abuild private key (.rsa) for signing
  --no-ccache        Disable persistent ccache
  --no-docker        Run abuild directly on the current Alpine host/CI container
  -h, --help         Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
	case "$1" in
		--alpine)
			ALPINE_VERSION="${2:?--alpine requires a version}"
			shift 2
			;;
		--out)
			OUT_DIR="${2:?--out requires a directory}"
			shift 2
			;;
		--pkgver)
			CUSTOM_PKGVER="${2:?--pkgver requires a value}"
			shift 2
			;;
		--key)
			ABUILD_KEY="${2:?--key requires a file path}"
			shift 2
			;;
		--no-ccache)
			USE_CCACHE=0
			shift
			;;
		--no-docker)
			NO_DOCKER=1
			shift
			;;
		-h|--help)
			usage
			exit 0
			;;
		*)
			echo "Error: unknown option: $1" >&2
			usage >&2
			exit 1
			;;
	esac
done

if [[ ! -f "$APKBUILD_TEMPLATE" ]]; then
	echo "Error: APKBUILD not found at $APKBUILD_TEMPLATE" >&2
	exit 1
fi

if [[ -n "$CUSTOM_PKGVER" ]]; then
	PKGVER="$CUSTOM_PKGVER"
else
	COMMIT_COUNT="$(git -C "$REPO_DIR" rev-list --count HEAD 2>/dev/null || date +%Y%m%d%H%M)"
	PKGVER="99990.8.0_git${COMMIT_COUNT}"
fi

mkdir -p "$OUT_DIR"

if [[ "$NO_DOCKER" -eq 0 && -f /etc/alpine-release ]] && command -v abuild >/dev/null 2>&1; then
	NO_DOCKER=1
fi

if [[ "$NO_DOCKER" -eq 1 ]]; then
	echo "==> Building libcamera-mtisp ($PKGVER) natively with abuild"
	work_dir="$(mktemp -d)"
	trap 'rm -rf -- "$work_dir"' EXIT
	cp "$APKBUILD_TEMPLATE" "$work_dir/APKBUILD"
	sed -i "s|^pkgver=.*|pkgver=$PKGVER|" "$work_dir/APKBUILD"
	export LIBCAMERA_SRC_DIR="$REPO_DIR"
	export REPODEST="$work_dir/packages"
	mkdir -p "$REPODEST"
	abuild_flags="-r"
	[[ "$(id -u)" -eq 0 ]] && abuild_flags="-F -r"
	(cd "$work_dir" && abuild $abuild_flags)
	find "$REPODEST" -type f \( -name "libcamera-mtisp-*.apk" -o -name "APKINDEX.tar.gz" \) -exec cp -v {} "$OUT_DIR/" \;
else
	if ! command -v docker >/dev/null 2>&1; then
		echo "Error: 'docker' is not installed (and this is not an Alpine host with abuild)." >&2
		exit 1
	fi

	echo "==> Cross-building libcamera-mtisp ($PKGVER) for aarch64 in Alpine $ALPINE_VERSION"
	echo "    Source: $REPO_DIR"
	echo "    Output: $OUT_DIR"

	DOCKER_KEY_MOUNT=()
	DOCKER_KEY_ENV=()
	if [[ -n "$ABUILD_KEY" ]]; then
		ABUILD_KEY_NAME="$(basename "$ABUILD_KEY")"
		ABUILD_KEY_ABS="$(cd "$(dirname "$ABUILD_KEY")" && pwd)/$ABUILD_KEY_NAME"
		DOCKER_KEY_MOUNT=(-v "$ABUILD_KEY_ABS:/tmp/$ABUILD_KEY_NAME:ro")
		DOCKER_KEY_ENV=(-e "ABUILD_KEY_PATH=/tmp/$ABUILD_KEY_NAME" -e "ABUILD_KEY_NAME=$ABUILD_KEY_NAME")
	fi

	DOCKER_CCACHE_MOUNT=()
	DOCKER_CCACHE_ENV=(-e "USE_CCACHE=$USE_CCACHE")
	if [[ "$USE_CCACHE" -eq 1 ]]; then
		mkdir -p "$HOST_CCACHE_DIR"
		DOCKER_CCACHE_MOUNT=(-v "$HOST_CCACHE_DIR:/var/cache/ccache")
		DOCKER_CCACHE_ENV+=(-e "CCACHE_DIR=/var/cache/ccache")
	fi

	docker run --rm --platform linux/amd64 \
		-v "$REPO_DIR:/src:ro" \
		-v "$OUT_DIR:/out" \
		"${DOCKER_KEY_MOUNT[@]}" \
		"${DOCKER_CCACHE_MOUNT[@]}" \
		-e "PKGVER=$PKGVER" \
		"${DOCKER_KEY_ENV[@]}" \
		"${DOCKER_CCACHE_ENV[@]}" \
		"alpine:$ALPINE_VERSION" \
		sh -eu -c '
			PKGS="abuild sudo build-base clang lld llvm meson ninja python3 py3-yaml py3-jinja2 py3-ply pkgconf openssl"
			if [ "${USE_CCACHE:-0}" = "1" ]; then
				PKGS="$PKGS ccache"
			fi
			apk add --no-cache $PKGS

			if [ "${USE_CCACHE:-0}" = "1" ]; then
				export CCACHE_DIR=/var/cache/ccache
				export PATH="/usr/lib/ccache/bin:$PATH"
				ccache -M 2G >/dev/null
			fi

			echo "==> Creating aarch64 sysroot..."
			mkdir -p /sysroot-aarch64/etc/apk/keys
			cp /etc/apk/repositories /sysroot-aarch64/etc/apk/repositories
			cp /usr/share/apk/keys/aarch64/*.rsa.pub /sysroot-aarch64/etc/apk/keys/
			apk --root /sysroot-aarch64 --arch aarch64 --initdb --no-cache --no-scripts add \
				musl-dev g++ gcc linux-headers \
				eudev-dev gnutls-dev libdrm-dev libevent-dev yaml-dev \
				mesa-dev openssl-dev

			cat > /usr/local/bin/aarch64-pkg-config << "EOF"
#!/bin/sh
export PKG_CONFIG_DIR=
export PKG_CONFIG_LIBDIR=/sysroot-aarch64/usr/lib/pkgconfig:/sysroot-aarch64/usr/share/pkgconfig
export PKG_CONFIG_SYSROOT_DIR=/sysroot-aarch64
exec pkgconf "$@"
EOF
			chmod +x /usr/local/bin/aarch64-pkg-config

			if [ "${USE_CCACHE:-0}" = "1" ]; then
				C_ARRAY="[\x27ccache\x27, \x27clang\x27, \x27--target=aarch64-alpine-linux-musl\x27, \x27--sysroot=/sysroot-aarch64\x27, \x27--gcc-toolchain=/sysroot-aarch64/usr\x27]"
				CPP_ARRAY="[\x27ccache\x27, \x27clang++\x27, \x27--target=aarch64-alpine-linux-musl\x27, \x27--sysroot=/sysroot-aarch64\x27, \x27--gcc-toolchain=/sysroot-aarch64/usr\x27]"
			else
				C_ARRAY="[\x27clang\x27, \x27--target=aarch64-alpine-linux-musl\x27, \x27--sysroot=/sysroot-aarch64\x27, \x27--gcc-toolchain=/sysroot-aarch64/usr\x27]"
				CPP_ARRAY="[\x27clang++\x27, \x27--target=aarch64-alpine-linux-musl\x27, \x27--sysroot=/sysroot-aarch64\x27, \x27--gcc-toolchain=/sysroot-aarch64/usr\x27]"
			fi

			printf "[binaries]\nc = %b\ncpp = %b\nar = '\''llvm-ar'\''\nstrip = '\''llvm-strip'\''\npkg-config = '\''/usr/local/bin/aarch64-pkg-config'\''\n\n[built-in options]\nc_link_args = ['\''-fuse-ld=lld'\'']\ncpp_link_args = ['\''-fuse-ld=lld'\'']\n\n[host_machine]\nsystem = '\''linux'\''\ncpu_family = '\''aarch64'\''\ncpu = '\''aarch64'\''\nendian = '\''little'\''\n" "$C_ARRAY" "$CPP_ARRAY" > /tmp/cross-aarch64.ini

			adduser -D builder
			addgroup builder abuild
			echo "builder ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/builder

			mkdir -p /tmp/apkbuild /tmp/packages
			cp /src/packaging/apk/APKBUILD /tmp/apkbuild/APKBUILD
			sed -i "s|^pkgver=.*|pkgver=${PKGVER}|" /tmp/apkbuild/APKBUILD
			chown -R builder:abuild /tmp/apkbuild /tmp/packages
			if [ "${USE_CCACHE:-0}" = "1" ]; then
				chown -R builder:abuild /var/cache/ccache
			fi

			ln -sf /usr/bin/llvm-strip /usr/local/bin/aarch64-alpine-linux-musl-strip
			ln -sf /usr/bin/llvm-strip /usr/local/bin/strip

			if [ -n "${ABUILD_KEY_PATH:-}" ] && [ -f "${ABUILD_KEY_PATH:-}" ]; then
				mkdir -p /home/builder/.config/abuild /home/builder/.abuild
				cp "${ABUILD_KEY_PATH}" "/home/builder/.config/abuild/${ABUILD_KEY_NAME}"
				openssl pkey -in "/home/builder/.config/abuild/${ABUILD_KEY_NAME}" -pubout -out "/home/builder/.config/abuild/${ABUILD_KEY_NAME}.pub"
				cp "/home/builder/.config/abuild/${ABUILD_KEY_NAME}.pub" "/etc/apk/keys/${ABUILD_KEY_NAME}.pub"
				chown -R builder:abuild /home/builder/.config /home/builder/.abuild
				chmod 600 "/home/builder/.config/abuild/${ABUILD_KEY_NAME}"
				echo "PACKAGER_PRIVKEY=\"/home/builder/.config/abuild/${ABUILD_KEY_NAME}\"" > /home/builder/.config/abuild/abuild.conf
				cp /home/builder/.config/abuild/abuild.conf /home/builder/.abuild/abuild.conf
				chown builder:abuild /home/builder/.config/abuild/abuild.conf /home/builder/.abuild/abuild.conf
			fi

			su - builder -c "
				set -eu
				if [ ! -f ~/.config/abuild/abuild.conf ]; then
					abuild-keygen -a -n -i
				fi
				if [ \"${USE_CCACHE:-0}\" = \"1\" ]; then
					export CCACHE_DIR=/var/cache/ccache
				fi
				export PATH=\"/usr/local/bin:\$PATH\"
				cd /tmp/apkbuild
				export CARCH=aarch64
				export CHOST=aarch64-alpine-linux-musl
				export CBUILDROOT=/sysroot-aarch64
				export CROSS_COMPILE=aarch64-alpine-linux-musl-
				export MESON_CROSS_FILE=/tmp/cross-aarch64.ini
				export LIBCAMERA_SRC_DIR=/src
				export REPODEST=/tmp/packages
				abuild -d -r
			"

			find /tmp/packages -type f \( -name "libcamera-mtisp-*.apk" -o -name "APKINDEX.tar.gz" \) -exec cp -v {} /out/ \;
		'
fi

echo ""
echo "==> Done! ARM64 APK package available in: $OUT_DIR"
ls -lh "$OUT_DIR"/libcamera-mtisp-*.apk*
