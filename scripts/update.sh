#!/bin/sh
# Updates a command-line install of the Kitestring helper to the newest release (helper 0.16.9,
# build 82; docs/MAC_APP.md §4c). `scripts/install.sh` copies this file to
# ~/.local/share/vibeterm/update.sh and records where it was run from (.source.json); the phone's
# 「在 Mac 上更新」 types `sh ~/.local/share/vibeterm/update.sh` into a new terminal session.
#
# It never touches the folder the install came from (a working checkout, maybe on another branch,
# maybe with someone's changes): it keeps its own clone in ~/.local/share/vibeterm/source, moves it
# to the newest release tag (kitestring-v<version>-b<build>[-mac<version>]) and runs that tag's
# install.sh with the same options. Already at that version or newer: says so and changes nothing.
# Tests: KITESTRING_UPDATE_HOME=<dir> works under <dir> (install.sh --prefix-home).
set -u
lang=en
for value in "${VIBETERM_LANG:-}" "${LC_ALL:-}" "${LC_MESSAGES:-}" "${LANG:-}"; do
  case "${value}" in '') continue ;; esac
  case "${value}" in [Zz][Hh]*) lang=zh ;; [Ee][Ss]*) lang=es ;; *) lang=en ;; esac
  break
done
say() { case "${lang}" in zh) printf '%s\n' "$1" ;; es) printf '%s\n' "$3" ;; *) printf '%s\n' "$2" ;; esac; }
fail() { say "✗ $1" "✗ $2" "✗ $3" >&2; exit 1; }

home=${KITESTRING_UPDATE_HOME:-${HOME:?}}
share=${home}/.local/share/vibeterm
record=${share}/.source.json
clone=${share}/source
[ -f "${record}" ] || fail "没有找到命令行安装的记录（${record}）。在 Kitestring 源码目录里运行一次 sh scripts/install.sh。" \
  "No record of a command-line install (${record}). Run sh scripts/install.sh once in the Kitestring source folder." \
  "No hay registro de una instalación por línea de comandos (${record}). Ejecuta sh scripts/install.sh una vez en la carpeta del código de Kitestring."
# {"repo":"…","origin":"…","login_item":true|false}, as install.sh writes it; plutil reads JSON.
repo=$(/usr/bin/plutil -extract repo raw -o - "${record}" 2>/dev/null || true)
login_item=$(/usr/bin/plutil -extract login_item raw -o - "${record}" 2>/dev/null || true)
installed=$("${share}/bin/vibe-host" version 2>/dev/null | head -1)

say "Kitestring 更新（命令行安装）" "Kitestring update (command-line install)" "Actualización de Kitestring (instalación por línea de comandos)"
say "现在：Mac 助手 ${installed:-?}" "Now: helper ${installed:-?}" "Ahora: asistente ${installed:-?}"
say "" "" ""

say "1/3 获取最新发布版本…" "1/3 Fetching the newest release…" "1/3 Obteniendo la última versión…"
origin=
if [ -n "${repo}" ] && git -C "${repo}" rev-parse --git-dir >/dev/null 2>&1; then
  origin=$(git -C "${repo}" remote get-url origin 2>/dev/null || true)
fi
# The source folder is gone (a temporary checkout): the remote recorded at install time.
[ -n "${origin}" ] || origin=$(/usr/bin/plutil -extract origin raw -o - "${record}" 2>/dev/null || true)
if [ ! -d "${clone}/.git" ]; then
  if [ -d "${clone}" ]; then
    fail "${clone} 已存在但不是更新用的副本；请检查后删除它再试。" "${clone} exists but is not the update copy; check it, remove it and try again." \
      "${clone} existe pero no es la copia de actualización; revísala, elimínala y vuelve a intentarlo."
  fi
  src=${repo}
  if ! git -C "${repo}" rev-parse --git-dir >/dev/null 2>&1; then src=${origin}; fi
  [ -n "${src}" ] || fail "原来的源码目录（${repo}）不在了，也没有远程地址。重新下载 Kitestring 源码，在里面运行 sh scripts/install.sh。" \
    "The original source folder (${repo}) is gone and there is no remote. Download the Kitestring source again and run sh scripts/install.sh in it." \
    "La carpeta original (${repo}) ya no existe y no hay remoto. Descarga de nuevo el código de Kitestring y ejecuta sh scripts/install.sh en ella."
  git clone --quiet --no-checkout "${src}" "${clone}" || fail "复制源码失败。" "Copying the source failed." "No se pudo copiar el código."
  : > "${clone}/.kitestring-update-clone"
