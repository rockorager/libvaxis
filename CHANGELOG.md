# Changelog

This file lists the notable changes in each release.

## [Unreleased]

### Added

- Add `ScrollBars.marks` to mark items and unloaded content on the vertical scroll
  bar's track.
- Add `ScrollBars.onMarkClick` to handle a click on a mark.
- Add `z_index` to `vxfw.Image` and `vxfw.AnimatedImage`.

### Fixed

- Draw overlapping images in order when they are beneath text or their z-indexes
  are close together.
- Stop the `Terminal` widget from panicking on a CSI parameter that does not fit
  in its type, such as the `CSI 9999999 D` that neofetch sends.

## [0.6.0] - 2026-12-23

The [release notes](https://github.com/rockorager/libvaxis/releases/tag/v0.6.0)
have the migration guides and the pull requests for these changes.

### Added

**Application framework (`vxfw`)**

- Add `vxfw`, a framework with widgets, layout, focus, mouse handling and an
  application runtime.
- Add `EventContext` commands for the clipboard, window title, mouse shape,
  notifications, refreshes and color queries.
- Send focus, paste, color scheme and key release events to widgets.
- Add the `Border` widget, with labels and a choice of sides.
- Add the `ScrollView` and `ScrollBars` widgets.
- Load scroll view content in pages, and size its scroll bars by rows.
- Add `ScrollBars.inset` to leave room for a header and footer.
- Move a scroll view one page with a click on the scroll bar's track.
- Add optional wheel acceleration to `ScrollView` and `ListView`.
- Add `ListView.jumpToItem` and `ListView.scrollToBottom`.
- Add `SplitView`, which can nest, split in either direction, and zoom one side.
- Add animations with `Spinner`, `Fade`, `AnimatedImage` and `Animated`.
- Add the `Image` widget.
- Send images again if the terminal reports them missing when a frame draws
  them.
- Add `Widget.mouse_shape`, so a widget can declare its mouse shape.
- Add `Widget.measure` to find a widget's size without drawing it.
- Add `Surface.window` to draw into a surface with the `Window` functions.
- Add `Surface.secondary_cursors`.
- Add `DrawContext.widthMethod`.
- Make `MouseHandler` public for custom runtimes.
- Let apps set the style of `TextField`.

**Images (kitty graphics protocol)**

- Add `Vaxis.transmit`, with compression, files, shared memory and image
  regions.
- Draw images from an ordered list, so text can cover a part of an image.
- Add transparent cells, which show the text and images below them.
- Draw images with Unicode placeholders, which scroll and clip with text.
- Show images inside tmux.
- Add animation frames, playback control and frame composition.
- Place images relative to other images.
- Add `deleteImages`, with every delete selector in the protocol.
- Reserve image ids before upload, and list the images that the terminal is
  missing.
- Send uploads and deletes in the same frame as the next render.
- Detect each graphics feature separately.
- Report the terminal's replies as `graphics_reply` events.
- Start image ids at a random number, so programs that share a terminal don't
  replace each other's images.
- Add `vaxis.graphics.kitty`, an encoder for graphics commands.

**Clipboard**

- Support the kitty clipboard protocol (OSC 5522), to read and write several
  MIME types.
- Use OSC 5522 or OSC 52 automatically, depending on the terminal.
- Report failed clipboard writes with `clipboard_write` events.
- Offer the same clipboard data under more MIME types.
- Copy several MIME types from `vxfw` with `EventContext.copyItems`.
- Read the clipboard from `vxfw` with `EventContext.requestClipboard`.

**Text and cursors**

- Support the explicit width and scaled text parts of the kitty text sizing
  protocol.
- Support multiple cursors.
- Add `Vaxis.queryCursorPosition`.
- Set the terminal's cursor color.
- Add `gwidth.truncate` and `gwidth.ClipIterator` to cut text at a display
  width.

**Terminal features**

- Respect `NO_COLOR`.
- Detect RGB support from `COLORTERM`.
- Report program status with OSC 7501.
- Save the window title, and restore it on exit.
- Read the terminal's name and version with `Vaxis.terminalVersion`.
- Query several colors at once with `queryColors`.
- Add grab, grabbing and move mouse shapes.
- Pause input without closing the event queue.

**Input**

- Support mouse and focus events on Windows.
- Support bracketed paste on Windows.
- Read legacy xterm mouse events.
- Read xterm `modifyOtherKeys` sequences.
- Report when the mouse leaves the window in kitty.
- Add names for Tab, Enter, Escape, Space and Backspace to `Key.name_map`.
- Support more Windows virtual keys.

**Windows and widgets**

- Add `Window.replaceDefaultColors` to apply a theme to a frame.
- Allow windows with negative offsets.
- Add alignment helpers for each corner.
- Hide the text of a `TextInput` with `cell_mask`.
- Format structs in a table with their `format` method.
- Run the terminal widget on macOS.

**Library**

- Add a C library with a terminal runtime, windows, rendering, images and the
  input parser.
- Replace `zg` with `uucode` for Unicode data.
- Share the app's `uucode` module with vaxis through the `external_uucode` build
  option.
- Add `vaxis.Panic`. Use `pub const panic = vaxis.Panic;` to restore the
  terminal after a panic.
- Make the `tty` and `loop` namespaces public.

### Changed

- **Breaking:** Zig 0.17 is required.
- **Breaking:** `vaxis.init`, `Tty.init` and `Loop` take a `std.Io`, and
  `vaxis.init` takes the environment map.
- **Breaking:** `Tty.writer()` returns a buffered `*std.Io.Writer`. It replaces
  `anyWriter()` and `bufferedWriter()`.
- **Breaking:** `Loop.init` no longer installs the handler for resize signals.
- **Breaking:** `Loop` and `Queue` functions return errors.
- **Breaking:** `queryTerminal` takes a `std.Io.Duration`.
- **Breaking:** Custom event loops must connect the parser to `Vaxis` and call
  `finishQueries`.
- **Breaking:** `Vaxis` methods take `Vaxis` by pointer.
- **Breaking:** The `Tty` type moved to `vaxis.tty`, and `getWinsize` is a
  method.
- **Breaking:** A bracketed paste is one `paste` event with all of its text.
  `paste_start` and `paste_end` are removed.
- **Breaking:** Ctrl+J is no longer reported as Enter.
- **Breaking:** `wheel_left` and `wheel_right` are swapped, to match terminals.
- **Breaking:** Mouse coordinates are signed and can be negative.
- **Breaking:** `vaxis.Event` has new tags, which break exhaustive switches.
- **Breaking:** `copyToSystemClipboard` takes a `clipboard.Copy`, and the
  allocator is optional.
- **Breaking:** `requestSystemClipboard` takes a `clipboard.Request`, and the
  reply is a `clipboard` event.
- **Breaking:** `Options.system_clipboard_allocator` is replaced by
  `setPasteAllocator`.
- **Breaking:** Sizes and positions are `u16` instead of `usize`.
- **Breaking:** `Window` offsets are signed.
- **Breaking:** `ChildOptions.width` and `height` are `?u16`, and `Window.Size`
  is removed.
- **Breaking:** `print` and `printSegment` can't fail.
- **Breaking:** `Screen.cursor_row` and `Screen.cursor_col` are now
  `Screen.cursor`.
- **Breaking:** `AllocatingScreen` cells have methods in place of the `char`,
  `uri` and `uri_id` fields.
- **Breaking:** `TextView.Buffer.writer` returns a `BufferWriter` with a
  `std.Io.Writer`.
- **Breaking:** `widgets.Terminal` takes a `std.Io` and a write buffer.
- **Breaking:** `setTerminalWorkingDirectory` takes a hostname.
- Rendering, text wrapping and text measurement are faster.
- Moved rows scroll the terminal instead of being drawn again.

### Deprecated

- `Vaxis.transmitImage`, `transmitPreEncodedImage` and `transmitLocalImagePath`.
  Use `Vaxis.transmit`.

### Removed

- **Breaking:** The `libxev` and `zig-aio` event loops, and the build options
  `libxev`, `aio` and `images`, are removed.
- **Breaking:** `vaxis.zigimg` is removed, so vaxis no longer decodes images.
- **Breaking:** `Cell.image` and `Image.Placement` are removed. The screen keeps
  images in a list.
- **Breaking:** `Window.initChild` is private.
- **Breaking:** `widgets.border` is removed.
- **Breaking:** The render statistics on `Vaxis` are removed.
- **Breaking:** The `Unicode` struct and the `grapheme` and `DisplayWidth`
  modules are removed.
- **Breaking:** Some `ctlseqs` constants for graphics are removed.

### Fixed

**Input**

- Read escape sequences, long OSC replies and UTF-8 characters that arrive in
  several reads.
- Handle malformed OSC sequences and other invalid input without a crash or lost
  keys.
- Read Alt with arrow keys and with multi-byte characters.
- Read Shift+Tab, Shift+Space, and Home and End in VT220 mode.
- Don't send two F3 key presses at startup on terminals without text sizing.
- Match text keys correctly with Shift or Caps Lock.
- Guard `Key.matchText` against text that is no longer valid.
- Ignore AltGr as a modifier on Windows.
- Report F7 correctly on Windows.
- Recover from failed reads, and stop the input thread promptly.
- Read color replies with 1 to 4 hex digits for each channel.

**Rendering**

- Write nothing when a frame doesn't change.
- Fix panics with large windows, small windows and windows partly off screen.
- Fix a panic when measuring text wider than 65,535 columns.
- Reset the cursor and text style on exit.
- Wrap wide characters and words with several styles as a whole.
- Fix hyperlinks that stayed open across cells, rows or frames.
- Place images one at a time, so a redraw doesn't delete images from other
  programs.
- Don't clear and redraw the screen when a resize event has the same size.
- Hide the cursor after a resize.
- Fix a panic for images before the terminal size is known.
- Fix underlines in the Windows console.
- Return every cell field from `Screen.readCell`.
- End the synchronized update in `prettyPrint`.

**Terminal and event loop**

- Reset the terminal after a panic.
- Handle resize signals outside the signal handler, which could deadlock.
- Fix terminal modes on Linux with libc.
- Fix lost wakeups and wrong results in `Queue`.
- Report an invalid console handle on Windows.
- Fix resetting the resize signal handler.
- Use `$HOSTNAME` for the working directory if the app passes no hostname.

**Widgets**

- Use the same word boundaries as readline in text inputs.
- Fix garbled text when the cursor moves left in a nearly full text input.
- Detect an `ArrayList` in the table widget.
- Fix build errors and a stale pointer in the terminal widget.
- Fix build errors in `TextView`, `View` and `Table`.

**Other**

- Fix redraws after scaled text.
- Free secondary cursors on resize.

## Earlier releases

See the [GitHub releases](https://github.com/rockorager/libvaxis/releases) for
0.5.1 and earlier.

[Unreleased]: https://github.com/rockorager/libvaxis/compare/v0.6.0...main
[0.6.0]: https://github.com/rockorager/libvaxis/compare/v0.5.1...v0.6.0
