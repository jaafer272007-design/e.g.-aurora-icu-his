# 1.3.0 → 1.4.0 update rehearsal (2026-12-01, local, synthetic)

The REAL `installer/aurora-update.ps1` was run against an install-shaped folder:

- The real **1.3.0** server, built from `2c92e91`, ran against a scratch
  PostgreSQL 18 database.
- The real **1.4.0** package, staged the way `build.ps1 -UpdateOnly` stages it
  (`server\`, `version.json`, `SHA256SUMS`, `aurora-update.ps1`), was built
  from `1cb5990`.

**What was replaced, and why.** The machine had no administrator rights and no
Windows Sandbox, so the three service cmdlets (`Get-/Start-/Stop-Service`)
were replaced by functions that start and stop the install's exe as a plain
process (`run-updater-shims.ps1`). The `icacls` lock-down of `aurora.env` also
keeps the current user on the file. Everything else is the shipped code path:

- checksum verification, the migration-head read and the version-skew guard;
- the stop-before-backup;
- the born-verified backup;
- the binary swap, the write pause and the health check;
- the rollback, including the database `restore` verb.

**Result: 29/29 checks** (`drill-run.txt`).

1. **Drill** (`-DrillFailHealth -DrillHoldSec 25`). While the window was held,
   the NEW build was serving with the migration applied, and:
   - a save and a sign-in were refused 503 (with `Retry-After`), and nothing
     was written;
   - reads still worked.

   The updater then exited **3**. Afterwards:
   - 1.3.0 was serving again, and the migration head was restored;
   - the record saved before the update survived, and nothing from the window
     existed;
   - `server.prev` had been moved back, and no pause file was left behind;
   - saving worked on 1.3.0.
2. **Real update** (no drill). The updater exited **0**. Afterwards:
   - 1.4.0 was serving, with `writesPaused` false and the pause file removed;
   - the database was at `AddOrderNursingSchedule`;
   - the earlier records survived;
   - saving worked.

**Found and fixed on the way (pre-existing).** The rollback ran
`Remove-Item $server -ErrorAction SilentlyContinue` and then
`Move-Item server.prev server`. If the failed build's folder could not be
fully deleted, the move **nested** the old build inside it
(`server\server.prev`), and the rollback carried on as if it had worked. The
first rehearsal run reproduced exactly that. The updater now retries the
delete, and if the folder will not go, it stops on the manual-recovery path
with the old build still at `server.prev`.

**Not covered here.** The Windows Service Control Manager and the Inno wizard
were not exercised. Release gate (b) asks for the same drill on a real install;
the steps are in `installer/README.md` item 17.

To reproduce, run `stage.ps1` and then `drill.ps1` under Windows PowerShell
5.1. They need PostgreSQL on 127.0.0.1:55432 with a role `aurora` that has
CREATEDB, and both scripts assume the checkout at `E:\ICU\aurora-icu-his`.
