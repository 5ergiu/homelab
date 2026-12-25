{
  lib,
  runCommandCC,
  writeText,
}:
let
  info = writeText "homelab-disk-cleanup.plist" (
    lib.generators.toPlist { escape = true; } {
      CFBundleExecutable = "HomelabDiskCleanup";
      CFBundleIdentifier = "org.example.homelab.disk-cleanup";
      CFBundleName = "Homelab Disk Cleanup";
      CFBundlePackageType = "APPL";
      CFBundleShortVersionString = "1.0";
      CFBundleVersion = "1";
      LSUIElement = true;
      NSRemovableVolumesUsageDescription = "Check Git worktrees on the selected volume and remove unused build files during scheduled cleanup.";
    }
  );
in
runCommandCC "homelab-disk-cleanup-app" { } ''
  app="$out/Applications/Homelab Disk Cleanup.app"
  executable="$app/Contents/MacOS/HomelabDiskCleanup"
  mkdir -p "$app/Contents/MacOS"
  cp ${info} "$app/Contents/Info.plist"
  "$CC" -std=c11 -O2 -Wall -Wextra -Werror ${./maintenance/disk-cleanup-launcher.c} -o "$executable"
  /usr/bin/codesign --force --sign - --timestamp=none "$app"
  /usr/bin/codesign --verify --strict "$app"

  mkdir -p "$TMPDIR/fixture/code"
  HOME="$TMPDIR/fixture" "$executable"
  rmdir "$TMPDIR/fixture/code"
  if HOME="$TMPDIR/fixture" "$executable"; then exit 1; fi
''
