on onDevice(p, roots)
    considering case
        repeat with root in roots
            if p = (contents of root) or p starts with ((contents of root) & "/") then return true
        end repeat
    end considering
    return false
end onDevice

on run argv
    set phase to item 1 of argv
    set appID to item 2 of argv
    set roots to items 3 thru -1 of argv
    with timeout of 30 seconds
        if appID = "com.apple.Preview" and application id "com.apple.Preview" is running then
            tell application id "com.apple.Preview"
                repeat with i from (count documents) to 1 by -1
                    set d to document i
                    set p to path of d
                    if p is not missing value and my onDevice(p, roots) then
                        if modified of d then return "预览中有未保存的修改，请先保存或手动关闭，再弹出。"
                        if phase = "verify" then return "预览仍有盘内文件打开，未弹出。"
                        if phase = "close" then close d saving ask
                    end if
                end repeat
            end tell
        end if
        if appID = "com.apple.finder" and application id "com.apple.finder" is running then
            tell application id "com.apple.finder"
                repeat with winID in (get id of Finder windows)
                    set w to Finder window id (contents of winID)
                    set p to missing value
                    try
                        set locationItem to target of w
                        if class of locationItem is not «class ccmp» then set p to POSIX path of (locationItem as alias)
                    on error msg number n
                        -- Virtual locations have no alias; a window may also have closed.
                        if n is not -1700 and n is not -1728 then error msg number n
                    end try
                    if p is not missing value and my onDevice(p, roots) then
                        if phase = "verify" then return "访达仍有盘内文件夹打开，未弹出。"
                        if phase = "close" then close w
                    end if
                end repeat
            end tell
        end if
    end timeout
    return "ok"
end run
