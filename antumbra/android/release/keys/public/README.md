# Antumbra's public signing keys

Made by `../generate-keys.sh` on the owner's computer (queue item REL3,
decision D5). Only public values are here; the private keys exist only as
GitHub secrets and in the owner's encrypted backup, kept outside GitHub.

| File | What it is for |
|---|---|
| `app-cert.pem` | The certificate of the app key (RSA 4096, alias `antumbra`, `CN=Antumbra app`). Welcome and the module's connectivity overlay are signed with it (APK Signature Scheme v2 and v3). A device-owner app can only be updated with the same key, so this certificate is Welcome's identity for good. |
| `index-cert.pem` | The certificate of the repository key (RSA 4096, alias `antumbra-index`, `CN=Antumbra repository`). It signs the app repository's index, F-Droid style; its SHA-256 is the repository fingerprint a client pins. |
| `blocklist-ed25519.pub.pem` | The DNS filter's block-list key (Ed25519, SubjectPublicKeyInfo PEM). The filter checks the list's signature with Go's `crypto/ed25519`. |
| `module-ed25519.pub.pem` | The module key (Ed25519). It signs each release's `SHA256SUMS` (signature in `SHA256SUMS.sig`, 64 raw bytes). |
| `fingerprints.txt` | `NAME=value` lines: `APP_CERT_SHA256` and `INDEX_CERT_SHA256` (SHA-256 of each DER certificate, lowercase hex), `APP_CERT_PROVISIONING_CHECKSUM` (the same digest in URL-safe base64 without padding, as Android's device-owner provisioning asks for it), the two key aliases, and each Ed25519 public key as 64 hex digits. `release/sign.sh` reads it to check every signature. |

Checking a release by hand (OpenSSL 3):

```sh
sha256sum -c SHA256SUMS
openssl pkeyutl -verify -pubin -inkey module-ed25519.pub.pem -rawin \
  -in SHA256SUMS -sigfile SHA256SUMS.sig
apksigner verify --print-certs antumbra-welcome-*.apk   # SHA-256 digest = APP_CERT_SHA256
```
