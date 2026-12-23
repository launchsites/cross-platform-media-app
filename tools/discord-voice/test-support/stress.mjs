// Accelerated file/codec test. No voice connection or microphone.
import {Tracks} from '../audio.mjs';
import Opus from 'opusscript';
import {execFileSync} from 'node:child_process';
import {mkdtempSync,statSync,rmSync} from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import assert from 'node:assert/strict';
const root=mkdtempSync(path.join(os.tmpdir(),'studio-synthetic-voice-'));
let elapsed=0;
const tracks=new Tracks(root,()=>elapsed);
const packets=[200,300,400,500].map((hz,speaker)=>{
  const codec=new Opus(48000,1,Opus.Application.VOIP);
  const pcm=Buffer.alloc(1920);
  for(let i=0;i<960;i++)pcm.writeInt16LE(Math.round((2000<<speaker)*Math.sin(2*Math.PI*i*hz/48000)),i*2);
  const cycle=Array.from({length:50},()=>codec.encode(pcm,960));
  codec.delete();
  return cycle;
});
const start=performance.now();
for(let n=0;n<30000;n++){
  elapsed=(n+1)*20;
  for(let i=0;i<4;i++) if(n<15000 || n>=15100) tracks.accept(i,packets[i][n%50]);
}
const finalizing=performance.now();
assert.ok(tracks.finish());
const finished=performance.now();
for(const name of ['Speaker-1','Speaker-2','Speaker-3','Speaker-4','Voices']){
  const file=path.join(tracks.folder,name+'.wav');
  assert.equal(statSync(file).size,44+600*48000*2);
  const raw=execFileSync('ffmpeg',['-v','error','-ss','299','-t','4','-i',file,'-f','s16le','-']);
  assert.ok(raw.subarray(0,96000).some(x=>x));
  assert.ok(raw.subarray(96000,288000).every(x=>!x));
  assert.ok(raw.subarray(288000).some(x=>x));
  execFileSync('ffmpeg',['-v','error','-xerror','-i',file,'-f','null','-']);
}
console.log(JSON.stringify({syntheticSeconds:600,speakers:4,alignedSilentGapSeconds:2,decodeMs:Math.round(finalizing-start),finalizeMs:Math.round(finished-finalizing),wavFiles:5,bytes:5*(44+600*96000)}));
rmSync(root,{recursive:true});
