#!/bin/sh

set -xe

export DEBIAN_FRONTEND=noninteractive

if [ -z "$(which sudo)" ]; then
  export SUDO="" ;
else
  export SUDO="sudo" ;
fi

OTP_VERSION=$1
TARGET=$2
ARCH=$3
WITH_OPENSSL=$4
OPENSSL_VERSION=$5
WITH_WXWIDGETS=$6
WXWIDGETS_VERSION=$7

case $TARGET in
  *-linux-musl )
    apk add --no-cache build-base perl ncurses-dev
    ;;
esac

cd /work
export ROOTDIR="$(pwd)"
export OTP_SRC="otp_src_${OTP_VERSION}"
export OTP_SRC_DIR="${ROOTDIR}/${OTP_SRC}"
export DESTDIR="${ROOTDIR}/otp_${OTP_VERSION}"
export RELDIR="${ROOTDIR}/rel/otp_${OTP_VERSION}"

rm -rf "${OTP_SRC_DIR}"
mkdir -p "${OTP_SRC_DIR}"
rm -rf "${DESTDIR}"
mkdir -p "${DESTDIR}"
rm -rf "${ROOTDIR}/build"
mkdir -p "${ROOTDIR}/build"

export OPENSSL_ARCHIVE="openssl-${TARGET}.tar.gz"
export OPENSSL_PERFIX_DIR="/work/openssl-${TARGET}"

mkdir -p "${OPENSSL_PERFIX_DIR}"
${SUDO} tar -C "${OPENSSL_PERFIX_DIR}" -xzf "${OPENSSL_ARCHIVE}"
if [ "${WITH_OPENSSL}" != "static" ]; then
  find "${OPENSSL_PERFIX_DIR}" -name "*.so"  -exec rm {} \;
fi

if [ "${WITH_WXWIDGETS}" != "false" ]; then
  export WXWIDGETS_ARCHIVE="wxWidgets-${WITH_WXWIDGETS}-${TARGET}.tar.gz"
  ${SUDO} tar -C "/usr/local" -xf "${WXWIDGETS_ARCHIVE}" --strip-components=3

  /usr/local/bin/wx-config --version
fi

case $TARGET in
  i686-* | i386-* | armv7l-* )
    CONFIGURE_OPTIONS="--disable-year2038"
    ;;
  * )
    CONFIGURE_OPTIONS=""
    ;;
esac

# Released OTP source (24-29) predates C23 and uses identifiers such as `bool`
# that C23 promoted to reserved keywords. Rolling base images now ship compilers
# (e.g. GCC 15 on alpine:edge) that default to C23, breaking the build. OTP only
# requires C11, so pin the C dialect to gnu17 to keep the toolchain default from
# reintroducing this class of failure. C++ (asmjit) is unaffected and left alone.
export CFLAGS="-std=gnu17 -O2 -g${CFLAGS:+ $CFLAGS}"

tar -xzf "otp_src_${OTP_VERSION}.tar.gz" -C "otp_src_${OTP_VERSION}" --strip-components=1
cd "otp_src_${OTP_VERSION}"

# musl 1.2.6 (in alpine:edge) rejects sigaltstack() below sysconf(_SC_MINSIGSTKSZ),
# which exceeds musl's static SIGSTKSZ (2048) on x86_64 CPUs with AVX-512/AMX.
# Upstream OTP fixed this in 29.1 / 28.5.0.7 / 27.3.4.18 (fc35c2496c); apply the
# same sizing to older OTP source trees when building for musl so they build and
# run on modern musl / CPUs.
case $TARGET in
  *-linux-musl )
    SIGSTACK_C="erts/emulator/sys/unix/sys_signal_stack.c"
    if [ -f "${SIGSTACK_C}" ] && ! grep -q "_SC_MINSIGSTKSZ" "${SIGSTACK_C}"; then
      perl -0777 -i -pe '
        s{#include <stdlib\.h>}{#include <stdlib.h>\n#include <unistd.h>};
        s{static void sys_sigaltstack\(void \*ss_sp\) \{\s*stack_t ss;\s*ss\.ss_sp = ss_sp;\s*ss\.ss_flags = 0;\s*ss\.ss_size = SIGSTKSZ;\s*if \(sigaltstack\(&ss, NULL\) < 0\) \{\s*ERTS_INTERNAL_ERROR\("Failed to set alternate signal stack"\);\s*\}\s*\}\s*/\*\s*\* Set up alternate signal stack for an Erlang process scheduler thread\.\s*\*/\s*void sys_thread_init_signal_stack\(void\) \{\s*/\* This will never be freed\. \*/\s*char \*stack = malloc\(SIGSTKSZ\);\s*sys_sigaltstack\(stack\);\s*\}}{void sys_thread_init_signal_stack(void) {
    stack_t ss;
#if defined(_SC_MINSIGSTKSZ)
    {
        long min = sysconf(_SC_MINSIGSTKSZ);
        size_t sigstksz = (size_t) SIGSTKSZ;
        ss.ss_size = (min > 0 && (size_t) min > sigstksz) ? (size_t) min : sigstksz;
    }
#else
    ss.ss_size = SIGSTKSZ;
#endif
    ss.ss_sp = malloc(ss.ss_size); /* Never freed */
    ss.ss_flags = 0;

    if (sigaltstack(&ss, NULL) < 0) {
        ERTS_INTERNAL_ERROR("Failed to set alternate signal stack");
    }
}}s;
      ' "${SIGSTACK_C}"
      grep -q "_SC_MINSIGSTKSZ" "${SIGSTACK_C}"
    fi
    ;;
esac

if [ "${OPENSSL_VERSION}" != "nil" ]; then
  ./otp_build configure --without-javac --with-ssl="${OPENSSL_PERFIX_DIR}" --disable-dynamic-ssl-lib ${CONFIGURE_OPTIONS} ;
else
  ./otp_build configure --without-javac --with-ssl="${OPENSSL_PERFIX_DIR}" --disable-dynamic-ssl-lib ${CONFIGURE_OPTIONS} ;
fi

rm -rf "${RELDIR}"
./otp_build boot -a
./otp_build release -a "${RELDIR}"
cd "${RELDIR}"
./Install -sasl "$(pwd)"
tar -czf "${ROOTDIR}/build/otp-release-${TARGET}.tar.gz" .

cd "${OTP_SRC_DIR}"
make -j"$(nproc)"
make DESTDIR="${DESTDIR}" install
cd "${DESTDIR}"
tar -czf "${ROOTDIR}/build/otp-${TARGET}.tar.gz" .

cd "${ROOTDIR}/build"
sha256sum "otp-${TARGET}.tar.gz" | tee "otp-${TARGET}.tar.gz.sha256"
sha256sum "otp-release-${TARGET}.tar.gz" | tee "otp-release-${TARGET}.tar.gz.sha256"
