import assert from 'node:assert/strict'
import {ship} from './ship.mjs'
const need=(x,m)=>{if(!x)throw Error(m)}
const tag='kitestring-v1.0.0-b12-mac0.1.0'
for(const [name,o] of Object.entries({
 fresh:{calls:['check','upload','listing --apply --submit --release after-approval']},
 manual:{mode:'manual',calls:['check','upload','listing --apply --submit --release manual']},
 uploaded:{processing:'VALID',calls:['check','listing --apply --submit --release after-approval']},
 slow:{processing:'PROCESSING',calls:['check','listing --apply --submit --release after-approval'],waits:2},
 submitted:{processing:'VALID',store:'WAITING_FOR_REVIEW',calls:['check']},
 live:{processing:'VALID',store:'READY_FOR_DISTRIBUTION',calls:['check']},
 look:{mode:'check',calls:['check','listing ']},
 otherBuild:{processing:'VALID',store:'IN_REVIEW',same:false,fail:/another build/,calls:['check']},
 refused:{processing:'INVALID',fail:/refused/,calls:['check']},
 stuck:{processing:'PROCESSING',never:true,fail:/Still processing/,calls:['check']},
 internal:{processing:'VALID',audience:'INTERNAL_ONLY',fail:/internal only/,calls:['check']},
 unconfirmed:{processing:'VALID',lost:true,fail:/not confirmed/,calls:['check','listing --apply --submit --release after-approval']},
 badMode:{mode:'now',fail:/Use ship/,calls:[]},untrustedHost:{enabled:false,fail:/Use ship/,calls:[]},
 badTag:{version:'9.9.9',fail:/mismatch/,calls:[]},
})){
 const calls=[];let p=o.processing??'NOT_UPLOADED',store=o.store??null,waits=0
 const x={enabled:o.enabled??true,v:tag,b:o.mode??'auto',extra:[],need,repo:'r',run:()=>'abc',val:(_,k)=>k==='MARKETING_VERSION'?o.version??'1.0.0':'12'}
 const job=ship(x,{check:async()=>calls.push('check'),
  review:async r=>{assert.deepEqual([r.op,r.v,r.b,r.mode],['plan','1.0.0','12',undefined]);return {processing:p,store,storeBuildMatches:o.same??!!store,expired:false,audience:o.audience??'APP_STORE_ELIGIBLE'}},
  publish:async r=>{assert.deepEqual([r.op,r.v,r.b,r.mode],['upload',tag,undefined,undefined]);calls.push('upload');p='VALID'},
  listing:async r=>{assert.equal(r.b,'12');calls.push('listing '+r.args.join(' '));if(r.args.length&&!o.lost)store='WAITING_FOR_REVIEW'},
  wait:async()=>{if(++waits>=(o.waits??1)&&!o.never)p='VALID'}})
 if(o.fail)await assert.rejects(job,o.fail,name);else await job
 assert.deepEqual(calls,o.calls,name)
}
console.log('15 ship cases PASS')
