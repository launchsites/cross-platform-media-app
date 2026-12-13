-- Managed OBS 33.0.3: public bundled obslua/frontend APIs, no OBS fork.
-- Duration splitting survives a Flutter crash; native output size splitting
-- remains enabled separately. File-change callbacks identify actual boundaries.
local obs = obslua
local policy_path = ''
local duration_seconds = 300
local last_boundary_ns = 0
local last_tick_ns = 0
local waiting_for_split = false
local output = nil
local handler = nil
local weak_output = nil
local heartbeat_sequence = 0
local obs_session_nonce = string.format('%.0f', obs.os_gettime_ns())
local signal_ready = false
local warned = false
local journal_root = ''
local armed_id, armed_generation = '', ''
local journal, journal_segments, journal_path = nil, nil, ''
local journal_id, journal_generation, active_path, segment_start_utc = '', '', '', ''
local sequence, revision = 0, 0
local journal_continuity, journal_healthy, journal_stopped = false, true, false
local journal_file_changed
-- Separate public libobs render view for streaming. The frontend records its
-- unchanged main video mix; only the distinct stream encoder is rebound during
-- synchronous STREAMING_STARTING, after output setup and before initialization.
local stream_view_enabled, stream_view_bound = false, false
local stream_scene, stream_generation, stream_bound_generation = '', '', ''
local stream_view, stream_video, stream_encoder = nil, nil, nil
local stream_error, stream_state_sequence = '', 0
-- OBS explicitly opens LuaJIT's FFI library. Public C pointers are required:
-- opaque SWIG userdata has no reliable native-pointer equality contract.
local stream_native, stream_ffi_attempted = nil, false
local function stream_api_ready()
  if stream_ffi_attempted then return stream_native ~= nil end
  stream_ffi_attempted = true
  local ok, api = pcall(function()
    local ffi = require('ffi')
    ffi.cdef[[
      void *obs_view_create(void);
      void obs_view_destroy(void *view);
      void obs_view_set_source(void *view, uint32_t channel, void *source);
      void *obs_view_add(void *view);
      void obs_view_remove(void *view);
      void *obs_get_video(void);
      void *obs_get_source_by_name(const char *name);
      void obs_source_release(void *source);
      void *obs_output_get_video_encoder(const void *output);
      void obs_output_release(void *output);
      void *obs_encoder_get_ref(void *encoder);
      void obs_encoder_release(void *encoder);
      bool obs_encoder_active(const void *encoder);
      void obs_encoder_set_video(void *encoder, void *video);
      void *obs_encoder_video(const void *encoder);
      void *obs_frontend_get_streaming_output(void);
      void *obs_frontend_get_recording_output(void);
    ]]
    -- These are already-loaded modules of the exact pinned managed process.
    local core, frontend = ffi.load('obs'), ffi.load('obs-frontend-api')
    local result = {}
    local names = {'obs_view_create','obs_view_destroy','obs_view_set_source','obs_view_add',
      'obs_view_remove','obs_get_video','obs_get_source_by_name','obs_source_release',
      'obs_output_get_video_encoder','obs_output_release','obs_encoder_get_ref',
      'obs_encoder_release','obs_encoder_active','obs_encoder_set_video','obs_encoder_video'}
    for _,name in ipairs(names) do result[name] = core[name] end
    result.obs_frontend_get_streaming_output = frontend.obs_frontend_get_streaming_output
    result.obs_frontend_get_recording_output = frontend.obs_frontend_get_recording_output
    return result
  end)
  if ok then stream_native = api end
  return stream_native ~= nil
end
local function stream_prepared()
  if not stream_view_enabled or not signal_ready or not stream_api_ready() or
      stream_scene ~= 'recording-workspace-stream' or
      not stream_generation:match('^[a-f0-9]+$') or #stream_generation ~= 32 then return false end
  local source = obs.obs_get_source_by_name(stream_scene)
  if source == nil then return false end
  local is_scene = obs.obs_source_get_id(source) == 'scene'
  obs.obs_source_release(source)
  local config = obs.obs_frontend_get_profile_config()
  local encoder_id = obs.config_get_string(config, 'AdvOut', 'RecEncoder')
  return is_scene and encoder_id ~= nil and encoder_id ~= '' and encoder_id ~= 'none'
