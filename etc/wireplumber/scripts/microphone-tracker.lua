log = Log.open_topic("m-node")

-- returns the parsed table if value is a JSON object, nil otherwise
local function parseJsonObject (value)
  if value == nil then
    return nil
  end
  local json = Json.Raw (value)
  if not json:is_object () then
    return nil
  end
  return json:parse ()
end

local state = State ("steamos-filters")
local state_table = state:load ()

local mic_tracker_state = {
   stream_count = 0,
   default_source_name = "",
   default_sink_name = "",
}

local BUILTIN_SOURCE_NAME = "alsa_input.platform-sound.HiFi__Mic__source"
local BUILTIN_SINK_NAME   = "alsa_output.platform-sound.HiFi__Speaker__sink"

local BUILTIN_SOURCE_LOOPACK_NAME = "alsa_loopback_device." .. BUILTIN_SOURCE_NAME
local BUILTIN_SINK_LOOPACK_NAME   = "alsa_loopback_device.stereo." .. BUILTIN_SINK_NAME -- todo: should handle the 7.1 loopback as well

local function getEnabledMicFilters (mic_name)
  local enabled_filters = { aec = true, ns = true }

  local setting = Settings.get_object ("steamos.mic-filters")
  if mic_name == BUILTIN_SOURCE_LOOPACK_NAME then
    if setting then
      enabled_filters = setting.builtin
    else
      enabled_filters = setting.external
    end
  end

  local stored = parseJsonObject (state_table [mic_name])
  if stored then
    for k, v in pairs (stored) do enabled_filters [k] = v end
  end

  return enabled_filters
end

local function saveEnabledMicFilters (mic_name, value)
  local new_value = nil
  local enabled_filters = parseJsonObject (value)

  if enabled_filters then
    new_value = Json.Object {
      aec = enabled_filters.aec,
      ns = enabled_filters.ns,
    }:to_string ()
  end

  if state_table [mic_name] == new_value then
    return
  end

  state_table [mic_name] = new_value
  state:save_after_timeout (state_table)
end

-- the PipeWire configuration selects what is done in the device nodes, e.g.
-- nothing when the DSP does it
local core_props = Core.get_info ().properties
local mic_eq_enabled = core_props:get_boolean ("steamos.filters.mic-eq")
local aec_enabled = core_props:get_boolean ("steamos.filters.echo-cancellation")

local function getAecArgs (key)
  local str = core_props ["steamos.filters.echo-cancellation." .. key]
  return str and Json.Raw (str):parse () or {}
end

local config = {
  ["aec.builtin.args"] = getAecArgs ("builtin-args"),
  ["aec.fallback.args"] = getAecArgs ("fallback-args"),
}

local AEC_MEM_KEY = "aec_mem_key"

-- leave the lower indices to node.filter-graph.rules
local FILTER_GRAPH_KEY = "audioconvert.filter-graph.7"

-- the filter graphs currently set on the device nodes, by object serial
local applied_graphs = {}

local function getSinkGraph ()
  return Json.Object {
    nodes = Json.Array {
      Json.Object {
        type = "aec", name = "aec_play", label = "aec_play",
        config = Json.Object { ["aec.play.mem.key"] = AEC_MEM_KEY }
      }
    }
  }:get_data ()
end

