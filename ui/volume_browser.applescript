use framework "Foundation"
use scripting additions

on onDevice(theURL, roots)
    if theURL is missing value then return false
    if theURL does not start with "file:///" and theURL does not start with "file://localhost/" then return false
    if theURL contains "%2f" or theURL contains "%00" then return false
    set u to current application's NSURL's URLWithString:theURL
    if u is missing value then return false
    set p to (u's URLByResolvingSymlinksInPath()'s URLByStandardizingPath()'s |path|()) as text
    considering case
        repeat with root in roots
            if p = (contents of root) or p starts with ((contents of root) & "/") then return true
        end repeat
    end considering
    return false
end onDevice

on visitTabs(appID, phase, roots)
    tell application id appID
        repeat with w in (get every window)
            try
                -- Use the browsers' scripting codes so Chrome need not be installed to use Edge or Brave.
                if appID = "com.apple.Safari" then
                    set urls to get «class pURL» of every «class bTab» of w
                else
                    set urls to get «class URL » of every «class CrTb» of w
                end if
                repeat with i from (count urls) to 1 by -1
                    set originalURL to item i of urls
                    if my onDevice(originalURL, roots) then
                        if phase = "verify" then return false
                        if appID = "com.apple.Safari" then
                            set t to «class bTab» i of w
                            set freshURL to «class pURL» of t
                        else
                            set t to get «class CrTb» i of w
                            set freshURL to «class URL » of t
                        end if
                        considering case
                            if freshURL = originalURL and my onDevice(freshURL, roots) then close t
                        end considering
                    end if
                end repeat
            on error msg number n
                if n is not -1728 then error msg number n
            end try
        end repeat
    end tell
    return true
end visitTabs

on run argv
    set {phase, appID} to items 1 thru 2 of argv
    set roots to items 3 thru -1 of argv
    if phase is not "close" and phase is not "verify" then error "Invalid phase"
    if not (running of application id appID) then return "ok"
    with timeout of 30 seconds
        if my visitTabs(appID, phase, roots) then return "ok"
        repeat 5 times
            delay 0.3
            if my visitTabs(appID, "verify", roots) then return "ok"
        end repeat
    end timeout
    return "仍有盘内标签未关闭，请处理浏览器提示后重试。"
end run
