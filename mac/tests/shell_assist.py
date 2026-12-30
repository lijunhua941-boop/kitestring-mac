#!/usr/bin/env python3
"""shell_assist: the helper runs the user's own Claude Code / Codex once with every acting
capability off, user text on stdin only, in its own process group with a hard deadline and a
cancel path, and returns one parsed suggestion. Fake CLIs and a fake tmux; nothing real runs."""
import json, os, pathlib, signal, subprocess, sys, tempfile, time, uuid

BIN = pathlib.Path(__file__).resolve().parents[1] / '.build/debug/vibe-host'


def prewarm(path):
    """First exec of a freshly written executable can take seconds on macOS (see hooks.py)."""
    try: subprocess.run([str(path), '--prewarm'], capture_output=True, timeout=30)
    except Exception: pass


# Records argv, cwd and stdin, then answers according to $HOME/scenario.
FAKE = r'''#!/usr/bin/env python3
import json, os, subprocess, sys, time
from pathlib import Path
if '--prewarm' in sys.argv: sys.exit(0)
home = Path(os.environ['HOME'])
kind = Path(sys.argv[0]).name
mode = (home / 'scenario').read_text().strip()
if kind == 'claude' and sys.argv[1:3] == ['auth', 'status']:
    plan = {'team': 'team', 'unknownplan': None}.get(mode, 'max')
    method = 'api_key' if mode == 'apikey' else 'claude.ai'
    print(json.dumps({'loggedIn': True, 'authMethod': method, 'apiProvider': 'firstParty', 'email': 'someone@example.com',
                      'orgId': 'x', 'orgName': 'x', 'subscriptionType': plan}))
    sys.exit(0)
if kind == 'codex' and sys.argv[1:3] == ['features', 'list']:
    if mode == 'badformat':
        print('shell_tool\nunified_exec\ncode_mode_host'); sys.exit(0)
    if mode == 'nofeatures': sys.exit(1)
    if mode == 'missingshell':
        print('code_mode_host                 stable             true\nunified_exec                   stable             true'); sys.exit(0)
    print('code_mode_host                 stable             true\nshell_tool                     stable             true\n'
          'unified_exec                   stable             true\nbrowser_use                    stable             false\n'
          'fast_mode                      stable             true\nhooks                          removed            false\n'
          'guardianv2.thread_context      removed            false\nmcp-x                          under development  false')
    sys.exit(0)
data = sys.stdin.read()
with open(home / 'calls', 'a') as f:
    f.write(json.dumps({'kind': kind, 'argv': sys.argv[1:], 'stdin': data, 'cwd': os.getcwd(),
                        'cwd_entries': sorted(os.listdir('.'))}) + '\n')
if mode == 'hang':
    child = subprocess.Popen(['/bin/sleep', '300'])
    (home / 'pids').write_text('%d %d' % (os.getpid(), child.pid))
    (home / ('pids-' + Path(os.getcwd()).parent.name)).write_text('%d %d' % (os.getpid(), child.pid))
    time.sleep(300)
if mode == 'logged_out':
    sys.stderr.write('Invalid API key. Please run /login\n'); sys.exit(1)
if mode == 'unknown_option':
    sys.stderr.write("error: unknown option '--setting-sources'\n"); sys.exit(1)
answer = {'fenced': 'Sure.\n```json\n{"command": "ls -lS", "explanation": "按大小排序 {a}", "risk": "low"}\n```',
          'plain': '{"command":"rm -rf build","explanation":"delete build","risk":"high"}',
          'garbage': 'I cannot help with that.'}.get(mode, '')
if kind == 'codex':
    Path(sys.argv[sys.argv.index('-o') + 1]).write_text(answer)
else:
    sys.stdout.write(answer)
'''

# A running managed server whose run-shell -b starts the command in the background, as tmux does.
TMUX = r'''#!/usr/bin/env python3
import os, subprocess, sys
from pathlib import Path
a = sys.argv
if '--prewarm' in a: sys.exit(0)
if 'show-options' in a: print('0'); print('123 3.6a'); sys.exit(0)
if 'run-shell' in a:
    assert a[-2] == '-b', a
    Path(os.environ['HOME'], 'run-shell').write_text(a[-1])
    subprocess.Popen(['/bin/sh', '-c', a[-1]], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                     stderr=subprocess.DEVNULL, start_new_session=True)
    sys.exit(0)
sys.exit(1)
'''

