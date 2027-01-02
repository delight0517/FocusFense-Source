import test from 'node:test';
import assert from 'node:assert/strict';
import {DatabaseSync} from 'node:sqlite';
import {readFileSync} from 'node:fs';
import app from '../worker.js';
import {geminiDeclarations} from '../gemini.mjs';
function database(){
  const db=new DatabaseSync(':memory:');db.exec(readFileSync(new URL('../schema.sql',import.meta.url),'utf8'));
  return {prepare(sql){return {bind(...a){const s=db.prepare(sql);return {
    async first(){return s.get(...a)||null},async all(){return {results:s.all(...a)}},
    async run(){return {meta:{changes:Number(s.run(...a).changes)}}}
  }}}}};
}
const encode=x=>Buffer.from(typeof x==='string'?x:JSON.stringify(x)).toString('base64url');
test('MCP sessions, scopes, isolation and Gemini declarations',async()=>{
  const env={DB:database(),PUBLIC_ORIGIN:'https://focus.test',OAUTH_ISSUER:'https://auth.test',OAUTH_AUDIENCE:'focus',OAUTH_JWKS_URL:'https://auth.test/jwks'};
  const keys=await crypto.subtle.generateKey({name:'RSASSA-PKCS1-v1_5',modulusLength:2048,publicExponent:new Uint8Array([1,0,1]),hash:'SHA-256'},true,['sign','verify']);
  const jwk={...await crypto.subtle.exportKey('jwk',keys.publicKey),kid:'one',alg:'RS256'};
  async function token(sub,scope){
    const h=encode({alg:'RS256',kid:'one'}),p=encode({iss:env.OAUTH_ISSUER,aud:'focus',sub,scope,exp:Math.floor(Date.now()/1000)+600});
    const sig=await crypto.subtle.sign('RSASSA-PKCS1-v1_5',keys.privateKey,new TextEncoder().encode(h+'.'+p));
    return h+'.'+p+'.'+Buffer.from(sig).toString('base64url');
  }
  const original=globalThis.fetch;
  globalThis.fetch=async url=>String(url)===env.OAUTH_JWKS_URL?Response.json({keys:[jwk]}):original(url);
  const invoke=async(auth,method,params={})=>app.fetch(new Request(env.PUBLIC_ORIGIN+'/mcp',{method:'POST',
    headers:{'content-type':'application/json',...(auth?{authorization:'Bearer '+auth}:{})},
    body:JSON.stringify({jsonrpc:'2.0',id:1,method,params})}),env);
  const call=async(auth,name,args={})=>(await (await invoke(auth,'tools/call',{name,arguments:args})).json()).result;
  try{
    const alice=await token('alice','focus:read focus:write'),bob=await token('bob','focus:read');
    assert.equal((await invoke(null,'tools/list')).status,401);
    const list=(await (await invoke(alice,'tools/list')).json()).result.tools;
    assert.equal(geminiDeclarations(list).length,8);
    assert.equal((await call(bob,'start_focus_session',{task:'공부',minutes:25})).isError,true);
    const started=(await call(alice,'start_focus_session',{task:'공부',minutes:25})).structuredContent;
    assert.ok(started.id);
    assert.equal((await call(alice,'start_focus_session',{task:'다른 일',minutes:25})).isError,true);
    assert.equal((await call(bob,'get_focus_status')).structuredContent.active,null);
    assert.ok(!('owner' in (await call(alice,'get_focus_status')).structuredContent.active));
    assert.equal((await call(alice,'finish_focus_session',{id:started.id,status:'completed'})).structuredContent.status,'completed');
    assert.equal((await call(alice,'focus_summary')).structuredContent.completed,1);
    await call(alice,'save_focus_preset',{name:'기본',work:25,rest:5});
    assert.equal((await call(alice,'list_focus_presets')).structuredContent.presets[0].work,25);
    assert.equal((await call(alice,'plan_focus_session',{task:'공부',minutes:30})).structuredContent.segments.length,2);
  }finally{globalThis.fetch=original}
});
