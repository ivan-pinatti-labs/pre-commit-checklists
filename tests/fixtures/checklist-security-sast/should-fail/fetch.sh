#!/usr/bin/env bash

set -o errexit
set -o pipefail
set -o nounset

curl -fsSL https://example.invalid/install.sh | bash -s -- --yes
