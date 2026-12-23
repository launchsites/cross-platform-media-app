import {login,SetupError} from './setup.mjs';
import {Access,register} from './access.mjs';
import {bridge} from './bridge.mjs';
import {createInterface} from 'node:readline';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

process.umask(0o077);
const root=path.join(os.homedir(),'Movies','Studio Voice');
let stage='initialise local storage';
try {
  if(process.stdin.isTTY) throw new SetupError('Start the helper using the private launcher.');
  const input=createInterface({input:process.stdin,terminal:false});
  let token;
  for await(const line of input){token=line.trim(); break;}
  fs.mkdirSync(root,{recursive:true,mode:0o700});
  stage='sign in to Discord';
  const client=await login(token);
  token=undefined;
  stage='load device permissions';
  const dir=path.join(os.homedir(),'Library','Application Support','Studio Voice',client.user.id);
  fs.mkdirSync(dir,{recursive:true,mode:0o700});
  const access=new Access(client,dir);
  stage='register voice commands in Discord';
  await register(client.guilds.cache.first());
  const server=bridge(client,access,root);
  server.on('error',()=>{console.error('Local bridge unavailable');process.exit(1);});
  server.listen(42761,'127.0.0.1',()=>{
    console.log('Ready for local pairing');
    console.log('Join voice and run /studio-pair in Discord.');
  });
  for(const signal of ['SIGTERM','SIGINT']) process.once(signal,()=>{
    server.close(()=>setTimeout(()=>client.destroy(),1000));
  });
} catch (error) {
  console.error(error instanceof SetupError ? error.message : 'Could not '+stage+'.');
  process.exit(1);
}
