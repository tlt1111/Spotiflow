# Spotiflow for macOS

Personal source updater for a customized Spotifast 0.19.0 checkout. The upstream source tree stays intact. Use Spotiflow.sh to build the customized app. A plain cargo build still produces stock Spotifast.

## Install once

Requires an existing signed-in ~/spotifast checkout at 0.19.0 with the Mac build dependencies, a Spotify Premium account and the same account signed in to Spotatui. The script snapshots local src and packaging/macos changes plus src/api/catalog_cache.rs. It does not push your edits or account info. The compiled helper contains your account ID. Keep your binaries and build folders private.

From a clone of this fork run `bash Spotiflow.sh`. Quit other copies and launch ~/Applications/Spotiflow.app. The app shares the original settings, account and caches. Keep the Spotatui login and the original API settings. Spotatui v0.50.0 is pinned. Its session router replaces the primary Web API transport. Unsupported routes can fail. This does not measure quota.

## Update

In Spotiflow use Check for updates to build the latest newer stable Spotifast release. Automatic checks and automatic installation follow the app settings while it runs. Or run `bash "$HOME/Applications/Spotiflow.app/Contents/Resources/Spotiflow.sh" manual`.

Updates fetch and execute upstream source and Cargo build scripts locally. Disable automatic updates if you want to review releases first. The script reapplies your saved edits, reruns the session integration tests and builds and verifies the signed bundle before swapping. Restart to pick it up. The fork does not publish binaries or automatically advance main. A change to this installer itself requires downloading the updated script and running it with manual for the next newer release.

## Recovery

Logs are in ~/Library/Logs/Spotiflow. Review for private data before sharing. Failed automatic builds are skipped for that version until a manual retry. If an interrupted build leaves ~/Developer/Spotiflow/lock remove the empty lock directory only after the build has stopped.

Quit Spotiflow and run `bash "$HOME/Applications/Spotiflow.app/Contents/Resources/Spotiflow.sh" rollback` to exchange the current and previous bundles after a successful update. Turn automatic installation off before rolling back. The initial install leaves the previous Spotifast Zero app intact.
