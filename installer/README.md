# Aurora ICU — hospital installer (native Windows, no Docker)

The **production** installer for a hospital: a single `AuroraSetup.exe` that a
hospital's IT double-clicks — next, next, finish — and ends with Aurora
**installed and running 24/7 as Windows services**, no Docker, no PowerShell,
no internet. This implements Option B of
[`../HOSPITAL_INSTALLER_RUNTIME_DESIGN.md`](../HOSPITAL_INSTALLER_RUNTIME_DESIGN.md).

> Docker (`../appliance/`) remains the **developer / validator testbed only**,
> exactly as the appliance README always planned. This folder is the real
> hospital path.

## What's here

| File | Role |
|---|---|
| `aurora.iss` | the Inno Setup wizard (UI + file layout + invokes provisioning + show-once key) |
| `aurora-provision.ps1` | the Docker-free provisioning engine (DB, services, config, backup, firewall) |
| `aurora-backup.ps1` | the **native** nightly backup (runs the `.exe` directly — the Docker-free sibling of `../appliance/backup.ps1`) |
| `aurora-ai-service.ps1` | shared AI helpers (`Register-AuroraAI` + the surgical `aurora.env` edits) — dot-sourced by provisioning, enable-AI **and** the on-boot auto-wire |
| `aurora-autowire.ps1` | **on-boot AI self-wiring** — the "just works" path: AuroraServer runs it every boot; adds/removes the AI to match the hardware, no command typed (see below) |
| `aurora-enable-ai.ps1` | the **manual** escape hatch to turn the AI on after a GPU is added later — data-safe, one command (now redundant on a normal install; the auto-wire does it) |
| `aurora-update.ps1` | the **app-only updater** engine — verify → version-skew guard → born-verified DB restore point → swap `server\` (carry `aurora.env`) → verify the new build serves → **roll back on any failure** (see below) |
| `aurora-update.iss` | the small self-extracting **`AuroraUpdate-<ver>-PROTECTED.exe`** wrapper (transport + progress UI); shipping build by `build-protected.ps1 -UpdateOnly` (same company password as the installer); plain `build.ps1 -UpdateOnly` yields the `-UNPROTECTED` smoke-test variant |
| `build.ps1` | builds the payload (React + self-contained server + private Postgres + model + llama-server) and compiles the installer |
| `build-all.ps1` | **one-shot** wrapper — optionally `winget`-installs the toolchain, preflight-checks, runs `build.ps1`, and reports the finished `.exe` + size |
| `BUILD_WINDOWS.md` | **step-by-step build guide** for a Windows laptop (written for someone who has never compiled an installer) |

The **native AI** (PR C): when the target machine has an NVIDIA GPU and the AI payload shipped, provisioning registers a native **AuroraAI** Windows service — `llama.cpp` **`llama-server`** (CUDA) run under **NSSM** (a thin service host, since llama-server is a console exe). It is Automatic + SCM-recovery like the other services, **bound to `127.0.0.1` only** (only AuroraServer calls it; it is never on the LAN and the firewall never opens its port), and **AuroraServer does not depend on it** — the HIS runs with or without the AI (the AI screen stays honest until the model loads). The concurrency guardrails (design §5.4) are `--parallel 4` + `--ctx-size 16384` by default, **env/param-tunable** (see `llama-bench` below).

### The AI just works when a GPU is fitted (`aurora-autowire.ps1`, on every boot)

A site can install with **no GPU** (AI stays off) and fit an NVIDIA GPU months later. **They fit the card, power the server on, and the AI just works — no command, no script, nothing typed.** On **every** boot AuroraServer runs `aurora-autowire.ps1` (native Windows service only — a no-op on Docker/Render/dev/CI): it probes for an NVIDIA GPU **and** the on-disk AI payload and reconciles the `AuroraAI` service + `aurora.env` to match the hardware — **ENABLE** when a GPU appears (register the service, flip `none→openai`, drop the stale reason), **DISABLE** honestly when a GPU is removed (stop the service, flip back to `none` with an honest reason), **NO-OP** when the state already matches. It reuses the same `Register-AuroraAI` / `Update-AiEnvLines` / `Set-AiDisabledEnvLines` helpers as the manual path, and the change is applied to the *same* boot (the hook runs before the config is read), so no restart is needed.

🔴 **It touches zero database state** (identical to enable-ai — no `initdb`, no role change, no re-seed, no secret rotation, no forced logout), and 🔴 **it fails safe**: the C# hook (`server/Core/Ai/AiAutoWire.cs`) runs the script in a **time-bounded child process wrapped in a catch-all**, and the script always `exit 0`s — *if GPU probing or service registration fails for any reason, Aurora boots normally with the AI in its previous state and an honest message.* The AI turning itself on can never stop the HIS from running.

### Turn the AI on manually (`aurora-enable-ai.ps1`) — the escape hatch

The auto-wire above makes this **redundant on a normal native install**, but the one-command path stays shipped for an operator who wants to force it (or a box whose service path is bypassed). After fitting the GPU, run once as Administrator:

```powershell
powershell -ExecutionPolicy Bypass -File "C:\Aurora\server\scripts\aurora-enable-ai.ps1"
```

It confirms a GPU + the on-disk AI payload, registers **AuroraAI**, makes a **surgical edit to `aurora.env`** (flip `AI_PROVIDER` none→openai, add the endpoint/model/timeout, drop the now-false "no GPU" message), and restarts `AuroraServer`. 🔴 **It touches zero database state** — no `initdb`, no role change, no migration of its own; **no secret is rotated and no clinician is logged out.** (If the install shipped *without* the AI payload — the ~150 MB no-AI build — it says so and stops; lay the payload down first. No data is touched either way.) The install-time "AI unavailable" message is now worded so that **adding a GPU never makes it false** — it speaks to *setup* and points at this command. While the AI is off the app shows **no AI section at all** (2026-09-06 — no "AI Assistant" entry, `/ai` redirects; Settings › System Information says "AI assistant: not on this install"); after this command the entry appears on the next page load — the server reports the change on `/healthz`, nothing in the app needs updating.

### Update the app on a hospital box later (`AuroraUpdate-<ver>-PROTECTED.exe`)

Delivering a new application build **without** re-running the 5 GB installer: a small self-extracting `AuroraUpdate-<ver>-PROTECTED.exe` (just the `server\` payload — no Postgres/model/llama). Update packages are locked with the **same company install password** as the installer (owner's ruling — the newest server binaries must not ship extractable), so the **vendor's engineer** runs it and types the password; the updater (`aurora-update.ps1`) then, in order: **verifies** the package checksums → **guards against version skew** (refuses a downgrade / same-version / DB-ahead / cross-major-without-`-AllowMajor` / non-production package, leaving the system untouched) → takes a **born-verified database backup as the restore point** → stops `AuroraServer` (Postgres + AuroraAI stay up) → moves `server\`→`server.prev\` and lays the new payload, **carrying `aurora.env` (and every secret) across verbatim** → starts and **verifies the new build is actually serving** (`/healthz` `status=ok` **and** `build == packageCommit`).

🔴 **The rollback contract (design §2.5).** EF migrations are forward-only, so the updater computes `migrationWillRun` up front. If the new build does not come up healthy: it restores `server.prev\`, and **if the update advanced the schema it also restores the pre-update database snapshot** (the new `restore` verb — DROP+CREATE the DB and `pg_restore` the snapshot, so no failed-migration object survives) — returning to *exactly* the pre-update state. If automation cannot complete the return, it prints and logs (`installer\update.log`) the exact `server.prev\` path, the verified backup filename, and the one-command manual restore. At every step a known-good binary and a born-verified backup are both on disk. `version.json` (emitted by `build.ps1`) gives the updater the version + migration-set identity it reasons about. See [`UPDATE_AND_ENABLE_AI_DESIGN.md`](./UPDATE_AND_ENABLE_AI_DESIGN.md) §1–§2.

**Skipped releases are supported (design §2.4a).** A hospital that sat out one
or more releases can go straight to the newest package within the same major —
4.2 → 4.4 in one step. Every build carries the *whole* migration set, so EF
applies each intervening migration in order in one boot, and the rollback
contract is unchanged. Two consequences the updater now handles for you:

- **The health timeout is really the migration budget** — migrations finish
  before `/healthz` answers, so a multi-release hop raises it automatically
  from 120 s to **600 s**. Pass `-HealthTimeoutSec` to override (an explicit
  value always wins); do so for a large database even on a single-release hop.
- **`aurora.env` is carried across unchanged and never gains keys**, so a key
  introduced by a release you skipped is simply absent. The updater lists any
  missing key the new build expects and **warns without refusing** — add the
  key and re-run, or let the health check catch it and roll back.

🔴 **Never squash, rename or delete a shipped EF migration while any hospital
may be behind** (see 03_DEVELOPMENT_RULES.md) — the skipper's migration history
would reference migrations the new assembly no longer contains, and nothing
detects that in advance.

```powershell
# build the SHIPPING update package (same toolchain; no -PgZip needed;
# prompts for the company install password like the full protected build)
cd installer
.\build-protected.ps1 -UpdateOnly  # → installer\Output\AuroraUpdate-1.0.0-PROTECTED.exe
# plain smoke-test variant (never ships):
.\build.ps1 -UpdateOnly            # → installer\Output\AuroraUpdate-1.0.0-UNPROTECTED.exe
```

## 🔴 Every shipping build starts by bumping `AppVer`

`#define AppVer` in **`aurora.iss`** is the single source of the version —
`build.ps1` stamps it into `server\version.json`, `build-protected.ps1` names
the artifact with it, and `aurora-update.ps1` compares it against what is
installed. **Bump it before every shipping build.** Forgetting is not a small
mistake and does not look like one: `Test-VersionSkew` refuses any package
that is not newer than the installed version, so the update runs at the
hospital, reports the server is already current, and the new code never
executes. Nothing errors.