end
local function write_stream_view_state()
  if policy_path == '' then return end
  local data = obs.obs_data_create()
  stream_state_sequence = stream_state_sequence + 1
  obs.obs_data_set_int(data, 'schemaVersion', 1)
  obs.obs_data_set_int(data, 'supportVersion', 1)
  obs.obs_data_set_int(data, 'sequence', stream_state_sequence)
  obs.obs_data_set_bool(data, 'enabled', stream_view_enabled)
  local prepared_ok, prepared = pcall(stream_prepared)
  obs.obs_data_set_bool(data, 'ready', prepared_ok and prepared)
  if not prepared_ok then stream_error = 'capabilityQueryFailed' end
  obs.obs_data_set_bool(data, 'bound', stream_view_bound)
  obs.obs_data_set_string(data, 'generation', stream_generation)
  obs.obs_data_set_string(data, 'boundGeneration', stream_bound_generation)
  obs.obs_data_set_string(data, 'sceneName', stream_scene)
  obs.obs_data_set_string(data, 'obsSessionNonce', obs_session_nonce)
  obs.obs_data_set_string(data, 'error', stream_error)
  obs.obs_data_save_json_safe(data, policy_path .. '.stream-view.json', 'tmp', 'bak')
  obs.obs_data_release(data)
end
local function release_stream_view()
  if stream_encoder ~= nil then
    -- Never change an active encoder or destroy a video mix still in use.
    if stream_native.obs_encoder_active(stream_encoder) then return false end
    stream_native.obs_encoder_set_video(stream_encoder, stream_native.obs_get_video())
    if stream_native.obs_encoder_video(stream_encoder) ~= stream_native.obs_get_video() then return false end
    stream_native.obs_encoder_release(stream_encoder)
    stream_encoder = nil
  end
  if stream_view ~= nil then
    stream_native.obs_view_remove(stream_view)
    stream_native.obs_view_set_source(stream_view, 0, nil)
    stream_native.obs_view_destroy(stream_view)
  end
  stream_view, stream_video = nil, nil
  stream_view_bound, stream_bound_generation = false, ''
  return true
end
local function bind_stream_view()
  stream_error = ''
  if not stream_view_enabled then return end
  if not stream_prepared() then stream_error = 'notPrepared'; return end
  if not release_stream_view() then stream_error = 'encoderStillActive'; return end
  local stream_output = stream_native.obs_frontend_get_streaming_output()
  local record_output = stream_native.obs_frontend_get_recording_output()
  if stream_output == nil or record_output == nil then
    if stream_output ~= nil then stream_native.obs_output_release(stream_output) end
    if record_output ~= nil then stream_native.obs_output_release(record_output) end
    stream_error = 'outputsUnavailable'; return
  end
  local encoder = stream_native.obs_output_get_video_encoder(stream_output)
  local record_encoder = stream_native.obs_output_get_video_encoder(record_output)
  -- FFI cdata compares the actual C pointers, including opaque video_t values.
  -- A shared encoder must never be rebound into the recording path.
  if encoder == nil or record_encoder == nil or encoder == record_encoder or
      stream_native.obs_encoder_active(encoder) or
      stream_native.obs_encoder_video(record_encoder) ~= stream_native.obs_get_video() then
    stream_native.obs_output_release(stream_output); stream_native.obs_output_release(record_output)
    stream_error = 'encodersNotIndependent'; return
  end
  stream_encoder = stream_native.obs_encoder_get_ref(encoder)
  stream_native.obs_output_release(stream_output); stream_native.obs_output_release(record_output)
  local source = stream_native.obs_get_source_by_name(stream_scene)
  if source == nil then stream_error = 'sceneUnavailable'; release_stream_view(); return end
  stream_view = stream_native.obs_view_create()
  if stream_view == nil then
    stream_native.obs_source_release(source); stream_error = 'viewUnavailable'; release_stream_view(); return
  end
  stream_native.obs_view_set_source(stream_view, 0, source)
  stream_native.obs_source_release(source)
  stream_video = stream_native.obs_view_add(stream_view)
  if stream_video == nil then stream_error = 'videoUnavailable'; release_stream_view(); return end
  stream_native.obs_encoder_set_video(stream_encoder, stream_video)
  stream_view_bound = stream_native.obs_encoder_video(stream_encoder) == stream_video
  if stream_view_bound then
    stream_bound_generation = stream_generation
  else
    stream_error = 'bindingRefused'; release_stream_view()
  end
end
local function utc_now() return os.date('!%Y-%m-%dT%H:%M:%SZ') end

local function release_journal()
  if journal ~= nil then obs.obs_data_release(journal) end
  if journal_segments ~= nil then obs.obs_data_array_release(journal_segments) end
  journal, journal_segments = nil, nil
