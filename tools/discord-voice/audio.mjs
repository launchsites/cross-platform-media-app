import fs from 'node:fs';
import path from 'node:path';
import Opus from 'opusscript';

const rate = 48000;
function header(frames) {
  const b = Buffer.alloc(44);
  b.write('RIFF'); b.writeUInt32LE(36 + frames*2,4); b.write('WAVEfmt ',8);
  b.writeUInt32LE(16,16); b.writeUInt16LE(1,20); b.writeUInt16LE(1,22);
  b.writeUInt32LE(rate,24); b.writeUInt32LE(rate*2,28);
  b.writeUInt16LE(2,32); b.writeUInt16LE(16,34);
  b.write('data',36); b.writeUInt32LE(frames*2,40);
  return b;
}
function write(fd,data,offset) {
  if (fs.writeSync(fd,data,0,data.length,offset)!==data.length) throw Error('Short audio write');
}
export class Tracks {
  constructor(root, clock = () => performance.now()) {
    this.folder = fs.mkdtempSync(path.join(root,'voice-'));
    this.clock = clock;
    this.zero = clock();
    this.tracks = new Map();
  }
  frames() { return Math.round((this.clock()-this.zero)*48); }
  accept(speaker,packet) {
    let t = this.tracks.get(speaker);
    if (!t) {
      const file = path.join(this.folder,'Speaker-'+(this.tracks.size+1)+'.wav');
      t = {file, fd:fs.openSync(file+'.partial','wx+',0o600),
        decoder:new Opus(rate,1,Opus.Application.VOIP), end:0, energy:0, count:0};
      this.tracks.set(speaker,t);
    }
    const pcm = t.decoder.decode(packet);
    // AudioReceiveStream supplies Opus without RTP timestamps. Preserve pauses
    // using monotonic arrival time, absorbing small variations in delivery.
    const arrival = Math.max(0,this.frames()-pcm.length/2);
    const start = arrival > t.end + 2400 ? arrival : t.end;
    write(t.fd,pcm,44 + start*2);
    t.end = start+pcm.length/2;
    for(let i=0;i<pcm.length;i+=2) {
      const x=pcm.readInt16LE(i);
      if(Math.abs(x)>200) { t.energy+=x*x; t.count++; }
    }
  }
  finish() {
    const all = [...this.tracks.values()];
    if (!all.length) return false;
    const frames = Math.max(this.frames(),...all.map(t=>t.end));
    let mix;
    const file=path.join(this.folder,'Voices.wav');
    try {
      for(const t of all) {
        fs.ftruncateSync(t.fd,44+frames*2);
        write(t.fd,header(frames),0);
        fs.fsyncSync(t.fd);
        t.gain = t.count ? Math.min(6,3200/Math.sqrt(t.energy/t.count)) : 1;
      }
      mix=fs.openSync(file+'.partial','wx',0o600);
      write(mix,header(frames),0);
      for(let pos=0;pos<frames;pos+=rate) {
        const sum=new Float32Array(Math.min(rate,frames-pos));
        const b=Buffer.alloc(sum.length*2);
        for(const t of all) {
          if(fs.readSync(t.fd,b,0,b.length,44+pos*2)!==b.length) throw Error('Short audio read');
          for(let i=0;i<sum.length;i++) sum[i]+=b.readInt16LE(i*2)*t.gain;
        }
        for(let i=0;i<sum.length;i++) b.writeInt16LE(Math.round(32767*Math.tanh(sum[i]/32767)),i*2);
        write(mix,b,44+pos*2);
      }
      fs.fsyncSync(mix);
    } finally {
      for(const t of all) { t.decoder.delete(); fs.closeSync(t.fd); }
      if(mix!==undefined) fs.closeSync(mix);
    }
    for(const t of all) fs.renameSync(t.file+'.partial',t.file);
    fs.renameSync(file+'.partial',file);
    return true;
  }
}
