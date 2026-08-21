#!/usr/bin/env bash
#
# build-mosh-static.sh -- build a fully static mosh (mosh-client / mosh-server)
#                         that runs on any Linux/x86_64 (CentOS 7, RHEL, Ubuntu,
#                         Debian, SUSE, Alpine, ...) with no runtime dependency
#                         at all except a perl interpreter for the "mosh" wrapper.
#
# Same idea (and same shape) as the tmux static build script: nothing from the
# build host is linked in.  A musl cross toolchain is downloaded, every library
# mosh needs -- zlib, ncurses/tinfo, OpenSSL (libcrypto) and protobuf -- is
# compiled against musl into a private prefix, and mosh is linked -static
# against those.  Since musl replaces glibc, the resulting binaries have no
# GLIBC_* symbol versions and therefore no minimum-distro requirement.
#
# Usage:  ./build-mosh-static.sh [targetdir]
#
# Requirements on the build host: gcc (only to build pkgconf), make, curl, perl,
# tar, xz.  Nothing is installed system-wide; mosh, mosh-client and mosh-server
# are left in the directory the script was run from.
#
# Caveat (identical for every static binary): musl and static glibc both resolve
# users from /etc/passwd only, so mosh-server cannot see users that exist purely
# in LDAP/SSSD/NIS.

set -o errexit

declare -A version

version[pkgconf]=2.3.0
version[zlib]=1.3.1
version[ncurses]=6.4
version[openssl]=3.0.16
# 21.12 is the last protobuf release with an autotools build and no abseil
# dependency -- much easier to link statically than 22+.
version[protobuf]=3.21.12
version[mosh]=1.4.0

# terminfo entries compiled into libtinfo, so mosh also works on hosts with a
# terminfo database that does not know the client's TERM.
fallbacks="xterm,xterm-color,xterm-16color,xterm-88color,xterm-256color,\
screen,screen-256color,tmux,tmux-256color,linux,vt100,vt220,ansi,rxvt,\
rxvt-unicode,rxvt-unicode-256color,putty,putty-256color,dumb,alacritty,\
st-256color"

targetdir=$1
if [[ ${targetdir} == "" ]]; then
	targetdir=${PWD}/out
fi
mkdir -p "${targetdir}"
targetdir=$(cd "${targetdir}" && pwd)

jobs=$(($(nproc) + 1))

arch=$(uname -m)
case ${arch} in
	x86_64)  triple=x86_64-linux-musl;    openssltarget=linux-x86_64 ;;
	aarch64) triple=aarch64-linux-musl;   openssltarget=linux-aarch64 ;;
	armv7l)  triple=arm-linux-musleabihf; openssltarget=linux-armv4 ;;
	i?86)    triple=i686-linux-musl;      openssltarget=linux-x86 ;;
	*) echo "unsupported architecture: ${arch}" >&2; exit 1 ;;
esac

toolchain=${targetdir}/${triple}-cross
# musl-gcc/musl-g++ are thin wrappers around the cross toolchain that add
# -static behind libtool's back; see _toolchain below for why.
CC=("${targetdir}/bin/musl-gcc")
CXX=("${targetdir}/bin/musl-g++")
_CFLAGS=(-Os -ffunction-sections -fdata-sections)
_LDFLAGS=("-Wl,--gc-sections")

# Our own pkgconf and toolchain come first, and PKG_CONFIG_LIBDIR is pinned to
# the private prefix so no .pc file of the build host can leak glibc libraries
# into the link.
export PATH=${targetdir}/bin:${toolchain}/bin:${PATH}
export PKG_CONFIG_LIBDIR=${targetdir}/lib/pkgconfig
unset CFLAGS CXXFLAGS CPPFLAGS LDFLAGS LIBS LD_LIBRARY_PATH LIBRARY_PATH

# Download the first url that works; mirrors are tried in order.
_fetch() {
	local out=$1 url
	shift
	for url in "$@"; do
		echo "downloading ${url}"
		if curl -fL --retry 3 -o "${out}.part" "${url}"; then
			mv -- "${out}.part" "${out}"
			return 0
		fi
		echo "download failed, trying next mirror" >&2
	done
	rm -f -- "${out}.part"
	echo "could not download ${out}" >&2
	exit 1
}

