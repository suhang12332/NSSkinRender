# SkinRenderKit

A Swift Package for rendering Minecraft character skins in 3D with Core Animation and SwiftUI. This package is used by [Swift Craft Launcher](https://github.com/suhang12332/Swift-Craft-Launcher).

## Features

- 3D Steve and Alex skin rendering
- Cape support with idle and cape sway animations
- SwiftUI views and an embeddable `NSViewController`
- In-memory `NSImage` texture support
- Configurable rotation, background color, and outer layers

## Entry Points

- `SkinRenderView`: SwiftUI skin render view
- `CharacterViewRepresentable`: SwiftUI wrapper for the character controller
- `CharacterViewController`: AppKit character controller
- `PlayerModel`: Steve / Alex model definitions

## License

SkinRenderKit is licensed under the [GNU Affero General Public License v3.0](LICENSE).

The idle animation keyframes in `SkinPose.idleKeys` are ported from
[MineSkin PRO](https://github.com/hamza512b/mineskin) (`src/core/animations/idle.json`), which is
AGPL-3.0 as well. The full attribution, the exact scope of the port and the list of changes are in
[NOTICE](NOTICE).

Because this package contains AGPL-3.0 code, any project that links it must be AGPL-3.0 compatible
and must make its corresponding source available. When you convey the package, in source or binary
form, pass on both `LICENSE` and `NOTICE`.

