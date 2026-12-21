# Slice 78 — the timer that would have killed what it started

Extract at the repository root. Spec goes to **v1.63**. Requirements stay at **revision 8**. Findings floor moves to **F-134**.

## Files in this archive

This archive is the delta against commit `eb8b310` (your tree as of the last dump, which matches the Slice 77 delivery).

| Path | State |
|---|---|
| `scripts/dev_instance.sh` | changed — every container start under Podman runs in a systemd user scope; the timer's service says `KillMode=process`; `up` replaces a running web container that does not answer, a web container made for another URL, and a dead tunnel; `status` probes locally and through the tunnel and exits 1 when not serving; stale-unit and failed-run warnings |
| `README.md` | changed — the dev instance section |
| `docs/OPERATIONS.md` | changed — §10a: what a timer run starts, the repairs, `status`'s exit code, the dead-tunnel rule |
| `docs/TECHNICAL_SPECIFICATION.md` | changed — v1.63, §14.3a, F-134 register row |
| `docs/DOCUMENTATION_REVIEW.md` | changed — F-134 and one residual |
| `docs/BUILD_PROGRESS.md` | changed — Slice 78 |
| `_CHANGES.md` | changed (this file) |

**Files to DELETE: none. Files to ADD: none.**

## Expected test count

**1332 — unchanged.** §16.4's census stays at **49** over a floor of 37. End-to-end scenarios stay at **21**.

## On virginia

```bash
cd ~/src/dotnet/myrestaurant && git pull
bash scripts/dev_instance.sh schedule
bash scripts/dev_instance.sh status
```

`schedule` rewrites the installed service with `KillMode=process` and clears any failed state. Nothing needs restarting: the running containers were started from your SSH session, not by the timer, so they are not in danger. The tunnel keeps its URL until something listed in OPERATIONS §10a replaces it; the next tunnel this script opens also publishes cloudflared's metrics on `127.0.0.1:20291`.

## Veto points

1. **A dead tunnel is replaced, which changes the URL.** To keep a dead URL instead, delete the `tunnel_gone_reason` block after the `tunnel_is_outdated` block in `up`.
2. **A stuck web container is replaced with postgres.** `DEV_INSTANCE_STUCK_WAIT` (60) is how long `up` waits for it to answer first. To replace web alone, drop `postgres` from that `replace_services` call.
3. **`status` exits 1 when not serving.** Revert by making its last branch `exit 0`.

## Not verified

Nothing ran on a real engine or a real systemd. The script was run against stubs for every path above, and `bash -n` and `shellcheck --severity=style` are clean. Nothing .NET was compiled.
