#!/usr/bin/env bash
# Build only the independent fixture tools. Output goes to the external tools directory.
set -eu
src=$(cd "$(dirname "$0")" && pwd)
cd "${1:?expected a directory containing the htm and nokia checkouts}"
lib=htm/source/Lib
g++ -std=c++11 -I"$lib" -O1 -ffunction-sections -fdata-sections -Wl,--gc-sections \
    "$src/dri.cpp" "$lib"/TLibEncoder/{SEIwrite,NALwrite,SyntaxElementWriter}.cpp \
    "$lib"/TLibCommon/{SEI,TComBitStream}.cpp "$lib"/TAppCommon/program_options_lite.cpp -o dri

cmake -S nokia -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build --target heif_writer_shared
g++ -std=c++17 -Inokia/srcs/api/{common,writer} "$src/mux.cpp" \
    -Lbuild/lib -lheif_writer_shared -Wl,-rpath,"$PWD/build/lib" -o mux
