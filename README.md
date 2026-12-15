# WorldTrainer

Turns your AgentTrainer recordings into **playable worlds**. A native macOS app that trains a world model on
how your game looks and answers to your keys, then lets you play inside it. Everything runs on your Mac.

| Tab | What it does |
|---|---|
| **Library** | AgentTrainer's Library, live and read-only. |
| **Worlds** | Create worlds: which recordings, which part of the picture, pretrained or from scratch. |
| **Training** | Start, pause, resume, stop. Charts, checkpoints, and live previews next to the real footage. |
| **Play** | Start from any moment of a recording and play with keyboard and mouse. Save moments, rewind, compare with the real game, record your play. |
| **Settings** | Storage, downloads, performance, shortcuts. |

Recording is done in [AgentTrainer](https://github.com/UnendlessGit/AgentTrainer). What you record while playing
a world can be opened there too.

## Build and install

```bash
scripts/install.sh    # builds, signs and installs to /Applications
scripts/test.sh       # unit tests
scripts/kit.sh        # the wtctl command-line tool
```

How it works, and measured numbers: [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).
Licences: [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
