#!/usr/bin/env bash

_disable_units() {
    local u
    for u in "$@"; do
        sudo systemctl disable ${ENABLE_RUNTIME:+"$ENABLE_RUNTIME"} --now "$u" 2>/dev/null || true
    done
}
