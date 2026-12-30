"""Local incident journal. Only fixed labels and validated version strings leave this machine."""
import hashlib,fcntl,json,os,re,subprocess as sp,time,uuid
from pathlib import Path
from datetime import datetime
os.umask(0o077)
BASE=Path.home()/'.local/state/kitestring-release'
REASONS={
 'contract':'Apple 账号协议缺失或过期，重新登录或重传都无效，需本人到 App Store Connect「商务」页处理，或等 Apple 工单。',
 'beta422':'Apple 返回 422，未受理外测审核。用 apple-release why 看原因，勿重复上传。',
 'auth':'Apple API 鉴权被拒，请检查密钥有效期、权限及协议。',
 'sign':'签名或描述文件检查失败，请在发布机检查证书、团队及登录会话。',
 'start':'当前调用环境未能启动发布任务，请检查 Mac 登录会话和执行权限。',
 'network':'Apple 服务或网络暂时不可用，保留上一份已核验记录。',
 'stuck':'任务未按时结束，请先核实 Apple 状态。',
 'stale':'超过 26 小时没有通过发布预检。',
 'failed':'发布步骤未通过，请查本机任务记录。',
 'readback':'请求已经受理，结果暂时无法核实。'}
def classify(text):
 s=text.lower()
 if re.search(r'beta_contract|required_agreements|agreements_missing',s):return 'contract'
 if 'post betaappreviewsubmissions 422' in s:return 'beta422'
 for code,pattern in [('start','bootstrap failed'),('auth',r'\b(401|403)\b|unauthorized|forbidden|api key|authentication failed|agreement'),('sign','certificate|codesign|profile|team mismatch|development missing|signing'),('network','fetch failed|econn|enotfound|offline|timed out|timeout|\b(429|50[0234])\b'),('readback','readback unavailable|unconfirmed|not confirmed')]:
  if re.search(pattern,s):return code
 return 'failed'
def atomic(p,x):
 tmp=p.with_suffix('.'+uuid.uuid4().hex)
 with tmp.open('x') as f:
  json.dump(x,f,ensure_ascii=False)
  f.flush();os.fsync(f.fileno())
 tmp.replace(p)
def push(title,msg):
 print(title, msg)
 return True
def tick(d=BASE,clock=time.time,send=push,watch=False):
 with (d/'guard.lock').open('a') as lock:
  try:fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
  except BlockingIOError:return False
  path=d/'incidents.json'
  state=json.loads(path.read_text()) if path.exists() else {'active':{},'pending':[]}
  active=state['active'];queue=state['pending'];now=int(clock())
  host='Apple release'
  def change(key,reason,at=0):
   old=active.get(key)
   if old and reason==old['reason']:
    # A refused step is told once, and again only after a new attempt; an outage, or a job that hangs, every four hours.
    if key!='check' and reason!='stuck':
     if int(at)<=old['notice']:return
    elif now-old['notice']<14400:return
   if not reason and not old:return
   code=old['code'] if old else uuid.uuid4().hex[:8]
   if reason:
    active[key]={'reason':reason,'notice':now,'code':code}
    title='【P1】Apple 发布中断'
    msg=REASONS[reason]+(' 请重新运行只读预检。' if key=='check' else ' 不会自动重复提交。')
   else:
    del active[key]
    title='【恢复】Apple 发布检查'
    msg='对应步骤已通过，仍需单独核实分发结果。'
   stamp=datetime.fromtimestamp(now).strftime('%Y-%m-%d %H:%M')
   event={'title':title,'body':f'{host} · {key} · {stamp}\n{msg}\n事件 {code}','code':code,'next':now,'tries':0}
   with (d/'incidents.jsonl').open('a') as f:print(json.dumps(event,ensure_ascii=False),file=f)
   if not reason and any(q['code']==code for q in queue):
    event['title']='【P1 已恢复】Apple 发布检查'
    event['body']+='\n曾发生过中断：'+REASONS[old['reason']]
   queue[:]=[q for q in queue if q['code']!=code]
   queue.append(event)
  current=(d/'state').read_text().strip() if (d/'state').exists() else ''
  parts=current.split()
  if len(parts)>=4 and re.fullmatch('[a-z-]+',parts[3]):
   status,op=parts[2:4]
   age=now-(d/'state').stat().st_mtime
   target=' '.join(x for x in parts[4:6] if re.fullmatch(r'v?\d+(?:\.\d+){0,2}',x))
   key=(op+' '+target).strip()
   if op in ('flight','beta'):
    group=parts[5:6] if op=='flight' else parts[6:7]
    if group and not group[0].startswith('locked='):
     key+=' #'+hashlib.sha256(group[0].encode()).hexdigest()[:8]
   if status=='FAIL' or (status in ('QUEUED','RUNNING') and age>(180 if status=='QUEUED' else 7500)):
    log=d/('health.log' if op=='check' else 'job.log')
    text=log.read_text(errors='replace')[-4096:] if log.exists() else ''
    change(key,'stuck' if status!='FAIL' else classify(text),(d/'state').stat().st_mtime)
   elif status=='PASS' and not (op=='check' and age>26*3600):
    log=d/'job.log'
    if op in ('prepare','release','submit') and log.exists() and 'Readback unavailable' in log.read_text(errors='replace')[-1024:]:
     change(key,'readback')
    else:change(key,None)
  # A later successful health check must not close a failed write or hide earlier incidents.
  for previous,item in list(active.items()):
   if now-item['notice']>=14400:change(previous,item['reason'])
  health=d/'health'
  if health.exists() and now-health.stat().st_mtime>26*3600 and 'check' not in active and not (len(parts)>=4 and parts[3]=='check' and parts[2]=='RUNNING'):
   change('check','stale')
  retry=watch and 'check' in active and now>=state.get('retry_at',0)
  if retry:
   n=state.get('attempts',0)
   state.update(attempts=n+1,retry_at=now+min(3600,300*2**min(n,4)))
  elif 'check' not in active:state.update(attempts=0,retry_at=0)
  state['observed']=now
  atomic(path,state)
  for event in queue[:]:
   if event['next']>now:continue
   if send(event['title'],event['body']):
    queue.remove(event)
    state['lastAccepted']=now
    state['acceptance']='local_spool'
    with (d/'incidents.jsonl').open('a') as f:
     print(json.dumps({'accepted':now,'code':event['code'],'title':event['title']}),file=f)
   else:
    event['tries']+=1
    event['next']=now+min(3600,60*2**min(6,event['tries']))
   atomic(path,state)
   break
  return retry
if __name__=='__main__':
 import sys
 BASE.mkdir(parents=True,exist_ok=True,mode=0o700)
 retry=tick(watch=sys.argv[1:]==['watch'])
 active=json.loads((BASE/'incidents.json').read_text())['active']
 print('retry-check' if retry else 'backoff' if 'check' in active else 'observed')
