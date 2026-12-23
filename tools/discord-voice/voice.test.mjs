import test from 'node:test';
import assert from 'node:assert/strict';
import {EventEmitter,once} from 'node:events';
import {randomUUID} from 'node:crypto';
import path from 'node:path';
import {execFileSync} from 'node:child_process';
import {Events} from 'discord.js';
import {login} from './setup.mjs';
import Opus from 'opusscript';
import {Access} from './access.mjs';
import {setup} from './test-support/fixture.mjs';


test('authenticated loopback, one call for two clients, real Opus decoding, separate WAVs and mix',async t=>{
  const h=setup();
  h.server.listen(0,'127.0.0.1');
  t.after(()=>h.server.close());
  await once(h.server,'listening');
  const a=randomUUID(),b=randomUUID();
  assert.equal((await h.request('channels',a,'wrong')).status,403);
  assert.equal((await (await h.request('channels',a)).json()).channels.length,1);
  for(const id of [a,a,b]) await h.request('start',id);

  await h.request('status',b);
  assert.equal(h.joins(),1);
  assert.equal(h.streams.size,2);
  for(const [id,stream] of h.streams) {
    const codec=new Opus(48000,1,Opus.Application.VOIP);
    const pcm=Buffer.alloc(1920);
    for(let i=0;i<960;i++)pcm.writeInt16LE(Math.round((id==='a'?12000:1500)*Math.sin(i*Math.PI/40)),i*2);
    for(let i=0;i<50;i++)stream.emit('data',codec.encode(pcm,960));
    codec.delete();
  }
  await h.request('stop',a);
  assert.equal(h.stops(),0);
  const stop=await (await h.request('stop',b)).json();
  assert.match(stop.state,/saved on the Mac/);
  assert.equal(h.stops(),1);
  const folder=h.current().tracks.folder;
  for(const name of ['Speaker-1.wav','Speaker-2.wav','Voices.wav']) {
    const file=path.join(folder,name);
    const raw=execFileSync('ffmpeg',['-v','error','-i',file,'-f','s16le','-']);
    assert.ok(raw.length>=96000 && raw.some(x=>x));
  }
});
for(const event of ['new member','unknown participant','withdrawal','expired']) test(event+' ends the session',async t=>{
  const h=setup();
  h.server.listen(0,'127.0.0.1');
  t.after(()=>h.server.close());
  await once(h.server,'listening');
  const id=randomUUID();
  await h.request('start',id);

  await h.request('status',id);
  if(event==='new member'){
    h.channel.members.set('c',{id:'c',user:{bot:false}});
    h.client.emit('voiceStateUpdate',{}, {id:'c',channelId:'room'});
  } else if(event==='unknown participant'){
    h.channel.guild.voiceStates.cache.set('c',{channelId:'room',member:null});
    h.client.emit('voiceStateUpdate',{}, {id:'c',channelId:'room'});
  } else if(event==='withdrawal') await h.access.command({isChatInputCommand:()=>true,commandName:'studio-stop',guild:h.channel.guild,user:{id:'b'},reply:async()=>{}},h.current());
  else {h.current().clients.get(id).time=-30000;h.current().tick();}
  assert.equal(h.stops(),1);
  assert.equal((await (await h.request('status',id)).json()).done,true);
});
test('pairing is one-use, scoped to a member, a server and a channel',async t=>{
  const h=setup();
  h.server.listen(0,'127.0.0.1');
  t.after(()=>h.server.close());
  await once(h.server,'listening');
  const id=randomUUID();
  const other={...h.who,user:'b'};
  for(const bad of [other,{...h.who,user:'unknown'},{...h.who,guild:'elsewhere'},{...h.who,channel:'other'}]){
    assert.equal(h.access.issue(bad),undefined);
  }
  h.access.grant(other,true);
  const pin=h.access.issue(other);
  const {device}=await (await h.request('pair',id,pin)).json();
  assert.equal(device.length,64);
  assert.ok((await (await h.request('pair',id,pin)).json()).error);
  assert.ok((await (await h.request('start',id,device,'other')).json()).error);
  assert.equal(h.joins(),0);
  await h.request('start',id,device);
  assert.equal(h.joins(),1);
  assert.ok((await (await h.request('stop',id,h.key)).json()).error);
  assert.equal(h.stops(),0);
  h.access.grant(other,false);
  h.current().tick();
  assert.equal(h.stops(),1);
  assert.equal(h.access.get(device),undefined);
});
test('lost voice permissions and leaving the channel both stop capture',async t=>{
  for(const leave of [false,true]){
    const h=setup();
    h.server.listen(0,'127.0.0.1');
    t.after(()=>h.server.close());
    await once(h.server,'listening');
    await h.request('start',randomUUID());
    assert.equal(h.joins(),1);
    if(leave) h.channel.guild.voiceStates.cache.delete('a');
    else h.channel.permissionsFor=()=>({has:()=>false});
    h.current().tick();
    assert.equal(h.stops(),1);
  }
});
test('expired codes fail and devices survive helper restarts until unpaired',()=>{
  const h=setup();
  h.server.emit('close');
  const pin=h.access.issue(h.who);
  h.access.pending.get(pin).until=0;
  assert.equal(h.access.redeem(pin),undefined);
  const reloaded=new Access(h.client,h.root);
  assert.deepEqual(reloaded.get(h.key),h.who);
  reloaded.remove(h.key);
  assert.equal(new Access(h.client,h.root).get(h.key),undefined);
});
test('Discord pairing is private and only a manager can grant recording access',async()=>{
  const h=setup();
  h.server.emit('close');
  const replies=[];
  const invoke=(id,commandName,allow=true)=>h.access.command({
    isChatInputCommand:()=>true,commandName,guild:h.channel.guild,user:{id},
    options:{getUser:()=>({id:'b'}),getBoolean:()=>allow},reply:async m=>replies.push(m)
  });
  await invoke('b','studio-access');
  assert.match(replies.pop().content,/manager/);
  await invoke('b','studio-pair');
  assert.match(replies.pop().content,/manager/);
  await invoke('a','studio-access');
  await invoke('b','studio-pair');
  const response=replies.pop();
  assert.equal(response.flags,64);
  const pin=response.content.match(/[a-f0-9]{16}/)[0];
  const device=h.access.redeem(pin);
  assert.equal(h.access.get(device).user,'b');
  await invoke('a','studio-access',false);
  assert.equal(h.access.get(device),undefined);
});
test('setup registers three server commands without bulk replacing other commands',async()=>{
  const {register}=await import('./access.mjs');
  const commands=[];
  await register({commands:{create:async cmd=>commands.push(cmd)}});
  assert.deepEqual(commands.map(c=>c.name),['studio-pair','studio-stop','studio-access']);
  assert.equal(commands[2].default_member_permissions,'32');
});
function fakeLogin(count){
  const client=Object.assign(new EventEmitter(),{
    guilds:{cache:new Set(Array.from({length:count},(_,i)=>i))},
    login:async()=>client.emit(Events.ClientReady),
    destroy(){this.destroyed=true;},
    generateInvite:()=> 'test'
  });
  return client;
}
test('existing bot signs in without a popup or invite',async()=>{
  const client=fakeLogin(1);
  assert.equal(await login('fixture',{client,openInvite:assert.fail}),client);
});
test('new bot handles an immediate invite acceptance',async()=>{
  const client=fakeLogin(0);
  await login('fixture',{client,openInvite:()=>{
    client.guilds.cache.add(1);
    client.emit(Events.GuildCreate);
  }});
});
test('missing token, invalid credential, timeout and wrong server count fail distinctly',async()=>{
  const client=fakeLogin(1);
  await assert.rejects(login('',{client}),/No bot token/);
  client.login=async()=>{throw Object.assign(Error('private'),{code:'TokenInvalid'});};
  await assert.rejects(login('fixture',{client}),/^Error: Discord rejected the bot token\.$/);
  await assert.rejects(login('fixture',{client:fakeLogin(0),openInvite:()=>{},inviteMs:10}),/invite was not completed/);
  await assert.rejects(login('fixture',{client:fakeLogin(2)}),/one private Discord server/);
});
