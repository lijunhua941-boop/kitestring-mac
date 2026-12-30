"""Optional staged rollout for three explicitly registered devices. Never installed automatically."""
import datetime
import fcntl
import json
import os
from pathlib import Path
import re
import stat
import subprocess as sp
import sys
import tempfile
import time
import uuid

APP = 'Kitestring.app'
BUNDLE = 'sh.kitestring.mac'
TEAM = os.getenv('KITE_TRUSTED_TEAM', 'UNSET')
REQUIREMENT = f'anchor apple generic and certificate leaf[subject.OU] = "{TEAM}" and identifier "{BUNDLE}"'
ORDER = {'A': ('C', 'B'), 'C': ('B', 'A')}
SOAK = 30 * 60
MAX_GAP = 9 * 60
CLI = os.getenv('MACHOME_BIN', str(Path.home() / 'Applications/Mac Home.app/Contents/MacOS/HomeBridge'))


class Hold(Exception):
    """Only fixed, non-sensitive reasons are included in the status file."""


def save(file, value):
    with tempfile.NamedTemporaryFile(dir=file.parent, mode='w', delete=False) as stream:
        temp = Path(stream.name)
        try:
            json.dump(value, stream, sort_keys=True)
            stream.flush()
            os.fsync(stream.fileno())
            os.replace(temp, file)
        finally:
            temp.unlink(missing_ok=True)


def read_registry(path):
    meta = path.lstat()
    if not stat.S_ISREG(meta.st_mode) or meta.st_uid != os.getuid() or meta.st_mode & 0o077:
        raise Hold('machine registry permissions')
    config = json.loads(path.read_bytes())
    if config['schema'] != 1:
        raise Hold('machine registry schema')
    rows = {label: config['machines'][label] for label in 'ABC'}
    if (len({uuid.UUID(m['id']) for m in rows.values()}) != 3
            or any(not re.fullmatch('/Users/[^/]+', m['home']) for m in rows.values())):
        raise Hold('machine registry identities')
    return rows


def call(argv, limit):
    try:
        result = sp.run(argv, capture_output=True, timeout=limit)
        if not result.returncode:
            return result.stdout
    except (sp.TimeoutExpired, OSError):
        pass
    raise Hold('command failed or timed out')


def identity(app):
    return {k: app[k] for k in ('Version', 'Build', 'Hash')}


# Run in the destination account. Return just enough to verify continuity,
# never the hello payload, session contents, environment or command lines.
PROBE = r'''
import http.client, json, os, pathlib, subprocess as sp, uuid
home = pathlib.Path.home()
def hold(reason):
    print(json.dumps(dict(hold=reason)))
    raise SystemExit(0)
def run(*cmd, data=None, optional=False):
    p = sp.run(cmd, input=data, capture_output=True, timeout=12)
    if p.returncode == 1 and optional: return ''
    if p.returncode: raise SystemExit(2)
    return p.stdout.decode().strip()
uid = str(os.getuid())
boot = str(uuid.UUID(run('/usr/sbin/sysctl', '-n', 'kern.bootsessionuuid')))
pids = run('/usr/bin/pgrep', '-x', '-u', uid, 'Kitestring', optional=True).split()
exe = home / 'Applications/Kitestring.app/Contents/MacOS/Kitestring'
if len(pids) != 1 or run('/bin/ps', '-p', pids[0], '-o', 'comm=') != str(exe):
    hold('app')
state = home / '.local/state/vibeterm'
if os.path.lexists(state / 'service-stopped'): hold('stopped')
helper = home / '.local/share/vibeterm/bin/vibe-host'
bundled = home / 'Applications/Kitestring.app/Contents/Helpers/vibe-host'
if sp.run(['/usr/bin/cmp', '-s', str(bundled), str(helper)], timeout=10).returncode: hold('helper')
hello = json.loads(run(str(helper), 'rpc', data=b'{"v":1,"op":"hello","params":{}}\n'))
info = hello['result']
server = info['server']
if (hello.get('ok') is not True or server.get('status') != 'running' or server.get('running') is not True
        or server.get('origin') != 'local-terminal' or type(server['pid']) is not int or server['pid'] <= 1):
    hold('server')
marker = state / 'desktop/enabled'
sock = str(state / 'desktop/desktop.sock')
on = marker.exists()
clients = 0
if on:
    files = run('/usr/sbin/lsof','-a','-p',pids[0],'-U','-nP','-Fn')
    # On macOS each accepted connection may have the listener's name.
    clients = files.splitlines().count('n' + sock) - 1
    if clients < 0: hold('listener')
# An enabled runtime may be restarted by the new app. A persistent
# HTTP connection alone says nothing about work still in flight.
layout = home / 'Library/Application Support/Kitestring/Dictation/state.json'
voice = 'off'
if layout.exists():
    config = json.loads(layout.read_bytes())
    enabled = config['enabled']
    if type(enabled) is not bool: hold('dictation')
    if enabled:
        version = home / 'Applications/Kitestring.app/Contents/Resources/Dictation/VERSION'
        runtime = version.read_text().strip()
        if not runtime or config.get('runtime') != runtime:
            hold('dictation')
        conn = http.client.HTTPConnection('127.0.0.1', 3005, timeout=3)
        try:
            conn.request('GET', '/dictate/health')
            res = conn.getresponse()
            if res.status != 200: hold('dictation')
            data = res.read(65537)
            if len(data) > 65536: hold('dictation')
            answer = json.loads(data)
            if answer.get('ok') is not True or answer.get('ready') is not True: hold('dictation')
            voice = 'idle' if answer.get('busy') is False else 'busy' if answer.get('busy') is True else 'unknown'
        finally:
            conn.close()
busy = run('/usr/bin/pgrep','-u',uid,'-f',r'(^|/)vibe-host (desktop|ssh-gate)( |$)',optional=True)
print(json.dumps(dict(version=info['helper_version'], app=int(pids[0]), server=server['pid'],
                      desktop=on, boot=boot, voice=voice, busy=clients > 0 or bool(busy))))
'''

