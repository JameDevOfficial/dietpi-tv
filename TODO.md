# IMPORTANT (implement in next release)

/

# New Features and fixes for later versions

- replace current Jellyfin implementation (fladder) with something better
    - fladder currently has weird fullscreen behaviour
    - pausing a movie in fladder results in it not being able to unpause anymore
    - pressing home while watching a movie results in loss of the last timestamp
- add Sponsorblock to youtube
- add an app store system to easily install new apps (only the ones i manually add to the store to make compatible with that setup)
    - jellyfin
    - limusic (using the native releases https://github.com/SimoHypers/limusic/releases/tag/native-v2.0.0-beta.2)
    - youtube
- add a controll to reduce / increase bass (for the subwoofer i have)
    - maybe with a remote control keybind?
- add a button on the remote control to open an overlay with current settings i could want to change while in an app so i dont have to fully exit an app everytime (volume, leds, etc...)
- make apps minimized and optionally fully restart by a the overlay mentioned above
- make the back button work in options menu on the remote (i have to move to the far right as of now to go back)
- when a movie does not have the full screen ratio, the upper half of the led stays black the entire movie. maybe add smart detection if the movie doesnt fill up the screen and add less bright colors for that scenarios on the top
- add a button somewhere in the options and maybe in a sub menu? to update the programm with the latest release / pre release