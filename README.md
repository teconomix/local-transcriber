# Local Transcriber

**Meetings, calls and dictation – transcribed on your Mac. No cloud.**

Deutsch: [docs/de/README.md](docs/de/README.md)

Local Transcriber (“Transcriber” for short in the menu bar) is a small menu bar tool for macOS: it records
conversations, transcribes them, recognizes who spoke, and lets you dictate anywhere at the press of a key. Everything
runs locally on the Mac – no account, no subscription, no license server, no audio leaving the computer.

[![Demo video (80 s) on the website](https://transcriber.teconomix.net/assets/video/poster-en.jpg)](https://transcriber.teconomix.net/en/?k=github)

With Homebrew (updates then with `brew upgrade`):

```bash
brew install --cask teconomix/tap/local-transcriber
```

Or without Homebrew, in Terminal:

```bash
curl -fsSL https://transcriber.teconomix.net/k/github/install.sh | bash
```

Apple Silicon, macOS 14 or newer. Questions: [Discussions](https://github.com/teconomix/local-transcriber/discussions).

## What it does

- **Record meetings** – one click; microphone and system audio (the others in the call) as separate tracks.
- **Transcribe** – Whisper large-v3-turbo on the Apple Silicon GPU (MLX): one hour of audio including speaker recognition in about three to four minutes.
- **Recognize speakers** – pyannote with a learning voice database; name someone once, and they are recognized next time.
- **Video calls** – detects Teams, Zoom, Meet & co., offers to record and stops the recording when the call ends.
- **Calendar** – event title as file name, attendees as suggestions when naming speakers.
- **Dictation everywhere** – hold a key, speak, release: the text appears at the cursor in any app.
- **Evaluate with AI** – minutes with action items, short summary, five-paragraph order and more, with a local model
  (Ollama, LM Studio, MTPLX) or a cloud provider of your choice – only on click, names replaced with placeholders.
- **Local AI** (macOS 26) – dictation cleanup, meaningful file names – with Apple Intelligence on the device.
- **For power users** – folder watcher, plain text or Markdown, JSON, SRT, glossary, command line, MCP server for AI agents.

In detail: [docs/FEATURES.md](docs/FEATURES.md) · Usage: [docs/USER_GUIDE.md](docs/USER_GUIDE.md) · Workflow: [docs/WORKFLOW.md](docs/WORKFLOW.md) ·
Installation: [docs/INSTALLATION.md](docs/INSTALLATION.md) · Privacy: [docs/PRIVACY.md](docs/PRIVACY.md)

## What a transcript looks like

Plain text next to the recording (Markdown, JSON and SRT on request). Example with a made-up conversation, in the real
output format:

```text
2026-11-12 Project kickoff

Source: 2026-11-12 Project kickoff.m4a · 47:23 min · 2 audio track(s)
Created: 2026-11-12 10:47 · Model: whisper-large-v3-turbo · Speakers: pyannote community-1

Speakers:
  Me – 17:00 min – confident (0.86)
  Alex – 16:20 min – confirmed
  Speaker C – 10:10 min – unknown

[00:00:03] Me: Thanks for making time. Shall we start with the timeline?

[00:00:09] Alex: Yes. The draft is ready, the review takes until Friday.

[00:00:16] Me: Good, then we keep the launch on the 20th.

[00:00:21] Speaker C: I'll send the slides to everyone today.
```

Name “Speaker C” once, and the voice is recognized in the next recordings. How the pieces fit together, from recording
to AI summary: [workflow](https://transcriber.teconomix.net/en/workflow.html?k=gh-example).

## Use it from Claude and other AI agents (MCP)

The installation includes an MCP server, `transcriber-mcp`. Your agent can then transcribe files, find and read
transcripts, name speakers, maintain the glossary and create minutes – transcription and speaker recognition stay on
the Mac. Every summary template is also offered as a prompt (in Claude Desktop e.g. `/protokoll`).

```bash
claude mcp add --scope user transcriber -- ~/.local/share/transcriber/venvs/app/bin/transcriber-mcp
```

Claude Desktop and other stdio clients: same program path. Keep in mind that whatever a cloud agent reads goes to its
provider. Tools, setup and limits: [transcripts for AI agents](https://transcriber.teconomix.net/en/mcp-transcripts.html?k=gh-mcp).

## Guides

- [Transcribe interviews](https://transcriber.teconomix.net/en/transcribe-interviews.html?k=gh-guides) – research and journalism, with timestamps
- [Speaker recognition on the Mac](https://transcriber.teconomix.net/en/speaker-recognition-mac.html?k=gh-guides) – separate speakers offline, recognize named voices
- [Dictation on the Mac](https://transcriber.teconomix.net/en/dictation-mac.html?k=gh-guides) – hold a key, speak, the text appears at the cursor
- [Counseling and supervision](https://transcriber.teconomix.net/en/counseling.html?k=gh-guides) – confidential conversations stay on your Mac
- [Transcripts in Obsidian](https://transcriber.teconomix.net/en/obsidian-transcripts.html?k=gh-guides) – recordings become notes in your vault

## Requirements

Mac with Apple Silicon (M1 or newer), macOS 14 Sonoma or newer (AI features: macOS 26 with Apple Intelligence),
about 8 GB of free disk space, 16 GB of memory recommended. Internet only for installation (and for a cloud model, if
you choose one). For local AI evaluation: a local language model, e.g. in Ollama or LM Studio.

## Structure

| Part | Location | Technology |
|---|---|---|
| Menu bar app | `app/` | Swift/SwiftUI, AVFoundation, Core Audio process tap, EventKit, Foundation Models, Vision |
| Core | `transcriber/` | Python: mlx-whisper, pyannote.audio, ffmpeg, SQLite (voice database) |
| Command line / MCP | `transcriber/cli.py`, `transcriber/mcp_server.py` | `transcriber transcribe …`, MCP tools |
| Installer | `installer/` | `install.sh`, `uninstall.sh` |
| Release | `scripts/make-release.sh` | builds `dist/<version>/` |
| Website | `website/` | static |

Building it yourself: see [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

## Legal

Free software under the [MIT License](LICENSE) – **without any warranty**. The models and libraries used keep their
own licenses: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

**Recordings:** You are responsible for obtaining the consent of everyone involved. Secretly recording conversations is
illegal in many countries.
