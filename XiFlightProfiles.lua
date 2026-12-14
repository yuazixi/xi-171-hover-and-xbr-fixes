local schema=require('XiFlightSchema')
local classic=require('XiFlightParameters153')
local modern=require('XiFlightParameters')
local defaults=require('XiFlightInheritedDefaults')
local M={classic=classic, packets={}, hoverPackets={}}
local hoverOverrides={
    SpeedBreak=1,
    SpeedMax=0.5,
    SpeedCruise=0.1,
    SpeedCruiseCorrectMin=0.05,
    SpeedBuffet=0,
    SpeedStall=0,
    SpeedMin=0,
    AcceleR=0,
    DeceleR=10,
    DeceleR_LowSpeed=10,
    PowerAfterBurnerR=0,
    SpeedUpperR=0,
    SpeedDownerR=0,
    SpeedRollDownerR=0,
    RotStallR=0,
    SpeedRot0={255,500,210},
    SpeedRot1={255,500,210},
    RotGravR0={0,0,0},
    RotGravR1={0,0,0},
    RotGravR2={0,0,0},
    RotGravR3={0,0,0},
    RotGravR4={0,0,0},
    RotGravR5={0,0,0},
    RotGravR6={0,0,0},
    RotGravR7={0,0,0},
    RotGravR8={0,0,0},
    RotGravR9={0,0,0},
    DriftPostStallManeuverability=0,
}
local known={}
local function vector(v)
    if type(v)~='table' then return {v.X,v.Y,v.Z} end
    return {v[1] or v.X,v[2] or v.Y,v[3] or v.Z}
end
local function number(n)
    assert(type(n)=='number' and n==n and n~=math.huge and n~=-math.huge,'Flight values must be finite numbers')
end
for _,field in ipairs(schema) do known[field.name]=true end
for _,profile in ipairs({classic,modern,hoverOverrides}) do
    for key,v in pairs(profile) do
        assert(known[key],'Unknown flight parameter: '..tostring(key))
        local field
        for _,candidate in ipairs(schema) do if candidate.name==key then field=candidate;break end end
        if field.kind==2 then
            assert(type(v)=='table','Expected vector: '..key)
            local xyz=vector(v)
            for i=1,3 do number(xyz[i]) end
        elseif field.kind==3 then assert(type(v)=='boolean','Expected boolean: '..key)
        else
            number(v)
            if field.kind==1 then number(string.unpack('<f',string.pack('<f',v))) end
            if field.kind==4 then assert(v==math.floor(v) and v>=0 and v<=2,'Invalid PSM mode') end
        end
    end
end
local function encode(field,v)
    if field.kind==1 then
        local packed=string.pack('<f',v)
        number(string.unpack('<f',packed))
        local word=string.unpack('<I4',packed)
        return {word}
    elseif field.kind==2 then
        local result={}
        for _,n in ipairs(vector(v)) do
            number(n)
            local lo,hi=string.unpack('<I4I4',string.pack('<d',n))
            result[#result+1]=lo;result[#result+1]=hi
        end
        return result
    elseif field.kind==3 then return {v and 1 or 0}
    else return {v} end
end
local function same(a,b)
    if #a~=#b then return false end
    for i,v in ipairs(a) do if v~=b[i] then return false end end
    return true
end
function M.reset() M.packets={}; M.hoverPackets={} end
-- Resolve inherited fields at the actual aircraft level before diffing.
function M.capture(index,base,stock)
    local packet={index-1,0}
    local hoverPacket={index-1,0}
    for id,field in ipairs(schema) do
        local key=field.name
        local target=modern[key]
        if target==nil or (defaults[key]~=nil and target==defaults[key]) then
            target=stock[key]
            if key=='BuffetRotX' or key=='BuffetRotY' then target=target*.7 end
        end
        local first,second=encode(field,base[key]),encode(field,target)
        if not same(first,second) then
            packet[2]=packet[2]+1;packet[#packet+1]=id-1
            for _,word in ipairs(second) do packet[#packet+1]=word end
        end
        local hoverTarget=hoverOverrides[key]
        if hoverTarget==nil then hoverTarget=target end
        local hoverEncoded=hoverOverrides[key]~=nil and encode(field,hoverTarget) or second
        if not same(first,hoverEncoded) then
            hoverPacket[2]=hoverPacket[2]+1;hoverPacket[#hoverPacket+1]=id-1
            for _,word in ipairs(hoverEncoded) do hoverPacket[#hoverPacket+1]=word end
        end
    end
    M.packets[index]=packet
    M.hoverPackets[index]=hoverPacket
end
return M