-- returns the graph with the mic EQ and/or the echo canceller. The order is
-- important, the echo canceller is tuned for the mono output of the mic EQ.
local function getSourceGraph (eq, aec_args)
  local nodes = Json.Array {}

  if aec_args then
    nodes = nodes:merge (Json.Array {
      Json.Object {
        type = "aec", name = "aec_rec", label = "aec_rec",
        config = Json.Object {
          ["aec.play.mem.key"] = AEC_MEM_KEY,
          args = Json.Object (aec_args)
        }
      }
    })
  end

  if not eq then
    return Json.Object { nodes = nodes }:get_data ()
  end

  local links = Json.Array {
    Json.Object { output = "eq:out0", input = "mono_mixer:In 1" },
    Json.Object { output = "eq:out1", input = "mono_mixer:In 2" }
  }
  local output = "mono_mixer:Out"

  nodes = nodes:merge (Json.Array {
    Json.Object {
      type = "lv2", name = "eq", label = "valve_deckard_mic",
      plugin = "https://faustlv2.bitbucket.io/valve_deckard_mic"
    },
    Json.Object { type = "builtin", name = "mono_mixer", label = "mixer" },
    Json.Object { type = "builtin", name = "stereoL", label = "copy" },
    Json.Object { type = "builtin", name = "stereoR", label = "copy" }
  })

  if aec_args then
    links = links:merge (Json.Array {
      Json.Object { output = output, input = "aec_rec:In" }
    })
    output = "aec_rec:Out"
  end

  -- back to the number of channels of the device
  links = links:merge (Json.Array {
    Json.Object { output = output, input = "stereoL:In" },
    Json.Object { output = output, input = "stereoR:In" }
  })

  return Json.Object {
    nodes = nodes,
    links = links,
    inputs = Json.Array { "eq:in0", "eq:in1" },
    outputs = Json.Array { "stereoL:Out", "stereoR:Out" }
  }:get_data ()
end

local function setNodeGraph (node, graph)
  log:info (node, "filter graph on " .. node.properties ["node.name"] .. ": " ..
      (graph or "none"))
  node:set_params ("Props", Pod.Object {
    "Spa:Pod:Object:Param:Props", "Props",
    params = Pod.Struct { FILTER_GRAPH_KEY, graph or Pod.None () }
  })
end

-- sets the mic EQ and AEC filter graphs on the device nodes behind the default
-- source and sink, and clears them from all the other device nodes
function updateDeviceGraphs (event)
  local node_om = event:get_source ():call ("get-object-manager", "node")
  local mic_name = mic_tracker_state.default_source_name
  local spk_name = mic_tracker_state.default_sink_name
  local is_mic_builtin = mic_name == BUILTIN_SOURCE_LOOPACK_NAME
  local is_spk_builtin = spk_name == BUILTIN_SINK_LOOPACK_NAME
  local mic, spk = nil, nil
  local graphs = {}

  if mic_tracker_state.stream_count > 0 and mic_name ~= "" then
    -- only devices with access to the shared memory can be used
    mic = node_om:lookup {
      Constraint { "node.name", "=", getLoopbackTargetNameForSource (node_om, mic_name) },
      Constraint { "media.class", "#", "Audio/Source*" },
      Constraint { "shmem.require", "+", type = "pw" },
    }
    spk = node_om:lookup {
      Constraint { "node.name", "=", getLoopbackTargetNameForSink (node_om, spk_name) },
      Constraint { "media.class", "#", "Audio/Sink*" },
      Constraint { "shmem.require", "+", type = "pw" },
    }
  end

  if mic then
    local eq = is_mic_builtin and mic_eq_enabled
    local aec_args = nil

    if spk and aec_enabled and getEnabledMicFilters (mic_name).aec then
      aec_args = is_mic_builtin and is_spk_builtin and
          config ["aec.builtin.args"] or config ["aec.fallback.args"]
      graphs [spk.properties ["object.serial"]] = getSinkGraph ()
    end

    if eq or aec_args then
      graphs [mic.properties ["object.serial"]] = getSourceGraph (eq, aec_args)
    end
  end

  -- clear first, a sink must stop using the shared memory before another starts
  local pending = {}
  for node in node_om:iterate { Constraint { "shmem.require", "+", type = "pw" } } do
    local serial = node.properties ["object.serial"]
    if applied_graphs [serial] ~= graphs [serial] then
      if graphs [serial] then
        table.insert (pending, node)
      else
        setNodeGraph (node, nil)
      end
    end
  end
  for _, node in ipairs (pending) do
    setNodeGraph (node, graphs [node.properties ["object.serial"]])
  end

  applied_graphs = graphs
end

