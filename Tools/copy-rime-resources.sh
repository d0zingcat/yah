#!/bin/bash
set -euo pipefail

# Keep the deployment inputs in the checkout. The app downloads these files
# from the revision recorded in RimeData/download.json.
mkdir -p "$SCRIPT_OUTPUT_FILE_0"
/usr/bin/rsync -a --delete --delete-excluded \
    --exclude='/build/*.bin' --exclude='/cn_dicts/' --exclude='/radical_pinyin.dict.yaml' \
    "$SCRIPT_INPUT_FILE_0/" "$SCRIPT_OUTPUT_FILE_0/"