`build-protected.ps1` therefore reads **`SHIPPED_VERSIONS.txt`** — a committed
ledger of every shipping artifact — *before* it asks for the install password
and *before* ISCC starts, and refuses to build a version that has already
shipped:

```
  REFUSED - VERSION GATE
  setup 1.0.0 HAS ALREADY SHIPPED. Every hospital already running 1.0.0 would
  REFUSE this package (aurora-update: 'not newer than installed') - the new
  code would ship and never run. Bump #define AppVer in installer\aurora.iss,
  or pass -RebuildVersion if you really are re-cutting the same release.
```

After a successful build it appends its own ledger line and prints the `git`
commands. **Commit that line** — the build cannot, and an uncommitted line is
invisible to the next clone. To deliberately re-cut a release that was
already recorded (a corrupted burn, a re-slice, or a package withdrawn because
the code inside it was defective) without a version change, pass
`-RebuildVersion -RebuildReason "<why>"`; it is allowed, and recorded.

Until 2026-08-06 a rebuild had to target the **newest** recorded release. That
rule blocked a defect fix the first time it mattered: update packages 1.1.0 and
1.2.0 were cut minutes apart from a build that could never complete an update
(PR #191) and neither reached a hospital, but only 1.2.0 could be re-cut - so
the ledger's only buildable 1.1.0 was the broken one. A rebuild may now target
any recorded release of its kind. The forward-only guarantee is untouched: it
lives on the `new` branch of the ledger check, and a rebuild introduces no
version.

The `installer-powershell` CI job validates the ledger, runs the gate's unit
tests on Windows PowerShell 5.1, and runs `build-protected.ps1` itself at an
already-shipped version to prove the refusal fires. `build.ps1` /
`build-all.ps1` produce `-UNPROTECTED` smoke artifacts that never ship and are
deliberately not gated.

### Before a shipping build: verify the commit on the build machine

Since 2026-12-01 GitHub Actions does not run for this repository (the account
is billing-locked, and the owner decided not to restore it), so the ship gate
reads its CI evidence from the build machine instead:
`verificationSource` is `local` in `scripts/ship-requirements.json`. On the
commit you are about to ship (merged to `main`, clean tree), run once:

```powershell
python scripts\verify-local.py        # about 10 minutes; needs PostgreSQL, .NET 8, Node, Git Bash, PyYAML
```

It runs `ci.yml`'s four required jobs from the YAML itself on a clean checkout
of that commit, boots the update package the run built against a real
PostgreSQL (restart and concurrent boot included), and writes one record per
content tree under `%LOCALAPPDATA%\Aurora\ship-evidence\`. `build-protected.ps1`
refuses (`LOCAL-EVIDENCE-MISSING`) until that record exists and is green. The
one step it may leave out, and why, is listed in `localExcludedSteps`; the
gate prints it on every build. Set `verificationSource` back to `github` when
Actions runs again.

## Build the installer (on a build machine — SDK/Node/Inno/internet)

The **build** machine needs the .NET 8 SDK, Node, [Inno Setup 6](https://jrsoftware.org/isinfo.php), and internet. The **hospital** machine needs none of it — including the one runtime the bundled PostgreSQL binaries depend on, the **Microsoft Visual C++ runtime**, which is *not* part of Windows: the installer **carries it** (`vc_redist.x64.exe`, staged by `build.ps1` step 3b, Microsoft-signed) and installs it silently on the hospital machine before the database is set up, so a freshly imaged PC works next-next-finish. *(Until 2026-09-05 this was an undeclared prerequisite: a clean laptop failed at "Setting up Aurora" with `initdb failed (-1073741515)` = `STATUS_DLL_NOT_FOUND`.)*

> **New to this?** [`BUILD_WINDOWS.md`](./BUILD_WINDOWS.md) is a full step-by-step walkthrough, and **`build-all.ps1`** does the whole thing in one command (it can even install the toolchain via `winget`). The raw `build.ps1` steps below are the reference.

```powershell
# 1. a PostgreSQL 16 "binaries only" zip for Windows x64 from
#    https://www.enterprisedb.com/download-postgresql-binaries
# 1b. (automatic) Microsoft's vc_redist.x64.exe — the Visual C++ runtime those
#    binaries need. Omit -VcRedist and build.ps1 downloads it from
#    https://aka.ms/vs/17/release/vc_redist.x64.exe; pass -VcRedist <path> for an
#    offline build machine. Either way it is verified (Authenticode, signed by
#    Microsoft) and REQUIRED — the build refuses to produce an installer without it.
# 2. (for the AI) a folder with the .gguf model file(s) — Qwen2.5-7B-Instruct
#    Q4_K_M, the same sha256-pinned release the appliance uses
# 3. (for the AI) a folder with the Windows llama-server build (CUDA):
#    llama-server.exe + its CUDA DLLs, built from the pinned llama.cpp commit
#    (see appliance/llama/Dockerfile for the commit + cmake flags), PLUS
#    nssm.exe (https://nssm.cc) — the service host for the console exe.
#    Include llama-bench.exe from the same build for the §5.6 GPU measurement.
cd installer
.\build.ps1 -PgZip C:\downloads\postgresql-16.x-windows-x64-binaries.zip `
            -ModelDir C:\aurora-ai\model -LlamaDir C:\aurora-ai\llama
# → installer\Output\AuroraSetup-1.0.0-UNPROTECTED.exe  (plain build: smoke tests only)
# (omit -ModelDir/-LlamaDir to build an installer that ships with the AI DISABLED —
#  and, since 2026-09-06, with NO AI section in the app: no "AI Assistant" nav entry,
#  /ai redirects to the dashboard, Settings says "AI assistant: not on this install")
# EVERY hospital installer is the ICU EDITION (2026-09-06): provisioning writes
#  AURORA_EDITION=icu, and the app shows no Reception, no Awaiting Bed and none of the
#  four reception vocabularies in Configuration (Wards stays — the bed registry needs
#  it). To turn the ward screens on later: set AURORA_EDITION=full in C:\Aurora\aurora.env
#  and restart the AuroraServer service — no update, no reinstall.
# SHIPPING builds use build-protected.ps1 instead — same inputs, plus the company
# install password typed at a masked prompt → AuroraSetup-1.0.0-PROTECTED.exe.
# The password is held by the vendor's engineer alone and typed on site at every
# install; hospitals never receive it. See BUILD_WINDOWS.md.
```

## The deployment (performed by the vendor's engineer, on site)

Hospitals do not install Aurora themselves: the shipping installer is
password-locked and the **install password is held by the vendor's engineer
alone**, typed in person at every install (see `BUILD_WINDOWS.md`). The
wizard flow itself is unchanged:

1. The engineer copies the installer **folder** — `AuroraSetup-<ver>-PROTECTED.exe`
   **plus its numbered `.bin` slices**, which must stay together — to the **one
   server**, double-clicks the `.exe`, and enters the install password. (The
   AI-enabled build is ~5.5 GB, past Inno's ~4.2 GB single-file ceiling, so it
   ships sliced; the `.exe` on its own will not install.)
2. Wizard: install/data locations → **access address** (the server's LAN address + port — the address box is **pre-filled** from this machine's network interface; the port defaults to **8080**, or enter **80** so staff can omit it) → **admin password** → **formulary** (starter/empty). Timezone + GPU are auto-detected.
3. Click Install. The installer first installs the **Microsoft Visual C++ runtime** if this machine lacks it (silently, from the copy it carries — the database binaries need it and a freshly imaged PC does not have it; skipped when already present), then initialises the private database, registers the **AuroraPostgres** and **AuroraServer** Windows services (Automatic start, SCM auto-restart, Aurora depends-on Postgres), seeds catalogues + the bootstrap admin, shows the **backup key once** (record it in three places), registers the **nightly backup**, and opens the firewall. **When the machine has an NVIDIA GPU** (and the AI payload shipped), it also registers the **AuroraAI** service (llama-server, `127.0.0.1` only) — otherwise the AI screen honestly says "no GPU on this server" and everything else runs unchanged.
4. Finish. The final screen shows the **real, working access URL** (derived from the server's live interface + the port it actually bound — not just what was typed), and drops a **desktop shortcut ("Aurora ICU")** plus an **`ACCESS.txt`** in the install folder so nobody has to retype it. From then on, every clinician opens that URL in a browser. Nobody launches anything; it starts on every boot.

## Networking: reachability, DHCP, and the port

Three things decide whether every device can reach the one server. All are handled next-next-finish; the notes matter for a clean rollout.

- **Firewall covers ALL profiles (incl. Public).** Provisioning opens the `Aurora ICU` inbound rule with `-Profile Any`. A Domain/Private-only rule is the classic silent failure on hospital Wi-Fi that Windows tags *Public* — the server works on `localhost`, both services show RUNNING, and every other device gets "site can't be reached." Opening all profiles removes that trap with no `Set-NetFirewallRule` by hand. The rule is remove-then-recreated on every (re-)provision, so an older narrow rule is corrected automatically.
- **DHCP will move the address — get a static IP.** The finish screen (and `provision.log`) **warn when the server's address is DHCP-assigned**, because a DHCP lease **changes on reboot** and breaks every saved bookmark and the desktop shortcut. Before rollout, ask hospital IT for a **static IP** or a **DHCP reservation** for this one machine. This is the single most common "it worked yesterday" failure.
- **The port — 8080 by default, or 80.** The wizard defaults to **8080** and pre-fills the address, and the finish screen always shows the correct URL *including the port*, so no clinician has to guess it. If you prefer staff to type just `http://<server>` with **no port**, enter **80** in the wizard — provisioning binds 80 and writes the URL without `:80`.

  **Port 80 vs 8080 — the tradeoff:**
  - **80 (pro):** shortest possible URL, no port to mistype, matches what non-technical staff expect. **(con):** port 80 is often already taken on a Windows box (IIS / the *World Wide Web Publishing Service* / another web app); if it's occupied the bind fails and the install is unreachable — a *worse* failure than a nonstandard port. Some hospital security baselines also reserve 80.
  - **8080 (pro):** almost never contended, so the install "just works"; the correct URL is shown/short­cut anyway. **(con):** staff must include `:8080`.
  - **Recommendation:** keep **8080** unless the hospital's IT has confirmed port 80 is free on the server and prefers it — then choose 80 at install time. Either way the operator never types the URL to *use* it (shortcut + `ACCESS.txt`), so the port is a one-time install decision, not a daily burden.

## ✅ Tested (in CI / the Linux sandbox) vs 🔎 code-reviewed-only

Because Windows services, the SCM, `initdb`-for-Windows, and Inno Setup **cannot run in the Linux CI/sandbox**, the split is explicit — this is what to verify on the second (Windows) machine.

**✅ Already verified (Linux):**
- The **self-contained `win-x64` publish** produces a standalone `AuroraIcu.Api.exe` (PE32+) with the CLR bundled (no .NET install needed) and the SPA in `wwwroot`.
- **Config parity** (PR A): the server reads `aurora.env` for everything (PORT/APP_ENV/DATABASE_URL/BACKUP_DIR…); the real env wins; a missing file is a no-op; the backup CLI reads it too.
- The **backup engine** (`AuroraIcu.Api.exe backup`) produces a real born-restore-verified AES-256-GCM backup (proven against Postgres in the #164 verification) — `aurora-backup.ps1` calls exactly that.
- **All PowerShell scripts parse syntax-clean.** `aurora-provision.ps1` (now dot-sourcing the shared helper), `aurora-backup.ps1`, `build.ps1`, `build-all.ps1`, and the three AI scripts (`aurora-ai-service.ps1`, `aurora-enable-ai.ps1`, `aurora-autowire.ps1`) were run through the PowerShell engine's own parser (`System.Management.Automation.Language.Parser.ParseFile`) — **zero syntax errors**. Syntax gate only: it does **not** validate the Windows-only cmdlets or behavior (those stay below). `aurora.iss` is not machine-checkable off Windows (no Linux Inno compiler) — code-reviewed.
- 🔴 **The app-only updater's data-safety core was EXECUTED against REAL Postgres.** The new `restore` verb (the rollback's DB-restore, the correctness crux) was run end-to-end against a live PostgreSQL 16 with the `aurora` role as **CREATEDB-but-NOT-superuser** (exactly the native install after the provision grant): a born-verified backup taken, the live DB then wiped and corrupted (a catalogue emptied, a planted "failed-migration" orphan table added), then `restore <backup> --yes` → the live DB returned to **exactly** the snapshot — **28 tables + `__EFMigrationsHistory` restored with matching counts AND per-table content digests**, the emptied catalogue's rows all back, and the orphan table **gone** (proving DROP+CREATE, not `--clean`, so no migration-replay hazard). The same run proved the **backup born-verify works as a CREATEDB-only role** (the latent native-backup bug, repaired). Separately, the updater's **version-skew guard** (`Compare-SemVer` + `Test-VersionSkew`) was executed in a real PowerShell runspace — **19/19**: numeric semver ordering, and refusals for downgrade / same-version / DB-ahead / cross-major (allowed only with `-AllowMajor`) / non-production.
- 🔴 **The on-boot auto-wire's DISABLE and NO-OP paths were EXECUTED, not just reviewed.** `aurora-autowire.ps1` was run through a real PowerShell runspace (`Microsoft.PowerShell.SDK`) against temp installs — **22/22 assertions passed**: the pure `Set-AiDisabledEnvLines` preserved `JWT_SECRET`/`DATABASE_URL`/`ADMIN_BOOTSTRAP_PASSWORD`/`BACKUP_KEY_FILE`/comment/`TZ` byte-for-byte while flipping to `AI_PROVIDER=none` + an honest reason; the **DISABLE** decision (GPU absent on Linux, `aurora.env` says `openai`) really rewrote `aurora.env` to `none` — secrets intact — and emitted `AUTOWIRE-ENV: AI_PROVIDER=none` + the honest reason and **no** endpoint/model; the **NO-OP** decision (already off) emitted **zero** lines and left `aurora.env` untouched. This proves the degrade-honestly path and the data-safe edit. The **ENABLE** path (live GPU + real service registration) stays Windows-only — verified by code review, on the checklist below. `server/Core/Ai/AiAutoWire.cs` compiles into the server and is inert off Windows (`OperatingSystem.IsWindows()` + `IsWindowsService()` gate).
- 🔴 **The surgical `aurora.env` edit was EXECUTED, not just reviewed.** `Update-AiEnvLines` (the data-safe core of enable-AI) was run against a sample `aurora.env` through a real PowerShell runspace (`Microsoft.PowerShell.SDK`): **11/11 assertions passed** — `JWT_SECRET`, `DATABASE_URL`, `ADMIN_BOOTSTRAP_PASSWORD`, `BACKUP_KEY_FILE`, the comment and `TZ` all preserved byte-for-byte; `AI_PROVIDER` flipped none→openai; endpoint/model/timeout added; the stale `AI_UNAVAILABLE_REASON` removed. This proves enabling the AI later cannot disturb a secret or any other config line.
- **The AI client changes type-check + build** (PR C): the queued/waiting UI text and the single-in-flight guard are TypeScript-clean (`tsc --noEmit`) and no server C# changed — the AI adapter was already provider-agnostic, so the native `llama-server` only swaps the endpoint/launcher.
- 🔴 **The updater's EXIT CODES were EXECUTED as real processes, not reviewed.** `installer\test-update-exitcodes.ps1` (**28/28**) spawns child processes, dot-sources the **real** `Fail` / `FailBetweenStates` / `FailRolledBack` definitions and asserts the **real** process exit code — including the shape that actually ships, `FailRolledBack` called from **inside** the rollback `try{}` whose `catch{}` prints the CRITICAL between-states message. It also asserts the `.iss` ↔ `.ps1` argument contract (`-FallbackInstallDir` present, `-InstallDir` absent, log-path relay wired), because the install-dir defect lived in the gap *between* two files that each read correctly alone. **Teeth measured, not claimed:** against the pre-fix code the suite fails, and with only the `-ErrorAction Continue` fix reverted it reports `expected 2, got 1` and `expected 3, got 99` — the second being the catch firing, i.e. a *successful* rollback reported as a catastrophe. Stated limit: codes 2 and 3 cannot be reached **end-to-end** without a live `AuroraServer`, a real Postgres and a half-applied swap, so the helpers are proven and their call sites stay engineer-proven (checklist items 16/17 below).

- 🔴 **The updater's HAPPY path had never run, and did not work (found 2026-08-06, first field run past package verification).** `aurora-update.ps1` formatted psql's stderr with an inline `((Get-Content -Raw $headErr) -replace '\s+',' ').Trim()`. A **successful** psql writes nothing to stderr, so `2>$headErr` leaves a **zero-byte** file, `Get-Content -Raw` emits **no objects**, and `-replace` on that returns an empty `System.Object[]` with no `.Trim()` — terminating under `EAP=Stop`. **No update could ever have completed on any machine.** Fixed with a pure `ConvertTo-SingleLine` (the `[string]` cast is the fix); the same class was killed in `aurora-autowire.ps1` (no `AI_PROVIDER` line) and `build.ps1` (a silent empty commit yields a package whose `/healthz` says `dev`, so its health check can never pass — `-UpdateOnly` now refuses to build one). **Stated limit on the test, because it matters:** the hazard is `AutomationNull`, which PowerShell converts to a plain `$null` at parameter-binding time, so a unit test that *calls* the helper **cannot** reproduce it and stays green with the fix reverted (verified). The teeth are therefore a **static lint** over every shipping `installer\*.ps1`, pinned non-vacuous against the two real historical lines, plus a child-process proof that the inline form throws. Reinstating both defects fails the suite with 2 named offenders.

- 🔴 **Every wizard-facing message is now derived from the exit code.** A version-skew refusal used to exit **0**, which `aurora-update.iss` maps to an empty branch — so a downgrade, or a re-run of an already-installed package, ended on *"The Aurora update has been applied."* It now exits 1. `Start-Service` and `Stop-Service` were outside any `try`, so a new build that would not start died with PowerShell's exit 1 (*"Aurora is exactly as it was"*) **after** the swap, with the service down; the start path now falls through to the health loop and the honest rollback. The finished page asserted success unconditionally on every path and cited a log path that does not exist on an installed machine; it now branches on the code, with an explicit "the updater never ran" state (Pascal zero-initialises, and 0 was the success code). Four static gates in `test-update-exitcodes.ps1` hold this contract.

**🔎 Code-reviewed only — VERIFY ON THE WINDOWS MACHINE (your second-laptop run):**
1. **The wizard** runs and collects the five decisions (double-click → next → finish).
2. **`initdb` + AuroraPostgres service** comes up; the aurora DB/role are created.
3. **AuroraServer service** starts, migrates + seeds (catalogues + bootstrap admin, zero patients), and serves the SPA + API on the access URL.
4. 🔴 **Auto-start before login:** reboot the server and, **without logging in**, open the access URL from another device — Aurora answers. (This is the whole point of Option B and cannot be tested off-Windows.)
5. 🔴 **Auto-restart on crash:** `sc.exe stop AuroraServer` / kill the process → the SCM restarts it within seconds.
6. **Backup-key ceremony:** the key is shown once; the relay file is deleted; the server keeps its ACL-locked copy.
7. **Nightly backup task** is registered (`schtasks /Query /TN AuroraBackup`) and `aurora-backup.ps1` produces a real backup when run.
8. 🔴 **Firewall reachable from another device on a PUBLIC network.** The rule is opened for **all profiles (Domain, Private, AND Public)** — Windows readily classifies an unidentified hospital Wi-Fi/LAN as *Public*, and a Public-excluded rule silently strands the install (localhost works, both services RUNNING, yet every tablet gets "site can't be reached"). **Verify:** on a machine whose network shows **Public**, after a next-next-finish install, open the access URL **from a second device** with **no manual command** — Aurora answers. `127.0.0.1:5432` (Postgres) stays **not** exposed.
9. **Backup restore** (the acceptance test) still works from this native install — fold it into your restore drill.
10. 🔴 **AuroraAI (the AI service) comes up on the GPU box:** `llama-server` loads the model under NSSM; `curl http://127.0.0.1:8081/health` returns OK; the AI screen answers a real question (grounded query + the labeled interpretation). Auto-starts before login and restarts on crash like the others (`sc.exe stop AuroraAI` → SCM/NSSM restarts it).
11. **Concurrency (`--parallel`)** — fire several AI questions at once (a few browser tabs): they **queue and all answer**, none fail. This is the §5.4 guardrail; `llama-bench` (below) measures the real curve.
12. **GPU absent → honest, not broken:** on a box with no NVIDIA GPU, no AuroraAI service is registered, `aurora.env` has `AI_PROVIDER=none` + the actionable *"AI is turned off on this install — no GPU was detected at setup. Add an NVIDIA GPU and run aurora-enable-ai to turn it on."*, and the AI screen says exactly that while every other screen runs.
13. **AuroraAI is `127.0.0.1`-only** (not reachable from another LAN device — only AuroraServer calls it), and **uninstall removes it** (`sc.exe query AuroraAI` → gone).
14. **Enable-AI-later** (`aurora-enable-ai.ps1`): on a box that installed with no GPU, fit an NVIDIA GPU, run the script → **AuroraAI registers, `aurora.env` flips to `openai` (secrets untouched, no re-login), the AI screen answers.** Confirm patient data is undisturbed (it is — the script makes no DB call; the pure `aurora.env` edit is already execution-proven above).
15. 🔴 **On-boot auto-wire — the "just works" ENABLE path** (`aurora-autowire.ps1`, driven by `AiAutoWire.cs`): on a box that installed with no GPU (AI off), **fit an NVIDIA GPU + driver and simply reboot — no command.** On boot, AuroraServer should register `AuroraAI`, flip `aurora.env` to `openai`, clear the stale reason, and the AI screen answers **that same boot** (no second restart). Confirm the reverse: **remove the GPU and reboot** → the AI turns itself off with the honest "GPU is no longer detected" reason and every other screen still runs. Confirm patient data is undisturbed (no DB call; the DISABLE/NO-OP edits are execution-proven above, ENABLE reuses the same proven `Update-AiEnvLines`). And confirm fail-safe: with a **deliberately broken** GPU probe or a missing `llama\`/`model\` payload, the server still boots normally with the AI off — never a blocked HIS. Check `{DataDir}\autowire.log` for the boot's decision line.
16. **App-only update — the happy path** (`AuroraUpdate-<ver>-PROTECTED.exe`): build a `1.1.0` update package (`build-protected.ps1 -UpdateOnly`), double-click it on a `1.0.0` box — it must **demand the company install password before anything else** → progress window → **`AuroraServer` stops, `server\`→`server.prev\`, new payload laid down, `aurora.env` carried across unchanged, service restarts, `/healthz` reports the new `build` commit.** Confirm the database, model, Postgres, backup key, AI service and **every secret in `aurora.env`** are untouched, and **no clinician is logged out**. Confirm the version-skew guard by trying to apply the same-or-older package → it refuses and changes nothing.
16b. 🔴 **The updater has NEVER been executed on Windows** — no run against a real
   install exists in the record, which is exactly how a PowerShell 7 ternary
   (a parse error under the 5.1 engine `powershell.exe` provides) sat in
   `aurora-update.ps1` undetected, making every hospital update impossible. CI
   now parses every installer script under real 5.1 and runs the guard's unit
   tests there, but **parsing is not running**: items 16 and 17 remain the first
   true end-to-end proof. Add a **skipped-release drill** to them — apply a
   `1.2.0` package to a `1.0.0` box and confirm the log reports
   `SKIPPED RELEASES`, the health timeout is auto-raised to 600 s, both
   releases' migrations apply in one boot, and the config-key check lists any
   missing `aurora.env` key without refusing the update.

   **SUPERSEDED 2026-08-06 — the drill was RUN, and it passed.** Three hops on
   two machines, all applied, zero rollbacks: `1.0.0 -> 1.1.0 -> 1.2.0` on
   machine A (`D:\auroa\Aurora`) and the skip `1.0.0 -> 1.2.0` on machine B
   (`E:\Aurora`). Every claim above was checked against the RUNNING process,
   not a file beside it: `/healthz build` became exactly the package commit on
   each hop (`e00f3c2f...` -> `ecac7ef3...` -> `d2fade81...`). Only the skip hop
   logged `SKIPPED RELEASES` and raised the health timeout `120s -> 600s`; the
   two adjacent hops correctly did not, and machine B's DB head went
   `AddAttachments` straight to `SkipDrillB` in one boot. All 10 required
   `aurora.env` keys were present on both machines, so the config-drift WARNING
   path is still unexercised - stated, not glossed. The wizard passed
   `-FallbackInstallDir C:\Aurora` every time and the script resolved the real
   directory from the `AuroraServer` service on all three installs.

   **HOW AN OPERATOR CHECKS WHAT IS INSTALLED.** Not Task Manager, and not the
   exe's file properties before 2026-08-06: the build passed no version, so
   .NET stamped its default `1.0.0.0` into every build of every release. An
   owner who checked there after a successful `1.2.0` update read "1.0.0" and
   reasonably concluded the update had failed. Fixed by stamping
   `-p:Version`, but the authoritative answer is and always was the running
   process:

       (Invoke-RestMethod 'http://127.0.0.1:8080/healthz').build   # the COMMIT that is serving
       Get-Content '<install dir>\server\version.json'            # the version that was laid down

   If those two disagree, the files were replaced but the old process is still
   serving - which is precisely what the updater's health check exists to catch.
17. 🔴 **App-only update — the ROLLBACK drill** (the go-live-critical one): apply an update package **rigged to fail its health check** (e.g. a deliberately broken build). Confirm the updater **restores `server.prev\`**, and — for a package that carried a migration — **restores the pre-update database snapshot via the `restore` verb** (proven against Postgres above), returning to exactly `1.0.0` with the pre-update data, service healthy. Then confirm the manual-recovery path: read `installer\update.log`; it must name the `server.prev\` path, the verified backup filename, and the exact one-command restore. This is the whole promise of the updater — **there is always a proven way back.**

    *[Addition, 2026-12-01 — release gate (b), and how to rig it without a broken
    build.]* `aurora-update.ps1 -DrillFailHealth` runs the REAL update with the
    REAL package and then rolls it back on purpose. It is supervised only: the
    wizard never passes it, and CI fails if it ever does. Do it on a TEST machine,
    never the hospital server:
    1. Install the hospital's current setup (1.3.0). Sign in, admit a test
       patient, and document a MAR dose, a nursing-order completion and an I&O
       entry. Write down what you recorded.
    2. On the build machine, at the release commit, run
       `installer\build.ps1 -UpdateOnly -SkipCompile`. This stages
       `installer\payload\`, which holds `server\`, `SHA256SUMS` and
       `aurora-update.ps1`. Copy that folder to the test machine.
    3. In an Administrator PowerShell, run
       `powershell -ExecutionPolicy Bypass -File <payload>\aurora-update.ps1 -PackageDir <payload> -DrillFailHealth -DrillHoldSec 120`.
    4. When the log says `DRILL: ... Holding the validation window`, open
       Aurora and try to save something, such as an I&O entry or a dose. It must
       be refused with "Aurora is finishing an update … Nothing was saved",
       while reading still works. `http://127.0.0.1:8080/healthz` shows
       `"writesPaused":true` and the NEW build stamp.
    5. The updater then exits **3**, with `DRILL COMPLETE`. Check:
       - `/healthz` shows the OLD build and `writesPaused` false;
       - `server.prev\` is gone because it was moved back;
       - because 1.4.0 carries a migration, the log shows the pre-update database
         restored;
       - everything from step 1 is still there, unchanged;
       - nothing from step 4 exists.
    6. Then run the same package WITHOUT the switch. This is item 16's happy
       path: exit 0 and the new build serving. Confirm that saving works again
       and that step 1's records survived the migration.

### Measure the real GPU (the `llama-bench` step — design §5.6)

The `--parallel 4` / `--ctx-size 16384` defaults match the RTX 4060 + Qwen2.5-7B analysis (design §5); **confirm them on the real card** before go-live. `llama-bench` ships with the same llama.cpp build:

```powershell
# single-stream throughput (tokens/sec) on the bundled model
C:\Aurora\llama\llama-bench.exe -m C:\Aurora\model\<the-first-split>.gguf -ngl 999
```

Read the tok/s against §5.3's table. If VRAM is tight (the 4060's 8 GB is the wall), retune **without a rebuild**: re-run `aurora-provision.ps1 -AiEnabled -AiParallel 3` (or a smaller `-AiCtxSize`), or add `--cache-type-k q8_0 --cache-type-v q8_0` to the AuroraAI service (`nssm edit AuroraAI`) to halve the KV cache. The appliance mirror is `LLAMA_PARALLEL` / `LLAMA_CTX` in `appliance/.env`.

Run these alongside the backup-restore test on the second machine. Anything that fails there is a real bug to fix; everything above the line is already green.
