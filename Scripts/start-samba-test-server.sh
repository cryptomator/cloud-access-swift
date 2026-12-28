#!/bin/bash
#
# Starts a Samba server for the SMB integration tests and appends its address and login to .integration-test-secrets.sh.
#
# The server runs without root, serves a temporary folder and keeps running, so use it only on a machine that is
# discarded afterwards, such as a CI runner or a virtual machine. Needs Homebrew's samba (`brew install samba`).
#
# Usage: Scripts/start-samba-test-server.sh
#
# Environment:
#   SMB_HOST  The address under which the tests reach the server (default: 127.0.0.1)

set -euo pipefail

SMB_HOST="${SMB_HOST:-127.0.0.1}"
SECRETS_FILE=".integration-test-secrets.sh"
SAMBA_DIR="$(brew --prefix samba)"
WORK_DIR="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/samba.XXXXXX")"
USERNAME="$(id -un)"
PASSWORD="$(openssl rand -hex 16)"
# A port that the system considers free. If another process takes it before Samba does, the tests can't sign in.
PORT="$(perl -MIO::Socket::INET -e 'print IO::Socket::INET->new(Listen => 1)->sockport')"

mkdir "$WORK_DIR"/{share,private,state,cache,lock,pid,ncalrpc}
# Without `store dos attributes` and `ea support`, because creating a folder answers ACCESS_DENIED with them on macOS.
cat > "$WORK_DIR/smb.conf" <<EOF
[global]
  server role = standalone server
  smb ports = $PORT
  server min protocol = SMB2_02
  disable netbios = yes
  map to guest = Never
  passdb backend = tdbsam:$WORK_DIR/private/passdb.tdb
  private dir = $WORK_DIR/private
  state directory = $WORK_DIR/state
  cache directory = $WORK_DIR/cache
  lock directory = $WORK_DIR/lock
  pid directory = $WORK_DIR/pid
  ncalrpc dir = $WORK_DIR/ncalrpc
  log file = $WORK_DIR/log.smbd
  load printers = no
  store dos attributes = no
  ea support = no
[test]
  path = $WORK_DIR/share
  read only = no
[encrypted]
  path = $WORK_DIR/share
  read only = no
  server smb encrypt = required
EOF

printf '%s\n%s\n' "$PASSWORD" "$PASSWORD" | "$SAMBA_DIR/bin/pdbedit" -s "$WORK_DIR/smb.conf" -a -u "$USERNAME" -t > /dev/null
# The tests send wrong passwords.
"$SAMBA_DIR/bin/pdbedit" -s "$WORK_DIR/smb.conf" -P "bad lockout attempt" -C 0 > /dev/null
"$SAMBA_DIR/sbin/samba-dot-org-smbd" -s "$WORK_DIR/smb.conf" -D

for _ in $(seq 50); do
  if nc -z 127.0.0.1 "$PORT" 2> /dev/null; then
    umask 077
    cat >> "$SECRETS_FILE" <<EOF
export SMB_HOST='$SMB_HOST'
export SMB_PORT='$PORT'
export SMB_SHARE='test'
export SMB_ENCRYPTED_SHARE='encrypted'
export SMB_USERNAME='$USERNAME'
export SMB_PASSWORD='$PASSWORD'
EOF
    echo "Samba listens on port $PORT and serves $WORK_DIR/share."
    exit 0
  fi
  sleep 0.2
done
echo "Samba didn't start. Its log:" >&2
cat "$WORK_DIR/log.smbd" >&2 || true
exit 1
