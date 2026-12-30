#!/usr/bin/env python3
"""account_usage: the helper reads the weekly and 5-hour limits of the Mac's Claude Code and Codex
accounts with each CLI's own read-only call, inside the managed server (Claude only there), keeps
only whitelisted fields, kills every CLI once it answered or at its deadline, caches the answer
(5 min ok / 60 s otherwise, `fresh` after 30 s), probes once at a time and falls back to the last
good answer. Fake CLIs and a fake tmux; nothing real runs."""
import json, os, pathlib, pwd, subprocess, sys, tempfile, time

BIN = pathlib.Path(__file__).resolve().parents[1] / '.build/debug/vibe-host'
SENTINEL = 'LEAKSENTINEL7731'


def prewarm(path):
    """First exec of a freshly written executable can take seconds on macOS (see hooks.py)."""
    try: subprocess.run([str(path), '--prewarm'], capture_output=True, timeout=30)
    except Exception: pass


# Claude Code and Codex in one: records argv and pid, answers according to $HOME/scenario-<kind>.
FAKE = r'''#!/usr/bin/env python3
import json, os, subprocess, sys, time
from pathlib import Path
if '--prewarm' in sys.argv: sys.exit(0)
home = Path(os.environ['HOME'])
kind = Path(sys.argv[0]).name
mode = (home / ('scenario-' + kind)).read_text().strip()
S = os.environ['FAKE_SENTINEL']
with open(home / 'calls', 'a') as f:
    f.write(json.dumps({'kind': kind, 'argv': sys.argv[1:], 'pid': os.getpid(), 'cwd': os.getcwd()}) + '\n')
def hang():
    child = subprocess.Popen(['/bin/sleep', '300'])
    with open(home / 'pids', 'a') as f: f.write('%d %d\n' % (os.getpid(), child.pid))
    time.sleep(300)
def out(obj):
    sys.stdout.write(json.dumps(obj) + '\n'); sys.stdout.flush()
if kind == 'claude' and sys.argv[1:3] == ['auth', 'status']:
    # Several lines, as the real one prints it, with what must never leave the runner.
    print(json.dumps({'loggedIn': mode != 'signed_out', 'authMethod': 'api_key' if mode == 'api_key' else 'claude.ai',
                      'apiProvider': 'firstParty', 'email': S + '@example.com', 'orgId': S, 'orgName': S}, indent=2))
    sys.exit(0)
if kind == 'claude':
    print('startup noise from a shell file')   # not JSON: skipped
    sys.stdout.flush()
    line = sys.stdin.readline()
    request = json.loads(line)
    rid = request['request_id']
    assert request['type'] == 'control_request' and request['request']['subtype'] == 'get_usage', request
    if mode == 'hang': hang()
    if mode == 'slow': time.sleep(1.5)
    if mode == 'garbage':
        print('{"type":"something_else"}'); print('not json'); sys.exit(0)
    if mode == 'unsupported':
        out({'type': 'control_response', 'response': {'subtype': 'error', 'request_id': rid, 'error_code': 'unsupported_request',
             'error': 'Unsupported control request subtype: get_usage'}})
    else:
        if mode in ('signed_out', 'api_key'):
            body = {'session': {'total_cost_usd': 0}, 'subscription_type': None, 'rate_limits_available': False, 'rate_limits': None}
        else:
            body = {'session': {'total_cost_usd': 0}, 'subscription_type': 'max', 'rate_limits_available': True,
                    'account_uuid': S, 'email': S, 'organization_uuid': S,
                    'rate_limits': {'five_hour': None,
                        'seven_day': {'utilization': 37, 'resets_at': '2026-11-23T00:59:59.561639+00:00', 'used_dollars': 12.5},
                        'limits': [
                            {'kind': 'weekly_all', 'group': 'weekly', 'percent': 37, 'severity': 'normal',
                             'resets_at': '2026-11-23T00:59:59.561639+00:00', 'scope': None, 'is_active': True},
                            {'kind': 'weekly_scoped', 'group': 'weekly', 'percent': 14.5, 'severity': 'normal',
                             'resets_at': '2026-11-23T00:59:59.561827+00:00',
                             'scope': {'model': {'id': S, 'display_name': 'Fable'}, 'surface': None}, 'is_active': False},
                            {'kind': 'brand_new_kind', 'percent': 50}],
                        'extra_usage': {'is_enabled': False, 'account': S},
                        'spend': {'used': {'amount_minor': 4242, 'currency': 'USD'}}}}
        out({'type': 'control_response', 'response': {'subtype': 'success', 'request_id': rid, 'response': body}})
    sys.stdin.read()   # like the real CLI with its input open: waits for more
    sys.exit(0)
# codex app-server
assert sys.argv[1] == 'app-server', sys.argv
for line in sys.stdin:
    message = json.loads(line)
    mid, method = message.get('id'), message.get('method')
    if method == 'initialize':
        out({'id': mid, 'result': {'userAgent': 'codex/0.171.0', 'codexHome': '/x'}})
    elif method == 'account/rateLimits/read':
        assert message['params'] == {'excludeResetCreditDetails': True}, message
        if mode == 'hang': hang()
        if mode == 'slow': time.sleep(1.5)
        if mode == 'ok' or mode == 'slow':
            out({'id': mid, 'result': {'ordinaryUsageAllowed': True, 'accountId': S, 'rateLimits': {
                'limitId': 'codex', 'limitName': None,
                'primary': {'usedPercent': 12, 'windowDurationMins': 300, 'resetsAt': 1795320000},
                'secondary': {'usedPercent': 68, 'windowDurationMins': 10080, 'resetsAt': 1795399762},
                'credits': {'hasCredits': True, 'unlimited': False, 'balance': S}, 'planType': 'pro'}}})
        elif mode == 'malformed':
            out({'id': mid, 'result': {'rateLimits': {'primary': {'usedPercent': 'lots', 'windowDurationMins': 10080},
                                                      'secondary': {'usedPercent': 5, 'windowDurationMins': 1440}}}})
        elif mode == 'unsupported':
            out({'id': mid, 'error': {'code': -32601, 'message': 'method not found'}})
        else:
            out({'id': mid, 'error': {'code': -32600, 'message': 'codex account authentication required to read rate limits'}})
    elif method == 'account/read':
        account = None if mode == 'signed_out' else {'type': 'apiKey' if mode == 'api_key' else 'chatgpt', 'email': S, 'planType': 'pro'}
        out({'id': mid, 'result': {'account': account, 'userId': S, 'requiresOpenaiAuth': True}})
# End of input: the real app-server exits too.
'''

