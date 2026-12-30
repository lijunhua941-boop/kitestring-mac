"""Run without real accounts, network access, a live desktop or any paired device."""
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import unittest

ROOT=Path(__file__).resolve().parents[1]
INSTALL=ROOT/'scripts/install.py'
FAKE="""#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
args=sys.argv[1:]
action=args[0]
nodes=[dict(ID='00000001',Alias='desk',Online=True,Route='test'),
       dict(ID='00000002',Alias='build',Online=True,Route='test'),
       dict(ID='00000003',Alias='down',Online=False,Route='test')]
if action=='list':
    print(json.dumps(dict(Nodes=nodes)))
    sys.exit(0)
targets=args[args.index('--to')+1].split(',')
Path(os.environ['HOME'],'called').write_text(json.dumps(args))
if action=='files':
    print(json.dumps(dict(Files=dict(ID='missing' if os.getenv('MISMATCH') else targets[0],Path='/tmp/sample'))))
elif action=='screen-check':
    print(json.dumps(dict(Screen=dict(Allowed=not os.getenv('MISMATCH')))))
else:
    result=[dict(ID=t,OK=True,Message='ok',App=dict(Version='0.1.0',Build='1')) for t in targets]
    if os.getenv('MISMATCH'): result[-1]['ID']='missing'
    if os.getenv('OFFLINE'): result[-1]['OK']=False
    print(json.dumps(dict(Results=result)))
"""

class UserInstall(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory(prefix='ks clean ')
        self.addCleanup(tmp.cleanup)
        self.home=Path(tmp.name)
        self.bin=self.home/'.local/bin'
        self.mh=self.home/'Test Home.app/Contents/MacOS/HomeBridge'
        self.mh.parent.mkdir(parents=True)
        self.mh.write_text(FAKE)
        self.mh.chmod(0o700)
        self.env=dict(HOME=tmp.name,PATH=str(Path(sys.executable).parent)+':/usr/bin:/bin',
                      MACHOME_BIN=str(self.mh), PYTHONDONTWRITEBYTECODE='1')

    def invoke(self,*argv,ok=True):
        result=sp.run(argv,cwd=self.home,env=self.env,capture_output=True,text=True,timeout=12)
        self.assertEqual(result.returncode==0,ok,msg=result.stdout+result.stderr)
        return result.stdout

    def install(self,*args,ok=True):
        return self.invoke(sys.executable,INSTALL,*args,ok=ok)

    def test_links_and_uninstall(self):
        options=['--tools','--client','both','--browser','--apple','--machome',self.mh.parents[2]]
        self.install(*options,'--dry-run')
        self.assertFalse(self.bin.exists())
        self.install(*options)
        self.install(*options)
        for folder in ['.agents/skills','.claude/skills']:
            self.assertIn('name: kitestring',(self.home/folder/'kitestring/SKILL.md').read_text())
        self.assertIn('skill: installed',self.invoke(self.bin/'kite','doctor'))
        self.assertIn('usage',self.invoke(self.bin/'apple-release','--help').lower())
        self.install(*options,'--remove')
        self.install(*options,'--remove')
        self.assertEqual(list(self.bin.iterdir()),[])
        self.assertTrue(self.mh.is_file())

    def test_no_partial_install_on_conflict(self):
        existing=self.home/'.claude/skills/kitestring'
        existing.mkdir(parents=True)
        (existing/'SKILL.md').write_text('mine')
        self.install('--tools','--client','both',ok=False)
        self.assertFalse(self.bin.exists())
        self.assertEqual((existing/'SKILL.md').read_text(),'mine')

    def test_only_remove_our_links(self):
        self.install('--tools')
        command=self.bin/'kite'
        command.unlink()
        command.write_text('mine')
        self.install('--tools','--remove',ok=False)
        self.assertEqual(command.read_text(),'mine')
        self.assertTrue((self.bin/'macrelay').is_symlink())

    def test_check_and_versions(self):
        self.install('--tools')
        self.assertIn('offline',self.invoke(self.bin/'macrelay','list'))
        text=self.invoke(self.bin/'kite','versions','--to','desk,build')
        self.assertEqual(text.count('0.1.0'),2)
        self.env['MISMATCH']='1'
        self.invoke(self.bin/'kite','versions','--to','desk,build',ok=False)
        del self.env['MISMATCH']
        self.env['OFFLINE']='1'
        self.invoke(self.bin/'kite','versions','--to','desk,build',ok=False)

    def test_refuse_before_running(self):
        self.install('--tools')
        for target in ('all','desk,down','desk,','unknown','000000'):
            self.invoke(self.bin/'macrelay','run','--to',target,'--','/usr/bin/true',ok=False)
        self.invoke(self.bin/'macrelay','run','--to','desk','--','uname',ok=False)
        self.invoke(self.bin/'macrelay','files','--to','desk','../test',ok=False)
        self.assertFalse((self.home/'called').exists())

    def test_pinned_target_and_argument_boundaries(self):
        import json
        self.install('--tools')
        self.invoke(self.bin/'macrelay','run','--to','build','--','/usr/bin/printf','%s','two words')
        self.assertEqual(json.loads((self.home/'called').read_text()),
                         ['run','--to','00000002','--','/usr/bin/printf','%s','two words'])
        self.assertIn('/tmp/sample',self.invoke(self.bin/'macrelay','files','--to','desk','--volume','Kitestring Shared','.'))
        self.invoke(self.bin/'kite','screen-check','--to','desk')
        self.env['MISMATCH']='1'
        self.invoke(self.bin/'kite','screen-check','--to','desk',ok=False)
        self.invoke(self.bin/'kite','files','--to','desk','.',ok=False)

    def test_link_and_permission_guards(self):
        self.install('--tools','--browser')
        for url in ['file:///tmp/a','https://user@example.org','http://example.org','javascript:void(0)']:
            self.invoke(self.bin/'localpass',url,ok=False)
        self.invoke(self.bin/'xread','https://example.org/',ok=False)
        self.invoke(self.bin/'agentlink-claude','--permission-mode','bypassPermissions',ok=False)
        self.invoke(self.bin/'agentlink-claude','--dangerously-skip-permissions',ok=False)

    def test_no_live_assistant(self):
        self.install('--tools')
        # No assistant CLI is executed even if installed next to Python.
        sandbox=self.home/'only-python'
        sandbox.mkdir()
        (sandbox/'python3').symlink_to(sys.executable)
        self.env['PATH']=str(sandbox)
        self.invoke(self.bin/'agentlink','codex','test',ok=False)
        self.invoke(self.bin/'agentlink','claude','test',ok=False)

if __name__=='__main__':
    unittest.main()
