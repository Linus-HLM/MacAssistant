# Mac Assistant

Mac Assistant is a native macOS menu bar app for extracting text from the screen, browsing clipboard history, taking screenshots, arranging windows, and working with selected text using a local language model. Press **⌃⌘A** for Text OCR, **⌃C** for Clipboard History or **⌘C twice** to open a quick prompt or the selection toolbox.

## Requirements

- macOS 14 or later
- Xcode Command Line Tools with Swift 6 or later to build from source
- For AI features only, llama.cpp running locally with a chat model

## Build and install

Clone or download this repository, then run these commands from its root directory.

```sh
chmod +x build.sh install.sh
./build.sh
./install.sh
open /Applications/MacAssistant.app
```

For AI features, start the Llama app with a chat model installed, or run a standalone llama.cpp server with your GGUF file.

```sh
llama-server -m /path/to/model.gguf --host 127.0.0.1 --port 9931
```

Open **Settings → AI → Local Model** from the menu bar. The default address is `http://127.0.0.1:9931/v1`. If your server uses a different port, enter its local API address. Leave **Model Name** blank to detect a single model automatically. If several models are available, enter the exact ID from `/v1/models`. Click **Test Connection**, then **Save**. **Enable model thinking** sets the chat template’s `enable_thinking` option on supported models.

Choose **Enable Accessibility** from the menu bar and grant the installed app Accessibility access in System Settings. For upgrades, quit Mac Assistant, rebuild it, and rerun the installer. The installer reuses a signing identity stored in your user keychain so macOS can recognize the installed app across upgrades.

## Clipboard History

Copy with **⌘C**. Press **Control + C** (⌃C) to open Clipboard History. The global shortcut also takes over Terminal’s usual interrupt key. Type to search by content, name, source app, or recognized text. Use ↑ and ↓ to preview entries.

| Shortcut | Action |
| --- | --- |
| Return | Paste into the previously focused app |
| ⌘Return | Copy the entry without pasting |
| ⇧Return | Paste text without formatting |
| ⌘P | Filter text, images, files, links, emails, colors, or snippets |
| ⌘K | Search all available actions |
| ⌘E | Rename the entry |
| ⌘. | Pin or unpin |
| ⌘X | Delete the selected entry |
| ⇧⌘X | Choose a time range or all entries, then confirm deletion |
| ⌘, | Open Clipboard History settings |
| Esc | Back out of a menu, clear the query, or close history |

**Paste As** lets you choose among the formats supplied by the source app. Multiple files copied together remain one entry. Image actions can convert to PNG and extract text or QR codes on this Mac. **Save as Snippet** saves named text in the Snippets filter. **Send to AI Chat** prepares a quote for your local model. You can review the answer as a proposed edit before saving. **Ask Clipboard** prepares a quote from the current results, up to 50,000 UTF-8 bytes. For images and files, the AI actions use recognized text and file names.

In **Settings → Clipboard History**, pause recording, exclude apps, choose a retention period, swap the Return and ⌘Return actions, or set shortcuts for **Paste Sequentially** and **Reset Paste Sequence**. Sequential paste starts with the newest entry and advances toward older entries until a new copy, a reset, or a timeout. By default it adds a line break to text and resets after one minute.

Recording starts with new copies. Allow clipboard access if macOS asks. History is encrypted locally under ~/Library/Application Support/Mac Assistant/Clipboard History with a key in the login keychain. Ordinary entries expire after one week by default. Using an entry refreshes the timer when **Update history after an action** is enabled. Pins and saved snippets are exempt from expiry. Pausing preserves existing entries. Deleting history leaves the system clipboard unchanged.

Items marked concealed or transient and copies from excluded apps such as Passwords are skipped. Other copies can still contain sensitive information. Groups larger than 64 MiB across their formats are skipped. The search index includes the first 100,000 characters of a text entry. Link previews are off by default. Enabling previews contacts the selected websites. Universal Clipboard items are recorded after ⌘V unless immediate recording is enabled.

## Text OCR

Press **Control + Command + A** (⌃⌘A). Drag over the text and release to start recognition. Press Esc or right-click to cancel before releasing. The shortcut needs Accessibility access and screen capture needs Screen Recording permission.

A small panel near the bottom of that display reports progress. You can keep typing in your current app.

1. Apple Vision reads English, Simplified Chinese, and Traditional Chinese on this Mac.
2. Mac Assistant cleans up spacing and punctuation and immediately copies a single-paragraph draft.
3. Mac Assistant sends the selected region as a PNG and the recognized text to the correction model on the local server configured under **Settings → AI**. The model uses the screenshot to preserve paragraph breaks, headings, and lists while joining lines that wrap within a paragraph. The corrected plain text replaces the draft on the clipboard.

Under **Settings → Text OCR → AI Correction**, choose a model that accepts images from the **Model Name** list or type its exact ID, then click **Save**. The list comes from the local server and may include text-only models. **Restore Default** switches OCR back to **ggml-org/LFM3-Omni-2B-GGUF:Q8_0**. The chat model stays unchanged.