# Function to install the musl cross toolchain (gcc + g++ + musl libc).  musl
# has no g++ of its own -- the specs wrapper built from the musl tarball only
# handles C -- and mosh is C++, so a real musl toolchain is required.
_toolchain() {
	if [[ ! -e ${triple}-cross.tgz ]]; then
		_fetch "${triple}-cross.tgz" \
			"https://musl.cc/${triple}-cross.tgz" \
			"https://more.musl.cc/11/x86_64-linux-musl/${triple}-cross.tgz"
	fi
	tar zxf "${triple}-cross.tgz" -C "${targetdir}" --skip-old-files

	# Everything is compiled through these two wrappers.  -static has to be
	# hidden inside them: libtool (protobuf) treats a "-static" it can see --
	# in LDFLAGS *or* in CC -- as its own "prefer static libtool libraries"
	# option and never passes it on to the linker.  The result is a protoc
	# linked against musl's loader, which the build host does not have, so the
	# mosh build then dies with "Could not run protoc".
	# Drop the toolchain's libtool .la files.  Nothing here is ever linked
	# dynamically, and their presence makes libtool resolve -lstdc++ to the
	# absolute path of libstdc++.so, which a -static link then rejects with
	# "attempted static link of dynamic object".
	rm -f "${toolchain}/${triple}/lib/"*.la \
	      "${toolchain}/lib/gcc/${triple}/"*/*.la

	# A plain ET_EXEC binary is what the oldest supported kernels (CentOS 7 is
	# on 3.10) load most reliably, so switch the toolchain's default PIE off.
	local nopie=""
	if "${toolchain}/bin/${triple}-gcc" -v 2>&1 | grep -q -- --enable-default-pie; then
		nopie=" -no-pie"
	fi

	mkdir -p "${targetdir}/bin"
	local tool
	for tool in gcc g++; do
		# The flags go *after* the caller's: mosh's hardening adds "-pie",
		# and for -pie/-no-pie the last one on the command line wins.
		cat >"${targetdir}/bin/musl-${tool}" <<EOF
#!/bin/sh
exec "${toolchain}/bin/${triple}-${tool}" "\$@" -static${nopie}
EOF
		chmod 755 "${targetdir}/bin/musl-${tool}"
	done
	"${CXX[@]}" --version | head -1
}

# Function to install pkgconf locally.  mosh's configure looks up protobuf,
# openssl and tinfo through pkg-config, which CentOS 7 minimal installs (and
# this build host) may not have.  Built with the host compiler: it is a build
# tool, it never ends up in the binaries.
_pkgconf() {
	if [[ ! -e pkgconf-${version[pkgconf]}.tar.xz ]]; then
		_fetch "pkgconf-${version[pkgconf]}.tar.xz" \
			"https://distfiles.ariadne.space/pkgconf/pkgconf-${version[pkgconf]}.tar.xz"
	fi
	tar xf "pkgconf-${version[pkgconf]}.tar.xz" --skip-old-files
	pushd .
	cd "pkgconf-${version[pkgconf]}"
	./configure --prefix="${targetdir}" \
		--with-pkg-config-dir="${targetdir}/lib/pkgconfig"
	make -j $jobs
	make install
	make clean
	popd
	ln -sf pkgconf "${targetdir}/bin/pkg-config"
}

# Function to install zlib locally (mosh's configure requires it).
_zlib() {
	if [[ ! -e zlib-${version[zlib]}.tar.gz ]]; then
		_fetch "zlib-${version[zlib]}.tar.gz" \
			"https://github.com/madler/zlib/releases/download/v${version[zlib]}/zlib-${version[zlib]}.tar.gz" \
			"https://zlib.net/zlib-${version[zlib]}.tar.gz" \
			"https://zlib.net/fossils/zlib-${version[zlib]}.tar.gz"
	fi
	tar zxf "zlib-${version[zlib]}.tar.gz" --skip-old-files
	pushd .
	cd "zlib-${version[zlib]}"
	CC="${CC[*]}" CFLAGS="${_CFLAGS[*]}" LDFLAGS="${_LDFLAGS[*]}" \
		./configure --prefix="${targetdir}" --static
	make -j $jobs
	make install
	make clean
	popd
}

# One out-of-tree ncurses build.  --with-termlib splits the terminfo code out
# into libtinfo, which is all mosh links against; the terminfo search path
# covers the Red Hat (/usr/share/terminfo) and Debian (/etc, /lib/terminfo)
# layouts so the binaries find a database wherever they land.
_ncurses_pass() {
	local src=$1 tag=$2
	shift 2
	rm -rf "ncurses-build-${tag}"
	mkdir -p "ncurses-build-${tag}"
	pushd .
	cd "ncurses-build-${tag}"
	CC="${CC[*]}" CXX="${CXX[*]}" CFLAGS="${_CFLAGS[*]}" LDFLAGS="${_LDFLAGS[*]}" \
	"${src}/configure" --prefix="${targetdir}" --libdir="${targetdir}/lib" \
		--with-default-terminfo-dir=/usr/share/terminfo \
		--with-terminfo-dirs="/etc/terminfo:/lib/terminfo:/usr/share/terminfo:/usr/lib/terminfo" \
		--with-termlib \
		--enable-pc-files \
		--with-pkg-config-libdir="${targetdir}/lib/pkgconfig" \
		--without-shared --with-normal \
		--without-ada \
		--without-debug \
		--without-cxx \
		--without-cxx-binding \
		--without-manpages \
		--without-profile \
		--disable-db-install \
		--disable-stripping \
		--without-tests \
		"$@"
	make -j $jobs
	make install
	popd
	rm -rf "ncurses-build-${tag}"
}

# Function to install ncurses (libtinfo) locally, with the terminfo entries
# above compiled straight into the library.
_ncurses() {
	if [[ ! -e ncurses-${version[ncurses]}.tar.gz ]]; then
		_fetch "ncurses-${version[ncurses]}.tar.gz" \
			"https://ftp.gnu.org/pub/gnu/ncurses/ncurses-${version[ncurses]}.tar.gz" \
			"https://invisible-island.net/archives/ncurses/ncurses-${version[ncurses]}.tar.gz"
	fi
	tar zxf "ncurses-${version[ncurses]}.tar.gz" --skip-old-files
	local src=${PWD}/ncurses-${version[ncurses]}

	# Pass 1 builds a matching tic/infocmp.  --with-fallbacks compiles this
	# release's misc/terminfo.src, and an older tic (CentOS 7 ships ncurses
	# 5.9) chokes on entries such as 'mintty', so we cannot use the host's.
	echo "pass 1/2: bootstrapping tic ${version[ncurses]} for fallback generation"
	_ncurses_pass "${src}" boot

	# Not every name in ${fallbacks} exists in every ncurses release, and a name
	# that does not resolve aborts the whole build -- so compile the release's
	# terminfo source once and keep only the entries that are really there.
	local probe=${PWD}/ncurses-probe got="" t
	rm -rf "${probe}"
	mkdir -p "${probe}"
	TERMINFO=${probe} "${targetdir}/bin/tic" -x "${src}/misc/terminfo.src" >/dev/null 2>&1 || true
	for t in ${fallbacks//,/ }; do
		if TERMINFO=${probe} TERMINFO_DIRS=${probe} \
			"${targetdir}/bin/infocmp" "${t}" >/dev/null 2>&1; then
			got="${got:+${got},}${t}"
		else
			echo "no terminfo entry '${t}' in ncurses ${version[ncurses]} -- skipping it"
		fi
	done
	rm -rf "${probe}"
	if [[ ${got} == "" ]]; then
		echo "none of the requested terminfo fallbacks could be compiled" >&2
		exit 1
	fi

	echo "pass 2/2: building libtinfo with $(echo "${got}" | tr ',' '\n' | wc -l) compiled-in terminfo entries"
	_ncurses_pass "${src}" final \
		--with-fallbacks="${got}" \
		--with-tic-path="${targetdir}/bin/tic" \
		--with-infocmp-path="${targetdir}/bin/infocmp"
}

# Function to install OpenSSL locally.  Only libcrypto is used (mosh does
# AES-OCB, never TLS); no-shared/no-module/no-dso keep everything inside
# libcrypto.a with no dlopen left at runtime.
_openssl() {
	if [[ ! -e openssl-${version[openssl]}.tar.gz ]]; then
		_fetch "openssl-${version[openssl]}.tar.gz" \
			"https://github.com/openssl/openssl/releases/download/openssl-${version[openssl]}/openssl-${version[openssl]}.tar.gz" \
			"https://www.openssl.org/source/openssl-${version[openssl]}.tar.gz"
	fi
	tar zxf "openssl-${version[openssl]}.tar.gz" --skip-old-files
	pushd .
	cd "openssl-${version[openssl]}"
	CC="${CC[*]}" ./Configure "${openssltarget}" \
		--prefix="${targetdir}" --libdir=lib --openssldir="${targetdir}/ssl" \
		no-shared no-module no-dso no-engine no-tests
	# build_libs/install_dev: the libraries, headers and .pc files only -- the
	# apps, docs and tests are never built.
	make -j $jobs build_libs
	make install_dev
	make clean
	popd
}

# Function to install protobuf (and protoc) locally.  protoc is linked static
# too, because it has to run on the build host, which has no musl loader.
_protobuf() {
	if [[ ! -e protobuf-cpp-${version[protobuf]}.tar.gz ]]; then
		_fetch "protobuf-cpp-${version[protobuf]}.tar.gz" \
			"https://github.com/protocolbuffers/protobuf/releases/download/v${version[protobuf]#3.}/protobuf-cpp-${version[protobuf]}.tar.gz"
	fi
	tar zxf "protobuf-cpp-${version[protobuf]}.tar.gz" --skip-old-files
	pushd .
	cd "protobuf-${version[protobuf]}"
	CC="${CC[*]}" CXX="${CXX[*]}" \
	CFLAGS="${_CFLAGS[*]}" CXXFLAGS="${_CFLAGS[*]}" LDFLAGS="${_LDFLAGS[*]}" \
		./configure --prefix="${targetdir}" \
			--disable-shared --enable-static --without-zlib
	make -j $jobs
	make install
	make clean
	popd
	# protoc runs here, on the build host, so make sure it actually can
	"${targetdir}/bin/protoc" --version
}

# Function to build mosh itself and link it against everything above.
_mosh() {
	if [[ ! -e mosh-${version[mosh]}.tar.gz ]]; then
		_fetch "mosh-${version[mosh]}.tar.gz" \
			"https://github.com/mobile-shell/mosh/releases/download/mosh-${version[mosh]}/mosh-${version[mosh]}.tar.gz" \
			"https://mosh.org/mosh-${version[mosh]}.tar.gz"
	fi
	tar zxf "mosh-${version[mosh]}.tar.gz" --skip-old-files
	pushd .
	cd "mosh-${version[mosh]}"
	# mosh's own --enable-static-libraries is deliberately not used: it wraps
	# each library in "-Wl,-Bstatic ... -Wl,-Bdynamic", and that trailing
	# -Bdynamic puts the linker back into dynamic mode.  Plain -static in
	# LDFLAGS is what makes the binaries static here.
	local _cflags=("${_CFLAGS[@]}" "-I${targetdir}/include" "-I${targetdir}/include/ncurses")
	CC="${CC[*]}" CXX="${CXX[*]}" \
	CFLAGS="${_cflags[*]}" CXXFLAGS="${_cflags[*]}" \
	CPPFLAGS="-I${targetdir}/include -I${targetdir}/include/ncurses" \
	LDFLAGS="${_LDFLAGS[*]} -L${targetdir}/lib" \
	PROTOC="${targetdir}/bin/protoc" \
		./configure --prefix="${targetdir}" \
			--disable-silent-rules \
			--enable-compile-warnings=no \
			--with-crypto-library=openssl
	make -j $jobs
	make install
	make clean
	popd

	cp "${targetdir}/bin/mosh" "${targetdir}/bin/mosh-client" "${targetdir}/bin/mosh-server" .
	"${toolchain}/bin/${triple}-strip" --strip-all ./mosh-client ./mosh-server
	if command -v upx &>/dev/null; then
		upx -k --best ./mosh-client ./mosh-server
	fi
}

# Check that what came out is really standalone and really runs.
_verify() {
	local b
	for b in ./mosh-client ./mosh-server; do
		echo "--- ${b}"
		file -b "${b}"
		case $(file -b "${b}") in
			*"pie executable"*) echo "note: position-independent; oldest kernels prefer a plain executable" ;;
		esac
		if ldd "${b}" 2>&1 | grep -qi 'not a dynamic executable\|statically linked'; then
			echo "fully static: no shared library dependencies"
		else
			echo "WARNING: ${b} still needs shared libraries:" >&2
			ldd "${b}" >&2 || true
		fi
		"${b}" --version | head -1
		du -h "${b}" | cut -f1
	done
}

# Clean up the unpacked source trees (the tarballs are kept, so a re-run does
# not download them again)
_cleanup_src() {
	rm -rf pkgconf-${version[pkgconf]}*/
	rm -rf zlib-${version[zlib]}*/
	rm -rf ncurses-${version[ncurses]}*/ ncurses-build-*/ ncurses-probe/
	rm -rf openssl-${version[openssl]}*/
	rm -rf protobuf-${version[protobuf]}*/
	rm -rf mosh-${version[mosh]}*/
}

# Clean up everything, including the private prefix
_cleanup() {
	_cleanup_src
	rm -rf "${targetdir}"
}

# Start from fresh source trees, but keep whatever a previous run already
# installed into the prefix
_cleanup_src
mkdir -p "${targetdir}"

# Step 1: the musl cross toolchain everything else is built with
_toolchain

# Step 2: pkg-config, needed by mosh's configure
if [[ ! -e ${targetdir}/bin/pkgconf ]]; then
	_pkgconf
fi

# Step 3: the libraries mosh links against.  Each is skipped when a previous
# run already installed it into the prefix, so a re-run after a failure does
# not start over from zero.
if [[ ! -e ${targetdir}/lib/libz.a ]]; then
	_zlib
fi
if [[ ! -e ${targetdir}/lib/libtinfo.a ]]; then
	_ncurses
fi
if [[ ! -e ${targetdir}/lib/libcrypto.a ]]; then
	_openssl
fi
if [[ ! -e ${targetdir}/bin/protoc ]]; then
	_protobuf
fi

# Step 4: mosh
_mosh
_verify
_cleanup

echo "Installation complete."
