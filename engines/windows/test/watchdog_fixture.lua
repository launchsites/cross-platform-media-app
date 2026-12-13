-- Test-only OBS API doubles. This validates policy/journal behaviour, never a
-- claim that Lua 5.4 proves OBS's bundled LuaJIT, capture hardware or native ABI.
local clock, recording, paused, split_count = 1000000000, false, false, 0
local duration, references, weak_references, timer, frontend = 300, 0, 0, nil, nil
local arm_id, arm_generation = '', ''
local output_exists = false
local output_object = {callbacks={}}
local initial_path = 'C:/footage/first.mkv'
local pending = {}
local writes, warnings = {}, {}
local fail_journal = false
local function clone(value)
  if type(value) ~= 'table' then return value end
  local result={}; for key,item in pairs(value) do result[key]=clone(item) end; return result
end
local function flush_deferred()
  local work=pending; pending={}
  for _,operation in ipairs(work) do operation() end
end
local function emit_file(path)
  local callback=output_object.callbacks.file_changed
  if callback then callback({next_file=path}) end
end
obslua = {
  LOG_ERROR=1, LOG_WARNING=2,
  OBS_FRONTEND_EVENT_RECORDING_STARTED=1, OBS_FRONTEND_EVENT_RECORDING_STOPPED=2,
  OBS_FRONTEND_EVENT_PROFILE_CHANGING=3, OBS_FRONTEND_EVENT_PROFILE_CHANGED=4,
  os_gettime_ns=function() return clock end,
  obs_frontend_recording_active=function() return recording end,
  obs_frontend_recording_paused=function() return paused end,
  obs_frontend_recording_split_file=function() split_count=split_count+1; return true end,
  obs_frontend_get_recording_output=function()
    if not output_exists then return nil end
    references=references+1; return output_object
  end,
  obs_output_get_signal_handler=function(output) return output end,
  obs_output_get_weak_output=function(output) weak_references=weak_references+1; return {output=output} end,
  obs_weak_output_references_output=function(weak,output) return weak.output==output end,
  obs_weak_output_release=function(weak) weak_references=weak_references-1 end,
  obs_output_get_settings=function(output) return {path=initial_path} end,
  obs_output_release=function(output) references=references-1 end,
  signal_handler_add=function(handler,declaration) assert(declaration=='void recording_workspace_probe()'); return true end,
  signal_handler_connect=function(handler,name,callback) table.insert(pending,function() handler.callbacks[name]=callback end) end,
  signal_handler_disconnect=function(handler,name,callback)
    if handler.callbacks[name]==callback then handler.callbacks[name]=nil end
  end,
  signal_handler_signal=function(handler,name,data) if handler.callbacks[name] then handler.callbacks[name](data) end end,
  calldata_create=function() return {} end, calldata_destroy=function(data) end,
  calldata_string=function(data,key) return data[key] or '' end,
  obs_frontend_get_profile_config=function() return {} end,
  config_get_string=function(config,category,key) return 'capture-standard' end,
  obs_get_source_by_name=function(name) return nil end,
  obs_data_create=function() return {} end,
  obs_data_array_create=function() return {} end,
  obs_data_array_push_back=function(array,data) table.insert(array,data) end,
  obs_data_array_release=function(array) end,
  obs_data_set_array=function(data,key,array) data[key]=array end,
  obs_data_create_from_json_file=function(path) return {durationSeconds=duration,recordingId=arm_id,generation=arm_generation} end,
  obs_data_create_from_json_file_safe=function(path,backup) return clone(writes[path]) end,
  obs_data_get_string=function(data,key) return data[key] or '' end,
  obs_data_get_int=function(data,key) return data[key] or 0 end,
  obs_data_get_bool=function(data,key) return data[key] == true end,
  obs_data_set_int=function(data,key,value) data[key]=value end,
  obs_data_set_bool=function(data,key,value) data[key]=value end,
  obs_data_set_string=function(data,key,value) data[key]=value end,
  obs_data_save_json=function(data,path) writes[path]=clone(data); return true end,
  obs_data_save_json_safe=function(data,path,tmp,backup)
    if fail_journal and path:match('/recording%-') then return false end
    writes[path]=clone(data); return true
  end,
  obs_data_release=function(data) end,
  script_log=function(level,message) table.insert(warnings,message) end,
  obs_frontend_add_event_callback=function(callback) table.insert(pending,function() frontend=callback end) end,
  obs_frontend_remove_event_callback=function(callback) assert(callback==frontend); frontend=nil end,
  timer_add=function(callback,interval) assert(interval==1000); timer=callback end,
  timer_remove=function(callback) assert(callback==timer); timer=nil end,
}
local function advance(seconds) clock=clock+seconds*1000000000; flush_deferred(); timer() end
dofile(WATCHDOG_PATH)
script_load({policy_path='owned-policy.json'})
advance(1)
assert(writes['owned-policy.json.heartbeat'].signalReady==false,'Nil idle output must never claim readiness')
output_exists=true
advance(1)
assert(writes['owned-policy.json.heartbeat'].signalReady==false,'Deferred callbacks must not be assumed registered')
advance(1)
assert(writes['owned-policy.json.heartbeat'].signalReady==true)
recording=true; frontend(obslua.OBS_FRONTEND_EVENT_RECORDING_STARTED)
advance(294); assert(split_count==0)
advance(1); assert(split_count==1)
advance(3); assert(split_count==1,'No repeated requests before the actual boundary')
emit_file('C:/footage/second.mkv'); advance(100)
emit_file('C:/footage/third.mkv') -- Native size boundary resets duration.
advance(294); assert(split_count==1)
advance(1); assert(split_count==2)
emit_file('C:/footage/fourth.mkv'); paused=true; advance(200)
paused=false; advance(294); assert(split_count==2)
advance(1); assert(split_count==3,'Paused time must not consume capture duration')
emit_file('C:/footage/fifth.mkv'); duration=60; advance(55); assert(split_count==4)
recording=false; frontend(obslua.OBS_FRONTEND_EVENT_RECORDING_STOPPED)
advance(300); assert(split_count==4)
script_unload(); assert(timer==nil and frontend==nil and references==0 and weak_references==0)

