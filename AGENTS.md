# Slate project preferences

Apply these defaults to work on Slate unless the user asks for something different.

## Look and feel

- Aim for a native iPadOS experience. Prefer SwiftUI and UIKit controls, gestures, materials, and animations. Use custom drawing or gesture handling where Slate needs behavior the system controls cannot provide.
- Keep the canvas central and the surrounding interface quiet. Use plain black backgrounds, monochrome controls, and white primary actions. Reserve color for meaningful cues such as ink, highlighting, and selection.
- Prefer Apple's Liquid Glass for controls and transient surfaces. Keep highlights thin and aligned with actual edges. Avoid broad decorative rims, background gradients, and visual clutter. Preserve the small, flat, centered sheet grabber on the lowered canvas.
- Keep the interface responsive to touch and Apple Pencil. Respect Reduce Motion and preserve legibility, contrast, and comfortable touch targets.

## Motion and interaction

- Make direct manipulation track the finger continuously. Give immediate feedback when a press is recognized. Keep motion interruptible so users can catch, reverse, and redirect an animation.
- Carry release velocity into the spring. Use distance and projected momentum to choose where to settle. A slow drag followed by a quick flick should flow through release without pausing, jumping, or restarting.
- Use increasing elastic resistance beyond limits and a smooth spring back. Favor a playful, controlled bounce. Tune it to the size of the movement. The tool switcher's 0.46-second spring with 0.30 bounce is a reference for small controls.
- Keep gesture regions independent. For example, a drag starting in the exposed black area belongs to its scroll view. A drag starting on the lowered canvas belongs to the tray.
- Keep drawing and dragging smooth under load. Avoid expensive work during gesture updates and avoid restarting animations on every input sample.

## Tool switcher as the visual reference

- Study `Slate/Slate/ToolSwitcher.swift`, `PenArtwork.swift`, `LassoArtwork.swift`, and `Assets.xcassets/ToolTips.imageset` in the same source directory before designing related artwork.
- Make drawing tools look like physical instruments. Match the existing silhouettes, satin-black barrels, subtle cylindrical shading, fine reflective edges, soft contact shadows, and precise details such as seams, grooves, and diagonal lasso stripes. Use ink-colored tips and bands sparingly. Keep lighting, scale, and perspective consistent across tools.
- Preserve the switcher's depth and rhythm. The focused tool projects farther into the canvas. Neighboring tools recede along a curve, shrink, and dim. Options sit in circular glass lenses with a brighter focused edge. Stagger entrances and exits lightly and let flicks coast into selection.
- Use native symbols for ordinary actions and custom artwork for the instruments themselves.

## iPad testing and deployment

- Always test Slate app changes on the iPad Air (5th generation, M1) simulator. Test in landscape first, then portrait. Landscape is the primary use case. Both orientations should support the same interactions.
- Check slow drags, fast flicks, direction changes, early releases, overscroll, and settling where relevant. Distinguish simulated motion inputs from hands-on multitouch or Pencil verification.
- After testing, always build Slate in the Release configuration, install the signed build on Vivek’s physical iPad Air (5th generation, M1), and launch it to verify it starts. This is authorized for every Slate app update. If deployment is blocked, report what prevented it.
