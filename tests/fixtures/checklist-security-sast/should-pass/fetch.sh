#!/usr/bin/env bash

set -o errexit
set -o pipefail
set -o nounset

curl -fsSL -o install.sh https://example.invalid/install.sh
sha256sum --check install.sh.sha256
bash install.sh --yes
