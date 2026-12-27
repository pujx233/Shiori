#!/bin/zsh
set -euo pipefail
[[ $# -eq 4 ]] || exit 64
SHIORI_PID="$1"
SHIORI_NEW="$2"
SHIORI_APP="$3"
SHIORI_SUPPORT="$4"
SHIORI_DOWNLOAD="${SHIORI_NEW:h:h:h}"
[[ "$SHIORI_PID" == <-> && "${SHIORI_APP:t}" == Shiori.app ]] || exit 65
[[ "${SHIORI_DOWNLOAD:h}" == "$SHIORI_SUPPORT/Updates" && "${SHIORI_DOWNLOAD:t}" =~ '^[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}$' ]] || exit 65
[[ "$SHIORI_NEW" == "$SHIORI_DOWNLOAD"/unpacked/Shiori-*/Shiori.app ]] || exit 65
[[ ! -L "$SHIORI_DOWNLOAD" && "${SHIORI_APP:A}" != "${SHIORI_DOWNLOAD:A}"/* ]] || exit 65
# The helper owns this one validated download from now on. A timeout while
# waiting for the old process must not reopen another copy of the running app.
cleanup_download() {
  rm -rf -- "$SHIORI_DOWNLOAD"
}
trap cleanup_download EXIT
trap 'exit 1' INT TERM HUP
[[ -d "$SHIORI_APP" ]] || exit 65
for SHIORI_ATTEMPT in {1..120}; do
  if ! kill -0 "$SHIORI_PID" 2>/dev/null; then break; fi
  sleep 0.25
done
if kill -0 "$SHIORI_PID" 2>/dev/null; then
  print '更新已取消，Shiori 未及时退出。' > "$SHIORI_SUPPORT/UpdateError.txt"
  exit 1
fi

SHIORI_BACKUP=''
SHIORI_CHILD=''
SHIORI_RECEIPT="$SHIORI_DOWNLOAD/launch.pid"
rollback_update() {
  trap - EXIT INT TERM HUP
  set +e
  if [[ -n "$SHIORI_CHILD" ]] && kill -0 "$SHIORI_CHILD" 2>/dev/null; then
    # Stop only the process started by this transaction before restoring the bundle.
    kill -TERM "$SHIORI_CHILD" 2>/dev/null
    for attempt in {1..20}; do
      if ! kill -0 "$SHIORI_CHILD" 2>/dev/null; then break; fi
      sleep 0.1
    done
    kill -KILL "$SHIORI_CHILD" 2>/dev/null || true
    wait "$SHIORI_CHILD" 2>/dev/null
  fi
  cleanup_download
  if [[ -n "$SHIORI_BACKUP" && -d "$SHIORI_BACKUP/previous.app" ]]; then
    if [[ -e "$SHIORI_APP" ]]; then mv "$SHIORI_APP" "$SHIORI_BACKUP/failed.app"; fi
    if [[ -e "$SHIORI_APP" ]] || ! mv "$SHIORI_BACKUP/previous.app" "$SHIORI_APP"; then
      print -r -- "更新未完成，原版本保留在 $SHIORI_BACKUP/previous.app。" > "$SHIORI_SUPPORT/UpdateError.txt"
      return 1
    fi
  fi
  print '更新未完成，已保留原版本。请打开发布页重新下载。' > "$SHIORI_SUPPORT/UpdateError.txt"
  if [[ -n "$SHIORI_BACKUP" ]]; then rm -rf "$SHIORI_BACKUP"; fi
  /usr/bin/open "$SHIORI_APP" || true
}
trap rollback_update EXIT

# Stage and verify on the destination volume so the two renames stay local.
SHIORI_BACKUP=$(mktemp -d "${SHIORI_APP:h}/.shiori-update.XXXXXX")
/usr/bin/ditto "$SHIORI_NEW" "$SHIORI_BACKUP/next.app"
/usr/bin/codesign --verify --deep --strict "$SHIORI_BACKUP/next.app"
[[ -x "$SHIORI_BACKUP/next.app/Contents/MacOS/Shiori" ]] || exit 1
rm -f "$SHIORI_RECEIPT"
mv "$SHIORI_APP" "$SHIORI_BACKUP/previous.app"
mv "$SHIORI_BACKUP/next.app" "$SHIORI_APP"

# A successful open request alone cannot detect an immediate startup crash.
"$SHIORI_APP/Contents/MacOS/Shiori" --shiori-update "${SHIORI_DOWNLOAD:t}" </dev/null >/dev/null 2>&1 &
SHIORI_CHILD=$!
for SHIORI_ATTEMPT in {1..120}; do
  kill -0 "$SHIORI_CHILD" 2>/dev/null || exit 1
  if [[ -f "$SHIORI_RECEIPT" && "$(<"$SHIORI_RECEIPT")" == "$SHIORI_CHILD" ]]; then
    sleep 1
    kill -0 "$SHIORI_CHILD" 2>/dev/null || exit 1
    trap cleanup_download EXIT
    rm -f "$SHIORI_SUPPORT/UpdateError.txt"
    rm -rf "$SHIORI_BACKUP"
    exit 0
  fi
  sleep 0.25
done
exit 1
