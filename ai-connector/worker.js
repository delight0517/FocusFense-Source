const reply=(v,status=200,headers={})=>Response.json(v,{status,headers:{'cache-control':'no-store',...headers}});
const decode=s=>Uint8Array.from(atob(s.replace(/-/g,'+').replace(/_/g,'/')),c=>c.charCodeAt(0));
const parse=s=>JSON.parse(new TextDecoder().decode(decode(s)));
async function hash(s){return Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(s))),b=>b.toString(16).padStart(2,'0')).join('')}
async function identity(request,env){
  if(!env.OAUTH_ISSUER||!env.OAUTH_AUDIENCE||!env.OAUTH_JWKS_URL)throw Error('OAuth configuration missing');
  const url=new URL(env.OAUTH_JWKS_URL);if(url.protocol!=='https:')throw Error('Invalid JWKS URL');
  const token=request.headers.get('authorization')?.match(/^Bearer ([A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)$/)?.[1];
  if(!token)throw Error('Missing token');
  const [h,p,s]=token.split('.'),head=parse(h),claims=parse(p);
  if(head.alg!=='RS256'||!head.kid||head.crit)throw Error('Invalid algorithm');
  const res=await fetch(url,{redirect:'error'});if(!res.ok)throw Error('JWKS unavailable');
  const jwks=await res.json(),jwk=jwks.keys?.find(k=>k.kid===head.kid&&k.kty==='RSA'&&(!k.use||k.use==='sig')&&(!k.alg||k.alg==='RS256'));
  if(!jwk)throw Error('Unknown key');
  const key=await crypto.subtle.importKey('jwk',jwk,{name:'RSASSA-PKCS1-v1_5',hash:'SHA-256'},false,['verify']);
  if(!await crypto.subtle.verify('RSASSA-PKCS1-v1_5',key,decode(s),new TextEncoder().encode(h+'.'+p)))throw Error('Invalid signature');
  const t=Math.floor(Date.now()/1000),aud=Array.isArray(claims.aud)?claims.aud:[claims.aud];
  if(claims.iss!==env.OAUTH_ISSUER||!aud.includes(env.OAUTH_AUDIENCE)||typeof claims.sub!=='string'||!claims.sub||
    !Number.isFinite(claims.exp)||claims.exp<=t||(claims.nbf!==undefined&&(!Number.isFinite(claims.nbf)||claims.nbf>t)))throw Error('Invalid claims');
  return {principal:await hash(JSON.stringify([claims.iss,claims.sub])),scopes:new Set(typeof claims.scope==='string'?claims.scope.split(/\s+/):[])};
}

const text=(description,maxLength=200)=>({type:'string',description,maxLength});
const number=(description,minimum,maximum)=>({type:'integer',description,minimum,maximum});
const tool=(name,description,properties={},required=[],write=false)=>({
  name,description,inputSchema:{type:'object',properties,required,additionalProperties:false},
  annotations:{readOnlyHint:!write,destructiveHint:false,openWorldHint:false}
});
const TOOLS=[
  tool('plan_focus_session','할 일에 맞춰 집중과 휴식 구간을 설계합니다.',{task:text('할 일'),minutes:number('전체 분',5,480),work:number('집중 구간 분',5,90),rest:number('휴식 구간 분',1,30)},['task','minutes']),
  tool('start_focus_session','집중 세션을 시작합니다. 기존 진행 중 세션이 있으면 시작하지 않습니다.',{task:text('할 일'),minutes:number('목표 분',5,180)},['task','minutes'],true),
  tool('get_focus_status','현재 진행 중인 집중 세션과 남은 시간을 조회합니다.'),
  tool('finish_focus_session','진행 중 세션을 완료하거나 취소 상태로 기록합니다.',{id:text('세션 ID',100),status:{type:'string',enum:['completed','cancelled'],description:'종료 상태'}},['id','status'],true),
  tool('focus_history','내 집중 세션 기록을 조회합니다.',{limit:number('최대 개수',1,100)}),
  tool('focus_summary','완료한 집중 세션의 횟수와 실제 경과 시간을 집계합니다.',{days:number('최근 일수',1,90)}),
  tool('save_focus_preset','집중 시간 프리셋을 저장하거나 같은 이름의 프리셋을 갱신합니다.',{name:text('프리셋 이름',80),work:number('집중 분',5,90),rest:number('휴식 분',1,30)},['name','work','rest'],true),
  tool('list_focus_presets','내 집중 시간 프리셋을 조회합니다.')
];
function validate(name,args){
  const t=TOOLS.find(x=>x.name===name);if(!t)throw Error('알 수 없는 도구입니다.');
  if(!args||typeof args!=='object'||Array.isArray(args))throw Error('입력 형식이 잘못되었습니다.');
  for(const k of t.inputSchema.required)if(args[k]===undefined||args[k]==='')throw Error(k+' 값이 필요합니다.');
  for(const [k,v] of Object.entries(args)){
    const p=t.inputSchema.properties[k];
    if(!p||(p.type==='integer'?!Number.isInteger(v):typeof v!=='string')||
      (p.maxLength!==undefined&&v.length>p.maxLength)||(p.minimum!==undefined&&v<p.minimum)||
      (p.maximum!==undefined&&v>p.maximum)||(p.enum&&!p.enum.includes(v)))throw Error(k+' 값을 확인하세요.');
  }
  return t;
}
async function execute(db,owner,name,a){
  validate(name,a);
  const now=()=>new Date().toISOString();
  if(name==='plan_focus_session'){
    const segments=[];let remaining=a.minutes;
    while(remaining>0){
      const work=Math.min(a.work||25,remaining);segments.push({type:'집중',minutes:work});remaining-=work;
      if(remaining){const rest=Math.min(a.rest||5,remaining);segments.push({type:'휴식',minutes:rest});remaining-=rest}
    }
    return {task:a.task,segments,totalMinutes:a.minutes};
  }
  if(name==='start_focus_session'){
    if(!a.task.trim())throw Error('할 일이 필요합니다.');
    const id=crypto.randomUUID(),at=now();
    try{await db.prepare("INSERT INTO focus_sessions(id,owner,task,target_minutes,started_at,status) VALUES(?,?,?,?,?,'active')").bind(id,owner,a.task.trim(),a.minutes,at).run()}
    catch{throw Error('진행 중인 세션이 있거나 저장에 실패했습니다. 상태를 확인하세요.')}
    return {id,task:a.task.trim(),targetMinutes:a.minutes,startedAt:at,status:'active'};
  }
  if(name==='get_focus_status'){
    const row=await db.prepare("SELECT id,task,target_minutes,started_at,ended_at,status FROM focus_sessions WHERE owner=? AND status='active'").bind(owner).first();
    if(!row)return {active:null};
    const elapsed=Math.max(0,Math.floor((Date.now()-Date.parse(row.started_at))/1000));
    return {active:row,remainingSeconds:Math.max(0,row.target_minutes*60-elapsed),elapsedSeconds:elapsed};
  }
  if(name==='finish_focus_session'){
    const at=now();
    const r=await db.prepare("UPDATE focus_sessions SET status=?,ended_at=? WHERE owner=? AND id=? AND status='active'").bind(a.status,at,owner,a.id).run();
    if(!r.meta.changes)throw Error('진행 중인 내 세션을 찾지 못했습니다.');
    return {id:a.id,status:a.status,endedAt:at};
  }
  if(name==='focus_history'){
    const r=await db.prepare('SELECT id,task,target_minutes,started_at,ended_at,status FROM focus_sessions WHERE owner=? ORDER BY started_at DESC LIMIT ?').bind(owner,a.limit||30).all();
    return {sessions:r.results};
  }
  if(name==='focus_summary'){
    const since=new Date(Date.now()-(a.days||7)*86400000).toISOString();
    const r=await db.prepare("SELECT started_at,ended_at FROM focus_sessions WHERE owner=? AND status='completed' AND ended_at>=?").bind(owner,since).all();
    const seconds=r.results.reduce((n,x)=>n+Math.max(0,(Date.parse(x.ended_at)-Date.parse(x.started_at))/1000),0);
    return {days:a.days||7,completed:r.results.length,elapsedMinutes:Math.round(seconds/60*10)/10};
  }
  if(name==='save_focus_preset'){
    if(!a.name.trim())throw Error('이름이 필요합니다.');
    await db.prepare('INSERT INTO focus_presets(owner,name,work,rest) VALUES(?,?,?,?) ON CONFLICT(owner,name) DO UPDATE SET work=excluded.work,rest=excluded.rest').bind(owner,a.name.trim(),a.work,a.rest).run();
    return {name:a.name.trim(),work:a.work,rest:a.rest};
  }
  const r=await db.prepare('SELECT name,work,rest FROM focus_presets WHERE owner=? ORDER BY name LIMIT 100').bind(owner).all();
  return {presets:r.results};
}
export default {
  async fetch(request,env){
    const url=new URL(request.url);
    if(!env.PUBLIC_ORIGIN||url.origin!==env.PUBLIC_ORIGIN||!env.OAUTH_ISSUER)return reply({error:'Configuration required'},503);
    if(url.pathname==='/.well-known/oauth-protected-resource'&&request.method==='GET')
      return reply({resource:env.PUBLIC_ORIGIN,authorization_servers:[env.OAUTH_ISSUER],scopes_supported:['focus:read','focus:write']});
    if(url.pathname!=='/mcp'||request.method!=='POST')return reply({error:'Not found'},404);
    let auth;try{auth=await identity(request,env)}catch{
      return reply({error:'Authentication required'},401,{'www-authenticate':'Bearer resource_metadata="'+env.PUBLIC_ORIGIN+'/.well-known/oauth-protected-resource"'});
    }
    if(!auth.scopes.has('focus:read'))return reply({error:'Read scope required'},403);
    if(!request.headers.get('content-type')?.startsWith('application/json'))return reply({error:'JSON required'},415);
    if(Number(request.headers.get('content-length')||0)>64000)return reply({error:'Request too large'},413);
    let m;try{const s=await request.text();if(s.length>64000)throw Error();m=JSON.parse(s)}catch{return reply({error:'Invalid JSON'},400)}
    const rpc=result=>reply({jsonrpc:'2.0',id:m.id??null,result});
    const error=(code,message)=>reply({jsonrpc:'2.0',id:m?.id??null,error:{code,message}});
    if(!m||m.jsonrpc!=='2.0'||typeof m.method!=='string')return error(-32600,'Invalid request');
    if(!('id' in m))return new Response(null,{status:202});
    if(m.method==='server/discover')return rpc({supportedVersions:['2026-07-28'],capabilities:{tools:{}}});
    if(m.method==='initialize')return rpc({protocolVersion:['2025-06-18','2025-03-26','2024-11-05'].includes(m.params?.protocolVersion)?m.params.protocolVersion:'2025-06-18',capabilities:{tools:{}},serverInfo:{name:'focusfense',version:'0.1.0'}});
    if(m.method==='ping')return rpc({});
    if(m.method==='tools/list')return rpc({tools:TOOLS});
    if(m.method==='tools/call'){
      try{
        const name=m.params?.name,args=m.params?.arguments??{},t=validate(name,args);
        if(!t.annotations.readOnlyHint&&!auth.scopes.has('focus:write'))return rpc({isError:true,content:[{type:'text',text:'쓰기 권한이 필요합니다.'}]});
        const result=await execute(env.DB,auth.principal,name,args);
        return rpc({content:[{type:'text',text:JSON.stringify(result)}],structuredContent:result});
      }catch(e){return rpc({isError:true,content:[{type:'text',text:e.message}]})}
    }
    return error(-32601,'Method not found');
  }
};
