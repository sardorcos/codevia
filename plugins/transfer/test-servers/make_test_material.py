#!/usr/bin/env python3
"""Creates throw-away test material for the CodeviaTransfer integration tests.

  cert <dir>   self-signed TLS certificate (cert.pem, key.pem) for localhost / 127.0.0.1;
               prints its fingerprint: "SHA256:" + base64 (no padding) of SHA-256 over the DER bytes.
  seed <dir>   an Ed25519 key in the app's own format: writes seed.pub (OpenSSH public key line) and
               prints "ed25519-seed:<base64 of the 32-byte seed>".
"""
import base64
import datetime
import hashlib
import ipaddress
import os
import sys

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, ed25519
from cryptography.x509.oid import NameOID


def fingerprint(data: bytes) -> str:
    return "SHA256:" + base64.b64encode(hashlib.sha256(data).digest()).decode().rstrip("=")


def make_cert(directory: str) -> None:
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "localhost")])
    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (
        x509.CertificateBuilder()
        .subject_name(name)
        .issuer_name(name)
        .public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(minutes=5))
        .not_valid_after(now + datetime.timedelta(days=2))
        .add_extension(
            x509.SubjectAlternativeName(
                [x509.DNSName("localhost"), x509.IPAddress(ipaddress.ip_address("127.0.0.1"))]
            ),
            critical=False,
        )
        .sign(key, hashes.SHA256())
    )
    with open(os.path.join(directory, "cert.pem"), "wb") as f:
        f.write(cert.public_bytes(serialization.Encoding.PEM))
    with open(os.path.join(directory, "key.pem"), "wb") as f:
        f.write(
            key.private_bytes(
                serialization.Encoding.PEM,
                serialization.PrivateFormat.TraditionalOpenSSL,
                serialization.NoEncryption(),
            )
        )
    print(fingerprint(cert.public_bytes(serialization.Encoding.DER)))


def make_seed(directory: str) -> None:
    seed = os.urandom(32)
    key = ed25519.Ed25519PrivateKey.from_private_bytes(seed)
    public = key.public_key().public_bytes(serialization.Encoding.OpenSSH, serialization.PublicFormat.OpenSSH)
    with open(os.path.join(directory, "seed.pub"), "wb") as f:
        f.write(public + b" codevia-seed-test\n")
    print("ed25519-seed:" + base64.b64encode(seed).decode())


if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[1] not in ("cert", "seed"):
        sys.exit(__doc__)
    {"cert": make_cert, "seed": make_seed}[sys.argv[1]](sys.argv[2])
