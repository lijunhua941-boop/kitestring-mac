import {review} from './review.mjs'
import assert from 'node:assert/strict'
const need=(ok,msg)=>assert.ok(ok,msg)
for(const op of ['prepare','submit','release','beta','beta-review','plan','mismatch','internal-only','foreign']){
 const seen=[]
 const build={id:'b',attributes:{processingState:'VALID',buildAudienceType:op==='internal-only'?'INTERNAL_ONLY':'APP_STORE_ELIGIBLE'}}
 const version={id:'v',attributes:{releaseType:'MANUAL',appVersionState:op==='release'?'PENDING_DEVELOPER_RELEASE':'PREPARE_FOR_SUBMISSION'}}
 const api=async(p,m='GET',data)=>{
 if(m!=='GET'){seen.push(m+' '+p);return {id:'s',attributes:{state:'WAITING_FOR_REVIEW'}}}
 if(p.startsWith('builds?'))return [build]
 if(p.includes('appStoreVersions?'))return [version]
 if(p.includes('betaGroups?'))return [{id:'group',attributes:{isInternalGroup:op!=='beta-review'}}]
 if(p.endsWith('/buildBetaDetail'))return {attributes:{externalBuildState:'READY_FOR_BETA_SUBMISSION'}}
 if(p.endsWith('/betaAppReviewSubmission'))return seen.length?{attributes:{betaReviewState:'WAITING_FOR_REVIEW'}}:null
 if(p.startsWith('betaGroups/group/builds?'))return seen.length||op==='beta-review'?[build]:[]
 if(p.includes('reviewSubmissions?'))return op==='foreign'?[{id:'s'}]:[]
 if(p.endsWith('/build'))return op==='mismatch'?{id:'other'}:build
 if(p.includes('items?'))return op==='foreign'||seen.length>=2?[{relationships:{appStoreVersion:{data:{id:op==='foreign'?'other':'v'}}}}]:[]
 if(p==='appStoreVersions/v')return version
 assert.fail(p)
 }
 const fail=['mismatch','internal-only','foreign'].includes(op)
 const task=review({op:fail?'submit':op,v:'1.0',b:'15',mode:op==='beta'?'group':['release','beta-review'].includes(op)?undefined:'manual',extra:[],need,api,app:'a'})
 if(fail)await assert.rejects(task);else await task
 assert.equal(seen.length,fail||op==='plan'?0:op==='submit'?3:1)
}
console.log('9 mock cases PASS')
import fs from 'node:fs'
import os from 'node:os'
const D=fs.mkdtempSync(os.tmpdir()+'/release-test-')
try{
 for(const scenario of ['unassigned','assigned','lost','expired','reviewed','processing','missing','wrong-group']){
  const writes=[]
  const api=async(p,m='GET')=>{
   if(m!=='GET'){writes.push(p);return {}}
   if(p.startsWith('builds?'))return scenario==='missing'?[]:[{id:'this',attributes:{processingState:scenario==='processing'?'PROCESSING':'VALID',expired:scenario==='expired',buildAudienceType:'APP_STORE_ELIGIBLE'}}]
   if(p.startsWith('apps/a/betaGroups?'))return [{id:'g',attributes:{isInternalGroup:false}}]
   if(p.startsWith('apps/'))return []
   if(p.includes('buildBetaDetail'))return {attributes:{internalBuildState:'IN_BETA_TESTING',externalBuildState:'READY_FOR_BETA_SUBMISSION'}}
   if(p.includes('betaAppReviewSubmission'))return scenario==='reviewed'?{attributes:{betaReviewState:'APPROVED'}}:null
   if(p.startsWith('betaGroups/'))return [{id:scenario==='assigned'?'this':'other'}]
   assert.fail(p)
  }
  const op=scenario==='reviewed'?'beta-review':['unassigned','missing'].includes(scenario)?'plan':'beta'
  const job=review({D,op,v:'0.3.12',b:'14',mode:op==='beta'?(scenario==='wrong-group'?'bad':'g'):undefined,extra:[],need,api,app:'a'})
  if(['lost','expired','processing','wrong-group'].includes(scenario))await assert.rejects(job)
  else await job
  assert.equal(writes.length,scenario==='lost'?1:0)
  const obs=JSON.parse(fs.readFileSync(D+'/observations/0.3.12-14.json'))
  if(scenario==='missing')assert.equal(obs.processing,'NOT_UPLOADED')
  if(scenario==='assigned'||scenario==='unassigned')assert.equal(obs.groups[0].assigned,scenario==='assigned')
 }
 console.log('8 observation cases PASS')
}finally{fs.rmSync(D,{recursive:true,force:true})}
