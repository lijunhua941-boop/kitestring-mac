#!/bin/sh
set -eu
bin=$HOME/.local/bin/vibeterm
if [ ! -x "$bin" ]; then
  echo '尚未安装 VibeTerm。请先运行 scripts/install.sh。' >&2
  exit 1
fi
exec "$bin" doctor "$@"
