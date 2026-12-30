#!/usr/bin/env python3
"""usage_manager (helper 0.27.0), the real processes against a fake `codex app-server`: the settings and
the RPC, the monitor redeeming once, a tap sent twice, a crash between the request and its answer, two
monitors, `codex` signed out and back, and what may be on disk. Nothing real is read or redeemed."""
import fcntl, json, os, pathlib, signal, subprocess, sys, tempfile, threading, time, uuid

BIN = pathlib.Path(__file__).resolve().parents[1] / '.build/debug/vibe-host'
SENTINEL = 'LEAKSENTINEL4412'
FAKE = r'''#!/usr/bin/env python3
import fcntl, json, os, sys, time
from pathlib import Path
if '--prewarm' in sys.argv: sys.exit(0)
home = Path(os.environ['HOME']); S = 'LEAKSENTINEL4412'
assert sys.argv[1] == 'app-server', sys.argv
def note(**what):
    with open(home / 'calls', 'a') as f: f.write(json.dumps(dict(what, pid=os.getpid())) + '\n')
note(method='start')
def out(o): sys.stdout.write(json.dumps(o) + '\n'); sys.stdout.flush()
for line in sys.stdin:
    m = json.loads(line); i, method = m.get('id'), m.get('method')
    assert method in ('initialize', 'initialized', 'account/rateLimits/read', 'account/read', 'account/rateLimitResetCredit/consume'), method
    with open(home / 'lock', 'w') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        a = json.loads((home / 'account').read_text())
        if method == 'initialize': out({'id': i, 'result': {}})
        elif method == 'account/read': out({'id': i, 'result': {'account': {'type': 'chatgpt', 'email': S + '@example.com', 'planType': 'pro'}}})
        elif method == 'account/rateLimits/read':
            note(method='read')
            if a.get('pause'):
                (home / 'reading').touch()
                for _ in range(400):
                    if (home / 'proceed').exists(): break
                    time.sleep(0.03)
            if a.get('signed_out'):
                out({'id': i, 'error': {'code': -32600, 'message': 'codex account authentication required to read rate limits'}}); continue
            credits = [{'id': 'c%d' % n, 'resetType': 'codexRateLimits', 'status': 'available', 'grantedAt': n, 'expiresAt': 4000000000 + n, 'title': S} for n in a['ids']]
            out({'id': i, 'result': {'accountId': a.get('identity', S), 'ordinaryUsageAllowed': True, 'rateLimits': {'limitId': 'codex', 'planType': 'pro',
                'primary': {'usedPercent': a['used'], 'windowDurationMins': 10080, 'resetsAt': a['resets']}, 'secondary': None,
                'credits': {'hasCredits': True, 'unlimited': False, 'balance': '12.5'}},
                'rateLimitResetCredits': {'availableCount': len(a['ids']), 'credits': None if m['params']['excludeResetCreditDetails'] else credits}}})
        elif method == 'account/rateLimitResetCredit/consume':
            p = m['params']; note(method='consume', key=p['idempotencyKey'], credit=p.get('creditId'))
            if a.get('refuse'): out({'id': i, 'result': {'outcome': 'noCredit'}}); continue
            if p['idempotencyKey'] in a['keys']: out({'id': i, 'result': {'outcome': 'alreadyRedeemed'}}); continue
            a['keys'].append(p['idempotencyKey']); a['ids'] = [n for n in a['ids'] if 'c%d' % n != p.get('creditId')]
            a['used'] = 0; a['resets'] = int(time.time()) + 604800
            (home / 'account').write_text(json.dumps(a))
            if a.get('hang'):   # the answer never comes; ends with its input, as the real one
                fcntl.flock(lock, fcntl.LOCK_UN); sys.stdin.read(); sys.exit(0)
            out({'id': i, 'result': {'outcome': 'reset'}})
'''