end
local function checkpoint_journal()
  if journal == nil then return end
  revision = revision + 1
  obs.obs_data_set_int(journal, 'revision', revision)
  obs.obs_data_set_string(journal, 'activePath', active_path)
  obs.obs_data_set_string(journal, 'activeObservedStartUtc', segment_start_utc)
  obs.obs_data_set_int(journal, 'nextSequence', sequence)
  obs.obs_data_set_bool(journal, 'captureStopped', journal_stopped)
  obs.obs_data_set_bool(journal, 'completeSequence', journal_continuity and journal_healthy)
  obs.obs_data_set_string(journal, 'observedEndUtc', utc_now())
  if not obs.obs_data_save_json_safe(journal, journal_path, 'tmp', 'bak') then
    journal_healthy = false
    journal_continuity = false
    obs.script_log(obs.LOG_WARNING, 'Native recording metadata could not be checkpointed. Original media remains on disk.')
  end
end
local function append_closed_candidate()
  if journal == nil or active_path == '' then journal_continuity = false; return end
  if sequence >= 20000 then
    journal_continuity = false
    journal_healthy = false
    obs.script_log(obs.LOG_WARNING, 'Native recording journal capacity reached. Original media remains on disk.')
    return
  end
  local item = obs.obs_data_create()
  obs.obs_data_set_string(item, 'path', active_path)
  obs.obs_data_set_int(item, 'sequence', sequence)
  obs.obs_data_set_string(item, 'observedStartUtc', segment_start_utc)
  obs.obs_data_set_string(item, 'observedEndUtc', utc_now())
  obs.obs_data_array_push_back(journal_segments, item)
  obs.obs_data_release(item)
  sequence = sequence + 1
end
local function begin_native_journal()
  release_journal()
  if journal_root == '' or armed_id == '' or armed_generation == '' or
      not armed_id:match('^[A-Za-z0-9_-]+$') or #armed_id > 128 or
      not armed_generation:match('^[a-f0-9]+$') or #armed_generation ~= 32 then return end
  journal_path = journal_root .. '/' .. armed_id .. '.json'
  local previous = obs.obs_data_create_from_json_file_safe(journal_path, 'bak')
  if previous ~= nil then
    local used = obs.obs_data_get_string(previous, 'generation') == armed_generation
    obs.obs_data_release(previous)
    if used then
      obs.script_log(obs.LOG_WARNING, 'An already-consumed recording identity will not be reused for a different recording.')
      return
    end
  end
  journal_id, journal_generation = armed_id, armed_generation
  sequence, revision = 0, 0
  journal_continuity, journal_healthy, journal_stopped = signal_ready, true, false
  active_path = ''
  if output ~= nil then
    local settings = obs.obs_output_get_settings(output)
    active_path = obs.obs_data_get_string(settings, 'path')
    obs.obs_data_release(settings)
  end
  if active_path == '' then journal_continuity = false end
  segment_start_utc = utc_now()
  journal = obs.obs_data_create()
  journal_segments = obs.obs_data_array_create()
  obs.obs_data_set_int(journal, 'schemaVersion', 1)
  obs.obs_data_set_string(journal, 'recordingId', journal_id)
  obs.obs_data_set_string(journal, 'generation', journal_generation)
  obs.obs_data_set_string(journal, 'obsSessionNonce', obs_session_nonce)
  obs.obs_data_set_bool(journal, 'startedObserved', true)
  obs.obs_data_set_string(journal, 'timingSource', 'native OBS event observation')
  obs.obs_data_set_array(journal, 'closedSegments', journal_segments)
  checkpoint_journal()
end
journal_file_changed = function(cd)
  if journal == nil then return end
  if journal_stopped then
    journal_continuity = false
    checkpoint_journal()
    obs.script_log(obs.LOG_WARNING, 'A boundary arrived after native recording completion; completion proof was revoked.')
    return
  end
  local next_path = obs.calldata_string(cd, 'next_file')
  if next_path == nil or next_path == '' then journal_continuity = false; checkpoint_journal(); return end
  if next_path == active_path then return end
  append_closed_candidate()
  active_path = next_path
  segment_start_utc = utc_now()
  checkpoint_journal()
end

local function on_file_changed(cd)
  if journal_file_changed ~= nil then journal_file_changed(cd) end
  last_boundary_ns = obs.os_gettime_ns()
  last_tick_ns = last_boundary_ns
  waiting_for_split = false
end

local function on_registration_probe(cd) signal_ready = true end
local function probe_registration()
  if handler == nil then return end
  local data = obs.calldata_create()
  obs.signal_handler_signal(handler, 'recording_workspace_probe', data)
  obs.calldata_destroy(data)
