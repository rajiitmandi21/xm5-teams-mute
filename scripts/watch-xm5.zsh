#!/bin/zsh
setopt PIPE_FAIL

app_path=$1
[[ -d "$app_path" ]] || exit 1
was_connected=0

while true; do
    connection=$(
        /usr/bin/perl -e 'alarm shift; exec @ARGV' 5 /usr/sbin/system_profiler SPBluetoothDataType -json |
            /usr/bin/jq -er '
                .SPBluetoothDataType[0]
                | if . == null then error("Bluetooth status unavailable") else . end
                | any(.device_connected[]? | keys[]; test("WH-1000XM5"; "i"))
            '
    )
    if [[ "$connection" == false ]]; then
        was_connected=0
    elif [[ "$connection" == true && "$was_connected" == 0 ]]; then
        if /usr/bin/open -g "$app_path" --args --xm5-auto; then
            was_connected=1
        fi
    fi
    /bin/sleep 5
done
