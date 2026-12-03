# config/tls — no longer read

From 1.4.0 nothing reads this directory: the HTTPS certificates are in Settings →
General, one per node and slot (the console's addresses, and the phones' name of
the MFA provider Web App). From the console of a node, when the web UI cannot be
reached:

```bash
./taranac tls show
./taranac tls install console --cert FILE --key FILE
```

On a node that had a certificate here before 1.4.0, its first start of 1.4.0
imported this node's `tls.crt` + `tls.key` (and `mfa-app/`) once and left the files
in place. Backups no longer carry them, and changing them changes nothing.
