# WorldTrainer plan

Written 2026-12-15. "Measured" means measured on this M3 Max (36 GB). Everything else is an estimate.

## Decisions (from you)
- First world: **Car Driving with map** (329 recordings, 167 min).
- Build **both** model types, compare them by playing, make the better one the default.
- First extra: **Record your play**.
- Code: **private** GitHub repo `UnendlessGit/WorldTrainer`, plus git history on this Mac.
- Quality before frame rate. At least 15 fps, 30 is a bonus.

## How worlds are made

### 1. Pretrained: Waypoint 1.5 (360p), fine-tuned on your game
Open weights (Apache 2.0), pretrained on 100,000 h of keyboard and mouse gameplay. Autoregressive
diffusion transformer, 24 layers, 512x256, 4 frames per step of the model, 4 denoising steps.
- Measured: 277 ms per 4 frames = 14.4 fps, before any optimization.
- Measured: continues your taxi footage for 6.4 s with no training (docs/first-test.png).
- Memory: the last 16 chunks in full, plus every 8th of the last 128.
- Training: LoRA on the transformer (the full optimizer state would not fit comfortably in 36 GB),
  per-frame noise levels (diffusion forcing), then a stage where it learns from its own rollouts so
  errors don't build up.
- The picture decoder is fine-tuned on your game too (GameNGen's trick), for sharper roads and HUD.
- My own MLX code. The published PyTorch code is GPL, so none of it is copied.

### 2. From scratch: Dreamer 4 style
- 30-130M parameters, one frame at a time, so controls answer sooner.
- Space-time transformer, x-prediction, shortcut forcing (few-step drawing learned during training),
  actions fed into every block, the same self-rollout stage.

### Choosing the default
Same held-out recordings for both: picture error at 1/5/15/60 s, whether left, right and no key give
different results, drift over minutes, measured fps, and looking at real play.

## The app
Same design system, components and layout as AgentTrainer (SwiftUI, OLED black, XPC training engine).

| Tab | What it does |
|---|---|
| Library | AgentTrainer's Library, live and read-only for your recordings. Video, inputs, what each world uses. "Record in AgentTrainer" button. |
| Worlds | Create, duplicate, delete. Starting point, data folders, crop and masks, picture, memory, controls, training settings. |
| Training | Start, pause, resume, stop. Loss charts, ETA, checkpoints, best model, and live previews of the world as it learns. |
| Play | Choose a world and a starting moment, then play with keyboard and mouse. Full screen, fps and delay readouts, upscaling, quality or speed setting. |
| Settings | Storage, downloads, performance, shortcuts. |

**Record your play**: save a session as video or as an AgentTrainer recording, in its own
`WorldTrainer` Library folder so generated play never mixes with real data.

After that, in this order as time allows: real vs generated with a score (needed for testing anyway),
save states and rewind, AgentTrainer agents playing inside worlds.

## The night (about 10 h)
| Hours | App | GPU |
|---|---|---|
| 0-2 | Project, shared code, Swift model port checked against the prototype | Prepare the dataset |
| 2-4 | Training engine, Library and Worlds tabs | Short trial runs, then start fine-tuning |
| 4-7 | Training and Play tabs, recording play | Pretrained world trains, then the from-scratch one |
| 7-9 | Compare both, polish, more extras | Self-rollout stage, decoder |
| 9-10 | Full test in the installed app, fixes, morning report | Final checks |

## Safety
- Recordings, models and AgentTrainer itself are only read. New files go to WorldTrainer's own folder,
  except play you choose to save into the Library.
- Nothing is uploaded except code to the private repo. No recordings, worlds or weights.

## Risks
- **Key delay** on the pretrained model: it draws 4 frames at once, so about 0.2-0.5 s.
- **15 fps** needs a small speedup over today's 14.4. 30 fps at full quality is unlikely with this model.
- **Small text** (money, chat, speed) will be smeary.
- **Places can change** once they are older than its memory.
- **From scratch** may lose clearly: research found quality collapses with little data.
- **Fine-tuning speed** is not measured yet. If it is too slow, I train fewer layers.
