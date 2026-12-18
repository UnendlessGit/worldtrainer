# WorldTrainer architecture

## Processes and modules

| Piece | Where | What it does |
|---|---|---|
| `WorldTrainer.app` | app process | SwiftUI UI, playing worlds |
| `WorldTrainerEngine.xpc` | XPC service | training, apart from the app; frees its memory when a job ends |
| `WTCore` | package | AgentTrainer's recording format, worlds, controls, the training protocol |
| `WTMedia` | package | video decoding, title-bar detection, cropping, masks |
| `WTModel` | package | the world model and the video codec in MLX |
| `WTTraining` | package | prepared data, sampling, the three training stages, checks |
| `WTRuntime` | package | live play, smooth motion, upscaling, comparing, recording |
| `wtctl` | CLI | the same training and play without the app, plus checks against reference code |

## From a recording to training data

1. **Crop.** Each recording's title bar (and menu bar) is found by its traffic-light buttons, or by its flat
   colour while macOS covers those buttons during capture. Display and window recordings end up identical.
2. **Clock.** Frames are read at the world's rate (16 fps) using the video's own time stamps, anchored on the
   first picture (parts split from a long recording don't start at 0).
3. **Codec.** 4 frames of 512x256 become one 32x16x32 latent. Each recording is prepared twice, 2.5 frames apart.
4. **Controls.** One row per chunk: how much of the time each key was held (so taps and presses differ), mouse
   movement, scrolling. **The codec's output runs 3 frames behind its input**; controls are lined up with what
   a chunk *shows*. Without that shift, keys were paired with pictures 190 ms too early.
5. **Sampling.** Key changes, turning and moving pictures come up more often than standing still.

Prepared data is memory-mapped and made piece by piece, so neither the size of the library nor the length of a
recording matters for memory. Parts left out in AgentTrainer are read live each time training starts.

Whatever trains a world holds a lock on `training.lock` in its package, so the app and `wtctl` never train,
reset or delete the same world at once.

## The model (Pretrained)

Waypoint 1.5, 360p: 24 layers, width 2048, 128 tokens per chunk of 4 frames, rotary positions over x, y and
time, controls fused into every third layer. Memory: the last 16 chunks (4 s), and in every fourth layer each
8th of the last 128 chunks (32 s).

**From scratch** uses the same code with a smaller width and depth, one frame per chunk, one set of
noise-level heads shared by all layers, and no pretrained weights.

## Training

Stages share one frozen base. Fine-tunes are low-rank updates (rank 64 by default) plus the control input and
the layers in and out of the latents at a tenth of the rate.

1. **Learning the game (the teacher).** Flow matching with its own noise level per chunk (diffusion forcing).
   60% of clips start with real, clean history; 30% reach far back with every 8th chunk; 35% share one level.
2. **Practising long play (the player).** Ordinary training makes a few-step model blurry: the loss halved
   while rollouts melted within 3 s. So the player never trains on that loss. It plays on from its own
   pictures, and moves along the difference between what the teacher and a critic think of them (distribution
   matching with self-forcing). Drives go on for up to 32 s, with controls borrowed from other recordings, so
   any recording can start a long one and it practises moves nobody recorded. Draws in 3 steps.

   It starts part of the way from the pretrained model (clean in a few steps, doesn't know the game) to the
   teacher (knows the game, needs many steps). How far is measured on held-out drives each time. On the first
   world, starting at the pretrained model itself cost about 200 updates just to catch up with that blend.

   One drive that falls apart can undo all of it: on the first world a single correction 40 times the usual
   size washed the picture out for hundreds of updates. Such drives are dropped, gradients are limited to three
   times their usual size, and the rate eases off in the second half.

   More practice isn't always better. With 2 h 39 min of footage the first world was at its best after a few
   hundred practice steps, and 600 more from there scored worse at every check (0.21 to 0.24 on 12 drives,
   from 0.173). The best checkpoint is kept for that reason, and averaging two good neighbours beat both.
   Worlds from scratch practise at a third of the fine-tune's rate. They change every weight, not small low-rank
   parts, and at the full rate each update moved them so far that checks jumped between better and much worse
   (1.13, 1.71, 1.12 on 12 drives). At a third the score improved at every check (1.55, 1.35, 1.28, 1.12 over 400
   updates on 6 drives); at a tenth it hardly moved. The dot grid comes from the first stage:
   drawn in 3 steps, its teacher already puts 10 to 30 times the real game's pattern into every patch, and practice
   is what takes it out. The bigger limit is the first stage itself: with 2 h 39 min of footage it melts within a
   few seconds and barely reacts to the keys, so practice can't make it as good as a fine-tune.

   Going on after a stop keeps the average of the weights averaging slowly. Restarting it let the next few
   updates outweigh everything before them: four updates after a resume took a scratch world from 1.12 to 1.82 and
   into a grid of dots.
3. **Sharpening the picture.** The decoder is fine-tuned on the game (pixels, edges, and the frozen encoder's
   own features), and kept only if held-out footage really looks better.

   Tried and dropped: pairing pictures the world had redrawn with the real ones, to remove the faint dot grid on
   smooth surfaces. The grid stayed, pictures got softer and the long-play score slightly worse (0.181 from 0.173).

## Checks

- *Next-picture error* on held-out recordings, at the noise levels Play uses.
- *Controls*: how much worse the next picture gets with left and right swapped, on clips that turn.
- *Long-play score*: plays on from held-out moments for 24 s and asks two things. How far are its pictures from
  the nearest real footage, as macOS's image recognition sees them (1 = as close as footage from other
  recordings)? And how fast does the view turn with left or right held, next to the real game at the same
  moments? 0 = just like the real game. This picks the best checkpoint.
- *Difference over time*: the first 10 s next to what really happened. It compares pixels, so it favours a blur
  over a sharp picture that guessed differently, and only informs.
- `wtctl judge` runs the same test on any checkpoint, on blends with the pretrained model (`name:teacher@0.6`)
  and on averages (`a+b`).
- *Compare* in Play: how many seconds the world stays clearly the same place as the recording.

## Play

The world draws on its own thread. It reads the keys as late as it can and still finish in time, shows the
chunk's pictures exactly when due, and remembers the chunk while they are on screen. Rewind and saved moments
keep only latents and controls (about 1 MB) and rebuild the memory from them.

Measured on an M3 Max with 36 GB, nothing else running:

| | |
|---|---|
| 4 steps | 269 ms per chunk, 14.9 fps |
| 3 steps | 223 ms per chunk, 16 fps in real time |
| 2 steps | 172 ms per chunk, 16 fps in real time, with time to spare |
| Smooth motion | 1.9 ms per in-between picture; 32 pictures per second on screen |
| Upscaling to 1574x960 | 2.5 ms (MetalFX; closer to real footage than plain scaling or Apple's AI upscaler) |

## Verified against reference code

`wtctl parity` and `graph-parity` compare with the research implementation on the same inputs: encoder
identical, decoder 0.6%, drawn chunks 0.5 to 1.1%, training forward identical, gradients 1.1% (bf16 rounding).
