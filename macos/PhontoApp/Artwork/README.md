# Phonto icon sources

`AppIcon.icon` opens directly in Apple Icon Composer. The eight SVGs in `Assets/` are original, editable geometric layers. Two offset landscape wallpaper cards and blue-purple waves represent a wallpaper collection.

- `icon.json` stores light, dark, and monochrome variants, together with actual Liquid Glass lighting, specular highlights, shadows, and translucency settings.
- SVGs supply white shapes only. Colors and gradients are defined in Icon Composer metadata; glass highlights and drop shadows are not painted into the SVGs.
- The document fill supplies the background. Source artwork uses the full 1024 × 1024 canvas without an outer rounded mask; the system supplies the outer shape.
- Layers and groups are ordered front to back. All appearances share geometry; monochrome retains distinct gray levels so the system can generate clear and tinted appearances.

Build the app by compiling this document with Xcode's `actool`, including the generated `Assets.car`, compatibility `AppIcon.icns`, and partial Info.plist icon fields, then signing. `CFBundleIconName` must match the document name `AppIcon`. A preview PNG must not be the sole app icon source.

For previews, use `Contents/Executables/ictool` **inside Icon Composer.app**; the similarly named tool under Xcode's Developer directory has a different purpose. `--export-image` supports `Default`, `Dark`, `ClearLight`, `ClearDark`, `TintedLight`, and `TintedDark`. The recorded build environment also supports `--design-generation 26` or `27` to compare system design generations. Put generated previews in the ignored `dist/icon-previews/` directory.

Verified on 2026-09-06: all six appearances rendered at 256 and 32 pixels. Compiling with `actool` and a macOS 26.0 minimum generated `Assets.car`, `AppIcon.icns`, `CFBundleIconFile=AppIcon`, and `CFBundleIconName=AppIcon`. Actual Dock/Finder appearance follows the system icon-style setting.
