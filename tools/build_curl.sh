#!/bin/bash
# Build libcurl for the Tolkara app: iPadOS has no /usr/lib/libcurl.4.dylib, and
# some macOS applications link it (Path of Exile 2 does all its HTTP through it).
# usage: tools/build_curl.sh            (builds build/curl/ios and build/curl/iossim)
# The static libraries are linked into the libcurl.4 adapter
# (translation/libcurl.4), which is built only when TOLKARA_EXPERIMENTAL_ADAPTERS
# names libcurl.4. curl is fetched from curl.se and checked against CURL_SHA256;
# functions newer than the deployment target are not used (pipe2);
# it uses the system's TLS (Secure Transport) and zlib, nothing else. curl's
# licence (MIT-like, COPYING in its archive) allows this; keep it when distributing.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
CURL_VERSION=${CURL_VERSION:-8.14.1}
CURL_SHA256=${CURL_SHA256:-f4619a1e2474c4bbfedc88a7c2191209c8334b48fa1f4e53fd584cc12e9120dd}
OUT=build/curl; mkdir -p "$OUT"
ARCHIVE=$OUT/curl-$CURL_VERSION.tar.xz
[ -f "$ARCHIVE" ] || curl -sL --fail -o "$ARCHIVE" "https://curl.se/download/curl-$CURL_VERSION.tar.xz"
[ "$(shasum -a 256 "$ARCHIVE" | cut -d' ' -f1)" = "$CURL_SHA256" ] || { echo "curl archive checksum mismatch: $ARCHIVE"; exit 1; }
for platform in ios iossim; do
    case $platform in
        ios) sdk=iphoneos; target=arm64-apple-ios17.0;;
        iossim) sdk=iphonesimulator; target=arm64-apple-ios17.0-simulator;;
    esac
    [ -f "$OUT/$platform/lib/libcurl.a" ] && { echo "$OUT/$platform/lib/libcurl.a exists"; continue; }
    src=$OUT/src-$platform; rm -rf "$src"; mkdir -p "$src"
    tar -xJf "$ARCHIVE" -C "$src" --strip-components=1
    sysroot=$(xcrun --sdk $sdk --show-sdk-path)
    prefix=$(pwd)/$OUT/$platform
    ( cd "$src"
      ./configure --host=aarch64-apple-darwin --prefix="$prefix" --disable-shared --enable-static \
          --with-secure-transport --with-zlib --without-libpsl --without-brotli --without-zstd --without-nghttp2 \
          --without-libidn2 --without-librtmp --without-libssh2 --without-ngtcp2 --without-nghttp3 \
          --disable-ldap --disable-ldaps --disable-rtsp --disable-dict --disable-telnet --disable-tftp \
          --disable-pop3 --disable-imap --disable-smb --disable-smtp --disable-gopher --disable-mqtt \
          --disable-manual --disable-docs --disable-ntlm --disable-unix-sockets --disable-libcurl-option \
          ac_cv_func_pipe2=no \
          CC="$(xcrun --sdk $sdk --find clang)" \
          CPPFLAGS="-target $target -isysroot $sysroot" \
          CFLAGS="-target $target -isysroot $sysroot -O2 -g -fvisibility=default" \
          LDFLAGS="-target $target -isysroot $sysroot" > configure.log 2>&1 || { tail -30 configure.log; exit 1; }
      make -C lib -j"$(sysctl -n hw.ncpu)" > make.log 2>&1 || { tail -30 make.log; exit 1; }    )
    # Copied by hand: "make install" does not survive a space in the path.
    mkdir -p "$prefix/lib" "$prefix/include"
    cp "$src/lib/.libs/libcurl.a" "$prefix/lib/libcurl.a"
    rm -rf "$prefix/include/curl"; mkdir "$prefix/include/curl"; cp "$src"/include/curl/*.h "$prefix/include/curl/"
    cp "$src/COPYING" "$prefix/COPYING"
    echo "built $prefix/lib/libcurl.a"
done
