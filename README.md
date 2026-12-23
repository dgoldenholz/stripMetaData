# stripMetaData

A native Mac app for Apple silicon that removes metadata from photos and videos. Drop a file or folder on the window, the Dock icon or the Finder icon. It writes a clean copy next to the original and never touches the original.

- `photo.heic` becomes `stripped_photo.heic`.
- `Vacation/` becomes `stripped_Vacation/`, with the same subfolders and file names inside.
- If that name is taken, you get `stripped_photo 2.heic`.

If you drop files on the icon while the app is closed, it opens, saves the copies, quacks and quits. If it had to leave something out, it stays open and shows you what. If you open the app yourself, it stays open until you quit.

## Build

You need macOS 13 or later and the Xcode command line tools.

```
./build.sh
open "build/Strip MetaData.app"
```

Drag the app to Applications if you want to keep it there. You can also run it without a window:

```
"build/Strip MetaData.app/Contents/MacOS/StripMetaData" --cli photo.heic Vacation
```

## Installer

```
./make_dmg.sh
```

This builds the app and packs it into `build/Strip MetaData.dmg`. Open the disk image and a window shows the app, an arrow and the Applications folder. Drag the app across and it's installed.

Finder arranges that window, so the first time you run the script macOS may ask to let your terminal control Finder. Click Allow.

## What it does to each format

| Format | Method |
| --- | --- |
| HEIC, AVIF, JPEG, PNG, GIF, WebP | Removes the metadata blocks. Pixels are not recompressed, and HDR stays. |
| MOV, MP4, M4V, 3GP | Removes the metadata and metadata tracks. Picture and sound are not recompressed. |
| DNG, including ProRAW | Removes the metadata tags. The sensor data stays as it was. |
| SVG | Removes comments, titles, descriptions and editor data, and cleans embedded pictures. |
| TIFF, BMP, JPEG 2000, PSD and others macOS can write | Decodes the image and writes it again. PSD layers are flattened. |
| CR2, NEF, ARW, JPEG XL, ICO and others macOS can only read | Saves a PNG, such as `stripped_photo.CR2.png`. |

It removes GPS location, dates, camera and lens details, captions, XMP, IPTC and comments.

## What stays, and why

- Color profiles, rotation and HDR brightness settings stay, because the picture looks wrong without them. For iPhone HDR photos, the brightness settings are two numbers inside a block labeled "Apple iOS".
- Some DNGs keep the camera model, and sometimes the ISO. macOS picks its RAW color tuning by exact model, and I found no generic name that works. The app tries without them first, compares the result with the original, and puts back only what that file needs. It tells you when it does.
- Depth maps stay in HEIC files.
- Names and places in file names stay. So does anything you can see or hear in the recording.

## Other limits

- Both halves of a Live Photo get cleaned, but the ID that links them is metadata too. Photos will import them as a still and a separate video.
- AVI, MKV and WebM are left out, along with anything that isn't a photo or video. The app lists every visible file it leaves out.

## Sharing with other Macs

macOS warns about downloaded apps that Apple hasn't checked. The only way to remove that warning for everyone is Apple's notarization, which needs a paid Apple Developer Program membership, $99 a year.

Set it up once:

1. Join at https://developer.apple.com/programs/.
2. In Xcode, open Settings, Accounts, Manage Certificates, and add a "Developer ID Application" certificate.
3. Make an app-specific password at https://account.apple.com.
4. Save the login in your keychain. The command asks for the password.

```
xcrun notarytool store-credentials stripmetadata --apple-id YOU@EXAMPLE.COM --team-id TEAMID
```

After that, `./release.sh` signs the app, sends it to Apple, waits for approval and writes `build/Strip MetaData.dmg`. That disk image, and the app inside it, open normally on other Macs.

The disk image from `./make_dmg.sh` alone still triggers the warning. Without a membership, the other person has two options:

- Try to open the app once, then go to System Settings, Privacy & Security, and click Open Anyway.
- Clone this repository and run `./build.sh`. Apps built on the same Mac don't get the warning.

## Tests

```
python3 Tests/test_strip.py
```

The tests need Pillow, numpy and ffmpeg. They plant known text in the metadata and check that none of it survives, for single files, nested folders and the app's open event.

## Credits

The quack is a real mallard, cut from [Mallard Duck Quack Flying Away](https://freesound.org/s/456770/) by WavJunction.com on Freesound. It is in the public domain under CC0.
