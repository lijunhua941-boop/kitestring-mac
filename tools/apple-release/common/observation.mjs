import fs from 'node:fs'
import path from 'node:path'
export async function observe({api,app,v,b,build,groups,ver,subs,D,need}) {
 const obs={version:v,build:b,processing:build?.attributes.processingState??'NOT_UPLOADED',
  audience:build?.attributes.buildAudienceType??null,expired:build?.attributes.expired??null,
  store:ver?.attributes.appVersionState??null,storeBuildMatches:null,drafts:subs.length,
  internal:null,external:null,betaReview:null,groups:[],observed:new Date().toISOString()}
 if(ver&&build){
  const bound=await api('appStoreVersions/'+ver.id+'/build','GET',undefined,{optional:true})
  obs.storeBuildMatches=bound?.id===build.id
 }
 if(build){
  const prefix='builds/'+build.id+'/'
  const [details,review]=await Promise.all(['buildBetaDetail','betaAppReviewSubmission'].map(
    name=>api(prefix+name,'GET',undefined,{optional:true})))
  obs.internal=details?.attributes.internalBuildState??null
  obs.external=details?.attributes.externalBuildState??null
  obs.betaReview=review?.attributes.betaReviewState??null
  for(const g of groups){
   const rows=await api('betaGroups/'+g.id+'/builds?limit=100&fields[builds]=version','GET',undefined,{all:true})
   need(Array.isArray(rows),'Cannot verify group membership')
   obs.groups.push({id:g.id,scope:g.attributes.isInternalGroup?'internal':'external',
    assigned:rows.some(row=>row.id===build.id)})
  }
 }
 if(D){
  const dir=path.join(D,'observations')
  fs.mkdirSync(dir,{recursive:true,mode:0o700})
  const target=path.join(dir,v+'-'+b+'.json'),tmp=target+'.'+process.pid
  fs.writeFileSync(tmp,JSON.stringify({...obs,app})+'\n',{mode:0o600})
  fs.renameSync(tmp,target)
 }
 console.log('TestFlight',obs.internal,obs.external,'review',obs.betaReview,'expired',obs.expired,'storeBuildMatches',obs.storeBuildMatches)
 return obs
}
