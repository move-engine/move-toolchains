#!/usr/bin/env bash
set -euo pipefail
# Invoked by the Windows packager inside its locked UCRT64 environment.
archive=$(cygpath -u "$1")
patch_file=$(cygpath -u "$2")
work=$(cygpath -u "$3")
stage=$(cygpath -u "$4")
mkdir "$work"
cd "$work"
tar -xJf "$archive"
patch -d binutils-2.47 -p1 --fuzz=0 < "$patch_file"
mkdir build
cd build
../binutils-2.47/configure --build=x86_64-w64-mingw32 \
    --host=x86_64-w64-mingw32 --target=x86_64-w64-mingw32 \
    --enable-plugins --disable-nls --disable-shared --disable-werror \
    --disable-gdb --disable-gdbserver --disable-gprofng --disable-sim \
    --without-zstd --with-system-zlib
make -j"$(nproc)" MAKEINFO=true all-ld
for dest in "$stage/bin/ld.exe" "$stage/x86_64-w64-mingw32/bin/ld.exe"; do
    test -f "$dest"
done
for dir in "$stage/bin" "$stage/x86_64-w64-mingw32/bin"; do
    for name in ld.exe ld.bfd.exe x86_64-w64-mingw32-ld.exe x86_64-w64-mingw32-ld.bfd.exe; do
        if test -f "$dir/$name"; then cp ld/ld-new.exe "$dir/$name"; fi
    done
done
