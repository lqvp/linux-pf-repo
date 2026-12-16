# linux-pf-repo

Custom Arch Linux pacman repository for `linux-pf` + `linux-pf-headers`, automatically built via GitHub Actions.

- **CPU optimization**: `KBUILD_X86_64_ISA_LEVEL=4` (x86-64-v4 / Zen 4)
- **Module trimming**: `localmodconfig` with `modprobed.db`
- **Schedule**: Checks AUR every 6 hours and rebuilds automatically on update

## `/etc/pacman.conf`

```ini
[linux-pf-custom]
SigLevel = Optional TrustAll
Server = https://github.com/salmon-cream/linux-pf-repo/releases/download/repo
```

## Updating `modprobed.db`

After plugging in new hardware or loading new kernel modules, run:

```bash
./sync-modprobed.sh
```