QUIT = r'''stop="$HOME/.local/state/vibeterm/service-stopped"
if [ -e "$stop" ] || [ -L "$stop" ]; then exit 2; fi
/usr/bin/osascript -l JavaScript -e '
ObjC.import("AppKit")
var apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier("sh.kitestring.mac")
if (apps.count != 1) throw Error("not running")
var a = apps.firstObject
if (a.processIdentifier != EXPECTED || a.bundleURL.path.js != $.NSHomeDirectory().js + "/Applications/Kitestring.app" || !a.terminate)
  throw Error("quit failed")'
for i in 1 2 3 4 5 6 7 8; do
  if ! /bin/kill -0 EXPECTED 2>/dev/null; then exit 0; fi
  /bin/sleep 1
done
exit 1'''

# Restore only the app after our quit. It honors an explicit service stop
# on launch. The following probe still holds the rollout on that marker.
RESUME = r'''if ! /usr/bin/pgrep -x -u "$(/usr/bin/id -u)" Kitestring >/dev/null; then
  /usr/bin/open -g "$HOME/Applications/Kitestring.app"
fi'''


def system_uptime():
    # macOS ships Python 3.9, whose monotonic() starts near zero in
    # each launchd invocation. Compare the same awake clock across runs.
    return time.clock_gettime(time.CLOCK_UPTIME_RAW)


