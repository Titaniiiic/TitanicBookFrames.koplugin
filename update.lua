-- One-tap update from the latest GitHub release.
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")

local API = "https://api.github.com/repos/Titaniiiic/TitanicBookFrames.koplugin/releases/latest"

-- "v3.10" is newer than "3.9": compare number by number
local function newer(a, b)
    local x, y = {}, {}
    for n in a:gmatch("%d+") do table.insert(x, tonumber(n)) end
    for n in b:gmatch("%d+") do table.insert(y, tonumber(n)) end
    for i = 1, math.max(#x, #y) do
        if (x[i] or 0) ~= (y[i] or 0) then return (x[i] or 0) > (y[i] or 0) end
    end
    return false
end

local function download(url, path)
    local http = require("socket.http")
    local ltn12 = require("ltn12")
    local socketutil = require("socketutil")
    local file = assert(io.open(path, "wb"))
    socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
    local ok, _, code = pcall(http.request, { url = url, sink = ltn12.sink.file(file),
        headers = { ["User-Agent"] = "TitanicBookFrames" } })
    socketutil:reset_timeout()
    pcall(file.close, file) -- the sink closes it on success
    assert(ok and code == 200, "download failed: " .. tostring(code))
end

-- unpack into a folder beside the plugin first, so a broken download changes nothing
local function install(zip, dir)
    local Archiver = require("ffi/archiver")
    local util = require("util")
    local stage = dir .. ".update"
    local files, found = {}, {}
    local arc = Archiver.Reader:new()
    assert(arc:open(zip), "cannot open the zip")
    for entry in arc:iterate() do
        if entry.mode == "file" then
            local name = entry.path:gsub("^[^/]*%.koplugin/", "")
            assert(not name:find("..", 1, true) and name:sub(1, 1) ~= "/", "unsafe path in zip")
            util.makePath((stage .. "/" .. name):match("^(.*)/"))
            assert(arc:extractToPath(entry.path, stage .. "/" .. name), "cannot unpack " .. name)
            table.insert(files, name)
            found[name] = true
        end
    end
    local err = arc.err
    arc:close()
    assert(not err and found["main.lua"] and found["_meta.lua"], "not a plugin zip")
    -- _meta.lua last: if anything stops half way, the next tap tries again
    table.sort(files, function(a, b)
        if (a == "_meta.lua") ~= (b == "_meta.lua") then return b == "_meta.lua" end
        return a < b
    end)
    -- files the user added (their own frames and art) are left alone
    for _, name in ipairs(files) do
        util.makePath((dir .. "/" .. name):match("^(.*)/"))
        assert(os.rename(stage .. "/" .. name, dir .. "/" .. name), "cannot replace " .. name)
    end
end

local function removeTree(path)
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(path, "mode") == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then removeTree(path .. "/" .. name) end
        end
    end
    os.remove(path)
end

return function(dir, version, _)
    local function say(text, timeout)
        local box = InfoMessage:new{ text = text, timeout = timeout }
        UIManager:show(box)
        UIManager:forceRePaint() -- the network calls block the screen
        return box
    end
    require("ui/network/manager"):runWhenOnline(function()
        local box = say(_("Checking for updates…"))
        local zip = dir .. ".update.zip"
        local latest
        local ok, err = pcall(function()
            download(API, zip)
            local f = assert(io.open(zip, "rb"))
            local release = require("json").decode(f:read("*a"))
            f:close()
            latest = assert(release.tag_name, "no release found")
            if not newer(latest, version) then latest = nil return end
            local url
            for _, asset in ipairs(release.assets or {}) do
                if asset.name:lower():match("%.zip$") then url = asset.browser_download_url break end
            end
            assert(url, "the release has no zip file")
            UIManager:close(box)
            box = say(_("Downloading update…"))
            download(url, zip)
            install(zip, dir)
        end)
        UIManager:close(box)
        os.remove(zip)
        pcall(removeTree, dir .. ".update")
        if not ok then
            require("logger").warn("titanicbookframes: update:", err)
            say(_("Update failed. Check your connection and try again."))
        elseif latest then
            UIManager:askForRestart(_("Update installed. Restart KOReader to use it."))
        else
            say(_("You already have the latest version."), 3)
        end
    end)
end
