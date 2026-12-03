#!/usr/bin/env python3
"""SFTP server for the CodeviaTransfer integration tests (asyncssh).

Accepts one user with a password and any public key listed in --authorized-keys. The SFTP subsystem is
rooted (chroot) in --root. Listens on 127.0.0.1 only. Test use only.
"""
import argparse
import asyncio

import asyncssh


class TestServer(asyncssh.SSHServer):
    def __init__(self, user: str, password: str) -> None:
        self._user = user
        self._password = password

    def begin_auth(self, username: str) -> bool:
        return True  # authentication is always required

    def password_auth_supported(self) -> bool:
        return True

    def validate_password(self, username: str, password: str) -> bool:
        return username == self._user and password == self._password


async def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--host-key", required=True)
    parser.add_argument("--authorized-keys", required=True)
    parser.add_argument("--root", required=True)
    parser.add_argument("--user", required=True)
    parser.add_argument("--password", required=True)
    args = parser.parse_args()

    await asyncssh.create_server(
        lambda: TestServer(args.user, args.password),
        "127.0.0.1",
        args.port,
        server_host_keys=[args.host_key],
        authorized_client_keys=args.authorized_keys,
        sftp_factory=lambda channel: asyncssh.SFTPServer(channel, chroot=args.root),
        allow_scp=False,
    )
    print(f"SFTP test server listening on 127.0.0.1:{args.port}", flush=True)
    await asyncio.Event().wait()


if __name__ == "__main__":
    asyncio.run(main())
