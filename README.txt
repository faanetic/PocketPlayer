POCKET PLAYER v5 - fix for crashes / phone restart with large libraries (800+ songs)

Cause: reading tags + covers of every song through AVFoundation (one AVURLAsset per file, all kept in memory
at once, covers included) overloaded mediaserverd / RAM on the iPhone 6.

Now:
- Title/artist/cover are read with a small built-in ID3 reader (MP3), one file at a time with its own memory pool.
- Covers are decoded as small thumbnails (ImageIO), never as full-size bitmaps.
- Tag results are cached on disk (Caches/pp-meta.plist): the first launch reads tags once, later launches are instant.
- "Rescan library" (Import tab) clears the cache and reads the tags again.
- AVFoundation is only used for non-ID3 files (m4a, wav...), one file at a time.

Build as before: upload all files (main.m, Info.plist, LaunchScreen.storyboard, AppIcon*@*.png, AppIcon-1024.png,
.github/workflows/build.yml) to GitHub, run Actions, install the new .ipa over the old one in Filza.
