#!/bin/sh
# scripts/fonts.sh <デザインの brand/ フォルダ>
# サイトに出る文字だけの書体を src/fonts/ に作る。文言を変えて check が「書体にない文字」を出したら実行する。
set -eu
brand=$(cd "$1" && pwd); cd "$(dirname "$0")/.."
npm run build >/dev/null
node scripts/check.mjs --text > src/fonts/used.txt
latin=U+0020-007E,U+00A0,U+00A9,U+00B1,U+00B7,U+00D7,U+2013,U+2014,U+2018,U+2019,U+201C,U+201D,U+2026
sub() { uv run --quiet --with fonttools --with brotli pyftsubset "$1" --unicodes="$latin" --layout-features='*' --flavor=woff2 --output-file="$2"; }
sh "$brand/tools/subset.sh" src/fonts/Murecho.woff2 src/fonts/used.txt &
sub "$brand/fonts/Archivo.ttf" src/fonts/Archivo.woff2 &
sub "$brand/fonts/MartianMono.ttf" src/fonts/MartianMono.woff2 &
wait
ls -l src/fonts
