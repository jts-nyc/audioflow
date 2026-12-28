local r=reaper
local function log(row)
  local file=assert(io.open(where.."log","a"))
  file:write(row,"\n");file:close()
end
local function touch(tag)
  local file=assert(io.open(where..tag,"w"));file:close()
end
local function value(k)
  local ok,s=r.GetAudioDeviceInfo(k)
  if ok then return s else return "unavailable" end
end
local function status()
  log("version="..r.GetAppVersion())
  for _,k in ipairs({"MODE","IDENT_IN","IDENT_OUT","BSIZE","SRATE","BPS"}) do log(k.."="..value(k)) end
  local a,b=r.GetInputOutputLatency()
  log(("latency %.0f %.0f"):format(a,b))
  log(("channels %d %d"):format(r.GetNumAudioInputs(),r.GetNumAudioOutputs()))
  log(("underrun %s %s %s"):format(r.GetUnderrunTime()))
end
