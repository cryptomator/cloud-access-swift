"""Serves SFTP for one kind of login that an unprivileged `sshd` can't check.

Usage: server.py password|prompt|one-time-code <address> <port> <folder>
The password is in the environment variable SFTP_TEST_PASSWORD, and the host keys are in the folder.
"""
import asyncio
import getpass
import os
import sys

import asyncssh

LOGIN, ADDRESS, PORT, FOLDER = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
PASSWORD = os.environ['SFTP_TEST_PASSWORD']


class Server(asyncssh.SSHServer):
    """Accepts the user who runs the script. The one-time code is asked for after the password, as a visible question."""

    def begin_auth(self, username):
        self.is_known = username == getpass.getuser()
        self.has_password = False
        return True

    def public_key_auth_supported(self):
        return False

    def password_auth_supported(self):
        return LOGIN == 'password'

    def validate_password(self, username, password):
        return self.is_known and password == PASSWORD

    def kbdint_auth_supported(self):
        return LOGIN != 'password'

    def get_kbdint_challenge(self, username, lang, submethods):
        return '', '', '', [('Password: ', False)]

    def validate_kbdint_response(self, username, responses):
        if not self.has_password:
            self.has_password = self.is_known and responses == [PASSWORD]
            if self.has_password and LOGIN == 'one-time-code':
                return '', '', '', [('Code: ', True)]
            return self.has_password
        return False


async def main():
    keys = [f'{FOLDER}/host-{name}' for name in ('ed25519', 'ecdsa', 'rsa')]
    await asyncssh.listen(ADDRESS, PORT, server_factory=Server, server_host_keys=keys, sftp_factory=True)
    await asyncio.Event().wait()


asyncio.run(main())