def main():
    with tempfile.TemporaryDirectory(prefix='vt-ug-', dir='/tmp') as temp:
        home = pathlib.Path(temp) / 'h'; (home / 'bin').mkdir(parents=True)
        codex = home / 'bin/codex'; codex.write_text(FAKE); codex.chmod(0o700)
        subprocess.run([str(codex), '--prewarm'], capture_output=True, timeout=30)
        state = home / '.local/state/vibeterm'; state.mkdir(parents=True); state.chmod(0o700)
        (home / '.zshenv').write_text('export PATH="%s:/usr/bin:/bin"\n' % (home / 'bin'))
        (home / '.zprofile').write_text('export PATH="%s:/usr/bin:/bin"\n' % (home / 'bin'))
        env = dict(os.environ, HOME=str(home), ZDOTDIR=str(home), PATH='%s:/usr/bin:/bin' % (home / 'bin'), VIBETERM_STATE_DIR=str(state),
                   VIBETERM_HELPER_BIN=str(BIN))
        env.pop('CLAUDECODE', None)
        def account(**new):
            a = {'used': 20, 'resets': int(time.time()) + 259200, 'ids': [3, 1, 2], 'keys': []}; a.update(new)
            (home / 'account').write_text(json.dumps(a))
        def calls(method): return [c for c in map(json.loads, (home / 'calls').read_text().splitlines()) if c['method'] == method]
        def rpc(action, **params):
            r = subprocess.run([str(BIN), 'rpc'], input=json.dumps({'v': 1, 'op': 'usage_manager', 'params': dict(params, action=action)}),
                               env=env, capture_output=True, text=True, timeout=90)
            assert SENTINEL not in r.stdout + r.stderr, 'leak: ' + r.stdout
            return json.loads(r.stdout)
        def ok(reply): assert reply.get('ok'), reply; return reply['result']
        def until(what, test, seconds=25):
            end = time.time() + seconds
            while time.time() < end:
                value = test()
                if value: return value
                time.sleep(0.3)
            raise AssertionError('timed out: %s, last health %s' % (what, rpc('status').get('result', {}).get('health')))
        account()
        hello = json.loads(subprocess.run([str(BIN), 'rpc'], input='{"v":1,"op":"hello","params":{}}', env=env, capture_output=True, text=True, timeout=30).stdout)['result']
        host = hello['host_id']; assert 'usage_manager' in hello['features']
        first = ok(rpc('status')); assert first['settings']['auto'] is False and first['settings']['monitor'] is False and 'codex' not in first, first
        for bad in (dict(action='refresh'), dict(action='refresh', host_id='x'), dict(action='nope'), dict(action='settings', host_id=host, set={'threshold': 99}),
                    dict(action='redeem', host_id=host, request=str(uuid.uuid4())), dict(action='status', x=1)):
            assert rpc(**bad)['error']['code'] == 'bad_request', bad
        seen = ok(rpc('refresh', host_id=host))['codex']
        assert seen['resets'] == 3 and seen['label'] == 'L***@e***.com' and seen['windows'][0]['used_percent'] == 20 and seen['balance'] == '12.5', seen
        print('PASS rpc: status, refresh, refused requests')
        account(resets=None)
        assert rpc('settings', host_id=host, set={'monitor': True, 'auto': True})['error']['code'] == 'usage_unknown'
        assert not ok(rpc('status'))['settings']['monitor']
        account()
        ok(rpc('settings', host_id=host, set={'monitor': True, 'auto': True}))
        account(resets=None)
        assert ok(rpc('refresh', host_id=host))['health']['error'] == 'usage_incomplete'
        account()
        assert 'error' not in ok(rpc('refresh', host_id=host))['health']
        ok(rpc('settings', host_id=host, set={'monitor': False}))
        print('PASS incomplete: no implicit enable, shows pause, clears after fresh reading')
        ok(rpc('settings', host_id=host, set={'monitor': True, 'auto': True}))
        journal = state / 'usage/state.json'
        for crossed in ('age', 'end'):
            j = json.loads(journal.read_text())
            if crossed == 'age': j['snapshot']['at'] -= 7200
            else: j['snapshot']['windows'][0]['resetsAt'] = time.time() - 1
            journal.write_text(json.dumps(j))
            assert ok(rpc('status'))['health']['error'] == 'usage_stale'
            assert 'error' not in ok(rpc('refresh', host_id=host))['health']
        ok(rpc('settings', host_id=host, set={'monitor': False}))
        print('PASS expired: aged snapshot and ended windows report stale until refreshed')

        # A release applies to one account and period only, even if the Mac
        # switched accounts after it showed the hold, or before the tap arrived.
        end = int(time.time()) + 86400
        account(used=100, ids=[], resets=end)
        ok(rpc('settings', host_id=host, set={'monitor': True, 'strict': True, 'credits': False, 'notify_claude': False}))
        held = ok(rpc('refresh', host_id=host))
        assert held['hold'] == 'no_credits' and held['scoped_actions']
        old = held['release_scope']
        assert rpc('release', host_id=host, release_scope='bogus')['error']['code'] == 'usage_changed'
        account(used=100, ids=[], resets=end, identity='account-b')
        assert rpc('release', host_id=host, release_scope=old)['error']['code'] == 'usage_changed'
        held = ok(rpc('status'))
        assert held['hold'] == 'no_credits' and held['release_scope'] != old
        account(used=100, ids=[], resets=end+3, identity='account-b')
        released = ok(rpc('release', host_id=host, release_scope=held['release_scope']))
        assert 'hold' not in released and released['release_scope'] == held['release_scope']
        account(used=100, ids=[], resets=end, identity='account-c')
        assert ok(rpc('refresh', host_id=host))['hold'] == 'no_credits'
        account(used=100, ids=[], resets=end, identity='account-b')
        assert ok(rpc('refresh', host_id=host))['hold'] == 'no_credits'
        assert 'hold' not in ok(rpc('release', host_id=host))  # legacy client
        for delta in [-3, 2, 59]:
            account(used=100, ids=[], resets=end+delta, identity='account-b')
            assert 'hold' not in ok(rpc('refresh', host_id=host))
        account(used=100, ids=[], resets=end+63, identity='account-b')
        assert ok(rpc('refresh', host_id=host))['hold'] == 'no_credits'  # first anchor, not last read
        account(used=0, ids=[], resets=end+63, identity='account-b')
        recovered = ok(rpc('release', host_id=host))
        assert 'hold' not in recovered and 'release_scope' not in recovered
        account(used=100, ids=[], resets=end+63, identity='account-b')
        assert ok(rpc('refresh', host_id=host))['hold'] == 'no_credits'
        account(signed_out=True)
        assert rpc('release', host_id=host)['error']['code'] == 'usage_read'
        assert ok(rpc('status'))['hold'] == 'usage_unknown'
        assert rpc('release', host_id=host)['error']['code'] == 'usage_unknown'
        ok(rpc('settings', host_id=host, set={'monitor': False, 'strict': False, 'credits': True}))
        account(); seen = ok(rpc('refresh', host_id=host))['codex']
        print('PASS holds: scope, legacy, changing account, expired period and signed out')

        with (state / 'usage/read.lock').open('r+') as lock:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
            timer = threading.Timer(5.5, lambda: fcntl.flock(lock.fileno(), fcntl.LOCK_UN))
            timer.start()
            try:
                delayed = ok(rpc('refresh', host_id=host))
                assert delayed['codex']['resets'] == 3 and not timer.is_alive()
            finally: timer.join()
        print('PASS one slow account read does not cause a five-second lock timeout')

        def concurrent_enable(while_reading):
            for flag in ('reading', 'proceed'):
                (home / flag).unlink(missing_ok=True)
            account(pause=True)
            result = []
            worker = threading.Thread(target=lambda: result.append(rpc('settings', host_id=host, account=seen['account'],
                                                                       set={'monitor': True, 'auto': True})))
            worker.start()
            try:
                until('auto reading', lambda: (home / 'reading').exists(), seconds=10)
                while_reading()
            finally:
                (home / 'proceed').touch()
                worker.join()
                account()
            return result[0]
        assert rpc('settings', host_id=host, account='wrong', set={'monitor': True, 'auto': True})['error']['code'] == 'usage_changed'
        merged = ok(concurrent_enable(lambda: ok(rpc('settings', host_id=host, set={'strict': True}))))
        assert merged['settings']['auto'] and merged['settings']['strict']
        ok(rpc('settings', host_id=host, set={'monitor': False, 'strict': False}))
        print('PASS settings: simultaneous strict and auto updates preserve both changes')

        # One tap, sent four times (a phone that reconnects), and a second phone with its own.
        tap = dict(host_id=host, account=seen['account'], count=3, request=str(uuid.uuid4()))
        ok(rpc('redeem', **tap)); again = [rpc('redeem', **tap) for _ in range(3)]
        assert all(r.get('ok') for r in again), again
        other = rpc('redeem', **dict(tap, request=str(uuid.uuid4()))); assert not other.get('ok') and other['error']['code'] == 'usage_busy', other
        done = until('the tap', lambda: (s := ok(rpc('status'))).get('request', {}).get('result') == 'confirmed' and s)
        assert len(calls('consume')) == 1 and calls('consume')[0]['credit'] == 'c1' and done['codex']['resets'] == 2 and done['redemption']['after_left'] == 100, done
        print('PASS redeem: one tap sent four times and a second phone redeem one reset, the soonest to expire')

        # A later phone request must not evict the receipt of the previous tap. A dead
        # detached worker never has authority to start again, even if the count matches.
        later = dict(tap, request=str(uuid.uuid4()))
        ok(rpc('redeem', **later))
        until('changed count', lambda: ok(rpc('status'))['request']['result'] == 'usage_changed')
        assert rpc('redeem', **tap)['error']['code'] == 'usage_changed'
        account(used=95, ids=[2, 3])
        journal = state / 'usage/state.json'
        for stamp in [time.time() - 600, time.time() + 600]:
            stale = json.loads(journal.read_text())
            stale.update(requestAt=stamp, requestResult='running')
            stale.pop('cooldownUntil', None)
            journal.write_text(json.dumps(stale))
            assert ok(rpc('redeem', **later))['request']['result'] == 'usage_unconfirmed'
            for key in (tap['request'], later['request']):
                subprocess.run([str(BIN), 'usage-action', key, 'redeem', tap['account'], '2'], env=env, check=True, timeout=10)
            assert len(calls('consume')) == 1
            assert ok(rpc('status'))['request']['result'] == 'usage_changed'
        assert rpc('revalidate', host_id=host, request=str(uuid.uuid4()))['error']['code'] == 'usage_changed'
        print('PASS delayed taps: intervening requests, abandoned worker and clock rollback')

        # A stale confirmation must not dismiss/revalidate a later redemption.
        interrupted = json.loads(journal.read_text())
        interrupted['redemption']['status'] = 'unconfirmed'
        for k in ('outcome', 'settledAt', 'afterLeft', 'afterCount'):
            interrupted['redemption'].pop(k, None)
        record = interrupted['redemption']['id']
        journal.write_text(json.dumps(interrupted))
        assert rpc('dismiss', host_id=host, record=str(uuid.uuid4()))['error']['code'] == 'usage_changed'
        check = dict(host_id=host, request=str(uuid.uuid4()), record=str(uuid.uuid4()))
        assert rpc('revalidate', **check)['error']['code'] == 'usage_changed'
        account(used=0, ids=[2, 3])
        ok(rpc('revalidate', **dict(check, record=record)))
        verified = until('revalidation', lambda: (s := ok(rpc('status')))['request']['result'] == 'confirmed' and s)
        assert verified['request']['id'] == check['request'] and verified['redemption']['id'] == record
        assert len(calls('consume')) == 1
        print('PASS records: reject stale confirmations and revalidate an interrupted request')

        ok(rpc('settings', host_id=host, set={'monitor': True, 'auto': True}))
        open_record = json.loads(journal.read_text())
        open_record['redemption']['status'] = 'unconfirmed'
        journal.write_text(json.dumps(open_record))
        changed = concurrent_enable(lambda: ok(rpc('dismiss', host_id=host, record=record)))
        assert changed['error']['code'] == 'usage_changed'
        after = ok(rpc('settings', host_id=host, set={'warn': 16}))
        assert after['redemption']['status'] == 'dismissed' and not after['settings']['auto']
        ok(rpc('settings', host_id=host, set={'monitor': False}))
        assert not (home / 'Library/LaunchAgents/sh.kitestring.usage-monitor.plist').exists()
        print('PASS settings: an intervening dismissal cannot be silently undone')

        # Automatic: turning it on installs the job file (never launchd here); two monitors, one works.
        (state / 'usage/state.json').unlink()
        (home / 'calls').write_text(''); account(used=95)
        on = ok(rpc('settings', host_id=host, set={'monitor': True, 'auto': True, 'notify_claude': False}))
        plist = home / 'Library/LaunchAgents/sh.kitestring.usage-monitor.plist'
        assert on['settings']['auto'] and plist.exists() and b'usage-monitor' in plist.read_bytes(), on
        assert not calls('consume'), 'turning it on redeemed by itself'
        assert rpc('restart', host_id=host)['error']['code'] == 'usage_agent', 'isolated restart claimed success'
        with (state / 'usage/redeem.lock').open('a+') as lock:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
            assert rpc('restart', host_id=host)['error']['code'] == 'usage_busy'
            assert rpc('settings', host_id=host, set={'monitor': False})['error']['code'] == 'usage_busy'
            assert ok(rpc('status'))['settings']['monitor'] and plist.exists()
        print('PASS monitor: no pretend restart, no interruption during redemption')
        monitors = [subprocess.Popen([str(BIN), 'usage-monitor'], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) for _ in range(2)]
        try:
            until('the automatic reset', lambda: ok(rpc('status')).get('redemption', {}).get('status') == 'confirmed')
            s = until('the heartbeat', lambda: (s := ok(rpc('status')))['health'].get('heartbeat') and s)
            assert s['health']['running'] and len(calls('consume')) == 1 and s['codex']['resets'] == 2, s
            assert s['health']['monitor_state'] == 'running' and s['health']['heartbeat_due'] > time.time()
            owner = json.loads(journal.read_text())
            assert owner['monitorPID'] in [p.pid for p in monitors] and owner['monitorBirth']
            os.kill(owner['monitorPID'], signal.SIGSTOP)
            for change, expected in [
                    (dict(monitorBirth='different'), 'unknown'),
                    (dict(heartbeat=None, heartbeatDue=None), 'starting'),
                    (dict(heartbeat=time.time()+100), 'stale'),
                    (dict(heartbeat=time.time()-400, startedAt=time.time()-500, heartbeatDue=time.time()-1), 'stale'),
                    (dict(heartbeatDue=9e9), 'stale')]:
                journal.write_text(json.dumps(dict(owner, **change)))
                health = ok(rpc('status'))['health']
                assert not health['running'] and health['monitor_state'] == expected, (change, health)
            journal.write_text(json.dumps(owner))
            print('PASS monitor: two contenders, one confirmed owner, rejects stale or impossible heartbeat and birth')
        finally:
            for m in monitors: m.kill(); m.wait()
        health = ok(rpc('status'))['health']
        assert not health['running'] and health['monitor_state'] == 'stopped', health
        with (state / 'usage/monitor.lock').open('r+') as lock:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
            foreign = ok(rpc('status'))['health']
            assert not foreign['running'] and foreign['monitor_state'] == 'unknown', foreign
        # Same monitor, good check, lock outage and recovery. Repair the
        # lock alone: no status edit or settings write to prompt a retry.
        read_lock = state / 'usage/read.lock'
        account()
        m = subprocess.Popen([str(BIN), 'usage-monitor'], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            good = until('first check', lambda: (h := ok(rpc('status'))['health'])['running'] and h, seconds=15)
            read_lock.unlink()
            read_lock.mkdir()
            ok(rpc('settings', host_id=host, set={'warn': 18}))
            failed = until('lock failure', lambda: (h := ok(rpc('status'))['health'])['monitor_state'] == 'stale' and h, seconds=15)
            assert not failed['running'] and failed['error'] == 'usage_stale', failed
            assert (failed['heartbeat'], failed['heartbeat_due']) == (good['heartbeat'], good['heartbeat_due'])
            read_lock.rmdir()
            active = until('unprompted recovery', lambda: (h := ok(rpc('status'))['health'])['running'] and h, seconds=48)
            assert 'error' not in active and active['heartbeat'] > good['heartbeat'] and json.loads(journal.read_text())['monitorPID'] == m.pid
            account(signed_out=True)
            ok(rpc('settings', host_id=host, set={'warn': 19}))
            signed = until('signed out', lambda: (h := ok(rpc('status'))['health']).get('error') == 'signed_out'
                           and h.get('heartbeat', 0) >= active['heartbeat'] and h, seconds=16)   # whole seconds: both checks may fall in one; `active` had no error
            assert signed['running'] and signed['monitor_state'] == 'running'
            assert len(calls('consume')) == 1
        finally: m.kill(); m.wait()
        print('PASS monitor: retained heartbeat on lock failure, unprompted recovery, signed-out is separately flagged')
        # A setting committed during a slow read cannot leave the monitor on
        # its old cadence. No real LaunchAgent or accounts are involved.
        for flag in ('reading', 'proceed'): (home / flag).unlink(missing_ok=True)
        account(pause=True)
        count = len(calls('read'))
        m = subprocess.Popen([str(BIN), 'usage-monitor'], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            until('monitor reading', lambda: (home / 'reading').exists(), seconds=12)
            health = ok(rpc('status'))['health']
            assert not health['running'] and health['monitor_state'] == 'starting' and 'heartbeat' not in health
            ok(rpc('settings', host_id=host, set={'warn': 17}))
            (home / 'proceed').touch()
            until('re-read after settings', lambda: len(calls('read')) >= count + 2, seconds=12)
            until('live again', lambda: ok(rpc('status'))['health']['running'])
            assert len(calls('consume')) == 1
        finally:
            (home / 'proceed').touch()
            m.kill(); m.wait()
        print('PASS monitor: disabled heartbeat after death, foreign lock ignored, changed settings picked up during slow read')

        saved = plist.read_bytes()
        plist.write_bytes(b'not our agent')
        try:
            disabled = ok(rpc('settings', host_id=host, set={'auto': False}))
            assert disabled['settings']['monitor'] and not disabled['settings']['auto']
            assert plist.read_bytes() == b'not our agent'
        finally: plist.write_bytes(saved)
        ok(rpc('settings', host_id=host, set={'auto': True}))
        print('PASS monitor: automatic resets can be disabled despite unverified login job')

        # Killed after the service redeemed, before its answer: the next monitor settles it with the same key.
        (state / 'usage/state.json').unlink(); (home / 'calls').write_text(''); account(used=97, hang=True)
        m = subprocess.Popen([str(BIN), 'usage-monitor'], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        until('the request', lambda: calls('consume')); m.send_signal(signal.SIGKILL); m.wait()
        assert ok(rpc('status'))['redemption']['status'] == 'sending'
        a = json.loads((home / 'account').read_text()); a.pop('hang'); (home / 'account').write_text(json.dumps(a))
        m = subprocess.Popen([str(BIN), 'usage-monitor'], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            s = until('settling', lambda: (s := ok(rpc('status')))['redemption']['status'] == 'confirmed' and s)
            assert len(set(c['key'] for c in calls('consume'))) == 1 and s['codex']['resets'] == 2, s
            print('PASS crash: killed mid-request, settled after the restart, one reset in all')
            # Signed out: kept values, an error word; signed in again: values. One app-server at a time.
            account(signed_out=True); r = rpc('refresh', host_id=host); assert r['error']['code'] == 'usage_read' and r['error'].get('detail') == 'signed_out', r
            s = ok(rpc('status')); assert s['health']['error'] == 'signed_out' and s['codex']['windows'], s
            account(); assert 'error' not in ok(rpc('refresh', host_id=host))['health']
            print('PASS signed out and back: the last values stay, the reason is told')
        finally: m.kill(); m.wait()
        off = ok(rpc('settings', host_id=host, set={'monitor': False})); assert not plist.exists() and not off['settings']['auto']
        assert rpc('restart', host_id=host)['error']['code'] == 'usage_agent' and not plist.exists()
        time.sleep(1)
        for c in calls('start'):
            try: os.kill(c['pid'], 0); raise AssertionError('an app-server was left behind')
            except ProcessLookupError: pass
        for f in (state / 'usage').iterdir():
            assert f.stat().st_mode & 0o077 == 0, f
            assert SENTINEL.encode() not in f.read_bytes(), 'account data in %s' % f
        assert ok(rpc('history'))['events'][0]['type'] in ('usage', 'redeem', 'error')
        print('PASS off: the job file is gone, no process left, private files without account data')

        # Test relay only, restricted to loopback. Simulate one good device, one
        # temporarily unreachable, and one permanently revoked.
        import base64, http.server
        posts = []
        codes = [200, 503, 410]
        phones = [str(uuid.uuid4()) for _ in codes]
        tags = [('%02x' % n) * 32 for n in (41, 42, 43)]
        in_flight, delivery_errors = [], []
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                payload = json.loads(self.rfile.read(int(self.headers['content-length'])))
                index = tags.index(payload['token'])
                posts.append(index)
                if in_flight:
                    try: in_flight.pop(0)()
                    except Exception as error: delivery_errors.append(type(error).__name__)
                self.send_response(codes[index])
                self.end_headers()
            def log_message(self, *args): pass
        relay = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        threading.Thread(target=relay.serve_forever, daemon=True).start()
        env['VIBETERM_PUSH_URL'] = 'http://127.0.0.1:%d/v1/notify' % relay.server_port
        try:
            for device, tag in zip(phones, tags):
                params = dict(device_id=device, token=tag, topic='com.example.kite', env='sandbox',
                              brief_key=base64.b64encode(os.urandom(32)).decode())
                packet = {'v': 1, 'op': 'push_register', 'params': params}
                response = subprocess.run([str(BIN), 'rpc'], input=json.dumps(packet), env=env, capture_output=True, text=True, timeout=10)
                assert json.loads(response.stdout)['ok']
            ok(rpc('settings', host_id=host, set={'monitor': True, 'auto': False, 'notify_claude': False, 'quiet': False}))
            def checkpoint():
                snap = json.loads(journal.read_text())
                snap.pop('heartbeat', None)
                journal.write_text(json.dumps(snap))
                p = subprocess.Popen([str(BIN), 'usage-monitor'], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                try:
                    until('alert delivery', lambda: ok(rpc('status'))['health'].get('heartbeat'))
                finally:
                    p.terminate(); p.wait(timeout=10)
                return json.loads(journal.read_text())['outbox']
            def notice(tag, delta):
                return dict(id=tag, at=time.time()+delta, title='Synthetic', body='Notice', urgent=True, done=False, delivered=[])
            def logged():
                return [entry for entry in ok(rpc('history'))['events'] if entry['type'] == 'notice' and entry['title'] == 'Synthetic']
            snap = json.loads(journal.read_text())
            # The legacy suffix falls back to enqueue time when the period end is unknown.
            live = 'low-m120-' + str(int(time.time()-11))
            snap['outbox'] = [notice('test-legacy', 0), notice('old', -86410), notice('future', 86460), notice(live, -10),
                              dict(notice('expired-window', -10), validUntil=time.time()-1),
                              notice('low-weekly-' + str(int(time.time()-2)), -30),
                              notice('empty-session-' + str(int(time.time()-2)), -30),
                              notice('pending-abc-xyz-weekly-' + str(int(time.time()-2)), -30)]
            journal.write_text(json.dumps(snap))
            left = checkpoint()
            assert sorted(posts) == [0, 1, 2] and len(logged()) == 1
            assert len(left) == 1 and left[0]['id'] == live and left[0]['delivered'] == [phones[0]]
            codes[1] = 200
            assert checkpoint() == [] and posts[3:] == [1] and len(logged()) == 1
            assert ok(rpc('status'))['health']['receivers'] == 2
            print('PASS monitor notifications: expire stale work, count accepted, retry only missing, retire revoked')
            def registration(op, **params):
                wire = json.dumps(dict(v=1, op=op, params=params))
                r = subprocess.run([str(BIN), 'rpc'], input=wire, env=env, capture_output=True, text=True, timeout=10)
                assert json.loads(r.stdout)['ok']
            registration('push_unregister', device_id=phones[1])
            assert ok(rpc('status'))['health']['receivers'] == 1
            codes[0] = 410
            snap = json.loads(journal.read_text())
            snap['outbox'] = [notice('retry', -1), notice('clock', 300)]
            journal.write_text(json.dumps(snap))
            left = checkpoint()
            assert len(left) == 2 and left[0]['delivered'] == [] and len(logged()) == 1
            assert posts[4:] == [0] and ok(rpc('status'))['health']['receivers'] == 0
            registration('push_register', device_id=phones[0], token=tags[1], topic='com.example.kite', env='sandbox',
                         brief_key=base64.b64encode(os.urandom(32)).decode())
            left = checkpoint()
            assert len(left) == 1 and left[0]['id'] == 'clock' and posts[5:] == [1] and len(logged()) == 2
            print('PASS sole revoked phone: retain, resend once after registration, wait for clock recovery')

            exact = int(time.time()-5)
            snap = json.loads(journal.read_text())
            snap['outbox'] = [dict(notice('empty-m120-' + str(exact), -5), at=exact)]
            journal.write_text(json.dumps(snap))
            assert checkpoint() == [] and posts[6:] == [1], 'legacy enqueue timestamp equal to at'
            journal.unlink()
            end = int(time.time()) + 259200
            account(used=95, refuse=True, resets=end)
            ok(rpc('settings', host_id=host, set={'monitor': True, 'auto': True, 'notify_claude': False, 'quiet': False}))
            codes[1] = 503
            left = checkpoint()
            old = next(n for n in left if n['id'].startswith('refused-'))
            snap = json.loads(journal.read_text())
            old['validUntil'] = time.time()-1
            snap['outbox'] = [old]
            journal.write_text(json.dumps(snap))
            assert checkpoint() == []
            snap = json.loads(journal.read_text())
            assert 'refused' not in snap['announced']
            account(used=95, refuse=True, resets=end, ids=[2, 3])
            snap['retryAfter'] = 0
            journal.write_text(json.dumps(snap))
            new = next(n for n in checkpoint() if n['id'].startswith('refused-'))
            assert new['id'] != old['id'] and new['validUntil'] == end
            codes[1] = 200
            assert checkpoint() == []
            print('PASS expired undelivered refusal: retry after a different credit is chosen, same period')
            ok(rpc('settings', host_id=host, set={'auto': False, 'notify_low': False}))
            # Repeat with a partial receipt and a failed credit that expires
            # before the retry. The monitor is allowed to check in between.
            registration('push_register', device_id=phones[1], token=tags[0], topic='com.example.kite', env='sandbox',
                         brief_key=base64.b64encode(os.urandom(32)).decode())
            journal.unlink()
            account(used=95, refuse=True, resets=end)
            ok(rpc('settings', host_id=host, set={'auto': True}))
            codes[0] = 200; codes[1] = 503
            before = len(posts)
            left = checkpoint()
            old = next(n for n in left if n['id'].startswith('refused-'))
            assert old['delivered'] == [phones[1]] and sorted(posts[before:]) == [0, 1]
            snap = json.loads(journal.read_text())
            old['validUntil'] = time.time()-1
            snap['outbox'] = [old]
            journal.write_text(json.dumps(snap))
            before = len(posts)
            assert checkpoint() == [old] and len(posts) == before
            snap = json.loads(journal.read_text())
            account(used=95, refuse=True, resets=end, ids=[2, 3])
            snap['retryAfter'] = 0
            journal.write_text(json.dumps(snap))
            assert checkpoint() == [dict(old, validUntil=end)] and posts[before:] == [1]
            codes[1] = 200
            assert checkpoint() == [] and posts[before:] == [1, 1]
            attempts = len(calls('consume'))
            snap = json.loads(journal.read_text())
            snap['retryAfter'] = 0
            journal.write_text(json.dumps(snap))
            assert checkpoint() == [] and posts[before:] == [1, 1]
            assert len(calls('consume')) == attempts + 1
            registration('push_unregister', device_id=phones[1])
            ok(rpc('settings', host_id=host, set={'auto': False, 'notify_low': True}))
            print('PASS credit expired then denied: dormant partial receipt, retry only the missing phone')

            # Change settings while the first receiver's request is
            # outstanding. The other phone must observe the new policy,
            # and the actual 2xx must leave exactly one record.
            account(used=20)
            registration('push_register', device_id=phones[1], token=tags[0], topic='com.example.kite', env='sandbox',
                         brief_key=base64.b64encode(os.urandom(32)).decode())
            for mute in [True, False]:
                ok(rpc('settings', host_id=host, set={'notify_reset': True, 'quiet': False}))
                snap = json.loads(journal.read_text())
                snap['outbox'] = [dict(notice('reset-in-flight', -1), done=True, urgent=False)]
                journal.write_text(json.dumps(snap))
                start_count, accepted = len(posts), len(logged())
                hour = time.localtime().tm_hour
                change = {'notify_reset': False} if mute else {
                    'quiet': True, 'quiet_from': (hour-2)%24, 'quiet_to': (hour+2)%24}
                in_flight.append(lambda: ok(rpc('settings', host_id=host, set=change)))
                waiting = checkpoint()
                assert not in_flight and not delivery_errors and len(posts) == start_count + 1
                assert len(logged()) == accepted + 1
                if mute:
                    assert not waiting
                    ok(rpc('settings', host_id=host, set={'notify_reset': True}))
                    assert not checkpoint() and len(posts) == start_count + 1
                else:
                    assert len(waiting) == 1 and len(waiting[0]['delivered']) == 1
                    assert checkpoint() == waiting and len(posts) == start_count + 1
                    ok(rpc('settings', host_id=host, set={'quiet': False}))
                    assert not checkpoint() and sorted(posts[start_count:]) == [0, 1] and len(logged()) == accepted + 1
            # Another writer refreshes the body while the earlier POST
            # is waiting. An accepted device must not be notified twice.
            def edit_body():
                with open(journal.parent / 'state.lock', 'a') as handle:
                    fcntl.flock(handle, fcntl.LOCK_EX)
                    current = json.loads(journal.read_text())
                    current['outbox'][0]['body'] = 'Fresh reading'
                    temp = journal.with_suffix('.next')
                    temp.write_text(json.dumps(current))
                    temp.replace(journal)
            snap = json.loads(journal.read_text())
            snap['outbox'] = [notice('reset-updated', -1)]
            journal.write_text(json.dumps(snap))
            in_flight.append(edit_body)
            before, accepted = len(posts), len(logged())
            assert not checkpoint() and not in_flight and not delivery_errors
            assert sorted(posts[before:]) == [0, 1] and len(logged()) == accepted + 1
            assert not checkpoint() and len(posts) == before + 2
            # Temporarily use the previous unconsumed fixture. An
            # unconfirmed record is never automatically re-submitted.
            preserved = json.loads(journal.read_text())
            def total_notices():
                return sum(n['type'] == 'notice' for n in ok(rpc('history'))['events'])
            all_before = total_notices()
            snap = json.loads(journal.read_text())
            record = snap['redemption']
            record.update(status='unconfirmed', reportedUnconfirmed=True, requestedAt=time.time()-10,
                          beforeLeft=80, beforeCount=2, trigger='manual')
            record.pop('outcome', None)
            snap['outbox'] = [notice('unconfirmed-' + record['id'], -1)]
            journal.write_text(json.dumps(snap))
            in_flight.append(lambda: ok(rpc('settings', host_id=host, set={'notify_errors': False})))
            before, accepted, consumed = len(posts), len(logged()), len(calls('consume'))
            assert not checkpoint() and not in_flight and not delivery_errors
            held = json.loads(journal.read_text()).get('mutedUnconfirmed')
            assert held and len(held['delivered']) == 1 and len(posts) == before + 1
            assert len(logged()) == accepted + 1
            ok(rpc('settings', host_id=host, set={'notify_errors': True}))
            assert not checkpoint() and sorted(posts[before:]) == [0, 1]
            assert len(calls('consume')) == consumed
            assert total_notices() == all_before + 1
            journal.write_text(json.dumps(preserved))
            print('PASS pending notification: mute before 2xx, resume only on the second phone')
            # The second registration can disappear in flight too.
            def drop_other():
                other = phones[1] if posts[-1] == 1 else phones[0]
                registration('push_unregister', device_id=other)
            snap = json.loads(journal.read_text())
            snap['outbox'] = [notice('reset-unregister', -1)]
            journal.write_text(json.dumps(snap))
            in_flight.append(drop_other)
            before, accepted = len(posts), len(logged())
            assert not checkpoint() and not in_flight and not delivery_errors
            assert len(posts) == before + 1 and len(logged()) == accepted + 1
            registration('push_register', device_id=phones[0], token=tags[1], topic='com.example.kite', env='sandbox',
                         brief_key=base64.b64encode(os.urandom(32)).decode())
            registration('push_unregister', device_id=phones[1])
            print('PASS changing body or unregistering in flight: one receipt for each real acceptance')
            print('PASS mute or enter quiet hours mid-delivery: second receiver held, actual acceptance recorded once')

            # Use the real monitor, cache decoder, state lock and relay. No
            # login or external usage probe is needed in this temporary home.
            account(used=20)
            ok(rpc('settings', host_id=host, set={'notify_claude': True}))
            def claude_reading(used=None, stale=False):
                at = time.time()
                engine = dict(status='unavailable', reason='failed') if used is None else dict(
                    status='ok', fetched_at=at - (700 if stale else 0), stale=stale,
                    windows=[dict(kind='session', used_percent=used, resets_at=int(at) + 18000)])
                cache = dict(v=1, fetched_at=at, engines=dict(claude=engine, codex=dict(status='not_installed')))
                (state / 'account-usage.json').write_text(json.dumps(cache))
            codes[1] = 503
            before = len(posts)
            claude_reading(100)
            waiting = next(n for n in checkpoint() if n['id'].startswith('claude-session-empty-'))
            assert posts[before:] == [1] and waiting['verifiedAt'] >= time.time()-30
            claude_reading(0, stale=True)
            assert not checkpoint()[0].get('verifiedAt') and posts[before:] == [1]
            claude_reading()
            assert not checkpoint()[0].get('verifiedAt') and posts[before:] == [1]
            claude_reading(0)
            back = checkpoint()
            assert len(back) == 1 and back[0]['done'] and posts[before:] == [1, 1]
            snap = json.loads(journal.read_text())
            snap['outbox'][0].update(at=time.time()-9*3600, validUntil=time.time()-3*3600)
            journal.write_text(json.dumps(snap))
            codes[1] = 200
            claude_reading(70)
            assert checkpoint() == [] and posts[before:] == [1, 1, 1]
            assert checkpoint() == [] and posts[before:] == [1, 1, 1]
            codes[1] = 503
            claude_reading(100)
            assert any(n['id'].startswith('claude-') for n in checkpoint())
            ok(rpc('settings', host_id=host, set={'notify_claude': False}))
            snap = json.loads(journal.read_text())
            assert not snap['outbox'] and not any(k.startswith('claude-') for k in snap['announced'])
            codes[1] = 200
            print('PASS Claude real monitor: suspend stale or failed readings, renew after quiet hours, disable immediately')

            # A read can succeed while a necessary redemption cannot even
            # begin. Deliver already queued alerts; never consume across a bad lock.
            journal.unlink()
            (home / 'calls').write_text('')
            account(used=99)
            ok(rpc('settings', host_id=host, set={'monitor': True, 'auto': True, 'notify_claude': False, 'quiet': False}))
            snap = json.loads(journal.read_text())
            assert 'cooldownUntil' not in snap and 'redemption' not in snap
            snap['outbox'] = [notice('during-outage', -5)]
            journal.write_text(json.dumps(snap))
            redeem_lock = state / 'usage/redeem.lock'
            redeem_lock.unlink()
            redeem_lock.mkdir()
            accepted = len(logged())
            p = subprocess.Popen([str(BIN), 'usage-monitor'], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                failed = until('redemption lock', lambda: (h := ok(rpc('status'))['health'])['monitor_state'] == 'stale' and h)
                assert failed['error'] == 'usage_stale' and not failed['running'] and 'heartbeat' not in failed
                until('pending notice despite failure', lambda: len(logged()) == accepted + 1)
                assert not calls('consume')
                redeem_lock.rmdir()
                ok(rpc('settings', host_id=host, set={'warn': 20}))
                until('one confirmed reset', lambda: (r := ok(rpc('status')))['health']['running'] and
                      r.get('redemption', {}).get('status') == 'confirmed')
                assert len(calls('consume')) == 1 and len(logged()) == accepted + 1
                # With an unwritable journal the old heartbeat must not remain green.
                lock = state / 'usage/state.lock'
                lock.unlink()
                lock.mkdir()
                os.utime(state / 'usage/settings.json')
                assert p.wait(timeout=15) == 1
                assert ok(rpc('status'))['health']['monitor_state'] == 'stopped'
                lock.rmdir()
            finally:
                p.kill(); p.wait()
            print('PASS monitor: blocked redemption and live alert, one reset after repair, no green after journal loss')

            # A regular but unwritable journal during a read, or after the
            # previous failure was successfully persisted. No lost receipts.
            import stat
            for repeated in (False, True):
                for flag in ('reading', 'proceed'): (home / flag).unlink(missing_ok=True)
                account(pause=not repeated)
                snap = json.loads(journal.read_text())
                snap['outbox'] = [notice('first-ok' if repeated else 'pending-io', -2)]
                journal.write_text(json.dumps(snap))
                count = len(posts)
                if repeated:
                    read_lock.unlink(missing_ok=True)
                    read_lock.mkdir()
                p = subprocess.Popen([str(BIN), 'usage-monitor'], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                try:
                    if repeated:
                        until('first failure recorded', lambda: ok(rpc('status'))['health']['monitor_state'] == 'stale')
                        # Let the first delivery finish. Freeze only our child while
                        # installing the next fault, so it cannot race the file flags.
                        until('first alert delivered', lambda: not json.loads(journal.read_text())['outbox'])
                        assert len(posts) == count + 1
                        count = len(posts)
                        p.send_signal(signal.SIGSTOP)
                        assert os.WIFSTOPPED(os.waitpid(p.pid, os.WUNTRACED)[1])
                        snap = json.loads(journal.read_text())
                        assert snap['monitorCheckFailed']
                        snap['outbox'] = [notice('pending-again', -2)]
                        journal.write_text(json.dumps(snap))
                    else:
                        until('paused read', lambda: (home / 'reading').exists())
                    os.chflags(journal, stat.UF_IMMUTABLE)
                    (home / 'proceed').touch()
                    os.utime(state / 'usage/settings.json')
                    if repeated: p.send_signal(signal.SIGCONT)
                    assert p.wait(timeout=18) == 1
                    assert ok(rpc('status'))['health']['monitor_state'] == 'stopped'
                    assert len(posts) == count and len(calls('consume')) == 1
                finally:
                    p.kill(); p.wait()
                    os.chflags(journal, 0)
                    if repeated: read_lock.rmdir()
            print('PASS monitor: first and repeated journal failures stop before any further push')
        finally:
            relay.shutdown(); relay.server_close()
            ok(rpc('settings', host_id=host, set={'monitor': False}))

main()
