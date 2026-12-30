import {observe} from './observation.mjs'
export async function review({D,quiet,internalOnly,op,v,b,mode,extra,need,api,app}){
 need(/^\d+(\.\d+){1,2}$/.test(v)&&/^\d+$/.test(b)&&!extra.length,'Expected VERSION BUILD')
 const root='apps/'+app+'/'
 const rel=(type,id)=>({data:{type,id}})
 const [builds,versions,subs,groups]=await Promise.all([
 api('builds?filter[app]='+app+'&filter[version]='+b+'&filter[preReleaseVersion.version]='+v+'&filter[preReleaseVersion.platform]=IOS'),
 api(root+'appStoreVersions?filter[platform]=IOS&filter[versionString]='+v),
 api(root+'reviewSubmissions?filter[platform]=IOS&filter[state]=READY_FOR_REVIEW'),
 api(root+'betaGroups?limit=100','GET',undefined,{all:true})])
 const build=builds[0],ver=versions[0],a=ver?.attributes
 console.log(v,b,build?.attributes.processingState||'not uploaded',build?.attributes.buildAudienceType,a?.appVersionState||'no store version',a?.releaseType,'drafts',subs.length)
 const inspect=()=>observe({api,app,v,b,build,groups,ver,subs,D,need})
 need(builds.length<=1&&versions.length<=1,'Ambiguous version or build')
 if(op==='plan'){
  const result=await inspect()
  if(!quiet)for(const g of groups)console.log(g.attributes.isInternalGroup?'internal':'external',g.attributes.name,g.id,
   result.groups.find(x=>x.id===g.id)?.assigned?'assigned':'not assigned')
  return result
 }
 need(builds.length===1&&build.attributes.processingState==='VALID','No matching valid build')
 const br=rel('builds',build.id)
 if(op==='beta'){
 const group=groups.find(g=>g.id===mode)
 need(group&&(!internalOnly||group.attributes.isInternalGroup===true)&&!build.attributes.expired,'Invalid group or expired build')
 need(group.attributes.isInternalGroup||build.attributes.buildAudienceType==='APP_STORE_ELIGIBLE','External testing unavailable')
 const assigned=r=>r.groups.some(x=>x.id===mode&&x.assigned)
 if(assigned(await inspect())){console.log('Already assigned');return}
 await api('builds/'+build.id+'/relationships/betaGroups','POST',[{type:'betaGroups',id:mode}])
 need(assigned(await inspect()),'Assignment not confirmed. Run plan before any retry')
 console.log('Group assigned');return
 }
 need(build.attributes.buildAudienceType==='APP_STORE_ELIGIBLE','Internal-only build')
 if(op==='beta-review'){
 need(!mode&&!build.attributes.expired,'Expected unexpired build')
 const prior=await inspect()
 if(['IN_REVIEW','WAITING_FOR_REVIEW','APPROVED'].includes(prior.betaReview)){console.log('Already submitted');return}
 need(prior.external==='READY_FOR_BETA_SUBMISSION'&&prior.groups.some(g=>g.scope==='external'&&g.assigned),'Check beta state and external group')
 await api('betaAppReviewSubmissions','POST',{type:'betaAppReviewSubmissions',relationships:{build:br}})
 need(['IN_REVIEW','WAITING_FOR_REVIEW','APPROVED'].includes((await inspect()).betaReview),'Beta review unconfirmed. Run plan before any retry')
 console.log('Beta review requested');return
 }
 const type='appStoreVersions',p=type+'/'+ver?.id,vr=rel(type,ver?.id)
 const releaseType={manual:'MANUAL',auto:'AFTER_APPROVAL'}[mode]
 if(op==='prepare'){
 need(['manual','auto'].includes(mode)&&!subs.length,'Choose manual or auto and resolve existing draft first')
 if(ver){
 need(['PREPARE_FOR_SUBMISSION','DEVELOPER_REJECTED','REJECTED','METADATA_REJECTED'].includes(a.appVersionState),'Version not editable')
 await api(p,'PATCH',{type,id:ver.id,attributes:{releaseType},relationships:{build:br}})
 }else await api(type,'POST',{type,attributes:{versionString:v,platform:'IOS',releaseType},relationships:{app:rel('apps',app),build:br}})
 console.log('Prepared only');return
 }
 need(ver&&versions.length===1&&(await api(p+'/build'))?.id===build.id,'Check version and selected build')
 if(op==='release'){
 need(!mode&&a.appVersionState==='PENDING_DEVELOPER_RELEASE','Not awaiting manual release')
 await api('appStoreVersionReleaseRequests','POST',{type:'appStoreVersionReleaseRequests',relationships:{appStoreVersion:vr}})
 console.log('Release requested');return
 }
 need(op==='submit'&&['auto','manual'].includes(mode)&&a.releaseType===releaseType&&subs.length<=1,'Check release type or drafts')
 const sub=subs[0]||await api('reviewSubmissions','POST',{type:'reviewSubmissions',attributes:{platform:'IOS'},relationships:{app:rel('apps',app)}})
 const sp='reviewSubmissions/'+sub.id
 const items=()=>api(sp+'/items?include=appStoreVersion&limit=50')
 if(!(await items()).length)await api('reviewSubmissionItems','POST',{type:'reviewSubmissionItems',relationships:{reviewSubmission:rel('reviewSubmissions',sub.id),appStoreVersion:vr}})
 const rows=await items()
 need(rows.length===1&&rows[0].relationships?.appStoreVersion?.data?.id===ver.id,'Draft contains other items')
 need((await api(p+'/build'))?.id===build.id&&(await api(p)).attributes.releaseType===releaseType,'Version changed')
 const sent=await api(sp,'PATCH',{type:'reviewSubmissions',id:sub.id,attributes:{submitted:true}})
 console.log('Review',sent.attributes.state)
}
