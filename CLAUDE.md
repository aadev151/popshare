# PopShare

macOS menu bar app. Select something in any app, or right-click an image or link, and a small share bar appears to the right of it: AirDrop, Messages, WhatsApp, Mail, Notes, Claude, Brave Search, Copy, More (system share menu).

Status: builds and launches on Alex's Mac (macOS 27). The handoffs to Messages, Mail, WhatsApp, Claude and Brave were tested on their own. Right-click, copy on click and reading selections in Chromium and Electron apps compile, but have not been confirmed in the running app. Update this line once they have.

## Files

- `PopShare.swift`: the whole app, AppKit, no dependencies
- `AppIcon.icns`: the app icon, drawn by `icon.swift` (`swift icon.swift` rebuilds it)
- `images/`: README pictures. The bar is the real `Popup`, placed beside sample windows
- `build.sh`: compiles with `swiftc`, writes Info.plist, ad hoc signs, installs to `~/Applications/PopShare.app`, opens it

There is no Xcode project, no Swift package and no test suite.

## Build

    bash build.sh

- Needs Xcode Command Line Tools. Targets macOS 13+, Swift 5 language mode, `-parse-as-library` (entry point is `@main struct PopShare`).
- Every build resets the Accessibility permission (`tccutil reset`), because an ad hoc signed rebuild counts as a new app. The user has to turn it on again in System Settings > Privacy & Security > Accessibility. A stable signing certificate would avoid this.
- Compile check without installing: `xcrun swiftc -typecheck -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 PopShare.swift`

## How it works

1. `AppDelegate.start()` installs global mouse and key monitors once Accessibility is granted.
2. `mouseUp` decides whether it was a selection: drag, double-click or shift-click. It ignores drag and drop (drag pasteboard changed) and window moves or resizes (window frame changed).
3. `Reader.viaAccessibility` reads the selected text and its position. Safari and web views use the text marker attributes.
4. If the app does not report a selection (Chromium, Electron), `Reader.askAgain` asks it to turn on accessibility and tries again.
   If it still does not say, the bar appears with no payload. `copyThenShare` runs `Reader.viaCopy` (Command-C, read, restore) only once a button is clicked.
   The bar stays hidden if the pointer was a plain arrow, since the drag was probably not over text.
5. Finder is separate: `Reader.finderSelection` uses AppleScript, and the bar shows only when the selection changed.
6. `Popup` shows the bar. `AppDelegate.share` sends the payload to the chosen `Target`.

### Right-click

1. `rightDown` lets the app's normal menu open. `Reader.openMenu` finds it through Accessibility.
2. `Reader.copyItem` picks the best copy command in it: Copy Image, then Copy, then Copy Link. English and Russian titles are listed. Other languages need adding. With no match, no bar appears.
3. `showBar(besideMenu:)` puts the bar beside the menu and hides it when the menu closes.
4. macOS drops clicks outside an open menu, so `makeClickTap` creates an event tap that catches clicks on the bar. It is enabled only while the bar is beside a menu.
5. `rightDown` reads the link address, or the selected text under the pointer, without copying where it can (`CopyItem.known`).
6. On a click, `Reader.press` uses that. Otherwise it presses the copy command, reads the clipboard, then restores it. Images become a temporary PNG.

`generation` goes up on every mouse press. Async lookups compare it and give up if it changed, so keep that check in any new async path.

## Behavior to preserve

- The panel is non-activating, so showing the bar never takes focus from the source app.
- Never read password fields (`AXSecureTextField`), and never send Command-C while secure input is on.
- Never copy just because something was selected. Copy only after a click on a share button, and only if the selection cannot be read directly. Copies fill up the user's clipboard history.
- Always restore the clipboard. Both copy paths go through `Reader.capture`, which does this.
- Keep the event tap off except beside a menu. While on, it must return quickly and pass through every click that is not on the bar.
- Do not capture the screen. The app should never need the Screen Recording permission.
- For Apple apps, send Command-C only if the Copy menu item is enabled. Otherwise the Mac beeps.
- Accessibility and CGWindow coordinates start top-left, AppKit starts bottom-left. Convert with `Reader.flip`.
- The hidden Edit menu makes Command-C and Command-V work inside share windows.

## Share target details

- AirDrop does not take plain text, so text goes as a temporary .txt file. Links go as URLs.
- Messages uses the `.composeMessage` service, which opens a new message in the Messages app and reports success at once. `handsOff: true` makes `finishSharing` leave Messages in front. Going back to the source app there would cover it.
- Mail is opened directly: `mailto:?body=` for text, the files themselves for files. The `.composeEmail` service goes to the default email app, which can be a browser.
- WhatsApp text uses `whatsapp://send?text=`, or WhatsApp Web if the app is missing. Images, videos, MP3 and M4A are opened with WhatsApp, which shows its own preview. Other files, or a mix, are copied for the user to paste.
- Claude text uses `claude://claude.ai/new?surface=chat&q=`, which fills in a new chat without sending. Claude cuts `q` off at 14,336 characters, so longer text goes as a file. Files are opened with the app. It has no way to offer a list of existing chats.
- Brave Search opens `search.brave.com` in Brave, or the default browser. A lone link opens directly. The button is hidden for files.
- Notes uses the service name `com.apple.Notes.SharingExtension`, which Apple does not document. If it is unavailable, the app copies the selection and opens Notes.

To add a button: add a case to `Target`, give it an `icon`, and handle it in `AppDelegate.share`. The Buttons menu picks it up automatically.

## Settings

In `UserDefaults` for `local.popshare`: `enabled`, `rightClick`, `finder`, `hiddenButtons`, `pausedApps`, `welcomed`. Control-Option-S shows the bar for the current selection.
