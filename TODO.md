# IMPORTANT (implement in next release)

- [x] split the install script into multiple files and make it a proper project
- [x] keep the install script backwards compatible so it can upgrade older versions while still working
- [x] make a update system (using GitHub releases and a GitHub Action to publish releases)
- [x] make a versioning system

# New Features and fixes for later versions

- replace current Jellyfin implementation (fladder) with something better
    - fladder currently has weird fullscreen behaviour
    - pausing a movie in fladder results in it not being able to unpause anymore
    - pressing home while watching a movie results in loss of the last timestamp
- add Sponsorblock to youtube
- add an app store system to easily install new apps (only the ones i manually add to the store to make compatible with that setup)
    - jellyfin
    - limusic
    - youtube
- add a controll to reduce / increase bass (for the subwoofer i have)
    - maybe with a remote keybind?
- make the back button work in options menu on the remote (i have to move to the far right as of now to go back)
- when a movie does not have the full screen ratio, the upper half of the led stays black the entire movie. maybe add smart detection if the movie doesnt fill up the screen and add less bright colors for that scenarios on the top
