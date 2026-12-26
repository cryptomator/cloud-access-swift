#!/bin/bash
#
# Starts the SFTP servers of the integration tests, and prints their connection as lines for `.integration-test-secrets.sh`.
#
# The servers are macOS's own `sshd`, run without root on free ports from a temporary folder with generated keys, so a client can only sign in as the user who runs this script. Each variant restricts the server in another way. An unprivileged `sshd` can't check a password, so with `--with-python`, AsyncSSH serves the logins with a password, a prompt and a one-time code.
#
# Usage: Scripts/start-sftp-test-server.sh [--listen <address>] [--with-python <python>]
#        Scripts/start-sftp-test-server.sh --stop
#   --listen       the address to listen on, e.g., a virtual machine's for tests on its host (default: 127.0.0.1)
#   --with-python  a Python with the packages in Scripts/sftp-test-server/requirements.txt
#   --stop         ends the servers and deletes their folder

set -euo pipefail

temporary_folder="${TMPDIR:-/tmp}"
folder="${temporary_folder%/}/cryptomator-sftp-test-server"
scripts="$(cd "$(dirname "$0")" && pwd)"
address=127.0.0.1
python=

stop() {
	local pid_file pid
	for pid_file in "$folder"/*.pid; do
		[ -e "$pid_file" ] || continue
		pid="$(cat "$pid_file")"
		# The process ID can belong to another process by now.
		if ps -p "$pid" -o command= | grep -F "$folder" > /dev/null; then
			kill "$pid"
		fi
	done
	if [ -d "$folder" ]; then
		rm -rf "$folder"
	fi
}

while [ $# -gt 0 ]; do
	case "$1" in
		--stop) stop; exit ;;
		--listen) address="$2"; shift 2 ;;
		--with-python) python="$2"; shift 2 ;;
		*) echo "Unknown argument: $1" >&2; exit 2 ;;
	esac
done

if [ -e "$folder" ]; then
	echo "The servers were started before. End them with --stop first." >&2
	exit 1
fi
umask 077
mkdir -p "$folder/files"
username="$(id -un)"
passphrase="$(uuidgen)"
password="$(uuidgen)"

for type in ed25519 rsa ecdsa; do
	ssh-keygen -q -t "$type" -N '' -C '' -f "$folder/host-$type"
	ssh-keygen -q -t "$type" -N "$passphrase" -C '' -f "$folder/client-$type"
	cat "$folder/client-$type.pub" >> "$folder/authorized_keys"
done

# Prints a port that nobody listens on.
free_port() {
	local port
	while true; do
		port=$((20000 + RANDOM % 20000))
		if ! nc -z "$address" "$port" 2> /dev/null; then
			echo "$port"
			return
		fi
	done
}

wait_for() {
	local name="$1" port="$2"
	for _ in $(seq 50); do
		if nc -z "$address" "$port" 2> /dev/null; then
			return
		fi
		sleep 0.1
	done
	echo "The server $name didn't start:" >&2
	cat "$folder/$name.log" >&2
	exit 1
}

# Starts sshd with further lines for its configuration, and prints its port.
start_sshd() {
	local name="$1" port
	shift
	port="$(free_port)"
	{
		printf '%s\n' "$@"
		cat <<-END
			ListenAddress $address
			Port $port
			PidFile $folder/$name.pid
			HostKey $folder/host-ed25519
			HostKey $folder/host-ecdsa
			HostKey $folder/host-rsa
			AuthorizedKeysFile $folder/authorized_keys
			StrictModes no
			UsePAM no
			PasswordAuthentication no
			KbdInteractiveAuthentication no
			PerSourcePenalties no
			MaxStartups 100
			Subsystem sftp ${sftp_command:-internal-sftp}
		END
	} > "$folder/$name.conf"
	/usr/sbin/sshd -f "$folder/$name.conf" -E "$folder/$name.log"
	wait_for "$name" "$port"
	echo "$port"
}

# Starts AsyncSSH with one kind of login, and prints its port.
start_asyncssh() {
	local login="$1" port
	port="$(free_port)"
	SFTP_TEST_PASSWORD="$password" nohup "$python" -I "$scripts/sftp-test-server/server.py" "$login" "$address" "$port" "$folder" > "$folder/$login.log" 2>&1 &
	echo $! > "$folder/$login.pid"
	wait_for "$login" "$port"
	echo "$port"
}

# The quotes are needed, e.g., because the user name of a system account can hold a space.
print_secret() {
	printf "export %s='%s'\n" "$1" "$2"
}

print_encoded() {
	print_secret "$1" "$(base64 < "$2" | tr -d '\n')"
}

# The first value of an option counts, so a variant's own lines come before the common ones. `sshd` accepts `Subsystem` only once, so a variant changes it through `sftp_command`.
default_port="$(start_sshd default)"
restricted_port="$(start_sshd restricted 'HostKeyAlgorithms rsa-sha2-512,rsa-sha2-256' 'Ciphers aes256-ctr,aes128-ctr' 'MACs hmac-sha2-256' 'KexAlgorithms ecdh-sha2-nistp256' 'RekeyLimit 1M')"
without_replace_port="$(sftp_command='internal-sftp -P posix-rename' start_sshd without-replace)"
outdated_port="$(start_sshd outdated 'KexAlgorithms diffie-hellman-group14-sha1')"
second_factor_port="$(start_sshd second-factor 'AuthenticationMethods publickey,password' 'PasswordAuthentication yes')"
single_session_port="$(start_sshd single-session 'MaxSessions 1')"

print_secret SFTP_HOST "$address"
print_secret SFTP_PORT "$default_port"
print_secret SFTP_PORT_RESTRICTED "$restricted_port"
print_secret SFTP_PORT_WITHOUT_REPLACE "$without_replace_port"
print_secret SFTP_PORT_OUTDATED "$outdated_port"
print_secret SFTP_PORT_SECOND_FACTOR "$second_factor_port"
print_secret SFTP_PORT_SINGLE_SESSION "$single_session_port"
print_secret SFTP_USERNAME "$username"
print_secret SFTP_BASE_PATH "$(cd "$folder/files" && pwd -P)"
print_secret SFTP_HOST_KEY "$(cut -d ' ' -f 2 "$folder/host-ed25519.pub")"
print_encoded SFTP_KEY_ED25519 "$folder/client-ed25519"
print_encoded SFTP_KEY_RSA "$folder/client-rsa"
print_encoded SFTP_KEY_ECDSA "$folder/client-ecdsa"
print_secret SFTP_KEY_PASSPHRASE "$passphrase"
if [ -n "$python" ]; then
	password_port="$(start_asyncssh password)"
	prompt_port="$(start_asyncssh prompt)"
	one_time_code_port="$(start_asyncssh one-time-code)"
	print_secret SFTP_PASSWORD_PORT "$password_port"
	print_secret SFTP_PROMPT_PORT "$prompt_port"
	print_secret SFTP_ONE_TIME_CODE_PORT "$one_time_code_port"
	print_secret SFTP_PASSWORD "$password"
fi
