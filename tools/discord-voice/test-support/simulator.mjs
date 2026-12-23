import {setup} from './fixture.mjs';
import Opus from 'opusscript';
import fs from 'node:fs';
import path from 'node:path';
import {execFileSync} from 'node:child_process';
import assert from 'node:assert/strict';
const h=setup();
const pin=h.access.issue(h.who);
const port=Number(process.argv[2]);
assert.ok(port>49000 && port<65536);
h.server.listen(port,'127.0.0.1',()=>console.log('Fixture ready'));
const timeout=setTimeout(()=>process.exit(2),180000);
let sent=false;
const timer=setInterval(()=>{
  if(!sent && h.streams.size===2) {
    sent=true;
    for(const [id,stream] of h.streams){
      const codec=new Opus(48000,1,Opus.Application.VOIP);
      const pcm=Buffer.alloc(1920);
      for(let i=0;i<960;i++)pcm.writeInt16LE(Math.round((id==='a'?11000:1200)*Math.sin(i*Math.PI/(id==='a'?40:20))),i*2);
      for(let i=0;i<100;i++)stream.emit('data',codec.encode(pcm,960));
      codec.delete();
    }
  }
  if(h.stops()){
    assert.equal(h.joins(),1);
    const folder=h.current().tracks.folder;
    for(const name of ['Speaker-1.wav','Speaker-2.wav','Voices.wav']){
      const raw=execFileSync('ffmpeg',['-v','error','-i',path.join(folder,name),'-f','s16le','-']);
      assert.ok(raw.length>=192000 && raw.some(x=>x));
    }
    console.log('Two individual WAV files and mix decoded. One join, one stop.');
    clearInterval(timer);
    clearTimeout(timeout);
    setTimeout(()=>h.server.close(),4000);
  }
},100);
fs.writeFileSync(process.argv[3],pin,{mode:0o600});