# A running managed server: run-shell -b starts the command in the background, as tmux does.
TMUX = r'''#!/usr/bin/env python3
import os, subprocess, sys
from pathlib import Path
a = sys.argv
if '--prewarm' in a: sys.exit(0)
if 'show-options' in a: print('off\n4242 3.6b'); sys.exit(0)
if 'run-shell' in a:
    assert a[-2] == '-b', a
    with open(Path(os.environ['HOME'], 'run-shell'), 'a') as f: f.write(a[-1] + '\n')
    subprocess.Popen(['/bin/sh', '-c', a[-1]], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                     stderr=subprocess.DEVNULL, start_new_session=True)
    sys.exit(0)
sys.exit(1)
'''

CLAUDE_ARGV = ['-p', '--input-format', 'stream-json', '--output-format', 'stream-json', '--verbose', '--no-session-persistence',
               '--setting-sources', '', '--strict-mcp-config']


def alive(pid):
    try: os.kill(pid, 0); return True
    except ProcessLookupError: return False


def main():
    count = 0
    with tempfile.TemporaryDirectory(prefix='vt-usage-', dir='/tmp') as temp:
        root = pathlib.Path(temp); h = root / 'h'; h.mkdir(); b = h / 'bin'; b.mkdir()
        for name in ('claude', 'codex'):
            p = b / name; p.write_text(FAKE); p.chmod(0o700); prewarm(p)
        tmux = b / 'tmux-fake'; tmux.write_text(TMUX); tmux.chmod(0o700); prewarm(tmux)
        state = h / '.local/state/vibeterm'; state.mkdir(parents=True); state.chmod(0o700)
        cache = state / 'account-usage.json'
        socket = root / 's'; socket.write_text('')
        env = dict(os.environ, HOME=str(h), PATH=str(b) + ':/usr/bin:/bin', VIBETERM_STATE_DIR=str(state),
                   VIBETERM_TMUX_SOCKET=str(socket), VIBETERM_TMUX_BIN=str(tmux), VIBETERM_HELPER_BIN=str(BIN),
                   FAKE_SENTINEL=SENTINEL)
        for key in ('TMUX', 'ZDOTDIR', 'VIBETERM_TEST_USAGE_SECONDS', 'VIBETERM_AGENT_CACHE'): env.pop(key, None)
        startup = 'export PATH="' + str(b) + ':/usr/bin:/bin:/usr/sbin:/sbin"\n'
        (h / '.zshrc').write_text(startup); (h / '.bash_profile').write_text(startup)
        shell = pwd.getpwuid(os.getuid()).pw_shell or '/bin/zsh'

        def agents(claude=True, codex=True):
            """Agent discovery's own cache, so no shell is asked (a missing agent: missing_until)."""
            now = time.time()
            found = {k: 'interactive' for k, v in (('claude', claude), ('codex', codex)) if v}
            record = {'v': 1, 'shell': shell, 'at': now, 'agents': found}
            if len(found) < 2: record['missing_until'] = now + 50
            (state / 'agents.json').write_text(json.dumps(record))

        def scenario(claude, codex=None):
            (h / 'scenario-claude').write_text(claude); (h / 'scenario-codex').write_text(codex or claude)

        def request(params=None):
            return json.dumps({'v': 1, 'op': 'account_usage', 'params': params or {}})

        def rpc(params=None, extra_env=None):
            p = subprocess.run([str(BIN), 'rpc'], input=request(params), text=True, capture_output=True,
                               env=dict(env, **(extra_env or {})), timeout=90)
            check(p.stdout.count('\n') == 1 and SENTINEL not in p.stdout, 'one JSON line, nothing of the account in it: %r' % p.stdout)
            return json.loads(p.stdout)

        def result(r):
            check(r.get('ok') is True, 'account_usage answered: %r' % r)
            return r['result']

        def calls():
            path = h / 'calls'
            if not path.exists(): return []
            lines = [json.loads(x) for x in path.read_text().splitlines()]
            path.unlink()
            return lines

        def kinds(c): return sorted(x['kind'] + (':auth' if x['argv'][:2] == ['auth', 'status'] else '') for x in c)

        def age(seconds):
            """Moves the cached answer back in time, as if it had been fetched `seconds` ago."""
            data = json.loads(cache.read_text())
            data['fetched_at'] -= seconds
            for e in data['engines'].values():
                if 'fetched_at' in e: e['fetched_at'] -= seconds
            fd = os.open(cache, os.O_WRONLY | os.O_TRUNC); os.write(fd, json.dumps(data).encode()); os.close(fd)

        def check(ok, msg):
            nonlocal count
            if not ok: print('FAIL', msg); sys.exit(1)
            count += 1

        def leftovers():
            d = state / 'account-usage'
            return [x.name for x in d.iterdir()] if d.exists() else []

        def no_leak():
            for path in state.rglob('*'):
                if path.is_file(): check(SENTINEL not in path.read_text(errors='replace'), 'nothing of the account in %s' % path)

        # Both signed in.
        agents(); scenario('ok')
        started = time.time()
        r = result(rpc())
        claude, codex = r['engines']['claude'], r['engines']['codex']
        check(claude['status'] == 'ok' and claude['plan'] == 'max' and 'reason' not in claude and 'stale' not in claude, 'claude ok: %r' % claude)
        check(claude['windows'] == [
            {'kind': 'weekly', 'used_percent': 37, 'resets_at': 1795395600, 'window_minutes': 10080},
            {'kind': 'weekly_model', 'label': 'Fable', 'used_percent': 14.5, 'resets_at': 1795395600, 'window_minutes': 10080}],
            'claude windows from limits[] (ISO reset times, fractions kept, unknown kinds left out): %r' % claude['windows'])
        check(codex['status'] == 'ok' and codex['plan'] == 'pro', 'codex ok: %r' % codex)
        check(codex['windows'] == [
            {'kind': 'weekly', 'used_percent': 68, 'resets_at': 1795399762, 'window_minutes': 10080},
            {'kind': 'session', 'used_percent': 12, 'resets_at': 1795320000, 'window_minutes': 300}],
            'codex windows by length, not by position: %r' % codex['windows'])
        check(abs(r['fetched_at'] - time.time()) < 30 and claude['fetched_at'] == r['fetched_at'] == codex['fetched_at'], 'fetched_at')
        check(set(r) == {'fetched_at', 'engines'} and set(r['engines']) == {'claude', 'codex'}, 'reply shape: %r' % r)
        check(set(claude) == {'status', 'plan', 'windows', 'fetched_at'}, 'only whitelisted fields: %r' % sorted(claude))
        c = calls()
        check(kinds(c) == ['claude', 'codex'], 'one get_usage, one app-server: %r' % c)
        check(next(x for x in c if x['kind'] == 'claude')['argv'] == CLAUDE_ARGV, 'claude: no settings, hooks or MCP: %r' % c)
        check(next(x for x in c if x['kind'] == 'codex')['argv'] == ['app-server', '-c', 'mcp_servers={}'], 'codex: app-server without MCP servers')
        check(all(pathlib.Path(x['cwd']).name == 'work' for x in c), 'CLIs run in an empty directory')
        check(all(not alive(x['pid']) for x in c), 'both CLIs were killed once they answered (their input stays open)')
        shellcmd = (h / 'run-shell').read_text().splitlines()
        check(len(shellcmd) == 1 and shellcmd[0].startswith('exec </dev/null >/dev/null 2>&1; ') and ' usage-runner ' in shellcmd[0]
              and shellcmd[0].endswith('; exit 0'), 'one quiet runner inside the managed server: %r' % shellcmd)
        check(time.time() - started < 15, 'answered quickly')
        check(oct(cache.stat().st_mode & 0o777) == '0o600', 'cache 0600')
        check(leftovers() == [], 'request directory removed: %r' % leftovers())
        no_leak()

        # Cache: reused (no CLI), `fresh` honoured only after 30 s; ok answers stay 5 minutes.
        again = result(rpc())
        check(again == r and calls() == [], 'second call from the cache')
        check(result(rpc({'fresh': True})) == r and calls() == [], 'fresh within 30 s: the cache')
        age(40)
        check(result(rpc())['fetched_at'] == r['fetched_at'] - 40 and calls() == [], 'an ok answer 40 s old still serves')
        newer = result(rpc({'fresh': True}))
        c = calls(); check(kinds(c) == ['claude', 'codex'] and newer['fetched_at'] > r['fetched_at'], 'fresh after 30 s probes again: %r %r' % (c, newer))
        age(299); check(calls() == [] and result(rpc()) and calls() == [], 'just under 5 minutes: cached')
        age(2); result(rpc())
        check(kinds(calls()) == ['claude', 'codex'], 'over 5 minutes: probed again')

        # Signed out: get_usage has no limits; Claude's own status says signed out. 60 s cache.
        scenario('signed_out'); age(400)
        r = result(rpc())
        check(r['engines'] == {'claude': {'status': 'signed_out'}, 'codex': {'status': 'signed_out'}}, 'both signed out, no numbers: %r' % r)
        check(kinds(calls()) == ['claude', 'claude:auth', 'codex'], 'claude auth status asked only now')
        age(50); result(rpc()); check(calls() == [], 'not ok: cached for 60 s')
        age(11); result(rpc()); check(len(calls()) == 3, 'after 60 s: probed again')
        no_leak()

        # API keys: no subscription limits to show.
        scenario('api_key'); age(100)
        r = result(rpc())
        check(r['engines'] == {'claude': {'status': 'unavailable', 'reason': 'api_key'}, 'codex': {'status': 'unavailable', 'reason': 'api_key'}},
              'api keys: %r' % r)
        calls()

        # CLIs from before the call.
        scenario('unsupported'); age(100)
        r = result(rpc())
        check(r['engines'] == {'claude': {'status': 'unavailable', 'reason': 'unsupported_cli'},
                               'codex': {'status': 'unavailable', 'reason': 'unsupported_cli'}}, 'unsupported CLIs: %r' % r)
        check(kinds(calls()) == ['claude', 'codex'], 'no status call for an old CLI')

        # Malformed answers: failed, nothing invented (a non-number percentage, a 1-day window).
        scenario('garbage', 'malformed'); age(100)
        r = result(rpc())
        check(r['engines'] == {'claude': {'status': 'unavailable', 'reason': 'failed'}, 'codex': {'status': 'unavailable', 'reason': 'failed'}},
              'malformed: %r' % r)
        calls()

        # Timeouts with nothing kept: unavailable/timeout; every process of the CLIs is gone.
        (h / 'pids').unlink(missing_ok=True)
        scenario('hang'); age(100)
        started = time.time()
        r = result(rpc(extra_env={'VIBETERM_TEST_USAGE_SECONDS': '2'}))
        took = time.time() - started
        check(r['engines'] == {'claude': {'status': 'unavailable', 'reason': 'timeout'}, 'codex': {'status': 'unavailable', 'reason': 'timeout'}},
              'timeouts: %r' % r)
        check(took < 7, 'the deadline holds (%.1f s)' % took)
        time.sleep(0.5)
        pids = [int(x) for x in (h / 'pids').read_text().split()]
        check(len(pids) == 4 and not any(alive(p) for p in pids), 'the CLIs and their children were killed: %r' % pids)
        check(leftovers() == [], 'request directory removed')
        calls()

        # Stale: a failure after an ok answer keeps the ok answer, marked stale with the reason.
        scenario('ok'); age(400); good = result(rpc()); calls()
        scenario('hang', 'ok'); age(61)
        r = result(rpc({'fresh': True}, extra_env={'VIBETERM_TEST_USAGE_SECONDS': '2'}))
        stale = r['engines']['claude']
        check(stale['status'] == 'ok' and stale.get('stale') is True and stale['reason'] == 'timeout'
              and stale['windows'] == good['engines']['claude']['windows'] and stale['fetched_at'] == good['fetched_at'] - 61,
              'claude: the last answer, stale: %r' % stale)
        check(r['engines']['codex']['fetched_at'] == r['fetched_at'] and 'stale' not in r['engines']['codex'], 'codex: fresh')
        age(61); r = result(rpc({'fresh': True}, extra_env={'VIBETERM_TEST_USAGE_SECONDS': '2'}))
        check(r['engines']['claude'].get('stale') is True and r['engines']['claude']['fetched_at'] == good['fetched_at'] - 122,
              'a stale answer stays stale with its own time')
        age(86_400); r = result(rpc(extra_env={'VIBETERM_TEST_USAGE_SECONDS': '2'}))
        check(r['engines']['claude'] == {'status': 'unavailable', 'reason': 'timeout'}, 'not kept past a day: %r' % r['engines']['claude'])
        calls()

        # One probe at a time: three callers, one probe; all three get the same answer.
        scenario('slow'); age(400)
        procs = [subprocess.Popen([str(BIN), 'rpc'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env) for _ in range(3)]
        outs = [p.communicate(request({'fresh': True}), timeout=60)[0] for p in procs]
        answers = [result(json.loads(o)) for o in outs]
        check(kinds(calls()) == ['claude', 'codex'], 'single flight: one probe for three callers')
        check(answers[0] == answers[1] == answers[2] and answers[0]['engines']['claude']['status'] == 'ok', 'the same answer for all')

        # Not installed: from agent discovery, no CLI started.
        agents(codex=False); scenario('ok'); age(400)
        r = result(rpc())
        check(r['engines']['codex'] == {'status': 'not_installed'} and r['engines']['claude']['status'] == 'ok', 'codex not installed: %r' % r)
        check(kinds(calls()) == ['claude'], 'codex never started')
        agents(claude=False, codex=False); age(400)
        r = result(rpc())
        check(r['engines'] == {'claude': {'status': 'not_installed'}, 'codex': {'status': 'not_installed'}} and calls() == [],
              'neither installed: nothing runs')
        (h / 'run-shell').unlink()

        # No managed server: Claude is not asked from SSH; Codex runs from a detached runner.
        agents(); socket.unlink(); age(400)
        r = result(rpc())
        check(r['engines']['claude'] == {'status': 'unavailable', 'reason': 'service_not_running'}, 'claude needs the service: %r' % r)
        check(r['engines']['codex']['status'] == 'ok', 'codex read without the server: %r' % r)
        check(kinds(calls()) == ['codex'] and not (h / 'run-shell').exists(), 'claude not started, tmux not asked')
        socket.write_text('')

        # Parameters.
        for bad in ({'fresh': 'yes'}, {'fresh': 1}, {'other': True}):
            r = rpc(bad)
            check(r.get('ok') is False and r['error']['code'] == 'bad_request', 'bad params %r: %r' % (bad, r))

        # A damaged cache is not served (and not trusted for stale answers): probed again.
        fd = os.open(cache, os.O_WRONLY | os.O_TRUNC); os.write(fd, b'{"v":1,"fetched_at":9e12,"engines":{"claude":{"status":"ok"}}}'); os.close(fd)
        r = result(rpc())
        check(r['engines']['claude']['status'] == 'ok' and len(calls()) == 2, 'a damaged cache is replaced')
        # A valid file written before clock rollback used to be served indefinitely.
        age(-86400)
        r = result(rpc())
        check(r['fetched_at'] <= time.time() + 1 and len(calls()) == 2, 'future answer is not a cache hit under the lock')
        changed = json.loads(cache.read_text())
        changed['engines']['codex']['fetched_at'] += 600
        cache.write_text(json.dumps(changed))
        result(rpc())
        check(len(calls()) == 2, 'future per-engine reading is not current')
        age(10)
        changed = json.loads(cache.read_text())
        changed['engines']['codex']['windows'][0]['resets_at'] = int(time.time()) - 3
        cache.write_text(json.dumps(changed))
        result(rpc())
        check(len(calls()) == 2, 'refresh on a reset boundary inside the cache lifetime')
        import fcntl
        age(500)
        before = cache.read_bytes()
        with (state / 'account-usage.lock').open('r+') as lock:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
            kept = result(rpc())
        check(all(e.get('stale') and e.get('reason') == 'timeout' for e in kept['engines'].values()), 'timeout is not a fresh reading')
        check(before == cache.read_bytes() and not calls(), 'a contending reader cannot replace the cache')
        no_leak()
        check(leftovers() == [], 'nothing left in the request folder')
    print('account_usage: %d checks passed' % count)


if __name__ == '__main__':
    main()
