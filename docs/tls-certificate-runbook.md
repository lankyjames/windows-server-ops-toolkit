# TLS certificate conversion and private key recovery runbook

A procedure for a common situation: a CA-issued certificate and its private key live inside an
application's PKCS#12 keystore, and you need the same certificate in PEM form for a reverse proxy
(nginx in the examples) or in a clean PFX for another application.

Placeholders used throughout:

| Placeholder | Meaning |
|---|---|
| `app.example.com` | The host name the certificate is used for |
| `keystore.p12` | The source PKCS#12 keystore |
| `<ALIAS>` | The keystore entry that holds the private key |
| `/etc/nginx/ssl/app/` | Target directory on the Linux proxy |

> Private keys written by these commands are **unencrypted**. Work in a directory only you can
> read, move the files over an encrypted channel, and delete intermediate copies when you are done
> (see [Clean up](#8-clean-up)).

## 1. Find the entry that holds the private key

A keystore can hold trusted CA certificates as well as the server key pair. Only entries of type
`PrivateKeyEntry` contain a key. If the application runs on Java, list the entries with the
`keytool` from its Java runtime (otherwise, skip to step 3 with the PKCS#12 file you have):

```powershell
& "<java-home>\bin\keytool.exe" -list -v -storetype PKCS12 -keystore "<path>\keystore.p12"
```

Look for an entry like:

```text
Alias name: <ALIAS>
Entry type: PrivateKeyEntry
Owner: CN=app.example.com, ...
```

## 2. Export only that entry to a new PKCS#12 file

```powershell
& "<java-home>\bin\keytool.exe" -importkeystore `
    -srckeystore "<path>\keystore.p12" -srcstoretype PKCS12 `
    -destkeystore "<work>\export.p12" -deststoretype PKCS12 `
    -srcalias "<ALIAS>"
```

`keytool` prompts for the source and destination store passwords. Do not put passwords on the
command line, where they end up in shell history.

## 3. Split the PKCS#12 file with OpenSSL 3

Older Java versions and Windows protect PKCS#12 files with RC2-40 / 3DES. OpenSSL 3 disables
those algorithms by default, which shows up as `unsupported` or `RC2-40-CBC` errors. Add
`-legacy` to enable the legacy provider for one command:

```bash
umask 077
openssl pkcs12 -legacy -in export.p12 -nocerts -nodes -out private.key   # private key
openssl pkcs12 -legacy -in export.p12 -clcerts -nokeys -out leaf.crt     # server certificate
openssl pkcs12 -legacy -in export.p12 -cacerts -nokeys -out chain.crt    # intermediates
```

If `-legacy` is not available (for example, OpenSSL was built without the legacy provider),
point `OPENSSL_CONF` at a temporary config that activates both the `default` and `legacy`
providers, run the commands, then delete the config.

If `chain.crt` comes out empty, the keystore did not include the intermediates. Download them
from the issuing CA's repository.

## 4. Check that the key and certificate belong together

Compare public key hashes. This works for both RSA and EC keys:

```bash
openssl pkey -in private.key -pubout | openssl sha256
openssl x509 -in leaf.crt -noout -pubkey | openssl sha256
```

The two hashes must be identical. (The older `-modulus | md5` comparison works for RSA only.)

## 5. Build the chain in the right order

TLS servers should send the leaf certificate first, then each intermediate in signing order,
and **not** the self-signed root:

```bash
openssl crl2pkcs7 -nocrl -certfile chain.crt | openssl pkcs7 -print_certs -noout   # inspect
cat leaf.crt chain.crt > fullchain.crt
openssl verify -untrusted chain.crt leaf.crt                                        # should print OK
```

Watch out for **cross-signed roots**. When a CA moves to a new root, the bundle may contain both
a cross-certificate (new root signed by the old root) and the new self-signed root. Send the
cross-certificate if older clients need it, but leave out the self-signed root. Some browsers
reject a chain whose last certificate is a self-signed root they do not trust, even though
`certutil` and other tools validate it. Inspect what the server actually sends:

```bash
openssl s_client -connect app.example.com:443 -servername app.example.com -showcerts </dev/null
```

## 6. Install on nginx

```bash
sudo install -d -m 0750 /etc/nginx/ssl/app
sudo install -m 0644 fullchain.crt /etc/nginx/ssl/app/fullchain.crt
sudo install -m 0600 -o root -g root private.key /etc/nginx/ssl/app/private.key
```

```nginx
server {
    listen 443 ssl;
    http2 on;
    server_name app.example.com;

    ssl_certificate     /etc/nginx/ssl/app/fullchain.crt;
    ssl_certificate_key /etc/nginx/ssl/app/private.key;
    ssl_protocols       TLSv1.2 TLSv1.3;

    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host              $host;
        proxy_set_header X-Real-IP         $remote_addr;
        proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
    }
}
```

```bash
sudo nginx -t && sudo systemctl reload nginx
```

If the backend application builds absolute URLs, set its public URL setting to the `https://`
address and keep it listening on localhost only.

## 7. Build a clean PFX for Windows applications

To give a Windows application (IIS, an RD Gateway, or any application that imports PFX files) the
same certificate with the correct intermediates:

```bash
openssl pkcs12 -export -out app.pfx \
  -inkey private.key -in leaf.crt -certfile chain.crt \
  -name "app.example.com" \
  -certpbe AES-256-CBC -keypbe AES-256-CBC -macalg SHA256
```

The AES/SHA256 options produce a PFX that current Windows versions import. Very old systems may
need `-legacy` instead. Check the result with
`openssl pkcs12 -in app.pfx -info -noout` or `certutil -dump app.pfx`.

## 8. Clean up

```bash
shred -u private.key export.p12 2>/dev/null || rm -f private.key export.p12
rm -f leaf.crt chain.crt fullchain.crt app.pfx   # after they are installed
```

On Windows, delete the exported `.p12` and any `.key` files from the working folder and empty
the Recycle Bin.

## 9. Renewal: generate a CSR from the existing key

When the CA allows reusing the key, a CSR with Subject Alternative Names can be generated from
the existing key with a small config file:

```ini
# csr.cnf
[ req ]
prompt             = no
distinguished_name = dn
req_extensions     = ext

[ dn ]
CN = app.example.com
O  = Example Organization
C  = US

[ ext ]
subjectAltName = @alt

[ alt ]
DNS.1 = app.example.com
DNS.2 = www.example.com
```

```bash
openssl req -new -key private.key -config csr.cnf -out app.csr
openssl req -in app.csr -noout -text | grep -A1 "Subject Alternative Name"
```

Generating a new key (`openssl req -new -newkey rsa:3072 -nodes ...`) at renewal is better
practice when the application allows it.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `Error outputting keys and certificates ... unsupported` | Legacy PKCS#12 encryption. Add `-legacy` |
| Hashes in step 4 differ | Wrong alias exported, or the certificate was reissued with a new key |
| Browser says `ERR_CERT_AUTHORITY_INVALID`, other tools say OK | Missing intermediate, wrong order, or a self-signed root sent in the chain. See step 5 |
| nginx: `key values mismatch` | `ssl_certificate` does not start with the leaf matching the key |
| Windows import fails with a password error on a good password | PFX uses algorithms the OS does not support. Rebuild with the options in step 7 |