end

local function detach_output()
  if handler ~= nil then
    obs.signal_handler_disconnect(handler, 'file_changed', on_file_changed)
    obs.signal_handler_disconnect(handler, 'recording_workspace_probe', on_registration_probe)
  end
  if weak_output ~= nil then obs.obs_weak_output_release(weak_output) end
  weak_output = nil
  if output ~= nil then obs.obs_output_release(output) end
  output = nil
  handler = nil
  signal_ready = false
end

local function attach_output()
  local current = obs.obs_frontend_get_recording_output()
  if current == nil then return false end
  if output ~= nil and weak_output ~= nil and obs.obs_weak_output_references_output(weak_output, current) then
    obs.obs_output_release(current)
    return true
  end
  detach_output()
  output = current
  weak_output = obs.obs_output_get_weak_output(output)
  handler = obs.obs_output_get_signal_handler(output)
  obs.signal_handler_connect(handler, 'file_changed', on_file_changed)
  obs.signal_handler_add(handler, 'void recording_workspace_probe()')
  obs.signal_handler_connect(handler, 'recording_workspace_probe', on_registration_probe)
  return true
end

local function read_policy()
  if policy_path == '' then return end
  local data = obs.obs_data_create_from_json_file(policy_path)
  if data ~= nil then
    local seconds = obs.obs_data_get_int(data, 'durationSeconds')
    if seconds >= 10 and seconds <= 300 then duration_seconds = seconds end
    armed_id = obs.obs_data_get_string(data, 'recordingId')
    armed_generation = obs.obs_data_get_string(data, 'generation')
    stream_view_enabled = obs.obs_data_get_bool(data, 'streamViewEnabled')
    stream_scene = obs.obs_data_get_string(data, 'streamSceneName')
    stream_generation = obs.obs_data_get_string(data, 'streamViewGeneration')
    obs.obs_data_release(data)
  end
end

local function write_capture_audio_state()
  if policy_path == '' then return end
  local data = obs.obs_data_create()
  obs.obs_data_set_int(data, 'schemaVersion', 1)
  local source = obs.obs_get_source_by_name('recording-workspace-captureCard')
  if source ~= nil then
    local settings = obs.obs_source_get_settings(source)
    obs.obs_data_set_string(data, 'videoDeviceId', obs.obs_data_get_string(settings, 'video_device_id'))
    obs.obs_data_set_string(data, 'audioDeviceId', obs.obs_data_get_string(settings, 'audio_device_id'))
    obs.obs_data_set_bool(data, 'customAudio', obs.obs_data_get_bool(settings, 'use_custom_audio_device'))
    obs.obs_data_set_bool(data, 'audioConfigured', obs.obs_source_audio_active(source))
    obs.obs_data_set_bool(data, 'sourceShowing', obs.obs_source_showing(source))
    obs.obs_data_release(settings)
    obs.obs_source_release(source)
  end
  obs.obs_data_save_json(data, policy_path .. '.capture-card.json')
  obs.obs_data_release(data)
end

local function heartbeat()
  if policy_path == '' then return end
  local data = obs.obs_data_create()
  obs.obs_data_set_int(data, 'schemaVersion', 1)
  heartbeat_sequence = heartbeat_sequence + 1
  obs.obs_data_set_int(data, 'heartbeatSequence', heartbeat_sequence)
  obs.obs_data_set_string(data, 'obsSessionNonce', obs_session_nonce)
  obs.obs_data_set_string(data, 'activeRecordingId', journal ~= nil and not journal_stopped and journal_id or '')
  obs.obs_data_set_string(data, 'activeGeneration', journal ~= nil and not journal_stopped and journal_generation or '')
  obs.obs_data_set_int(data, 'durationSeconds', duration_seconds)
  obs.obs_data_set_bool(data, 'journalHealthy', not obs.obs_frontend_recording_active() or journal_healthy)
  obs.obs_data_set_bool(data, 'signalReady', signal_ready)
  local config = obs.obs_frontend_get_profile_config()
  obs.obs_data_set_string(data, 'profileName', obs.config_get_string(config, 'General', 'Name'))
  obs.obs_data_set_int(data, 'journalSupportVersion', 1)
  obs.obs_data_set_string(data, 'policyPath', policy_path)
  obs.obs_data_set_string(data, 'journalRoot', journal_root)
  local journal_ready = false
  if journal_root ~= '' then
    local probe = obs.obs_data_create()
    obs.obs_data_set_int(probe, 'schemaVersion', 1)
    journal_ready = obs.obs_data_save_json_safe(probe, journal_root .. '/watchdog-ready.json', 'tmp', 'bak')
    obs.obs_data_release(probe)
  end
  obs.obs_data_set_bool(data, 'journalReady', journal_ready)
  -- OBS's UTF-8 file API supports account/folder names that Lua io.open on
  -- Windows may not. The UI checks this file's actual recent modification time.
  obs.obs_data_save_json(data, policy_path .. '.heartbeat')
  obs.obs_data_release(data)
  write_stream_view_state()
