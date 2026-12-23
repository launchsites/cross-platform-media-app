import {joinVoiceChannel, entersState, VoiceConnectionStatus} from '@discordjs/voice';
import {Tracks} from './audio.mjs';

export class Call {
  constructor(channel, root, onEnd, join=joinVoiceChannel) {
    Object.assign(this,{channel,root,onEnd,join});
    this.clients=new Map();
    this.roster=new Set(this.members().map(m=>m.id));
    this.streams=new Map();
    this.started=performance.now();
    this.state='Preparing';
  }
  members() {
    return [...this.channel.members.values()].filter(m=>m.id!==this.channel.client.user.id);
  }
  rosterKnown() {
    for(const state of this.channel.guild.voiceStates.cache.values()) {
      if(state.channelId===this.channel.id && !state.member) return false;
    }
    return true;
  }
  async open() {
    if(!this.allowed()) return this.end('Access changed');
    this.message=await this.channel.send({
      content:'🔴 Studio is starting a voice recording. Separate voices and a mix will be saved on the host computer. Anyone here can use /studio-stop.'});
    if (this.done) {this.announceEnd(); return;}
    this.refresh();
  }
  allowed() {
    const members=this.members();
    return !this.done && this.rosterKnown() && members.length>0 && members.length<=4 &&
      members.every(m=>!m.user.bot && this.roster.has(m.id)) &&
      this.clients.size>0 && [...this.clients.values()].every(c=>c.allowed());
  }
  refresh() {
    if(this.done) return;
    if(!this.allowed()) return this.end('Channel or access changed');
    if(!this.message) return;
    for(const id of this.roster) if(!this.channel.members.has(id)) this.roster.delete(id);
    if(!this.connection) {
      this.state='Joining Discord';
      this.connection=this.join({channelId:this.channel.id,guildId:this.channel.guild.id,
        adapterCreator:this.channel.guild.voiceAdapterCreator,selfDeaf:false,selfMute:true,daveEncryption:true});
      this.connection.on('error',()=>this.end('Voice connection failed'));
      this.connection.on(VoiceConnectionStatus.Disconnected,()=>this.end('Voice disconnected'));
      this.connect().catch(()=>this.end('Could not start voice recording'));
    }
  }
  async connect() {
    await entersState(this.connection,VoiceConnectionStatus.Ready,20000);
    if(!this.allowed()) return this.end();
    await this.message.edit({content:'🔴 Studio is recording voices on the host computer. Anyone here can use /studio-stop.'});
    if(!this.allowed()) return this.end();
    this.tracks=new Tracks(this.root);
    this.state='Listening for voices';
    for(const {id} of this.members()) {
      const stream=this.connection.receiver.subscribe(id);
      this.streams.set(id,stream);
      stream.on('error',()=>this.end('Voice audio interrupted'));
      stream.on('data',packet=>{
        if(!this.allowed() || !this.roster.has(id) || !this.channel.members.has(id)) return;
        try {this.tracks.accept(id,packet); this.state='Recording voices';}
        catch {this.end('Could not save voice audio');}
      });
    }
  }
  tick() {
    const now=performance.now();
    for(const [id,{time}] of this.clients) if(now-time>20000) this.clients.delete(id);
    if(!this.clients.size || now-this.started>=600000) this.end();
    else this.refresh();
  }
  announceEnd() {
    this.message?.edit({content:'Studio voice session ended.',components:[]}).catch(()=>{});
  }
  end(reason) {
    if(this.done) return;
    this.done=true;
    for(const stream of this.streams.values()) stream.destroy();
    if(this.connection && this.connection.state.status!==VoiceConnectionStatus.Destroyed) this.connection.destroy();
    this.announceEnd();
    try {
      const saved=this.tracks?.finish();
      this.state=[reason,saved?'Voices saved on the Mac':'No voices saved'].filter(Boolean).join(' · ');
    } catch {this.state='Saving failed. Check the partial files on the Mac.';}
    this.onEnd(this);
  }
}
