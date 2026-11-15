POCKET PLAYER v8

Player style (new Settings page: Home > icon at the top right)
- Default: the standard media control.
- iPod: REPLACES the media control. Tapping the mini player / Play opens the iPod (opens on Now Playing,
  MENU goes to the main menu). The old "iPod mode" menu item inside the player was removed.
- iPod settings on the same page: Theme (Silver/Black), Click sound, Haptics.

iPod screen
- Full screen like the reference: silver gradient background, wide grey-framed LCD, big click wheel,
  title on the left, blue play/pause indicator + battery on the right.

Cover Flow (iPod main menu > Cover Flow)
- Wheel moves between albums, centre button opens the album's songs (a single song plays right away).
- Safe for big libraries: only ~9 covers exist at once and are recycled, covers are small thumbnails loaded
  a moment after the wheel stops, and the image cache is capped at 20 MB.

Build: upload ALL files (main.m, Info.plist, LaunchScreen.storyboard, AppIcon*.png,
.github/workflows/build.yml) to GitHub, run Actions, install the new .ipa in Filza.