end

function managed_segment_tick()
  if type(obs.obs_frontend_recording_split_file) ~= 'function' or
      type(obs.signal_handler_connect) ~= 'function' then
    if not warned then obs.script_log(obs.LOG_ERROR, 'Native segment splitting APIs unavailable.'); warned = true end
    return
  end
  read_policy()
  write_capture_audio_state()
  local now = obs.os_gettime_ns()
  if not obs.obs_frontend_recording_active() then
    attach_output()
    probe_registration()
    last_boundary_ns = 0
    last_tick_ns = now
    waiting_for_split = false
    heartbeat()
    return
  end
  if not attach_output() then return end
  if last_boundary_ns == 0 then last_boundary_ns = now end
  if obs.obs_frontend_recording_paused() then
    if last_tick_ns > 0 then last_boundary_ns = last_boundary_ns + (now - last_tick_ns) end
  elseif not waiting_for_split and now - last_boundary_ns >= (duration_seconds - 5) * 1000000000 then
    if obs.obs_frontend_recording_split_file() then
      waiting_for_split = true
    else
      obs.script_log(obs.LOG_WARNING, 'Native segment rotation was refused; original recording remains active.')
      return
    end
  end
  last_tick_ns = now
  heartbeat()
end

local function on_frontend_event(event)
  if event == obs.OBS_FRONTEND_EVENT_STREAMING_STARTING then
    read_policy()
    local ok = pcall(bind_stream_view)
    if not ok then stream_error = 'bindingFailed'; stream_view_bound = false end
    write_stream_view_state()
  elseif event == obs.OBS_FRONTEND_EVENT_STREAMING_STARTED then
    if stream_view_enabled and not stream_view_bound then
      -- The frontend has no cancel-start API. Stop only this failed stream;
      -- recording remains on its untouched main mix. No overlay is baked in.
      obs.obs_frontend_streaming_stop()
    end
    write_stream_view_state()
  elseif event == obs.OBS_FRONTEND_EVENT_STREAMING_STOPPED then
    if stream_api_ready() then release_stream_view() end
    write_stream_view_state()
  elseif event == obs.OBS_FRONTEND_EVENT_RECORDING_STARTED then
    last_boundary_ns = obs.os_gettime_ns()
    last_tick_ns = last_boundary_ns
    waiting_for_split = false
    read_policy()
    attach_output()
    begin_native_journal()
  elseif event == obs.OBS_FRONTEND_EVENT_RECORDING_STOPPED then
    if journal ~= nil and not journal_stopped then
      append_closed_candidate()
      active_path = ''
      journal_stopped = true
      checkpoint_journal()
    end
    last_boundary_ns = 0
    waiting_for_split = false
  elseif event == obs.OBS_FRONTEND_EVENT_PROFILE_CHANGING then
    if stream_api_ready() then release_stream_view() end
    detach_output()
  elseif event == obs.OBS_FRONTEND_EVENT_PROFILE_CHANGED then
    attach_output()
  end
end

function script_description()
  return 'Managed segment recovery and isolated stream render view. No capture-device selection or network access.'
end
function script_update(settings)
  policy_path = obs.obs_data_get_string(settings, 'policy_path')
  journal_root = obs.obs_data_get_string(settings, 'journal_root')
  read_policy()
end
function script_load(settings)
  script_update(settings)
  obs.obs_frontend_add_event_callback(on_frontend_event)
  obs.timer_add(managed_segment_tick, 1000)
end
function script_unload()
  obs.timer_remove(managed_segment_tick)
  obs.obs_frontend_remove_event_callback(on_frontend_event)
  if journal ~= nil and not journal_stopped then journal_continuity = false; checkpoint_journal() end
  -- On process shutdown the OS owns any still-active view. Deliberately retain
  -- it rather than free memory an encoder might still reference during unload.
  if stream_api_ready() then release_stream_view() end
  detach_output()
  release_journal()
end