class Rollout:
    def __init__(self, root, machines, source, clock=time.time, uptime=system_uptime):
        self.root = root
        self.machines = machines
        self.source = source
        self.order = ORDER[source]
        self.clock, self.uptime = clock, uptime
        self.gate = root / 'stability.json'
        self.result = {label: 'not verified' for label in 'ABC'}

    def path(self, label):
        return Path(self.machines[label]['home']) / 'Applications' / APP

    def pending(self, label):
        return self.root / (self.machines[label]['id'] + '.restart')

    def mh(self, label, op, *args):
        identifier = self.machines[label]['id']
        target = 'local' if label == self.source else identifier
        cmd = [op, *args, '--to', target] if op != 'run' else ['run', '--to', target, '--', *args]
        try:
            reply = json.loads(call([CLI, *cmd], 240 if op == 'deploy' else 65))
            row, = reply['Results']
            if row.get('OK') is True and row['ID'] == identifier:
                return row
        except (KeyError, TypeError, ValueError, AttributeError, Hold):
            pass
        raise Hold(label + ' ' + op + ' not verified')

    def version(self, label):
        app = self.mh(label, 'version', APP)['App']
        if (app['ID'] != BUNDLE or app['Team'] != TEAM or app['Path'] != str(self.path(label))
                or not re.fullmatch(r'[0-9]+(\.[0-9]+){1,3}', app['Version'])
                or not re.fullmatch('[1-9][0-9]*', app['Build'])
                or not re.fullmatch('[0-9a-f]{40}', app['Hash'])):
            raise Hold(label + ' unexpected app identity')
        return identity(app)

    def probe(self, label, version):
        answer = self.mh(label, 'run', '/usr/bin/python3', '-I', '-B', '-c', PROBE)
        sample = json.loads(answer['Message'])
        issues = {'app': 'app not running or ambiguous', 'stopped': 'owner stopped service',
                  'helper': 'installed helper differs', 'server': 'session service not ready',
                  'listener': 'desktop listener missing', 'dictation': 'local dictation not ready'}
        if sample.get('hold') in issues:
            raise Hold(label + ' ' + issues[sample['hold']])
        if (sample['version'] != version['Version'] or str(uuid.UUID(sample['boot'])) != sample['boot']
                or sample['voice'] not in ('off', 'idle', 'busy', 'unknown')
                or any(type(sample[k]) is not int or sample[k] <= 1 for k in ('server', 'app'))
                or any(type(sample[k]) is not bool for k in ('desktop', 'busy'))):
            raise Hold(label + ' runtime mismatch')
        return sample

    def check_source(self, src):
        app = self.path(self.source)
        if app != Path.home() / 'Applications' / APP:
            raise Hold('wrong source account')
        call(['/usr/bin/codesign', '--verify', '--deep', '--strict', '-R=' + REQUIREMENT, str(app)], 90)
        if self.version(self.source) != src:
            raise Hold('source changed')

    def stable(self, label, src, sample, manager):
        # A reboot, clock change, missed checks, replaced app, restarted
        # process or different host invalidates the observation window.
        now, up = self.clock(), self.uptime()
        stamp = [self.source, self.machines[label]['id'], src, sample['app'], sample['server'],
                 sample['desktop'], sample['boot'], sample['voice'] == 'off',
                 manager['app'], manager['server'], manager['desktop'], manager['boot'], manager['voice'] == 'off']
        start = now
        if self.gate.exists():
            old = json.loads(self.gate.read_bytes())
            gap = now - old['at']
            if (stamp == old['stamp'] and 0 <= gap <= MAX_GAP and old['since'] <= old['at']
                    and abs(gap - (up - old['up'])) < 5):
                start = old['since']
        save(self.gate, dict(stamp=stamp, since=start, at=now, up=up))
        return now - start >= SOAK

    def resume(self, label):
        # A restart marker survives power loss, timeout or an ambiguous
        # deploy reply. Restore the app, never repeat the deploy here.
        file = self.pending(label)
        raw = file.read_bytes()
        expected = json.loads(raw) if raw else None  # previous task wrote empty markers
        installed = self.version(label)
        unexpected = expected is not None and installed not in (expected['before'], expected['desired'])
        if unexpected:
            # The source can change while Mac Home is packing. Never
            # leave a verified app closed just because the receipt differs.
            self.mh(label, 'run', '/usr/bin/codesign', '--verify', '--deep', '--strict',
                    '-R=' + REQUIREMENT, str(self.path(label)))
        self.mh(label, 'run', '/bin/sh', '-ec', RESUME)
        if unexpected:
            raise Hold(label + ' unexpected build, restart requested')
        for i in range(6):
            if i:
                time.sleep(3)
            try:
                current = self.probe(label, installed)
            except Hold:
                continue
            # A different boot session cannot preserve either PID, even
            # if the kernel happened to assign the same number again.
            same_boot = not expected or current['boot'] == expected.get('boot', current['boot'])
            if expected and same_boot and current['app'] == expected.get('app'):
                # An accepted quit request can finish after our timeout.
                # Leave the marker until another instance actually answers.
                raise Hold(label + ' still waiting for original app to quit')
            if expected and ((same_boot and current['server'] != expected['server'])
                             or current['desktop'] != expected['desktop']
                             or (current['voice'] != 'off') != expected.get('voice', current['voice'] != 'off')):
                raise Hold(label + ' session service, desktop or dictation changed')
            if self.version(label) != installed:
                raise Hold(label + ' changed during restart')
            file.unlink()
            return installed
        raise Hold(label + ' restart not verified')

    def backoff(self, label):
        return self.root / (self.machines[label]['id'] + '.retry')

    def update(self, label, before, src):
        # Count actual attempts, not missed checks, busy apps or offline
        # machines. Persist the delay before quit in case power is lost.
        delay = 3600
        retry = self.backoff(label)
        if retry.exists():
            previous = json.loads(retry.read_bytes())
            if previous['desired'] == src and previous['before'] == before:
                if self.clock() < previous['after']:
                    self.result[label] = 'waiting to retry'
                    return
                delay = min(previous['delay'] * 2, 8 * 3600)
        self.check_source(src)
        if self.version(label) != before:
            raise Hold(label + ' changed before deployment')
        sample = self.probe(label, before)
        if sample['busy']:
            raise Hold(label + ' in use')
        if sample['voice'] not in ('off', 'idle'):
            raise Hold(label + ' local dictation work in progress or unverified')
        save(retry, dict(before=before, desired=src, after=self.clock() + delay, delay=delay))
        save(self.pending(label), dict(before=before, desired=src, app=sample['app'], boot=sample['boot'],
                                       server=sample['server'], desktop=sample['desktop'], voice=sample['voice'] != 'off'))
        try:
            self.mh(label, 'run', '/bin/sh', '-ec', QUIT.replace('EXPECTED', str(sample['app'])))
            if self.version(label) != before or self.version(self.source) != src:
                raise Hold('versions changed during quit')
            self.mh(label, 'deploy', str(self.path(self.source)))
        finally:
            installed = self.resume(label)
        if installed != src:
            raise Hold(label + ' deployment did not match source')
        retry.unlink(missing_ok=True)
        self.result[label] = 'updated and verified'
        self.gate.unlink(missing_ok=True)

    def tick(self):
        # An unavailable source app or one unreachable target must
        # not prevent a different target from coming back up.
        pending = [k for k in self.order if self.pending(k).exists()]
        if pending:
            self.mh(self.source, 'run', '/usr/bin/true')  # still require the designated manager ID
            failed = False
            for label in pending:
                try:
                    self.resume(label)
                    self.result[label] = 'restarted and verified'
                except Exception as error:
                    self.result[label] = str(error) if isinstance(error, Hold) else 'restart not verified'
                    failed = True
            self.gate.unlink(missing_ok=True)
            if failed:
                raise Hold('restart pending')
            return
        src = self.version(self.source)
        self.result[self.source] = src['Version'] + ' (' + src['Build'] + ')'
        copies = {k: self.version(k) for k in self.order}
        for label, version in copies.items():
            if version == src:
                self.result[label] = 'current'
                self.backoff(label).unlink(missing_ok=True)
            elif int(version['Build']) >= int(src['Build']):
                raise Hold(label + ' different, no downgrade')
            else:
                self.result[label] = 'waiting'
        next_host = next((k for k in self.order if copies[k] != src), None)
        if next_host is None:
            self.gate.unlink(missing_ok=True)
            return
        source_health = self.probe(self.source, src)
        first = self.order[0]
        stage = self.source if next_host == first else first
        health = source_health if stage == self.source else self.probe(stage, src)
        if not self.stable(stage, src, health, source_health):
            self.result[next_host] = 'observing ' + stage
            return
        self.update(next_host, copies[next_host], src)

    def run(self):
        try:
            self.tick()
            return 0
        except Exception as error:
            self.gate.unlink(missing_ok=True)
            self.result['error'] = str(error) if isinstance(error, Hold) else 'unverified ' + type(error).__name__
            return 1


def main(argv):
    if not re.fullmatch('[A-Z0-9]{10}', TEAM) or not Path(CLI).is_absolute():
        print('Choose your own KITE_TRUSTED_TEAM and an absolute MACHOME_BIN before rollout.', file=sys.stderr)
        return 2
    if argv not in (['--source', 'A'], ['--source', 'C']):
        return 2
    source = argv[1]
    root = Path.home() / '.local/state/kitestring-rollout'
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (root / '.sync.lock').open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return 0
        state = root / 'status.json'
        try:
            registry = read_registry(Path.home() / '.config/kitestring/machines.json')
            runner = Rollout(root, registry, source)
            rc = runner.run()
            report = runner.result
        except Exception as error:
            rc, report = 1, {'error': 'unverified ' + type(error).__name__}
        try:
            changed = json.loads(state.read_bytes()) != report
        except (OSError, ValueError):
            changed = True
        if changed:
            print(datetime.datetime.now(), json.dumps(report, ensure_ascii=False))
        save(state, report)
        return rc


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
