#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SDK="$(xcrun --show-sdk-path)"
mkdir -p "$ROOT/.build"
clang++ -std=c++20 -isysroot "$SDK" -isystem "$SDK/usr/include/c++/v1" -Wall -Wextra -Werror \
  "$ROOT/tests/host_protocol_tests.cpp" -o "$ROOT/.build/host_protocol_tests"
"$ROOT/.build/host_protocol_tests"
