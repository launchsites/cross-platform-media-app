import {ChannelType,MessageFlags,PermissionFlagsBits as P,SlashCommandBuilder} from 'discord.js';
import {randomBytes,createHash} from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

const commands=[
  new SlashCommandBuilder().setName('studio-pair').setDescription('Pair Studio with your current voice channel'),
  new SlashCommandBuilder().setName('studio-stop').setDescription('Stop Studio recording in your current voice channel'),
  new SlashCommandBuilder().setName('studio-access').setDescription('Manage who can record in your current voice channel')
    .setDefaultMemberPermissions(P.ManageGuild)
    .addUserOption(o=>o.setName('member').setDescription('Recorder').setRequired(true))
    .addBooleanOption(o=>o.setName('allow').setDescription('Allow or revoke recording').setRequired(true))
];
export async function register(guild) {
  for(const command of commands) await guild.commands.create(command.toJSON());
}

const digest=value=>createHash('sha256').update(value).digest('hex');
const identity=({guild,channel,user})=>[guild,channel,user].join(':');
export class Access {
  constructor(client,dir){
    this.client=client;
    this.pending=new Map();
    this.file=path.join(dir,'devices.json');
    this.data=fs.existsSync(this.file)?JSON.parse(fs.readFileSync(this.file,'utf8')):{grants:[],devices:{}};
  }
  save(){
    const tmp=this.file+'.'+randomBytes(8).toString('hex');
    fs.writeFileSync(tmp,JSON.stringify(this.data),{flag:'wx',mode:0o600});
    fs.renameSync(tmp,this.file);
  }
  eligible(who){
    const c=this.client.channels.cache.get(who.channel);
    if(!this.client.isReady() || this.client.guilds.cache.size!==1 ||
        c?.type!==ChannelType.GuildVoice || c.guild.id!==who.guild ||
        !this.client.guilds.cache.has(who.guild) || !c.guild.available) return false;
    const member=c.guild.voiceStates.cache.get(who.user)?.member;
    return !!member && !member.user.bot && c.members.has(who.user) &&
      c.guild.voiceStates.cache.get(who.user).channelId===c.id &&
      !!c.permissionsFor(member)?.has([P.ViewChannel,P.Connect]) &&
      !!c.permissionsFor(this.client.user)?.has([P.ViewChannel,P.Connect,P.SendMessages]) &&
      (member.permissions.has(P.ManageGuild) || this.data.grants.includes(identity(who)));
  }
  issue(who){
    if(!this.eligible(who)) return;
    for(const [pin,p] of this.pending)
      if(p.until<=Date.now() || identity(p.who)===identity(who)) this.pending.delete(pin);
    const pin=randomBytes(8).toString('hex');
    this.pending.set(pin,{who,until:Date.now()+120000});
    return pin;
  }
  redeem(pin){
    const pending=this.pending.get(pin);
    this.pending.delete(pin);
    if(!pending || pending.until<=Date.now() || !this.eligible(pending.who)) return;
    const token=randomBytes(32).toString('hex');
    this.data.devices[digest(token)]=pending.who;
    this.save();
    return token;
  }
  get(token){return this.data.devices[digest(token)];}
  remove(token){delete this.data.devices[digest(token)];this.save();}
  grant(who,allow){
    const id=identity(who);
    this.data.grants=this.data.grants.filter(k=>k!==id);
    if(allow) this.data.grants.push(id);
    else {
      for(const [k,v] of Object.entries(this.data.devices)) if(identity(v)===id) delete this.data.devices[k];
      for(const [k,v] of this.pending) if(identity(v.who)===id) this.pending.delete(k);
    }
    this.save();
  }
  async command(i,call){
    if(!i.isChatInputCommand() || !commands.some(c=>c.name===i.commandName)) return;
    const reply=content=>i.reply({content,flags:MessageFlags.Ephemeral});
    const voice=i.guild?.voiceStates.cache.get(i.user.id);
    if(!voice?.channelId || !voice.member || this.client.guilds.cache.size!==1)
      return reply('Join the voice channel on this server first.');
    const who={user:i.user.id,guild:i.guild.id,channel:voice.channelId};
    if(i.commandName==='studio-stop'){
      if(call?.channel.id!==who.channel) return reply('No recording in this channel.');
      call.end('Stopped in Discord');
      return reply('Recording stopped.');
    }
    if(i.commandName==='studio-access'){
      if(!voice.member.permissions.has(P.ManageGuild)) return reply('Only a server manager can change access.');
      const target=i.options.getUser('member',true);
      if(target.bot) return reply('Choose a person.');
      const allow=i.options.getBoolean('allow',true);
      this.grant({...who,user:target.id},allow);
      call?.refresh();
      return reply(allow?'Recording allowed in your current channel.':'Access removed. Server managers retain their own permissions.');
    }
    const pin=this.issue(who);
    return reply(pin?'Enter this private code in Studio within two minutes. Do not share it.\n`'+pin+'`':
      'Ask a server manager to allow you with /studio-access in this voice channel. Check that Studio can view, join and post here.');
  }
}
