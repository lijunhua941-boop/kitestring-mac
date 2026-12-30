import json,tempfile,time,os
from pathlib import Path
from release_guard import tick,classify
assert classify('GET apps 401')=='auth'
assert classify('GET apps 403')=='auth'
assert classify('bootstrap failed')=='start'
assert classify('certificate expired')=='sign'
assert classify('fetch failed')=='network'
with tempfile.TemporaryDirectory() as tmp:
 d=Path(tmp)
 now=int(time.time())
 events=[]
 def push(title,body):
  events.append((title,body))
  return len(events)>1
 def run():return tick(d,lambda:now,push,True)
 def read():return json.loads((d/'incidents.json').read_text())
 def status(msg):
  (d/'state').write_text('2026-12-21 10:00:00 '+msg)
  os.utime(d/'state',(now,now))
 status('FAIL check')
 (d/'health.log').write_text('GET apps 401 PRIVATE_VALUE')
 assert run() and len(events)==1 and len(read()['pending'])==1
 assert not run() and len(events)==1
 assert 'PRIVATE_VALUE' not in (d/'incidents.jsonl').read_text()
 now+=121
 assert not run() and len(events)==2 and not read()['pending']
 now+=180
 assert run() and len(events)==2
 status('PASS check')
 assert not run() and '恢复' in events[-1][0] and not read()['active']
 status('QUEUED upload v0.3.12')
 now+=181
 assert not run() and read()['active']['upload v0.3.12']['reason']=='stuck'
 status('PASS check')
 assert not run() and 'upload v0.3.12' in read()['active']
 status('FAIL beta 0.3.12 14 SECRETGROUP')
 assert not run() and 'SECRETGROUP' not in str(events)
 status('PASS beta 0.3.12 14 OTHERGROUP')
 assert not run() and any(k.startswith('beta ') for k in read()['active'])
 status('PASS beta 0.3.12 14 SECRETGROUP')
 assert not run() and not any(k.startswith('beta ') for k in read()['active'])
 now+=14401
 status('PASS check')
 assert not run() and read()['active']['upload v0.3.12']['notice']==now
 (d/'health').write_text('previous')
 os.utime(d/'health',(now,now))
 now+=27*3600
 assert run() and read()['active']['check']['reason']=='stale'
 incident=read()['active']['check']['code']
 now+=120
 assert not run() and read()['active']['check']['code']==incident
 assert 'PRIVATE_VALUE' not in (d/'incidents.jsonl').read_text()
print('Guard checks PASS')
assert classify('POST betaAppReviewSubmissions 422 ENTITY_UNPROCESSABLE.BETA_CONTRACT_MISSING x')=='contract'
assert classify('GET apps 403 FORBIDDEN.REQUIRED_AGREEMENTS_MISSING_OR_EXPIRED x')=='contract'
with tempfile.TemporaryDirectory() as tmp:
 d=Path(tmp)
 now=int(time.time())
 events=[0]
 key='beta-review 0.3.12 14'
 status('FAIL beta-review 0.3.12 14')
 (d/'job.log').write_text('POST betaAppReviewSubmissions 422 ENTITY_UNPROCESSABLE')
 run();n=len(events);assert n==2
 for _ in range(6):
  now+=14401
  run()
 assert len(events)==n,'told once'
 status('PASS check')
 now+=14401
 run()
 assert len(events)==n and key in read()['active'],'still open, still quiet'
 now+=60
 status('FAIL beta-review 0.3.12 14')
 run();assert len(events)==n+1,'a new attempt that fails is told'
 now+=60
 status('FAIL beta-review 0.3.12 14')
 (d/'job.log').write_text('POST betaAppReviewSubmissions 422 X.BETA_CONTRACT_MISSING')
 run();assert len(events)==n+2 and read()['active'][key]['reason']=='contract','a new reason is told'
 status('FAIL check')
 (d/'health.log').write_text('GET apps 401')
 run();n=len(events)
 now+=14401
 status('FAIL check')
 run();assert len(events)==n+1,'an outage is repeated'
print('Notice checks PASS')
