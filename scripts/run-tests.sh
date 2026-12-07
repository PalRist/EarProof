#!/bin/bash
# Builds LAME + the app's scoring/encode/align/queue/upload code as a macOS command-line tool and runs the checks.
# Needs only the Xcode command-line tools; no simulator or Apple TV.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${TMPDIR:-/tmp}/earproof-tests"
LAME="$ROOT/ThirdParty/lame-3.100"
rm -rf "$OUT" && mkdir -p "$OUT/obj" "$OUT/module"

cat > "$OUT/module/module.modulemap" <<M
module LAMEEncoder {
    header "$ROOT/ThirdParty/LAMEEncoder/LAMEEncoder.h"
    export *
}
M

for c in "$LAME"/libmp3lame/*.c; do
    clang -c -O2 -w -DHAVE_CONFIG_H=1 -DLAME_LIBRARY_BUILD=1 \
        -I"$LAME" -I"$LAME/include" -I"$LAME/libmp3lame" "$c" -o "$OUT/obj/$(basename "$c" .c).o"
done

swiftc ${SWIFT_OPT:--O} -swift-version 6 -I "$OUT/module" -Xcc -I"$LAME/include" \
    "$ROOT/EarProof/Model/Models.swift" "$ROOT/EarProof/Model/Scoring.swift" \
    "$ROOT/EarProof/Audio/SongPreparer.swift" "$ROOT/EarProof/Jamendo/JamendoClient.swift" \
    "$ROOT/EarProof/App/Diag.swift" "$ROOT/EarProof/App/SongQueue.swift" \
    "$ROOT/EarProof/Jamendo/UploadServer.swift" "$ROOT/EarProof/Jamendo/LocalLibrary.swift" \
    "$ROOT/scripts/tests/main.swift" \
    "$OUT"/obj/*.o -o "$OUT/earproof-tests"
"$OUT/earproof-tests" "$@"
