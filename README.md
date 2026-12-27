# <img src="docs/images/autonion-logo.png" width="56" align="absmiddle" alt="Autonion logo" /> Autonion Agent (Desktop Agent)

The **Autonion Agent** is a Flutter-based desktop application that serves as the central orchestration hub between your desktop operating system (Windows today, with macOS and Linux planned for future releases), browser environments, and the Android **Automation Companion** app. It provides zero-configuration local networking, secure device pairing, visual automation workflows, bi-directional clipboard sync, and hybrid AI-powered task execution.

[Download for Windows](https://github.com/Autonion/Autonion-Agent/releases/latest) · [Pair your Android phone](#-connecting-with-automation-companion) · [Build from source](#build-and-run)

**Try a desktop task on Windows**

This example and both screenshots use the Agent 2.1.0 development build with sample data.

Open a blank Notepad tab. In the Agent, choose a model under **AI**, then open **Automate**. Enter the following prompt and select **Run Task**.

> In Calculator, work out the total cost of 9 tickets at 13 dollars each. Then switch to Notepad and write only the answer as digits.

Notepad should contain just `117`. You can also send the prompt from **Ask** on a paired phone.

![Autonion Agent’s Desktop Automation screen with the Calculator and Notepad prompt and Accessibility Text Only selected](docs/images/autonion-desktop-automation.png)

---

## 🌟 Major Upgrades & New Features

### 1. 🔄 Visual Flow Builder & Automation Engine
A full-fledged, node-based visual workflow builder that lets you create, customize, and execute multi-step desktop automation flows without writing code:
* **Visual Node Canvas:** Chain together actions like mouse clicks, keyboard keystrokes, application launches, text input, delays, and conditionals.
* **Smart Flow Execution:** Execute complex automations locally on the desktop or trigger them remotely from your Android phone.
* **Flow Management** — Save, organize, export, and import flows. Follow each step in the execution log.

In **Flows → New Flow**, connect **Start → Launch App → Delay → Type Text → Done**. This example opens Notepad, waits one second, then types `Meeting notes`.

![Autonion Flow Builder showing five connected nodes and the Launch App settings for Notepad](docs/images/autonion-flow-builder.png)

Agent 2.1.0 and Autonion Extension 1.0.2 work together to [select fields, scroll a page and iterate over browser data](docs/flow-builder-browser.md). Both are development builds. Check the extension version in your browser before using the DOM picker.

### 2. 🔐 OTP-Based Secure Device Pairing

These steps describe Agent 2.1.0 with Automation Companion 1.2.0. For earlier releases, see [pairing by version](#-connecting-with-automation-companion).

* **Signed-in Agent** — Compare the verification code on the phone with the one on the desktop before entering the six-digit PIN. Android remembers the Agent certificate and checks it on reconnection.
* **Trusted devices** — Open **Connect → Paired Companion Devices** to review paired phones. Choose **Revoke device → Unpair** to disconnect a phone and require a new PIN on its next connection.
* **Windows sign-in** — The optional pre-login helper uses a separate certificate and credential. Connect your paired phone while signed in once after updating the helper. The phone then verifies the helper over TLS before it requests unlock flows. The helper cannot share Ollama or the clipboard.

### 3. 🛡️ Administrator Privilege & UAC Unlock Service
The Agent communicates with the optional Windows Unlock Helper through Windows named pipes. Windows may ask you to approve a User Account Control (UAC) prompt when the Agent restarts with administrator privileges.

### 4. 🧠 Hybrid AI Engine & Model Hub
An "Offline-First, Cloud-Enhanced" AI execution framework:
* **Local SLM/LLM (Ollama):** Run open-source models (Llama 3.2, Qwen 2.5, Phi-3.5) on your own desktop.
* **Cloud API Integration** — Configure an OpenAI-compatible endpoint and model for providers such as OpenAI, Google Gemini, Groq, DeepSeek or OpenRouter.
* **Web-Based AI:** Delegate prompts through browser extensions for web-grounded interactions.
* **Encrypted Secrets** — The Agent stores the configured API key using `flutter_secure_storage`.

---

## 🏗️ System Architecture

```mermaid
graph TD
    subgraph Mobile ["📱 Android Companion"]
        AC[Automation Companion]
    end

    subgraph Desktop ["💻 Autonion Desktop Agent"]
        WS[Signed-in Agent WSS + HTTPS :4546]
        mDNS[mDNS Discovery]
        FB[Visual Flow Builder]
        AI[Hybrid AI Engine]
        CLIP[Clipboard Sync]
        ADMIN[Unlock Admin Service]
    end

    subgraph Extensions ["🌐 Web & OS Layer"]
        EXT[Chrome / Browser Extension]
        PY[Python Automation Backend]
        OS[OS Desktop Environment]
    end

    AC <-->|mDNS / Zero-Config| mDNS
    AC <-->|WSS + OTP| WS
    WS --> FB
    WS --> AI
    WS --> CLIP
    FB --> ADMIN
    FB --> OS
    WS <--> EXT
    WS <--> PY
```

---

## 🚀 Core Capabilities

| Feature | Description |
| :--- | :--- |
| **Zero-Config Discovery** | Uses mDNS (`_myautomation._tcp`) so your Android app can find the desktop on the same local network without entering an IP address. |
| **Visual Flows** | Create, test, and save node-based automation macros with conditional logic and error recovery. |
| **OTP Device Pairing** | Confirm the desktop verification code and pair over TLS. |
| **Bi-Directional Clipboard Sync** | Enable Sync clipboard on Android for two-way text sync. Supported images can also travel from Android to Windows. |
| **Hardware Remote** | Control media playback, slide presentations, system volume, and lock screen directly from the mobile app. |
| **Intelligent Task Routing** | Automatically routes DOM-level browser tasks to the Chrome Extension and OS-level tasks to the native automation engine. |
| **Background Service** | Minimizes cleanly to the system tray and supports auto-start on system boot. |

---

## 🔒 Privacy & Data Safety

The Agent’s **Local-First Privacy Architecture** lets you choose where prompts are processed. In **Automate**, you can select accessibility text, text with a thumbnail, or text with a full screenshot.

**Desktop automation in the 2.1.0 development build**

* **Accessibility Text Only** is the default. The Agent sends task context and accessibility text to the selected model. It excludes desktop images from planning and verification, even for drawing and resizing. Accessibility text can include visible document content.
* **Tree + Thumbnail** and **Tree + Full Screenshot** allow the Agent to send desktop images to the selected model. With a cloud provider, those images can leave your computer. Choose an image mode only when you want to share that context.
* If the Agent cannot confirm a visual result from text, check the result on the desktop before retrying. An explicit request to save a screenshot locally is separate from sharing images with a model.

| AI Mode | Data Transmission | Privacy Level |
| :--- | :--- | :--- |
| **Ollama (Local)** | When shared, prompts, selected context and replies travel over TLS between Android and your Agent. The Agent calls Ollama on the same computer. | **Local network** |
| **Cloud API** | Transmits prompts and necessary screen context to your configured provider (OpenAI, Gemini, etc.). | 🟡 **Provider Governed** |
| **Web-Based** | Context processed via active browser session. | 🟡 **Service Governed** |

> In **API Key (Cloud)** mode, the Agent sends your key to the configured API endpoint. Check the endpoint before using **Test Connection** or running a task.

---

## 🛠️ Development & Installation

**Windows is the supported desktop platform.** Download the installer from [GitHub Releases](https://github.com/Autonion/Autonion-Agent/releases/latest). Flutter and Visual Studio are only needed to build from source.

**macOS and Linux support is planned for future releases.** Both platforms still need native automation work and testing. The instructions below use Windows UI Automation.

If **Automate** shows **Bridge Not Ready**, check that `python --version` or `py --version` finds Python 3.10 or newer. Select **Initialize Python Bridge**. On first use, the Agent creates a virtual environment and installs missing packages with pip. If setup fails, check **Logs** for the Python bridge error.

### Prerequisites
* **Flutter SDK** — The checked-in `pubspec.lock` requires Flutter 3.38.4 or newer and Dart 3.10.3 or newer within Dart 3.
* **Desktop build tools** — Visual Studio 2022 with the **Desktop development with C++** workload.
* **Python 3.10+** (for Python automation backend)
* **Ollama** *(Optional, for local SLM/LLM inference)*

### Build and Run

```bash
# 1. Fetch dependencies
flutter pub get

# 2. Run in debug mode
flutter run -d windows

# 3. Build release binary
flutter build windows --release
```

---

## Publishing Windows updates

Set the version in `pubspec.yaml` (including the build number) and the matching stable version in `lib/core/config/app_config.dart`. Inno Setup reads the version from the Windows executable. Run the release script from a fresh checkout to avoid packaging stale build files.

```powershell
.\tools\build_release.ps1
# If Flutter is not on PATH:
.\tools\build_release.ps1 -FlutterPath C:\Users\YourName\flutter\bin\flutter.bat
```

The script uses the locked dependencies, runs updater tests and checks the application, helper and installer metadata. Use `-ValidateOnly` to check the source versions and required Python modules, or `-Offline` to build with cached packages.

Before compiling the installer, the script compares every top-level Python module in the Windows bundle with its source file, including `notepad_editor.py` and `window_tasks.py`. Missing or outdated files stop packaging. To check an existing release directory separately, run `.\tools\verify_release_workers.ps1 -BundlePath .\build\windows\x64\runner\Release`.

Verify the generated SHA-256 checksum before upload. Upload
`Output/Autonion Agent.exe` and its `.sha256` file to a **public, published,
stable GitHub Release**, with a matching tag such as `v2.1.0`. Mark it as the
latest release. Drafts, prereleases, and Git tags without a published release
are not update announcements. Rebuild the installer after every code change;
replacing an existing release asset without increasing the version does not
notify users.

The app checks at startup and every six hours while running, retries failed
checks with backoff, and respects GitHub rate limits. Settings shows the last
check and its result. **View release** opens GitHub; users download and run the
installer themselves. Exit Autonion from the tray before installing an update.
Normal updates do not require uninstalling the previous version. After publishing a stable release, update the top-level `agentLatest` value in `autonion-config/tutorials-v1.json` to the public version without the v prefix. Android checks that catalog separately from the Windows updater.

## 📱 Connecting with Automation Companion

Use the pairing instructions for your installed version. The [Agent 2.0.6 release](https://github.com/Autonion/Autonion-Agent/releases/tag/v2.0.6) supports Android app 1.1.4. With both devices on the same Wi-Fi network, launch the Agent, tap **Connect Desktop** on your phone and enter the six-digit OTP shown on the desktop.

**Agent 2.1.0 and Automation Companion 1.2.0**

1. Launch **Autonion Agent** on your desktop.
2. Open **Automation Companion** on your Android device (ensure both devices are on the same Wi-Fi network).
3. In **Cross-Device Sync → Devices**, tap **Choose desktop** on Android 17 or select the discovered PC on older versions. Pair again after upgrading from the legacy connection.
4. Compare the verification codes. If they match, confirm on the phone, then enter the six-digit PIN displayed by the Agent. If the desktop identity changes, verify the computer before pairing again.

**If the desktop is missing**, check that **Dashboard** shows **Online** and that both devices are on the same local network. The signed-in 2.1.0 Agent uses TCP 4546 by default. The Windows installer adds a private-network rule for that port on the local subnet. If the port is occupied, check the port on **Dashboard**. The Agent advertises the new port through mDNS and may need a separate firewall rule. Browser extensions connect on the desktop's loopback interface.

### Share Ollama with Android

These steps use Agent 2.1.0 and Automation Companion 1.2.0.

1. Start Ollama on the desktop with at least one downloaded model. Keep Ollama on `127.0.0.1:11434`. No inbound rule for Ollama is needed. If you previously exposed Ollama on Wi-Fi, remove that setting separately.
2. In the Agent's connection screen, enable **Share local AI models**. This grants access to paired, connected phones. Sharing is off by default.
3. Choose the paired Agent and an installed model in Android's Server LLM settings. Old HTTP addresses are blocked. A separately managed HTTPS endpoint with a trusted certificate is also supported.
4. Disable sharing, disconnect or unpair to end access. The gateway only supports listing local models and sending chat requests. It refuses remote models and does not provide a model-management API.
