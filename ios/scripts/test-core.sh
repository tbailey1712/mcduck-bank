#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../BankCore"
swift test