function updateMicSmartFilters(event)
  updateDeviceGraphs (event)

  local is_any_stream_active = false
  if mic_tracker_state.stream_count > 0 then
    is_any_stream_active = true
  end

  local source = event:get_source ()
  local node_om = source:call ("get-object-manager", "node")
  local metadata_om = source:call ("get-object-manager", "metadata")
  local metadata =
        metadata_om:lookup { Constraint { "metadata.name", "=", "filters" } }
  local mic_name = mic_tracker_state.default_source_name
  local spk_name = mic_tracker_state.default_sink_name
  local enabled_filters = getEnabledMicFilters (mic_name)

  for node in node_om:iterate() do
    if node.properties["steamos.mic_filter"] == "true" then
      local should_enable = false
      if node.properties["node.name"] == "ns_source" then
        if mic_name == BUILTIN_SOURCE_LOOPACK_NAME and spk_name == BUILTIN_SINK_LOOPACK_NAME then
          should_enable = enabled_filters.ns
        end
      elseif node.properties["node.name"] == "speaker-ref-sink" then
        if mic_name == BUILTIN_SOURCE_LOOPACK_NAME and spk_name == BUILTIN_SINK_LOOPACK_NAME then
          should_enable = enabled_filters.aec
        end
      elseif node.properties["node.name"] == "dsp_source" or node.properties["node.name"] == "dsp_sink" then
        if mic_name == BUILTIN_SOURCE_LOOPACK_NAME and spk_name == BUILTIN_SINK_LOOPACK_NAME then
          should_enable = enabled_filters.aec
        end
      end

      if is_any_stream_active and should_enable then
        metadata:set(node.properties["object.id"], "filter.smart.disabled", "Spa:String:JSON", "false")
        -- log:warning("ENABLING MIC FILTER: " .. node.properties["node.name"])
      else
        metadata:set(node.properties["object.id"], "filter.smart.disabled", "Spa:String:JSON")
        -- log:warning("DISABLING MIC FILTER: " .. node.properties["node.name"])
      end
    end
  end
end

-- if the given source node is a loopback (e.g. ALSA or bluez loopback), return
-- the name of the device node that its capture stream targets, otherwise
-- return the given name
function getLoopbackTargetNameForSource(node_om, source_name)
  local source = node_om:lookup{ Constraint{ "node.name", "=", source_name } }
  if source == nil then
    return source_name
  end

  local link_group = source.properties["node.link-group"]
  if link_group == nil then
    return source_name
  end

  -- node.link-group and target.object are not global properties
  local stream = node_om:lookup{
    Constraint{ "node.link-group", "=", link_group, type = "pw" },
    Constraint{ "media.class", "#", "Stream/Input/Audio*" },
    Constraint{ "target.object", "+", type = "pw" },
  }
  if stream == nil then
    return source_name
  end

  return stream.properties["target.object"]
end

-- if the given sink node is a loopback (e.g. ALSA or bluez loopback), return
-- the name of the device node that its playback stream targets, otherwise
-- return the given name
function getLoopbackTargetNameForSink(node_om, sink_name)
  local sink = node_om:lookup{ Constraint{ "node.name", "=", sink_name } }
  if sink == nil then
    return sink_name
  end

  local link_group = sink.properties["node.link-group"]
  if link_group == nil then
    return sink_name
  end

  -- node.link-group and target.object are not global properties
  local stream = node_om:lookup{
    Constraint{ "node.link-group", "=", link_group, type = "pw" },
    Constraint{ "media.class", "#", "Stream/Output/Audio*" },
    Constraint{ "target.object", "+", type = "pw" },
  }
  if stream == nil then
    return sink_name
  end

  return stream.properties["target.object"]
end

