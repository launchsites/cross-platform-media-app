import {createServer} from 'node:http';
import {Call} from './session.mjs';

export function bridge(client,access,root,Session=Call) {
  let call;
  const ended=new Map();
  function finish(session) {
    for(const [id,c] of session.clients) ended.set(id,{token:c.token,state:session.state});
    if(ended.size>64) ended.clear();
    if(call===session) call=null;
  }
  function handle({action,id,channel},token) {
    if(action==='pair') {
      const device=access.redeem(token);
      return device?{device}:{error:'Use a fresh code from /studio-pair in Discord.'};
    }
    const who=access.get(token);
    if(!who) return {error:'Pair again with /studio-pair in Discord.',unpaired:true};
    if(action==='forget'){
      access.remove(token);
      call?.refresh();
      return {done:true};
    }
    if(ended.has(id) && ended.get(id).token===token) return {state:ended.get(id).state,done:true};
    const entry=call?.clients.get(id);
    if(entry && entry.token!==token) return {error:'Session unavailable'};
    if(action==='stop' && entry){
      if(call.clients.size===1){
        const last=call;
        last.end();
        return {done:true,state:last.state};
      }
      call.clients.delete(id);
      return {done:true,state:'The other Studio session is still recording'};
    }
    const allowed=()=>access.get(token)===who && access.eligible(who);
    if(!allowed()) {
      call?.refresh();
      return {error:'Join your paired voice channel and check your recording access.'};
    }
    const c=client.channels.cache.get(who.channel);
    if(action==='channels') return {channels:[{id:c.id,name:c.name}]};
    if(!/^[a-f0-9-]{36}$/.test(id)) return {error:'Invalid session'};
    if(action==='start') {
      if(channel!==c.id || (call && call.channel.id!==c.id)) return {error:'Channel unavailable'};
      const first=!call;
      if(first) call=new Session(c,root,finish);
      const session=call;
      session.clients.set(id,{token,time:performance.now(),allowed});
      if(first) session.open().catch(()=>session.end('Could not announce recording'));
      return {state:session.state,done:!!session.done};
    }
    if(!entry || action!=='status') return {state:'Session closed',done:true};
    entry.time=performance.now();
    return {state:call.state,done:false};
  }
  client.on('interactionCreate',i=>access.command(i,call).catch(()=>call?.end('Discord interaction failed')));
  client.on('voiceStateUpdate',(old,next)=>{
    if(!call) return;
    const id=call.channel.id;
    if(next.id===client.user.id && old.channelId===id && next.channelId!==id) return call.end('Bot moved');
    if(old.channelId===id || next.channelId===id) call.refresh();
  });
  client.on('channelUpdate',()=>call?.refresh());
  client.on('roleUpdate',()=>call?.refresh());
  client.on('guildMemberUpdate',()=>call?.refresh());
  client.on('guildCreate',()=>call?.refresh());
  client.on('shardDisconnect',()=>call?.end('Discord disconnected'));
  client.on('error',()=>call?.end('Discord unavailable'));
  const timer=setInterval(()=>call?.tick(),1000);
  const server=createServer(async(req,res)=>{
    if(req.method!=='POST'||req.url!=='/'||req.headers.origin||
       !/^Bearer (?:[a-f0-9]{16}|[a-f0-9]{64})$/.test(req.headers.authorization)) return res.writeHead(403).end();
    try {
      let body='';
      for await (const chunk of req) {
        body+=chunk;
        if(body.length>2048) throw Error();
      }
      const response=handle(JSON.parse(body),req.headers.authorization.slice(7));
      res.writeHead(200,{'Content-Type':'application/json','Cache-Control':'no-store'});
      res.end(JSON.stringify(response));
    } catch {res.writeHead(400).end();}
  });
  server.on('close',()=>{clearInterval(timer);call?.end();});
  return server;
}