fi
[ -f "${clone}/.kitestring-update-clone" ] || fail "${clone} 不是更新用的副本。" "${clone} is not the update copy." "${clone} no es la copia de actualización."
if [ -n "${origin}" ] && [ "${origin}" != "${clone}" ]; then git -C "${clone}" remote set-url origin "${origin}" 2>/dev/null || true; fi
if ! git -C "${clone}" fetch --quiet --tags --force origin 2>/dev/null; then
  if [ -n "${repo}" ] && [ "${repo}" != "${clone}" ] && git -C "${repo}" rev-parse --git-dir >/dev/null 2>&1 \
     && git -C "${clone}" fetch --quiet --tags --force "${repo}" 2>/dev/null; then
    say "（远程取不到，用了本机源码目录里的版本）" "(The remote could not be reached; used the versions in the local source folder.)" \
        "(No se pudo acceder al remoto; se usaron las versiones de la carpeta local.)"
  else
    say "（取不到新版本，用这台 Mac 上已有的版本）" "(Could not fetch; using the versions already on this Mac.)" "(No se pudo descargar; se usan las versiones ya presentes en este Mac.)"
  fi
fi
# Only plain community release tags, newest semantic version first.
tag=$(git -C "${clone}" tag --sort=-v:refname -l 'v*' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -1)
[ -n "${tag}" ] || fail "没有找到发布版本标签。" "No release tag found." "No se encontró ninguna etiqueta de versión."
target=$(git -C "${clone}" show "${tag}:mac/Sources/VibeHostCore/State.swift" 2>/dev/null | sed -n 's/.*helperVersion = "\([0-9.]*\)".*/\1/p' | head -1)
say "最新发布：${tag}（Mac 助手 ${target:-?}）" "Newest release: ${tag} (helper ${target:-?})" "Última versión: ${tag} (asistente ${target:-?})"

if [ -n "${installed}" ] && [ -n "${target}" ]; then
  newest=$(printf '%s\n%s\n' "${installed}" "${target}" | sort -V | tail -1)
  if [ "${installed}" = "${target}" ]; then
    say "" "" ""
    say "✓ 已是最新版本，不需要更新。" "✓ Already up to date; nothing to do." "✓ Ya está actualizado; no hay nada que hacer."
    exit 0
  elif [ "${newest}" = "${installed}" ]; then
    say "" "" ""
    say "✓ 这台 Mac 上的版本（${installed}）比最新发布还新，不改动。" "✓ This Mac has a newer version (${installed}) than the newest release; nothing changed." \
        "✓ Este Mac tiene una versión más nueva (${installed}) que la última publicada; no se cambió nada."
    exit 0
  fi
fi

say "2/3 切换到 ${tag}…" "2/3 Switching to ${tag}…" "2/3 Cambiando a ${tag}…"
git -C "${clone}" -c advice.detachedHead=false checkout --quiet --force --detach "${tag}" || fail "切换版本失败。" "Switching versions failed." "No se pudo cambiar de versión."

say "3/3 构建并安装（第一次要几分钟；Mac 助手会重启，手机会自动重连）…" \
    "3/3 Building and installing (a few minutes the first time; the helper restarts and the phone reconnects on its own)…" \
    "3/3 Compilando e instalando (unos minutos la primera vez; el asistente se reinicia y el teléfono se vuelve a conectar solo)…"
set --
[ "${login_item}" = false ] && set -- "$@" --no-login-item
[ -n "${KITESTRING_UPDATE_HOME:-}" ] && set -- "$@" --prefix-home "${home}"
if sh "${clone}/scripts/install.sh" "$@"; then
  now=$("${share}/bin/vibe-host" version 2>/dev/null | head -1)
  say "" "" ""
  say "✓ 更新完成：Mac 助手 ${installed:-?} → ${now:-?}。" "✓ Updated: helper ${installed:-?} → ${now:-?}." "✓ Actualizado: asistente ${installed:-?} → ${now:-?}."
else
  fail "安装没有完成，见上面的输出。" "The install did not finish; see the output above." "La instalación no terminó; mira la salida de arriba."
fi
