#!/usr/bin/env python3
"""
AURORA ICU - run ci.yml ON THIS MACHINE and record the result for the ship gate.

WHY THIS EXISTS (owner decision 2026-12-01, scripts/ship-requirements.json):
GitHub refuses to start Actions jobs on this account (a billing lock) and the
owner decided not to restore it. The protected installer's ship gate used to
read its CI evidence (invariants B and C) from GitHub only, so the product had
become unbuildable for a reason unrelated to the product. With
verificationSource = 'local' the gate reads the record this script writes.

WHAT IT DOES, IN ORDER
  1. Checks out the commit (default HEAD) into a throwaway git worktree, so
     what is tested is the COMMITTED content, never the working tree.
  2. Reads the workflow file named by ciWorkflowFile and runs every job named
     by ciRequiredJobs, step by step, from the YAML itself - nothing is copied
     by hand, so ci.yml cannot drift from what runs here. Each job starts from
     a clean checkout (git clean -ffdx), as each GitHub job does.
       - `uses:` steps (checkout, setup-node, setup-dotnet) are recorded as
         'setup-action'; the machine's own toolchain stands in, with .NET
         pinned to an 8.0 SDK through a global.json outside the checkout.
       - bash steps run in Git Bash with GitHub's flags (-eo pipefail).
         `python3` is mapped to this Python, and the postgres SERVICE
         CONTAINER is a throwaway PostgreSQL cluster on localhost:5432 that
         `docker ps` / `docker exec <id> psql|createdb` reach through a shim.
         Output from Windows tools has its CR stripped, and /tmp/ maps to a
         scratch folder that both Git Bash and Windows programs can open.
       - powershell steps run in Windows PowerShell 5.1 exactly as GitHub's
         template runs them ($ErrorActionPreference = 'stop', exit
         $LASTEXITCODE).
       - steps named in localExcludedSteps are NOT run and are recorded as
         'excluded'. Nothing else is skipped.
  3. Boots the Windows update package the installer-powershell job built
     (installer/payload/server) against a fresh PostgreSQL in production mode
     - the local form of package-appliance.yml - and checks: /healthz reports
     build == the commit, production, writes not paused; the app page is
     served; the bootstrap admin can sign in and change the password; the
     patient list answers (empty, as a production install must be); after a
     restart the changed password still works (the data is really stored);
     and two copies started at once on a fresh database both come up with no
     migration-race crash.
  4. Writes %LOCALAPPDATA%/<localEvidenceDir>/<tree>.json - one record per
     content tree - and keeps every step's log beside it.

It never pushes, never touches the installed Aurora, its services or its
data, and stops every process and cluster it started. Ports 5432, 8080 and
8091-8093 must be free.

Run (from any checkout of the repo, on the build machine):
    python scripts\\verify-local.py                 # verify HEAD
    python scripts\\verify-local.py --commit <sha>
Debugging only (writes NO record): --only frontend,server   --keep
"""
import argparse
import datetime
import glob
import json
import os
import re
import secrets
import shutil
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

try:
    import yaml
except ImportError:
    sys.exit('verify-local: PyYAML is required (python -m pip install pyyaml)')

SCHEMA = 'aurora-local-ci/1'
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
SERVICE_PORT = 5432           # ci.yml's postgres service: ports ["5432:5432"]
APP_PORTS = (8080, 8091, 8092, 8093)


def utcnow():
    return datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def say(msg):
    print(f'[verify-local] {msg}', flush=True)


def git(*args, cwd=REPO, check=True):
    r = subprocess.run(['git', *args], cwd=cwd, capture_output=True, text=True, encoding='utf-8', errors='replace')
    if check and r.returncode != 0:
        raise RuntimeError(f'git {" ".join(args)} failed: {r.stderr.strip()}')
    return r.stdout.strip()


