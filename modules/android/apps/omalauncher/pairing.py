"""Pair one private OWL client with its loopback HTTPS service."""

from datetime import datetime, timedelta, timezone
from ipaddress import ip_address
import secrets
import ssl

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec


def private_file(path, data):
    temp = path.with_suffix(".new")
    temp.write_bytes(data)
    temp.replace(path)


def pairing(state):
    # Keep the same pairing across restarts. The OWL client pins this certificate
    # before sending its local capability, even if another app grabs the port.
    pem = state / "local.pem"
    pair = state / "pair"
    if not pem.exists() or not pair.exists():
        key = ec.generate_private_key(ec.SECP256R1())
        name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, state.name)])
        now = datetime.now(timezone.utc)
        cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name)
                .public_key(key.public_key()).serial_number(x509.random_serial_number())
                .not_valid_before(now - timedelta(days=1)).not_valid_after(now + timedelta(days=3650))
                .add_extension(x509.SubjectAlternativeName([x509.IPAddress(ip_address("127.0.0.1"))]), False)
                .sign(key, hashes.SHA256()))
        private_file(pem, cert.public_bytes(serialization.Encoding.PEM) + key.private_bytes(
            serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
        pin = cert.fingerprint(hashes.SHA256()).hex()
        private_file(pair, f"{pin} {secrets.token_hex(32)}".encode())
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(pem)
    return context, pair.read_text().split()[1]