-- Native-only journal coverage while no Flutter observer is running.
script_load({policy_path='owned-policy.json',journal_root='native-journals'})
advance(1); advance(1)
arm_id='recording-native'; arm_generation=string.rep('a',32)
-- The arm is changed immediately before START, with no intervening policy tick.
recording=true; frontend(obslua.OBS_FRONTEND_EVENT_RECORDING_STARTED)
local path='native-journals/recording-native.json'
assert(writes[path].recordingId==arm_id and writes[path].generation==arm_generation)
assert(writes[path].activePath==initial_path and #writes[path].closedSegments==0)
emit_file('C:/footage/part2.mkv'); emit_file('C:/footage/part3.mkv')
recording=false; frontend(obslua.OBS_FRONTEND_EVENT_RECORDING_STOPPED)
assert(writes[path].captureStopped and writes[path].completeSequence)
assert(writes[path].nextSequence==3 and #writes[path].closedSegments==3)
assert(writes[path].closedSegments[1].path==initial_path)
assert(writes[path].closedSegments[3].path=='C:/footage/part3.mkv')
assert(writes[path].closedSegments[3].sequence==2)
emit_file('C:/footage/impossible-late.mkv')
assert(not writes[path].completeSequence,'Late boundaries must revoke completion proof')

arm_id='recording-failure'; arm_generation=string.rep('b',32)
recording=true; frontend(obslua.OBS_FRONTEND_EVENT_RECORDING_STARTED)
fail_journal=true; emit_file('C:/footage/failure2.mkv')
fail_journal=false; emit_file('C:/footage/failure3.mkv')
recording=false; frontend(obslua.OBS_FRONTEND_EVENT_RECORDING_STOPPED)
local failed=writes['native-journals/recording-failure.json']
assert(failed.nextSequence==3 and not failed.completeSequence,'Write failures cannot produce a falsely healthy final count')
assert(#warnings>=2)
script_unload(); assert(references==0 and weak_references==0)

-- Independent native stream view: real API call ordering/pointer contracts are
-- modelled here; this does not emulate GPU encoding or bundled SWIG/LuaJIT ABI.
local streaming, stop_requests, source_refs, encoder_refs, live_views = false,0,0,0,0
local main_video, stream_source = {},{id='scene'}
local stream_output = {}
local record_encoder = {video=main_video,active=false}
local distinct_encoder = {video=main_video,active=false}
local shared_encoder, refuse_binding = false,false
local stream_gen = string.rep('c',32)
obslua.OBS_FRONTEND_EVENT_STREAMING_STARTING=5
obslua.OBS_FRONTEND_EVENT_STREAMING_STARTED=6
obslua.OBS_FRONTEND_EVENT_STREAMING_STOPPED=7
obslua.obs_data_create_from_json_file=function(path)
  return {durationSeconds=duration,recordingId=arm_id,generation=arm_generation,
    streamViewEnabled=true,streamSceneName='recording-workspace-stream',streamViewGeneration=stream_gen}
end
obslua.obs_get_source_by_name=function(name)
  if name=='recording-workspace-stream' then source_refs=source_refs+1; return stream_source end
  return nil
end
obslua.obs_source_get_id=function(source) return source.id end
obslua.obs_source_release=function(source) source_refs=source_refs-1 end
obslua.config_get_string=function(config,category,key)
  if key=='RecEncoder' then return 'obs_x264' end
  return 'capture-standard'
end
obslua.obs_get_video=function() return main_video end
obslua.obs_frontend_streaming_active=function() return streaming end
obslua.obs_frontend_streaming_stop=function() stop_requests=stop_requests+1 end
obslua.obs_frontend_get_streaming_output=function() references=references+1; return stream_output end
obslua.obs_output_get_video_encoder=function(out)
  if out==stream_output then return shared_encoder and record_encoder or distinct_encoder end
  return record_encoder
end
obslua.obs_encoder_get_ref=function(encoder) encoder_refs=encoder_refs+1; return encoder end
obslua.obs_encoder_release=function(encoder) encoder_refs=encoder_refs-1 end
obslua.obs_encoder_active=function(encoder) return encoder.active end
obslua.obs_encoder_video=function(encoder) return encoder.video end
obslua.obs_encoder_set_video=function(encoder,video)
  assert(not encoder.active,'An active encoder must never be rebound')
  if not refuse_binding then encoder.video=video end
end
obslua.obs_view_create=function() return {} end
obslua.obs_view_set_source=function(view,index,source) assert(index==0); view.source=source end
obslua.obs_view_add=function(view) live_views=live_views+1; view.added=true; view.video={}; return view.video end
obslua.obs_view_remove=function(view)
  assert(not distinct_encoder.active and distinct_encoder.video==main_video,'Never remove an encoder-owned active video mix')
  if view.added then live_views=live_views-1; view.added=false end
end
obslua.obs_view_destroy=function(view) assert(not view.added) end
-- The host runtime has no OBS LuaJIT FFI. Inject only the already-tested C API
-- facade here; real DLL symbol resolution/ABI remains a Windows release gate.
package.preload['ffi']=function() return {cdef=function() end,load=function() return obslua end} end
dofile(WATCHDOG_PATH)
script_load({policy_path='owned-policy.json',journal_root='native-journals'})
advance(1); advance(1)
local status= 'owned-policy.json.stream-view.json'
assert(writes[status].ready and not writes[status].bound and live_views==0,'No extra render mix while idle')
frontend(obslua.OBS_FRONTEND_EVENT_STREAMING_STARTING)
assert(writes[status].bound and writes[status].boundGeneration==stream_gen)
assert(distinct_encoder.video~=main_video and record_encoder.video==main_video,'Only streaming encoder may receive overlay view')
assert(live_views==1 and encoder_refs==1 and source_refs==0)
streaming=true; distinct_encoder.active=true
frontend(obslua.OBS_FRONTEND_EVENT_STREAMING_STARTED)
assert(stop_requests==0)
advance(1)
assert(writes[status].bound,'Binding survives frontend absence/timer ticks')
streaming=false; distinct_encoder.active=false
frontend(obslua.OBS_FRONTEND_EVENT_STREAMING_STOPPED)
assert(distinct_encoder.video==main_video and live_views==0 and encoder_refs==0)
shared_encoder=true
frontend(obslua.OBS_FRONTEND_EVENT_STREAMING_STARTING)
assert(not writes[status].bound and writes[status].error=='encodersNotIndependent')
recording=true
frontend(obslua.OBS_FRONTEND_EVENT_STREAMING_STARTED)
assert(stop_requests==1 and recording,'A failed stream composition must not stop recording')
recording=false;shared_encoder=false;refuse_binding=true
frontend(obslua.OBS_FRONTEND_EVENT_STREAMING_STARTING)
assert(not writes[status].bound and writes[status].error=='bindingRefused')
assert(live_views==0 and encoder_refs==0 and record_encoder.video==main_video)
refuse_binding=false
script_unload()
assert(references==0 and weak_references==0 and encoder_refs==0 and source_refs==0 and live_views==0)
