#!/usr/bin/env python3

# SPDX-FileCopyrightText: 2026 Daniel Phan
# SPDX-License-Identifier: GPL-3.0-only

"""Build and publish patched GrapheneOS OTAs for every configured user/device.

`tick` is cheap and quiet: it checks the latest stable release for each
user/device pair discovered under device/<user>/<device>/, starts a detached
worker build when something is missing, and sends a T3 message only when a
build fails. `build` performs the verification and patching in the background.
"""

from __future__ import annotations

import argparse
from collections import defaultdict
import datetime
import fcntl
import json
import logging
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tomllib
import urllib.request
import uuid
import zipfile


RELEASES_BASE = 'https://releases.grapheneos.org'
STATE_REL = Path('state') / 'ota'
OFFICIAL_REL = Path('official')
CONFIG_NAME = 'ota-build.toml'
KEEP_BUILDS = 2
DEFAULT_TCE = (
    Path.home()
    / 'src/github.com/eXtreames/TensorCardEmulator'
    / 'app/build/distributions/release/TCE-NONE.r3.gd40eb9c-release.zip'
)

log = logging.getLogger('ota_auto')
OUTPUT_STREAM = sys.stdout


def utcnow() -> str:
    return datetime.datetime.now(datetime.timezone.utc).isoformat(
        timespec='seconds').replace('+00:00', 'Z')


def version_key(version: str) -> tuple[int, ...]:
    return tuple(int(part) for part in re.findall(r'\d+', version))


def repo_root_default() -> Path:
    return Path(__file__).resolve().parent.parent


def load_env(repo: Path) -> dict[str, str]:
    env = os.environ.copy()
    env_file = repo / '.env'
    if env_file.is_file():
        for raw in env_file.read_text(encoding='utf-8').splitlines():
            line = raw.strip()
            if not line or line.startswith('#'):
                continue
            if line.startswith('export '):
                line = line[len('export '):].strip()
            if '=' not in line:
                continue
            key, value = line.split('=', 1)
            key = key.strip()
            value = value.strip()
            if (
                len(value) >= 2
                and value[0] == value[-1]
                and value[0] in ('"', "'")
            ):
                value = value[1:-1]
            if key:
                env[key] = value

    extras = [
        Path.home() / '.local/state/nix/profiles/home-manager/home-path/bin',
        Path.home() / '.local/bin',
        Path('/usr/bin'),
        Path('/bin'),
    ]
    parts: list[str] = []
    seen: set[str] = set()
    for entry in [
        *(str(p) for p in extras if p.exists()),
        env.get('PATH', ''),
    ]:
        for part in entry.split(':'):
            if part and part not in seen:
                seen.add(part)
                parts.append(part)
    env['PATH'] = ':'.join(parts)
    return env


def load_config(repo: Path) -> dict:
    path = repo / CONFIG_NAME
    if not path.is_file():
        return {}
    return tomllib.loads(path.read_text(encoding='utf-8'))


def discover_pairs(repo: Path) -> list[tuple[str, str]]:
    device_dir = repo / 'device'
    pairs: list[tuple[str, str]] = []
    if not device_dir.is_dir():
        return pairs
    for user_dir in sorted(device_dir.iterdir()):
        if not user_dir.is_dir() or user_dir.name.startswith('.'):
            continue
        for dev_dir in sorted(user_dir.iterdir()):
            if not dev_dir.is_dir() or dev_dir.name.startswith('.'):
                continue
            if all(
                (dev_dir / name).is_file()
                for name in ('avb.key', 'ota.key', 'ota.crt')
            ):
                pairs.append((user_dir.name, dev_dir.name))
    return pairs


