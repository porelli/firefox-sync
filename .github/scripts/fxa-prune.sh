#!/bin/sh
# Removes from the built mono repository what the runtime image does not need. fxa.yml appends
# it to upstream's _dev/docker/mono/build.sh (run with bash -ex: every step is in the build
# log), after the build and the production install; its Dockerfile copies /fxa into the
# runtime image next. Its hash is the image label org.firefox-sync.fxa-prune: a change of it
# rebuilds the release. Each removal checks upstream's layout first: when that changed it
# keeps the files (a message says so) and the tests run on the image as always.
set -eu
cd /fxa
settings=packages/fxa-content-server/dist/settings
source_build=packages/fxa-settings/build

# The content server serves settings/prod (static_settings_directory, and
# config/fxa/content-server.js rewrites it). The settings build is a copy of the same tree.
if [ -s "$settings/prod/index.html" ] &&
   [ "$(realpath "$settings/prod")" = "/fxa/$settings/prod" ] &&
   [ -z "$(find "$settings/prod" -type l -print -quit)" ]; then
    if [ -d "$source_build" ]; then
        if [ "$(realpath "$source_build")" = "/fxa/$source_build" ] &&
           diff -qr --no-dereference "$source_build" "$settings" >/dev/null; then
            rm -rf -- "$source_build"
        else
            echo "Keeping $source_build because it is not a separate, identical settings tree" >&2
        fi
    fi
    rm -rf -- "${settings:?}/dev" "${settings:?}/stage"
    rm -f -- "$settings/prod/stats.json" "$settings/prod/bundle-report.html"
else
    echo "Keeping all settings assets because the production layout changed" >&2
fi

# The stack runs neither the payments UI nor the payments API; nothing runs Next.js's native
# Linux SWC compiler once built.
for output in apps/payments/next/build dist/apps/payments/api node_modules/@next/swc-linux-*; do
    if [ -d "$output" ] && [ "$(realpath "$output")" = "/fxa/$output" ]; then
        rm -rf -- "$output"
    fi
done

# the Nx cache and the build's Python environment (glean_parser)
rm -rf -- .nx .venv
