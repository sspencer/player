on run argv
    set cmd to item 1 of argv
    set amount to (item 2 of argv) as integer
    if cmd is "volume/up" or cmd is "volume/down" then
            if cmd is "volume/down" then set amount to -amount
            set v to (output volume of (get volume settings)) + amount
            if v < 0 then set v to 0
            if v > 100 then set v to 100
            set volume output volume v
    else if cmd is "volume/set" then
            set volume output volume amount
    else if cmd is "mute" then
            if output muted of (get volume settings) then
                    set volume without output muted
                else
                    set volume with output muted
                end if
        end if
        set settingsRecord to get volume settings
        set levelValue to (output volume of settingsRecord) as integer
        set mutedValue to (output muted of settingsRecord) as boolean
        return "{\"volume\":" & (levelValue as text) & ",\"muted\":" & (mutedValue as text) & "}"
    end run