def fetch_latest_version(device: str) -> str:
    url = f'{RELEASES_BASE}/{device}-stable'
    request = urllib.request.Request(
        url,
        headers={'User-Agent': 'my-avbroot-setup-ota-auto'},
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        lines = response.read().decode('utf-8').strip().splitlines()
    if not lines:
        raise ValueError(f'Empty response from {url}')
    version = lines[0].split()[0]
    if not re.fullmatch(r'\d{8,}', version):
        raise ValueError(f'Unexpected release line from {url}: {lines[0]!r}')
    return version


def built_version(repo: Path, user: str, device: str) -> str | None:
    out_dir = repo / 'ota' / user / device
    info_path = out_dir / f'{device}.json'
    if not info_path.is_file():
        return None
    try:
        info = json.loads(info_path.read_text(encoding='utf-8'))
        full = info['full']
        location_ota = full['location_ota']
        location_csig = full['location_csig']
    except (OSError, ValueError, KeyError, TypeError):
        return None
    ota_path = out_dir / location_ota
    csig_path = out_dir / location_csig
    if not ota_path.is_file() or not csig_path.is_file():
        return None
    match = re.search(
        rf'-ota_update-(\d+(?:\.\d+)*)\.',
        Path(location_ota).name,
    )
    return match.group(1) if match else None


def state_paths(repo: Path) -> tuple[Path, Path, Path, Path]:
    state_dir = repo / STATE_REL
    state_dir.mkdir(parents=True, exist_ok=True)
    (state_dir / 'logs').mkdir(parents=True, exist_ok=True)
    return (
        state_dir / 'state.json',
        state_dir / 'state.lock',
        state_dir / 'run.lock',
        state_dir / 'logs',
    )


class FileLock:
    def __init__(self, path: Path) -> None:
        self.path = path
        self.handle = None

    def acquire(self, blocking: bool = True) -> bool:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        handle = self.path.open('a+')
        flags = fcntl.LOCK_EX
        if not blocking:
            flags |= fcntl.LOCK_NB
        try:
            fcntl.flock(handle.fileno(), flags)
        except BlockingIOError:
            handle.close()
            return False
        self.handle = handle
        return True

    def release(self) -> None:
        if self.handle is not None:
            try:
                fcntl.flock(self.handle.fileno(), fcntl.LOCK_UN)
            finally:
                self.handle.close()
                self.handle = None

    def __enter__(self) -> 'FileLock':
        self.acquire()
        return self

    def __exit__(self, *exc) -> None:
        self.release()


def read_state(repo: Path) -> dict:
    state_json, _, _, _ = state_paths(repo)
    if not state_json.is_file():
        return {}
    try:
        return json.loads(state_json.read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return {}


def update_state(repo: Path, mutate) -> dict:
    state_json, state_lock, _, _ = state_paths(repo)
    with FileLock(state_lock):
        state = read_state(repo)
        mutate(state)
        tmp = state_json.with_name(
            f'{state_json.name}.{os.getpid()}.tmp')
        tmp.write_text(json.dumps(state, indent=2) + '\n', encoding='utf-8')
        tmp.replace(state_json)
        return state


def worker_running(repo: Path) -> bool:
    _, _, run_lock, _ = state_paths(repo)
    if not run_lock.exists():
        return False
    lock = FileLock(run_lock)
    if lock.acquire(blocking=False):
        lock.release()
        return False
    return True


def device_build_settings(
    repo: Path,
    device: str,
    config: dict,
    env: dict[str, str],
) -> tuple[list[str] | None, str | None]:
    device_cfg = config.get('devices', {}).get(device, {})
    modules = device_cfg.get('modules')
    if modules is not None:
        modules = [str(module) for module in modules]
    tce_path: str | None = None
    if modules is None or 'tce' in modules:
        candidate = env.get('TCE_MODULE') or str(DEFAULT_TCE)
        if Path(candidate).is_file():
            tce_path = candidate
        elif modules is not None and 'tce' in modules:
            raise FileNotFoundError(
                f'TCE module not found for {device}: {candidate}')
    return modules, tce_path


def _download_ota(device: str, version: str, dest: Path) -> None:
    url = f'{RELEASES_BASE}/{device}-ota_update-{version}.zip'
    dest.parent.mkdir(parents=True, exist_ok=True)
    temp = dest.with_name(dest.name + '.part')
    log.info(f'Downloading {url}')
    try:
        request = urllib.request.Request(
            url,
            headers={'User-Agent': 'my-avbroot-setup-ota-auto'},
        )
        with (
            urllib.request.urlopen(request, timeout=60) as response,
            temp.open('wb') as out,
        ):
            shutil.copyfileobj(response, out, length=1024 * 1024)
        if not zipfile.is_zipfile(temp):
            raise ValueError(f'Downloaded file is not a zip: {url}')
        temp.replace(dest)
        log.info(
            f'Downloaded {dest.name} ({dest.stat().st_size / 1024**3:.2f} GiB)')
    finally:
        if temp.exists():
            temp.unlink()


def _prune_outputs(out_dir: Path, device: str, keep: int) -> None:
    zips = sorted(
        out_dir.glob(f'{device}-ota_update-*.zip'),
        key=lambda path: path.stat().st_mtime,
        reverse=True,
    )
    for old_zip in zips[keep:]:
        for path in (old_zip, Path(f'{old_zip}.csig')):
            if path.exists():
                log.info(f'Removing old OTA artifact: {path.name}')
                path.unlink()


def _build_all(
    repo: Path,
    env: dict[str, str],
    config: dict,
    retry_failed: bool = False,
) -> list[dict]:
    pairs = discover_pairs(repo)
    results: list[dict] = []
    if not pairs:
        raise RuntimeError(f'No signing key pairs found under {repo / "device"}')

    by_device: dict[str, list[str]] = defaultdict(list)
    for user, device in pairs:
        by_device[device].append(user)

    state = read_state(repo)
    failed_targets = {} if retry_failed else state.get('failed_targets', {})

    for device in sorted(by_device):
        users = sorted(by_device[device])
        try:
            latest = fetch_latest_version(device)
        except Exception as error:
            message = f'fetch latest stable release failed: {error}'
            log.error(f'{device}: {message}')
            results.extend(
                {
                    'user': user,
                    'device': device,
                    'ok': False,
                    'error': message,
                }
                for user in users
            )
            continue

        pending: list[str] = []
        for user in users:
            current = built_version(repo, user, device)
            if current is not None and version_key(current) >= version_key(latest):
                log.info(f'{user}/{device}: up to date ({current})')
                results.append({
                    'user': user,
                    'device': device,
                    'ok': True,
                    'skipped': True,
                    'version': current,
                })
                continue
            key = f'{user}/{device}'
            failed = failed_targets.get(key)
            if failed and failed.get('version') == latest:
                message = (
                    f'{latest} previously failed; waiting for agent intervention')
                log.warning(f'{key}: {message}')
                results.append({
                    'user': user,
                    'device': device,
                    'ok': False,
                    'skipped': True,
                    'version': latest,
                    'error': message,
                })
                continue
            pending.append(user)

        if not pending:
            continue

        official_dir = repo / OFFICIAL_REL / device
        avb_key = official_dir / 'avb_pkmd.bin'
        ota_cert = official_dir / 'ota.crt'
        if not avb_key.is_file() or not ota_cert.is_file():
            message = (
                f'missing pinned official keys under {official_dir} '
                '(need avb_pkmd.bin and ota.crt)')
            log.error(f'{device}: {message}')
            results.extend(
                {
                    'user': user,
                    'device': device,
                    'ok': False,
                    'version': latest,
                    'error': message,
                }
                for user in pending
            )
            continue

        temp_dir = repo / STATE_REL / 'tmp'
        temp_dir.mkdir(parents=True, exist_ok=True)
        stock_ota = temp_dir / f'{device}-ota_update-{latest}.zip'

        log.info(f'{device}: latest stable {latest}; building for {pending}')
        try:
            if not stock_ota.is_file():
                _download_ota(device, latest, stock_ota)

            log.info(f'Verifying stock OTA against pinned keys: {stock_ota}')
            subprocess.run(
                [
                    'avbroot', 'ota', 'verify',
                    '--input', str(stock_ota),
                    '--public-key-avb', str(avb_key),
                    '--cert-ota', str(ota_cert),
                ],
                env=env,
                stdout=OUTPUT_STREAM,
                stderr=subprocess.STDOUT,
                check=True,
            )
        except Exception as error:
            log.exception(f'{device}: stock OTA preparation failed')
            if stock_ota.exists():
                stock_ota.unlink()
            results.extend(
                {
                    'user': user,
                    'device': device,
                    'ok': False,
                    'version': latest,
                    'error': f'stock OTA preparation failed: {error}',
                }
                for user in pending
            )
            continue

        try:
            for user in pending:
                try:
                    modules, tce_path = device_build_settings(
                        repo, device, config, env)
                    cmd = [
                        sys.executable,
                        str(repo / 'make_ota.py'),
                        '--device', device,
                        '--user', user,
                        '--input', str(stock_ota),
                        '--verify-dir', str(official_dir),
                    ]
                    if modules is not None:
                        cmd.extend(['--modules', ','.join(modules)])
                        if 'tce' in modules:
                            assert tce_path is not None
                            cmd.extend(['--module-tce', tce_path])

                    log.info(
                        f'Building {user}/{device} {latest}: {shlex.join(cmd)}')
                    stream = OUTPUT_STREAM
                    subprocess.run(
                        cmd,
                        cwd=repo,
                        env=env,
                        stdout=stream,
                        stderr=subprocess.STDOUT,
                        check=True,
                    )
                    current = built_version(repo, user, device)
                    if current != latest:
                        raise RuntimeError(
                            f'update info version {current!r} != expected {latest!r}')
                    _prune_outputs(
                        repo / 'ota' / user / device,
                        device,
                        KEEP_BUILDS,
                    )
                    results.append({
                        'user': user,
                        'device': device,
                        'ok': True,
                        'version': latest,
                    })
                except Exception as error:
                    log.exception(f'{user}/{device}: build failed')
                    results.append({
                        'user': user,
                        'device': device,
                        'ok': False,
                        'version': latest,
                        'error': str(error),
                    })
        finally:
            if stock_ota.exists():
                log.info(f'Removing temporary stock OTA: {stock_ota}')
                stock_ota.unlink()

    return results


def notify_failure(
    repo: Path,
    state: dict,
    thread_id: str | None,
    env: dict[str, str],
) -> bool:
    last = state.get('last') or {}
    run_id = last.get('run_id')
    if (
        not thread_id
        or last.get('status') != 'failed'
        or not run_id
        or state.get('notified_run') == run_id
    ):
        return False

    t3 = shutil.which('t3', path=env.get('PATH')) or shutil.which('t3')
    if not t3:
        t3 = str(Path.home() / '.local/bin/t3')
    if not Path(t3).is_file():
        log.error(f'Cannot notify: t3 CLI not found at {t3}')
        return False

    lines = [
        f'OTA auto-build failed (run {run_id}).',
        f'Project: {repo}',
    ]
    if last.get('log'):
        lines.append(f'Log: {last["log"]}')
    if last.get('error'):
        lines.append(f'Error: {last["error"]}')
    for result in last.get('results', []):
        if not result.get('ok') and not result.get('skipped'):
            lines.append(
                f'- {result.get("user")}/{result.get("device")}: '
                f'{result.get("error") or "failed"}')
    lines.extend([
        '',
        'Investigate the failure, fix it, then rebuild with:',
        f'  python3 {repo / "scripts" / "ota_auto.py"} build --repo {repo} '
        '--retry-failed',
        'The failed release is held from automatic retries so it will not wake '
        'this thread again until a new release appears or the manual build '
        'runs. Keep secrets out of output.',
    ])
    prompt = '\n'.join(lines)

    try:
        completed = subprocess.run(
            [t3, 'thread', 'send', thread_id, '-'],
            input=prompt,
            text=True,
            capture_output=True,
            cwd=repo,
            env=env,
            timeout=60,
            check=False,
        )
    except Exception as error:
        log.error(f'Failed to send T3 notification: {error}')
        return False
    if completed.returncode != 0:
        log.error(
            f't3 thread send failed ({completed.returncode}): '
            f'{completed.stderr.strip()}')
        return False

    def mark_notified(s: dict) -> None:
        s['notified_run'] = run_id

    update_state(repo, mark_notified)
    log.info(f'Notified T3 thread {thread_id} about failed run {run_id}')
    return True


def cmd_tick(repo: Path, notify_thread: str | None) -> int:
    env = load_env(repo)

    # Recover from a worker that died without writing its final state.
    state = read_state(repo)
    if state.get('running') and not worker_running(repo):
        running = state['running']

        def mark_stale(s: dict) -> None:
            current = s.get('running') or running
            s.pop('running', None)
            s['last'] = {
                'run_id': current.get('run_id', f'stale-{uuid.uuid4().hex[:8]}'),
                'status': 'failed',
                'started_at': current.get('started_at'),
                'finished_at': utcnow(),
                'error': 'build worker exited without writing a result',
                'log': current.get('log'),
                'results': [],
            }

        state = update_state(repo, mark_stale)

    notify_failure(repo, state, notify_thread, env)

    if worker_running(repo):
        print('ota-auto: build already running')
        return 0

    pairs = discover_pairs(repo)
    if not pairs:
        print(f'ota-auto: no signing key pairs under {repo / "device"}')
        return 0

    latest_by_device: dict[str, str] = {}
    for device in sorted({device for _, device in pairs}):
        try:
            latest_by_device[device] = fetch_latest_version(device)
        except Exception as error:
            log.error(f'{device}: latest release check failed: {error}')

    state = read_state(repo)
    failed_targets = state.get('failed_targets', {})
    needed = False
    for user, device in pairs:
        latest = latest_by_device.get(device)
        if latest is None:
            continue
        current = built_version(repo, user, device)
        if current is not None and version_key(current) >= version_key(latest):
            continue
        failed = failed_targets.get(f'{user}/{device}')
        if failed and failed.get('version') == latest:
            continue
        needed = True
        print(f'ota-auto: {user}/{device} needs {latest} (current {current})')

    if not needed:
        print('ota-auto: all configured user/device OTAs are up to date')
        return 0

    start_worker(repo, env, notify_thread)
    print('ota-auto: started background build worker')
    return 0


def start_worker(
    repo: Path,
    env: dict[str, str],
    notify_thread: str | None,
) -> None:
    script = str(Path(__file__).resolve())
    cmd = [sys.executable, script, 'build', '--repo', str(repo)]
    if notify_thread:
        cmd.extend(['--notify-thread', notify_thread])

    systemd_run = shutil.which('systemd-run', path=env.get('PATH'))
    if systemd_run:
        args = [
            systemd_run,
            '--user',
            '--collect',
            '--quiet',
            '--unit=ota-autobuild',
            f'--property=WorkingDirectory={repo}',
            *cmd,
        ]
        completed = subprocess.run(
            args,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        if completed.returncode == 0:
            return
        raise RuntimeError(
            f'systemd-run failed ({completed.returncode}): '
            f'{completed.stderr.strip()}')

    _, _, _, logs_dir = state_paths(repo)
    log_path = logs_dir / f'worker-{uuid.uuid4().hex[:8]}.log'
    with log_path.open('ab') as out:
        subprocess.Popen(
            cmd,
            cwd=repo,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=out,
            stderr=subprocess.STDOUT,
            start_new_session=True,
            close_fds=True,
        )


def cmd_build(
    repo: Path,
    notify_thread: str | None,
    retry_failed: bool = False,
) -> int:
    env = load_env(repo)
    config = load_config(repo)
    _, _, run_lock_path, logs_dir = state_paths(repo)
    lock = FileLock(run_lock_path)
    if not lock.acquire(blocking=False):
        print('ota-auto: another build worker is already running')
        return 0

    run_id = f'run-{datetime.datetime.now(datetime.timezone.utc):%Y%m%dT%H%M%SZ}-{uuid.uuid4().hex[:6]}'
    log_path = logs_dir / f'{run_id}.log'
    log_file = log_path.open('a', encoding='utf-8')
    formatter = logging.Formatter('%(asctime)s %(levelname)s %(message)s')
    file_handler = logging.StreamHandler(log_file)
    file_handler.setFormatter(formatter)
    console = logging.StreamHandler(sys.stdout)
    console.setFormatter(formatter)
    global OUTPUT_STREAM
    OUTPUT_STREAM = log_file
    log.handlers.clear()
    log.setLevel(logging.INFO)
    log.propagate = False
    log.addHandler(file_handler)
    log.addHandler(console)

    started_at = utcnow()

    def mark_running(s: dict) -> None:
        s['running'] = {
            'run_id': run_id,
            'pid': os.getpid(),
            'started_at': started_at,
            'log': str(log_path),
        }

    update_state(repo, mark_running)
    log.info(f'OTA auto-build {run_id} started')

    results: list[dict] = []
    error: str | None = None
    try:
        results = _build_all(repo, env, config, retry_failed=retry_failed)
        failed = [
            f'{r.get("user")}/{r.get("device")}: {r.get("error")}'
            for r in results
            if not r.get('ok') and not r.get('skipped')
        ]
        if failed:
            error = '; '.join(failed)
    except Exception as exc:
        error = str(exc)
        log.exception('OTA auto-build crashed')
        results.append({
            'user': None,
            'device': None,
            'ok': False,
            'error': error,
        })

    status = 'success' if error is None else 'failed'
    finished_at = utcnow()

    def finish(s: dict) -> None:
        s.pop('running', None)
        s['last'] = {
            'run_id': run_id,
            'status': status,
            'started_at': started_at,
            'finished_at': finished_at,
            'error': error,
            'results': results,
            'log': str(log_path),
        }
        failed_targets = s.setdefault('failed_targets', {})
        for result in results:
            user = result.get('user')
            device = result.get('device')
            if not user or not device:
                continue
            key = f'{user}/{device}'
            if result.get('ok'):
                failed_targets.pop(key, None)
            elif not result.get('skipped') and result.get('version'):
                failed_targets[key] = {
                    'version': result.get('version'),
                    'run_id': run_id,
                    'failed_at': finished_at,
                    'error': result.get('error'),
                }

    update_state(repo, finish)
    log.info(f'OTA auto-build {run_id} finished: {status}')
    if status == 'failed' and notify_thread:
        notify_failure(repo, read_state(repo), notify_thread, env)

    log.handlers.clear()
    file_handler.close()
    log_file.close()
    lock.release()
    return 0 if status == 'success' else 1


def cmd_status(repo: Path) -> int:
    state = read_state(repo)
    pairs = discover_pairs(repo)
    out = {
        'now': utcnow(),
        'repo': str(repo),
        'running': worker_running(repo),
        'pairs': [
            {
                'user': user,
                'device': device,
                'built_version': built_version(repo, user, device),
            }
            for user, device in pairs
        ],
        'state': state,
    }
    print(json.dumps(out, indent=2))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest='command', required=True)

    for name in ('tick', 'build', 'status'):
        sub = subparsers.add_parser(name)
        sub.add_argument(
            '--repo',
            type=Path,
            default=repo_root_default(),
            help='OTA repository checkout',
        )
        if name in ('tick', 'build'):
            sub.add_argument(
                '--notify-thread',
                help='T3 thread id to message when a build fails',
            )
        if name == 'build':
            sub.add_argument(
                '--retry-failed',
                action='store_true',
                help='Retry releases previously held after a failure',
            )

    args = parser.parse_args()
    repo = args.repo.resolve()
    if args.command == 'tick':
        try:
            return cmd_tick(repo, args.notify_thread)
        except Exception as error:
            log.exception('ota-auto tick failed')
            signature = f'{type(error).__name__}: {error}'
            state = read_state(repo)
            if state.get('last_tick_error') != signature:
                run_id = f'tick-{uuid.uuid4().hex[:8]}'

                def record_tick_failure(s: dict) -> None:
                    s['last_tick_error'] = signature
                    s['last'] = {
                        'run_id': run_id,
                        'status': 'failed',
                        'finished_at': utcnow(),
                        'error': f'automation tick failed: {signature}',
                        'results': [],
                        'log': None,
                    }

                update_state(repo, record_tick_failure)
                notify_failure(
                    repo,
                    read_state(repo),
                    args.notify_thread,
                    load_env(repo),
                )
            return 0
    if args.command == 'build':
        return cmd_build(
            repo,
            args.notify_thread,
            retry_failed=args.retry_failed,
        )
    return cmd_status(repo)


if __name__ == '__main__':
    raise SystemExit(main())
