# Mac Assistant

Mac Assistant is a native macOS menu bar app for translating, polishing, and summarizing selected text with a local language model. Press **⌘C twice** to open a quick prompt or the selection toolbox.

## Requirements

- macOS 14 or later
- Xcode Command Line Tools with Swift 6 or later to build from source
- llama.cpp running locally with a chat model

## Build and install

Clone or download this repository, then run these commands from its root directory.

```sh
chmod +x build.sh install.sh
./build.sh
./install.sh
open /Applications/MacAssistant.app
```

Start the Llama app with a chat model installed, or run a standalone llama.cpp server with your GGUF file.

```sh
llama-server -m /path/to/model.gguf --host 127.0.0.1 --port 9931
```

Open **Settings → Local Model** from the menu bar. The default address is `http://127.0.0.1:9931/v1`. If your server uses a different port, enter its local API address. Leave **Model Name** blank to detect a single model automatically. If several models are available, enter the exact ID from `/v1/models`. Click **Test Connection**, then **Save**. **Enable model thinking** sets the chat template’s `enable_thinking` option on supported models.

Choose **Enable Selection Access** from the menu bar and grant the installed app Accessibility access in System Settings. For upgrades, quit Mac Assistant, rebuild it, and rerun the installer. The installer reuses a signing identity stored in your user keychain so macOS can recognize the installed app across upgrades.

## Use Mac Assistant

1. With no text selected, press **⌘C twice quickly** to open a compact input field. Press **Return** to send your first message and expand the conversation.
2. With text selected, press **⌘C twice** and choose **Ask AI** to chat with a scrollable quote. The toolbox also offers **Translate**, **Polish**, **Summarize**, or one of your custom actions. Add or edit actions in Settings. Change the shortcut under **Settings → Shortcuts**.
3. Read the streaming Markdown result. Use the copy icon for the original Markdown, or choose **Replace Selection** when available in the source app.
4. Use the message field to continue the conversation. Click **+** to insert clipboard text. Scroll up to read earlier messages and return to the bottom to follow the live response. Press **Return** to send or **Shift + Return** to insert a new line.

The **Services → Translate with Mac Assistant** command in the source app’s context menu also starts a translation. Drag the result window’s header to move it or an edge to resize it. Under **Settings → Result Window**, set the default dimensions and frosted-glass strength.

## Data and permissions

Mac Assistant sends the quoted text to the configured loopback service when you submit a question or choose an action. A blank chat excludes previous clipboard contents. The complete source text is included in the request, and the model service determines how much it can process. Accessibility access supports the global shortcut and allows Mac Assistant to check that the original selection is still active before replacing it. Conversation history is held while the result window is open.

## Demo

Quit any running copy, then run the local build in demo mode and choose **Try Demo** from the menu bar. The demo uses built-in responses and runs without a model server.

```sh
open build/MacAssistant.app --args --demo
```

## License

Mac Assistant is available under the [MIT License](LICENSE).
