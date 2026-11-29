# Mac Assistant

Mac Assistant is a native macOS menu bar app for translating, polishing, and summarizing selected text with a local language model. Press **⌘C twice** to open the actions menu, pick what to do with the selection, and ask follow-up questions in the result window.

## Requirements

- macOS 14 or later
- Xcode Command Line Tools with Swift 6 or later to build from source
- A local model service, such as Ollama, that exposes an OpenAI-compatible API on a loopback address

## Build and install

Clone or download this repository, then run these commands from its root directory.

```sh
chmod +x build.sh install.sh
./build.sh
./install.sh
open /Applications/MacAssistant.app
```

The menu bar icon opens Settings. Under **Local Model**, enter the service URL and the name of a model you have installed. The default configuration uses `ornith-1.5:9b` at `http://127.0.0.1:11434/v1`. Click **Test Connection**, then **Save**. Use **Enable model thinking** to control whether Mac Assistant requests a direct answer or lets the model use its normal reasoning behavior.

Choose **Enable Selection Access** from the menu bar and grant the installed app Accessibility access in System Settings. For upgrades, quit Mac Assistant, rebuild it, and rerun the installer. The installer reuses a signing identity stored in your user keychain so macOS can recognize the installed app across upgrades.

## Use Mac Assistant

1. Select text in any app that supports copying.
2. Press **⌘C twice quickly** and choose **Translate**, **Polish**, **Summarize**, or one of your custom actions. Add or edit actions in Settings. Change the shortcut under **Settings → Shortcuts**.
3. Read the streaming Markdown result. Use the copy icon for the original Markdown, or choose **Replace Selection** when available in the source app.
4. Use **Ask a follow-up** to continue the conversation. Press **Return** to send or **Shift + Return** to insert a new line.

The **Services → Translate with Mac Assistant** command in the source app’s context menu also starts a translation. Drag the result window’s header to move it or an edge to resize it. Under **Settings → Result Window**, set the default dimensions and frosted-glass strength.

## Data and permissions

Mac Assistant reads the text copied by the toolbox shortcut and sends it to the configured loopback service. The complete source text is included in the request, and the model service determines how much it can process. Accessibility access supports the global shortcut and allows Mac Assistant to check that the original selection is still active before replacing it. Conversation history is held while the result window is open.

## Demo

Quit any running copy, then run the local build in demo mode and choose **Try Demo** from the menu bar. The demo uses built-in responses and runs without a model server.

```sh
open build/MacAssistant.app --args --demo
```

## License

Mac Assistant is available under the [MIT License](LICENSE).