def posix(path):
    """C:\\a b\\c -> /c/a b/c (Git Bash form)."""
    p = os.path.abspath(path).replace('\\', '/')
    if re.match(r'^[A-Za-z]:/', p):
        p = '/' + p[0].lower() + p[2:]
    return p


def mixed(path):
    """C:\\a\\b -> C:/a/b (opens in Git Bash AND in Windows programs)."""
    return os.path.abspath(path).replace('\\', '/')


def port_busy(port):
    for host in ('127.0.0.1', '::1'):
        fam = socket.AF_INET6 if ':' in host else socket.AF_INET
        try:
            with socket.socket(fam, socket.SOCK_STREAM) as s:
                s.settimeout(0.5)
                if s.connect_ex((host, port)) == 0:
                    return True
        except OSError:
            pass
    return False


def kill_listeners(ports):
    """Stop leftover Aurora servers a failed step left listening (dotnet / AuroraIcu only)."""
    out = subprocess.run(['netstat', '-ano'], capture_output=True, text=True).stdout
    pids = set()
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 5 and parts[3] == 'LISTENING':
            for p in ports:
                if parts[1].endswith(f':{p}'):
                    pids.add(parts[4])
    for pid in pids:
        img = subprocess.run(['tasklist', '/FI', f'PID eq {pid}', '/FO', 'CSV', '/NH'],
                             capture_output=True, text=True).stdout.lower()
        if 'dotnet' in img or 'auroraicu' in img:
            subprocess.run(['taskkill', '/PID', pid, '/T', '/F'], capture_output=True)


def find_bash():
    exec_path = git('--exec-path')            # <git>/mingw64/libexec/git-core
    root = os.path.normpath(os.path.join(exec_path, '..', '..', '..'))
    bash = os.path.join(root, 'bin', 'bash.exe')
    if not os.path.isfile(bash):
        raise RuntimeError(f'Git Bash not found at {bash}')
    return bash


def find_pg_bin(given):
    if given:
        cands = [given]
    else:
        cands = sorted(glob.glob(r'C:\Program Files\PostgreSQL\*\bin'),
                       key=lambda p: [int(x) if x.isdigit() else 0 for x in re.split(r'[\\.]', p)])
        cands.reverse()
    for c in cands:
        if os.path.isfile(os.path.join(c, 'initdb.exe')) and os.path.isfile(os.path.join(c, 'pg_ctl.exe')):
            return c
    raise RuntimeError('no PostgreSQL bin folder with initdb.exe/pg_ctl.exe found - pass --pg-bin '
                       '(a PostgreSQL install of your own; never the installed Aurora\'s)')


def dotnet8_sdk():
    out = subprocess.run(['dotnet', '--list-sdks'], capture_output=True, text=True).stdout
    vers = [l.split()[0] for l in out.splitlines() if l.startswith('8.0.')]
    return sorted(vers, key=lambda v: [int(x) for x in v.split('.')])[-1] if vers else None


def tool_version(cmd):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
        return (r.stdout or r.stderr).strip().splitlines()[0]
    except Exception as e:  # noqa: BLE001 - recorded, never fatal
        return f'unavailable ({e})'


