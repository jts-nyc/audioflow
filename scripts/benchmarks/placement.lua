local function exists(file)
 local f=io.open(where..file,"r")
 if f then f:close();return true end
 return false
end
local function setup()
 status()
 assert(value("IDENT_IN")=="CoreAudio Audioflow Input","refuse other input")
 assert(value("IDENT_OUT")==("CoreAudio "..speaker),"refuse other output")
 assert(r.GetNumAudioInputs()==2 and r.GetNumAudioOutputs()==2 and tonumber(value("SRATE"))==44100 and tonumber(value("BSIZE"))==(bsize or 512))
 assert(r.GetResourcePath()..'/'==where and r.CountTracks(0)==0 and r.GetPlayState()==0)
 r.Main_SaveProjectEx(0,where.."test.RPP",8)
 local _,file=r.EnumProjects(-1)
 assert(file:sub(1,#where)==where,"Not a fixture project")
 r.GetSetProjectInfo_String(0,"RECORD_PATH",where,true)
 r.InsertTrackAtIndex(0,false)
 r.InsertTrackAtIndex(1,false)
 local save
 for cmd=40000,44000 do
   local name=r.kbd_getTextFromCmd(cmd,0)
   if name and name:lower():find("transport: stop (save all recorded media)",1,true) then save=cmd;break end
 end
 assert(save,"Missing stop and save transport function")
 log("transport stop+save "..save)
 local send=r.GetTrack(0,0)
 local receive=r.GetTrack(0,1)
 for _,tr in ipairs({send,receive}) do r.SetMediaTrackInfo_Value(tr,"I_PERFFLAGS",3) end
 r.SetMediaTrackInfo_Value(receive,"B_MAINSEND",0)
 r.SetMediaTrackInfo_Value(receive,"I_RECMON",0)
 r.SetMediaTrackInfo_Value(receive,"I_RECINPUT",1024)
 r.SetMediaTrackInfo_Value(send,"I_RECINPUT",-1)
 local item=r.AddMediaItemToTrack(send)
 local take=r.AddTakeToMediaItem(item)
 local source=r.PCM_Source_CreateFromFile(where.."markers.wav")
 assert(source and r.SetMediaItemTake_Source(take,source))
 r.SetMediaItemInfo_Value(item,"D_POSITION",0)
 r.SetMediaItemInfo_Value(item,"D_LENGTH",16)
 r.SetMediaItemInfo_Value(item,"D_FADEINLEN",0)
 r.SetMediaItemInfo_Value(item,"D_FADEOUTLEN",0)
 r.SetEditCurPos(0,false,false)
 r.UpdateArrange()
 r.Main_SaveProject(0,false)
 touch("prepared")
 local started=r.time_precise()
 local pass=1
 local function waitForStart()
  if not exists("go") then
    if r.time_precise()-started>12 then log("no go");touch("done");return end
    r.defer(waitForStart)
    return
  end
  if value("IDENT_IN")~="CoreAudio Audioflow Input" or value("IDENT_OUT")~=("CoreAudio "..speaker) or
     r.GetMediaTrackInfo_Value(receive,"B_MAINSEND")~=0 or r.GetTrackNumSends(receive,0)~=0 or r.GetTrackNumSends(receive,1)~=0
     then log("unsafe routes");touch("done");return end
  r.SetMediaTrackInfo_Value(receive,"I_RECARM",1)
  status()
  r.CSurf_OnRecord()
  local t0=r.time_precise()
  log("record "..t0.." state "..r.GetPlayState())
  local function tick()
   if r.time_precise()-t0<16.5 and value("IDENT_IN")=="CoreAudio Audioflow Input" then r.defer(tick);return end
   log("finish state "..r.GetPlayState())
   r.Main_OnCommand(save,0)
   r.SetMediaTrackInfo_Value(receive,"I_RECARM",0)
   status()
   log("items "..r.CountTrackMediaItems(receive))
   local it=r.GetTrackMediaItem(receive,0)
   if it then
     local tt=r.GetActiveTake(it)
     log(("placement %.12f %.12f %.12f"):format(r.GetMediaItemInfo_Value(it,"D_POSITION"),r.GetMediaItemTakeInfo_Value(tt,"D_STARTOFFS"),r.GetMediaItemInfo_Value(it,"D_LENGTH")))
     log("audio "..r.GetMediaSourceFileName(r.GetMediaItemTake_Source(tt)):match("([^/]+)$"))
   end
   r.Main_SaveProject(0,false)
   if pass==1 and it then
     touch("first_take")
     r.DeleteTrackMediaItem(receive,it)
     r.SetEditCurPos(0,false,false)
     pass=2
     local stopped=r.time_precise()
     local function wait()
       if r.time_precise()-stopped<1.5 then r.defer(wait);return end
       waitForStart()
     end
     r.defer(wait)
   else
     touch("done")
   end
  end
  r.defer(tick)
 end
 r.defer(waitForStart)
end
local ok,msg=pcall(setup)
if not ok then log("error "..tostring(msg));touch("done") end
