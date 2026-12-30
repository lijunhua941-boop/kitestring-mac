// Kitestring's App Store release in one command. Every step asks Apple first, so an interrupted run
// is repeated with the same command: an uploaded build is not uploaded again, a version already in
// review (or later) is not submitted again. `check` writes nothing at Apple.
const DONE=['WAITING_FOR_REVIEW','IN_REVIEW','ACCEPTED','PENDING_APPLE_RELEASE','PENDING_DEVELOPER_RELEASE','PROCESSING_FOR_DISTRIBUTION','READY_FOR_DISTRIBUTION']
export async function ship(x,{review,publish,check,listing,wait=ms=>new Promise(r=>setTimeout(r,ms))}){
 const {enabled,v:tag,b:mode,mode:rest,extra,need,run,val,repo}=x
 need(enabled&&/^kitestring-v[0-9.]+-b\d+(-mac[0-9.]+)?$/.test(tag||'')&&['check','auto','manual'].includes(mode)&&!rest&&!extra.length,'Use ship TAG check|auto|manual')
 const head=()=>run('git',['rev-parse','--verify','refs/tags/'+tag+'^{commit}'],repo)
 const hash=head(),config=run('git',['show',hash+':ios/Version.xcconfig'],repo)
 const v=val(config,'MARKETING_VERSION'),b=val(config,'CURRENT_PROJECT_VERSION')
 need(/^\d+$/.test(b??'')&&tag.split('-mac')[0]==='kitestring-v'+v+'-b'+b,'Version mismatch')
 const plan=()=>review({...x,op:'plan',v,b,mode:undefined,quiet:true})
 const said=o=>console.log('SHIP',v,b,'build='+o.processing,'store='+o.store,'sameBuild='+o.storeBuildMatches)
 console.log('SHIP 1/5 credentials and signing')
 await check()
 console.log('SHIP 2/5 state at Apple')
 let obs=await plan();said(obs)
 if(DONE.includes(obs.store)){
  need(obs.storeBuildMatches,'Version '+v+' is already '+obs.store+' with another build')
  console.log('SHIP already submitted, nothing sent');return obs
 }
 if(mode==='check'){
  console.log('SHIP listing, read only')
  await listing({tag,hash,b,args:[]})
  console.log('SHIP check done, nothing sent');return obs
 }
 if(obs.processing==='NOT_UPLOADED'){
  console.log('SHIP 3/5 archive and upload')
  await publish({...x,op:'upload',v:tag,b:undefined,mode:undefined})
 }else console.log('SHIP 3/5 already uploaded')
 for(let i=0;(obs=await plan()).processing!=='VALID';i++){
  need(!['INVALID','FAILED'].includes(obs.processing),'Apple refused the build: '+obs.processing)
  need(i<60,'Still processing. Run the same command again later')
  await wait(30000)
 }
 need(!obs.expired&&obs.audience==='APP_STORE_ELIGIBLE','Build expired or internal only')
 need(head()===hash,'Tag moved')
 console.log('SHIP 4/5 listing and submission')
 await listing({tag,hash,b,args:['--apply','--submit','--release',mode==='auto'?'after-approval':'manual']})
 console.log('SHIP 5/5 confirm')
 obs=await plan();said(obs)
 need(DONE.includes(obs.store)&&obs.storeBuildMatches,'Submission not confirmed. Run ship TAG check before any retry')
 console.log('SHIP submitted',v,b,mode);return obs
}