function selectMicSmartFilters(event)
  -- get the default source/sink pair
  local event_source = event:get_source()
  local metadata_om = event_source:call("get-object-manager", "metadata")
  local defaults = metadata_om:lookup{ Constraint{ "metadata.name", "=", "default" } }
  local default_source_name = Json.Raw(defaults:find(0, "default.audio.source")):parse().name
  local default_sink_name = Json.Raw(defaults:find(0, "default.audio.sink")):parse().name
  -- log:warning("DEFAULTS UPDATED: " .. default_source_name .. " / " .. default_sink_name)

  -- if either the source or the sink is built-in, but without the loopback, stop
  if default_source_name == BUILTIN_SOURCE_NAME or default_sink_name == BUILTIN_SINK_NAME then
    -- log:warning("LOOPBACK MISSING, NOT DOING ANYTHING YET")
    return
  end

  -- if the defaults didn't actually change, stop
  if default_source_name == mic_tracker_state.default_source_name and default_sink_name == mic_tracker_state.default_sink_name then
    -- log:warning("DEFAULTS UNCHANGED, NO WORK NEEDED")
    return
  end

  -- update state
  mic_tracker_state.default_source_name = default_source_name
  mic_tracker_state.default_sink_name = default_sink_name

  -- if any recording streams are active, update which filters are enabled
  if mic_tracker_state.stream_count > 0 then
    updateMicSmartFilters(event)
  end
end

SimpleEventHook {
  name = "mic-stream-added",
  interests = {
	 EventInterest {
		Constraint { "event.type", "=", "node-added" },
		Constraint { "media.class", "=", "Stream/Input/Audio" },
		Constraint { "node.virtual", "!", "true" }
	 }
  },
  execute = function(event)
	  mic_tracker_state.stream_count = mic_tracker_state.stream_count + 1
    if mic_tracker_state.stream_count == 1 then
      updateMicSmartFilters(event)
    end
  end
}:register()

SimpleEventHook {
  name = "mic-stream-removed",
  interests = {
	 EventInterest {
		Constraint { "event.type", "=", "node-removed" },
		Constraint { "media.class", "=", "Stream/Input/Audio" },
		Constraint { "node.virtual", "!", "true" }
	 }
  },
  execute = function(event)
    mic_tracker_state.stream_count = math.max(0, mic_tracker_state.stream_count - 1)
    updateMicSmartFilters(event)
  end
}:register()

SimpleEventHook {
  name = "mic-filters/defaults-changed",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "metadata-changed" },
      Constraint { "metadata.name", "=", "default" },
      Constraint { "event.subject.key", "c", "default.audio.source", "default.audio.sink" }
    }
  },
  execute = function(event)
    selectMicSmartFilters(event)
  end
}:register()

-- The defaults can change before the loopback stream is added, and the devices
-- are resolved through that stream. The devices can also be recreated without
-- the defaults changing, e.g. on BT profile changes.
SimpleEventHook {
  name = "mic-filters/device-added",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "node-added" },
      Constraint { "media.class", "#", "Stream/*" },
      Constraint { "alsa.loopback", "=", "true", type = "pw" },
    },
    EventInterest {
      Constraint { "event.type", "=", "node-added" },
      Constraint { "media.class", "#", "Stream/*" },
      Constraint { "bluez5.loopback", "=", "true", type = "pw" },
    },
    EventInterest {
      Constraint { "event.type", "=", "node-added" },
      Constraint { "shmem.require", "+", type = "pw" },
    },
  },
  execute = function(event)
    updateDeviceGraphs (event)
  end
}:register()

SimpleEventHook {
  name = "mic-filters/settings-changed",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "metadata-changed" },
      Constraint { "metadata.name", "=", "steamos-filters" },
    }
  },
  execute = function (event)
    local props = event:get_properties ()
    local mic_name = props ["event.subject.key"]
    local value = props ["event.subject.value"]

    saveEnabledMicFilters (mic_name, value)

    if mic_name == mic_tracker_state.default_source_name then
      updateMicSmartFilters (event)
    end
  end
}:register ()

-- Populate metadata on load
local metadata_om = ObjectManager {
  Interest { type = "metadata", Constraint { "metadata.name", "=", "steamos-filters" } }
}
metadata_om:connect ("object-added", function (om, metadata)
  for mic_name, value in pairs (state_table) do
    metadata:set (0, mic_name, "Spa:String:JSON", value)
  end
end)
metadata_om:activate ()
