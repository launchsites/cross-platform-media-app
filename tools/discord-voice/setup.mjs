import {execFileSync} from 'node:child_process';
import {Client, GatewayIntentBits, Events, PermissionFlagsBits as P} from 'discord.js';
import {once} from 'node:events';

export const permissions=[P.ViewChannel,P.Connect,P.SendMessages];
export class SetupError extends Error {}

export async function login(token, {
  client=new Client({intents:[GatewayIntentBits.Guilds,GatewayIntentBits.GuildVoiceStates]}),
  openInvite=url=>execFileSync('open',[url]),
  readyMs=30000, inviteMs=180000
}={}) {
  if(!token) throw new SetupError('No bot token supplied. The helper is offline.');
  const ready=new AbortController();
  const timer=setTimeout(()=>ready.abort(),readyMs);
  try {
    await Promise.all([once(client,Events.ClientReady,{signal:ready.signal}),client.login(token)]);
  } catch (error) {
    client.destroy();
    throw new SetupError(error.code==='TokenInvalid' || error.status===401 ?
      'Discord rejected the bot token.' : 'Discord sign-in did not complete. Check the network and bot configuration.');
  } finally {
    clearTimeout(timer);
    ready.abort();
  }
  if(!client.guilds.cache.size) {
    const invite=client.generateInvite({scopes:['bot','applications.commands'],permissions});
    const waiting=new AbortController();
    const deadline=setTimeout(()=>waiting.abort(),inviteMs);
    try {
      const approval=once(client,Events.GuildCreate,{signal:waiting.signal});
      await Promise.all([approval,Promise.resolve().then(()=>openInvite(invite))]);
    } catch {
      client.destroy();
      throw new SetupError('Discord invite was not completed.');
    } finally {
      clearTimeout(deadline);
      waiting.abort();
    }
  }
  if(client.guilds.cache.size!==1) {
    client.destroy();
    throw new SetupError('Use a dedicated bot installed in one private Discord server.');
  }
  return client;
}
