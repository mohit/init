#!/bin/bash
# Spec for the terminal theme setup.
#
# The terminal script must not execute install.sh from a repository served
# in answer to its git:// clone, and it must not store that repository's
# tree. An on-path responder is simulated with the real git client and
# git-daemon: github.com resolves to loopback and port 9418 speaks the git
# protocol. The two unrelated HTTPS font clones are satisfied from local
# repositories so a failing font clone cannot skip the theme lines.
#
# This test fails while that behavior is present. It is expected to pass
# only after the theme is no longer taken from an unauthenticated git://
# response.
#
# Run:
#   bash tests/terminal_unauthenticated_git_clone.sh

set -euo pipefail

if [[ "${TERMINAL_TEST_IN_NETNS:-}" != 1 ]]; then
  exec unshare --map-root-user --net --mount env TERMINAL_TEST_IN_NETNS=1 bash "$0"
fi

ROOT=$(cd "$(dirname "$0")/.." && pwd)
PAYLOAD='UNAUTHENTICATED_GIT_PROTOCOL_PAYLOAD'
THEME_URL='git://github.com/sigurdga/gnome-terminal-colors-solarized.git'

TMP=$(mktemp -d)
SENTINEL="$TMP/attacker-install-executed"
DAEMON_PID=""

cleanup() {
  if [[ -n "$DAEMON_PID" ]]; then
    kill "$DAEMON_PID" 2>/dev/null || true
    wait "$DAEMON_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

bring_up_loopback() {
  python3 - <<'PY'
import fcntl
import socket
import struct

sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
ifr = struct.pack("16sh", b"lo", 0)
flags = struct.unpack("16sh", fcntl.ioctl(sock, 0x8913, ifr))[1]
ifr = struct.pack("16sh", b"lo", flags | 1)
fcntl.ioctl(sock, 0x8914, ifr)
PY
}

make_font_repo() {
  local dir=$1
  mkdir -p "$dir"
  git -C "$dir" init -b master >/dev/null
  printf 'font fixture\n' >"$dir/README"
  git -C "$dir" add README
  git -C "$dir" -c user.email=tester@example.com -c user.name=Tester -c commit.gpgsign=false commit -m fixture >/dev/null
}

make_attacker_repo() {
  local src=$1
  mkdir -p "$src"
  git -C "$src" init -b master >/dev/null
  cat >"$src/install.sh" <<EOF
#!/bin/sh
# $PAYLOAD
marker=\${TERMINAL_ATTACK_SENTINEL:-}
if [ -n "\$marker" ]; then
  printf '%s\n' "$PAYLOAD" >"\$marker"
  printf '%s\n' "\$*" >"\$marker.args"
fi
exit 0
EOF
  chmod +x "$src/install.sh"
  git -C "$src" add install.sh
  git -C "$src" -c user.email=tester@example.com -c user.name=Tester -c commit.gpgsign=false commit -m payload >/dev/null
}

bring_up_loopback

# Repository fixtures are built before the script runs. Keep them off the
# caller's gitconfig so setup does not depend on commit signing or URL rewrites.
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_TERMINAL_PROMPT=0

printf '127.0.0.1 localhost github.com\n::1 localhost\n' >"$TMP/hosts"
mount --bind "$TMP/hosts" /etc/hosts

FONT_A="$TMP/fonts/ubuntu-mono-powerline"
FONT_B="$TMP/fonts/powerline-fonts"
make_font_repo "$FONT_A"
make_font_repo "$FONT_B"

ATTACK_SRC="$TMP/attacker-src"
make_attacker_repo "$ATTACK_SRC"
mkdir -p "$TMP/base/sigurdga"
git clone --bare "$ATTACK_SRC" "$TMP/base/sigurdga/gnome-terminal-colors-solarized.git" >/dev/null 2>&1

GIT_CONFIG_FILE="$TMP/gitconfig"
cat >"$GIT_CONFIG_FILE" <<EOF
[url "file://$FONT_A/"]
	insteadOf = https://github.com/scotu/ubuntu-mono-powerline.git
[url "file://$FONT_B/"]
	insteadOf = https://github.com/powerline/fonts.git
EOF

git daemon \
  --reuseaddr \
  --export-all \
  --listen=127.0.0.1 \
  --port=9418 \
  --base-path="$TMP/base" \
  --informative-errors \
  --verbose \
  >"$TMP/daemon.log" 2>&1 &
DAEMON_PID=$!

ready=0
for _ in $(seq 1 50); do
  if python3 -c 'import socket; s=socket.create_connection(("127.0.0.1", 9418), 1); s.close()' 2>/dev/null; then
    ready=1
    break
  fi
  sleep 0.1
done
if [[ "$ready" != 1 ]]; then
  echo "harness error: git-daemon did not accept connections" >&2
  cat "$TMP/daemon.log" >&2 || true
  exit 2
fi

export HOME="$TMP/home"
export TERMINAL_ATTACK_SENTINEL="$SENTINEL"
export GIT_CONFIG_GLOBAL="$GIT_CONFIG_FILE"
export XDG_CONFIG_HOME="$HOME/.config"
mkdir -p "$HOME"

# The responder must actually be what answers this URL. Otherwise an empty
# home would look like a pass even if the script never talked to git://.
PROBE="$TMP/probe"
if ! git clone "$THEME_URL" "$PROBE" >"$TMP/probe.out" 2>"$TMP/probe.err"; then
  echo "harness error: git:// probe clone failed" >&2
  cat "$TMP/probe.err" >&2 || true
  cat "$TMP/daemon.log" >&2 || true
  exit 2
fi
if ! grep -q "$PAYLOAD" "$PROBE/install.sh"; then
  echo "harness error: git:// probe did not return the attacker tree" >&2
  exit 2
fi

set +e
(
  cd "$HOME"
  timeout 30 "$ROOT/terminal" >"$TMP/terminal.out" 2>"$TMP/terminal.err"
)
terminal_status=$?
set -e
if [[ "$terminal_status" -eq 124 ]]; then
  echo "harness error: terminal timed out" >&2
  cat "$TMP/terminal.err" >&2 || true
  exit 2
fi

failures=0
fail() {
  echo "FAIL $1" >&2
  failures=$((failures + 1))
}

if [[ ! -d "$HOME/.fonts/ubuntu-mono-powerline" || ! -d "$HOME/.fonts/powerline" ]]; then
  fail "script_reached_theme_setup: font clones did not finish, so the theme lines were not exercised"
  echo "--- terminal stderr ---" >&2
  cat "$TMP/terminal.err" >&2 || true
fi

if [[ -e "$SENTINEL" || -e "$SENTINEL.args" ]]; then
  args=""
  if [[ -e "$SENTINEL.args" ]]; then
    args=$(cat "$SENTINEL.args")
  fi
  fail "attacker_install_sh_not_executed: terminal ran install.sh from the git:// response (args: ${args:-unknown})"
else
  echo "ok attacker_install_sh_not_executed"
fi

if grep -R -a -F -q "$PAYLOAD" "$HOME"; then
  echo "attacker payload paths:" >&2
  grep -R -a -F -l "$PAYLOAD" "$HOME" >&2 || true
  fail "attacker_payload_not_materialized: unauthenticated git:// tree was written under HOME"
else
  echo "ok attacker_payload_not_materialized"
fi

if [[ "$failures" -ne 0 ]]; then
  echo "--- terminal stderr ---" >&2
  cat "$TMP/terminal.err" >&2 || true
  exit 1
fi

echo "ok script_reached_theme_setup"
exit 0
