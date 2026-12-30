import assert from 'node:assert/strict'
import fs from 'node:fs'
import os from 'node:os'
import {appleError} from './apple_error.mjs'
const D=fs.mkdtempSync(os.tmpdir()+'/release-error-')
try{
 const id='0000abcd-1234-c000-8abc-00000000000d'
 const e=appleError({method:'POST',endpoint:'betaAppReviewSubmissions',status:422,D,op:'beta-review',secrets:['KEYID'],body:{errors:[{id,code:'ENTITY_UNPROCESSABLE',title:'t',detail:'ask a.b@c.com KEYID',meta:{associatedErrors:{'/v1/x':[{code:'ENTITY_UNPROCESSABLE.BETA_CONTRACT_MISSING',detail:'Beta contract is missing.'}]}}}]}})
 assert.equal(e.message,'POST betaAppReviewSubmissions 422 ENTITY_UNPROCESSABLE '+id+' ENTITY_UNPROCESSABLE.BETA_CONTRACT_MISSING')
 assert.deepEqual([e.status,e.endpoint,e.errorId],[422,'betaAppReviewSubmissions',id])
 const s=fs.readFileSync(D+'/last-error.json','utf8')
 assert(!s.includes('a.b@c.com')&&!s.includes('KEYID')&&s.includes('Beta contract is missing.'))
 assert.equal(fs.statSync(D+'/last-error.json').mode&0o77,0)
 for(const body of [undefined,{},{errors:'x'},{errors:[{}]}])assert.match(appleError({method:'GET',endpoint:'apps',status:500,D,op:'plan',body}).message,/^GET apps 500 ERROR unknown$/)
 console.log('Apple error checks PASS')
}finally{fs.rmSync(D,{recursive:true,force:true})}
