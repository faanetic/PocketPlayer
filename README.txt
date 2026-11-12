POCKET PLAYER v4

Changes vs v3:
- Play / next / previous icons are drawn square (no more squashed look), in the mini player and the full player.
- Lyrics are read from inside the MP3 (ID3 USLT, SYLT, TXXX) - no .lrc needed.
  Synced lyrics (LRC text or SYLT) highlight in time; plain lyrics are shown as a scrolling text.
  A .lrc file next to the song still takes priority.
- Shuffle / Sleep timer / Repeat are icons (sleep shows minutes in a small badge, repeat-one shows a 1).
- Hero swipe (Continue <-> Random plays) now animates with your finger: fade, parallax, tiles fly in.
- New app icon (AppIcon*.png files, listed in Info.plist). AppIcon-1024.png is the master file.

Build: upload ALL files in this folder (main.m, Info.plist, LaunchScreen.storyboard, AppIcon*.png,
.github/workflows/build.yml) to your GitHub repo, run Actions, download PocketPlayer-ipa.
