<p align="center">
  <img src="Design/readme/hero.jpg" alt="Earfox: All ears. Record any call or meeting. Get every word, with every name. Below, the app shows a call between Alex, Maya and Tom." width="100%">
</p>

<h1 align="center">Earfox</h1>

<p align="center">
  <b>The Mac app that listens to your calls and meetings, and writes down who said what.</b><br>
  Free, open source, and no meeting bot.
</p>

## Get it in one line

Paste this into Terminal. Earfox downloads, installs and opens.

```bash
curl -fsSL https://raw.githubusercontent.com/krida42/earfox/main/install.sh | bash
```

Requires **macOS 26 or later**. No account, no `sudo`. Run it again to update: your recordings stay put.

<br>

<img src="Design/readme/record.jpg" alt="No bot joins your call. Earfox records your mic and your Mac's sound: Zoom, Meet, Discord, a browser tab." width="100%">

Start from the window, the menu bar or a global shortcut. You and the call are recorded on **two separate tracks**. Meeting in person? It records that too. Already have a file? Drop in the audio or video.

<br>

<img src="Design/readme/review.jpg" alt="It asks when it isn't sure. The AI you choose fixes misheard names and jargon, and every change can be undone." width="100%">

Teach it your names and jargon once, in the glossary. When a word is still unclear, listen to that exact moment again and pick the right one.

<br>

<img src="Design/readme/clean.gif" alt="Loses the um. A raw transcript full of hesitations becomes clean, punctuated text." width="100%">

Punctuation, paragraphs, fewer hesitations. The raw version is always one click away.

## Everything you'd want from a transcript

- **Names, not "Speaker 2".** Rename a voice and the whole transcript follows.
- **A timestamp on every word**, in sync with the audio.
- **Export anywhere:** text, Markdown, SRT and VTT subtitles, or JSON.
- **Transcribes many languages.** The interface is in English, or in French if your Mac is in French.

## Free on your Mac, or powered by your own keys

There is no Earfox subscription. Run it locally for free, or plug in the providers you already use and pay them directly.

| | On your Mac, free | Online, with your key |
|---|---|---|
| **Transcription** | Whisper | ElevenLabs Scribe, OpenAI |
| **Review and clean-up** | Apple Intelligence on compatible Macs, or your own local server | Claude, GPT, DeepSeek |

To transcribe locally, download a Whisper model **and** "Voice separation" in Settings › Models.

To review with a local server, start any OpenAI-compatible one (llama-server, LM Studio, MLX…), then choose "Local server" in Settings › Review and press "Test".

## Your conversations are yours

Earfox has **no server, no account and no analytics**. Recordings and transcripts live on your Mac, and API keys in the macOS Keychain. With local models, your audio and text never leave it.

<details>
<summary><b>What is sent when you choose an online model</b></summary>

- **Online transcription:** the audio and your glossary terms go to that provider.
- **Online review:** the transcript, your context notes and your glossary go to that provider. Once its key is added, the review starts automatically after each transcription. You can turn that off in Settings › Review.
- **Whisper and voice separation models** are downloaded from Hugging Face.
- **Local server:** the transcript, your context notes and your glossary go to the server you started on your Mac. They stay there as long as that server runs the model itself.

</details>

Recording people may require their consent, depending on where you live. Please ask first.

## Good to know

<a name="installation-details"></a>

<details>
<summary><b>Installation details</b></summary>

The command downloads the latest release, checks it, puts Earfox in your Applications folder and opens it.

Earfox is not notarized by Apple, which requires a paid developer account. You are trusting this repository, so feel free to read [install.sh](install.sh) first. After an update, macOS may ask again for access to the microphone, the Mac's audio and your saved keys.

**To install by hand:**

1. Download `Earfox.zip` from the [latest release](https://github.com/krida42/earfox/releases/latest) and unzip it.
2. Move Earfox to your Applications folder and open it. macOS blocks it the first time.
3. Open System Settings › Privacy & Security, scroll down and click **Open Anyway**.

</details>

<details>
<summary><b>Beta status</b></summary>

Earfox is young. Please [report problems](https://github.com/krida42/earfox/issues).

</details>

<details>
<summary><b>Build from source</b></summary>

You need Xcode 27 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen). No Apple account is required.

```bash
git clone https://github.com/krida42/earfox.git
cd earfox
xcodegen generate
open Earfox.xcodeproj
```

Builds are signed locally by default. To sign with your own team, see [Config/Signing.xcconfig](Config/Signing.xcconfig).

Run the tests with:

```bash
xcodebuild test -project Earfox.xcodeproj -scheme Earfox -destination 'platform=macOS'
```

[SPEC.md](SPEC.md) describes how Earfox works and why. Code comments are in French.

</details>

<details>
<summary><b>Uninstall</b></summary>

Delete API keys in Settings › API Keys, then delete Earfox from your Applications folder. To erase your recordings and downloaded models too, delete `~/Library/Application Support/Earfox`.

</details>

## License

[MIT](LICENSE). Earfox relies on [WhisperKit](https://github.com/argmaxinc/argmax-oss-swift) (MIT) and [FluidAudio](https://github.com/FluidInference/FluidAudio) (Apache 2.0). Their licenses are in [ThirdPartyLicenses.txt](Earfox/Resources/ThirdPartyLicenses.txt).