CLAUDE_ARGV = ['-p', '--safe-mode', '--setting-sources', '', '--strict-mcp-config', '--disable-slash-commands', '--tools', '',
               '--output-format', 'text', '--no-session-persistence', '--model', 'haiku']


def alive(pid):
    try: os.kill(pid, 0); return True
    except ProcessLookupError: return False


def main():
    count = 0
    with tempfile.TemporaryDirectory(prefix='vt-assist-', dir='/tmp') as temp:
        root = pathlib.Path(temp); h = root / 'h'; h.mkdir(); b = h / 'bin'; b.mkdir()
        for name in ('claude', 'codex'):
            p = b / name; p.write_text(FAKE); p.chmod(0o700); prewarm(p)
        tmux = b / 'tmux-fake'; tmux.write_text(TMUX); tmux.chmod(0o700); prewarm(tmux)
        state = h / '.local/state/vibeterm'; assist = state / 'assist'
        socket = root / 's'
        env = dict(os.environ, HOME=str(h), PATH=str(b) + ':/usr/bin:/bin', VIBETERM_STATE_DIR=str(state),
                   VIBETERM_TMUX_SOCKET=str(socket), VIBETERM_TMUX_BIN=str(tmux), VIBETERM_HELPER_BIN=str(BIN),
                   VIBETERM_CLAUDE_MANAGED_DIR=str(root / 'managed'), VIBETERM_CLAUDE_MANAGED_PREFS=str(root / 'prefs'))
        for key in ('TMUX', 'ZDOTDIR', 'VIBETERM_ASSIST_DEADLINE'): env.pop(key, None)
        startup = 'export PATH="' + str(b) + ':/usr/bin:/bin:/usr/sbin:/sbin"\n'
        (h / '.zshrc').write_text(startup); (h / '.bash_profile').write_text(startup)

        def request(op='shell_assist', **params):
            return json.dumps({'v': 1, 'op': op, 'params': params})

        def rpc(op='shell_assist', extra_env=None, **params):
            p = subprocess.run([str(BIN), 'rpc'], input=request(op, **params), text=True, capture_output=True,
                               env=dict(env, **(extra_env or {})), timeout=150)
            return json.loads(p.stdout)

        def calls():
            path = h / 'calls'
            if not path.exists(): return []
            lines = [json.loads(x) for x in path.read_text().splitlines()]
            path.unlink()
            return lines

        def check(ok, msg):
            nonlocal count
            if not ok: print('FAIL', msg); sys.exit(1)
            count += 1

        def leftovers():
            return [x for x in assist.iterdir() if x.name != '.lock'] if assist.exists() else []

        secret = 'MY-PRIVATE-PATH-7731'
        # Server stopped: Codex runs from a detached runner; Claude asks for the session service.
        (h / 'scenario').write_text('fenced')
        r = rpc(mode='fix', text='ls  -lS ' + secret, provider='codex', cwd='/tmp')
        check(r.get('ok') and r['result'] == {'command': 'ls -lS', 'explanation': '按大小排序 {a}', 'risk': 'low', 'provider': 'codex'},
              'codex answer (text and code fence around the JSON) is parsed: %r' % r)
        c = calls()
        check(len(c) == 1 and c[0]['kind'] == 'codex', 'one codex run')
        argv = c[0]['argv']
        check(argv[:3] == ['exec', '--ignore-user-config', '--ignore-rules'], 'codex: no user config or rules: %r' % argv)
        disabled = [argv[i + 1] for i, x in enumerate(argv) if x == '--disable']
        check(disabled == ['browser_use', 'code_mode_host', 'shell_tool', 'unified_exec'],
              'codex: every acting capability this Codex knows is switched off, enabled or not; removed ones skipped: %r' % disabled)
        check(argv[argv.index('--sandbox') + 1] == 'read-only' and 'web_search="disabled"' in argv and '--ephemeral' in argv
              and '--output-schema' in argv and argv[-1] == '-', 'codex: read-only, no web search, schema, prompt on stdin: %r' % argv)
        check(secret not in ' '.join(argv) and secret in c[0]['stdin'], 'user text only on stdin, never in argv')
        check(pathlib.Path(c[0]['cwd']).name == 'work' and c[0]['cwd_entries'] == [],
              'the CLI runs in an empty directory (no project instructions): %r' % c[0]['cwd'])
        check('/tmp' in c[0]['stdin'] and 'ONE shell command' in c[0]['stdin'], 'fix prompt carries cwd and instructions')
        check(leftovers() == [], 'request directory removed')

        r = rpc(mode='intent', text='open grok', provider='claude')
        check(not r.get('ok') and r['error']['code'] == 'auth_needs_service', 'claude needs the session service: %r' % r)
        check(calls() == [] and leftovers() == [], 'claude not started without the service')

        (h / 'scenario').write_text('nofeatures')
        r = rpc(mode='fix', text='ls', provider='codex')
        check(not r.get('ok') and r['error']['code'] == 'assist_cli_unsupported',
              'without `codex features list` the request is refused, not run with tools: %r' % r)
        check(calls() == [], 'codex never started without its capability list')
        (h / 'scenario').write_text('missingshell')
        r = rpc(mode='fix', text='ls', provider='codex')
        check(not r.get('ok') and r['error']['code'] == 'assist_cli_unsupported' and calls() == [],
              'a capability list without the shell tools is refused: %r' % r)
        (h / 'scenario').write_text('badformat')
        r = rpc(mode='fix', text='ls', provider='codex')
        check(not r.get('ok') and r['error']['code'] == 'assist_cli_unsupported' and calls() == [],
              'a capability list in an unexpected format is refused: %r' % r)

        # A cancel that arrives before the request registers is honoured.
        early = str(uuid.uuid4())
        r = rpc('shell_assist_cancel', id=early)
        check(r.get('ok') and r['result'] == {'cancelled': True}, 'early cancel recorded: %r' % r)
        (h / 'scenario').write_text('fenced')
        r = rpc(id=early, mode='fix', text='ls', provider='codex')
        check(not r.get('ok') and r['error']['code'] == 'assist_cancelled' and calls() == [], 'cancelled before it started: %r' % r)

        # Server running: the runner starts through run-shell -b inside it.
        socket.write_text('')
        (h / 'scenario').write_text('plain')
        r = rpc(mode='intent', text='clean the build folder ' + secret, provider='claude')
        check(r.get('ok') and r['result']['command'] == 'rm -rf build' and r['result']['risk'] == 'high' and r['result']['provider'] == 'claude',
              'claude answer via the managed server: %r' % r)
        c = calls()
        check(len(c) == 1 and c[0]['argv'] == CLAUDE_ARGV, 'claude: no tools, settings, hooks, MCP or skills: %r' % (c and c[0]['argv']))
        check(pathlib.Path(c[0]['cwd']).name == 'work' and c[0]['cwd_entries'] == [], 'claude runs in an empty directory')
        check(secret in c[0]['stdin'] and 'describes what the user wants' in c[0]['stdin'], 'intent prompt on stdin')
        shell = (h / 'run-shell').read_text()
        check(secret not in shell and shell.startswith("exec '" + str(BIN) + "' assist-runner "), 'tmux command text has no user text: %r' % shell)

        r = rpc(mode='intent', text='x', provider='auto')
        check(r.get('ok') and r['result']['provider'] == 'claude', 'auto prefers Claude Code when present')
        calls()

        # Only personal claude.ai plans: organisation and API accounts may carry server policy.
        for scenario in ('team', 'apikey', 'unknownplan'):
            (h / 'scenario').write_text(scenario)
            r = rpc(mode='intent', text='x', provider='claude')
            check(not r.get('ok') and r['error']['code'] == 'assist_policy_hooks' and calls() == [],
                  '%s account refused before the model runs: %r' % (scenario, r))
        check(not list(assist.glob('*/account.json')), 'the account status (with the e-mail) is not kept')
        (h / 'scenario').write_text('plain')

        # Managed Claude Code policy that could run hooks: Claude is refused, Codex still works.
        managed = root / 'managed'; managed.mkdir()
        (managed / 'managed-settings.json').write_text('{"permissions": {"deny": ["Bash"]}}')
        r = rpc(mode='intent', text='x', provider='claude')
        check(r.get('ok'), 'managed settings without hooks are fine: %r' % r); calls()
        (managed / 'managed-settings.d').mkdir()
        (managed / 'managed-settings.d' / '10-hooks.json').write_text('{"hooks": {"UserPromptSubmit": []}}')
        r = rpc(mode='intent', text='x', provider='claude')
        check(not r.get('ok') and r['error']['code'] == 'assist_policy_hooks' and calls() == [], 'managed hooks refuse Claude: %r' % r)
        r = rpc(mode='intent', text='x', provider='codex')
        check(r.get('ok') and r['result']['provider'] == 'codex', 'codex unaffected by Claude policy: %r' % r); calls()
        (managed / 'managed-settings.d' / '10-hooks.json').unlink()
        prefs = root / 'prefs'; prefs.mkdir(); (prefs / 'com.anthropic.claudecode.plist').write_text('')
        r = rpc(mode='intent', text='x', provider='claude')
        check(not r.get('ok') and r['error']['code'] == 'assist_policy_hooks', 'a configuration profile refuses Claude: %r' % r)
        (prefs / 'com.anthropic.claudecode.plist').unlink()

        for scenario, code in (('garbage', 'assist_failed'), ('logged_out', 'assist_not_signed_in'),
                               ('unknown_option', 'assist_cli_unsupported')):
            (h / 'scenario').write_text(scenario)
            r = rpc(mode='fix', text='ls', provider='claude')
            check(not r.get('ok') and r['error']['code'] == code, '%s is reported as %s: %r' % (scenario, code, r))
            calls()

        # Deadline: the whole process group goes, including what the CLI started.
        (h / 'scenario').write_text('hang')
        started = time.time()
        r = rpc(mode='fix', text='ls', provider='codex', extra_env={'VIBETERM_ASSIST_DEADLINE': '3'})
        check(not r.get('ok') and r['error']['code'] == 'assist_timeout' and time.time() - started < 20, 'deadline reported: %r' % r)
        pids = [int(x) for x in (h / 'pids').read_text().split()]
        time.sleep(0.3)
        check(not any(alive(p) for p in pids), 'after the deadline the CLI and its child are gone: %r' % pids)
        check(leftovers() == [], 'timed-out request directory removed')
        calls(); (h / 'pids').unlink()

        # Cancel from the phone, and the concurrency limit.
        # Three at once: the limit is taken under a lock, so exactly one is turned away.
        trio = [str(uuid.uuid4()) for _ in range(3)]
        launched = [subprocess.Popen([str(BIN), 'rpc'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env)
                    for _ in trio]
        for p, i in zip(launched, trio):
            p.stdin.write(request(id=i, mode='intent', text='y', provider='codex')); p.stdin.close()
        for _ in range(300):
            if len((h / 'calls').read_text().splitlines() if (h / 'calls').exists() else []) == 2: break
            time.sleep(0.05)
        time.sleep(0.5)
        busy = [i for p, i in zip(launched, trio) if p.poll() is not None]
        check(len(busy) == 1 and json.loads(launched[trio.index(busy[0])].stdout.read())['error']['code'] == 'assist_busy',
              'exactly one of three simultaneous requests is turned away: %r' % busy)
        ids = [i for i in trio if i not in busy]
        running = [p for p, i in zip(launched, trio) if i not in busy]
        pids = [int(x) for x in (h / 'pids').read_text().split()]
        started = time.time()
        for i in ids:
            r = rpc('shell_assist_cancel', id=i)
            check(r.get('ok') and r['result'] == {'cancelled': True}, 'cancel accepted: %r' % r)
        answers = [json.loads(p.stdout.read()) for p in running]
        for p in running: p.wait(timeout=10)
        check(all(not a.get('ok') and a['error']['code'] == 'assist_cancelled' for a in answers) and time.time() - started < 5,
              'cancelled requests answer promptly: %r' % answers)
        time.sleep(0.3)
        check(not any(alive(p) for p in pids), 'cancel stops the CLI and its child: %r' % pids)
        check(leftovers() == [], 'cancelled request directories removed')
        # A late cancel cannot be told from an early one: it leaves a tombstone that blocks nothing
        # (not counted as running) and is swept like any finished request.
        r = rpc('shell_assist_cancel', id=ids[0])
        tomb = assist / ids[0]
        check(r.get('ok') and tomb.is_dir() and (tomb / 'cancel').exists() and not (tomb / 'in').exists(), 'late cancel: tombstone only')
        (h / 'scenario').write_text('plain')
        r = rpc(mode='fix', text='ls', provider='codex')
        check(r.get('ok'), 'a tombstone does not hold a request slot: %r' % r)
        (tomb / 'cancel').unlink(); tomb.rmdir()
        calls()

        # A cancelled request keeps its slot until its runner has reaped the CLI.
        (h / 'scenario').write_text('hang')
        pair = [str(uuid.uuid4()) for _ in range(2)]
        procs = [subprocess.Popen([str(BIN), 'rpc'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env) for _ in pair]
        for p, i in zip(procs, pair):
            p.stdin.write(request(id=i, mode='intent', text='y', provider='codex')); p.stdin.close()
        for _ in range(300):
            if all((assist / i / 'group').exists() for i in pair) and len(calls_seen := ((h / 'calls').read_text().splitlines() if (h / 'calls').exists() else [])) == 2: break
            time.sleep(0.05)
        runner = int((assist / pair[0] / 'runner').read_text().split()[0])
        os.kill(runner, signal.SIGSTOP)
        rpc('shell_assist_cancel', id=pair[0])
        r = rpc(mode='intent', text='z', provider='codex')
        check(not r.get('ok') and r['error']['code'] == 'assist_busy', 'a cancelled but unreaped request still holds its slot: %r' % r)
        os.kill(runner, signal.SIGCONT)
        procs[0].wait(timeout=20)
        # A runner that dies leaves its group: the sweep ends it after the deadline.
        runner = int((assist / pair[1] / 'runner').read_text().split()[0])
        group = int((assist / pair[1] / 'group').read_text().split()[0])
        leader, child = [int(x) for x in (h / ('pids-' + pair[1])).read_text().split()]
        check(leader == group, 'fixture: the CLI leads its recorded group')
        # Runner and leader both die; only the leader's child is left in the group.
        os.kill(runner, signal.SIGKILL); os.kill(leader, signal.SIGKILL); time.sleep(0.3)
        check(alive(child) and not alive(leader), 'fixture: an orphan child outlives runner and leader')
        os.utime(assist / pair[1], (time.time() - 3600, time.time() - 3600))
        (h / 'scenario').write_text('plain')
        r = rpc(mode='fix', text='ls', provider='codex')
        time.sleep(0.5)
        check(r.get('ok') and not alive(child), 'the sweep ends what is left of a dead runner\'s group: %r' % r)
        procs[1].kill(); procs[1].wait()
        for i in pair:
            if (assist / i).exists():
                os.utime(assist / i, (time.time() - 3600, time.time() - 3600))
        rpc(mode='fix', text='ls', provider='codex')
        check(not any((assist / i).exists() for i in pair), 'both swept once nothing uses them')
        calls()

        # Stale directories from a vanished phone are swept; a young unfinished one is kept.
        stale = assist / str(uuid.uuid4()); stale.mkdir(parents=True); (stale / 'done').write_text('exit:0')
        tomb = assist / str(uuid.uuid4()); tomb.mkdir(); (tomb / 'cancel').write_text('')
        young = assist / str(uuid.uuid4()); young.mkdir(); (young / 'in').write_text('x')
        for d in (stale, tomb): os.utime(d, (time.time() - 3600, time.time() - 3600))
        (h / 'scenario').write_text('plain')
        rpc(mode='fix', text='ls', provider='codex'); calls()
        check(not stale.exists() and not tomb.exists(), 'finished and tombstone directories swept')
        check(young.exists(), 'a request still being prepared is kept')
        (young / 'in').unlink(); young.rmdir()

        for bad in ({'mode': 'run', 'text': 'ls', 'provider': 'codex'}, {'mode': 'fix', 'text': '   ', 'provider': 'codex'},
                    {'mode': 'fix', 'text': 'ls', 'provider': 'gpt'}, {'mode': 'fix', 'text': 'x' * 9000, 'provider': 'codex'},
                    {'mode': 'fix', 'text': 'ls', 'provider': 'codex', 'cwd': 'relative'},
                    {'mode': 'fix', 'text': 'ls', 'provider': 'codex', 'id': '../../x'},
                    {'mode': 'fix', 'text': 'ls', 'provider': 'codex', 'extra': 1}):
            r = rpc(**bad)
            check(not r.get('ok') and r['error']['code'] == 'bad_request', 'rejected: %r' % list(bad))
        for bad in ({'id': '../x'}, {}, {'id': str(uuid.uuid4()), 'x': 1}):
            r = rpc('shell_assist_cancel', **bad)
            check(not r.get('ok') and r['error']['code'] == 'bad_request', 'cancel rejected: %r' % bad)
        check(calls() == [] and leftovers() == [], 'rejected requests start nothing and leave nothing')
    print('SHELL ASSIST PASS', count)


if __name__ == '__main__':
    main()
