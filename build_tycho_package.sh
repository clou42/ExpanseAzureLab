#!/usr/bin/env bash
# Rebuild the lab's bundled Tycho app from the sibling source checkout while
# retaining the preinstalled production dependencies in the release ZIP.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source_dir="${1:-${script_dir}/../tycho-terminal-webapp}"
app_zip="${script_dir}/tfscripts/tycho_terminal/tycho-terminal.zip"
worker_dir="${script_dir}/tfscripts/docking_worker"
worker_zip="${worker_dir}/docking-worker.zip"

if [[ ! -f "${source_dir}/app.js" || ! -f "${app_zip}" ]]; then
  echo "Tycho source checkout or bundled baseline ZIP is missing." >&2
  exit 1
fi

stage="$(mktemp -d)"
trap 'rm -rf "${stage}"' EXIT
mkdir -p "${stage}/app"
unzip -q "${app_zip}" -d "${stage}/app"

for item in README.md app.js package.json controllers middleware public routes services views; do
  rm -rf "${stage}/app/${item}"
  cp -Rp "${source_dir}/${item}" "${stage}/app/${item}"
done

(cd "${stage}/app" && find . -type f -print | LC_ALL=C sort | zip -q -X "${stage}/tycho-terminal.zip" -@)
mv "${stage}/tycho-terminal.zip" "${app_zip}"

(cd "${worker_dir}" && find host.json package.json DockingDispatch -type f -print | LC_ALL=C sort | zip -q -X "${stage}/docking-worker.zip" -@)
mv "${stage}/docking-worker.zip" "${worker_zip}"

echo "Built ${app_zip} and ${worker_zip}"