class Cluster:
    """A throwaway PostgreSQL cluster standing in for ci.yml's service container."""

    def __init__(self, pg_bin, root, name):
        self.pg_bin = pg_bin
        self.data = os.path.join(root, f'pg-{name}')
        self.log = os.path.join(root, f'pg-{name}.log')
        self.running = False

    def exe(self, tool):
        return os.path.join(self.pg_bin, tool + '.exe')

    def start(self, dbname='aurora'):
        if port_busy(SERVICE_PORT):
            raise RuntimeError(f'port {SERVICE_PORT} is in use - ci.yml\'s postgres service needs it')
        shutil.rmtree(self.data, ignore_errors=True)
        with open(self.log, 'ab') as lf:
            subprocess.run([self.exe('initdb'), '-D', self.data, '-U', 'aurora', '--auth=trust',
                            '-E', 'UTF8', '--no-locale'], stdout=lf, stderr=subprocess.STDOUT, check=True)
            subprocess.run([self.exe('pg_ctl'), '-D', self.data, '-l', self.log + '.server', '-w',
                            '-o', f'-p {SERVICE_PORT} -c listen_addresses=localhost', 'start'],
                           stdout=lf, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, check=True)
        self.running = True
        self.createdb(dbname)

    def createdb(self, name):
        subprocess.run([self.exe('createdb'), '-w', '-h', 'localhost', '-p', str(SERVICE_PORT),
                        '-U', 'aurora', name], check=True, capture_output=True)

    def scalar(self, db, sql):
        r = subprocess.run([self.exe('psql'), '-w', '-h', 'localhost', '-p', str(SERVICE_PORT), '-U', 'aurora',
                            '-d', db, '-tAc', sql], capture_output=True, text=True)
        return r.stdout.strip() if r.returncode == 0 else f'ERROR {r.stderr.strip()}'

    def stop(self):
        if self.running:
            with open(self.log, 'ab') as lf:
                subprocess.run([self.exe('pg_ctl'), '-D', self.data, '-m', 'fast', '-w', 'stop'],
                               stdout=lf, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
            self.running = False
        shutil.rmtree(self.data, ignore_errors=True)


BASH_PRELUDE = r'''
# ---- verify-local shims (scripts/verify-local.py) ----
# python3: the Python running verify-local itself (VERIFY_LOCAL_PYTHON), not
# whatever `python` is on PATH - on Windows that can be the Microsoft Store
# placeholder, which prints "Python was not found" and fails the step (seen
# 2026-12-11 when the runner was started with the `py` launcher). Windows
# text-mode output loses its CR. The exit status is Python's own (PIPESTATUS),
# with or without pipefail.
python3() { "$VERIFY_LOCAL_PYTHON" "$@" | tr -d '\r'; return "${PIPESTATUS[0]}"; }
export -f python3
# docker: ci.yml reaches its postgres SERVICE CONTAINER only through
# `docker ps` (to find it) and `docker exec <id> psql|createdb ...`.
# Here the "container" is the throwaway cluster on localhost:5432.
docker() {
  case "$1" in
    ps)
      shift; local fmt=""
      while [ $# -gt 0 ]; do case "$1" in --format) fmt="$2"; shift 2;; *) shift;; esac; done
      case "$fmt" in *Image*) echo "verify-local-pg postgres:local";; *) echo "verify-local-pg";; esac ;;
    exec)
      shift; local envs=()
      while [ "$1" = "-e" ]; do envs+=("$2"); shift 2; done
      shift
      local tool="$1"; shift
      env "${envs[@]}" "$VERIFY_LOCAL_PG_BIN/$tool" -h localhost -p 5432 "$@" | tr -d '\r'
      return "${PIPESTATUS[0]}" ;;
    *) echo "verify-local: 'docker $1' has no local stand-in" >&2; return 127 ;;
  esac
}
export -f docker
# ---- the step, verbatim from the workflow file (only /tmp/ remapped) ----
'''


def run_step(ctx, job_name, idx, step, shell, env, explicit_shell):
    text = step['run']
    step_dir = os.path.join(ctx['work'], 'steps')
    os.makedirs(step_dir, exist_ok=True)
    log_path = os.path.join(ctx['logs'], f'{job_name}-{idx:02d}.log')
    if shell == 'bash':
        body = BASH_PRELUDE + text.replace('/tmp/', ctx['tmp_mixed'] + '/') + '\n'
        path = os.path.join(step_dir, f'{job_name}-{idx:02d}.sh')
        with open(path, 'w', encoding='utf-8', newline='\n') as f:
            f.write(body)
        # GitHub's own templates: an UNSPECIFIED shell on Linux is `bash -e {0}`;
        # `shell: bash` written out is `bash --noprofile --norc -eo pipefail {0}`.
        if explicit_shell:
            cmd = [ctx['bash'], '--noprofile', '--norc', '-eo', 'pipefail', mixed(path)]
        else:
            cmd = [ctx['bash'], '-e', mixed(path)]
    elif shell == 'powershell':
        body = ("$ErrorActionPreference = 'stop'\r\n" + text.replace('\r\n', '\n').replace('\n', '\r\n') +
                "\r\nif ((Test-Path -LiteralPath variable:\\LASTEXITCODE)) { exit $LASTEXITCODE }\r\n")
        path = os.path.join(step_dir, f'{job_name}-{idx:02d}.ps1')
        with open(path, 'w', encoding='utf-8-sig', newline='') as f:
            f.write(body)
        cmd = ['powershell', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
               '-Command', f". '{path}'"]
    else:
        raise RuntimeError(f'shell "{shell}" has no local runner (job {job_name}, step {idx})')
    started = time.time()
    with open(log_path, 'wb') as lf:
        lf.write(f'# {job_name} / {step.get("name") or text.splitlines()[0]}\n# shell: {shell}\n\n'.encode())
        lf.flush()
        try:
            rc = subprocess.run(cmd, cwd=ctx['src'], env=env, stdout=lf, stderr=subprocess.STDOUT,
                                stdin=subprocess.DEVNULL, timeout=ctx['job_deadline'] - time.time()).returncode
        except subprocess.TimeoutExpired:
            rc = 'timeout'
    return rc, round(time.time() - started, 1), log_path


def step_name(step):
    if step.get('name'):
        return step['name']
    if step.get('uses'):
        return step['uses']
    return step['run'].strip().splitlines()[0]


def clean_checkout(ctx):
    git('checkout', '-f', '--detach', ctx['commit'], cwd=ctx['src'])
    git('clean', '-ffdx', '-q', cwd=ctx['src'])


def run_job(ctx, wf, job_name, excluded):
    job = wf['jobs'][job_name]
    say(f'job {job_name}: {len(job["steps"])} steps')
    clean_checkout(ctx)
    default_shell = 'powershell' if 'windows' in str(job.get('runs-on', '')) else 'bash'
    job_shell = ((job.get('defaults') or {}).get('run') or {}).get('shell')
    budget_min = int(job.get('timeout-minutes', 360))
    ctx['job_deadline'] = time.time() + budget_min * 60
    cluster = None
    if 'postgres' in (job.get('services') or {}):
        cluster = Cluster(ctx['pg_bin'], ctx['work'], job_name)
        cluster.start('aurora')
    env = dict(os.environ)
    env.update({k: str(v) for k, v in (job.get('env') or {}).items()})
    # GITHUB_RUN_ID is a number GitHub gives every run; ci.yml uses it to make
    # its probe codes and labels unique, so the local run needs one too.
    env.update({'CI': 'true', 'RUNNER_TEMP': ctx['tmp'], 'VERIFY_LOCAL_PG_BIN': posix(ctx['pg_bin']),
                'VERIFY_LOCAL_PYTHON': posix(sys.executable),
                'GITHUB_RUN_ID': ctx['run_id'], 'GITHUB_SHA': ctx['commit'], 'GITHUB_WORKSPACE': ctx['src'],
                'PYTHONUTF8': '1', 'PYTHONIOENCODING': 'utf-8',
                'GITHUB_OUTPUT': os.path.join(ctx['tmp'], 'github_output'),
                'GITHUB_ENV': os.path.join(ctx['tmp'], 'github_env'),
                'GITHUB_STEP_SUMMARY': os.path.join(ctx['tmp'], 'step_summary')})
    steps, failed = [], False
    try:
        for idx, step in enumerate(job['steps'], 1):
            name = step_name(step)
            if failed:
                steps.append({'name': name, 'conclusion': 'not-run'})
                continue
            if 'uses' in step:
                steps.append({'name': name, 'conclusion': 'setup-action'})
                continue
            if (job_name, name) in excluded:
                say(f'  {idx:02d} EXCLUDED  {name}')
                steps.append({'name': name, 'conclusion': 'excluded'})
                continue
            senv = dict(env)
            senv.update({k: str(v) for k, v in (step.get('env') or {}).items()})
            explicit = step.get('shell') or job_shell
            rc, secs, log = run_step(ctx, job_name, idx, step, explicit or default_shell, senv, bool(explicit))
            ok = rc == 0
            say(f'  {idx:02d} {"ok  " if ok else "FAIL"} {secs:>6}s  {name}')
            if not ok:
                say(f'       exit {rc} - log: {log}')
                with open(log, 'rb') as f:
                    tail = f.read().decode('utf-8', 'replace').splitlines()[-25:]
                for t in tail:
                    print('       | ' + t, flush=True)
                failed = True
            steps.append({'name': name, 'conclusion': 'success' if ok else 'failure', 'seconds': secs})
    finally:
        kill_listeners(APP_PORTS)
        if cluster:
            cluster.stop()
    return {'name': job_name, 'conclusion': 'failure' if failed else 'success', 'steps': steps}


# ---------------------------------------------------------------------------
# The package boot - the local form of package-appliance.yml.
# ---------------------------------------------------------------------------
def http(method, url, body=None, token=None, timeout=10):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    if data is not None:
        req.add_header('Content-Type', 'application/json')
    if token:
        req.add_header('Authorization', f'Bearer {token}')
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read().decode('utf-8', 'replace'), dict(r.headers)
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode('utf-8', 'replace'), dict(e.headers)
    except Exception as e:  # noqa: BLE001 - connection refused while booting
        return 0, str(e), {}


ASSET_REF = re.compile(r'''<(?:script|link)\b[^>]*?\b(?:src|href)\s*=\s*["'](/[^"'#?]*)''', re.IGNORECASE)


def page_assets(html):
    """The root-relative scripts and stylesheets an HTML page loads, in order
    (the same rule as installer/spa-assets.ps1: data:, http(s): and
    protocol-relative URLs are not files the server serves)."""
    seen = []
    for m in ASSET_REF.finditer(html):
        p = m.group(1)
        if not p.startswith('//') and p not in seen:
            seen.append(p)
    return seen


def wait_healthz(port, proc, seconds=180):
    end = time.time() + seconds
    while time.time() < end:
        if proc.poll() is not None:
            return None
        code, body, _ = http('GET', f'http://localhost:{port}/healthz', timeout=3)
        if code == 200:
            try:
                return json.loads(body)
            except ValueError:
                return None
        time.sleep(2)
    return None


def appliance(ctx):
    checks = []

    def check(name, ok, detail=''):
        checks.append({'name': name, 'ok': bool(ok), 'detail': detail})
        say(f'  {"ok  " if ok else "FAIL"} {name}{(" - " + detail) if detail and not ok else ""}')
        return ok

    exe = os.path.join(ctx['src'], 'installer', 'payload', 'server', 'AuroraIcu.Api.exe')
    result = {'conclusion': 'failure', 'build': '', 'checks': checks}
    if not check('the installer-powershell job left a staged update package', os.path.isfile(exe), exe):
        return result
    cluster = Cluster(ctx['pg_bin'], ctx['work'], 'package')
    procs = []
    boot_pw = 'Vl-Boot-' + secrets.token_hex(5) + '-26'
    new_pw = 'Vl-Admin-' + secrets.token_hex(5) + '-9x'

    def start(port, db, tag):
        env = {k: v for k, v in os.environ.items()
               if not k.upper().startswith(('AURORA_', 'AI_', 'APP_ENV', 'DATABASE_URL', 'JWT_', 'ASPNETCORE_'))}
        env.update({'APP_ENV': 'production', 'FORMULARY_SEED': 'starter',
                    'DATABASE_URL': f'postgres://aurora:ci@localhost:{SERVICE_PORT}/{db}',
                    'ADMIN_BOOTSTRAP_PASSWORD': boot_pw, 'JWT_SECRET': secrets.token_hex(32),
                    'CORS_ORIGINS': 'https://hospital.aurora.example',
                    'PORT': str(port)})   # Program.cs binds http://0.0.0.0:$PORT
        log = open(os.path.join(ctx['logs'], f'package-{tag}.log'), 'wb')
        p = subprocess.Popen([exe], cwd=os.path.dirname(exe), env=env, stdout=log, stderr=subprocess.STDOUT,
                             stdin=subprocess.DEVNULL)
        procs.append((p, log))
        return p

    def stop(p):
        if p.poll() is None:
            p.terminate()
            try:
                p.wait(30)
            except subprocess.TimeoutExpired:
                p.kill()

    try:
        cluster.start('aurora_boot')
        say('package boot: production mode, fresh database')
        p = start(8091, 'aurora_boot', 'boot')
        hz = wait_healthz(8091, p)
        if not check('/healthz answers within 180 s', hz is not None):
            return result
        result['build'] = str(hz.get('build', ''))
        check('/healthz build is the verified commit', hz.get('build') == ctx['commit'], str(hz.get('build')))
        check('/healthz environment is production', hz.get('environment') == 'production', str(hz.get('environment')))
        check('/healthz says writes are not paused (no update pause file shipped)', hz.get('writesPaused') is False,
              str(hz.get('writesPaused')))
        code, body, _ = http('GET', 'http://localhost:8091/')
        check('the app page is served from the package', code == 200 and 'id="root"' in body, f'HTTP {code}')
        # The page arriving is not the app arriving. Update 1.4.0 passed the
        # check above and still opened blank at the hospital: its JS and CSS sat
        # one folder above /assets, where index.html loads them from. Load every
        # script and stylesheet the page asks for, exactly as a browser would.
        assets = page_assets(body) if code == 200 else []
        bad = []
        for path in assets:
            acode, abody, ahdr = http('GET', f'http://localhost:8091{path}')
            ctype = next((v for k, v in ahdr.items() if k.lower() == 'content-type'), '').lower()
            if acode != 200 or 'text/html' in ctype or not abody:
                bad.append(f'{path} -> HTTP {acode} {ctype or "no content-type"}')
        detail = '; '.join(bad) if bad else ('' if assets else 'the page loads no local script')
        check('every script and stylesheet the app page loads is served (the page is not blank)',
              code == 200 and any(a.endswith('.js') for a in assets) and not bad, detail)
        code, body, _ = http('POST', 'http://localhost:8091/api/auth/login',
                             {'username': 'admin', 'password': boot_pw})
        ct = ''
        try:
            d = json.loads(body)
            ct = d.get('changeToken', '') if d.get('mustChangePassword') is True and 'token' not in d else ''
        except ValueError:
            pass
        check('the bootstrap admin signs in to a password-change step only', code == 200 and ct, f'HTTP {code}')
        code, body, _ = http('POST', 'http://localhost:8091/api/auth/change-password',
                             {'token': ct, 'newPassword': new_pw})
        tok = ''
        try:
            tok = json.loads(body).get('token', '')
        except ValueError:
            pass
        check('changing the password returns a session', code == 200 and tok, f'HTTP {code}')
        # The System Administrator holds users.view and NO clinical read, so the
        # authenticated read is the user list; the clinical side is checked in
        # the database, where a production install must hold zero patients.
        code, body, _ = http('GET', 'http://localhost:8091/api/icu/users', token=tok)
        check('the admin session reads the user list', code == 200 and '"admin"' in body, f'HTTP {code}')
        code, _, _ = http('GET', 'http://localhost:8091/api/icu/patients', token=tok)
        check('the admin session is refused the clinical patient list (no clinical access)', code == 403,
              f'HTTP {code}')
        pats = cluster.scalar('aurora_boot', 'SELECT count(*) FROM "Patients"')
        check('a production install holds zero patients', pats == '0', pats)
        say('package boot: restart')
        stop(p)
        p = start(8091, 'aurora_boot', 'restart')
        hz = wait_healthz(8091, p)
        check('the package comes back after a restart', hz is not None)
        code, body, _ = http('POST', 'http://localhost:8091/api/auth/login', {'username': 'admin', 'password': new_pw})
        tok2 = ''
        try:
            tok2 = json.loads(body).get('token', '')
        except ValueError:
            pass
        check('the changed password still signs in after the restart (the data is really stored)',
              code == 200 and tok2, f'HTTP {code}')
        stop(p)
        say('package boot: two copies at once on a fresh database (the migration-race guard)')
        cluster.createdb('aurora_cc')
        a = start(8092, 'aurora_cc', 'concurrent-a')
        b = start(8093, 'aurora_cc', 'concurrent-b')
        ha, hb = wait_healthz(8092, a), wait_healthz(8093, b)
        check('both concurrent copies come up', ha is not None and hb is not None)
        stop(a)
        stop(b)
        crash = re.compile(r'42701|duplicate key|Unhandled exception', re.I)
        bad = []
        for tag in ('concurrent-a', 'concurrent-b'):
            with open(os.path.join(ctx['logs'], f'package-{tag}.log'), 'rb') as f:
                if crash.search(f.read().decode('utf-8', 'replace')):
                    bad.append(tag)
        check('no migration-race crash signature in either log', not bad, ', '.join(bad))
        pats = cluster.scalar('aurora_cc', 'SELECT count(*) FROM "Patients"')
        check('the concurrently booted database holds zero patients', pats == '0', pats)
    finally:
        for p, log in procs:
            stop(p)
            log.close()
        kill_listeners(APP_PORTS)
        cluster.stop()
    if all(c['ok'] for c in checks):
        result['conclusion'] = 'success'
    return result


def main():
    ap = argparse.ArgumentParser(description='Run ci.yml on this machine and record it for the ship gate.')
    ap.add_argument('--commit', default='HEAD')
    ap.add_argument('--pg-bin', default='')
    ap.add_argument('--only', default='', help='debugging: run only these jobs; NO record is written')
    ap.add_argument('--keep', action='store_true', help='keep the scratch folder (worktree, step scripts)')
    args = ap.parse_args()

    req = json.load(open(os.path.join(REPO, 'scripts', 'ship-requirements.json'), encoding='utf-8'))
    commit = git('rev-parse', '--verify', f'{args.commit}^{{commit}}')
    tree = git('rev-parse', f'{commit}^{{tree}}')
    evidence_dir = os.path.join(os.environ['LOCALAPPDATA'], *req['localEvidenceDir'].split('/'))
    stamp = datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
    logs = os.path.join(evidence_dir, 'logs', f'{tree[:12]}-{stamp}')
    work = os.path.join(os.environ.get('TEMP', REPO), f'avl-{commit[:8]}')
    os.makedirs(logs, exist_ok=True)
    say(f'commit {commit}  tree {tree}')
    say(f'logs   {logs}')

    busy = [p for p in (SERVICE_PORT, *APP_PORTS) if port_busy(p)]
    if busy:
        sys.exit(f'verify-local: port(s) {busy} are in use - stop whatever listens there first')

    wf_path = os.path.join(REPO, '.github', 'workflows', req['ciWorkflowFile'])
    # the workflow is read FROM THE COMMIT being verified, not the working tree
    wf = yaml.safe_load(git('show', f'{commit}:.github/workflows/{req["ciWorkflowFile"]}'))
    jobs = list(req['ciRequiredJobs'])
    if args.only:
        jobs = [j for j in jobs if j in args.only.split(',')]
    excluded = {(x['job'], x['step']) for x in req['localExcludedSteps']}
    for j, s in excluded:
        if j not in wf['jobs'] or s not in [step_name(st) for st in wf['jobs'][j]['steps']]:
            sys.exit(f'verify-local: localExcludedSteps names "{s}" in job "{j}", which {wf_path} does not have')

    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(work)
    src = os.path.join(work, 'src')
    tmp = os.path.join(work, 'tmp')
    os.makedirs(tmp)
    sdk = dotnet8_sdk()
    if sdk:  # setup-dotnet 8.0.x: pin the SDK for everything under the scratch folder
        with open(os.path.join(work, 'global.json'), 'w') as f:
            json.dump({'sdk': {'version': sdk, 'rollForward': 'latestPatch'}}, f)
    ctx = {'commit': commit, 'tree': tree, 'work': work, 'src': src, 'tmp': tmp, 'tmp_mixed': mixed(tmp),
           'logs': logs, 'bash': find_bash(), 'pg_bin': find_pg_bin(args.pg_bin), 'job_deadline': 0,
           'run_id': str(int(time.time()))}
    record = {
        'schema': SCHEMA, 'commit': commit, 'tree': tree, 'workflow': req['ciWorkflowFile'],
        'startedUtc': utcnow(), 'finishedUtc': '', 'logs': logs,
        'tools': {'python': sys.version.split()[0], 'node': tool_version(['node', '--version']),
                  'dotnetSdk': sdk or 'no 8.0 SDK - default SDK used',
                  'postgres': tool_version([os.path.join(ctx['pg_bin'], 'postgres.exe'), '--version']),
                  'bash': tool_version([ctx['bash'], '--version']),
                  'windowsPowerShell': tool_version(['powershell', '-NoProfile', '-Command',
                                                     '$PSVersionTable.PSVersion.ToString()'])},
        'excluded': [{'job': j, 'step': s} for j, s in sorted(excluded)],
        'jobs': [], 'appliance': None, 'conclusion': 'failure',
    }
    git('worktree', 'add', '--detach', '-f', src, commit)
    try:
        for j in jobs:
            record['jobs'].append(run_job(ctx, wf, j, excluded))
        if all(j['conclusion'] == 'success' for j in record['jobs']) and 'installer-powershell' in jobs:
            say('package boot (the local package-appliance.yml)')
            record['appliance'] = appliance(ctx)
        else:
            record['appliance'] = {'conclusion': 'not-run', 'build': '', 'checks': []}
    finally:
        try:
            git('worktree', 'remove', '--force', src, check=False)
            git('worktree', 'prune', check=False)
        finally:
            if not args.keep:
                shutil.rmtree(work, ignore_errors=True)

    record['finishedUtc'] = utcnow()
    green = (len(record['jobs']) == len(req['ciRequiredJobs'])
             and all(j['conclusion'] == 'success' for j in record['jobs'])
             and record['appliance']['conclusion'] == 'success')
    record['conclusion'] = 'success' if green else 'failure'
    with open(os.path.join(logs, 'record.json'), 'w', encoding='utf-8') as f:
        json.dump(record, f, indent=2)
    if args.only:
        say('--only was given: NO record written for the ship gate (a partial run is not evidence)')
    else:
        out = os.path.join(evidence_dir, f'{tree}.json')
        with open(out, 'w', encoding='utf-8') as f:
            json.dump(record, f, indent=2)
        say(f'record written: {out}')
    for j in record['jobs']:
        say(f'  job {j["name"]}: {j["conclusion"]}')
    say(f'  package boot: {record["appliance"]["conclusion"]}')
    say(f'RESULT: {record["conclusion"].upper()}')
    return 0 if green else 1


if __name__ == '__main__':
    sys.exit(main())
