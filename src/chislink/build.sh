#!/bin/sh
# Builds the firmware with Espressif's toolkit in a container: build/pocketlink.bin
cd "$(dirname "$0")/../.." || exit 1
exec docker run --rm -v "$PWD:/w" -w /w/src/chislink -e HOME=/tmp -e IDF_COMPONENT_MANAGER=0 --user "$(id -u):$(id -g)" espressif/idf:v5.4.2 \
    sh -c 'git config --global --add safe.directory "*"; idf.py "$@"' sh "${@:-build}"
