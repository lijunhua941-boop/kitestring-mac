// What Apple answered, kept on this Mac only: codes, ids and the text, without addresses or key ids.
import fs from 'node:fs'
const clean=(s,secrets)=>{
 let t=String(s??'')
 for(const x of secrets)if(x)t=t.replaceAll(x,'***')
 return t.replace(/[\w.+-]+@[\w-]+\.[\w.]+/g,'<email>').replace(/\s+/g,' ').slice(0,600)
}
const token=s=>/^[A-Z0-9_.-]+$/.test(s??'')?s:'ERROR'
export function appleError({method,endpoint,status,body,D,op,secrets=[]}){
 const list=(Array.isArray(body?.errors)?body.errors:[]).slice(0,5)
 const errors=list.map(e=>({code:token(e.code),id:/^[0-9a-f-]{36}$/i.test(e.id)?e.id:'unknown',title:clean(e.title,secrets),detail:clean(e.detail,secrets),
  associated:Object.values(e.meta?.associatedErrors??{}).flat().slice(0,10).map(a=>({code:token(a?.code),detail:clean(a?.detail,secrets)}))}))
 const codes=[...new Set(errors.flatMap(e=>e.associated.map(a=>a.code)))]
 const file=D+'/last-error.json',tmp=file+'.'+process.pid
 // A failed read must not hide why Apple refused a write.
 if(method!=='GET'||[401,403].includes(status))try{
  fs.writeFileSync(tmp,JSON.stringify({time:new Date().toISOString(),op,method,endpoint,status,errors})+'\n',{mode:0o600})
  fs.renameSync(tmp,file)
 }catch{}
 const errorId=errors[0]?.id??'unknown'
 return Object.assign(Error([method,endpoint,status,errors[0]?.code??'ERROR',errorId,...codes].join(' ')),{status,endpoint,errorId})
}
