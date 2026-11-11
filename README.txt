POCKET PLAYER v2 (Mochy-style UI) - build and install, no Mac needed

BUILD (GitHub, free)
1. Create a free account at github.com and make a new repository.
2. Upload ALL files from this folder keeping the structure:
     main.m, Info.plist, LaunchScreen.storyboard, .github/workflows/build.yml
   (If the .github folder will not upload: Add file > Create new file, type
    .github/workflows/build.yml and paste that file's contents.)
3. Open the Actions tab. "Build IPA" runs automatically (2-4 minutes).
4. Open the finished run, download PocketPlayer-ipa under Artifacts.
   If you replace an old repo, just upload the new files over the old ones.

INSTALL (jailbroken iOS 12.5.8)
1. Install "AppSync Unified" and "Filza File Manager" from Cydia/Sileo.
2. Copy PocketPlayer.ipa to the phone, open it in Filza, tap Install.

PAGES (bottom bar): Home | Search | Library | Import
- Import: songs (multi-select), lyrics (.lrc), folder (iOS 13+ only), rescan.
  On iOS 12: open the folder in Import songs > Select > Select All,
  or copy folders with Filza into the app's Documents folder (subfolders are scanned).
- Lyrics match when file names are the same: song.mp3 + song.lrc
- Swipe left on a song in Library/Search to delete it.
