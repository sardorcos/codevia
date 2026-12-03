#!/usr/bin/env python3
"""FTP, explicit FTPS and implicit FTPS servers for the CodeviaTransfer integration tests (pyftpdlib).

One user (--user / --password) with full rights in --root. Listens on 127.0.0.1 only. The TLS servers use
the given (self-signed) certificate and require TLS on control and data connections, but not TLS session
reuse on the data connection. Test use only.
"""
import argparse

from pyftpdlib.authorizers import DummyAuthorizer
from pyftpdlib.handlers import FTPHandler, TLS_FTPHandler
from pyftpdlib.ioloop import IOLoop
from pyftpdlib.servers import FTPServer


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", required=True)
    parser.add_argument("--user", required=True)
    parser.add_argument("--password", required=True)
    parser.add_argument("--plain-port", type=int, required=True)
    parser.add_argument("--explicit-port", type=int, required=True)
    parser.add_argument("--implicit-port", type=int, required=True)
    parser.add_argument("--cert", required=True)
    parser.add_argument("--key", required=True)
    args = parser.parse_args()

    authorizer = DummyAuthorizer()
    authorizer.add_user(args.user, args.password, args.root, perm="elradfmwMT")

    class PlainHandler(FTPHandler):
        pass

    PlainHandler.authorizer = authorizer

    class ExplicitHandler(TLS_FTPHandler):
        pass

    ExplicitHandler.authorizer = authorizer
    ExplicitHandler.certfile = args.cert
    ExplicitHandler.keyfile = args.key
    ExplicitHandler.tls_control_required = True
    ExplicitHandler.tls_data_required = True

    class ImplicitHandler(TLS_FTPHandler):
        """TLS starts immediately; the greeting is sent once the handshake is done."""

        def handle(self):
            self.secure_connection(self.ssl_context)

        def handle_ssl_established(self):
            TLS_FTPHandler.handle(self)

        def ftp_AUTH(self, line):
            self.respond("550 AUTH is not used with implicit TLS.")

    ImplicitHandler.authorizer = authorizer
    ImplicitHandler.certfile = args.cert
    ImplicitHandler.keyfile = args.key
    ImplicitHandler.tls_data_required = True

    ioloop = IOLoop()
    servers = [
        FTPServer(("127.0.0.1", args.plain_port), PlainHandler, ioloop=ioloop),
        FTPServer(("127.0.0.1", args.explicit_port), ExplicitHandler, ioloop=ioloop),
        FTPServer(("127.0.0.1", args.implicit_port), ImplicitHandler, ioloop=ioloop),
    ]
    print(
        f"FTP test servers on 127.0.0.1: plain {args.plain_port}, explicit FTPS {args.explicit_port}, "
        f"implicit FTPS {args.implicit_port}",
        flush=True,
    )
    servers[0].serve_forever()


if __name__ == "__main__":
    main()
