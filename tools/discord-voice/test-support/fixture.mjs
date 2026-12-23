import {EventEmitter} from 'node:events';
import {randomUUID} from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import {ChannelType,Collection} from 'discord.js';
import {VoiceConnectionStatus} from '@discordjs/voice';
import {Access} from '../access.mjs';
import {bridge} from '../bridge.mjs';
import {Call} from '../session.mjs';
export function setup(){
  const client=Object.assign(new EventEmitter(),{user:{id:'bot'},guilds:{cache:new Set(['g'])},isReady:()=>true});
  const channel={id:'room',name:'Synthetic test',type:ChannelType.GuildVoice,permissionsFor:()=>({has:()=>true}),
    members:new Collection(['a','b'].map(id=>[id,{id,user:{bot:false},permissions:{has:()=>id==='a'}}])),client,guild:{id:'g',available:true,voiceStates:{cache:new Map()}},
    send:async()=>({id:'post',edit:async()=>{}})};
  client.channels={cache:new Collection([['room',channel]])};
  const streams=new Map();
  let joins=0,stops=0;
  const join=()=>{
    joins++;
    return Object.assign(new EventEmitter(),{state:{status:VoiceConnectionStatus.Ready},
      destroy(){stops++;},receiver:{subscribe(id){
        const stream=Object.assign(new EventEmitter(),{destroy(){}});
        streams.set(id,stream);return stream;
      }}});
  };
  let current;
  class Trial extends Call {
    constructor(channel,root,end){super(channel,root,end,join);current=this;}
  }
  const root=fs.mkdtempSync(path.join(os.tmpdir(),'voice-test-'));
  for(const member of channel.members.values())channel.guild.voiceStates.cache.set(member.id,{member,channelId:'room'});
  const access=new Access(client,root);
  const who={guild:'g',channel:'room',user:'a'};
  const key=access.redeem(access.issue(who));
  const server=bridge(client,access,root,Trial);
  const request=(action,id,auth=key,target='room')=>fetch('http://127.0.0.1:'+server.address().port,
    {method:'POST',headers:{authorization:'Bearer '+auth},body:JSON.stringify({action,id,channel:target})});
  return {server,root,channel,client,streams,access,who,key,request,joins:()=>joins,stops:()=>stops,current:()=>current};
}
