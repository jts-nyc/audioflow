-- Read the virtual input on the first track FX. No master or hardware send.
local function main()
  status()
  assert(value("IDENT_IN") == "CoreAudio Audioflow Input", "wrong input")
  assert(value("IDENT_OUT") == "CoreAudio " .. speaker, "wrong output")
  local channels = (test == "stereo") and 2 or 8
  local stress = test == "stress"
  local lanes = stress and 4 or channels
  local expected_bsize = bsize or 512
  local max_blocks = (expected_bsize <= 64) and 40000 or 6000
  local data_base = (expected_bsize <= 64) and 250000 or 40000
  local seconds = stress and 47 or (expected_bsize <= 64 and 10 or 16)
  assert(r.GetNumAudioInputs() == channels and r.GetNumAudioOutputs() == 2)
  assert(tonumber(value("SRATE")) == 44100 and tonumber(value("BSIZE")) == expected_bsize)
  assert(r.GetResourcePath() .. "/" == where and r.CountTracks(0) == 0 and r.GetPlayState() == 0)
  r.gmem_attach("AudioflowWitness")
  r.gmem_write(0, 0)
  r.gmem_write(1, 0)
  r.gmem_write(2, lanes)
  r.gmem_write(3, 0)
  r.gmem_write(4, data_base)
  r.gmem_write(5, max_blocks)
  r.InsertTrackAtIndex(0, false)
  local tr = r.GetTrack(0, 0)
  r.SetMediaTrackInfo_Value(tr, "I_PERFFLAGS", 3)
  r.SetMediaTrackInfo_Value(tr, "I_NCHAN", channels)
  r.SetMediaTrackInfo_Value(tr, "I_RECINPUT", channels == 2 and 1024 or 2048)
  r.SetMediaTrackInfo_Value(tr, "I_RECMON", 1)
  r.SetMediaTrackInfo_Value(tr, "B_MAINSEND", 0)
  assert(r.GetMediaTrackInfo_Value(tr, "B_MAINSEND") == 0)
  assert(r.GetTrackNumSends(tr, 0) == 0 and r.GetTrackNumSends(tr, 1) == 0)
  assert(r.TrackFX_AddByName(tr, "witness.jsfx", false, 1) >= 0)
  r.SetMediaTrackInfo_Value(tr, "I_RECARM", 1)
  local start = r.time_precise()
  touch("ready")
  local function tick()
    if r.time_precise() - start < seconds and value("IDENT_IN") == "CoreAudio Audioflow Input" then
      r.defer(tick)
      return
    end
    r.SetMediaTrackInfo_Value(tr, "I_RECARM", 0)
    local n, blocks = r.gmem_read(0), r.gmem_read(1)
    status()
    log(("observed %d frames and %d blocks"):format(n, blocks))
    if n == 0 or blocks >= max_blocks or r.gmem_read(3) > 0 then
      log("timing witness underflow or overflow")
      touch("done")
      return
    end
    local f = assert(io.open(where .. "frames.f32", "wb"))
    for i = 0, n*lanes - 1 do f:write(string.pack("<f", r.gmem_read(data_base + i))) end
    f:close()
    local h = assert(io.open(where .. "events.csv", "w"))
    for i = 0, blocks - 1 do
      local k = 128 + 6*i
      h:write(("%d,%.12f,%d,%.12f,%d,%d\n"):format(r.gmem_read(k), r.gmem_read(k+1),
        r.gmem_read(k+2), r.gmem_read(k+3), r.gmem_read(k+4), r.gmem_read(k+5)))
    end
    h:close()
    touch("done")
  end
  r.defer(tick)
end
local ok, msg = pcall(main)
if not ok then log("error " .. tostring(msg)); touch("done") end
