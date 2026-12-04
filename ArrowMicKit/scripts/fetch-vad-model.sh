#!/bin/sh
# Downloads Silero VAD v6.2.1 (MIT), CoreML export by aufklarer on Hugging Face,
# into the package resources and checks SHA-256. Optional: the model is included;
# this re-downloads it from the source to verify it:
#   sh ArrowMicKit/scripts/fetch-vad-model.sh
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
DEST="$HERE/../Sources/ArrowMicKit/Resources"
BASE="https://huggingface.co/aufklarer/Silero-VAD-v6.2.1-CoreML/resolve/main"
mkdir -p "$DEST/silero_vad.mlmodelc/analytics" "$DEST/silero_vad.mlmodelc/weights"
for f in analytics/coremldata.bin coremldata.bin metadata.json model.mil weights/weight.bin; do
  curl -fsSL -o "$DEST/silero_vad.mlmodelc/$f" "$BASE/silero_vad.mlmodelc/$f"
done
cd "$DEST" && shasum -a 256 -c "$HERE/silero_vad.SHA256SUMS"
echo "Silero VAD model ready."
