# Split IIX / International Linux Router

Router Linux untuk membagi jalur internet berdasarkan tujuan traffic:

- traffic Indonesia/IIX lewat ISP lokal
- traffic selain itu lewat ISP international

Project ini dibuat sebagai eksperimen **Codex-only** untuk router berbasis Linux.
Windows bukan target runtime utama.

## Status

Masih tahap eksperimen. Jalankan `--dry-run` dulu sebelum apply di router asli.

## Cara Kerja

Script mengambil daftar IPv4 Indonesia dari APNIC delegated stats, mengubahnya
menjadi CIDR, lalu memasang route:

```text
default route              -> ISP international
IPv4 Indonesia/IIX prefix  -> ISP lokal
```

Jika `--lan-if` dipakai, script juga mengaktifkan IPv4 forwarding dan NAT dengan
`nftables` untuk client LAN.

## Simulasi

```bash
bash split-iix-route.sh --dry-run --download-prefixes
```

Mode `dry-run` hanya menampilkan command yang akan dijalankan. Route dan NAT
tidak diubah.

## Apply Manual

Contoh interaktif:

```bash
sudo bash split-iix-route.sh --apply --download-prefixes --lan-if eth0
```

Contoh non-interaktif:

```bash
sudo bash split-iix-route.sh --apply --download-prefixes --yes \
  --local-if wlan0 --local-gw 192.168.1.1 \
  --intl-if wlan1 --intl-gw 192.168.2.1 \
  --lan-if eth0
```

Ganti interface dan gateway sesuai router:

- `--local-if`: interface ISP lokal/IIX
- `--local-gw`: gateway ISP lokal/IIX
- `--intl-if`: interface ISP international/default
- `--intl-gw`: gateway ISP international/default
- `--lan-if`: interface LAN client, opsional

## Update Prefix APNIC

Refresh daftar prefix saja:

```bash
bash split-iix-route.sh --update-only --prefix-file indonesia-prefixes.txt
```

File `indonesia-prefixes.txt` adalah generated file dan tidak perlu dicommit.

## Update Rutin Dengan Systemd

Untuk router berbasis `systemd`, install timer:

```bash
sudo bash split-iix-route.sh --install-systemd \
  --local-if wlan0 --local-gw 192.168.1.1 \
  --intl-if wlan1 --intl-gw 192.168.2.1 \
  --lan-if eth0
```

Timer berjalan saat boot dan harian sekitar `04:30`. Saat berjalan, timer akan:

- download ulang APNIC delegated stats
- generate prefix Indonesia ke `/var/lib/split-iix-route/indonesia-prefixes.txt`
- apply ulang route
- menghapus stale route yang sudah tidak ada di daftar prefix terbaru

Cek status:

```bash
systemctl status split-iix-route.timer
systemctl list-timers split-iix-route.timer
journalctl -u split-iix-route.service
```

## Requirements

Lihat [REQUIREMENTS.md](REQUIREMENTS.md).

## License

MIT. Lihat [LICENSE](LICENSE).

## Contributors

Project ini dikelola sebagai project personal. Lihat [CONTRIBUTORS.md](CONTRIBUTORS.md).

## Catatan

Daftar APNIC adalah daftar alokasi IPv4 Indonesia. Itu baseline yang masuk akal
untuk split Indonesia vs international, tetapi bukan jaminan mutlak semua prefix
tersebut selalu lewat peering IIX lokal.
