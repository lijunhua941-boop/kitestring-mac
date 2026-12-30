import tempfile,os,subprocess,json,secrets
from pathlib import Path
exe="Mac Home.app/Contents/MacOS/HomeBridge"
with tempfile.TemporaryDirectory(dir='/tmp') as directory:
 env=dict(os.environ,HOME=directory)
 proc=subprocess.Popen([exe],stdin=subprocess.PIPE,stdout=subprocess.PIPE,env=env,text=True)
 def send(p,request):
    p.stdin.write(json.dumps(request)+'\n');p.stdin.flush()
    return json.loads(p.stdout.readline())
 try:
    r=send(proc,dict(ID="00112233",Name="本机测试",Key=secrets.token_hex(32),Deploy=True,User="developer",Shares=[]))
    assert not r["Error"],r
    mcp=subprocess.Popen([exe,"mcp"],stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True,env=env)
    def m(method,**kw):
        return send(mcp,dict(jsonrpc="2.0",method=method,id=1,params=kw))['result']
    try:
        print(m('initialize',protocolVersion="2025-11-25"))
        print([i["name"] for i in m("tools/list")["tools"]])
        for name,args in (("devices",{}),("run",dict(to="local",argv=["/usr/bin/uname","-m"])),("app_version",dict(to="all",app="MacHomeSample.app"))):
            data=m('tools/call',name=name,arguments=args)
            assert not data["isError"],data
            print(name,json.loads(data["content"][0]["text"]))
    finally:
        mcp.stdin.close();mcp.wait()
 finally:
    proc.stdin.close();proc.wait()
