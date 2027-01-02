// Convert the MCP tools/list result to Gemini API function declarations.
export function geminiDeclarations(tools){
  return tools.map(t=>({name:t.name,description:t.description,parameters:{
    type:'OBJECT',required:t.inputSchema.required||[],
    properties:Object.fromEntries(Object.entries(t.inputSchema.properties||{}).map(([k,p])=>[k,{
      type:p.type.toUpperCase(),description:p.description,...(p.enum?{enum:p.enum}:{})
    }]))
  }}));
}
// The hosting application supplies an OAuth access token and an explicit approval UI.
export async function callFocus(origin,token,tools,call,approveWrite=async()=>false){
  const tool=tools.find(t=>t.name===call.name);if(!tool)throw Error('Unknown tool');
  if(!tool.annotations?.readOnlyHint&&!await approveWrite(call))throw Error('User approval required');
  const r=await fetch(origin+'/mcp',{method:'POST',redirect:'error',headers:{authorization:'Bearer '+token,'content-type':'application/json'},
    body:JSON.stringify({jsonrpc:'2.0',id:1,method:'tools/call',params:{name:call.name,arguments:call.args||{}}})});
  if(!r.ok)throw Error('MCP request failed');
  const data=await r.json();if(data.error||data.result?.isError)throw Error('Focus tool failed');
  return data.result.structuredContent;
}
