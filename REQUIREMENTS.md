# Requirements

Target runtime:

- Linux atau router berbasis Linux
- akses root untuk `--apply` dan `--install-systemd`

Required commands:

- `bash`
- `ip` dari paket `iproute2`
- `awk`
- `mktemp`
- `cmp`
- `grep`
- `wc`
- `tr`
- `mkdir`
- `mv`
- `rm`

Network download:

- `curl` atau `wget`

Optional:

- `nft` dari `nftables`, wajib jika memakai `--lan-if` untuk NAT client LAN
- `systemctl`, wajib jika memakai `--install-systemd`

Recommended packages on Debian/Ubuntu:

```bash
sudo apt update
sudo apt install -y bash iproute2 nftables curl gawk coreutils grep systemd
```

Recommended packages on OpenWrt:

```sh
opkg update
opkg install bash ip-full nftables curl gawk coreutils-mktemp grep
```

Notes:

- `indonesia-prefixes.txt` dibuat otomatis dari APNIC delegated stats.
- Route yang di-apply manual bersifat runtime. Untuk reapply otomatis saat boot,
  gunakan `--install-systemd` pada router yang memakai systemd.
