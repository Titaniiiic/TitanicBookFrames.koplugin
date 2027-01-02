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

local function download(url, path, block, total)
    local http = require("socket.http")
    local ltn12 = require("ltn12")
    local socketutil = require("socketutil")
    local file = assert(io.open(path, "wb"))
    socketutil:set_timeout(block or socketutil.FILE_BLOCK_TIMEOUT, total or socketutil.FILE_TOTAL_TIMEOUT)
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

local function say(text, timeout)
    local box = InfoMessage:new{ text = text, timeout = timeout }
    UIManager:show(box)
    UIManager:forceRePaint() -- the network calls block the screen
    return box
end

-- download the latest release's description
local function latestRelease(path, block, total)
    local ok, release = pcall(function()
        download(API, path, block, total)
        local f = assert(io.open(path, "rb"))
        local data = require("json").decode(f:read("*a"))
        f:close()
        assert(type(data.tag_name) == "string", "no release found")
        return data
    end)
    os.remove(path)
    return ok, release
end

local function failed(err, _)
    require("logger").warn("titanicbookframes: update:", err)
    say(_("Update failed. Check your connection and try again."))
end

local function installRelease(dir, release, _)
    require("ui/network/manager"):runWhenOnline(function()
        local box = say(_("Downloading update…"))
        local zip = dir .. ".update.zip"
        local ok, err = pcall(function()
            local url
            for _i, asset in ipairs(release.assets or {}) do
                if asset.name:lower():match("%.zip$") then url = asset.browser_download_url break end
            end
            assert(url, "the release has no zip file")
            download(url, zip)
            install(zip, dir)
        end)
        UIManager:close(box)
        os.remove(zip)
        pcall(removeTree, dir .. ".update")
        if not ok then return failed(err, _) end
        UIManager:askForRestart(_("Update installed. Restart KOReader to use it."))
    end)
end

-- the release notes as plain text: GitHub writes them in Markdown
local function notes(body)
    if type(body) ~= "string" then return "" end
    body = body:gsub("\r", ""):gsub("<!%-%-.-%-%->", ""):gsub("%[([^%]]*)%]%([^%)]*%)", "%1")
    body = ("\n" .. body):gsub("\n#+%s*", "\n"):gsub("\n%s*[%*%-]%s+", "\n• "):gsub("%*%*", ""):gsub("`", "")
    return (body:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- nothing is installed until the user agrees
local function offer(dir, version, release, _)
    local TextViewer = require("ui/widget/textviewer")
    local viewer
    local text = notes(release.body)
    viewer = TextViewer:new{
        title = _("Update available"),
        text = _("A new version of Titanic Book Frames is available: ") .. release.tag_name
            .. "\n" .. _("Version: ") .. version .. (text ~= "" and "\n\n" .. text or ""),
        add_default_buttons = false,
        buttons_table = { {
            { text = _("Later"), callback = function() UIManager:close(viewer) end },
            { text = _("Update"), callback = function()
                UIManager:close(viewer)
                installRelease(dir, release, _)
            end },
        } },
    }
    UIManager:show(viewer)
end

local function update(dir, version, _)
    require("ui/network/manager"):runWhenOnline(function()
        local box = say(_("Checking for updates…"))
        local ok, release = latestRelease(dir .. ".check")
        UIManager:close(box)
        if not ok then return failed(release, _) end
        if not newer(release.tag_name, version) then
            return say(_("You already have the latest version."), 3)
        end
        offer(dir, version, release, _)
    end)
end

-- quiet daily look for a newer release; only speaks when there is one
local function check(dir, version, _)
    if not G_reader_settings:nilOrTrue("bookframes_update_check") then return end
    local last = G_reader_settings:readSetting("bookframes_update_checked") or 0
    if os.time() >= last and os.time() - last < 24 * 60 * 60 then return end
    -- never turns Wi-Fi on by itself
    if not require("ui/network/manager"):isConnected() then return end
    G_reader_settings:saveSetting("bookframes_update_checked", os.time())
    local ok, release = latestRelease(dir .. ".check", 3, 5) -- short limits: this blocks the screen
    if ok and newer(release.tag_name, version) then offer(dir, version, release, _) end
end

return function(dir, version, _, quiet)
    if quiet then return check(dir, version, _) end
    return update(dir, version, _)
end
