# Slice 77 — the images nobody asked about, and the SDK that stopped being a candidate

Extract at the repository root. Spec goes to **v1.62**, requirements to **revision 8**. Findings floor moves to **F-133**.

## Files in this archive

This archive is the delta against commit `13727a1` (your tree as of the last dump, which matches the Slice 76 delivery).

| Path | State |
|---|---|
| `scripts/dev_instance.sh` | changed — `up` pulls newer images and replaces only changed containers; `--no-pull`; `schedule` and `unschedule`; a lock for `up`, `down` and `reset`; comments removed, help is a here-document |
| `global.json` | changed — floor `11.0.100`, no prereleases |
| `.github/workflows/ci.yml` | changed — comments removed; parsed structure identical |
| `README.md` | changed — prerequisites and the dev instance section |
| `docs/OPERATIONS.md` | changed — §10a: image updates, the timer, a second project on the host, a corrected reboot claim |
| `docs/TECHNICAL_SPECIFICATION.md` | changed — v1.62, §14.3a, F-133 register row |
| `docs/REQUIREMENTS.md` | changed — revision 8, §2 runtime row |
| `docs/DOCUMENTATION_REVIEW.md` | changed — F-133 |
| `docs/BUILD_PROGRESS.md` | changed — Slice 77 |
| `_CHANGES.md` | changed (this file) |

**Files to DELETE: none. Files to ADD: none.**

## Expected test count

**1332 — unchanged.** §16.4's census stays at **49** over a floor of 37. End-to-end scenarios stay at **21**.

## On virginia

```bash
cd ~/src/myrestaurant && git pull
[ -f .env ] || cp .env.example .env
scripts/dev_instance.sh
scripts/dev_instance.sh schedule
sudo loginctl enable-linger "$USER"
```

The first `up` after this change pulls whatever has moved under the four tags since the host last pulled them, so it may rebuild and replace containers once. The timer runs four minutes after boot and at 05:15, apart from My Blazor Playground's two minutes and 04:30.

## Veto points

1. **The tunnel is replaced when cloudflared has a newer image**, which changes the URL and orphans passkeys registered on the old one. To keep the URL instead, delete the `tunnel_is_outdated` block before the `--new-url` check in `up`.
2. **Nightly at 05:15.** `DEV_INSTANCE_SCHEDULE_CALENDAR` and `DEV_INSTANCE_SCHEDULE_BOOT_DELAY` change it when you run `schedule`.
3. **No automatic prune.** Superseded images stay on disk until you run `podman image prune`.
4. **`ci.yml` without comments.** Reverting is restoring the file from `13727a1`; the reason for `dotnet-version: "11.0.x"` is now in nothing but git history.

## Not verified

Nothing ran on a real engine or a real systemd. The script was run against stubs for every path above, and `bash -n` and `shellcheck --severity=style` are clean. Nothing .NET was compiled.
