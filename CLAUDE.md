# WorldTrainer: notes for coding agents

- The app must only ever be installed as `/Applications/WorldTrainer.app`, with `scripts/install.sh`.
- AgentTrainer's Library is **read-only** here. The one exception is play the user chooses to record, which goes
  into the Library's `WorldTrainer` folder.
- After touching the model, run `scripts/test.sh`, then `wtctl parity` / `graph-parity` if reference files exist.
- Judge training by long rollouts and by looking at them. A lower next-picture loss can mean a blurrier world.
- The codec shows pictures 3 frames behind its input (`RecordingView.lag`). Anything that pairs controls or real
  frames with chunks has to account for it.
- MLX needs `xcodebuild` (Metal kernels); plain `swift build` is only good for checking that code compiles.
- Never commit recordings, weights, worlds or screenshots of games.
