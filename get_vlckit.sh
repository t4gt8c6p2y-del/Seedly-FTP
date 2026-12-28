#!/bin/sh
# Télécharge VLCKit 4, le moteur vidéo qui permet l'image dans l'image.
set -e
rm -rf /tmp/vlc Frameworks
mkdir -p /tmp/vlc Frameworks
ZIP=/tmp/vlc/vlckit.zip
if ! curl -fsSL -o "$ZIP" https://download.videolan.org/pub/cocoapods/prod/VLCKit-4.0-20261217-1231.zip; then
  echo "Serveur VideoLAN indisponible : copie de secours, avec vérification."
  curl -fsSL -o "$ZIP" https://github.com/MobileVLCKit-SPM/VLCKit-SPM/releases/download/4.0.0-alpha.20261217.1231/VLCKit-4.0.0-alpha.20261217.1231.zip
  echo "d64153248ee793bbc49ff487ef03878ced2e36d0167d8811cd7c1b49e408ac09  $ZIP" | shasum -a 256 -c -
fi
unzip -q "$ZIP" -d /tmp/vlc/out
cp -R "$(find /tmp/vlc/out -type d -name VLCKit.xcframework | head -n 1)" Frameworks/
ls Frameworks/VLCKit.xcframework