Use **Settings → Text OCR** to change the shortcut or disable AI correction. With AI off, recognition and cleanup run without a model server. If the AI check fails, the draft stays available. A newer clipboard item takes priority over a pending OCR result. Starting another OCR selection cancels the previous run.

The OCR tool keeps the crop in memory. Screen OCR and Clipboard History image recognition run on demand in a short-lived local process. Mac Assistant passes the image through a private pipe, and the process exits after each job to release the recognition models. The first use after an update may take longer while macOS prepares the models.

Clipboard History can retain copied text under its usual rules. Review important names, numbers, and punctuation against the original, since both recognition and AI correction can make mistakes.

## Screenshot

Press **Control + Command + Z** (⌃⌘Z). Allow Screen Recording when macOS asks, then reopen the app if prompted. Change the shortcut under **Settings → Screenshot**. If an existing shortcut already uses ⌃⌘Z, it keeps its assignment.

Hover over a window to highlight it, then click to capture the entire window without overlapping windows. Drag anywhere to capture just the visible area inside a rectangle, including parts of multiple windows.

Annotate directly on the selection. The toolbar appears below or above it. Drag the dotted handle to move the toolbar out of the way. Choose a color and draw a rectangle, ellipse, arrow, freehand line, or highlight. Hold Shift for a circle or square. Use the solid rectangle to cover an area in black. With the text tool, click the image, type, then press Return to finish editing.

| Preview control | Action |
| --- | --- |
| Return or Enter | Copy the annotated PNG to the clipboard |
| T | Pin a floating copy. Drag the image to move it or an edge or corner to resize it proportionally. Right-click to copy at full resolution, reset the size, or close. Double-click to dismiss. |
| ⌘Z / ⇧⌘Z | Undo / redo an annotation |
| Esc | Cancel without replacing the clipboard |
| Scroll | Start a long screenshot. Scroll down within the blue outline, then click **Done** or press **Return** to copy the stitched image and close the capture. |

For long screenshots, select the scrolling content and leave out fixed headers and sidebars where possible. Each new view needs to overlap the previous one. If the tool loses its place, scroll back up to the last matched section. If you finish with a gap, Mac Assistant copies up to the last match and briefly indicates that the end may be missing. Moving images, repeating patterns, and large jumps can prevent a match. **Cancel** in scrolling mode restores the original selection. Automatic stops after 90 seconds without scrolling, at 30,000 pixels in height, or at 48 megapixels return to the editor without changing the clipboard.

Screenshots are processed in memory. When you copy one, Clipboard History can save the image and index its text. Pinning a screenshot alone keeps it in memory.

## Window Management

Use these shortcuts while another app has focus. Layouts use the display containing the largest part of the window. No model server is needed.

| Shortcut | Action |
| --- | --- |
| ⌃⌥← | Left half |
| ⌃⌥→ | Right half |
| ⌃⌥C | Center at full available height with ⅛ of the desktop on each side |
| ⌃⌥↑ | Maximize within the desktop, respecting the Dock and menu bar |
| ⌃⌥F | Enter or exit macOS full screen |

In **Settings → Window Management**, click a shortcut and press a new combination. Use Control (⌃), Option (⌥), or Command (⌘), optionally with Shift, plus a letter, number, arrow, Return, or Space. Press Delete while recording to clear a shortcut or Esc to cancel. Changes apply immediately. The switch disables all window shortcuts without clearing them. **Restore Defaults** leaves any shortcut already assigned to AI unassigned for window management.

Exit full screen before applying another layout. Apps can restrict window sizes or full-screen support. If a combination conflicts with another utility or macOS, choose a different shortcut.

## Use AI

1. With no text selected, press **⌘C twice quickly** to open a compact input field. Press **Return** to send your first message and expand the conversation.
2. With text selected, press **⌘C twice** and choose **Ask AI** to chat with a scrollable quote. The toolbox also offers **Translate**, **Polish**, **Summarize**, or one of your custom actions. Add or edit actions in Settings. Change the shortcut under **Settings → AI → Shortcuts**.
3. Read the streaming Markdown result. Use the copy icon for the original Markdown, or choose **Replace Selection** when available in the source app.
4. Use the message field to continue the conversation. Click **+** to insert clipboard text. Scroll up to read earlier messages and return to the bottom to follow the live response. Press **Return** to send or **Shift + Return** to insert a new line.

The **Services → Translate with Mac Assistant** command in the source app’s context menu also starts a translation. Drag the result window’s header to move it or an edge to resize it. Under **Settings → AI → Result Window**, set the default dimensions and frosted-glass strength.

## Data and permissions

Mac Assistant sends the quoted text to the configured loopback service when you submit a question or choose an action. A blank chat excludes previous clipboard contents. The complete source text is included in the request, and the model service determines how much it can process. Accessibility access enables global shortcuts, lets Mac Assistant move and resize the focused window, and allows it to check that the original selection is still active before replacing it. Conversation history is held while the result window is open.

## Demo

Quit any running copy, then run the local build in demo mode and choose **Try Demo** from the menu bar. The demo uses built-in responses and runs without a model server.

```sh
open build/MacAssistant.app --args --demo
```

## License

Mac Assistant is available under the [MIT License](LICENSE).
