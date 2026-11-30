# App icon

- `original/warp-core-icon-original.webp`: the artwork as the project owner made it with OpenAI
  Codex (2026-11-29). Kept byte for byte; everything else is derived from it.
- `AppIcon.icon`: the Icon Composer document both apps use (open it in Icon Composer, which ships
  with Xcode). One layer, the artwork, with no glass of its own; the system draws the icon shape,
  the rim and highlights, and the dark, tinted and clear versions. Xcode also generates the flat
  images older systems need (iOS 18, macOS 15).
- `AppIcon.icon/Assets/warp-burst.png`: the original cropped to its rounded square, with the
  square's corners filled by continuing the rays outward. Rebuild it with
  `Scripts/make-icon-art.swift` (usage at the top of the script).

Tinted and clear are Home Screen styles the user picks; the system recolours every app's icon in
them and an app cannot opt out. The default and dark styles show the artwork unchanged.
