# Slate

Slate is a handwritten note-taking app for iPad and Apple Pencil. Each page is an infinite canvas. The tools slide in from the left edge when you need them and disappear when you lift your finger.

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/notebooks.png">
  <img src="docs/slate-demo.webp" width="826" alt="Slate’s notebook shelf above a sketch of a water molecule. From left to right, the covers are green CHEM135, black MATH141, red CMSC132, and blue FIRE120.">
</picture>

Each notebook remembers its own tool and color. In the [demo](docs/slate-demo.webp), you can check off a research task in FIRE120 with a blue pen and return to CHEM135 with the yellow highlighter still selected. Swipe up with three fingers, then tap the right arrow to open the heating curve on the next CHEM135 page.

## Writing and drawing

Write with Apple Pencil. Use one finger to pan and pinch with two fingers to zoom.

To switch tools, drag up or down along the left edge with one finger. Choose the pen, highlighter, lasso, or eraser. Without lifting your finger, slide right to see the available colors or eraser modes, then move up or down to choose one. Lift to confirm.

To straighten a line or clean up a shape, pause with the Pencil tip on the screen at the end of the stroke. Slate recognizes lines, circles, semicircles, triangles, squares, and rectangles.

## Three-finger gestures

| Gesture | Action |
| --- | --- |
| Drag down | Show the notebook shelf |
| Drag up | Show page controls and background options |
| Swipe left or right | Undo or redo |
| Double-tap | Fit all your writing and drawings on screen |
| Pinch in | Copy a lasso selection |
| Spread apart | Paste at the gesture location |

## Notebooks and pages

- **Create a notebook.** On the shelf, pull right past the first notebook until a new cover appears at full size, then release.
- **Organize notebooks.** Tap a cover to open it. Press and hold to rename it, change its color, or archive it.
- **Manage pages.** Drag up with three fingers and use the arrows to switch pages. Press and hold the page title to insert, rename, or delete a page.
- **Change the background.** Each page can use dots, stars, lines, a grid, or plain paper.

Slate saves notebooks, pages, drawings, and undo history locally on the iPad.

## Run from source

Slate targets iPadOS 26 or later. The interface uses SwiftUI and UIKit, and Metal renders the canvas.

1. Open [Slate.xcodeproj](Slate/Slate.xcodeproj) in Xcode and select the **Slate** scheme.
2. Choose an iPad simulator or a connected iPad. For a device build, select your development team under **Signing & Capabilities** and set a unique bundle identifier.
3. Press **⌘R** to build and run. Use a physical iPad with Apple Pencil to test handwriting.
